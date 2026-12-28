# RHEL 10 unattended kickstart. Template in Packer templatefile() syntax; render_ks.sh renders it without Packer.
# Delivered as ks.cfg on a volume labelled OEMDRV (a second USB stick, or a CD image in a VM).
# It ERASES one disk with no confirmation. The machine may hold other disks (a NAS array): the %pre script
# below chooses the one install disk and stops the install when it is not sure. See "Which disk" in the README.
# Template rules: only plain variables and if / else / endif lines on a variable being non-empty are used,
# and render_ks.sh rejects anything else, so shell code in here must write $var, never the dollar-brace form.

text
eula --agreed
reboot

lang ${lang}
keyboard ${keyboard}
timezone ${timezone} --utc

network --bootproto=dhcp --device=link --activate --onboot=yes
%{ if hostname != "" ~}
network --hostname=${hostname}
%{ endif ~}
firewall --enabled --ssh
selinux --enforcing
firstboot --disable

# Access: root password only for single-user mode (never ssh), one wheel user with a key and password hash
%{ if root_password_hash != "" ~}
rootpw --iscrypted ${root_password_hash}
%{ else ~}
rootpw --lock
%{ endif ~}
user --name=${admin_username} --groups=wheel --iscrypted --password=${admin_password_hash}
%{ if admin_ssh_pubkey != "" ~}
sshkey --username=${admin_username} "${admin_ssh_pubkey}"
%{ endif ~}

%{ if rhsm_org != "" ~}
# Register + install from the CDN (no url/cdrom line, or it takes precedence over the CDN)
rhsm --organization="${rhsm_org}" --activation-key="${rhsm_activation_key}" --connect-to-insights
%{ endif ~}

# Target disk, chosen by the %pre script below so the other disks are never touched.
# The generated file holds two lines, both naming that one disk:
#   ignoredisk --only-use=<disk>
#   clearpart --all --initlabel --drives=<disk>
%include /tmp/disk.ks

# Separate mounts so the partition rules in CIS/STIG profiles can pass
zerombr
reqpart --add-boot
part pv.01 --size=1 --grow
volgroup vg0 pv.01
# Percentages of the volume group (swap is fixed). ~6% is left unallocated for lvextend later (XFS cannot shrink).
# On a ~500 GB disk this is about var 200 / home 150 / root 40 GiB. Use a test disk of 100 GiB or more.
logvol swap               --vgname=vg0 --name=swap       --fstype=swap --size=8192
logvol /                  --vgname=vg0 --name=root       --fstype=xfs  --percent=9
logvol /home              --vgname=vg0 --name=home       --fstype=xfs  --percent=32 --fsoptions="nodev,nosuid"
logvol /var               --vgname=vg0 --name=var        --fstype=xfs  --percent=43 --fsoptions="nodev,nosuid"
logvol /var/log           --vgname=vg0 --name=var_log    --fstype=xfs  --percent=3  --fsoptions="nodev,nosuid,noexec"
logvol /var/log/audit     --vgname=vg0 --name=var_audit  --fstype=xfs  --percent=2  --fsoptions="nodev,nosuid,noexec"
logvol /tmp               --vgname=vg0 --name=tmp        --fstype=xfs  --percent=3  --fsoptions="nodev,nosuid,noexec"
logvol /var/tmp           --vgname=vg0 --name=var_tmp    --fstype=xfs  --percent=2  --fsoptions="nodev,nosuid,noexec"

services --enabled=sshd,chronyd

