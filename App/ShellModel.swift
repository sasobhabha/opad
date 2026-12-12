import SwiftUI
import UIKit
import GameController
import Combine
import SwiftTerm
import WebKit

struct TileContext: Equatable {
    var title: String
    var host: String?
    var tmux: String?

    static func domain(_ address: String?) -> String? {
        guard let address, let host = URL(string:address)?.host(), !host.isEmpty else { return nil }
        guard host.contains("."), !host.contains(":"), !host.allSatisfy({ $0.isNumber || $0 == "." }),
              let qualified = URL(string:"https://context." + host) else { return host }
        // Foundation keeps one subdomain plus the registrable domain in this mode.
        // Supply a leading label so an already-registrable host follows the same rule.
        let shortened = qualified.formatted(.url.scheme(.never).host(.omitSpecificSubdomains([],includeMultiLevelSubdomains:true)).path(.never))
        let domain = shortened.split(separator:".").dropFirst().joined(separator:".")
        return domain.isEmpty ? host : domain
    }

    static func tmuxSession(title: String, attach: String?) -> String? {
        if let match = title.firstMatch(of: #/^tmux:\s*([A-Za-z0-9_-]+)/#) { return String(match.1) }
        guard let attach, let command = attach.firstMatch(of: #/^\s*(?:exec\s+)?(?:\/[^\s]+\/)?tmux\s+(?:new-session|new|attach-session|attach)\b/#) else { return nil }
        let options = attach[command.range.upperBound...]
        // A set-titles pane title reports the actual session even after a tmux switch.
        if let titleMatch = title.firstMatch(of: #/^([^:\s]+):[0-9]+:/#) { return String(titleMatch.1) }
        guard let match = options.firstMatch(of: #/(?:^|\s)-(?:s|t)\s+["']?([A-Za-z0-9_-]+)/#) else { return nil }
        return String(match.1)
    }
}

@MainActor final class WindowManager: ObservableObject {
    weak var displays: DisplayCoordinator?
    weak var sceneWindow: ShellWindow?
    var isExternal = false
    var isCompactLayout = false
    @Published var visibleSpaces = Array(0..<9)
    /// Per-session in-memory clipboards for hidden background agent spaces (`/v1/bg/clip`).
    /// Never reads or writes `UIPasteboard.general`.
    var agentClipboards: [String: String] = [:]
    /// Non-focus-stealing Waybar peek card for active background agent spaces & workspaces.
    @Published var agentBgPeekOpen = false
    /// Active background workspaces mutated by Control API / agents (key = 0-based workspace index).
    @Published private(set) var activeAgentWorkspaces: [Int: BackgroundWorkspaceActivity] = [:]
    /// Live motion snapshots read by `AgentBgPeekOverlay`'s 30 FPS preview canvas while open (non-`@Published` so
    /// high-rate API bursts never force redundant full-shell SwiftUI body invalidations).
    var agentPeekMotion: [AgentPeekMotionKey: AgentPeekMotionState] = [:]
    private var backgroundWorkspaceStore = BackgroundWorkspaceActivityStore()
    private var backgroundWorkspacePruneTask: Task<Void, Never>?

    var hasAnyAgentActivity: Bool {
        desk.totalAgentTileCount > 0 || !activeAgentWorkspaces.isEmpty
    }

    func recordBackgroundWorkspaceActivity(workspaceIndex: Int, label: String, now: Date = Date()) {
        guard desk.spaces.indices.contains(workspaceIndex), workspaceIndex != desk.active else { return }
        let count = desk.spaces[workspaceIndex].root?.tiles.count ?? 0
        backgroundWorkspaceStore.record(
            workspaceIndex: workspaceIndex,
            activeWorkspace: desk.active,
            label: label,
            tileCount: count,
            now: now
        )
        activeAgentWorkspaces = backgroundWorkspaceStore.entries
        scheduleBackgroundWorkspacePrune()
    }

    func recordAgentPeekStrokes(
        workspaceIndex: Int,
        strokes: [(points: [CGPoint], colorHex: String?)],
        now: Date = Date()
    ) {
        guard (0..<9).contains(workspaceIndex) else { return }
        var state = agentPeekMotion[.workspace(workspaceIndex)] ?? AgentPeekMotionState()
        state.recordStrokes(strokes, now: now)
        agentPeekMotion[.workspace(workspaceIndex)] = state
    }

    func recordAgentPeekTileOpen(workspaceIndex: Int, normalizedRect: CGRect, now: Date = Date()) {
        guard (0..<9).contains(workspaceIndex) else { return }
        var state = agentPeekMotion[.workspace(workspaceIndex)] ?? AgentPeekMotionState()
        state.recordTileOpen(normalizedRect: normalizedRect, now: now)
        agentPeekMotion[.workspace(workspaceIndex)] = state
    }

    func recordBgSessionTileOpen(session: String, normalizedRect: CGRect, now: Date = Date()) {
        var state = agentPeekMotion[.bgSession(session)] ?? AgentPeekMotionState()
        state.recordTileOpen(normalizedRect: normalizedRect, now: now)
        agentPeekMotion[.bgSession(session)] = state
    }

    func clearBackgroundWorkspaceActivity(workspaceIndex: Int) {
        agentPeekMotion.removeValue(forKey: .workspace(workspaceIndex))
        guard backgroundWorkspaceStore.entries[workspaceIndex] != nil else { return }
        backgroundWorkspaceStore.clear(workspaceIndex: workspaceIndex)
        activeAgentWorkspaces = backgroundWorkspaceStore.entries
        if activeAgentWorkspaces.isEmpty {
            backgroundWorkspacePruneTask?.cancel()
            backgroundWorkspacePruneTask = nil
        }
    }

    func pruneExpiredBackgroundWorkspaceActivity(now: Date = Date(), hoverPaused: Bool? = nil) {
        let paused = hoverPaused ?? (agentBgPeekOpen || AgentBgHoverCoordinator.shared.isHovering)
        if paused {
            // Never expire background workspace activity while the user is hovering the eye icon or viewing the peek card.
            return
        }
        if backgroundWorkspaceStore.pruneExpired(now: now) {
            for ws in Array(agentPeekMotion.keys) {
                if case .workspace(let idx) = ws, backgroundWorkspaceStore.entries[idx] == nil {
                    agentPeekMotion.removeValue(forKey: ws)
                }
            }
            activeAgentWorkspaces = backgroundWorkspaceStore.entries
        }
        if activeAgentWorkspaces.isEmpty {
            backgroundWorkspacePruneTask?.cancel()
            backgroundWorkspacePruneTask = nil
        }
    }

    private func scheduleBackgroundWorkspacePrune() {
        backgroundWorkspacePruneTask?.cancel()
        guard let delay = backgroundWorkspaceStore.nextExpiryDelay() else {
            backgroundWorkspacePruneTask = nil
            return
        }
        let ms = max(1_000, Int((delay * 1000.0).rounded()))
        backgroundWorkspacePruneTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(ms))
            guard !Task.isCancelled, let self else { return }
            self.pruneExpiredBackgroundWorkspaceActivity()
            if !self.activeAgentWorkspaces.isEmpty {
                // If paused by hover/peek, recheck cleanly every 2s until the user leaves.
                let retryMs: UInt64 = (self.agentBgPeekOpen || AgentBgHoverCoordinator.shared.isHovering) ? 2_000 : 1_000
                try? await Task.sleep(for: .milliseconds(retryMs))
                guard !Task.isCancelled else { return }
                self.scheduleBackgroundWorkspacePrune()
            }
        }
    }

    @Published var desk: Desktop {
        didSet {
            // Pure background-agent space mutations never persist to disk or disturb live workspaces/focus.
            if desk.withoutAgentSpaces == oldValue.withoutAgentSpaces {
                remote.reconcile(desk)
                return
            }
            remote.reconcile(desk)
            guiStream.reconcile(desk)
            gameStream.reconcile(desk)
            if desk.active != oldValue.active {
                urgent.remove(desk.active)
                clearBackgroundWorkspaceActivity(workspaceIndex: desk.active)
                contextBarOpen = false
                // Batch B r4 P1: the outgoing workspace's text-selection pill (Copy / Share) never stays on screen.
                EditMenus.dismissAll(in: sceneWindow)
            } else if desk.focusedTile?.id != oldValue.focusedTile?.id {
                contextBarOpen = false
            }
            noteTerminalArrowProgress()
            if let displays { displays.changed(self); return }
            deskSaveScheduler.schedule(desk, to: stateFile)
        }
    }
    /// The first-run arrow over the Dock's Terminal slot has gone for good (`TerminalOnboarding`).
    /// False only while a choreographed first boot holds the Dock's Terminal arrow back (`ShellLaunch`).
    @Published var terminalArrowReady = true
    @Published var terminalArrowDismissed = UserDefaults.standard.bool(forKey: TerminalOnboarding.arrowDismissedKey) {
        didSet { if terminalArrowDismissed != oldValue { UserDefaults.standard.set(terminalArrowDismissed, forKey: TerminalOnboarding.arrowDismissedKey) } }
    }
    @Published var config: Config {
        didSet {
            refreshUserIcons()
            noteTerminalArrowProgress()
            dictation.engineConfig = config.dictation
            clipboardSync.config = config.clipboardSync ?? ClipboardSyncConfig()
            control.config = config.control ?? ControlConfig()
            fileServer.config = config.fileServer ?? FileServerConfig()
            displays?.configChanged(self)
            if config.bar?.hidden != oldValue.bar?.hidden { barHidden = BarSettings.hidden(config.bar) }
            if config.wm?.leader != oldValue.wm?.leader {
                rightOptionHeld = false
                chordProbe = nil
                UIMenuSystem.main.setNeedsRebuild()
            }
            if config.wm?.graveAsEscape != oldValue.wm?.graveAsEscape ||
               config.wm?.dictationHotkey != oldValue.wm?.dictationHotkey {
                if let grave = config.wm?.graveAsEscape {
                    UserDefaults.standard.set(grave, forKey: GraveEscapePolicy.preferenceKey)
                }
                if let hotkey = config.wm?.dictationHotkey {
                    UserDefaults.standard.set(hotkey.rawValue, forKey: DictationHotkey.preferenceKey)
                }
                UIMenuSystem.main.setNeedsRebuild()
            }
        }
    }
    /// Last measured global frames of the bar icons that own dropdown panels (read when a panel opens).
    var barIconFrames: [String: CGRect] = [:]
    @Published var panel: String? {
        didSet {
            if panel != nil { contextBarOpen = false }
        }
    }
    @Published var contextBarOpen = false
    /// The window whose floating titlebar context menu is open (R22b NEW-4: Esc closes it).
    @Published var titlebarMenu: UUID?
    @Published var barHidden = false
    /// Hype: a note's `---` slides shown over the whole display (Notes › Present); nil when no deck is up.
    @Published var presentation: SlideDeck?
    /// Dock slid out by tapping its edge handle while tucked (Omarchy 4.6 `hidden`/`first-app` visibility).
    @Published var dockRevealed = false {
        didSet {
        }
    }
    /// Bar tray drawer (the ‹ chevron) holding OPad's extra controls.
    @Published var trayExpanded = false
    @Published var pendingSSHConfigImport = false
    var pendingSetupTUITile: UUID? = nil
    @Published var widgetTooltip: WaybarTooltipState?
    @Published var showsHeaders: Bool = {
        let defaults = UserDefaults.standard
        if defaults.object(forKey: "chrome.headers") != nil {
            return defaults.bool(forKey: "chrome.headers")
        }
        if defaults.object(forKey: "chrome.minimal") != nil {
            return !defaults.bool(forKey: "chrome.minimal")
        }
        return false
    }()
    /// High-frequency transients isolated from `WindowManager.objectWillChange` to prevent 53-view SwiftUI fanout.
    let transients = ShellTransientState()
    /// The bar message shown in place of the clock. R22b p-N5: every message clears itself (`BarNotice.lifetime`).
    var notice: String {
        get { transients.notice }
        set { transients.notice = newValue }
    }
    var osd: OSDState {
        get { transients.osd }
        set { transients.osd = newValue }
    }
    private var dictationStandbyCancellable: AnyCancellable?
    private var linuxSitesCancellable: AnyCancellable?
    @Published var urgent: Set<Int> = []
    var bellToast: String? {
        get { transients.bellToast }
        set { transients.bellToast = newValue }
    }
    @Published var reconnecting: Set<UUID> = []
    let notifications = NotificationCenterController()
    /// The bottom-right capture card (iPad and host captures).
    let capturePreview = CapturePreviewController()
    /// True while the capture host reports a screen recording (bar indicator).
    @Published var hostRecording = false { didSet { if hostRecording != oldValue { capturePreview.recording(hostRecording) } } }
    /// Widgets added at run time over the control API (`POST /v1/bar/widget`): indicators, or entries in a bar zone.
    @Published var barWidgets = BarWidgetRegistry()
    /// True for the frames a capture waits so the card, toasts and OSD are not baked into the picture.
    /// Batch B r2 P1: the overlays hidden for the shot being taken, each on its own (never one flag for all).
    @Published private(set) var hiddenForShot: Set<CaptureOverlay> = []
    /// The host capture or recording toggle in flight; one at a time.
    var captureTask: Task<Void, Never>?
    let screensaver = ScreensaverController()
    /// R24d n-NEW-1: unsaved Notes text per tile, written out synchronously before a close or reopen.
    let notesBuffers = NotesBuffers()
    /// R24g f-N4: Notes and terminal tiles' synchronous first-responder claims (and the Notes close freeze).
    let tileResponders = TileResponders()
    let lock = LockController()
    let dictation = VoiceDictationController()
    let clipboardSync = ClipboardSyncController()
    let fileServer = FileServerController()
    let control = ControlController()
    let clipboard = ClipboardHistoryStore.shared
    let pluginStore = PluginStoreController()
    let onDeviceLinux = OnDeviceLinuxController()
    let screenRecorder = ScreenRecorderController()
    let workspaceSnapshots = WorkspaceSnapshotCache()
    let workspaceHover = WorkspaceHoverController()
    private var toastExpiry: Task<Void,Never>?
    var hardwarePanel = false
    func bell(_ tile: UUID) {
        guard let index = desk.spaces.firstIndex(where:{ $0.root?.layout(in:.unit).contains { $0.0.id == tile } == true }), visibleSpaces.contains(index), index != desk.active else { return }
        urgent.insert(index)
        guard TerminalBellPolicy.notifies() else { return }
        bellToast = "Bell · workspace \(index + 1)"
        notifications.post(title: "Bell", body: "Workspace \(index + 1)", kind: .bell, workspaceIndex: index)
        toastExpiry?.cancel()
        toastExpiry = Task {
            do { try await Task.sleep(for:.milliseconds(1500)); bellToast = nil } catch {}
        }
    }
    @Published var preview: String?
    @Published var fontEpoch = 0
    @Published var webCommand: (UUID, String)?
    /// Live 3-finger touchscreen drag offset (pt) of the workspace strip; 0 when no drag is in flight.
    var workspaceDrag: CGFloat {
        get { transients.workspaceDrag }
        set { transients.workspaceDrag = newValue }
    }
    @Published var guidedAccessEnabled: Bool = UIAccessibility.isGuidedAccessEnabled
    @Published var keyEvent: (UUID, String)?
    var editAddressID: UUID?
    /// R24l w-M4: the tiling area; set when the shell appears (after a relaunch restored focus) and on every size change.
    var area = CGRect(origin: .zero, size: ShellGeometry.areaSize(for: CGSize(width: 1194, height: 834), quickKeys: false)) {
        didSet { keepFocusInSight() }
    }
    var documents: URL
    var stateFile: URL
    private final class ThemeCacheBox {
        struct Key: Equatable {
            let generation: Int
            let preview: String?
            let deskTheme: String
            let hostStorageID: String?
        }
        var key: Key?
        var theme: Theme?
    }
    private let themeCache = ThemeCacheBox()

    var theme: Theme {
        let generation = Theme.generation
        let key: ThemeCacheBox.Key
        if let preview {
            key = ThemeCacheBox.Key(generation: generation, preview: preview, deskTheme: "", hostStorageID: nil)
        } else {
            var hostStorageID: String?
            if !remote.sessions.isEmpty,
               let id = currentTile?.id,
               let session = remote.sessions[id], session.connected,
               let host = config.hosts?.first(where: { $0.id == session.host?.id }),
               host.syncTheme == true, host.followTheme == true {
                hostStorageID = RemoteFiles.storageID(host.id)
            }
            key = ThemeCacheBox.Key(generation: generation, preview: nil, deskTheme: desk.theme, hostStorageID: hostStorageID)
        }
        if themeCache.key == key, let cached = themeCache.theme {
            return cached
        }
        let resolved: Theme
        if let preview = key.preview {
            resolved = Theme.current(preview)
        } else if let storageID = key.hostStorageID, let synced = Theme.syncedHostTheme(storageID: storageID) {
            resolved = synced
        } else {
            resolved = Theme.current(key.deskTheme)
        }
        themeCache.key = key
        themeCache.theme = resolved
        return resolved
    }
    var setupAgain: (() -> Void)?
    let remote = RemoteWorkspace()
    let widgets = WaybarWidgetRunner()
    /// The Agents bar pill and popover (Omarchy 4.6 agent usage, read from the host over SSH).
    let agentUsage = AgentUsageController()
    let webFilePicker = WebFilePickerController()
    let guiStream = RemoteDisplayBridge()
    let gameStream = GameStreamCoordinator()
    let tailscale = TailscaleBridgeController()
    /// Settings › Omarchy Sync and Setup › Omarchy Sync in the Omarchy Menu.
    lazy var omarchySync = OmarchySync(wm: self)
    let wifi = Wireless()
    static func locations(storage: URL? = nil) -> (documents: URL, state: URL) {
        var dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        var state = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        #if DEBUG
        if let fixture = ProcessInfo.processInfo.environment["OPAD_TEST_WORKSPACE"].flatMap(UUID.init(uuidString:)) {
            dir = FileManager.default.temporaryDirectory.appendingPathComponent(fixture.uuidString)
            state = dir
        }
        #endif
        if let storage { dir = storage; state = storage }
        return (dir, state)
    }
    init(storage: URL? = nil) {
        let (dir, state) = Self.locations(storage: storage)
        documents = dir
        try? FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        stateFile = state.appendingPathComponent("workspace.json")
        let seed: Config
        var issue = ""
        let loaded = ShellJSON.load(at: dir)
        seed = loaded.config
        issue = loaded.issue ?? ""
        config = seed
        barHidden = BarSettings.hidden(seed.bar)
        StockAppearance.family = FontFamily.parse(seed.font?.family)
        StockAppearance.sizeDelta = FontSizeStep.clamp(seed.font?.sizeDelta)
        dictation.engineConfig = seed.dictation
        if let grave = seed.wm?.graveAsEscape {
            UserDefaults.standard.set(grave, forKey: GraveEscapePolicy.preferenceKey)
        }
        if let hotkey = seed.wm?.dictationHotkey {
            UserDefaults.standard.set(hotkey.rawValue, forKey: DictationHotkey.preferenceKey)
        }
        // The stock Game Vibes games, once each, so they play offline from the first launch.
        if storage == nil {
            let documents = dir
            Task.detached(priority: .utility) {
                GameVibes.seedStock(bundle: Bundle.main.bundleURL, documents: documents, defaults: .standard)
            }
        }
        desk = NotesStore.deduplicated(Desktop.restore(from: stateFile, config: seed))
        if let name = UserDefaults.standard.string(forKey: "theme.id") { desk.theme = name }
        remote.wm = self
        notifications.isFullscreen = { [weak self] in self?.desk.current.isFullscreen == true && self?.desk.scratchpad?.visible != true }
        clipboardSync.history = ClipboardHistoryStore.shared
        clipboardSync.notify = { [weak self] message, kind in self?.notifications.post(title: message, kind: kind) }
        clipboardSync.config = seed.clipboardSync ?? ClipboardSyncConfig()
        control.wm = self
        control.config = seed.control ?? ControlConfig()
        linuxSitesCancellable = onDeviceLinux.$state
            .map { if case .running = $0 { return true }; return false }
            .removeDuplicates()
            .sink { [weak self] running in
                self?.control.loopbackPreviewEnabled = running
            }
        ShellSight.shared.attach(self)
        fileServer.config = seed.fileServer ?? FileServerConfig()
        configDiskBytes = try? Data(contentsOf: configFile)
        fileServer.onConfigPut = { [weak self] in self?.reloadConfigFromDisk() }
        fileServer.onIconPut = { [weak self] in self?.refreshUserIcons(reread: true) }
        refreshUserIcons()
        widgets.wm = self
        widgets.start()
        agentUsage.wm = self
        agentUsage.start()
        // Production only (tests pass their own storage): fold the old per-web-app cookie stores into the shared one.
        if storage == nil { WebStoreMigration.shared.start(webAppURLs: (seed.webApps ?? []).map(\.url)) }
        guiStream.wm = self
        gameStream.wm = self
        notice = issue
        lock.wm = self
        screensaver.onWake = { [weak self] in self?.lock.screensaverWoke(); self?.requestRefocus() }
        screensaver.isSuppressed = { [weak self] in
            guard let self else { return true }
            let launching = self.sceneWindow?.launch != nil && !ShellLaunch.shared.acceptsDesktopInput
            let trustPrompt = self.remote.sessions.values.contains(where: { $0.fingerprint != nil })
            // R22b p-N4: never under the lock (upstream `pidof hyprlock || omarchy-launch-screensaver`).
            return self.panel != nil || launching || trustPrompt || self.lock.isLocked
        }
        dictation.onCommitText = { [weak self] text in
            self?.insertDictation(text)
        }
        dictation.onPhaseChange = { [weak self] phase in
            guard let self else { return }
            switch phase {
            case .listening:
                withAnimation(StockMotion.fadeIn) { self.showOSD(.dictation(.listening)) }
            case .idle where self.osd.content?.persistent == true:
                withAnimation(StockMotion.fadeOut) { self.osd.clear() }
            case let .error(reason), let .unavailable(reason):
                withAnimation(StockMotion.fadeIn) { self.showOSD(.dictation(.failed(reason))) }
            default:
                break
            }
        }
        dictation.onNotify = { [weak self] message, kind in
            self?.notifications.post(title: message, kind: kind)
        }
        dictation.canKeepStandby = { [weak self] in
            guard let self else { return false }
            return !self.lock.isLocked && !self.screensaver.isActive
        }
        dictationStandbyCancellable = Publishers.CombineLatest(
            lock.$state.map(\.isLocked).removeDuplicates(),
            screensaver.$isActive.removeDuplicates()
        ).sink { [weak self] locked, saving in
            guard let self else { return }
            if locked || saving {
                self.dictation.suspendStandby(reason: locked ? "locked" : "screensaver")
            } else {
                self.dictation.warmStandbyIfEligible(reason: "unlocked")
            }
        }
        // Instant dictation is set before standby is enabled, defaulting on so HTTP dictation starts without a cold start.
        dictation.instantStandby = UserDefaults.standard.object(forKey: DictationStandbyPolicy.instantPreferenceKey) as? Bool
            ?? DictationStandbyPolicy.instantDefault
        dictation.standbyEnabled = (storage == nil)
        if let host = seed.hosts?.first {
            let file = dir.appendingPathComponent("ssh-key.import")
            if FileManager.default.fileExists(atPath: file.path) {
                do {
                    try Vault.save(Data(contentsOf: file), "key/" + host.id)
                    try FileManager.default.removeItem(at: file)
                } catch { notice = "SSH key import failed" }
            }
        }
        tailscale.openLoginTile = { [weak self] url in
            self?.open(.web, url.absoluteString, overflow: true, webApp: true)
        }
        tailscale.closeLoginTile = { [weak self] tileID in
            self?.closeTile(id: tileID)
        }
        tailscale.onStatusToast = { [weak self] title, kind in
            self?.notifications.post(title: title, kind: kind)
        }
        if case let .failed(reason) = tailscale.configure(documents: dir, appSupport: state, config: seed), notice.isEmpty {
            notice = reason
        }
    }
    @Published private(set) var tileContexts: [UUID: TileContext] = [:]
    func setContext(_ context: TileContext?, for id: UUID) {
        if tileContexts[id] != context { tileContexts[id] = context }
    }
    func context(for tile: Tile) -> TileContext {
        if var context = tileContexts[tile.id] {
            if tile.tunnelSource != nil { context.host = remote.label(for:tile.id) ?? context.host }
            return context
        }
        switch tile.kind {
        case .terminal: return TileContext(title:tile.tuiTitle ?? "Terminal", host:config.hosts?.first { $0.id == tile.address }?.name ?? "local")
        case .web: return TileContext(title:"Browser", host:remote.label(for:tile.id) ?? TileContext.domain(tile.address) ?? "web")
        case .pencil: return TileContext(title: CaptureAnnotate.isCaptureTile(tile) ? "Annotate" : "Sketch", host:"pencil")
        case .settings: return TileContext(title:"Settings", host:"hosts")
        case .remoteDisplay: return TileContext(title:guiStream.label(for:tile), host:guiStream.hostLabel(for:tile))
        case .gameStream: return TileContext(title:gameStream.label(for:tile), host:gameStream.hostLabel(for:tile))
        case .notes: return TileContext(title:"Notes", host:"notes")
        case .share: return TileContext(title:"Shared folder", host:"share")
        case .files: return TileContext(title:"Files", host:"files")
        case .calculator: return TileContext(title:"Calculator", host:"calculator")
        case .viewer: return TileContext(title:ViewerTile.title(for: tile), host:"viewer")
        case .codex: return TileContext(title:"Codex", host:"local")
        }
    }
    var currentTile: Tile? { desk.focusedTile }
    /// R24k k-L3 / w-L1: `claim` hands the keyboard to the tile that ends up current now (the picker's note tile). A
    /// focus redirected to another tile (the pop-out covering the tapped one) always claims: nothing else would.
    /// The focused window is hidden from agents (or shown to them again): its title and address are withheld,
    /// screenshots black it out and its text is refused.
    func togglePrivate() {
        guard let tile = currentTile else { notice = "No window to hide"; return }
        let hide = !tile.isPrivate
        func mark(_ t: Tile) -> Tile { var t = t; t.`private` = hide ? true : nil; return t }
        if desk.scratchpad?.tile.id == tile.id { desk.scratchpad?.tile = mark(tile) }
        else if let index = desk.spaces.firstIndex(where: { $0.root?.tiles.contains { $0.id == tile.id } == true }) {
            desk.spaces[index].root = desk.spaces[index].root?.replacing(tile.id) { .leaf(mark($0)) }
        }
        notice = hide ? "Window hidden from agents" : "Window shown to agents"
    }

    /// A link a tile hands over (a streamed app's xdg-open) opens as a new Web tile right beside that tile, in that
    /// tile's workspace when it is on screen, and takes the keys. Elsewhere it opens where `open` would put it.
    @discardableResult func openLink(_ url: String, beside tile: UUID) -> UUID? {
        if desk.scratchpad?.tile.id != tile,
           let index = desk.spaces.firstIndex(where: { $0.root?.tiles.contains { $0.id == tile } == true }),
           visibleSpaces.contains(index) {
            if desk.active != index { flushNotes(); desk.guest = nil; desk.active = index }
            desk.spaces[index].focus = tile
        }
        let opened = urlHandler(for: url).map { openHandler($0.handler, url: $0.url) } ?? open(.web, url, overflow: true)
        guard let id = opened else { return nil }
        focusTile(id, claim: true)
        return id
    }

    /// A link a page hands to a new tile: its handler's Terminal tile for a configured custom scheme, else a Web tile.
    @discardableResult func openPageLink(_ url: String) -> UUID? {
        guard let handled = urlHandler(for: url) else { return open(.web, url, overflow: true) }
        guard let id = openHandler(handled.handler, url: handled.url) else { return nil }
        focusTile(id, claim: true)
        return id
    }

    /// G-k079e6d8f: the configured handler for a custom-scheme URL, if there is one (see `URLHandlerPolicy`).
    func urlHandler(for url: String) -> (handler: URLHandlerSpec, url: String)? {
        URLHandlerPolicy.match(url, handlers: config.urlHandlers ?? [])
    }

    /// A new Terminal tile beside the focused tile, running the handler's command on its host with the URL as one
    /// single-quoted word. A handler naming a host that is not configured runs nowhere (never on another host).
    @discardableResult func openHandler(_ handler: URLHandlerSpec, url: String) -> UUID? {
        let host: Host?
        if let name = handler.host?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            host = config.hosts?.first { $0.id == name || $0.name.caseInsensitiveCompare(name) == .orderedSame }
            if host == nil { notice = "No host named \(name) for \(handler.scheme): links"; return nil }
        } else {
            host = resolveHost()
        }
        guard let host else { notice = FirstRunAdvice.needsHost(for: handler.title ?? handler.scheme); return nil }
        let tile = Tile(kind: .terminal, address: host.id, tuiCommand: URLHandlerPolicy.command(for: handler, url: url),
                        tuiTitle: handler.title ?? handler.scheme)
        return place(tile, overflow: true)
    }

    /// Brings a tile into sight wherever it is (its workspace, or the scratchpad) and gives it the keys: the bar's
    /// web-microphone indicator leads to the page that is capturing.
    func revealTile(_ tile: UUID) {
        if desk.scratchpad?.tile.id == tile { desk.scratchpad?.visible = true; return }
        guard let index = desk.spaces.firstIndex(where: { $0.root?.tiles.contains { $0.id == tile } == true }) else { return }
        if desk.scratchpad?.visible == true { desk.scratchpad?.visible = false }
        if desk.active != index { flushNotes(); desk.guest = nil; desk.active = index; dismiss() }
        focusTile(tile, claim: true)
    }
    func focusTile(_ tile: UUID, claim: Bool = false) {
        displays?.focus(self)
        if desk.scratchpad?.tile.id == tile { return }
        // R22g N-P1: a pinned pop-out from another workspace takes the keys here, without a workspace switch.
        if desk.focusGuest(tile) { if claim { claimKeyboard() }; return }
        guard desk.scratchpad?.visible != true,
              desk.current.root?.tiles.contains(where: { $0.id == tile }) == true else { return }
        desk.guest = nil
        let before = desk.current.focus
        if desk.current.isFloating { desk.current.raiseFloating(tile) }
        // R24b t-N1: a popped-out window raises when its body is focused, so keys never go into a covered window.
        else if desk.current.isPopped(tile) { desk.current.raisePopout(tile) }
        else if desk.current.focus != tile { desk.current.focus = tile }
        // R24j w-K3: a tap on the strip of a window a pinned pop-out hides gives the keys to the pop-out on top.
        if desk.focusCovered(in: area) { desk.keepFocusUncovered(from: before, in: area) }
        if claim || currentTile?.id != tile { claimKeyboard() }
    }
    /// R24k: the current tile takes first responder now, and once more after this pass (a field being removed, such
    /// as the Notes picker's, can hand it back to its own editor on the way out). Not under a panel, lock or saver.
    func claimKeyboard() {
        guard let now = currentTile?.id, panel == nil, !lock.isLocked, !screensaver.isActive else { return }
        tileResponders.claimNow(now)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.currentTile?.id == now, self.panel == nil, !self.lock.isLocked,
                  !self.screensaver.isActive else { return }
            self.tileResponders.claimNow(now)
        }
    }
    /// R24l w-M4: the cover rule every focus change ends with, for focus that changed without one: a relaunch that
    /// restored focus under another workspace's pinned pop-out, or a rotation or size change that moved one over it.
    func keepFocusInSight() {
        guard desk.focusCovered(in: area) else { return }
        let before = currentTile?.id
        desk.uncoverFocus(in: area)
        if currentTile?.id != before { claimKeyboardWhenMounted() }
    }
    /// R24l w-M1/w-M3: after the last finger lifts, the keys belong to the current tile. A page under a pinned pop-out
    /// focused itself from the tap that went to the pop-out (WebKit takes first responder a beat after its own tap), and
    /// a drag that focused a terminal at touch-down could leave no responder at all. Either way the current tile claims
    /// again: now, and once more after WebKit's late focus.
    func touchesSettled(in window: UIWindow) {
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window else { return }
            self.reclaimIfLost(in: window)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self, weak window] in
                guard let self, let window else { return }
                self.reclaimIfLost(in: window)
            }
        }
    }
    func reclaimIfLost(in window: UIWindow) {
        // G-k4d2b39f5: a tap into a page after a fullscreen video closed found the shell un-key (WebKit's player window
        // had the keys) and gave up, so nothing could get Return back to the page. The tablet's shell takes the key
        // window first when nothing else on screen holds it.
        if let shell = window as? ShellWindow, let scene = shell.windowScene, ShellKeyRestore.tabletShell(in: scene) === shell,
           KeyWindowRestore.tapRekeys(shellVisible: !shell.isHidden, shellIsKey: shell.isKeyWindow,
                                      otherVisibleWindows: ShellKeyRestore.otherVisibleKeyWindows(in: scene, except: nil)) {
            shell.makeKey()
        }
        guard window.isKeyWindow, let now = currentTile?.id, tileResponders.entries[now] != nil, panel == nil,
              !lock.isLocked, !screensaver.isActive else { return }
        let stray = tileResponders.holder(except: now) != nil
        let holds = tileResponders.entries[now]?.holds?() == true
        if stray || (!holds && HardwareKeyboardInput.firstResponder() == nil) { claimKeyboard() }
    }
    /// R24l k-M2: `claimKeyboard` for a tile whose view may not have mounted yet: tries again each step until the
    /// tile takes the keys, focus moves on, or HeldReplay's wait runs out.
    func claimKeyboardWhenMounted(waited: TimeInterval = 0) {
        guard let now = currentTile?.id, panel == nil, !lock.isLocked, !screensaver.isActive else { return }
        if tileResponders.claimNow(now) { claimKeyboard(); return }
        // r2 P0-3: a Notes tile reads its note off the main thread and claims once it is in; wait as long as its keys do.
        guard waited < (currentTile?.kind == .notes ? HeldReplay.notesWait : HeldReplay.wait) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + HeldReplay.step) { [weak self] in
            guard let self, self.currentTile?.id == now else { return }
            self.claimKeyboardWhenMounted(waited: waited + HeldReplay.step)
        }
    }
    /// R24b P0-3: a note already open in a tile is focused there, never opened in a second editor. Returns false if no
    /// open tile holds it.
    @discardableResult func focusNote(_ id: String, excluding: UUID? = nil) -> Bool {
        let want = NotesStore.sanitizedID(id)
        for (index, space) in desk.spaces.enumerated() {
            guard let tile = space.root?.tiles.first(where: { $0.kind == .notes && $0.id != excluding && $0.address.map(NotesStore.sanitizedID) == want }) else { continue }
            if index != desk.active { run("ws\(index + 1)") }
            focusTile(tile.id, claim: true)
            return true
        }
        if let pad = desk.scratchpad?.tile, pad.kind == .notes, pad.id != excluding, pad.address.map(NotesStore.sanitizedID) == want {
            if desk.scratchpad?.visible != true { run("scratchpad") }
            // R24l k-M2: showing the scratchpad is not focusing it; its note takes the keys like any picked note, once
            // its editor has mounted (a scratchpad just shown mounts on a later render).
            claimKeyboardWhenMounted()
            return true
        }
        return false
    }
    func choose(_ theme: String) { desk.theme = theme; UserDefaults.standard.set(theme, forKey: "theme.id"); dismiss() }
    /// R24d n-NEW-1: writes a Notes tile's unsaved text now (every tile's when `tile` is nil), before the tile goes
    /// away or another Notes tile reads the file.
    func flushNotes(_ tile: UUID? = nil) {
        let documents = documents
        let write: (String, String) throws -> Void = { id, content in _ = try NotesStore.save(id: id, content: content, in: documents) }
        if let tile { notesBuffers.flush(tile, write: write) } else { notesBuffers.flushAll(write: write) }
    }
    /// R24f n-P0-1: a Notes tile going away for good. Its text is written and the tile can never queue a buffer again.
    func closeNotes(_ tile: UUID) {
        let documents = documents
        // R24g n-NEW-P0-1: the keys typed before ⌥W have landed by now (KeyOrder held the chord), so the live text is
        // complete. Write it, then freeze the editor: nothing can reach a closing tile, and it never writes again.
        notesBuffers.close(tile) { id, content in _ = try NotesStore.save(id: id, content: content, in: documents) }
        tileResponders.freeze(tile)
    }

    func dismiss() {
        let hadPanel = panel != nil
        panel = nil; preview = nil; chordProbe = nil; widgetTooltip = nil; contextBarOpen = false
        if hadPanel { requestRefocus() }
    }

    /// R24d f-1: hands the keyboard back to the focused tile (terminal, Notes, web page) once nothing else holds it:
    /// after an unlock, a screensaver wake, a panel closing or a titlebar tap. Posted on the next turn (and again a
    /// moment later, after the lock or panel has left the window), never under the lock, the saver or a panel.
    func requestRefocus() {
        for delay in [0.0, 0.35] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, !self.lock.isLocked, !self.screensaver.isActive, self.panel == nil else { return }
                NotificationCenter.default.post(name: TerminalFocusPolicy.refocusNotification, object: nil)
            }
        }
    }

    /// Switches to the adjacent workspace within this display's navigable workspace range
    /// (1–9 on single iPad, 1–5 on external display, 6–9 on dual-display iPad, 1–5 in compact mode),
    /// clamping at either end without animation (stock Omarchy 0 ms workspace switch).
    @discardableResult
    func stepWorkspace(_ direction: WorkspaceSwipeDirection, isCompact: Bool? = nil) -> Bool {
        let spaces = WorkspaceNavigation.availableSpaces(
            visibleSpaces: visibleSpaces,
            isCompact: isCompact ?? isCompactLayout,
            isExternal: isExternal
        )
        guard let target = WorkspaceNavigation.targetWorkspace(
            current: desk.active,
            direction: direction,
            spaces: spaces
        ) else {
            return false
        }
        displays?.focus(self)
        run("ws\(target + 1)", routed: true)
        return true
    }

    /// Whether a workspace exists before / after the active one in this display's swipe range.
    func workspaceNeighbours(isCompact: Bool? = nil) -> (previous: Bool, next: Bool) {
        let spaces = WorkspaceNavigation.availableSpaces(visibleSpaces: visibleSpaces, isCompact: isCompact ?? isCompactLayout, isExternal: isExternal)
        return (WorkspaceNavigation.targetWorkspace(current: desk.active, direction: .previous, spaces: spaces) != nil,
                WorkspaceNavigation.targetWorkspace(current: desk.active, direction: .next, spaces: spaces) != nil)
    }

    func toggleContextBar() {
        guard currentTile != nil, panel == nil else {
            contextBarOpen = false
            return
        }
        // A Web tile's title is its address: one tap edits the URL, like a desktop browser's omnibox.
        if currentTile?.kind == .web && !contextBarOpen {
            webCommand = (UUID(), "web-url")
            return
        }
        contextBarOpen.toggle()
    }

    @discardableResult
    func setTerminalFontSize(_ size: Int, notify: Bool = true, defaults: UserDefaults = .standard) -> Int {
        let clamped = TerminalZoom.clamp(size)
        defaults.set(clamped, forKey: TerminalZoom.preferenceKey)
        NotificationCenter.default.post(name: TerminalZoom.changedNotification, object: clamped)
        if notify {
            showOSD(.terminalZoom(points: clamped))
            notifications.post(title: TerminalZoom.label(for: clamped), kind: .info)
        }
        return clamped
    }

    @discardableResult
    func adjustTerminalFontSize(delta: Int, notify: Bool = true, defaults: UserDefaults = .standard) -> Int {
        let current = TerminalZoom.currentSize(defaults: defaults)
        return setTerminalFontSize(TerminalZoom.stepped(from: current, delta: delta), notify: notify, defaults: defaults)
    }

    @discardableResult
    func resetTerminalFontSize(notify: Bool = true, defaults: UserDefaults = .standard) -> Int {
        setTerminalFontSize(TerminalZoom.reset(), notify: notify, defaults: defaults)
    }

    func performContextBarAction(_ action: WaybarContextAction.Kind, for tile: Tile) {
        contextBarOpen = false
        switch action {
        case .webBack, .webForward, .webReload, .webURL, .webDevTools:
            webCommand = (UUID(), action.rawValue)
        case .terminalPaste:
            run("terminal-paste")
        case .terminalClear:
            run("terminal-clear")
        case .terminalZoomOut:
            adjustTerminalFontSize(delta: -1)
        case .terminalZoomIn:
            adjustTerminalFontSize(delta: 1)
        case .copy:
            if tile.kind == .pencil {
                NotificationCenter.default.post(name: Notification.Name("opad.copySketch"), object: tile.id)
            } else if tile.kind == .notes {
                NotificationCenter.default.post(name: Notification.Name("opad.copyNote"), object: tile.id)
            }
        case .sendToTerminal:
            if tile.kind == .pencil {
                NotificationCenter.default.post(name: Notification.Name("opad.sendSketch"), object: tile.id)
            } else if tile.kind == .notes {
                NotificationCenter.default.post(name: Notification.Name("opad.sendNote"), object: tile.id)
            }
        case .reconnect:
            if tile.kind == .remoteDisplay {
                guiStream.session(for: tile).start(using: self, initialSize: area.size)
            } else if tile.kind == .gameStream {
                gameStream.reconnect(tileID: tile.id)
            }
        case .headers:
            run("minimal")
        case .monocle:
            run("monocle")
        case .close:
            run("close")
        }
    }
    /// Upstream `omarchy-hyprland-workspace-layout-toggle`: one replacing notification (glyph U+F10AC), never an OSD card.
    private func notifyLayout(_ mode: WorkspaceLayoutMode) {
        notifications.post(title: LayoutNotice.text(for: mode), replaceKey: LayoutNotice.replaceKey, glyph: LayoutNotice.glyph)
    }
    /// Titlebar ◫ (`omarchy-hyprland-window-tile`): tile only that window; the first time, say how to float it again.
    func tileWindowFromTitlebar(_ id: UUID) {
        guard desk.current.tileFloating(id) else { return }
        let defaults = UserDefaults.standard
        guard WindowTileHint.shouldShow(hinted: defaults.bool(forKey: WindowTileHint.defaultsKey)) else { return }
        notifications.post(title: WindowTileHint.title, body: WindowTileHint.body(), replaceKey: WindowTileHint.replaceKey, glyph: WindowTileHint.glyph)
        defaults.set(true, forKey: WindowTileHint.defaultsKey)
    }
    func setCurrentLayout(_ mode: WorkspaceLayoutMode) {
        guard !isCompactLayout else { notice = "Floating layout needs the full shell"; return }
        desk.current.setMode(mode, in: area)
        notifyLayout(mode)
    }
    /// Show the swayosd-style pill; the timer only dismisses the pill it was started for.
    func showOSD(_ event: OSDEvent) {
        let token = osd.present(event)
        guard osd.content?.persistent == false else { return }
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(OSDModel.dismissDelay))
            guard let self else { return }
            withAnimation(StockMotion.fadeOut) { _ = self.osd.dismiss(generation: token) }
        }
    }
    var windowOpacity: WindowOpacityMode { WindowOpacityMode.parse(config.wm?.windowOpacity) }
    var fontFamily: FontFamily { FontFamily.parse(config.font?.family) }
    var fontSizeDelta: Int { FontSizeStep.clamp(config.font?.sizeDelta) }
    /// Applies the persisted Style → Font choice to the shared chrome font.
    func applyFontPreferences() { StockAppearance.family = fontFamily; StockAppearance.sizeDelta = fontSizeDelta; fontEpoch &+= 1
        NotificationCenter.default.post(name: TerminalZoom.changedNotification, object: TerminalZoom.clamp(UserDefaults.standard.integer(forKey: TerminalZoom.preferenceKey))) }
    func setFont(family: FontFamily? = nil, sizeDelta: Int? = nil) {
        var f = config.font ?? FontPreferences()
        if let family { f.family = family.rawValue }
        if let sizeDelta { f.sizeDelta = FontSizeStep.clamp(sizeDelta) }
        config.font = f
        try? saveConfig()
        applyFontPreferences()
        showOSD(.message(glyph: "󰛖", text: "Font: \(fontFamily.title) \(fontSizeDelta >= 0 ? "+" : "")\(fontSizeDelta)"))
    }
    func setWindowOpacity(_ mode: WindowOpacityMode) {
        var wm = config.wm ?? WMPreferences()
        wm.windowOpacity = mode.rawValue
        config.wm = wm
        try? saveConfig()
        showOSD(.message(glyph: "󰂵", text: "Opacity: \(mode.rawValue)"))
    }
    /// Window area after an always-visible dock has reserved its edge (windows of either layout never sit under it).
    /// True when the bottom screen edge has no iPadOS Home pill / system Dock zone (Guided Access ON or external display).
    var dockEdgeFlush: Bool { isExternal || guidedAccessEnabled }

    func tileBounds(in bounds: CGRect) -> CGRect {
        let v = DockModel.visibility(config.dock)
        let tucked = isCompactLayout || desk.current.monocle || desk.current.isFullscreen || desk.scratchpad?.visible == true
        return DockModel.contentBounds(bounds, position: DockModel.position(config.dock), visibility: v, tucked: tucked, guidedAccess: dockEdgeFlush)
    }
    private var configFile: URL { documents.appendingPathComponent(Config.fileName) }
    /// The config file's bytes as this shell last read or wrote them. A file that differs was written by someone
    /// else (the file server, the Files app) and is not overwritten unseen.
    private var configDiskBytes: Data?


    func saveConfig() throws {
        let disk = try? Data(contentsOf: configFile)
        if disk != configDiskBytes, let disk, (try? Config.decode(disk)) != nil {
            // An external edit landed that this shell has not applied yet: it wins, and is applied now.
            reloadConfigFromDisk()
            notice = "\(Config.fileName) changed on disk: loaded it. Make that change again."
            throw CocoaError(.fileWriteFileExists, userInfo: [NSLocalizedDescriptionKey: notice])
        }
        let data = try JSONEncoder().encode(config)
        try data.write(to: configFile, options: [.atomic, .completeFileProtection])
        configDiskBytes = data
        onDeviceLinux.syncSSHHosts(config.hosts ?? [])
    }

    /// Applies the config file as it is on disk now (a PUT through the file server, or an edit saveConfig found).
    /// A file that does not decode is not applied: the running config stays and a notice says why.
    /// Bumped when a PNG in Documents/icons/ is written, so the menu, AppGrid and dock redraw custom icons at once.
    @Published private(set) var userIconRevision = 0

    /// Points the icon resolver at the config's apps and Documents/icons/; `reread` after a file there changed drops
    /// every cached image and bumps the revision so the same path is drawn from the new file.
    func refreshUserIcons(reread: Bool = false) {
        if reread { AppIconImages.forgetAll(); userIconRevision += 1 }
        AppIconResolver.user = UserAppIcons(config: config, documents: documents, revision: userIconRevision)
    }

    /// Applies Documents/omarchy-pad.json and shell.json in place: open tiles and terminals stay. On a fresh install
    /// with only shell.json, that file alone applies. False when neither exists or omarchy-pad.json is invalid.
    @discardableResult func reloadConfigFromDisk() -> Bool {
        let data = try? Data(contentsOf: configFile)
        let hasShellJSON = FileManager.default.fileExists(atPath: documents.appendingPathComponent(ShellJSON.fileName).path)
        guard data != nil || hasShellJSON else { return false }
        if let data {
            do { _ = try Config.decode(data) } catch {
                notice = "\(Config.fileName) not applied: it is not a valid config"
                return false
            }
        }
        let loaded = ShellJSON.load(at: documents)
        if let data { configDiskBytes = data }
        let fontChanged = loaded.config.font != config.font
        let encoder = JSONEncoder(); encoder.outputFormatting = .sortedKeys
        if (try? encoder.encode(loaded.config)) != (try? encoder.encode(config)) { config = loaded.config }
        if fontChanged { applyFontPreferences() }
        notice = "Settings reloaded from \(data == nil ? ShellJSON.fileName : Config.fileName)"
        return true
    }
    /// The Game Vibes games in Documents/Games/vibes, as launcher rows.
    func gameVibesItems() -> [OmarchyMenuItem] {
        GameVibes.localSlugs(in: documents).map { slug in
            OmarchyMenuItem(id: "games." + slug, icon: "", label: GameVibes.title(slug), description: slug,
                            aliases: ["game", slug], action: .openGame(slug: slug))
        }
    }

    /// Opens Game Vibes fullscreen like a console (upstream `default/hypr/apps/game-vibes.lua`), showing the
    /// interactive CRT game picker (`Games/vibes/index.html`) themed with the active palette.
    @discardableResult func openGameVibes(openSlug: String? = nil) -> UUID? {
        guard GameVibes.writeLauncherIndex(bundle: Bundle.main.bundleURL, documents: documents) != nil else { return nil }
        let address = GameVibes.launcherAddress(documents: documents, values: theme.palette.values, light: theme.isLight, openSlug: openSlug)
        guard let id = open(.web, address, webApp: true) else { return nil }
        if !desk.current.isFullscreen { desk.current.toggleFullscreen() }
        return id
    }

    /// Plays a Game Vibes game offline in a chromeless fullscreen Browser tile, in the current theme's colours.
    @discardableResult func openGame(_ slug: String) -> UUID? {
        guard GameVibes.localGame(slug, in: documents) != nil,
              let address = GameVibes.launchAddress(slug, documents: documents, values: theme.palette.values, light: theme.isLight)
        else { return nil }
        guard let id = open(.web, address, webApp: true) else { return nil }
        if !desk.current.isFullscreen { desk.current.toggleFullscreen() }
        return id
    }

    @discardableResult func open(_ kind: TileKind, _ address: String? = nil, overflow: Bool = false, tunnelSource: UUID? = nil, tunnelHost: String? = nil, webApp: Bool? = nil) -> UUID? {
        var tile = Tile(kind: kind, address: address, tunnelSource: tunnelSource, tunnelHost: tunnelHost, webApp: webApp)
        if kind == .notes {
            // R24c P0-3: every route that opens Notes gets a note no other tile holds, claimed before the view appears.
            tile.address = NotesStore.newTileAddress(requested: address, latest: NotesStore.lastNoteID(in: documents),
                                                     held: NotesStore.heldNoteIDs(in: desk, excluding: tile.id), tileID: tile.id)
        }
        return place(tile, overflow: overflow)
    }
    /// Adds `tile` beside the focused tile of the active workspace (or, with `overflow`, the next visible one with room).
    @discardableResult func place(_ tile: Tile, overflow: Bool) -> UUID? {
        let origin = visibleSpaces.firstIndex(of: desk.active) ?? 0
        for step in 0..<(overflow ? visibleSpaces.count : 1) {
            let index = visibleSpaces[(origin + step) % visibleSpaces.count]
            if desk.spaces[index].root == nil, WorkspaceLayoutMode.parse(config.wm?.workspaceLayout) == .floating, !isCompactLayout {
                desk.spaces[index].setMode(.floating, in: area)
            }
            if desk.spaces[index].add(tile, in: area) {
                desk.spaces[index].floatNewTile(tile.id, in: area); desk.scratchpad?.visible = false; desk.active = index
                desk.bringNewTileIntoSight(tile.id, in: area); editAddressID = tile.kind == .web && tile.address == nil ? tile.id : nil; dismiss(); return tile.id }
        }
        notice = "No room for another tile"
        Task { try? await Task.sleep(for: .milliseconds(600)); if notice == "No room for another tile" { notice = "" } }
        return nil
    }

    /// Inserts `tile` directly into `desk.spaces[index]` WITHOUT switching `desk.active`, dismissing panels,
    /// or stealing keyboard focus. If the focused leaf is too narrow to split again, splits the largest tile
    /// in that workspace so up to 7-8 tiled windows fit cleanly on any iPad display size.
    @discardableResult func placeSilently(_ tile: Tile, inWorkspace index: Int) -> UUID? {
        guard desk.spaces.indices.contains(index) else { return nil }
        let targetArea = (area.width >= 160 && area.height >= 100) ? area : CGRect(x: 0, y: 0, width: 1366, height: 1024)
        if desk.spaces[index].root == nil, WorkspaceLayoutMode.parse(config.wm?.workspaceLayout) == .floating, !isCompactLayout {
            desk.spaces[index].setMode(.floating, in: targetArea)
        }
        if desk.spaces[index].add(tile, in: targetArea) {
            desk.spaces[index].floatNewTile(tile.id, in: targetArea)
            return tile.id
        }
        // Fallback: split the largest splittable tile in the target workspace so 7-8 tiles fit cleanly in a balanced grid.
        let orderedByArea = desk.spaces[index].tiledFrames(in: targetArea)
            .sorted { ($0.1.width * $0.1.height) > ($1.1.width * $1.1.height) }
        for (candidate, _) in orderedByArea {
            desk.spaces[index].focus = candidate.id
            if desk.spaces[index].add(tile, in: targetArea) {
                desk.spaces[index].floatNewTile(tile.id, in: targetArea)
                return tile.id
            }
        }
        return nil
    }
    /// R24k w-L5: launches the configured GUI preset `name` (menu and AppGrid rows), as the Search list does.
    func openGameStream(preset: GameStreamPreset, directHost: String? = nil, directPort: UInt16? = nil, testPattern: Bool = false) {
        let hosts = config.hosts ?? []
        let singleHostID = hosts.count == 1 ? hosts.first?.id : nil
        let req = GameStreamRequest(
            name: preset.title,
            host: singleHostID,
            preset: preset,
            directHost: directHost,
            directPort: directPort,
            bitrateMbps: GameStreamBitrate.stored(),
            resolution: GameStreamResolution.stored(),
            testPattern: testPattern || preset == .testPattern
        )
        open(.gameStream, req.encoded(), overflow: true)
    }

    func openGUIApp(named name: String) {
        guard let preset = config.guiApps?.first(where: { $0.name == name }),
              let encoded = RemoteDisplayRequest(preset: preset).encode() else { return }
        open(.remoteDisplay, encoded, overflow: true)
    }
    var leader: WMLeader { config.wm?.leader ?? .option }
    var graveAsEscape: Bool {
        get { config.wm?.graveAsEscape ?? UserDefaults.standard.bool(forKey: GraveEscapePolicy.preferenceKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: GraveEscapePolicy.preferenceKey)
            var prefs = config.wm ?? WMPreferences()
            prefs.graveAsEscape = newValue
            config.wm = prefs
        }
    }
    var dictationHotkey: DictationHotkey {
        get {
            if let configured = config.wm?.dictationHotkey { return configured }
            if let raw = UserDefaults.standard.string(forKey: DictationHotkey.preferenceKey),
               let parsed = DictationHotkey(rawValue: raw) {
                return parsed
            }
            return .optionShiftX
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: DictationHotkey.preferenceKey)
            var prefs = config.wm ?? WMPreferences()
            prefs.dictationHotkey = newValue
            config.wm = prefs
        }
    }
    private var dictationTriggerDedup = DictationTriggerDeduplicator()
    @discardableResult
    func triggerDictationHotkey(
        _ hotkey: DictationHotkey,
        at timestamp: TimeInterval = CACurrentMediaTime(),
        routed: Bool = false
    ) -> Bool {
        if lock.isLocked { return false }
        DictationDiagnostics.shared.log("hotkey trigger=\(hotkey) configured=\(dictationHotkey) routed=\(routed)")
        guard dictationHotkey == hotkey else { return false }
        guard dictationTriggerDedup.shouldTrigger(at: timestamp) else { return false }
        run("voice-dictation", hardware: true, routed: routed)
        return true
    }
    @discardableResult
    func triggerCapsLockDictation(at timestamp: TimeInterval = CACurrentMediaTime(), routed: Bool = false) -> Bool {
        triggerDictationHotkey(.capsLock, at: timestamp, routed: routed)
    }
    var rightOptionHeld = false
    /// Where the shell's tile area sits in the window (its top-left), and the Dock's frame in that area (nil when
    /// tucked or off): the views record them so a trackpad swipe can tell what it starts over.
    var shellFrame = CGRect.zero
    var shellOrigin: CGPoint { shellFrame.origin }
    var dockFrame: CGRect?
    private lazy var deskSaveScheduler: DesktopSaveScheduler = DesktopSaveScheduler(onError: { [weak self] _ in
        Task { @MainActor [weak self] in
            self?.notice = "Workspace save failed"
        }
    })

    func flushDeskPersistence(sync: Bool = false) {
        if let displays {
            displays.flushPersistence(sync: sync)
        } else {
            deskSaveScheduler.flush(sync: sync)
        }
    }

    var dividerDragging = false {
        didSet {
            guard dividerDragging != oldValue else { return }
            if let displays {
                displays.setPersistencePaused(dividerDragging)
            } else {
                deskSaveScheduler.setPaused(dividerDragging)
            }
        }
    }
    /// Live Web tiles' surfaces (weak), so key routing knows whether Esc belongs to our chrome or to the page.
    let webSurfaces = NSMapTable<NSUUID, TileSurfaces>.strongToWeakObjects()
    /// Esc on the focused Web tile closes our address/find/console bar or a popup; otherwise WebKit gets it.
    var webWantsEscape: Bool {
        guard let tile = currentTile, tile.kind == .web else { return false }
        return webSurfaces.object(forKey: tile.id as NSUUID)?.wantsEscape == true
    }
    /// R22j zj-N2/N3: the focused web tile's page has its own dialog, modal or select menu open.
    var pageEscape: PageEscape {
        guard let tile = currentTile, tile.kind == .web else { return .none }
        return webSurfaces.object(forKey: tile.id as NSUUID)?.pageEscape ?? .none
    }
    /// R22j zj-N3: an Esc went to the page while it held one; a select menu is closed by it.
    func pageTookEscape() {
        guard let tile = currentTile, tile.kind == .web, let surfaces = webSurfaces.object(forKey: tile.id as NSUUID) else { return }
        surfaces.pageEscape = surfaces.pageEscape.afterEscape()
    }
    var webHasPopup: Bool {
        guard let tile = currentTile, tile.kind == .web else { return false }
        return webSurfaces.object(forKey: tile.id as NSUUID)?.browserContainer?.popupOverlays.isEmpty == false
    }
    /// A plain two-finger scroll pans the strip on an active, multi-column scrolling workspace with room to move.
    var stripOwnsTrackpadScroll: Bool {
        let space = desk.current
        guard desk.scratchpad?.visible != true, space.isScrolling, !space.isFullscreen,
              let count = space.root?.tiles.count else { return false }
        return ScrollingLayout.maxOffset(count: count, in: area) > 0
    }
    @Published var chordProbe: String?
    @Published var probeDelivered = false
    @Published private(set) var unavailableChords = Set(UserDefaults.standard.stringArray(forKey:"keyboard.systemChords") ?? [])

    func recordChord(_ key: BindingKey, available: Bool) {
        if available { unavailableChords.remove(key.signature) } else { unavailableChords.insert(key.signature) }
        UserDefaults.standard.set(Array(unavailableChords), forKey:"keyboard.systemChords")
        chordProbe = nil
        UIMenuSystem.main.setNeedsRebuild()
    }

    func probe(_ binding: BindingKey) -> Bool {
        guard panel == "Keybindings", leader == .cmdOption, chordProbe == binding.signature else { return false }
        probeDelivered = true
        return true
    }

    func match(_ code: UIKeyboardHIDUsage, flags: UIKeyModifierFlags, rightOption: Bool? = nil) -> BindingKey? {
        BindingKey.all.first { $0.matches(code, flags: flags, leader: leader, rightHeld: rightOption ?? rightOptionHeld) && handles($0) }
    }

    func handles(_ key: BindingKey) -> Bool {
        if leader == .cmdOption && unavailableChords.contains(key.signature)
            && !(panel == "Keybindings" && chordProbe == key.signature) { return false }
        if leader != .cmdOption && currentTile?.kind.isTerminalSurface == true && UserDefaults.standard.bool(forKey:"keyboard.optionArrows") {
            return ![UIKeyCommand.inputLeftArrow,UIKeyCommand.inputDownArrow,UIKeyCommand.inputUpArrow,UIKeyCommand.inputRightArrow].contains(key.input)
        }
        return true
    }
    func pasteTextIntoFocusedTile(_ text: String) {
        guard !text.isEmpty else { return }
        if let tile = currentTile, tile.kind.isTerminalSurface {
            NotificationCenter.default.post(
                name: Notification.Name("opad.quickTerminalInput"),
                object: tile.id,
                userInfo: ["data": Data(text.utf8)]
            )
            return
        }
        AppPasteboard.board.string = text
        UIApplication.shared.sendAction(#selector(UIResponderStandardEditActions.paste(_:)), to: nil, from: nil, for: nil)
    }

    /// What OPad last typed into each streamed app (a key or a dictation), so the next dictation knows whether it
    /// follows a word; nil after a key that is not text (Backspace, the arrows), which leaves the caret's neighbour unknown.
    var remoteLastTyped: [UUID: Character] = [:]

    /// Records a key OPad sent to a streamed app: printable text is the caret's new neighbour; anything else
    /// (Backspace, an arrow, a ⌘ or ⌃ chord) leaves it unknown.
    func remoteTyped(_ characters: String, flags: UIKeyModifierFlags, tile: UUID) {
        if flags.isDisjoint(with: [.command, .control]), characters.count == 1, let c = characters.first,
           !(c.unicodeScalars.first.map { CharacterSet.controlCharacters.contains($0) } ?? true),
           !(c.unicodeScalars.first.map { (0xF700...0xF8FF).contains($0.value) } ?? false) {
            remoteLastTyped[tile] = c
        } else {
            remoteLastTyped[tile] = nil
        }
    }

    /// A finished dictation: into the focused tile like typed text, spaced so it never glues onto the words before
    /// or after it (`DictationSpacing`).
    func insertDictation(_ text: String) {
        insertTextIntoFocusedTile(text, dictated: true)
    }

    func insertTextIntoFocusedTile(_ text: String, dictated: Bool = false) {
        guard !text.isEmpty else { return }
        if panel == nil, let tile = currentTile, tile.kind.isTerminalSurface {
            // A dictation is spaced by the session, which reads the character left of the terminal's cursor.
            var info: [String: Any] = ["data": Data(text.utf8)]
            if dictated {
                info["dictated"] = text
            }
            NotificationCenter.default.post(name: Notification.Name("opad.quickTerminalInput"), object: tile.id, userInfo: info)
            return
        }
        let activeWindow = sceneWindow ?? UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: { $0.isKeyWindow })
        // R24i t NEW-2: a Notes editor still holding first responder is not the focused web tile's; text goes by the
        // focused tile (its own chrome field, else its page), never into a note the user moved away from.
        if let activeWindow, let textInput = Self.firstResponderNativeTextInput(in: activeWindow),
           !(textInput is NotesEditorView && panel == nil && currentTile?.kind != .notes) {
            textInput.insertText(dictated ? DictationSpacing.spaced(text, before: Self.characterBeforeCaret(textInput)) : text)
            return
        }
        if panel == nil, let tile = currentTile, tile.kind == .web {
            NotificationCenter.default.post(
                name: Notification.Name("opad.webInsertText"),
                object: tile.id,
                userInfo: ["text": text, "dictated": dictated]
            )
            return
        }
        if let activeWindow, let keyInput = Self.firstResponderKeyInput(in: activeWindow) {
            if dictated, panel == nil, let tile = currentTile, tile.kind == .remoteDisplay {
                // A streamed app's caret is out of reach: what OPad last typed there stands in for its neighbour.
                let spaced = DictationSpacing.spaced(text, before: remoteLastTyped[tile.id])
                keyInput.insertText(spaced)
                remoteLastTyped[tile.id] = spaced.last
                return
            }
            keyInput.insertText(dictated ? DictationSpacing.trailing(text) : text)
            return
        }
        // Nothing to type into: paste it, through a local-only, short-lived pasteboard write that Clipboard Sync
        // skips and that puts the earlier clipboard back, so dictated text never leaves this iPad.
        let text = dictated ? DictationSpacing.trailing(text) : text
        AppPasteboard.transientPaste(text) {
            UIApplication.shared.sendAction(#selector(UIResponderStandardEditActions.paste(_:)), to: nil, from: nil, for: nil)
        }
    }

    /// Dismisses the active picker panel and inserts `text` directly into the focused input field (Terminal, WebView,
    /// Notes, or native text control), falling back to copying to the pasteboard if nothing editable is focused.
    func insertPickedText(_ text: String, noticeLabel: String? = nil) {
        guard !text.isEmpty else { return }
        let label = noticeLabel ?? text
        let targetTile = currentTile
        dismiss()
        if let tile = targetTile, tile.kind.isTerminalSurface {
            tileResponders.claimNow(tile.id)
            NotificationCenter.default.post(
                name: Notification.Name("opad.quickTerminalInput"),
                object: tile.id,
                userInfo: ["data": Data(text.utf8)]
            )
            return
        }
        if let tile = targetTile {
            _ = tileResponders.claimNow(tile.id)
        }
        if let tile = targetTile, tile.kind == .web {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                _ = self.tileResponders.claimNow(tile.id)
                NotificationCenter.default.post(
                    name: Notification.Name("opad.webInsertText"),
                    object: tile.id,
                    userInfo: ["text": text, "dictated": false, "pickedLabel": label]
                )
            }
            return
        }
        // Let SwiftUI unmount the picker search field before probing the underlying tile's first responder.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if let tile = targetTile {
                _ = self.tileResponders.claimNow(tile.id)
            }
            let activeWindow = self.sceneWindow ?? UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap(\.windows)
                .first(where: { $0.isKeyWindow })
            if let activeWindow, let textInput = Self.firstResponderNativeTextInput(in: activeWindow),
               !(textInput is NotesEditorView && self.panel == nil && self.currentTile?.kind != .notes) {
                textInput.insertText(text)
                return
            }
            if let activeWindow, let keyInput = Self.firstResponderKeyInput(in: activeWindow) {
                keyInput.insertText(text)
                return
            }
            AppPasteboard.board.string = text
            self.notice = "Copied \(label)"
        }
    }


    /// The character just before a text view's caret (or selection), nil at the start of the text.
    static func characterBeforeCaret(_ input: UIKeyInput) -> Character? {
        guard let input = input as? UITextInput, let range = input.selectedTextRange,
              let start = input.position(from: range.start, offset: -1),
              let span = input.textRange(from: start, to: range.start) else { return nil }
        return input.text(in: span)?.last
    }

    private static func firstResponderNativeTextInput(in view: UIView) -> UIKeyInput? {
        if view.isFirstResponder, (view is UITextField || view is UITextView), let input = view as? UIKeyInput {
            return input
        }
        for subview in view.subviews {
            if let found = firstResponderNativeTextInput(in: subview) { return found }
        }
        return nil
    }

    private static func firstResponderKeyInput(in view: UIView) -> UIKeyInput? {
        if view.isFirstResponder, let input = view as? UIKeyInput { return input }
        for subview in view.subviews {
            if let found = firstResponderKeyInput(in: subview) { return found }
        }
        return nil
    }

    /// ⌥⇧C: the focused window (or the whole workspace) as a PNG on the corner card. A card, toast or OSD on screen is
    /// hidden first and the shot waits two frames, so a second ⌥⇧C never captures the first one's card.
    func captureAndAnnotate(wholeWorkspace: Bool = false, then: ((CapturedMedia) -> Void)? = nil) {
        // Batch B c P1: hiding every overlay blinked the toasts off on each capture. Only one over the shot is hidden.
        var shown: [CaptureOverlay: CGRect] = [:]
        if capturePreview.shape != .hidden { shown[.card] = captureOverlayFrames[.card] ?? .infinite }
        // A Private tile's notification is never left in a capture: the whole column hides for the shot.
        if notifications.state.visible.contains(where: \.isPrivate) { shown[.toasts] = .infinite }
        else if !notifications.state.visible.isEmpty { shown[.toasts] = captureOverlayFrames[.toasts] ?? .infinite }
        if osd.content != nil { shown[.osd] = captureOverlayFrames[.osd] ?? .infinite }
        let target = sceneWindow.map { captureTarget(wholeWorkspace: wholeWorkspace, in: $0) } ?? .infinite
        let hide = CaptureOverlayCheck.hidden(shown: shown, target: target)
        guard !hide.isEmpty else {
            takeShot(wholeWorkspace: wholeWorkspace, then: then); return
        }
        var quiet = Transaction()
        quiet.disablesAnimations = true
        withTransaction(quiet) {
            if hide.contains(.card) { capturePreview.dismiss() }
            hiddenForShot = hide
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(50))
            guard let self else { return }
            self.takeShot(wholeWorkspace: wholeWorkspace, then: then)
            withTransaction(quiet) { self.hiddenForShot = [] }
        }
    }

    /// Hold ⌥⇧C → L / Omarchy Menu → Long Screenshot / Codex `/shot`:
    /// Captures the full scrollable terminal/Codex buffer or scrollable web page into one crisp PNG,
    /// saves it to `Documents/Captures/long-YYYYMMDD-HHMMSS.png`, copies PNG to clipboard, and opens Capture Corner.
    func captureLongScreenshot(forTileID explicitTileID: UUID? = nil) {
        if capturePreview.shape != .hidden { capturePreview.dismiss() }
        if let window = sceneWindow {
            let targetRect = captureTarget(wholeWorkspace: false, in: window)
            if CaptureAnnotate.containsSecureField(in: window, rect: targetRect) {
                notifications.post(title: "Capture blocked on secure input", kind: .warning)
                return
            }
        }

        let targetTile: Tile? = {
            if let explicitTileID {
                return desk.spaces.lazy.flatMap { ws in ws.root?.tiles ?? [] }.first(where: { $0.id == explicitTileID })
                    ?? (desk.scratchpad?.tile.id == explicitTileID ? desk.scratchpad?.tile : nil)
            }
            return currentTile
        }()

        guard let tile = targetTile else {
            captureAndAnnotate(wholeWorkspace: false)
            return
        }

        if (tile.kind == .terminal || tile.kind == .codex),
           let session = remote.sessions[tile.id],
           let rendered = LongScreenshotCapture.captureTerminal(session: session, theme: theme) {
            deliverLongScreenshot(image: rendered.image, detailLabel: "\(rendered.rowCount) rows")
            return
        }

        if tile.kind == .web,
           let surfaces = webSurfaces.object(forKey: tile.id as NSUUID),
           let web = surfaces.browserContainer?.activeWebView ?? surfaces.web {
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let rendered = await LongScreenshotCapture.captureWebView(web) {
                    self.deliverLongScreenshot(image: rendered.image, detailLabel: "\(rendered.sliceCount) screens")
                } else {
                    self.captureAndAnnotate(wholeWorkspace: false)
                }
            }
            return
        }

        captureAndAnnotate(wholeWorkspace: false)
    }

    private func deliverLongScreenshot(image: UIImage, detailLabel: String) {
        guard let png = image.pngData(), let cg = image.cgImage else {
            notifications.post(title: "Could not render long screenshot", kind: .error)
            return
        }
        let fileName = LongScreenshotRenderer.fileName()
        let capturesDir = documents.appendingPathComponent("Captures", isDirectory: true)
        var savedURL: URL? = nil
        do {
            try FileManager.default.createDirectory(at: capturesDir, withIntermediateDirectories: true)
            let dest = capturesDir.appendingPathComponent(fileName)
            try png.write(to: dest, options: [.atomic, .completeFileProtection])
            savedURL = dest
        } catch {
            // Still deliver to clipboard & Capture Corner even if disk write fails.
        }
        AppPasteboard.board.setData(png, forPasteboardType: "public.png")
        let media = CapturedMedia(
            kind: .image,
            data: png,
            width: cg.width,
            height: cg.height,
            name: fileName,
            fileURL: savedURL
        )
        showCapture(media)
        notifications.post(
            title: "Long screenshot saved",
            body: "\(cg.width)×\(cg.height) · \(detailLabel) · copied",
            kind: .confirmation
        )
    }

    /// ⌥⇧A: the keyboard way to annotate. With a card up, its capture opens in Pencil; otherwise a fresh capture does.
    func captureToPencil() {
        if let media = capturePreview.current, media.kind == .image {
            performCaptureAction(.annotate)
            return
        }
        captureAndAnnotate { [weak self] _ in self?.performCaptureAction(.annotate) }
    }

    /// ⌘⇧5 / ⌥⇧R: Start or stop native in-app OPad H.264 screen recording (zero system popups, Guided Access safe).
    func toggleScreenRecording() {
        screenRecorder.onFinished = { [weak self] media in
            guard let self else { return }
            self.notifications.post(title: "Screen recording saved", body: media.name, kind: .confirmation)
            self.showCapture(media)
        }
        screenRecorder.onError = { [weak self] message in
            self?.notifications.post(title: "Screen recording error", body: message, kind: .error)
        }
        if !screenRecorder.isRecording {
            if capturePreview.shape != .hidden { capturePreview.dismiss() }
            if screenRecorder.start(window: sceneWindow, documents: documents) {
                notifications.post(title: "Recording screen", body: "Press ⌘⇧5 or tap ● REC to stop", kind: .info)
            }
        } else {
            screenRecorder.stop()
        }
    }

    private func takeShot(wholeWorkspace: Bool, then: ((CapturedMedia) -> Void)?) {
        guard let window = sceneWindow else {
            notifications.post(title: "Capture unavailable", kind: .warning)
            return
        }
        let targetRect = captureTarget(wholeWorkspace: wholeWorkspace, in: window)
        if CaptureAnnotate.containsSecureField(in: window, rect: targetRect) {
            notifications.post(title: "Capture blocked on secure input", kind: .warning)
            return
        }
        guard let image = CaptureAnnotate.captureRegion(in: window, rect: targetRect) else {
            notifications.post(title: "Could not capture screen", kind: .error)
            return
        }
        guard let png = image.pngData(), let cg = image.cgImage else {
            notifications.post(title: "Could not capture screen", kind: .error)
            return
        }
        // The corner card: Annotate opens the sketch, Copy / Shared Folder / Board / Send act on the PNG.
        let media = CapturedMedia(kind: .image, data: png, width: cg.width, height: cg.height, name: CapturedMedia.fileName(kind: .image))
        showCapture(media)
        then?(media)
    }

    /// Where the toast stack, the capture card and the OSD sit in the window (set by ShellView as they lay out).
    enum CaptureOverlay: Hashable { case toasts, card, osd }
    var captureOverlayFrames: [CaptureOverlay: CGRect] = [:]

    /// The rect ⌥⇧C captures: the focused window (fullscreen, scratchpad, monocle or tiled), or the whole workspace.
    func captureTarget(wholeWorkspace: Bool, in window: UIWindow) -> CGRect {
        let origin = CGPoint(x: ShellGeometry.outerGap, y: (barHidden || barPosition == .bottom ? 0 : ShellGeometry.waybarHeight) + ShellGeometry.outerGap)
        let layoutRect = CGRect(origin: origin, size: area.size)
        let targetRect: CGRect
        // Batch B c P1: a fullscreen tile fills the window; its tiled frame was a blank or cropped slab.
        if desk.current.isFullscreen && desk.scratchpad?.visible != true {
            targetRect = window.bounds
        } else if wholeWorkspace {
            targetRect = layoutRect
        } else if let pad = desk.scratchpad, pad.visible {
            targetRect = Scratchpad.frame(in: area, monocle: pad.monocle).offsetBy(dx: origin.x, dy: origin.y)
        } else if desk.current.monocle {
            targetRect = layoutRect
        } else if let focused = desk.current.focus,
                  let frame = desk.current.root?.layout(in: area, gap: ShellGeometry.innerGap).first(where: { $0.0.id == focused })?.1 {
            targetRect = frame.offsetBy(dx: origin.x, dy: origin.y)
        } else {
            targetRect = layoutRect
        }
        return targetRect
    }

    func run(_ rawAction: String, hardware: Bool = false, routed: Bool = false) {
        let before = currentTile?.id
        let space = desk.active, hostBefore = desk.current.focus
        perform(rawAction, hardware: hardware, routed: routed)
        // R24j w-K1/K2/K3: whatever the action did, keys never stay on a window hidden under a pinned pop-out.
        if desk.focusCovered(in: area) { desk.keepFocusUncovered(from: desk.active == space ? hostBefore : nil, in: area) }
        // R24g f-N4: a key chord that moved focus hands first responder over inside the same key press, so the next
        // key already lands in the new tile (not in the old one until SwiftUI's next pass and a 50 ms retry).
        if (hardware || desk.active != space), let now = currentTile?.id, now != before, panel == nil, !lock.isLocked, !screensaver.isActive {
            tileResponders.claimNow(now)
        }
    }
    private func perform(_ rawAction: String, hardware: Bool, routed: Bool) {
        // The Walker palette is retired: every old entry point opens the AppGrid.
        let action = rawAction == "Command palette" ? "AppGrid" : rawAction
        if action == "lock" { lock.lock(); return }
        if lock.isLocked { return }
        if action == "Setup", let setupAgain { setupAgain(); return }
        if !routed, displays?.route(action, from: self, hardware: hardware) == true { return }
        if action == "display-focus" || action == "display-move" { return }
        if action == "probe-consumed" { return }
        if desk.guestTile != nil {
            if action == "close" {
                if let tile = desk.guestTile, tile.kind == .notes { closeNotes(tile.id) }
                desk.closeGuest()
                return
            }
            // R22h w-G1: a send moves the guest window itself; the active workspace's own focus is never closed.
            if action.hasPrefix("send"), let num = Int(action.dropFirst(4)), (1...9).contains(num) {
                flushNotes()
                desk.sendGuest(to: num - 1, in: area)
                return
            }
            // R22j w-J5: ⌥⌃O / ⌥⌃T while typing in a guest act on the guest (unpin it in its owner workspace, where it
            // tucks back), never on the hidden host window.
            if action == "popout-pin" || action == "popout-toggle", let tile = desk.guestTile, let owner = desk.guestOwner(of: tile.id) {
                desk.guest = nil
                desk.spaces[owner].togglePinnedPopout(tile.id, in: area)
                desk.uncoverFocus(in: area)
                showOSD(.message(glyph: "󰐄", text: "Unpinned"))
                return
            }
            if GuestFocus.ends(action) { desk.guest = nil; desk.uncoverFocus(in: area) }
        }
        if action == "Omarchy Menu" || action == "Clipboard" || action == "Plugin Store" || PickerPanels.names.contains(action) { hardwarePanel = hardware }
        if action == "Themes" || action == "Backgrounds" || action == "AppGrid" || action == "Omarchy Menu" { Theme.refresh() }
        if action == "terminal-escape", let tile = currentTile {
            if dictation.state.isListening { dictation.stopAndCommit(); return }
            NotificationCenter.default.post(name: Notification.Name("opad.quickTerminalInput"), object: tile.id, userInfo: ["data": Data([0x1b])])
            return
        }
        if action == "insert-backtick" {
            // R24i P1-1: into a page as a typed key (keydown, keypress, beforeinput, input, keyup), so its key filter
            // can refuse it; everywhere else as before.
            if panel == nil, currentTile?.kind == .web, let window = sceneWindow,
               ShellKeyTyper.webView(of: ShellKeyTyper.firstResponder(in: window)) != nil {
                window.performKey(.text("`"))
                return
            }
            insertTextIntoFocusedTile("`")
            return
        }
        if action == "escape" {
            if dictation.state.isListening { dictation.stopAndCommit(); return }
            if contextBarOpen { contextBarOpen = false; return }
            if titlebarMenu != nil { titlebarMenu = nil; return }
            if panel != nil { dismiss(); return }
            if let tile = currentTile, CaptureAnnotate.isCaptureTile(tile) {
                CaptureAnnotate.removeUnderlay(for: tile, in: documents)
                // R22h w-G1 audit: a guest capture closes in its owner workspace, never the active one's own focus.
                if desk.scratchpad?.visible == true { desk.scratchpad = nil }
                else if desk.guestTile?.id == tile.id { desk.closeGuest() }
                else { desk.current.close() }
                return
            }
            dismiss()
            return
        }
        if action == "terminal-zoom-in" { adjustTerminalFontSize(delta: 1); return }
        if action == "terminal-zoom-out" { adjustTerminalFontSize(delta: -1); return }
        if action == "terminal-zoom-reset" { resetTerminalFontSize(); return }
        if action == "remote-paste-image" {
            if let tile = currentTile, tile.kind == .remoteDisplay { guiStream.pasteImage(tileID: tile.id, from: AppPasteboard.board) }
            return
        }
        if action == "terminal-paste" {
            if let text = AppPasteboard.board.string, !text.isEmpty {
                clipboard.record(text, source: .pasteboardRead)
                pasteTextIntoFocusedTile(text)
            } else if let image = AppPasteboard.board.image {
                remote.send(image)
            } else {
                notifications.post(title: "Clipboard is empty", kind: .info)
            }
            return
        }
        if action == "terminal-clear", let tile = currentTile, tile.kind.isTerminalSurface {
            NotificationCenter.default.post(
                name: Notification.Name("opad.quickTerminalInput"),
                object: tile.id,
                userInfo: ["data": Data([0x0c])]
            )
            return
        }
        if action.hasPrefix("modal-") { keyEvent = (UUID(), action); return }
        if action.hasPrefix("web-") { webCommand = (UUID(), action); return }
        if action == "capture-annotate" || action == "capture-window" { dismiss(); captureAndAnnotate(wholeWorkspace: false); return }
        if action == "capture-workspace" { dismiss(); captureAndAnnotate(wholeWorkspace: true); return }
        if action == "capture-long" { dismiss(); captureLongScreenshot(); return }
        if action == ScreenRecorderPolicy.actionName { dismiss(); toggleScreenRecording(); return }
        if action == "capture-pencil" { dismiss(); captureToPencil(); return }
        if action == "capture-modes" { dismiss(); openCaptureModes(); return }
        if action == "cycle-wallpaper" { WallpaperCycler.cycle(wm: self); return }
        if action == "start-screensaver" { dismiss(); screensaver.startNow(); return }
        if action == "toggle-dnd" {
            let active = notifications.toggleDND()
            if !active { notifications.post(title: "Do Not Disturb off", kind: .info) }
            return
        }
        if action == "replay-notifications" { notifications.replayLast(); return }
        if action == "file-server-add-folder" {
            dismiss()
            FolderPicker.present { [weak self] url in
                self?.fileServer.addFolder(url)
                self?.notifications.post(title: "Sharing folder " + url.lastPathComponent, kind: .confirmation)
            }
            return
        }
        if action == "clipboard-push" { dismiss(); clipboardSync.pushNow(); return }
        if action == "clipboard-pull" { dismiss(); clipboardSync.pullNow(); return }
        if action == "voice-dictation" { dictation.toggle(source: hardware ? "hardware-chord" : "waybar-or-menu"); return }
        if action == "tailnet-connect" {
            dismiss()
            if tailscale.state.isWaitingForLogin {
                _ = tailscale.reopenLoginTileIfNeeded()
            } else if tailscale.isBackendAvailable {
                Task { [weak self] in
                    guard let self else { return }
                    do { try await self.tailscale.ensureStarted(config: self.config) }
                    catch { self.notice = error.localizedDescription }
                }
            } else {
                notice = TailscaleBuildSupport.unavailableMessage
                run("Settings / Hosts")
            }
            return
        }
        if action.hasPrefix("ws"), let num = Int(action.dropFirst(2)), (1...9).contains(num) {
            switchWorkspace(to: num - 1)
            return
        }
        if action.hasPrefix("workspace-preview-"), let num = Int(action.dropFirst("workspace-preview-".count)), (1...9).contains(num) {
            if workspacePreviewEnabled, desk.spaces[num - 1].root != nil {
                dismiss()
                workspaceHover.showImmediately(num - 1)
            }
            return
        }
        if action == "workspace-preview-dismiss" {
            workspaceHover.dismissImmediately()
            return
        }
        if action == "scratchpad" { desk.toggleScratchpad(defaultHost: config.hosts?.first?.id); dismiss(); return }
        if action == "move-scratchpad" {
            let guest = desk.guestTile != nil
            if !desk.moveScratchpad(in: area) {
                if desk.scratchpad?.visible == true { notice = "No room to return the scratchpad tile" }
                // R22i w-I1: a pinned pop-out from another workspace stays where it is.
                else if guest { notice = "A pop-out pinned from another workspace can't go to the scratchpad" }
            }
            dismiss()
            return
        }
        if desk.scratchpad?.visible == true {
            if action == "close" {
                if let tile = desk.scratchpad?.tile, CaptureAnnotate.isCaptureTile(tile) {
                    CaptureAnnotate.removeUnderlay(for: tile, in: documents)
                }
                // R24e f-N3: a scratchpad Notes closes with its last keys on disk, as a tiled one does.
                if let tile = desk.scratchpad?.tile, tile.kind == .notes { closeNotes(tile.id) }
                desk.scratchpad = nil; return
            }
            if action == "monocle" || action == "fullscreen" { desk.scratchpad?.monocle.toggle(); return }
            if action == "togglesplit" || action.hasPrefix("resize-") || action.hasPrefix("send") || Direction.allCases.contains(where: { action == $0.rawValue || action == "swap-" + $0.rawValue }) { return }
        }
        if action.hasPrefix("send"), let num = Int(action.dropFirst(4)), (1...9).contains(num) {
            // R22c w-NEW-W1: every send action ends here. With no window to move (nothing focused, or the target is this
            // workspace) it used to fall through to the default case and open a dead "send2" palette.
            guard num-1 != desk.active, let tile = currentTile else { return }
            if desk.spaces[num-1].add(tile, in: area) {
                desk.spaces[num-1].floatNewTile(tile.id, in: area)
                desk.current.close(); desk.current.pruneFloating(); desk.active = num-1
            }
            return
        }
        for d in Direction.allCases {
            if action == d.rawValue { desk.moveFocus(d, in: area); return }
            if action == "swap-" + d.rawValue { desk.current.move(d, in: area, swap: true); return }
            if action == "resize-" + d.rawValue {
                if !desk.current.resizeFocusedFloat(d, step: FloatingLayout.resizeStep, in: area) { desk.current.resize(d, step: 0.05, in: area) }
                return
            }
            if action == "resize-fine-" + d.rawValue {
                if !desk.current.resizeFocusedFloat(d, step: FloatingLayout.resizeStepFine, in: area) { desk.current.resize(d, step: 0.01, in: area) }
                return
            }
        }
        switch action {
        case "Settings / Hosts":
            if let settings = desk.current.root?.layout(in:area).first(where:{ $0.0.kind == .settings }) { desk.scratchpad?.visible = false; desk.current.focus = settings.0.id; dismiss() } else { open(.settings) }
        case "setup-tui": openSetupTUI()
        case "terminal":
            if OnDeviceLinux.shouldOpenNewTerminalInLocalLinux(documents: documents, config: config) {
                dismiss()
                open(.terminal, OnDeviceLinux.defaultAddress)
            } else if (config.hosts?.count ?? 0) > 1 {
                panel = "Connect"
            } else {
                open(.terminal, config.hosts?.first?.id)
            }
        case "web": open(.web)
        case PrivateBrowsing.action: place(PrivateBrowsing.tile(), overflow: false)
        case "pencil": open(.pencil)
        case "codex": open(.codex)
        case "files": open(.files)
        case "calculator": openCalculator()
        case GameVibes.panel:
            if openGameVibes() == nil {
                if panel == GameVibes.panel { dismiss() } else { preview = nil; panel = GameVibes.panel }
            }
        case BarSettings.toggleAction: setBarHidden(!barHidden)
        case "gui-app":
            if panel == "Linux GUI app" { dismiss() } else { preview = nil; panel = "Linux GUI app" }
        case "local-linux":
            if OnDeviceLinuxImageManager(documents: documents).hasInstalledOrStagedBundle() {
                dismiss()
                open(.terminal, OnDeviceLinux.defaultAddress)
            } else if panel == LocalLinuxCompanion.panelName {
                dismiss()
            } else {
                preview = nil; panel = LocalLinuxCompanion.panelName
            }
        case "game-stream":
            openGameStream(preset: .custom)
        case "game-stream-steam":
            openGameStream(preset: .steam)
        case "game-stream-heroic":
            openGameStream(preset: .heroic)
        case "notes":
            flushNotes()
            let held = NotesStore.heldNoteIDs(in: desk, excluding: UUID())
            open(.notes, NotesStore.openAddress(latest: NotesStore.lastNoteID(in: documents), held: held))
        case "close":
            if let tile = currentTile, tile.kind == .notes { closeNotes(tile.id) }
            if let tile = currentTile, CaptureAnnotate.isCaptureTile(tile) {
                CaptureAnnotate.removeUnderlay(for: tile, in: documents)
            }
            desk.current.close()
            if desk.current.root == nil {
                workspaceSnapshots.invalidate(workspace: desk.active)
            }
            desk.current.pruneFloating()
        case "tile-private":
            togglePrivate()
        case "layout", "layout-prev":
            guard !isCompactLayout else { notice = "Floating layout needs the full shell"; break }
            desk.current.setMode(desk.current.mode.next(backwards: action == "layout-prev"), in: area)
            notifyLayout(desk.current.mode)
        case "popout-toggle", "popout-pin":
            guard !isCompactLayout else { notice = "Pop-out needs the full shell"; break }
            if desk.current.isFloating, action == "popout-toggle", let id = desk.current.focus {
                // Floating workspace: the same key tiles a floating window or floats a tiled one, one window at a time.
                desk.current.toggleFloatSingle(id, in: area)
                showOSD(.message(glyph: "󰖲", text: desk.current.isTiledOnFloating(id) ? "Tiled" : "Floating"))
                break
            }
            guard desk.current.mode == .tiling, desk.current.focus != nil else { notice = "Pop-out works on a tiled workspace"; break }
            let pinning = action == "popout-pin"
            guard let id = desk.current.focus else { break }
            if pinning { desk.current.togglePinnedPopout(id, in: area) } else { desk.current.togglePopout(id, in: area) }
            let text = desk.current.isPinned(id) ? "Pinned" : desk.current.isPopped(id) ? "Floating" : "Tucked"
            do { showOSD(.message(glyph: pinning ? "󰐃" : "󰖲", text: text)) }
        case "dock":
            dockRevealed.toggle()
        case "tray":
            withAnimation(trayExpanded ? StockMotion.fadeOut : StockMotion.fadeIn) { trayExpanded.toggle() }
        case "minimize":
            if desk.current.isFloating, let id = desk.current.visibleFocus { desk.current.setMinimized(id, true) }
            else if !desk.current.isFloating, desk.current.visibleFocus != nil {
                // R22b w-NEW-3 / d-N10: no silent no-op. Tiled and scrolling windows have no titlebar to minimize into.
                notifications.post(title: MinimizeNotice.floatingOnly, replaceKey: MinimizeNotice.replaceKey, glyph: LayoutNotice.glyph)
            }
        case "unminimize":
            if let id = desk.current.floating?.minimized.last { desk.current.setMinimized(id, false) }
        case "monocle": desk.current.toggleMonocle()
        case "fullscreen": desk.current.toggleFullscreen()
        case "togglesplit": desk.current.toggleSplit(in: area)
        case "cycle-next": desk.current.cycleFocus(forward: true, skipping: desk.coveredTiles(in: area))
        case "cycle-prev": desk.current.cycleFocus(forward: false, skipping: desk.coveredTiles(in: area))
        case "minimal": showsHeaders.toggle(); UserDefaults.standard.set(showsHeaders, forKey: "chrome.headers")
        default:
            let target = BarPanelKind.panelName(for: action)
            if panel == target { dismiss() } else { preview = nil; panel = target }
        }
    }
}

