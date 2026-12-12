import SwiftUI
import SwiftTerm
import Citadel
import Crypto
import Security
import NIOSSH
import NIOCore
import MetalKit
import os
import NIOPosix
import GameController
import Network

/// Citadel opens its SSH socket with NIOPosix. First open a TCP connection to
/// the same endpoint with Network.framework so iPadOS can request LAN access.
@MainActor enum SSHPreflight {
    private enum Event { case ready, waiting(NWError, Bool), failed(NWError, Bool), tick, cancelled }

    static func connect(host: String, port: Int, waitingForPermission: () -> Void = {}) async throws {
        try Task.checkCancellation()
        guard let number = UInt16(exactly: port), let endpoint = NWEndpoint.Port(rawValue: number), number > 0 else {
            throw SSHConnectionFailure.invalidPort
        }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: endpoint, using: .tcp)
        let (events, sender) = AsyncStream<Event>.makeStream()
        connection.stateUpdateHandler = { [weak connection] state in
            let denied = connection?.currentPath?.unsatisfiedReason == .localNetworkDenied
            switch state {
            case .ready: sender.yield(.ready)
            case .waiting(let error): sender.yield(.waiting(error, denied))
            case .failed(let error): sender.yield(.failed(error, denied))
            case .cancelled: sender.yield(.cancelled)
            default: break
            }
        }
        connection.start(queue: DispatchQueue.global(qos: .userInitiated))
        let clock = Task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
                sender.yield(.tick)
            }
        }
        defer {
            clock.cancel()
            sender.finish()
            connection.cancel()
        }
        var seconds = 0
        var waiting: SSHConnectionFailure = .timedOut
        for await event in events {
            try Task.checkCancellation()
            switch event {
            case .ready: return
            case .cancelled: throw CancellationError()
            case let .failed(error, denied): throw SSHConnectionFailure.reason(error, localNetworkDenied: denied)
            case let .waiting(error, denied):
                waiting = SSHConnectionFailure.reason(error, localNetworkDenied: denied)
                if waiting == .refused { throw waiting }
                if waiting.isPermissionRelated { waitingForPermission() }
                // Waiting connections can become ready after the privacy prompt.
            case .tick:
                guard UIApplication.shared.applicationState == .active else { continue }
                seconds += 1
                if seconds >= (waiting.isPermissionRelated ? 90 : 20) { throw waiting }
            }
        }
        throw CancellationError()
    }
}

enum SSHConnectionFailure: Error, Equatable {
    case localNetworkDenied, permission, refused, timedOut, unreachable, dns, invalidPort
    @MainActor static var waitingHint: String {
        var text = "Waiting for network access. If iPadOS asks, tap Allow. If access is off, enable OPad in Settings → Privacy & Security → Local Network."
        if UIAccessibility.isGuidedAccessEnabled { text += " To open Settings, triple-click the top button, enter your Guided Access passcode and tap End." }
        return text
    }

    var isPermissionRelated: Bool { self == .localNetworkDenied || self == .permission }

    static func reason(_ error: Error, localNetworkDenied: Bool = false) -> Self {
        if localNetworkDenied { return .localNetworkDenied }
        if let own = error as? Self { return own }
        if let group = error as? NIOConnectionError {
            let choices = group.connectionErrors.map { reason($0.error) }
            return [.localNetworkDenied, .permission, .refused, .timedOut].first { choices.contains($0) }
                ?? (choices.isEmpty && (group.dnsAError != nil || group.dnsAAAAError != nil) ? .dns : .unreachable)
        }
        if let network = error as? NWError {
            switch network {
            case .posix(let code): return posix(code.rawValue)
            case .dns: return .dns
            default: return .unreachable
            }
        }
        if let io = error as? IOError { return posix(io.errnoCode) }
        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain { return posix(Int32(clamping: ns.code)) }
        if let channel = error as? ChannelError, case .connectTimeout = channel { return .timedOut }
        return .unreachable
    }

    private static func posix(_ code: Int32) -> Self {
        switch code {
        case EACCES, EPERM: return .permission
        case ECONNREFUSED: return .refused
        case ETIMEDOUT: return .timedOut
        default: return .unreachable
        }
    }

    @MainActor static func message(_ error: Error, host: String, guidedAccess: Bool? = nil) -> String? {
        guard error is Self || error is NWError || error is NIOConnectionError || error is SocketAddressError || error is ChannelError || error is IOError || (error as NSError).domain == NSPOSIXErrorDomain else { return nil }
        let issue = reason(error)
        var message: String
        switch issue {
        case .localNetworkDenied: message = "iPadOS reports that Local Network access is blocked."
        case .permission: message = "The system denied the connection."
        case .refused: return "The server refused the SSH connection. Check the port and that the SSH service is running."
        case .timedOut: message = "The SSH connection timed out. Check the address, port and network."
        case .dns: message = "Couldn’t resolve the SSH hostname. Check the name and DNS settings."
        case .invalidPort: return "Enter an SSH port from 1 to 65535."
        case .unreachable: message = "Couldn’t reach the SSH server. Check the address, port and network."
        }
        if issue == .localNetworkDenied || isLocalAddress(host) {
            if guidedAccess ?? UIAccessibility.isGuidedAccessEnabled {
                message += " To open Settings, triple-click the top button, enter your Guided Access passcode and tap End."
            }
            message += " If Local Network access is off, enable OPad in Settings → Privacy & Security → Local Network, then retry."
        }
        return message
    }

    private static func isLocalAddress(_ raw: String) -> Bool {
        let host = raw.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]."))
        if host == "localhost" || host == "::1" { return false }
        if host.contains(":") {
            let prefix = host.prefix(while: { $0 != ":" })
            guard let value = UInt16(prefix, radix: 16) else { return false }
            return value & 0xfe00 == 0xfc00 || value & 0xffc0 == 0xfe80
        }
        let parts = host.split(separator: ".")
        if parts.count == 4, let a = UInt8(parts[0]), let b = UInt8(parts[1]) {
            return a == 10 || (a == 192 && b == 168) || (a == 172 && (16...31).contains(b)) || (a == 169 && b == 254)
        }
        return parts.count == 1 || host.hasSuffix(".local")
    }
}

enum Vault {
    static func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "org.omarchypad.ssh", kSecAttrAccount as String: account]
    }
    static func read(_ account: String) -> Data? {
        var q = query(account)
        q[kSecReturnData as String] = true
        var result: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess else { return nil }
        return result as? Data
    }
    static func save(_ value: Data, _ account: String) throws {
        let q = query(account)
        let attrs = [kSecValueData as String: value, kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly] as [String: Any]
        var status = SecItemUpdate(q as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound { status = SecItemAdd(q.merging(attrs) { _, new in new } as CFDictionary, nil) }
        if status != errSecSuccess { throw NSError(domain: NSOSStatusErrorDomain, code: Int(status)) }
    }
    static func delete(_ account: String) { SecItemDelete(query(account) as CFDictionary) }
}

private enum TrustError: LocalizedError {
    case changed, unknown
    var errorDescription: String? {
        self == .changed ? "SSH host key differs from the trusted key" : "Verify the SSH host key"
    }
}

struct TrustCheck: NIOSSHClientServerAuthenticationDelegate {
    var host: Host
    var unknown: @MainActor (String, String) -> Void
    func validateHostKey(hostKey: NIOSSHPublicKey, validationCompletePromise promise: EventLoopPromise<Void>) {
        do {
            let key = String(openSSHPublicKey: hostKey)
            if let pin = host.hostKey {
                guard try NIOSSHPublicKey(openSSHPublicKey: pin) == hostKey else { throw TrustError.changed }
            } else if let pin = Vault.read("trust/" + host.id) {
                guard pin == Data(key.utf8) else { throw TrustError.changed }
            } else {
                let blob = key.split(separator: " ").dropFirst().first.flatMap { Data(base64Encoded: String($0)) } ?? Data(key.utf8)
                let hash = Data(SHA256.hash(data: blob)).base64EncodedString().replacingOccurrences(of: "=", with: "")
                Task { @MainActor in
                    unknown(key, "SHA256:" + hash)
                    promise.fail(TrustError.unknown)
                }
                return
            }
            promise.succeed(())
        } catch { promise.fail(error) }
    }
}

// Citadel installs this handler and the SSH decoder in the socket initializer,
// so the server's banner cannot arrive before the decoder is listening.
final class SocketLifecycle: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    private let opened: @MainActor (Channel) -> Void
    private var deadline: Scheduled<Void>?
    init(opened: @escaping @MainActor (Channel) -> Void) { self.opened = opened }
    func handlerAdded(context: ChannelHandlerContext) {
        let channel = context.channel
        deadline = channel.eventLoop.scheduleTask(in: .seconds(30)) { channel.close(promise: nil) }
        Task { @MainActor in opened(channel) }
    }
    func channelActive(context: ChannelHandlerContext) {
        let channel = context.channel
        // Kernel probes detect a dead network without injecting bytes into the remote shell.
        let options: [(SocketOptionLevel, SocketOptionName, SocketOptionValue)] = [
            (SocketOptionLevel(SOL_SOCKET), SO_KEEPALIVE, 1), (SocketOptionLevel(IPPROTO_TCP), TCP_KEEPALIVE, 30),
            (SocketOptionLevel(IPPROTO_TCP), TCP_KEEPINTVL, 10), (SocketOptionLevel(IPPROTO_TCP), TCP_KEEPCNT, 3)
        ]
        for (level, name, value) in options {
            channel.setOption(ChannelOptions.socket(level, name), value: value).whenFailure { _ in channel.close(promise: nil) }
        }
        context.fireChannelActive()
    }
    func authenticated(on loop: EventLoop) { loop.execute { self.deadline?.cancel(); self.deadline = nil } }
    func handlerRemoved(context: ChannelHandlerContext) { deadline?.cancel(); deadline = nil }
}

/// Cheap always-on keystroke→pixel timing (two clock reads per key/draw), surfaced in the control API terminal probe.
@MainActor enum TermLatency {
    static let signposter = OSSignposter(subsystem: "org.omarchypad", category: .pointsOfInterest)
    private static var signpost: OSSignpostIntervalState?
    static var keyAt: CFTimeInterval = 0
    static var feeds: [Double] = []
    static var draws: [Double] = []      // ms per draw(_:)
    static var keyToDraw: [Double] = []  // ms from key/send to the end of the first draw after it
    private static var lastKey: CFTimeInterval = 0
    static func key() { observe(); if signpost == nil { signpost = signposter.beginInterval("keystroke") }; keyAt = CACurrentMediaTime(); lastKey = keyAt }
    private static var turnStart: CFTimeInterval = 0
    private static var observing = false
    /// Main run-loop turn timing: a turn = wake → just before sleeping again (includes layout + the CA commit, i.e. draw(_:)).
    static func observe() {
        guard !observing else { return }; observing = true
        let obs = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue, true, Int.max) { _, activity in
            let now = CACurrentMediaTime()
            MainActor.assumeIsolated {
                if activity == .afterWaiting { turnStart = now; return }
                guard turnStart > 0 else { return }
                let ms = (now - turnStart) * 1000
                if ms > 1, now - lastKey < 0.4 { draws.append(ms); if draws.count > 60 { draws.removeFirst() } }
                if let sp = signpost { signposter.endInterval("keystroke", sp); signpost = nil }
                if keyAt > 0 { keyToDraw.append((now - keyAt) * 1000); keyAt = 0; if keyToDraw.count > 60 { keyToDraw.removeFirst() } }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), obs, .commonModes)
    }
    static var summary: [String: Any] {
        func stat(_ a: [Double]) -> String {
            guard !a.isEmpty else { return "n=0" }
            let s = a.sorted()
            return String(format: "n=%d avg=%.1f p50=%.1f p95=%.1f max=%.1f", a.count, a.reduce(0, +) / Double(a.count), s[s.count / 2], s[min(s.count - 1, Int(Double(s.count) * 0.95))], s.last!)
        }
        return ["feedMs": stat(feeds), "busyTurnMs": stat(draws), "keyToCommitMs": stat(keyToDraw)]
    }
}

final class ShellTerminalView: TerminalView {
    var shellKey: ((UIKey) -> Bool)?
    var softKeyAction: ((String) -> Void)?
    var onTapToType: (() -> Void)?
    var shellFocused = false
    /// R24k w-L1: whether this terminal's tile is the shell's current one. A tap on the visible strip of a terminal a
    /// pinned pop-out hides gives the keys to the pop-out; the terminal's own tap must not take them back afterwards.
    var ownsKeys: (() -> Bool)?
    override func becomeFirstResponder() -> Bool {
        if let ownsKeys, !ownsKeys() { return false }
        return super.becomeFirstResponder()
    }
    /// R22g N-P0: whether the tile is on screen; a hidden terminal's MTKView stops drawing (MetalPause).
    var metalShown = true { didSet { if metalShown != oldValue { MetalPause.apply(shown: metalShown, to: self) } } }
    override func didMoveToWindow() {
        Self.installEditBubbleGuard()
        super.didMoveToWindow()
        defer { MetalPause.apply(shown: metalShown, to: self) }
        guard let screen = window?.windowScene?.screen else { return }
        // Simulator secondary framebuffers cannot present SwiftTerm's Metal drawable.
        // Keep native Metal on physical hardware and on the simulator's main display.
        #if targetEnvironment(simulator)
        try? setUseMetal(screen == UIScreen.main && (UserDefaults.standard.object(forKey: "terminal.metal") as? Bool ?? true))
        setNeedsDisplay()
        #endif
    }
    override func layoutSubviews() {
        super.layoutSubviews()
        MetalDrawablePin.apply(to: self)
    }

