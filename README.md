# OPad

[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)

Unofficial. Not affiliated with Omarchy or 37signals. A native Omarchy 4.6 iPadOS desktop shell that SSHes into your Linux/macOS boxes — and now also boots an optional 1-tap on-device Linux 6.12 + OpenAI Codex sandbox right on iPad.

![OPad in the Kanagawa theme: a terminal, Files, Notes and the translucent Omarchy dock tiled under the Omarchy bar](docs/assets/kanagawa-hero.png)

## Quickstart: Let Your AI Agent Set Up OPad

Plug your iPad into your Mac with USB-C, open Claude Code, Codex or OpenCode on the Mac (or on your Linux PC), and paste:

```text
Set up OPad (https://github.com/0xkaitou/opad) so my iPad drives this computer over SSH.
1. Enable SSH here: on macOS turn on System Settings > General > Sharing > Remote Login;
   on Linux install and start openssh-server (sudo systemctl enable --now sshd). Ask me before
   changing firewall or SSH security settings.
2. Pick the address my iPad should use: this machine's .local name or LAN IP for home Wi-Fi,
   or its Tailscale 100.x IP (tailscale ip -4) if I want to reach it away from home with the
   Tailscale app on my iPad. Tell me which one you chose and my username.
3. On a Mac with Xcode: clone the repo, follow skills/opad-setup/SKILL.md to create
   Local.xcconfig, find my iPad with `xcrun devicectl list devices`, then run
   scripts/setup-mac.sh --device <ID> --seed-host <user>@<address> --seed-name <this machine's name>
   so OPad installs already paired with this computer.
   On Linux (no Xcode): tell me to install OPad-v0.3.1.ipa from the Releases page with
   AltStore or SideStore, then open OPad's Terminal, press Enter on "SSH Host & Agent"
   in the Setup TUI, and run the 1-line `scripts/pair.sh` command it shows on this computer.
```

When OPad opens, click the Dock's Terminal (or press Option–Return). A pre-paired iPad connects straight to that host; then run your agent there and choose **Omarchy Menu › Setup › Send OPad Setup to Agent** so it can tune your themes, web apps and keybindings.

## Install