final class ShellController: UIHostingController<AnyView> {
    private weak var directManager: WindowManager?
    private var launchScene: LaunchScene?
    private var manager: WindowManager? { launchScene?.manager ?? directManager }
    init(_ manager: WindowManager) {
        directManager = manager
        super.init(rootView: AnyView(ShellView(wm: manager)))
        installKeyboardSafeAreaObservers()
    }
    init(scene: LaunchScene) {
        launchScene = scene
        super.init(rootView: AnyView(ShellLaunchView(scene: scene, launch: .shared)))
        installKeyboardSafeAreaObservers()
    }
    @MainActor required dynamic init?(coder: NSCoder) { fatalError("Programmatic root") }
    override func viewDidLoad() {
        super.viewDidLoad()
        // The hosting view defaults to systemBackground (black in dark mode), which showed as a band in the top safe area.
        view.backgroundColor = Theme.current(UserDefaults.standard.string(forKey: "theme.id") ?? "builtin:tokyo-night").bg
        KioskChrome.refresh(self)
    }
    private var kioskTokens: [NSObjectProtocol] = []
    deinit { NotificationCenter.default.removeObserver(self); KioskChrome.stopObserving(kioskTokens) }
    // KioskChrome is the one answer; the nil children keep any hosted or representable child from overriding it.
    override var prefersStatusBarHidden: Bool { KioskChrome.hidesStatusBar }
    override var prefersHomeIndicatorAutoHidden: Bool { KioskChrome.hidesHomeIndicator }
    override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge { KioskChrome.deferredEdges }
    override var childForHomeIndicatorAutoHidden: UIViewController? { nil }
    override var childForScreenEdgesDeferringSystemGestures: UIViewController? { nil }
    override var childForStatusBarHidden: UIViewController? { nil }
    override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }
    override var canBecomeFirstResponder: Bool { true }
    private func installKeyboardSafeAreaObservers() {
        updateKeyboardSafeArea()
        WebFullscreenExit.shared.start()
        ShellKeyRestore.shared.start()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(hardwareKeyboardConnected), name: .GCKeyboardDidConnect, object: nil)
        center.addObserver(self, selector: #selector(hardwareKeyboardDisconnected), name: .GCKeyboardDidDisconnect, object: nil)
        center.addObserver(self, selector: #selector(hardwareKeyboardDisconnected), name: UIApplication.didBecomeActiveNotification, object: nil)
        kioskTokens = KioskChrome.observe(self)
    }
    @objc private func hardwareKeyboardConnected() {
        updateKeyboardSafeArea(hardwareKeyboardAttached: true)
    }
    @objc private func hardwareKeyboardDisconnected() {
        updateKeyboardSafeArea(hardwareKeyboardAttached: GCKeyboard.coalesced != nil)
    }
    func updateKeyboardSafeArea(hardwareKeyboardAttached: Bool = GCKeyboard.coalesced != nil) {
        safeAreaRegions = hardwareKeyboardAttached ? .container : [.container, .keyboard]
    }
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // The splash is this controller's first frame: ask for the home bar to stay hidden before the cover fades.
        KioskChrome.refresh(self)
        becomeFirstResponder()
    }
    /// R22i z NEW-2: everything `keyCommands` depends on. UIKit asks for the commands on every responder change (WebKit
    /// focus/blur on each held-Tab step); the array is rebuilt only when this changes, so the same commands come back.
    struct KeyCommandState: Equatable {
        var leader: WMLeader, unavailable: Set<String>, probe: String?, optionArrows: Bool
        var panel: String?, tile: TileKind?, contextBar: Bool, listening: Bool, capture: Bool
        var fullscreenEscapable: Bool, webWantsEscape: Bool, graveAsEscape: Bool
    }
    private(set) var keyCommandCache: (state: KeyCommandState, commands: [UIKeyCommand])?

    override var keyCommands: [UIKeyCommand]? {
        guard let manager, launchScene == nil || ShellLaunch.shared.acceptsDesktopInput else { return [] }
        let state = KeyCommandState(
            leader: manager.leader, unavailable: manager.unavailableChords, probe: manager.chordProbe,
            optionArrows: UserDefaults.standard.bool(forKey: "keyboard.optionArrows"),
            panel: manager.panel, tile: manager.currentTile?.kind, contextBar: manager.contextBarOpen,
            listening: manager.dictation.state.isListening,
            capture: manager.currentTile.map(CaptureAnnotate.isCaptureTile) == true,
            fullscreenEscapable: manager.panel == nil && FullscreenEscape.takes(fullscreen: manager.desk.current.isFullscreen,
                terminal: manager.currentTile?.kind.isTerminalSurface == true, chromeWantsEscape: manager.webWantsEscape, page: manager.pageEscape),
            webWantsEscape: manager.webWantsEscape, graveAsEscape: manager.graveAsEscape)
        if let cache = keyCommandCache, cache.state == state { return cache.commands }
        let commands = buildKeyCommands(manager)
        keyCommandCache = (state, commands)
        return commands
    }

    private func buildKeyCommands(_ manager: WindowManager) -> [UIKeyCommand] {
        // UIKit command registration cannot distinguish the two Option keys.
        // Only the HID route may claim shortcuts in right-Option mode.
        var bindings: [BindingKey] = manager.leader == .rightOption ? [] : BindingKey.all.filter(manager.handles).map { key in
            var result = key
            result.flags = key.effectiveFlags(manager.leader)
            return result
        }
        // Always claim ⌘⇧3, ⌘⇧4, and ⌘⇧5 with wantsPriorityOverSystemBehavior = true regardless of leader mode.
        bindings.append(contentsOf: SystemCaptureShortcut.keyCommands)
        let captureActive = manager.currentTile.map(CaptureAnnotate.isCaptureTile) == true
        let fullscreenEscapable = manager.panel == nil && FullscreenEscape.takes(fullscreen: manager.desk.current.isFullscreen,
            terminal: manager.currentTile?.kind.isTerminalSurface == true, chromeWantsEscape: manager.webWantsEscape, page: manager.pageEscape)
        if manager.panel != nil || manager.contextBarOpen || manager.dictation.state.isListening || captureActive || fullscreenEscapable || manager.webWantsEscape {
            let escAction: String
            if manager.panel == "Omarchy Menu" || manager.panel == "Clipboard" || manager.panel.map(PickerPanels.names.contains) == true {
                escAction = "modal-escape"
            } else if manager.panel != nil || manager.contextBarOpen || manager.dictation.state.isListening || captureActive {
                escAction = "escape"
            } else if fullscreenEscapable {
                escAction = "fullscreen"
            } else {
                escAction = "web-escape"
            }
            bindings.append(.init(code:.keyboardEscape,input:UIKeyCommand.inputEscape,action:escAction,flags:[]))
        }
        if manager.panel != nil {
            bindings += [.init(code:.keyboardUpArrow,input:UIKeyCommand.inputUpArrow,action:"modal-up",flags:[]),.init(code:.keyboardDownArrow,input:UIKeyCommand.inputDownArrow,action:"modal-down",flags:[])]
            if manager.panel.map(PickerPanels.names.contains) == true || manager.panel == "Omarchy Menu" {
                bindings += [.init(code:.keyboardLeftArrow,input:UIKeyCommand.inputLeftArrow,action:"modal-left",flags:[]),
                             .init(code:.keyboardRightArrow,input:UIKeyCommand.inputRightArrow,action:"modal-right",flags:[]),
                             .init(code:.keyboardPageUp,input:UIKeyCommand.inputPageUp,action:"modal-pageup",flags:[]),
                             .init(code:.keyboardPageDown,input:UIKeyCommand.inputPageDown,action:"modal-pagedown",flags:[])]
                if manager.panel.map(PickerPanels.carousels.contains) == true {
                    bindings.append(.init(code:.keyboardTab,input:"\t",action:"modal-tab",flags:[]))
                }
            }
        }
        if manager.currentTile?.kind == .web && manager.panel == nil {
            bindings += [.init(code:.keyboardL,input:"l",action:"web-url",flags:.command),
                         .init(code:.keyboardEqualSign,input:"=",action:"web-zoom-in",flags:.command),
                         .init(code:.keyboardHyphen,input:"-",action:"web-zoom-out",flags:.command),
                         .init(code:.keyboard0,input:"0",action:"web-zoom-reset",flags:.command),
                         .init(code:.keyboardC,input:"c",action:"web-copy-url",flags:[.command,.shift]),
                         .init(code:.keyboardPeriod,input:".",action:"web-stop",flags:.command),
                         .init(code:.keyboardF,input:"f",action:"web-find",flags:.command),
                         .init(code:.keyboardG,input:"g",action:"web-find-next",flags:.command),
                         .init(code:.keyboardG,input:"g",action:"web-find-prev",flags:[.command,.shift])]
        }
        if manager.currentTile?.kind.isTerminalSurface == true && manager.panel == nil {
            bindings.append(contentsOf: TerminalZoomShortcut.keyCommands)
        }
        if manager.graveAsEscape {
            bindings.append(.init(code:.keyboardGraveAccentAndTilde,input:"`",action:"insert-backtick",flags:.alternate))
        }
        return bindings.map { b in
            let c = UIKeyCommand(title:b.action,action:#selector(chord(_:)),input:b.input,modifierFlags:b.flags,propertyList:b.action)
            c.wantsPriorityOverSystemBehavior = b.action == "insert-backtick" || manager.leader != .cmdOption || !b.flags.contains(.alternate)
            return c
        }
    }
    /// R24j d-N1/N2: UIKit asks for `keyCommands` again only on a responder change, so a page modal or a re-opened
    /// select (no focus change) left the Esc → fullscreen command registered from before. UIKit validates a command
    /// here at press time: when our bar or the page wants Esc now, it declines and the key goes on to the page.
    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(chord(_:)), let cmd = sender as? UIKeyCommand, let manager,
           !Self.escapeCommandStands(action: cmd.propertyList as? String, input: cmd.input, manager: manager) {
            return false
        }
        return super.canPerformAction(action, withSender: sender)
    }

    /// False for the Esc → fullscreen command when, live, Esc belongs to our bar or the page.
    static func escapeCommandStands(action: String?, input: String?, manager: WindowManager) -> Bool {
        guard action == "fullscreen", input == UIKeyCommand.inputEscape else { return true }
        return manager.panel == nil && FullscreenEscape.takes(fullscreen: manager.desk.current.isFullscreen,
            terminal: manager.currentTile?.kind.isTerminalSurface == true, chromeWantsEscape: manager.webWantsEscape, page: manager.pageEscape)
    }

    @objc func chord(_ cmd: UIKeyCommand) {
        guard let manager, launchScene == nil || ShellLaunch.shared.acceptsDesktopInput, let action = cmd.propertyList as? String else { return }
        if let binding = BindingKey.all.first(where:{ $0.action == action && $0.input == cmd.input }) {
            if manager.probe(binding) { return }
            guard manager.leader != .rightOption, cmd.modifierFlags == binding.effectiveFlags(manager.leader),
                  manager.handles(binding) else { return }
        }
        manager.run(action,hardware:true)
    }
}
/// R24g f-N1: on the US layout ⌥E, ⌥I, ⌥U, ⌥N and ⌥` are dead keys. The shell runs those chords, but UIKit's keyboard
/// layout still arms the accent and composes it into the next key press ("ˆff" in Filter, "ô"/"ö" in a page or note).
/// R24h P0-3/4/5: the arm lasts exactly as long as UIKit's pending accent, until the next key press of any kind (Esc and
/// other chords included). That next key passes on to UIKit untouched when its text came through plain, so a page gets
/// its own keydown; when it carries the accent the shell performs it plainly: the letter, Return, Tab or Backspace, in a
/// page through the page's own key events (`WebKeyEmulation`).
@MainActor enum DeadKeyReset {
    static let usages: Set<UIKeyboardHIDUsage> = [.keyboardE, .keyboardI, .keyboardU, .keyboardN, .keyboardGraveAccentAndTilde]
    private(set) static var armed = false