    var imagePaste: ((UIImage) -> Void)?
    var bareLink: ((String) -> Void)?
    var onTerminalTapRow: ((Int) -> Bool)?
    func installBareLinkTap() {
        for case let tap as UITapGestureRecognizer in gestureRecognizers ?? [] where tap.numberOfTapsRequired == 1 {
            tap.addTarget(self, action: #selector(didTapText(_:)))
        }
    }
    @objc private func didTapText(_ tap: UITapGestureRecognizer) {
        guard tap.state == .ended else { return }
        let point = tap.location(in: self)
        let pixels = max(1, traitCollection.displayScale)
        let cellWidth = max(1, ("W".size(withAttributes: [.font:font]).width * pixels).rounded() / pixels)
        let cellHeight = max(1, ceil((CTFontGetAscent(font) + CTFontGetDescent(font) + CTFontGetLeading(font)) * lineSpacing))
        let row = Int(floor((point.y - bounds.minY) / cellHeight))
        if onTerminalTapRow?(row) == true { return }
        if let known = linkRequest(at: point), known.isExplicit || TerminalDestination(known.link) != nil { return }
        onTapToType?()
        let column = Int(floor((point.x - bounds.minX) / cellWidth))
        let rows = terminalStateSnapshot().visibleRows
        guard rows.indices.contains(row), rows[row].cellWidths.indices.contains(column) else { return }
        // Character indices differ from display columns after wide glyphs.
        let character = rows[row].cellWidths.prefix(column).filter { $0 > 0 }.count
        let line = rows[row].text
        guard character < line.count else { return }
        let index = line.index(line.startIndex, offsetBy: character)
        let words = line.split(whereSeparator: { $0.isWhitespace })
        guard let word = words.first(where: { $0.startIndex <= index && index < $0.endIndex }) else { return }
        let raw = String(word).trimmingCharacters(in: CharacterSet(charactersIn: "()[]{}<>,.;!\"'"))
        if (raw.hasPrefix("localhost:") || raw.hasPrefix("127.0.0.1:")), TerminalDestination(raw)?.remotePort != nil {
            bareLink?(raw)
        }
    }
    override func copy(_ sender: Any?) {
        super.copy(sender)
        if let text = AppPasteboard.board.string, !text.isEmpty {
            ClipboardHistoryStore.shared.record(text, source: .localCopy)
        }
    }
    override func paste(_ sender: Any?) {
        let board = AppPasteboard.board
        if shellFocused, !board.hasStrings, board.hasImages, let image = board.image {
            imagePaste?(image)
        } else {
            if let text = board.string, !text.isEmpty {
                ClipboardHistoryStore.shared.record(text, source: .pasteboardRead)
            }
            super.paste(sender)
        }
    }
    /// SwiftTerm pops the stock iOS Copy / Paste / Select All edit bubble (`UIMenuController.showMenu`) on double-tap,
    /// triple-tap, long press and selection drags; Omarchy's terminal has no such bubble. The menu only lists actions
    /// that `canPerformAction` allows for its own (non-command) sender, so the edit actions are refused there and the
    /// bubble never appears. Cmd+C / Cmd+V and the menu-bar Edit items validate with a `UICommand` sender and keep
    /// working; drag selection and OSC 52 never ask. SwiftTerm's `canPerformAction` is `public`, not `open`, so the
    /// guard is attached to this subclass through the Objective-C runtime (public API) and chains to SwiftTerm's.
    static let bubbleActions: Set<Selector> = [
        #selector(UIResponderStandardEditActions.copy(_:)), #selector(UIResponderStandardEditActions.paste(_:)),
        #selector(UIResponderStandardEditActions.select(_:)), #selector(UIResponderStandardEditActions.selectAll(_:)),
        #selector(UIResponderStandardEditActions.cut(_:)),
    ]
    static func editBubbleAllows(_ action: Selector, sender: Any?) -> Bool {
        if sender is UICommand { return true }
        if bubbleActions.contains(action) { return false }
        // The callout's extras (Speak, Look Up, Share, Translate, Writing Tools, AutoFill) only ever come from UIKit's
        // menu, never from our own nil-sender dispatch; refuse them so the bubble stays empty.
        let name = NSStringFromSelector(action)
        return !(name.hasPrefix("_") || EditMenuPolicy.calloutWords.contains { name.lowercased().contains($0) })
    }
    /// The edit (context) menu of the terminal keeps nothing; the main menu bar is untouched so Cmd+C / V still work.
    override func buildMenu(with builder: UIMenuBuilder) {
        super.buildMenu(with: builder)
        guard builder.system == .context else { return }
        EditMenuQuiet.strip(builder, for: .terminal)
    }
    /// iOS 18: no Writing Tools for the terminal (UIKit reads this through UITextInputTraits).
    @objc var writingToolsBehavior: UIWritingToolsBehavior {
        get { .none }
        set {}
    }
    private static let bubbleGuard: Void = {
        let selector = #selector(UIResponder.canPerformAction(_:withSender:))
        guard let inherited = class_getInstanceMethod(ShellTerminalView.self, selector) else { return }
        typealias CanPerform = @convention(c) (AnyObject, Selector, Selector, AnyObject?) -> Bool
        let swiftTerm = unsafeBitCast(method_getImplementation(inherited), to: CanPerform.self)
        let guarded: @convention(block) (AnyObject, Selector, AnyObject?) -> Bool = { object, action, sender in
            ShellTerminalView.editBubbleAllows(action, sender: sender) && swiftTerm(object, selector, action, sender)
        }
        class_addMethod(ShellTerminalView.self, selector, imp_implementationWithBlock(guarded), method_getTypeEncoding(inherited))
    }()
    static func installEditBubbleGuard() { _ = bubbleGuard }

    private struct TerminalChord {
        var code: UIKeyboardHIDUsage
        var input: String
        var flags: UIKeyModifierFlags
        var bytes: [UInt8]
    }
    private static let chords: [TerminalChord] = [
        .init(code: .keyboardSpacebar, input: " ", flags: .control, bytes: [0]),
        .init(code: .keyboardTab, input: "\t", flags: .shift, bytes: [0x1b, 0x5b, 0x5a]),
        .init(code: .keyboardC, input: "c", flags: .control, bytes: [3]),
        .init(code: .keyboardOpenBracket, input: "[", flags: .control, bytes: [0x1b]),
        .init(code: .keyboardPeriod, input: ".", flags: .command, bytes: [0x1b]),
    ]

    @objc private func terminalCommand(_ command: UIKeyCommand) {
        guard shellFocused, let chord = Self.chords.first(where: {
            $0.input == command.input && $0.flags == command.modifierFlags
        }) else { return }
        send(data: chord.bytes[...])
    }

    override func insertText(_ text: String) {
        let presence = KeyboardPresence.shared
        let control = presence.stickyControl
        let option = presence.stickyOption
        if control || option {
            presence.clearStickyModifiers()
            switch SoftKeyboardPolicy.transform(text: text, control: control, option: option) {
            case .terminalBytes(let bytes):
                send(data: bytes[...])
                return
            case .shellAction(let action):
                softKeyAction?(action)
                return
            case .passThrough:
                break
            }
        }
        super.insertText(text)
    }

    override func target(forAction action: Selector, withSender sender: Any?) -> Any? {
        if action == #selector(paste(_:)), shellFocused, AppPasteboard.board.hasImages { return self }
        if action == #selector(terminalCommand(_:)), shellFocused { return self }
        return super.target(forAction: action, withSender: sender)
    }
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        MainActor.assumeIsolated { TermLatency.key() }
        let remaining = presses.filter { press in
            guard let key = press.key else { return true }
            if shellKey?(key) == true { return false }
            let flags = key.modifierFlags.intersection([.command, .alternate, .control, .shift])
            if shellFocused {
                switch GraveEscapePolicy.translate(
                    code: key.keyCode,
                    flags: flags,
                    enabled: UserDefaults.standard.bool(forKey: GraveEscapePolicy.preferenceKey)
                ) {
                case .escape:
                    send(data: [0x1b][...])
                    return false
                case .literalBacktick:
                    send(data: [0x60][...])
                    return false
                case .passThrough:
                    break
                }
            }
            if shellFocused, flags == .command, key.keyCode == .keyboardV, AppPasteboard.board.hasImages, !AppPasteboard.board.hasStrings {
                paste(nil); return false
            }
            if shellFocused, let chord = Self.chords.first(where: { $0.code == key.keyCode && $0.flags == flags }) {
                send(data: chord.bytes[...])
                return false
            }
            return true
        }
        if !remaining.isEmpty { super.pressesBegan(Set(remaining), with: event) }
    }
    override var keyCommands: [UIKeyCommand]? {
        let edits = [("c", #selector(UIResponderStandardEditActions.copy(_:))), ("v", #selector(UIResponderStandardEditActions.paste(_:)))]
        var commands: [UIKeyCommand] = shellFocused ? Self.chords.map {
            let command = UIKeyCommand(input: $0.input, modifierFlags: $0.flags, action: #selector(terminalCommand(_:)))
            command.wantsPriorityOverSystemBehavior = true
            return command
        } : []
        commands.append(contentsOf: window?.rootViewController?.keyCommands ?? [])
        commands.append(contentsOf: super.keyCommands ?? [])
        for (key, action) in edits {
            let command = UIKeyCommand(input: key, modifierFlags: .command, action: action)
            command.wantsPriorityOverSystemBehavior = true
            commands.append(command)
        }
        return commands
    }
}

@MainActor final class TerminalSession: NSObject, ObservableObject, TerminalViewDelegate {
    let view: TerminalView = { ShellTerminalView.installEditBubbleGuard(); return ShellTerminalView(frame: CGRect(x: 0, y: 0, width: 500, height: 300), options: TerminalOptions(cursorStyle: .steadyBlock, scrollback: 10000)) }()
    @Published var status = ""
    @Published var footerNote = ""
    @Published var fingerprint: String?
    @Published var tuiExitFooter: String?
    var tuiCommand: String?
    var onAutoClose: (() -> Void)?
    private var pendingKey: String?
    private var pendingTrustHost: Host?
    private(set) var sshClient: SSHClient?
    var openLink: ((String) -> Void)?
    var report: ((String) -> Void)?
    var onNotification: ((TerminalNotificationEvent) -> Void)?
    var onUploadComplete: ((String) -> Void)?
    var disconnected: (() -> Void)?
    private var notificationScanner = TerminalNotificationScanner()
    private var setupOSCScanner = SetupOSCScanner()
    @Published var inlineCodexRequest: CodexInlineRequest? = nil
    @Published private(set) var codexTUIActive: Bool = false
    @Published private(set) var codexLivePaneRows: Int = 0
    private(set) var codexTUIBridge: CodexTUIBridge? = nil
    private var codexLiveViewStorage: ShellTerminalView? = nil
    private var codexLiveDelegate: CodexLiveTerminalDelegate? = nil
    private var lastCodexLiveFontSet: (normal: UIFont, bold: UIFont, italic: UIFont, boldItalic: UIFont)? = nil

    /// Dedicated non-scrolling bottom SwiftTerm view for Codex TUI's pinned composer, working ribbon, and pickers.
    var codexLiveView: ShellTerminalView {
        if let existing = codexLiveViewStorage { return existing }
        ShellTerminalView.installEditBubbleGuard()
        let lv = ShellTerminalView(
            frame: CGRect(x: 0, y: 0, width: max(120, view.bounds.width), height: 64),
            options: TerminalOptions(cursorStyle: .steadyBlock, scrollback: 0)
        )
        lv.isScrollEnabled = false
        lv.bounces = false
        lv.showsVerticalScrollIndicator = false
        lv.showsHorizontalScrollIndicator = false
        lv.lineSpacing = view.lineSpacing
        lv.ownsKeys = { false }
        lv.onTapToType = { [weak self] in
            _ = self?.view.becomeFirstResponder()
        }
        let del = CodexLiveTerminalDelegate(session: self)
        codexLiveDelegate = del
        lv.terminalDelegate = del
        if let fonts = lastCodexLiveFontSet {
            lv.setFonts(normal: fonts.normal, bold: fonts.bold, italic: fonts.italic, boldItalic: fonts.boldItalic)
        } else {
            lv.font = view.font
        }
        lv.nativeBackgroundColor = view.nativeBackgroundColor
        lv.nativeForegroundColor = view.nativeForegroundColor
        codexLiveViewStorage = lv
        return lv
    }

    var hasCodexLiveView: Bool { codexLiveViewStorage != nil }

    func codexLivePaneHeight() -> CGFloat {
        guard codexLivePaneRows > 0 else { return 0 }
        let font = view.font
        let cellHeight = max(1, ceil((CTFontGetAscent(font) + CTFontGetDescent(font) + CTFontGetLeading(font)) * view.lineSpacing))
        return ceil(CGFloat(codexLivePaneRows) * cellHeight) + 2
    }

    func applyCachedFonts(to liveView: ShellTerminalView) {
        if let fonts = lastCodexLiveFontSet {
            if liveView.font != fonts.normal {
                liveView.setFonts(normal: fonts.normal, bold: fonts.bold, italic: fonts.italic, boldItalic: fonts.boldItalic)
            }
        } else if liveView.font != view.font {
            liveView.font = view.font
        }
        if liveView.lineSpacing != view.lineSpacing {
            liveView.lineSpacing = view.lineSpacing
        }
    }

    func syncCodexLiveViewFonts(normal: UIFont?, bold: UIFont?, italic: UIFont?, boldItalic: UIFont?, fallback: UIFont) {
        if let normal, let bold, let italic, let boldItalic {
            lastCodexLiveFontSet = (normal, bold, italic, boldItalic)
        } else {
            lastCodexLiveFontSet = nil
        }
        guard let lv = codexLiveViewStorage else { return }
        if let normal, let bold, let italic, let boldItalic {
            lv.setFonts(normal: normal, bold: bold, italic: italic, boldItalic: boldItalic)
        } else {
            lv.font = fallback
        }
        if codexTUIActive && codexLivePaneRows > 0 {
            objectWillChange.send()
            codexTUIBridge?.replayLivePane()
        }
    }
    private var codexOSCScanner = CodexInlineOSCScanner()
    private var localLinuxDocuments: URL? = nil
    private var localLinuxCustomBundle: OnDeviceLinuxImageManager.ResolvedBundle? = nil
    var codexTUIPalette: OmarchyPalette? = nil
    var codexExtraConfigOverrides: [String] = []
    var codexSkipAuthCheck: Bool = false
    var onOpenCodexURL: ((String) -> Void)?
    var onCodexNotification: ((AgentNotificationEvent) -> Void)?
    var onCodexLongScreenshot: (() -> Void)?
    var onStandaloneCodexExit: (() -> Void)?
    var onCodexANSIOutputForTests: ((String) -> Void)?
    var onInlineCodexExited: (() -> Void)?
    var onLocalLinuxOutput: (([UInt8]) -> Void)?
    private var slashTracker = SetupSlashLineTracker()
    var knownHosts: (() -> [Host])?
    var tailscaleRoute: ((Host) -> TailscaleRoutingDecision)?
    var openTailscaleForward: ((Host) async throws -> TailscaleLoopbackForwarder)?
    var releaseTailscaleForward: ((TailscaleLoopbackForwarder) async -> Void)?
    @Published var uploadProgress: Double?
    private let predictiveEcho = PredictiveEchoController()
    private var jumpChain: ProxyJumpChain?
    private var tailscaleForward: TailscaleLoopbackForwarder?
    private var checkingAutoTmux = false
    func sendText(_ text: String) {
        guard let outbound, connected else { report?("Connect an SSH terminal first"); return }
        TermLatency.key()
        outbound.yield(.bytes(Array(text.utf8)))
    }
    func sendMarkdown(filename: String, content: String) async {
        guard let sshClient, connected else { report?("Connect an SSH terminal to push note"); return }
        do {
            let path = try await RemoteFiles.uploadMarkdown(content, filename: filename, via: sshClient)
            outbound?.yield(.bytes(Array((path + " ").utf8)))
            report?("Pushed " + path)
        } catch {
            report?("SFTP note upload: " + error.localizedDescription)
        }
    }
    func sendImage(_ image: UIImage) async {
        guard let sshClient, connected else { report?("Connect an SSH terminal to send an image"); return }
        guard uploadProgress == nil else { report?("Image upload already in progress"); return }
        let token = generation
        uploadProgress = 0
        defer { if token == generation { uploadProgress = nil } }
        do {
            let png = try await Task.detached { try RemoteFiles.encode(image) }.value
            let path = try await RemoteFiles.upload(png, via: sshClient) { fraction in
                await MainActor.run { if self.generation == token { self.uploadProgress = fraction } }
            }
            if let id = host?.id { RemoteFiles.rememberUpload(path, host: id) }
            guard token == generation, connected else { throw CancellationError() }
            outbound?.yield(.bytes(Array((path + " ").utf8)))
            onUploadComplete?(path)
        } catch { if token == generation { report?("SFTP image upload: " + error.localizedDescription) } }
    }
    func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) { openLink?(request.link) }
    private var transport: Channel?
    private var worker: Task<Void, Never>?
    private var generation = UUID()
    private var retryAfterWorker = false
    private var wasLiveAtBackground = false
    @Published private(set) var reconnecting = false {
        didSet {
            if oldValue != reconnecting {
                NotificationCenter.default.post(name: Notification.Name("opad.terminalReconnect"), object: self, userInfo: ["active": reconnecting])
            }
        }
    }
    private var recoveryTask: Task<Void, Never>?
    private var recoveryAttempts = 0
    private var wakeInput = Data()
    private var wakeHost: String?
    private var asleep = false
    // A suspended socket can still look active when the app wakes. Allow time
    // for the 30-second idle probe and its three 10-second TCP retries.
    private var resumeDeadline: ContinuousClock.Instant?
    var didInitialThemeSync = false
    @Published private(set) var connected = false
    var displayManaged = false
    var quickInputTile: UUID?
    private var stopped = false
    private enum Input { case bytes([UInt8]), resize(Int, Int) }
    private var outbound: AsyncStream<Input>.Continuation?
    var host: Host?
    private typealias GridSize = PTYSize
    private var sizeSync = PTYSizeSync()
    private var grid: GridSize { get { sizeSync.latest } set { sizeSync.measured(columns: newValue.columns, rows: newValue.rows) } }
    private var lastSentGrid: GridSize? {
        get { sizeSync.sent }
        set { if let v = newValue { sizeSync.windowChangeSent(v) } else { sizeSync.channelClosed() } }
    }
    private var pendingResize: Task<Void, Never>?
    private var line = ""
    private var disconnectedLine = ""
    private(set) var demo = true
    /// Demo-shell commands OPad answers (connect, agent, esc, theme, keys): it acts and returns the lines to print.
    var onDemoCommand: ((DemoShell.Command) -> [String])?
    /// `ssh user@host` in the demo shell: a saved host to connect to now, else nil (then the shell asks for a password).
    var resolveSSH: ((DemoShell.SSHTarget) -> Host?)?
    /// Saves the typed `ssh` target with its password and returns the host to connect to.
    var saveSSH: ((DemoShell.SSHTarget, String) throws -> Host)?
    var onSoftKeyAction: ((String) -> Void)?
    var onStartSetupTUI: (() -> Void)?
    var onStartLiveSSHSetupTUI: (() -> Void)?
    @Published private(set) var setupTUIActive = false
    private var setupTUIState = SetupTUIState()
    private weak var setupWM: WindowManager?
    private var setupPendingHost: Host?
    private var setupTUIReturnsToSSH = false
    private var setupTriggerBusy = false
    private var pairingServer: AgentPairingServer?
    private var setupAnimationTimer: Timer?
    private var surfaceVisible = true
    private weak var localLinuxController: OnDeviceLinuxController?
    private var localLinuxProfile: String?
    private var localLinuxSessionID: UInt32?
    var isLocalLinux: Bool { localLinuxProfile != nil }
    private var coalescedOutput: [UInt8] = []
    private var coalescedFlushTask: Task<Void, Never>?
    private var lastOutputFlushAt: CFTimeInterval = 0
    var lastOutputFlushTimestampForTests: CFTimeInterval { lastOutputFlushAt }
    var hasPendingCoalescedOutputForTests: Bool { !coalescedOutput.isEmpty || coalescedFlushTask != nil }
    private static let outputCoalesceInterval: CFTimeInterval = 0.016
    private static let localLinuxCoalesceInterval: CFTimeInterval = 0.004
    private static let outputCoalesceMaxBytes = 65_536
    /// ANSI Synchronized Update End (`ESC [ ? 2026 l`): flush immediately so ratatui/codex frames never stall 16ms.
    private static let syncUpdateEndSeq: [UInt8] = [0x1B, 0x5B, 0x3F, 0x32, 0x30, 0x32, 0x36, 0x6C]
    private var setupAutoWalkTask: Task<Void, Never>?
    private var setupAutoWalkCancelled = false
    private var pendingSSH: DemoShell.SSHTarget?
    private var secret = ""
    @Published private(set) var title = ""
    private let hardwareInput = UIView(frame: .zero)
    override init() {
        super.init()
        view.terminalDelegate = self
        (view as? ShellTerminalView)?.installBareLinkTap()
        (view as? ShellTerminalView)?.bareLink = { [weak self] raw in self?.openLink?(raw) }
        (view as? ShellTerminalView)?.imagePaste = { [weak self] image in Task { await self?.sendImage(image) } }
        (view as? ShellTerminalView)?.softKeyAction = { [weak self] action in self?.onSoftKeyAction?(action) }
        (view as? ShellTerminalView)?.onTerminalTapRow = { [weak self] row in self?.handleSetupTUITap(row: row) ?? false }
        (view as? ShellTerminalView)?.onTapToType = { [weak self] in
            guard self != nil else { return }
            KeyboardPresence.shared.requestSoftKeyboard()
        }
        view.optionAsMetaKey = true
        view.autocorrectionType = .no; view.autocapitalizationType = .none
        view.smartQuotesType = .no; view.smartDashesType = .no
        view.smartInsertDeleteType = .no; view.spellCheckingType = .no
        view.inputAssistantItem.leadingBarButtonGroups = []
        view.inputAssistantItem.trailingBarButtonGroups = []
        configureKeyboard()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(quickInput(_:)), name: Notification.Name("opad.quickTerminalInput"), object: nil)
        center.addObserver(self, selector: #selector(configureKeyboard), name: KeyboardPresence.softKeyboardChangedNotification, object: nil)
        center.addObserver(self, selector: #selector(background), name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(foreground), name: UIApplication.didBecomeActiveNotification, object: nil)
        center.addObserver(self, selector: #selector(background), name: UIScene.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(foreground), name: UIScene.didActivateNotification, object: nil)
        center.addObserver(self, selector: #selector(setupTUISystemStateChanged), name: UIAccessibility.guidedAccessStatusDidChangeNotification, object: nil)
        center.addObserver(self, selector: #selector(setupTUISystemStateChanged), name: SetupTUIPermissions.guideReviewedNotification, object: nil)
        center.addObserver(self, selector: #selector(setupTUISystemStateChanged), name: OnDeviceLinux.stateChangedNotification, object: nil)
        // Metal by default: the CoreGraphics path costs ~45 ms of main-thread time per keystroke echo on a 159x48 grid (Metal ~2 ms).
        // Earlier builds saw glyph pitch overflow with Metal on device; Settings > GPU terminal renderer switches back to CoreGraphics.
        try? view.setUseMetal(UserDefaults.standard.object(forKey: "terminal.metal") as? Bool ?? true)
        for case let surface as MTKView in view.subviews { surface.preferredFramesPerSecond = 120 }
        view.feed(text: DemoShell.banner(leader: leaderGlyph))
    }
    deinit {
        setupAnimationTimer?.invalidate()
        setupAutoWalkTask?.cancel()
        coalescedFlushTask?.cancel()
        let server = pairingServer
        let terminal = view
        Task { @MainActor in
            server?.stop()
            while !terminal.updateUiClosed() { try? await Task.sleep(for: .milliseconds(16)) }
        }
    }
    @objc private func configureKeyboard() {
        let presence = KeyboardPresence.shared
        let useEmpty = SoftKeyboardPolicy.usesEmptyInputView(
            hardwareAttached: presence.attached,
            softKeyboardRequested: presence.softKeyboardRequested
        )
        let target: UIView? = useEmpty ? hardwareInput : nil
        let changed = (view.inputView !== target)
        view.inputView = target
        view.inputAccessoryView = nil
        if changed || !useEmpty {
            view.reloadInputViews()
        }
        guard !presence.attached else { return }
        if !useEmpty {
            if quickInputTile != nil && !view.isFirstResponder && view.window != nil {
                _ = view.becomeFirstResponder()
            }
        } else if view.isFirstResponder {
            _ = view.resignFirstResponder()
        }
    }
    /// The bytes of a quick-input post addressed to this session's tile, else nil.
    func acceptedQuickInput(_ note: Notification) -> Data? {
        guard let id = note.object as? UUID, quickInputTile == id else { return nil }
        return note.userInfo?["data"] as? Data
    }
    @objc private func quickInput(_ note: Notification) {
        guard let data = acceptedQuickInput(note) else { return }
        if let dictated = note.userInfo?["dictated"] as? String {
            // A dictation follows the word left of the cursor with one space, and ends with one.
            let spaced = DictationSpacing.spaced(dictated, before: Self.characterBeforeCursor(view.terminalStateSnapshot()))
            send(source: view, data: Array(spaced.utf8)[...])
            return
        }
        send(source: view, data: Array(data)[...])
    }

    /// The character in the cell left of the terminal's cursor; nil at the start of the line.
    static func characterBeforeCursor(_ state: TerminalViewStateSnapshot) -> Character? {
        guard state.cursor.col > 0, let row = state.visibleRows.first(where: { $0.row == state.cursor.row }) else { return nil }
        return DictationSpacing.character(atColumn: state.cursor.col - 1, text: row.text, cellWidths: row.cellWidths)
    }
    @objc private func background() {
        guard !asleep else { return }
        asleep = true
        stopSetupAnimationTimer()
        resumeDeadline = nil
        wasLiveAtBackground = connected || reconnecting
        recoveryTask?.cancel(); recoveryTask = nil
    }
    @objc private func foreground() {
        asleep = false
        if setupTUIActive {
            refreshSetupTUIStatus()
            startSetupAnimationTimerIfNeeded()
        }
        guard wasLiveAtBackground, !stopped else { return }
        wasLiveAtBackground = false
        if connected && transport?.isActive == true {
            resumeDeadline = .now.advanced(by: .seconds(65))
            return
        }
        startWakeRecovery()
    }
    private func startWakeRecovery() {
        resumeDeadline = nil
        wakeHost = host?.id
        reconnecting = true
        status = ""
        scheduleRecovery()
    }
    private func scheduleRecovery() {
        guard reconnecting, !asleep, !stopped, worker == nil, recoveryTask == nil, fingerprint == nil else { return }
        guard recoveryAttempts < 3 else {
            reconnecting = false
            status = "Disconnected — Return to reconnect"
            if !setupTUIActive {
                view.feed(text: TerminalInlineMessage.disconnected(hostLabel: host?.name ?? "host"))
            }
            return
        }
        let delay = [1, 2, 4][recoveryAttempts]
        recoveryTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard let self, !asleep, !stopped, reconnecting else { return }
            recoveryTask = nil; recoveryAttempts += 1
            connect()
        }
    }
    func trust(_ accepted: Bool) {
        guard let key = pendingKey, let trustHost = pendingTrustHost ?? host else { return }
        pendingKey = nil; pendingTrustHost = nil; fingerprint = nil
        guard accepted else { stop(); status = "Host key declined · Reconnect"; return }
        let account = "trust/" + trustHost.id
        do {
            // A second tile may have pinned this host while the dialog was open.
            if let saved = Vault.read(account), saved != Data(key.utf8) { throw TrustError.changed }
            try Vault.save(Data(key.utf8), account)
            status = "Connecting…"
            if worker == nil { connect() } else { retryAfterWorker = true }
        } catch { status = error.localizedDescription }
    }
    private func authentication(_ host: Host, passwordOnly: Bool) throws -> SSHAuthenticationMethod {
        if !passwordOnly, let data = Vault.read("key/" + host.id) {
            let key = try data.count == 32 ? Curve25519.Signing.PrivateKey(rawRepresentation: data) : Curve25519.Signing.PrivateKey(sshEd25519: data)
            return .ed25519(username: host.username, privateKey: key)
        }
        if let data = Vault.read("password/" + host.id), let password = String(data: data, encoding: .utf8) {
            return .passwordBased(username: host.username, password: password)
        }
        throw NSError(domain: "SSH", code: 1, userInfo: [NSLocalizedDescriptionKey: "Add a credential in Settings / Hosts"])
    }
    private var showedFirstRunHint = false
    /// Leader shown by the hostless demo shell; the session is created before the tile knows the user's leader.
    private var leaderGlyph = WMLeader.option.glyph
    /// Re-draw the hostless banner once with the configured leader, before anything was typed.
    func localBanner(leader: WMLeader) {
        guard demo, !showedFirstRunHint, line.isEmpty, leader.glyph != leaderGlyph else { leaderGlyph = leader.glyph; return }
        showedFirstRunHint = true
        leaderGlyph = leader.glyph
        view.feed(text: DemoShell.clear + DemoShell.banner(leader: leaderGlyph))
    }
    /// The hint's 24-bit colour is baked into the cells, so a theme switch re-draws it while nothing was typed yet (R22b C6).
    private var hintColor: UIColor?
    func firstRunHint(leader: WMLeader, color: UIColor) {
        guard !showedFirstRunHint else { return }
        showedFirstRunHint = true
        leaderGlyph = leader.glyph
        drawFirstRunHint(color: color)
    }
    func rethemeFirstRunHint(color: UIColor) {
        guard demo, line.isEmpty, let shown = hintColor, !shown.isEqual(color) else { return }
        drawFirstRunHint(color: color)
    }
    private func drawFirstRunHint(color: UIColor) {
        hintColor = color
        // The banner carries its own "No SSH host yet" line in standard ANSI colours now.
        view.feed(text: "\u{1b}[2J\u{1b}[H" + DemoShell.banner(leader: leaderGlyph))
    }
    static func hintLine(color: UIColor) -> String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        let rgb = [r,g,b].map { String(Int(($0 * 255).rounded())) }.joined(separator: ";")
        return "\u{1b}[38;2;\(rgb)mNo SSH host yet. This is the local OPad shell.\u{1b}[0m"
    }
    func showMissingHostForTUI(name: String, leader: WMLeader = .option, color: UIColor) {
        demo = false
        stopped = true
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        let rgb = [r,g,b].map { String(Int(($0 * 255).rounded())) }.joined(separator: ";")
        view.feed(text: "\u{1b}[2J\u{1b}[H\u{1b}[38;2;\(rgb)m\(Self.missingHostLine(name: name, leader: leader))\u{1b}[0m\r\n")
        tuiExitFooter = "Exited with status 1 · No SSH host configured"
    }
    static func missingHostLine(name: String, leader: WMLeader = .option) -> String {
        "No SSH host configured to run \(name). Add one in Settings / Hosts (\(leader.glyph) ,)."
    }
    func finishTUI(exitCode: Int, elapsedSeconds: TimeInterval) {
        switch TUIExitDisposition.evaluate(exitCode: exitCode, elapsedSeconds: elapsedSeconds) {
        case .autoClose:
            stopped = true
            tuiExitFooter = nil
            onAutoClose?()
        case let .keepOpenWithError(code):
            stopped = true
            status = ""
            tuiExitFooter = "Exited with status \(code)"
        }
    }
    private func runTUIExec(
        command: String,
        ssh: SSHClient,
        transport channel: Channel,
        requestedGrid: GridSize
    ) async throws -> (exitCode: Int, elapsed: TimeInterval) {
        let sshHandler = try await channel.pipeline.handler(type: NIOSSHHandler.self).get()
        let (events, continuation) = AsyncStream<TUIPTYChannelHandler.Event>.makeStream()
        let child = try await ssh.eventLoop.flatSubmit {
            let promise = ssh.eventLoop.makePromise(of: Channel.self)
            sshHandler.createChannel(promise) { child, _ in
                child.pipeline.addHandler(TUIPTYChannelHandler { event in
                    continuation.yield(event)
                    if case .closed = event { continuation.finish() }
                })
            }
            return promise.futureResult
        }.get()
        defer { Task { try? await child.close() } }

        let pty = SSHChannelRequestEvent.PseudoTerminalRequest(
            wantReply: true,
            term: "xterm-256color",
            terminalCharacterWidth: requestedGrid.columns,
            terminalRowHeight: requestedGrid.rows,
            terminalPixelWidth: 0,
            terminalPixelHeight: 0,
            terminalModes: .init([:])
        )
        try await child.triggerUserOutboundEvent(pty)
        let exec = SSHChannelRequestEvent.ExecRequest(
            command: TUICommandBuilder.loginExecCommand(for: command),
            wantReply: true
        )
        try await child.triggerUserOutboundEvent(exec)

        let startedAt = ContinuousClock.now
        self.didInitialThemeSync = false
        self.sshClient = ssh
        self.status = ""
        self.tuiExitFooter = nil
        self.connected = true
        let (stream, pipe) = AsyncStream<Input>.makeStream()
        self.outbound = pipe
        self.lastSentGrid = requestedGrid
        self.scheduleResize()

        let writes = Task {
            do {
                for await item in stream {
                    try Task.checkCancellation()
                    switch item {
                    case let .bytes(bytes):
                        let payload = SSHChannelData(type: .channel, data: .byteBuffer(ByteBuffer(bytes: bytes)))
                        try await child.writeAndFlush(payload)
                    case let .resize(cols, rows):
                        let resize = SSHChannelRequestEvent.WindowChangeRequest(
                            terminalCharacterWidth: cols,
                            terminalRowHeight: rows,
                            terminalPixelWidth: 0,
                            terminalPixelHeight: 0
                        )
                        try await child.triggerUserOutboundEvent(resize)
                    }
                }
            } catch { try? await child.close() }
        }
        defer { pipe.finish(); writes.cancel() }

        self.recoveryAttempts = 0
        self.reconnecting = false
        var exitCode = 0
        var streamError: Error?
        for await event in events {
            try Task.checkCancellation()
            switch event {
            case let .data(bytes):
                self.resumeDeadline = nil
                if self.setupOSCScanner.feed(bytes) {
                    self.onStartLiveSSHSetupTUI?()
                }
                if !self.setupTUIActive {
                    self.view.feed(byteArray: bytes[...])
                }
            case let .exit(code):
                exitCode = code
            case let .closed(err):
                streamError = err
            }
        }
        if let streamError, exitCode == 0 {
            throw streamError
        }
        let duration = startedAt.duration(to: .now)
        let elapsed = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        return (exitCode, elapsed)
    }

    /// Connects this terminal directly to OPad's in-process TinyEMU (`riscv64`) Linux VM over `virtio-console`.
    /// Zero SSH overhead, 100% Guided Access & airplane-mode compatible.
    func connectLocalLinux(
        profile: String = OnDeviceLinux.defaultProfile,
        controller: OnDeviceLinuxController,
        documents: URL,
        hosts: [Host] = [],
        customBundle: OnDeviceLinuxImageManager.ResolvedBundle? = nil,
        hostForward: (hostPort: UInt16, guestPort: UInt16)? = nil
    ) {
        stop()
        localLinuxController = controller
        localLinuxProfile = profile
        demo = false
        stopped = false
        title = "~"
        footerNote = ""
        let imgManager = OnDeviceLinuxImageManager(documents: documents)
        if customBundle == nil && imgManager.needsUnpack(profile: profile) {
            status = "Unpacking Linux bundle…"
            view.feed(text: "\u{1b}[2J\u{1b}[H\u{1b}[36mOPad On-Device Linux\u{1b}[0m — unpacking Arch Linux riscv64 + Codex bundle (first run only)…\r\n")
            let profileDir = imgManager.profileDirectory(profile)
            Task.detached(priority: .userInitiated) { [weak self] in
                do {
                    let unpacked = try imgManager.installBundle(from: profileDir, profile: profile, verifyChecksums: true)
                    await MainActor.run { [weak self] in
                        guard let self, !self.stopped else { return }
                        self.connectLocalLinux(
                            profile: profile,
                            controller: controller,
                            documents: documents,
                            hosts: hosts,
                            customBundle: unpacked,
                            hostForward: hostForward
                        )
                    }
                } catch {
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        self.connected = false
                        self.localLinuxProfile = nil
                        self.status = error.localizedDescription
                        self.view.feed(text: "\u{1b}[31mUnpack failed:\u{1b}[0m \(error.localizedDescription)\r\n")
                    }
                }
            }
            return
        }
        localLinuxDocuments = documents
        localLinuxCustomBundle = customBundle
        status = ""
        view.feed(text: "\u{1b}[2J\u{1b}[H")
        do {
            let sid = try controller.openTerminalSession(
                profile: profile,
                documents: documents,
                cols: max(40, grid.columns),
                rows: max(12, grid.rows),
                hosts: hosts,
                customBundle: customBundle,
                onStdout: { [weak self] bytes in
                    guard let self, !self.setupTUIActive else { return }
                    let scanned = self.codexOSCScanner.feed(bytes)
                    if !scanned.filteredBytes.isEmpty {
                        self.onLocalLinuxOutput?(scanned.filteredBytes)
                        self.enqueueRemoteOutput(scanned.filteredBytes)
                    }
                    if let req = scanned.requests.last {
                        self.flushCoalescedRemoteOutput()
                        self.inlineCodexRequest = req
                        self.startInlineCodexTUI(request: req)
                    }
                },
                onExit: { [weak self] code, err in
                    guard let self else { return }
                    self.flushCoalescedRemoteOutput()
                    self.codexTUIBridge?.stop()
                    self.codexTUIBridge = nil
                    self.codexTUIActive = false
                    self.inlineCodexRequest = nil
                    self.codexOSCScanner.reset()
                    self.connected = false
                    self.localLinuxProfile = nil
                    self.localLinuxSessionID = nil
                    self.status = err ?? ""
                    if !self.setupTUIActive {
                        self.view.feed(text: "\r\n[process exited]\r\n")
                    }
                }
            )
            localLinuxSessionID = sid
            connected = true
            status = ""
        } catch {
            connected = false
            localLinuxProfile = nil
            status = error.localizedDescription
            view.feed(text: "\u{1b}[33mLocal Linux:\u{1b}[0m \(error.localizedDescription)\r\n")
        }
    }

    private func currentCodexTerminalDimensions() -> (cols: Int, rows: Int) {
        if let dims = view.terminalInputStateSnapshot()?.dimensions, dims.cols > 0, dims.rows > 0 {
            return (max(40, dims.cols), max(12, dims.rows))
        }
        return (max(40, grid.columns), max(12, grid.rows))
    }

    /// Launches the native ARM64 Swift ANSI Codex TUI directly inside this `TerminalView`
    /// for standalone App Grid → Codex tiles (`TileKind.codex`).
    func startStandaloneCodexTUI(
        controller: OnDeviceLinuxController,
        documents: URL,
        profile: String = OnDeviceLinux.defaultProfile,
        workingDirectory: String = CodexInlineRequest.defaultWorkingDirectory,
        initialPrompt: String? = nil,
        initialModel: String? = nil,
        palette: OmarchyPalette? = nil,
        customBundle: OnDeviceLinuxImageManager.ResolvedBundle? = nil
    ) {
        codexTUIBridge?.stop()
        codexTUIBridge = nil
        demo = false
        stopped = false
        connected = true
        title = "Codex"
        localLinuxController = controller
        localLinuxDocuments = documents
        localLinuxCustomBundle = customBundle
        if let palette { codexTUIPalette = palette }

        let dims = currentCodexTerminalDimensions()
        let bridge = CodexTUIBridge(
            linux: controller,
            documents: documents,
            profile: profile,
            workingDirectory: workingDirectory,
            initialPrompt: initialPrompt,
            initialModel: initialModel,
            cols: dims.cols,
            rows: dims.rows,
            palette: codexTUIPalette,
            hostsProvider: { [weak self] in self?.knownHosts?() ?? [] },
            customBundle: customBundle,
            extraConfigOverrides: codexExtraConfigOverrides,
            skipAuthCheck: codexSkipAuthCheck,
            splitLivePane: true,
            feedANSI: { [weak self] ansi in
                self?.view.feed(text: ansi)
            },
            feedLiveANSI: { [weak self] ansi in
                self?.codexLiveView.feed(text: ansi)
            },
            onLivePaneRowsChanged: { [weak self] rows in
                self?.codexLivePaneRows = rows
            },
            onScrollTranscriptToBottom: { [weak self] in
                self?.view.scroll(toPosition: 1.0)
            },
            onOpenURL: { [weak self] url in
                self?.onOpenCodexURL?(url)
            },
            onNotification: { [weak self] event in
                self?.onCodexNotification?(event)
            },
            onLongScreenshot: { [weak self] in
                self?.onCodexLongScreenshot?()
            },
            onExit: { [weak self] in
                guard let self else { return }
                self.codexTUIBridge = nil
                self.codexTUIActive = false
                self.codexLivePaneRows = 0
                self.onStandaloneCodexExit?()
            }
        )
        bridge.onANSIOutputForTests = onCodexANSIOutputForTests
        codexTUIBridge = bridge
        codexTUIActive = true
        bridge.start(clearScreen: true)
    }

    /// Launches the native ARM64 Swift ANSI Codex TUI inline inside an active local-Linux bash terminal
    /// when `_opad_codex_inline` emits `OSC 1337;OPadCodex=`.
    private func startInlineCodexTUI(request: CodexInlineRequest) {
        guard let controller = localLinuxController, let documents = localLinuxDocuments else { return }
        codexTUIBridge?.stop()
        codexTUIBridge = nil

        let dims = currentCodexTerminalDimensions()
        let bridge = CodexTUIBridge(
            linux: controller,
            documents: documents,
            profile: localLinuxProfile ?? OnDeviceLinux.defaultProfile,
            workingDirectory: request.cwd,
            initialPrompt: request.prompt,
            initialModel: request.model,
            cols: dims.cols,
            rows: dims.rows,
            palette: codexTUIPalette,
            hostsProvider: { [weak self] in self?.knownHosts?() ?? [] },
            customBundle: localLinuxCustomBundle,
            extraConfigOverrides: codexExtraConfigOverrides,
            skipAuthCheck: codexSkipAuthCheck,
            splitLivePane: true,
            feedANSI: { [weak self] ansi in
                self?.view.feed(text: ansi)
            },
            feedLiveANSI: { [weak self] ansi in
                self?.codexLiveView.feed(text: ansi)
            },
            onLivePaneRowsChanged: { [weak self] rows in
                self?.codexLivePaneRows = rows
            },
            onScrollTranscriptToBottom: { [weak self] in
                self?.view.scroll(toPosition: 1.0)
            },
            onOpenURL: { [weak self] url in
                self?.onOpenCodexURL?(url)
            },
            onNotification: { [weak self] event in
                self?.onCodexNotification?(event)
            },
            onLongScreenshot: { [weak self] in
                self?.onCodexLongScreenshot?()
            },
            onExit: { [weak self] in
                self?.finishInlineCodexReturnToShell()
            }
        )
        bridge.onANSIOutputForTests = onCodexANSIOutputForTests
        codexTUIBridge = bridge
        codexTUIActive = true
        bridge.start(clearScreen: true)
    }

    /// Exits the terminal-inline native Codex TUI, erases its live composer cleanly (preserving scrollback),
    /// wakes the waiting guest shell (`IFS= read -r`), and restores SwiftTerm focus immediately.
    func exitInlineCodex() {
        if let bridge = codexTUIBridge {
            bridge.exitCleanly()
            return
        }
        finishInlineCodexReturnToShell()
    }

    private func finishInlineCodexReturnToShell() {
        codexTUIBridge?.stop()
        codexTUIBridge = nil
        codexTUIActive = false
        codexLivePaneRows = 0
        guard inlineCodexRequest != nil else { return }
        inlineCodexRequest = nil
        if let sid = localLinuxSessionID, let controller = localLinuxController {
            controller.writeSessionInput(sid, bytes: [0x0A])
        }
        onInlineCodexExited?()
    }

    func rethemeCodexTUIIfActive(theme: Theme) {
        codexTUIPalette = theme.palette
        if hasCodexLiveView {
            theme.apply(to: codexLiveView)
        }
        codexTUIBridge?.updateTheme(palette: theme.palette)
    }

    func connect() { connect(passwordOnly: false) }
    private func connect(passwordOnly: Bool) {
        guard let host, fingerprint == nil else { return }
        if worker != nil {
            if status.localizedCaseInsensitiveContains("reconnect") { retryAfterWorker = true }
            return
        }
        // The local demo banner must not linger above a live remote prompt.
        if demo { view.feed(text: "\u{1b}[2J\u{1b}[H") }
        stopped = false; demo = false; disconnectedLine = ""
        if !reconnecting {
            status = "Connecting…"
            if !setupTUIActive {
                view.feed(text: TerminalInlineMessage.connecting(hostLabel: "\(host.username)@\(host.hostname)"))
            }
        }
        let token = UUID()
        generation = token
        worker = Task { [self] in
            var tryPassword = false
            var activeJump: ProxyJumpChain?
            var activeTailscale: TailscaleLoopbackForwarder?
            do {
                let auth = try authentication(host, passwordOnly: passwordOnly)
                let makeTrust: @MainActor (Host) -> TrustCheck = { targetHost in
                    TrustCheck(host: targetHost) { [weak self] key, hash in
                        guard let self, generation == token, !stopped else { return }
                        pendingKey = key; pendingTrustHost = targetHost; fingerprint = hash; status = "Verify the SSH host key"
                    }
                }
                let validator = makeTrust(host)
                let lifecycle = SocketLifecycle { [weak self] channel in
                    guard let self, generation == token, !stopped, worker != nil else { channel.close(promise: nil); return }
                    transport = channel
                }
                var connectHost = host.hostname
                var connectPort = host.port ?? 22
                let jumpHops = host.proxyJump.map {
                    SSHProxyJumpHop.parse($0, knownHosts: knownHosts?() ?? [], defaultUser: host.username)
                } ?? []
                if !jumpHops.isEmpty {
                    let chain = try await ProxyJumpChain.open(
                        hops: jumpHops,
                        targetHost: host.hostname,
                        targetPort: host.port ?? 22,
                        authenticate: { hopHost in
                            if let hopAuth = try? self.authentication(hopHost, passwordOnly: passwordOnly) {
                                return hopAuth
                            }
                            return auth
                        },
                        trustCheck: makeTrust,
                        preflight: { preHost, prePort in
                            try await SSHPreflight.connect(host: preHost, port: prePort) {
                                guard self.generation == token, !self.stopped else { return }
                                self.status = SSHConnectionFailure.waitingHint
                            }
                        }
                    )
                    activeJump = chain
                    jumpChain = chain
                    connectHost = chain.localHost
                    connectPort = chain.localPort
                } else if let route = tailscaleRoute?(host), case .viaTailscale = route, let openForward = openTailscaleForward {
                    footerNote = "Waiting for sign-in"
                    let forward = try await openForward(host)
                    activeTailscale = forward
                    tailscaleForward = forward
                    footerNote = ""
                    connectHost = forward.localHost
                    connectPort = forward.localPort
                } else {
                    try await SSHPreflight.connect(host: host.hostname, port: host.port ?? 22) {
                        guard generation == token, !stopped else { return }
                        status = SSHConnectionFailure.waitingHint
                        if !setupTUIActive {
                            view.feed(text: TerminalInlineMessage.waiting(hint: SSHConnectionFailure.waitingHint))
                        }
                    }
                }
                try Task.checkCancellation()
                let ssh = try await SSHClient.connect(host: connectHost, port: connectPort,
                                                      authenticationMethod: auth, hostKeyValidator: .custom(validator), reconnect: .never,
                                                      group: .singleton, channelHandlers: [lifecycle], connectTimeout: .seconds(20))
                lifecycle.authenticated(on: ssh.eventLoop)
                try Task.checkCancellation()
                guard let channel = transport else { try? await ssh.close(); throw CancellationError() }
                let requestedGrid = grid
                if let tuiCommand {
                    self.view.feed(text: "\u{1b}[2J\u{1b}[H")
                    let outcome = try await runTUIExec(command: tuiCommand, ssh: ssh, transport: channel, requestedGrid: requestedGrid)
                    if generation == token && !stopped {
                        self.finishTUI(exitCode: outcome.exitCode, elapsedSeconds: outcome.elapsed)
                    }
                } else {
                try await ssh.withPTY(.init(wantReply: true, term: "xterm-256color", terminalCharacterWidth: requestedGrid.columns, terminalRowHeight: requestedGrid.rows,
                                            terminalPixelWidth: 0, terminalPixelHeight: 0, terminalModes: .init([:]))) { output, input in
                    try Task.checkCancellation()
                    self.didInitialThemeSync = false; self.sshClient = ssh; self.status = ""; self.footerNote = ""; self.connected = true
                    self.predictiveEcho.reset()
                    self.predictiveEcho.onErase = { [weak self] seq in self?.view.feed(text: seq) }
                    self.predictiveEcho.isEnabled = (host.predictiveEcho == true) || UserDefaults.standard.bool(forKey: "terminal.predictiveEcho")
                    if UserDefaults.standard.bool(forKey: "terminal.cleanupUploads") { Task { await RemoteFiles.cleanup(via: ssh, host: host.id) } }
                    let (stream, pipe) = AsyncStream<Input>.makeStream()
                    self.outbound = pipe
                    self.lastSentGrid = requestedGrid
                    self.scheduleResize()
                    let writes = Task {
                        do {
                            for await item in stream {
                                try Task.checkCancellation()
                                switch item {
                                case let .bytes(bytes): try await input.write(.init(bytes: bytes))
                                case let .resize(cols, rows): try await input.changeSize(cols: cols, rows: rows, pixelWidth: 0, pixelHeight: 0)
                                }
                            }
                        } catch { try? await channel.close() }
                    }
                    defer { pipe.finish(); writes.cancel() }
                    if let command = host.effectiveAttachCommand {
                        self.checkingAutoTmux = (host.attachCommand?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false) && (host.autoTmux == true)
                        pipe.yield(.bytes(Array((command + "\n").utf8)))
                    } else {
                        self.checkingAutoTmux = false
                    }
                    if self.wakeHost == host.id && !self.wakeInput.isEmpty { pipe.yield(.bytes(Array(self.wakeInput))) }
                    self.wakeInput.removeAll(); self.wakeHost = nil
                    self.recoveryAttempts = 0; self.reconnecting = false
                    for try await part in output {
                        try Task.checkCancellation()
                        switch part {
                        case let .stdout(buffer), let .stderr(buffer):
                            self.resumeDeadline = nil
                            let chunk = Array(buffer.readableBytesView)
                            for note in self.notificationScanner.feed(chunk) {
                                self.onNotification?(note)
                            }
                            if self.setupOSCScanner.feed(chunk) {
                                self.onStartLiveSSHSetupTUI?()
                            }
                            if self.checkingAutoTmux {
                                let text = String(decoding: chunk, as: UTF8.self).lowercased()
                                if text.contains("tmux") && (text.contains("not found") || text.contains("no such file")) {
                                    self.checkingAutoTmux = false
                                    self.footerNote = "tmux unavailable — plain shell"
                                }
                            }
                            if !self.setupTUIActive {
                                self.enqueueRemoteOutput(chunk)
                            }
                        }
                    }
                }
                flushCoalescedRemoteOutput()
                if generation == token && !asleep && !reconnecting && !recoverLateDisconnect() {
                    status = "Disconnected — Return to reconnect"
                    disconnectedLine = ""
                    if !setupTUIActive {
                        view.feed(text: TerminalInlineMessage.disconnected(hostLabel: host.name))
                    }
                }
                }
            } catch {
                if !passwordOnly, let authError = error as? SSHClientError,
                   authError == .unsupportedPrivateKeyAuthentication || authError == .allAuthenticationOptionsFailed,
                   Vault.read("key/" + host.id) != nil, Vault.read("password/" + host.id) != nil {
                    tryPassword = true
                }
                if generation == token && !stopped && !asleep && !reconnecting && fingerprint == nil && !retryAfterWorker && !tryPassword && !recoverLateDisconnect() {
                    let reason = SSHConnectionFailure.message(error, host: host.hostname) ?? error.localizedDescription
                    status = connected ? "Disconnected — Return to reconnect" : reason + " · Reconnect"
                    disconnectedLine = ""
                    if !setupTUIActive {
                        let inline = connected
                            ? TerminalInlineMessage.disconnected(hostLabel: host.name)
                            : TerminalInlineMessage.error(hostLabel: host.name, message: reason)
                        view.feed(text: inline)
                    }
                }
            }
            if let activeJump { await activeJump.close() }
            if let activeTailscale {
                if let release = releaseTailscaleForward {
                    await release(activeTailscale)
                } else {
                    await activeTailscale.close()
                }
            }
            if generation == token { try? await transport?.close() }
            if generation == token {
                pendingResize?.cancel(); pendingResize = nil; lastSentGrid = nil
                predictiveEcho.reset(); jumpChain = nil; tailscaleForward = nil; checkingAutoTmux = false
                worker = nil; sshClient = nil; uploadProgress = nil; disconnected?(); connected = false; transport = nil; outbound?.finish(); outbound = nil
                if !stopped && (retryAfterWorker || tryPassword) {
                    retryAfterWorker = false; connect(passwordOnly: tryPassword)
                } else { scheduleRecovery() }
            }
        }
    }
    private func recoverLateDisconnect() -> Bool {
        guard connected, transport?.isActive != true, let resumeDeadline, .now < resumeDeadline else { return false }
        startWakeRecovery()
        return true
    }
    func stop() {
        sshClient = nil; uploadProgress = nil; disconnected?()
        pendingResize?.cancel(); pendingResize = nil; lastSentGrid = nil
        resumeDeadline = nil
        generation = UUID()
        recoveryTask?.cancel(); recoveryTask = nil; recoveryAttempts = 0; reconnecting = false
        wakeInput.removeAll(); wakeHost = nil
        pendingKey = nil; pendingTrustHost = nil; fingerprint = nil
        if setupTUIActive {
            SetupTUI.markCompleted()
            cancelSetupAutoWalk()
            stopSetupAnimationTimer()
            stopPairingServer()
            setupTUIActive = false
            setupTriggerBusy = false
            setupPendingHost = nil
        }
        codexTUIBridge?.stop(); codexTUIBridge = nil; codexTUIActive = false
        footerNote = ""; checkingAutoTmux = false; predictiveEcho.reset(); slashTracker.reset(); setupOSCScanner.reset(); setupTUIReturnsToSSH = false; inlineCodexRequest = nil; codexOSCScanner.reset()
        if localLinuxProfile != nil {
            if let sid = localLinuxSessionID {
                localLinuxController?.closeSession(sid)
            }
            localLinuxSessionID = nil
            localLinuxController = nil
            localLinuxProfile = nil
        }
        stopped = true; wasLiveAtBackground = false; retryAfterWorker = false; connected = false
        outbound?.finish(); outbound = nil; worker?.cancel(); worker = nil
        if let jump = jumpChain { Task { await jump.close() }; jumpChain = nil }
        if let forward = tailscaleForward {
            let release = releaseTailscaleForward
            Task {
                if let release { await release(forward) } else { await forward.close() }
            }
            tailscaleForward = nil
        }
        if let transport { Task { try? await transport.close() }; self.transport = nil }
    }
    // MARK: - Interactive ANSI Setup TUI

    func startSetupTUI(wm: WindowManager, pendingHost: Host? = nil, preserveLiveSSH: Bool = false, autoStarted: Bool = false) {
        if autoStarted {
            SetupTUI.markCompleted()
        }
        setupWM = wm
        setupPendingHost = preserveLiveSSH ? nil : pendingHost
        setupTUIReturnsToSSH = preserveLiveSSH && outbound != nil && connected
        setupTUIActive = true
        setupTriggerBusy = false
        slashTracker.reset()
        if !setupTUIReturnsToSSH {
            demo = true
            hintColor = nil
            line = ""
        }
        let leaderText = wm.leader == .option ? "⌥ Option" : wm.leader.glyph
        setupTUIState = SetupTUIState(
            status: SetupTUIPermissions.snapshot(wm: wm),
            themeName: wm.theme.name,
            leaderLabel: leaderText,
            shaderPalette: SetupShaderPalette(palette: wm.theme.palette)
        )
        renderSetupTUI()
        startSetupAnimationTimerIfNeeded()
        if ProcessInfo.processInfo.environment["OPAD_PREVIEW_LOCAL_LINUX"] == "1" {
            wm.panel = LocalLinuxCompanion.panelName
        } else if let rawGuide = ProcessInfo.processInfo.environment["OPAD_PREVIEW_SETUP_GUIDE"],
           let guide = SetupSettingsGuide(rawValue: rawGuide) {
            wm.panel = guide.panelName
        } else if !setupTUIReturnsToSSH {
            startSetupPermissionAutoWalkIfNeeded(wm: wm)
        }
    }

    func exitSetupTUI(connectHost: Host? = nil, thenRun command: String? = nil) {
        guard setupTUIActive else { return }
        cancelSetupAutoWalk()
        stopSetupAnimationTimer()
        stopPairingServer()
        setupTUIActive = false
        setupTriggerBusy = false
        let returnToSSH = setupTUIReturnsToSSH
        setupTUIReturnsToSSH = false
        let targetHost = connectHost ?? setupPendingHost
        setupPendingHost = nil
        slashTracker.reset()
        SetupTUI.markCompleted()
        view.feed(text: SetupTUI.showCursor + SetupTUI.clearHome)
        if command == nil {
            setupWM?.notifications.post(
                title: "Setup TUI closed",
                body: "Reopen anytime: /setup or Super + Space -> Setup",
                kind: .info
            )
        }
        if returnToSSH, let outbound, connected, connectHost == nil {
            if let command, !command.isEmpty {
                outbound.yield(.bytes(Array((command + "\r").utf8)))
            } else {
                // Seamlessly resume the live SSH session and redraw the remote prompt cleanly.
                outbound.yield(.bytes([0x0C]))
            }
        } else if let command, !command.isEmpty {
            demo = true
            line = ""
            view.feed(text: DemoShell.prompt + command)
            demoEnter(command)
        } else if let targetHost {
            host = targetHost
            connect()
        } else {
            demo = true
            line = ""
            view.feed(text: DemoShell.banner(leader: leaderGlyph))
        }
    }

    func rerenderSetupTUIIfActive(theme: Theme) {
        guard setupTUIActive else { return }
        let previousTheme = setupTUIState.themeName
        setupTUIState.themeName = theme.name
        setupTUIState.shaderPalette = SetupShaderPalette(palette: theme.palette)
        if let wm = setupWM {
            let prev = setupTUIState.status
            let next = SetupTUIPermissions.snapshot(wm: wm)
            setupTUIState.autoAdvance(from: prev, to: next)
            setupTUIState.syncProgress(from: prev.grantedPermissionsCount, animated: StockMotion.enabled)
        }
        if !previousTheme.isEmpty && previousTheme != theme.name {
            let themeLog = "Theme -> \(theme.name)"
            if setupTUIState.activityLog.last != themeLog {
                setupTUIState.log(themeLog)
            }
        }
        renderSetupTUI()
    }

    @objc private func setupTUISystemStateChanged() {
        guard setupTUIActive else { return }
        refreshSetupTUIStatus()
    }

    private func refreshSetupTUIStatus() {
        guard setupTUIActive, let wm = setupWM else { return }
        let prev = setupTUIState.status
        let next = SetupTUIPermissions.snapshot(wm: wm)
        setupTUIState.autoAdvance(from: prev, to: next)
        setupTUIState.syncProgress(from: prev.grantedPermissionsCount, animated: StockMotion.enabled)
        setupTUIState.themeName = wm.theme.name
        setupTUIState.shaderPalette = SetupShaderPalette(palette: wm.theme.palette)
        renderSetupTUI()
    }


    /// Leading-edge + 16 ms / 64 KiB frame-paced output coalescer: keeps interactive single-keystroke echo
    /// at <1 ms latency while preventing `cat`/build floods from saturating `@MainActor` with tiny redraws.
    private static func containsSyncUpdateEnd(_ bytes: [UInt8]) -> Bool {
        let needle = syncUpdateEndSeq
        guard bytes.count >= needle.count else { return false }
        let lastStart = bytes.count - needle.count
        var i = 0
        while i <= lastStart {
            if bytes[i] == needle[0] {
                var match = true
                for j in 1..<needle.count {
                    if bytes[i + j] != needle[j] { match = false; break }
                }
                if match { return true }
            }
            i += 1
        }
        return false
    }

    private func enqueueRemoteOutput(_ chunk: [UInt8]) {
        guard !chunk.isEmpty else { return }
        let now = CACurrentMediaTime()
        let interval = isLocalLinux ? Self.localLinuxCoalesceInterval : Self.outputCoalesceInterval
        let completesSyncFrame = Self.containsSyncUpdateEnd(chunk)
        if coalescedOutput.isEmpty && (completesSyncFrame || (now - lastOutputFlushAt) >= interval) {
            feedRemoteChunkNow(chunk)
            return
        }
        coalescedOutput.append(contentsOf: chunk)
        let tailLen = min(coalescedOutput.count, chunk.count + Self.syncUpdateEndSeq.count)
        let splitSyncEnd = !completesSyncFrame && tailLen >= Self.syncUpdateEndSeq.count
            && Self.containsSyncUpdateEnd(Array(coalescedOutput.suffix(tailLen)))
        if completesSyncFrame || splitSyncEnd || coalescedOutput.count >= Self.outputCoalesceMaxBytes {
            flushCoalescedRemoteOutput()
            return
        }
        guard coalescedFlushTask == nil else { return }
        let capMs = isLocalLinux ? 4 : 16
        let remainingMs = max(1, Int(((interval - (now - lastOutputFlushAt)) * 1000).rounded(.up)))
        coalescedFlushTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(min(remainingMs, capMs)))
            guard !Task.isCancelled else { return }
            self?.flushCoalescedRemoteOutput()
        }
    }

    private func flushCoalescedRemoteOutput() {
        coalescedFlushTask?.cancel()
        coalescedFlushTask = nil
        guard !coalescedOutput.isEmpty else { return }
        let batch = coalescedOutput
        coalescedOutput.removeAll(keepingCapacity: batch.count <= Self.outputCoalesceMaxBytes)
        if !setupTUIActive {
            feedRemoteChunkNow(batch)
        }
    }

    private func feedRemoteChunkNow(_ bytes: [UInt8]) {
        let feedStart = CACurrentMediaTime()
        lastOutputFlushAt = feedStart
        predictiveEcho.handleRemoteOutput(
            bytes[...],
            feedControl: { seq in self.view.feed(text: seq) },
            feedRaw: { slice in self.view.feed(byteArray: slice) }
        )
        let ms = (CACurrentMediaTime() - feedStart) * 1000
        TermLatency.feeds.append(ms)
        if TermLatency.feeds.count > 60 { TermLatency.feeds.removeFirst() }
    }

    func setSurfaceVisible(_ visible: Bool) {
        guard surfaceVisible != visible else { return }
        surfaceVisible = visible
        if visible {
            startSetupAnimationTimerIfNeeded()
        } else {
            stopSetupAnimationTimer()
        }
    }

    private func startSetupAnimationTimerIfNeeded() {
        guard setupTUIActive, surfaceVisible, !asleep, StockMotion.enabled, NSClassFromString("XCTestCase") == nil else {
            stopSetupAnimationTimer()
            return
        }
        guard setupAnimationTimer == nil else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 0.075, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tickSetupTUIAnimation()
            }
        }
        timer.tolerance = 0.015
        RunLoop.main.add(timer, forMode: .common)
        setupAnimationTimer = timer
    }

