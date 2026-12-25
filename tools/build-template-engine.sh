#!/usr/bin/env bash
set -Eeuo pipefail

readonly SCRIPT_VERSION="3.4.0"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)" || exit 1
readonly SCRIPT_DIR
CATALOG_HELPER="$SCRIPT_DIR/tools/ppflight-template-bootstrap.py"
readonly CATALOG_HELPER

# All settings can be overridden as environment variables or in CONFIG_FILE.
IMAGE_STORAGE="${IMAGE_STORAGE:-}"
FILE_STORAGE="${FILE_STORAGE:-local}"
BRIDGE="${BRIDGE:-vmbr0}"
VLAN_TAG="${VLAN_TAG:-}"
CACHE_DIR="${CACHE_DIR:-}"
DISK_SIZE="${DISK_SIZE:-10G}"
MEMORY_MB="${MEMORY_MB:-2048}"
CORES="${CORES:-2}"
CPU_TYPE="${CPU_TYPE:-host}"
BALLOON="${BALLOON:-0}"
FIREWALL="${FIREWALL:-1}"
DISK_SSD="${DISK_SSD:-1}"
DNS_SERVERS="${DNS_SERVERS-1.1.1.1 8.8.8.8}"
TIMEZONE="${TIMEZONE:-UTC}"
ALLOW_ROOT_PASSWORD_SSH="${ALLOW_ROOT_PASSWORD_SSH:-1}"
ENABLE_QOS="${ENABLE_QOS:-1}"
REPLACE_EXISTING="${REPLACE_EXISTING:-0}"
FORCE_REPLACE_UNMANAGED="${FORCE_REPLACE_UNMANAGED:-0}"
CLEANUP_FAILED_VM="${CLEANUP_FAILED_VM:-1}"
ONLY_TEMPLATES="${ONLY_TEMPLATES:-all}"
BACKUP_STORAGE="${BACKUP_STORAGE:-}"
EXPECTED_CATALOG_REVISION="${EXPECTED_CATALOG_REVISION:-}"
EXPECTED_CATALOG_SHA256="${EXPECTED_CATALOG_SHA256:-}"

QOS_MBPS_RD="${QOS_MBPS_RD:-200}"
QOS_MBPS_WR="${QOS_MBPS_WR:-150}"
QOS_MBPS_RD_MAX="${QOS_MBPS_RD_MAX:-350}"
QOS_MBPS_WR_MAX="${QOS_MBPS_WR_MAX:-300}"
QOS_IOPS_RD="${QOS_IOPS_RD:-5000}"
QOS_IOPS_WR="${QOS_IOPS_WR:-3500}"
QOS_IOPS_RD_MAX="${QOS_IOPS_RD_MAX:-8000}"
QOS_IOPS_WR_MAX="${QOS_IOPS_WR_MAX:-6000}"
QOS_IOPS_RD_MAX_LENGTH="${QOS_IOPS_RD_MAX_LENGTH:-30}"
QOS_IOPS_WR_MAX_LENGTH="${QOS_IOPS_WR_MAX_LENGTH:-30}"

CURRENT_VMID=""
CURRENT_NAME=""
DEBIAN_SNIPPET=""
RHEL_SNIPPET=""
ALPINE_SNIPPET=""
CREATED_VMIDS=()
SELECTED_ROWS=()
PREPARED_DIR=""
declare -A REPLACEMENT_DIGESTS=()
declare -A PREPARED_HASHES=()
TEMPLATE_ROWS=()
CATALOG_REVISION=""
CATALOG_SHA256=""

log() {
  printf '[%s] %s\n' "$(date '+%F %T')" "$*"
}

die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

usage() {
  cat <<'EOF'
Build fourteen Proxmox Cloud-Init templates from official cloud images.

Usage:
  sudo bash build-cloud-templates.sh [options]

Options:
  --config FILE       Source configuration overrides from FILE.
  --image-storage ID  PVE storage for final template disks.
  --file-storage ID   File storage already allowing iso and snippets.
  --backup-storage ID Back up every newly created template to this PVE storage.
  --no-backup         Explicitly skip template backups (the compatibility default).
  --cache-dir PATH    Override the cloud-image download cache path.
  --bridge NAME       PVE bridge used by template net0.
  --vlan-id ID        VLAN tag 1-4094; 0 means untagged.
  --replace           Replace existing project-managed templates.
  --only LIST         Comma-separated VMIDs or names (default: all).
  --no-qos            Do not add disk bandwidth/IOPS limits.
  --expected-catalog-revision REV
  --expected-catalog-sha256 SHA256
                      Refuse execution if the bundled catalog differs from a
                      previously confirmed Agent plan.
  --help              Show this help.

Examples:
  sudo bash build-cloud-templates.sh --image-storage local-zfs
  sudo bash build-cloud-templates.sh --image-storage raid-zfs --file-storage local
  sudo bash build-cloud-templates.sh --image-storage raid-zfs --replace
  sudo IMAGE_STORAGE=nvme-zfs bash build-cloud-templates.sh --only 9000,9001
EOF
}

