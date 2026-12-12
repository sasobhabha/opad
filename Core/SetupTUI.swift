import Foundation

/// Interactive open-terminal ANSI first-run setup & permissions checklist rendered inside Terminal.
/// Pure Foundation model: zero UIKit dependencies, 16-color ANSI palette codes matching all 24 Omarchy themes.
enum SetupTUI {
    static let dismissedKey = "onboarding.setupTUIDismissed"
    /// Confirmed only after a live `NWBrowser` probe reaches `.ready` cleanly without `PolicyDenied` (`-65570`).
    static let localNetworkProbedKey = "onboarding.localNetworkConfirmed"
    static let notesAutocorrectKey = "notes.autocorrect"
    static let keyboardGuideReviewedKey = "onboarding.keyboardGuideReviewed"

    enum LocalNetworkProbeOutcome: Equatable, Sendable {
        case granted
        case denied
        case pending
    }

    /// Pure Local Network badge resolver: fresh installs ALWAYS start `.pending("ALLOW")` until confirmed.
    static func localNetworkBadge(confirmed: Bool, denied: Bool = false) -> SetupTUIBadge {
        if confirmed { return .granted("READY") }
        if denied { return .denied("SETTINGS") }
        return .pending("ALLOW")
    }

    /// True when an `NWError` reports iPadOS Local Network denial (`kDNSServiceErr_PolicyDenied == -65570`).
    static func isLocalNetworkPolicyDenied(dnsCode: Int32?, description: String) -> Bool {
        if dnsCode == -65570 { return true }
        let lower = description.lowercased()
        return lower.contains("policydenied") || lower.contains("policy denied") || lower.contains("-65570")
    }
}

/// Pure state machine deciding when a live iPadOS Local Network `NWBrowser` probe may resolve.
/// On iPadOS, `NWBrowser` enters `.ready` immediately before the user taps Allow/Don't Allow on the system sheet;
/// while the alert is up, `UIApplication` resigns active (`appActive == false`). This model guarantees the probe
/// NEVER returns `.granted` while the system alert is active and waits for `didBecomeActive` + post-return check.
struct LocalNetworkProbeDecision: Equatable, Sendable {
    var appActive: Bool
    var sawAlertResign: Bool = false
    var returnedActiveAfterAlert: Bool = false
    var browserReady: Bool = false
    var sawPolicyDenied: Bool = false
    var foundHost: Bool = false

    init(appActive: Bool = true) {
        self.appActive = appActive
    }

    mutating func appDidResignActive() {
        appActive = false
        sawAlertResign = true
    }

    mutating func appDidBecomeActive() {
        appActive = true
        if sawAlertResign {
            returnedActiveAfterAlert = true
        }
    }

    mutating func noteBrowserReady() {
        browserReady = true
    }

    mutating func notePolicyDenied() {
        sawPolicyDenied = true
    }

    mutating func noteBrowseResult() {
        foundHost = true
    }

    /// Immediate decision before a dwell timer expires; returns `nil` while probe must keep waiting.
    func immediateOutcome() -> SetupTUI.LocalNetworkProbeOutcome? {
        guard appActive else { return nil }
        if sawPolicyDenied { return .denied }
        if foundHost && (!sawAlertResign || returnedActiveAfterAlert) { return .granted }
        return nil
    }

    /// Decision once the initial dwell (no alert) or post-return dwell (after `didBecomeActive`) completes.
    /// Returns `nil` while `!appActive` (system alert still on screen), keeping the braille spinner alive.
    func outcomeAfterDwell() -> SetupTUI.LocalNetworkProbeOutcome? {
        guard appActive else { return nil }
        if sawPolicyDenied { return .denied }
        if foundHost || browserReady { return .granted }
        return .pending
    }
}

/// Pure ordering, skipping, cancellation, and one-time guard for the automatic first-run permission walk in `/setup`.
enum SetupPermissionAutoWalk {
    static let completedKey = "onboarding.permissionsAutoWalked"
    static let settleDelayMilliseconds = 600
    static let stepPauseMilliseconds = 250
    static let completionHint = "Permissions checked — press Enter on any row anytime to retry."

    /// Exact sequential order: Face ID -> Local Network -> Photos -> Mic + Dictation.
    static let order: [SetupTUIItem] = [.faceID, .localNetwork, .photos, .dictation]

    static func shouldRun(
        defaults: UserDefaults = .standard,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        isXCTest: Bool = NSClassFromString("XCTestCase") != nil
    ) -> Bool {
        if isXCTest
            || environment["XCTestConfigurationFilePath"] != nil
            || environment["OPAD_TEST_WORKSPACE"] != nil
            || environment["OPAD_SKIP_AUTO_PERMISSIONS"] == "1"
            || environment["OPAD_PREVIEW_SETUP_GUIDE"] != nil {
            return false
        }
        return !defaults.bool(forKey: completedKey)
    }

    /// Returns permission rows that still need prompting, skipping any already satisfied or unavailable.
    static func pendingItems(from status: SetupTUIStatus) -> [SetupTUIItem] {
        order.filter { item in
            switch status.badge(for: item) {
            case .granted, .limited, .unavailable:
                return false
            case .pending, .denied, .toggle, .guide:
                return true
            }
        }
    }

    struct Runner: Equatable, Sendable {
        private(set) var queue: [SetupTUIItem]
        private(set) var cancelled = false

        init(status: SetupTUIStatus) {
            self.queue = SetupPermissionAutoWalk.pendingItems(from: status)
        }

        var isFinished: Bool { cancelled || queue.isEmpty }

        mutating func nextItem(currentStatus: SetupTUIStatus) -> SetupTUIItem? {
            guard !cancelled else { return nil }
            while !queue.isEmpty {
                let candidate = queue.removeFirst()
                switch currentStatus.badge(for: candidate) {
                case .granted, .limited, .unavailable:
                    continue
                default:
                    return candidate
                }
            }
            return nil
        }

        mutating func cancel() {
            cancelled = true
            queue.removeAll(keepingCapacity: false)
        }
    }
}

extension SetupTUI {

    /// Show cursor, clear screen, and ANSI cursor save/restore sequences.
    static let hideCursor = "\u{1b}[?25l"
    static let showCursor = "\u{1b}[?25h"
    static let clearHome = "\u{1b}[2J\u{1b}[H"
    static let saveCursor = "\u{1b}[s"
    static let restoreCursor = "\u{1b}[u"

