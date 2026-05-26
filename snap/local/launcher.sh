#!/bin/bash
# ---------------------------------------------------------------------------
# launcher.sh  —  runtime entry point for the claude-cowork-linux snap.
#
# Boots the bundled Electron against the patched app.asar inside strict
# confinement. Also wires the agent's git/ssh so it can clone and push from
# within the sandbox using the user's real SSH keys (exposed via the
# ssh-keys interface; the real home is available as $SNAP_REAL_HOME).
# ---------------------------------------------------------------------------
set -o pipefail

APP_DIR="${SNAP}/usr/lib/claude-cowork"
ELECTRON_BIN="${APP_DIR}/electron-dist/electron"
ASAR="${APP_DIR}/app.asar"

# The patched trampoline reads this to locate read-only resources.
export CLAUDE_COWORK_RESOURCES="${APP_DIR}/resources"

# --- SSH / git wiring ------------------------------------------------------
# Under confinement HOME points at the snap's data dir, so ssh would not find
# the user's keys. Point git's ssh at the real home (readable once the
# ssh-keys interface is connected: `snap connect claude-cowork-linux:ssh-keys`).
REAL_HOME="${SNAP_REAL_HOME:-$HOME}"
if [[ -d "${REAL_HOME}/.ssh" ]]; then
  _ssh_cmd="ssh"
  [[ -f "${REAL_HOME}/.ssh/known_hosts" ]] && \
    _ssh_cmd+=" -o UserKnownHostsFile=${REAL_HOME}/.ssh/known_hosts"
  for _k in id_ed25519 id_ecdsa id_rsa; do
    [[ -f "${REAL_HOME}/.ssh/${_k}" ]] && _ssh_cmd+=" -o IdentityFile=${REAL_HOME}/.ssh/${_k}"
  done
  export GIT_SSH_COMMAND="${_ssh_cmd}"
fi

# Carry over a sensible git identity if the user has one in their real home.
[[ -f "${REAL_HOME}/.gitconfig" && ! -f "${HOME}/.gitconfig" ]] && \
  export GIT_CONFIG_GLOBAL="${REAL_HOME}/.gitconfig"

# --- credential storage ----------------------------------------------------
# Prefer the SecretService keyring (password-manager-service interface). Fall
# back to Electron's encrypted "basic" store if no provider is reachable.
PW_STORE="gnome-libsecret"
if ! dbus-send --session --print-reply \
      --dest=org.freedesktop.DBus /org/freedesktop/DBus \
      org.freedesktop.DBus.NameHasOwner string:"org.freedesktop.secrets" 2>/dev/null \
      | grep -q "boolean true"; then
  PW_STORE="basic"
fi

# --- display backend -------------------------------------------------------
if [[ -n "${WAYLAND_DISPLAY:-}" ]] || [[ "${XDG_SESSION_TYPE:-}" == "wayland" ]]; then
  export ELECTRON_OZONE_PLATFORM_HINT="${ELECTRON_OZONE_PLATFORM_HINT:-wayland}"
fi

# --- launch ----------------------------------------------------------------
# --no-sandbox: the Chromium SUID sandbox cannot nest inside snap confinement;
# snapd provides the confinement boundary instead.
exec "${ELECTRON_BIN}" "${ASAR}" \
  --no-sandbox \
  --class=Claude \
  --password-store="${PW_STORE}" \
  --enable-features=GlobalShortcutsPortal,WaylandWindowDecorations \
  "$@"
