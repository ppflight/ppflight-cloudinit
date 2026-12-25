import importlib.util
import json
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[1]

def load(name):
    spec = importlib.util.spec_from_file_location(name.replace('-', '_'), ROOT / 'tools' / (name + '.py'))
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module

existing = load('template-existing')
prepare = load('prepare-image')
qga = load('configure-qga')


class QgaPolicyTests(unittest.TestCase):
    def test_distribution_allowlist_is_extended_without_enabling_file_access(self):
        before='FILTER_RPC_ARGS="--allow-rpcs=guest-ping,guest-info"\n'
        after=qga.environment(before)
        self.assertIn('guest-exec,guest-exec-status',after)
        self.assertNotIn('guest-file-open',after)
        self.assertIn('guest-ping,guest-info',after)
        self.assertEqual(after,qga.environment(after))

    def test_old_blacklist_keeps_unrelated_restrictions(self):
        self.assertEqual('BLACKLIST_RPC="guest-file-open"\n',qga.environment('BLACKLIST_RPC="guest-file-open,guest-exec,guest-exec-status"\n'))
        self.assertEqual('# BLACKLIST_RPC="guest-exec"\n',qga.environment('# BLACKLIST_RPC="guest-exec"\n'))
        self.assertIn('block-rpcs = guest-file-open',qga.configuration('[general]\nblock-rpcs = guest-exec,guest-file-open\n'))

    def test_alpine_ga_opts_allows_non_filter_flags_and_updates_rpc_filters(self):
        self.assertEqual('GA_OPTS="-m virtio-serial -p /dev/vport2p1"\n',
                         qga.environment('GA_OPTS="-m virtio-serial -p /dev/vport2p1"\n'))
        updated = qga.environment('GA_OPTS="--block-rpcs=guest-exec,guest-file-open"\n')
        self.assertEqual('GA_OPTS="--block-rpcs=guest-file-open"\n', updated)

    def test_unknown_filter_cannot_be_silently_overridden(self):
        with self.assertRaises(ValueError):
            qga.environment('FILTER_RPC_ARGS="--unknown=all"\n')


