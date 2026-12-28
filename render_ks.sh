#!/usr/bin/env bash
# Render ks.cfg.pkrtpl.hcl into a kickstart.
# Prompts for what it needs; blank answers generate strong secrets and write them to
# ks_credentials.txt.  Run from a clone (./render_ks.sh), or:  curl -fsSL <raw-url>/render_ks.sh | bash
#
# THE RENDERED ks.cfg ERASES A DISK WITHOUT ASKING when a machine boots the RHEL installer with it
# attached. Set KS_INSTALL_DISK to pin which disk; see "Which disk" in the README.
#
# Written for Linux (Debian, RHEL) and bash 3.2 or newer. Elsewhere it works only if a tool that can
# make SHA-512 crypt hashes is installed, and stops with a message when none is.
set -euo pipefail
umask 077   # everything written here holds secrets

REPO_RAW="${KS_REPO_RAW:-https://raw.githubusercontent.com/CorruptBandit/rhel-kickstart/main}"
OUT="${KS_OUT:-ks.cfg}"
CREDS="${KS_CREDS:-ks_credentials.txt}"

die() { echo "render_ks: $*" >&2; exit 1; }

# Prompts read the terminal, because stdin is the script itself when piped from curl.
# Any KS_* variable already set in the environment is used as-is and never asked for.
# need_tty WHAT: stop, naming what could not be asked for, when there is no terminal
need_tty() {
  ( : </dev/tty ) 2>/dev/null || die "no terminal to ask for $1: set it in the environment instead. Nothing was written."
}

# ask VAR "Prompt" [default]
ask() {
  local name="$1" prompt="$2" def="${3:-}" reply=""
  if [ "${!name+set}" = set ]; then export "${name?}"; return 0; fi
  need_tty "$name"
  [ -n "$def" ] && prompt="$prompt [$def]"
  printf '%s: ' "$prompt" >/dev/tty
  IFS= read -r reply </dev/tty || die "no answer for $name. Nothing was written."
  export "$name=${reply:-$def}"
}

# ask_secret "Prompt" [noconfirm] -> echoes the typed value, empty if the user just pressed Enter.
# Fails if the terminal cannot be read. Call it as  x="$(ask_secret ...)" || die ...
ask_secret() {
  local prompt="$1" noconfirm="${2:-}" a="" b=""
  while :; do
    printf '%s: ' "$prompt" >/dev/tty || return 1
    IFS= read -rs a </dev/tty || return 1
    printf '\n' >/dev/tty
    [ -z "$a" ] && { printf '%s' ""; return 0; }
    [ -n "$noconfirm" ] && { printf '%s' "$a"; return 0; }
    printf 'Confirm: ' >/dev/tty
    IFS= read -rs b </dev/tty || return 1
    printf '\n' >/dev/tty
    [ "$a" = "$b" ] && { printf '%s' "$a"; return 0; }
    echo "They do not match, try again." >/dev/tty
  done
}

# gen_password [length] [alnum]  - strong random, one of each character class
gen_password() {
  command -v python3 >/dev/null 2>&1 || { echo "render_ks: python3 is needed to generate passwords; type your own instead" >&2; return 1; }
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
' </dev/null
}

# A complete SHA-512 crypt hash: $6$[rounds=N$]salt$86 characters
is_sha512_crypt() {
  # shellcheck disable=SC2016  # a regular expression, nothing to expand
  local re='^\$6\$(rounds=[0-9]+\$)?[./A-Za-z0-9]{1,16}\$[./A-Za-z0-9]{86}$'
  [[ "$1" =~ $re ]]
}
# A hash supplied from outside may also be SHA-256 crypt or yescrypt, which RHEL 10 accepts
is_login_hash() {
  # shellcheck disable=SC2016  # a regular expression, nothing to expand
  local re='^\$(5|y)\$[./A-Za-z0-9$=,]{40,}$'
  is_sha512_crypt "$1" || [[ "$1" =~ $re ]]
}
is_grub_hash() {
  local re='^grub\.pbkdf2\.sha512\.[0-9]+\.[0-9A-F]{16,}\.[0-9A-F]{128}$'
  [[ "$1" =~ $re ]]
}

