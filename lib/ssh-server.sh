# shellcheck shell=bash
# `omacase ssh-server` — opt-in, hardened Remote Login (sshd). Never run by
# `omacase install`. `on` installs a post-quantum-only, key-only sshd drop-in
# (macos/sshd/) and starts Apple's launchd sshd; `off` stops it and removes the
# drop-in; `status` (the default) reports what is in place and what a local
# client actually negotiates.

_SSHD_DROPIN_NAME=000-omacase-hardening.conf
_SSHD_DROPIN_DIR=/etc/ssh/sshd_config.d
_SSHD_HOSTKEY=/etc/ssh/ssh_host_ed25519_key
_SSHD_PLIST=/System/Library/LaunchDaemons/ssh.plist
_SSHD_LABEL=com.openssh.sshd
_SSHD_ACL_GROUP=com.apple.access_ssh

omacase_ssh_server() {
  case "${1:-status}" in
    on)     _ssh_server_on ;;
    off)    _ssh_server_off ;;
    status) _ssh_server_status ;;
    *) error "usage: omacase ssh-server [on|off|status]"; return 1 ;;
  esac
}

# The drop-in as it will be installed for user $1.
_ssh_server_render() {
  sed "s/__OMACASE_USER__/$1/g" "$OMACASE_ROOT/macos/sshd/$_SSHD_DROPIN_NAME"
}

# Validate the rendered drop-in exactly as sshd will load it — drop-in first,
# then the stock sshd_config and macOS drop-in — against a throwaway host key,
# so a bad config never reaches /etc (needs no root).
_ssh_server_validate() { # _ssh_server_validate <rendered-dropin>
  local tmp rc=0
  tmp="$(mktemp -d)"
  ssh-keygen -q -t ed25519 -N '' -f "$tmp/hostkey" || { rm -rf "$tmp"; return 1; }
  {
    sed "s#^HostKey .*#HostKey $tmp/hostkey#" "$1"
    grep -v '^Include' /etc/ssh/sshd_config
    find "$_SSHD_DROPIN_DIR" -type f -name '*.conf' ! -name "$_SSHD_DROPIN_NAME" -exec cat {} + 2>/dev/null
  } > "$tmp/sshd_config"
  /usr/sbin/sshd -t -f "$tmp/sshd_config" || rc=1
  rm -rf "$tmp"
  return "$rc"
}

# Keys in authorized_keys that the drop-in's PubkeyAcceptedAlgorithms admits.
_ssh_server_usable_keys() {
  local ak="$HOME/.ssh/authorized_keys"
  [ -f "$ak" ] || { echo 0; return; }
  grep -cE '(^|[[:space:]])(ssh-ed25519|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com)[[:space:]]' "$ak" || true
}

_ssh_server_running() {
  nc -z -G 2 127.0.0.1 22 >/dev/null 2>&1
}

_ssh_server_on() {
  local user tmpf
  user="$(id -un)"
  step "Enabling hardened SSH server for $user (will prompt for sudo)"

  tmpf="$(mktemp)"
  _ssh_server_render "$user" > "$tmpf"
  _ssh_server_validate "$tmpf" || { rm -f "$tmpf"; abort "generated sshd drop-in failed validation"; }
  run sudo install -m 0644 -o root -g wheel "$tmpf" "$_SSHD_DROPIN_DIR/$_SSHD_DROPIN_NAME"
  rm -f "$tmpf"
  success "Installed $_SSHD_DROPIN_DIR/$_SSHD_DROPIN_NAME (PQ-hybrid KEX, Ed25519, keys only, AllowUsers $user)"

  # sshd-keygen-wrapper creates host keys lazily on first connection; create
  # the Ed25519 one now so the live config validates before sshd starts.
  if [ ! -f "$_SSHD_HOSTKEY" ]; then
    run sudo ssh-keygen -q -t ed25519 -N '' -f "$_SSHD_HOSTKEY"
  fi
  run sudo /usr/sbin/sshd -t || abort "sshd rejected the live config — run \`omacase ssh-server off\` to revert"

  run sudo launchctl enable "system/$_SSHD_LABEL"
  run sudo launchctl bootstrap system "$_SSHD_PLIST" 2>/dev/null || true   # already loaded is fine
  # Same as System Settings → Remote Login → "Only these users".
  run sudo dseditgroup -o edit -a "$user" -t user "$_SSHD_ACL_GROUP"
  success "Remote Login enabled"

  if [ "$(_ssh_server_usable_keys)" -eq 0 ]; then
    warn "No Ed25519 or security-key entries in ~/.ssh/authorized_keys — nobody can log in yet."
    warn "Add the client's public key (e.g. its ~/.ssh/id_ed25519.pub) to that file."
  fi
  is_dryrun || _ssh_server_status
}

_ssh_server_off() {
  step "Disabling SSH server"
  run sudo launchctl bootout "system/$_SSHD_LABEL" 2>/dev/null || true   # not loaded is fine
  run sudo launchctl disable "system/$_SSHD_LABEL"
  success "Remote Login disabled"
  if [ -f "$_SSHD_DROPIN_DIR/$_SSHD_DROPIN_NAME" ]; then
    run sudo rm -f "$_SSHD_DROPIN_DIR/$_SSHD_DROPIN_NAME"
    success "Removed $_SSHD_DROPIN_DIR/$_SSHD_DROPIN_NAME"
  fi
}

_ssh_server_status() {
  local installed="$_SSHD_DROPIN_DIR/$_SSHD_DROPIN_NAME" kex addr
  step "SSH server"

  if [ ! -f "$installed" ]; then
    warn "Hardened drop-in not installed (macOS sshd defaults would apply)"
  elif [ "$(grep -Ev '^#|^$' "$installed")" = "$(_ssh_server_render "$(id -un)" | grep -Ev '^#|^$')" ]; then
    success "Hardened drop-in installed and current"
  else
    warn "Drop-in differs from Omacase's — run \`omacase ssh-server on\` to refresh"
  fi

  if _ssh_server_running; then
    success "Listening on port 22"
    # What a client really gets — proves the PQ KEX end to end, no root needed.
    # The probe offers no auth, so ssh always exits non-zero: ignore it.
    kex="$( { ssh -v -o BatchMode=yes -o ConnectTimeout=3 -o StrictHostKeyChecking=no \
      -o UserKnownHostsFile=/dev/null -o PubkeyAuthentication=no 127.0.0.1 true 2>&1 || true; } |
      sed -n 's/^debug1: kex: algorithm: //p' | head -1)"
    [ -n "$kex" ] && log "  key exchange: $kex"
    [ -r "$_SSHD_HOSTKEY.pub" ] && log "  host key:     $(ssh-keygen -lf "$_SSHD_HOSTKEY.pub" | awk '{print $2}')"
    addr="$(ipconfig getifaddr en0 2>/dev/null || true)"
    [ -n "$addr" ] && log "  connect:      ssh $(id -un)@$addr"
  else
    warn "Not listening on port 22 (Remote Login off)"
  fi

  log "  authorized keys usable: $(_ssh_server_usable_keys)"
}
