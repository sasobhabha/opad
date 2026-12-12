import AVFoundation
import BackgroundTasks
import Foundation
import os
import Network
import TinyEMUCore
import UIKit

/// Isolated silent-audio background keeper for opt-in On-Device Linux execution.
/// Active ONLY when ALL THREE hold: user enabled `Keep Local Linux Alive in Background`,
/// VM is `.running`, and OPad is in the background. Uses `.mixWithOthers` so Spotify/music
/// is never interrupted, and tears down cleanly the moment foreground returns or VM stops.
@MainActor
final class OnDeviceLinuxBackgroundKeeper {
    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private(set) var isActive = false

    func start() {
        guard !isActive else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)

            let engine = AVAudioEngine()
            let player = AVAudioPlayerNode()
            guard let format = AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1),
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8000) else {
                return
            }
            buffer.frameLength = 8000
            if let ch = buffer.floatChannelData?[0] {
                memset(ch, 0, Int(buffer.frameLength) * MemoryLayout<Float>.size)
            }

            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: format)
            engine.mainMixerNode.outputVolume = 0
            try engine.start()
            player.scheduleBuffer(buffer, at: nil, options: .loops)
            player.play()

            self.engine = engine
            self.player = player
            self.isActive = true
            ServiceLog.write("on-device-linux background audio keepalive started")
        } catch {
            ServiceLog.write("on-device-linux background keepalive failed: \(error.localizedDescription)")
            stop()
        }
    }

    func stop() {
        let wasActive = isActive
        player?.stop()
        engine?.stop()
        player = nil
        engine = nil
        isActive = false
        if wasActive {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            ServiceLog.write("on-device-linux background audio keepalive stopped")
        }
    }
}

/// Loopback-only (`127.0.0.1:<ephemeral-port>`) token-authenticated TCP mux broker for running
/// unlimited independent bash PTYs on 1 shared TinyEMU VM with zero extra VM RAM.
final class OnDeviceLinuxPTYBroker: @unchecked Sendable {
    private let queue = DispatchQueue(label: "org.omarchypad.linux.ptymux", qos: .userInitiated)
    private let token: String
    private var listener: NWListener?
    private var activeConnection: NWConnection?
    private var parser = OnDeviceLinuxMuxParser()
    private var authenticated = false
    private(set) var port: UInt16 = 0

    var onAuthenticated: (@Sendable () -> Void)?
    var onSessionData: (@Sendable (UInt32, [UInt8]) -> Void)?
    var onSessionStderr: (@Sendable (UInt32, [UInt8]) -> Void)?
    var onSessionExit: (@Sendable (UInt32, Int32) -> Void)?
    var onDisconnected: (@Sendable () -> Void)?

    init(token: String = OnDeviceLinux.generateSeedHex()) {
        self.token = token
    }

    var authToken: String { token }

    /// Starts listening on `127.0.0.1` ephemeral port and returns the bound port synchronously.
    func start() throws -> UInt16 {
        stop()
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        if let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options {
            tcp.noDelay = true
        }
        let listener = try NWListener(using: params)
        self.listener = listener

        let sem = DispatchSemaphore(value: 0)
        var readyPort: UInt16 = 0
        var startError: Error?
        var signaled = false

        listener.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                readyPort = listener.port?.rawValue ?? 0
                self?.port = readyPort
                if !signaled { signaled = true; sem.signal() }
            case .failed(let err):
                startError = err
                if !signaled { signaled = true; sem.signal() }
            case .cancelled:
                if !signaled { signaled = true; sem.signal() }
            default:
                break
            }
        }

        listener.newConnectionHandler = { [weak self] conn in
            self?.handleIncoming(conn)
        }

        listener.start(queue: queue)
        let waited = sem.wait(timeout: .now() + .seconds(3))
        if waited == .timedOut || readyPort == 0 {
            listener.cancel()
            self.listener = nil
            throw startError ?? NSError(
                domain: "OPadPTYBroker",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: "Loopback PTY broker failed to bind"]
            )
        }
        return readyPort
    }

    func sendRawFrame(_ data: Data) {
        queue.async { [weak self] in
            guard let self, self.authenticated, let conn = self.activeConnection else { return }
            conn.send(content: data, completion: .contentProcessed { _ in })
        }
    }

    func stop() {
        queue.sync {
            self.authenticated = false
            self.activeConnection?.cancel()
            self.activeConnection = nil
            self.listener?.cancel()
            self.listener = nil
            self.parser = OnDeviceLinuxMuxParser()
            self.port = 0
        }
    }

    private func handleIncoming(_ conn: NWConnection) {
        var connParser = OnDeviceLinuxMuxParser()
        var isAuthed = false

        func receiveNext() {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, isComplete, error in
                guard let self else { return }
                if let data, !data.isEmpty {
                    let frames = connParser.append(data)
                    for frame in frames {
                        if !isAuthed {
                            guard frame.type == .auth,
                                  Self.constantTimeEquals(frame.payload, Data(self.token.utf8)) else {
                                conn.cancel()
                                return
                            }
                            isAuthed = true
                            self.activeConnection?.cancel()
                            self.activeConnection = conn
                            self.authenticated = true
                            self.onAuthenticated?()
                            continue
                        }
                        switch frame.type {
                        case .data:
                            self.onSessionData?(frame.sessionId, Array(frame.payload))
                        case .stderrData:
                            self.onSessionStderr?(frame.sessionId, Array(frame.payload))
                        case .exit:
                            let code = OnDeviceLinuxMuxCodec.decodeExitCode(frame.payload)
                            self.onSessionExit?(frame.sessionId, code)
                        default:
                            break
                        }
                    }
                }
                if isComplete || error != nil {
                    if self.activeConnection === conn {
                        self.authenticated = false
                        self.activeConnection = nil
                        self.onDisconnected?()
                    }
                    conn.cancel()
                    return
                }
                receiveNext()
            }
        }

        conn.start(queue: queue)
        receiveNext()
    }

    private static func constantTimeEquals(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for (x, y) in zip(a, b) { diff |= (x ^ y) }
        return diff == 0
    }
}