# SHA-512 crypt hash of stdin. Every method's result is checked: a tool that answers with anything but a
# $6$ hash (macOS system openssl, or Python's crypt on macOS, which returns a 13-character DES hash) is
# skipped, and if none is left this fails rather than hand back a hash that would lock you out.
hash_pw() {
  local pw out o brew_ssl=""
  pw="$(cat)"
  [ -n "$pw" ] || return 1
  if command -v brew >/dev/null 2>&1; then
    brew_ssl="$(brew --prefix openssl 2>/dev/null </dev/null || true)"
    [ -n "$brew_ssl" ] && brew_ssl="$brew_ssl/bin/openssl"
  fi
  for o in openssl "$brew_ssl"; do
    if [ -z "$o" ] || ! command -v "$o" >/dev/null 2>&1; then continue; fi
    out="$(printf '%s\n' "$pw" | "$o" passwd -6 -stdin 2>/dev/null)" || continue
    if is_sha512_crypt "$out"; then printf '%s' "$out"; return 0; fi
  done
  if command -v mkpasswd >/dev/null 2>&1; then
    out="$(printf '%s\n' "$pw" | mkpasswd -m sha-512 -s 2>/dev/null)" || out=""
    if is_sha512_crypt "$out"; then printf '%s' "$out"; return 0; fi
  fi
  if command -v python3 >/dev/null 2>&1; then
    out="$(printf '%s' "$pw" | python3 -c 'import crypt,sys; print(crypt.crypt(sys.stdin.read(), crypt.mksalt(crypt.METHOD_SHA512)))' 2>/dev/null)" || out=""
    if is_sha512_crypt "$out"; then printf '%s' "$out"; return 0; fi
  fi
  return 1
}
no_hash_help="No tool on this machine produced a SHA-512 crypt (\$6\$) hash; tried openssl passwd -6, mkpasswd and python3 crypt.
  Debian or RHEL: install openssl.  macOS: brew install openssl (the system openssl cannot do it).
  Nothing was written."

# GRUB2 PBKDF2 hash of $1, matching grub2-mkpasswd-pbkdf2 (sha512, 10000 rounds, 64-byte salt).
# Fails unless the result is a well-formed hash.
grub_hash() {
  local g out
  [ -n "$1" ] || return 1
  for g in grub2-mkpasswd-pbkdf2 grub-mkpasswd-pbkdf2; do
    command -v "$g" >/dev/null 2>&1 || continue
    out="$(printf '%s\n%s\n' "$1" "$1" | "$g" 2>/dev/null | awk '/grub\.pbkdf2/{print $NF}')" || out=""
    if is_grub_hash "$out"; then printf '%s' "$out"; return 0; fi
  done
  if command -v python3 >/dev/null 2>&1; then
    out="$(GPW="$1" python3 -c '
import binascii, hashlib, os
salt = os.urandom(64)
dk = hashlib.pbkdf2_hmac("sha512", os.environ["GPW"].encode(), salt, 10000, 64)
print("grub.pbkdf2.sha512.10000.%s.%s" % (binascii.hexlify(salt).decode().upper(),
                                          binascii.hexlify(dk).decode().upper()))
' 2>/dev/null </dev/null)" || out=""
    if is_grub_hash "$out"; then printf '%s' "$out"; return 0; fi
  fi
  return 1
}

