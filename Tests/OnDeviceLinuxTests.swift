import XCTest

final class OnDeviceLinuxTests: XCTestCase {
    func testAddressParsingAndRAMClamping() {
        XCTAssertTrue(OnDeviceLinux.isLocalLinuxAddress("local-linux://alpine"))
        XCTAssertTrue(OnDeviceLinux.isLocalLinuxAddress("LOCAL-LINUX://custom"))
        XCTAssertFalse(OnDeviceLinux.isLocalLinuxAddress("ssh://127.0.0.1"))
        XCTAssertFalse(OnDeviceLinux.isLocalLinuxAddress(nil))

        XCTAssertEqual(OnDeviceLinux.profileName(for: "local-linux://alpine"), "alpine")
        XCTAssertEqual(OnDeviceLinux.profileName(for: "local-linux://My_Dev-Box!"), "my_dev-box")
        XCTAssertEqual(OnDeviceLinux.profileName(for: "local-linux://../escape"), "escape")
        XCTAssertEqual(OnDeviceLinux.profileName(for: "local-linux://"), OnDeviceLinux.defaultProfile)

        XCTAssertEqual(OnDeviceLinux.clampRAMMiB(16), 64)
        XCTAssertEqual(OnDeviceLinux.clampRAMMiB(256), 256)
        XCTAssertEqual(OnDeviceLinux.clampRAMMiB(512), 512)
        XCTAssertEqual(OnDeviceLinux.clampRAMMiB(4096), 1024)
    }