    private func stopSetupAnimationTimer() {
        setupAnimationTimer?.invalidate()
        setupAnimationTimer = nil
    }

    private func tickSetupTUIAnimation() {
        guard setupTUIActive, surfaceVisible, !asleep else {
            stopSetupAnimationTimer()
            return
        }
        guard StockMotion.enabled else {
            stopSetupAnimationTimer()
            setupTUIState.syncProgress(animated: false)
            renderSetupTUI()
            return
        }
        guard setupTUIState.advanceAnimation(dt: 0.075, animated: true) else { return }
        let dims = view.terminalInputStateSnapshot()?.dimensions
        let rawCols = (dims?.cols ?? 0) > 0 ? dims!.cols : grid.columns
        let cols = max(rawCols, 56)
        view.feed(text: setupTUIState.renderAnimationPatch(cols: cols))
    }

    private func renderSetupTUI() {
        guard setupTUIActive else { return }
        let dims = view.terminalInputStateSnapshot()?.dimensions
        let rawCols = (dims?.cols ?? 0) > 0 ? dims!.cols : grid.columns
        let rawRows = (dims?.rows ?? 0) > 0 ? dims!.rows : grid.rows
        let cols = max(rawCols, 56)
        let rows = max(rawRows, 24)
        let frame = setupTUIState.render(cols: cols, rows: rows)
        view.feed(text: frame)
    }

