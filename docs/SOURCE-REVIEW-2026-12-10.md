# Official Image Review: 2026-12-10

The table records the latest released amd64 image in each existing branch
and variant as of 2026-12-10. UEFI and Legacy templates share the same source
where both options exist.

| Branch | Selected release | Official index |
| --- | --- | --- |
| Ubuntu 22.04 | `20261109` | [Ubuntu 22.04](https://cloud-images.ubuntu.com/releases/jammy/) |
| Ubuntu 24.04, including Legacy | `20261017` | [Ubuntu 24.04](https://cloud-images.ubuntu.com/releases/noble/) |
| Ubuntu 26.04 | `20261129` | [Ubuntu 26.04](https://cloud-images.ubuntu.com/releases/resolute/) |
| Debian 12, including Legacy | `20261209-2687` | [Debian 12](https://cloud.debian.org/images/cloud/bookworm/) |
| Debian 13 | `20261209-2687` | [Debian 13](https://cloud.debian.org/images/cloud/trixie/) |
| AlmaLinux 8 | `8.10-20261123` | [AlmaLinux 8](https://repo.almalinux.org/almalinux/8/cloud/x86_64/images/) |
| AlmaLinux 9 | `9.9-20261130` | [AlmaLinux 9](https://repo.almalinux.org/almalinux/9/cloud/x86_64/images/) |
| Rocky Linux 9 | `9.9-20261112.0` | [Rocky Linux 9](https://download.rockylinux.org/pub/rocky/9/images/x86_64/) |
| CentOS Stream 9 | `20261208.0` | [CentOS Stream 9](https://cloud.centos.org/centos/9-stream/x86_64/images/) |
| CentOS Stream 10 | `20261207.0` | [CentOS Stream 10](https://cloud.centos.org/centos/10-stream/x86_64/images/) |

Ubuntu 24.04 retains the 20261017 image. Canonical lists it as the current
release, and its dated and current-release SHA-256 entries match.

For each source, the dated image's checksum matches the official current
release alias. All ten QCOW2 headers report a virtual capacity of 10 GiB or
less. Both Debian images were streamed in full to verify official SHA-512
and compute the SHA-256 required by the catalog.

Sources, byte lengths and checksums are recorded in the catalog and
`URL_SPECS`. The builder verifies full downloads and applies current
distribution updates during template preparation. This review covers
upstream image selection and integrity metadata. A PVE build and guest boot
were outside the review scope.