class ReplacementTests(unittest.TestCase):
    def test_vmids_are_cluster_scoped_and_fail_closed(self):
        template = {'vmid': 9000, 'node': 'pve01', 'type': 'qemu', 'template': 1}
        self.assertEqual('missing', existing.locate([], 9000, 'pve01'))
        self.assertEqual('present', existing.locate([template], 9000, 'pve01'))
        for changes in ({'node': 'pve02'}, {'type': 'lxc'}, {'template': 0}):
            with self.assertRaises(ValueError):
                existing.locate([dict(template, **changes)], 9000, 'pve01')
        for rows in ([template, template], {}, [{}]):
            with self.assertRaises(ValueError):
                existing.locate(rows, 9000, 'pve01')

    def test_ownership_lock_and_config_changes_block_replacement(self):
        config = {'template': 1, 'name': 'ubuntu-2404', 'tags': 'ppflight-cloudinit', 'digest': 'a'*40}
        self.assertEqual('a'*40, existing.managed(config, 'ubuntu-2404'))
        for changes in ({'lock': 'clone'}, {'name': 'foreign'}, {'template': 0}, {'tags': 'ppflight-cloudinit-build'}, {'digest': ''}):
            with self.assertRaises(ValueError):
                existing.managed(dict(config, **changes), 'ubuntu-2404')
        with self.assertRaises(ValueError):
            existing.managed(config, 'ubuntu-2404', 'b'*40)

    def test_linked_clones_and_unknown_state_are_rejected(self):
        existing.validate_clones('pool/base-9000-disk-0@__base__\t-')
        existing.validate_clones('')
        for output in ('pool/base@__base__\tpool/vm-100-disk-0', 'unknown', 'pool/base@snap\t'):
            with self.assertRaises(ValueError):
                existing.validate_clones(output)

    def test_zfs_dependencies_are_checked_for_all_template_volumes(self):
        commands = []
        def read(args):
            commands.append(args)
            if args[0] == 'pvesh':
                if args[2].endswith('/config'):
                    return json.dumps({'template':1, 'name':'test', 'tags':'ppflight-cloudinit','digest':'a'*40,'scsi0':'vpspool:base-9000-disk-0,size=16G','ide2':'vpspool:vm-9000-cloudinit,media=cdrom'})
                if args[2].endswith('/current'):
                    return '{"status":"stopped"}'
                return '{"type":"zfspool","pool":"vpspool"}'
            if 'name,clones' in args:
                return args[-1]+'@__base__\t-'
            return 'volume'
        with patch.object(existing, 'read', side_effect=read), patch('pathlib.Path.glob', return_value=[]):
            self.assertEqual('a'*40, existing.replace_check(9000, 'test', 'pve01'))
        self.assertEqual(2, len([c for c in commands if 'name,clones' in c]))

    def test_local_dir_storage_allows_safe_replacement_and_blocks_linked_clones_and_backing_chains(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            images = root / 'images'
            tpl_dir = images / '9012'
            other_dir = images / '105'
            tpl_dir.mkdir(parents=True)
            other_dir.mkdir(parents=True)
            disk = tpl_dir / 'base-9012-disk-0.raw'
            efi = tpl_dir / 'base-9012-disk-1.qcow2'
            ci = tpl_dir / 'vm-9012-cloudinit.qcow2'
            for p in (disk, efi, ci):
                p.write_bytes(b'placeholder')
            other = other_dir / 'vm-105-disk-0.qcow2'
            other.write_bytes(b'QFI\xfbplaceholder')
            conf_dir = root / 'pve' / 'SG' / 'qemu-server'
            conf_dir.mkdir(parents=True)
            other_conf = conf_dir / '105.conf'
            other_conf.write_text('scsi0: local:105/vm-105-disk-0.qcow2,size=10G\n')

            def make_read(chain_response, snapshots='[{"name":"current"}]', shared=0):
                def _read(args):
                    if args[0] == 'pvesh':
                        if args[2].endswith('/config'):
                            return json.dumps({
                                'template': 1, 'name': 'fedora-45', 'tags': 'ppflight-cloudinit', 'digest': 'a'*40,
                                'scsi0': 'local:9012/base-9012-disk-0.raw,size=10G',
                                'efidisk0': 'local:9012/base-9012-disk-1.qcow2,efitype=4m',
                                'ide2': 'local:9012/vm-9012-cloudinit.qcow2,media=cdrom',
                            })
                        if args[2].endswith('/current'):
                            return '{"status":"stopped"}'
                        if args[2].endswith('/snapshot'):
                            return snapshots
                        return json.dumps({'type': 'dir', 'path': str(root), 'shared': shared})
                    if args[:2] == ['pvesm', 'path']:
                        return str(images / args[2].split(':', 1)[1])
                    if args[:3] == ['qemu-img', 'info', '-U']:
                        return json.dumps(chain_response)
                    raise AssertionError(f'Unexpected command: {args}')
                return _read

            safe_chain = [{'filename': str(other)}]
            with patch.object(existing, 'read', side_effect=make_read(safe_chain)), patch('pathlib.Path.glob', return_value=[other_conf]):
                self.assertEqual('a'*40, existing.replace_check(9012, 'fedora-45', 'SG'))

            # Reject shared dir storage
            with patch.object(existing, 'read', side_effect=make_read(safe_chain, shared=1)), patch('pathlib.Path.glob', return_value=[]):
                with self.assertRaisesRegex(ValueError, 'local storage'):
                    existing.replace_check(9012, 'fedora-45', 'SG')

            # Reject template with snapshots
            with patch.object(existing, 'read', side_effect=make_read(safe_chain, snapshots='[{"name":"snap1"},{"name":"current"}]')), patch('pathlib.Path.glob', return_value=[]):
                with self.assertRaisesRegex(ValueError, 'snapshots'):
                    existing.replace_check(9012, 'fedora-45', 'SG')

            # Reject qcow2 backing chain pointing to template disk
            linked_chain = [{'filename': str(other), 'backing-filename': '../9012/base-9012-disk-0.raw'}]
            with patch.object(existing, 'read', side_effect=make_read(linked_chain)), patch('pathlib.Path.glob', return_value=[other_conf]):
                with self.assertRaisesRegex(ValueError, 'backing-file chain'):
                    existing.replace_check(9012, 'fedora-45', 'SG')

            # Reject Proxmox dir linked-clone reference in another VM's .conf
            other_conf.write_text('scsi0: local:9012/base-9012-disk-0.raw/105/vm-105-disk-0.qcow2,size=10G\n')
            with patch.object(existing, 'read', side_effect=make_read(safe_chain)), patch('pathlib.Path.glob', return_value=[other_conf]):
                with self.assertRaisesRegex(ValueError, 'Another VM references'):
                    existing.replace_check(9012, 'fedora-45', 'SG')


class PreparationTests(unittest.TestCase):
    def test_only_supported_unambiguous_root_partitions_expand(self):
        self.assertEqual('/dev/sda4', prepare.root_partition('/dev/sda2: /boot\n/dev/sda4: /'))
        self.assertEqual('/dev/sda3', prepare.root_partition('btrfsvol:/dev/sda3/root: /\n/dev/sda2: /boot/efi'))
        for output in ('/dev/mapper/root: /', '/dev/sda1: /boot', '/dev/sda2: /\n/dev/sda3: /'):
            with self.assertRaises(ValueError):
                prepare.root_partition(output)

    def test_preparation_failure_keeps_official_source_and_removes_partial_image(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory); source = root/'official.img'; target = root/'prepared.img'; profile = root/'profile.sh'
            source.write_bytes(b'official'); profile.write_text('exit 1')
            def run(args, capture=False, timeout=7200):
                if args[:2] == ['qemu-img', 'info']:
                    return '{"format":"qcow2","virtual-size":1024}'
                if 'vfs-uuid' in args:
                    return '12345678-1234-1234-1234-123456789abc'
                if args[0] == 'guestfish':
                    return '/dev/sda1: /'
                if args[:2] == ['qemu-img', 'create']:
                    target.write_bytes(b'partial')
                    return ''
                raise subprocess.CalledProcessError(1, args)
            with patch.object(prepare, 'run', side_effect=run), patch.object(prepare.shutil, 'disk_usage') as usage:
                usage.return_value.free = 30*1024**3
                with self.assertRaises(subprocess.CalledProcessError):
                    prepare.prepare(source, target, '16G', profile)
            self.assertEqual(b'official', source.read_bytes())
            self.assertFalse(target.exists())
            self.assertFalse(target.with_suffix('.json').exists())

    def test_success_records_actual_prepared_hash_and_guest_report(self):
        self.exercise_preparation(2, 10, 'ovmf')

    def test_equal_size_uefi_image_is_copied_without_resize(self):
        self.exercise_preparation(10, 10, 'ovmf')

    def test_equal_size_legacy_image_is_copied_without_resize(self):
        self.exercise_preparation(10, 10, 'seabios')

    def test_wrong_final_capacity_removes_prepared_image(self):
        self.exercise_preparation(2, 10, 'ovmf', final_gib=16)

    def test_source_larger_than_target_is_rejected_before_writes(self):
        with tempfile.TemporaryDirectory() as directory:
            root=Path(directory); source=root/'official.img'; target=root/'prepared.img'; profile=root/'profile.sh'
            source.write_bytes(b'official'); profile.write_text('exit 0')
            with patch.object(prepare, 'run', return_value=json.dumps({'format':'qcow2','virtual-size':16*1024**3})) as run:
                with self.assertRaisesRegex(ValueError, 'exceeds DISK_SIZE'):
                    prepare.prepare(source, target, '10G', profile, 'ovmf')
            self.assertEqual(1, run.call_count)
            self.assertFalse(target.exists())
            self.assertEqual(b'official',source.read_bytes())

    def exercise_preparation(self, source_gib, target_gib, firmware, final_gib=None):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory); source=root/'official.img'; target=root/'prepared.img'; profile=root/'profile.sh'
            source.write_bytes(b'official'); profile.write_text('exit 0')
            commands=[]
            def run(args, capture=False, timeout=7200):
                commands.append(args)
                if args[:2] == ['qemu-img','info']:
                    size = source_gib if args[-1] == str(source) else (final_gib or target_gib)
                    return json.dumps({'format':'qcow2','virtual-size':size*1024**3})
                if 'vfs-uuid' in args:
                    return '12345678-1234-1234-1234-123456789abc'
                if 'mountpoints' in args:
                    return '/dev/sda1: /\n/dev/sda15: /boot/efi'
                if 'is-file' in args:
                    return 'true'
                if args[:2] in (['qemu-img','create'], ['qemu-img','convert']):
                    target.write_bytes(b'prepared')
                if args[-1] == '/var/lib/ppflight-template/packages.tsv':
                    return 'qemu-guest-agent\t1.0\ncloud-init\t1.0'
                if 'cat' in args:
                    return 'updated_at_utc=2026-09-21T00:00:00Z\nautomatic_upgrades=disabled'
                return ''
            with patch.object(prepare,'run',side_effect=run), patch.object(prepare.shutil,'disk_usage') as usage:
                usage.return_value.free=30*1024**3
                if final_gib is not None:
                    with self.assertRaisesRegex(ValueError, 'Prepared disk size'):
                        prepare.prepare(source,target,f'{target_gib}G',profile,firmware)
                    self.assertFalse(target.exists())
                    self.assertFalse(target.with_suffix('.json').exists())
                    self.assertEqual(b'official',source.read_bytes())
                    return
                prepare.prepare(source,target,f'{target_gib}G',profile,firmware)
            self.assertEqual(source_gib < target_gib, any(c[0]=='virt-resize' for c in commands))
            self.assertEqual(source_gib == target_gib, any(c[:2]==['qemu-img','convert'] for c in commands))
            self.assertEqual(b'official',source.read_bytes())
            self.assertEqual(prepare.file_hash(target),json.loads(target.with_suffix('.json').read_text())['preparedSha256'])
            customize=next(c for c in commands if c[0]=='virt-customize')
            self.assertIn('--run-command',customize)
            self.assertIn('bash /var/tmp/ppflight-prepare-guest.sh',customize)
            self.assertNotIn('--firstboot',customize)

    def test_no_preparation_can_overwrite_existing_file(self):
        with tempfile.TemporaryDirectory() as directory:
            path=Path(directory)/'image'; path.write_bytes(b'keep')
            with self.assertRaises(ValueError):
                prepare.prepare(path,path,'16G',path)
            self.assertEqual(b'keep',path.read_bytes())