    static func chordFired(_ code: UIKeyboardHIDUsage) {
        guard usages.contains(code) else { return }
        armed = true
        // A text input that shows the accent as marked text has it dropped here.
        if let input = HardwareKeyboardInput.firstResponder() as? UITextInput, input.markedTextRange != nil {
            input.setMarkedText("", selectedRange: NSRange(location: 0, length: 0))
            input.unmarkText()
        }
    }

    static func disarm() { armed = false }

    /// The first key press after a dead-key chord (and disarms): what the shell does with it.
    static func takeNext(_ code: UIKeyboardHIDUsage, key: UIKey, flags: UIKeyModifierFlags, terminal: Bool = false) -> DeadKeyFollow {
        guard armed else { return .passThrough }
        armed = false
        guard flags.isDisjoint(with: [.command, .control]) else { return .passThrough }
        return DeadKeyFollow.action(hid: Int(code.rawValue), characters: key.characters, ignoringModifiers: key.charactersIgnoringModifiers,
                                    terminal: terminal)
    }

    /// The plain text for the first text key after a dead-key chord (and disarms), or nil when it is not a letter-like key.
    static func takeNextPlain(_ code: UIKeyboardHIDUsage, characters: String, ignoring: String) -> String? {
        guard armed else { return nil }
        armed = false
        if case .text(let text) = DeadKeyFollow.action(hid: Int(code.rawValue), characters: characters, ignoringModifiers: ignoring) { return text }
        return nil
    }
}