    /// Braille spinner frames (tui/prompt style).
    static let brailleFrames: [String] = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]
    /// 8x sub-cell horizontal progress bar blocks (createSpring + drawMeter trick).
    static let meterBlocks: [String] = [" ", "▏", "▎", "▍", "▌", "▋", "▊", "▉", "█"]
    static let shaderWidth = 22
    static let shaderRows = 3
    static let meterWidth = 16

    static func brailleFrame(for step: Int) -> String {
        let count = brailleFrames.count
        let idx = ((step % count) + count) % count
        return brailleFrames[idx]
    }

    /// Renders `rows` terminal lines of a calm, seamless, continuous 24-bit theme-colored aurora wave shader.
    /// Uses 5 vertical pixels across 3 rows (rows 0..1 pack top+bottom pixels; final row renders ONLY the upper
    /// half-block with default/transparent background `49m`) so its bottom edge aligns pixel-exact with the OPAD
    /// wordmark's `▀▀▀▀` baseline and preserves identical breathing room above the subtitle.
    static func renderShaderRows(
        width: Int = shaderWidth,
        rows: Int = shaderRows,
        phase: Double = 0,
        palette: SetupShaderPalette = .default
    ) -> [String] {
        let cols = max(1, width)
        let rowCount = max(1, rows)

        func sample(x: Int, py: Int) -> SetupRGB {
            let u = cols > 1 ? Double(x) / Double(cols - 1) : 0.5
            let wave = sin(Double(x) * 0.20 - phase) + 0.5 * cos(Double(py) * 0.45 + phase * 0.5)
            let field = min(max((wave + 1.5) / 3.0, 0), 1)
            // Soft horizontal fade at left/right edges so the aurora floats cleanly beside the wordmark.
            let edge = pow(max(0, sin(u * .pi)), 0.35)

            let aurora: SetupRGB
            if field < 0.35 {
                aurora = SetupRGB.mix(palette.blue, palette.accent, t: field / 0.35)
            } else if field < 0.70 {
                aurora = SetupRGB.mix(palette.accent, palette.cyan, t: (field - 0.35) / 0.35)
            } else {
                aurora = SetupRGB.mix(palette.cyan, palette.magenta, t: (field - 0.70) / 0.30)
            }
            let intensity = (0.30 + 0.70 * field) * (0.35 + 0.65 * edge)
            return SetupRGB.mix(palette.bg, aurora, t: intensity)
        }

        var output: [String] = []
        output.reserveCapacity(rowCount)
        for r in 0..<rowCount {
            let pyTop = r * 2
            let isLastRow = (r == rowCount - 1)
            var line = ""
            line.reserveCapacity(cols * 32)
            for x in 0..<cols {
                let top = sample(x: x, py: pyTop)
                if isLastRow {
                    line += "\u{1b}[38;2;\(top.r);\(top.g);\(top.b);49m▀"
                } else {
                    let bot = sample(x: x, py: pyTop + 1)
                    line += "\u{1b}[38;2;\(top.r);\(top.g);\(top.b);48;2;\(bot.r);\(bot.g);\(bot.b)m▀"
                }
            }
            line += "\u{1b}[0m"
            output.append(line)
        }
        return output
    }

    /// Renders an 8x sub-cell Unicode fractional-block progress bar (`▏▎▍▌▋▊▉█` over dim `░`).
    /// When `sweepProgress` is non-nil (0...1 on 4/4 completion), sweeps a bright highlight across the full bar.
    static func renderProgressMeter(
        progress: Double,
        width: Int = meterWidth,
        palette: SetupShaderPalette = .default,
        sweepProgress: Double? = nil
    ) -> String {
        let cols = max(1, width)
        let clamped = min(max(progress, 0), 1)
        let totalSub = Int((clamped * Double(cols * 8)).rounded())
        let fullCells = totalSub / 8
        let remainder = totalSub % 8
        let white = SetupRGB(r: 245, g: 248, b: 255)

        var out = ""
        out.reserveCapacity(cols * 24)
        for i in 0..<cols {
            let u = cols > 1 ? Double(i) / Double(cols - 1) : 0
            if i < fullCells {
                var color = SetupRGB.mix(palette.accent, palette.cyan, t: u * 0.45)
                if let sweep = sweepProgress {
                    let dist = abs(u - sweep)
                    if dist < 0.24 {
                        let boost = cos((dist / 0.24) * (.pi / 2))
                        color = SetupRGB.mix(color, white, t: boost * 0.75)
                    }
                }
                out += "\u{1b}[38;2;\(color.r);\(color.g);\(color.b)m█"
            } else if i == fullCells && remainder > 0 {
                let color = SetupRGB.mix(palette.accent, palette.cyan, t: u * 0.45)
                out += "\u{1b}[38;2;\(color.r);\(color.g);\(color.b)m\(meterBlocks[remainder])"
            } else {
                out += "\u{1b}[90m░"
            }
        }
        out += "\u{1b}[0m"
        return out
    }

    /// Marks one-time Setup TUI auto-start as completed so subsequent terminals never hijack the user into `/setup`.
    static func markCompleted(defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: dismissedKey)
    }

    /// True on genuine interactive first launch without saved SSH hosts; suppressed in XCTest/fixture runs,
    /// whenever SSH hosts are already configured, and once shown or dismissed.
    static func shouldAutoStart(
        hasConfiguredHosts: Bool = false,
        defaults: UserDefaults = .standard,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        isXCTest: Bool = NSClassFromString("XCTestCase") != nil
    ) -> Bool {
        if environment["OPAD_FORCE_SETUP_TUI"] == "1" { return true }
        if isXCTest || environment["XCTestConfigurationFilePath"] != nil || environment["OPAD_TEST_WORKSPACE"] != nil {
            return false
        }
        if hasConfiguredHosts { return false }
        return !defaults.bool(forKey: dismissedKey)
    }

    /// Responsive open-terminal content width clamped to [54, 74] columns.
    static func contentWidth(forCols cols: Int) -> Int {
        min(max(cols - 2, 54), 74)
    }

    /// Strips ANSI CSI escape sequences so callers and tests can measure exact cell width.
    static func stripANSI(_ text: String) -> String {
        var out = ""
        out.reserveCapacity(text.count)
        var i = text.startIndex
        while i < text.endIndex {
            if text[i] == "\u{1b}" {
                let next = text.index(after: i)
                if next < text.endIndex, text[next] == "[" {
                    var j = text.index(after: next)
                    while j < text.endIndex {
                        let scalar = text[j].unicodeScalars.first?.value ?? 0
                        j = text.index(after: j)
                        if scalar >= 0x40 && scalar <= 0x7E { break }
                    }
                    i = j
                    continue
                }
            }
            out.append(text[i])
            i = text.index(after: i)
        }
        return out
    }
}

/// Pure 24-bit RGB color for ANSI truecolor shader & meter rendering.
struct SetupRGB: Equatable, Sendable {
    var r: UInt8
    var g: UInt8
    var b: UInt8

    init(r: UInt8, g: UInt8, b: UInt8) {
        self.r = r; self.g = g; self.b = b
    }

    init(hex: UInt32) {
        self.r = UInt8((hex >> 16) & 0xFF)
        self.g = UInt8((hex >> 8) & 0xFF)
        self.b = UInt8(hex & 0xFF)
    }

