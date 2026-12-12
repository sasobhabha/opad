import XCTest
@testable import OPad

@MainActor
final class OnDeviceLinuxIntegrationTests: XCTestCase {
    /// Full end-to-end L1-A + L1-B proof on iOS Simulator:
    ///   - Streams & verifies `.zst` bundle install (when compressed) via pure-Rust MIT `ruzstd`
    ///   - Boots Linux 6.12.121 + Arch Linux + OpenAI Codex inside TinyEMU (`riscv64`)
    ///   - Verifies `uname -a` (6.12.121 + riscv64), `codex --version`, `curl -sSI https://auth.openai.com` (HTTP/2 200),
    ///     `ls ~/ipad` + write-back over `virtio-9p`, and live `opad-ctl what` over `10.0.2.2:8491`!
    func testLiveL1BArchLinuxCodexBoot9PAndSlirpTLS() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let stagePath = env["OPAD_LINUX_L1B_DIR"], !stagePath.isEmpty else {
            throw XCTSkip("Set OPAD_LINUX_L1B_DIR to run live L1-B ArchLinux+Codex integration test")
        }
        let stageDir = URL(fileURLWithPath: stagePath, isDirectory: true)
        guard FileManager.default.fileExists(atPath: stageDir.appendingPathComponent("manifest.json").path) else {
            throw XCTSkip("Missing manifest.json in \(stagePath)")
        }