# Minimal renderer for the two things the template uses; anything else is an error, never passed through:
#   ${name}                                      -> $KS_NAME, which must exist (it may be empty)
#   %{ if a != "" [&& b != ""] ~} .. %{ else ~} .. %{ endif ~}   (whole lines, no nesting)
# Reads the template on stdin, writes the kickstart on stdout, exits non-zero on any problem.
render_template() {
  awk '
function fail(msg) { print "render_ks: template line " NR ": " msg > "/dev/stderr"; bad = 1 }
function val(n,   k) {
  k = "KS_" toupper(n)
  if (!(k in ENVIRON)) { fail("unknown template variable ${" n "} (" k " is not set)"); return "" }
  return ENVIRON[k]
}
function subst(s,   out, a, b, rest, name) {
  out = ""
  while ((a = index(s, "${")) > 0) {
    if (a > 1 && substr(s, a - 1, 1) == "$") { fail("the $${ escape is not supported by this renderer"); return "" }
    rest = substr(s, a + 2)
    b = index(rest, "}")
    if (b == 0) { fail("unterminated ${"); return "" }
    name = substr(rest, 1, b - 1)
    if (name !~ /^[a-z_][a-z0-9_]*$/) { fail("unsupported expression ${" name "}"); return "" }
    out = out substr(s, 1, a - 1) val(name)
    s = substr(rest, b + 1)
  }
  return out s
}
/^%[{]/ {
  d = $0
  if (d !~ /~?[}] *$/) { fail("unsupported directive: " $0); next }
  sub(/^%[{] */, "", d); sub(/ *~?[}] *$/, "", d)
  if (d ~ /^if /) {
    if (depth) { fail("nested if is not supported"); next }
    depth = 1; inelse = 0; ok = 1
    n = split(substr(d, 4), parts, / *&& */)
    for (i = 1; i <= n; i++) {
      p = parts[i]; gsub(/^ +| +$/, "", p)
      if (p !~ /^[a-z_][a-z0-9_]* *!= *""$/) { fail("unsupported condition: " p); continue }
      sub(/ *!=.*$/, "", p)
      if (val(p) == "") ok = 0
    }
    skip = !ok
  } else if (d == "else") {
    if (!depth || inelse) { fail("else without if"); next }
    inelse = 1; skip = ok
  } else if (d == "endif") {
    if (!depth) { fail("endif without if"); next }
    depth = 0; inelse = 0; skip = 0
  } else fail("unsupported directive: " $0)
  next
}
{
  if (index($0, "%{") > 0) fail("unsupported directive inside a line")
  line = subst($0)          # also for skipped lines, so an unknown variable is caught wherever it is
  if (!skip) print line
}
END { if (depth) fail("if without endif"); exit bad }
'
}

# check VAR 'regex' "what it must be": stop unless the value matches
check() {
  local name="$1" re="$2"
  [[ "${!name}" =~ $re ]] || die "$name $3. Nothing was written."
}

# Sourcing this file only defines the functions above (the tests use that); running it carries on.
if (return 0 2>/dev/null); then return 0; fi

# Fetched before prompting, so a wrong repo or branch fails before you type anything.
# Use the local template when run from a clone (the script sits beside it), otherwise fetch it.
here=""
if [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "${BASH_SOURCE[0]}" ]; then
  # CDPATH is cleared so cd cannot land somewhere else or print the directory it chose
  here="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
fi
if [ -n "$here" ] && [ -f "$here/ks.cfg.pkrtpl.hcl" ]; then
  tpl="$(cat "$here/ks.cfg.pkrtpl.hcl")"
else
  here=""
  tpl="$(curl -fsSL "$REPO_RAW/ks.cfg.pkrtpl.hcl" </dev/null)" || {
    echo "Could not fetch $REPO_RAW/ks.cfg.pkrtpl.hcl" >&2
    echo "If your repo or branch differs, set KS_REPO_RAW to the raw URL of the directory holding ks.cfg.pkrtpl.hcl, e.g." >&2
    echo "  export KS_REPO_RAW=https://raw.githubusercontent.com/<owner>/<repo>/<branch>" >&2
    exit 1
  }
fi
[ -n "$tpl" ] || die "the kickstart template is empty"

# Output paths are checked before any question is asked
out_dir="$(dirname "$OUT")"; creds_dir="$(dirname "$CREDS")"
[ -d "$out_dir" ] && [ -w "$out_dir" ] || die "cannot write in $out_dir (for $OUT)"
[ -d "$creds_dir" ] && [ -w "$creds_dir" ] || die "cannot write in $creds_dir (for $CREDS)"
[ ! -d "$OUT" ] || die "$OUT is a directory"
[ ! -d "$CREDS" ] || die "$CREDS is a directory"
if [ -e "$CREDS" ]; then
  echo "WARNING: $CREDS already exists and may hold passwords you have not saved yet." >&2
  echo "         If this run generates passwords, the existing file is kept under a new name, not overwritten." >&2
