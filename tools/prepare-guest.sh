#!/usr/bin/env bash
# Runs INSIDE the offline libguestfs appliance chroot, never on the PVE host.
set -Eeuo pipefail
[[ -f /etc/ppflight-offline-build ]] || { echo 'Offline build marker missing' >&2; exit 1; }
root_uuid="$(cat /etc/ppflight-offline-build)"
firmware="$(cat /etc/ppflight-build-firmware)"
[[ "$firmware" == ovmf || "$firmware" == seabios ]] || exit 1
[[ "$root_uuid" =~ ^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$ ]] || { echo 'Invalid guest root UUID' >&2; exit 1; }
install -d -m 0755 /var/lib/ppflight-template
# shellcheck disable=SC1091
source /etc/os-release
case "$ID" in
  ubuntu|debian)
    export DEBIAN_FRONTEND=noninteractive
    apt_opts=(-o Acquire::ForceIPv4=true -o Acquire::Retries=3 -o Acquire::http::Timeout=60 -o Acquire::https::Timeout=60 -o Dpkg::Options::=--force-confold)
    # Keep the official image's source configuration and signature verification.
    apt-get "${apt_opts[@]}" update --error-on=any
    apt-get "${apt_opts[@]}" -y dist-upgrade
    apt-get "${apt_opts[@]}" -y --no-install-recommends install cloud-init qemu-guest-agent openssh-server ca-certificates curl chrony cloud-guest-utils iproute2 iputils-ping dnsutils traceroute net-tools vim-tiny sudo
    # Resizing cloud images can relocate the BIOS boot partition. Reinstall GRUB
    # only onto the disk containing the guest UUID, never the appliance root.
    root_device="$(blkid -U "$root_uuid")"
    disk_name="$(lsblk -n -o PKNAME "$root_device")"
    [[ "$disk_name" =~ ^[sv]d[a-z]+$ ]] || { echo 'Cannot identify guest boot disk' >&2; exit 1; }
    if [[ "$firmware" == ovmf ]]; then
      mountpoint -q /boot/efi || { echo "EFI system partition is not mounted" >&2; exit 1; }
      apt-get "${apt_opts[@]}" -y --no-install-recommends install grub-efi-amd64-bin
      grub-install --target=x86_64-efi --efi-directory=/boot/efi --removable --no-nvram --force
      test -s /boot/efi/EFI/BOOT/BOOTX64.EFI
    else
      grub-install --target=i386-pc "/dev/$disk_name"
    fi
    # Proxmox NoCloud v1 addresses the first NIC as eth0. Select that name at
    # boot, before Ubuntu networkd can bring up a predictable name and prevent
    # cloud-init from renaming the active device.
    install -d /etc/default/grub.d
    # Expanded by update-grub when sourcing the file.
    # shellcheck disable=SC2016
    printf '%s\n' 'GRUB_CMDLINE_LINUX="${GRUB_CMDLINE_LINUX} net.ifnames=0"' > /etc/default/grub.d/99-ppflight-network.cfg
    update-grub
    grep -q "$root_uuid" /boot/grub/grub.cfg
    if grep -Eq 'guestfs_network=|udevtimeout=6000' /boot/grub/grub.cfg; then
      echo 'Appliance arguments leaked into GRUB configuration' >&2
      exit 1
    fi
    dpkg-query -W -f='${Package}\t${Version}\n' > /var/lib/ppflight-template/packages.tsv
    install -d /etc/apt/apt.conf.d
    cat > /etc/apt/apt.conf.d/99zz-ppflight-no-auto-upgrades <<'EOF'
