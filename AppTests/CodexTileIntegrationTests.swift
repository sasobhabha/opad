import XCTest
@testable import OPad

@MainActor
final class CodexTileIntegrationTests: XCTestCase {

    /// Live iOS Simulator E2E proof of OPad's Native ARM64 ANSI Codex TUI (Option B) against the REAL Arch Linux + Codex riscv64 VM:
    ///   - Boots shared TinyEMU VM once (0 extra VM RAM),
    ///   - Launches standalone `TerminalSession.startStandaloneCodexTUI` (App Grid -> Codex entry point),
    ///   - Measures 20 raw keystrokes through `session.send(source:data:)` -> asserts `< 1.0 ms` median latency,
    ///   - Drives Turn 1 (`gpt-6-astra`) against an in-VM mock OpenAI Responses API server executing `echo CODEX_ANSI_TUI_OK`:
    ///       * Verifies streaming ANSI contains `CODEX_ANSI_TUI_OK`, collapsed tool fold (`╰ `), and rounded receipt (`● done`),
    ///       * Verifies `threadId` is captured,
    ///   - Drives Turn 2 verifying automatic `codex exec resume <threadId> --json` continuity!
    func testLiveStandaloneCodexANSITUILatencyToolCallAndResumeInRealVM() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let stagePath = env["OPAD_LINUX_L1B_DIR"], !stagePath.isEmpty else {
            throw XCTSkip("Set OPAD_LINUX_L1B_DIR to run live Codex ANSI TUI E2E test")
        }
        let stageDir = URL(fileURLWithPath: stagePath, isDirectory: true)
        guard FileManager.default.fileExists(atPath: stageDir.appendingPathComponent("manifest.json").path) else {
            throw XCTSkip("Missing manifest.json in \(stagePath)")
        }

