# rhel10-kickstart

Unattended RHEL 10 install: en_GB, Red Hat registration, SCAP **CIS Level 1** hardening via the shipped Ansible playbook, then a one-shot `ansible-pull` on first boot (re-enables IPv4 forwarding).

| File | Purpose |
|---|---|
| `ks.cfg.pkrtpl.hcl` | Kickstart template (Packer `templatefile` syntax) |
| `scripts/render_ks.sh` | Renders the template into `ks.cfg` from `KS_*` env vars, no Packer needed |
| `first_boot.yaml` | Playbook the installed system pulls on first boot (this repo, root) |

## Render a kickstart

```bash
curl -fsSL https://raw.githubusercontent.com/CorruptBandit/rhel10-kickstart/main/scripts/render_ks.sh | bash
```

It prompts on the terminal for the admin user and password (hashed locally, never stored in plain text), SSH key, hostname, Red Hat org ID and activation key, SCAP profile, and the first-boot playbook repo and branch. It writes `ks.cfg` (mode 600) in the current directory. Press Enter to accept a default. Type `none` to skip the hostname or the first-boot playbook, and leave the org ID blank to skip registration.

Read the script before piping it to bash. It reads input from your terminal and writes one local file. A clone also works: `./scripts/render_ks.sh`.

Any `KS_*` variable already set in the environment is used without prompting (for example `KS_ADMIN_USERNAME`, `KS_RHSM_ORG`). `KS_OUT` sets the output path, and `KS_LANG`, `KS_KEYBOARD` and `KS_TIMEZONE` override the en_GB defaults.

### Template variables

| Template var | Default | If empty |
|---|---|---|
| `admin_username`, `admin_password_hash` | *required* | |
| `admin_ssh_pubkey` | | no `sshkey` line |
| `hostname` | `homelab.home.arpa` | left to DHCP |
| `rhsm_org`, `rhsm_activation_key` | | no registration, no Insights |
| `install_disk` | | auto-detect (see Notes) |
| `scap_profile` | `cis_server_l1` | |
| `playbook_repo`, `playbook_branch` | this repo, `main` | no first-boot unit |
| `lang`, `keyboard`, `timezone` | `en_GB.UTF-8`, `--vckeymap=uk --xlayouts='gb'`, `Europe/London` | |

## Deliver it (USB)

Format a **second** USB stick with the label `OEMDRV`, copy `ks.cfg` onto it, and plug it in alongside the RHEL 10 install media. Anaconda picks it up with no boot option.

- Linux: `mkfs.vfat -n OEMDRV /dev/sdX1`
- macOS: `diskutil eraseDisk MS-DOS OEMDRV MBR /dev/diskN`

## With Packer

Pass the template variables to `templatefile()`:

```hcl
"ks.cfg" = templatefile("ks.cfg.pkrtpl.hcl", {
  lang = "en_GB.UTF-8", keyboard = "--vckeymap=uk --xlayouts='gb'", timezone = "Europe/London"
  admin_username = var.username, admin_password_hash = local.admin_password_hash
  admin_ssh_pubkey = var.admin_ssh_pubkey, hostname = var.hostname
  rhsm_org = var.rhsm_org, rhsm_activation_key = var.rhsm_activation_key
  install_disk = var.install_disk, scap_profile = var.scap_profile, playbook_repo = var.playbook_repo, playbook_branch = var.playbook_branch
})
```

## Notes

- **`ks.cfg` contains secrets.** Never commit it or host it publicly. This repo holds only the template.
- **Install source:** with RHSM values set, packages come from the Red Hat CDN. Without them you need the full DVD ISO.
- **Which disk:** only one disk is ever used, and every other disk is ignored, so extra drives (HDDs, a NAS array) are left untouched. By default a `%pre` script picks the only non-USB disk, or failing that the only SSD (non-rotational). If it cannot decide, such as with two SSDs, the install stops with a message instead of guessing. Set `install_disk` to override, e.g. `/dev/disk/by-id/ata-...` (`ls -l /dev/disk/by-id` on the target; by-id names survive the `sda`/`sdb` order changing).
- **Disk layout:** single-disk LVM by percentage, with separate mounts for CIS Level 1 (`/home`, `/var`, `/var/log`, `/var/log/audit`, `/tmp`, `/var/tmp`) and about 6% left unallocated. XFS can't shrink, so grow later with `lvextend -r`. Use a disk of 100 GiB or more.
- **Hardening:** the SCAP playbook runs in the installer chroot, so some service-state tasks may report errors. See `/root/ks_post.log`.
- **IPv4 forwarding:** CIS turns it off and `first_boot.yaml` turns it back on, so expect that one rule to fail a scan.
- **First boot:** retries every 30s for about 10 minutes if the network or repo is not ready, then waits for the next boot (it keeps trying until it succeeds once). `systemctl status first_boot_ansible` and `journalctl -u first_boot_ansible -o cat`. It also deletes the installer's copies of the kickstart in `/root`.