    private func cancelSetupAutoWalk() {
        setupAutoWalkCancelled = true
        setupAutoWalkTask?.cancel()
        setupAutoWalkTask = nil
    }

    private func startSetupPermissionAutoWalkIfNeeded(wm: WindowManager) {
        cancelSetupAutoWalk()
        guard SetupPermissionAutoWalk.shouldRun() else { return }
        var runner = SetupPermissionAutoWalk.Runner(status: setupTUIState.status)
        UserDefaults.standard.set(true, forKey: SetupPermissionAutoWalk.completedKey)
        guard !runner.isFinished else { return }
        setupAutoWalkCancelled = false

        setupAutoWalkTask = Task { @MainActor [weak self, weak wm] in
            // Let the user see the OPAD header, living aurora shader, and checklist settle first.
            try? await Task.sleep(for: .milliseconds(SetupPermissionAutoWalk.settleDelayMilliseconds))
            guard let self, let wm, !Task.isCancelled, self.setupTUIActive, !self.setupAutoWalkCancelled else { return }

            while !Task.isCancelled, self.setupTUIActive, !self.setupAutoWalkCancelled {
                let currentStatus = SetupTUIPermissions.snapshot(wm: wm)
                self.setupTUIState.status = currentStatus
                guard let item = runner.nextItem(currentStatus: currentStatus) else { break }

                // Skip opening iPadOS Settings automatically for already-denied items during auto-walk.
                if case .denied = currentStatus.badge(for: item) { continue }

                self.setupTriggerBusy = true
                let previous = self.setupTUIState.status
                self.setupTUIState.selectedIndex = item.rawValue
                self.setupTUIState.probingItem = item
                self.renderSetupTUI()

                var localState = self.setupTUIState
                _ = await SetupTUIPermissions.trigger(item, state: &localState, wm: wm)
                self.setupTriggerBusy = false

                guard self.setupTUIActive else { return }
                localState.probingItem = nil
                localState.animationPhase = self.setupTUIState.animationPhase
                localState.spinnerStep = self.setupTUIState.spinnerStep
                localState.progressSpring = self.setupTUIState.progressSpring
                localState.completionSweep = self.setupTUIState.completionSweep
                self.setupTUIState = localState

                let next = SetupTUIPermissions.snapshot(wm: wm)
                self.setupTUIState.status = next
                self.setupTUIState.syncProgress(from: previous.grantedPermissionsCount, animated: StockMotion.enabled)
                self.setupTUIState.themeName = wm.theme.name
                self.setupTUIState.shaderPalette = SetupShaderPalette(palette: wm.theme.palette)
                self.renderSetupTUI()

                guard !Task.isCancelled, !self.setupAutoWalkCancelled else { break }
                try? await Task.sleep(for: .milliseconds(SetupPermissionAutoWalk.stepPauseMilliseconds))
            }

            guard !Task.isCancelled, self.setupTUIActive, !self.setupAutoWalkCancelled else { return }
            self.setupTUIState.probingItem = nil
            self.setupTUIState.selectedIndex = SetupTUIItem.sshHost.rawValue
            self.setupTUIState.log(SetupPermissionAutoWalk.completionHint)
            self.renderSetupTUI()
            self.setupAutoWalkTask = nil
        }
    }

