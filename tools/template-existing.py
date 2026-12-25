#!/usr/bin/env python3
"""Fail-closed, read-only checks before replacing a managed ZFS or local dir template."""
import argparse
import json
from pathlib import Path
import re
import socket
import subprocess
import sys


def read(args):
    return subprocess.run(args, check=True, capture_output=True, text=True, timeout=30).stdout.strip()


def locate(rows, vmid, node):
    if not isinstance(rows, list) or any(not isinstance(r, dict) or 'vmid' not in r for r in rows):
        raise ValueError('Cannot verify cluster VMID inventory')
    found = [r for r in rows if str(r['vmid']) == str(vmid)]
    if not found:
        return 'missing'
    if len(found) != 1 or found[0].get('node') != node or found[0].get('type') != 'qemu':
        raise ValueError(f'VMID {vmid} belongs to another node or a container')
    if found[0].get('template') not in (True, 1, '1'):
        raise ValueError(f'VMID {vmid} is a regular VM, not a template')
    return 'present'


def managed(config, expected_name, expected_digest=None):
    if not isinstance(config, dict) or config.get('template') not in (True, 1, '1'):
        raise ValueError('Not a template')
    if config.get('lock') or config.get('name') != expected_name:
        raise ValueError('Template is locked or its name does not match')
    if 'ppflight-cloudinit' not in re.split('[;,]', str(config.get('tags', ''))):
        raise ValueError('Template is not managed by ppflight-cloudinit')
    digest = config.get('digest', '')
    if not re.fullmatch('[0-9a-f]{40,64}', digest):
        raise ValueError('Missing PVE configuration digest')
    if expected_digest and expected_digest != digest:
        raise ValueError('Template changed after preflight; refusing replacement')
    return digest


def validate_clones(output):
    for line in output.splitlines():
        fields = line.split('\t')
        if len(fields) != 2 or fields[1] != '-':
            raise ValueError('Template has linked clones or unrecognized ZFS snapshot state')


def is_qcow2_candidate(path):
    if path.suffix.lower() == '.qcow2':
        return True
    try:
        with path.open('rb') as stream:
            return stream.read(4) == b'QFI\xfb'
    except OSError as error:
        raise ValueError('Unable to inspect local storage file') from error


def validate_dir_backing_chains(images_dirs, target_paths, target_inodes, target_vm_dirs):
    for images_dir in images_dirs:
        if not images_dir.is_dir():
            continue
        for candidate in images_dir.rglob('*'):
            if candidate.is_symlink():
                target = candidate.resolve(strict=False)
                if target in target_paths or any(target == d or d in target.parents for d in target_vm_dirs):
                    raise ValueError('A symlink inside local storage references this template')
                continue
            if not candidate.is_file():
                continue
            resolved = candidate.resolve(strict=True)
            st = resolved.stat()
            if resolved in target_paths or (st.st_dev, st.st_ino) in target_inodes:
                continue
            if not is_qcow2_candidate(resolved):
                continue
            chain = json.loads(read(['qemu-img', 'info', '-U', '--backing-chain', '--output=json', str(resolved)]))
            if not isinstance(chain, list) or not chain:
                raise ValueError('Unrecognized qcow2 backing-chain output')
            for entry in chain:
                if not isinstance(entry, dict):
                    raise ValueError('Unrecognized qcow2 backing-chain entry')
                entry_file = entry.get('filename')
                parent_dir = Path(entry_file).parent if isinstance(entry_file, str) and entry_file else resolved.parent
                for key in ('filename', 'backing-filename', 'full-backing-filename'):
                    raw = entry.get(key)
                    if not isinstance(raw, str) or not raw:
                        continue
                    linked = Path(raw)
                    if not linked.is_absolute():
                        linked = (parent_dir / linked).resolve(strict=False)
                    else:
                        linked = linked.resolve(strict=False)
                    if linked in target_paths or any(linked == d or d in linked.parents for d in target_vm_dirs):
                        raise ValueError('Another disk has a qcow2 backing-file chain referencing this template')
                    if linked.exists():
                        lst = linked.stat()
                        if (lst.st_dev, lst.st_ino) in target_inodes:
                            raise ValueError('Another disk has a qcow2 backing-file chain referencing this template')