    static func mix(_ a: SetupRGB, _ b: SetupRGB, t: Double) -> SetupRGB {
        let u = min(max(t, 0), 1)
        let r = Double(a.r) + (Double(b.r) - Double(a.r)) * u
        let g = Double(a.g) + (Double(b.g) - Double(a.g)) * u
        let bl = Double(a.b) + (Double(b.b) - Double(a.b)) * u
        return SetupRGB(r: UInt8(r.rounded()), g: UInt8(g.rounded()), b: UInt8(bl.rounded()))
    }
}

/// Active Omarchy theme colors driving the living half-block ANSI shader & progress bar.
struct SetupShaderPalette: Equatable, Sendable {
    var bg: SetupRGB
    var accent: SetupRGB
    var blue: SetupRGB
    var magenta: SetupRGB
    var cyan: SetupRGB

    /// Stock Tokyo Night aurora fallback when no live theme palette is injected (e.g. unit tests).
    static let `default` = SetupShaderPalette(
        bg: SetupRGB(hex: 0x1A1B26),
        accent: SetupRGB(hex: 0x7AA2F7),
        blue: SetupRGB(hex: 0x7AA2F7),
        magenta: SetupRGB(hex: 0xBB9AF7),
        cyan: SetupRGB(hex: 0x7DCFFF)
    )

    init(bg: SetupRGB, accent: SetupRGB, blue: SetupRGB, magenta: SetupRGB, cyan: SetupRGB) {
        self.bg = bg; self.accent = accent; self.blue = blue; self.magenta = magenta; self.cyan = cyan
    }

    init(palette: OmarchyPalette) {
        let bgHex = palette.values["background"] ?? 0x1A1B26
        let accentHex = palette.values["accent"] ?? (palette.ansi.indices.contains(4) ? palette.ansi[4] : 0x7AA2F7)
        let blueHex = palette.ansi.indices.contains(4) ? palette.ansi[4] : accentHex
        let magentaHex = palette.ansi.indices.contains(5) ? palette.ansi[5] : accentHex
        let cyanHex = palette.ansi.indices.contains(6) ? palette.ansi[6] : accentHex
        self.init(
            bg: SetupRGB(hex: bgHex),
            accent: SetupRGB(hex: accentHex),
            blue: SetupRGB(hex: blueHex),
            magenta: SetupRGB(hex: magentaHex),
            cyan: SetupRGB(hex: cyanHex)
        )
    }
}

/// Pure Foundation damped spring for the Setup TUI progress meter (~350 ms settle; instant snap under Reduce Motion).
struct SetupSpring: Equatable, Sendable {
    var position: Double
    var velocity: Double = 0
    var target: Double
    var stiffness: Double = 260
    var damping: Double = 28

    init(initial: Double = 0) {
        let clamped = min(max(initial, 0), 1)
        self.position = clamped
        self.target = clamped
    }

    var isSettled: Bool {
        abs(target - position) < 0.002 && abs(velocity) < 0.002
    }

    mutating func setTarget(_ newTarget: Double, animated: Bool) {
        target = min(max(newTarget, 0), 1)
        if !animated {
            position = target
            velocity = 0
        }
    }

    /// Advances by `dt` seconds (sub-stepped for stability at 20 fps). Returns true when position changes.
    @discardableResult
    mutating func step(dt: Double) -> Bool {
        guard !isSettled else {
            if position != target || velocity != 0 {
                position = target
                velocity = 0
                return true
            }
            return false
        }
        let clampedDT = min(max(dt, 0.001), 0.1)
        let h = clampedDT / 2
        for _ in 0..<2 {
            let accel = stiffness * (target - position) - damping * velocity
            velocity += accel * h
            position += velocity * h
        }
        if isSettled {
            position = target
            velocity = 0
        }
        return true
    }
}

/// The 13 interactive rows in the Setup TUI, grouped across 3 open terminal sections.
enum SetupTUIItem: Int, CaseIterable, Equatable, Sendable {
    case faceID = 0
    case localNetwork
    case photos
    case dictation
    case graveEscape
    case notesAutocorrect
    case universalClipboard
    case ipadKeyboard
    case sshHost
    case onDeviceLinux
    case shareFiles
    case guidedAccess
    case theme

    enum Section: Int, CaseIterable, Equatable, Sendable {
        case permissions = 0
        case keyboard
        case launch

        var heading: String {
            switch self {
            case .permissions: return "Permissions"
            case .keyboard:    return "Keyboard & Feel"
            case .launch:      return "Launch"
            }
        }

        var items: [SetupTUIItem] {
            switch self {
            case .permissions: return [.faceID, .localNetwork, .photos, .dictation]
            case .keyboard:    return [.graveEscape, .notesAutocorrect, .universalClipboard, .ipadKeyboard]
            case .launch:      return [.sshHost, .onDeviceLinux, .shareFiles, .guidedAccess, .theme]
            }
        }
    }

    var section: Section {
        switch self {
        case .faceID, .localNetwork, .photos, .dictation:
            return .permissions
        case .graveEscape, .notesAutocorrect, .universalClipboard, .ipadKeyboard:
            return .keyboard
        case .sshHost, .onDeviceLinux, .shareFiles, .guidedAccess, .theme:
            return .launch
        }
    }

    var isPermission: Bool { section == .permissions }

    var title: String {
        switch self {
        case .faceID:           return "Face ID Lock"
        case .localNetwork:     return "Local Network"
        case .photos:           return "Photos"
        case .dictation:        return "Mic + Dictation"
        case .graveEscape:      return "Backtick ` -> Esc"
        case .notesAutocorrect: return "Notes Autocorrect"
        case .universalClipboard: return "Universal Clipboard"
        case .ipadKeyboard:     return "iPadOS Keyboard"
        case .sshHost:          return "SSH Host & Agent"
        case .onDeviceLinux:    return "On-Device Linux"
        case .shareFiles:       return "Share iPad Files"
        case .guidedAccess:     return "Guided Access"
        case .theme:            return "Theme"
        }
    }

    var description: String {
        switch self {
        case .faceID:           return "Super+Ctrl+L instant lock"
        case .localNetwork:     return "LAN & Tailscale SSH hosts"
        case .photos:           return "Camera Roll in Folio & Web"
        case .dictation:        return "Super+Shift+X voice input"
        case .graveEscape:      return "Toggle right here"
        case .notesAutocorrect: return "Off keeps code/markdown clean"
        case .universalClipboard: return "Sync text & images (opad-clip)"
        case .ipadKeyboard:     return "Optional hardware keyboard tweaks"
        case .sshHost:          return "Connect your Linux/Mac box"
        case .onDeviceLinux:    return "Arch Linux + Codex (~380 MB)"
        case .shareFiles:       return "Mount iPad via WebDAV (:8490)"
        case .guidedAccess:     return "Lock out iPadOS swipe bars"
        case .theme:            return "Pick from 24 Omarchy themes"
        }
    }
}

