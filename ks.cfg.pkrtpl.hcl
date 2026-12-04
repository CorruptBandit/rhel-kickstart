# RHEL 10 unattended kickstart (Packer templatefile). Delivered on the OEMDRV CD. Assumes a single target disk.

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

# Target disk, chosen by the %pre script below so the other disks are never touched
%include /tmp/disk.ks

# Separate mounts so the partition rules in CIS/STIG profiles can pass
zerombr
clearpart --all --initlabel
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
# Install onto exactly one disk and ignore all others (the HDDs keep their data).
# install_disk wins if set; otherwise use the only real disk (not USB, ISO or RAM), or else the only SSD.
disk="${install_disk}"
echo "%pre: disks seen:" >&2; lsblk -d -o NAME,SIZE,ROTA,TRAN,TYPE,RO,FSTYPE >&2
if [ -z "$disk" ]; then
  all=0; ssd=0
  while read -r line; do
    eval "$line"
    case "$NAME" in /dev/zram*|/dev/ram*|/dev/loop*|/dev/nbd*) continue ;; esac
    [ "$TYPE" = disk ] && [ "$TRAN" != usb ] || continue
    # skip ISO images attached as disks (install media, OEMDRV)
    if [ "$RO" = 1 ] || [ "$FSTYPE" = iso9660 ]; then continue; fi
    all=$((all+1)); any=$(basename "$NAME")
    if [ "$ROTA" = 0 ]; then ssd=$((ssd+1)); fast=$(basename "$NAME"); fi
  done < <(lsblk -dnpP -o NAME,ROTA,TRAN,TYPE,RO,FSTYPE)
  if [ "$all" -eq 1 ]; then disk="$any"
  elif [ "$ssd" -eq 1 ]; then disk="$fast"
  else echo "Cannot pick the install disk ($all disks, $ssd SSDs): set install_disk" >&2; exit 1
  fi
fi
echo "%pre: install disk: $disk" >&2
echo "ignoredisk --only-use=$disk" > /tmp/disk.ks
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
# Ship journald to a remote receiver. The receiver lives elsewhere, so this host's own
# journal-remote socket stays masked above and both CIS log rules are satisfied.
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
echo "oscap exit $? (0 = all rules pass, 2 = some rules still fail; see /root/scap_report.html)"

%{ if playbook_repo != "" ~}
# 3. First boot: ansible-pull once, after the network is up
cat > /etc/systemd/system/first_boot_ansible.service <<'EOF'
[Unit]
Description=First boot ansible-pull
Wants=network-online.target
After=network-online.target
ConditionPathExists=!/var/lib/first_boot_ansible.done
# Retry every 30s for ~10 min (network-online does not guarantee DNS/GitHub is reachable)
StartLimitIntervalSec=1h
StartLimitBurst=20

[Service]
Type=oneshot
Restart=on-failure
RestartSec=30
ExecStart=/usr/bin/ansible-pull -U ${playbook_repo} -C ${playbook_branch} -d /var/lib/first_boot_ansible first_boot.yaml
ExecStartPost=/usr/bin/touch /var/lib/first_boot_ansible.done

[Install]
WantedBy=multi-user.target
EOF
systemctl enable first_boot_ansible.service
%{ endif ~}
%end