/// Registers On-Device Linux's `BGTaskScheduler` identifiers once, at launch.
///
/// `BGTaskScheduler.submitTaskRequest` raises an Objective-C exception (which Swift cannot catch)
/// when the identifier has no registered launch handler, which aborts the app, so every
/// submission is also gated on `isRegistered`.
enum OnDeviceLinuxBackgroundTasks {
    static let continuedTaskIdentifier = "org.omarchypad.linux.continued"

    private(set) static var isRegistered = false

    static func register() {
        guard !isRegistered else { return }
        isRegistered = BGTaskScheduler.shared.register(
            forTaskWithIdentifier: continuedTaskIdentifier,
            using: nil
        ) { task in
            // The disk flush this request covers has already finished by submission time.
            task.setTaskCompleted(success: true)
        }
        ServiceLog.write("on-device-linux continued-processing registered=\(isRegistered)")
    }
}

/// Lazy-loaded controller for OPad's in-process MIT TinyEMU (`riscv64`) + BSD `libslirp` Linux runtime.
/// Zero VM RAM is allocated until `start(...)` or `openTerminalSession(...)` is explicitly invoked.
/// Multiple OPad Terminal tiles share 1 running VM over `OnDeviceLinuxPTYBroker` (zero extra VM RAM).
@MainActor
final class OnDeviceLinuxController: ObservableObject {
    static let continuedTaskIdentifier = OnDeviceLinuxBackgroundTasks.continuedTaskIdentifier

    enum State: Equatable {
        case stopped
        case starting(profile: String)
        case running(profile: String)
        case paused(profile: String)
        case failed(String)
    }

    enum RuntimeError: Error, LocalizedError {
        case alreadyRunning
        case bundleNotInstalled(String)
        case startFailed(String)

        var errorDescription: String? {
            switch self {
            case .alreadyRunning:
                return "On-device Linux VM is already running"
            case .bundleNotInstalled(let detail):
                return "On-device Linux image not installed (\(detail)). Tap Download & Boot Linux + Codex (~71 MiB) to install."
            case .startFailed(let msg):
                return "Failed to boot riscv64 Linux VM: \(msg)"
            }
        }
    }

    private final class CallbackBox: @unchecked Sendable {
        let onStdout: @Sendable ([UInt8]) -> Void
        let onExit: @Sendable (Int32, String?) -> Void

        init(
            onStdout: @escaping @Sendable ([UInt8]) -> Void,
            onExit: @escaping @Sendable (Int32, String?) -> Void
        ) {
            self.onStdout = onStdout
            self.onExit = onExit
        }
    }

    private enum SessionLaunchKind {
        case pty(cols: Int, rows: Int)
        case pipe(command: String, cwd: String?)
    }

    private struct TerminalSessionEntry {
        let id: UInt32
        var kind: SessionLaunchKind
        let onStdout: @MainActor ([UInt8]) -> Void
        let onStderr: (@MainActor ([UInt8]) -> Void)?
        let onExit: @MainActor (Int32, String?) -> Void
        var openedInGuest: Bool = false
    }

    @Published private(set) var state: State = .stopped {
        didSet {
            if state != oldValue {
                NotificationCenter.default.post(name: OnDeviceLinux.stateChangedNotification, object: nil)
            }
        }
    }
    @Published private(set) var activeProfile: String?
    @Published private(set) var downloadProgress: OnDeviceLinuxDownloadProgress = .idle {
        didSet {
            let oldPct = Int((oldValue.fraction * 100).rounded())
            let newPct = Int((downloadProgress.fraction * 100).rounded())
            if oldPct != newPct || (oldValue.phase == .ready) != (downloadProgress.phase == .ready) || (oldValue.phase == .idle) != (downloadProgress.phase == .idle) {
                NotificationCenter.default.post(name: OnDeviceLinux.stateChangedNotification, object: nil)
            }
        }
    }
    @Published private(set) var isDownloading: Bool = false
    @Published var keepAliveInBackground: Bool = OnDeviceLinux.keepAliveInBackground()
    @Published var ramMiB: UInt32 = OnDeviceLinux.storedRAMMiB()
    @Published var defaultTerminalLocalLinux: Bool = OnDeviceLinux.defaultTerminalLocalLinux()

    private var handle: OpaquePointer?
    private var retainedCallbackBox: Unmanaged<CallbackBox>?
    private var downloader: OnDeviceLinuxDownloader?
    private var downloadTask: Task<Void, Never>?
    private let backgroundKeeper = OnDeviceLinuxBackgroundKeeper()
    private var flushBackgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var installBackgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    private var installHeartbeat: Timer?
    private var installStartedAt = Date()
    private var didAttemptInterruptedInstallResume = false
    private var lastLoggedDownloadPhase = ""
    private var isBackgrounded = false

    // Multi-PTY loopback mux state (1 shared VM -> N independent bash PTYs)
    private var ptyBroker: OnDeviceLinuxPTYBroker?
    private var muxReady = false
    private var muxBootstrapped = false
    private var pyFallbackSent = false
    @Published private(set) var activeMuxKind: OnDeviceLinuxMuxKind = .unknown
    /// Raw console bytes since the last reset. Kept as bytes so a multi-byte UTF-8 prompt
    /// glyph (`❯` / `✗`) cannot be lost to a console read boundary.
    private var hvcBootBytes: [UInt8] = []
    /// Pokes the console with a newline if the guest's first prompt marker never arrives.
    private var bootProbeTask: Task<Void, Never>?
    private var consoleByteCount = 0
    private var firstConsoleChunkLogged = false
    /// Port/token of the live mux broker, so a late probe can bootstrap without a prompt marker.
    private var activeMuxPort: UInt16 = 0
    private var activeMuxToken = ""
    private var activeDiskURL: URL?
    private var nextSessionID: UInt32 = 1
    private var sessions: [UInt32: TerminalSessionEntry] = [:]
    private var latestHosts: [Host] = []