%pre --interpreter=/bin/bash --erroronfail
# Choose the ONE disk this install erases, and stop when that is not certain. Every other disk is ignored.
#
#   Pinned (install_disk set): that disk and no other. Accepted forms: a /dev/disk/by-id/... path, the bare
#     by-id name, or a whole disk's exact serial number or WWN. If it is not present, or matches more
#     than one disk, or is not a writable whole disk, the install stops. Kernel names (/dev/sda) are
#     refused: they move between boots, and with the system disk gone sda can be a data disk.
#   Automatic (install_disk empty): candidates are whole disks that are not USB, read-only or ISO images.
#     Take the only candidate, or failing that the only non-rotational one. Then the chosen disk must be
#       blank - no partitions, no partition table and no filesystem, RAID, LVM or other signature:
#               blkid, reading the disk itself, must report that it finds nothing at all - or
#       own   - a previous install of this kickstart: two or three partitions, the small ones
#               (2 GiB or less) unformatted, vfat or xfs, and one LVM physical volume that alone holds
#               a volume group named vg0 containing exactly this kickstart's eight logical volumes.
#     Anything else is treated as a data disk and the install stops.
#
# Uses only bash, lsblk, blkid and lvm, one value per call, so nothing is parsed or eval'd.
pin='${install_disk}'
out=/tmp/disk.ks
report=""
verdict=""
why=""
rm -f "$out"
# let udev finish describing the disks before lsblk is asked about them
udevadm settle --timeout=30 >/dev/null 2>&1 || true

# col COLUMN DEVICE [extra lsblk flag letters]: one value, trimmed; empty when the device does not exist
col() { local v=""; read -r v _ < <(lsblk "-dnr$3" -o "$1" "$2" </dev/null 2>/dev/null); printf '%s' "$v"; }

stop() {
  {
    echo
    echo "%pre: INSTALL STOPPED. Nothing has been written to any disk."
    echo "%pre: $1"
    printf '%s' "$report"
    echo "%pre: To choose the disk yourself, render ks.cfg again with KS_INSTALL_DISK set to the disk's"
    echo "%pre: /dev/disk/by-id name (ls -l /dev/disk/by-id) or its serial number from the table above."
  } >&2
  exit 1
}

# Is this LVM physical volume the single PV of a vg0 that holds exactly this kickstart's volumes?
own_install() {
  local pv="$1" vg="" uuid="" u="" x="" pvc="" n=0
  command -v lvm >/dev/null 2>&1 || { why="the LVM tools are missing, so the volume group on $pv cannot be identified"; return 1; }
  read -r vg uuid _ < <(lvm pvs --noheadings -o vg_name,vg_uuid "$pv" </dev/null 2>/dev/null)
  if [ -z "$vg" ] || [ -z "$uuid" ]; then why="the volume group of LVM physical volume $pv could not be read"; return 1; fi
  if [ "$vg" != vg0 ]; then why="$pv belongs to volume group $vg, not to this kickstart's vg0"; return 1; fi
  while read -r u x _; do
    if [ "$u" = "$uuid" ]; then pvc="$x"; fi
  done < <(lvm vgs --noheadings -o vg_uuid,pv_count </dev/null 2>/dev/null)
  if [ "$pvc" != 1 ]; then why="volume group vg0 on $pv spans more than this one disk"; return 1; fi
  while read -r u x _; do
    [ "$u" = "$uuid" ] || continue
    case "$x" in
      swap|root|home|var|var_log|var_audit|tmp|var_tmp) n=$((n+1)) ;;
      *) why="volume group vg0 on $pv holds a logical volume ($x) that this kickstart does not create"; return 1 ;;
    esac
  done < <(lvm lvs --noheadings -o vg_uuid,lv_name </dev/null 2>/dev/null)
  if [ "$n" -ne 8 ]; then why="volume group vg0 on $pv holds $n of this kickstart's 8 logical volumes"; return 1; fi
  return 0
}

