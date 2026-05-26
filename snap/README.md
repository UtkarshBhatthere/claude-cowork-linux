# claude-cowork-linux — snap package

A **strictly-confined, self-contained snap** that runs Anthropic's Claude
Desktop *Cowork* (local agent) mode on Linux. It is a snap repackaging of the
[johnzfitch/claude-cowork-linux](https://github.com/johnzfitch/claude-cowork-linux)
AUR project, so it installs on any distribution that runs `snapd` (Ubuntu,
Fedora, Debian, Arch, openSUSE, …) without needing Arch or `makepkg`.

> Claude Desktop is proprietary software by Anthropic PBC. This package only
> provides a Linux compatibility layer; the official macOS build is downloaded
> at build time. By using it you accept Anthropic's
> [consumer terms](https://www.anthropic.com/legal/consumer-terms).

## How it works

At **build time** the snap mirrors what the AUR `PKGBUILD` does:

1. `fetch-dmg.js` resolves the latest official Claude Desktop macOS DMG.
2. The DMG is downloaded and extracted with `7z`.
3. `app.asar` is unpacked, the Linux/Cowork stubs are baked in, the Linux port
   patches and `enable-cowork.py` are applied, then it is repacked.
4. Everything is installed under `$SNAP/usr/lib/claude-cowork/`.

At **run time** a bundled Electron loads the patched `app.asar`. Unlike the AUR
package — which leans on host `bash`/`node`/`git` — this snap bundles **its own
git, openssh, node and python**, so the Cowork agent clones repos, edits files
and pushes changes entirely inside the snap's sandbox ("its own world").

## Build

You need `snapcraft` and a backend (LXD recommended). This cannot be built
inside a confined/CI sandbox without nested virtualisation.

```bash
sudo snap install snapcraft --classic
sudo snap install lxd        # or: sudo apt install lxd
sudo lxd init --auto

cd claude-cowork-snap
snapcraft            # downloads the DMG, patches, and produces a .snap
```

The build needs network access (it downloads ~200 MB: the DMG and the Electron
runtime). The version of the resulting snap is set automatically from the DMG.

## Install

The snap is unsigned and not from the Store, so install it locally:

```bash
sudo snap install --dangerous ./claude-cowork-linux_*.snap
```

Then connect the **manual** interfaces (these are not auto-connected for a
sideloaded snap):

```bash
# Let the agent push over SSH using your real ~/.ssh keys
sudo snap connect claude-cowork-linux:ssh-keys

# Let Claude store credentials in the system keyring (gnome-keyring / kwallet)
sudo snap connect claude-cowork-linux:password-manager-service

# Optional, only if you keep repos on external drives:
sudo snap connect claude-cowork-linux:removable-media
```

`home`, `network`, `desktop`, `wayland`, `x11`, `opengl`, etc. auto-connect.

Launch from your app menu ("Claude Cowork") or:

```bash
claude-cowork-linux
```

## How SSH / git works inside the sandbox

Under strict confinement the snap's `$HOME` is `~/snap/claude-cowork-linux/...`,
so the launcher points git's SSH at your **real** home (exposed by snapd as
`$SNAP_REAL_HOME`) once the `ssh-keys` interface is connected. It sets
`GIT_SSH_COMMAND` to use `~/.ssh/known_hosts` and any `id_ed25519` / `id_ecdsa`
/ `id_rsa` keys it finds, and reuses your `~/.gitconfig` for identity. Cloning,
committing and pushing therefore work from inside the agent.

## Files

| Path | Purpose |
|------|---------|
| `snap/snapcraft.yaml`   | Snap recipe: base, confinement, plugs, parts. |
| `snap/local/build-app.sh` | Downloads + patches + repacks `app.asar` (the PKGBUILD port). |
| `snap/local/launcher.sh`  | Runtime entry point: Electron launch + SSH/keyring wiring. |

## Tuning / troubleshooting

- **Electron version.** Pinned in `snapcraft.yaml` (`electron` part URL,
  default `v35.0.0`). The patched `app.asar` is fairly version-tolerant because
  native modules are stubbed, but if the window is blank or the renderer fails,
  try a neighbouring major (e.g. `v34`/`v36`) by editing that one URL.
- **Patch "skipped" warnings.** `build-app.sh` prints `WARN: … skipped` if an
  upstream patch target moved. The build still succeeds; if the UI then
  misbehaves, the upstream `index.js` minified shape likely changed and the
  corresponding `sed` in `build-app.sh` needs updating.
- **Blank window / GPU issues.** Add `--disable-gpu` to the `exec electron …`
  line in `launcher.sh`.
- **Keyring unavailable.** The launcher falls back to Electron's encrypted
  `basic` password store automatically; credentials then live in the snap's
  own data dir.
- **Store publishing.** This is strictly confined, but it bundles proprietary
  Anthropic software and uses `ssh-keys` + `password-manager-service`, so it is
  intended for local/`--dangerous` install, not the public Snap Store.