/// R24h: a key the shell performs itself (a held key replayed after a chord, or the key after a dead-key chord) goes to
/// the first responder the way UIKit would have delivered it: a page gets real key events, a chrome field's Return
/// submits, a chrome field's Tab stays put, the terminal gets CR.
@MainActor enum ShellKeyTyper {
    enum Key: Equatable { case text(String), newline, tab, backspace }

    static func webView(of responder: UIResponder?) -> WKWebView? {
        var view = responder as? UIView
        while let current = view {
            if let web = current as? WKWebView { return web }
            view = current.superview
        }
        return nil
    }

    /// The first responder inside `window` (the shell's own window, even when another window is key).
    static func firstResponder(in window: UIWindow?) -> UIResponder? {
        let probed = HardwareKeyboardInput.firstResponder()
        guard let window else { return probed }
        if let probed, (probed as? UIView).map({ $0.window === window }) ?? true { return probed }
        func search(_ view: UIView) -> UIView? {
            if view.isFirstResponder { return view }
            for sub in view.subviews { if let found = search(sub) { return found } }
            return nil
        }
        return search(window)
    }

    /// Batch B r3 P0-1: a held caret move, played the way UITextView would (shift extends the selection).
    static func move(_ input: UIResponder & UITextInput, _ move: NavMove, extend: Bool) {
        guard let range = input.selectedTextRange else { return }
        let forward: Bool
        switch move {
        case .docEnd, .lineEnd, .right, .down, .wordRight: forward = true
        default: forward = false
        }
        let from = forward ? range.end : range.start
        let target: UITextPosition?
        switch move {
        case .docStart: target = input.beginningOfDocument
        case .docEnd: target = input.endOfDocument
        case .lineStart: target = input.tokenizer.position(from: from, toBoundary: .line, inDirection: .storage(.backward))
        case .lineEnd: target = input.tokenizer.position(from: from, toBoundary: .line, inDirection: .storage(.forward))
        case .wordLeft: target = input.tokenizer.position(from: from, toBoundary: .word, inDirection: .storage(.backward))
        case .wordRight: target = input.tokenizer.position(from: from, toBoundary: .word, inDirection: .storage(.forward))
        case .left: target = range.isEmpty || extend ? input.position(from: from, offset: -1) : range.start
        case .right: target = range.isEmpty || extend ? input.position(from: from, offset: 1) : range.end
        case .up: target = input.position(from: from, in: .up, offset: 1) ?? input.beginningOfDocument
        case .down: target = input.position(from: from, in: .down, offset: 1) ?? input.endOfDocument
        }
        guard let target else { return }
        let anchor = forward ? range.start : range.end
        input.selectedTextRange = extend
            ? (forward ? input.textRange(from: anchor, to: target) : input.textRange(from: target, to: anchor))
            : input.textRange(from: target, to: target)
        if let text = input as? UITextView { text.scrollRangeToVisible(text.selectedRange) }
    }

