# AGENTS.md: start here

This file is for any coding agent (Claude Code, Codex, Gemini CLI, opencode, Cursor, Antigravity and others) opening OPad with no prior context. OPad is a native iPadOS shell in Swift (SwiftUI and UIKit) that looks and works like the Omarchy desktop and does the real work on a Linux host over SSH. There is no Linux on the iPad.

Pick the entry point that matches what your human asked for:

| Task | Read |
|---|---|
| Install OPad on their iPad | [skills/opad-setup/SKILL.md](skills/opad-setup/SKILL.md) |
| Answer a question about OPad | [docs/FAQ.md](docs/FAQ.md), then [README.md](README.md) |
| Build, fix or extend OPad | the rest of this file, then [DESIGN.md](DESIGN.md) |
| Change window-manager behavior | [docs/SHARED-WM-CONTRACT.md](docs/SHARED-WM-CONTRACT.md) (written rules with test vectors) |

## Rules that apply to every change

[CLAUDE.md](CLAUDE.md) holds the project laws: treat every web app like a native app (one shared persistent `WKWebsiteDataStore.default()`, no cold reloads, real app identity, no browser or iPadOS noise), and draw Nerd Font glyphs only through `NerdIcon(glyph, size:)` (App/StockAppearance.swift), never through a bare `Text`. Read it before you edit.

- `Core/` is pure Swift with no UIKit, so a change there gets a unit test in `Tests/`.
- Motion follows the stock Omarchy motion table in `App/StockMotion.swift`. `scripts/check-motion.py` enforces it.
- Keep personal values (team ID, bundle ID, hosts, keys) in the gitignored `Local.xcconfig` and `local/`. Never commit them.

## Repo map

| Folder | What lives there |
|---|---|
| `Core/` | Pure Swift: layouts, models, parsers, policies. Compiled into the app and into `CoreTests`. |
| `App/` | SwiftUI and UIKit: views, tiles, controllers, WebKit, SSH and SFTP. `App/ShellModel.swift` holds `WindowManager`, the app's central object. |
| `Resources/` | Stock themes (`Themes/<name>/colors.toml`), wallpapers, the app catalog, fonts, licenses, Game Vibes games (`Games/vibes/`). |
| `Tests/` | `CoreTests` (unit tests for `Core/`). |
| `AppTests/` | `ShellIntegrationTests`, hosted in the app. |
| `UITests/` | `ShellUITests` (hardware-keyboard UI tests, driven by `scripts/test-simulator.py`). |
| `scripts/` | Setup (`setup-mac.sh`, `setup-linux.sh`, `seed-ssh.sh`, `pair.sh`, `screen-ipad.sh`), checks, and the host GUI helper. |
| `tools/opad-ctl` | Python CLI for the local Control API on port 8491: state, screenshot, open, web, toast, notify, bar-widget. |
| `examples/omarchy-pad.json` | Sample seed config (hosts, web apps, workspaces). |

### Where each feature lives

