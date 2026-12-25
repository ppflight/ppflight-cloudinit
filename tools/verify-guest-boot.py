#!/usr/bin/env python3
"""Boot a disposable overlay with no uplink; require QGA and cloud-init completion."""
import argparse
import base64
import json
import os
from pathlib import Path
import socket
import signal
import shutil
import subprocess
import tempfile
import time


def agent(path, command, arguments=None, timeout=5):
    with socket.socket(socket.AF_UNIX) as sock:
        sock.settimeout(timeout)
        sock.connect(str(path))
        request = {'execute': command, 'id': 1}
        if arguments is not None:
            request['arguments'] = arguments
        sock.sendall(json.dumps(request).encode()+b'\n')
        stream = sock.makefile('rb')
        while True:
            line = stream.readline(1024*1024)
            if not line:
                raise OSError('QGA closed connection')
            result = json.loads(line)
            if 'error' in result:
                raise RuntimeError('QGA rejected '+command+': '+str(result['error'].get('desc', ''))[:500])
            if 'return' in result:
                return result['return']


def firmware_arguments(firmware, root, directory=Path('/usr/share/pve-edk2-firmware')):
    if firmware == 'seabios':
        return []
    if firmware != 'ovmf':
        raise ValueError('Unsupported firmware')
    code = directory/'OVMF_CODE_4M.fd'
    variables = directory/'OVMF_VARS_4M.fd'
    if not code.is_file() or not variables.is_file():
        raise ValueError('PVE 4m OVMF firmware unavailable')
    shutil.copyfile(variables, root/'efi-vars.fd')
    return ['-drive', 'if=pflash,format=raw,unit=0,readonly=on,file='+str(code),
            '-drive', 'if=pflash,format=raw,unit=1,file='+str(root/'efi-vars.fd')]


def create_seed(root, vendor, without_vendor):
    files = ['user-data', 'meta-data', 'network-config']
    # An empty #cloud-config document is a recoverable error in newer cloud-init.
    # Model absent vendor-data by omitting the optional file, not an empty header.
    if not without_vendor:
        (root/'vendor-data').write_bytes(Path(vendor).read_bytes())
        files.append('vendor-data')
    subprocess.run(['genisoimage', '-quiet', '-output', str(root/'seed.iso'),
                    '-volid', 'cidata', '-joliet', '-rock'] + files,
                   cwd=root, check=True, timeout=30)