    /// True when the key went to a page (`webDone` runs once its script ran there).
    @discardableResult
    static func perform(_ key: Key, terminal: Bool, shift: Bool = false, in window: UIWindow? = nil,
                        webDone: (() -> Void)? = nil, fallback: (String) -> Void) -> Bool {
        let responder = firstResponder(in: window)
        if let web = webView(of: responder) {
            let emulated: WebKeyEmulation.Key
            switch key {
            case .text(let text): emulated = .text(text)
            case .newline: emulated = .enter
            case .tab: emulated = .tab
            case .backspace: emulated = .backspace
            }
            web.evaluateJavaScript(WebKeyEmulation.script(emulated, shift: shift)) { _, _ in
                MainActor.assumeIsolated { webDone?() }
            }
            return true
        }
        if let field = responder as? UITextField {
            switch key {
            case .newline: _ = field.delegate?.textFieldShouldReturn?(field)
            case .tab: break
            case .backspace: field.deleteBackward()
            case .text(let text): field.insertText(text)
            }
            return false
        }
        guard let input = responder as? UIKeyInput else {
            switch key {
            case .text(let text): fallback(text)
            case .newline: fallback(terminal ? "\r" : "\n")
            case .tab: fallback("\t")
            case .backspace: break
            }
            return false
        }
        switch key {
        case .text(let text): input.insertText(terminal ? text : text.replacingOccurrences(of: "\r", with: "\n"))
        case .newline: input.insertText(terminal ? "\r" : "\n")
        case .tab: input.insertText("\t")
        case .backspace: input.deleteBackward()
        }
        return false
    }
}

