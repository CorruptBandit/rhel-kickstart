# rhel-kickstart

Unattended RHEL 10 install: en_GB, Red Hat registration, SCAP **CIS Level 1** hardening via `oscap` remediation, then a one-shot `ansible-pull` on first boot (re-enables IPv4 forwarding).

| File | Purpose |
|---|---|
| `ks.cfg.pkrtpl.hcl` | Kickstart template (Packer `templatefile` syntax) |
| `scripts/render_ks.sh` | Renders the template into `ks.cfg` from `KS_*` env vars, no Packer needed |
| `first_boot.yaml` | Playbook the installed system pulls on first boot (this repo, root) |

## Render a kickstart

```bash
curl -fsSL https://raw.githubusercontent.com/CorruptBandit/rhel-kickstart/main/scripts/render_ks.sh | bash
```

It prompts on the terminal and writes `ks.cfg` (mode 600) in the current directory.

**Leave any password blank and it generates a strong one for you**, then writes the plaintext to `ks_credentials.txt` (mode 600, git-ignored). Save those to your password manager and delete the file. Passwords are hashed locally; no plaintext ever reaches `ks.cfg`.

- Admin and root passwords: 24 characters, mixed case, digits and symbols, hashed with SHA-512 crypt.
- Boot loader password: 28 alphanumeric characters, hashed as GRUB PBKDF2-SHA512. Alphanumeric because GRUB's prompt uses a US keyboard layout, where symbol keys sit elsewhere.

Press Enter to accept a shown default. Type `none` to lock root, skip the boot loader password, skip the hostname, or skip the first-boot playbook. Leave the org ID blank to skip registration.

Read the script before piping it to bash. It reads your terminal and writes two local files. A clone works the same way: `./scripts/render_ks.sh`. If you are working on a branch other than `main`, point it at that branch first: `export KS_REPO_RAW=https://raw.githubusercontent.com/CorruptBandit/rhel-kickstart/<branch>`.

Any `KS_*` variable already set in the environment is used without prompting, which is how you script it. `KS_OUT` and `KS_CREDS` set the output paths, and `KS_JOURNAL_UPLOAD_URL`, `KS_LANG`, `KS_KEYBOARD` and `KS_TIMEZONE` override their defaults.

### Template variables

| Template var | Default | If empty |
|---|---|---|
| `admin_username`, `admin_password_hash` | *required* | |
| `admin_ssh_pubkey` | | no `sshkey` line |
| `hostname` | `homelab.home.arpa` | left to DHCP |
| `rhsm_org`, `rhsm_activation_key` | | no registration, no Insights |
| `install_disk` | | auto-detect (see Notes) |
| `root_password_hash` | | root locked (CIS single-user-mode rule fails) |
| `grub_password_hash` | | no boot loader password (CIS rule fails) |
| `journal_upload_url` | `http://127.0.0.1:19532` | `systemd-journal-upload` not configured (CIS rule fails) |
| `scap_profile` | `cis_server_l1` (short name or full `xccdf_...` ID) | |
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
- **Hardening** runs once in `%post`, the native RHEL 10 way: `oscap xccdf eval --remediate` against `/usr/share/xml/scap/ssg/content/ssg-rhel10-ds.xml`. RHEL 10 removed the installer's OSCAP addon, and the SSG *Ansible* playbooks need running services that the installer chroot does not have, so the bash remediation is the one that works here. Afterwards read `/root/scap_report.html` (and `/root/ks_post.log` for the exit code; 2 just means some rules still fail). Re-scan any time with:

  ```bash
  oscap xccdf eval --profile xccdf_org.ssgproject.content_profile_cis_server_l1 \
    --report scan.html /usr/share/xml/scap/ssg/content/ssg-rhel10-ds.xml
  ```
- **Deliberate deviations** live in `first_boot.yaml`, never in the kickstart, so the kickstart stays a clean CIS baseline for other machines. It enables IPv4 forwarding for libvirt and containers, and unmasks Bluetooth. Two traps are handled there: `net.ipv4.ip_forward` and `net.ipv4.conf.all.forwarding` are the same kernel knob and the remediation writes the latter, so the playbook matches drop-ins by content rather than by file name; and writing that knob resets every `net.ipv4.conf.*` value to its kernel default, so the playbook's own drop-in is `00-ip-forward.conf` - applied first, with the hardening values landing on top of the reset instead of being wiped by it. IPv6 forwarding is left off. The last task asserts forwarding is on and `accept_redirects` is still 0, so a regression fails loudly rather than silently.
- **Known exception: `no_invalid_shell_accounts_unlocked`.** Fails on a clean build; it is an upstream content bug, not a misconfiguration. The OVAL check builds a valid-shells list (`/bin/sh`, `/bin/bash`, `/usr/bin/sh`, `/usr/bin/bash`) and then flags the admin account whose shell is `/bin/bash` - a value in its own list. Setting the shell to `/usr/bin/bash` does not help. It is a known false positive on systems with interactive users, tied to the admin account being the **last line of `/etc/passwd`** - which is exactly where the kickstart's `user` line puts it. Confirmed against `scap-security-guide-0.1.80` (RHEL 10.2); the fix is in **0.1.82**, so this should clear once the content version moves:
  - Ubuntu Security Guide bug #2143095, "false positive on systems with interactive users": https://bugs.launchpad.net/usg
  - ComplianceAsCode v0.1.82: "Fix no_invalid_shell_accounts_unlocked for unlocked user in last line of /etc/passwd (#14751)"
  - ComplianceAsCode PR #15140 (Sep 2026), still fixing the last-line regex: https://github.com/ComplianceAsCode/content/pull/15140

  Record `rpm -q scap-security-guide` with each scan. Note PR #15140 was still fixing the last-line regex in September 2026, so verify rather than assume a newer version clears it. SSG ships no automated fix and warns that auto-remediation "could be highly disruptive"; satisfying it would mean locking the admin account, which breaks sudo. To reproduce: scan with `--oval-results`, then read the `tested_variable` entries for `oval:ssg-test_no_invalid_shell_accounts_unlocked_no_invalid_shell_accounts:tst:1`.
- **Remote logging:** `journal_upload_url` defaults to `http://127.0.0.1:19532`, meaning a receiver container on this host. Point it at another machine for real off-host logging, or at `http://10.0.2.2:19532` to reach your workstation from a QEMU user-mode VM. With it set, the kickstart installs `systemd-journal-remote`, points `systemd-journal-upload` at that URL and enables it. The receiver must be another host or a container: this host's own `systemd-journal-remote.socket` stays masked, which is what the neighbouring CIS rule wants, so both pass. For testing, `scripts/journal_receiver.py` is a throwaway receiver you can run on your workstation (`python3 scripts/journal_receiver.py`); from a QEMU user-mode VM reach it at `http://10.0.2.2:19532`. It only appends the raw stream to a file - use `systemd-journal-remote` for anything real.
- **First boot:** retries every 30s for about 10 minutes if the network or repo is not ready, then waits for the next boot (it keeps trying until it succeeds once). `systemctl status first-boot` and `journalctl -u first-boot -o cat`. It also deletes the installer's copies of the kickstart in `/root`.
