#!/usr/bin/env bash
set -Eeuo pipefail
# shellcheck source=tools/build-template-engine.sh
source "$(dirname -- "${BASH_SOURCE[0]}")/../tools/build-template-engine.sh"
profile_test_dir="$(mktemp -d)"
trap 'rm -rf -- "$profile_test_dir"' EXIT
resolve_storage_content_dir() { printf '%s\n' "$profile_test_dir"; }
ALLOW_ROOT_PASSWORD_SSH=1
TIMEZONE=UTC
write_snippets
for family in debian rhel alpine; do
  profile="$profile_test_dir/$DEBIAN_SNIPPET"
  reference="$SCRIPT_DIR/cloud-init/ubuntu-root-password-bbr.yaml"
  if [[ "$family" == rhel ]]; then
    profile="$profile_test_dir/$RHEL_SNIPPET"
    reference="$SCRIPT_DIR/cloud-init/rhel-root-password-bbr.yaml"
  elif [[ "$family" == alpine ]]; then
    profile="$profile_test_dir/$ALPINE_SNIPPET"
    reference="$SCRIPT_DIR/cloud-init/alpine-root-password-bbr.yaml"
  fi
  diff -u <(sed '/^# Reference copy/d' "$reference") "$profile"
  grep -qx 'package_update: false' "$profile"
  grep -qx 'package_upgrade: false' "$profile"
  grep -qx 'package_reboot_if_required: false' "$profile"
  if [[ "$family" == alpine ]]; then
    grep -q 'rc-update, add, sshd, default' "$profile"
    grep -q 'sysctl, -p, /etc/sysctl.d/99-ppflight-cloud.conf' "$profile"
    if grep -Eq 'systemctl|sysctl, --system' "$profile"; then
      echo "systemd or GNU sysctl leaked into Alpine vendor-data" >&2
      exit 1
    fi
  else
    grep -q 'systemctl, mask,' "$profile"
  fi
  if grep -Eq 'modules-load.d/|tcp_bbr|sch_fq|net.core.default_qdisc|net.ipv4.tcp_congestion_control' "$profile"; then
    echo "Duplicate TCP configuration in $family vendor-data" >&2
    exit 1
  fi
done
grep -q 'APT::Periodic::Unattended-Upgrade "0"' "$profile_test_dir/$DEBIAN_SNIPPET"
grep -q 'apply_updates = no' "$profile_test_dir/$RHEL_SNIPPET"
grep -q 'dnf-automatic-install.service' "$profile_test_dir/$RHEL_SNIPPET"
grep -q 'dnf5-automatic.timer' "$profile_test_dir/$RHEL_SNIPPET"
printf 'Cloud profile tests passed.\n'
