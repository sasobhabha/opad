import AVFAudio
import Foundation
import LocalAuthentication
import Network
import Photos
import Speech
import UIKit

/// Live iPadOS permission probes & action runner backing the interactive Setup TUI.
@MainActor
enum SetupTUIPermissions {
    static let notesAutocorrectChangedNotification = Notification.Name("opad.notesAutocorrectChanged")
    static let guideReviewedNotification = Notification.Name("opad.setupGuideReviewed")

    enum Outcome: Equatable {
        case stay
        case connectHost(Host)
        case startPairing
        case openGuide(SetupSettingsGuide)
        case openLocalLinux
        case openWebDAVMount
        case openThemePicker
        case openSettings
    }

    static func markKeyboardGuideReviewed(defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: SetupTUI.keyboardGuideReviewedKey)
        NotificationCenter.default.post(name: guideReviewedNotification, object: nil)
    }

    private static var localNetworkDeniedInSession = false

    static var notesAutocorrectEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: SetupTUI.notesAutocorrectKey) }
        set {
            UserDefaults.standard.set(newValue, forKey: SetupTUI.notesAutocorrectKey)
            NotificationCenter.default.post(name: notesAutocorrectChangedNotification, object: nil)
        }
    }

    static func snapshot(wm: WindowManager, defaults: UserDefaults = .standard) -> SetupTUIStatus {
        SetupTUIStatus(
            faceID: faceIDBadge(wm: wm),
            localNetwork: SetupTUI.localNetworkBadge(
                confirmed: defaults.bool(forKey: SetupTUI.localNetworkProbedKey),
                denied: localNetworkDeniedInSession
            ),
            photos: photosBadge(),
            dictation: dictationBadge(),
            graveEscape: wm.graveAsEscape,
            notesAutocorrect: notesAutocorrectEnabled,
            keyboardGuideReviewed: defaults.bool(forKey: SetupTUI.keyboardGuideReviewedKey),
            pairedHostName: wm.config.hosts?.first(where: { !LocalLinuxCompanion.isLocalhostAddress($0.hostname) })?.name ?? wm.config.hosts?.first?.name,
            onDeviceLinux: onDeviceLinuxState(wm: wm),
            fileServerActive: wm.fileServer.isReady,
            guidedAccessActive: UIAccessibility.isGuidedAccessEnabled,
            activeThemeName: wm.theme.name,
            universalClipboardConfigured: wm.config.clipboardSync?.endpoint != nil,
            universalClipboardEnabled: wm.config.clipboardSync?.isEnabled == true
        )
    }

    private static func onDeviceLinuxState(wm: WindowManager) -> SetupTUIStatus.OnDeviceLinuxState {
        if wm.onDeviceLinux.isRunning {
            return .running
        }
        if wm.onDeviceLinux.isDownloading {
            let pct = Int((wm.onDeviceLinux.downloadProgress.fraction * 100).rounded())
            return .downloading(percent: min(99, max(0, pct)))
        }
        if OnDeviceLinuxImageManager(documents: wm.documents).hasInstalledOrStagedBundle() {
            return .ready
        }
        return .notInstalled
    }

    static func trigger(_ item: SetupTUIItem, state: inout SetupTUIState, wm: WindowManager) async -> Outcome {
        switch item {
        case .faceID:
            if wm.config.lock?.biometric == true {
                state.inlineHint = "Face ID lock is already enabled (Super+Ctrl+L to lock)."
                return .stay
            }
            let context = LAContext()
            var error: NSError?
            guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
                state.inlineHint = "Face ID / device passcode is not available on this device."
                return .stay
            }
            do {
                let ok = try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: "Unlock OPad")
                if ok {
                    var lock = wm.config.lock ?? LockConfig()
                    lock.biometric = true
                    wm.config.lock = lock
                    try? wm.saveConfig()
                    state.inlineHint = "Face ID lock enabled — press Super+Ctrl+L anytime to lock."
                }
            } catch {
                let code = (error as NSError).code
                if code == LAError.biometryLockout.rawValue || code == LAError.authenticationFailed.rawValue {
                    state.inlineHint = "Face ID unavailable — check iPadOS Settings [o]."
                } else {
                    state.inlineHint = "Face ID cancelled — press Enter to retry."
                }
            }
            return .stay

        case .localNetwork:
            if localNetworkDeniedInSession {
                openSystemSettings(state: &state)
                return .stay
            }
            state.inlineHint = "Probing Local Network — tap Allow on the iPadOS prompt if shown…"
            let probe = await probeLocalNetwork()
            switch probe {
            case .granted:
                localNetworkDeniedInSession = false
                UserDefaults.standard.set(true, forKey: SetupTUI.localNetworkProbedKey)
                state.inlineHint = "Local Network ready for LAN & Tailscale SSH hosts."
            case .denied:
                localNetworkDeniedInSession = true
                UserDefaults.standard.set(false, forKey: SetupTUI.localNetworkProbedKey)
                state.inlineHint = "Local Network denied — press Enter or [o] to enable in iPadOS Settings."
            case .pending:
                state.inlineHint = "Local Network not confirmed yet — tap Allow and press Enter to retry."
            }
            return .stay

        case .photos:
            let current = PHPhotoLibrary.authorizationStatus(for: .readWrite)
            if current == .denied || current == .restricted {
                openSystemSettings(state: &state)
                return .stay
            }
            let updated = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            switch updated {
            case .authorized:
                state.inlineHint = "Photos granted — Camera Roll is live in Folio & Web."
            case .limited:
                state.inlineHint = "Photos granted (limited selection)."
            case .denied, .restricted:
                state.inlineHint = "Photos denied — press Enter or [o] to open iPadOS Settings."
            default:
                break
            }
            return .stay

        case .dictation:
            let mic = AVAudioApplication.shared.recordPermission
            let speech = SFSpeechRecognizer.authorizationStatus()
            if mic == .denied || speech == .denied || speech == .restricted {
                openSystemSettings(state: &state)
                return .stay
            }
            if mic == .undetermined {
                _ = await AVAudioApplication.requestRecordPermission()
            }
            if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
                await withCheckedContinuation { continuation in
                    SFSpeechRecognizer.requestAuthorization { _ in
                        continuation.resume()
                    }
                }
            }
            let afterMic = AVAudioApplication.shared.recordPermission
            let afterSpeech = SFSpeechRecognizer.authorizationStatus()
            if afterMic == .granted && afterSpeech == .authorized {
                state.inlineHint = "Mic + Dictation granted — press Super+Shift+X to dictate."
            } else {
                state.inlineHint = "Grant both Microphone & Speech Recognition in Settings [o]."
            }
            return .stay

        case .graveEscape:
            wm.graveAsEscape.toggle()
            do { try wm.saveConfig() } catch { wm.notice = "Could not save settings" }
            state.inlineHint = wm.graveAsEscape
                ? "Backtick ` now sends Escape (Option+` types `, Shift+` types ~)."
                : "Backtick ` restored to literal backtick."
            return .stay

        case .notesAutocorrect:
            notesAutocorrectEnabled.toggle()
            state.inlineHint = notesAutocorrectEnabled
                ? "Notes Autocorrect ON (live in Notes tiles)."
                : "Notes Autocorrect OFF — keeps code & markdown clean."
            return .stay

        case .universalClipboard:
            if var cfg = wm.config.clipboardSync, cfg.endpoint != nil {
                let next = !(cfg.enabled == true)
                cfg.enabled = next
                wm.config.clipboardSync = cfg
                do { try wm.saveConfig() } catch { wm.notice = "Could not save settings" }
                let host = cfg.endpoint?.host ?? "peer"
                state.inlineHint = "Universal Clipboard: \(next ? "ON (\(host))" : "OFF")"
                return .stay
            }
            state.inlineHint = "Opened Settings → Universal Clipboard — run opad-clip on your computer."
            return .openSettings

        case .ipadKeyboard:
            state.keyboardGuideShown = true
            state.inlineHint = "Opened iPadOS Keyboard walkthrough — press Esc or Done to return."
            return .openGuide(.keyboard)

        case .sshHost:
            if let host = wm.config.hosts?.first(where: { !LocalLinuxCompanion.isLocalhostAddress($0.hostname) }) ?? wm.config.hosts?.first {
                return .connectHost(host)
            }
            return .startPairing

        case .onDeviceLinux:
            state.inlineHint = "Opening On-Device Linux (Arch Linux + Codex) — 1-tap download & boot."
            return .openLocalLinux

        case .shareFiles:
            state.inlineHint = wm.fileServer.isReady
                ? "WebDAV server is LIVE — mount sheet open (Esc or Done to return)."
                : "Opened Share iPad Files (WebDAV) sheet — press Esc or Done to return."
            return .openWebDAVMount

        case .guidedAccess:
            state.inlineHint = UIAccessibility.isGuidedAccessEnabled
                ? "Guided Access is ACTIVE — walkthrough open (Esc or Done to return)."
                : "Opened Guided Access walkthrough — press Esc or Done to return."
            return .openGuide(.guidedAccess)

        case .theme:
            state.inlineHint = "Opened Theme Picker — pick a theme or press Esc to return."
            return .openThemePicker
        }
    }

    static func openSystemSettings(state: inout SetupTUIState) {
        if UIAccessibility.isGuidedAccessEnabled {
            state.inlineHint = "Triple-click top button to exit Guided Access before opening Settings."
            return
        }
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
        state.inlineHint = "Opened iPadOS Settings — return to OPad when ready."
    }

    // MARK: - Private status readers

    private static func faceIDBadge(wm: WindowManager) -> SetupTUIBadge {
        if wm.config.lock?.biometric == true {
            return .granted("ENABLED")
        }
        let context = LAContext()
        var error: NSError?
        if context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) {
            return .pending("ALLOW")
        }
        if let code = (error as NSError?)?.code,
           code == LAError.biometryLockout.rawValue {
            return .denied("SETTINGS")
        }
        return .unavailable("N/A")
    }

    private static func photosBadge() -> SetupTUIBadge {
        switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
        case .authorized:
            return .granted("GRANTED")
        case .limited:
            return .limited("LIMITED")
        case .denied, .restricted:
            return .denied("SETTINGS")
        case .notDetermined:
            return .pending("ALLOW")
        @unknown default:
            return .pending("ALLOW")
        }
    }

    private static func dictationBadge() -> SetupTUIBadge {
        let mic = AVAudioApplication.shared.recordPermission
        let speech = SFSpeechRecognizer.authorizationStatus()
        if mic == .granted && speech == .authorized {
            return .granted("GRANTED")
        }
        if mic == .denied || speech == .denied || speech == .restricted {
            return .denied("SETTINGS")
        }
        return .pending("ALLOW")
    }

    nonisolated private static func dnsErrorCode(from error: NWError) -> Int32? {
        if case let .dns(code) = error { return Int32(code) }
        return nil
    }

    /// Runs a real `NWBrowser` `_ssh._tcp` Bonjour probe coordinated with `UIApplication` active/inactive notifications.
    /// While the iPadOS Local Network system sheet is up (`willResignActive`), the probe stays in probing state until
    /// `didBecomeActive` fires, then runs a fresh ~0.85 s follow-up `NWBrowser` check to detect `PolicyDenied` (-65570).
    /// Never returns `.granted` while `UIApplication.shared.applicationState != .active`.
    private static func probeLocalNetwork() async -> SetupTUI.LocalNetworkProbeOutcome {
        let initialActive = UIApplication.shared.applicationState == .active
        return await withCheckedContinuation { continuation in
            let queue = DispatchQueue(label: "org.omarchypad.setup.bonjour")
            var decision = LocalNetworkProbeDecision(appActive: initialActive)
            var finished = false
            var primaryBrowser: NWBrowser?
            var followUpBrowser: NWBrowser?
            var dwellWork: DispatchWorkItem?
            var safetyCapWork: DispatchWorkItem?
            var resignObserver: NSObjectProtocol?
            var activeObserver: NSObjectProtocol?

            func finish(_ outcome: SetupTUI.LocalNetworkProbeOutcome) {
                guard !finished else { return }
                finished = true
                dwellWork?.cancel(); dwellWork = nil
                safetyCapWork?.cancel(); safetyCapWork = nil
                primaryBrowser?.stateUpdateHandler = nil
                primaryBrowser?.browseResultsChangedHandler = nil
                primaryBrowser?.cancel(); primaryBrowser = nil
                followUpBrowser?.stateUpdateHandler = nil
                followUpBrowser?.browseResultsChangedHandler = nil
                followUpBrowser?.cancel(); followUpBrowser = nil
                let resign = resignObserver; resignObserver = nil
                let active = activeObserver; activeObserver = nil
                DispatchQueue.main.async {
                    if let resign { NotificationCenter.default.removeObserver(resign) }
                    if let active { NotificationCenter.default.removeObserver(active) }
                }
                continuation.resume(returning: outcome)
            }

            func checkImmediate() {
                if let immediate = decision.immediateOutcome() {
                    finish(immediate)
                }
            }

            func scheduleDwell(seconds: Double) {
                dwellWork?.cancel()
                let item = DispatchWorkItem {
                    guard !finished else { return }
                    // Double-check live UIApplication state on main before ever granting.
                    DispatchQueue.main.async {
                        let liveActive = UIApplication.shared.applicationState == .active
                        queue.async {
                            guard !finished else { return }
                            if !liveActive {
                                decision.appDidResignActive()
                                return
                            }
                            if let outcome = decision.outcomeAfterDwell() {
                                finish(outcome)
                            }
                        }
                    }
                }
                dwellWork = item
                queue.asyncAfter(deadline: .now() + seconds, execute: item)
            }

            func makeBrowser() -> NWBrowser {
                let params = NWParameters.tcp
                params.includePeerToPeer = false
                let b = NWBrowser(for: .bonjour(type: "_ssh._tcp", domain: nil), using: params)
                b.browseResultsChangedHandler = { results, _ in
                    guard !finished, !results.isEmpty else { return }
                    decision.noteBrowseResult()
                    checkImmediate()
                }
                b.stateUpdateHandler = { state in
                    guard !finished else { return }
                    switch state {
                    case .ready:
                        decision.noteBrowserReady()
                        checkImmediate()
                    case .waiting(let error), .failed(let error):
                        if SetupTUI.isLocalNetworkPolicyDenied(
                            dnsCode: dnsErrorCode(from: error),
                            description: error.localizedDescription
                        ) {
                            decision.notePolicyDenied()
                            checkImmediate()
                        }
                    default:
                        break
                    }
                }
                return b
            }

            resignObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.willResignActiveNotification,
                object: nil,
                queue: .main
            ) { _ in
                queue.async {
                    guard !finished else { return }
                    decision.appDidResignActive()
                    dwellWork?.cancel()
                    dwellWork = nil
                }
            }

            activeObserver = NotificationCenter.default.addObserver(
                forName: UIApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { _ in
                queue.async {
                    guard !finished else { return }
                    decision.appDidBecomeActive()
                    checkImmediate()
                    guard !finished, decision.returnedActiveAfterAlert else { return }
                    // Run a fresh short follow-up NWBrowser after the user answers the system sheet
                    // so iPadOS immediately delivers PolicyDenied (-65570) if they tapped Don't Allow.
                    followUpBrowser?.stateUpdateHandler = nil
                    followUpBrowser?.browseResultsChangedHandler = nil
                    followUpBrowser?.cancel()
                    let fresh = makeBrowser()
                    followUpBrowser = fresh
                    fresh.start(queue: queue)
                    scheduleDwell(seconds: 0.9)
                }
            }

            let cap = DispatchWorkItem {
                guard !finished else { return }
                finish(decision.sawPolicyDenied ? .denied : .pending)
            }
            safetyCapWork = cap
            queue.asyncAfter(deadline: .now() + 90.0, execute: cap)

            let browser = makeBrowser()
            primaryBrowser = browser
            browser.start(queue: queue)
            scheduleDwell(seconds: 1.2)
        }
    }
}