final class ShellWindow: UIWindow {
    var manager: WindowManager?
    weak var launch: ShellLaunch?
    private(set) lazy var workspaceGestures = WorkspaceGestureController(window: self)
    private var setupRightOption = false
    private var intercepted = HeldChordKeys<UIKeyboardHIDUsage>()
    private var lockGate = LockKeyGate<UIKeyboardHIDUsage>()
    private var wakeGate = WakeKeyGate<UIKeyboardHIDUsage>()
    private var modifierGuard = StaleModifierGuard<UIKeyboardHIDUsage>()
    /// R24g n-NEW-P0-1 / f-N4: chords wait for the keys UIKit still owes the Notes editor; keys after them wait too.
    /// R24h P0-2: `awaitFocus` holds what follows until the tile a chord focused can take the keys (bounded).
    enum HeldKey: Equatable { case chord(String), text(String), backspace, awaitFocus, nav(NavMove, shift: Bool) }
    private(set) var keyOrder = KeyOrder<HeldKey>()
    /// Omarchy-paced repeat for held Delete, Forward Delete and the arrows.
    let keyRepeater = KeyRepeatDriver()
    private var keyOrderObserver: NSObjectProtocol?
    private var keyOrderTimer: DispatchWorkItem?
    private var awaitStart: TimeInterval?
    /// R24h: a page that just took first responder back restores its focused field in the web process a beat later; a
    /// key UIKit hands it before then fires keydown but inserts nothing. Keys wait (and are then typed through the
    /// page's own key events) until a script round trip shows the page caught up.
    private var webSettling = false
    private var webSettleGeneration = 0
    static let webSettleCap: TimeInterval = 0.3

    private func settleWebFocus() {
        guard let manager, manager.panel == nil, let tile = manager.currentTile, tile.kind == .web,
              let surfaces = manager.webSurfaces.object(forKey: tile.id as NSUUID),
              surfaces.keyboardTarget == nil || surfaces.keyboardTarget == .page,
              let web = surfaces.web else { return }
        webSettleGeneration += 1
        let generation = webSettleGeneration
        webSettling = true
        let settled: () -> Void = { [weak self] in
            guard let self, self.webSettleGeneration == generation else { return }
            self.webSettling = false
            if self.keyOrder.holding { self.releaseKeyOrder() }
        }
        web.evaluateJavaScript("0") { _, _ in MainActor.assumeIsolated { settled() } }
        // A busy or hung page never holds the keyboard up for long.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.webSettleCap) { MainActor.assumeIsolated { settled() } }
    }
    static let notesTypedNotification = Notification.Name("opad.notesTyped")

