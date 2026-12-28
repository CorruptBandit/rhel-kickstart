# rhel-kickstart

Unattended RHEL 10 install: en_GB, Red Hat registration, SCAP **CIS Level 1** hardening via `oscap` remediation, then a one-shot `ansible-pull` on first boot (re-enables IPv4 forwarding).

> **This erases a disk without asking.** A machine that boots the RHEL installer with the rendered `ks.cfg` attached wipes one disk and installs, with no confirmation at any point. Read [Which disk](#which-disk) before using it on a machine that holds data, and [remove or wipe the sticks](#deliver-it-usb) when the install is done.

| File | Purpose |
|---|---|
| `ks.cfg.pkrtpl.hcl` | Kickstart template (Packer `templatefile` syntax) |
| `render_ks.sh` | Renders the template into `ks.cfg` from `KS_*` env vars, no Packer needed |
| `first_boot.yaml` | Playbook the installed system pulls on first boot (this repo, root) |

## Render a kickstart

```bash
curl -fsSL https://raw.githubusercontent.com/CorruptBandit/rhel-kickstart/main/render_ks.sh | bash
```

It prompts on the terminal and writes `ks.cfg` (mode 600, also when the file already existed) in the current directory. Nothing is written unless the whole render succeeds, so a failed run leaves no half-made kickstart and does not touch an existing one.

**Leave any password blank and it generates a strong one for you**, then writes the plaintext to `ks_credentials.txt` (mode 600, git-ignored). Save those to your password manager and delete the file. If `ks_credentials.txt` already exists it is not overwritten: the script says so and keeps the old one as `ks_credentials.txt.previous-<date>-<time>`.

Passwords are hashed locally, so no plaintext **password** ever reaches `ks.cfg`. The **Red Hat activation key is different: it is written into `ks.cfg` as it is**, because the installer needs the key itself to register. Treat `ks.cfg` as a secret either way: the hashes can be attacked offline and the key registers machines to your Red Hat account.

- Admin and root passwords: 24 characters, mixed case, digits and symbols, hashed with SHA-512 crypt.
- Boot loader password: 28 alphanumeric characters, hashed as GRUB PBKDF2-SHA512. Alphanumeric because GRUB's prompt uses a US keyboard layout, where symbol keys sit elsewhere.

Press Enter to accept a shown default. Type `none` to lock root, skip the boot loader password, install no SSH key, skip the hostname, or skip the first-boot playbook. Leave the org ID blank to skip registration.

Read the script before piping it to bash. It reads your terminal and writes two local files. A clone works the same way: `./render_ks.sh` uses the template beside it, and offers the clone's own repository and branch as the place the new machine pulls `first_boot.yaml` from (as an `https://` address with any user name or token removed, since the new machine has no SSH key for GitHub and the address is written into `ks.cfg`). If you are piping from a branch other than `main`, point it at that branch first: `export KS_REPO_RAW=https://raw.githubusercontent.com/CorruptBandit/rhel-kickstart/<branch>`, and fetch the script from the same branch.

Any `KS_*` variable already set in the environment is used without prompting, which is how you script it: `KS_ADMIN_USERNAME`, `KS_ADMIN_PASSWORD_HASH`, `KS_ROOT_PASSWORD_HASH`, `KS_GRUB_PASSWORD_HASH`, `KS_ADMIN_SSH_PUBKEY`, `KS_HOSTNAME`, `KS_RHSM_ORG`, `KS_RHSM_ACTIVATION_KEY`, `KS_INSTALL_DISK`, `KS_SCAP_PROFILE`, `KS_PLAYBOOK_REPO` and `KS_PLAYBOOK_BRANCH`. Set a variable to the empty string to choose "none" for it. `KS_OUT` and `KS_CREDS` set the output paths, and `KS_JOURNAL_UPLOAD_URL`, `KS_LANG`, `KS_KEYBOARD` and `KS_TIMEZONE` override their defaults.

The script stops with a message and a non-zero exit, writing nothing, when:

- a value it needs is not in the environment and there is no terminal to ask on (the message names the variable);
- `KS_RHSM_ORG` is set but there is no activation key;
- no tool on the machine can make a SHA-512 crypt (`$6$`) password hash, or the GRUB hash cannot be made. It needs `openssl` 1.1.1 or newer (or `mkpasswd`), and `python3` to generate passwords. It is written for Linux (Debian, RHEL). On macOS the system `openssl` cannot make these hashes, so install Homebrew's (`brew install openssl`); without it the script stops rather than produce a hash that would lock you out;
- a hash you supply yourself is not a real hash (`$6$...`, or `grub.pbkdf2.sha512...` for GRUB);
- `KS_ADMIN_SSH_PUBKEY` is neither a readable public key file nor a public key (a mistyped path, or the private key);
- a value holds characters that would break the kickstart line it lands in: a line break anywhere, quotes or spaces in most values, `%` or `$` in the playbook repository or branch;
- the template uses a variable or syntax the script does not know.

### Template variables

| Template var | Default | If empty |
|---|---|---|
| `admin_username`, `admin_password_hash` | *required* | |
| `admin_ssh_pubkey` | | no `sshkey` line |
| `hostname` | `homelab.home.arpa` | left to DHCP |
| `rhsm_org`, `rhsm_activation_key` | | no registration, no Insights |
| `install_disk` | | automatic choice, which stops if unsure (see [Which disk](#which-disk)) |
| `root_password_hash` | | root locked (CIS single-user-mode rule fails) |
| `grub_password_hash` | | no boot loader password (CIS rule fails) |
| `journal_upload_url` | | journal upload off: `systemd-journal-remote` not installed, nothing configured (CIS rule fails; see Remote logging) |
| `scap_profile` | `cis_server_l1` (short name or full `xccdf_...` ID) | |
| `playbook_repo`, `playbook_branch` | this repo, `main` | no first-boot unit |
| `lang`, `keyboard`, `timezone` | `en_GB.UTF-8`, `--vckeymap=uk --xlayouts='gb'`, `Europe/London` | |

## Deliver it (USB)

Format a **second** USB stick with the label `OEMDRV`, copy `ks.cfg` onto it, and plug it in alongside the RHEL 10 install media. Anaconda picks it up with no boot option.

- Linux: `mkfs.vfat -n OEMDRV /dev/sdX1`
- macOS: `diskutil eraseDisk MS-DOS OEMDRV MBR /dev/diskN`

**The two sticks together are a loaded tool: any machine booted from them is wiped and reinstalled with no question asked.**

- Plug them only into the machine you mean to reinstall, and only when you mean to.
- **Pull both sticks out as soon as the install has finished** and the machine restarts. The install ends with an automatic reboot, and if the firmware prefers USB over the internal disk, that reboot, or any later one, starts the installer again and reinstalls from scratch. Check the boot order, or be there to pull the sticks.
- Afterwards wipe the `OEMDRV` stick (reformat it) or lock it away. `ks.cfg` on it holds the password hashes and, if you register, the Red Hat activation key, in a file anyone can read.
- Delete `ks.cfg` and `ks_credentials.txt` from the machine you rendered them on once the passwords are in your password manager.

## With Packer

Pass the template variables to `templatefile()`:

```hcl
"ks.cfg" = templatefile("ks.cfg.pkrtpl.hcl", {
  lang = "en_GB.UTF-8", keyboard = "--vckeymap=uk --xlayouts='gb'", timezone = "Europe/London"
  admin_username = var.username, admin_password_hash = local.admin_password_hash
  admin_ssh_pubkey = var.admin_ssh_pubkey, hostname = var.hostname
  rhsm_org = var.rhsm_org, rhsm_activation_key = var.rhsm_activation_key
  root_password_hash = local.root_password_hash, grub_password_hash = local.grub_password_hash
  journal_upload_url = var.journal_upload_url
  install_disk = var.install_disk, scap_profile = var.scap_profile, playbook_repo = var.playbook_repo, playbook_branch = var.playbook_branch
})
```

All sixteen variables must be passed, as `templatefile()` fails on a missing one; pass `""` for those you do not use (root locked, no boot loader password, no journal upload, automatic disk choice). `render_ks.sh` checks the values it is given (hash formats, the SSH key, the characters allowed in the disk name); Packer does not, so check them yourself.

## Notes

- **`ks.cfg` contains secrets.** Never commit it or host it publicly. This repo holds only the template.
- **Install source:** with RHSM values set, packages come from the Red Hat CDN. Without them you need the full DVD ISO.
- **Which disk:** see [Which disk](#which-disk) below. Only one disk is ever used and every other disk is ignored.
- **Disk layout:** single-disk LVM by percentage, with separate mounts for CIS Level 1 (`/home`, `/var`, `/var/log`, `/var/log/audit`, `/tmp`, `/var/tmp`) and about 6% left unallocated. XFS can't shrink, so grow later with `lvextend -r`. Use a disk of 100 GiB or more.
- **Hardening** runs once in `%post`, the native RHEL 10 way: `oscap xccdf eval --remediate` against `/usr/share/xml/scap/ssg/content/ssg-rhel10-ds.xml`. RHEL 10 removed the installer's OSCAP addon, and the SSG *Ansible* playbooks need running services that the installer chroot does not have, so the bash remediation is the one that works here. Afterwards read `/root/scap_report.html`, and `/root/ks_post.log` for the line starting `SCAP RESULT:`. Exit 0 means every rule passes and 2 means the remediation ran and some rules still fail, which is normal. Anything else means the hardening did not run or did not finish: the install still completes, but the log says `SCAP RESULT: FAILED` in a banner and the file `/root/SCAP_HARDENING_FAILED` is left behind, so check for that file after an install. Re-scan any time with:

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
- **Remote logging:** off. `journal_upload_url` is empty by default, so `systemd-journal-remote` is not installed, `systemd-journal-upload` is not configured, and the CIS rule that wants remote logging fails knowingly. This is one switch, set at render time: give `KS_JOURNAL_UPLOAD_URL` a receiver's address (for example `http://loghost.home.arpa:19532`, or `http://10.0.2.2:19532` to reach your workstation from a QEMU user-mode VM) and the kickstart installs the package, writes the URL to `/etc/systemd/journal-upload.conf.d/10-url.conf` and enables the service. `first_boot.yaml` follows the same switch: with that file present it leaves the upload alone, and without it, it stops and disables `systemd-journal-upload` if the unit exists at all. The receiver must be another host or a container, never this host's own `systemd-journal-remote.socket`, which stays masked as the neighbouring CIS rule wants. This repository does not ship a receiver; use `systemd-journal-remote` on the receiving side.
- **First boot:** retries every 30s for about 10 minutes if the network or repo is not ready, then waits for the next boot (it keeps trying until it succeeds once). `systemctl status first-boot` and `journalctl -u first-boot -o cat`.
- **Kickstart copies in `/root`:** the installer leaves `/root/original-ks.cfg` and `/root/anaconda-ks.cfg` behind, holding the password hashes and the activation key. They are removed without needing the network: the kickstart's `%post` deletes them if they exist yet, and installs `kickstart-scrub.service`, which deletes them on every boot when either is present (the installer can write them after `%post` has run). `first_boot.yaml` removes them as well. Check with `ls /root/*ks.cfg` after the first boot; it should find nothing.

## Which disk

The kickstart erases exactly one disk (`zerombr`, `clearpart --all`) and tells the installer to ignore every other disk, so data disks and a NAS array are never touched. Which disk that is gets decided by a `%pre` script before anything is written. It either finds a disk it is sure about or **stops the install with a message listing the disks it saw**. Nothing has been written at that point; fix the cause or pin the disk, render again and reboot the installer.

### Pinned: `KS_INSTALL_DISK` (recommended on any machine with data disks)

Set `KS_INSTALL_DISK` (template variable `install_disk`) when rendering and that disk is the only one accepted. If it is not in the machine, because the system disk died or was replaced, the install stops and no other disk is used. Accepted forms:

- a `/dev/disk/by-id/...` path, or just the name after `by-id/`;
- the disk's exact serial number or WWN, as `lsblk` prints them.

It must name a whole disk, not a partition (no `-part1`), and a serial that matches two disks is refused. Kernel names are refused: they move between boots, and with the system disk gone `sda` can be a data disk. A path such as `/dev/sda` or `/dev/nvme0n1` is rejected by the render script and again by the installer, and a bare `sda` matches no by-id name or serial, so the install stops. The stick labelled `OEMDRV` is refused too. A pinned disk is otherwise used whatever is on it, so check the name.

To find the name, on the running machine (or in the installer's shell):

```bash
lsblk -d -o NAME,SIZE,MODEL,SERIAL,WWN,TRAN     # which disk is the system disk, and its serial
ls -l /dev/disk/by-id/ | grep -v -- -part       # the by-id names, each pointing at sda, nvme0n1, ...
```

Pick the `ata-<model>_<serial>` or `nvme-<model>_<serial>` entry that points at the system disk, for example `KS_INSTALL_DISK=/dev/disk/by-id/nvme-Samsung_SSD_980_1TB_S64ANX0R123456`. These names are built from the model and serial, so they follow the disk whatever order the disks appear in. When you replace the system disk, render a new `ks.cfg` with the new disk's name.

### Automatic: `KS_INSTALL_DISK` empty

1. Candidates are whole disks that are not USB, not read-only, not empty card-reader slots and not ISO images, so the install stick and the `OEMDRV` stick are never candidates.
2. If there is exactly one candidate it is chosen. Otherwise, if exactly one candidate is an SSD (non-rotational), that one is chosen. Otherwise the install stops (two SSDs, or several hard disks and no SSD).
3. The chosen disk is then inspected, and the install goes ahead only if the disk is one of:
   - **blank**: no partitions, no partition table and no filesystem, RAID, LVM or other signature. `lsblk` must show nothing, and `blkid -p`, reading the disk itself, must answer "nothing found". A disk with an empty or damaged partition table, or with conflicting signatures, is not blank;
   - **a previous install of this kickstart**: two or three partitions, of which the small ones (2 GiB or less) are unformatted, `vfat` or `xfs` (BIOS boot, EFI, `/boot`), and one is an LVM physical volume that is the only one in a volume group named `vg0` holding exactly this kickstart's eight logical volumes (`swap`, `root`, `home`, `var`, `var_log`, `var_audit`, `tmp`, `var_tmp`).

   Anything else stops the install: an md RAID member, a ZFS or btrfs disk, a LUKS container, a filesystem on the disk or on a large partition, an LVM volume group with another name, a `vg0` that spans disks or holds other volumes, or a disk whose LVM details cannot be read. The rule is "blank or recognisably ours", not a list of known data formats, so an unknown format stops it too.

So a clean single-SSD machine installs as before, and so does a reinstall over a machine this kickstart built. What changed is the dangerous case: if the system SSD is dead or missing, the "only disk" or "only SSD" left may be a data disk, and the install now stops instead of erasing it.

Limits worth knowing:

- The automatic rule also stops for a system disk that holds something else: another operating system, a factory-formatted new disk, a disk with only an empty partition table, a half-finished install, or a `vg0` you have since added volumes to. Pin the disk (or wipe it yourself with `wipefs -a`) to install there.
- A disk with data but no recognisable signature at all (a raw device used directly by some software) looks blank. The pin is the only complete protection, which is why it is recommended.
- A blank spare disk can be chosen when it is the only candidate or the only SSD. Nothing is lost, but the system lands on the spare.
- When it stops, the `%pre` script prints the reason, each candidate disk with what was found on it, and the full disk table; with `--erroronfail` the installer halts and is expected to show that output on its error screen.
- The selection logic has been tested only against simulated disk listings, not by a real install. Try a newly rendered `ks.cfg` on a VM, or with the data disks unplugged, before trusting it with the array attached.