    var isRunning: Bool {
        guard let handle else { return false }
        return opad_temu_is_running(handle)
    }

    var activeTerminalSessionCount: Int {
        sessions.count
    }

    var isPTYMuxReady: Bool {
        muxReady
    }

    var backgroundKeepAliveActive: Bool {
        backgroundKeeper.isActive
    }

    deinit {
        ptyBroker?.stop()
        if let handle {
            opad_temu_stop(handle)
        }
        retainedCallbackBox?.release()
    }

    func setKeepAliveInBackground(_ enabled: Bool) {
        keepAliveInBackground = enabled
        OnDeviceLinux.setKeepAliveInBackground(enabled)
        if !enabled {
            backgroundKeeper.stop()
            if isBackgrounded && isRunning {
                pause()
            }
        } else if isBackgrounded && isRunning {
            resume()
            backgroundKeeper.start()
        }
    }

    func setRAMMiB(_ value: UInt32) {
        let clamped = OnDeviceLinux.clampRAMMiB(Int(value))
        ramMiB = clamped
        OnDeviceLinux.setStoredRAMMiB(clamped)
    }

    func setDefaultTerminalLocalLinux(_ enabled: Bool) {
        defaultTerminalLocalLinux = enabled
        OnDeviceLinux.setDefaultTerminalLocalLinux(enabled)
    }

    /// Updates `/root/.ssh/config` managed stanza inside the running guest VM without touching any terminal prompt.
    func syncSSHHosts(_ hosts: [Host]) {
        latestHosts = hosts
        guard muxReady, let broker = ptyBroker else { return }
        let stanza = OnDeviceLinuxProvisioner.renderManagedSSHConfig(hosts: hosts)
        broker.sendRawFrame(OnDeviceLinuxMuxCodec.encodeSyncManagedSSH(stanza: stanza))
    }

    // MARK: - Multi-Terminal PTY Session API (1 Shared VM, Zero Extra RAM)

    /// Opens a new independent bash PTY session on OPad's single shared TinyEMU VM.
    /// Cold-boots the VM + Python 3 PTY mux automatically on the first terminal, and attaches
    /// subsequent terminals instantaneously (~15 ms, 0 extra VM RAM).
    func openTerminalSession(
        profile: String = OnDeviceLinux.defaultProfile,
        documents: URL,
        cols: Int,
        rows: Int,
        hosts: [Host] = [],
        customBundle: OnDeviceLinuxImageManager.ResolvedBundle? = nil,
        onStdout: @escaping @MainActor ([UInt8]) -> Void,
        onExit: @escaping @MainActor (Int32, String?) -> Void
    ) throws -> UInt32 {
        if !hosts.isEmpty || latestHosts.isEmpty {
            latestHosts = hosts
        }

        let sid = nextSessionID
        nextSessionID &+= 1
        if nextSessionID == 0 { nextSessionID = 1 }

        let entry = TerminalSessionEntry(
            id: sid,
            kind: .pty(cols: max(20, cols), rows: max(8, rows)),
            onStdout: onStdout,
            onStderr: nil,
            onExit: onExit,
            openedInGuest: false
        )
        sessions[sid] = entry

        let cleanProfile = OnDeviceLinux.sanitizedProfile(profile)
        if handle == nil || !isRunning || ptyBroker == nil || activeProfile != cleanProfile {
            do {
                try startSharedMuxVM(profile: cleanProfile, documents: documents, customBundle: customBundle)
            } catch {
                sessions.removeValue(forKey: sid)
                throw error
            }
        } else if muxReady {
            sendOpenFrame(for: sid)
        }
        return sid
    }

    /// Runs a non-PTY raw-pipe command on OPad's single shared TinyEMU VM (0 extra VM RAM),
    /// streaming uncorrupted UTF-8 stdout & stderr cleanly (no TTY line-wrapping or CRLF mangling).
    /// Call `closeSession(sid)` to send `SIGTERM` to the command's process group.
    func openPipeCommand(
        profile: String = OnDeviceLinux.defaultProfile,
        documents: URL,
        command: String,
        cwd: String? = nil,
        hosts: [Host] = [],
        customBundle: OnDeviceLinuxImageManager.ResolvedBundle? = nil,
        onStdout: @escaping @MainActor ([UInt8]) -> Void,
        onStderr: (@MainActor ([UInt8]) -> Void)? = nil,
        onExit: @escaping @MainActor (Int32, String?) -> Void
    ) throws -> UInt32 {
        if !hosts.isEmpty || latestHosts.isEmpty {
            latestHosts = hosts
        }

        let sid = nextSessionID
        nextSessionID &+= 1
        if nextSessionID == 0 { nextSessionID = 1 }

        let entry = TerminalSessionEntry(
            id: sid,
            kind: .pipe(command: command, cwd: cwd),
            onStdout: onStdout,
            onStderr: onStderr,
            onExit: onExit,
            openedInGuest: false
        )
        sessions[sid] = entry

        let cleanProfile = OnDeviceLinux.sanitizedProfile(profile)
        if handle == nil || !isRunning || ptyBroker == nil || activeProfile != cleanProfile {
            do {
                try startSharedMuxVM(profile: cleanProfile, documents: documents, customBundle: customBundle)
            } catch {
                sessions.removeValue(forKey: sid)
                throw error
            }
        } else if muxReady {
            sendOpenFrame(for: sid)
        }
        return sid
    }