    private func handleSetupTUITap(row: Int) -> Bool {
        guard setupTUIActive, let idx = setupTUIState.rowIndex(forTerminalRow: row),
              let item = SetupTUIItem(rawValue: idx) else { return false }
        cancelSetupAutoWalk()
        setupTUIState.selectedIndex = idx
        renderSetupTUI()
        activateSetupTUIItem(item)
        return true
    }

    private func handleSetupTUIInput(_ bytes: Data) {
        if setupAutoWalkTask != nil && !setupAutoWalkCancelled && Array(bytes) == [0x1B] && setupTUIState.promptBuffer.isEmpty && setupTUIState.pairing == nil {
            cancelSetupAutoWalk()
            setupTUIState.probingItem = nil
            setupTUIState.log("Permission walk paused — press Enter on any row, or Esc again to exit.")
            renderSetupTUI()
            return
        }
        let action = setupTUIState.handleInput(bytes)
        switch action {
        case .none:
            break
        case .editPrompt, .exit:
            cancelSetupAutoWalk()
        default:
            break
        }
        switch action {
        case .none:
            break
        case .move, .editPrompt:
            renderSetupTUI()
        case .activate(let item):
            cancelSetupAutoWalk()
            activateSetupTUIItem(item)
        case .runCommand(let cmd):
            cancelSetupAutoWalk()
            runSetupTUICommand(cmd)
        case .copyPairingPrompt:
            if let active = setupTUIState.pairing {
                UIPasteboard.general.string = AgentPairing.clipboardText(ip: active.ip, port: active.port, code: active.code)
                setupTUIState.log("Copied to clipboard — paste into your agent on Mac/Linux!")
                renderSetupTUI()
            }
        case .confirmPairing(let resolved):
            confirmAgentPairing(resolved)
        case .rejectPairing:
            renderSetupTUI()
        case .cancelPairing:
            stopPairingServer()
            setupTUIState.log("Pairing cancelled.")
            renderSetupTUI()
        case .exit:
            exitSetupTUI()
        }
    }