/// Visual checkbox + right-edge status word rendered for each Setup TUI row.
enum SetupTUIBadge: Equatable, Sendable {
    case pending(String)
    case granted(String)
    case limited(String)
    case denied(String)
    case unavailable(String)
    case toggle(Bool)
    case guide(String)

    var isSatisfied: Bool {
        switch self {
        case .granted, .limited: return true
        default: return false
        }
    }

    var checkboxPlain: String {
        switch self {
        case .granted, .toggle(true): return "[✓]"
        case .limited:                return "[◐]"
        case .denied:                 return "[!]"
        case .unavailable:            return "[—]"
        case .guide:                  return "[→]"
        case .pending, .toggle(false): return "[ ]"
        }
    }

    var checkboxANSI: String {
        switch self {
        case .granted, .toggle(true):  return "\u{1b}[32m\(checkboxPlain)\u{1b}[0m"
        case .limited:                 return "\u{1b}[33m\(checkboxPlain)\u{1b}[0m"
        case .denied:                  return "\u{1b}[31m\(checkboxPlain)\u{1b}[0m"
        case .unavailable:             return "\u{1b}[90m\(checkboxPlain)\u{1b}[0m"
        case .guide:                   return "\u{1b}[36m\(checkboxPlain)\u{1b}[0m"
        case .pending, .toggle(false): return "\u{1b}[90m\(checkboxPlain)\u{1b}[0m"
        }
    }

    var statusPlain: String {
        switch self {
        case .pending(let label):     return label
        case .granted(let label):     return label
        case .limited(let label):     return label
        case .denied(let label):      return label
        case .unavailable(let label): return label
        case .toggle(let on):         return on ? "ON" : "OFF"
        case .guide(let label):       return label
        }
    }

    var statusANSI: String {
        switch self {
        case .pending:     return "\u{1b}[36m\(statusPlain)\u{1b}[0m"
        case .granted:     return "\u{1b}[32m\(statusPlain)\u{1b}[0m"
        case .limited:     return "\u{1b}[33m\(statusPlain)\u{1b}[0m"
        case .denied:      return "\u{1b}[31m\(statusPlain)\u{1b}[0m"
        case .unavailable: return "\u{1b}[90m\(statusPlain)\u{1b}[0m"
        case .toggle(let on):
            return on ? "\u{1b}[32m\(statusPlain)\u{1b}[0m" : "\u{1b}[90m\(statusPlain)\u{1b}[0m"
        case .guide:       return "\u{1b}[36m\(statusPlain)\u{1b}[0m"
        }
    }
}

/// In-app visual iPadOS Settings walkthrough cards opened from `/setup` (never jumping straight to iOS Settings).
enum SetupSettingsGuide: String, Equatable, Sendable {
    case keyboard
    case guidedAccess

    static let panelPrefix = "SetupGuide:"
    var panelName: String { Self.panelPrefix + rawValue }

    init?(panelName: String) {
        guard panelName.hasPrefix(Self.panelPrefix) else { return nil }
        self.init(rawValue: String(panelName.dropFirst(Self.panelPrefix.count)))
    }

    static func guide(for item: SetupTUIItem) -> SetupSettingsGuide? {
        switch item {
        case .ipadKeyboard: return .keyboard
        case .guidedAccess: return .guidedAccess
        default: return nil
        }
    }
}

/// Snapshot of every checklist item's live state.
struct SetupTUIStatus: Equatable, Sendable {
    enum OnDeviceLinuxState: Equatable, Sendable {
        case notInstalled
        case downloading(percent: Int)
        case ready
        case running
    }

    var faceID: SetupTUIBadge = .pending("ALLOW")
    var localNetwork: SetupTUIBadge = .pending("ALLOW")
    var photos: SetupTUIBadge = .pending("ALLOW")
    var dictation: SetupTUIBadge = .pending("ALLOW")
    var graveEscape: Bool = false
    var notesAutocorrect: Bool = false
    var keyboardGuideReviewed: Bool = false
    var pairedHostName: String? = nil
    var onDeviceLinux: OnDeviceLinuxState = .notInstalled
    var fileServerActive: Bool = false
    var guidedAccessActive: Bool = false
    var activeThemeName: String = "Omarchy"
    var universalClipboardConfigured: Bool = false
    var universalClipboardEnabled: Bool = false

    static func formattedThemeBadge(_ themeName: String) -> String {
        let trimmed = themeName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "THEME" }
        let upper = trimmed.uppercased()
        return upper.count > 14 ? String(upper.prefix(13)) + "…" : upper
    }

    func badge(for item: SetupTUIItem) -> SetupTUIBadge {
        switch item {
        case .faceID:           return faceID
        case .localNetwork:     return localNetwork
        case .photos:           return photos
        case .dictation:        return dictation
        case .graveEscape:      return .toggle(graveEscape)
        case .notesAutocorrect: return .toggle(notesAutocorrect)
        case .universalClipboard:
            return universalClipboardConfigured ? .toggle(universalClipboardEnabled) : .guide("SETUP")
        case .ipadKeyboard:     return keyboardGuideReviewed ? .granted("DONE") : .guide("GUIDE")
        case .sshHost:
            if let host = pairedHostName, !host.isEmpty {
                let clipped = host.count > 10 ? String(host.prefix(9)) + "…" : host
                return .granted("PAIRED: \(clipped)")
            }
            return .pending("PAIR")
        case .onDeviceLinux:
            switch onDeviceLinux {
            case .running:
                return .granted("RUNNING")
            case .ready:
                return .granted("READY")
            case .downloading(let pct):
                return .pending("\(min(99, max(0, pct)))%")
            case .notInstalled:
                return .guide("~380 MB")
            }
        case .shareFiles:
            return fileServerActive ? .granted("LIVE") : .guide("WEBDAV")
        case .guidedAccess:
            return guidedAccessActive ? .granted("ACTIVE") : .guide("GUIDE")
        case .theme:
            return .guide(Self.formattedThemeBadge(activeThemeName))
        }
    }

    var grantedPermissionsCount: Int {
        SetupTUIItem.Section.permissions.items.filter { badge(for: $0).isSatisfied }.count
    }
}

/// High-level action produced by feeding raw terminal key bytes into `SetupTUIState`.
enum SetupTUIAction: Equatable, Sendable {
    case none
    case move
    case editPrompt
    case activate(SetupTUIItem)
    case runCommand(String)
    case copyPairingPrompt
    case confirmPairing(AgentPairing.ResolvedHost)
    case rejectPairing
    case cancelPairing
    case exit
}

/// Pure interactive state machine + open-terminal ANSI renderer for the OPad Setup TUI.
struct SetupTUIState: Equatable, Sendable {
    struct PairingViewState: Equatable, Sendable {
        var ip: String
        var port: UInt16
        var code: String
        var pending: AgentPairing.ResolvedHost? = nil