# classify DISK: sets verdict to blank, own, data or unknown, and why to the reason
classify() {
  local d="$1" n="" t="" fs="" sz="" self=0 parts=0 pvs=0 pv="" bad=""
  verdict=data; why=""
  while read -r n t _; do
    case "$t" in
      disk)
        if [ "$n" = "$d" ]; then self=1; fi
        fs=$(col FSTYPE "$n")
        if [ -n "$fs" ]; then bad="$bad$n itself carries a $fs signature; "; fi ;;
      part)
        parts=$((parts+1))
        fs=$(col FSTYPE "$n")
        case "$fs" in
          LVM2_member) pvs=$((pvs+1)); pv="$n" ;;
          ""|vfat|xfs)
            sz=$(col SIZE "$n" b)
            case "$sz" in ""|*[!0-9]*) sz=-1 ;; esac
            if [ "$sz" -lt 0 ] || [ "$sz" -gt 2147483648 ]; then
              if [ -n "$fs" ]; then bad="$bad$n is a $fs filesystem larger than a boot partition; "
              else bad="$bad$n is an unidentified partition larger than a boot partition; "; fi
            fi ;;
          *) bad="$bad$n carries a $fs signature; " ;;
        esac ;;
      lvm) ;;  # a logical volume: judged through its physical volume
      *) bad="$bad$n is an active $t device; " ;;
    esac
  done < <(lsblk -nrp -o NAME,TYPE "$d" 2>/dev/null)
  if [ "$self" != 1 ]; then verdict=unknown; why="lsblk could not describe it"; return; fi
  if [ -z "$bad" ] && [ "$parts" -eq 0 ]; then
    # Second opinion, read straight from the disk rather than from the udev database. Blank means blkid
    # says "nothing found" (exit 2, no output). Anything else is not blank: a signature, a partition
    # table the kernel did not use (a damaged GPT whose backup survives), conflicting signatures
    # (exit 8, which prints nothing), or no blkid to ask.
    command -v blkid >/dev/null 2>&1 || { why="blkid is missing, so the disk cannot be confirmed blank"; return; }
    fs=$(blkid -p "$d" </dev/null 2>/dev/null); rc=$?
    if [ -n "$fs" ]; then why="blkid finds something on it ($fs)"; return; fi
    if [ "$rc" -ne 2 ]; then why="blkid could not confirm it is blank (exit $rc)"; return; fi
    verdict=blank; why="no partitions, no partition table and no filesystem, RAID or LVM signature"; return
  fi
  if [ -n "$bad" ]; then why="$bad"; return; fi
  if [ "$pvs" -ne 1 ] || [ "$parts" -lt 2 ] || [ "$parts" -gt 3 ]; then
    why="it has $parts partition(s) and $pvs LVM physical volume(s), which is not the layout this kickstart makes"; return
  fi
  if own_install "$pv"; then verdict=own; why="a previous install of this kickstart (vg0 with exactly its 8 logical volumes)"; fi
}

echo "%pre: disks seen:" >&2
lsblk -d -o NAME,SIZE,ROTA,TRAN,TYPE,RO,FSTYPE,MODEL,SERIAL >&2

