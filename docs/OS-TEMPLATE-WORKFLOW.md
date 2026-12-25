# OS Template Addition & PVE Upgrade Workflow

This repository (`ppflight-cloudinit`) builds and validates the PVE template layer (`VMID 9000–9013`).
The complete end-to-end SOP covering `ppflight-cloudinit`, PPFlight website QGA guest scripts (systemd + OpenRC), website OS icons/badges/catalog display, safe ZFS & local `dir` `--replace` rollouts, and live verification is maintained in the website repo at:

- `/www/wwwroot/www.ppflight.com/docs/os-template-lifecycle.md`

## Quick Summary for Operators
1. Pin official release `qcow2` + checksum in `tools/ppflight-template-bootstrap.py` and `catalog/template-catalog.v1.json` (update `catalogRevision`, `agent-vendor-manifest.v1.json`).
2. Run all unit & shell tests (`python3 -m unittest discover -s tests -v` and `tests/test_*.sh`).
3. Ensure website QGA guest scripts (`BridgedIpv6GuestConfiguration`, `scripts/pve-managed-ipv4/guest.py`, `OnlineNetworkGuestConfiguration`, `scripts/guest-ssh/configure.py`, `GuestPrivateNetwork`) and website OS icons (`public/assets/os-icons/`, `SystemTemplateVisual.php`, `os-template-icons.{js,css}`, `PublicCatalogPayload.php`) are updated and tested.
4. Roll out templates to a canary PVE node first (`--only <new_vmids>`, then `--replace`), followed by all remaining PVE nodes (`zfspool` or local `dir`).
5. **Only after all active PVE nodes have built and discovered the new VMIDs**, enable them in `provisioning_system_templates`, refresh `view:cache` + `public-catalog.json`, and run live provisioning verification.
