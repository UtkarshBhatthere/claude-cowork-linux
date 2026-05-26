#!/bin/bash
# ---------------------------------------------------------------------------
# build-app.sh  —  snapcraft port of the claude-cowork-linux PKGBUILD.
#
# Runs inside the snapcraft build step (part: claude-app). It:
#   1. resolves the latest official Claude Desktop macOS DMG,
#   2. downloads + extracts it,
#   3. unpacks app.asar, bakes in the Linux/Cowork stubs and patches,
#   4. generates a snap-aware trampoline (resources path comes from an env var,
#      not a hardcoded /usr/lib path, because $SNAP is read-only and dynamic),
#   5. repacks app.asar and installs everything under $CRAFT_PART_INSTALL.
#
# Layout produced under the snap ($SNAP):
#   usr/lib/claude-cowork/app.asar
#   usr/lib/claude-cowork/resources/...        (+ resources/i18n/...)
#   usr/lib/claude-cowork/Helpers/disclaimer
#   usr/lib/claude-cowork/electron-dist/...     (staged by the electron part)
#   usr/share/applications/claude-cowork.desktop
#   usr/share/icons/hicolor/256x256/apps/claude-cowork.png
# ---------------------------------------------------------------------------
set -euo pipefail

REPO="${CRAFT_PART_SRC}"                 # git checkout of claude-cowork-linux
WORK="${CRAFT_PART_BUILD}/_build"        # scratch space
DEST="${CRAFT_PART_INSTALL}"             # becomes part of $SNAP
PREFIX="usr/lib/claude-cowork"           # install prefix inside the snap

# At runtime the patched app must believe its resources live here. The launcher
# exports CLAUDE_COWORK_RESOURCES to the same absolute path inside $SNAP.
RES_RUNTIME="/snap/claude-cowork-linux/current/${PREFIX}/resources"

rm -rf "${WORK}"
mkdir -p "${WORK}"
cd "${WORK}"

# --- tools -----------------------------------------------------------------
# @electron/asar provides the `asar` CLI used to unpack/repack the archive.
npm install -g @electron/asar >/dev/null 2>&1
ASAR="$(command -v asar || echo "$(npm prefix -g)/bin/asar")"

# 7z binary name differs across p7zip versions.
SEVENZ="$(command -v 7z || command -v 7zz || command -v 7za)"

# --- 1. resolve + record version ------------------------------------------
echo ">> Resolving latest Claude Desktop release..."
DMG_VERSION="$(node "${REPO}/fetch-dmg.js" | awk '{print $1}')"
DMG_URL="$(node "${REPO}/fetch-dmg.js" --url)"
DMG_VERSION="${DMG_VERSION:-1.1.4010}"
echo ">> version=${DMG_VERSION}"
craftctl set version="${DMG_VERSION}"
craftctl set grade=stable

# --- 2. download DMG -------------------------------------------------------
echo ">> Downloading DMG..."
curl -fSL --retry 3 --progress-bar -o "${WORK}/Claude.dmg" "${DMG_URL}"

# --- 3. extract DMG --------------------------------------------------------
echo ">> Extracting DMG..."
seven_z_exit=0
"${SEVENZ}" x -y "${WORK}/Claude.dmg" -o"${WORK}/dmg-extracted" >/dev/null 2>&1 || seven_z_exit=$?
# exit 1 = warning (e.g. "dangerous symlink" for /Applications); >2 is fatal.
if [[ ${seven_z_exit} -gt 2 ]]; then
  echo "ERROR: DMG extraction failed (7z exit ${seven_z_exit})" >&2
  exit 1
fi

CLAUDE_APP="$(find "${WORK}/dmg-extracted" -name "Claude.app" -type d | head -1)"
[[ -n "${CLAUDE_APP}" ]] || { echo "ERROR: Claude.app not found in DMG" >&2; exit 1; }
APP_ASAR="${CLAUDE_APP}/Contents/Resources/app.asar"
[[ -f "${APP_ASAR}" ]] || { echo "ERROR: app.asar not found" >&2; exit 1; }

# --- 4. unpack app.asar ----------------------------------------------------
echo ">> Unpacking app.asar..."
EXT="${WORK}/linux-app-extracted"
"${ASAR}" extract "${APP_ASAR}" "${EXT}"

