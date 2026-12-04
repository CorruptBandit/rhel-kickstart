#!/usr/bin/env bash
# Render ks.cfg.pkrtpl.hcl into a kickstart.
# Prompts for what it needs; blank answers generate strong secrets and write them to
# ks_credentials.txt.  Run from a clone, or:  curl -fsSL <raw-url>/scripts/render_ks.sh | bash
set -euo pipefail

REPO_RAW="${KS_REPO_RAW:-https://raw.githubusercontent.com/CorruptBandit/rhel-kickstart/main}"
OUT="${KS_OUT:-ks.cfg}"
CREDS="${KS_CREDS:-ks_credentials.txt}"

# Prompts read the terminal, because stdin is the script itself when piped from curl.
# Any KS_* variable already set in the environment is used as-is and never asked for.
need_tty() { ( : </dev/tty ) 2>/dev/null || { echo "No terminal for prompts: set the KS_* variables instead" >&2; exit 1; }; }

# ask VAR "Prompt" [default]
ask() {
  local name="$1" prompt="$2" def="${3:-}" reply=""
  [ "${!name+set}" = set ] && return 0
  need_tty
  [ -n "$def" ] && prompt="$prompt [$def]"
  printf '%s: ' "$prompt" >/dev/tty; IFS= read -r reply </dev/tty
  export "$name=${reply:-$def}"
}

# ask_secret "Prompt" [noconfirm] -> echoes the typed value, empty if the user just pressed Enter
ask_secret() {
  local prompt="$1" noconfirm="${2:-}" a b
  while :; do
    printf '%s: ' "$prompt" >/dev/tty; IFS= read -rs a </dev/tty; printf '\n' >/dev/tty
    [ -z "$a" ] && { printf '%s' ""; return; }
    [ -n "$noconfirm" ] && { printf '%s' "$a"; return; }
    printf 'Confirm: ' >/dev/tty; IFS= read -rs b </dev/tty; printf '\n' >/dev/tty
    [ "$a" = "$b" ] && { printf '%s' "$a"; return; }
    echo "They do not match, try again." >/dev/tty
  done
}

# gen_password [length] [alnum]  - strong random, one of each character class
gen_password() {
  command -v python3 >/dev/null || { echo "python3 is needed to generate passwords; supply your own instead" >&2; exit 1; }
  PWLEN="${1:-24}" PWALNUM="${2:-}" python3 -c '
import os, secrets, string
n = int(os.environ["PWLEN"])
pools = [string.ascii_lowercase, string.ascii_uppercase, string.digits]
if not os.environ.get("PWALNUM"):
    pools.append("!#%^*-_=+?")          # no quotes, backslash or shell metacharacters
alpha = "".join(pools)
while True:
    pw = "".join(secrets.choice(alpha) for _ in range(n))
    if all(any(c in p for c in pw) for p in pools):
        print(pw); break
'
}

# SHA-512 crypt hash of stdin (macOS system openssl lacks passwd -6, Homebrew openssl has it)
hash_pw() {
  local pw out o
  pw="$(cat)"
  for o in openssl "$(brew --prefix openssl 2>/dev/null)/bin/openssl"; do
    out="$(printf '%s\n' "$pw" | "$o" passwd -6 -stdin 2>/dev/null)" && [ "${out#\$6\$}" != "$out" ] && { printf '%s' "$out"; return; }
  done
  command -v mkpasswd >/dev/null && { printf '%s\n' "$pw" | mkpasswd -m sha-512 -s && return; }
  printf '%s' "$pw" | python3 -c 'import crypt,sys; print(crypt.crypt(sys.stdin.read(), crypt.mksalt(crypt.METHOD_SHA512)))' 2>/dev/null && return
  return 1
}

# GRUB2 PBKDF2 hash of $1, matching grub2-mkpasswd-pbkdf2 (sha512, 10000 rounds, 64-byte salt)
grub_hash() {
  local g
  for g in grub2-mkpasswd-pbkdf2 grub-mkpasswd-pbkdf2; do
    command -v "$g" >/dev/null && { printf '%s\n%s\n' "$1" "$1" | "$g" 2>/dev/null | awk '/grub\.pbkdf2/{print $NF}' && return; }
  done
  GPW="$1" python3 -c '
import binascii, hashlib, os
salt = os.urandom(64)
dk = hashlib.pbkdf2_hmac("sha512", os.environ["GPW"].encode(), salt, 10000, 64)
print("grub.pbkdf2.sha512.10000.%s.%s" % (binascii.hexlify(salt).decode().upper(),
                                          binascii.hexlify(dk).decode().upper()))
'
}