    func writeSessionInput(_ sessionId: UInt32, bytes: [UInt8]) {
        guard !bytes.isEmpty, let broker = ptyBroker, muxReady, sessions[sessionId] != nil else { return }
        let frame = OnDeviceLinuxMuxFrame(type: .data, sessionId: sessionId, payload: Data(bytes))
        broker.sendRawFrame(OnDeviceLinuxMuxCodec.encode(frame))
    }

    func resizeSession(_ sessionId: UInt32, cols: Int, rows: Int) {
        guard cols > 0, rows > 0, var entry = sessions[sessionId] else { return }
        guard case .pty = entry.kind else { return }
        entry.kind = .pty(cols: cols, rows: rows)
        sessions[sessionId] = entry
        guard muxReady, entry.openedInGuest, let broker = ptyBroker else { return }
        let payload = OnDeviceLinuxMuxCodec.encodeDimensions(cols: cols, rows: rows)
        let frame = OnDeviceLinuxMuxFrame(type: .resize, sessionId: sessionId, payload: payload)
        broker.sendRawFrame(OnDeviceLinuxMuxCodec.encode(frame))
    }

    /// Closes a single terminal session (`SIGHUP` + close PTY master) without affecting other open terminals or killing the VM.
    var activeSessionIDsForTests: [UInt32] { Array(sessions.keys.sorted()) }

    func closeSession(_ sessionId: UInt32) {
        guard let removed = sessions.removeValue(forKey: sessionId) else { return }
        if muxReady && removed.openedInGuest, let broker = ptyBroker {
            let frame = OnDeviceLinuxMuxFrame(type: .close, sessionId: sessionId, payload: Data())
            broker.sendRawFrame(OnDeviceLinuxMuxCodec.encode(frame))
        }
    }