# native modules that ship unpacked
UNPACKED="${CLAUDE_APP}/Contents/Resources/app.asar.unpacked"
[[ -d "${UNPACKED}" ]] && cp -r "${UNPACKED}"/* "${EXT}/" 2>/dev/null || true

# resources/ from the DMG (i18n, etc.) except the asar itself
RES_SRC="${CLAUDE_APP}/Contents/Resources"
mkdir -p "${EXT}/resources"
for item in "${RES_SRC}"/*; do
  name="$(basename "${item}")"
  case "${name}" in app.asar|app.asar.unpacked) continue ;; esac
  cp -r "${item}" "${EXT}/resources/${name}" 2>/dev/null || true
done

# --- 5. bake stubs ---------------------------------------------------------
echo ">> Baking Linux/Cowork stubs..."
mkdir -p "${EXT}/node_modules/@ant/claude-swift/js" \
         "${EXT}/node_modules/@ant/claude-native" \
         "${EXT}/cowork"
cp -f "${REPO}/stubs/@ant/claude-swift/js/index.js"  "${EXT}/node_modules/@ant/claude-swift/js/index.js"
cp -f "${REPO}/stubs/@ant/claude-native/index.js"     "${EXT}/node_modules/@ant/claude-native/index.js"
cp -f "${REPO}/stubs/frame-fix/frame-fix-entry.js"    "${EXT}/frame-fix-entry.js"
cp -f "${REPO}/stubs/frame-fix/frame-fix-wrapper.js"  "${EXT}/frame-fix-wrapper.js"
cp -f "${REPO}"/stubs/cowork/*.js                     "${EXT}/cowork/"
cp -f "${REPO}"/stubs/cowork/*.sh                      "${EXT}/cowork/" 2>/dev/null || true

# --- 6. Linux port patches -------------------------------------------------
echo ">> Applying Linux port patches..."
PKGJSON="${EXT}/package.json"
INDEXJS="${EXT}/.vite/build/index.js"

# Trampoline: set resourcesPath from env (falls back to the install path) then
# load the frame-fix entry. This is the snap-specific change vs the PKGBUILD,
# which hardcoded /usr/lib/claude-cowork/resources.
cat > "${EXT}/trampoline.js" <<JSEOF
Object.defineProperty(process, 'resourcesPath', {
    value: process.env.CLAUDE_COWORK_RESOURCES || '${RES_RUNTIME}',
    writable: true,
    configurable: true,
    enumerable: true,
});
require('./frame-fix-entry.js');
JSEOF

# Repoint the asar main entry → trampoline.js
if grep -q '"main":.*"\.vite/build/index\.pre\.js"' "${PKGJSON}"; then
  sed -i 's|"main":.*"\.vite/build/index\.pre\.js"|"main": "trampoline.js"|' "${PKGJSON}"
else
  echo "WARN: asar entry-point patch skipped (target not found)"
fi

# Strip macOS titlebar options
if grep -q 'titleBarOverlay' "${INDEXJS}"; then
  sed -i 's/titleBarStyle:"hidden",titleBarOverlay:[A-Za-z0-9_]\+,trafficLightPosition:[A-Za-z0-9_]\+,//g' "${INDEXJS}"
  sed -i 's/titleBarStyle:"hiddenInset",autoHideMenuBar:!0,skipTaskbar:!0/autoHideMenuBar:!0/g' "${INDEXJS}"
else
  echo "WARN: titlebar patch skipped (target not found)"
fi

# Drop isPackaged check on file:// preloads
if grep -q 'e\.protocol==="file:"&&Ee\.app\.isPackaged===!0' "${INDEXJS}"; then
  sed -i 's/e\.protocol==="file:"&&Ee\.app\.isPackaged===!0/e.protocol==="file:"/g' "${INDEXJS}"
else
  echo "WARN: file:// preload patch skipped (target not found)"
fi

# Duplicate i18n JSONs into resources/i18n/
if ls "${EXT}/resources/"*.json >/dev/null 2>&1; then
  mkdir -p "${EXT}/resources/i18n"
  cp "${EXT}/resources/"*.json "${EXT}/resources/i18n/"
fi

# bash/sh allowlist patch (no-op on recent upstream, which already allows bash)
ORCH="${EXT}/cowork/session_orchestrator.js"
if grep -q '} else if (allowedPrefixes\.some' "${ORCH}" \
   && ! grep -qE "commandBasename === [\"']bash[\"']" "${ORCH}"; then
  sed -i 's#^    } else if (allowedPrefixes\.some#    } else if (commandBasename === "bash" || commandBasename === "sh") {\n      hostCommand = "/usr/bin/" + commandBasename;\n      trace("Translated shell command: " + normalizedCommand + " -> " + hostCommand);\n    } else if (allowedPrefixes.some#' "${ORCH}"
else
  echo "INFO: bash/sh allowlist patch not needed (upstream already allows bash)"
fi

# Cowork enablement patch
echo ">> Applying cowork patch..."
python3 "${REPO}/enable-cowork.py" "${INDEXJS}"

# --- 7. repack app.asar ----------------------------------------------------
echo ">> Repacking app.asar..."
"${ASAR}" pack "${EXT}" "${WORK}/app.asar"

# --- 8. install into the snap tree -----------------------------------------
echo ">> Installing into snap tree..."
install -Dm644 "${WORK}/app.asar" "${DEST}/${PREFIX}/app.asar"

install -d "${DEST}/${PREFIX}/resources/i18n"
install -m644 "${EXT}/resources/"*.json       "${DEST}/${PREFIX}/resources/"      2>/dev/null || true
install -m644 "${EXT}/resources/i18n/"*.json   "${DEST}/${PREFIX}/resources/i18n/" 2>/dev/null || true
if [[ -f "${EXT}/cowork/cowork-plugin-shim.sh" ]]; then
  install -Dm755 "${EXT}/cowork/cowork-plugin-shim.sh" "${DEST}/${PREFIX}/resources/cowork-plugin-shim.sh"
fi

# Disclaimer passthrough stub (same intent as the PKGBUILD's). The frame-fix
# wrapper also intercepts exec calls in-process; this file just satisfies the
# asar's path check. It is read-only inside the snap, which is fine.
install -d "${DEST}/${PREFIX}/Helpers"
cat > "${DEST}/${PREFIX}/Helpers/disclaimer" <<'EOF'
#!/bin/sh
CMD="$1"; shift
case "$CMD" in
  *claude.app/Contents/MacOS/claude|*claude.app/Contents/MacOS/Claude)
    for c in \
      "$HOME/.local/bin/claude" \
      "$HOME/.local/share/mise/shims/claude" \
      "$HOME/.asdf/shims/claude" \
      "/usr/local/bin/claude" \
      "/usr/bin/claude"; do
      [ -x "$c" ] && exec "$c" "$@"
    done
    exit 127 ;;
esac
exec "$CMD" "$@"
EOF
chmod 0755 "${DEST}/${PREFIX}/Helpers/disclaimer"

# --- 9. desktop entry + icon ----------------------------------------------
install -d "${DEST}/usr/share/applications"
cat > "${DEST}/usr/share/applications/claude-cowork.desktop" <<'EOF'
[Desktop Entry]
Name=Claude Cowork
Comment=Anthropic Claude Desktop with local agent (Cowork) support
Exec=claude-cowork-linux %U
Icon=${SNAP}/usr/share/icons/hicolor/256x256/apps/claude-cowork.png
Type=Application
Categories=Development;Utility;
MimeType=x-scheme-handler/claude;
StartupWMClass=Claude
EOF

ICNS="${CLAUDE_APP}/Contents/Resources/AppIcon.icns"
if [[ -f "${ICNS}" ]] && command -v icns2png >/dev/null 2>&1; then
  icns2png -x -s 256 "${ICNS}" -o "${WORK}/" 2>/dev/null || true
  ICON_PNG="$(ls -S "${WORK}/"*.png 2>/dev/null | head -1 || true)"
  if [[ -n "${ICON_PNG}" ]]; then
    install -Dm644 "${ICON_PNG}" \
      "${DEST}/usr/share/icons/hicolor/256x256/apps/claude-cowork.png"
  fi
fi

echo ">> build-app.sh done."