def verify(image, vendor, timeout=600, firmware="seabios", memory_mb=2048, without_vendor=False):
    if firmware not in ("ovmf", "seabios"):
        raise ValueError("Unsupported firmware")
    image = Path(image).resolve()
    if not image.is_file() or not Path(vendor).is_file():
        raise ValueError('Missing prepared image or vendor profile')
    virtual_size=json.loads(subprocess.check_output(['qemu-img','info','--output=json',str(image)],text=True))['virtual-size']
    # Keep Unix socket paths short. All build files are private and ephemeral.
    with tempfile.TemporaryDirectory(prefix='pf-boot-') as directory:
        root = Path(directory)
        (root/'meta-data').write_text('instance-id: ppflight-offline-validation\nlocal-hostname: ppflight-validation\n')
        (root/'user-data').write_text('#cloud-config\nusers: []\ndisable_root: true\nssh_pwauth: false\n')
        (root/'network-config').write_text('version: 1\nconfig:\n  - type: physical\n    name: eth0\n    mac_address: "52:54:00:12:34:56"\n    subnets:\n      - type: static\n        address: 10.0.2.15/24\n        gateway: 10.0.2.2\n  - type: nameserver\n    address: [10.0.2.3]\n')
        create_seed(root, vendor, without_vendor)
        subprocess.run(['qemu-img','create','-q','-f','qcow2','-F','qcow2','-b',str(image),str(root/'overlay.qcow2')],check=True,timeout=30)
        args=['qemu-system-x86_64','-enable-kvm','-cpu','host','-m',str(memory_mb),'-smp','2',
              '-display','none','-monitor','none','-qmp','unix:'+str(root/'qmp.sock')+',server=on,wait=off','-serial','file:'+str(root/'serial.log'),
              '-device','virtio-scsi-pci,id=scsi0',
              '-drive','file='+str(root/'overlay.qcow2')+',if=none,id=osdisk,format=qcow2',
              '-device','scsi-hd,drive=osdisk,bus=scsi0.0,bootindex=100',
              '-drive','file='+str(root/'seed.iso')+',if=none,id=seed,media=cdrom,readonly=on',
              '-device','ide-cd,drive=seed,bus=ide.1,unit=0,bootindex=101',
              '-boot','strict=on',
              '-device','virtio-net-pci,netdev=private,mac=52:54:00:12:34:56',
              '-netdev','user,id=private,restrict=on',
              '-device','virtio-serial','-chardev','socket,path='+str(root/'qga.sock')+',server=on,wait=off,id=qga',
              '-device','virtserialport,chardev=qga,name=org.qemu.guest_agent.0','-no-reboot']
        args += firmware_arguments(firmware, root)
        with (root/'qemu.log').open('w') as log:
            process=subprocess.Popen(args,stdout=log,stderr=log)
            deadline=time.monotonic()+timeout
            try:
                while time.monotonic()<deadline:
                    if process.poll() is not None:
                        raise RuntimeError('Validation VM stopped before QGA became ready')
                    try:
                        agent(root/'qga.sock','guest-ping')
                        break
                    except (OSError, ValueError, RuntimeError):
                        time.sleep(2)
                else:
                    raise TimeoutError('QGA did not become ready')
                info=agent(root/'qga.sock','guest-info')
                enabled={c['name'] for c in info.get('supported_commands',[]) if c.get('enabled')}
                required={'guest-exec','guest-exec-status','guest-set-user-password','guest-network-get-interfaces'}
                if not required.issubset(enabled):
                    raise RuntimeError('Required QGA operations are disabled: '+','.join(sorted(required-enabled)))
                # All first-boot modules must complete with no package mirror access.
                script='''set -eu
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
export PATH
if ! cloud-init status --wait --long; then
 grep -iC 3 -E "Failed to set the hostname|Traceback|ERROR|WARNING" /var/log/cloud-init.log 2>/dev/null | tail -n 40 || true
 ip -brief address
 ip route
 cat /etc/netplan/*.yaml 2>/dev/null || true
 networkctl --no-pager 2>/dev/null || true
 systemctl cat systemd-networkd-wait-online.service 2>/dev/null || true
 exit 1
fi
command -v qemu-ga
command -v sshd
command -v chronyd
command -v growpart
command -v curl
cat /var/lib/ppflight-template/build-info
uname -r
test "$(sysctl -n net.ipv4.tcp_congestion_control)" = bbr
test "$(sysctl -n net.core.default_qdisc)" = fq
command -v tc
/usr/local/sbin/ppflight-tcp-tune --check-fq
python3 - <<'PY'
import json
from pathlib import Path
assert Path('/etc/modules-load.d/ppflight-tcp-bbr.conf').read_text().splitlines() == ['tcp_bbr', 'sch_fq']
r = json.loads(Path('/var/lib/ppflight-template/tcp-tuning.json').read_text())
assert r['qdiscs'], 'Missing first-boot tc verification'
memory = int(next(line.split()[1] for line in Path('/proc/meminfo').read_text().splitlines() if line.startswith('MemTotal:'))) * 1024
assert r['memoryBytes'] == memory
assert r['referenceMbps'] == 300 and r['referenceRttMs'] == 200
assert int(r['settings']['net.core.wmem_max']) <= memory * 4 // 100
for key, expected in r['settings'].items():
    assert (Path('/proc/sys') / key.replace('.', '/')).read_text().split() == expected.split(), key
print(json.dumps(r, sort_keys=True))
PY
before=$(sha256sum /etc/sysctl.d/zz-ppflight-tcp.conf)
/usr/local/sbin/ppflight-tcp-tune
test "$before" = "$(sha256sum /etc/sysctl.d/zz-ppflight-tcp.conf)"
if command -v getenforce >/dev/null; then
 test "$(getenforce)" = Enforcing
fi
for unit in apt-daily.timer apt-daily-upgrade.timer dnf-automatic.timer dnf-automatic-install.timer dnf5-automatic.timer dnf5-automatic.service snapd.service snapd.socket; do
 if [ -e /usr/lib/systemd/system/$unit ] || [ -e /lib/systemd/system/$unit ]; then
  test "$(systemctl is-enabled "$unit" 2>/dev/null || true)" = masked
 fi
done
if command -v rc-service >/dev/null && [ -d /run/openrc ]; then
 for svc in sshd chronyd qemu-guest-agent; do
  rc-service "$svc" status >/dev/null
 done
fi
'''
                if firmware == 'ovmf':
                    script += '\ntest -d /sys/firmware/efi\npython3 -c "from pathlib import Path; assert Path(\'/sys/firmware/efi/efivars/SecureBoot-8be4df61-93ca-11d2-aa0d-00e098032b8c\').read_bytes()[4] == 0"\n'
                else:
                    script += '\ntest ! -d /sys/firmware/efi\n'
                script += '\nroot_bytes=$(python3 -c "import os; s = os.statvfs(\'/\'); print(s.f_blocks * s.f_frsize)")\ntest "$root_bytes" -ge '+str(virtual_size * 7 // 10)+'\n'
                execution=agent(root/'qga.sock','guest-exec',{'path':'/bin/sh','arg':['-c',script],'capture-output':True})
                while time.monotonic()<deadline:
                    result=agent(root/'qga.sock','guest-exec-status',{'pid':execution['pid']})
                    if result.get('exited'):
                        output=base64.b64decode(result.get('out-data','')).decode(errors='replace')
                        if result.get('exitcode') != 0:
                            raise RuntimeError('First-boot verification failed (exit '+str(result.get('exitcode'))+'): '+output[-7000:]+'\n'+base64.b64decode(result.get('err-data','')).decode(errors='replace')[-4000:])
                        return {'firmware':firmware,'secureBoot':False,'qga':'ready','cloudInit':'done','network':'isolated-no-uplink','memoryMb':memory_mb,'withoutVendor':without_vendor,'tcpTuning':'verified','output':output,'rootFilesystemExpanded':True}
                    time.sleep(2)
                raise TimeoutError('Cloud-init verification timed out')
            except BaseException:
                # Keep only diagnostic text, not another copy of guest disks.
                diagnostic=image.with_suffix('.boot-error.log')
                diagnostic.write_text((root/'qemu.log').read_text() + '\n' + (root/'serial.log').read_text(errors='replace')[-16000:])
                raise
            finally:
                process.terminate()
                try:
                    process.wait(timeout=10)
                except subprocess.TimeoutExpired:
                    process.kill(); process.wait(timeout=10)


def main():
    p=argparse.ArgumentParser()
    p.add_argument('--image',required=True)
    p.add_argument('--vendor',required=True)
    p.add_argument('--firmware', choices=['ovmf', 'seabios'], default='seabios')
    p.add_argument('--memory-mb', type=int, choices=[512, 768, 1024, 2048], default=2048)
    p.add_argument('--without-vendor', action='store_true')
    args=p.parse_args()
    result=verify(args.image,args.vendor,firmware=args.firmware,memory_mb=args.memory_mb,without_vendor=args.without_vendor)
    suffix = '.standalone-boot.json' if args.without_vendor else '.boot.json'
    Path(args.image).with_suffix(suffix).write_text(json.dumps(result,indent=2)+'\n')
    print('Isolated boot passed: QGA ready; cloud-init completed; automatic updates disabled')


if __name__ == '__main__':
    def interrupted(_signal, _frame):
        raise KeyboardInterrupt('Boot verification interrupted')
    signal.signal(signal.SIGTERM, interrupted)
    main()