    private func installKeyOrderObserver() {
        guard keyOrderObserver == nil else { return }
        keyOrderObserver = NotificationCenter.default.addObserver(forName: Self.notesTypedNotification, object: nil, queue: nil) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self else { return }
                // Batch B r4: the editor's own edits pay off Notes keys, a page's keydown report (object: its web view)
                // pays off page keys; one never counts for the other.
                guard self.keyOrder.arrived(at: CACurrentMediaTime(), from: note.object is NotesEditorView ? .notes : .page)
                else { return }
                // After the edit is applied (this is the editor's didChange), never inside it.
                if self.keyOrder.holding { DispatchQueue.main.async { [weak self] in self?.releaseKeyOrder() } }
            }
        }
    }

    /// Runs a hardware chord now, or queues it behind keys the Notes editor has not taken yet.
    func runOrdered(_ command: String) {
        guard let manager else { return }
        // Only text needs the page to catch up: a chord with nothing typed since cancels the wait and runs now.
        if webSettling, keyOrder.dropIfOnly(.awaitFocus) {
            webSettleGeneration += 1; webSettling = false; awaitStart = nil
        }
        keyOrder.beat(at: CACurrentMediaTime())
        guard keyOrder.admitChord(.chord(command), at: CACurrentMediaTime()) else { scheduleKeyOrderRelease(); return }
        let before = manager.currentTile?.id
        manager.run(command, hardware: true)
        // R24h P0-2: the chord focused a tile that has not mounted yet (⌥O): keys typed now wait for it.
        if manager.currentTile?.id != before { settleWebFocus() }
        if manager.currentTile?.id != before, !focusReady() {
            keyOrder.requeue([.awaitFocus])
            awaitStart = CACurrentMediaTime()
            scheduleKeyOrderRelease(after: HeldReplay.step)
        }
    }

    /// True when the focused tile holds (or just took) the keyboard, or is a kind that never registers a claim.
    func focusReady() -> Bool {
        // R24i t NEW-5: keys held for a tile never go into the lock screen; they wait for the unlock.
        if manager?.lock.isLocked == true { return false }
        guard let manager, manager.panel == nil, !manager.screensaver.isActive,
              let tile = manager.currentTile else { return true }
        let registers = [.notes, .terminal, .codex, .web].contains(tile.kind)
        guard HeldReplay.step(registers: registers, claimed: registers && manager.tileResponders.claimNow(tile.id), waited: 0) == .deliver
        else { return false }
        return !webSettling
    }

    /// A text key, seen before UIKit: held behind waiting chords (true = swallowed here), else counted if it goes to Notes.
    /// R24h P0-1: only a key that will edit the note is counted (never Backspace at its start, nor an ⌥ key).
    func orderTextKey(_ code: UIKeyboardHIDUsage, characters: String, alternate: Bool = false) -> Bool {
        let item: HeldKey = code == .keyboardDeleteOrBackspace ? .backspace
            : .text(characters)
        if let notifications = manager?.notifications {
            for id in FirstRunToasts.dismissedByTyping(notifications.state.visible) { notifications.dismiss(id: id) }
        }
        if !keyOrder.admitText(item) { return true }
        let responder = ShellKeyTyper.firstResponder(in: self)
        // R24i t NEW-3: keys replayed into a page through its key events are still on their way; a key UIKit would
        // hand the page now could overtake them, so it waits behind them.
        if replayInFlight > 0, ShellKeyTyper.webView(of: responder) != nil {
            keyOrder.hold(item)
            // Released when the last replay lands (`replayLanded`), or as a replay itself behind them at the cap.
            scheduleKeyOrderRelease(after: Self.replayHangCap)
            return true
        }
        if let editor = responder as? NotesEditorView,
           KeyOrder<HeldKey>.owesEdit(hid: Int(code.rawValue), alternate: alternate, editable: editor.isEditable,
                                      selection: editor.selectedRange) {
            installKeyOrderObserver()
            keyOrder.beat(at: CACurrentMediaTime())
            keyOrder.sent(at: CACurrentMediaTime(), patience: NotesLiveSync.defers(length: editor.textStorage.length)
                          ? KeyOrder<HeldKey>.bigNoteTimeout : KeyOrder<HeldKey>.timeout, to: .notes)
            startKeyOrderBeat()
        } else if ShellKeyTyper.webView(of: responder) != nil {
            // R24i t NEW-1/5: a key for a page is owed until the page's keydown reports it (BrowserPageHooks.keyScript),
            // so ⌥K or the lock right after it waits instead of taking the keyboard from under it.
            installKeyOrderObserver()
            keyOrder.beat(at: CACurrentMediaTime())
            keyOrder.sent(at: CACurrentMediaTime(), to: .page)
            startKeyOrderBeat()
        }
        return false
    }

    /// R24m k-N1: beats every 50 ms while keys are owed, so a main-thread stall (the big note's editor) shows up as a
    /// late beat and is not taken for quiet.
    private var keyOrderBeat: Timer?
    private func startKeyOrderBeat() {
        guard keyOrderBeat == nil else { return }
        let timer = Timer(timeInterval: 0.05, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                self.keyOrder.beat(at: CACurrentMediaTime())
                if self.keyOrder.pending == 0 { timer.invalidate(); self.keyOrderBeat = nil }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        keyOrderBeat = timer
    }

    /// R24i t NEW-3: page keys the replay sent through `evaluateJavaScript` that have not run yet.
    private(set) var replayInFlight = 0
    private var replayGeneration = 0

    /// R24o k-M3 order: how long replays in flight may hold new page keys before the page counts as hung. It was
    /// `webSettleCap` (0.3 s): in a key storm a replay's script was still queued past it, the hold was dropped, and a
    /// key UIKit then handed the page natively overtook it (w48r4 before w48r3). A live page answers far sooner.
    static let replayHangCap: TimeInterval = 2.0

    func replayedIntoPage() {
        replayInFlight += 1
        let generation = replayGeneration
        // A hung page never holds the keyboard up for long.
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.replayHangCap) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.replayGeneration == generation, self.replayInFlight > 0 else { return }
                self.replayInFlight = 0; self.replayGeneration += 1
                if self.keyOrder.holding { self.releaseKeyOrder() }
            }
        }
    }

    func replayLanded() {
        guard replayInFlight > 0 else { return }
        replayInFlight -= 1
        if replayInFlight == 0 {
            replayGeneration += 1
            if keyOrder.holding { releaseKeyOrder() }
        }
    }

    private func scheduleKeyOrderRelease(after wait: TimeInterval? = nil) {
        let delay = wait ?? keyOrder.patience + 0.01
        installKeyOrderObserver()
        guard keyOrderTimer == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            self?.keyOrderTimer = nil
            self?.releaseKeyOrder()
        }
        keyOrderTimer = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    /// Text the shell types for a held or plain-typed key: into the first responder (a note, the address bar, Find, a
    /// page field through its own key events, the terminal), else the focused tile's own route.
    func typeIntoFocus(_ text: String) {
        performKey(.text(text))
    }

    func performKey(_ key: ShellKeyTyper.Key, shift: Bool = false) {
        let terminal = manager?.panel == nil && manager?.currentTile?.kind.isTerminalSurface == true
        // R24i f-P0-1: SwiftTerm may still hold the dead key's accent as marked text, and its deleteBackward then only
        // drops that. Clear it and send DEL to the shell itself.
        if terminal, key == .backspace, let tile = manager?.currentTile, !hasNativeTextFieldFirstResponder(in: self) {
            if let input = ShellKeyTyper.firstResponder(in: self) as? UITextInput, input.markedTextRange != nil {
                input.setMarkedText("", selectedRange: NSRange(location: 0, length: 0))
                input.unmarkText()
            }
            NotificationCenter.default.post(name: Notification.Name("opad.quickTerminalInput"), object: tile.id,
                                            userInfo: ["data": Data([0x7f])])
            return
        }
        let toPage = ShellKeyTyper.perform(key, terminal: terminal, shift: shift, in: self,
                                           webDone: { [weak self] in self?.replayLanded() }) { [weak self] text in
            self?.manager?.insertTextIntoFocusedTile(text)
        }
        if toPage { replayedIntoPage() }
    }

    func releaseKeyOrder() {
        keyOrder.beat(at: CACurrentMediaTime())
        let items = keyOrder.release(at: CACurrentMediaTime())
        guard !items.isEmpty else {
            if keyOrder.holding { scheduleKeyOrderRelease() }
            return
        }
        keyOrderTimer?.cancel(); keyOrderTimer = nil
        replay(items)
    }

    /// Plays held items in order. A chord that focused a tile still mounting puts an `awaitFocus` in front of the rest;
    /// the rest go back in the queue (ahead of anything typed meanwhile) and are tried again every `HeldReplay.step`.
    /// Past `HeldReplay.wait` the text goes by the focused tile's own route, never to whatever held the keys before.
    private func replay(_ items: [HeldKey]) {
        var rest = ArraySlice(items)
        var byTileRoute = false
        while let item = rest.first {
            switch item {
            case .chord(let command):
                rest.removeFirst()
                let before = manager?.currentTile?.id
                manager?.run(command, hardware: true)
                byTileRoute = false
                if manager?.currentTile?.id != before { settleWebFocus() }
                if manager?.currentTile?.id != before, !focusReady() {
                    rest.insert(.awaitFocus, at: rest.startIndex)
                    awaitStart = CACurrentMediaTime()
                }
            case .awaitFocus:
                // R24i t NEW-5: the time locked does not count; held keys wait for the unlock.
                if manager?.lock.isLocked == true { awaitStart = CACurrentMediaTime() }
                let waited = CACurrentMediaTime() - (awaitStart ?? CACurrentMediaTime())
                let limit = manager?.currentTile?.kind == .notes ? HeldReplay.notesWait : HeldReplay.wait
                switch HeldReplay.step(registers: true, claimed: focusReady(), waited: waited, limit: limit) {
                case .deliver:
                    rest.removeFirst(); awaitStart = nil
                case .giveUp:
                    rest.removeFirst(); awaitStart = nil; byTileRoute = true
                case .wait:
                    keyOrder.requeue(Array(rest))
                    scheduleKeyOrderRelease(after: HeldReplay.step)
                    return
                }
            case .text(let text):
                rest.removeFirst()
                if byTileRoute {
                    let terminal = manager?.panel == nil && manager?.currentTile?.kind.isTerminalSurface == true
                    manager?.insertTextIntoFocusedTile(terminal ? text : text.replacingOccurrences(of: "\r", with: "\n"))
                } else if text == "\r" || text == "\n" { performKey(.newline) }
                else if text == "\t" { performKey(.tab) }
                else { performKey(.text(text)) }
            case .backspace:
                rest.removeFirst()
                if !byTileRoute { performKey(.backspace) }
            case .nav(let move, let shift):
                rest.removeFirst()
                if let input = ShellKeyTyper.firstResponder(in: self) as? (UIResponder & UITextInput) {
                    ShellKeyTyper.move(input, move, extend: shift)
                }
            }
        }
    }
    /// R24d f-2: GCKeyboard's word on a modifier, unless UIKit already saw that key come up (GCKeyboard lags ~0.1 s).
    private func gcHeld(_ keyboard: GCKeyboardInput, _ gc: GCKeyCode, _ usage: UIKeyboardHIDUsage) -> Bool {
        modifierGuard.trusts(usage, gcPressed: keyboard.button(forKeyCode: gc)?.isPressed == true)
    }
    private func releaseModifiersMissing(from flags: UIKeyModifierFlags) {
        if !flags.contains(.alternate) { modifierGuard.uikitPress(flagsLack: [.keyboardLeftAlt, .keyboardRightAlt]) }
        if !flags.contains(.shift) { modifierGuard.uikitPress(flagsLack: [.keyboardLeftShift, .keyboardRightShift]) }
        if !flags.contains(.control) { modifierGuard.uikitPress(flagsLack: [.keyboardLeftControl, .keyboardRightControl]) }
    }
    private func gcModifierFlags() -> UIKeyModifierFlags {
        guard let keyboard = GCKeyboard.coalesced?.keyboardInput else { return [] }
        var flags: UIKeyModifierFlags = []
        // Evaluate every key so each one's guard state stays current.
        let alt = [gcHeld(keyboard, .leftAlt, .keyboardLeftAlt), gcHeld(keyboard, .rightAlt, .keyboardRightAlt)]
        let shift = [gcHeld(keyboard, .leftShift, .keyboardLeftShift), gcHeld(keyboard, .rightShift, .keyboardRightShift)]
        let control = [gcHeld(keyboard, .leftControl, .keyboardLeftControl), gcHeld(keyboard, .rightControl, .keyboardRightControl)]
        if alt.contains(true) { flags.insert(.alternate) }
        if shift.contains(true) { flags.insert(.shift) }
        if control.contains(true) { flags.insert(.control) }
        return flags
    }
    private func gcRightOptionHeld() -> Bool {
        guard let keyboard = GCKeyboard.coalesced?.keyboardInput else { return false }
        return gcHeld(keyboard, .rightAlt, .keyboardRightAlt)
    }
    private struct RemoteKeyRecord {
        var usage: UIKeyboardHIDUsage
        var characters: String?
        var stripModifiers: Bool
    }
    private var remoteKeys: [UIKeyboardHIDUsage: RemoteKeyRecord] = [:]
    /// The capture key while it is down: let go before `threshold` and it captures; still down then and the card shows
    /// the mode list instead (and the key-up does nothing).
    final class CaptureHold {
        static let threshold: TimeInterval = 0.4
        let code: UIKeyboardHIDUsage
        var fired = false
        var timer: Task<Void, Never>?
        init(code: UIKeyboardHIDUsage) { self.code = code }
    }
    private(set) var captureHold: CaptureHold?

    func startCaptureHold(_ code: UIKeyboardHIDUsage, manager: WindowManager) {
        captureHold?.timer?.cancel()
        let hold = CaptureHold(code: code)
        hold.timer = Task { @MainActor [weak self, weak manager] in
            try? await Task.sleep(for: .milliseconds(Int(CaptureHold.threshold * 1000)))
            guard !Task.isCancelled, let self, self.captureHold === hold else { return }
            hold.fired = true
            manager?.run("capture-modes", hardware: true)
        }
        captureHold = hold
    }

    /// The capture key came up: a tap captures; after the list opened it does nothing.
    func endCaptureHold(_ code: UIKeyboardHIDUsage, cancelled: Bool) {
        guard let hold = captureHold, hold.code == code else { return }
        captureHold = nil
        hold.timer?.cancel()
        if !hold.fired, !cancelled { runOrdered("capture-annotate") }
    }

    /// Keys while the capture mode list is open: W F L R pick, arrows move, Return runs, Esc closes; the rest are held.
    static func captureModeKey(_ code: UIKeyboardHIDUsage) -> CaptureModePicker.Key {
        switch code {
        case .keyboardUpArrow, .keyboardLeftArrow: return .up
        case .keyboardDownArrow, .keyboardRightArrow, .keyboardTab: return .down
        case .keyboardReturnOrEnter, .keypadEnter, .keyboardSpacebar: return .enter
        case .keyboardEscape: return .escape
        case .keyboardW: return .letter("W")
        case .keyboardF: return .letter("F")
        case .keyboardS: return .letter("S")
        case .keyboardL: return .letter("L")
        case .keyboardH: return .letter("H")
        case .keyboardR: return .letter("R")
        default: return .other
        }
    }
    private var rightOptionTap = RightOptionTapTracker()
    private var controlTap = ControlTapTracker()

    override var editingInteractionConfiguration: UIEditingInteractionConfiguration { .none }

    override init(windowScene: UIWindowScene) {
        super.init(windowScene: windowScene)
        workspaceGestures.install()
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        workspaceGestures.install()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        workspaceGestures.install()
    }

    func cancelModifierTapTrackers() {
        rightOptionTap.cancel()
        controlTap.cancel()
    }
    func intercept(_ event: UIEvent) -> Bool {
        guard let presses = (event as? UIPressesEvent)?.allPresses, !presses.isEmpty else {
            return false
        }
        for press in presses {
            guard let key = press.key else { continue }
            let code = key.keyCode
            guard Self.isModifierKey(code) else {
                // R24e f-N4: a plain key's own UIKit flags settle any modifier UIKit saw down whose key-up is still in flight.
                if press.phase == .began { releaseModifiersMissing(from: key.modifierFlags.union(event.modifierFlags)) }
                continue
            }
            if press.phase == .began { modifierGuard.uikit(code, down: true) }
            else if press.phase == .ended || press.phase == .cancelled { modifierGuard.uikit(code, down: false) }
        }
        intercepted.observeLock(manager?.lock.isLocked == true)
        if let lock = manager?.lock, lock.isLocked || !lockGate.held.isEmpty {
            keyRepeater.cancel()
            // The lock owns every key while up (no hidden text field, so no iOS keypad): digits, Return, Esc, Backspace.
            // R22b p-N1/N2: a bare modifier going down never unlocks, and every press made under the lock (plus any new
            // press while one of those is still held) is swallowed with its key-up, so ⌥W unlocks without closing a window.
            let now = CACurrentMediaTime()
            var swallowed = false
            var passedUp = false
            for press in presses {
                guard let key = press.key else { continue }
                if press.phase == .began {
                    let locked = lock.isLocked
                    if lockGate.began(key.keyCode, locked: locked, at: now) {
                        swallowed = true
                        if locked, !Self.isModifierKey(key.keyCode) { lock.handleKey(Self.lockKey(key)) }
                    }
                } else if press.phase == .ended || press.phase == .cancelled {
                    // Still swallowed, but the key-up clears its key so the next ⌥⌃Q after unlocking is fresh (R22 C1).
                    if lockGate.ended(key.keyCode, locked: lock.isLocked, isModifier: Self.isModifierKey(key.keyCode)) {
                        swallowed = true; intercepted.release(key.keyCode)
                    } else if lock.isLocked {
                        // R22c p-NEW-2: the ⌃ of ⌥⌃Q went down before the lock; its key-up goes on to UIKit.
                        passedUp = true; intercepted.release(key.keyCode)
                    }
                } else if lock.isLocked || lockGate.held.contains(key.keyCode) {
                    swallowed = true
                }
            }
            if lock.isLocked { return swallowed || !passedUp }
            if swallowed {
                return true
            }
        }
        HardwareDictationMonitor.shared.attachIfNeeded()
        if let launch, !launch.acceptsDesktopInput {
            guard launch.phase == .setup, !launch.showSplash, let flow = launch.flow else { return true }
            return interceptSetup(presses, event: event, flow: flow)
        }
        guard let manager else { return false }
        if presses.contains(where: { $0.phase == .began }) {
            // R22b p-N3: the GCKeyboard monitor usually sees the waking key first and wakes the saver; its UIKit press
            // must still be swallowed, or Return as the wake key runs the terminal's pending command.
            let woke = manager.screensaver.recordKeyPress()
            let wakeKey = manager.screensaver.takeWakeKey()
            // R24g t-N1: inside a started saver's grace a key neither wakes it nor reaches the desk behind it.
            if woke || wakeKey || manager.screensaver.keyGraceHolds() {
                keyRepeater.cancel()
                // R22c p-NEW-1: hold the waking keys, so the W of ⌥W (pressed while ⌥ is still down) is swallowed too.
                let downs = presses.compactMap { $0.phase == .began ? $0.key?.keyCode : nil }
                wakeGate.woke(by: downs, at: CACurrentMediaTime())
                for code in downs { intercepted.press(code) }
                return true
            }
        }
        if !wakeGate.held.isEmpty {
            let now = CACurrentMediaTime()
            var swallowed = false
            for press in presses {
                guard let code = press.key?.keyCode else { continue }
                if press.phase == .began {
                    // R22d p-R22d-1: the lock chord still locks over the saver (⌥ wakes, ⌃Q locks). The keys held for the
                    // wake move to the lock's gate, so their key-ups stay swallowed as before (p-N1); every other chord
                    // (⌥W, ⌥Return, ⌥2) is still swallowed until the waking keys come up.
                    if let key = press.key, !Self.isModifierKey(code), wakeGate.began(code, at: now) {
                        let destination = manager.displays?.inputTarget(for: manager) ?? manager
                        let uikitFlags = key.modifierFlags.union(event.modifierFlags)
                        let rightOption = PressModifiers.rightOption(uikit: uikitFlags, rightDown: manager.rightOptionHeld || gcRightOptionHeld(),
                                                                     modifierKey: false)
                        var flags = hardwareFlags(key, event)
                        if rightOption { flags.insert(.alternate) }
                        if WakeKeyGate<UIKeyboardHIDUsage>.passesThrough(action: action(code, flags, destination, rightOption: rightOption)) {
                            for held in wakeGate.handOff() { _ = lockGate.began(held, locked: true, at: now) }
                            intercepted.press(code)
                            manager.run("lock", hardware: true)
                            return true
                        }
                        swallowed = true; intercepted.press(code)
                    } else if wakeGate.began(code, at: now) { swallowed = true; intercepted.press(code) }
                } else if press.phase == .ended || press.phase == .cancelled {
                    if wakeGate.ended(code) { swallowed = true; intercepted.release(code) }
                } else if wakeGate.held.contains(code) {
                    swallowed = true
                }
            }
            if swallowed { return true }
        }
        let now = CACurrentMediaTime()
        let hasOtherKeyDown = presses.contains { press in
            guard let code = press.key?.keyCode else { return false }
            return code != .keyboardRightAlt && (press.phase == .began || press.phase == .changed)
        }
        for press in presses where press.key?.keyCode == .keyboardRightAlt {
            if press.phase == .began {
                manager.rightOptionHeld = true
                let otherFlags = press.key!.modifierFlags.union(event.modifierFlags).intersection([.shift, .control, .command])
                let leftAltHeld = GCKeyboard.coalesced?.keyboardInput?.button(forKeyCode: .leftAlt)?.isPressed == true
                rightOptionTap.rightOptionDown(at: now, otherModifiersHeld: !otherFlags.isEmpty || leftAltHeld)
            } else if press.phase == .cancelled {
                manager.rightOptionHeld = false
                rightOptionTap.cancel()
            } else if press.phase == .ended {
                manager.rightOptionHeld = false
                if hasOtherKeyDown { rightOptionTap.otherKeyPressed() }
                let destination = manager.displays?.inputTarget(for: manager) ?? manager
                if rightOptionTap.rightOptionUp(at: now), destination.dictationHotkey == .rightOptionTap {
                    _ = destination.triggerDictationHotkey(.rightOptionTap, at: now, routed: true)
                }
            }
        }
        if hasOtherKeyDown {
            rightOptionTap.otherKeyPressed()
        }
        let hasNonControlKeyDown = presses.contains { press in
            guard let code = press.key?.keyCode else { return false }
            return !ControlTapTracker.isControlKey(code) && (press.phase == .began || press.phase == .changed)
        }
        for press in presses {
            guard let key = press.key, ControlTapTracker.isControlKey(key.keyCode) else { continue }
            if press.phase == .began {
                let otherFlags = key.modifierFlags.union(event.modifierFlags).intersection([.shift, .alternate, .command])
                let kb = GCKeyboard.coalesced?.keyboardInput
                let gcOtherModifierHeld =
                    kb?.button(forKeyCode: .leftAlt)?.isPressed == true ||
                    kb?.button(forKeyCode: .rightAlt)?.isPressed == true ||
                    kb?.button(forKeyCode: .leftShift)?.isPressed == true ||
                    kb?.button(forKeyCode: .rightShift)?.isPressed == true ||
                    kb?.button(forKeyCode: .leftGUI)?.isPressed == true ||
                    kb?.button(forKeyCode: .rightGUI)?.isPressed == true ||
                    manager.rightOptionHeld
                controlTap.controlDown(key.keyCode, at: now, otherModifiersHeld: !otherFlags.isEmpty || gcOtherModifierHeld)
            } else if press.phase == .cancelled {
                controlTap.cancel()
            } else if press.phase == .ended {
                if hasNonControlKeyDown { controlTap.otherKeyPressed() }
                let destination = manager.displays?.inputTarget(for: manager) ?? manager
                if controlTap.controlUp(key.keyCode, at: now), destination.dictationHotkey == .controlTap {
                    _ = destination.triggerDictationHotkey(.controlTap, at: now, routed: true)
                }
            }
        }
        if hasNonControlKeyDown {
            controlTap.otherKeyPressed()
        }
        if presses.contains(where: { $0.phase == .cancelled && $0.key == nil }) { resetModifiers() }
        // Held Delete and arrows repeat at Omarchy's pace; the system's slower repeats of that key are swallowed.
        let repeatTarget = manager.displays?.inputTarget(for: manager) ?? manager
        if keyRepeater.handle(presses, event: event, destination: repeatTarget, window: self,
                              flags: { [unowned self] key in
                                  var flags = hardwareFlags(key, event)
                                  if PressModifiers.rightOption(uikit: key.modifierFlags.union(event.modifierFlags),
                                                                rightDown: manager.rightOptionHeld || gcRightOptionHeld(),
                                                                modifierKey: false) { flags.insert(.alternate) }
                                  return flags
                              },
                              bound: { [unowned self] code, flags in
                                  action(code, flags, repeatTarget, rightOption: flags.contains(.alternate)) != nil
                              },
                              holding: keyOrder.holding) {
            return true
        }
        var consumed = false
        for press in presses {
            guard let key = press.key else { continue }
            let code = key.keyCode
            let destination = manager.displays?.inputTarget(for: manager) ?? manager
            if press.phase == .ended || press.phase == .cancelled {
                endCaptureHold(code, cancelled: press.phase == .cancelled)
                if intercepted.release(code) { consumed = true }
                if let record = remoteKeys.removeValue(forKey: code) {
                    if let tile = destination.currentTile, tile.kind == .remoteDisplay {
                        let upFlags: UIKeyModifierFlags = record.stripModifiers
                            ? []
                            : key.modifierFlags.union(event.modifierFlags).intersection([.alternate,.shift,.command,.control])
                        _ = destination.guiStream.deliverKey(
                            tileID: tile.id,
                            type: "keyup",
                            hidUsage: record.usage.rawValue,
                            characters: record.characters ?? key.characters,
                            flags: upFlags,
                            isRepeat: false
                        )
                    } else if let tile = destination.currentTile, tile.kind == .gameStream {
                        _ = destination.gameStream.deliverKey(
                            tileID: tile.id,
                            hidUsage: record.usage.rawValue,
                            pressed: false
                        )
                    }
                    consumed = true
                }
                continue
            }
            guard press.phase == .began || press.phase == .changed else { continue }
            // R24f f-N4: a plain key runs with UIKit's own flags; lagging GCKeyboard state never adds a modifier to it.
            let uikitFlags = key.modifierFlags.union(event.modifierFlags)
            let modifierKey = Self.isModifierKey(code)
            var flags = PressModifiers.flags(uikit: uikitFlags, gc: gcModifierFlags(), modifierKey: modifierKey)
            let rightOptionHeldNow = PressModifiers.rightOption(uikit: uikitFlags, rightDown: manager.rightOptionHeld || gcRightOptionHeld(),
                                                                modifierKey: modifierKey)
            if rightOptionHeldNow { flags.insert(.alternate) }
            // The capture mode list owns the keyboard while it is open (the preview and the pill never do).
            if manager.capturePreview.picker != nil, !modifierKey {
                if intercepted.press(code) || (press.phase == .changed && [.keyboardUpArrow, .keyboardDownArrow].contains(code)) {
                    manager.captureModeKey(Self.captureModeKey(code))
                }
                consumed = true
                continue
            }
            // R24h P0-3/4/5: the press right after an ⌥ dead-key chord. Any key press (Esc, another chord) ends UIKit's
            // pending accent, so it ends the arm too; only a key whose text carries the accent is performed by the shell.
            let deadFollow: DeadKeyFollow = press.phase == .began && !modifierKey
                ? DeadKeyReset.takeNext(code, key: key, flags: flags,
                                        terminal: destination.panel == nil && destination.currentTile?.kind.isTerminalSurface == true) : .passThrough
            if code == .keyboardCapsLock && flags.isEmpty && destination.dictationHotkey == .capsLock {
                let fresh = intercepted.press(code)
                if fresh {
                    _ = destination.triggerDictationHotkey(.capsLock, at: now, routed: true)
                }
                consumed = true
                continue
            }
            let graveAction = GraveEscapePolicy.translate(code: code, flags: flags, enabled: destination.graveAsEscape)
            if graveAction == .literalBacktick {
                // R24h P0-5: ⌥` is a dead key like ⌥E/I/U/N; the backtick it inserts leaves UIKit's grave pending.
                if press.phase == .began { DeadKeyReset.chordFired(code) }
                if destination.panel == nil, let tile = destination.currentTile, tile.kind == .remoteDisplay,
                   destination.guiStream.deliverKey(
                       tileID: tile.id,
                       type: "keydown",
                       hidUsage: UIKeyboardHIDUsage.keyboardGraveAccentAndTilde.rawValue,
                       characters: "`",
                       flags: [],
                       isRepeat: press.phase == .changed
                   ) {
                    remoteKeys[code] = RemoteKeyRecord(usage: .keyboardGraveAccentAndTilde, characters: "`", stripModifiers: true)
                    consumed = true
                    continue
                }
                if destination.panel == nil, let tile = destination.currentTile, tile.kind == .gameStream,
                   destination.gameStream.deliverKey(
                       tileID: tile.id,
                       hidUsage: UIKeyboardHIDUsage.keyboardGraveAccentAndTilde.rawValue,
                       pressed: true
                   ) {
                    remoteKeys[code] = RemoteKeyRecord(usage: .keyboardGraveAccentAndTilde, characters: "`", stripModifiers: true)
                    consumed = true
                    continue
                }
                let fresh = intercepted.press(code)
                if fresh {
                    manager.run("insert-backtick", hardware: true)
                }
                consumed = true
                continue
            }
            if graveAction == .escape {
                if let command = action(.keyboardEscape, [], destination, rightOption: rightOptionHeldNow) {
                    let fresh = intercepted.press(code)
                    if fresh {
                        manager.run(command, hardware: true)
                    }
                    consumed = true
                    continue
                }
                if destination.panel == nil, let tile = destination.currentTile, tile.kind == .remoteDisplay,
                   destination.guiStream.deliverKey(
                       tileID: tile.id,
                       type: "keydown",
                       hidUsage: UIKeyboardHIDUsage.keyboardEscape.rawValue,
                       characters: "",
                       flags: [],
                       isRepeat: press.phase == .changed
                   ) {
                    remoteKeys[code] = RemoteKeyRecord(usage: .keyboardEscape, characters: "", stripModifiers: true)
                    consumed = true
                    continue
                }
                if destination.panel == nil, let tile = destination.currentTile, tile.kind == .gameStream,
                   destination.gameStream.deliverKey(
                       tileID: tile.id,
                       hidUsage: UIKeyboardHIDUsage.keyboardEscape.rawValue,
                       pressed: true
                   ) {
                    remoteKeys[code] = RemoteKeyRecord(usage: .keyboardEscape, characters: "", stripModifiers: true)
                    consumed = true
                    continue
                }
                let fresh = intercepted.press(code)
                if fresh {
                    manager.run(destination.currentTile?.kind.isTerminalSurface == true ? "terminal-escape" : "escape", hardware: true)
                }
                consumed = true
                continue
            }
            if destination.panel == nil,
               destination.currentTile?.kind == .web,
               code == .keyboardV,
               flags == .command,
               !hasNativeTextFieldFirstResponder(in: destination.sceneWindow ?? self) {
                let board = AppPasteboard.board
                if board.hasImages {
                    let fresh = intercepted.press(code)
                    if fresh {
                        manager.run("web-paste-image", hardware: true)
                    }
                    consumed = true
                    continue
                } else if board.hasStrings || board.hasURLs {
                    if press.phase == .began {
                        manager.run("web-paste-text-fallback", hardware: true)
                    }
                }
            }
            // Cmd+V with an image into a streamed Linux app: the image goes to the host's X11 CLIPBOARD, then Ctrl+V.
            // Text-only clipboards keep going to the app as before.
            if destination.panel == nil,
               destination.currentTile?.kind == .remoteDisplay,
               code == .keyboardV,
               flags == .command,
               AppPasteboard.board.hasImages {
                if intercepted.press(code) { destination.run("remote-paste-image", hardware: true) }
                consumed = true
                continue
            }
            let command = action(code, flags, destination, rightOption: rightOptionHeldNow)
            if command == "capture-annotate" && code == .keyboardC {
                // Tap to capture, hold for the mode list: decided at key-up or at the hold threshold.
                if intercepted.press(code) { startCaptureHold(code, manager: manager) }
                if press.phase == .began, flags.contains(.alternate) { DeadKeyReset.chordFired(code) }
                consumed = true
            } else if let command {
                let fresh = intercepted.press(code)
                if fresh || command.hasPrefix("resize-") || Direction.allCases.contains(where: { command == $0.rawValue || command == "swap-" + $0.rawValue }) {
                    runOrdered(command)
                }
                if press.phase == .began, flags.contains(.alternate) { DeadKeyReset.chordFired(code) }
                consumed = true
            } else if destination.panel == nil, let tile = destination.currentTile, tile.kind == .remoteDisplay,
                      destination.guiStream.deliverKey(tileID: tile.id, type: "keydown", hidUsage: code.rawValue, characters: key.characters, flags: flags, isRepeat: press.phase == .changed) {
                remoteKeys[code] = RemoteKeyRecord(usage: code, characters: nil, stripModifiers: false)
                destination.remoteTyped(key.characters, flags: flags, tile: tile.id)
                consumed = true
            } else if destination.panel == nil, let tile = destination.currentTile, tile.kind == .gameStream,
                      destination.gameStream.deliverKey(tileID: tile.id, hidUsage: code.rawValue, pressed: true) {
                remoteKeys[code] = RemoteKeyRecord(usage: code, characters: nil, stripModifiers: false)
                consumed = true
            } else if destination !== manager, manager.displays?.relay(key.keyCode, text: key.characters, flags: flags, to: destination) == true {
                intercepted.press(code)
                consumed = true
            } else if deadFollow != .passThrough {
                // R24g f-N1 / R24h P0-3: the key after an ⌥ dead-key chord is performed plain, never composed with the
                // accent: a letter, Return (submit / newline / CR), Tab, Backspace; in a page through its key events.
                intercepted.press(code)
                let shift = flags.contains(.shift)
                switch deadFollow {
                case .text(let text): if keyOrder.holding { _ = keyOrder.admitText(.text(text)) } else { performKey(.text(text), shift: shift) }
                case .newline: if keyOrder.holding { _ = keyOrder.admitText(.text("\r")) } else { performKey(.newline, shift: shift) }
                case .tab: if keyOrder.holding { _ = keyOrder.admitText(.text("\t")) } else { performKey(.tab, shift: shift) }
                case .backspace: if keyOrder.holding { _ = keyOrder.admitText(.backspace) } else { performKey(.backspace) }
                case .passThrough: break
                }
                consumed = true
            } else if (press.phase == .began || press.phase == .changed),
                      ChromeTabTrap.traps(hid: Int(code.rawValue), command: flags.contains(.command), control: flags.contains(.control),
                                          alternate: flags.contains(.alternate)),
                      HardwareKeyboardInput.firstResponder() is HardwareQuietTextField {
                // R24h P0-8: Tab / Shift+Tab in the address bar, Find or Filter stays there; UIKit's focus navigation
                // moved the keys to another tile while this one still looked focused.
                intercepted.press(code)
                consumed = true
            } else if press.phase == .began, keyOrder.holding, destination === manager, manager.panel == nil,
                      manager.currentTile?.kind == .notes,
                      let move = NavMove.of(hid: Int(code.rawValue), command: flags.contains(.command),
                                                           alternate: flags.contains(.alternate), control: flags.contains(.control)) {
                // Batch B r3 P0-1: ⌘↑ or an arrow typed while the note ⌥O opened is still loading waits with the text
                // and moves the caret once the editor holds the keys; UIKit had no responder for it and dropped it.
                intercepted.press(code)
                _ = keyOrder.admitText(.nav(move, shift: flags.contains(.shift)))
                scheduleKeyOrderRelease()
                consumed = true
            } else if press.phase == .began,
                      KeyOrder<HeldKey>.isTextKey(hid: Int(code.rawValue), command: flags.contains(.command), control: flags.contains(.control)),
                      orderTextKey(code, characters: key.characters, alternate: flags.contains(.alternate)) {
                // R24g f-N4: typed after a chord that is still waiting; it follows that chord, in order.
                intercepted.press(code)
                consumed = true
            }
        }
        return consumed
    }
    /// Keyboard navigation inside a bar dropdown (A04); Esc is handled above as the shared panel escape.
    /// Esc inside a panel: menus, pickers and Clipboard first clear their query (`modal-escape`), everything else just closes.
    static func escapeAction(panel: String) -> String {
        panel == "Omarchy Menu" || panel == "Clipboard" || PickerPanels.names.contains(panel) ? "modal-escape" : "escape"
    }
    static func barPanelKey(_ code: UIKeyboardHIDUsage, _ flags: UIKeyModifierFlags) -> BarPanelKeyAction? {
        switch (code, flags) {
        case (.keyboardUpArrow, []): .up
        case (.keyboardDownArrow, []): .down
        case (.keyboardLeftArrow, []): .left
        case (.keyboardRightArrow, []): .right
        case (.keyboardReturnOrEnter, []), (.keypadEnter, []), (.keyboardSpacebar, []): .activate
        case (.keyboardTab, []): .nextPanel
        case (.keyboardTab, .shift): .previousPanel
        case (.keyboardM, []): .mute
        case (.keyboardOpenBracket, []): .prevMonth
        case (.keyboardCloseBracket, []): .nextMonth
        case (.keyboardOpenBracket, .shift): .prevYear
        case (.keyboardCloseBracket, .shift): .nextYear
        case (.keyboardT, []): .today
        case (.keyboardW, []): .weekStart
        default: nil
        }
    }

    /// The chord's modifiers from UIKit and the hardware keyboard (a swallowed ⌥ or ⌃ never reaches UIKit's flags).
    private func hardwareFlags(_ key: UIKey, _ event: UIEvent) -> UIKeyModifierFlags {
        PressModifiers.flags(uikit: key.modifierFlags.union(event.modifierFlags), gc: gcModifierFlags(),
                             modifierKey: Self.isModifierKey(key.keyCode))
    }

    /// Shift, Control, Option, Command and Caps Lock: keys that never act on the lock by themselves (R22b p-N1).
    static func isModifierKey(_ code: UIKeyboardHIDUsage) -> Bool {
        [.keyboardLeftShift, .keyboardRightShift, .keyboardLeftControl, .keyboardRightControl, .keyboardLeftAlt,
         .keyboardRightAlt, .keyboardLeftGUI, .keyboardRightGUI, .keyboardCapsLock].contains(code)
    }

    static func lockKey(_ key: UIKey) -> LockKeyInput {
        switch key.keyCode {
        case .keyboardReturnOrEnter, .keypadEnter: return .returnKey
        case .keyboardEscape: return .escape
        case .keyboardDeleteOrBackspace: return .backspace
        default:
            let text = key.charactersIgnoringModifiers
            if text.isEmpty { return .other }
            return .character(text, control: key.modifierFlags.contains(.control))
        }
    }
    private func interceptSetup(_ presses: Set<UIPress>, event: UIEvent, flow: SetupFlow) -> Bool {
        for press in presses where press.key?.keyCode == .keyboardRightAlt {
            setupRightOption = press.phase != .ended && press.phase != .cancelled
        }
        func editing(_ view: UIView) -> Bool {
            if view.isFirstResponder && view is UIKeyInput { return true }
            return view.subviews.contains(where: editing)
        }
        var consumed = false
        for press in presses {
            guard let key = press.key else { continue }
            let code = key.keyCode
            if press.phase == .ended || press.phase == .cancelled {
                if intercepted.release(code) { consumed = true }
                continue
            }
            guard press.phase == .began || press.phase == .changed else { continue }
            var flags = key.modifierFlags.union(event.modifierFlags).intersection([.command,.alternate,.control,.shift])
            let input = GCKeyboard.coalesced?.keyboardInput
            let right = setupRightOption || input?.button(forKeyCode: .rightAlt)?.isPressed == true
            if right || input?.button(forKeyCode: .leftAlt)?.isPressed == true { flags.insert(.alternate) }
            let name: String?
            if code == .keyboardSpacebar && flags == (flow.leader == .cmdOption ? [.command,.alternate] : [.alternate]) &&
                (flow.leader != .rightOption || right) { name = "leader" }
            else if (flags == .control && code == .keyboardOpenBracket) || (flags == .command && code == .keyboardPeriod) { name = "soft-back" }
            else if flags == .shift && code == .keyboardS && !editing(self) { name = "start-now" }
            else if !flags.isEmpty { name = nil }
            else {
                switch code {
                case .keyboardEscape: name = "back"
                case .keyboardReturnOrEnter: name = editing(self) ? nil : "return"
                case .keyboardTab: name = "tab"
                case .keyboardUpArrow: name = "up"
                case .keyboardDownArrow: name = "down"
                case .keyboardS where !editing(self): name = "skip"
                case .keyboardSpacebar where !editing(self): name = "space"
                default: name = nil
                }
            }
            if let name {
                if intercepted.press(code) { flow.keyEvent = (UUID(), name) }
                consumed = true
            } else if flags.contains(.alternate) { intercepted.press(code); consumed = true }
        }
        return consumed
    }
    private func hasNonEmptyTextInput(in view: UIView? = nil) -> Bool {
        let root = view ?? self
        if let field = root as? UITextField, field.isFirstResponder {
            return !(field.text ?? "").isEmpty
        }
        return root.subviews.contains { hasNonEmptyTextInput(in: $0) }
    }
    private func hasNativeTextFieldFirstResponder(in view: UIView? = nil) -> Bool {
        let root = view ?? self
        if root.isFirstResponder && (root is UITextField || root is UITextView) {
            return true
        }
        return root.subviews.contains { hasNativeTextFieldFirstResponder(in: $0) }
    }
    func resetModifiers() {
        setupRightOption = false
        manager?.rightOptionHeld = false
        rightOptionTap.cancel()
        controlTap.cancel()
        workspaceGestures.reset()
        intercepted.removeAll()
        wakeGate.reset()
        remoteKeys.removeAll()
    }
    private func action(_ code: UIKeyboardHIDUsage, _ flags: UIKeyModifierFlags, _ manager: WindowManager, rightOption: Bool) -> String? {
        if let sysCapture = SystemCaptureShortcut.action(code: code, flags: flags) { return sysCapture }
        let escapeAlias = (code == .keyboardOpenBracket && flags == .control) || (code == .keyboardPeriod && flags == .command)
        if escapeAlias {
            if manager.panel == "Omarchy Menu" || manager.panel == "Clipboard" || manager.panel.map(PickerPanels.names.contains) == true { return "modal-escape" }
            if manager.panel != nil { return "escape" }
            if manager.currentTile?.kind == .remoteDisplay { return nil }
            if manager.currentTile?.kind == .web {
                if manager.webWantsEscape { return "web-escape" }
                // Cmd+. stops a load (Safari); Ctrl+[ with nothing of ours open reaches the page.
                return code == .keyboardPeriod ? "web-stop" : nil
            }
            return manager.currentTile?.kind.isTerminalSurface == true ? "terminal-escape" : "escape"
        }
        if let panel = manager.panel {
            if code == .keyboardEscape { return Self.escapeAction(panel: panel) }
            if BarPanelKind(rawValue: panel) != nil, let key = Self.barPanelKey(code, flags) { return key.rawValue }
            let isPicker = PickerPanels.names.contains(panel)
            if isPicker || ["Omarchy Menu","Connect","Linux GUI app","Clipboard"].contains(panel) {
                switch (code,flags) {
                case (.keyboardDownArrow,[]),(.keyboardN,.control): return "modal-down"
                case (.keyboardUpArrow,[]),(.keyboardP,.control): return "modal-up"
                case (.keyboardReturnOrEnter,[]): return "modal-return"
                case (.keyboardLeftArrow,[]) where panel == "Omarchy Menu" || isPicker: return "modal-left"
                case (.keyboardRightArrow,[]) where panel == "Omarchy Menu" || isPicker: return "modal-right"
                case (.keyboardPageUp,[]) where panel == "Omarchy Menu" || isPicker: return "modal-pageup"
                case (.keyboardPageDown,[]) where panel == "Omarchy Menu" || isPicker: return "modal-pagedown"
                case (.keyboardTab,[]) where PickerPanels.carousels.contains(panel): return "modal-tab"
                case (.keyboardReturnOrEnter,.shift) where panel == "Clipboard": return "modal-shift-return"
                case (.keyboardDeleteOrBackspace,[]) where panel == "Clipboard" && !hasNonEmptyTextInput(): return "modal-delete"
                case (.keyboardDeleteForward,[]) where panel == "Clipboard": return "modal-delete"
                default: break
                }
            }
        } else if code == .keyboardEscape && (manager.contextBarOpen || manager.titlebarMenu != nil || manager.dictation.state.isListening || manager.currentTile.map(CaptureAnnotate.isCaptureTile) == true) {
            return "escape"
        } else if FullscreenEscape.takes(fullscreen: manager.desk.current.isFullscreen, terminal: manager.currentTile?.kind == .terminal,
                                         chromeWantsEscape: manager.webWantsEscape, page: manager.pageEscape) && code == .keyboardEscape && flags.isEmpty {
            return "fullscreen"
        } else if manager.currentTile?.kind.isTerminalSurface == true, let zoomAction = TerminalZoomShortcut.action(code: code, flags: flags) {
            return zoomAction
        } else if manager.currentTile?.kind == .web {
            // Esc goes to the page (site modals, video fullscreen) unless our address/find/console bar or a popup is up.
            if code == .keyboardEscape {
                // Web fullscreen first (the shell saw the key): WebKit exits cleanly; the page still gets Esc.
                WebFullscreenExit.shared.exitActiveIfAny()
                if !manager.webWantsEscape { manager.pageTookEscape() }
                return manager.webWantsEscape ? "web-escape" : nil
            }
            if flags == .command {
                if code == .keyboardW && manager.webHasPopup { return "web-close-popup" }
                let actions: [UIKeyboardHIDUsage:String] = [.keyboardL:"web-url",.keyboardF:"web-find",.keyboardG:"web-find-next",.keyboardR:"web-reload",.keyboardOpenBracket:"web-back",.keyboardCloseBracket:"web-forward",
                                                            .keyboardEqualSign:"web-zoom-in",.keyboardHyphen:"web-zoom-out",.keyboard0:"web-zoom-reset"]
                if let action = actions[code] {
                    // Typing in the address/find field: Cmd+R / [ / ] / zoom must not act on the page behind it.
                    if action != "web-url" && action != "web-find" && action != "web-find-next" && hasNativeTextFieldFirstResponder() { return nil }
                    return action
                }
            }
            if flags == [.command, .shift] && code == .keyboardG { return "web-find-prev" }
            if flags == [.command, .shift] && code == .keyboardC { return "web-copy-url" }
            // Option word-jump / word-delete inside the address or find field stays text editing.
            if flags == .alternate && [.keyboardLeftArrow, .keyboardRightArrow, .keyboardDeleteOrBackspace].contains(code)
                && hasNativeTextFieldFirstResponder() { return nil }
        }
        guard let binding = manager.match(code, flags: flags, rightOption: rightOption) else { return nil }
        return manager.probe(binding) ? "probe-consumed" : binding.action
    }
}
final class ShellApplication: UIApplication {
    override func sendEvent(_ event: UIEvent) {
        let tagged = (event as? UIPressesEvent)?.allPresses.compactMap { $0.window as? ShellWindow }.first
        let shellWindows = connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows).compactMap { $0 as? ShellWindow }
        let tablet = shellWindows.first { $0.isKeyWindow } ?? shellWindows.first
        let targetWindow = tagged ?? tablet
        if event.type == .touches || event.type == .scroll { MainActor.assumeIsolated { GestureDebugLog.record(event) } }
        if event.type == .touches || event.type == .hover || event.type == .scroll {
            if targetWindow?.manager?.screensaver.recordActivity() == true { return }
        }
        // Esc in a fullscreen video: UIKit hands it to WebKit's player window, which ignores it, so it is taken here first.
        if let presses = (event as? UIPressesEvent)?.allPresses, !presses.isEmpty,
           MainActor.assumeIsolated({ WebFullscreenExit.shared.takes(presses) }) { return }
        if targetWindow?.intercept(event) == true { return }
        super.sendEvent(event)
        // R24l w-M1/w-M3: the last finger up hands the keys back to the current tile if a tap or drag lost them.
        if event.type == .touches, let touches = event.allTouches, !touches.isEmpty,
           touches.allSatisfy({ $0.phase == .ended || $0.phase == .cancelled }),
           let window = touches.first?.window as? ShellWindow, let manager = window.manager {
            MainActor.assumeIsolated { manager.touchesSettled(in: window) }
        }
    }
}
@main enum Entry {
    static func main() {
        UIApplicationMain(CommandLine.argc,CommandLine.unsafeArgv,NSStringFromClass(ShellApplication.self),NSStringFromClass(ShellApp.self))
    }
}
final class ShellApp: UIResponder, UIApplicationDelegate {
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // Compile (or look up) the ad/popup rule list before the first Web tile loads.
        ContentBlockerStore.shared.prepare()
        // BGTaskScheduler rejects (and aborts on) any request whose identifier is not registered yet.
        OnDeviceLinuxBackgroundTasks.register()
        return true
    }
    func application(_ application: UIApplication, supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        ProcessInfo.processInfo.environment["OPAD_PARITY_LANDSCAPE"] == "1" ? .landscapeRight : .all
    }
    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession, options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let config = UISceneConfiguration(name: connectingSceneSession.role == .windowApplication ? "Tablet" : "External monitor", sessionRole: connectingSceneSession.role)
        config.delegateClass = ShellScene.self
        return config
    }
}
final class ShellScene: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
    func sceneDidDisconnect(_ scene: UIScene) {
        if let manager = (window as? ShellWindow)?.manager { DisplayCoordinator.shared.disconnect(manager) }
        window = nil
        WaybarPower.shared.sceneActive(scene, false)
    }
    func sceneDidBecomeActive(_ scene: UIScene) {
        WaybarPower.shared.sceneActive(scene, true)
        (window as? ShellWindow)?.manager?.onDeviceLinux.handleDidBecomeActive()
        if let manager = (window as? ShellWindow)?.manager {
            manager.onDeviceLinux.resumeInterruptedInstall(documents: manager.documents)
        }
        if ProcessInfo.processInfo.environment["OPAD_PARITY_LANDSCAPE"] == "1",
           let windowScene = scene as? UIWindowScene {
            windowScene.requestGeometryUpdate(.iOS(interfaceOrientations: .landscapeRight)) { _ in }
        }
    }
    func sceneDidEnterBackground(_ scene: UIScene) {
        (window as? ShellWindow)?.manager?.flushDeskPersistence(sync: true)
        (window as? ShellWindow)?.manager?.screenRecorder.stop()
        (window as? ShellWindow)?.manager?.onDeviceLinux.handleDidEnterBackground()
        WaybarPower.shared.sceneActive(scene, false)
    }
    func sceneWillResignActive(_ scene: UIScene) {
        (window as? ShellWindow)?.manager?.flushDeskPersistence(sync: false)
        (window as? ShellWindow)?.manager?.screenRecorder.stop()
        // One window resigning (external display, a second scene) must not freeze the shared
        // on-device VM while another window is still on screen.
        let anotherSceneActive = UIApplication.shared.connectedScenes.contains {
            $0 !== scene && $0.activationState == .foregroundActive
        }
        if anotherSceneActive {
            ServiceLog.write("on-device-linux vm pause skipped: another scene is still foreground-active")
        } else {
            (window as? ShellWindow)?.manager?.onDeviceLinux.handleWillResignActive()
        }
        WaybarPower.shared.sceneActive(scene, false)
        (window as? ShellWindow)?.resetModifiers()
        HardwareDictationMonitor.shared.reset()
    }
    func sceneWillEnterForeground(_ scene: UIScene) { Theme.refresh(); (window as? ShellWindow)?.manager?.objectWillChange.send() }
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        let external = session.role != .windowApplication || scene.screen != UIScreen.main
        let shell = ShellWindow(windowScene: scene)
        let state = LaunchScene(external: external)
        state.window = shell
        shell.launch = .shared
        ShellLaunch.shared.attach(state)
        shell.rootViewController = ShellController(scene: state)
        window = shell
        HardwareDictationMonitor.shared.install(handlers: .init(
            activeHotkey: {
                guard ShellLaunch.shared.acceptsDesktopInput else { return nil }
                // R22b p-N2: no dictation hotkey (double ⌃, push-to-talk) while the lock screen owns the keyboard.
                guard Self.activeShellWindow()?.manager?.lock.isLocked != true else { return nil }
                guard let destination = Self.activeInputDestination() else { return nil }
                return destination.dictationHotkey
            },
            onTrigger: { hotkey, timestamp in
                DictationDiagnostics.shared.log("monitor onTrigger hotkey=\(hotkey) acceptsDesktopInput=\(ShellLaunch.shared.acceptsDesktopInput)")
                guard ShellLaunch.shared.acceptsDesktopInput, Self.activeShellWindow()?.manager?.lock.isLocked != true else { return }
                guard let destination = Self.activeInputDestination() else {
                    DictationDiagnostics.shared.log("monitor onTrigger: no active destination")
                    return
                }
                _ = destination.triggerDictationHotkey(hotkey, at: timestamp, routed: true)
            },
            onRightOptionChanged: { pressed in
                guard ShellLaunch.shared.acceptsDesktopInput else { return }
                Self.activeShellWindow()?.manager?.rightOptionHeld = pressed
            },
            onAnyKeyDown: {
                guard ShellLaunch.shared.acceptsDesktopInput else { return false }
                let mgr = Self.activeShellWindow()?.manager
                mgr?.dictation.noteActivity()
                return mgr?.screensaver.recordKeyActivity() == true
            },
            onPushToTalk: { event in
                guard ShellLaunch.shared.acceptsDesktopInput, Self.activeShellWindow()?.manager?.lock.isLocked != true,
                      let destination = Self.activeInputDestination() else { return }
                switch event {
                case .prime: destination.dictation.prime()
                case .start: destination.dictation.start(source: "push-to-talk")
                case .stop: if destination.dictation.state.isActive { destination.dictation.stopAndCommit() }
                case .cancel: destination.dictation.cancelPushToTalk()
                }
            }
        ))
        if external { shell.isHidden = false } else { shell.makeKeyAndVisible() }
        if !external { Self.importFiles(connectionOptions.urlContexts.map(\.url).filter(\.isFileURL), into: shell) }
    }

    private static func activeShellWindow() -> ShellWindow? {
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .compactMap { $0 as? ShellWindow }
        return windows.first(where: { $0.isKeyWindow }) ?? windows.first
    }

    private static func activeInputDestination() -> WindowManager? {
        guard let manager = activeShellWindow()?.manager else { return nil }
        return manager.displays?.inputTarget(for: manager) ?? manager
    }
}

