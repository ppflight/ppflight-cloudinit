import importlib.util
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location('tcp_tune', ROOT/'tools/guest-tcp-tune.py')
tune = importlib.util.module_from_spec(spec)
spec.loader.exec_module(tune)


class GuestTcpTests(unittest.TestCase):
    def test_single_module_list_is_baked_before_boot(self):
        prepare = (ROOT/'tools/prepare-guest.sh').read_text()
        self.assertIn("tcp_bbr sch_fq > /etc/modules-load.d/ppflight-tcp-bbr.conf", prepare)
        self.assertIn('net.core.default_qdisc=fq net.ipv4.tcp_congestion_control=bbr', prepare)
        self.assertIn('install iproute-tc', prepare)
        self.assertIn('install_items+=" /etc/modules-load.d/ppflight-tcp-bbr.conf '
                      '/etc/sysctl.d/zz-ppflight-tcp.conf "', prepare)
        self.assertNotIn('modules-load.d/', (ROOT/'tools/guest-tcp-tune.py').read_text())
        self.assertIn('ppflight-tcp-tune --check-fq', (ROOT/'tools/verify-guest-boot.py').read_text())

    def test_fq_requires_exact_egress_scheduler(self):
        for kind in ('fq', 'fq_codel', 'noqueue', 'pfifo_fast', 'mq'):
            with self.subTest(kind=kind):
                root = {'kind': kind, 'root': True, 'handle': '0:'}
                self.assertEqual(kind == 'fq', tune.fq_layout([root], 1))
        self.assertFalse(tune.fq_layout([], 1))
        self.assertFalse(tune.fq_layout([{'kind': 'fq', 'parent': ':1'}], 1))

    def test_mq_requires_fq_on_every_tx_queue(self):
        root = {'kind': 'mq', 'root': True, 'handle': '0:'}
        leaves = [{'kind': 'fq', 'parent': ':' + format(i, 'x')} for i in range(1, 11)]
        self.assertTrue(tune.fq_layout([root] + leaves, 10))
        self.assertFalse(tune.fq_layout([root] + leaves[:-1], 10))
        leaves[0]['kind'] = 'fq_codel'
        self.assertFalse(tune.fq_layout([root] + leaves, 10))
        self.assertTrue(tune.fq_layout([dict(root, handle='1:'),
                                        {'kind': 'fq', 'parent': '1:1'}], 1))

    def test_tc_checks_each_default_device_once(self):
        ipv4 = b'[{"dev":"ens18"}]'
        ipv6 = b'[{"dev":"ens18"},{"dev":"eth1"}]'
        good = b'[{"kind":"fq","root":true}]'
        for second in (good, b'[{"kind":"fq_codel","root":true}]'):
            with patch.object(tune.subprocess, 'check_output',
                              side_effect=[ipv4, ipv6, good, second]) as run:
                if second == good:
                    self.assertEqual({'ens18': json.loads(good), 'eth1': json.loads(good)},
                                     tune.check_fq())
                else:
                    with self.assertRaisesRegex(RuntimeError, 'eth1'):
                        tune.check_fq()
                self.assertEqual([c.args[0][-1] for c in run.call_args_list[2:]], ['ens18', 'eth1'])

    def test_no_gateway_checks_only_live_virtio_interfaces(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            for name, driver, state in [('lo', 'loopback', 'up'), ('eth0', 'virtio_net', 'up'),
                                        ('eth1', 'virtio_net', 'down')]:
                nic = root/name
                (nic/'device').mkdir(parents=True)
                (nic/'device/driver').symlink_to(root/driver)
                (nic/'operstate').write_text(state)
            with patch.object(tune, 'Path', return_value=root), patch.object(
                    tune.subprocess, 'check_output',
                    side_effect=[b'[]', b'[]', b'[{"kind":"fq","root":true}]', b'[]', b'[]']):
                self.assertEqual(['eth0'], list(tune.check_fq()))
                (root/'eth0/operstate').write_text('down')
                with self.assertRaisesRegex(RuntimeError, 'No egress'):
                    tune.check_fq()

    def test_actual_memory_parser_rejects_missing_or_invalid_values(self):
        self.assertEqual(786432 * 1024, tune.memory_bytes('MemTotal: 786432 kB\nMemFree: 1 kB'))
        for text in ('MemFree: 1 kB', 'MemTotal: 0 kB', 'MemTotal: 1024 MB', 'MemTotal: bad kB'):
            with self.assertRaises(ValueError):
                tune.memory_bytes(text)

    def test_low_memory_caps_are_never_overridden_by_reference_floor(self):
        for mib in (128, 256, 512, 768, 1024, 2048, 4096, 16384):
            with self.subTest(memory=mib):
                memory = mib * tune.MIB
                values = tune.calculate(memory)
                maximum = int(values['net.core.wmem_max'])
                self.assertLessEqual(maximum, memory * 4 // 100)
                self.assertLessEqual(maximum, 256 * tune.MIB)
                self.assertEqual(maximum, int(values['net.ipv4.tcp_rmem'].split()[-1]))
                self.assertEqual(values, tune.calculate(memory))
                self.assertNotIn('net.ipv4.tcp_mem', values)
                self.assertNotIn('net.ipv4.tcp_adv_win_scale', values)
                self.assertEqual('bbr', values['net.ipv4.tcp_congestion_control'])
        with self.assertRaises(ValueError):
            tune.calculate(0)

    def test_atomic_file_preserves_unrelated_configuration(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            original = root/'sysctl.conf'
            original.write_text('net.ipv4.ip_forward=1\n')
            target = root/'sysctl.d/zz-ppflight-tcp.conf'
            text = tune.render(tune.calculate(768 * tune.MIB))
            tune.atomic_write(target, text)
            tune.atomic_write(target, text)
            self.assertEqual(text, target.read_text())
            self.assertEqual('net.ipv4.ip_forward=1\n', original.read_text())
            self.assertEqual(1, len(list(target.parent.iterdir())))
            self.assertEqual(0o644, target.stat().st_mode & 0o777)

    def test_unprivileged_invocation_has_no_effect(self):
        with patch.object(tune.os, 'geteuid', return_value=1000), patch.object(tune, 'atomic_write') as write:
            with self.assertRaises(RuntimeError):
                tune.apply()
            write.assert_not_called()

    def test_hook_runs_per_instance_not_inside_build_appliance(self):
        script = (ROOT/'tools/prepare-guest.sh').read_text()
        self.assertIn('/var/lib/cloud/scripts/per-instance/ppflight-tcp-tune', script)
        self.assertLess(script.index('cloud-init clean --logs --seed'), script.index('exec /usr/local/sbin/ppflight-tcp-tune'))
        self.assertNotIn('curl |', script)
        self.assertNotIn('swapon', (ROOT/'tools/guest-tcp-tune.py').read_text())


if __name__ == '__main__':
    unittest.main()