| Feature | Files |
|---|---|
| Window manager (tiling, floating, scrolling, workspaces, scratchpad) | `App/ShellModel.swift` (`WindowManager`), `Core/Desktop.swift`, `Core/FloatingLayout.swift`, `Core/FloatingWorkspace.swift`, `Core/ScrollingLayout.swift`, `Core/Scratchpad.swift`, `Core/DisplayLayout.swift` |
| Themes | `Core/OmarchyPalette.swift` (parses `colors.toml`), `App/Theme.swift` (stock, user and host themes), `Resources/Themes/`, `Core/WallpaperCatalog.swift` |
| Waybar and indicators | `Core/BarModules.swift` (modules, `BarWidgetRegistry`), `Core/BarLayout.swift` (`bar.layout` zones), `Core/BarModel.swift`, `App/BarControls.swift`, `App/BarPanels.swift` |
| Custom `custom/*` SSH widgets | `Core/WaybarWidgets.swift` (`WaybarWidgetDefinition`, `WidgetsConfig`), `App/WaybarWidgetRunner.swift`, `App/WaybarWidgetPills.swift` |
| Agents bar (Omarchy 4.6 coding-agent usage over SSH) | `Core/AgentUsageModel.swift`, `App/AgentUsageController.swift` |
| Two-way Omarchy Sync and Export Bundle | `Core/OmarchyPortability.swift` (`OmarchyHostPaths`, `GameVibes`, theme export), `Core/ShellJSON.swift` (shell.json merge), `App/OmarchySync.swift` (Pull, Push, Apply Theme on Host, bundle) |
| Game Vibes | `Resources/Games/vibes/` (games plus `three.min.js`), `GameVibes` in `Core/OmarchyPortability.swift`, `WindowManager.gameVibesItems()` and `openGame(_:)` in `App/ShellModel.swift`, `AppGridView(games: true)` in `App/Pickers.swift` |
| Omarchy Menu and AppGrid | `Core/OmarchyMenuCatalog.swift` (items and `OmarchyMenuAction`), `App/OmarchyMenuView.swift`, `App/Pickers.swift` (`AppGridView` lists the menu's `root.apps` group), `Core/AppIconResolver.swift` (app glyphs) |
| Keybindings | `App/KeyboardBindings.swift` (chord table), `WindowManager.run(_:)` in `App/ShellModel.swift` (actions), `Core/KeybindingsCatalog.swift` (the Option–Shift–/ sheet) |
| Browser and Shields | `App/NativeTiles.swift` (web tiles), `App/BrowserChrome.swift`, `App/Shields.swift`, `Core/BrowserShield.swift`, `Core/ContentBlockerRules.swift`, `Core/AdblockListParser.swift`, `Core/FilterListCatalog.swift`, `Core/PrivateBrowsing.swift`, `App/WebFullscreenExit.swift` |
| Terminal and SSH | `App/Terminal.swift` (SwiftTerm and Citadel), `Core/SSHConfigParser.swift`, `App/ProxyJumpTransport.swift`, `App/PredictiveEcho.swift`, `Core/PredictiveEchoEngine.swift`, `App/LoopbackForward.swift`, `Core/BonjourSSHDiscovery.swift`, `Core/AgentPairing.swift`, `App/AgentPairingServer.swift` |
| Files and SFTP | `Core/FilesModel.swift`, `Core/FilesBackend.swift`, `App/FilesTile.swift`, `App/FilesSFTP.swift` |
| On-Device Linux (Arch Linux RISC-V in TinyEMU) and Local Linux companions | `Core/OnDeviceLinux.swift`, `App/OnDeviceLinuxRuntime.swift`, `App/LocalLinuxSheet.swift`, `Core/LocalLinuxCompanion.swift`, `scripts/build-on-device-linux-image.sh`, `scripts/local-linux-init.sh` |
| Remote Display (Linux GUI apps) | `App/RemoteDisplayTile.swift`, `App/RemoteDisplayBridge.swift`, `Core/RemoteDisplaySpec.swift`, host helper `scripts/host-gui-stream.sh` |
| Dictation | `App/VoiceDictation.swift`, `App/DictationAudioCapture.swift`, `Core/VoiceDictationModel.swift`, `Core/DictationEngine.swift` |
| Notifications | `Core/NotificationCenterModel.swift`, `Core/NotificationDelivery.swift` (web shim, `opadNotify` handler), `App/WebNotificationBridge.swift`, `App/NotificationStackView.swift` |
| Control API | `Core/ControlAPI.swift`, `App/ControlController.swift`, `App/ControlDriveController.swift`, `tools/opad-ctl` |

## Build, test and verify

Needs full Xcode with an iPad simulator runtime, and XcodeGen (`brew install xcodegen`). `OPad.xcodeproj` is generated, so run `xcodegen generate` after you add or move files.

```sh
xcodegen generate
xcrun simctl list devices available          # pick an iPad, use its UUID below

# Unit tests for Core/
xcodebuild -project OPad.xcodeproj -scheme OPad \
  -destination 'platform=iOS Simulator,id=SIMULATOR_UUID' \
  -onlyUsePackageVersionsFromResolvedFile -skipPackagePluginValidation \
  test -only-testing:CoreTests

# App-hosted integration tests
xcodebuild -project OPad.xcodeproj -scheme OPad \
  -destination 'platform=iOS Simulator,id=SIMULATOR_UUID' \
  -onlyUsePackageVersionsFromResolvedFile -skipPackagePluginValidation \
  test -only-testing:ShellIntegrationTests

# Checks that must pass before every commit
python3 scripts/check-nerd-icons.py
python3 scripts/check-motion.py
scripts/verify-public-clean.sh                # prints "0 hits" when clean
```

The full suite, including the hardware-keyboard UI tests, runs through `scripts/test-simulator.py` (see README, "Run in the Simulator").

**Wi-Fi build flag.** `OPAD_MANAGED_WIFI = NO` is the default and works with a free Apple ID: the Wi-Fi panel shows link status only. `OPAD_MANAGED_WIFI = YES` (put it in `Local.xcconfig`) adds the Hotspot Configuration and Access WiFi Information entitlements for in-app joining and the live network name. Those entitlements need a paid Apple Developer account.

**Physical iPads: install Release builds.** `scripts/setup-mac.sh` builds `-configuration Release`. If you call `xcodebuild` yourself for a device, use Release and pass `ENABLE_DEBUG_DYLIB=NO`. A Debug build splits the app into a stub plus a debug dylib meant for running under Xcode. Don't ship that to an iPad that will relaunch it on its own or sit in Guided Access.

```sh
xcodebuild -project OPad.xcodeproj -scheme OPad -configuration Release \
  -destination 'generic/platform=iOS' -onlyUsePackageVersionsFromResolvedFile \
  -skipPackagePluginValidation -allowProvisioningUpdates \
  ENABLE_DEBUG_DYLIB=NO build
```

Don't pass `-xcconfig Local.xcconfig`. `Config.xcconfig` already includes it, and a command-line `-xcconfig` overrides every target's own settings, so any extra target (an app extension, say) ends up with the app's bundle ID and the install fails with `DuplicateIdentifier`. The public app is a single target with one bundle ID and no App Group.

To drive a running app (Simulator or iPad on the same network), use `tools/opad-ctl state`, `tools/opad-ctl screenshot -o shot.png` and `tools/opad-ctl --help`. Look at the result. Don't trust a passing build alone.

## Recipes: how to build X for your human

### 1. A Waybar pill or custom SSH widget

**No code: a JSON widget.** Add it to `widgets` in `omarchy-pad.json` (Waybar's own field names, decoded by `WaybarWidgetDefinition` in `Core/WaybarWidgets.swift`):

```json
"widgets": [
  { "name": "vpn", "exec": "~/.local/bin/vpn-status", "return-type": "json", "interval": 10, "on-click": "nmtui" }
]
```

`exec` runs over the host's existing SSH session. With `return-type: json` it prints Waybar's `{"text", "tooltip", "class"}`. Place it by adding `"custom/vpn"` to a zone of `bar.layout` in `shell.json`.

**No rebuild: from a script.** `tools/opad-ctl bar-widget register my-id --text "42" --tint accent --zone right` registers an entry in `BarWidgetRegistry` for the session (`update`, `remove` too). It lasts until the app relaunches.

**A built-in pill like Agents.** Follow `Core/AgentUsageModel.swift` and `App/AgentUsageController.swift`: a pure model in `Core/` that parses what one SSH command prints, a controller in `App/` that runs it over the connected session on a timer, a module id such as `omarchy.agents` that `bar.layout` can place, and a popover in `App/BarPanels.swift`. Add a `Tests/` file for the parser.

### 2. An Omarchy Menu item or AppGrid app

AppGrid (Option–Shift–Space) shows the actions in the Omarchy Menu's `root.apps` group, so one entry adds both.

1. Add an `OmarchyMenuItem` to the Apps children in `Core/OmarchyMenuCatalog.swift` with a unique `id`, a Nerd Font `icon`, a `label`, search `aliases` and an `action`. Reuse an existing `OmarchyMenuAction` (`openWebApp`, `openPanel`, `openTerminal`…) if you can.
2. A new action case also needs a handler in `App/OmarchyMenuView.swift` and in `AppGridView`'s `run` in `App/Pickers.swift`.
3. Give the app its glyph in `Core/AppIconResolver.swift`, and update the counts in `Tests/AppIconResolverTests.swift` and `AppTests/AppIconBundleTests.swift`.
4. Run `python3 scripts/check-nerd-icons.py` and `python3 scripts/check-appicon-glyphs.py`.

A plain web app needs no code: add `{ "name", "url" }` to `webApps` in `omarchy-pad.json`.

### 3. An offline Game Vibes game

A game is a folder `<slug>/index.html` (with an optional `icon.svg`) next to a shared `three.min.js`, the same tree as Omarchy 4.6's `~/Games/vibes/`.

- **No rebuild:** put it in `~/Games/vibes/<slug>/` on the host and choose Omarchy Sync › Pull from Host. Or copy it into Files › On My iPad › OPad › Games/vibes/<slug>/.
- **Shipped with the app:** add it under `Resources/Games/vibes/<slug>/`. Keep the license compatible and credit it in `THIRD_PARTY.md`.
- **Slug:** `^[a-z0-9][a-z0-9-]{0,63}$`. Allowed files are html, js, css, svg, webp and png: at most 64 per game, 8 MB each (`GameVibes` in `Core/OmarchyPortability.swift`).
- **Load three.js** with `<script src="../three.min.js"></script>`. There is no network, and the page can read only `Documents/Games/vibes/`.
- **Theme contract:** OPad opens `index.html#palette=<JSON>`, URL-encoded with keys `mode` (`dark` or `light`) and `background`, `foreground`, `accent`, `muted`, `red`, `green`, `yellow`, `blue`, `magenta`, `cyan` and `orange` as `#rrggbb` (Omarchy's `omarchy-theme-color --all` keys). A key the theme lacks is left out, so keep your own default for it. Parse `location.hash` at startup.
- **Input:** a Magic Keyboard delivers ordinary `keydown` and `keyup` with `event.code`. Scores in `localStorage` stay on that device.
- Test with `Tests/GameVibesTests.swift`.

### 4. A theme or a keybinding chord

**Theme.** Any Omarchy `colors.toml` works. Users drop it at Files › On My iPad › OPad › Themes/<name>/colors.toml (optionally with a `background` image) and pick it with Option–T. To ship one, add `Resources/Themes/<name>/colors.toml`. `Core/OmarchyPalette.swift` parses it; the format is in [DESIGN.md](DESIGN.md).

**Keybinding.** Add a row to the chord table in `App/KeyboardBindings.swift` (`.init(code:.keyboardX, input:"x", action:"my-action", flags:[.alternate,.shift])`; Option is SUPER). Handle `"my-action"` in `WindowManager.run(_:)` in `App/ShellModel.swift`. List it in `Core/KeybindingsCatalog.swift` so the Option–Shift–/ sheet shows it. Check the table for a chord that is already taken (`Tests/KeyboardTests.swift`). Cmd chords belong to iPadOS.

### 5. Opening OPad's Setup & Permissions TUI from SSH

If a user reports Face ID, Local Network, Photos, or Dictation permissions not working, open OPad's live Interactive Setup TUI right inside their SSH terminal without disconnecting by emitting `OSC 777;opad;setup`:

```bash
printf '\033]777;opad;setup\007'
```

Users can also reopen it anytime by typing `/setup` (or `/opad`) in DemoShell or any primary-screen SSH prompt, or via **Super + Space -> Setup -> Setup Checklist (TUI)**.

## More

- [DESIGN.md](DESIGN.md): palette format, chord map, motion, visual rules.
- [docs/SHARED-WM-CONTRACT.md](docs/SHARED-WM-CONTRACT.md): the window-manager contract and its test vectors.
- [docs/EMBEDDED-TAILSCALE.md](docs/EMBEDDED-TAILSCALE.md): optional embedded Tailscale.
- [CONTRIBUTING.md](CONTRIBUTING.md): pull request rules.
