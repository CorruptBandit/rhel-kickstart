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

# Access: root locked, one wheel user with a key and password hash
rootpw --lock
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
# install_disk wins if set; otherwise use the only non-USB disk, or else the only SSD.
disk="${install_disk}"
echo "%pre: disks seen:" >&2; lsblk -d -o NAME,SIZE,ROTA,TRAN,TYPE >&2
if [ -z "$disk" ]; then
  all=0; ssd=0
  while read -r line; do
    eval "$line"
    [ "$TYPE" = disk ] && [ "$TRAN" != usb ] || continue
    all=$((all+1)); any=$(basename "$NAME")
    if [ "$ROTA" = 0 ]; then ssd=$((ssd+1)); fast=$(basename "$NAME"); fi
  done < <(lsblk -dnpP -o NAME,ROTA,TRAN,TYPE)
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
ansible-core
rhc-worker-playbook
scap-security-guide
git-core
%end

%post --log=/root/ks_post.log
%{ if rhsm_org != "" && hostname != "" ~}
# Insights stored the pre-hostname name at registration; set the real one
insights-client --display-name "${hostname}" || echo "could not set Insights display name"
%{ endif ~}
# 1. SCAP hardening (rhc-worker-playbook supplies ansible.posix / community.general)
# Ansible refuses to run without a UTF-8 locale, and the installer chroot has none
export LANG=C.UTF-8 LC_ALL=C.UTF-8
ANSIBLE_COLLECTIONS_PATH=/usr/share/rhc-worker-playbook/ansible/collections/ansible_collections/ \
  ansible-playbook -i localhost, -c local \
  /usr/share/scap-security-guide/ansible/rhel10-playbook-${scap_profile}.yml \
  || echo "SCAP remediation reported errors - see above"

%{ if playbook_repo != "" ~}
# 2. First boot: ansible-pull once, after the network is up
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