# Fetched before prompting, so a wrong repo or branch fails before you type anything
# Use the local template when run from a clone, otherwise fetch it
here=""
[ -n "${BASH_SOURCE[0]:-}" ] && here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [ -n "$here" ] && [ -f "$here/ks.cfg.pkrtpl.hcl" ]; then
  tpl="$(cat "$here/ks.cfg.pkrtpl.hcl")"
else
  tpl="$(curl -fsSL "$REPO_RAW/ks.cfg.pkrtpl.hcl")" || {
    echo "Could not fetch $REPO_RAW/ks.cfg.pkrtpl.hcl" >&2
    echo "If your repo or branch differs, set KS_REPO_RAW to the raw URL of the directory holding ks.cfg.pkrtpl.hcl, e.g." >&2
    echo "  export KS_REPO_RAW=https://raw.githubusercontent.com/<owner>/<repo>/<branch>" >&2
    exit 1
  }
fi


# The playbook lives in this same repo, so default it to wherever the template came from:
# the git clone when run from one, otherwise parsed out of KS_REPO_RAW.
default_repo="https://github.com/CorruptBandit/rhel-kickstart.git"
default_branch="main"
if [[ "$REPO_RAW" =~ ^https://raw\.githubusercontent\.com/([^/]+)/([^/]+)/(.+)$ ]]; then
  default_repo="https://github.com/${BASH_REMATCH[1]}/${BASH_REMATCH[2]}.git"
  default_branch="${BASH_REMATCH[3]}"
fi
if [ -n "$here" ] && git -C "$here" rev-parse --git-dir >/dev/null 2>&1; then
  u="$(git -C "$here" remote get-url origin 2>/dev/null)" && [ -n "$u" ] && default_repo="$u"
  b="$(git -C "$here" symbolic-ref --short -q HEAD 2>/dev/null)" && [ -n "$b" ] && default_branch="$b"
fi

generated=""
note() { generated="$generated$1"$'\n'; }

ask KS_ADMIN_USERNAME "Admin username" admin

if [ "${KS_ADMIN_PASSWORD_HASH+set}" != set ]; then
  need_tty
  pw="$(ask_secret "Password for ${KS_ADMIN_USERNAME} (blank = generate one)")"
  [ -z "$pw" ] && { pw="$(gen_password 24)"; note "${KS_ADMIN_USERNAME} password: $pw"; }
  KS_ADMIN_PASSWORD_HASH="$(printf '%s' "$pw" | hash_pw)" || { echo "Could not hash the password here" >&2; exit 1; }
  export KS_ADMIN_PASSWORD_HASH; unset pw
fi

if [ "${KS_ROOT_PASSWORD_HASH+set}" != set ]; then
  need_tty
  pw="$(ask_secret "Root password, for single-user mode only (blank = generate, 'none' = lock root)")"
  if [ "$pw" = none ]; then
    export KS_ROOT_PASSWORD_HASH=""
  else
    [ -z "$pw" ] && { pw="$(gen_password 24)"; note "root password: $pw"; }
    KS_ROOT_PASSWORD_HASH="$(printf '%s' "$pw" | hash_pw)" || { echo "Could not hash the root password here" >&2; exit 1; }
    export KS_ROOT_PASSWORD_HASH
  fi
  unset pw
fi

if [ "${KS_GRUB_PASSWORD_HASH+set}" != set ]; then
  need_tty
  # alphanumeric only: GRUB's prompt uses a US layout, where symbol keys move
  pw="$(ask_secret "Boot loader password (blank = generate, 'none' = skip)")"
  if [ "$pw" = none ]; then
    export KS_GRUB_PASSWORD_HASH=""
  else
    [ -z "$pw" ] && { pw="$(gen_password 28 alnum)"; note "GRUB password: $pw"; }
    export KS_GRUB_PASSWORD_HASH="$(grub_hash "$pw")"
  fi
  unset pw
fi

ssh_pubkey_default=""
[ -f "$HOME/.ssh/id_ed25519.pub" ] && ssh_pubkey_default="~/.ssh/id_ed25519.pub"
ask KS_ADMIN_SSH_PUBKEY "SSH public key, or path to a .pub file (blank to skip)" "$ssh_pubkey_default"
if [ -f "${KS_ADMIN_SSH_PUBKEY/#\~/$HOME}" ]; then
  export KS_ADMIN_SSH_PUBKEY="$(head -n1 "${KS_ADMIN_SSH_PUBKEY/#\~/$HOME}")"
fi
ask KS_HOSTNAME "Hostname ('none' = from DHCP)" homelab.home.arpa
ask KS_RHSM_ORG "Red Hat org ID (blank to skip registration)"
if [ -n "${KS_RHSM_ORG:-}" ]; then
  [ "${KS_RHSM_ACTIVATION_KEY+set}" = set ] || export KS_RHSM_ACTIVATION_KEY="$(ask_secret 'Red Hat activation key' noconfirm)"
else
  export KS_RHSM_ACTIVATION_KEY=""
fi
ask KS_INSTALL_DISK "Install disk, e.g. /dev/disk/by-id/ata-... (blank = auto-detect)"
ask KS_SCAP_PROFILE "SCAP profile" cis_server_l1
ask KS_PLAYBOOK_REPO "first-boot playbook repo ('none' to skip)" "$default_repo"
ask KS_PLAYBOOK_BRANCH "Playbook branch" "$default_branch"
for v in KS_HOSTNAME KS_PLAYBOOK_REPO; do [ "${!v}" = none ] && export "$v="; done

# Not prompted; override through the environment if you need to
export KS_LANG="${KS_LANG:-en_GB.UTF-8}"
export KS_KEYBOARD="${KS_KEYBOARD:---vckeymap=uk --xlayouts='gb'}"
export KS_TIMEZONE="${KS_TIMEZONE:-Europe/London}"
# A receiver must be listening here: a container on this host, or another machine.
# For a QEMU user-mode VM the workstation is 10.0.2.2.
export KS_JOURNAL_UPLOAD_URL="${KS_JOURNAL_UPLOAD_URL-http://127.0.0.1:19532}"

[ -n "$KS_ADMIN_USERNAME" ] && [ -n "$KS_ADMIN_PASSWORD_HASH" ] || { echo "Username and password are required" >&2; exit 1; }

# Minimal renderer for the two things the template uses:
#   ${name}                                      -> $KS_NAME
#   %{ if a != "" [&& b != ""] ~} .. %{ else ~} .. %{ endif ~}   (no nesting)
umask 077
printf '%s\n' "$tpl" | awk '
function val(n) { return ENVIRON["KS_" toupper(n)] }
function subst(s,   out, a, b) {
  out = ""
  while ((a = index(s, "${")) > 0) {
    b = index(substr(s, a), "}")
    out = out substr(s, 1, a - 1) val(substr(s, a + 2, b - 3))
    s = substr(s, a + b)
  }
  return out s
}
/^%[{] *if / {
  cond = $0
  sub(/^%[{] *if */, "", cond); sub(/ *~?[}] *$/, "", cond)
  n = split(cond, parts, / *&& */); ok = 1
  for (i = 1; i <= n; i++) { name = parts[i]; sub(/ *!= *"".*/, "", name); if (val(name) == "") ok = 0 }
  skip = !ok; next
}
/^%[{] *else/ { skip = ok; next }
/^%[{] *endif/ { skip = 0; next }
skip { next }
{ print subst($0) }
' > "$OUT"

if grep -qE '\$\{[A-Za-z_]+\}|^%\{' "$OUT"; then
  echo "Unrendered template syntax left in $OUT" >&2; rm -f "$OUT"; exit 1
fi
echo "Wrote $OUT"

if [ -n "$generated" ]; then
  { echo "Generated for ${KS_HOSTNAME:-this host} on $(date)"
    echo "Store these in your password manager, then delete this file."
    echo
    printf '%s' "$generated"
  } > "$CREDS"
  chmod 600 "$CREDS"
  echo "Wrote $CREDS with the generated passwords - save them somewhere safe."
fi