    func testCmdlineRenderingSubstitutesEpochAndSeed() {
        let seed = OnDeviceLinux.generateSeedHex()
        XCTAssertEqual(seed.count, 64)
        XCTAssertTrue(seed.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) })

        let rendered = OnDeviceLinux.renderCmdline(
            template: OnDeviceLinux.defaultCmdline,
            epoch: 1796976000,
            seedHex: seed
        )
        XCTAssertTrue(rendered.contains("opad_epoch=1796976000"))
        XCTAssertTrue(rendered.contains("opad_seed=\(seed)"))
        XCTAssertFalse(rendered.contains("<UNIX_SECONDS>"))
        XCTAssertFalse(rendered.contains("<64_HEX_CHARS_FROM_SecRandomCopyBytes>"))
    }

    func testBundleResolutionChecksumVerificationAndTraversalRejection() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("opad-linux-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let manager = OnDeviceLinuxImageManager(documents: root)
        let dir = manager.profileDirectory("alpine")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let bios = dir.appendingPathComponent("bbl64.bin")
        let kernel = dir.appendingPathComponent("kernel-riscv64.bin")
        let disk = dir.appendingPathComponent("root-riscv64.bin")
        try Data("fake-bios-image".utf8).write(to: bios)
        try Data("fake-kernel-image".utf8).write(to: kernel)
        try Data("fake-disk-image".utf8).write(to: disk)

        let biosSHA = try OnDeviceLinuxImageManager.sha256Hex(of: bios)
        let kernelSHA = try OnDeviceLinuxImageManager.sha256Hex(of: kernel)

        let manifest = OnDeviceLinuxBundle(
            profile: "alpine",
            biosFile: "bbl64.bin",
            kernelFile: "kernel-riscv64.bin",
            diskFile: "root-riscv64.bin",
            ramMiB: 256,
            sha256Checksums: [
                "bbl64.bin": biosSHA,
                "kernel-riscv64.bin": kernelSHA
            ]
        )
        try JSONEncoder().encode(manifest).write(to: dir.appendingPathComponent("manifest.json"))

        let resolved = try manager.resolveBundle(profile: "alpine", verifyChecksums: true)
        XCTAssertEqual(resolved.biosURL.lastPathComponent, "bbl64.bin")
        XCTAssertEqual(resolved.kernelURL?.lastPathComponent, "kernel-riscv64.bin")
        XCTAssertEqual(resolved.diskURL?.lastPathComponent, "root-riscv64.bin")
        XCTAssertEqual(resolved.ramMiB, 256)

        // Checksum mismatch must fail verification
        let badManifest = OnDeviceLinuxBundle(
            profile: "alpine",
            biosFile: "bbl64.bin",
            kernelFile: "kernel-riscv64.bin",
            diskFile: "root-riscv64.bin",
            sha256Checksums: ["bbl64.bin": String(repeating: "0", count: 64)]
        )
        try JSONEncoder().encode(badManifest).write(to: dir.appendingPathComponent("manifest.json"))
        XCTAssertThrowsError(try manager.resolveBundle(profile: "alpine", verifyChecksums: true))

        // Path traversal must be rejected
        XCTAssertThrowsError(try OnDeviceLinuxImageManager.validateFilename("../etc/passwd"))
        XCTAssertThrowsError(try OnDeviceLinuxImageManager.validateFilename("sub/file.bin"))
        XCTAssertThrowsError(try OnDeviceLinuxImageManager.validateFilename(".."))
    }

    func testL1BManifestParsingAndStreamingZstdInstall() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("opad-linux-l1b-test-\(UUID().uuidString)", isDirectory: true)
        let staging = root.appendingPathComponent("staging", isDirectory: true)
        let docs = root.appendingPathComponent("docs", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // Build valid minimal Zstandard raw frames (magic 28 b5 2f fd, FHD 0x20, FCS len, 24-bit raw last block)
        func makeRawZstdFrame(_ payload: Data) -> Data {
            precondition(payload.count <= 255)
            var out = Data([0x28, 0xb5, 0x2f, 0xfd, 0x20, UInt8(payload.count)])
            let hdr = UInt32((payload.count << 3) | 1)
            out.append(UInt8(hdr & 0xff))
            out.append(UInt8((hdr >> 8) & 0xff))
            out.append(UInt8((hdr >> 16) & 0xff))
            out.append(payload)
            return out
        }

        let biosRaw = Data("bbl64-riscv64".utf8)
        let kernelRaw = Data("linux-6.12.121-riscv64".utf8)
        let rootfsRaw = Data("alpine-3.25-codex-ext4".utf8)
        let kernelZst = makeRawZstdFrame(kernelRaw)
        let rootfsZst = makeRawZstdFrame(rootfsRaw)

        let biosURL = staging.appendingPathComponent("bbl64.bin")
        let kernelZstURL = staging.appendingPathComponent("kernel-riscv64-6.12.121.bin.zst")
        let rootfsZstURL = staging.appendingPathComponent("rootfs-alpine-codex.ext4.zst")
        try biosRaw.write(to: biosURL)
        try kernelZst.write(to: kernelZstURL)
        try rootfsZst.write(to: rootfsZstURL)

        let tmpKernelRaw = staging.appendingPathComponent(".kraw")
        let tmpRootfsRaw = staging.appendingPathComponent(".rraw")
        try kernelRaw.write(to: tmpKernelRaw)
        try rootfsRaw.write(to: tmpRootfsRaw)

        let biosSHA = try OnDeviceLinuxImageManager.sha256Hex(of: biosURL)
        let kernelRawSHA = try OnDeviceLinuxImageManager.sha256Hex(of: tmpKernelRaw)
        let kernelZstSHA = try OnDeviceLinuxImageManager.sha256Hex(of: kernelZstURL)
        let rootfsRawSHA = try OnDeviceLinuxImageManager.sha256Hex(of: tmpRootfsRaw)
        let rootfsZstSHA = try OnDeviceLinuxImageManager.sha256Hex(of: rootfsZstURL)
        try FileManager.default.removeItem(at: tmpKernelRaw)
        try FileManager.default.removeItem(at: tmpRootfsRaw)

        let manifestJSON = """
        {
          "schema": 1,
          "name": "opad-on-device-linux-codex",
          "version": "0.1.0-l1",
          "arch": "riscv64",
          "bootloader": { "file": "bbl64.bin", "bytes": \(biosRaw.count), "sha256": "\(biosSHA)" },
          "kernel": {
            "file": "kernel-riscv64-6.12.121.bin",
            "bytes": \(kernelRaw.count),
            "sha256": "\(kernelRawSHA)",
            "compressed": { "file": "kernel-riscv64-6.12.121.bin.zst", "bytes": \(kernelZst.count), "sha256": "\(kernelZstSHA)" }
          },
          "rootfs": {
            "file": "rootfs-alpine-codex.ext4.zst",
            "bytes": \(rootfsZst.count),
            "sha256": "\(rootfsZstSHA)",
            "uncompressed_bytes": \(rootfsRaw.count),
            "uncompressed_sha256": "\(rootfsRawSHA)"
          },
          "host_boot_contract": {
            "memory_mb_recommended": 512,
            "cmdline_template": "console=hvc0 root=/dev/vda rw init=/sbin/opad-init opad_epoch=<UNIX_SECONDS> opad_seed=<64_HEX_CHARS_FROM_SecRandomCopyBytes> quiet",
            "virtio_9p_tag": "/dev/root",
            "virtio_9p_mountpoint": "/workspace"
          }
        }
        """
        try Data(manifestJSON.utf8).write(to: staging.appendingPathComponent("manifest.json"))

        let manager = OnDeviceLinuxImageManager(documents: docs)
        let installed = try manager.installBundle(from: staging, profile: "alpine", verifyChecksums: true)

        XCTAssertEqual(installed.ramMiB, 512)
        XCTAssertEqual(installed.sharedTag, "/dev/root")
        XCTAssertEqual(installed.biosURL.lastPathComponent, "bbl64.bin")
        XCTAssertEqual(installed.kernelURL?.lastPathComponent, "kernel-riscv64-6.12.121.bin")
        XCTAssertEqual(installed.diskURL?.lastPathComponent, "rootfs-alpine-codex.ext4")
        XCTAssertEqual(try Data(contentsOf: installed.kernelURL!), kernelRaw)
        XCTAssertEqual(try Data(contentsOf: installed.diskURL!), rootfsRaw)
        XCTAssertFalse(manager.needsUnpack(profile: "alpine"))
        XCTAssertTrue(manager.hasInstalledOrStagedBundle(profile: "alpine"))
    }

    func testSparseDiskCreation() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("opad-linux-sparse-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let disk = root.appendingPathComponent("data.img")
        try OnDeviceLinuxImageManager.ensureSparseDisk(at: disk, sizeMiB: 2)
        let attrs = try FileManager.default.attributesOfItem(atPath: disk.path)
        XCTAssertEqual(attrs[.size] as? UInt64, 2 * 1024 * 1024)
    }

    func testBackgroundKeepAliveDefaultsFalseAndControlSettingsParse() {
        let suiteName = "opad.test.linux.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertFalse(OnDeviceLinux.keepAliveInBackground(defaults: defaults))
        OnDeviceLinux.setKeepAliveInBackground(true, defaults: defaults)
        XCTAssertTrue(OnDeviceLinux.keepAliveInBackground(defaults: defaults))
        OnDeviceLinux.setKeepAliveInBackground(false, defaults: defaults)
        XCTAssertFalse(OnDeviceLinux.keepAliveInBackground(defaults: defaults))

        // Manifest URL precedence: env -> defaults -> default GitHub Release URL
        XCTAssertEqual(
            OnDeviceLinux.resolvedManifestURL(environment: [:], defaults: defaults).absoluteString,
            OnDeviceLinux.defaultManifestURLString
        )
        defaults.set("http://127.0.0.1:9999/manifest.json", forKey: OnDeviceLinux.manifestURLPreferenceKey)
        XCTAssertEqual(
            OnDeviceLinux.resolvedManifestURL(environment: [:], defaults: defaults).absoluteString,
            "http://127.0.0.1:9999/manifest.json"
        )
        XCTAssertEqual(
            OnDeviceLinux.resolvedManifestURL(
                environment: ["OPAD_LINUX_MANIFEST_URL": "http://127.0.0.1:8080/m.json"],
                defaults: defaults
            ).absoluteString,
            "http://127.0.0.1:8080/m.json"
        )
        // Reject non-http(s) URL overrides cleanly
        defaults.set("file:///etc/passwd", forKey: OnDeviceLinux.manifestURLPreferenceKey)
        XCTAssertEqual(
            OnDeviceLinux.resolvedManifestURL(environment: [:], defaults: defaults).absoluteString,
            OnDeviceLinux.defaultManifestURLString
        )

        // ControlUse settings validation
        switch ControlSettingsPatch.parse(["onDeviceLinuxKeepAlive": true, "onDeviceLinuxRamMB": 256]) {
        case .success(let patch):
            XCTAssertEqual(patch.values[.onDeviceLinuxKeepAlive], .bool(true))
            XCTAssertEqual(patch.values[.onDeviceLinuxRamMB], .int(256))
        case .failure(let err):
            XCTFail("Expected valid patch, got \(err)")
        }
        // Strict bool check rejects integer 1
        if case .success = ControlSettingsPatch.parse(["onDeviceLinuxKeepAlive": 1]) {
            XCTFail("Expected strict bool rejection")
        }
        // RAM clamping via ControlSettingsPatch
        if case .success(let clamped) = ControlSettingsPatch.parse(["onDeviceLinuxRamMB": 4096]) {
            XCTAssertEqual(clamped.values[.onDeviceLinuxRamMB], .int(1024))
        } else {
            XCTFail("Expected RAM clamp to 1024")
        }
    }

    func testStreamingDownloadVerifyUnpackBadSHARejectionAndCleanup() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("opad-dl-test-\(UUID().uuidString)", isDirectory: true)
        let docs = root.appendingPathComponent("docs", isDirectory: true)
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        func makeRawZstdFrame(_ payload: Data) -> Data {
            var out = Data([0x28, 0xb5, 0x2f, 0xfd, 0x20, UInt8(payload.count)])
            let hdr = UInt32((payload.count << 3) | 1)
            out.append(UInt8(hdr & 0xff))
            out.append(UInt8((hdr >> 8) & 0xff))
            out.append(UInt8((hdr >> 16) & 0xff))
            out.append(payload)
            return out
        }

        let biosRaw = Data("bbl64-stream-test".utf8)
        let kernelRaw = Data("kernel-6.12.121-stream".utf8)
        let rootfsRaw = Data("alpine-codex-ext4-stream".utf8)
        let kernelZst = makeRawZstdFrame(kernelRaw)
        let rootfsZst = makeRawZstdFrame(rootfsRaw)

        func sha(_ data: Data) throws -> String {
            let tmp = root.appendingPathComponent(UUID().uuidString)
            try data.write(to: tmp)
            defer { try? FileManager.default.removeItem(at: tmp) }
            return try OnDeviceLinuxImageManager.sha256Hex(of: tmp)
        }

        let manifestGood = """
        {
          "schema": 1,
          "name": "opad-on-device-linux-codex",
          "version": "0.1.0-l1",
          "arch": "riscv64",
          "bootloader": { "file": "bbl64.bin", "bytes": \(biosRaw.count), "sha256": "\(try sha(biosRaw))" },
          "kernel": {
            "file": "kernel-riscv64-6.12.121.bin",
            "bytes": \(kernelRaw.count),
            "sha256": "\(try sha(kernelRaw))",
            "compressed": { "file": "kernel-riscv64-6.12.121.bin.zst", "bytes": \(kernelZst.count), "sha256": "\(try sha(kernelZst))" }
          },
          "rootfs": {
            "file": "rootfs-alpine-codex.ext4.zst",
            "bytes": \(rootfsZst.count),
            "sha256": "\(try sha(rootfsZst))",
            "uncompressed_bytes": \(rootfsRaw.count),
            "uncompressed_sha256": "\(try sha(rootfsRaw))"
          },
          "host_boot_contract": {
            "memory_mb_recommended": 512,
            "cmdline_template": "console=hvc0 root=/dev/vda rw init=/sbin/opad-init opad_epoch=<UNIX_SECONDS> opad_seed=<64_HEX_CHARS_FROM_SecRandomCopyBytes> quiet",
            "virtio_9p_tag": "/dev/root"
          }
        }
        """

        let manifestBadSHA = manifestGood.replacingOccurrences(of: try sha(rootfsZst), with: String(repeating: "f", count: 64))

        let files: [String: Data] = [
            "/manifest.json": Data(manifestGood.utf8),
            "/bad-manifest.json": Data(manifestBadSHA.utf8),
            "/bbl64.bin": biosRaw,
            "/kernel-riscv64-6.12.121.bin.zst": kernelZst,
            "/rootfs-alpine-codex.ext4.zst": rootfsZst
        ]

        let server = try LoopbackTestHTTPServer(routes: files)
        defer { server.stop() }

        // 1. Happy path: streaming download -> SHA-256 verify -> pure-Rust MIT ruzstd unpack
        let progressLock = NSLock()
        var phases: [OnDeviceLinuxDownloadPhase] = []
        let downloader = OnDeviceLinuxDownloader()
        let resolved = try await downloader.downloadAndInstall(
            manifestURL: URL(string: "http://127.0.0.1:\(server.port)/manifest.json")!,
            documents: docs,
            profile: "alpine"
        ) { p in
            progressLock.lock()
            phases.append(p.phase)
            progressLock.unlock()
        }

        XCTAssertEqual(try Data(contentsOf: resolved.biosURL), biosRaw)
        XCTAssertEqual(try Data(contentsOf: resolved.kernelURL!), kernelRaw)
        XCTAssertEqual(try Data(contentsOf: resolved.diskURL!), rootfsRaw)
        XCTAssertEqual(resolved.sharedTag, "/dev/root")
        XCTAssertEqual(resolved.ramMiB, 512)
        XCTAssertTrue(phases.contains(.fetchingManifest))
        XCTAssertTrue(phases.contains(.ready))

        // Verify zero stray .staging-* directories left behind
        let manager = OnDeviceLinuxImageManager(documents: docs)
        let linuxEntries = try FileManager.default.contentsOfDirectory(atPath: manager.linuxRoot.path)
        XCTAssertFalse(linuxEntries.contains { $0.hasPrefix(".staging-") })

        // Verify resetDisk & deleteBundle
        XCTAssertGreaterThan(manager.installedDiskBytes(profile: "alpine"), 0)
        let needsRedownload = try manager.resetDisk(profile: "alpine")
        XCTAssertTrue(needsRedownload)
        XCTAssertFalse(FileManager.default.fileExists(atPath: resolved.diskURL!.path))
        try manager.deleteBundle(profile: "alpine")
        XCTAssertNil(manager.resolveInstalledBundle(profile: "alpine"))

        // 2. Bad SHA-256 must fail and clean up staging cleanly
        do {
            _ = try await downloader.downloadAndInstall(
                manifestURL: URL(string: "http://127.0.0.1:\(server.port)/bad-manifest.json")!,
                documents: docs,
                profile: "alpine"
            ) { _ in }
            XCTFail("Expected SHA-256 checksum mismatch error")
        } catch let err as OnDeviceLinuxImageManager.ImageError {
            if case .checksumMismatch(let file, _, _) = err {
                XCTAssertEqual(file, "rootfs-alpine-codex.ext4.zst")
            } else {
                XCTFail("Unexpected ImageError: \(err)")
            }
        }
        let entriesAfterFail = try FileManager.default.contentsOfDirectory(atPath: manager.linuxRoot.path)
        XCTAssertFalse(entriesAfterFail.contains { $0.hasPrefix(".staging-") })
        XCTAssertNil(manager.resolveInstalledBundle(profile: "alpine"))
    }

    func testDefaultTerminalLocalLinuxPolicyAndControlSetting() throws {
        let suiteName = "opad.test.defaultterm.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Effective default is true
        XCTAssertTrue(OnDeviceLinux.defaultTerminalLocalLinux(config: nil, defaults: defaults))
        OnDeviceLinux.setDefaultTerminalLocalLinux(false, defaults: defaults)
        XCTAssertFalse(OnDeviceLinux.defaultTerminalLocalLinux(config: nil, defaults: defaults))

        // Config override takes precedence
        var cfg = Config()
        cfg.terminal = TerminalPreferences(defaultTerminalLocalLinux: true)
        XCTAssertTrue(OnDeviceLinux.defaultTerminalLocalLinux(config: cfg, defaults: defaults))

        // shouldOpenNewTerminalInLocalLinux requires image to be installed
        let docs = FileManager.default.temporaryDirectory.appendingPathComponent("opad-def-term-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: docs) }
        XCTAssertFalse(OnDeviceLinux.shouldOpenNewTerminalInLocalLinux(documents: docs, config: cfg, defaults: defaults))

        // Once minimal bundle files exist, returns true when enabled and false when disabled
        let dir = OnDeviceLinuxImageManager(documents: docs).profileDirectory("alpine")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try Data("b".utf8).write(to: dir.appendingPathComponent("bbl64.bin"))
        try Data("k".utf8).write(to: dir.appendingPathComponent("kernel-riscv64-6.12.121.bin"))
        try Data("r".utf8).write(to: dir.appendingPathComponent("rootfs-alpine-codex.ext4"))
        XCTAssertTrue(OnDeviceLinux.shouldOpenNewTerminalInLocalLinux(documents: docs, config: cfg, defaults: defaults))

        cfg.terminal = TerminalPreferences(defaultTerminalLocalLinux: false)
        XCTAssertFalse(OnDeviceLinux.shouldOpenNewTerminalInLocalLinux(documents: docs, config: cfg, defaults: defaults))

        // ControlUse accepts defaultTerminalLocalLinux strictly as Bool
        if case .success(let patch) = ControlSettingsPatch.parse(["defaultTerminalLocalLinux": false]) {
            XCTAssertEqual(patch.values[.defaultTerminalLocalLinux], .bool(false))
        } else {
            XCTFail("Expected valid defaultTerminalLocalLinux patch")
        }
        if case .success = ControlSettingsPatch.parse(["defaultTerminalLocalLinux": "yes"]) {
            XCTFail("Expected strict bool rejection")
        }
    }

    func testManagedSSHConfigSanitizationMergeAndZeroSecrets() {
        let hosts: [Host] = [
            Host(name: "Mac Pro", hostname: "192.168.1.42\nProxyCommand evil", username: "dev", port: 2222),
            Host(name: "WorkBox", hostname: "work.example.internal", username: "alice", port: nil),
            Host(name: "Local Companion", hostname: "127.0.0.1", username: "root", port: 2222)
        ]
        let managed = OnDeviceLinuxProvisioner.renderManagedSSHConfig(hosts: hosts)
        XCTAssertTrue(managed.contains(OnDeviceLinuxProvisioner.sshBeginMarker))
        XCTAssertTrue(managed.contains(OnDeviceLinuxProvisioner.sshEndMarker))
        XCTAssertTrue(managed.contains("Host mac-pro"))
        XCTAssertTrue(managed.contains("HostName 192.168.1.42ProxyCommandevil") || !managed.contains("\nProxyCommand"))
        XCTAssertFalse(managed.contains("\nProxyCommand"))
        XCTAssertTrue(managed.contains("User dev"))
        XCTAssertTrue(managed.contains("Port 2222"))
        XCTAssertTrue(managed.contains("Host workbox WorkBox"))
        XCTAssertTrue(managed.contains("ServerAliveInterval 30"))
        XCTAssertTrue(managed.contains("StrictHostKeyChecking accept-new"))
        // Localhost companion is skipped; zero secret fields emitted
        XCTAssertFalse(managed.contains("127.0.0.1"))
        XCTAssertFalse(managed.contains("IdentityFile"))
        XCTAssertFalse(managed.contains("PRIVATE KEY"))

        // Lossless merge preserves user entries above and below managed block
        let existing = """
        Host personal-custom
            HostName custom.example.net
            User me

        # BEGIN OPAD MANAGED HOSTS
        Host old-host
            HostName 10.0.0.1
        # END OPAD MANAGED HOSTS

        Host footer-box
            HostName footer.example.net
        """
        let merged = OnDeviceLinuxProvisioner.mergeManagedSSHConfig(existing: existing, managedBlock: managed)
        XCTAssertTrue(merged.contains("Host personal-custom"))
        XCTAssertTrue(merged.contains("Host footer-box"))
        XCTAssertFalse(merged.contains("Host old-host"))
        XCTAssertTrue(merged.contains("Host mac-pro"))
    }

    func testCodexShellProfileWrapperAndMuxCodecFraming() {
        let profile = OnDeviceLinuxProvisioner.renderCodexShellProfile()
        XCTAssertTrue(profile.contains("codex()"))
        XCTAssertTrue(profile.contains("command codex login --device-auth"))
        XCTAssertTrue(profile.contains("--with-api-key"))
        XCTAssertTrue(profile.contains("_opad_ensure_codex_catalog"))
        XCTAssertTrue(profile.contains("models-direct.json"))
        XCTAssertTrue(profile.contains("models_cache.json"))
        XCTAssertTrue(profile.contains("gpt-6.3-astra"))
        XCTAssertTrue(profile.contains("GPT-6.3-Astra"))
        XCTAssertTrue(profile.contains("minimal_client_version"))
        XCTAssertTrue(profile.contains("0.177.0"))
        XCTAssertTrue(profile.contains("persistent"))
        XCTAssertTrue(profile.contains("backend-api/codex/models?client_version="))
        XCTAssertTrue(profile.contains("codex_cli_rs/"))
        XCTAssertTrue(profile.contains("ChatGPT-Account-Id"))
        XCTAssertTrue(profile.contains("use_responses_lite"))
        XCTAssertTrue(profile.contains("features.remote_models=false"))
        XCTAssertTrue(profile.contains("command codex -c \"model_catalog_json=\\\"$_cat\\\"\" -c \"features.remote_models=false\" --no-daemon \"$@\""))
        XCTAssertTrue(profile.contains("command codex -c \"model_catalog_json=\\\"$_cat\\\"\" -c \"features.remote_models=false\" \"$@\""))
        XCTAssertTrue(profile.contains("command codex --no-daemon \"$@\""))
        XCTAssertFalse(profile.contains("_prefix=("), "opad-codex.sh must be POSIX /bin/sh compatible (no bash arrays)")
        XCTAssertTrue(profile.contains("\"\"|resume|fork)"))
        XCTAssertTrue(profile.contains("exec|e|review)"))
        XCTAssertTrue(profile.contains("logout|mcp|mcp-server|app-server|completion|sandbox|debug|apply|a|cloud|features|help"))
        XCTAssertTrue(profile.contains("-h|--help|-V|--version)"))
        XCTAssertTrue(OnDeviceLinuxProvisioner.ptyMuxDaemonScript.contains("os.environ[\"SHELL\"]"))
        XCTAssertTrue(OnDeviceLinuxProvisioner.ptyMuxDaemonScript.contains("prewarm_codex_direct_catalog"))

        // Managed AGENTS.md guide rendering & lossless user-note preservation
        let guide = OnDeviceLinuxProvisioner.renderCodexAgentsGuide()
        XCTAssertTrue(guide.contains("# BEGIN OPAD GUIDE"))
        XCTAssertTrue(guide.contains("# END OPAD GUIDE"))
        XCTAssertTrue(guide.contains("opad-ctl what"))
        XCTAssertTrue(guide.contains("opad-ctl capabilities"))
        XCTAssertTrue(guide.contains("opad-ctl state"))
        XCTAssertTrue(guide.contains("opad-ctl ws"))
        XCTAssertTrue(guide.contains("opad-ctl settings"))
        XCTAssertTrue(guide.contains("opad-ctl open"))
        XCTAssertTrue(guide.contains("opad-ctl action"))
        XCTAssertTrue(guide.contains("~/ipad"))
        XCTAssertTrue(guide.contains("http://10.0.2.2:8491"))

        let customAgents = """
        # My Personal Codex Instructions
        Always write terse commit messages.

        <!-- # BEGIN OPAD GUIDE -->
        old guide content
        <!-- # END OPAD GUIDE -->

        ## Extra Notes
        Keep tests green.
        """
        let mergedAgents = OnDeviceLinuxProvisioner.mergeManagedBlock(
            existing: customAgents,
            beginMarker: OnDeviceLinuxProvisioner.agentsBeginMarker,
            endMarker: OnDeviceLinuxProvisioner.agentsEndMarker,
            managedBlock: guide
        )
        XCTAssertTrue(mergedAgents.contains("Always write terse commit messages."))
        XCTAssertTrue(mergedAgents.contains("Keep tests green."))
        XCTAssertFalse(mergedAgents.contains("old guide content"))
        XCTAssertTrue(mergedAgents.contains("opad-ctl what"))

        // Mux framing round-trip over fragmented & coalesced chunks (incl. syncManagedFile)
        let f1 = OnDeviceLinuxMuxFrame(type: .auth, sessionId: 0, payload: Data("abc123".utf8))
        let f2 = OnDeviceLinuxMuxFrame(type: .open, sessionId: 7, payload: OnDeviceLinuxMuxCodec.encodeDimensions(cols: 120, rows: 36))
        let f3 = OnDeviceLinuxMuxFrame(type: .data, sessionId: 7, payload: Data("echo hi\n".utf8))
        let f4 = OnDeviceLinuxMuxFrame(type: .exit, sessionId: 7, payload: Data([0x00, 0x00, 0x00, 0x2A]))
        let f5Data = OnDeviceLinuxMuxCodec.encodeSyncManagedFile(
            path: OnDeviceLinuxProvisioner.codexAgentsPath,
            mode: 0o644,
            beginMarker: OnDeviceLinuxProvisioner.agentsBeginMarker,
            endMarker: OnDeviceLinuxProvisioner.agentsEndMarker,
            block: guide
        )

        var combined = Data()
        for f in [f1, f2, f3, f4] { combined.append(OnDeviceLinuxMuxCodec.encode(f)) }
        combined.append(f5Data)

        var parser = OnDeviceLinuxMuxParser()
        var decoded: [OnDeviceLinuxMuxFrame] = []
        // Feed 3 bytes at a time to exercise partial header & partial payload reassembly
        var idx = 0
        while idx < combined.count {
            let end = min(combined.count, idx + 3)
            decoded.append(contentsOf: parser.append(combined.subdata(in: idx..<end)))
            idx = end
        }
        XCTAssertEqual(Array(decoded.prefix(4)), [f1, f2, f3, f4])
        XCTAssertEqual(decoded.count, 5)
        XCTAssertEqual(decoded[4].type, .syncManagedFile)
        XCTAssertEqual(OnDeviceLinuxMuxCodec.decodeExitCode(f4.payload), 42)
    }

    func testOmarchyPromptProfileMatchesStarshipStyle() {
        let script = OnDeviceLinuxProvisioner.renderOmarchyPromptProfile()
        XCTAssertTrue(script.contains("❯"), "Prompt must render Omarchy success chevron ❯")
        XCTAssertTrue(script.contains("✗"), "Prompt must render Omarchy error symbol ✗")
        XCTAssertTrue(script.contains("…/$1/$2"), "Prompt must truncate paths > 2 segments with …/")
        XCTAssertTrue(script.contains("_dir=\"~\""), "Prompt must abbreviate $HOME as ~")
        XCTAssertTrue(script.contains("\\[\\e[1;36m\\]"), "Prompt must use bold cyan ANSI")
        XCTAssertTrue(script.contains("\\[\\e[3;36m\\]"), "Git branch must use italic cyan ANSI")
        XCTAssertTrue(script.contains("\\033]2;%s\\007"), "Prompt must emit OSC 2 title update")
        XCTAssertTrue(script.contains("PROMPT_COMMAND=_opad_prompt_cmd"))
        XCTAssertFalse(script.contains("opad:"), "Prompt must never include opad: prefix")
        XCTAssertFalse(script.contains("OPad On-Device Linux"), "Prompt must emit zero welcome banner")

        // Mux daemon silences legacy rootfs welcome banner & opens at $HOME (~ ❯ )
        XCTAssertTrue(OnDeviceLinuxProvisioner.ptyMuxDaemonScript.contains("OPAD_BANNER_SHOWN"))
        XCTAssertTrue(OnDeviceLinuxProvisioner.ptyMuxDaemonScript.contains("os.chdir(\"/root\")"))
    }



    func testCodexAgentSkillsDiscoveryProvisioningAndPOSIXProfile() throws {
        XCTAssertEqual(OnDeviceLinuxProvisioner.opadUseSkillPath, "/root/.agents/skills/opad-use/SKILL.md")
        XCTAssertEqual(OnDeviceLinuxProvisioner.skillsProfilePath, "/etc/profile.d/opad-skills.sh")

        // 1. Standalone MIT OPad Use v3 SKILL.md frontmatter & full v3 coverage
        let skill = OnDeviceLinuxProvisioner.renderOPadUseSkill()
        XCTAssertTrue(skill.hasPrefix("---\nname: opad-use\n"))
        XCTAssertTrue(skill.contains("opad-ctl --compact"))
        XCTAssertTrue(skill.contains("pipe"))
        XCTAssertTrue(skill.contains("batch"))
        XCTAssertTrue(skill.contains("web elements"))
        XCTAssertTrue(skill.contains("--ref"))
        XCTAssertTrue(skill.contains("--name"))
        XCTAssertTrue(skill.contains("--clear"))
        XCTAssertTrue(skill.contains("--enter"))
        XCTAssertTrue(skill.contains("web wait"))
        XCTAssertTrue(skill.contains("--wait-idle"))
        XCTAssertTrue(skill.contains("--som"))
        XCTAssertTrue(skill.contains("--grid"))
        XCTAssertTrue(skill.contains("opad-ctl bg"))
        XCTAssertTrue(skill.contains("--session"))
        XCTAssertTrue(skill.contains("fingerprint"))
        XCTAssertTrue(skill.contains("Golden Rule"))

        // 2. AGENTS.md points Codex to both built-in opad-use skill and user ~/ipad/Skills/
        let guide = OnDeviceLinuxProvisioner.renderCodexAgentsGuide()
        XCTAssertTrue(guide.contains("~/.agents/skills/opad-use/SKILL.md"))
        XCTAssertTrue(guide.contains("~/ipad/Skills/"))

        // 3. POSIX /etc/profile.d/opad-skills.sh structure & zero bashisms
        let skillsProfile = OnDeviceLinuxProvisioner.renderSkillsSyncProfile()
        XCTAssertTrue(skillsProfile.contains("_opad_sync_skills()"))
        XCTAssertTrue(skillsProfile.contains("/root/.agents/skills"))
        XCTAssertTrue(skillsProfile.contains("/root/.codex/skills"))
        XCTAssertTrue(skillsProfile.contains("/workspace/Skills"))
        XCTAssertTrue(skillsProfile.contains("opad-use"))
        XCTAssertFalse(skillsProfile.contains("[["), "opad-skills.sh must stay strictly POSIX /bin/sh")
        XCTAssertFalse(skillsProfile.contains("_prefix=("), "opad-skills.sh must not use bash arrays")

        #if os(macOS)
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("opad-skills-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let scriptFile = tmp.appendingPathComponent("opad-skills.sh")
        try skillsProfile.write(to: scriptFile, atomically: true, encoding: .utf8)

        let syntax = Process()
        syntax.executableURL = URL(fileURLWithPath: "/bin/sh")
        syntax.arguments = ["-n", scriptFile.path]
        try syntax.run()
        syntax.waitUntilExit()
        XCTAssertEqual(syntax.terminationStatus, 0, "opad-skills.sh must pass POSIX /bin/sh -n")

        let agentsDir = tmp.appendingPathComponent("agents-skills", isDirectory: true)
        let codexDir = tmp.appendingPathComponent("codex-skills", isDirectory: true)
        let wsSkills = tmp.appendingPathComponent("ws-skills", isDirectory: true)
        try FileManager.default.createDirectory(at: agentsDir.appendingPathComponent("opad-use"), withIntermediateDirectories: true)
        try skill.write(to: agentsDir.appendingPathComponent("opad-use/SKILL.md"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: wsSkills.appendingPathComponent("my-custom"), withIntermediateDirectories: true)
        try "---\nname: my-custom\n---\n".write(to: wsSkills.appendingPathComponent("my-custom/SKILL.md"), atomically: true, encoding: .utf8)

        let run = Process()
        run.executableURL = URL(fileURLWithPath: "/bin/sh")
        run.arguments = ["-c", ". '\(scriptFile.path)'"]
        var env = ProcessInfo.processInfo.environment
        env["OPAD_AGENTS_SKILLS_DIR"] = agentsDir.path
        env["OPAD_CODEX_SKILLS_DIR"] = codexDir.path
        env["OPAD_WORKSPACE_SKILLS_DIR"] = wsSkills.path
        run.environment = env
        try run.run()
        run.waitUntilExit()
        XCTAssertEqual(run.terminationStatus, 0)

        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: codexDir.appendingPathComponent("opad-use").path),
            agentsDir.appendingPathComponent("opad-use").path
        )
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: agentsDir.appendingPathComponent("my-custom").path),
            wsSkills.appendingPathComponent("my-custom").path
        )
        XCTAssertEqual(
            try FileManager.default.destinationOfSymbolicLink(atPath: codexDir.appendingPathComponent("my-custom").path),
            wsSkills.appendingPathComponent("my-custom").path
        )
        #endif
    }

    func testCodexShellProfilePOSIXSyntaxAndInlineHandoffBehavior() throws {
        let profile = OnDeviceLinuxProvisioner.renderCodexShellProfile()
        XCTAssertTrue(profile.contains("OPadCodex="))
        XCTAssertTrue(profile.contains("OPAD_NATIVE_CODEX"))
        XCTAssertTrue(profile.contains("--tui"))
        XCTAssertTrue(profile.contains("--inline"))
        XCTAssertEqual(OnDeviceLinux.defaultReleaseTag, "on-device-linux-v5")
        XCTAssertEqual(OnDeviceLinux.latestBundleVersion, "0.5.0")
        XCTAssertTrue(OnDeviceLinux.defaultManifestURLString.contains("on-device-linux-v5/manifest.json"))
        let boot = OnDeviceLinuxProvisioner.bootstrapCommand(port: 9001, token: "tok123")
        XCTAssertLessThan(boot.utf8.count, 320, "Stage 1 bootstrap must stay well below Linux 4096-byte canonical line buffer")
        XCTAssertTrue(boot.contains("if [ -x /usr/local/bin/opad-pty-mux ]"))
        XCTAssertTrue(boot.contains("/usr/local/bin/opad-pty-mux 10.0.2.2 9001 tok123"))
        XCTAssertFalse(boot.contains(OnDeviceLinuxProvisioner.nativeMuxMarker), "Stage 1 command text must split marker so TTY echo cannot false-match")
        XCTAssertFalse(boot.contains(OnDeviceLinuxProvisioner.pythonFallbackMarker), "Stage 1 command text must split marker so TTY echo cannot false-match")
        let fallback = OnDeviceLinuxProvisioner.pythonFallbackBootstrapCommand(port: 9001, token: "tok123")
        XCTAssertTrue(fallback.contains("python3 /tmp/.opad-pty-mux.py 10.0.2.2 9001 tok123"))
        XCTAssertTrue(fallback.split(separator: "\n").allSatisfy { $0.utf8.count <= 1024 }, "Stage 2 lines must stay <= 1024 bytes for hvc0")

        // Pure CoreTests on macOS can run /bin/sh directly; on iOS Simulator skip Process execution if unavailable.
        #if os(macOS)
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("opad-codex-profile-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let profileFile = tmpDir.appendingPathComponent("opad-codex.sh")
        try profile.write(to: profileFile, atomically: true, encoding: .utf8)

        // 1. Strict POSIX /bin/sh syntax check (`sh -n`)
        let syntaxProc = Process()
        syntaxProc.executableURL = URL(fileURLWithPath: "/bin/sh")
        syntaxProc.arguments = ["-n", profileFile.path]
        try syntaxProc.run()
        syntaxProc.waitUntilExit()
        XCTAssertEqual(syntaxProc.terminationStatus, 0, "opad-codex.sh must pass POSIX /bin/sh -n")

        // Create fake `codex` executable in tmpDir to observe bypass cases
        let binDir = tmpDir.appendingPathComponent("bin", isDirectory: true)
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        let fakeCodex = binDir.appendingPathComponent("codex")
        try "#!/bin/sh\nprintf 'RAW_CODEX:%s\n' \"$*\"\n".write(to: fakeCodex, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeCodex.path)

        func runSh(_ body: String, envExtra: [String: String] = [:]) throws -> String {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/bin/sh")
            p.arguments = ["-c", ". '\(profileFile.path)' && \(body)"]
            var env = ProcessInfo.processInfo.environment
            env["PATH"] = "\(binDir.path):\(env["PATH"] ?? "/usr/bin:/bin")"
            env["OPAD_NATIVE_CODEX_FORCE_TTY"] = "1"
            for (k, v) in envExtra { env[k] = v }
            p.environment = env
            let inPipe = Pipe()
            let outPipe = Pipe()
            p.standardInput = inPipe
            p.standardOutput = outPipe
            p.standardError = outPipe
            try p.run()
            inPipe.fileHandleForWriting.write(Data("\n".utf8))
            inPipe.fileHandleForWriting.closeFile()
            p.waitUntilExit()
            XCTAssertEqual(p.terminationStatus, 0, "Command failed: \(body)")
            return String(decoding: outPipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        }

        // 2. Default bare `codex` (OPAD_NATIVE_CODEX=1) -> emits OSC 1337;OPadCodex= for OPad native ANSI TUI!
        let bareOut = try runSh("cd '\(tmpDir.path)' && codex")
        var scanner = CodexInlineOSCScanner()
        let bareScan = scanner.feed(Array(bareOut.utf8))
        XCTAssertEqual(bareScan.requests.count, 1, "Default codex must emit OSC 1337;OPadCodex=: \(bareOut)")
        XCTAssertEqual(bareScan.requests[0].action, "open")
        XCTAssertNil(bareScan.requests[0].prompt)
        XCTAssertFalse(bareScan.requests[0].resume)

        // 3. Prompt & model args pass through OSC 1337;OPadCodex= cleanly
        let promptOut = try runSh(#"cd '\#(tmpDir.path)' && codex -m gpt-6-astra "check workspace""#)
        var scanner2 = CodexInlineOSCScanner()
        let promptScan = scanner2.feed(Array(promptOut.utf8))
        XCTAssertEqual(promptScan.requests.count, 1)
        XCTAssertEqual(promptScan.requests[0].prompt, "check workspace")
        XCTAssertEqual(promptScan.requests[0].model, "gpt-6-astra")

        // 4. `codex --tui` and `OPAD_NATIVE_CODEX=0 codex` -> escape hatch to real upstream `command codex --no-daemon`
        let tuiOut = try runSh("codex --tui")
        XCTAssertTrue(tuiOut.contains("RAW_CODEX:--no-daemon"), "Expected raw codex --no-daemon for --tui, got: \(tuiOut)")
        XCTAssertFalse(tuiOut.contains("--tui"))
        XCTAssertFalse(tuiOut.contains("OPadCodex="))

        let envOffOut = try runSh("codex", envExtra: ["OPAD_NATIVE_CODEX": "0"])
        XCTAssertTrue(envOffOut.contains("RAW_CODEX:--no-daemon"), "Expected raw codex --no-daemon when OPAD_NATIVE_CODEX=0, got: \(envOffOut)")
        XCTAssertFalse(envOffOut.contains("OPadCodex="))

        // 6. `codex login`, `codex exec`, `codex --version` -> always bypass inline handoff
        let loginOut = try runSh("codex login")
        XCTAssertTrue(loginOut.contains("RAW_CODEX:login --device-auth"), "Got: \(loginOut)")
        XCTAssertFalse(loginOut.contains("OPadCodex="))

        let execOut = try runSh("codex exec --json hi")
        XCTAssertTrue(execOut.contains("RAW_CODEX:exec --json hi"), "Got: \(execOut)")
        XCTAssertFalse(execOut.contains("OPadCodex="))

        let verOut = try runSh("codex --version")
        XCTAssertTrue(verOut.contains("RAW_CODEX:--version"), "Got: \(verOut)")
        XCTAssertFalse(verOut.contains("OPadCodex="))
        #endif
    }

    func testInstalledManifestVersionReadsManifestJSON() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("opad-manifest-ver-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let mgr = OnDeviceLinuxImageManager(documents: tmp)
        XCTAssertNil(mgr.installedManifestVersion())

        let profileDir = mgr.profileDirectory()
        try FileManager.default.createDirectory(at: profileDir, withIntermediateDirectories: true)
        let json = """
        {
          "schema": 1,
          "name": "opad-alpine-codex",
          "version": "0.2.0",
          "arch": "riscv64",
          "bootloader": { "file": "bbl64.bin" },
          "kernel": { "file": "kernel.bin.zst", "unpacked_file": "kernel.bin" },
          "rootfs": { "file": "rootfs.ext4.zst", "unpacked_file": "rootfs.ext4" }
        }
        """
        try Data(json.utf8).write(to: profileDir.appendingPathComponent("manifest.json"))
        XCTAssertEqual(mgr.installedManifestVersion(), "0.2.0")
        XCTAssertTrue(OnDeviceLinux.isUpdateAvailable(installedVersion: nil))
        XCTAssertTrue(OnDeviceLinux.isUpdateAvailable(installedVersion: "0.1.0"))
        XCTAssertTrue(OnDeviceLinux.isUpdateAvailable(installedVersion: "0.2.0"))
        XCTAssertTrue(OnDeviceLinux.isUpdateAvailable(installedVersion: "v0.2.0"))
        XCTAssertFalse(OnDeviceLinux.isUpdateAvailable(installedVersion: "0.3.0"))
        XCTAssertFalse(OnDeviceLinux.isUpdateAvailable(installedVersion: "v0.3.0"))
        XCTAssertFalse(OnDeviceLinux.isUpdateAvailable(installedVersion: "0.4.0"))
    }
}

/// Minimal POSIX loopback HTTP/1.1 static-file server used strictly inside unit tests.
private final class LoopbackTestHTTPServer: @unchecked Sendable {
    let port: UInt16
    private let listenFD: Int32
    private let routes: [String: Data]
    private var running = true
    private let queue = DispatchQueue(label: "opad.test.loopback.http")

    init(routes: [String: Data]) throws {
        self.routes = routes
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0, listen(fd, 16) == 0 else {
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        self.listenFD = fd
        self.port = UInt16(bigEndian: bound.sin_port)

        queue.async { [weak self] in
            self?.acceptLoop()
        }
    }

    func stop() {
        running = false
        Darwin.shutdown(listenFD, SHUT_RDWR)
        Darwin.close(listenFD)
    }

    private func acceptLoop() {
        while running {
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(listenFD, $0, &clientLen)
                }
            }
            if clientFD < 0 { break }
            handleClient(clientFD)
            Darwin.close(clientFD)
        }
    }

    private func handleClient(_ fd: Int32) {
        var buf = [UInt8](repeating: 0, count: 4096)
        let n = Darwin.read(fd, &buf, buf.count)
        guard n > 0 else { return }
        let req = String(decoding: buf[0..<n], as: UTF8.self)
        let firstLine = req.split(separator: "\r\n", maxSplits: 1).first ?? ""
        let parts = firstLine.split(separator: " ")
        let path = parts.count >= 2 ? String(parts[1]) : "/"

        let response: Data
        if let body = routes[path] {
            let header = "HTTP/1.1 200 OK\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            response = Data(header.utf8) + body
        } else {
            response = Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
        }
        response.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < raw.count {
                let w = Darwin.write(fd, base.advanced(by: sent), raw.count - sent)
                if w <= 0 { break }
                sent += w
            }
        }
    }

}