        var endpoint: String { "\(ip):\(port)" }
        var curlCommand: String { AgentPairing.curlCommand(ip: ip, port: port, code: code) }
        var agentPrompt: String { AgentPairing.agentPrompt(ip: ip, port: port, code: code) }
    }

    var selectedIndex: Int = 0
    var status: SetupTUIStatus = SetupTUIStatus() {
        didSet {
            let target = Double(status.grantedPermissionsCount) / 4.0
            if progressSpring.target != target {
                progressSpring.target = target
                if !progressSpringAnimated {
                    progressSpring.position = target
                    progressSpring.velocity = 0
                }
            }
        }
    }
    var themeName: String = "Omarchy" {
        didSet { status.activeThemeName = themeName }
    }
    var leaderLabel: String = "⌥ Option"
    var promptBuffer: String = ""
    var activityLog: [String] = []
    var keyboardGuideShown: Bool = false
    var pairing: PairingViewState? = nil
    var shaderPalette: SetupShaderPalette = .default
    var probingItem: SetupTUIItem? = nil
    var animationPhase: Double = 0
    var spinnerStep: Int = 0
    var progressSpring: SetupSpring = SetupSpring(initial: 0)
    var completionSweep: Double? = nil
    private var spinnerAccumulator: Double = 0
    private var progressSpringAnimated: Bool = false
    private(set) var pairingStatusRow: Int? = nil
    private(set) var meterRow: Int = 6
    private(set) var meterCol: Int = 34
    private(set) var promptRow: Int = 24
    private(set) var promptCol: Int = 5

    init(
        selectedIndex: Int = 0,
        status: SetupTUIStatus = SetupTUIStatus(),
        themeName: String = "Omarchy",
        leaderLabel: String = "⌥ Option",
        promptBuffer: String = "",
        activityLog: [String] = [],
        keyboardGuideShown: Bool = false,
        pairing: PairingViewState? = nil,
        shaderPalette: SetupShaderPalette = .default
    ) {
        self.selectedIndex = selectedIndex
        var syncedStatus = status
        if syncedStatus.activeThemeName == "Omarchy", themeName != "Omarchy" {
            syncedStatus.activeThemeName = themeName
        }
        self.status = syncedStatus
        self.themeName = themeName
        self.leaderLabel = leaderLabel
        self.promptBuffer = promptBuffer
        self.activityLog = activityLog
        self.keyboardGuideShown = keyboardGuideShown
        self.pairing = pairing
        self.shaderPalette = shaderPalette
        self.progressSpring = SetupSpring(initial: Double(status.grantedPermissionsCount) / 4.0)
    }

    /// Updates `progressSpring` target when permission count changes and triggers a 4/4 completion sweep when animated.
    mutating func syncProgress(from previousCount: Int? = nil, animated: Bool) {
        progressSpringAnimated = animated
        let currentCount = status.grantedPermissionsCount
        let target = Double(currentCount) / 4.0
        progressSpring.setTarget(target, animated: animated)
        if animated, let prev = previousCount, prev < 4, currentCount == 4 {
            completionSweep = 0
        } else if currentCount < 4 || !animated {
            completionSweep = nil
        }
    }

    /// Advances shader phase, damped spring, completion sweep, and braille spinner by `dt` seconds.
    @discardableResult
    mutating func advanceAnimation(dt: Double, animated: Bool) -> Bool {
        progressSpringAnimated = animated
        if !animated {
            progressSpring.setTarget(Double(status.grantedPermissionsCount) / 4.0, animated: false)
            completionSweep = nil
            return false
        }
        let clampedDT = min(max(dt, 0.001), 0.1)
        // Seamless periodic phase wrapping at 4π (period of both `phase` and `phase * 0.5`).
        animationPhase = (animationPhase + clampedDT * 1.1).truncatingRemainder(dividingBy: 4 * .pi)
        spinnerAccumulator += clampedDT
        while spinnerAccumulator >= 0.08 {
            spinnerAccumulator -= 0.08
            spinnerStep &+= 1
        }
        progressSpring.step(dt: clampedDT)
        if let sweep = completionSweep {
            let next = sweep + clampedDT / 0.65
            completionSweep = next >= 1.0 ? nil : next
        }
        return true
    }

    /// Convenience setter that appends any non-empty status message to `activityLog` (capped to last 3 entries).
    var inlineHint: String? = nil {
        didSet {
            if let msg = inlineHint?.trimmingCharacters(in: .whitespacesAndNewlines), !msg.isEmpty {
                log(msg)
            }
        }
    }

    /// Terminal 0-based row -> `SetupTUIItem.rawValue` from the most recent render pass.
    private(set) var itemRows: [Int: Int] = [:]

    static let maxActivityLogLines = 3

    var selectedItem: SetupTUIItem {
        SetupTUIItem(rawValue: selectedIndex) ?? .faceID
    }