        let tempDocs = FileManager.default.temporaryDirectory
            .appendingPathComponent("opad-codex-ansi-e2e-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDocs, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDocs) }

        let bundle = try OnDeviceLinuxImageManager(documents: tempDocs)
            .installBundle(from: stageDir, profile: "alpine", verifyChecksums: true)

        let linux = OnDeviceLinuxController()
        defer { linux.stop() }

        let mockServerPy = #"""
import http.server, json, sys

turn = 0
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_POST(self):
        global turn
        raw = self.rfile.read(int(self.headers.get("Content-Length", "0"))).decode("utf-8", "ignore")
        turn += 1
        if turn == 1:
            args = json.dumps({"cmd": "echo CODEX_ANSI_TUI_OK"})
            evs = [
                {"type": "response.created", "response": {"id": "r1", "status": "in_progress", "output": []}},
                {"type": "response.output_item.added", "output_index": 0, "item": {"type": "function_call", "id": "fc1", "call_id": "c1", "name": "exec_command", "arguments": args}},
                {"type": "response.output_item.done", "output_index": 0, "item": {"type": "function_call", "id": "fc1", "call_id": "c1", "name": "exec_command", "arguments": args}},
                {"type": "response.completed", "response": {"id": "r1", "status": "completed", "output": [{"type": "function_call", "id": "fc1", "call_id": "c1", "name": "exec_command", "arguments": args}], "usage": {"input_tokens": 120, "output_tokens": 40, "total_tokens": 160}}}
            ]
        elif turn == 2:
            evs = [
                {"type": "response.created", "response": {"id": "r2", "status": "in_progress", "output": []}},
                {"type": "response.output_item.done", "output_index": 0, "item": {"type": "message", "id": "m2", "role": "assistant", "status": "completed", "content": [{"type": "output_text", "text": "Verified live tool run: `CODEX_ANSI_TUI_OK`\n```sh\necho CODEX_ANSI_TUI_OK\n```"}]}},
                {"type": "response.completed", "response": {"id": "r2", "status": "completed", "output": [{"type": "message", "id": "m2", "role": "assistant", "status": "completed", "content": [{"type": "output_text", "text": "Verified live tool run: `CODEX_ANSI_TUI_OK`\n```sh\necho CODEX_ANSI_TUI_OK\n```"}]}], "usage": {"input_tokens": 220, "output_tokens": 80, "total_tokens": 300}}}
            ]
        else:
            evs = [
                {"type": "response.created", "response": {"id": "r3", "status": "in_progress", "output": []}},
                {"type": "response.output_item.done", "output_index": 0, "item": {"type": "message", "id": "m3", "role": "assistant", "status": "completed", "content": [{"type": "output_text", "text": "Turn 2 resumed cleanly!"}]}},
                {"type": "response.completed", "response": {"id": "r3", "status": "completed", "output": [{"type": "message", "id": "m3", "role": "assistant", "status": "completed", "content": [{"type": "output_text", "text": "Turn 2 resumed cleanly!"}]}], "usage": {"input_tokens": 30, "output_tokens": 10, "total_tokens": 40}}}
            ]
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        for e in evs:
            self.wfile.write(f"data: {json.dumps(e)}\n\n".encode())
        self.wfile.flush()

srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
print(f"MOCK_PORT={srv.server_address[1]}", flush=True)
srv.serve_forever()
"""#
        let b64 = Data(mockServerPy.utf8).base64EncodedString()
        var srvOut = ""
        let srvSID = try linux.openPipeCommand(
            profile: "alpine",
            documents: tempDocs,
            command: "printf '%s' '\(b64)' | base64 -d > /tmp/mock_codex_srv.py && mkdir -p /root/.codex && printf '{\"OPENAI_API_KEY\":\"sk-test-mock\"}\\n' > /root/.codex/auth.json && exec python3 /tmp/mock_codex_srv.py",
            cwd: "/root",
            customBundle: bundle,
            onStdout: { bytes in srvOut += String(decoding: bytes, as: UTF8.self) },
            onStderr: { _ in },
            onExit: { _, _ in }
        )
        defer { linux.closeSession(srvSID) }

        var mockPort: Int? = nil
        for _ in 0..<240 {
            if let range = srvOut.range(of: #"MOCK_PORT=(\d+)"#, options: .regularExpression) {
                let token = String(srvOut[range]).replacingOccurrences(of: "MOCK_PORT=", with: "")
                if let p = Int(token) { mockPort = p; break }
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        let port = try XCTUnwrap(mockPort, "Mock Responses API server did not start inside VM:\n\(srvOut)")

        let session = TerminalSession()
        defer { session.stop() }
        session.codexExtraConfigOverrides = [
            "approval_policy=\"never\"",
            "model_provider=\"mock\"",
            "model_providers.mock.name=\"Mock\"",
            "model_providers.mock.base_url=\"http://127.0.0.1:\(port)/v1\"",
            "model_providers.mock.wire_api=\"responses\"",
            "model_providers.mock.experimental_bearer_token=\"sk-test-mock\"",
        ]
        var capturedANSI = ""
        session.onCodexANSIOutputForTests = { chunk in
            capturedANSI += chunk
        }

        // Clean any persisted model/effort preference before testing live catalog + effort
        UserDefaults.standard.removeObject(forKey: CodexCommandBuilder.modelPreferenceKey)
        UserDefaults.standard.removeObject(forKey: CodexCommandBuilder.effortPreferenceKey)
        defer {
            UserDefaults.standard.removeObject(forKey: CodexCommandBuilder.modelPreferenceKey)
            UserDefaults.standard.removeObject(forKey: CodexCommandBuilder.effortPreferenceKey)
        }

        session.startStandaloneCodexTUI(
            controller: linux,
            documents: tempDocs,
            profile: "alpine",
            workingDirectory: "/workspace",
            initialModel: "gpt-6-astra",
            customBundle: bundle
        )
        let bridge = try XCTUnwrap(session.codexTUIBridge)
        XCTAssertTrue(session.codexTUIActive)

        // Wait for auth check -> ready AND automatic live VM model catalog fetch!
        for _ in 0..<240 {
            if bridge.controller.state == .ready && bridge.controller.modelCatalog.source != .fallback { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(bridge.controller.state, .ready, "Expected ready state")
        XCTAssertNotEqual(bridge.controller.modelCatalog.source, .fallback, "Expected real catalog loaded from VM")
        XCTAssertGreaterThanOrEqual(bridge.controller.modelCatalog.models.count, 10, "Expected 11 listed models from VM catalog")
        XCTAssertFalse(bridge.controller.modelCatalog.models.contains(where: { $0.slug == "codex-auto-review" }), "Hidden models must be filtered out")
        XCTAssertEqual(bridge.controller.selectedModel, "gpt-6-astra", "Default model must stay safe gpt-6-astra")

        // Empirically verify real codex-riscv64 accepts `-c model_reasoning_effort="high"` on Turn 1!
        bridge.controller.setModelPreference(slug: "gpt-6-astra", effort: "high")
        XCTAssertEqual(bridge.controller.selectedEffort, "high")

        // 1. Measure 20 raw keystrokes through SwiftTerm send() -> assert < 1.0 ms median!
        for ch in "run echo test check!" {
            session.send(source: session.view, data: Array(String(ch).utf8)[...])
        }
        let latencies = bridge.keystrokeLatenciesMs.sorted()
        XCTAssertEqual(latencies.count, 20)
        let medianMs = latencies[latencies.count / 2]
        let maxMs = latencies.last ?? 0
        XCTAssertLessThan(medianMs, 1.0, "Native ARM64 ANSI TUI keystroke median must be < 1.0 ms, got \(medianMs) ms")

        // 2. Submit Turn 1 via Enter -> runs `echo CODEX_ANSI_TUI_OK`
        session.send(source: session.view, data: [0x0D][...])
        for _ in 0..<400 {
            if !bridge.state.isRunningTurn && bridge.controller.state == .ready && bridge.controller.threadId != nil {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        let plain1 = CodexTUIWidth.stripANSI(capturedANSI)
        XCTAssertFalse(bridge.state.isRunningTurn)
        XCTAssertTrue(plain1.contains("CODEX_ANSI_TUI_OK"), "Expected CODEX_ANSI_TUI_OK in ANSI stream:\n\(plain1.suffix(1200))")
        XCTAssertTrue(plain1.contains("╰ "), "Expected collapsed tool fold in ANSI stream:\n\(plain1.suffix(1200))")
        XCTAssertTrue(plain1.contains("● done"), "Expected rounded turn receipt card in ANSI stream:\n\(plain1.suffix(1200))")
        let capturedThread = try XCTUnwrap(bridge.controller.threadId, "Expected threadId after Turn 1")

        // 3. Submit Turn 2 -> verifies automatic `codex exec resume <threadId>` continuity!
        session.send(source: session.view, data: Array("follow up\r".utf8)[...])
        for _ in 0..<300 {
            let plainNow = CodexTUIWidth.stripANSI(capturedANSI)
            if !bridge.state.isRunningTurn && plainNow.contains("Turn 2 resumed cleanly!") {
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        let plain2 = CodexTUIWidth.stripANSI(capturedANSI)
        XCTAssertTrue(plain2.contains("Turn 2 resumed cleanly!"), "Expected Turn 2 resume reply:\n\(plain2.suffix(1200))")
        XCTAssertEqual(bridge.controller.threadId, capturedThread)

        print(String(format: "CODEX_ANSI_TUI_E2E_PROOF keystroke_med=%.3fms keystroke_max=%.3fms catalog=%@(%d) effort=%@ thread=%@ turn1=OK turn2_resume=OK", medianMs, maxMs, bridge.controller.modelCatalog.source.rawValue, bridge.controller.modelCatalog.models.count, bridge.controller.selectedEffort ?? "default", capturedThread))
    }

    /// Live iOS Simulator E2E proof of `~ ❯ codex "check workspace"` OSC handoff (default `OPAD_NATIVE_CODEX=1`):
    ///   - Boots interactive local-Linux Arch bash shell inside `TerminalSession`,
    ///   - Types `cd /workspace && codex "check workspace"` (NO `--inline` flag required!),
    ///   - Asserts `session.codexTUIActive == true` & `cwd == "/workspace"` & `prompt == "check workspace"`,
    ///   - Sends `/exit\r` via raw `TerminalSession.send`,
    ///   - Asserts clean return to `~ ❯ ` and `echo BACK_IN_BASH` succeeds in `/workspace`!
    func testLiveShellCodexCommandOSCHandoffAndSlashExitReturn() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let stagePath = env["OPAD_LINUX_L1B_DIR"], !stagePath.isEmpty else {
            throw XCTSkip("Set OPAD_LINUX_L1B_DIR to run live shell codex OSC handoff E2E test")
        }
        let stageDir = URL(fileURLWithPath: stagePath, isDirectory: true)
        guard FileManager.default.fileExists(atPath: stageDir.appendingPathComponent("manifest.json").path) else {
            throw XCTSkip("Missing manifest.json in \(stagePath)")
        }

        let tempDocs = FileManager.default.temporaryDirectory
            .appendingPathComponent("opad-codex-inline-e2e-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDocs, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDocs) }

        let bundle = try OnDeviceLinuxImageManager(documents: tempDocs)
            .installBundle(from: stageDir, profile: "alpine", verifyChecksums: true)

        let linux = OnDeviceLinuxController()
        defer { linux.stop() }

        let session = TerminalSession()
        defer { session.stop() }
        session.codexSkipAuthCheck = true

        var rawOut = ""
        session.onLocalLinuxOutput = { bytes in
            rawOut += String(decoding: bytes, as: UTF8.self)
        }
        var exitedCallbackFired = false
        session.onInlineCodexExited = {
            exitedCallbackFired = true
        }

        session.connectLocalLinux(
            profile: "alpine",
            controller: linux,
            documents: tempDocs,
            hosts: [],
            customBundle: bundle
        )

        var shellReady = false
        for _ in 0..<240 {
            if rawOut.contains("❯") || rawOut.contains("# ") {
                shellReady = true
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(shellReady, "Interactive Arch Linux shell prompt did not appear:\n\(rawOut)")

        // Trigger default bare `codex` handoff from /workspace (OPAD_NATIVE_CODEX=1 default!)
        let cmd = "cd /workspace && codex \"check workspace\"\n"
        session.send(source: session.view, data: Array(cmd.utf8)[...])

        for _ in 0..<240 {
            if session.codexTUIActive && session.inlineCodexRequest != nil { break }
            try await Task.sleep(for: .milliseconds(50))
        }

        let req = try XCTUnwrap(session.inlineCodexRequest, "Expected default `codex` OSC 1337;OPadCodex= handoff to fire; stdout=\n\(rawOut)")
        XCTAssertTrue(session.codexTUIActive, "Expected native ANSI Codex TUI to activate inside TerminalSession")
        XCTAssertEqual(req.action, "open")
        XCTAssertEqual(req.cwd, "/workspace")
        XCTAssertEqual(req.prompt, "check workspace")

        // Send `/exit\r` directly into the ANSI TUI via TerminalSession.send()!
        session.send(source: session.view, data: Array("/exit\r".utf8)[...])
        XCTAssertFalse(session.codexTUIActive)
        XCTAssertNil(session.inlineCodexRequest)
        XCTAssertTrue(exitedCallbackFired)

        try await Task.sleep(for: .milliseconds(250))
        let markerBefore = rawOut.count
        let verifyCmd = "echo \"PWD_NOW=$(pwd)\" && echo BACK_IN_BASH\n"
        session.send(source: session.view, data: Array(verifyCmd.utf8)[...])

        var returnedCleanly = false
        for _ in 0..<200 {
            let tail = String(rawOut.dropFirst(markerBefore))
            if tail.contains("PWD_NOW=/workspace") && tail.contains("BACK_IN_BASH") {
                returnedCleanly = true
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        let tail = String(rawOut.dropFirst(markerBefore))
        XCTAssertTrue(returnedCleanly, "Expected PWD_NOW=/workspace and BACK_IN_BASH after /exit; got:\n\(tail)")
        print("CODEX_INLINE_ANSI_E2E_PROOF cwd=\(req.cwd) prompt=[\(req.prompt ?? "")] slash_exit_to_bash=OK")
    }

    /// Verifies Bug 2 end-to-end on real UIKit + SwiftTerm + WindowManager + KeyRepeatDriver:
    ///   - Standalone `.codex` tiles route through `KeyRepeatDriver.route(for: ...)` identically to `.terminal` tiles,
    ///   - Posting `opad.quickTerminalInput` with `[0x7F]` (the exact 30 Hz repeat payload) flows through
    ///     `TerminalSession.quickInput` straight into `codexTUIBridge.handleInput` and deletes characters at < 1 ms/tick!
    func testKeyRepeatRoutesCodexTileAndQuickInputForwardsBackspaceToCodexTUI() throws {
        UserDefaults.standard.removeObject(forKey: CodexCommandBuilder.modelPreferenceKey)
        UserDefaults.standard.removeObject(forKey: CodexCommandBuilder.effortPreferenceKey)
        defer {
            UserDefaults.standard.removeObject(forKey: CodexCommandBuilder.modelPreferenceKey)
            UserDefaults.standard.removeObject(forKey: CodexCommandBuilder.effortPreferenceKey)
        }
        let tempDocs = FileManager.default.temporaryDirectory
            .appendingPathComponent("opad-codex-repeat-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDocs, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDocs) }

        let wm = WindowManager(storage: tempDocs)
        let codexTileID = try XCTUnwrap(wm.open(.codex))
        XCTAssertEqual(wm.currentTile?.id, codexTileID)
        XCTAssertEqual(wm.currentTile?.kind, .codex)

        let session = TerminalSession()
        defer { session.stop() }
        session.codexSkipAuthCheck = true
        session.quickInputTile = codexTileID

        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 1024, height: 768))
        session.view.frame = window.bounds
        window.addSubview(session.view)
        window.makeKeyAndVisible()
        _ = session.view.becomeFirstResponder()
        XCTAssertTrue(session.view.isFirstResponder, "SwiftTerm view must be first responder")

        let linux = OnDeviceLinuxController()
        session.startStandaloneCodexTUI(
            controller: linux,
            documents: tempDocs,
            workingDirectory: "/workspace"
        )
        let bridge = try XCTUnwrap(session.codexTUIBridge)
        XCTAssertEqual(bridge.controller.selectedModel, "gpt-6-astra")
        XCTAssertEqual(bridge.state.modelSlug, "gpt-6-astra")

        // 1. KeyRepeatDriver must route `.codex` tile -> `.terminal(tile: codexTileID, view: session.view)`!
        let route = KeyRepeatDriver.route(
            for: .backspace,
            flags: [],
            characters: "",
            destination: wm,
            window: window
        )
        switch route {
        case .terminal(let routedTileID, let routedView):
            XCTAssertEqual(routedTileID, codexTileID)
            XCTAssertTrue(routedView === session.view)
        default:
            XCTFail("Expected KeyRepeatDriver to route .codex tile to .terminal, got \(String(describing: route))")
        }

        // 2. Type "abcdef" then deliver 4 rapid `opad.quickTerminalInput` [0x7F] notifications -> must delete down to "ab"
        session.send(source: session.view, data: Array("abcdef".utf8)[...])
        XCTAssertEqual(bridge.state.editor.value, "abcdef")

        for _ in 0..<4 {
            NotificationCenter.default.post(
                name: Notification.Name("opad.quickTerminalInput"),
                object: codexTileID,
                userInfo: ["data": Data([0x7F])]
            )
        }
        XCTAssertEqual(bridge.state.editor.value, "ab")
        let recent = bridge.keystrokeLatenciesMs.suffix(4)
        let maxTickMs = recent.max() ?? 999
        XCTAssertLessThan(maxTickMs, 1.0, "QuickInput Backspace repeat latency must stay < 1 ms, got \(maxTickMs) ms")
    }

    /// Verifies Agent Notifications end-to-end on real `WindowManager`, `NotificationCenterController`,
    /// `TerminalSession`, and `CodexTUIBridge`:
    ///   1. Codex `turn.completed` on Workspace 2 while user is on Workspace 1 delivers a `"Codex"` toast
    ///      (`workspaceIndex == 1`, `sourceTile == codexTileID`), inserts `1` into `wm.urgent`, and
    ///      tapping `wm.selectToast(item)` jumps to Workspace 2 and focuses the Codex tile (clearing `urgent`).
    ///   2. Codex `turn.completed` while user is actively viewing that Codex tile suppresses redundant toast spam.
    ///   3. User-cancelled turn (`onTurnStopped`) never notifies even on a background workspace.
    ///   4. `POST /v1/notify` with `"workspace": 2` delivers a clickable toast whose `selectToast` jumps to Workspace 2.
    func testCodexAgentNotificationsUrgentJumpSuppressionAndNotifyWorkspaceJump() throws {
        let tempDocs = FileManager.default.temporaryDirectory
            .appendingPathComponent("opad-codex-notif-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDocs, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDocs) }

        let wm = WindowManager(storage: tempDocs)
        wm.run("ws2")
        let codexTileID = try XCTUnwrap(wm.open(.codex))
        XCTAssertEqual(wm.desk.active, 1)
        XCTAssertEqual(wm.currentTile?.id, codexTileID)

        let session = TerminalSession()
        defer { session.stop() }
        session.codexSkipAuthCheck = true
        session.onCodexNotification = { [weak wm] event in
            wm?.deliverAgentNotification(agent: "Codex", event: event, tile: codexTileID)
        }

        let linux = OnDeviceLinuxController()
        session.startStandaloneCodexTUI(
            controller: linux,
            documents: tempDocs,
            workingDirectory: "/workspace"
        )
        let bridge = try XCTUnwrap(session.codexTUIBridge)

        // Switch user away to Workspace 1 so Codex on Workspace 2 is in the background.
        wm.run("ws1")
        XCTAssertEqual(wm.desk.active, 0)
        XCTAssertFalse(wm.urgent.contains(1))

        // 1. Codex finishes a turn with markdown reply -> delivers toast + marks workspace 2 urgent!
        bridge.controller.onEvent?(.itemCompleted(.agentMessage(id: "m1", text: "## Done\nFixed **tests** in [repo](https://example.com)")))
        bridge.controller.onEvent?(.turnCompleted(usage: nil))

        let codexToast = try XCTUnwrap(wm.notifications.state.visible.first(where: { $0.app == "Codex" }),
                                       "Expected Codex notification toast while on Workspace 1")
        XCTAssertEqual(codexToast.title, "Codex finished")
        XCTAssertEqual(codexToast.body, "Done Fixed tests in repo")
        XCTAssertEqual(codexToast.kind, .confirmation)
        XCTAssertEqual(codexToast.workspaceIndex, 1)
        XCTAssertEqual(codexToast.sourceTile, codexTileID)
        XCTAssertTrue(wm.urgent.contains(1), "Background workspace 2 must be marked urgent in Waybar")

        // Tap the toast -> jumps straight to Workspace 2, focuses Codex tile, clears urgent & dismisses toast!
        wm.selectToast(codexToast)
        XCTAssertEqual(wm.desk.active, 1)
        XCTAssertEqual(wm.currentTile?.id, codexTileID)
        XCTAssertFalse(wm.urgent.contains(1))
        XCTAssertNil(wm.notifications.state.visible.first(where: { $0.id == codexToast.id }))

        // 2. Actively focused on the Codex tile (no panel) -> turn.completed MUST NOT spam a toast!
        bridge.controller.onEvent?(.turnStarted)
        // Reset bridge turn flag cleanly by starting a fresh prompt action or simulating second completed event on a new bridge
        let session2 = TerminalSession()
        defer { session2.stop() }
        session2.codexSkipAuthCheck = true
        session2.onCodexNotification = { [weak wm] event in
            wm?.deliverAgentNotification(agent: "Codex", event: event, tile: codexTileID)
        }
        session2.startStandaloneCodexTUI(controller: linux, documents: tempDocs, workingDirectory: "/workspace")
        let bridge2 = try XCTUnwrap(session2.codexTUIBridge)
        bridge2.controller.onEvent?(.itemCompleted(.agentMessage(id: "m2", text: "Visible reply")))
        bridge2.controller.onEvent?(.turnCompleted(usage: nil))
        XCTAssertTrue(wm.notifications.state.visible.isEmpty, "Active focused Codex tile must suppress redundant toasts")

        // 3. Switch back to Workspace 1 & simulate user-cancelled Stop -> must NOT notify!
        wm.run("ws1")
        XCTAssertEqual(wm.desk.active, 0)
        let session3 = TerminalSession()
        defer { session3.stop() }
        session3.codexSkipAuthCheck = true
        session3.onCodexNotification = { [weak wm] event in
            wm?.deliverAgentNotification(agent: "Codex", event: event, tile: codexTileID)
        }
        session3.startStandaloneCodexTUI(controller: linux, documents: tempDocs, workingDirectory: "/workspace")
        let bridge3 = try XCTUnwrap(session3.codexTUIBridge)
        bridge3.controller.onTurnStopped?()
        bridge3.controller.onEvent?(.turnCompleted(usage: nil))
        XCTAssertTrue(wm.notifications.state.visible.isEmpty, "User-cancelled Stop turn must never trigger a toast")

        // 4. POST /v1/notify with workspace: 2 -> clickable toast marks workspace 2 urgent and selectToast jumps to Workspace 2!
        let apiReq = try NotifyRequest.parse([
            "summary": "Build ready",
            "body": "All tests green",
            "app": "Codex",
            "workspace": 2,
        ]).get()
        let (apiToast, _) = wm.deliverNotify(apiReq)
        XCTAssertEqual(apiToast.workspaceIndex, 1)
        XCTAssertTrue(wm.urgent.contains(1))
        wm.selectToast(apiToast)
        XCTAssertEqual(wm.desk.active, 1)
        XCTAssertFalse(wm.urgent.contains(1))
    }
}
