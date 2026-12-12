import SwiftUI

/// Notch / Dynamic Island–aware compact 28pt Waybar for iPhone & narrow screens.
/// Displays the Omarchy launcher mark, compact workspaces (1–5 + active), tile counter,
/// split toggle, Wi-Fi icon, and 24-hour clock using stock Omarchy theme tokens.
struct CompactWaybar: View {
    @ObservedObject var wm: WindowManager
    @ObservedObject var wifi: Wireless
    @Binding var compactMode: CompactLayout.Mode

    private var t: Theme { wm.theme }

    private var occupiedSpaces: Set<Int> {
        Set(wm.desk.spaces.enumerated().compactMap { $0.element.root != nil ? $0.offset : nil })
    }

    private var shownSpaces: [Int] {
        CompactLayout.visibleWorkspaces(active: wm.desk.active, occupied: occupiedSpaces)
    }

    private var currentTiles: [Tile] {
        wm.desk.current.root?.tiles ?? []
    }

    var body: some View {
        HStack(spacing: 4) {
            Button { wm.run("Command palette") } label: {
                StockAppearance.launcher
                    .resizable()
                    .scaledToFit()
                    .frame(width: 15, height: 15)
                    .frame(width: 28, height: ShellGeometry.waybarHeight)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Open commands")

            HStack(spacing: 2) {
                ForEach(shownSpaces, id: \.self) { index in
                    let active = wm.desk.active == index
                    let urgent = wm.urgent.contains(index)
                    let occupied = wm.desk.spaces[index].root != nil
                    Button { wm.run("ws\(index + 1)") } label: {
                        VStack(spacing: 1) {
                            Text("\(index + 1)")
                                .font(StockAppearance.font(size: 11, weight: active ? .semibold : .regular))
                            if active {
                                Rectangle().frame(width: 9, height: 2)
                            } else if urgent {
                                Circle().fill(Color(t.bg)).frame(width: 4, height: 4)
                            } else if occupied {
                                Circle().frame(width: 3, height: 3)
                            }
                        }
                        .foregroundStyle(Color(urgent ? t.bg : active ? t.accent : occupied ? t.fg : t.fgMuted))
                        .frame(width: 24, height: ShellGeometry.waybarHeight)
                        .background(Color(urgent ? t.accent : t.surface))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(BarInstantPressStyle())
                    .accessibilityLabel("Workspace \(index + 1)")
                    .accessibilityValue(active ? "Active" : urgent ? "Urgent" : "Inactive")
                }
            }

            Spacer(minLength: 4)

            CompactNoticeOrTileView(
                transients: wm.transients,
                theme: t,
                tileTitle: wm.currentTile.map { wm.context(for: $0).title },
                tileCounter: CompactLayout.tileCounter(tiles: currentTiles, focus: wm.desk.current.focus),
                onCycle: { wm.run("cycle-next") }
            )

            if currentTiles.count >= 2 {
                Button {
                    compactMode = compactMode == .monocle ? .splitVertical : .monocle
                } label: {
                    Image(systemName: compactMode == .monocle ? "rectangle.split.1x2" : "rectangle")
                        .foregroundStyle(Color(compactMode == .splitVertical ? t.accent : t.fgMuted))
                        .frame(width: 24, height: ShellGeometry.waybarHeight)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(compactMode == .monocle ? "Split vertically" : "Monocle layout")
            }

            HStack(spacing: 6) {
                if currentTiles.isEmpty {
                    Button { wm.run("terminal") } label: {
                        Image(systemName: "terminal")
                            .foregroundStyle(Color(t.accent))
                            .frame(width: 24, height: ShellGeometry.waybarHeight)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("New terminal")
                }
                Button { wm.run("Wi-Fi") } label: {
                    Image(systemName: wifi.symbol)
                        .foregroundStyle(Color(wifi.linkState == .online ? t.ok : wifi.linkState == .limited ? t.warn : t.err))
                }
                .accessibilityLabel("Wi-Fi")

                TimelineView(.periodic(from: Date(timeIntervalSince1970: 0), by: 60)) { time in
                    Text(Waybar.shortClock.string(from: time.date))
                        .foregroundStyle(Color(t.fg))
                }
            }
        }
        .padding(.horizontal, 8)
        .frame(height: ShellGeometry.waybarHeight)
        .background(Color(t.surface))
        .overlay(alignment: .bottom) {
            Rectangle().fill(Color(t.borderInactive)).frame(height: 1)
        }
        .font(StockAppearance.font(size: 11, weight: .regular))
        .buttonStyle(.plain)
    }
}

/// Thumb-ergonomic quick-key strip for Compact iPhone Mode anchored above the home indicator
/// or software keyboard whenever no hardware keyboard is connected.
/// First-boot / empty workspace callout for Compact iPhone Mode where the iPad Dock is hidden.
struct CompactEmptyDesktop: View {
    @ObservedObject var wm: WindowManager
    private var t: Theme { wm.theme }

    var body: some View {
        VStack(spacing: 10) {
            Spacer()
            Button { wm.run("terminal") } label: {
                HStack(spacing: 8) {
                    Image(systemName: "terminal")
                        .font(.system(size: 15, weight: .semibold))
                    Text("Open Terminal")
                        .font(StockAppearance.font(size: 13, weight: .semibold))
                }
                .foregroundStyle(Color(t.bg))
                .padding(.horizontal, 18)
                .padding(.vertical, 11)
                .background(Color(t.accent))
                .clipShape(RoundedRectangle(cornerRadius: t.radius))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open Terminal")
            .accessibilityIdentifier("compact-open-terminal")

            Button { wm.run("Omarchy Menu") } label: {
                Text("Omarchy Menu")
                    .font(StockAppearance.font(size: 11, weight: .medium))
                    .foregroundStyle(Color(t.fg))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color(t.surface).opacity(0.92))
                    .overlay {
                        RoundedRectangle(cornerRadius: t.radius)
                            .strokeBorder(Color(t.borderInactive), lineWidth: 1)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: t.radius))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Omarchy Menu")
            .padding(.bottom, 20)
        }
    }
}

struct CompactQuickKeys: View {
    @ObservedObject var wm: WindowManager
    @ObservedObject private var keyboard = KeyboardPresence.shared
    private let inputs = Notification.Name("opad.quickTerminalInput")

    private var t: Theme { wm.theme }
    private var control: Bool { keyboard.stickyControl }
    private var option: Bool { keyboard.stickyOption }
    /// Paste belongs to terminal surfaces only; the key dims when the focused tile has no session to write to.
    private var isTerminalFocused: Bool { wm.currentTile?.kind.isTerminalSurface == true }

    private struct KeySpec: Identifiable {
        let id: String
        let label: String
        let bytes: (Bool, Bool) -> Data
        let direction: Direction?
        let isEscape: Bool
    }

    private var keys: [KeySpec] {
        [
            KeySpec(id: "esc", label: "ESC", bytes: { _, opt in Data(opt ? [0x1b, 0x1b] : [0x1b]) }, direction: nil, isEscape: true),
            KeySpec(id: "tab", label: "TAB", bytes: { _, opt in Data(opt ? [0x1b, 0x09] : [0x09]) }, direction: nil, isEscape: false),
            KeySpec(id: "left", label: "←", bytes: { c, o in Self.arrowBytes("D", control: c, option: o) }, direction: .left, isEscape: false),
            KeySpec(id: "down", label: "↓", bytes: { c, o in Self.arrowBytes("B", control: c, option: o) }, direction: .down, isEscape: false),
            KeySpec(id: "up", label: "↑", bytes: { c, o in Self.arrowBytes("A", control: c, option: o) }, direction: .up, isEscape: false),
            KeySpec(id: "right", label: "→", bytes: { c, o in Self.arrowBytes("C", control: c, option: o) }, direction: .right, isEscape: false),
            KeySpec(id: "pipe", label: "|", bytes: { _, _ in Data("|".utf8) }, direction: nil, isEscape: false),
            KeySpec(id: "tilde", label: "~", bytes: { _, _ in Data("~".utf8) }, direction: nil, isEscape: false),
            KeySpec(id: "slash", label: "/", bytes: { _, _ in Data("/".utf8) }, direction: nil, isEscape: false)
        ]
    }

    var body: some View {
        if !keyboard.attached {
            HStack(spacing: 0) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 2) {
                        keyButton(keys[0])
                        keyButton(keys[1])
                        modifierButton("CTRL", active: control) { keyboard.stickyControl.toggle() }
                        modifierButton("OPT", active: option) { keyboard.stickyOption.toggle() }
                        ForEach(keys.dropFirst(2)) { spec in
                            keyButton(spec)
                        }
                    }
                    .padding(.horizontal, 4)
                }
                Button { runAction("terminal-paste") } label: {
                    Image(systemName: "doc.on.clipboard")
                        .frame(width: 36, height: CompactLayout.quickKeysHeight)
                        .foregroundStyle(Color(t.fg))
                        .background(Color(t.surface))
                        .contentShape(Rectangle())
                }
                .disabled(!isTerminalFocused)
                .opacity(isTerminalFocused ? 1 : 0.4)
                .accessibilityLabel("Paste from clipboard")
                .accessibilityIdentifier("quick-keys-paste")
                Button { keyboard.toggleSoftKeyboard() } label: {
                    Image(systemName: keyboard.softKeyboardRequested ? "keyboard.chevron.compact.down" : "keyboard")
                        .frame(width: 36, height: CompactLayout.quickKeysHeight)
                        .foregroundStyle(Color(keyboard.softKeyboardRequested ? t.bg : t.fg))
                        .background(Color(keyboard.softKeyboardRequested ? t.accent : t.surface))
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(keyboard.softKeyboardRequested ? "Hide keyboard" : "Show keyboard")
                .accessibilityIdentifier("toggle-soft-keyboard")
                Menu {
                    Section("Workspace") {
                        Button("Command palette") { runAction("Command palette") }
                        Button("Omarchy Menu") { runAction("Omarchy Menu") }
                        Button("New terminal") { runAction("terminal") }
                        Button("New notes") { runAction("notes") }
                        Button("New browser") { runAction("web") }
                        Button("New sketch") { runAction("pencil") }
                        Button("Linux GUI app") { runAction("gui-app") }
                        Button("True fullscreen") { runAction("fullscreen") }
                        Button("Close tile") { runAction("close") }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .frame(width: 36, height: CompactLayout.quickKeysHeight)
                        .foregroundStyle(Color(t.accent))
                        .background(Color(t.surface))
                }
                .accessibilityLabel("Quick commands")
            }
            .frame(height: CompactLayout.quickKeysHeight)
            .background(Color(t.surface))
            .overlay(alignment: .top) {
                Rectangle().fill(Color(t.borderInactive)).frame(height: ShellGeometry.borderWidth)
            }
            .font(StockAppearance.font(size: 11, weight: .medium))
            .foregroundStyle(Color(t.fg))
            .buttonStyle(.plain)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("compact-quick-keys")
            .onChange(of: wm.currentTile?.id) { resetModifiers() }
            .onChange(of: wm.panel) { resetModifiers() }
        }
    }

    private func keyButton(_ spec: KeySpec) -> some View {
        Button { trigger(spec) } label: {
            Text(spec.label)
                .frame(minWidth: 34, minHeight: 32)
                .padding(.horizontal, 4)
                .background(Color(t.bg))
                .overlay {
                    Rectangle().strokeBorder(Color(t.borderInactive), lineWidth: 1)
                }
        }
        .accessibilityLabel(spec.direction?.rawValue.capitalized ?? spec.label)
    }

    private func modifierButton(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .frame(minWidth: 38, minHeight: 32)
                .padding(.horizontal, 4)
                .foregroundStyle(Color(active ? t.bg : t.fg))
                .background(Color(active ? t.accent : t.bg))
                .overlay {
                    Rectangle().strokeBorder(Color(active ? t.accent : t.borderInactive), lineWidth: 1)
                }
        }
        .accessibilityValue(active ? "On for next key" : "Off")
    }

    private func resetModifiers() { keyboard.clearStickyModifiers() }

    private func runAction(_ action: String) {
        resetModifiers()
        wm.run(action)
    }

    private func trigger(_ spec: KeySpec) {
        defer { resetModifiers() }
        if wm.panel != nil {
            if spec.isEscape { wm.run("escape") }
            else if spec.direction == .up { wm.run("modal-up") }
            else if spec.direction == .down || spec.id == "tab" { wm.run("modal-down") }
            return
        }
        if let dir = spec.direction, option && !control {
            wm.run(dir.rawValue)
            return
        }
        if let tile = wm.currentTile, tile.kind.isTerminalSurface {
            let payload = spec.bytes(control, option)
            NotificationCenter.default.post(name: inputs, object: tile.id, userInfo: ["data": payload])
        } else if spec.isEscape {
            if wm.desk.current.isFullscreen { wm.run("fullscreen") }
            else if wm.currentTile?.kind == .web { wm.run("web-escape") }
        } else if let dir = spec.direction {
            wm.run(dir == .left || dir == .up ? "cycle-prev" : "cycle-next")
        }
    }

    private static func arrowBytes(_ final: String, control: Bool, option: Bool) -> Data {
        let modifier = 1 + (control ? 4 : 0) + (option ? 2 : 0)
        let prefix = modifier == 1 ? "\u{1b}[" : "\u{1b}[1;\(modifier)"
        return Data((prefix + final).utf8)
    }
}


private struct CompactNoticeOrTileView: View {
    @ObservedObject var transients: ShellTransientState
    let theme: Theme
    let tileTitle: String?
    let tileCounter: String?
    let onCycle: () -> Void

    var body: some View {
        if !transients.notice.isEmpty {
            Text(transients.notice)
                .foregroundStyle(Color(theme.warn))
                .lineLimit(1)
                .truncationMode(.tail)
        } else if let tileTitle {
            Button(action: onCycle) {
                HStack(spacing: 4) {
                    Text(tileTitle)
                        .foregroundStyle(Color(theme.fg))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if let tileCounter {
                        Text(tileCounter)
                            .foregroundStyle(Color(theme.accent))
                    }
                }
            }
            .accessibilityLabel("Cycle tile")
        }
    }
}
