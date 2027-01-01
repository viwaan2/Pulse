# Pulse

**Press Option–Space to find and open apps, files, and folders on your Mac.** Pulse uses a native Swift interface and a [Blood](https://github.com/anomalyco/blood) search engine. It matches partial names and common typos, learns from what you open, and works offline.

**Requires Apple silicon (M1 or later) and macOS 15 Sequoia or later.** Intel Macs are unsupported.

## Install from Terminal

> [!IMPORTANT]
> **Pre-release.** The Homebrew tap and GitHub release downloads below are pending publication. Until then, [build from source](#build-from-source).

Choose **one** method. Copy the entire code block into Terminal and press Return. Both methods open Pulse after installation. The packaged app includes the search engine, so you won't need Blood or Xcode.

### 1. Homebrew (recommended)

Use this option if you already have [Homebrew](https://brew.sh/).

```sh
brew install --cask viwaan2/tap/pulse && open -a Pulse
```

### 2. Direct download (without Homebrew)

This installs Pulse in your personal Applications folder. It verifies the download against the release checksum and stops if Pulse is already installed.

```sh
/bin/bash <<'PULSE_INSTALL'
set -euo pipefail
if [[ "$(sysctl -n hw.optional.arm64 2>/dev/null || echo 0)" != 1 || "$(sw_vers -productVersion | cut -d. -f1)" -lt 15 ]]; then
  echo "Pulse requires Apple silicon and macOS 15 or later." >&2
  exit 1
fi
app="$HOME/Applications/Pulse.app"
if [[ -e "$app" || -e /Applications/Pulse.app ]]; then
  echo "Pulse is already installed. No files were changed."
  exit 0
fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
base=https://github.com/viwaan2/pulse/releases/latest/download
curl -fsSL "$base/Pulse-arm64.zip" -o Pulse-arm64.zip
curl -fsSL "$base/Pulse-arm64.zip.sha256" -o checksum
expected=$(awk 'NR == 1 {print $1}' checksum)
actual=$(shasum -a 256 Pulse-arm64.zip | awk '{print $1}')
[[ "$actual" == "$expected" ]] || { echo "Checksum mismatch. Installation stopped." >&2; exit 1; }
ditto -x -k Pulse-arm64.zip .
codesign --verify --deep --strict Pulse.app
spctl --assess --type execute Pulse.app
mkdir -p "$HOME/Applications"
mv Pulse.app "$app"
open "$app"
PULSE_INSTALL
```

macOS may ask you to confirm the first launch or grant folder access. If macOS cannot verify the app, stop and check the [release page](https://github.com/viwaan2/pulse/releases).

## First launch

1. Choose the folders you want to search. **Add Folder** includes a custom location and its subfolders. **Apps Only** skips personal folders.
2. Leave **Open Pulse at login** checked to start Pulse automatically. You can change this later.
3. Select **Start Indexing**. You can search while Pulse finishes in the background.
4. Press **Option–Space** and try `sfri` to find Safari.

Pulse remembers your choices. To change them, open **Search Folders & Login** from the waveform menu in the menu bar.

## Search tips

| Try | What Pulse searches |
| --- | --- |
| `chrome` | All indexed names |
| `app:vsc` | Apps matching “vsc”, such as Visual Studio Code |
| `file:report.pdf` | Files matching “report.pdf” |
| `folder:projects` | Folders matching “projects” |

## Keyboard shortcuts

| Shortcut | Action |
| --- | --- |
| **⌥ Space** | Show or hide Pulse |
| **↑ / ↓** | Move through results |
| **Return** | Open the selected result |
| **⌘ Return** | Reveal the result in Finder |
| **Space** | Preview a file after selecting it with the arrow keys, or when it's the only match |
| **⌘ ,** | Change search folders and login settings |
| **⌘ R** | Refresh the index |
| **Esc** | Dismiss Pulse |

## Privacy and troubleshooting

Pulse indexes names and locations locally. It doesn't search document contents or upload your index. It caches directory listings in `~/Library/Caches/Pulse/` and stores a limited history of opened items using path hashes to improve ranking.

- **Shortcut already taken?** Choose **Show Pulse** from the waveform menu. Spotlight keeps its existing shortcut.
- **Missing files?** Check your selected folders, reconnect external drives, and review **System Settings → Privacy & Security → Files & Folders**. Then choose **Refresh Index**. Pulse skips hidden items and directories such as `node_modules`, `__pycache__`, and `DerivedData`.
- **Pulse doesn't open at login?** Check **System Settings → General → Login Items & Extensions** and confirm Pulse is enabled.

## Build from source

For contributors, install the Xcode Command Line Tools and put the [Blood compiler](https://github.com/anomalyco/blood) on your PATH. Pulse has been tested with Blood 0.0.30. From the project root, run the following command to build and open a locally signed development copy.

```sh
bash build.sh && open build/Pulse.app
```
