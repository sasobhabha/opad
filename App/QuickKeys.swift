import Foundation
import GameController
import SwiftUI

@MainActor final class KeyboardPresence: ObservableObject {
    static let shared = KeyboardPresence()
    static let softKeyboardChangedNotification = Notification.Name("opad.softKeyboardChanged")
    @Published private(set) var attached: Bool
    @Published private(set) var softKeyboardRequested = false
    @Published private(set) var softKeyboardHeight: CGFloat = 0
    @Published var stickyControl = false
    @Published var stickyOption = false

    private var softState = SoftKeyboardPolicy.State()

    /// R22b d-N6: GameController reports the keyboard a few frames after launch, so a cold start trusts the last launch's
    /// answer until it does (or until `KeyboardPresenceLaunch.grace` passes), instead of flashing QuickKeys.
    static let lastKey = "keyboard.lastAttached"
    private init() {
        let defaults = UserDefaults.standard
        attached = KeyboardPresenceLaunch.initial(coalesced: GCKeyboard.coalesced != nil, lastKnown: defaults.bool(forKey: Self.lastKey))
        let notifications = NotificationCenter.default
        notifications.addObserver(self, selector: #selector(connected), name: .GCKeyboardDidConnect, object: nil)
        notifications.addObserver(self, selector: #selector(refresh), name: .GCKeyboardDidDisconnect, object: nil)
        notifications.addObserver(self, selector: #selector(refresh), name: UIApplication.didBecomeActiveNotification, object: nil)
        notifications.addObserver(self, selector: #selector(keyboardWillChangeFrame(_:)), name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        notifications.addObserver(self, selector: #selector(keyboardWillHide(_:)), name: UIResponder.keyboardWillHideNotification, object: nil)
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(KeyboardPresenceLaunch.grace))
            self?.settled = true
            self?.refresh()
        }
    }

    func requestSoftKeyboard() {
        let hardware = GCKeyboard.coalesced != nil || attached
        let active = softState.tapTerminal(hardwareAttached: hardware)
        syncSoftState(notify: active || softKeyboardRequested)
    }

    func toggleSoftKeyboard() {
        let hardware = GCKeyboard.coalesced != nil || attached
        if !hardware && softKeyboardHeight > 0 && !softKeyboardRequested {
            // A non-terminal field (e.g. Web/Notes) is showing the soft keyboard: dismiss it cleanly.
            UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
            return
        }
        _ = softState.toggleSoftKeyboard(hardwareAttached: hardware)
        syncSoftState(notify: true)
    }

    func dismissSoftKeyboard() {
        let wasRequested = softState.softKeyboardRequested
        softState.dismissSoftKeyboard()
        syncSoftState(notify: wasRequested)
    }

    func clearStickyModifiers() {
        softState.clearStickyModifiers()
        if stickyControl { stickyControl = false }
        if stickyOption { stickyOption = false }
    }

    private func syncSoftState(notify: Bool) {
        if softKeyboardRequested != softState.softKeyboardRequested {
            softKeyboardRequested = softState.softKeyboardRequested
        }
        if notify {
            NotificationCenter.default.post(name: Self.softKeyboardChangedNotification, object: nil)
        }
    }

    @objc private func connected() {
        softState.hardwareConnected()
        stickyControl = false
        stickyOption = false
        softKeyboardHeight = 0
        set(true)
        syncSoftState(notify: true)
    }

    /// Until the grace passes, "no keyboard" is not trusted (didBecomeActive fires before GameController has looked).
    private var settled = false
    @objc private func refresh() {
        let present = GCKeyboard.coalesced != nil
        if !settled && !present { return }
        let changed = (attached != present)
        if present {
            softState.hardwareConnected()
            stickyControl = false
            stickyOption = false
            softKeyboardHeight = 0
        }
        set(present)
        if changed { syncSoftState(notify: true) }
    }

    @objc private func keyboardWillChangeFrame(_ note: Notification) {
        guard let endFrame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
        let hardware = GCKeyboard.coalesced != nil || attached
        let windowHeight = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first(where: { $0.activationState == .foregroundActive })?.screen.bounds.height
            ?? UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first?.screen.bounds.height
            ?? 0
        let overlap = SoftKeyboardPolicy.dockedKeyboardOverlap(endFrame: endFrame, windowHeight: windowHeight, hardwareAttached: hardware)
        if abs(softKeyboardHeight - overlap) > 0.5 {
            softKeyboardHeight = overlap
        }
    }

    @objc private func keyboardWillHide(_ note: Notification) {
        if softKeyboardHeight != 0 { softKeyboardHeight = 0 }
        if !attached && softState.softKeyboardRequested {
            softState.dismissSoftKeyboard()
            syncSoftState(notify: true)
        }
    }

    private func set(_ value: Bool) {
        attached = value
        UserDefaults.standard.set(value, forKey: Self.lastKey)
    }
}

private enum QuickKey: String, CaseIterable {
    case escape = "ESC"
    case tab = "TAB"
    case left = "←"
    case down = "↓"
    case up = "↑"
    case right = "→"
    case enter = "Return"
    case space = "Space"
    case c = "C"
    case d = "D"
    case l = "L"
    case z = "Z"

    var direction: Direction? {
        switch self {
        case .left: return .left
        case .down: return .down
        case .up: return .up
        case .right: return .right
        default: return nil
        }
    }

    func bytes(control: Bool, option: Bool) -> Data {
        if let direction {
            let final: String
            switch direction {
            case .up: final = "A"
            case .down: final = "B"
            case .right: final = "C"
            case .left: final = "D"
            }
            // xterm's CSI modifier parameter adds 2 for Alt and 4 for Control.
            let modifier = 1 + (control ? 4 : 0) + (option ? 2 : 0)
            let prefix = modifier == 1 ? "\u{1b}[" : "\u{1b}[1;\(modifier)"
            return Data((prefix + final).utf8)
        }

        let code: UInt8
        switch self {
        case .escape: code = 0x1b
        case .tab: code = 0x09
        case .enter: code = 0x0d
        case .space: code = control ? 0 : 0x20
        case .c, .d, .l, .z:
            let character = rawValue.lowercased().utf8.first!
            code = control ? character & 0x1f : character
        default: preconditionFailure("Arrows are encoded as a cursor sequence")
        }
        return Data(option ? [0x1b, code] : [code])
    }
}

struct QuickKeys: View {
    @ObservedObject var wm: WindowManager
    @ObservedObject private var keyboard = KeyboardPresence.shared
    @State private var showMenu = false
    private let inputs = Notification.Name("opad.quickTerminalInput")
    private var control: Bool { keyboard.stickyControl }
    private var option: Bool { keyboard.stickyOption }
    /// Paste belongs to terminal surfaces only; the key dims when the focused tile has no session to write to.
    private var isTerminalFocused: Bool { wm.currentTile?.kind.isTerminalSurface == true }
    var body: some View {
        if !keyboard.attached {
            HStack(spacing: 0) {
                key(.escape)
                key(.tab)
                modifier("CTRL", active: control) { keyboard.stickyControl.toggle() }
                modifier("OPT", active: option) { keyboard.stickyOption.toggle() }
                ForEach([QuickKey.left, .down, .up, .right], id: \.self) { key($0) }
                Button { command("terminal-paste") } label: {
                    Image(systemName: "doc.on.clipboard")
                        .frame(width: 44, height: 36)
                        .foregroundStyle(Color(wm.theme.fg))
                        .contentShape(Rectangle())
                }
                .disabled(!isTerminalFocused)
                .opacity(isTerminalFocused ? 1 : 0.4)
                .accessibilityLabel("Paste from clipboard")
                .accessibilityIdentifier("quick-keys-paste")
                Button { keyboard.toggleSoftKeyboard() } label: {
                    Image(systemName: keyboard.softKeyboardRequested ? "keyboard.chevron.compact.down" : "keyboard")
                        .frame(width: 44, height: 36)
                        .foregroundStyle(Color(keyboard.softKeyboardRequested ? wm.theme.accent : wm.theme.fg))
                        .background(Color(keyboard.softKeyboardRequested ? wm.theme.bg : wm.theme.surface))
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(keyboard.softKeyboardRequested ? "Hide keyboard" : "Show keyboard")
                .accessibilityIdentifier("toggle-soft-keyboard")
                Button { showMenu.toggle() } label: {
                    NerdIcon(QuickCommandMenu.glyph, size: 15).frame(width: 44, height: 36)
                        .foregroundStyle(Color(showMenu ? wm.theme.accent : wm.theme.fg)).contentShape(Rectangle())
                }
                .accessibilityLabel("Quick commands").accessibilityIdentifier("quick-commands")
            }
            .font(StockAppearance.font(size:12,weight:.medium))
            .foregroundStyle(Color(wm.theme.fg))
            .background(Color(wm.theme.surface))
            .clipShape(RoundedRectangle(cornerRadius: wm.theme.radius))
            .frame(maxWidth: .infinity)
            .frame(height: 36)
            .buttonStyle(.plain)
            .accessibilityElement(children: .contain)
            // Stock popup (sharp, 1 px accent border) above the glyph; submenus open beside it, growing leftward.
            .overlay(alignment: .bottomTrailing) {
                if showMenu {
                    StockPopupMenu(theme: wm.theme, rows: menuRows) { showMenu = false }
                        .padding(.trailing, 4)
                        .alignmentGuide(.bottom) { $0[.bottom] + ShellGeometry.quickKeysHeight + 4 }
                        .transition(.opacity)
                        .accessibilityIdentifier("quick-commands-menu")
                }
            }
            .animation(showMenu ? StockMotion.fadeLayersIn : StockMotion.fadeLayersOut, value: showMenu)
            .onChange(of: wm.currentTile?.id) { reset(); showMenu = false }
            .onChange(of: wm.panel) { reset(); showMenu = false }
            .onDisappear { reset(); showMenu = false }
        }
    }
    private var menuRows: [StockMenuRow] {
        QuickCommandMenu.entries(panelOpen: wm.panel != nil, terminal: wm.currentTile?.kind.isTerminalSurface == true,
                                 control: control, option: option).map(row)
    }
    private func row(_ entry: QuickCommandMenu.Entry) -> StockMenuRow {
        StockMenuRow(entry.title, submenu: entry.submenu?.map(row)) {
            switch entry.item {
            case .key(let raw): if let key = QuickKey(rawValue: raw) { press(key) }
            case .command(let action): command(action)
            case nil: break
            }
        }
    }
    private func key(_ key: QuickKey) -> some View {
        Button { press(key) } label: {
            Text(key.rawValue).frame(width: 44, height: 36).contentShape(Rectangle())
        }.accessibilityLabel(key.direction?.rawValue.capitalized ?? key.rawValue)
    }
    private func modifier(_ title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).frame(width: 44, height: 36)
                .foregroundStyle(Color(active ? wm.theme.accent : wm.theme.fg))
                .background(Color(active ? wm.theme.bg : wm.theme.surface))
        }.accessibilityValue(active ? "On for next key" : "Off")
    }
    private func reset() { keyboard.clearStickyModifiers() }
    private func command(_ action: String) { reset(); wm.run(action) }
    private func press(_ key: QuickKey) {
        defer { reset() }
        if wm.panel != nil {
            switch key {
            case .escape: wm.run("escape")
            case .up: wm.run("modal-up")
            case .down, .tab: wm.run("modal-down")
            case .enter: wm.run("modal-return")
            default: break
            }
            return
        }
        let terminal = wm.currentTile?.kind.isTerminalSurface == true
        if let direction = key.direction {
            let passOptionArrows = UserDefaults.standard.bool(forKey: "keyboard.optionArrows")
            if !terminal || (option && !control && !passOptionArrows) { wm.run(direction.rawValue); return }
        }
        if option && !control {
            if key == .space { wm.run("Command palette"); return }
            if key == .enter { wm.run("terminal"); return }
            if key == .l { wm.run("right"); return }
        }
        if terminal, let tile = wm.currentTile {
            NotificationCenter.default.post(name: inputs, object: tile.id, userInfo: ["data": key.bytes(control: control, option: option)])
        } else if key == .escape && wm.currentTile?.kind == .web {
            wm.run("web-escape")
        }
    }
}