| Way | What to do |
|---|---|
| **AltStore / SideStore** | Download `OPad-v0.3.1.ipa` from [Releases](https://github.com/0xkaitou/opad/releases) and open it in AltStore or SideStore. Works with any free Apple ID. For zero-form SSH pairing, press Enter on **SSH Host & Agent** in OPad's Setup TUI and run the 1-line `scripts/pair.sh` command on your Mac or Linux computer (installs an Ed25519 key into `~/.ssh/authorized_keys` and prompts `Accept? [Y/n]` on the iPad). |
| **Xcode (Mac)** | `git clone https://github.com/0xkaitou/opad.git`, then run the `OPad` scheme with any free Apple ID ([details](#install-from-macos-over-usb-c)). The default build uses `OPAD_MANAGED_WIFI = NO`. A paid Apple Developer account can add `OPAD_MANAGED_WIFI = YES` to `Local.xcconfig` for the live network name and Saved Wi-Fi. |
| **Agent Skill** | Tell your agent "set up OPad on my iPad" and point it at [skills/opad-setup](skills/opad-setup/SKILL.md). Any coding agent that runs shell commands works: Codex, Gemini CLI, opencode, Claude Code. |

**Requirements:** iPadOS 18 or later, made for A12-or-newer and all M-series iPads. A Magic Keyboard is recommended. Sideloaded apps need Developer Mode (Settings → Privacy & Security).

Older iPad (A5–A11)? Try [Omarchy A](https://orchardlinux.org/omarchy-a/), real Linux on bare metal.

## Make It Feel Native: Turn On Guided Access

> [!IMPORTANT]
> **Guided Access is night-and-day for OPad.** Turning it on hides the bottom iPadOS Home bar, lets OPad's Liquid Glass Dock drop flush to the bottom edge like Omarchy 4.6, stops accidental iPadOS system Dock and edge-swipe exits, and turns your iPad into a dedicated fullscreen Omarchy desktop.

1. **Enable Guided Access on iPad:** open **Settings → Accessibility → Guided Access → ON**, and turn on **Passcode Settings → Face ID / Touch ID** for instant exit.
2. **One-time pre-flight:** join your main Wi-Fi and pair Bluetooth peripherals, open OPad, and tap **Allow** on the Local Network dialog when connecting SSH (optional: **Settings → General → Keyboard → Hardware Keyboard → Modifier Keys → Caps Lock → Escape** for Vim/Linux).
3. **Enter full kiosk mode:** open **OPad** and **triple-click the top button** (triple-click again anytime to exit).

See the full [30-Second Pre-Flight Checklist](#30-second-pre-flight-checklist-before-locking-into-guided-access) before locking in.

## What you get

- **New in v0.3.1 — GPT-6.3-Astra, Scroll-Pinned Split Codex TUI, Native Long Screenshot & Local `/sites/` Preview:**
  - **`GPT-6.3-Astra` + Live Account Sync:** Built-in `gpt-6.3-astra` support with `persistent` reasoning effort and live ChatGPT account model catalog sync via `/model`.
  - **Truly Scroll-Pinned Split Codex TUI:** Dedicated non-scrolling bottom composer pane stays anchored even while scrolling up through long threads, paired with a living aurora hero header, uniform vertical padding, and crisp single-baseline `── ● done` hairlines.
  - **Native Long Screenshot (`Hold ⌥⇧C → L` / `/shot`):** Captures full scrollable Codex TUI, terminal scrollback, and web chats into a single crisp PNG with zero new global hotkeys.
  - **Loopback `/sites/` Static Preview Server:** Drop HTML/CSS/JS sites into `~/ipad/Sites/` (inside On-Device Linux or Folio) and preview them live in OPad's Browser over loopback `127.0.0.1:8491/sites/<name>/`.
- **On-Device Linux 6.12 + OpenAI Codex (`0.177.1`) with Native `0.13 ms` ARM64 ANSI TUI:** 1-tap download of Arch Linux RISC-V (`on-device-linux-v5`, `377 MiB`, 16 GiB rootfs), default `Super + Enter` local Linux terminal (`~ ❯ `), multi-PTY zero-extra-RAM multiplexing (43 KB static C `opad-pty-mux`), dynamic `/model` & `/effort` picker, ChatGPT device-auth, Agent Skills auto-discovery (`~/.agents/skills/`, `~/ipad/Skills/`), and automatic Codex background turn notifications.
- **OPad Use v3 (`opad-ctl` + Hidden Background Agent Spaces + Live Waybar Hover-Peek):** `TCP_NODELAY` + HTTP/1.1 Keep-Alive, `opad-ctl pipe`, 1-frame atomic `/v1/batch`, semantic DOM refs (`--ref`/`--name`), deterministic `web wait` / `term send --wait-idle`, Set-of-Marks `--som` & `--grid` screenshots, isolated hidden multi-session `opad-ctl bg`, borderless Waybar eye icon with live 30 fps hover-peek, silent background workspace `open`/`close`/`screenshot`, programmatic Apple PencilKit drawing (`POST /v1/pencil/draw`, `.monoline` ink with seamless multi-tile clipping), clickable `POST /v1/notify --workspace N`, and 87 KB static C `opad-ctl-riscv64` (`4.6 ms` inside the VM).
- **Native Guided-Access-Safe Screen Recorder:** `⌘⇧3` (workspace), `⌘⇧4` (window), `⌘⇧5` / `⌥⇧R` (H.264 `.mp4` recording with Waybar `● REC` pill and zero iOS ReplayKit popups).
- **Performance & Polish:** Pre-blurred wallpaper cache + transient fanout split + zero-gray responsive WebView resize + instant non-sticky dictation HUD + clean icon-only Waybar Agents indicator.
- **All 24 stock Omarchy themes**, each `colors.toml` copied unchanged from upstream. Option–Ctrl–T previews them live across the whole desktop, and any other theme's `colors.toml` dropped into Files joins the list.
- **The Omarchy 4.6 window model:** dwindle tiling, floating windows with titlebars, the scrolling layout, **Focus Follows Pointer** defaulted on (Hyprland `follow_mouse = 1` parity), Waybar **Workspace Hover Preview** with clean WebApp / tab / site names, and the dock with minimize and restore. The logic follows a written contract with test vectors: [docs/SHARED-WM-CONTRACT.md](docs/SHARED-WM-CONTRACT.md).
- **A five-zone bar** laid out by `bar.layout` in `shell.json`, with apps registering their own indicators through `BarWidgetRegistry`, plus JSON `custom/*` widgets run over SSH.
- **Omarchy 4.6 notification boxes:** a Web Notification shim for web tiles, terminal OSC 9, 777 and 99, a Copy button for 2FA codes, quiet rules and lifetimes, and a local `/v1/notify` endpoint.
- **Universal File Explorer (Folio):** unified multi-device sidebar (**This iPad** + paired SSH computers over SFTP with 1-tap cross-device transfers), columns/list/grid views, Space to preview, plus a **1-Toggle WebDAV Class 2** server (`:8490`) to mount your iPad straight from macOS Finder (`⌘K`), Linux (`dav://`), or Windows Explorer.
- **Zero-Form Universal Clipboard:** pair once with `scripts/pair.sh --with-clipboard` and run the standalone MIT `tools/opad-clip/opad-clip` daemon on macOS, Linux, or Windows for seamless two-way clipboard sync.
- **A Private Browser** that keeps nothing, next to a native WebKit browser that keeps your sign-ins, and a **Calculator**.
- **Media and PDF Viewer** with Apple Pencil PDF signing, video trim to MP4, and a slide presenter for Notes (`---` between slides).
- **Dictation**, on-device or through your own speech server, typed into the focused terminal.
- **A GPU terminal** built on SwiftTerm: SSH imports `~/.ssh/config`, honors `ProxyJump`, auto-attaches tmux and echoes ahead on slow links.
- **Omarchy 4.6 keys with Option as SUPER:** Option–Return terminal, Option–Shift–B browser, Option–arrows focus, Option–1…9 workspaces, Option–Space Omarchy Menu, Option–A AppGrid, Option–K keybindings.
- **Two-way Omarchy 4.6 Sync** over your existing SSH sign-in: pull your host's theme, `shell.json`, web apps, notes and games, push yours back, or export everything as one bundle. Nothing is ever written over; see [Two-Way Omarchy 4.6 Sync](#two-way-omarchy-46-sync).
- **Agents bar (Omarchy 4.6).** When your host reports coding-agent usage in `~/.local/state/omarchy/agents/usage/`, the bar shows the fullest limit (warning at 75%, error at 90%). Tap it for today's tokens and prompts and each agent's limits with reset countdowns. It reads those files over your SSH session and sends nothing anywhere. Place it with `omarchy.agents` in `bar.layout`, or switch it off in Settings or Omarchy Menu › Style › Bar.
- **OPad Stream (120Hz Direct-UDP HEVC):** GeForce-NOW-style isolated Steam, Heroic, or Linux desktop streaming at up to 120 Hz directly into an OPad tile via hardware VideoToolbox decode, 48 kHz stereo PCM audio, and 120 Hz Bluetooth gamepad (`GCController`) + keyboard/mouse input (`tools/opad-stream-host`).
- **Zero-dependency MIT host (`tools/opad-stream-host/opad-stream-host`):** install once into `~/.local/bin/opad-stream-host` on your Linux host and launch **Steam (120Hz)**, **Heroic (120Hz)**, **Remote Desktop (120Hz)**, or **Stream Test Pattern (120Hz)** straight from Omarchy Menu › Apps or AppGrid over your paired SSH host (or direct `host:port` UDP).
- **Game Vibes:** the four stock Omarchy 4.6 games (Cards, Checkmate, Death Wish, Neon Swarm) ship in the app and play offline in your theme from AppGrid or Omarchy Menu › Apps › Game Vibes. Omarchy Sync carries `~/Games/vibes/` both ways: Pull brings your host's games, Push sends yours back, and a game changed on both sides is kept beside the original as `<name>-ipad` or `<name>-host`, never written over. The stock games and three.js are MIT licensed; see [THIRD_PARTY.md](THIRD_PARTY.md).
- **Ad and tracker blocking (Shields)** in every web tile, on by default: community filter lists (EasyList, EasyPrivacy and others) are downloaded from their publishers and compiled on the iPad, popups and redirects are blocked (with per-site `popupAllowlist` and TikTok compatibility), tracking parameters are stripped from links, and **Clear Website Data** wipes cookies and storage after a confirmation.
- **Agent-hackable:** the window manager is plain Swift in `Core/`, and the generic `tools/opad-ctl` drives the app through its local Control API on port 8491.

## Local Linux on iPad (`127.0.0.1`)

Run always-on local coding agents (`claude`, `codex`, `opencode`, `git`, `node`) directly on an iPad over 5G — without a remote server — by pairing OPad with an on-device Linux companion over localhost SSH (`127.0.0.1`):

- **Supported companions:** **Kernarium** (Linux 6.18 UML, port `2222`, `10.0.2.2` SLiRP host), **UTM / QEMU** (`2222`, `10.0.2.2`), **iSH-AoK** (Arch Linux ARM `aarch64`, `2222`, `127.0.0.1`), and **Andarium / Termux** (`8022`, `10.0.2.2`).
- **1-Tap Localhost pairing:** Open **Local Linux** from **AppGrid** or **Omarchy Menu › Setup › Local Linux (127.0.0.1)**. OPad automatically probes `127.0.0.1` ports `2222`, `8022`, `2200`, and `22` for a live `sshd` banner and starts its ephemeral `:8492` pairing server.
- **Zero-form bootstrap:** Copy the 1-line `scripts/local-linux-init.sh` command from the card and paste it inside iSH-AoK / Kernarium / UTM / Andarium — it initializes the Arch keyring, installs `openssh` with `pacman -Sy --noconfirm --needed openssh`, generates host keys, starts `/usr/sbin/sshd` on port `2222` without `systemd`, installs OPad's Ed25519 key into `~/.ssh/authorized_keys` (`0700`/`0600`), and prompts **Accept & Connect** in OPad (`scripts/pair.sh --local` also works standalone).

## Two-Way Omarchy 4.6 Sync

Open **Settings › Omarchy Sync** or **Omarchy Menu › Setup › Omarchy Sync** while a host is connected. Each button runs one SFTP session over the SSH sign-in you already have. Nothing runs in the background.

| Button | What it does |
|---|---|
| **Pull from Host** | Reads the host's current theme and its `~/.config/omarchy/themes`, `~/.config/omarchy/shell.json`, `~/.local/share/applications/*.desktop` web apps, `~/Notes` and `~/Games/vibes`. |
| **Push to Host** | Writes OPad's bar, dock, lock and screensaver keys into `shell.json` (other keys are left as they are, written atomically), the theme to `~/.config/omarchy/themes/<name>/`, missing web apps as `.desktop` launchers (through `omarchy-webapp-install` when the host has it), notes to `~/Notes`, sketches to `~/Notes/Sketches` and games to `~/Games/vibes`. |
| **Apply Theme on Host** | Pushes the theme, then runs `omarchy-theme-set` so the host switches too. |
| **Export Bundle** | Shares the same files as one folder, for a host you can't reach right now. |

OPad remembers what each item looked like at the last sync. If the other side changed it since then, Sync keeps both: a pushed copy lands beside the host's as `<name>-ipad`, and a pulled copy lands beside OPad's as `<name>-host`. Omarchy 4.6 paths come first (`~/.local/state/omarchy/current/`), with the 3.x paths (`~/.config/omarchy/current/`) as the fallback.

## Voice dictation: bring your own Whisper or Parakeet server

With no setup, dictation (Option–Shift–X) uses Apple's on-device `SFSpeechRecognizer`. That is only the fallback for when `dictation.endpointURL` is unset. Point OPad at your own speech server for faster, better transcripts in about a minute.

**1. Start a server** on your Linux box, Mac or GPU machine. Either of these works out of the box:

| Server type | Endpoint OPad posts to | Example |
|---|---|---|
| whisper.cpp `whisper-server`, or a Parakeet server with the same API | `POST /inference` | `whisper-server -m models/ggml-base.en.bin --host 0.0.0.0 --port 8178` |
| OpenAI-compatible transcription API: speaches (formerly faster-whisper-server), LocalAI and similar | `POST /v1/audio/transcriptions` | `http://HOST:8000/v1/audio/transcriptions` |

OPad sends a 16 kHz mono WAV as multipart `file=dictation.wav` with `response_format=json` and `language`, plus `model` when set. On the OpenAI path, `model` defaults to `parakeet`, so set it to a model your server has. It reads `{"text": ...}`, `segments[].text` or a plain-text reply. A bare `http://HOST:PORT` gets `/inference` appended; for the OpenAI shape give the full `/v1/audio/transcriptions` URL. OPad sends no API key, so use a server that doesn't require one, and keep it on your LAN or Tailscale rather than the open internet.

**2. Add a `dictation` block** to `omarchy-pad.json` (Files › On My iPad › OPad), then relaunch OPad or run `tools/opad-ctl reload-config`:

```json
"dictation": {
  "endpointURL": "http://192.168.1.20:8178",
  "model": "base.en",
  "language": "en",
  "fallbackEndpoints": ["http://my-gpu-box.tail1234.ts.net:8178"]
}
```

`model` is optional on `/inference`. `language` defaults to `en`. `fallbackEndpoints` are tried in order when a server can't be reached or answers 5xx. If every server is down, OPad says so instead of switching to Apple. Plain `http://` works for IP addresses, `.local` and bare hostnames, `127.0.0.1` and `*.ts.net`. Any other hostname needs `https://`.

**3. Pick your shortcut and mic behavior** in Settings: the dictation hotkey can be Option–Shift–X, a Control tap, a Right Option tap or Caps Lock. **Instant dictation (keeps mic open)** is on by default when a dictation server is configured, keeping the mic warm for up to 180 seconds after the last activity so the first words are never clipped. Turn it off if you prefer no orange mic dot between utterances (the mic then opens only while you dictate and closes 18 seconds after).

## Known iPadOS limitations

- **No Wi-Fi scanning.** Apple doesn't let apps list nearby networks; use Control Center to join a new one.
- **Three-finger trackpad gestures** belong to iPadOS.
- **Cmd system shortcuts** belong to iPadOS, so OPad uses Option as SUPER.
- **No background work:** iPadOS suspends an app about 30 seconds after it leaves the screen, and web tiles get no background Web Push. Use tmux on the host; OPad reconnects and reattaches when you return.
- **No local Linux and no JIT.** The real work runs on your Linux box over SSH.

<details>
<summary>Everything else</summary>

- **Omarchy Menu** (Option–Space, or the bar logo) mirrors upstream's grouped menu: Apps, Learn, Appearance, Trigger, Setup, Install, Remove, Update, System.
- **Portable status bar widgets.** Define `custom/*` widgets as JSON (`exec` over your SSH host, `return-type: json`, interval, `on-click`) and optionally import a Waybar config. A built-in live CPU / RAM / GPU host stats pill turns warning and error colors at 80% and 95% and opens `btop` when tapped.
- **19 stock Web Apps** from Omarchy's catalog (ChatGPT, YouTube, WhatsApp, Spotify, Discord, Maps and more). None open by default.
- **Auto-closing TUI tiles.** Launch a terminal program such as `btop` straight into a tile. The tile closes when the program exits.
- **Wallpaper cycling** (Option–Ctrl–Space) and an **idle ASCII screensaver**.
- **Clipboard History** (Option–Ctrl–V) keeps the last 50 entries.
- **Mako-style notifications** with a Do Not Disturb toggle and replay (Option–Shift–D / Option–Shift–N).
- **Voice dictation** (Option–Shift–X) types into the focused terminal. Speech recognition runs on the iPad by default; set `dictation.endpointURL` to send clips to your own Whisper- or Parakeet-compatible server instead ([setup](#voice-dictation-bring-your-own-whisper-or-parakeet-server)). If the on-device model is missing, OPad tells you how to install it.
- **Hyprland window control:** resize (Option–Ctrl–arrows), split toggle (Option–J), float toggle (Option–T), layout cycle (Option–L), true fullscreen (Option–F) and monocle (Option–Ctrl–F).
- **Offline Markdown Notes** (Option–Shift–W).
- **Compact iPhone Mode** for narrow windows and small screens.
- **UX polish:** multi-wallpaper packs per stock theme, touch-friendly Waybar context bar for tile actions, Cmd+= / Cmd+− / Cmd+0 terminal zoom, searchable Keybindings sheet (Option–K), and **Bonjour LAN SSH discovery** (`_ssh._tcp`).

</details>

The shell uses SwiftUI and UIKit. SwiftTerm 1.99.4 renders terminal cells, Citadel 0.9.2 provides SSH, WebKit hosts web content and PencilKit handles drawing. Rendering targets ProMotion on compatible hardware; frame rate and Pencil latency have to be measured on a physical iPad (Simulator screenshots show layout only).

A fresh launch opens an empty desktop in a random dark stock theme, with a **Get Started** arrow rising above the Dock's Terminal (click it or press Option–Return). Opening Terminal launches OPad's interactive ANSI **Setup TUI** right inside the shell (reopen anytime with `/setup` or **Omarchy Menu › Setup**): a live permissions checklist for Face ID, Local Network, Photos, and Mic + Dictation, instant toggles for Backtick → Esc and Notes Autocorrect, **Zero-Form SSH Agent Pairing** via `scripts/pair.sh` (one command on Mac/Linux, one Enter press to confirm on iPad), a **Share iPad Files (WebDAV)** mount guide, a live **Theme** picker row, and a live bottom prompt (`theme`, `ssh user@host`, `esc`, `keys`, `done`). A host seeded with `setup-mac.sh --seed-host` connects straight over SSH, and you can still edit hosts anytime with Option–comma.

## Set up with an AI agent

Point any coding agent that can run shell commands (Claude Code, Codex, Gemini CLI, opencode, Cursor, Antigravity) at the file that matches the job:

- [skills/opad-setup/SKILL.md](skills/opad-setup/SKILL.md): "Set up OPad on my iPad." It detects the iPad, builds and installs OPad, seeds SSH over USB-C and checks the iPad screen itself. You only do the physical steps: tapping Allow on the Local Network dialog, Apple Pencil touch, Option+Space and the Guided Access triple-click.
- [AGENTS.md](AGENTS.md): build, test or extend OPad. A repo map, the verify commands, and recipes for a bar widget, a menu or AppGrid app, a Game Vibes game, a theme or a keybinding.
- [docs/FAQ.md](docs/FAQ.md): questions about Apple IDs, Wi-Fi and Bluetooth in Guided Access, Sync, Game Vibes, the Agents bar and browser limits.

## Run in the Simulator

Install full Xcode with an iOS Simulator runtime that includes an iPad Pro, then install XcodeGen. From the repository root run

```sh
brew install xcodegen
xcodegen generate
xcrun simctl list devices available
xcodebuild -project OPad.xcodeproj -scheme OPad \
  -destination 'platform=iOS Simulator,id=SIMULATOR_UUID' \
  -onlyUsePackageVersionsFromResolvedFile -skipPackagePluginValidation test
```

Replace `SIMULATOR_UUID` with the identifier of the iPad you selected. The command uses the committed SwiftPM lockfile and runs the pinned SwiftTerm build-info plug-in. For interactive plug-in approval, open the project in Xcode, review the plug-in and run the scheme from there.

To run the complete suite, including Option chords against the focused native tiles, install the AXe simulator CLI and run the host driver. It holds the actual HID modifier while pressing each key, runs `xcodebuild test`, and captures simulator framebuffers. The hardware-keyboard UI tests require this driver.

```sh
brew install cameroncooke/axe/axe
scripts/test-simulator.py "$SIMULATOR_UUID" --screenshots local/screenshots --result local/verification.xcresult
```

For a separate end-to-end SSH check, run `scripts/ssh-probe/run.sh`. It creates a disposable simulator and loopback SSH server to exercise host-key trust, authentication, PTY input and reconnect.

## 30-Second Pre-Flight Checklist (Before Locking into Guided Access)

Do these once in iPadOS Settings before you triple-click into Guided Access ([setup](#wi-fi-profiles-and-kiosk-mode)):

- [ ] **Wi-Fi.** Join your main Wi-Fi networks first. Turn on iCloud Keychain and Auto-Join Personal Hotspot (if you use an iPhone or Mac) so new networks sync without leaving Guided Access.
  - Paid Apple Developer builds with `OPAD_MANAGED_WIFI=YES` can also switch saved networks in-app (`NEHotspotConfigurationManager`).
  - Hotel and airport captive portals still need an iPhone hotspot or a quick Guided Access exit.
- [ ] **Bluetooth and peripherals.** Pair your Bluetooth keyboard, mouse and headphones once under **Settings → Bluetooth**. Once paired they reconnect on their own, including multi-device channel switches such as Logitech 1/2/3.
  - AirPods and Beats (W1/H1/H2) sync automatically through iCloud.
  - Magic Keyboard, wired USB-C and 2.4 GHz USB-C dongles (Logi Bolt / Unifying) work anytime inside Guided Access with zero pairing.
- [ ] **Audio and rare re-pairing.** Switching between already-paired audio outputs works inside Guided Access through Apple's native `AVRoutePickerView` in the bar.
  - Pairing a brand-new third-party Bluetooth accessory later is a one-time 10-second trip: triple-click out of Guided Access → **Settings → Bluetooth** → back.

## Use the workspace

| Action | Shortcut |
|---|---|
| Omarchy Menu | Option–Space |
| AppGrid | Option–A |
| Open terminal, web, sketch | Option–Return, Option–Shift–B (or Option–B), Option–P |
| Private Browser | Option–Ctrl–Shift–B |
| Files, Notes, Calculator | Option–Shift–F, Option–Shift–W, Option–Shift–Q |
| Open Linux GUI app | Option–G |
| Capture and annotate | Option–Shift–C |
| Clipboard history | Option–Ctrl–V |
| Notifications: Do Not Disturb, history | Option–Shift–D, Option–Shift–N |
| Voice dictation | Option–Shift–X |
| Cycle wallpaper | Option–Ctrl–Space |
| Toggle the bar | Option–Shift–Space |
| Resize focused tile (fine) | Option–Ctrl–arrows (Option–Ctrl–Shift–arrows) |
| Toggle split direction | Option–J (or Option–\) |
| True fullscreen, monocle | Option–F, Option–Ctrl–F |
| Float or tuck the focused tile, float and pin it | Option–T, Option–O |
| Cycle layout: tiling, floating, scrolling | Option–L |
| Minimize, restore | Option–M, Option–Shift–M |
| Dock, lock | Option–Ctrl–D, Option–Ctrl–L |
| Focus left, down, up, right | Option–arrows |
| Swap tiles | Option–Shift–arrows |
| Switch workspace or move focused tile there | Option–1…9 or Option–Shift–1…9 |
| Close tile | Option–W or Option–Q |
| Keybindings sheet | Option–K (or Option–Shift–/) |
| Terminal zoom (in, out, reset) | Cmd+=, Cmd+−, Cmd+0 |
| Themes, Wi-Fi, Settings / Hosts | Option–Ctrl–T, Option–Ctrl–N, Option–comma |

Option–S shows or hides the floating scratchpad. An empty scratchpad opens a terminal. Option–Shift–S moves the focused tile into the scratchpad or returns it to the desktop. Its contents survive workspace changes and app restarts.

In Settings / Hosts, choose either Option key, Right Option only, or Command–Option as the window manager modifier. Right Option leaves Left Option available to terminal applications. Enable focus follows mouse to focus a tile on pointer entry. Scrolling over a native tile also works with pointer focus disabled. On a Magic Keyboard, turning off iPad Settings → General → Keyboard → Shortcuts and Predictive Text (and Accessibility → Hover Text → Hover Typing, if enabled) also eliminates iPadOS's OS-level floating bar system-wide.

Tiles start headerless with square corners, 2 pt borders, 10 pt between tiles and 10 pt around the layout. Press Option+U to show or hide headers. OPad remembers the choice. Empty workspaces show the theme wallpaper. Panels fade in place, new tiles open from their centers, and workspace switches are instant. Turn off animations in Settings / Hosts or enable Reduce Motion in iPad settings. Drag a divider to resize adjacent tiles. The Waybar provides workspace selection, themes, Wi-Fi and the system audio route picker. The default Wi-Fi panel shows link status and the interface address. Use Settings → Wi-Fi on the iPad to choose a network or see its name.

To keep OPad awake, tap the battery in the Waybar and switch on **Stay awake** in the Power panel. It holds only while OPad is in the foreground; the screensaver and lock screen still let the display sleep. The Wi-Fi pill shows the current SSID when iPadOS provides it. The battery percentage appears when the device reports a level.

Stock theme colors come from Omarchy. To install another theme, place its `colors.toml` at `On My iPad/OPad/Themes/<name>/colors.toml` in Files, reopen the app and select the theme with Option–Ctrl–T. See [the design spec](DESIGN.md) for the palette format and complete chord map.

## Install details

### Install with a free Apple ID (SideStore / AltStore)

A free Apple ID works, with Apple's usual limits: apps signed this way expire after 7 days and you may have a small number of active sideloaded apps. SideStore and AltStore refresh the signature for you automatically.

1. Download `OPad-v0.3.1.ipa` from [Releases](https://github.com/0xkaitou/opad/releases) on the iPad, or on a Mac and move it over with AirDrop or Files.
2. To build it yourself instead, run this on a Mac. It writes `local/OPad.ipa`; a Personal Team in `Local.xcconfig` (see below) is enough.

```sh
./scripts/setup-mac.sh --ipa-only
```

3. Open it in **SideStore** or **AltStore** and choose **Install**. Sign in with your Apple ID when asked. Keep the store app's auto-refresh enabled so OPad renews before the 7 days end.

Alternatively, run the project straight from **free Xcode** with a Personal Team. Select your team, choose a unique bundle identifier, and press Run with the iPad connected. Re-run from Xcode when the signature expires.

## Install from macOS over USB-C

1. Connect and unlock the iPad. Trust the Mac, enable Developer Mode in Settings → Privacy & Security and complete the restart if prompted.
2. Sign into Xcode with the Apple developer account that provisions this iPad. Select your team in Xcode. The default app requests no Wi-Fi signing capabilities and can use Personal Team provisioning. The bundle identifier must be available to that team.
3. In the repository root, create the ignored file `Local.xcconfig`. Replace the values below with your own. Personal provisioning data belongs outside version control.

```xcconfig
DEVELOPMENT_TEAM = YOUR_TEAM_ID
PRODUCT_BUNDLE_IDENTIFIER = your.reverse.dns.opad
CODE_SIGN_STYLE = Automatic
```

4. Run `xcrun devicectl list devices`. Substitute your device identifier in the install command.

```sh
./scripts/setup-mac.sh --device "$DEVICE_ID"
```

The script generates the project, builds a signed Release device app, checks its code signature, packages `local/OPad.ipa`, then installs with `devicectl`. For a Linux-attached iPad already registered in the profile, build without installing on the Mac:

```sh
./scripts/setup-mac.sh --ipa-only
```

### Troubleshooting: LAN SSH does not connect

Test the SSH host during onboarding, before starting Guided Access. Tap **Allow** if iPadOS requests Local Network access. If OPad reports that access is blocked, end Guided Access, enable OPad under **Settings → Privacy & Security → Local Network**, and retry. A connection refusal means the SSH server or port needs attention.

Voice dictation needs the same treatment. Before Guided Access, press Option–Shift–X once and allow Speech Recognition and Microphone, or enable them under **Settings → Privacy & Security → Speech Recognition → OPad** and **Microphone → OPad**. Guided Access hides these dialogs, so a permission left unanswered stays denied. Dictation also needs **Settings → General → Keyboard → Enable Dictation**.

### Optional in-app Wi-Fi joining and network names

For a provisioning profile that supports **Hotspot Configuration** and **Access WiFi Information**, enable both capabilities on the App ID and add `OPAD_MANAGED_WIFI = YES` to `Local.xcconfig` when using the setup script. For a manual `xcodebuild`, pass `OPAD_MANAGED_WIFI=YES`. This includes the two Wi-Fi entitlements and enables joining by name, listing networks configured by OPad, and querying the current SSID subject to iPadOS privacy permissions. Omit the setting for the default status-only panel. SSH, web tiles and USB Wi-Fi profile installation work independently of this setting.

### Seed hosts, web apps and layout

Copy [the example config](examples/omarchy-pad.json) into the ignored `local/` folder. Hosts accept `name`, `hostname`, `username`, optional `port`, an optional OpenSSH public `hostKey` for server identity pinning, and an optional `attachCommand` (for example `tmux new-session -A -s work`). A pinned web app has `name` and an HTTPS `url`. Each `workspaces` entry is an ordered list containing `terminal`, `web`, `pencil`, `settings`, `files`, `notes`, `calculator` or `viewer`. The layout seeds a fresh workspace store. An existing workspace resumes its saved layout. The app reads the configuration at launch.

```sh
./scripts/setup-mac.sh --device "$DEVICE_ID" --seed local/omarchy-pad.json
```

To pair one host without writing JSON, pass it instead of `--seed`: the installer writes a minimal `omarchy-pad.json` with that host. Use a `.local` name or LAN address on home Wi-Fi, or a Tailscale `100.x` address to reach it from anywhere with the iPadOS Tailscale app.

```sh
./scripts/setup-mac.sh --device "$DEVICE_ID" --seed-host me@studio.local --seed-name Studio
```

For key authentication add `--ssh-key /path/to/dedicated_ed25519`. This accepts an unencrypted OpenSSH Ed25519 private key assigned to the **first host in the config**. The installer writes it to `Documents/ssh-key.import` over the paired USB connection. Launch the app immediately to import it into the device-only Keychain and remove the staging file. For password authentication, enter the password in Settings / Hosts. Keep credentials out of the JSON file. Quit and reopen the app after reseeding a running installation.

A deployment can also provide a host inventory in the managed app configuration key `opad.hosts` or an array in `Documents/hosts.json`. Each entry uses `alias`, `host`, `user`, optional `port` and an optional `keyRef` to an existing app Keychain key. Managed entries take precedence over file entries with the same user, host and port. During setup, OPad checks a host with a usable credential in the background. It shows the SSH step when it needs a trust decision or the connection fails.

### Wi-Fi profiles and kiosk mode

For profile operations install Apple Configurator and choose **Install Automation Tools** from its application menu. Use the hexadecimal ECID shown by `cfgutil list` as the device identifier. Supply a Wi-Fi profile you prepared with Configurator.

```sh
./scripts/setup-mac.sh --device "$ECID" --wifi local/wifi.mobileconfig
```

On an **already supervised** iPad, `--kiosk` installs a Single App Mode profile for the installed bundle. Keep the supervising Mac available. The matching `--unlock` command removes this project's profile independently of building or signing.

```sh
./scripts/setup-mac.sh --device "$ECID" --kiosk
./scripts/setup-mac.sh --device "$ECID" --unlock
```

For a personal iPad, use Settings → Accessibility → Guided Access. Set its passcode, open OPad and triple-click the top button to enter. Triple-click and authenticate to exit. [Apple Configurator Single App Mode](https://support.apple.com/guide/apple-configurator-mac/cadbf9c172/mac)

## Install from Arch Linux or Omarchy over USB-C

Use the signed device IPA from the Mac build. Its provisioning profile must include this iPad. Install the USB tools and command-line client on the Linux machine.

```sh
sudo pacman -S --needed usbmuxd python uv
uv tool install 'pymobiledevice3==11.67.1'
uv tool update-shell
```

Connect and unlock the iPad, approve **Trust This Computer**, make the uv tools directory available in your shell, and run `pymobiledevice3 usbmux list`. Set `DEVICE_UDID` to that iPad's identifier and copy the signed IPA to the Linux computer. Run

```sh
./scripts/setup-linux.sh --device "$DEVICE_UDID" --ipa ./OPad.ipa
```

Optional arguments are `--seed /path/to/omarchy-pad.json` and `--wifi /path/to/wifi.mobileconfig`. The script reads the bundle identifier from the IPA, installs it, writes the seed through the app's Files-sharing Documents service and requests iPadOS profile installation. Approve the profile on the iPad if prompted. Open OPad to load the config. A signature or provisioning error during installation requires a fresh device build on the Mac. [pymobiledevice3](https://github.com/doronz88/pymobiledevice3)

### SSH web links, images and theme sync

Click an HTTP or HTTPS link in a terminal to open a Web tile. A loopback link in a connected SSH terminal opens a forward to the server’s loopback interface over the same authenticated connection. The iPad listener binds only to 127.0.0.1. OPad prefers the original port and otherwise uses a free local port. Web apps that require a fixed origin may need the original port to be free. Closing the last associated Web tile or disconnecting SSH closes the forward. A restored tile offers Retry after the source host reconnects.

Use Cmd+V with an image-only clipboard in a connected terminal, or use **Send to terminal** in a Pencil tile. OPad uploads a PNG over SFTP to a timestamped file under `/tmp`, creates it exclusively with mode 0600, and types the path and a space. Press Return yourself to submit a command. Uploaded files remain on the host. An optional Settings toggle removes uploads recorded by this iPad for the same SSH account after seven days.

Enable **Sync theme from host** in Settings for each host you want to read. The default paths are `~/.local/state/omarchy/current/theme/colors.toml` and `~/.local/state/omarchy/current/background` (Omarchy 4.6). If those are missing, OPad falls back to the Omarchy 3.x paths under `~/.config/omarchy/current/`. Both are editable; a custom path is used on its own. The app reads them on connect and checks for changes every 30 seconds while the host terminal has focus. Enable **Follow theme while focused** to use that host’s palette and wallpaper temporarily. To remove a cached host theme and turn off syncing, use its Remove button in Settings → Appearance.

### Run Linux GUI apps

Press Option–G or choose **Apps › Linux GUI app…** in the Omarchy Menu to launch a Linux GUI application on your SSH host inside a chromeless **Remote Display** tile. Save recurring presets under `guiApps` in `omarchy-pad.json` (`{ "name", "command", "backend"?, "host"? }`).

On first launch, OPad offers **Review script** and **Install helper** to copy [scripts/host-gui-stream.sh](scripts/host-gui-stream.sh) over SFTP to `~/.local/bin/opad-gui-stream` (mode `0755`). The helper requires no root, no systemd units, and no firewall changes. It auto-detects `selkies-gstreamer`, `kasmvncserver`, `xpra`, or `x11vnc`/`Xvnc` + `websockify` + `noVNC`, starts a per-user virtual display, and reaps idle sessions after 10 minutes or when the app exits.

Every stream binds strictly to `127.0.0.1` on the host and reaches the iPad only through an SSH local port forward bound to `127.0.0.1` on the iPad. OPad refuses non-loopback listeners and closes both the forward and the remote session when the tile closes. Magic Keyboard keys forward as HID codes (including `Escape` and `Cmd`/`Ctrl` chords) while OPad Super (⌥) chords remain intercepted by the window manager; clipboard sync stays off unless enabled per session.

### Mirror desktop notifications (Chrome, X, Slack, Discord)

iPadOS `WKWebView` does not support Service Worker Web Push (`PushManager`), so Web Push-only sites like X.com cannot push directly to a web tile. To mirror notifications from your Omarchy Linux host (Google Chrome, Chromium, Brave, Firefox, Zen, Discord, Slack, or `notify-send`) to OPad over LAN or Tailscale, install [tools/opad-notify-bridge](tools/opad-notify-bridge) on your Linux host:

```sh
sudo pacman -S python-dbus python-gobject
install -Dm755 tools/opad-notify-bridge ~/.local/bin/opad-notify-bridge
mkdir -p ~/.config/systemd/user
~/.local/bin/opad-notify-bridge --host <ipad-tailscale-ip> --print-service > ~/.config/systemd/user/opad-notify-bridge.service
systemctl --user daemon-reload && systemctl --user enable --now opad-notify-bridge.service
```

Enable `"control": { "enabled": true, "allowMeshDrive": true }` (or set a bearer `"token"` and put `OPAD_TOKEN=...` in `~/.config/opad-notify-bridge.env`) in `omarchy-pad.json`. Because it monitors D-Bus `org.freedesktop.Notifications.Notify` directly, it works identically with Omarchy's default Google Chrome or any other Linux browser, and works off the same Wi-Fi over Tailscale while OPad is awake. *(Brave users: enable `brave://settings/privacy` → "Use Google services for push messaging" so sites like X can register Web Push.)*

### Inspect a Web tile

Press Option+I in a Web tile to open its console. Filter by level or text, select a row to copy it, or use Copy with no selection to copy all visible rows. Escape closes the drawer. Each tile retains up to 1,000 entries across navigations, including JavaScript errors and request status and timing. Closing the tile clears its console.

### Use an external display

Connect a USB-C monitor to put workspaces 1–5 on the monitor and 6–9 on the iPad. The workspace shortcuts focus the corresponding display. Option+Ctrl+M switches the keyboard target. Option+Ctrl+Shift+M moves the focused tile to the other display’s current workspace. Pencil stays on the iPad. Each display has its own scratchpad. Unplugging makes all nine workspaces available on iPad and returns the monitor’s tiles to the tablet. Reconnecting restores the monitor layout using the surviving tiles.

## Optional: embedded Tailscale

Builds can embed userspace Tailscale so SSH tiles reach hosts on your private network without a separate VPN app. It is off by default and needs a locally built framework; see [docs/EMBEDDED-TAILSCALE.md](docs/EMBEDDED-TAILSCALE.md).

## License

## Plugin Store & Workspace Hover Preview

- **PR-Backed Plugin Store** (**Omarchy Menu → Install → Plugin Store** or **Setup → Plugins → Browse Store**): 1-tap install and removal of community Themes, Waybar Host Widgets, and Web Apps backed by [`catalog/plugins.json`](catalog/plugins.json) (offline-ready with bundled fallback), plus **Install from URL** validated by the shared Rust `opad-core` engine. See [docs/CONTRIBUTING-PLUGINS.md](docs/CONTRIBUTING-PLUGINS.md) to add a plugin via a 1-file PR.
- **Workspace Hover Preview**: Hovering over an occupied Waybar workspace pill (1–9) reveals a sharp Omarchy preview card (live cached thumbnail or proportional tile schematic, inspired by [tornikegomareli/omarchy-spaces](https://github.com/tornikegomareli/omarchy-spaces)) with click-to-focus on individual miniature tiles. Toggleable under **Plugin Store → Built-in** or **Setup → Plugins**.

OPad source is available under the [MIT License](LICENSE). Dependency and theme credits are listed in [THIRD_PARTY.md](THIRD_PARTY.md).