fi

# The playbook lives in this same repo, so default it to wherever the template came from:
# the git clone when run from one, otherwise parsed out of KS_REPO_RAW.
default_repo="https://github.com/CorruptBandit/rhel-kickstart.git"
default_branch="main"
if [[ "$REPO_RAW" =~ ^https://raw\.githubusercontent\.com/([^/]+)/([^/]+)/(.+)$ ]]; then
  default_repo="https://github.com/${BASH_REMATCH[1]}/${BASH_REMATCH[2]}.git"
  default_branch="${BASH_REMATCH[3]}"
fi
if [ -n "$here" ] && command -v git >/dev/null 2>&1 \
   && [ "$(CDPATH='' cd -- "$(git -C "$here" rev-parse --show-toplevel 2>/dev/null </dev/null || echo /nonexistent)" 2>/dev/null && pwd -P)" = "$here" ]; then
  u="$(git -C "$here" remote get-url origin 2>/dev/null </dev/null || true)"
  # The new machine pulls this anonymously on first boot, so offer GitHub's https address even when
  # the clone uses ssh
  if [[ "$u" =~ ^(ssh://)?git@github\.com[:/](.+)$ ]]; then u="https://github.com/${BASH_REMATCH[2]}"; fi
  # Never carry a user name or token from the clone's own remote into the kickstart
  if [[ "$u" =~ ^(https?://)[^/@]*@(.+)$ ]]; then u="${BASH_REMATCH[1]}${BASH_REMATCH[2]}"; fi
  [ -n "$u" ] && default_repo="$u"
  b="$(git -C "$here" symbolic-ref --short -q HEAD 2>/dev/null </dev/null || true)"
  [ -n "$b" ] && default_branch="$b"
fi

generated=""
note() { generated="$generated$1"$'\n'; }

ask KS_ADMIN_USERNAME "Admin username" admin
check KS_ADMIN_USERNAME '^[a-z_][a-z0-9_-]{0,31}$' "must be a plain Linux user name"

if [ "${KS_ADMIN_PASSWORD_HASH+set}" != set ]; then
  need_tty "the ${KS_ADMIN_USERNAME} password (KS_ADMIN_PASSWORD_HASH)"
  pw="$(ask_secret "Password for ${KS_ADMIN_USERNAME} (blank = generate one)")" || die "could not read the password. Nothing was written."
  if [ -z "$pw" ]; then
    pw="$(gen_password 24)" || exit 1
    [ -n "$pw" ] || die "could not generate a password"
    note "${KS_ADMIN_USERNAME} password: $pw"
  fi
  KS_ADMIN_PASSWORD_HASH="$(printf '%s' "$pw" | hash_pw)" || die "$no_hash_help"
  unset pw
fi
export KS_ADMIN_PASSWORD_HASH
is_login_hash "$KS_ADMIN_PASSWORD_HASH" \
  || die "KS_ADMIN_PASSWORD_HASH is not a SHA-512 crypt hash (\$6\$...); the account could not log in. Nothing was written."

if [ "${KS_ROOT_PASSWORD_HASH+set}" != set ]; then
  need_tty "the root password (KS_ROOT_PASSWORD_HASH; empty locks root)"
  pw="$(ask_secret "Root password, for single-user mode only (blank = generate, 'none' = lock root)")" || die "could not read the root password. Nothing was written."
  if [ "$pw" = none ]; then
    KS_ROOT_PASSWORD_HASH=""
  else
    if [ -z "$pw" ]; then
      pw="$(gen_password 24)" || exit 1
      [ -n "$pw" ] || die "could not generate a password"
      note "root password: $pw"
    fi
    KS_ROOT_PASSWORD_HASH="$(printf '%s' "$pw" | hash_pw)" || die "$no_hash_help"
  fi
  unset pw
fi
export KS_ROOT_PASSWORD_HASH
[ -z "$KS_ROOT_PASSWORD_HASH" ] || is_login_hash "$KS_ROOT_PASSWORD_HASH" \
  || die "KS_ROOT_PASSWORD_HASH is neither empty (root locked) nor a SHA-512 crypt hash (\$6\$...). Nothing was written."

if [ "${KS_GRUB_PASSWORD_HASH+set}" != set ]; then
  need_tty "the boot loader password (KS_GRUB_PASSWORD_HASH; empty means none)"
  # alphanumeric only: GRUB's prompt uses a US layout, where symbol keys move
  pw="$(ask_secret "Boot loader password (blank = generate, 'none' = skip)")" || die "could not read the boot loader password. Nothing was written."
  if [ "$pw" = none ]; then
    KS_GRUB_PASSWORD_HASH=""
  else
    if [ -z "$pw" ]; then
      pw="$(gen_password 28 alnum)" || exit 1
      [ -n "$pw" ] || die "could not generate a password"
      note "GRUB password: $pw"
    fi
    # A failed hash must stop here: an empty value would quietly mean "no boot loader password"
    KS_GRUB_PASSWORD_HASH="$(grub_hash "$pw")" \
      || die "could not make the GRUB password hash (needs grub2-mkpasswd-pbkdf2 or python3). Nothing was written."
  fi
  unset pw
fi
export KS_GRUB_PASSWORD_HASH
[ -z "$KS_GRUB_PASSWORD_HASH" ] || is_grub_hash "$KS_GRUB_PASSWORD_HASH" \
  || die "KS_GRUB_PASSWORD_HASH is neither empty (no boot loader password) nor a grub.pbkdf2.sha512 hash. Nothing was written."

ssh_pubkey_default=""
# shellcheck disable=SC2088  # shown as typed; the tilde is expanded below
[ -n "${HOME:-}" ] && [ -f "$HOME/.ssh/id_ed25519.pub" ] && ssh_pubkey_default="~/.ssh/id_ed25519.pub"
ask KS_ADMIN_SSH_PUBKEY "SSH public key, or path to a .pub file ('none' or blank with no default = no key)" "$ssh_pubkey_default"
if [ "$KS_ADMIN_SSH_PUBKEY" = none ]; then export KS_ADMIN_SSH_PUBKEY=""; fi
if [ -n "$KS_ADMIN_SSH_PUBKEY" ]; then
  given="$KS_ADMIN_SSH_PUBKEY"
  keyfile="$given"
  # A leading ~/ is expanded by hand: it arrives unexpanded from the prompt or from a quoted value
  case "$given" in \~/*) if [ -n "${HOME:-}" ]; then keyfile="$HOME/${given#??}"; fi ;; esac
  key_re='^(ssh-(ed25519|rsa|dss)|ecdsa-sha2-nistp(256|384|521)|sk-(ssh-ed25519|ecdsa-sha2-nistp256)@openssh\.com) [A-Za-z0-9+/=]+( [^"\\]*)?$'
  if [ -f "$keyfile" ]; then
    [ -r "$keyfile" ] || die "KS_ADMIN_SSH_PUBKEY: cannot read $given. Nothing was written."
    KS_ADMIN_SSH_PUBKEY="$(head -n1 "$keyfile")" || die "KS_ADMIN_SSH_PUBKEY: cannot read $given. Nothing was written."
    [[ "$KS_ADMIN_SSH_PUBKEY" =~ $key_re ]] \
      || die "KS_ADMIN_SSH_PUBKEY: $given is not an SSH public key file (is it the private key?). Nothing was written."
  else
    # Not a file: it has to be the key itself. A mistyped path ends up here and stops the render.
    [[ "$KS_ADMIN_SSH_PUBKEY" =~ $key_re ]] \
      || die "KS_ADMIN_SSH_PUBKEY is neither a readable .pub file nor an SSH public key: $given
  Without the key you could not log in over SSH. Nothing was written."
  fi
  export KS_ADMIN_SSH_PUBKEY
fi

ask KS_HOSTNAME "Hostname ('none' = from DHCP)" homelab.home.arpa
ask KS_RHSM_ORG "Red Hat org ID (blank to skip registration)"
if [ -n "${KS_RHSM_ORG:-}" ]; then
  if [ "${KS_RHSM_ACTIVATION_KEY+set}" != set ]; then
    need_tty "the Red Hat activation key (KS_RHSM_ACTIVATION_KEY)"
    KS_RHSM_ACTIVATION_KEY="$(ask_secret 'Red Hat activation key' noconfirm)" || die "could not read the activation key. Nothing was written."
  fi
  [ -n "$KS_RHSM_ACTIVATION_KEY" ] \
    || die "KS_RHSM_ORG is set but there is no activation key (KS_RHSM_ACTIVATION_KEY): the install could not register. Nothing was written."
else
  KS_RHSM_ACTIVATION_KEY=""
fi
export KS_RHSM_ACTIVATION_KEY
ask KS_INSTALL_DISK "Install disk to pin: /dev/disk/by-id/... name or serial number (blank = automatic, stops if unsure)"
ask KS_SCAP_PROFILE "SCAP profile" cis_server_l1
ask KS_PLAYBOOK_REPO "first-boot playbook repo ('none' to skip)" "$default_repo"
if [ "$KS_PLAYBOOK_REPO" = none ] || [ -z "$KS_PLAYBOOK_REPO" ]; then
  export KS_PLAYBOOK_REPO="" KS_PLAYBOOK_BRANCH="${KS_PLAYBOOK_BRANCH:-}"
else
  ask KS_PLAYBOOK_BRANCH "Playbook branch" "$default_branch"
fi
[ "$KS_HOSTNAME" = none ] && export KS_HOSTNAME=""

# Not prompted; override through the environment if you need to
export KS_LANG="${KS_LANG:-en_GB.UTF-8}"
export KS_KEYBOARD="${KS_KEYBOARD:---vckeymap=uk --xlayouts='gb'}"
export KS_TIMEZONE="${KS_TIMEZONE:-Europe/London}"
# Journal upload is off unless a URL is given. A receiver must be listening there: a container on
# the host, or another machine. For a QEMU user-mode VM the workstation is http://10.0.2.2:19532.
export KS_JOURNAL_UPLOAD_URL="${KS_JOURNAL_UPLOAD_URL:-}"

# Every value lands in a kickstart line or a shell string, so refuse what would break out of one
for v in KS_ADMIN_USERNAME KS_ADMIN_PASSWORD_HASH KS_ROOT_PASSWORD_HASH KS_GRUB_PASSWORD_HASH KS_ADMIN_SSH_PUBKEY \
         KS_HOSTNAME KS_RHSM_ORG KS_RHSM_ACTIVATION_KEY KS_INSTALL_DISK KS_SCAP_PROFILE KS_PLAYBOOK_REPO \
         KS_PLAYBOOK_BRANCH KS_LANG KS_KEYBOARD KS_TIMEZONE KS_JOURNAL_UPLOAD_URL; do
  [ "${!v+set}" = set ] || die "$v was not set. Nothing was written."
  case "${!v}" in *$'\n'*|*$'\r'*) die "$v contains a line break. Nothing was written." ;; esac
done
check KS_HOSTNAME '^([A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?)?$' "must be a host name, or empty"
check KS_RHSM_ORG '^[^"\\[:space:]]*$' "must not contain quotes, backslashes or spaces"
check KS_RHSM_ACTIVATION_KEY '^[^"\\[:space:]]*$' "must not contain quotes, backslashes or spaces"
check KS_INSTALL_DISK '^((/dev/disk/by-id/)?[A-Za-z0-9_.:+@=-]+)?$' "must be a /dev/disk/by-id/... name or a serial number (letters, digits and _ . : + @ = - only); kernel names like /dev/sda are refused because they move between boots"
case "$KS_INSTALL_DISK" in .|..|/dev/disk/by-id/.|/dev/disk/by-id/..) die "KS_INSTALL_DISK is not a disk name. Nothing was written." ;; esac
check KS_SCAP_PROFILE '^[A-Za-z0-9_.-]+$' "must be a SCAP profile name"
# These two land in a systemd ExecStart= line, where % and $ are expanded as well
check KS_PLAYBOOK_REPO "^[^\"'\\\\%\$[:space:]]*\$" "must not contain quotes, backslashes, spaces, % or \$"
check KS_PLAYBOOK_BRANCH "^[^-\"'\\\\%\$[:space:]][^\"'\\\\%\$[:space:]]*\$|^\$" "must not start with - or contain quotes, backslashes, spaces, % or \$"
check KS_JOURNAL_UPLOAD_URL "^(https?://[^\"'\\\\[:space:]]+)?\$" "must be an http:// or https:// URL, or empty"
check KS_LANG "^[A-Za-z0-9_.@-]+\$" "must be a locale name"
check KS_TIMEZONE "^[A-Za-z0-9_/+-]+\$" "must be a time zone name"
if [ -n "$KS_PLAYBOOK_REPO" ] && [ -z "$KS_PLAYBOOK_BRANCH" ]; then die "KS_PLAYBOOK_REPO is set but KS_PLAYBOOK_BRANCH is empty. Nothing was written."; fi

# Render into temporary files beside the targets and move them into place only when everything
# worked, so a failed run never leaves a half-written kickstart behind.
tmp_out=""; tmp_creds=""
cleanup() { rm -f "$tmp_out" "$tmp_creds"; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP
tmp_out="$(mktemp "$out_dir/.render_ks.XXXXXX")" || die "cannot create a temporary file in $out_dir"
printf '%s\n' "$tpl" | render_template > "$tmp_out" || die "the template did not render (see above). Nothing was written."
[ -s "$tmp_out" ] || die "the rendered kickstart is empty. Nothing was written."
chmod 600 "$tmp_out"

if [ -n "$generated" ]; then
  tmp_creds="$(mktemp "$creds_dir/.render_ks.XXXXXX")" || die "cannot create a temporary file in $creds_dir"
  { echo "Generated for ${KS_HOSTNAME:-this host} on $(date)"
    echo "Store these in your password manager, then delete this file."
    echo
    printf '%s' "$generated"
  } > "$tmp_creds"
  chmod 600 "$tmp_creds"
  if [ -e "$CREDS" ]; then
    kept="$CREDS.previous-$(date +%Y%m%d-%H%M%S)"
    [ ! -e "$kept" ] || kept="$kept-$$"
    mv "$CREDS" "$kept" || die "could not keep the existing $CREDS; nothing was written"
    chmod 600 "$kept"
    echo "WARNING: $CREDS already existed. It was NOT overwritten: it is now $kept" >&2
    echo "         Check it for passwords you still need, then delete it." >&2
  fi
  mv "$tmp_creds" "$CREDS" || die "could not write $CREDS; $OUT was not written either"
  tmp_creds=""
fi

mv -f "$tmp_out" "$OUT" || die "could not write $OUT"
tmp_out=""
chmod 600 "$OUT"
echo "Wrote $OUT (mode 600)"
if [ -n "$generated" ]; then
  echo "Wrote $CREDS with the generated passwords - save them somewhere safe, then delete it."
fi
if [ -n "$KS_INSTALL_DISK" ]; then
  echo "Install disk: pinned to '$KS_INSTALL_DISK'. The install stops if that disk is not in the machine."
else
  echo "Install disk: NOT pinned. The installer picks the only internal disk, or the only SSD, and stops"
  echo "  unless that disk is blank or holds a previous install of this kickstart. Pinning is safer on a"
  echo "  machine with data disks: set KS_INSTALL_DISK (see 'Which disk' in the README)."
fi
echo "This file erases that disk with no confirmation on any machine that boots the RHEL installer"
echo "with it attached. Remove or wipe the OEMDRV stick as soon as the install has finished."
