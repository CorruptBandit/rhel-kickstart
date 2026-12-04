#!/usr/bin/env bash
# Render ks.cfg.pkrtpl.hcl into a kickstart from KS_* environment variables.
# Prompts for the secrets. Run from a clone, or:  curl -fsSL <raw-url>/scripts/render_ks.sh | bash
set -euo pipefail

REPO_RAW="${KS_REPO_RAW:-https://raw.githubusercontent.com/CorruptBandit/rhel10-kickstart/main}"
OUT="${KS_OUT:-ks.cfg}"

# Prompts read from the terminal (stdin is the script itself when piped from curl).
# Any KS_* variable already set in the environment is used as-is and not asked.
need_tty() { ( : </dev/tty ) 2>/dev/null || { echo "No terminal for prompts: set the KS_* variables instead" >&2; exit 1; }; }

# ask VAR "Prompt" [default] [secret]
ask() {
  local name="$1" prompt="$2" def="${3:-}" secret="${4:-}" reply=""
  [ "${!name+set}" = set ] && return 0
  need_tty
  if [ -n "$def" ]; then prompt="$prompt [$def]"; fi
  if [ -n "$secret" ]; then
    printf '%s: ' "$prompt" >/dev/tty; IFS= read -rs reply </dev/tty; printf '\n' >/dev/tty
  else
    printf '%s: ' "$prompt" >/dev/tty; IFS= read -r reply </dev/tty
  fi
  export "$name=${reply:-$def}"
}

# SHA-512 crypt hash of stdin, using whatever is available (macOS openssl lacks -6)
hash_pw() {
  local pw out o
  pw="$(cat)"
  for o in openssl "$(brew --prefix openssl 2>/dev/null)/bin/openssl"; do
    out="$(printf '%s\n' "$pw" | "$o" passwd -6 -stdin 2>/dev/null)" && [ "${out#\$6\$}" != "$out" ] && { echo "$out"; return; }
  done
  if command -v mkpasswd >/dev/null; then printf '%s\n' "$pw" | mkpasswd -m sha-512 -s && return; fi
  printf '%s\n' "$pw" | python3 -c 'import crypt,sys; print(crypt.crypt(sys.stdin.readline().rstrip("\n"), crypt.mksalt(crypt.METHOD_SHA512)))' 2>/dev/null && return
  return 1
}

ask KS_ADMIN_USERNAME "Admin username" admin
if [ -z "${KS_ADMIN_PASSWORD_HASH:-}" ]; then
  need_tty
  while :; do
    ask_pw=""; ask_pw2=""
    printf 'Admin password: ' >/dev/tty; IFS= read -rs ask_pw </dev/tty; printf '\n' >/dev/tty
    printf 'Confirm password: ' >/dev/tty; IFS= read -rs ask_pw2 </dev/tty; printf '\n' >/dev/tty
    [ -n "$ask_pw" ] && [ "$ask_pw" = "$ask_pw2" ] && break
    echo "Passwords empty or different, try again" >/dev/tty
  done
  if KS_ADMIN_PASSWORD_HASH="$(printf '%s' "$ask_pw" | hash_pw)" && [ -n "$KS_ADMIN_PASSWORD_HASH" ]; then
    export KS_ADMIN_PASSWORD_HASH
  else
    echo "Could not hash the password here." >/dev/tty
    unset KS_ADMIN_PASSWORD_HASH; ask KS_ADMIN_PASSWORD_HASH 'Paste a $6$ hash (openssl passwd -6)' "" secret
  fi
  unset ask_pw ask_pw2
fi
ask KS_ADMIN_SSH_PUBKEY "SSH public key, or path to a .pub file (blank to skip)"
if [ -f "${KS_ADMIN_SSH_PUBKEY/#\~/$HOME}" ]; then export KS_ADMIN_SSH_PUBKEY="$(head -n1 "${KS_ADMIN_SSH_PUBKEY/#\~/$HOME}")"; fi
ask KS_HOSTNAME "Hostname (none = from DHCP)" homelab.home.arpa
ask KS_RHSM_ORG "Red Hat org ID (blank to skip registration)"
if [ -n "${KS_RHSM_ORG:-}" ]; then ask KS_RHSM_ACTIVATION_KEY "Red Hat activation key" "" secret; else export KS_RHSM_ACTIVATION_KEY=""; fi
ask KS_INSTALL_DISK "Install disk, e.g. /dev/disk/by-id/ata-... (blank = auto-detect the SSD)"
ask KS_SCAP_PROFILE "SCAP profile" cis_server_l1
ask KS_PLAYBOOK_REPO "first-boot playbook repo (none to skip)" "https://github.com/CorruptBandit/rhel10-kickstart.git"
ask KS_PLAYBOOK_BRANCH "Playbook branch" main
for v in KS_HOSTNAME KS_PLAYBOOK_REPO; do [ "${!v}" = none ] && export "$v="; done

# Not prompted; override via environment if needed
export KS_LANG="${KS_LANG:-en_GB.UTF-8}"
export KS_KEYBOARD="${KS_KEYBOARD:---vckeymap=uk --xlayouts='gb'}"
export KS_TIMEZONE="${KS_TIMEZONE:-Europe/London}"

[ -n "$KS_ADMIN_USERNAME" ] && [ -n "$KS_ADMIN_PASSWORD_HASH" ] || { echo "Username and password are required" >&2; exit 1; }

# Use the local template if run from a clone, otherwise download it
here=""
[[ -n "${BASH_SOURCE[0]:-}" ]] && here="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ -n "$here" && -f "$here/ks.cfg.pkrtpl.hcl" ]]; then
  tpl="$(cat "$here/ks.cfg.pkrtpl.hcl")"
else
  tpl="$(curl -fsSL "$REPO_RAW/ks.cfg.pkrtpl.hcl")"
fi

# Minimal renderer for the two things the template uses:
#   ${name}                               -> $KS_NAME
#   %{ if a != "" && b != "" ~} ... %{ endif ~}   (no nesting)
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
/^%[{] *endif/ { skip = 0; next }
skip { next }
{ print subst($0) }
' > "$OUT"

if grep -qE '\$\{[A-Za-z_]+\}|^%\{' "$OUT"; then
  echo "Unrendered template syntax left in $OUT" >&2; rm -f "$OUT"; exit 1
fi
echo "Wrote $OUT"