APT::Periodic::Enable "0";
APT::Periodic::Update-Package-Lists "0";
APT::Periodic::Download-Upgradeable-Packages "0";
APT::Periodic::Unattended-Upgrade "0";
Unattended-Upgrade::Automatic-Reboot "false";
EOF
    automatic_units=(apt-daily.timer apt-daily-upgrade.timer apt-daily.service apt-daily-upgrade.service unattended-upgrades.service)
    # Official Ubuntu cloud images include snapd; stop its independent refresh path.
    if command -v snap >/dev/null; then
      automatic_units+=(snapd.service snapd.socket snapd.seeded.service snapd.snap-repair.timer snapd.snap-repair.service)
    fi
    ssh_unit=ssh.service
    time_unit=chrony.service
    apt-get clean
    ;;
  almalinux|rocky|centos|fedora)
    # kernel-install must never inherit the libguestfs appliance /proc/cmdline.
    root_subvol="$(awk '$1 !~ /^#/ && $2 == "/" && $3 == "btrfs" { if (match($4, /subvol=[^,]+/)) print substr($4, RSTART + 7, RLENGTH - 7); exit }' /etc/fstab || true)"
    guest_cmdline="root=UUID=$root_uuid"
    [[ -z "$root_subvol" ]] || guest_cmdline+=" rootflags=subvol=$root_subvol"
    guest_cmdline+=" ro console=tty0 console=ttyS0,115200n8 net.ifnames=0"
    install -d /etc/kernel /etc/dracut.conf.d
    printf '%s\n' "$guest_cmdline" > /etc/kernel/cmdline
    printf 'hostonly="no"\n' > /etc/dracut.conf.d/99-ppflight-generic.conf
    if [[ "$ID" == fedora ]]; then
      dnf_opts=(--setopt=ip_resolve=4 --setopt=timeout=60 --setopt=retries=3 --setopt=skip_if_unavailable=False)
    else
      dnf_opts=(--setopt=ip_resolve=4 --setopt=timeout=60 --setopt=retries=3 --setopt='*.skip_if_unavailable=False')
    fi
    dnf "${dnf_opts[@]}" -y --refresh upgrade
    dnf "${dnf_opts[@]}" -y install cloud-init qemu-guest-agent openssh-server ca-certificates chrony cloud-utils-growpart iproute iputils bind-utils traceroute net-tools vim-minimal sudo policycoreutils hostname
    command -v tc >/dev/null || dnf "${dnf_opts[@]}" -y install iproute-tc
    command -v curl >/dev/null || dnf "${dnf_opts[@]}" -y install curl
    # CentOS Stream 9 cloud-init ships chrony.conf.rhel.tmpl without a centos alias;
    # provide the matching distro template so cloud-init's ntp module renders cleanly.
    if [[ -f /etc/cloud/templates/chrony.conf.rhel.tmpl && ! -f "/etc/cloud/templates/chrony.conf.${ID}.tmpl" ]]; then
      install -m 0644 /etc/cloud/templates/chrony.conf.rhel.tmpl "/etc/cloud/templates/chrony.conf.${ID}.tmpl"
    fi
    # Fedora 45 cloud-init cc_ntp reloads "chrony" while the package ships chronyd.service,
    # and cloud-init-local calls hostnamectl before dbus.socket is listening.
    if [[ "$ID" == fedora ]]; then
      if [[ -f /usr/lib/systemd/system/chronyd.service && ! -e /usr/lib/systemd/system/chrony.service && ! -e /etc/systemd/system/chrony.service ]]; then
        ln -s /usr/lib/systemd/system/chronyd.service /etc/systemd/system/chrony.service
      fi
      install -d -m 0755 /etc/systemd/system/cloud-init-local.service.d
      cat > /etc/systemd/system/cloud-init-local.service.d/10-ppflight-dbus.conf <<'EOF'
[Unit]
Wants=dbus.socket
After=dbus.socket
EOF
    fi
    rpm -qa --qf '%{NAME}\t%{VERSION}-%{RELEASE}.%{ARCH}\n' | sort > /var/lib/ppflight-template/packages.tsv
    install -d /etc/dnf
    cat > /etc/dnf/automatic.conf <<'EOF'