    /// Appends a live activity line (`› ...`), keeping the most recent 3 lines.
    mutating func log(_ message: String) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if activityLog.last != trimmed {
            activityLog.append(trimmed)
        }
        if activityLog.count > Self.maxActivityLogLines {
            activityLog.removeFirst(activityLog.count - Self.maxActivityLogLines)
        }
    }

    /// Maps a tapped 0-based terminal grid row to the corresponding checklist item index.
    func rowIndex(forTerminalRow row: Int) -> Int? {
        itemRows[row]
    }

    /// Processes raw VT100/UTF-8 input bytes and updates selection or live prompt state.
    mutating func handleInput(_ bytes: Data) -> SetupTUIAction {
        guard !bytes.isEmpty else { return .none }
        let arr = Array(bytes)

        // Inline zero-form agent pairing mode: handles [c] copy, [Y/n] confirm/reject, and Esc/Ctrl-C cancel.
        if let activePairing = pairing {
            if arr == [0x1B] || arr == [0x03] {
                pairing = nil
                return .cancelPairing
            }
            if let pending = activePairing.pending {
                if arr == [0x0D] || arr == [0x0A] || arr == [0x0D, 0x0A] {
                    return .confirmPairing(pending)
                }
                if let text = String(data: bytes, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
                    if text == "y" {
                        return .confirmPairing(pending)
                    }
                    if text == "n" {
                        pairing?.pending = nil
                        log("Rejected pairing request — waiting for computer…")
                        return .rejectPairing
                    }
                    if text == "c" {
                        return .copyPairingPrompt
                    }
                }
                return .none
            }
            if let text = String(data: bytes, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               text == "c" {
                return .copyPairingPrompt
            }
            return .none
        }

        // Arrow keys: ESC [ A / ESC O A (up), ESC [ B / ESC O B (down) move cursor when prompt is empty.
        if arr.count >= 3, arr[0] == 0x1B, (arr[1] == 0x5B || arr[1] == 0x4F) {
            guard promptBuffer.isEmpty else { return .none }
            if arr[2] == 0x41 {
                if selectedIndex > 0 { selectedIndex -= 1 }
                return .move
            }
            if arr[2] == 0x42 {
                if selectedIndex + 1 < SetupTUIItem.allCases.count { selectedIndex += 1 }
                return .move
            }
            return .none
        }

        // Bare Esc: clears active prompt if typing, otherwise exits cleanly to shell.
        if arr == [0x1B] {
            if !promptBuffer.isEmpty {
                promptBuffer.removeAll(keepingCapacity: true)
                return .editPrompt
            }
            return .exit
        }

        // Ctrl-C: cancels typed prompt or exits TUI cleanly when prompt is empty.
        if arr == [0x03] {
            if !promptBuffer.isEmpty {
                promptBuffer.removeAll(keepingCapacity: true)
                return .editPrompt
            }
            return .exit
        }

        // Ctrl-U: clears typed prompt.
        if arr == [0x15] {
            guard !promptBuffer.isEmpty else { return .none }
            promptBuffer.removeAll(keepingCapacity: true)
            return .editPrompt
        }

        // Backspace / DEL edits prompt.
        if arr == [0x7F] || arr == [0x08] {
            guard !promptBuffer.isEmpty else { return .none }
            promptBuffer.removeLast()
            return .editPrompt
        }

        // Enter: runs typed command when prompt has text, otherwise activates the selected checklist row.
        if arr == [0x0D] || arr == [0x0A] || arr == [0x0D, 0x0A] {
            let cmd = promptBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cmd.isEmpty {
                promptBuffer.removeAll(keepingCapacity: true)
                return .runCommand(cmd)
            }
            promptBuffer.removeAll(keepingCapacity: true)
            return .activate(selectedItem)
        }

        // Space when prompt is empty toggles/activates the selected checklist row; otherwise inserts space into command.
        if arr == [0x20], promptBuffer.isEmpty {
            return .activate(selectedItem)
        }

        // Printable UTF-8 text types directly into the live bottom shell prompt.
        guard let text = String(data: bytes, encoding: .utf8) else { return .none }
        var edited = false
        for ch in text {
            if ch == "\r" || ch == "\n" {
                let cmd = promptBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
                promptBuffer.removeAll(keepingCapacity: true)
                return cmd.isEmpty ? .activate(selectedItem) : .runCommand(cmd)
            }
            if ch == "\u{7F}" || ch == "\u{08}" {
                if !promptBuffer.isEmpty {
                    promptBuffer.removeLast()
                    edited = true
                }
                continue
            }
            if let scalar = ch.unicodeScalars.first, scalar.value >= 0x20 && scalar.value != 0x7F {
                if promptBuffer.count < 160 {
                    promptBuffer.append(ch)
                    edited = true
                }
            }
        }
        return edited ? .editPrompt : .none
    }

    /// Advances `selectedIndex` to the next pending permission row when a permission just became granted.
    mutating func autoAdvance(from previous: SetupTUIStatus, to next: SetupTUIStatus) {
        status = next
        let perms = SetupTUIItem.Section.permissions.items
        let newlyGranted = perms.first { !previous.badge(for: $0).isSatisfied && next.badge(for: $0).isSatisfied }
        guard newlyGranted != nil else { return }
        let afterCurrent = perms.first { $0.rawValue > selectedIndex && isPending(next.badge(for: $0)) }
        let anyPending = perms.first { isPending(next.badge(for: $0)) }
        if let target = afterCurrent ?? anyPending {
            selectedIndex = target.rawValue
        } else if selectedItem.isPermission {
            selectedIndex = SetupTUIItem.graveEscape.rawValue
        }
    }

    private func isPending(_ badge: SetupTUIBadge) -> Bool {
        if case .pending = badge { return true }
        return false
    }

    /// Renders an open, Charm/Claude-Code-style terminal flow starting at top-left, ending with a live blinking prompt.
    mutating func render(cols: Int, rows: Int) -> String {
        let width = SetupTUI.contentWidth(forCols: cols)
        let dim = "\u{1b}[90m"
        let muted = "\u{1b}[2m"
        let bold = "\u{1b}[1m"
        let blue = "\u{1b}[34m"
        let boldBlue = "\u{1b}[1;34m"
        let cyan = "\u{1b}[36m"
        let boldCyan = "\u{1b}[1;36m"
        let reset = "\u{1b}[0m"

        var lines: [String] = []
        var newItemRows: [Int: Int] = [:]

        // Line 0: authentic command echo
        lines.append("\(blue)~\(reset) \(cyan)>\(reset) \(muted)/setup\(reset)")
        lines.append("")

        // Compact 3-line OPAD wordmark + 3-row living half-block ANSI shader strip (exact same header height)
        let permCount = status.grantedPermissionsCount
        let shaderLines = SetupTUI.renderShaderRows(
            width: SetupTUI.shaderWidth,
            rows: SetupTUI.shaderRows,
            phase: animationPhase,
            palette: shaderPalette
        )
        let themeBudget = max(0, width - 48)
        let themeTail: String = themeBudget >= 4
            ? "  \(muted)\(Self.clip(themeName, to: themeBudget))\(reset)"
            : ""
        lines.append("  \(boldCyan)█▀▀█ █▀▀█ █▀▀█ █▀▀▄\(reset)   \(shaderLines[0])")
        lines.append("  \(boldCyan)█  █ █▀▀▀ █▀▀█ █  █\(reset)   \(shaderLines[1])\(themeTail)")
        lines.append("  \(boldCyan)▀▀▀▀ ▀    ▀  ▀ ▀▀▀ \(reset)   \(shaderLines[2])")

        // Subtitle + 8x sub-cell spring progress meter (`▏▎▍▌▋▊▉█` over dim `░`) on the same single line
        let brandText = "OPad · Omarchy 4.6 for iPadOS"
        let meterSuffix = width >= 60 ? " \(permCount)/4 ready" : " \(permCount)/4"
        let meterGap = width >= 62 ? "   " : (width >= 58 ? "  " : " ")
        let meterBar = SetupTUI.renderProgressMeter(
            progress: progressSpring.position,
            width: SetupTUI.meterWidth,
            palette: shaderPalette,
            sweepProgress: completionSweep
        )
        meterRow = lines.count + 1
        meterCol = 2 + brandText.count + meterGap.count + 1
        lines.append("  \(muted)\(brandText)\(reset)\(meterGap)\(meterBar)\(muted)\(meterSuffix)\(reset)")
        lines.append("")

        // Open terminal sections with thin horizontal hairlines (zero outer boxes)
        for (sectionOffset, section) in SetupTUIItem.Section.allCases.enumerated() {
            if sectionOffset > 0 {
                lines.append("")
            }
            let prefixPlain = "── \(section.heading) "
            let ruleCount = max(4, width - prefixPlain.count)
            let rule = String(repeating: "─", count: ruleCount)
            lines.append("\(dim)── \(reset)\(boldBlue)\(section.heading)\(reset)\(dim) \(rule)\(reset)")

            let titleColWidth = 19
            for item in section.items {
                let rowLineIndex = lines.count
                newItemRows[rowLineIndex] = item.rawValue

                let selected = (item.rawValue == selectedIndex)
                let badge = status.badge(for: item)
                let cursorPlain = selected ? "  ▸ " : "    "
                let cursorANSI = selected ? "  \(boldCyan)▸\(reset) " : "    "

                let isProbing = (probingItem == item)
                let spinnerGlyph = SetupTUI.brailleFrame(for: spinnerStep)
                let checkboxPlain = isProbing ? " \(spinnerGlyph) " : badge.checkboxPlain
                let checkboxANSI = isProbing ? " \(boldCyan)\(spinnerGlyph)\(reset) " : badge.checkboxANSI
                let statusPlain = isProbing ? "PROBING" : badge.statusPlain
                let statusANSI = isProbing ? "\(cyan)PROBING\(reset)" : badge.statusANSI

                let paddedTitle = item.title.padding(toLength: max(titleColWidth, item.title.count), withPad: " ", startingAt: 0)
                let leftPrefixCount = cursorPlain.count + checkboxPlain.count + 1 + paddedTitle.count + 2

                let descBudget = max(0, width - leftPrefixCount - statusPlain.count - 2)
                let descPlain = descBudget >= 6 ? Self.clip(item.description, to: descBudget) : ""
                let gapCount = max(1, width - leftPrefixCount - descPlain.count - statusPlain.count)

                let styledTitle = selected ? "\(bold)\(paddedTitle)\(reset)" : paddedTitle
                let styledDesc = descPlain.isEmpty ? "" : "\(muted)\(descPlain)\(reset)"
                lines.append("\(cursorANSI)\(checkboxANSI) \(styledTitle)  \(styledDesc)\(String(repeating: " ", count: gapCount))\(statusANSI)")
            }
        }

        // Inline Zero-Form Agent Pairing section (replaces blank Settings forms when pairing SSH Host & Agent)
        if let activePairing = pairing {
            let green = "\u{1b}[32m"
            let boldYellow = "\u{1b}[1;33m"
            lines.append("")
            let pairPrefix = "── Pair Your Computer "
            let pairRule = String(repeating: "─", count: max(4, width - pairPrefix.count))
            lines.append("\(dim)── \(reset)\(boldBlue)Pair Your Computer\(reset)\(dim) \(pairRule)\(reset)")
            lines.append("  \(muted)Tell your agent:\(reset)")
            let agentLine = "\"Pair with OPad at \(activePairing.endpoint) code \(activePairing.code)\""
            for chunk in Self.wrap(agentLine, maxWidth: width - 2, maxLines: 2) {
                lines.append("  \(boldCyan)\(chunk)\(reset)")
            }
            lines.append("  \(muted)Or run on Mac/Linux (SSH + Files + Clipboard):\(reset)")
            for chunk in Self.wrap(activePairing.curlCommand, maxWidth: width - 2, maxLines: 3) {
                lines.append("  \(bold)\(chunk)\(reset)")
            }
            if let pending = activePairing.pending {
                let reqText = "Pairing request: \(AgentPairing.acceptPromptSummary(for: pending))"
                for (idx, chunk) in Self.wrap(reqText, maxWidth: width - 4, maxLines: 2).enumerated() {
                    if idx == 0 {
                        lines.append("  \(boldYellow)›\(reset) \(boldYellow)\(chunk)\(reset)")
                    } else {
                        lines.append("    \(boldYellow)\(chunk)\(reset)")
                    }
                }
                lines.append("    \(green)\(bold)Accept? [Y/n]\(reset) \(muted)(Enter = Accept · n = Reject · Esc = Cancel)\(reset)")
                pairingStatusRow = nil
            } else {
                let spinnerGlyph = SetupTUI.brailleFrame(for: spinnerStep)
                pairingStatusRow = lines.count + 1
                let listenBody = Self.clip("Listening on \(activePairing.endpoint) · waiting for agent… · [c] Copy", to: max(12, width - 4))
                lines.append("  \(boldCyan)\(spinnerGlyph)\(reset) \(green)\(listenBody)\(reset)")
            }
        } else {
            pairingStatusRow = nil
        }

        // Live terminal activity log (last 2-3 lines) or subtle usage hint
        lines.append("")
        if !activityLog.isEmpty {
            for entry in activityLog.suffix(Self.maxActivityLogLines) {
                let wrapped = Self.wrap(entry, maxWidth: width - 4, maxLines: 2)
                for (idx, chunk) in wrapped.enumerated() {
                    if idx == 0 {
                        lines.append("  \(cyan)›\(reset) \(chunk)")
                    } else {
                        lines.append("    \(muted)\(chunk)\(reset)")
                    }
                }
            }
        } else {
            let tip = Self.clip("↑/↓ select · Enter run · type theme / ssh user@host / help · Esc shell", to: width - 2)
            lines.append("  \(muted)\(tip)\(reset)")
        }

        // Live blinking shell prompt at bottom (cursor visible right after promptBuffer)
        lines.append("")
        let promptLine = "\(blue)~\(reset) \(cyan)>\(reset) \(promptBuffer)"
        promptRow = lines.count + 1
        promptCol = 5 + promptBuffer.count
        lines.append(promptLine)

        itemRows = newItemRows
        return SetupTUI.clearHome + lines.joined(separator: "\r\n") + SetupTUI.showCursor
    }

    /// Flicker-free partial cursor patch for animation ticks: NEVER emits `\e[2J` full-screen clears and never relies
    /// on `\e[s`/`\e[u` save/restore (which can drift in SwiftTerm). Hides cursor (`\e[?25l`), writes explicit
    /// `\e[row;colH` updates for shader/meter/spinners, jumps explicitly to `(promptRow, promptCol)`, and shows cursor.
    func renderAnimationPatch(cols: Int) -> String {
        let width = SetupTUI.contentWidth(forCols: cols)
        let muted = "\u{1b}[2m"
        let boldCyan = "\u{1b}[1;36m"
        let reset = "\u{1b}[0m"
        let shaderCol = 25

        var patch = SetupTUI.hideCursor

        let shaderLines = SetupTUI.renderShaderRows(
            width: SetupTUI.shaderWidth,
            rows: SetupTUI.shaderRows,
            phase: animationPhase,
            palette: shaderPalette
        )
        for (idx, rowText) in shaderLines.enumerated() {
            patch += "\u{1b}[\(3 + idx);\(shaderCol)H\(rowText)"
        }

        let permCount = status.grantedPermissionsCount
        let meterSuffix = width >= 60 ? " \(permCount)/4 ready" : " \(permCount)/4"
        let meterBar = SetupTUI.renderProgressMeter(
            progress: progressSpring.position,
            width: SetupTUI.meterWidth,
            palette: shaderPalette,
            sweepProgress: completionSweep
        )
        patch += "\u{1b}[\(meterRow);\(meterCol)H\(meterBar)\(muted)\(meterSuffix)\(reset)"

        let spinner = SetupTUI.brailleFrame(for: spinnerStep)
        if let probing = probingItem,
           let zeroRow = itemRows.first(where: { $0.value == probing.rawValue })?.key {
            patch += "\u{1b}[\(zeroRow + 1);5H \(boldCyan)\(spinner)\(reset) "
        }
        if let pRow = pairingStatusRow, let active = pairing, active.pending == nil {
            patch += "\u{1b}[\(pRow);3H\(boldCyan)\(spinner)\(reset)"
        }

        patch += "\u{1b}[\(promptRow);\(promptCol)H"
        patch += SetupTUI.showCursor
        return patch
    }

    private static func clip(_ text: String, to limit: Int) -> String {
        guard limit > 0 else { return "" }
        guard text.count > limit else { return text }
        if limit == 1 { return "…" }
        return String(text.prefix(limit - 1)) + "…"
    }

    private static func wrap(_ text: String, maxWidth: Int, maxLines: Int) -> [String] {
        guard maxWidth > 4 else { return [clip(text, to: maxWidth)] }
        let words = text.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        if words.isEmpty { return [""] }
        var lines: [String] = []
        var current = ""
        for word in words {
            if current.isEmpty {
                current = word.count > maxWidth ? clip(word, to: maxWidth) : word
            } else if current.count + 1 + word.count <= maxWidth {
                current += " " + word
            } else {
                lines.append(current)
                if lines.count == maxLines {
                    lines[maxLines - 1] = clip(lines[maxLines - 1] + " " + word, to: maxWidth)
                    return lines
                }
                current = word.count > maxWidth ? clip(word, to: maxWidth) : word
            }
        }
        if !current.isEmpty {
            if lines.count < maxLines {
                lines.append(current)
            } else {
                lines[maxLines - 1] = clip(lines[maxLines - 1] + " " + current, to: maxWidth)
            }
        }
        return lines
    }
}