def replace_check(vmid, name, node, expected_digest=None):
    config = json.loads(read(['pvesh', 'get', f'/nodes/{node}/qemu/{vmid}/config', '--output-format', 'json']))
    digest = managed(config, name, expected_digest)
    status = json.loads(read(['pvesh', 'get', f'/nodes/{node}/qemu/{vmid}/status/current', '--output-format', 'json']))
    if status.get('status') != 'stopped':
        raise ValueError('Template must be stopped')
    volumes = []
    for key, value in config.items():
        if re.fullmatch(r'(?:scsi|virtio|sata|ide|unused|efidisk|tpmstate)\d+', key):
            volume = str(value).split(',')[0]
            if volume != 'none':
                volumes.append(volume)
    if not volumes:
        raise ValueError('No template disks found')

    dir_target_paths = set()
    dir_target_inodes = set()
    dir_target_vm_dirs = set()
    dir_images_roots = set()

    for volume in volumes:
        if ':' not in volume:
            raise ValueError('Unrecognized template disk; automatic replacement is not safe')
        storage_id, volname = volume.split(':', 1)
        if not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9._-]*', storage_id):
            raise ValueError('Unrecognized template disk; automatic replacement is not safe')
        storage = json.loads(read(['pvesh', 'get', '/storage/' + storage_id, '--output-format', 'json']))
        storage_type = storage.get('type')
        if storage.get('shared') not in (None, 0, False, '0'):
            raise ValueError('Automatic replacement requires local storage; preserve this template')
        if storage_type == 'zfspool':
            if not re.fullmatch(r'(?:base|vm)-' + str(vmid) + r'-(?:disk-\d+|cloudinit)', volname):
                raise ValueError('Unrecognized template disk; automatic replacement is not safe')
            pool = storage.get('pool', '')
            if not re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9_./:-]*', pool) or '..' in pool.split('/'):
                raise ValueError('Invalid ZFS dataset')
            dataset = pool + '/' + volname
            if read(['zfs', 'list', '-H', '-o', 'type', dataset]) != 'volume':
                raise ValueError('Template ZFS volume missing')
            validate_clones(read(['zfs', 'list', '-H', '-t', 'snapshot', '-o', 'name,clones', '-r', dataset]))
        elif storage_type == 'dir':
            if not re.fullmatch(str(vmid) + r'/(?:base|vm)-' + str(vmid) + r'-(?:disk-\d+|cloudinit)\.(?:qcow2|raw)', volname):
                raise ValueError('Unrecognized template disk; automatic replacement is not safe')
            raw_path = storage.get('path', '')
            if not isinstance(raw_path, str) or not raw_path.startswith('/') or '..' in Path(raw_path).parts:
                raise ValueError('Invalid directory storage path')
            base_dir = Path(raw_path).resolve(strict=True)
            images_dir = (base_dir / 'images').resolve(strict=True)
            raw_vm_dir = images_dir / str(vmid)
            if raw_vm_dir.is_symlink():
                raise ValueError('Template directory is a symlink')
            vm_dir = raw_vm_dir.resolve(strict=True)
            if vm_dir != raw_vm_dir or vm_dir.parent != images_dir:
                raise ValueError('Template directory escaped storage root')
            disk_path = Path(read(['pvesm', 'path', volume]))
            if disk_path.is_symlink() or not disk_path.is_file():
                raise ValueError('Template disk file missing or unsafe')
            resolved_disk = disk_path.resolve(strict=True)
            expected_disk = (images_dir / volname).resolve(strict=True)
            if resolved_disk != expected_disk or resolved_disk.parent != vm_dir:
                raise ValueError('Template disk path mismatch')
            st = resolved_disk.stat()
            dir_target_paths.add(resolved_disk)
            dir_target_inodes.add((st.st_dev, st.st_ino))
            dir_target_vm_dirs.add(vm_dir)
            dir_images_roots.add(images_dir)
        else:
            raise ValueError('Automatic replacement currently requires local ZFS or local dir storage; preserve this template')

    if dir_target_paths:
        snapshots = json.loads(read(['pvesh', 'get', f'/nodes/{node}/qemu/{vmid}/snapshot', '--output-format', 'json']))
        if not isinstance(snapshots, list) or any(not isinstance(s, dict) or s.get('name') != 'current' for s in snapshots):
            raise ValueError('Template has snapshots; refusing automatic replacement')
        validate_dir_backing_chains(sorted(dir_images_roots), dir_target_paths, dir_target_inodes, dir_target_vm_dirs)

    # Detect direct references and Proxmox dir linked-clone volids across the cluster.
    for path in Path('/etc/pve/nodes').glob('*/qemu-server/*.conf'):
        if path.parent.parent.name == node and path.stem == str(vmid):
            continue
        text = path.read_text()
        for volume in volumes:
            if re.search(r'(?<![\w:./-])' + re.escape(volume) + r'(?=[/,\s]|$)', text):
                raise ValueError('Another VM references this template disk')
    return digest


def main():
    p = argparse.ArgumentParser()
    p.add_argument('action', choices=['locate', 'replace-check'])
    p.add_argument('--vmid', type=int, required=True)
    p.add_argument('--name')
    p.add_argument('--expected-digest')
    args = p.parse_args()
    node = socket.gethostname().split('.')[0]
    if not re.fullmatch(r'[A-Za-z0-9_.-]+', node) or not 100 <= args.vmid < 1000000000:
        raise ValueError('Invalid node or VMID')
    if args.action == 'locate':
        print(locate(json.load(sys.stdin), args.vmid, node))
    else:
        print(replace_check(args.vmid, args.name, node, args.expected_digest))


if __name__ == '__main__':
    try:
        main()
    except (ValueError, TypeError, KeyError, OSError, subprocess.SubprocessError) as error:
        print('Template check failed: ' + (str(error) if isinstance(error, ValueError) else type(error).__name__), file=sys.stderr)
        sys.exit(1)