[commands]
download_updates = no
apply_updates = no
reboot = never
EOF
    automatic_units=(dnf-automatic.timer dnf-automatic.service dnf-automatic-download.timer dnf-automatic-download.service dnf-automatic-install.timer dnf-automatic-install.service dnf-automatic-notifyonly.timer dnf-automatic-notifyonly.service dnf5-automatic.timer dnf5-automatic.service yum-cron.service)
    ssh_unit=sshd.service
    time_unit=chronyd.service
    # Keep initramfs independent of the appliance's detected hardware and root.
    dracut --regenerate-all --force --no-hostonly
    for entry in /boot/loader/entries/*.conf; do
      [[ -f "$entry" ]] || continue
      sed -i "s|^options .*|options $guest_cmdline|" "$entry"
      grep -q "^options root=UUID=$root_uuid " "$entry"
      if grep -Eq 'guestfs_network=|udevtimeout=6000|cgroup_disable=memory|selinux=0' "$entry"; then
        echo 'Appliance kernel arguments leaked into guest boot entry' >&2
        exit 1
      fi
    done
    # PPFlight uses QGA to execute root administration (network/timezone).
    # Confine the exception to this trusted management service, not the VM.
    install -d /etc/systemd/system/qemu-guest-agent.service.d
    cat > /etc/systemd/system/qemu-guest-agent.service.d/10-ppflight-management.conf <<'EOF'
[Service]
SELinuxContext=system_u:system_r:unconfined_service_t:s0
EOF
    # Permit only the declared QGA executable as this service entrypoint.
    cat > /var/lib/ppflight-template/qga-management.cil <<'EOF'
(allow unconfined_service_t virt_qemu_ga_exec_t (file (entrypoint)))
EOF
    semodule -n -i /var/lib/ppflight-template/qga-management.cil
    dnf clean all
    ;;
  alpine)
    apk update
    apk upgrade --available
    apk add --no-cache bash python3 tzdata cloud-init cloud-init-openrc qemu-guest-agent qemu-guest-agent-openrc openssh-server ca-certificates curl chrony chrony-openrc cloud-utils-growpart e2fsprogs-extra ifupdown-ng iproute2 iproute2-tc iputils bind-tools traceroute net-tools vim sudo eudev eudev-openrc
    # Ensure tcp_bbr and sch_fq kernel modules are present in the installed kernel.
    find /lib/modules -name 'tcp_bbr.ko*' | grep -q . || { echo 'Alpine kernel missing tcp_bbr module' >&2; exit 1; }
    find /lib/modules -name 'sch_fq.ko*' | grep -q . || { echo 'Alpine kernel missing sch_fq module' >&2; exit 1; }
    # Switch sysinit from mdev to eudev if eudev was installed so udevadm works cleanly.
    if [[ -x /etc/init.d/udev ]]; then
      rc-update del mdev sysinit 2>/dev/null || true
      rc-update add udev sysinit
      rc-update add udev-trigger sysinit
      rc-update add udev-settle sysinit
    fi
    # Ensure GRUB passes net.ifnames=0 so Proxmox NoCloud eth0 matches deterministically.
    [[ -f /etc/default/grub ]] || { echo 'Alpine /etc/default/grub missing' >&2; exit 1; }
    if ! grep -q 'net.ifnames=0' /etc/default/grub; then
      printf '\nGRUB_CMDLINE_LINUX="${GRUB_CMDLINE_LINUX:-} net.ifnames=0"\n' >> /etc/default/grub
    fi
    grub-mkconfig -o /boot/grub/grub.cfg
    grep -q "$root_uuid" /boot/grub/grub.cfg
    if grep -Eq 'guestfs_network=|udevtimeout=6000' /boot/grub/grub.cfg; then
      echo 'Appliance arguments leaked into Alpine GRUB configuration' >&2
      exit 1
    fi
    # Ensure modules and sysctl run before cloud-init-local brings up eth0,
    # and keep /etc/network/interfaces.d/* sourced after cloud-init renders ENI.
    install -d -m 0755 /etc/conf.d /usr/local/lib /etc/network/interfaces.d /var/lib/cloud/scripts/per-boot
    # Alpine ships write-ssh-key-fingerprints in /usr/libexec/cloud-init while
    # cloud-init's keys_to_console module looks in /usr/lib/cloud-init.
    if [[ -x /usr/libexec/cloud-init/write-ssh-key-fingerprints && ! -e /usr/lib/cloud-init/write-ssh-key-fingerprints ]]; then
      install -d -m 0755 /usr/lib/cloud-init
      ln -s /usr/libexec/cloud-init/write-ssh-key-fingerprints /usr/lib/cloud-init/write-ssh-key-fingerprints
    fi
    if [[ ! -f /etc/conf.d/cloud-init-local ]] || ! grep -q 'modules.*sysctl' /etc/conf.d/cloud-init-local; then
      printf 'rc_after="${rc_after:-} modules sysctl"\n' >> /etc/conf.d/cloud-init-local
    fi
    cat > /var/lib/cloud/scripts/per-boot/ppflight-interfaces-include <<'EOF'
#!/bin/sh
if [ -f /etc/network/interfaces ] && ! grep -Eq '^[[:space:]]*(source[[:space:]]+/etc/network/interfaces\.d/\*|source-directory[[:space:]]+/etc/network/interfaces\.d/?)[[:space:]]*(#.*)?$' /etc/network/interfaces; then
  printf '\nsource /etc/network/interfaces.d/*\n' >> /etc/network/interfaces
fi
EOF
    chmod 0755 /var/lib/cloud/scripts/per-boot/ppflight-interfaces-include
    apk info -v | sed -E 's/^(.*)-([0-9][^-]*-r[0-9]+)$/\1\t\2/' | sort > /var/lib/ppflight-template/packages.tsv
    rm -rf /var/cache/apk/*
    ;;
  *) echo "Unsupported guest distribution: $ID" >&2; exit 1 ;;
esac
python3 /var/tmp/ppflight-configure-qga.py
install -d -m 0755 /etc/ssh/sshd_config.d
if ! grep -Eq '^[[:space:]]*Include[[:space:]]+/etc/ssh/sshd_config.d/\*\.conf' /etc/ssh/sshd_config; then
  sed -i '1i Include /etc/ssh/sshd_config.d/*.conf' /etc/ssh/sshd_config
fi
if [[ "$ID" == alpine ]]; then
  rc-update add modules boot
  rc-update add sysctl boot
  rc-update add sshd default
  rc-update add chronyd default
  rc-update add qemu-guest-agent default
  rc-update add networking default
  [[ -x /etc/init.d/qemu-guest-agent && -x /etc/init.d/sshd && -x /etc/init.d/chronyd ]]
else
  # --root avoids talking to the appliance's init system.
  systemctl --root=/ mask "${automatic_units[@]}"
  systemctl --root=/ enable "$ssh_unit" "$time_unit"
  # QGA is activated by its virtio device (often a static unit).
  [[ -f /usr/lib/systemd/system/qemu-guest-agent.service || -f /lib/systemd/system/qemu-guest-agent.service ]]
  for unit in "${automatic_units[@]}"; do
    [[ "$(readlink "/etc/systemd/system/$unit")" == /dev/null ]]
  done
fi
for program in cloud-init qemu-ga sshd curl chronyd growpart ip ping tc; do command -v "$program" >/dev/null; done
# Do not ship shared SSH host keys, instance state, machine identity or seed files.
cloud-init clean --logs --seed
# systemd loads these before the first NIC activation. The per-instance hook
# later adds the RAM-dependent buffers to the same sysctl file.
install -d -m 0755 /etc/modules-load.d /etc/sysctl.d
printf '%s\n' tcp_bbr sch_fq > /etc/modules-load.d/ppflight-tcp-bbr.conf
printf '%s\n' net.core.default_qdisc=fq net.ipv4.tcp_congestion_control=bbr > /etc/sysctl.d/zz-ppflight-tcp.conf
# Ubuntu's dracut initrd can activate VirtIO before switching to the root
# filesystem. Include the same early settings there, also on kernel upgrades.
if [[ "$ID" == ubuntu && -x /usr/bin/dracut ]]; then
  install -d -m 0755 /etc/dracut.conf.d
  printf '%s\n' 'add_drivers+=" sch_fq tcp_bbr "' \
    'install_items+=" /etc/modules-load.d/ppflight-tcp-bbr.conf /etc/sysctl.d/zz-ppflight-tcp.conf "' \
    > /etc/dracut.conf.d/90-ppflight-fq.conf
  for initrd in /boot/initrd.img-*; do
    [[ -f "$initrd" ]] || continue
    dracut --force --no-hostonly "$initrd" "${initrd#/boot/initrd.img-}"
  done
fi
# Baked per-instance hook also works when the panel replaces cicustom vendor-data
# with its own network snippet. Do not size buffers using the build appliance RAM.
install -D -m 0755 /var/tmp/ppflight-guest-tcp-tune.py /usr/local/sbin/ppflight-tcp-tune
install -d -m 0755 /var/lib/cloud/scripts/per-instance
printf '#!/bin/sh\nexec /usr/local/sbin/ppflight-tcp-tune\n' > /var/lib/cloud/scripts/per-instance/ppflight-tcp-tune
chmod 0755 /var/lib/cloud/scripts/per-instance/ppflight-tcp-tune
rm -f /etc/ssh/ssh_host_* /var/lib/dbus/machine-id /var/lib/systemd/random-seed
[[ ! -e /etc/machine-id ]] || truncate -s 0 /etc/machine-id
passwd -l root
rm -f /root/.ssh/authorized_keys
# Record what was actually installed, separately from the original source checksum.
printf 'updated_at_utc=%s\nos=%s\nversion=%s\nupdates=official-repositories\nautomatic_upgrades=disabled\nautomatic_reboot=disabled\n' "$(date -u '+%FT%TZ')" "$ID" "$VERSION_ID" > /var/lib/ppflight-template/build-info
printf 'tcp_tuning=first-instance-detected-ram-300mbps-200ms\n' >> /var/lib/ppflight-template/build-info
rm -f /etc/ppflight-offline-build /etc/ppflight-build-firmware
# Debian's appliance may not ship the SELinux relabel feature. Use the guest's
# own current policy and setfiles, and fail rather than defer to a reboot.
if [[ "$ID" == almalinux || "$ID" == rocky || "$ID" == centos || "$ID" == fedora ]]; then
  rm -f /.autorelabel
  setfiles -F -e /proc -e /sys -e /dev -e /run /etc/selinux/targeted/contexts/files/file_contexts /
  matchpathcon -V /usr/lib64/ld-linux-x86-64.so.2 "$(readlink -f /usr/sbin/sshd)" "$(readlink -f /usr/bin/qemu-ga)"
fi