// MARK: - Live SSH Slash Command & OSC 777 Agent Trigger

/// Matches `/setup` and `/opad` typed at a primary-screen shell prompt.
enum SetupSlashCommand {
    static func matches(line: String, inAlternateScreen: Bool) -> Bool {
        guard !inAlternateScreen else { return false }
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed == "/setup" || trimmed == "/opad"
    }
}

/// Tracks the current typed line in a live SSH terminal so pressing Enter on `/setup`
/// or `/opad` opens the Setup TUI without submitting the command to the remote shell.
struct SetupSlashLineTracker: Equatable, Sendable {
    private(set) var buffer: String = ""

    mutating func reset() {
        buffer.removeAll(keepingCapacity: true)
    }

    /// Consumes outgoing terminal bytes. Returns `true` iff Enter should be intercepted.
    mutating func consume(_ data: ArraySlice<UInt8>, inAlternateScreen: Bool) -> Bool {
        if inAlternateScreen {
            reset()
            return false
        }
        let bytes = Array(data)
        guard !bytes.isEmpty else { return false }
        // Escape sequences (arrows, Home/End, Alt chords, function keys) invalidate tracked line.
        if bytes.contains(0x1B) {
            reset()
            return false
        }
        if bytes == [0x0D] || bytes == [0x0A] || bytes == [0x0D, 0x0A] {
            let matched = SetupSlashCommand.matches(line: buffer, inAlternateScreen: false)
            reset()
            return matched
        }
        for b in bytes {
            switch b {
            case 0x01, 0x03, 0x04, 0x05, 0x09, 0x0B, 0x0C, 0x0D, 0x0A, 0x15, 0x17:
                reset()
                return false
            case 0x7F, 0x08:
                if !buffer.isEmpty { buffer.removeLast() }
            default:
                if b >= 0x20 && b < 0x7F {
                    if buffer.count < 64 {
                        buffer.append(Character(UnicodeScalar(b)))
                    } else {
                        buffer = String(repeating: "x", count: 65)
                    }
                } else {
                    reset()
                    return false
                }
            }
        }
        return false
    }
}