dev=""
if [ -n "$pin" ]; then
  id="$pin"
  case "$pin" in
    /dev/disk/by-id/*)
      id=$(basename "$pin")
      if [ "/dev/disk/by-id/$id" != "$pin" ]; then id=""; fi ;;
    /*) stop "The pinned install disk '$pin' is not a /dev/disk/by-id/ name. Names like /dev/sda move between boots and can land on a data disk, so they are refused." ;;
  esac
  case "$id" in ""|.|..|*/*) stop "The pinned install disk '$pin' is not a plain /dev/disk/by-id/ name or serial number." ;; esac
  case "$pin" in
    /*) dev=$(col NAME "/dev/disk/by-id/$id" p) ;;
    *)
      dev=$(col NAME "/dev/disk/by-id/$id" p)
      if [ -z "$dev" ]; then
        hits=0
        while read -r n _; do
          [ "$(col TYPE "$n")" = disk ] || continue
          if [ "$(col SERIAL "$n")" = "$pin" ] || [ "$(col WWN "$n")" = "$pin" ]; then hits=$((hits+1)); dev="$n"; fi
        done < <(lsblk -dnrp -o NAME 2>/dev/null)
        if [ "$hits" -gt 1 ]; then stop "The pinned install disk '$pin' matches $hits disks. Pin it by its /dev/disk/by-id name instead."; fi
      fi ;;
  esac
  if [ -z "$dev" ]; then stop "The pinned install disk '$pin' is not present in this machine. No other disk will be used."; fi
  if [ "$(col TYPE "$dev")" != disk ]; then stop "The pinned install disk '$pin' is $dev, which is not a whole disk (a partition, perhaps)."; fi
  if [ "$(col RO "$dev")" = 1 ]; then stop "The pinned install disk '$pin' ($dev) is read-only."; fi
  if [ "$(col FSTYPE "$dev")" = iso9660 ]; then stop "The pinned install disk '$pin' ($dev) is an ISO image (the install media?)."; fi
  # the stick that carries this kickstart is never the install disk
  while read -r n _; do
    if [ "$(col LABEL "$n")" = OEMDRV ]; then stop "The pinned install disk '$pin' ($dev) holds the OEMDRV volume this kickstart was read from."; fi
  done < <(lsblk -nrp -o NAME "$dev" 2>/dev/null)
  classify "$dev"
  echo "%pre: pinned install disk '$pin' is $dev ($verdict: $why)" >&2
else
  all=0; ssd=0; any=""; fast=""
  while read -r n _; do
    case "$n" in /dev/zram*|/dev/ram*|/dev/loop*|/dev/nbd*) continue ;; esac
    [ "$(col TYPE "$n")" = disk ] || continue
    [ "$(col TRAN "$n")" != usb ] || continue
    # skip read-only devices and ISO images attached as disks (install media, OEMDRV)
    [ "$(col RO "$n")" != 1 ] || continue
    [ "$(col FSTYPE "$n")" != iso9660 ] || continue
    # skip empty slots (a card reader with no card)
    [ "$(col SIZE "$n" b)" != 0 ] || continue
    all=$((all+1)); any="$n"
    if [ "$(col ROTA "$n")" = 0 ]; then ssd=$((ssd+1)); fast="$n"; fi
    classify "$n"
    report="$report%pre:   $n: $verdict - $why"$'\n'
  done < <(lsblk -dnrp -o NAME 2>/dev/null)
  if [ "$all" -eq 0 ]; then stop "No usable install disk found (USB, read-only and ISO devices are never used)."
  elif [ "$all" -eq 1 ]; then dev="$any"
  elif [ "$ssd" -eq 1 ]; then dev="$fast"
  else stop "Cannot pick the install disk: $all candidate disks, $ssd of them SSDs."
  fi
  classify "$dev"
  case "$verdict" in
    blank|own) echo "%pre: chose $dev automatically ($verdict: $why)" >&2 ;;
    *) stop "Refusing to erase $dev, the disk the automatic rule would pick: it is neither blank nor a previous install of this kickstart, so it may hold data. Found: $why (Is the system disk missing or dead?)" ;;
  esac
fi

name=$(col NAME "$dev")
if [ -z "$name" ]; then stop "Could not read the kernel name of $dev."; fi
echo "%pre: install disk: $name" >&2
printf 'ignoredisk --only-use=%s\nclearpart --all --initlabel --drives=%s\n' "$name" "$name" > "$out"
%end

%packages
@^minimal-environment
-rsyslog
ansible-core
openscap-scanner
%{ if journal_upload_url != "" ~}
systemd-journal-remote
%{ endif ~}
scap-security-guide
git-core
%end

%post --log=/root/ks_post.log
# 0. The installer leaves copies of this kickstart in /root. They hold the password hashes and, when
# registering, the Red Hat activation key. Remove them without needing the network: now, in case they
# exist already, and from a local unit on every boot, because the installer may write them after %post.
rm -f /root/original-ks.cfg /root/anaconda-ks.cfg
cat > /etc/systemd/system/kickstart-scrub.service <<'EOF'
[Unit]
Description=Remove the installer's kickstart copies from /root (they hold secrets)
ConditionPathExists=|/root/original-ks.cfg
ConditionPathExists=|/root/anaconda-ks.cfg

[Service]
Type=oneshot
ExecStart=/usr/bin/rm -f /root/original-ks.cfg /root/anaconda-ks.cfg

[Install]
WantedBy=multi-user.target
EOF
systemctl enable kickstart-scrub.service

%{ if rhsm_org != "" && hostname != "" ~}
# Insights stored the pre-hostname name at registration; set the real one
insights-client --display-name "${hostname}" || echo "could not set Insights display name"
%{ endif ~}
# 1. Close the CIS gaps the SSG bash remediation cannot fix by itself
# Password-change dates land in the future when the installer clock and the account creation disagree
for u in root ${admin_username}; do chage -d "$(date +%Y-%m-%d)" "$u" 2>/dev/null; done
# Limit Users' SSH Access (sshd takes the first value it sees, so this file must sort first)
printf 'AllowGroups wheel\n' > /etc/ssh/sshd_config.d/00-cis-user-access.conf
chmod 600 /etc/ssh/sshd_config.d/00-cis-user-access.conf
# Rules the remediation leaves to the admin
systemctl mask systemd-journal-remote.socket bluetooth.service
%{ if journal_upload_url != "" ~}
# Ship journald to a remote receiver. Off unless a URL was given at render time (the default is none).
# The receiver lives elsewhere, so this host's own journal-remote socket stays masked above and both
# CIS log rules are satisfied. first_boot.yaml reads this file: it leaves the upload alone when the
# file exists and makes sure the service is off when it does not.
mkdir -p /etc/systemd/journal-upload.conf.d
printf '[Upload]\nURL=%s\n' '${journal_upload_url}' > /etc/systemd/journal-upload.conf.d/10-url.conf
systemctl enable systemd-journal-upload.service
%{ endif ~}
%{ if grub_password_hash != "" ~}
# Boot loader password; 01_users in grub.cfg reads this file
printf 'GRUB2_PASSWORD=%s\n' '${grub_password_hash}' > /boot/grub2/user.cfg
chmod 600 /boot/grub2/user.cfg
%{ endif ~}

# 2. SCAP hardening, the native RHEL 10 way: bash remediation straight from the data stream.
# (RHEL 10 removed the installer's OSCAP addon, and the SSG Ansible playbooks need running services.)
profile="${scap_profile}"
case "$profile" in xccdf_*) ;; *) profile="xccdf_org.ssgproject.content_profile_$profile" ;; esac
oscap xccdf eval --profile "$profile" --remediate \
  --results /root/scap_results.xml --report /root/scap_report.html \
  /usr/share/xml/scap/ssg/content/ssg-rhel10-ds.xml
rc=$?
# The install carries on whatever happens, so make the outcome impossible to misread in /root/ks_post.log
rm -f /root/SCAP_HARDENING_FAILED
case "$rc" in
  0) echo "SCAP RESULT: oscap exit 0 - every rule passes" ;;
  2) echo "SCAP RESULT: oscap exit 2 - remediation ran, some rules still fail (normal; see /root/scap_report.html)" ;;
  *) echo "################################################################################"
     echo "SCAP RESULT: FAILED - oscap exit $rc. THE HARDENING DID NOT RUN OR DID NOT FINISH."
     echo "THIS SYSTEM IS NOT HARDENED. Read the oscap output above, then run the scan by hand."
     echo "################################################################################"
     echo "oscap exit $rc during the kickstart %post; see /root/ks_post.log" > /root/SCAP_HARDENING_FAILED ;;
esac

%{ if playbook_repo != "" ~}
# 3. First boot: ansible-pull once, after the network is up
cat > /etc/systemd/system/first-boot.service <<'EOF'
[Unit]
Description=First boot configuration (ansible-pull, runs once)
Wants=network-online.target
After=network-online.target
ConditionPathExists=!/var/lib/first-boot.done
# Retry every 30s for ~10 min (network-online does not guarantee DNS/GitHub is reachable)
StartLimitIntervalSec=1h
StartLimitBurst=20

[Service]
Type=oneshot
Restart=on-failure
RestartSec=30
ExecStart=/usr/bin/ansible-pull -U ${playbook_repo} -C ${playbook_branch} -d /var/lib/first-boot first_boot.yaml
ExecStartPost=/usr/bin/touch /var/lib/first-boot.done

[Install]
WantedBy=multi-user.target
EOF
systemctl enable first-boot.service
%{ endif ~}
%end