    private func startSharedMuxVM(
        profile: String,
        documents: URL,
        customBundle: OnDeviceLinuxImageManager.ResolvedBundle?
    ) throws {
        ptyBroker?.stop()
        ptyBroker = nil
        muxReady = false
        muxBootstrapped = false
        pyFallbackSent = false
        activeMuxKind = .unknown
        hvcBootBytes.removeAll()
        consoleByteCount = 0
        firstConsoleChunkLogged = false

        let broker = OnDeviceLinuxPTYBroker()
        let port = try broker.start()
        activeMuxPort = port
        activeMuxToken = broker.authToken
        broker.onAuthenticated = { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.handleMuxAuthenticated()
                }
            }
        }
        broker.onSessionData = { [weak self] sid, bytes in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.sessions[sid]?.onStdout(bytes)
                }
            }
        }
        broker.onSessionStderr = { [weak self] sid, bytes in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.sessions[sid]?.onStderr?(bytes)
                }
            }
        }
        broker.onSessionExit = { [weak self] sid, code in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let entry = self.sessions.removeValue(forKey: sid) else { return }
                    entry.onExit(code, nil)
                }
            }
        }
        broker.onDisconnected = { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.muxReady = false
                }
            }
        }
        self.ptyBroker = broker

        try start(
            profile: profile,
            documents: documents,
            cols: 120,
            rows: 36,
            customBundle: customBundle,
            onStdout: { [weak self] bytes in
                self?.handleHvcBootOutput(bytes, port: port, token: broker.authToken)
            },
            onExit: { [weak self] code, err in
                guard let self else { return }
                ServiceLog.write("on-device-linux vm exited code=\(code) err=\(err ?? "-") consoleBytes=\(self.consoleByteCount)")
                self.cancelBootProbes()
                self.muxReady = false
                let pending = Array(self.sessions.values)
                self.sessions.removeAll()
                for entry in pending {
                    entry.onExit(code, err)
                }
            }
        )
        beginBootProbes()
    }

    /// Markers that mean the guest shell is ready for the PTY-mux bootstrap. The Omarchy prompt
    /// is `~ ❯ ` and `~ ✗ ` after a failed command, so neither `$ ` nor `# ` is guaranteed.
    private static let bootPromptMarkers: [[UInt8]] = [
        Array("opad:".utf8),
        Array("# ".utf8),
        Array("$ ".utf8),
        Array("❯".utf8),
        Array("✗".utf8),
    ]

    private static func containsMarker(_ markers: [[UInt8]], in bytes: [UInt8]) -> Bool {
        guard !bytes.isEmpty else { return false }
        return bytes.withUnsafeBufferPointer { hay -> Bool in
            guard let base = hay.baseAddress else { return false }
            for marker in markers where !marker.isEmpty && marker.count <= hay.count {
                let hit = marker.withUnsafeBufferPointer { needle -> Bool in
                    guard let needleBase = needle.baseAddress else { return false }
                    for start in 0...(hay.count - marker.count)
                    where memcmp(base + start, needleBase, marker.count) == 0 {
                        return true
                    }
                    return false
                }
                if hit { return true }
            }
            return false
        }
    }

    /// TinyEMU boots in a few seconds. If the prompt marker is missed (or the shell prints a
    /// glyph the detector does not know), poke the console so a fresh prompt is emitted and the
    /// PTY-mux still starts, instead of leaving the terminal blank forever.
    private func beginBootProbes() {
        bootProbeTask?.cancel()
        bootProbeTask = Task { @MainActor [weak self] in
            var elapsed = 0
            var lastCount = 0
            var injectedBlind = false
            // Keep sampling after the blind bootstrap: the run is the only record of how far the
            // guest got, so stopping at the injection would hide exactly what we need to see.
            for (index, delay) in [4, 4, 4, 4, 4, 6, 10, 14, 20, 30, 30, 30, 30].enumerated() {
                try? await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000_000)
                guard let self, !Task.isCancelled, !self.muxReady else { return }
                elapsed += delay
                let wrote = self.writeStdin([0x0A])
                let count = self.consoleByteCount
                ServiceLog.write("on-device-linux boot probe #\(index + 1) t=\(elapsed)s wrote=\(wrote) consoleBytes=\(count) delta=\(count - lastCount) paused=\(self.isPaused) app=\(Self.appStateName()) mux=\(self.muxBootstrapped) disk=\(self.activeDiskStamp()) tail=\(Self.escapedTail(self.hvcBootBytes))")
                lastCount = count
                // The guest may be up with the console detachable (or paused mid-boot). The mux
                // bootstrap is a plain shell line, so inject it blind once the boot window has
                // clearly passed instead of leaving the terminal blank forever.
                if !injectedBlind, elapsed >= 20, !self.muxBootstrapped, self.activeMuxPort != 0, !self.activeMuxToken.isEmpty {
                    injectedBlind = true
                    self.muxBootstrapped = true
                    let cmd = OnDeviceLinuxProvisioner.bootstrapCommand(port: self.activeMuxPort, token: self.activeMuxToken)
                    let blind = self.writeStdin(Array(cmd.utf8))
                    ServiceLog.write("on-device-linux pty-mux bootstrap injected blind after \(elapsed)s (no prompt marker) wrote=\(blind)/\(cmd.utf8.count)")
                }
            }
            ServiceLog.write("on-device-linux boot probes exhausted: consoleBytes=\(self?.consoleByteCount ?? -1) muxReady=\(self?.muxReady ?? false)")
        }
    }

    /// Foreground state makes a stalled probe explainable: a suspended app freezes these timers
    /// and the VM thread with them, which otherwise looks like a hung guest.
    private static func appStateName() -> String {
        switch UIApplication.shared.applicationState {
        case .active: return "active"
        case .inactive: return "inactive"
        case .background: return "background"
        @unknown default: return "unknown"
        }
    }

    private var isPaused: Bool {
        if case .paused = state { return true }
        return false
    }

    /// Disk modification time is the cheapest host-side proof that the guest is executing:
    /// `opad-init` writes during boot, so a frozen mtime means the VM thread is not running.
    private func activeDiskStamp() -> String {
        guard let url = activeDiskURL else { return "-" }
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
              let date = attrs[.modificationDate] as? Date else { return "-" }
        return String(Int(date.timeIntervalSince1970))
    }

    private static func escapedTail(_ bytes: [UInt8], limit: Int = 160) -> String {
        guard !bytes.isEmpty else { return "-" }
        var out = ""
        for byte in bytes.suffix(limit) {
            switch byte {
            case 0x0A: out += "\\n"
            case 0x0D: out += "\\r"
            case 0x1B: out += "\\e"
            case 0x20...0x7E: out.append(Character(UnicodeScalar(byte)))
            default: out += "."
            }
        }
        return out
    }

    private func cancelBootProbes() {
        bootProbeTask?.cancel()
        bootProbeTask = nil
    }

    private func handleHvcBootOutput(_ bytes: [UInt8], port: UInt16, token: String) {
        consoleByteCount += bytes.count
        if !firstConsoleChunkLogged {
            firstConsoleChunkLogged = true
            ServiceLog.write("on-device-linux console first bytes n=\(bytes.count) first=\(Self.escapedTail(bytes))")
        }
        guard !muxReady else { return }
        hvcBootBytes.append(contentsOf: bytes)
        if hvcBootBytes.count > 8192 {
            hvcBootBytes.removeFirst(hvcBootBytes.count - 4096)
        }
        if !muxBootstrapped {
            guard Self.containsMarker(Self.bootPromptMarkers, in: hvcBootBytes) else { return }
            muxBootstrapped = true
            cancelBootProbes()
            hvcBootBytes.removeAll()
            let cmd = OnDeviceLinuxProvisioner.bootstrapCommand(port: port, token: token)
            writeStdin(Array(cmd.utf8))
            ServiceLog.write("on-device-linux pty-mux stage1 bootstrap injected port=\(port)")
            return
        }
        let text = String(decoding: hvcBootBytes, as: UTF8.self)
        if activeMuxKind == .unknown && text.contains(OnDeviceLinuxProvisioner.nativeMuxMarker) {
            activeMuxKind = .nativeC
            ServiceLog.write("on-device-linux active mux=C (/usr/local/bin/opad-pty-mux)")
        } else if !pyFallbackSent && text.contains(OnDeviceLinuxProvisioner.pythonFallbackMarker) {
            pyFallbackSent = true
            activeMuxKind = .pythonFallback
            let fallback = OnDeviceLinuxProvisioner.pythonFallbackBootstrapCommand(port: port, token: token)
            writeStdin(Array(fallback.utf8))
            ServiceLog.write("on-device-linux active mux=Python (v1 fallback injected)")
        }
    }

    private func handleMuxAuthenticated() {
        guard let broker = ptyBroker else { return }
        muxReady = true
        ServiceLog.write("on-device-linux pty-mux authenticated sessions=\(sessions.count)")

        // 1. Provision automatic `codex login --device-auth` bash wrapper (/etc/profile.d/opad-codex.sh)
        let codexProfile = OnDeviceLinuxProvisioner.renderCodexShellProfile()
        broker.sendRawFrame(OnDeviceLinuxMuxCodec.encodeSyncFile(
            path: OnDeviceLinuxProvisioner.codexProfilePath,
            mode: 0o644,
            content: Data(codexProfile.utf8)
        ))

        // 1b. Provision Omarchy 4.6 prompt (~ ❯ ) (/etc/profile.d/opad-prompt.sh)
        let promptProfile = OnDeviceLinuxProvisioner.renderOmarchyPromptProfile()
        broker.sendRawFrame(OnDeviceLinuxMuxCodec.encodeSyncFile(
            path: OnDeviceLinuxProvisioner.promptProfilePath,
            mode: 0o644,
            content: Data(promptProfile.utf8)
        ))

        // 1c. Provision managed on-device Codex environment & opad-ctl guide (/root/.codex/AGENTS.md)
        broker.sendRawFrame(OnDeviceLinuxMuxCodec.encodeSyncManagedFile(
            path: OnDeviceLinuxProvisioner.codexAgentsPath,
            mode: 0o644,
            beginMarker: OnDeviceLinuxProvisioner.agentsBeginMarker,
            endMarker: OnDeviceLinuxProvisioner.agentsEndMarker,
            block: OnDeviceLinuxProvisioner.renderCodexAgentsGuide()
        ))

        // 1d. Provision OPad Use v3 Codex Agent Skill (/root/.agents/skills/opad-use/SKILL.md)
        let opadUseSkill = OnDeviceLinuxProvisioner.renderOPadUseSkill()
        broker.sendRawFrame(OnDeviceLinuxMuxCodec.encodeSyncFile(
            path: OnDeviceLinuxProvisioner.opadUseSkillPath,
            mode: 0o644,
            content: Data(opadUseSkill.utf8)
        ))

        // 1e. Provision POSIX skills symlink helper (/etc/profile.d/opad-skills.sh)
        let skillsProfile = OnDeviceLinuxProvisioner.renderSkillsSyncProfile()
        broker.sendRawFrame(OnDeviceLinuxMuxCodec.encodeSyncFile(
            path: OnDeviceLinuxProvisioner.skillsProfilePath,
            mode: 0o644,
            content: Data(skillsProfile.utf8)
        ))

        // 2. Provision non-secret managed SSH host aliases (/root/.ssh/config)
        let sshStanza = OnDeviceLinuxProvisioner.renderManagedSSHConfig(hosts: latestHosts)
        broker.sendRawFrame(OnDeviceLinuxMuxCodec.encodeSyncManagedSSH(stanza: sshStanza))

        // 3. Flush all queued terminal sessions that opened while the VM was cold-booting
        for sid in sessions.keys.sorted() {
            sendOpenFrame(for: sid)
        }
    }

    private func sendOpenFrame(for sid: UInt32) {
        guard muxReady, let broker = ptyBroker, var entry = sessions[sid], !entry.openedInGuest else { return }
        entry.openedInGuest = true
        sessions[sid] = entry
        switch entry.kind {
        case .pty(let cols, let rows):
            let payload = OnDeviceLinuxMuxCodec.encodeDimensions(cols: cols, rows: rows)
            let frame = OnDeviceLinuxMuxFrame(type: .open, sessionId: sid, payload: payload)
            broker.sendRawFrame(OnDeviceLinuxMuxCodec.encode(frame))
        case .pipe(let command, let cwd):
            broker.sendRawFrame(OnDeviceLinuxMuxCodec.encodeExecPipe(sessionId: sid, command: command, cwd: cwd))
        }
    }

    // MARK: - Low-Level VM Start / Direct Console Control

    /// Starts the TinyEMU `riscv64` VM on a dedicated background pthread (`.userInitiated`).
    func start(
        profile: String = OnDeviceLinux.defaultProfile,
        documents: URL,
        cols: Int,
        rows: Int,
        ramMiB: UInt32? = nil,
        customBundle: OnDeviceLinuxImageManager.ResolvedBundle? = nil,
        hostForward: (hostPort: UInt16, guestPort: UInt16)? = nil,
        onStdout: @escaping @MainActor ([UInt8]) -> Void,
        onExit: @escaping @MainActor (Int32, String?) -> Void
    ) throws {
        if handle != nil { stopVMOnly() }

        let bundle: OnDeviceLinuxImageManager.ResolvedBundle
        if let customBundle {
            bundle = customBundle
        } else {
            do {
                bundle = try OnDeviceLinuxImageManager(documents: documents).resolveBundle(profile: profile)
            } catch {
                let err = RuntimeError.bundleNotInstalled(error.localizedDescription)
                state = .failed(err.localizedDescription)
                throw err
            }
        }

        state = .starting(profile: bundle.profile)
        let effectiveRAM = ramMiB ?? OnDeviceLinux.storedRAMMiB()
        let renderedCmdline = OnDeviceLinux.renderCmdline(template: bundle.cmdline)

        let box = CallbackBox(
            onStdout: { bytes in
                Task { @MainActor in onStdout(bytes) }
            },
            onExit: { [weak self] code, msg in
                Task { @MainActor in
                    guard let self else { return }
                    self.backgroundKeeper.stop()
                    if self.handle != nil {
                        self.state = msg == nil ? .stopped : .failed(msg ?? "stopped")
                    }
                    onExit(code, msg)
                }
            }
        )
        let retained = Unmanaged.passRetained(box)

        var callbacks = opad_temu_callbacks_t(
            ctx: retained.toOpaque(),
            on_stdout: { ctx, ptr, len in
                guard let ctx, let ptr, len > 0 else { return }
                let box = Unmanaged<CallbackBox>.fromOpaque(ctx).takeUnretainedValue()
                let bytes = Array(UnsafeBufferPointer(start: ptr, count: len))
                box.onStdout(bytes)
            },
            on_exit: { ctx, code, errPtr in
                guard let ctx else { return }
                let box = Unmanaged<CallbackBox>.fromOpaque(ctx).takeUnretainedValue()
                let msg = errPtr.map { String(cString: $0) }
                box.onExit(code, msg)
            }
        )

        var errBuf = [CChar](repeating: 0, count: 512)
        let startedHandle: OpaquePointer? = bundle.biosURL.path.withCString { biosC in
            withOptionalCString(bundle.kernelURL?.path) { kernelC in
                withOptionalCString(bundle.initrdURL?.path) { initrdC in
                    withOptionalCString(bundle.diskURL?.path) { diskC in
                        documents.path.withCString { sharedC in
                            bundle.sharedTag.withCString { tagC in
                                renderedCmdline.withCString { cmdC in
                                    var cfg = opad_temu_config_t(
                                        bios_path: biosC,
                                        kernel_path: kernelC,
                                        initrd_path: initrdC,
                                        disk_path: diskC,
                                        disk_readonly: bundle.diskReadOnly,
                                        shared_dir_path: sharedC,
                                        shared_tag: tagC,
                                        cmdline: cmdC,
                                        ram_mb: effectiveRAM,
                                        enable_net: bundle.enableNet,
                                        hostfwd_host_port: hostForward?.hostPort ?? 0,
                                        hostfwd_guest_port: hostForward?.guestPort ?? 0,
                                        initial_cols: Int32(max(20, cols)),
                                        initial_rows: Int32(max(8, rows))
                                    )
                                    return opad_temu_start(&cfg, &callbacks, &errBuf, errBuf.count)
                                }
                            }
                        }
                    }
                }
            }
        }

        guard let startedHandle else {
            retained.release()
            let msg = String(cString: errBuf)
            let err = RuntimeError.startFailed(msg.isEmpty ? "unknown error" : msg)
            state = .failed(err.localizedDescription)
            throw err
        }

        self.handle = startedHandle
        self.retainedCallbackBox = retained
        self.activeProfile = bundle.profile
        self.activeDiskURL = bundle.diskURL
        self.state = .running(profile: bundle.profile)
        ServiceLog.write("on-device-linux started profile=\(bundle.profile) ramMiB=\(effectiveRAM) tag=\(bundle.sharedTag) disk=\(bundle.diskURL?.lastPathComponent ?? "-")")
    }

    @discardableResult
    func writeStdin(_ bytes: [UInt8]) -> Int {
        guard let handle, !bytes.isEmpty else { return 0 }
        return bytes.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return 0 }
            return Int(opad_temu_write_stdin(handle, base, buf.count))
        }
    }

    func resize(cols: Int, rows: Int) {
        guard let handle, cols > 0, rows > 0 else { return }
        opad_temu_resize(handle, Int32(cols), Int32(rows))
    }

    func pause() {
        guard let handle, let profile = activeProfile else { return }
        opad_temu_pause(handle)
        state = .paused(profile: profile)
        ServiceLog.write("on-device-linux vm paused consoleBytes=\(consoleByteCount) muxReady=\(muxReady)")
    }

    func resume() {
        guard let handle, let profile = activeProfile else { return }
        opad_temu_resume(handle)
        state = .running(profile: profile)
        ServiceLog.write("on-device-linux vm resumed consoleBytes=\(consoleByteCount) muxReady=\(muxReady)")
    }

    private func stopVMOnly() {
        backgroundKeeper.stop()
        endFlushBackgroundTask()
        guard let handle else {
            state = .stopped
            return
        }
        self.handle = nil
        opad_temu_stop(handle)
        retainedCallbackBox?.release()
        retainedCallbackBox = nil
        activeProfile = nil
        state = .stopped
    }

    func stop() {
        ptyBroker?.stop()
        ptyBroker = nil
        muxReady = false
        muxBootstrapped = false
        hvcBootBytes.removeAll()
        cancelBootProbes()
        let openSessions = Array(sessions.values)
        sessions.removeAll()
        stopVMOnly()
        for entry in openSessions {
            entry.onExit(0, nil)
        }
        ServiceLog.write("on-device-linux stopped")
    }

    // MARK: - Scene Lifecycle & Safe/Opt-In Background Execution

    func handleWillResignActive() {
        guard handle != nil, isRunning else { return }
        if !keepAliveInBackground {
            pause()
        } else {
            ServiceLog.write("on-device-linux scene resigned, keepalive keeps vm running")
        }
    }

    func handleDidEnterBackground() {
        isBackgrounded = true
        guard handle != nil, isRunning else {
            backgroundKeeper.stop()
            return
        }
        if keepAliveInBackground {
            backgroundKeeper.start()
            return
        }
        scheduleGracefulPause()
    }

    func handleDidBecomeActive() {
        isBackgrounded = false
        backgroundKeeper.stop()
        endFlushBackgroundTask()
        guard isPaused else { return }
        resume()
    }

    private func scheduleGracefulPause() {
        endFlushBackgroundTask()
        if #available(iOS 26.0, *), OnDeviceLinuxBackgroundTasks.isRegistered {
            let req = BGContinuedProcessingTaskRequest(
                identifier: Self.continuedTaskIdentifier,
                title: "OPad On-Device Linux",
                subtitle: "Flushing VM disk before pausing"
            )
            req.strategy = .fail
            do {
                try BGTaskScheduler.shared.submit(req)
            } catch {
                ServiceLog.write("on-device-linux continued-processing submit failed: \(error.localizedDescription)")
            }
        }
        flushBackgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "opad.linux.flush") { [weak self] in
            Task { @MainActor in
                self?.pause()
                self?.endFlushBackgroundTask()
            }
        }
        pause()
        endFlushBackgroundTask()
    }

    private func endFlushBackgroundTask() {
        guard flushBackgroundTaskID != .invalid else { return }
        let id = flushBackgroundTaskID
        flushBackgroundTaskID = .invalid
        UIApplication.shared.endBackgroundTask(id)
    }

    // MARK: - 1-Tap Streaming Download, Reset Disk & Delete Image

    func startDownload(
        profile: String = OnDeviceLinux.defaultProfile,
        documents: URL,
        manifestURL: URL? = nil,
        onReady: (@MainActor (OnDeviceLinuxImageManager.ResolvedBundle) -> Void)? = nil
    ) {
        guard !isDownloading else { return }
        let targetURL = manifestURL ?? OnDeviceLinux.resolvedManifestURL()
        let dl = OnDeviceLinuxDownloader()
        downloader = dl
        isDownloading = true
        downloadProgress = OnDeviceLinuxDownloadProgress(phase: .fetchingManifest, completedBytes: 0, totalBytes: 0)

        discardAbandonedInstalls(documents: documents, profile: profile)
        let started = Date()
        lastLoggedDownloadPhase = "manifest"
        beginInstallLifetime()
        ServiceLog.write("on-device-linux download start profile=\(profile) manifest=\(targetURL.absoluteString)")

        downloadTask = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let installed = try await dl.downloadAndInstall(
                    manifestURL: targetURL,
                    documents: documents,
                    profile: profile
                ) { progress in
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.downloadProgress = progress
                        let phase = Self.phaseLabel(progress.phase)
                        if phase != self.lastLoggedDownloadPhase {
                            self.lastLoggedDownloadPhase = phase
                            ServiceLog.write("on-device-linux download phase=\(phase) elapsed=\(Int(Date().timeIntervalSince(started)))s")
                        }
                    }
                }
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.isDownloading = false
                    self.downloader = nil
                    self.downloadTask = nil
                    self.downloadProgress = OnDeviceLinuxDownloadProgress(
                        phase: .ready,
                        completedBytes: self.downloadProgress.totalBytes,
                        totalBytes: self.downloadProgress.totalBytes
                    )
                    self.endInstallLifetime()
                    ServiceLog.write("on-device-linux bundle installed profile=\(installed.profile) elapsed=\(Int(Date().timeIntervalSince(started)))s")
                    onReady?(installed)
                }
            } catch {
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.isDownloading = false
                    self.downloader = nil
                    self.downloadTask = nil
                    self.endInstallLifetime()
                    if case OnDeviceLinuxDownloader.DownloadError.cancelled = error {
                        self.downloadProgress = OnDeviceLinuxDownloadProgress(phase: .cancelled, completedBytes: 0, totalBytes: 0)
                    } else {
                        self.downloadProgress = OnDeviceLinuxDownloadProgress(
                            phase: .failed(error.localizedDescription),
                            completedBytes: 0,
                            totalBytes: 0
                        )
                    }
                    ServiceLog.write("on-device-linux download ended: \(error.localizedDescription)")
                }
            }
        }
    }

    /// A 377 MiB download plus a 16 GiB sparse unpack runs for minutes. Without this, a screen
    /// lock suspends the process mid-unpack and iOS later kills it with no crash report.
    private func beginInstallLifetime() {
        guard installBackgroundTaskID == .invalid else { return }
        installStartedAt = Date()
        UIApplication.shared.isIdleTimerDisabled = true
        installHeartbeat?.invalidate()
        installHeartbeat = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                let phase = Self.phaseLabel(self.downloadProgress.phase)
                let freeMiB = os_proc_available_memory() / (1024 * 1024)
                ServiceLog.write("on-device-linux install tick phase=\(phase) elapsed=\(Int(Date().timeIntervalSince(self.installStartedAt)))s headroom=\(freeMiB)MiB")
            }
        }
        installBackgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "opad.linux.install") { [weak self] in
            Task { @MainActor in self?.endInstallLifetime() }
        }
    }

    private func endInstallLifetime() {
        installHeartbeat?.invalidate()
        installHeartbeat = nil
        UIApplication.shared.isIdleTimerDisabled = false
        guard installBackgroundTaskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(installBackgroundTaskID)
        installBackgroundTaskID = .invalid
    }

    /// An install killed partway leaves a `.staging-*` dir behind; restart it at launch instead of
    /// waiting for the user to tap Download again.
    func resumeInterruptedInstall(documents: URL) {
        guard !didAttemptInterruptedInstallResume, !isDownloading else { return }
        didAttemptInterruptedInstallResume = true
        let root = OnDeviceLinuxImageManager(documents: documents).linuxRoot
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        guard entries.contains(where: { $0.hasPrefix(".staging-") }) else { return }
        ServiceLog.write("on-device-linux resuming interrupted install")
        startDownload(documents: documents)
    }

    /// Removes staging dirs and half-written images left behind by an install that was killed.
    private func discardAbandonedInstalls(documents: URL, profile: String) {
        let fm = FileManager.default
        let manager = OnDeviceLinuxImageManager(documents: documents)
        for dir in [manager.linuxRoot, manager.profileDirectory(profile)] {
            guard let entries = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
            for entry in entries where entry.lastPathComponent.hasPrefix(".") {
                try? fm.removeItem(at: entry)
            }
        }
    }

    private static func phaseLabel(_ phase: OnDeviceLinuxDownloadPhase) -> String {
        switch phase {
        case .idle: return "idle"
        case .fetchingManifest: return "manifest"
        case .downloading(let file, _, _): return "download \(file)"
        case .verifying(let file): return "verify \(file)"
        case .unpacking(let file): return "unpack \(file)"
        case .ready: return "ready"
        case .cancelled: return "cancelled"
        case .failed(let message): return "failed \(message)"
        }
    }

    func cancelDownload() {
        downloader?.cancel()
        downloadTask?.cancel()
        downloader = nil
        downloadTask = nil
        isDownloading = false
        endInstallLifetime()
        downloadProgress = OnDeviceLinuxDownloadProgress(phase: .cancelled, completedBytes: 0, totalBytes: 0)
    }

    @discardableResult
    func resetDisk(profile: String = OnDeviceLinux.defaultProfile, documents: URL) throws -> Bool {
        if activeProfile == OnDeviceLinux.sanitizedProfile(profile) {
            stop()
        }
        downloadProgress = .idle
        return try OnDeviceLinuxImageManager(documents: documents).resetDisk(profile: profile)
    }

    func deleteImage(profile: String = OnDeviceLinux.defaultProfile, documents: URL) throws {
        cancelDownload()
        if activeProfile == OnDeviceLinux.sanitizedProfile(profile) {
            stop()
        }
        try OnDeviceLinuxImageManager(documents: documents).deleteBundle(profile: profile)
        downloadProgress = .idle
        NotificationCenter.default.post(name: OnDeviceLinux.stateChangedNotification, object: nil)
    }

    private func withOptionalCString<R>(_ string: String?, _ body: (UnsafePointer<CChar>?) -> R) -> R {
        guard let string else { return body(nil) }
        return string.withCString(body)
    }
}