/// Batch B r4 P1 (Product Law 4): a text-selection edit menu (Copy / Copy Link with Highlight / Share) belongs to the
/// tile it was opened in. A workspace switch, the screensaver or the lock closes every one still open, so none floats
/// over another workspace or the saver.
@MainActor enum EditMenus {
    static func dismissAll(in window: UIWindow? = nil) {
        for window in window.map({ [$0] }) ?? allWindows() { dismiss(in: window) }
    }

    private static func dismiss(in view: UIView) {
        for case let menu as UIEditMenuInteraction in view.interactions { menu.dismissMenu() }
        for subview in view.subviews { dismiss(in: subview) }
    }

    /// Why selections are hidden right now: the screensaver, the lock, or both.
    enum Cover: Hashable { case saver, lock }
    private static var covers: Set<Cover> = []
    private static let hidden = NSHashTable<UITextSelectionDisplayInteraction>.weakObjects()
    static var selectionsHidden: Bool { !covers.isEmpty }

    /// Batch B r5 P2: a text selection's grabber dots are drawn above every SwiftUI layer, so they showed over the
    /// screensaver and the lock. While either covers the screen, every selection display is switched off; it comes back
    /// (same selection, nothing collapsed) when the last cover goes.
    static func hideSelections(for cover: Cover) {
        covers.insert(cover)
        for window in allWindows() { hideSelections(in: window) }
    }

    static func restoreSelections(for cover: Cover) {
        guard covers.remove(cover) != nil, covers.isEmpty else { return }
        for display in hidden.allObjects { display.isActivated = true }
        hidden.removeAllObjects()
    }

    private static func allWindows() -> [UIWindow] {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
    }

    private static func hideSelections(in view: UIView) {
        for case let display as UITextSelectionDisplayInteraction in view.interactions where display.isActivated {
            display.isActivated = false
            hidden.add(display)
        }
        for subview in view.subviews { hideSelections(in: subview) }
    }
}


// MARK: - Hidden Multi-Session Agent Spaces (`opad-ctl bg`)

extension WindowManager {
    /// Returns the deterministic per-session `WKWebsiteDataStore` identifier for a tile inside an agent space, or `nil` for user tiles.
    func agentDataStoreID(for tileID: UUID) -> UUID? {
        guard let hit = desk.agentSpace(containing: tileID) else { return nil }
        return AgentSpacePolicy.storeUUID(for: hit.session)
    }

    /// Silently inserts a tile into a hidden agent session without touching `desk.active`, `desk.scratchpad`,
    /// `wm.panel`, `firstResponder`, or the screensaver.
    func openInAgentSpace(_ session: String, tile: Tile) -> Result<UUID, ControlAction.Bad> {
        guard let norm = AgentSpacePolicy.normalizeSession(session) else {
            return .failure(.init(message: "session must match [a-z0-9_-]{1,24}"))
        }
        if desk.agentSpaces[norm] == nil && desk.agentSpaces.count >= AgentSpacePolicy.maxSessions {
            return .failure(.init(message: "at most \(AgentSpacePolicy.maxSessions) concurrent bg sessions allowed"))
        }
        var space = desk.agentSpaces[norm] ?? Workspace()
        let existingCount = space.root?.tiles.count ?? 0
        guard existingCount < AgentSpacePolicy.maxTilesPerSession else {
            return .failure(.init(message: "bg session \(norm) already has \(AgentSpacePolicy.maxTilesPerSession) tiles"))
        }
        let stageBounds = CGRect(origin: .zero, size: AgentSpacePolicy.stageSize)
        if !space.add(tile, in: stageBounds) {
            let frames = space.root?.layout(in: stageBounds, gap: ShellGeometry.innerGap) ?? []
            var placed = false
            for (candidate, _) in frames.sorted(by: { $0.1.width * $0.1.height > $1.1.width * $1.1.height }) {
                space.focus = candidate.id
                if space.add(tile, in: stageBounds) { placed = true; break }
            }
            if !placed {
                return .failure(.init(message: "could not place tile in bg session \(norm)"))
            }
        }
        space.focus = tile.id
        desk.agentSpaces[norm] = space
        return .success(tile.id)
    }

    /// Closes all tiles in one or all hidden agent sessions, tears down their live WebViews/terminals,
    /// clears in-memory agent clipboards, and wipes their isolated `WKWebsiteDataStore`s.
    func cleanAgentSpace(session: String?, all: Bool) async -> [String] {
        let targets: [String]
        if all {
            targets = desk.agentSessionNames
        } else if let session, let norm = AgentSpacePolicy.normalizeSession(session) {
            targets = desk.agentSpaces[norm] != nil || agentClipboards[norm] != nil ? [norm] : []
        } else {
            targets = []
        }
        for name in targets {
            if let tiles = desk.agentSpaces[name]?.root?.tiles {
                for tile in tiles {
                    if let web = webSurfaces.object(forKey: tile.id as NSUUID)?.web {
                        web.stopLoading()
                    }
                    webSurfaces.removeObject(forKey: tile.id as NSUUID)
                    if let term = DisplayCoordinator.shared.existingTerminal(for: tile.id) {
                        term.stop()
                    }
                    notesBuffers.close(tile.id) { id, content in _ = try NotesStore.save(id: id, content: content, in: documents) }
                    tileContexts.removeValue(forKey: tile.id)
                }
            }
            desk.agentSpaces.removeValue(forKey: name)
            agentClipboards.removeValue(forKey: name)
            if #available(iOS 17.0, *) {
                let storeID = AgentSpacePolicy.storeUUID(for: name)
                try? await WKWebsiteDataStore.remove(forIdentifier: storeID)
            }
        }
        return targets
    }
}