    private func startAgentPairing() {
        stopPairingServer()
        let server = AgentPairingServer()
        pairingServer = server
        setupTUIState.pairing = SetupTUIState.PairingViewState(
            ip: server.session.displayIP,
            port: server.session.listenPort,
            code: server.session.code
        )
        server.onPortReady = { [weak self] boundPort in
            guard let self, self.setupTUIActive, self.setupTUIState.pairing != nil else { return }
            if self.setupTUIState.pairing?.port != boundPort {
                self.setupTUIState.pairing?.port = boundPort
                self.renderSetupTUI()
            }
        }
        server.onRequest = { [weak self] resolved in
            guard let self, self.setupTUIActive, self.setupTUIState.pairing != nil else { return }
            self.setupTUIState.pairing?.pending = resolved
            self.setupTUIState.log("Pairing request: \(AgentPairing.acceptPromptSummary(for: resolved)) — Accept? [Y/n]")
            self.renderSetupTUI()
        }
        server.onTimeout = { [weak self] in
            guard let self else { return }
            self.pairingServer = nil
            guard self.setupTUIActive, self.setupTUIState.pairing != nil else { return }
            self.setupTUIState.pairing = nil
            self.setupTUIState.log("Pairing session timed out (5 min) — press Enter on SSH Host to retry.")
            self.renderSetupTUI()
        }
        server.start()
        renderSetupTUI()
    }

    private func confirmAgentPairing(_ resolved: AgentPairing.ResolvedHost) {
        guard let wm = setupWM, let server = pairingServer else {
            stopPairingServer()
            setupTUIState.pairing = nil
            renderSetupTUI()
            return
        }
        do {
            if !resolved.isClipboardOnly {
                let pairedHost = Host(
                    name: resolved.name,
                    hostname: resolved.hostname,
                    username: resolved.username,
                    port: resolved.port == 22 ? nil : resolved.port,
                    viaTailscale: (resolved.viaTailscale && TailscaleBuildSupport.isCompiledIn) ? true : nil
                )
                try server.storeKey(for: pairedHost)
                var hosts = wm.config.hosts ?? []
                hosts.removeAll { $0.id == pairedHost.id }
                hosts.insert(pairedHost, at: 0)
                wm.config.hosts = hosts
            }
            if let clip = resolved.clipboard {
                var clipCfg = wm.config.clipboardSync ?? ClipboardSyncConfig()
                clipCfg.enabled = true
                clipCfg.endpointURL = clip.url
                clipCfg.token = clip.token
                wm.config.clipboardSync = clipCfg
            }
            try wm.saveConfig()
            stopPairingServer()
            setupTUIState.pairing = nil
            setupTUIState.status = SetupTUIPermissions.snapshot(wm: wm)
            let summary = AgentPairing.pairedConfirmationSummary(for: resolved)
            setupTUIState.log(resolved.isClipboardOnly ? summary : "\(summary)! Press ↵ to connect.")
        } catch {
            setupTUIState.log("Could not save pairing: \(error.localizedDescription)")
        }
        renderSetupTUI()
    }

    private func stopPairingServer() {
        pairingServer?.stop()
        pairingServer = nil
    }