parse_args() {
  while (($#)); do
    case "$1" in
      --config)
        (($# >= 2)) || die "--config requires a file"
        CONFIG_FILE="$2"
        shift 2
        ;;
      --replace)
        REPLACE_EXISTING=1
        shift
        ;;
      --force-replace-unmanaged)
        FORCE_REPLACE_UNMANAGED=1
        shift
        ;;
      --image-storage)
        (($# >= 2)) || die "--image-storage requires a PVE storage ID"
        IMAGE_STORAGE="$2"
        shift 2
        ;;
      --file-storage)
        (($# >= 2)) || die "--file-storage requires a PVE storage ID"
        FILE_STORAGE="$2"
        shift 2
        ;;
      --backup-storage)
        (($# >= 2)) || die "--backup-storage requires a PVE storage ID"
        BACKUP_STORAGE="$2"
        shift 2
        ;;
      --no-backup)
        BACKUP_STORAGE=""
        shift
        ;;
      --cache-dir)
        (($# >= 2)) || die "--cache-dir requires an absolute path"
        CACHE_DIR="$2"
        shift 2
        ;;
      --bridge)
        (($# >= 2)) || die "--bridge requires a bridge name"
        BRIDGE="$2"
        shift 2
        ;;
      --vlan-id)
        (($# >= 2)) || die "--vlan-id requires an ID"
        VLAN_TAG="$2"
        [[ "$VLAN_TAG" != 0 ]] || VLAN_TAG=""
        shift 2
        ;;
      --only)
        (($# >= 2)) || die "--only requires a list"
        ONLY_TEMPLATES="$2"
        shift 2
        ;;
      --no-qos)
        ENABLE_QOS=0
        shift
        ;;
      --expected-catalog-revision)
        (($# >= 2)) || die "--expected-catalog-revision requires a value"
        EXPECTED_CATALOG_REVISION="$2"
        shift 2
        ;;
      --expected-catalog-sha256)
        (($# >= 2)) || die "--expected-catalog-sha256 requires a value"
        EXPECTED_CATALOG_SHA256="$2"
        shift 2
        ;;
      --help|-h)
        usage
        exit 0
        ;;
      *) die "unknown option: $1" ;;
    esac
  done
}

find_config_arg() {
  local args=("$@") index
  for ((index=0; index<${#args[@]}; index++)); do
    if [[ "${args[$index]}" == "--config" ]]; then
      ((index + 1 < ${#args[@]})) || die "--config requires a file"
      CONFIG_FILE="${args[$((index + 1))]}"
      return
    fi
  done
}

load_config() {
  if [[ -n "${CONFIG_FILE:-}" ]]; then
    [[ -r "$CONFIG_FILE" ]] || die "cannot read config: $CONFIG_FILE"
    # shellcheck disable=SC1090
    source "$CONFIG_FILE"
  fi
}

on_exit() {
  local rc=$?
  trap - EXIT
  if [[ -n "$CURRENT_VMID" && "$CLEANUP_FAILED_VM" == "1" ]]; then
    if qm status "$CURRENT_VMID" >/dev/null 2>&1 &&
       qm config "$CURRENT_VMID" | grep -qx "name: $CURRENT_NAME" &&
       qm config "$CURRENT_VMID" | grep -Eq '^tags: .*ppflight-cloudinit-build([;,]|$)'; then
      log "Cleaning incomplete project VMID $CURRENT_VMID"
      qm destroy "$CURRENT_VMID" --purge 1 --destroy-unreferenced-disks 1 || true
    fi
  fi
  if [[ -n "$PREPARED_DIR" && -d "$PREPARED_DIR" ]]; then
    local diagnostic
    for diagnostic in "$PREPARED_DIR"/*/*.boot-error.log; do
      [[ ! -f "$diagnostic" ]] || install -m 0600 "$diagnostic" "$CACHE_DIR/$(basename -- "$diagnostic")"
    done
    rm -rf -- "$PREPARED_DIR"
  fi
  if ((rc != 0)); then
    printf 'Build failed with exit code %s.\n' "$rc" >&2
  fi
  exit "$rc"
}
trap on_exit EXIT

require_command() {
  command -v "$1" >/dev/null 2>&1 || die "required command not found: $1"
}

load_template_catalog() {
  local rows metadata_before metadata_after
  [[ -r "$CATALOG_HELPER" ]] || die "bundled catalog helper not found: $CATALOG_HELPER"
  require_command python3
  metadata_before="$(/usr/bin/python3 -I "$CATALOG_HELPER" catalog-metadata)" || die "bundled template catalog validation failed"
  rows="$(/usr/bin/python3 -I "$CATALOG_HELPER" catalog-rows)" || die "bundled template catalog validation failed"
  metadata_after="$(/usr/bin/python3 -I "$CATALOG_HELPER" catalog-metadata)" || die "bundled template catalog validation failed"
  [[ "$metadata_before" == "$metadata_after" ]] || die "bundled template catalog changed while it was being loaded"
  IFS='|' read -r CATALOG_REVISION CATALOG_SHA256 <<< "$metadata_after"
  [[ "$CATALOG_REVISION" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}\.[1-9][0-9]*$ ]] || die "bundled catalog returned an invalid revision"
  [[ "$CATALOG_SHA256" =~ ^[0-9a-f]{64}$ ]] || die "bundled catalog returned an invalid SHA-256"
  [[ -n "$rows" ]] || die "bundled template catalog is empty"
  mapfile -t TEMPLATE_ROWS <<< "$rows"

  if [[ -n "$EXPECTED_CATALOG_REVISION" || -n "$EXPECTED_CATALOG_SHA256" ]]; then
    [[ -n "$EXPECTED_CATALOG_REVISION" && -n "$EXPECTED_CATALOG_SHA256" ]] ||
      die "both expected catalog revision and SHA-256 are required"
    [[ "$EXPECTED_CATALOG_REVISION" == "$CATALOG_REVISION" && "$EXPECTED_CATALOG_SHA256" == "$CATALOG_SHA256" ]] ||
      die "bundled catalog differs from the confirmed plan"
  fi
}

validate_integer() {
  local name="$1" value="$2"
  [[ "$value" =~ ^[0-9]+$ ]] || die "$name must be a non-negative integer"
}

storage_is_active() {
  pvesm status 2>/dev/null | awk -v id="$1" 'NR > 1 && $1 == id && $3 == "active" { found=1 } END { exit !found }'
}

storage_value() {
  local storage="$1" key="$2"
  pvesh get "/storage/$storage" --output-format json | perl -MJSON::PP -e '
    my $key = shift @ARGV;
    local $/;
    my $data = JSON::PP::decode_json(<STDIN>);
    exit 0 if !exists $data->{$key} || !defined $data->{$key};
    my $value = $data->{$key};
    if (ref($value) eq "ARRAY") {
      print join(",", @{$value});
    } elsif (!ref($value)) {
      print $value;
    }
  ' "$key"
}

storage_content() {
  storage_value "$1" content
}

resolve_storage_content_dir() {
  local storage="$1" content_type="$2" probe_name="$3" resolved
  resolved="$(pvesm path "$storage:$content_type/$probe_name")" ||
    die "cannot resolve $content_type path on storage $storage"
  [[ -n "$resolved" && "$resolved" == /* && "$resolved" != *$'\n'* ]] ||
    die "storage $storage returned an unsafe $content_type path"
  dirname -- "$resolved"
}

storage_descriptor() {
  local storage="$1" type path pool vgname thinpool
  type="$(storage_value "$storage" type)"
  path="$(storage_value "$storage" path)"
  pool="$(storage_value "$storage" pool)"
  vgname="$(storage_value "$storage" vgname)"
  thinpool="$(storage_value "$storage" thinpool)"

  case "$type" in
    dir|nfs|cifs)
      printf 'type=%s path=%s' "$type" "${path:-unknown}"
      ;;
    zfspool)
      printf 'type=zfspool pool=%s' "${pool:-unknown}"
      ;;
    lvmthin)
      printf 'type=lvmthin vg=%s thinpool=%s' "${vgname:-unknown}" "${thinpool:-unknown}"
      ;;
    rbd)
      printf 'type=rbd pool=%s' "${pool:-unknown}"
      ;;
    *)
      printf 'type=%s' "${type:-unknown}"
      ;;
  esac
}

show_storage_layout() {
  local snippet_dir="$1" mount_info free_space
  mount_info="$(findmnt -T "$CACHE_DIR" -n -o SOURCE,FSTYPE,TARGET 2>/dev/null || true)"
  free_space="$(df -hP "$CACHE_DIR" | awk 'NR == 2 {print $4 " available on " $6}')"

  log "Resolved download cache: $CACHE_DIR"
  log "Download filesystem: ${mount_info:-unable to resolve}; ${free_space:-free space unknown}"
  log "Cloud-Init snippets: storage=$FILE_STORAGE path=$snippet_dir"
  log "Final OS and Cloud-Init disks: $IMAGE_STORAGE ($(storage_descriptor "$IMAGE_STORAGE"))"
}

select_templates() {
  local row vmid name token matched aliases
  if [[ "$ONLY_TEMPLATES" == "all" || -z "$ONLY_TEMPLATES" ]]; then
    SELECTED_ROWS=("${TEMPLATE_ROWS[@]}")
    return
  fi

  IFS=',' read -r -a requested <<< "$ONLY_TEMPLATES"
  for token in "${requested[@]}"; do
    [[ "$token" =~ ^[A-Za-z0-9._-]+$ ]] || die "unsafe template selector: $token"
    matched=0
    for row in "${TEMPLATE_ROWS[@]}"; do
      IFS='|' read -r vmid name _ _ _ _ _ _ _ _ _ _ _ aliases _ <<< "$row"
      if [[ "$token" == "$vmid" || "$token" == "$name" || ",$aliases," == *",$token,"* ]]; then
        if [[ " ${SELECTED_ROWS[*]} " != *" $row "* ]]; then SELECTED_ROWS+=("$row"); fi
        matched=1
        break
      fi
    done
    ((matched == 1)) || die "unknown template in --only: $token"
  done
}

preflight() {
  [[ ${EUID:-$(id -u)} -eq 0 ]] || die "run this script as root on a Proxmox VE node"
  for cmd in qm pvesm pvesh pveversion qemu-img curl sha256sum sha512sum awk grep sed stat ip findmnt df dirname flock perl python3; do
    require_command "$cmd"
  done
  perl -MJSON::PP -e 'exit 0' >/dev/null 2>&1 || die "required Perl module not found: JSON::PP"
  [[ -d /etc/pve ]] || die "/etc/pve not found; this does not look like a Proxmox VE node"
  [[ -n "$IMAGE_STORAGE" ]] || die "final disk storage is required; use --image-storage <PVE-storage-ID>"
  [[ "$IMAGE_STORAGE" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]] || die "invalid image storage ID"
  [[ "$FILE_STORAGE" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]] || die "invalid file storage ID"
  [[ -z "$BACKUP_STORAGE" || "$BACKUP_STORAGE" =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]] || die "invalid backup storage ID"
  storage_is_active "$IMAGE_STORAGE" || die "image storage is not active: $IMAGE_STORAGE"
  storage_is_active "$FILE_STORAGE" || die "file storage is not active: $FILE_STORAGE"
  [[ ",$(storage_content "$IMAGE_STORAGE")," == *",images,"* ]] || die "$IMAGE_STORAGE does not allow VM images"
  [[ ",$(storage_content "$FILE_STORAGE")," == *",iso,"* ]] || die "$FILE_STORAGE does not allow ISO image downloads"
  [[ ",$(storage_content "$FILE_STORAGE")," == *",snippets,"* ]] || die "$FILE_STORAGE does not allow Cloud-Init snippets"
  if [[ -n "$BACKUP_STORAGE" ]]; then
    require_command vzdump
    storage_is_active "$BACKUP_STORAGE" || die "backup storage is not active: $BACKUP_STORAGE"
    [[ ",$(storage_content "$BACKUP_STORAGE")," == *",backup,"* ]] || die "$BACKUP_STORAGE does not allow backups"
  fi
  python3 "$SCRIPT_DIR/tools/template-network.py" validate --bridge "$BRIDGE" --vlan "$VLAN_TAG" || die "bridge/VLAN validation failed"

  for pair in MEMORY_MB:"$MEMORY_MB" CORES:"$CORES" BALLOON:"$BALLOON" FIREWALL:"$FIREWALL" DISK_SSD:"$DISK_SSD"; do
    validate_integer "${pair%%:*}" "${pair#*:}"
  done
  [[ "$DISK_SIZE" =~ ^[0-9]+[KMGT]$ ]] || die "DISK_SIZE must look like 10G"
  [[ -z "$CACHE_DIR" || "$CACHE_DIR" == /* ]] || die "CACHE_DIR must be an absolute path"
  [[ "$ALLOW_ROOT_PASSWORD_SSH" == "0" || "$ALLOW_ROOT_PASSWORD_SSH" == "1" ]] || die "ALLOW_ROOT_PASSWORD_SSH must be 0 or 1"
  [[ "$DISK_SSD" == "0" || "$DISK_SSD" == "1" ]] || die "DISK_SSD must be 0 or 1"
  [[ "$ENABLE_QOS" == "0" || "$ENABLE_QOS" == "1" ]] || die "ENABLE_QOS must be 0 or 1"
  [[ "$REPLACE_EXISTING" == "0" || "$REPLACE_EXISTING" == "1" ]] || die "REPLACE_EXISTING must be 0 or 1"
  [[ "$FORCE_REPLACE_UNMANAGED" == "0" || "$FORCE_REPLACE_UNMANAGED" == "1" ]] || die "FORCE_REPLACE_UNMANAGED must be 0 or 1"
  [[ "$CLEANUP_FAILED_VM" == "0" || "$CLEANUP_FAILED_VM" == "1" ]] || die "CLEANUP_FAILED_VM must be 0 or 1"
  [[ "$FORCE_REPLACE_UNMANAGED" == "0" ]] || die "Unmanaged templates cannot be replaced automatically"

  if [[ "$ENABLE_QOS" == "1" ]]; then
    local help field
    help="$(qm help set --verbose 2>&1)"
    for field in mbps_rd mbps_wr mbps_rd_max mbps_wr_max iops_rd iops_wr iops_rd_max iops_wr_max iops_rd_max_length iops_wr_max_length; do
      grep -q "$field" <<< "$help" || die "this PVE version does not expose disk field: $field (use --no-qos or upgrade PVE)"
    done
    for pair in \
      QOS_MBPS_RD:"$QOS_MBPS_RD" QOS_MBPS_WR:"$QOS_MBPS_WR" \
      QOS_MBPS_RD_MAX:"$QOS_MBPS_RD_MAX" QOS_MBPS_WR_MAX:"$QOS_MBPS_WR_MAX" \
      QOS_IOPS_RD:"$QOS_IOPS_RD" QOS_IOPS_WR:"$QOS_IOPS_WR" \
      QOS_IOPS_RD_MAX:"$QOS_IOPS_RD_MAX" QOS_IOPS_WR_MAX:"$QOS_IOPS_WR_MAX" \
      QOS_IOPS_RD_MAX_LENGTH:"$QOS_IOPS_RD_MAX_LENGTH" QOS_IOPS_WR_MAX_LENGTH:"$QOS_IOPS_WR_MAX_LENGTH"; do
      validate_integer "${pair%%:*}" "${pair#*:}"
    done
    ((QOS_MBPS_RD_MAX >= QOS_MBPS_RD)) || die "read burst must be >= sustained read"
    ((QOS_MBPS_WR_MAX >= QOS_MBPS_WR)) || die "write burst must be >= sustained write"
    ((QOS_IOPS_RD_MAX >= QOS_IOPS_RD)) || die "read IOPS burst must be >= sustained read IOPS"
    ((QOS_IOPS_WR_MAX >= QOS_IOPS_WR)) || die "write IOPS burst must be >= sustained write IOPS"
  fi

  log "PVE: $(pveversion)"
  log "Selected final disk storage: $IMAGE_STORAGE; file storage: $FILE_STORAGE; bridge: $BRIDGE"
}

write_snippets() {
  local snippet_dir permit_root password_auth
  local debian_tmp rhel_tmp alpine_tmp debian_hash rhel_hash alpine_hash
  snippet_dir="$(resolve_storage_content_dir "$FILE_STORAGE" snippets ppflight-cloudinit-probe.yaml)"
  install -d -m 0755 "$snippet_dir"

  if [[ "$ALLOW_ROOT_PASSWORD_SSH" == "1" ]]; then
    permit_root=yes
    password_auth=yes
  else
    permit_root=prohibit-password
    password_auth=no
  fi

  debian_tmp="$snippet_dir/.ppflight-debian-$$.tmp"
  rhel_tmp="$snippet_dir/.ppflight-rhel-$$.tmp"
  alpine_tmp="$snippet_dir/.ppflight-alpine-$$.tmp"
  rm -f -- "$debian_tmp" "$rhel_tmp" "$alpine_tmp"

  cat > "$debian_tmp" <<YAML
#cloud-config
disable_root: false
ssh_pwauth: $([[ "$ALLOW_ROOT_PASSWORD_SSH" == "1" ]] && echo true || echo false)
ssh_deletekeys: true
ssh_genkeytypes: [rsa, ecdsa, ed25519]
timezone: $TIMEZONE
ntp:
  enabled: true
growpart:
  mode: auto
  devices: ['/']
  ignore_growroot_disabled: false
resize_rootfs: true
apt:
  preserve_sources_list: true
package_update: false
package_upgrade: false
package_reboot_if_required: false
bootcmd:
  - [systemctl, mask, apt-daily.timer, apt-daily-upgrade.timer, apt-daily.service, apt-daily-upgrade.service, unattended-upgrades.service]
  - [sh, -c, "systemctl stop apt-daily.timer apt-daily-upgrade.timer apt-daily.service apt-daily-upgrade.service unattended-upgrades.service 2>/dev/null || true"]
write_files:
  - path: /etc/apt/apt.conf.d/99zz-ppflight-no-auto-upgrades
    owner: root:root
    permissions: '0644'
    content: |
      APT::Periodic::Enable "0";
      APT::Periodic::Update-Package-Lists "0";
      APT::Periodic::Download-Upgradeable-Packages "0";
      APT::Periodic::Unattended-Upgrade "0";
      Unattended-Upgrade::Automatic-Reboot "false";
  - path: /etc/ssh/sshd_config.d/00-ppflight-cloud.conf
    owner: root:root
    permissions: '0644'
    content: |
      PermitRootLogin $permit_root
      PasswordAuthentication $password_auth
      KbdInteractiveAuthentication no
      PermitEmptyPasswords no
  - path: /etc/sysctl.d/99-ppflight-cloud.conf
    owner: root:root
    permissions: '0644'
    content: |
      kernel.dmesg_restrict=1
runcmd:
  - [sysctl, --system]
  - [systemctl, enable, --now, chrony]
  - [systemctl, enable, --now, ssh]
  - [systemctl, restart, ssh]
  - [systemctl, enable, --now, qemu-guest-agent]
  - [systemctl, enable, serial-getty@ttyS0.service]
YAML

  debian_hash="$(sha256sum "$debian_tmp" | awk '{print $1}')"
  DEBIAN_SNIPPET="ppflight-debian-$debian_hash.yaml"
  if [[ -e "$snippet_dir/$DEBIAN_SNIPPET" ]]; then
    rm -f -- "$debian_tmp"
  else
    mv "$debian_tmp" "$snippet_dir/$DEBIAN_SNIPPET"
  fi
  chmod 0644 "$snippet_dir/$DEBIAN_SNIPPET"

  cat > "$rhel_tmp" <<YAML
#cloud-config
disable_root: false
ssh_pwauth: $([[ "$ALLOW_ROOT_PASSWORD_SSH" == "1" ]] && echo true || echo false)
ssh_deletekeys: true
ssh_genkeytypes: [rsa, ecdsa, ed25519]
timezone: $TIMEZONE
ntp:
  enabled: true
growpart:
  mode: auto
  devices: ['/']
  ignore_growroot_disabled: false
resize_rootfs: true
package_update: false
package_upgrade: false
package_reboot_if_required: false
bootcmd:
  - [systemctl, mask, dnf-automatic.timer, dnf-automatic.service, dnf-automatic-download.timer, dnf-automatic-download.service, dnf-automatic-install.timer, dnf-automatic-install.service, dnf-automatic-notifyonly.timer, dnf-automatic-notifyonly.service, dnf5-automatic.timer, dnf5-automatic.service, yum-cron.service]
  - [sh, -c, "systemctl stop dnf-automatic.timer dnf-automatic.service dnf-automatic-download.timer dnf-automatic-download.service dnf-automatic-install.timer dnf-automatic-install.service dnf-automatic-notifyonly.timer dnf-automatic-notifyonly.service dnf5-automatic.timer dnf5-automatic.service yum-cron.service 2>/dev/null || true"]
write_files:
  - path: /etc/dnf/automatic.conf
    owner: root:root
    permissions: '0644'
    content: |
      [commands]
      download_updates = no
      apply_updates = no
      reboot = never
  - path: /etc/ssh/sshd_config.d/00-ppflight-cloud.conf
    owner: root:root
    permissions: '0644'
    content: |
      PermitRootLogin $permit_root
      PasswordAuthentication $password_auth
      KbdInteractiveAuthentication no
      PermitEmptyPasswords no
  - path: /etc/sysctl.d/99-ppflight-cloud.conf
    owner: root:root
    permissions: '0644'
    content: |
      kernel.dmesg_restrict=1
runcmd:
  - [sysctl, --system]
  - [systemctl, enable, --now, sshd]
  - [systemctl, restart, sshd]
  - [systemctl, enable, --now, chronyd]
  - [systemctl, enable, --now, qemu-guest-agent]
  - [systemctl, enable, serial-getty@ttyS0.service]
YAML

  rhel_hash="$(sha256sum "$rhel_tmp" | awk '{print $1}')"
  RHEL_SNIPPET="ppflight-rhel-$rhel_hash.yaml"
  if [[ -e "$snippet_dir/$RHEL_SNIPPET" ]]; then
    rm -f -- "$rhel_tmp"
  else
    mv "$rhel_tmp" "$snippet_dir/$RHEL_SNIPPET"
  fi
  chmod 0644 "$snippet_dir/$RHEL_SNIPPET"

  cat > "$alpine_tmp" <<YAML
#cloud-config
disable_root: false
ssh_pwauth: $([[ "$ALLOW_ROOT_PASSWORD_SSH" == "1" ]] && echo true || echo false)
ssh_deletekeys: true
ssh_genkeytypes: [rsa, ecdsa, ed25519]
timezone: $TIMEZONE
ntp:
  enabled: true
growpart:
  mode: auto
  devices: ['/']
  ignore_growroot_disabled: false
resize_rootfs: true
package_update: false
package_upgrade: false
package_reboot_if_required: false
write_files:
  - path: /etc/ssh/sshd_config.d/00-ppflight-cloud.conf
    owner: root:root
    permissions: '0644'
    content: |
      PermitRootLogin $permit_root
      PasswordAuthentication $password_auth
      KbdInteractiveAuthentication no
      PermitEmptyPasswords no
  - path: /etc/sysctl.d/99-ppflight-cloud.conf
    owner: root:root
    permissions: '0644'
    content: |
      kernel.dmesg_restrict=1
runcmd:
  - [sysctl, -p, /etc/sysctl.d/99-ppflight-cloud.conf]
  - [rc-update, add, sshd, default]
  - [rc-service, sshd, restart]
  - [rc-update, add, chronyd, default]
  - [rc-service, chronyd, restart]
  - [rc-update, add, qemu-guest-agent, default]
  - [sh, -c, "rc-service qemu-guest-agent status >/dev/null 2>&1 || rc-service qemu-guest-agent start"]
YAML

  alpine_hash="$(sha256sum "$alpine_tmp" | awk '{print $1}')"
  ALPINE_SNIPPET="ppflight-alpine-$alpine_hash.yaml"
  if [[ -e "$snippet_dir/$ALPINE_SNIPPET" ]]; then
    rm -f -- "$alpine_tmp"
  else
    mv "$alpine_tmp" "$snippet_dir/$ALPINE_SNIPPET"
  fi
  chmod 0644 "$snippet_dir/$ALPINE_SNIPPET"
  log "Immutable Cloud-Init profiles: $DEBIAN_SNIPPET; $RHEL_SNIPPET; $ALPINE_SNIPPET"
}

snippet_for_family() {
  case "$1" in
    debian) printf '%s\n' "$DEBIAN_SNIPPET" ;;
    rhel) printf '%s\n' "$RHEL_SNIPPET" ;;
    alpine) printf '%s\n' "$ALPINE_SNIPPET" ;;
    *) die "unsupported template family: $1" ;;
  esac
}

checksum_listing_value() {
  local filename="$1" checksum_file="$2"
  # Accept GNU format (HASH [ *][./]FILENAME), BSD format
  # (SHA256|SHA512 (FILENAME) = HASH), and single-line bare digest files
  # dedicated to one artifact (e.g. Alpine *.qcow2.sha512).
  awk -v wanted="$filename" '
    {
      hash = ""
      name = ""
      if ($1 ~ /^[[:xdigit:]]+$/ && NF >= 2) {
        hash = $1
        name = $2
        sub(/^\*/, "", name)
        sub(/^\.\//, "", name)
      } else if (($1 == "SHA256" || $1 == "SHA512") && $2 == "(" wanted ")" && $3 == "=" && NF >= 4) {
        hash = $4
        name = wanted
      } else if (NR == 1 && NF == 1 && ($1 ~ /^[[:xdigit:]]{64}$/ || $1 ~ /^[[:xdigit:]]{128}$/)) {
        bare = tolower($1)
      }
      if (name == wanted) {
        print tolower(hash)
        found = 1
        exit
      }
    }
    END {
      if (!found && NR == 1 && bare != "") {
        print bare
      }
    }
  ' "$checksum_file"
}

verify_download() {
  local file="$1" algorithm="$2" upstream_expected="$3" source_sha256="$4" minimum_bytes="$5"
  local actual_upstream actual_sha256 actual_bytes expected_length
  case "$algorithm" in
    sha256)
      actual_upstream="$(sha256sum "$file" | awk '{print tolower($1)}')"
      expected_length=64
      ;;
    sha512)
      actual_upstream="$(sha512sum "$file" | awk '{print tolower($1)}')"
      expected_length=128
      ;;
    *) die "unsupported checksum algorithm: $algorithm" ;;
  esac
  [[ ${#upstream_expected} -eq $expected_length && "$upstream_expected" =~ ^[0-9a-f]+$ ]] || return 1
  [[ "$actual_upstream" == "$upstream_expected" ]] || return 1
  actual_sha256="$(sha256sum "$file" | awk '{print tolower($1)}')"
  [[ "$actual_sha256" == "$source_sha256" ]] || return 1
  actual_bytes="$(stat -c '%s' -- "$file")"
  [[ "$actual_bytes" =~ ^[0-9]+$ && "$minimum_bytes" =~ ^[0-9]+$ ]] || return 1
  ((actual_bytes >= minimum_bytes)) || return 1
  printf '%s\n' "$actual_sha256"
}

download_image() {
  local image="$1" url="$2" checksum_url="$3" algorithm="$4" upstream_expected="$5" source_sha256="$6" minimum_bytes="$7"
  local target="$CACHE_DIR/$image" checksum_file="$CACHE_DIR/$image.$algorithm.sums" actual listed attempt

  for attempt in 1 2; do
    curl --disable --ipv4 --fail --location --max-redirs 5 --proto '=https' --proto-redir '=https' \
      --show-error --silent --retry 5 --retry-delay 3 --retry-all-errors \
      --output "$checksum_file.tmp" "$checksum_url"
    mv "$checksum_file.tmp" "$checksum_file"
    listed="$(checksum_listing_value "$image" "$checksum_file")"
    [[ "$listed" == "$upstream_expected" ]] ||
      die "upstream checksum for $image differs from catalog revision $CATALOG_REVISION; update and review the catalog"

    if [[ ! -s "$target" ]]; then
      log "Downloading $image"
      curl --disable --ipv4 --fail --location --max-redirs 5 --proto '=https' --proto-redir '=https' \
        --show-error --silent --retry 8 --retry-delay 5 --retry-all-errors \
        --continue-at - --output "$target.part" "$url"
      mv "$target.part" "$target"
    else
      log "Using cached $image (checksum will still be verified)"
    fi

    if actual="$(verify_download "$target" "$algorithm" "$upstream_expected" "$source_sha256" "$minimum_bytes")"; then
      IMAGE_HASHES["$image"]="sha256:$actual"
      log "pinned SHA-256 and official $algorithm checksum verified: $image"
      qemu-img info --output=json "$target" | perl -MJSON::PP -e '
        local $/;
        my $data = JSON::PP::decode_json(<STDIN>);
        exit((ref($data) eq "HASH" && ($data->{format} // "") eq "qcow2") ? 0 : 1);
      ' || die "source image is not qcow2 as declared by the catalog: $image"
      return 0
    fi

    log "Checksum mismatch for $image on attempt $attempt/2; refreshing image and checksum"
    rm -f -- "$target" "$target.part"
  done
  die "checksum verification failed for $image"
}

check_existing_vmids() {
  local row vmid name inventory presence digest existing=0
  inventory="$(pvesh get /cluster/resources --type vm --output-format json)" || die 'Cannot read cluster inventory'
  for row in "${SELECTED_ROWS[@]}"; do
    IFS='|' read -r vmid name _ <<< "$row"
    presence="$(python3 "$SCRIPT_DIR/tools/template-existing.py" locate --vmid "$vmid" <<< "$inventory")" || die "VMID $vmid conflict"
    if [[ "$presence" == present ]]; then
      [[ "$REPLACE_EXISTING" == 1 ]] || die "Template $vmid exists; use --replace to rebuild it"
      digest="$(python3 "$SCRIPT_DIR/tools/template-existing.py" replace-check --vmid "$vmid" --name "$name")" || die "Template $vmid cannot be safely replaced"
      REPLACEMENT_DIGESTS[$vmid]="$digest"
      existing=$((existing + 1))
    fi
  done
  log "Preflight: rebuild $existing existing templates; create $((${#SELECTED_ROWS[@]} - existing)) new templates"
}

prepare_host_for_build() { :; }

prepare_images() {
  local row vmid name image family snippet snippet_dir firmware prepared
  for command in virt-customize virt-resize guestfish qemu-system-x86_64 genisoimage; do require_command "$command"; done
  snippet_dir="$(resolve_storage_content_dir "$FILE_STORAGE" snippets ppflight-cloudinit-probe.yaml)"
  PREPARED_DIR="$(mktemp -d "$CACHE_DIR/.prepared-XXXXXXXX")"
  for row in "${SELECTED_ROWS[@]}"; do
    IFS='|' read -r vmid name image _ <<< "$row"
    IFS='|' read -r _ _ _ _ _ _ _ _ _ family _ <<< "$row"
    snippet="$(snippet_for_family "$family")"
    firmware="${row##*|}"
    install -d -m 0700 "$PREPARED_DIR/$vmid"
    prepared="$PREPARED_DIR/$vmid/$image"
    log "Preparing $name ($firmware): official package updates, baseline software, automatic updates disabled"
    PREPARED_HASHES[$vmid]="$(python3 "$SCRIPT_DIR/tools/prepare-image.py" --source "$CACHE_DIR/$image" --target "$prepared" --size "$DISK_SIZE" --firmware "$firmware")" || die "Offline preparation failed for $name; no template VMID was changed"
    [[ "${PREPARED_HASHES[$vmid]}" =~ ^[0-9a-f]{64}$ ]] || die 'Invalid prepared image digest'
    python3 "$SCRIPT_DIR/tools/verify-guest-boot.py" --image "$prepared" --vendor "$snippet_dir/$snippet" --firmware "$firmware" || die "Isolated boot verification failed for $name; old templates preserved"
    python3 "$SCRIPT_DIR/tools/verify-guest-boot.py" --image "$prepared" --vendor "$snippet_dir/$snippet" --firmware "$firmware" --without-vendor --memory-mb 768 || die "Standalone low-memory first boot failed for $name; old templates preserved"
  done
}

destroy_existing_template() {
  local vmid="$1" expected_name="$2" inventory presence
  inventory="$(pvesh get /cluster/resources --type vm --output-format json)" || die 'Cannot recheck cluster inventory'
  presence="$(python3 "$SCRIPT_DIR/tools/template-existing.py" locate --vmid "$vmid" <<< "$inventory")" || die "VMID $vmid changed during build"
  if [[ -n "${REPLACEMENT_DIGESTS[$vmid]:-}" ]]; then
    [[ "$presence" == present && "$REPLACE_EXISTING" == 1 ]] || die "Template $vmid disappeared during build"
    python3 "$SCRIPT_DIR/tools/template-existing.py" replace-check --vmid "$vmid" --name "$expected_name" --expected-digest "${REPLACEMENT_DIGESTS[$vmid]}" >/dev/null || die "Template $vmid is no longer safe to replace"
    log "Replacing checked, unreferenced project template $vmid"
    qm destroy "$vmid" --purge 1
  else
    [[ "$presence" == missing ]] || die "VMID $vmid appeared during build; preserving it"
  fi
}

disk_qos_suffix() {
  if [[ "$ENABLE_QOS" == "1" ]]; then
    printf ',mbps_rd=%s,mbps_wr=%s,mbps_rd_max=%s,mbps_wr_max=%s,iops_rd=%s,iops_wr=%s,iops_rd_max=%s,iops_wr_max=%s,iops_rd_max_length=%s,iops_wr_max_length=%s' \
      "$QOS_MBPS_RD" "$QOS_MBPS_WR" "$QOS_MBPS_RD_MAX" "$QOS_MBPS_WR_MAX" \
      "$QOS_IOPS_RD" "$QOS_IOPS_WR" "$QOS_IOPS_RD_MAX" "$QOS_IOPS_WR_MAX" \
      "$QOS_IOPS_RD_MAX_LENGTH" "$QOS_IOPS_WR_MAX_LENGTH"
  fi
}

template_net0() {
  printf 'virtio,bridge=%s,firewall=%s' "$BRIDGE" "$FIREWALL"
  [[ -z "$VLAN_TAG" || "$VLAN_TAG" == 0 ]] || printf ',tag=%s' "$VLAN_TAG"
  return 0
}

create_template() {
  local row="$1" vmid name image _url _checksum_url _algorithm _upstream_expected _source_sha256 _minimum_bytes family placeholder_ip description _version _aliases
  local imported_volume snippet qos description_full firmware
  firmware="${row##*|}"
  [[ "$firmware" == ovmf || "$firmware" == seabios ]] || die "Invalid template firmware"
  IFS='|' read -r vmid name image _url _checksum_url _algorithm _upstream_expected _source_sha256 _minimum_bytes family placeholder_ip description _version _aliases <<< "$row"
  snippet="$(snippet_for_family "$family")"
  [[ -n "$snippet" ]] || die "Cloud-Init profile was not generated for $family"
  qos="$(disk_qos_suffix)"
  description_full="$description; built by ppflight-cloudinit v$SCRIPT_VERSION on $(date -u '+%F')"

  destroy_existing_template "$vmid" "$name"
  log "Creating $vmid ($name)"
  qm create "$vmid" \
    --name "$name" \
    --description "$description_full" \
    --ostype l26 \
    --bios "$firmware" \
    --memory "$MEMORY_MB" \
    --balloon "$BALLOON" \
    --cores "$CORES" \
    --sockets 1 \
    --numa 0 \
    --hotplug network,disk,usb \
    --cpu "$CPU_TYPE" \
    --net0 "$(template_net0)" \
    --scsihw virtio-scsi-single \
    --serial0 socket \
    --vga std \
    --agent enabled=1,fstrim_cloned_disks=1 \
    --tags ppflight-cloudinit-build \
    --onboot 0
  CURRENT_VMID="$vmid"
  CURRENT_NAME="$name"

  qm disk import "$vmid" "$PREPARED_DIR/$vmid/$image" "$IMAGE_STORAGE"
  imported_volume="$(qm config "$vmid" | awk -F': ' '/^unused[0-9]+:/ {print $2; exit}')"
  [[ -n "$imported_volume" ]] || die "imported disk not found for VMID $vmid"

  qm set "$vmid" --scsi0 "$imported_volume,discard=on,ssd=$DISK_SSD,iothread=1$qos"
  if [[ "$firmware" == ovmf ]]; then
    qm set "$vmid" --efidisk0 "$IMAGE_STORAGE:0,efitype=4m,pre-enrolled-keys=0"
  fi
  qm set "$vmid" --ide2 "$IMAGE_STORAGE:cloudinit"
  # OVMF must initialize the IDE Cloud-Init controller on its first boot.
  if [[ "$firmware" == ovmf ]]; then
    qm set "$vmid" --boot 'order=scsi0;ide2'
  else
    qm set "$vmid" --boot order=scsi0
  fi
  qm set "$vmid" --citype nocloud
  qm set "$vmid" --ciuser root
  qm set "$vmid" --ciupgrade 0
  qm set "$vmid" --cicustom "vendor=$FILE_STORAGE:snippets/$snippet"
  qm set "$vmid" --ipconfig0 "ip=$placeholder_ip/32"
  [[ -z "$DNS_SERVERS" ]] || qm set "$vmid" --nameserver "$DNS_SERVERS"
  qm resize "$vmid" scsi0 "$DISK_SIZE"
  qm cloudinit update "$vmid"
  qm template "$vmid"
  qm set "$vmid" --tags ppflight-cloudinit
  CREATED_VMIDS+=("$vmid")
  CURRENT_VMID=""
  CURRENT_NAME=""
}

verify_template_network() {
  local config="$1" net
  net="$(sed -n 's/^net0: //p' <<< "$config")"
  [[ ",$net," == *",bridge=$BRIDGE,"* ]] || die '模板网卡网桥回读不匹配'
  if [[ "$FIREWALL" == 0 ]]; then
    [[ ",$net," != *",firewall="* || ",$net," == *",firewall=0,"* ]] || die '模板网卡防火墙标记回读不匹配'
  else
    [[ ",$net," == *",firewall=$FIREWALL,"* ]] || die '模板网卡防火墙标记回读不匹配'
  fi
  if [[ -n "$VLAN_TAG" && "$VLAN_TAG" != 0 ]]; then
    [[ ",$net," == *",tag=$VLAN_TAG,"* ]] || die '模板网卡 VLAN 回读不匹配'
  else
    [[ ",$net," != *",tag="* ]] || die '无标签模板出现了 VLAN 标签'
  fi
}

verify_template() {
  local row="$1" vmid name _image _url _checksum _algorithm _upstream_expected _source_sha256 _minimum_bytes family config disk cloudinit_disk field expected_snippet
  IFS='|' read -r vmid name _image _url _checksum _algorithm _upstream_expected _source_sha256 _minimum_bytes family _ <<< "$row"
  expected_snippet="$(snippet_for_family "$family")"
  config="$(qm config "$vmid")"
  verify_template_network "$config"
  grep -qx "cores: $CORES" <<< "$config" || die "$vmid CPU count mismatch"
  grep -qx 'sockets: 1' <<< "$config" || die "$vmid CPU socket count mismatch"
  grep -qx 'numa: 0' <<< "$config" || die "$vmid must disable NUMA"
  grep -qx 'hotplug: network,disk,usb' <<< "$config" || die "$vmid must disable CPU and memory hotplug"
  ! grep -q '^vcpus:' <<< "$config" || die "$vmid must not reserve CPU hotplug slots"
  local firmware="${row##*|}" efi
  grep -qx "bios: $firmware" <<< "$config" || die "$vmid firmware mismatch"
  efi="$(sed -n 's/^efidisk0: //p' <<< "$config")"
  if [[ "$firmware" == ovmf ]]; then
    grep -Fqx 'boot: order=scsi0;ide2' <<< "$config" || die "$vmid UEFI Cloud-Init boot order mismatch"
    [[ "$efi" == "$IMAGE_STORAGE:"* && ",$efi," == *",efitype=4m,"* && ",$efi," == *",pre-enrolled-keys=0,"* ]] || die "$vmid EFI disk mismatch"
  else
    [[ -z "$efi" ]] || die "$vmid Legacy template has an unexpected EFI disk"
  fi
  grep -qx 'template: 1' <<< "$config" || die "$vmid is not a template"
  grep -qx 'ciupgrade: 0' <<< "$config" || die "$vmid has Cloud-Init automatic upgrades enabled"
  grep -qx "name: $name" <<< "$config" || die "$vmid has unexpected name"
  grep -Eq '^tags: .*ppflight-cloudinit([;,]|$)' <<< "$config" || die "$vmid is missing the project tag"
  grep -q '^agent: enabled=1' <<< "$config" || die "$vmid does not have QEMU Agent enabled"
  grep -q '^serial0: socket' <<< "$config" || die "$vmid does not have serial0"
  grep -q '^vga: std' <<< "$config" || die "$vmid does not have VGA"
  grep -Fqx "cicustom: vendor=$FILE_STORAGE:snippets/$expected_snippet" <<< "$config" || die "$vmid has an unexpected Cloud-Init profile"
  disk="$(sed -n 's/^scsi0: //p' <<< "$config")"
  cloudinit_disk="$(sed -n 's/^ide2: //p' <<< "$config")"
  [[ "$disk" == "$IMAGE_STORAGE:"* ]] || die "$vmid system disk is not on $IMAGE_STORAGE"
  [[ "$cloudinit_disk" == "$IMAGE_STORAGE:"* ]] || die "$vmid Cloud-Init disk is not on $IMAGE_STORAGE"
  [[ "$disk" == *"discard=on"* && "$disk" == *"iothread=1"* && "$disk" == *"ssd=$DISK_SSD"* ]] || die "$vmid disk tuning is incomplete"
  if [[ "$ENABLE_QOS" == "1" ]]; then
    for field in \
      "mbps_rd=$QOS_MBPS_RD" "mbps_wr=$QOS_MBPS_WR" \
      "mbps_rd_max=$QOS_MBPS_RD_MAX" "mbps_wr_max=$QOS_MBPS_WR_MAX" \
      "iops_rd=$QOS_IOPS_RD" "iops_wr=$QOS_IOPS_WR" \
      "iops_rd_max=$QOS_IOPS_RD_MAX" "iops_wr_max=$QOS_IOPS_WR_MAX" \
      "iops_rd_max_length=$QOS_IOPS_RD_MAX_LENGTH" "iops_wr_max_length=$QOS_IOPS_WR_MAX_LENGTH"; do
      [[ ",$disk," == *",$field,"* ]] || die "$vmid is missing $field"
    done
  fi
  qm cloudinit dump "$vmid" network >/dev/null
}

backup_templates() {
  local vmid
  [[ -n "$BACKUP_STORAGE" ]] || return 0
  for vmid in "${CREATED_VMIDS[@]}"; do
    log "Backing up newly created template $vmid to $BACKUP_STORAGE"
    vzdump "$vmid" --storage "$BACKUP_STORAGE" --mode snapshot --compress zstd
  done
}

write_manifest() {
  local manifest="$CACHE_DIR/ppflight-template-build-manifest.txt" row vmid name image backup_policy=disabled
  [[ -z "$BACKUP_STORAGE" ]] || backup_policy=required
  {
    printf 'script_version=%s\n' "$SCRIPT_VERSION"
    printf 'catalog_revision=%s\ncatalog_sha256=%s\n' "$CATALOG_REVISION" "$CATALOG_SHA256"
    printf 'built_at_utc=%s\n' "$(date -u '+%FT%TZ')"
    printf 'pve_version=%s\n' "$(pveversion)"
    printf 'image_storage=%s\nfile_storage=%s\nbridge=%s\n' "$IMAGE_STORAGE" "$FILE_STORAGE" "$BRIDGE"
    printf 'vlan_tag=%s\n' "${VLAN_TAG:-untagged}"
    printf 'backup_storage=%s\nbackup_policy=%s\n' "${BACKUP_STORAGE:-disabled}" "$backup_policy"
    printf 'debian_snippet=%s\nrhel_snippet=%s\nalpine_snippet=%s\n' "$DEBIAN_SNIPPET" "$RHEL_SNIPPET" "$ALPINE_SNIPPET"
    printf 'disk_size=%s\ndisk_ssd=%s\nmemory_mb=%s\ncores=%s\ncpu_type=%s\nqos_enabled=%s\n' "$DISK_SIZE" "$DISK_SSD" "$MEMORY_MB" "$CORES" "$CPU_TYPE" "$ENABLE_QOS"
    for row in "${SELECTED_ROWS[@]}"; do
      IFS='|' read -r vmid name image _ <<< "$row"
      printf 'template=%s|%s|%s|%s\n' "$vmid" "$name" "$image" "${IMAGE_HASHES[$image]}"
      printf 'firmware=%s|%s\n' "$vmid" "${row##*|}"
      printf 'prepared_sha256=%s|%s\n' "$vmid" "${PREPARED_HASHES[$vmid]}"
      install -m 0644 "$PREPARED_DIR/$vmid/${image%.*}.json" "$CACHE_DIR/ppflight-template-$vmid-build.json"
      install -m 0644 "$PREPARED_DIR/$vmid/${image%.*}.boot.json" "$CACHE_DIR/ppflight-template-$vmid-boot.json"
      install -m 0644 "$PREPARED_DIR/$vmid/${image%.*}.standalone-boot.json" "$CACHE_DIR/ppflight-template-$vmid-standalone-boot.json"
    done
  } > "$manifest"
  chmod 0644 "$manifest"
  log "Manifest: $manifest"
}

main() {
  find_config_arg "$@"
  load_config
  parse_args "$@"
  load_template_catalog
  select_templates
  preflight
  exec 9>/run/lock/ppflight-cloudinit.lock
  flock -n 9 || die "another ppflight-cloudinit build is already running"

  local iso_dir snippet_dir row vmid name image url checksum_url algorithm upstream_expected source_sha256 minimum_bytes _family _ip _description _version _aliases
  iso_dir="$(resolve_storage_content_dir "$FILE_STORAGE" iso ppflight-cloudinit-probe.iso)"
  snippet_dir="$(resolve_storage_content_dir "$FILE_STORAGE" snippets ppflight-cloudinit-probe.yaml)"
  if [[ -z "$CACHE_DIR" ]]; then
    CACHE_DIR="$iso_dir/ppflight-cloudinit-cache"
  fi
  install -d -m 0755 "$CACHE_DIR"
  show_storage_layout "$snippet_dir"

  check_existing_vmids
  prepare_host_for_build

  declare -gA IMAGE_HASHES=()
  log "Downloading and verifying all selected images before changing VMIDs"
  for row in "${SELECTED_ROWS[@]}"; do
    IFS='|' read -r vmid name image url checksum_url algorithm upstream_expected source_sha256 minimum_bytes _family _ip _description _version _aliases <<< "$row"
    download_image "$image" "$url" "$checksum_url" "$algorithm" "$upstream_expected" "$source_sha256" "$minimum_bytes"
  done

  write_snippets
  prepare_images

  for row in "${SELECTED_ROWS[@]}"; do
    create_template "$row"
  done

  for row in "${SELECTED_ROWS[@]}"; do
    verify_template "$row"
  done
  backup_templates
  write_manifest

  log "Completed templates: ${CREATED_VMIDS[*]}"
  qm list
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