/// Streaming scanner for `OSC 777;opad;setup` (`ESC ] 777;opad;setup BEL` or `ST`).
/// Handles chunked SSH streams without interfering with `OSC 777;notify;...`.
struct SetupOSCScanner: Equatable, Sendable {
    private enum State: Equatable, Sendable {
        case ground
        case escape
        case osc
        case oscEscape
    }

    private static let maxPayloadBytes = 256
    private var state: State = .ground
    private var buffer: [UInt8] = []
    private var overflowed = false

    static func isSetupTrigger(oscPayload raw: String) -> Bool {
        guard raw.hasPrefix("777;") else { return false }
        let parts = raw.dropFirst(4)
            .split(separator: ";", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        return parts.count == 2 && parts[0] == "opad" && parts[1] == "setup"
    }

    mutating func reset() {
        state = .ground
        buffer.removeAll(keepingCapacity: true)
        overflowed = false
    }

    /// Feeds raw SSH output bytes. Returns `true` if `OSC 777;opad;setup` completed in this chunk.
    mutating func feed(_ bytes: [UInt8]) -> Bool {
        var triggered = false
        for byte in bytes {
            switch state {
            case .ground:
                if byte == 0x1B { state = .escape }
            case .escape:
                if byte == 0x5D {
                    state = .osc
                    buffer.removeAll(keepingCapacity: true)
                    overflowed = false
                } else if byte == 0x1B {
                    state = .escape
                } else {
                    state = .ground
                }
            case .osc:
                if byte == 0x07 {
                    if !overflowed, let raw = String(bytes: buffer, encoding: .utf8), Self.isSetupTrigger(oscPayload: raw) {
                        triggered = true
                    }
                    state = .ground
                    buffer.removeAll(keepingCapacity: true)
                } else if byte == 0x1B {
                    state = .oscEscape
                } else if buffer.count < Self.maxPayloadBytes {
                    buffer.append(byte)
                } else {
                    overflowed = true
                }
            case .oscEscape:
                if byte == 0x5C {
                    if !overflowed, let raw = String(bytes: buffer, encoding: .utf8), Self.isSetupTrigger(oscPayload: raw) {
                        triggered = true
                    }
                    state = .ground
                    buffer.removeAll(keepingCapacity: true)
                } else if byte == 0x5D {
                    state = .osc
                    buffer.removeAll(keepingCapacity: true)
                    overflowed = false
                } else {
                    state = .ground
                    buffer.removeAll(keepingCapacity: true)
                }
            }
        }
        return triggered
    }
}