class FirmwareTests(unittest.TestCase):
    def test_no_vendor_seed_omits_the_document_instead_of_invalid_empty_yaml(self):
        boot = load('verify-guest-boot')
        for without_vendor in (True, False):
            with tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                vendor = root/'input.yaml'
                vendor.write_text('#cloud-config\npackage_update: false\n')
                with patch.object(boot.subprocess, 'run') as run:
                    boot.create_seed(root, vendor, without_vendor)
                command = run.call_args.args[0]
                self.assertEqual(not without_vendor, 'vendor-data' in command)
                self.assertEqual(not without_vendor, (root/'vendor-data').exists())
                if not without_vendor:
                    self.assertEqual(vendor.read_bytes(), (root/'vendor-data').read_bytes())

    def test_uefi_requires_an_esp_before_creating_any_image(self):
        with tempfile.TemporaryDirectory() as directory:
            root=Path(directory); source=root/'source'; target=root/'target'; profile=root/'profile'
            source.write_bytes(b'original'); profile.write_text('')
            def run(args, capture=False, timeout=7200):
                if args[:2] == ['qemu-img', 'info']:
                    return '{"format":"qcow2","virtual-size":1024}'
                if args[-1] == 'mountpoints': return '/dev/sda1: /'
                raise AssertionError('No write is permitted without an ESP')
            with patch.object(prepare, 'run', side_effect=run), patch.object(prepare.shutil,'disk_usage') as usage:
                usage.return_value.free=30*1024**3
                with self.assertRaisesRegex(ValueError, 'EFI System Partition'):
                    prepare.prepare(source,target,'16G',profile,'ovmf')
            self.assertFalse(target.exists())
            self.assertEqual(b'original',source.read_bytes())

    def test_validation_uses_fresh_unsigned_efi_variables_and_leaves_vendor_firmware_unchanged(self):
        boot=load('verify-guest-boot')
        with tempfile.TemporaryDirectory() as directory:
            root=Path(directory); vendor=root/'vendor'; vendor.mkdir(); work=root/'work'; work.mkdir()
            (vendor/'OVMF_CODE_4M.fd').write_bytes(b'code')
            (vendor/'OVMF_VARS_4M.fd').write_bytes(b'unsigned-vars')
            args=boot.firmware_arguments('ovmf',work,vendor)
            self.assertIn('readonly=on',args[1])
            self.assertIn(str(work/'efi-vars.fd'),args[3])
            (work/'efi-vars.fd').write_bytes(b'changed-by-guest')
            self.assertEqual(b'unsigned-vars',(vendor/'OVMF_VARS_4M.fd').read_bytes())
            self.assertEqual([],boot.firmware_arguments('seabios',work,vendor))
            with self.assertRaises(ValueError): boot.firmware_arguments('unknown',work,vendor)
            (vendor/'OVMF_CODE_4M.fd').unlink()
            with self.assertRaises(ValueError): boot.firmware_arguments('ovmf',work,vendor)

    def test_catalog_has_twelve_uefi_and_two_distinct_legacy_templates(self):
        d=json.loads((ROOT/'catalog/template-catalog.v1.json').read_text())
        actual={i['target']['vmid']:i['target']['firmware'] for i in d['items']}
        self.assertEqual({**dict.fromkeys(range(9000,9010),'ovmf'),9010:'seabios',9011:'seabios',9012:'ovmf',9013:'ovmf'},actual)
        legacy=[i['templateRef'] for i in d['items'] if i['target']['firmware']=='seabios']
        self.assertEqual(['ubuntu-2404-legacy','debian-12-legacy'],legacy)

if __name__ == '__main__':
    unittest.main()