    private func runSetupTUICommand(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        switch lower {
        case "done", "exit", "quit", "q", "d":
            exitSetupTUI()
        case "theme":
            if let wm = setupWM, let name = wm.switchToRandomDarkTheme() {
                setupTUIState.themeName = name
                setupTUIState.shaderPalette = SetupShaderPalette(palette: wm.theme.palette)
                setupTUIState.log("Theme -> \(name)")
                renderSetupTUI()
            }
        case "esc":
            if let wm = setupWM {
                wm.graveAsEscape.toggle()
                do { try wm.saveConfig() } catch { wm.notice = "Could not save settings" }
                setupTUIState.status = SetupTUIPermissions.snapshot(wm: wm)
                setupTUIState.log("Backtick ` -> Esc: \(wm.graveAsEscape ? "ON" : "OFF")")
                renderSetupTUI()
            }
        case "clipboard", "clip":
            activateSetupTUIItem(.universalClipboard)
        case "keys", "?":
            setupWM?.run("Keybindings")
            setupTUIState.log("Opened Keybindings")
            renderSetupTUI()
        case "webdav", "mount":
            setupWM?.panel = FileServerMountInfo.panelName
            setupTUIState.log("Opened Share iPad Files (WebDAV) mount guide")
            renderSetupTUI()
        case "settings", "o":
            SetupTUIPermissions.openSystemSettings(state: &setupTUIState)
            renderSetupTUI()
        case "setup", "/setup", "/opad":
            if let wm = setupWM {
                setupTUIState.status = SetupTUIPermissions.snapshot(wm: wm)
                setupTUIState.themeName = wm.theme.name
            }
            setupTUIState.log("Refreshed permissions")
            renderSetupTUI()
        default:
            exitSetupTUI(thenRun: trimmed)
        }
    }

    private func activateSetupTUIItem(_ item: SetupTUIItem) {
        guard !setupTriggerBusy, let wm = setupWM else { return }
        setupTriggerBusy = true
        let previous = setupTUIState.status
        if item.isPermission {
            setupTUIState.probingItem = item
            renderSetupTUI()
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.setupTriggerBusy = false
                if self.setupTUIState.probingItem == item {
                    self.setupTUIState.probingItem = nil
                }
            }
            var localState = self.setupTUIState
            let outcome = await SetupTUIPermissions.trigger(item, state: &localState, wm: wm)
            guard self.setupTUIActive else { return }
            // Preserve live animation counters while merging updated hints/guides from the trigger.
            localState.probingItem = nil
            localState.animationPhase = self.setupTUIState.animationPhase
            localState.spinnerStep = self.setupTUIState.spinnerStep
            localState.progressSpring = self.setupTUIState.progressSpring
            localState.completionSweep = self.setupTUIState.completionSweep
            self.setupTUIState = localState
            switch outcome {
            case .stay:
                let next = SetupTUIPermissions.snapshot(wm: wm)
                self.setupTUIState.autoAdvance(from: previous, to: next)
                self.setupTUIState.syncProgress(from: previous.grantedPermissionsCount, animated: StockMotion.enabled)
                self.setupTUIState.themeName = wm.theme.name
                self.setupTUIState.shaderPalette = SetupShaderPalette(palette: wm.theme.palette)
                self.renderSetupTUI()
            case .connectHost(let host):
                self.exitSetupTUI(connectHost: host)
            case .startPairing:
                self.startAgentPairing()
            case .openGuide(let guide):
                wm.panel = guide.panelName
                self.renderSetupTUI()
            case .openLocalLinux:
                wm.panel = LocalLinuxCompanion.panelName
                self.renderSetupTUI()
            case .openWebDAVMount:
                wm.panel = FileServerMountInfo.panelName
                self.renderSetupTUI()
            case .openThemePicker:
                wm.run("Themes")
                self.renderSetupTUI()
            case .openSettings:
                wm.run("Settings / Hosts")
                self.renderSetupTUI()
            }
        }
    }

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        if TermLatency.keyAt == 0 { TermLatency.key() }
        if setupTUIActive {
            handleSetupTUIInput(Data(data))
            return
        }
        if let codex = codexTUIBridge {
            codex.handleInput(Data(data))
            return
        }
        if reconnecting, wakeHost == host?.id {
            wakeInput.append(contentsOf: data)
            return
        }
        if localLinuxProfile != nil, let sid = localLinuxSessionID, let vm = localLinuxController {
            let inAltScreen = view.terminalInputStateSnapshot()?.isAlternateBuffer ?? false
            if slashTracker.consume(data, inAlternateScreen: inAltScreen) {
                vm.writeSessionInput(sid, bytes: [0x15])
                onStartLiveSSHSetupTUI?()
                return
            }
            vm.writeSessionInput(sid, bytes: Array(data))
            return
        }
        if let outbound {
            let inAltScreen = view.terminalInputStateSnapshot()?.isAlternateBuffer ?? false
            if slashTracker.consume(data, inAlternateScreen: inAltScreen) {
                outbound.yield(.bytes([0x15])) // Ctrl+U clears `/setup` off remote prompt
                onStartLiveSSHSetupTUI?()
                return
            }
            predictiveEcho.isEnabled = (host?.predictiveEcho == true) || UserDefaults.standard.bool(forKey: "terminal.predictiveEcho")
            if predictiveEcho.isEnabled {
                let cursorX = view.terminalStateSnapshot().cursor.col
                predictiveEcho.handleLocalInput(data, cursorX: cursorX, columns: grid.columns) { seq in
                    self.view.feed(text: seq)
                }
            }
            outbound.yield(.bytes(Array(data)))
            return
        }
        if !demo {
            handleDisconnectedInput(data)
            return
        }
        hintColor = nil // typed into: the banner is history now, never re-drawn over
        for c in String(decoding: data, as: UTF8.self) {
            guard demo else { return }
            if pendingSSH != nil { passwordInput(c); continue }
            switch c {
            case "\u{0c}":
                line = ""
                view.feed(text: DemoShell.clear + DemoShell.prompt)
            case "\r", "\n":
                let entered = line; line = ""
                demoEnter(entered)
            case "\u{7f}", "\u{8}": if !line.isEmpty { line.removeLast(); view.feed(text: "\u{8} \u{8}") }
            default: if !c.isNewline && c.asciiValue.map({ $0 >= 32 }) != false { line.append(c); view.feed(text: String(c)) }
            }
        }
    }
    /// Handles inline terminal input after an SSH error or disconnect: Enter reconnects immediately, `/setup` opens
    /// the Setup TUI, and `ssh user@host` dials a different host right inside this terminal.
    private func handleDisconnectedInput(_ data: ArraySlice<UInt8>) {
        guard worker == nil else {
            if data.first == 13 && status.localizedCaseInsensitiveContains("reconnect") { connect() }
            return
        }
        for c in String(decoding: data, as: UTF8.self) {
            switch c {
            case "\u{0c}":
                disconnectedLine = ""
                view.feed(text: "\u{1b}[2J\u{1b}[H" + TerminalInlineMessage.prompt)
            case "\r", "\n":
                let entered = disconnectedLine
                disconnectedLine = ""
                view.feed(text: "\r\n")
                switch TerminalInlineMessage.parseDisconnected(entered) {
                case .reconnect:
                    connect()
                case .setup:
                    onStartSetupTUI?()
                case .ssh(let target):
                    demoEnter("ssh " + target)
                case .clear:
                    view.feed(text: "\u{1b}[2J\u{1b}[H" + TerminalInlineMessage.prompt)
                case .unknown:
                    view.feed(text: "\u{1b}[2mPress Enter to reconnect, or type /setup\u{1b}[0m\r\n" + TerminalInlineMessage.prompt)
                }
            case "\u{7f}", "\u{8}":
                if !disconnectedLine.isEmpty {
                    disconnectedLine.removeLast()
                    view.feed(text: "\u{8} \u{8}")
                }
            default:
                if !c.isNewline && c.asciiValue.map({ $0 >= 32 }) != false {
                    disconnectedLine.append(c)
                    view.feed(text: String(c))
                }
            }
        }
    }

    /// One entered demo-shell line: an onboarding command goes to OPad, `ssh user@host` connects right here, anything
    /// else the demo shell answers itself.
    private func demoEnter(_ entered: String) {
        guard let command = DemoShell.command(entered), let handler = onDemoCommand else {
            view.feed(text: DemoShell.run(entered, leader: leaderGlyph, size: (grid.rows, grid.columns)))
            return
        }
        if command == .setup {
            onStartSetupTUI?()
            return
        }
        if case .ssh(let target) = command {
            if let saved = resolveSSH?(target) {
                host = saved
                connect()
            } else if saveSSH != nil {
                pendingSSH = target; secret = ""
                view.feed(text: DemoShell.sshPasswordPrompt(target))
            } else {
                view.feed(text: DemoShell.run(entered, leader: leaderGlyph, size: (grid.rows, grid.columns)))
            }
            return
        }
        view.feed(text: DemoShell.reply(handler(command)))
    }

    /// The `ssh` password prompt: nothing is echoed; Return saves the host and connects, Ctrl-C or Esc cancels.
    private func passwordInput(_ c: Character) {
        switch c {
        case "\u{03}", "\u{1b}":
            pendingSSH = nil; secret = ""
            view.feed(text: DemoShell.sshCancelled())
        case "\r", "\n":
            guard let target = pendingSSH else { return }
            let password = secret
            pendingSSH = nil; secret = ""
            guard !password.isEmpty, let saveSSH else { view.feed(text: "\r\n" + DemoShell.prompt); return }
            do {
                host = try saveSSH(target, password)
                connect()
            } catch {
                view.feed(text: DemoShell.reply(["Could not save \(target.label): \(error.localizedDescription)"]))
            }
        case "\u{7f}", "\u{8}": if !secret.isEmpty { secret.removeLast() }
        default: if c.asciiValue.map({ $0 >= 32 }) != false { secret.append(c) }
        }
    }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        guard newCols > 0, newRows > 0 else { return }
        let newSize = GridSize(columns: newCols, rows: newRows)
        guard newSize != grid else { return }
        grid = newSize
        if setupTUIActive { renderSetupTUI() }
        codexTUIBridge?.scheduleResize(cols: newCols, rows: newRows)
        if localLinuxProfile != nil, let sid = localLinuxSessionID {
            localLinuxController?.resizeSession(sid, cols: newCols, rows: newRows)
        }
        scheduleResize()
    }

    /// Read-only probe for the control API: what SwiftTerm, the SSH PTY and the on-screen frame each believe.
    var debugGeometry: [String: Any] {
        let d = view.terminalInputStateSnapshot()?.dimensions
        let o = view.getOptimalFrameSize()
        return ["cols": d?.cols ?? -1, "rows": d?.rows ?? -1, "gridCols": grid.columns, "gridRows": grid.rows,
                "sentCols": lastSentGrid?.columns ?? -1, "sentRows": lastSentGrid?.rows ?? -1,
                "frame": "\(view.frame)", "bounds": "\(view.bounds)", "optimal": "\(o)",
                "offsetY": view.contentOffset.y, "fontPt": view.font.pointSize, "scale": view.window?.screen.scale ?? -1, "contentSize": "\(view.contentSize)", "metal": "\(view.layer.sublayers?.map { String(describing: type(of: $0)) } ?? [])", "connected": connected, "hasChannel": outbound != nil].merging(TermLatency.summary) { a, _ in a }.merging(MetalDrawablePin.probe(view)) { a, _ in a }
    }

    func refreshTerminalSize() {
        view.setNeedsLayout()
        view.layoutIfNeeded()
        if let dims = view.terminalInputStateSnapshot()?.dimensions {
            sizeChanged(source: view, newCols: dims.cols, newRows: dims.rows)
        }
    }

    // SwiftTerm reflows locally on every layout pass. Only the SSH window-change
    // waits for the divider or font-size adjustment to settle.
    private func scheduleResize() {
        pendingResize?.cancel()
        pendingResize = nil
        guard let outbound, grid != lastSentGrid else { return }
        let size = grid
        pendingResize = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return }
            guard !Task.isCancelled, let self, grid == size else { return }
            outbound.yield(.resize(size.columns, size.rows))
            lastSentGrid = size
            pendingResize = nil
        }
    }
    func clipboardCopy(source: TerminalView, content: Data) {
        let enabled = UserDefaults.standard.object(forKey: "terminal.allowClipboardWrite") as? Bool ?? true
        guard enabled, content.count <= 1024 * 1024, let text = String(data: content, encoding: .utf8) else { return }
        AppPasteboard.board.string = text
        ClipboardHistoryStore.shared.record(text, source: .osc52)
    }
    func clipboardRead(source: TerminalView) -> Data? { nil }
    func bell(source: TerminalView, style: BellStyle) {
        NotificationCenter.default.post(name: Notification.Name("opad.terminalBell"), object: self)
    }
    func setTerminalTitle(source: TerminalView, title: String) { guard title != self.title else { return }; self.title = title }
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
}
/// Hosts the terminal so the leftover sliver (less than one cell) is split evenly above and below the grid
/// instead of piling up under the last row.
final class TerminalContainerView: UIView {
    override init(frame: CGRect) { super.init(frame: frame); clipsToBounds = true }
    required init?(coder: NSCoder) { fatalError() }
    override func layoutSubviews() {
        super.layoutSubviews()
        guard let terminal = subviews.first(where: { $0 is TerminalView }) as? TerminalView else { return }
        terminal.frame = bounds
        terminal.layoutIfNeeded()
        let optimal = terminal.getOptimalFrameSize()
        let spareH = bounds.height - optimal.height, spareW = bounds.width - optimal.width
        let scale = window?.screen.scale ?? UIScreen.main.scale
        func half(_ v: CGFloat) -> CGFloat { (0.5...80).contains(v) ? (v / 2 * scale).rounded(.down) / scale : 0 }
        let top = optimal.height > 0 ? half(spareH) : 0
        let left = optimal.width > 0 ? half(spareW) : 0
        guard optimal.width > 0, optimal.height > 0 else { return }
        // Size the grid to exactly rows x cols (tiny epsilon so Int(h/cell) never rounds down a row). A frame taller
        // than the grid made SwiftTerm's bottom-follow offset shift rows and clip row 0.
        terminal.frame = CGRect(x: left, y: top, width: optimal.width + 0.01, height: optimal.height + 0.01)
        terminal.layoutIfNeeded()
        MetalDrawablePin.apply(to: terminal)
    }
}

/// R22g N-P0: a terminal whose tile is hidden (a pinned popout waiting at opacity 0 under a fullscreen window, a tile on
/// another workspace's page) kept drawing Metal on the main thread during CA commit. Nothing composites an invisible
/// layer, so its drawables were never given back and `CAMetalLayer.nextDrawable` blocked for its ~1 s timeout several
/// times in a row: a 4 s freeze switching to a fullscreen ws1. SwiftTerm draws on demand (`isPaused` + setNeedsDisplay),
/// so a hidden terminal stops answering setNeedsDisplay; shown again, it answers again and redraws at once.
enum MetalPause {
    static func apply(shown: Bool, to terminal: UIView) {
        for case let mtk as MTKView in terminal.subviews {
            mtk.isPaused = true
            if shown {
                guard !mtk.enableSetNeedsDisplay else { continue }
                mtk.enableSetNeedsDisplay = true
                mtk.setNeedsDisplay()
            } else if mtk.enableSetNeedsDisplay {
                mtk.enableSetNeedsDisplay = false
            }
        }
    }
    static func isPaused(_ terminal: UIView) -> Bool? {
        for case let mtk as MTKView in terminal.subviews { return !mtk.enableSetNeedsDisplay }
        return nil
    }
}

