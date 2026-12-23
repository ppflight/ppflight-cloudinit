# Official Image Review: 2026-12-23

The table records the latest released amd64 image in each existing branch
and variant as of 2026-12-23. UEFI and Legacy templates share the same source
where both options exist.

| Branch | Selected release | Official index |
| --- | --- | --- |
| Ubuntu 22.04 | `20261213` | [Ubuntu 22.04](https://cloud-images.ubuntu.com/releases/jammy/) |
| Ubuntu 24.04, including Legacy | `20261213` | [Ubuntu 24.04](https://cloud-images.ubuntu.com/releases/noble/) |
| Ubuntu 26.04 | `20261212` | [Ubuntu 26.04](https://cloud-images.ubuntu.com/releases/resolute/) |
| Debian 12, including Legacy | `20261217-2695` | [Debian 12](https://cloud.debian.org/images/cloud/bookworm/) |
| Debian 13 | `20261217-2695` | [Debian 13](https://cloud.debian.org/images/cloud/trixie/) |
| AlmaLinux 8 | `8.10-20261123` | [AlmaLinux 8](https://repo.almalinux.org/almalinux/8/cloud/x86_64/images/) |
| AlmaLinux 9 | `9.9-20261130` | [AlmaLinux 9](https://repo.almalinux.org/almalinux/9/cloud/x86_64/images/) |
| Rocky Linux 9 | `9.9-20261112.0` | [Rocky Linux 9](https://download.rockylinux.org/pub/rocky/9/images/x86_64/) |
| CentOS Stream 9 | `20261215.0` | [CentOS Stream 9](https://cloud.centos.org/centos/9-stream/x86_64/images/) |
| CentOS Stream 10 | `20261215.0` | [CentOS Stream 10](https://cloud.centos.org/centos/10-stream/x86_64/images/) |

All ten dated releases matched their upstream release aliases. Full downloads
passed upstream verification (SHA-512 for Debian, SHA-256 for the others).
All ten standalone QCOW2 disks fit the 10 GiB target.

Local KVM tests covered all 12 firmware and image combinations using temporary
disks with the new TCP configuration and per-instance hook. Each booted with
the vendor profile at 2048 MiB and without it at 768 MiB. The tests checked
BBR, the live FQ scheduler and the first-boot report. Full package upgrades,
PVE import and clone provisioning remain part of the on-node workflow.