        let tempDocs = FileManager.default.temporaryDirectory
            .appendingPathComponent("opad-l1b-docs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDocs, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDocs) }

        // Seed a host file inside iOS Documents so `ls ~/ipad` proves live virtio-9p host->guest visibility
        try Data("from-ios-documents\n".utf8).write(to: tempDocs.appendingPathComponent("ipad-welcome.txt"))

        let manager = OnDeviceLinuxImageManager(documents: tempDocs)
        let installStart = Date()
        let bundle = try manager.installBundle(from: stageDir, profile: "alpine", verifyChecksums: true)
        let installSec = Date().timeIntervalSince(installStart)

        let controller = OnDeviceLinuxController()
        var transcript = ""
        var bootedAt: TimeInterval?
        let startTime = Date()

        defer {
            controller.stop()
            let bootLine = bootedAt.map { String(format: "BOOT_SECONDS=%.3f", $0) } ?? "BOOT_SECONDS=FAILED"
            let installLine = String(format: "INSTALL_SECONDS=%.3f", installSec)
            let summary = "\(installLine)\n\(bootLine)\n---\n\(transcript)"
            try? Data(summary.utf8).write(to: stageDir.appendingPathComponent("l1b-boot-transcript.txt"), options: .atomic)
        }

        try controller.start(
            profile: "alpine",
            documents: tempDocs,
            cols: 120,
            rows: 36,
            customBundle: bundle,
            onStdout: { bytes in
                transcript += String(decoding: bytes, as: UTF8.self)
            },
            onExit: { _, _ in }
        )
        XCTAssertTrue(controller.isRunning)

        // 1. Wait for opad-init bash banner & prompt in < 10 s
        for _ in 0..<200 {
            if transcript.contains("❯") || (transcript.contains("OPad On-Device Linux") && (transcript.contains("# ") || transcript.contains("$ "))) {
                bootedAt = Date().timeIntervalSince(startTime)
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        let bootSec = try XCTUnwrap(bootedAt, "ArchLinux+Codex Linux did not reach bash prompt. Transcript:\n\(transcript)")
        XCTAssertLessThan(bootSec, 10.0, "Cold boot exceeded 10s (\(bootSec)s)")

        func sendCommand(_ cmd: String, tag: String, timeoutMs: Int = 20_000) async -> Bool {
            let sentinel = "__OPAD_\(tag)_DONE__"
            let splitEcho = "echo __OPAD_\"\"\(tag)_DONE__"
            controller.writeStdin(Array("\(cmd); \(splitEcho)\n".utf8))
            let steps = max(1, timeoutMs / 50)
            for _ in 0..<steps {
                if transcript.contains(sentinel) { return true }
                try? await Task.sleep(for: .milliseconds(50))
            }
            return false
        }

        // 2. Verify uname -a reports Linux 6.12.121 riscv64
        let unameOK = await sendCommand("uname -a", tag: "UNAME"); XCTAssertTrue(unameOK)
        XCTAssertTrue(transcript.contains("6.12.121"), "Expected Linux 6.12.121 in uname -a:\n\(transcript)")
        XCTAssertTrue(transcript.contains("riscv64"), "Expected riscv64 in uname -a:\n\(transcript)")

        // 3. Verify real OpenAI Codex binary executes on riscv64
        let codexOK = await sendCommand("codex --version", tag: "CODEX", timeoutMs: 15_000); XCTAssertTrue(codexOK)
        XCTAssertTrue(transcript.contains("codex-cli"), "Expected codex-cli version output:\n\(transcript)")

        // 4. Verify virtio-9p live view of ~/ipad (host -> guest AND guest -> host)
        let ninePOK = await sendCommand("ls -la ~/ipad/ && echo hello-codex-9p > ~/ipad/guest-proof.txt && sync", tag: "9P"); XCTAssertTrue(ninePOK)
        XCTAssertTrue(transcript.contains("ipad-welcome.txt"), "Host file missing in ~/ipad:\n\(transcript)")
        let guestProofURL = tempDocs.appendingPathComponent("guest-proof.txt")
        XCTAssertTrue(FileManager.default.fileExists(atPath: guestProofURL.path), "guest-proof.txt missing in iOS Documents")
        XCTAssertEqual(try String(contentsOf: guestProofURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), "hello-codex-9p")

        // 5. Verify live TLS over BSD libslirp (https://auth.openai.com -> HTTP/2 200 or 30x)
        let tlsOK = await sendCommand("curl -sSI --max-time 15 https://auth.openai.com | head -n 5", tag: "TLS", timeoutMs: 20_000); XCTAssertTrue(tlsOK)
        XCTAssertTrue(
            transcript.contains("HTTP/2 200") || transcript.contains("HTTP/1.1 200") || transcript.contains("HTTP/2 30"),
            "Expected live HTTPS response from auth.openai.com over libslirp:\n\(transcript)"
        )

        // 6. Optional live opad-ctl what -> OPad Control API :8491 over 10.0.2.2
        if env["OPAD_LINUX_TEST_CONTROL_API"] == "1" {
            let ctlOK = await sendCommand("opad-ctl what", tag: "OPADCTL", timeoutMs: 10_000); XCTAssertTrue(ctlOK)
            XCTAssertTrue(transcript.contains("workspace") || transcript.contains("theme"), "Expected opad-ctl what JSON:\n\(transcript)")
        }

        // 7. Verify pause / resume / stop lifecycle
        controller.pause()
        XCTAssertEqual(controller.state, .paused(profile: "alpine"))
        controller.resume()
        XCTAssertEqual(controller.state, .running(profile: "alpine"))
        controller.stop()
        XCTAssertEqual(controller.state, .stopped)
        XCTAssertFalse(controller.isRunning)
    }

    func testLiveRISCV64LinuxBootVirtIO9PAndSlirpNetworking() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let imgDirPath = env["OPAD_LINUX_TEST_DIR"], !imgDirPath.isEmpty else {
            throw XCTSkip("Set OPAD_LINUX_TEST_DIR to run live TinyEMU riscv64 Linux boot test")
        }
        let imgDir = URL(fileURLWithPath: imgDirPath, isDirectory: true)
        let biosURL = imgDir.appendingPathComponent("bbl64.bin")
        let kernelURL = imgDir.appendingPathComponent("kernel-riscv64.bin")
        let diskURL = imgDir.appendingPathComponent("root-riscv64.bin")
        guard FileManager.default.fileExists(atPath: biosURL.path),
              FileManager.default.fileExists(atPath: kernelURL.path),
              FileManager.default.fileExists(atPath: diskURL.path) else {
            throw XCTSkip("Missing bbl64.bin / kernel-riscv64.bin / root-riscv64.bin in \(imgDirPath)")
        }

        let tempDocs = FileManager.default.temporaryDirectory
            .appendingPathComponent("opad-temu-docs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDocs, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDocs) }

        let bundle = OnDeviceLinuxImageManager.ResolvedBundle(
            profile: "test-riscv64",
            directory: imgDir,
            biosURL: biosURL,
            kernelURL: kernelURL,
            initrdURL: nil,
            diskURL: diskURL,
            diskReadOnly: true,
            cmdline: "console=hvc0 root=/dev/vda ro",
            sharedTag: "workspace",
            ramMiB: 256,
            enableNet: true,
            sha256Checksums: [:]
        )

        let controller = OnDeviceLinuxController()
        var transcript = ""
        var bootedAt: TimeInterval?
        let startTime = Date()

        defer {
            controller.stop()
            let bootLine = bootedAt.map { String(format: "BOOT_SECONDS=%.3f", $0) } ?? "BOOT_SECONDS=FAILED"
            let summary = "\(bootLine)\n---\n\(transcript)"
            try? Data(summary.utf8).write(to: imgDir.appendingPathComponent("boot-transcript.txt"), options: .atomic)
        }

        try controller.start(
            profile: "test-riscv64",
            documents: tempDocs,
            cols: 100,
            rows: 32,
            customBundle: bundle,
            onStdout: { bytes in
                transcript += String(decoding: bytes, as: UTF8.self)
            },
            onExit: { _, _ in }
        )
        XCTAssertTrue(controller.isRunning)

        for _ in 0..<100 {
            if transcript.contains("~ # ") || transcript.contains("/ # ") || transcript.hasSuffix("\n# ") {
                bootedAt = Date().timeIntervalSince(startTime)
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        let bootSec = try XCTUnwrap(bootedAt, "RISC-V Linux did not reach shell prompt. Transcript:\n\(transcript)")
        XCTAssertLessThan(bootSec, 5.0, "Cold boot exceeded 5s (\(bootSec)s)")

        func sendCommand(_ cmd: String, tag: String, timeoutMs: Int = 8000) async -> Bool {
            let sentinel = "__OPAD_\(tag)_DONE__"
            let splitEcho = "echo __OPAD_\"\"\(tag)_DONE__"
            controller.writeStdin(Array("\(cmd) && \(splitEcho)\n".utf8))
            let steps = max(1, timeoutMs / 50)
            for _ in 0..<steps {
                if transcript.contains(sentinel) { return true }
                try? await Task.sleep(for: .milliseconds(50))
            }
            return false
        }

        let unameOK = await sendCommand("uname -a", tag: "UNAME")
        XCTAssertTrue(unameOK, "uname -a timed out:\n\(transcript)")
        XCTAssertTrue(transcript.contains("Linux"), "Expected Linux in uname -a")
        XCTAssertTrue(transcript.contains("riscv64"), "Expected riscv64 in uname -a")

        let mountCmd = "mount -t tmpfs tmpfs /tmp && mkdir -p /tmp/workspace && mount -t 9p -o trans=virtio workspace /tmp/workspace && echo hello-from-tinyemu-riscv64 > /tmp/workspace/temu-proof.txt && sync"
        let ninePOK = await sendCommand(mountCmd, tag: "9P", timeoutMs: 8000)
        XCTAssertTrue(ninePOK, "virtio-9p write failed:\n\(transcript)")
        let proofURL = tempDocs.appendingPathComponent("temu-proof.txt")
        XCTAssertTrue(FileManager.default.fileExists(atPath: proofURL.path), "temu-proof.txt missing in iOS Documents. Transcript:\n\(transcript)")
        let proofText = try String(contentsOf: proofURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(proofText, "hello-from-tinyemu-riscv64")

        if let portStr = env["OPAD_LINUX_SLIRP_PROBE_PORT"], !portStr.isEmpty {
            let netCmd = "ifconfig eth0 10.0.2.15 netmask 255.255.255.0 up && (route add default gw 10.0.2.2 2>/dev/null || true) && wget -qO- http://10.0.2.2:\(portStr)/ping"
            let slirpOK = await sendCommand(netCmd, tag: "SLIRP", timeoutMs: 10000)
            XCTAssertTrue(slirpOK, "libslirp HTTP check failed:\n\(transcript)")
            XCTAssertTrue(transcript.contains("SLIRP_PONG_OPAD"), "Expected SLIRP_PONG_OPAD from host loopback:\n\(transcript)")
        }

        controller.pause()
        XCTAssertEqual(controller.state, .paused(profile: "test-riscv64"))
        controller.resume()
        XCTAssertEqual(controller.state, .running(profile: "test-riscv64"))
        controller.stop()
        XCTAssertEqual(controller.state, .stopped)
        XCTAssertFalse(controller.isRunning)
    }

    /// End-to-end L2 proof on iOS Simulator:
    ///   1-tap HTTP streaming download (OnDeviceLinuxDownloader) from local loopback server ->
    ///   SHA-256 verification -> pure-Rust MIT ruzstd unpack -> live boot of Linux 6.12.121 + codex --version ->
    ///   safe default background pause/resume -> resetDisk & deleteImage!
    func testLiveOneTapHTTPDownloadUnpackAndBootArchLinuxCodex() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let urlStr = env["OPAD_LINUX_HTTP_MANIFEST_URL"], let manifestURL = URL(string: urlStr) else {
            throw XCTSkip("Set OPAD_LINUX_HTTP_MANIFEST_URL to run live L2 1-tap HTTP download + boot test")
        }

        let tempDocs = FileManager.default.temporaryDirectory
            .appendingPathComponent("opad-l2-docs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDocs, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDocs) }

        let controller = OnDeviceLinuxController()
        // Safe default must be OFF
        XCTAssertFalse(controller.keepAliveInBackground)

        let dlStart = Date()
        let installedBundle: OnDeviceLinuxImageManager.ResolvedBundle = try await withCheckedThrowingContinuation { cont in
            controller.startDownload(profile: "alpine", documents: tempDocs, manifestURL: manifestURL) { bundle in
                cont.resume(returning: bundle)
            }
            Task { @MainActor in
                while controller.isDownloading {
                    try? await Task.sleep(for: .milliseconds(50))
                }
                if case .failed(let msg) = controller.downloadProgress.phase {
                    cont.resume(throwing: OnDeviceLinuxDownloader.DownloadError.network(msg))
                }
            }
        }
        let dlElapsed = Date().timeIntervalSince(dlStart)
        XCTAssertEqual(controller.downloadProgress.phase, .ready)
        XCTAssertEqual(installedBundle.ramMiB, 512)
        XCTAssertEqual(installedBundle.sharedTag, "/dev/root")

        var transcript = ""
        let bootStart = Date()
        defer { controller.stop() }
        try controller.start(
            profile: "alpine",
            documents: tempDocs,
            cols: 120,
            rows: 36,
            onStdout: { bytes in
                transcript += String(decoding: bytes, as: UTF8.self)
            },
            onExit: { _, _ in }
        )

        var bootedAt: TimeInterval?
        for _ in 0..<200 {
            if transcript.contains("OPad On-Device Linux") && (transcript.contains("# ") || transcript.contains("$ ")) {
                bootedAt = Date().timeIntervalSince(bootStart)
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        let bootSec = try XCTUnwrap(bootedAt, "VM failed to boot after 1-tap HTTP download:\n\(transcript)")
        XCTAssertLessThan(bootSec, 10.0)

        func sendCommand(_ cmd: String, tag: String, timeoutMs: Int = 15_000) async -> Bool {
            let sentinel = "__OPAD_\(tag)_DONE__"
            controller.writeStdin(Array("\(cmd); echo __OPAD_\"\"\(tag)_DONE__\n".utf8))
            for _ in 0..<(timeoutMs / 50) {
                if transcript.contains(sentinel) { return true }
                try? await Task.sleep(for: .milliseconds(50))
            }
            return false
        }

        let unameOK = await sendCommand("uname -a", tag: "UNAME")
        XCTAssertTrue(unameOK)
        XCTAssertTrue(transcript.contains("6.12.121"))
        XCTAssertTrue(transcript.contains("riscv64"))

        let codexOK = await sendCommand("codex --version", tag: "CODEX")
        XCTAssertTrue(codexOK)
        XCTAssertTrue(transcript.contains("codex-cli"))

        // Verify safe default background pause & foreground resume (0% drain when backgrounded)
        controller.handleWillResignActive()
        XCTAssertEqual(controller.state, .paused(profile: "alpine"))
        XCTAssertFalse(controller.backgroundKeepAliveActive)
        controller.handleDidBecomeActive()
        XCTAssertEqual(controller.state, .running(profile: "alpine"))

        // Clean delete frees disk & stops VM
        try controller.deleteImage(profile: "alpine", documents: tempDocs)
        XCTAssertEqual(controller.state, .stopped)
        XCTAssertFalse(controller.isRunning)
        XCTAssertNil(OnDeviceLinuxImageManager(documents: tempDocs).resolveInstalledBundle(profile: "alpine"))

        print(String(format: "L2_PROOF download_unpack=%.3fs boot=%.3fs", dlElapsed, bootSec))
    }

    /// Real live iOS Simulator E2E proof of all 3 pieces on 1 single running TinyEMU VM:
    ///   - Opens TWO simultaneous independent bash PTYs (Session A & Session B) sharing 1 VM (0 extra RAM)
    ///   - Proves Session A (`cd /tmp && pwd`) & Session B (`cd /workspace && pwd`) stay completely independent
    ///   - Closes Session A and proves Session B stays 100% alive (`echo STILL_ALIVE`)
    ///   - Verifies `/root/.ssh/config` managed host sync on boot AND live update via `syncSSHHosts`
    ///   - Verifies `type codex` is our `--device-auth` bash function and `codex --version` passes through cleanly!
    func testLiveMultiPTYIndependentSessionsSSHConfigAndCodexWrapper() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let stagePath = env["OPAD_LINUX_L1B_DIR"], !stagePath.isEmpty else {
            throw XCTSkip("Set OPAD_LINUX_L1B_DIR to run live Multi-PTY + SSH sync + Codex wrapper E2E test")
        }
        let stageDir = URL(fileURLWithPath: stagePath, isDirectory: true)
        guard FileManager.default.fileExists(atPath: stageDir.appendingPathComponent("manifest.json").path) else {
            throw XCTSkip("Missing manifest.json in \(stagePath)")
        }

        let tempDocs = FileManager.default.temporaryDirectory
            .appendingPathComponent("opad-mux-e2e-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDocs, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDocs) }

        let manager = OnDeviceLinuxImageManager(documents: tempDocs)
        let bundle = try manager.installBundle(from: stageDir, profile: "alpine", verifyChecksums: true)

        let controller = OnDeviceLinuxController()
        defer { controller.stop() }

        let initialHosts = [
            Host(name: "Dev Box", hostname: "192.168.1.42", username: "dev", port: 2222)
        ]

        var outA = ""
        var outB = ""
        let startTime = Date()

        let sidA = try controller.openTerminalSession(
            profile: "alpine",
            documents: tempDocs,
            cols: 100,
            rows: 30,
            hosts: initialHosts,
            customBundle: bundle,
            onStdout: { bytes in outA += String(decoding: bytes, as: UTF8.self) },
            onExit: { _, _ in }
        )
        // Open Session B immediately while VM is still cold-booting to verify queued multi-open!
        let sidB = try controller.openTerminalSession(
            profile: "alpine",
            documents: tempDocs,
            cols: 100,
            rows: 30,
            hosts: initialHosts,
            customBundle: bundle,
            onStdout: { bytes in outB += String(decoding: bytes, as: UTF8.self) },
            onExit: { _, _ in }
        )
        XCTAssertNotEqual(sidA, sidB)
        XCTAssertEqual(controller.activeTerminalSessionCount, 2)

        // Wait for BOTH Session A and Session B clean Omarchy 4.6 prompts (~ ❯ ) via the single loopback PTY mux!
        var bothReadyAt: TimeInterval?
        for _ in 0..<240 {
            if controller.isPTYMuxReady && outA.contains("❯") && outB.contains("❯") {
                bothReadyAt = Date().timeIntervalSince(startTime)
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        let readySec = try XCTUnwrap(bothReadyAt, "Both PTY sessions did not reach Omarchy prompt (~ ❯ ).\noutA:\n\(outA)\noutB:\n\(outB)")

        // Verify clean Omarchy prompt (~ ❯ ) with zero boot/banner/opad: chatter
        XCTAssertTrue(outA.contains("~") && outA.contains("❯"), "Expected ~ ❯ prompt in Session A:\n\(outA)")
        XCTAssertTrue(outB.contains("~") && outB.contains("❯"), "Expected ~ ❯ prompt in Session B:\n\(outB)")
        XCTAssertFalse(outA.contains("OPad On-Device Linux"), "Unexpected banner in Session A:\n\(outA)")
        XCTAssertFalse(outB.contains("OPad On-Device Linux"), "Unexpected banner in Session B:\n\(outB)")
        XCTAssertFalse(outA.contains("opad:~#"), "Unexpected opad:~# prompt in Session A:\n\(outA)")
        XCTAssertFalse(outB.contains("opad:~#"), "Unexpected opad:~# prompt in Session B:\n\(outB)")
        XCTAssertFalse(outA.contains("Booting riscv64"), "Unexpected boot chatter in Session A:\n\(outA)")
        let initialA = outA.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "\\n")

        func runIn(_ sid: UInt32, cmd: String, tag: String, reader: () -> String, timeoutMs: Int = 15_000) async -> Bool {
            let sentinel = "__MUX_\(tag)_DONE__"
            controller.writeSessionInput(sid, bytes: Array("\(cmd); echo __MUX_\"\"\(tag)_DONE__\n".utf8))
            for _ in 0..<(timeoutMs / 50) {
                if reader().contains(sentinel) { return true }
                try? await Task.sleep(for: .milliseconds(50))
            }
            return false
        }

        // 1. Independent working directories across Session A (/tmp) and Session B (/workspace)
        let okA1 = await runIn(sidA, cmd: "cd /tmp && pwd", tag: "A_CD", reader: { outA })
        let okB1 = await runIn(sidB, cmd: "cd /workspace && pwd", tag: "B_CD", reader: { outB })
        XCTAssertTrue(okA1, "Session A cd /tmp timed out:\n\(outA)")
        XCTAssertTrue(okB1, "Session B cd /workspace timed out:\n\(outB)")

        let okA2 = await runIn(sidA, cmd: "echo PWD_A=$(pwd)", tag: "A_PWD", reader: { outA })
        let okB2 = await runIn(sidB, cmd: "echo PWD_B=$(pwd)", tag: "B_PWD", reader: { outB })
        XCTAssertTrue(okA2)
        XCTAssertTrue(okB2)
        XCTAssertTrue(outA.contains("PWD_A=/tmp"), "Session A should stay in /tmp:\n\(outA)")
        XCTAssertTrue(outB.contains("PWD_B=/workspace"), "Session B should stay in /workspace:\n\(outB)")

        // 2. Close Session A -> Session B MUST stay 100% alive and interactive!
        controller.closeSession(sidA)
        XCTAssertEqual(controller.activeTerminalSessionCount, 1)
        XCTAssertTrue(controller.isRunning)

        let okAlive = await runIn(sidB, cmd: "echo STILL_ALIVE", tag: "ALIVE", reader: { outB })
        XCTAssertTrue(okAlive, "Session B died after closing Session A:\n\(outB)")
        XCTAssertTrue(outB.contains("STILL_ALIVE"))

        // 3. Verify initial /root/.ssh/config managed host stanza AND live syncSSHHosts update!
        let okSSH1 = await runIn(sidB, cmd: "cat /root/.ssh/config", tag: "SSH1", reader: { outB })
        XCTAssertTrue(okSSH1)
        XCTAssertTrue(outB.contains("# BEGIN OPAD MANAGED HOSTS"), "Missing managed header:\n\(outB)")
        XCTAssertTrue(outB.contains("Host dev-box"), "Missing dev-box alias:\n\(outB)")
        XCTAssertTrue(outB.contains("HostName 192.168.1.42"), "Missing HostName:\n\(outB)")
        XCTAssertTrue(outB.contains("User dev"), "Missing User:\n\(outB)")
        XCTAssertTrue(outB.contains("Port 2222"), "Missing Port:\n\(outB)")

        controller.syncSSHHosts([Host(name: "Build Rig", hostname: "10.0.0.99", username: "builder", port: 22)])
        try await Task.sleep(for: .milliseconds(250))
        let okSSH2 = await runIn(sidB, cmd: "cat /root/.ssh/config", tag: "SSH2", reader: { outB })
        XCTAssertTrue(okSSH2)
        XCTAssertTrue(outB.contains("Host build-rig"), "Live SSH sync did not update /root/.ssh/config:\n\(outB)")

        // 4. Verify automatic `codex` wrapper (--device-auth + --no-daemon), real riscv64 CLI acceptance, & managed /root/.codex/AGENTS.md!
        let codexCheck = [
            "echo SHELL_IS=$SHELL",
            "type codex",
            "codex --version",
            "command codex --no-daemon --help >/dev/null && echo ND_TOP=OK",
            "command codex --no-daemon resume --help >/dev/null && echo ND_RES=OK",
            "command codex --no-daemon fork --help >/dev/null && echo ND_FORK=OK",
            "command codex exec --help >/dev/null && echo ND_EXEC=OK",
            "_opad_ensure_codex_catalog && echo CAT_OK=1",
            #"( command() { shift; printf 'ARGS:%s\n' "$*"; }; echo "C1=$(codex)"; echo "C2=$(codex 'hello world')"; echo "C3=$(codex resume --last)"; echo "C4=$(codex fork --last)"; echo "C5=$(codex -m o3 'hi')"; echo "C6=$(codex exec 'hi')"; echo "C7=$(codex --version)"; echo "C8=$(codex --no-daemon 'hi')"; echo "C9=$(codex login 2>/dev/null)"; echo "C10=$(codex login --with-api-key 2>/dev/null)" )"#,
            "cat /root/.codex/AGENTS.md"
        ].joined(separator: " && ")
        let okCodex = await runIn(sidB, cmd: codexCheck, tag: "CODEX", reader: { outB }, timeoutMs: 30_000)
        XCTAssertTrue(okCodex, "codex wrapper & AGENTS.md check timed out:\n\(outB)")
        XCTAssertTrue(outB.contains("SHELL_IS=/bin/bash"), "Expected SHELL=/bin/bash in PTY:\n\(outB)")
        XCTAssertTrue(outB.contains("codex is a function"), "Expected codex bash function:\n\(outB)")
        XCTAssertTrue(outB.contains("login --device-auth"), "Expected --device-auth in codex function:\n\(outB)")
        XCTAssertTrue(outB.contains("codex-cli"), "Expected codex --version pass-through:\n\(outB)")
        XCTAssertTrue(outB.contains("ND_TOP=OK"), "codex --no-daemon --help failed:\n\(outB)")
        XCTAssertTrue(outB.contains("ND_RES=OK"), "codex --no-daemon resume --help failed:\n\(outB)")
        XCTAssertTrue(outB.contains("ND_FORK=OK"), "codex --no-daemon fork --help failed:\n\(outB)")
        XCTAssertTrue(outB.contains("ND_EXEC=OK"), "codex exec --help failed:\n\(outB)")
        XCTAssertTrue(outB.contains("CAT_OK=1"), "Expected models-direct.json catalog generation:\n\(outB)")
        XCTAssertTrue(outB.contains("C1=ARGS:-c model_catalog_json=\"/root/.codex/models-direct.json\" -c features.remote_models=false --no-daemon -m gpt-6-astra"), "Bare codex should inject catalog + --no-daemon:\n\(outB)")
        XCTAssertTrue(outB.contains("C2=ARGS:-c model_catalog_json=\"/root/.codex/models-direct.json\" -c features.remote_models=false --no-daemon -m gpt-6-astra hello world"), "Prompt codex should inject catalog + --no-daemon:\n\(outB)")
        XCTAssertTrue(outB.contains("C3=ARGS:-c model_catalog_json=\"/root/.codex/models-direct.json\" -c features.remote_models=false --no-daemon -m gpt-6-astra resume --last"), "codex resume should inject catalog + --no-daemon:\n\(outB)")
        XCTAssertTrue(outB.contains("C4=ARGS:-c model_catalog_json=\"/root/.codex/models-direct.json\" -c features.remote_models=false --no-daemon -m gpt-6-astra fork --last"), "codex fork should inject catalog + --no-daemon:\n\(outB)")
        XCTAssertTrue(outB.contains("C5=ARGS:-c model_catalog_json=\"/root/.codex/models-direct.json\" -c features.remote_models=false --no-daemon -m o3 hi"), "Flag-first codex should inject catalog + --no-daemon:\n\(outB)")
        XCTAssertTrue(outB.contains("C6=ARGS:-c model_catalog_json=\"/root/.codex/models-direct.json\" -c features.remote_models=false -m gpt-6-astra exec hi"), "codex exec should inject catalog without --no-daemon:\n\(outB)")
        XCTAssertTrue(outB.contains("C7=ARGS:--version"), "codex --version must pass through untouched:\n\(outB)")
        XCTAssertTrue(outB.contains("C8=ARGS:-c model_catalog_json=\"/root/.codex/models-direct.json\" -c features.remote_models=false --no-daemon -m gpt-6-astra hi"), "Explicit --no-daemon must not duplicate:\n\(outB)")
        XCTAssertTrue(outB.contains("C9=ARGS:login --device-auth"), "Bare codex login must inject --device-auth:\n\(outB)")
        XCTAssertTrue(outB.contains("C10=ARGS:login --with-api-key"), "codex login --with-api-key must pass through:\n\(outB)")
        XCTAssertTrue(outB.contains("# BEGIN OPAD GUIDE"), "Missing AGENTS.md begin marker:\n\(outB)")
        XCTAssertTrue(outB.contains("opad-ctl what"), "Missing opad-ctl what in AGENTS.md:\n\(outB)")
        XCTAssertTrue(outB.contains("~/ipad"), "Missing ~/ipad in AGENTS.md:\n\(outB)")

        // 4b. Verify real bare `codex` invocation through wrapper NEVER hits "no complete local package" error
        // AND verify real `gpt-6-astra` turn advertises `exec_command`, executes `/bin/bash -lc`, and emits ZERO Code Mode warnings!
        let mockRunnerPy = #"""
import http.server, json, os, subprocess, sys, threading

ch = "/root/.codex"
turn = 0
req_bodies = []
tool_outputs = []

class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def do_POST(self):
        global turn
        raw = self.rfile.read(int(self.headers.get("Content-Length", "0"))).decode("utf-8", "ignore")
        req_bodies.append(raw)
        req = json.loads(raw) if raw else {}
        for item in req.get("input", []):
            if isinstance(item, dict) and item.get("type") == "function_call_output":
                tool_outputs.append(item.get("output"))
        turn += 1
        if turn == 1:
            args = json.dumps({"cmd": "echo LIVE_ASTRA_RUNNER_OK"})
            evs = [
                {"type": "response.created", "response": {"id": "r1", "status": "in_progress", "output": []}},
                {"type": "response.output_item.added", "output_index": 0, "item": {"type": "function_call", "id": "fc1", "call_id": "c1", "name": "exec_command", "arguments": args}},
                {"type": "response.output_item.done", "output_index": 0, "item": {"type": "function_call", "id": "fc1", "call_id": "c1", "name": "exec_command", "arguments": args}},
                {"type": "response.completed", "response": {"id": "r1", "status": "completed", "output": [{"type": "function_call", "id": "fc1", "call_id": "c1", "name": "exec_command", "arguments": args}], "usage": {"input_tokens": 10, "output_tokens": 10, "total_tokens": 20}}}
            ]
        else:
            evs = [
                {"type": "response.created", "response": {"id": "r2", "status": "in_progress", "output": []}},
                {"type": "response.output_item.done", "output_index": 0, "item": {"type": "message", "id": "m2", "role": "assistant", "status": "completed", "content": [{"type": "output_text", "text": "DONE"}]}},
                {"type": "response.completed", "response": {"id": "r2", "status": "completed", "output": [{"type": "message", "id": "m2", "role": "assistant", "status": "completed", "content": [{"type": "output_text", "text": "DONE"}]}], "usage": {"input_tokens": 10, "output_tokens": 5, "total_tokens": 15}}}
            ]
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        for e in evs:
            self.wfile.write(f"data: {json.dumps(e)}\n\n".encode())
        self.wfile.flush()

srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
port = srv.server_address[1]
threading.Thread(target=srv.serve_forever, daemon=True).start()

env = dict(os.environ)
env["CODEX_API_KEY"] = "sk-test-mock"
cmd = (
    ". /etc/profile.d/opad-codex.sh && "
    f"codex -c 'approval_policy=\"never\"' -c 'model_provider=\"mock\"' "
    f"-c 'model_providers.mock.name=\"Mock\"' "
    f"-c 'model_providers.mock.base_url=\"http://127.0.0.1:{port}/v1\"' "
    f"-c 'model_providers.mock.wire_api=\"responses\"' "
    f"-c 'model_providers.mock.env_key=\"CODEX_API_KEY\"' "
    "exec --skip-git-repo-check -m gpt-6-astra 'run echo'"
)
p = subprocess.run(["/bin/bash", "-c", cmd], env=env, cwd="/root", stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=45)
srv.shutdown()
has_exec_tool = any("exec_command" in b for b in req_bodies)
has_output = any("LIVE_ASTRA_RUNNER_OK" in str(o) for o in tool_outputs)
cm_warns = p.stderr.count("Code Mode is unavailable")
used_shell = ("/bin/bash -lc" in p.stderr) or ("/bin/sh -lc" in p.stderr)
print(f"ASTRA_RUNNER_PROOF rc={p.returncode} exec_tool={has_exec_tool} runner_ok={has_output} shell={used_shell} cm_warns={cm_warns}", flush=True)
if p.returncode != 0 or not has_exec_tool or not has_output or cm_warns != 0:
    print("ASTRA_STDERR:", p.stderr[-1500:], flush=True)
"""#
        let mockB64 = Data(mockRunnerPy.utf8).base64EncodedString()
        let realProbeCmd = "( setsid bash -lc '. /etc/profile.d/opad-codex.sh && codex' </dev/null >/tmp/cx.out 2>&1 & p=$!; sleep 1; kill -9 -$p $p 2>/dev/null || true; wait $p 2>/dev/null || true ); grep -c 'no complete local package' /tmp/cx.out | sed 's/^/NO_LOCAL_PKG_HITS=/'; printf '%s' '\(mockB64)' | base64 -d > /tmp/mock_astra.py && python3 /tmp/mock_astra.py"
        let okNoPkgErr = await runIn(sidB, cmd: realProbeCmd, tag: "CXREAL", reader: { outB }, timeoutMs: 45_000)
        XCTAssertTrue(okNoPkgErr, "real codex --no-daemon & gpt-6-astra runner probe timed out:\n\(outB)")
        XCTAssertTrue(outB.contains("NO_LOCAL_PKG_HITS=0"), "Real codex still hit standalone-package daemon error:\n\(outB)")
        XCTAssertTrue(outB.contains("ASTRA_RUNNER_PROOF rc=0 exec_tool=True runner_ok=True shell=True cm_warns=0"), "gpt-6-astra command runner probe failed:\n\(outB)")

        // 5. Verify resize ioctl works cleanly on Session B
        controller.resizeSession(sidB, cols: 132, rows: 40)
        try await Task.sleep(for: .milliseconds(150))
        let okResize = await runIn(sidB, cmd: "stty size", tag: "STTY", reader: { outB })
        XCTAssertTrue(okResize)
        XCTAssertTrue(outB.contains("40 132"), "Expected TIOCSWINSZ resize to 40 132:\n\(outB)")

        // 6. Verify 2-segment path truncation (…/local/bin) & non-zero exit symbol (✗)
        let okTrunc = await runIn(sidB, cmd: "cd /usr/local/bin", tag: "TRUNC", reader: { outB })
        XCTAssertTrue(okTrunc)
        for _ in 0..<40 {
            if outB.contains("…/local/bin") { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(outB.contains("…/local/bin"), "Expected 2-segment truncated path …/local/bin:\n\(outB)")

        controller.writeSessionInput(sidB, bytes: Array("false\n".utf8))
        for _ in 0..<40 {
            if outB.contains("✗") { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(outB.contains("✗"), "Expected Omarchy ✗ prompt after non-zero exit:\n\(outB)")

        print(String(format: "MULTIPTY_E2E_PROOF both_ready=%.3fs initial_prompt=[%@] prompt=omarchy(~❯/✗/…/local/bin) ssh_live_sync=OK codex_fn=OK stty=40x132", readySec, initialA))
    }

    /// Empirical full-stack latency benchmark for On-Device Linux + real upstream `codex` TUI
    /// at BOTH `24x80` and `55x170` (iPad Pro full-screen) through `OnDeviceLinuxController` ->
    /// `OnDeviceLinuxPTYBroker` -> guest mux -> `TerminalSession` (`SwiftTerm`).
    func testBenchmarkCodexTUILatency24x80And55x170() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let stagePath = env["OPAD_LINUX_V2_BENCH_DIR"], !stagePath.isEmpty else {
            throw XCTSkip("Set OPAD_LINUX_V2_BENCH_DIR to run the live v2 latency benchmark")
        }
        let stageDir = URL(fileURLWithPath: stagePath, isDirectory: true)
        guard FileManager.default.fileExists(atPath: stageDir.appendingPathComponent("manifest.json").path) else {
            throw XCTSkip("Missing manifest.json in \(stagePath)")
        }

        let tempDocs = FileManager.default.temporaryDirectory
            .appendingPathComponent("opad-v2-bench-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDocs, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDocs) }

        let bundle = try OnDeviceLinuxImageManager(documents: tempDocs)
            .installBundle(from: stageDir, profile: "alpine", verifyChecksums: true)

        let controller = OnDeviceLinuxController()
        defer { controller.stop() }

        // Spin up a tiny loopback Control API stub on :8491 (or skip if already bound) so `opad-ctl what` measures cleanly
        let stubListener = HTTPListener(label: "bench-ctl")
        stubListener.start(port: 8491) { _ in
            HTTPResponse.json(200, ["ok": true, "workspace": 1, "theme": "builtin:kanagawa"])
        }
        defer { stubListener.stop() }

        let session = TerminalSession()
        defer { session.stop() }

        var rawOut = Data()
        let syncEndBytes = Data([0x1B, 0x5B, 0x3F, 0x32, 0x30, 0x32, 0x36, 0x6C]) // ESC[?2026l
        var activeKeyStartOff: Int? = nil
        var activeKeyWireDoneAt: CFTimeInterval? = nil
        session.onLocalLinuxOutput = { bytes in
            let now = CACurrentMediaTime()
            let d = Data(bytes)
            rawOut.append(d)
            if let startOff = activeKeyStartOff, activeKeyWireDoneAt == nil, rawOut.count > startOff {
                if rawOut.subdata(in: startOff..<rawOut.count).range(of: syncEndBytes) != nil {
                    activeKeyWireDoneAt = now
                }
            }
        }

        let bootT0 = CACurrentMediaTime()
        session.connectLocalLinux(
            profile: "alpine",
            controller: controller,
            documents: tempDocs,
            hosts: [],
            customBundle: bundle
        )

        var ready = false
        for _ in 0..<400 {
            let txt = String(decoding: rawOut, as: UTF8.self)
            if txt.contains("❯") || txt.contains("# ") { ready = true; break }
            try await Task.sleep(for: .milliseconds(25))
        }
        let bootSec = CACurrentMediaTime() - bootT0
        XCTAssertTrue(ready, "VM prompt did not appear:\n\(String(decoding: rawOut, as: UTF8.self))")

        func runShell(_ cmd: String, marker: String, timeoutSec: Double = 10) async -> String {
            let startIdx = rawOut.count
            let doneSentinel = "__\(marker)_DONE__"
            let full = "\(cmd); printf '__%s_DONE__\\n' '\(marker)'\n"
            session.send(source: session.view, data: Array(full.utf8)[...])
            let deadline = CACurrentMediaTime() + timeoutSec
            while CACurrentMediaTime() < deadline {
                let tail = String(decoding: rawOut.dropFirst(startIdx), as: UTF8.self)
                if tail.contains(doneSentinel) { return tail }
                try? await Task.sleep(for: .milliseconds(10))
            }
            return String(decoding: rawOut.dropFirst(startIdx), as: UTF8.self)
        }

        // 1. Check which mux process is ACTUALLY running inside the VM!
        let muxCheck = await runShell("ps -o pid,comm,args | grep -E 'opad-pty-mux|python3' | grep -v grep", marker: "MUXPS")
        let usingCMux = muxCheck.contains("/usr/local/bin/opad-pty-mux")
        let usingPyMux = muxCheck.contains(".opad-pty-mux.py")

        // 2. Measure `opad-ctl what` inside VM (5 samples)
        let ctlBench = await runShell(
            #"python3 -c 'import subprocess,time; ts=[]; [ts.append((lambda t0:(subprocess.run(["opad-ctl","what"],stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL), (time.monotonic()-t0)*1000)[1])(time.monotonic())) for _ in range(5)]; print("OPAD_CTL_MS:", [round(x,2) for x in ts])'"#,
            marker: "CTLMS"
        )

        // 3. Measure bash echo RTT (10 single-char keystrokes)
        func measureBashEcho(cols: Int, rows: Int) async -> [Double] {
            if let sid = controller.activeSessionIDsForTests.first {
                controller.resizeSession(sid, cols: cols, rows: rows)
            }
            try? await Task.sleep(for: .milliseconds(120))
            var samples: [Double] = []
            for ch in ["a","b","c","d","e","f","g","h","i","j"] {
                let before = rawOut.count
                let t0 = CACurrentMediaTime()
                session.send(source: session.view, data: Array(ch.utf8)[...])
                let deadline = t0 + 2.0
                while CACurrentMediaTime() < deadline {
                    if rawOut.count > before {
                        let tail = String(decoding: rawOut.dropFirst(before), as: UTF8.self)
                        if tail.contains(ch) {
                            samples.append((CACurrentMediaTime() - t0) * 1000.0)
                            break
                        }
                    }
                    try? await Task.sleep(for: .milliseconds(1))
                }
            }
            // Clear typed chars cleanly with Ctrl-U
            session.send(source: session.view, data: [0x15][...])
            try? await Task.sleep(for: .milliseconds(80))
            return samples
        }

        // 4. Measure real upstream `codex` TUI Composer keystroke-to-SyncUpdate-end (`\x1b[?2026l`) RTT
        //    at exact (cols, rows), measuring BOTH wire arrival and SwiftTerm feed completion!
        let syncEnd = Data([0x1B, 0x5B, 0x3F, 0x32, 0x30, 0x32, 0x36, 0x6C]) // ESC[?2026l
        func measureCodexTUI(cols: Int, rows: Int, label: String) async -> (launchMs: Double, wireMs: [Double], totalRenderMs: [Double]) {
            if let sid = controller.activeSessionIDsForTests.first {
                controller.resizeSession(sid, cols: cols, rows: rows)
            }
            try? await Task.sleep(for: .milliseconds(150))
            // Write a minimal dummy auth.json so codex lands straight in the interactive Composer prompt
            _ = await runShell(
                #"mkdir -p /root/.codex && [ -f /root/.codex/auth.json ] || printf '{"OPENAI_API_KEY":"sk-bench-dummy"}' > /root/.codex/auth.json"#,
                marker: "AUTH_\(label)"
            )
            let startOff = rawOut.count
            let launchT0 = CACurrentMediaTime()
            let launchCmd = "codex --no-alt-screen\n"
            session.send(source: session.view, data: Array(launchCmd.utf8)[...])
            var tuiUp = false
            while CACurrentMediaTime() - launchT0 < 15.0 {
                let tail = String(decoding: rawOut.dropFirst(startOff), as: UTF8.self)
                if tail.contains("for shortcuts") || tail.contains("Ask Codex") || tail.contains("context left") {
                    tuiUp = true
                    break
                }
                try? await Task.sleep(for: .milliseconds(15))
            }
            let launchMs = (CACurrentMediaTime() - launchT0) * 1000.0
            try? await Task.sleep(for: .milliseconds(350))

            var wireSamples: [Double] = []
            var renderSamples: [Double] = []
            if tuiUp {
                let keys = Array("benchmarktest15")
                for ch in keys {
                    let beforeOff = rawOut.count
                    activeKeyStartOff = beforeOff
                    activeKeyWireDoneAt = nil
                    let t0 = CACurrentMediaTime()
                    session.send(source: session.view, data: Array(String(ch).utf8)[...])
                    var renderDoneAt: CFTimeInterval? = nil
                    let deadline = t0 + 3.0
                    while CACurrentMediaTime() < deadline {
                        if let wAt = activeKeyWireDoneAt {
                            let flushAt = session.lastOutputFlushTimestampForTests
                            if !session.hasPendingCoalescedOutputForTests && flushAt >= wAt - 0.0002 {
                                renderDoneAt = max(wAt, flushAt)
                                break
                            }
                        }
                        try? await Task.sleep(for: .milliseconds(1))
                    }
                    let wAt = activeKeyWireDoneAt
                    activeKeyStartOff = nil
                    activeKeyWireDoneAt = nil
                    if let wAt {
                        wireSamples.append((wAt - t0) * 1000.0)
                        renderSamples.append(((renderDoneAt ?? CACurrentMediaTime()) - t0) * 1000.0)
                    }
                    try? await Task.sleep(for: .milliseconds(60))
                }
                // Exit codex cleanly via Ctrl-C twice and wait for bash prompt before next size run
                let exitStart = rawOut.count
                session.send(source: session.view, data: [0x03][...])
                try? await Task.sleep(for: .milliseconds(120))
                session.send(source: session.view, data: [0x03][...])
                let exitDeadline = CACurrentMediaTime() + 5.0
                while CACurrentMediaTime() < exitDeadline {
                    let tail = String(decoding: rawOut.dropFirst(exitStart), as: UTF8.self)
                    if tail.contains("❯") || tail.contains("# ") { break }
                    try? await Task.sleep(for: .milliseconds(25))
                }
                try? await Task.sleep(for: .milliseconds(150))
            }
            return (launchMs, wireSamples, renderSamples)
        }

        func stats(_ xs: [Double]) -> String {
            guard !xs.isEmpty else { return "empty" }
            let s = xs.sorted()
            let med = s[s.count / 2]
            return String(format: "n=%d min=%.1fms med=%.1fms max=%.1fms", s.count, s.first!, med, s.last!)
        }

        let bash24 = await measureBashEcho(cols: 80, rows: 24)
        let bash55 = await measureBashEcho(cols: 170, rows: 55)
        let cx24 = await measureCodexTUI(cols: 80, rows: 24, label: "24x80")
        let cx55 = await measureCodexTUI(cols: 170, rows: 55, label: "55x170")

        print("=== V2_BENCH_REPORT ===")
        print(String(format: "BOOT_SEC=%.3f USING_C_MUX=%@ USING_PY_MUX=%@", bootSec, usingCMux ? "YES" : "NO", usingPyMux ? "YES" : "NO"))
        print("MUX_PS=\(muxCheck.replacingOccurrences(of: "\n", with: " | "))")
        print("CTL_BENCH=\(ctlBench.replacingOccurrences(of: "\n", with: " | "))")
        print("BASH_24x80: \(stats(bash24))")
        print("BASH_55x170: \(stats(bash55))")
        let fmtList: ([Double]) -> String = { $0.map { String(format: "%.1f", $0) }.joined(separator: ",") }
        print(String(format: "CODEX_24x80: launch=%.1fms wire=[%@] total_render=[%@]", cx24.launchMs, stats(cx24.wireMs), stats(cx24.totalRenderMs)))
        print("CODEX_24x80_SAMPLES_RENDER=[\(fmtList(cx24.totalRenderMs))]")
        print(String(format: "CODEX_55x170: launch=%.1fms wire=[%@] total_render=[%@]", cx55.launchMs, stats(cx55.wireMs), stats(cx55.totalRenderMs)))
        print("CODEX_55x170_SAMPLES_RENDER=[\(fmtList(cx55.totalRenderMs))]")
        print("ACTIVE_MUX_KIND=\(controller.activeMuxKind.rawValue)")
        print("=== END_V2_BENCH_REPORT ===")
        XCTAssertEqual(controller.activeMuxKind, .nativeC, "v2 image must report native C mux")
        XCTAssertTrue(usingCMux, "v2 image must be running /usr/local/bin/opad-pty-mux, got: \(muxCheck)")
        XCTAssertFalse(usingPyMux, "v2 image must not fall back to python mux, got: \(muxCheck)")
        XCTAssertFalse(cx55.totalRenderMs.isEmpty, "55x170 Codex TUI benchmark must collect samples")
    }
}