/// SwiftTerm's Metal renderer maps view points to drawable pixels with `renderingScale` (window scale) but normalises by the
/// actual drawable size. Under Display Zoom the MTKView auto-sizes its drawable from nativeScale, so the grid is magnified
/// about the bottom-left (top row and right column clipped). Pinning the drawable to bounds x scale keeps the two equal.
enum MetalDrawablePin {
    static func apply(to terminal: UIView) {
        for case let mtk as MTKView in terminal.subviews {
            let scale = terminal.window?.screen.scale ?? terminal.traitCollection.displayScale
            guard scale > 0, mtk.bounds.width > 0, mtk.bounds.height > 0 else { continue }
            let size = DrawableSize.pixels(bounds: mtk.bounds.size, scale: scale)
            if mtk.autoResizeDrawable { mtk.autoResizeDrawable = false }
            if mtk.contentScaleFactor != scale { mtk.contentScaleFactor = scale }
            if mtk.drawableSize != size { mtk.drawableSize = size }
        }
    }
    static func probe(_ terminal: UIView) -> [String: Any] {
        for case let mtk as MTKView in terminal.subviews {
            return ["mtkDrawable": "\(mtk.drawableSize)", "mtkContentScale": mtk.contentScaleFactor, "mtkBounds": "\(mtk.bounds.size)",
                    "nativeScale": terminal.window?.screen.nativeScale ?? -1]
        }
        return [:]
    }
}

struct TerminalSurface: UIViewRepresentable {
    let session: TerminalSession
    var theme: Theme
    var focused = false
    var tileID: UUID? = nil
    /// R22g N-P0: false while the tile is hidden (opacity 0) or on another workspace's page.
    var shown = true
    /// R24g f-N4: the synchronous claim registry, and whether this tile is the shell's current one right now.
    var responders: TileResponders? = nil
    var isCurrent: (() -> Bool)? = nil
    /// R24k w-L1: the tile is the shell's current one (panels aside); nil = always may take the keys.
    var ownsKeys: (() -> Bool)? = nil
    var onPinchZoomCommitted: ((Int) -> Void)? = nil
    var shellKey: (UIKey) -> Bool = { _ in false }
    @AppStorage("terminal.fontSize") private var fontSize = 13.0
    @AppStorage("terminal.scrollback") private var scrollback = 10000

    final class Coordinator: NSObject {
        weak var session: TerminalSession?
        var theme: Theme?
        var font: Double?
        var scrollback: Int?
        var focused = false
        var onPinchZoomCommitted: ((Int) -> Void)?
        private var pinchStartSize: Int?
        private var pinchLastSize: Int?
        private var pinchChanged = false
        private var fontObserver: NSObjectProtocol?

        private var refocusObserver: NSObjectProtocol?
        weak var terminalView: UIView?

        /// A freshly spawned tile is often not in a window yet on the first pass: retry briefly so the first keystrokes land.
        var isCurrent: (() -> Bool)?
        weak var responders: TileResponders?
        var registration: (tile: UUID, token: UUID)?
        private var claimTask: Task<Void, Never>?

        @MainActor func claimFocus(_ view: UIView) {
            terminalView = view
            claimTask?.cancel()
            // R24g f-N4: take it at once when possible; a stale retry of an older claim never runs on beside it.
            if view.isFirstResponder || (view.window != nil && view.becomeFirstResponder()) { claimTask = nil; return }
            claimTask = Task { @MainActor [weak self, weak view] in
                for _ in 0..<20 {
                    guard !Task.isCancelled, let self, self.focused, self.isCurrent?() ?? true, let view else { return }
                    if view.isFirstResponder { return }
                    if view.window != nil, view.becomeFirstResponder() { return }
                    try? await Task.sleep(for: .milliseconds(50))
                }
            }
        }

        /// Onboarding's finish (and any other flow that held the keyboard) posts this so the focused terminal takes input back.
        @MainActor func installRefocusObserver() {
            guard refocusObserver == nil else { return }
            refocusObserver = NotificationCenter.default.addObserver(
                forName: TerminalFocusPolicy.refocusNotification, object: nil, queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, let view = self.terminalView,
                          TerminalFocusPolicy.claimsFirstResponder(focused: self.focused, isFirstResponder: view.isFirstResponder) else { return }
                    self.claimFocus(view)
                }
            }
        }

        @MainActor func installFontObserver() {
            guard fontObserver == nil else { return }
            fontObserver = NotificationCenter.default.addObserver(
                forName: TerminalZoom.changedNotification,
                object: nil,
                queue: .main
            ) { [weak self] note in
                guard let size = note.object as? Int else { return }
                Task { @MainActor [weak self] in
                    self?.applyFontSize(Double(TerminalZoom.clamp(size)))
                }
            }
        }

        deinit {
            if let fontObserver {
                NotificationCenter.default.removeObserver(fontObserver)
            }
            if let refocusObserver {
                NotificationCenter.default.removeObserver(refocusObserver)
            }
        }

        private var appliedFamily: FontFamily?
        private var appliedDelta = 0

        @MainActor func applyFontSize(_ size: Double) {
            let clamped = Double(TerminalZoom.clamp(Int(size.rounded())))
            let family = StockAppearance.family, delta = StockAppearance.sizeDelta
            guard font != clamped || appliedFamily != family || appliedDelta != delta, let session else { return }
            let view = session.view
            let pt = max(6, clamped + Double(delta))
            let names: (String, String, String, String)
            switch family {
            case .jetBrainsMono: names = ("JetBrainsMonoNF-Regular", "JetBrainsMonoNF-Bold", "JetBrainsMonoNF-Italic", "JetBrainsMonoNF-BoldItalic")
            case .menlo: names = ("Menlo-Regular", "Menlo-Bold", "Menlo-Italic", "Menlo-BoldItalic")
            case .courierNew: names = ("CourierNewPSMT", "CourierNewPS-BoldMT", "CourierNewPS-ItalicMT", "CourierNewPS-BoldItalicMT")
            case .systemMono: names = ("", "", "", "")
            }
            let fallbackFont = UIFont.monospacedSystemFont(ofSize: pt, weight: .regular)
            if let normal = UIFont(name: names.0, size: pt),
               let bold = UIFont(name: names.1, size: pt),
               let italic = UIFont(name: names.2, size: pt),
               let boldItalic = UIFont(name: names.3, size: pt) {
                view.setFonts(normal: normal, bold: bold, italic: italic, boldItalic: boldItalic)
                session.syncCodexLiveViewFonts(normal: normal, bold: bold, italic: italic, boldItalic: boldItalic, fallback: fallbackFont)
            } else {
                view.font = fallbackFont
                session.syncCodexLiveViewFonts(normal: nil, bold: nil, italic: nil, boldItalic: nil, fallback: fallbackFont)
            }
            appliedFamily = family; appliedDelta = delta
            font = clamped
            session.refreshTerminalSize()
        }

        @MainActor @objc func handlePinch(_ recognizer: UIPinchGestureRecognizer) {
            switch recognizer.state {
            case .began:
                let current = TerminalZoom.currentSize()
                pinchStartSize = current
                pinchLastSize = current
                pinchChanged = false
            case .changed:
                guard let start = pinchStartSize else { return }
                let target = TerminalZoom.pinchTargetSize(startSize: start, scale: recognizer.scale)
                guard target != pinchLastSize else { return }
                pinchLastSize = target
                pinchChanged = true
                UserDefaults.standard.set(target, forKey: TerminalZoom.preferenceKey)
                applyFontSize(Double(target))
            case .ended, .cancelled:
                if pinchChanged, let finalSize = pinchLastSize {
                    NotificationCenter.default.post(name: TerminalZoom.changedNotification, object: finalSize)
                    onPinchZoomCommitted?(finalSize)
                }
                pinchStartSize = nil
                pinchLastSize = nil
                pinchChanged = false
            default:
                break
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        // SwiftTerm's wheel recognizers get first refusal for terminal mouse
        // reporting and alternate-screen keys; UIScrollView handles scrollback.
        session.view.panGestureRecognizer.allowedScrollTypesMask = [.continuous, .discrete]
        // Each scene owns a container. Moving the terminal subview leaves the old
        // representable free to dismantle without tearing down the live new view.
        let terminal = session.view
        let container = TerminalContainerView(frame: terminal.bounds)
        terminal.frame = container.bounds
        container.addSubview(terminal)

        context.coordinator.session = session
        context.coordinator.onPinchZoomCommitted = onPinchZoomCommitted
        context.coordinator.installFontObserver()
        context.coordinator.installRefocusObserver()
        context.coordinator.terminalView = terminal
        context.coordinator.isCurrent = isCurrent
        (terminal as? ShellTerminalView)?.ownsKeys = ownsKeys
        if let tileID, let responders {
            let coordinator = context.coordinator
            coordinator.responders = responders
            let token = responders.register(tileID, claim: { [weak terminal, weak coordinator] in
                guard let terminal, terminal.window != nil else { return false }
                coordinator?.focused = true
                return terminal.isFirstResponder || terminal.becomeFirstResponder()
            }, holds: { [weak terminal] in terminal?.isFirstResponder == true })
            coordinator.registration = (tileID, token)
        }

        let pinch = UIPinchGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handlePinch(_:)))
        pinch.cancelsTouchesInView = false
        container.addGestureRecognizer(pinch)
        return container
    }

    static func dismantleUIView(_ container: UIView, coordinator: Coordinator) {
        if let registration = coordinator.registration {
            coordinator.responders?.unregister(registration.tile, token: registration.token)
        }
    }

    func updateUIView(_ container: UIView, context: Context) {
        let view = session.view
        context.coordinator.isCurrent = isCurrent
        guard view.superview === container else { return }
        (view as? ShellTerminalView)?.ownsKeys = ownsKeys
        context.coordinator.session = session
        context.coordinator.onPinchZoomCommitted = onPinchZoomCommitted
        (view as? ShellTerminalView)?.shellKey = shellKey
        (view as? ShellTerminalView)?.shellFocused = focused
        if let shell = view as? ShellTerminalView { shell.metalShown = shown } else { MetalPause.apply(shown: shown, to: view) }
        session.setSurfaceVisible(shown)
        // Addressed by tile id, so it stays set while a panel (Clipboard, Emoji) has taken focus: the panel's Enter posts its text
        // before the panel is gone and the terminal is `focused` again.
        session.quickInputTile = TerminalFocusPolicy.quickInputOwner(tileID: tileID, focused: focused)
        let size = Double(TerminalZoom.clamp(Int(fontSize.rounded())))
        context.coordinator.applyFontSize(size)
        let lines = min(100000, max(0, scrollback))
        if context.coordinator.scrollback != lines { view.changeScrollback(lines); context.coordinator.scrollback = lines }
        if context.coordinator.focused != focused {
            context.coordinator.focused = focused
            // C1: no GCKeyboard gate. The terminal's inputView is empty, so claiming first responder never raises a soft
            // keyboard, and GameController often reports no keyboard until the first key is pressed.
            if TerminalFocusPolicy.claimsFirstResponder(focused: focused, isFirstResponder: view.isFirstResponder) {
                context.coordinator.claimFocus(view)
            } else if !focused && view.isFirstResponder {
                // R24m w-M3: never resign inside the update pass. UIKit's resign can flush SwiftUI, so the tile taking focus
                // claims first responder mid-resign and the resign then clears it, leaving no view with the keys. Resign
                // a turn later, only if this view still holds them (a claim elsewhere has already taken them).
                let coordinator = context.coordinator
                DispatchQueue.main.async { [weak view, weak coordinator] in
                    guard let view, let coordinator, !coordinator.focused, view.isFirstResponder else { return }
                    _ = view.resignFirstResponder()
                }
            }
        }
        if context.coordinator.theme != theme {
            theme.apply(to:view); context.coordinator.theme = theme
            session.rethemeFirstRunHint(color: theme.fgMuted)
            session.rerenderSetupTUIIfActive(theme: theme)
            session.rethemeCodexTUIIfActive(theme: theme)
        }
    }
}

/// Lightweight delegate for `TerminalSession.codexLiveView` (pinned bottom Codex composer & overlay pane).
/// Forwards any direct input to `CodexTUIBridge` and replays the latest pinned ANSI frame on bounds changes.
private final class CodexLiveTerminalDelegate: NSObject, TerminalViewDelegate {
    weak var session: TerminalSession?

    init(session: TerminalSession) {
        self.session = session
    }

    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        let bytes = Data(data)
        Task { @MainActor [weak session] in
            session?.codexTUIBridge?.handleInput(bytes)
        }
    }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) {
        Task { @MainActor [weak session] in
            session?.codexTUIBridge?.replayLivePane()
        }
    }

    func setTerminalTitle(source: TerminalView, title: String) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func scrolled(source: TerminalView, position: Double) {}
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) {}
    func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {
        Task { @MainActor [weak session] in
            session?.openLink?(request.link)
        }
    }
    func clipboardCopy(source: TerminalView, content: Data) {}
    func bell(source: TerminalView, style: BellStyle) {}
}

/// Hosts `session.codexLiveView` as a crisp, non-scrolling pinned bottom pane inside `TerminalTileView`
/// so the Codex composer, working ribbon, and `/model` picker stay permanently anchored even while
/// scrolling up through chat history in the main `TerminalSurface`.
struct CodexPinnedLiveSurface: UIViewRepresentable {
    let session: TerminalSession
    let theme: Theme
    let shown: Bool

    final class Coordinator: NSObject {
        weak var session: TerminalSession?
        var theme: Theme?

        @objc func focusPrimaryTerminal() {
            _ = session?.view.becomeFirstResponder()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        context.coordinator.session = session
        let container = UIView(frame: .zero)
        container.backgroundColor = .clear
        container.clipsToBounds = true
        let lv = session.codexLiveView
        lv.removeFromSuperview()
        lv.frame = container.bounds
        lv.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        lv.metalShown = shown
        theme.apply(to: lv)
        context.coordinator.theme = theme
        container.addSubview(lv)

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.focusPrimaryTerminal))
        tap.cancelsTouchesInView = false
        container.addGestureRecognizer(tap)

        DispatchQueue.main.async { [weak session] in
            session?.codexTUIBridge?.replayLivePane()
        }
        return container
    }

    func updateUIView(_ container: UIView, context: Context) {
        context.coordinator.session = session
        let lv = session.codexLiveView
        if lv.superview !== container {
            lv.removeFromSuperview()
            lv.frame = container.bounds
            lv.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            container.addSubview(lv)
        }
        lv.metalShown = shown
        if context.coordinator.theme != theme {
            theme.apply(to: lv)
            context.coordinator.theme = theme
        }
        session.applyCachedFonts(to: lv)
        session.codexTUIBridge?.replayLivePane()
    }
}
