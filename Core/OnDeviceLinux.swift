import CryptoKit
import Foundation
import Security

/// Pure Foundation configuration, addressing, and image-bundle management for OPad's
/// built-in MIT TinyEMU (`riscv64`) on-device Linux runtime.
/// Zero UIKit or C VM dependencies so every rule is unit-tested in `CoreTests`.
enum OnDeviceLinux {
    static let addressScheme = "local-linux://"
    static let defaultProfile = "archlinux"
    static let defaultAddress = "\(addressScheme)\(defaultProfile)"
    static let defaultRAMMiB: UInt32 = 512
    static let minRAMMiB: UInt32 = 64
    static let maxRAMMiB: UInt32 = 1024
    static let sharedTag = "/dev/root"
    static let defaultCmdline = "console=hvc0 root=/dev/vda rw init=/sbin/opad-init opad_epoch=<UNIX_SECONDS> opad_seed=<64_HEX_CHARS_FROM_SecRandomCopyBytes> quiet"
    static let ramPreferenceKey = "onDeviceLinux.ramMiB"

    static func isLocalLinuxAddress(_ raw: String?) -> Bool {
        guard let raw else { return false }
        return raw.lowercased().hasPrefix(addressScheme)
    }

    static func address(for profile: String) -> String {
        "\(addressScheme)\(sanitizedProfile(profile))"
    }

    static func profileName(for address: String?) -> String {
        guard let raw = address, isLocalLinuxAddress(raw) else { return defaultProfile }
        let suffix = String(raw.dropFirst(addressScheme.count))
        return sanitizedProfile(suffix)
    }

    static func sanitizedProfile(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .unicodeScalars
            .filter { allowed.contains($0) }
        let result = String(String.UnicodeScalarView(cleaned))
        return result.isEmpty ? defaultProfile : String(result.prefix(32))
    }

    static func clampRAMMiB(_ raw: Int) -> UInt32 {
        UInt32(min(max(raw, Int(minRAMMiB)), Int(maxRAMMiB)))
    }

    static let defaultReleaseTag = "on-device-linux-v4"
    static let latestBundleVersion = "0.4.0"
    /// Repo that hosts the runtime bundle release assets (must be one we can publish to).
    static let bundleRepoSlug = "sasobhabha/opad"
    static let defaultManifestURLString = "https://github.com/\(bundleRepoSlug)/releases/download/\(defaultReleaseTag)/manifest.json"

    /// Returns `true` when an installed bundle's version string is older than `latestBundleVersion`
    /// (or missing, as in v0.1 bundles), so the UI can offer a one-tap update without breaking existing installs.
    static func isUpdateAvailable(installedVersion: String?, targetVersion: String = latestBundleVersion) -> Bool {
        func parse(_ raw: String?) -> [Int]? {
            guard var s = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
            if s.hasPrefix("v") || s.hasPrefix("V") { s.removeFirst() }
            let core = s.split(separator: "-", maxSplits: 1).first.map(String.init) ?? s
            let parts = core.split(separator: ".").compactMap { Int($0) }
            return parts.isEmpty ? nil : parts
        }
        guard let installed = parse(installedVersion) else { return true }
        guard let target = parse(targetVersion) else { return false }
        let count = max(installed.count, target.count)
        for i in 0..<count {
            let lhs = i < installed.count ? installed[i] : 0
            let rhs = i < target.count ? target[i] : 0
            if lhs != rhs { return lhs < rhs }
        }
        return false
    }
    static let manifestURLPreferenceKey = "onDeviceLinux.manifestURL"
    static let keepAlivePreferenceKey = "onDeviceLinux.keepAliveInBackground"
    static let stateChangedNotification = Notification.Name("opad.onDeviceLinuxStateChanged")
    static let defaultTerminalLocalLinuxKey = "onDeviceLinux.defaultTerminalLocalLinux"

    /// Effective preference for opening new terminals in On-Device Linux once installed (defaults to `true`).
    static func defaultTerminalLocalLinux(
        config: Config? = nil,
        defaults: UserDefaults = .standard
    ) -> Bool {
        if let explicit = config?.terminal?.defaultTerminalLocalLinux {
            return explicit
        }
        if let stored = defaults.object(forKey: defaultTerminalLocalLinuxKey) as? Bool {
            return stored
        }
        return true
    }

    static func setDefaultTerminalLocalLinux(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: defaultTerminalLocalLinuxKey)
    }

    /// True when new terminals (`Super + Enter` / Dock Terminal) should launch directly into On-Device Linux.
    static func shouldOpenNewTerminalInLocalLinux(
        documents: URL,
        config: Config? = nil,
        defaults: UserDefaults = .standard
    ) -> Bool {
        guard defaultTerminalLocalLinux(config: config, defaults: defaults) else { return false }
        return OnDeviceLinuxImageManager(documents: documents).isInstalled()
    }
    static let ramChoices: [(String, UInt32)] = [("256 MiB", 256), ("512 MiB", 512)]

    static func storedRAMMiB(defaults: UserDefaults = .standard) -> UInt32 {
        let saved = defaults.integer(forKey: ramPreferenceKey)
        return saved > 0 ? clampRAMMiB(saved) : defaultRAMMiB
    }

    static func setStoredRAMMiB(_ ramMiB: UInt32, defaults: UserDefaults = .standard) {
        defaults.set(Int(clampRAMMiB(Int(ramMiB))), forKey: ramPreferenceKey)
    }

    /// Strictly defaults to `false` (0% battery drain in background).
    static func keepAliveInBackground(defaults: UserDefaults = .standard) -> Bool {
        defaults.bool(forKey: keepAlivePreferenceKey)
    }

    static func setKeepAliveInBackground(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: keepAlivePreferenceKey)
    }

    /// Resolves the remote `manifest.json` URL (env `OPAD_LINUX_MANIFEST_URL` -> UserDefaults override -> GitHub Release default).
    static func resolvedManifestURL(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        defaults: UserDefaults = .standard
    ) -> URL {
        for raw in [environment["OPAD_LINUX_MANIFEST_URL"], defaults.string(forKey: manifestURLPreferenceKey)] {
            if let s = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
               !s.isEmpty,
               let url = URL(string: s),
               let scheme = url.scheme?.lowercased(),
               (scheme == "http" || scheme == "https") {
                return url
            }
        }
        return URL(string: defaultManifestURLString)!
    }

    /// Resolves a manifest-relative filename safely against the manifest directory URL.
    static func assetURL(for fileName: String, relativeTo manifestURL: URL) throws -> URL {
        let safe = try OnDeviceLinuxImageManager.validateFilename(fileName)
        return manifestURL.deletingLastPathComponent().appendingPathComponent(safe)
    }

    /// Generates 32 cryptographically secure random bytes as 64 lowercase hex characters
    /// for seeding the guest Linux kernel CRNG (`opad_seed=`).
    static func generateSeedHex() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            for i in bytes.indices {
                bytes[i] = UInt8.random(in: 0...255)
            }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// Expands `manifest.json`'s `cmdline_template` with live host UTC epoch and a fresh CSPRNG seed.
    static func renderCmdline(
        template: String,
        epoch: Int64 = Int64(Date().timeIntervalSince1970),
        seedHex: String? = nil
    ) -> String {
        let seed = seedHex ?? generateSeedHex()
        var out = template
            .replacingOccurrences(of: "<UNIX_SECONDS>", with: String(epoch))
            .replacingOccurrences(of: "<64_HEX_CHARS_FROM_SecRandomCopyBytes>", with: seed)
        if !out.contains("opad_epoch=") {
            out += " opad_epoch=\(epoch)"
        }
        if !out.contains("opad_seed=") {
            out += " opad_seed=\(seed)"
        }
        return out
    }
}

/// Rich L1-B on-device Linux bundle manifest (`schema: 1`) matching `manifest.json`
/// produced by `scripts/build-on-device-linux-image.sh`.
struct OnDeviceLinuxManifest: Codable, Equatable, Sendable {
    struct Artifact: Codable, Equatable, Sendable {
        var file: String
        var bytes: Int64?
        var sha256: String?
    }

    struct KernelArtifact: Codable, Equatable, Sendable {
        var file: String
        var bytes: Int64?
        var sha256: String?
        var compressed: Artifact?
        var version: String?
    }

    struct RootfsArtifact: Codable, Equatable, Sendable {
        var file: String
        var bytes: Int64?
        var sha256: String?
        var uncompressedBytes: Int64?
        var uncompressedSha256: String?
        var filesystem: String?

        enum CodingKeys: String, CodingKey {
            case file, bytes, sha256, filesystem
            case uncompressedBytes = "uncompressed_bytes"
            case uncompressedSha256 = "uncompressed_sha256"
        }

        /// Uncompressed runtime filename (strips trailing `.zst` when `file` names the compressed deliverable).
        var unpackedFileName: String {
            if file.hasSuffix(".zst") {
                return String(file.dropLast(4))
            }
            return file
        }
    }

    struct HostBootContract: Codable, Equatable, Sendable {
        var memoryMbRecommended: Int?
        var cmdlineTemplate: String?
        var virtio9pTag: String?
        var virtio9pMountpoint: String?
        var slirpGateway: String?
        var slirpGuestIp: String?
        var slirpDns: String?
        var opadControlApi: String?

        enum CodingKeys: String, CodingKey {
            case memoryMbRecommended = "memory_mb_recommended"
            case cmdlineTemplate = "cmdline_template"
            case virtio9pTag = "virtio_9p_tag"
            case virtio9pMountpoint = "virtio_9p_mountpoint"
            case slirpGateway = "slirp_gateway"
            case slirpGuestIp = "slirp_guest_ip"
            case slirpDns = "slirp_dns"
            case opadControlApi = "opad_control_api"
        }
    }

    var schema: Int
    var name: String
    var version: String?
    var arch: String
    var bootloader: Artifact
    var kernel: KernelArtifact
    var rootfs: RootfsArtifact
    var hostBootContract: HostBootContract?

    enum CodingKeys: String, CodingKey {
        case schema, name, version, arch, bootloader, kernel, rootfs
        case hostBootContract = "host_boot_contract"
    }
}

/// Legacy flat manifest stored at `Documents/Linux/<profile>/manifest.json` (kept for backwards compatibility).
struct OnDeviceLinuxBundle: Codable, Equatable, Sendable {
    var profile: String
    var biosFile: String
    var kernelFile: String?
    var initrdFile: String?
    var diskFile: String?
    var diskReadOnly: Bool?
    var cmdline: String?
    var sharedTag: String?
    var ramMiB: UInt32?
    var enableNet: Bool?
    var sha256Checksums: [String: String]?

    init(
        profile: String = OnDeviceLinux.defaultProfile,
        biosFile: String = "bbl64.bin",
        kernelFile: String? = "kernel-riscv64-6.12.121.bin",
        initrdFile: String? = nil,
        diskFile: String? = "rootfs-arch-codex.ext4",
        diskReadOnly: Bool? = false,
        cmdline: String? = OnDeviceLinux.defaultCmdline,
        sharedTag: String? = OnDeviceLinux.sharedTag,
        ramMiB: UInt32? = OnDeviceLinux.defaultRAMMiB,
        enableNet: Bool? = true,
        sha256Checksums: [String: String]? = nil
    ) {
        self.profile = profile
        self.biosFile = biosFile
        self.kernelFile = kernelFile
        self.initrdFile = initrdFile
        self.diskFile = diskFile
        self.diskReadOnly = diskReadOnly
        self.cmdline = cmdline
        self.sharedTag = sharedTag
        self.ramMiB = ramMiB
        self.enableNet = enableNet
        self.sha256Checksums = sha256Checksums
    }
}

/// Manages downloaded RISC-V Linux image bundles under `Documents/Linux/<profile>/`.
/// Never bundles large rootfs binaries inside `OPad.ipa`.
struct OnDeviceLinuxImageManager: Sendable {
    struct ResolvedBundle: Equatable, Sendable {
        var profile: String
        var directory: URL
        var biosURL: URL
        var kernelURL: URL?
        var initrdURL: URL?
        var diskURL: URL?
        var diskReadOnly: Bool
        var cmdline: String
        var sharedTag: String
        var ramMiB: UInt32
        var enableNet: Bool
        var sha256Checksums: [String: String]

        init(
            profile: String,
            directory: URL,
            biosURL: URL,
            kernelURL: URL?,
            initrdURL: URL?,
            diskURL: URL?,
            diskReadOnly: Bool,
            cmdline: String,
            sharedTag: String = OnDeviceLinux.sharedTag,
            ramMiB: UInt32 = OnDeviceLinux.defaultRAMMiB,
            enableNet: Bool = true,
            sha256Checksums: [String: String] = [:]
        ) {
            self.profile = profile
            self.directory = directory
            self.biosURL = biosURL
            self.kernelURL = kernelURL
            self.initrdURL = initrdURL
            self.diskURL = diskURL
            self.diskReadOnly = diskReadOnly
            self.cmdline = cmdline
            self.sharedTag = sharedTag
            self.ramMiB = ramMiB
            self.enableNet = enableNet
            self.sha256Checksums = sha256Checksums
        }
    }

    enum ImageError: Error, Equatable, LocalizedError {
        case invalidFilename(String)
        case missingFile(String)
        case checksumMismatch(file: String, expected: String, actual: String)
        case decompressionFailed(file: String, reason: String)
        case invalidManifest(String)
        case diskCreationFailed(String)

        var errorDescription: String? {
            switch self {
            case .invalidFilename(let name): return "Invalid image filename: \(name)"
            case .missingFile(let name): return "Missing Linux image file: \(name)"
            case .checksumMismatch(let file, _, _): return "SHA-256 verification failed for \(file)"
            case .decompressionFailed(let file, let reason): return "Failed to decompress \(file): \(reason)"
            case .invalidManifest(let reason): return "Invalid Linux bundle manifest: \(reason)"
            case .diskCreationFailed(let reason): return "Could not create sparse disk: \(reason)"
            }
        }
    }

    let documents: URL

    init(documents: URL) {
        self.documents = documents
    }

    var linuxRoot: URL {
        documents.appendingPathComponent("Linux", isDirectory: true)
    }

    func profileDirectory(_ profile: String = OnDeviceLinux.defaultProfile) -> URL {
        linuxRoot.appendingPathComponent(OnDeviceLinux.sanitizedProfile(profile), isDirectory: true)
    }

    /// Validates that a manifest filename is a single safe path component (no traversal).
    static func validateFilename(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed != ".",
              trimmed != "..",
              !trimmed.contains("/"),
              !trimmed.contains("\\"),
              !trimmed.contains("\0") else {
            throw ImageError.invalidFilename(raw)
        }
        return trimmed
    }

    /// Streams SHA-256 over a file in 64 KiB chunks so 512 MiB+ disk images never spike RAM.
    static func sha256Hex(of fileURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 65_536) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Streams a `.zst` archive directly to `destinationURL` using pure-Rust MIT `ruzstd`
    /// inside `OPadCore` (constant ~256 KiB RAM, sparse zero-block preserving).
    @discardableResult
    static func decompressZstd(from sourceURL: URL, to destinationURL: URL) throws -> UInt64 {
        do {
            return try decompressZstdFile(srcPath: sourceURL.path, dstPath: destinationURL.path)
        } catch {
            throw ImageError.decompressionFailed(file: sourceURL.lastPathComponent, reason: "\(error)")
        }
    }

    /// Creates a sparse raw disk image of `sizeMiB` MiB if it does not already exist.
    @discardableResult
    static func ensureSparseDisk(at url: URL, sizeMiB: UInt64) throws -> URL {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) { return url }
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard fm.createFile(atPath: url.path, contents: nil) else {
            throw ImageError.diskCreationFailed("unable to create \(url.lastPathComponent)")
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: sizeMiB * 1024 * 1024)
        return url
    }

    /// Returns `true` when compressed `.zst` artifacts and a schema-1 `manifest.json` are staged
    /// under `Documents/Linux/<profile>/` and waiting to be unpacked before first boot.
    func needsUnpack(profile: String = OnDeviceLinux.defaultProfile) -> Bool {
        let dir = profileDirectory(profile)
        let manifestURL = dir.appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: manifestURL),
              let manifest = try? JSONDecoder().decode(OnDeviceLinuxManifest.self, from: data) else {
            return false
        }
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.appendingPathComponent(manifest.bootloader.file).path) else {
            return false
        }
        let kernelReady = fm.fileExists(atPath: dir.appendingPathComponent(manifest.kernel.file).path)
        let kernelCompressedReady = manifest.kernel.compressed.map {
            fm.fileExists(atPath: dir.appendingPathComponent($0.file).path)
        } ?? false
        let rootfsReady = fm.fileExists(atPath: dir.appendingPathComponent(manifest.rootfs.unpackedFileName).path)
        let rootfsCompressedReady = fm.fileExists(atPath: dir.appendingPathComponent(manifest.rootfs.file).path)

        let canBuildKernel = kernelReady || kernelCompressedReady
        let canBuildRootfs = rootfsReady || rootfsCompressedReady
        return canBuildKernel && canBuildRootfs && (!kernelReady || !rootfsReady)
    }

    /// True when the profile is either ready to boot or staged as `.zst` ready to auto-unpack.
    func hasInstalledOrStagedBundle(profile: String = OnDeviceLinux.defaultProfile) -> Bool {
        resolveInstalledBundle(profile: profile) != nil || needsUnpack(profile: profile)
    }

    /// True when an On-Device Linux bundle is installed (or staged for immediate unpack) under `Documents/Linux/<profile>/`.
    func isInstalled(profile: String = OnDeviceLinux.defaultProfile) -> Bool {
        hasInstalledOrStagedBundle(profile: profile)
    }

    /// Streaming atomic installer for an L1-B (`manifest.json` schema 1) bundle directory.
    /// Accepts either uncompressed `.bin`/`.ext4` or Zstandard-compressed `.bin.zst`/`.ext4.zst` files,
    /// verifies SHA-256 checksums, decompresses in constant memory preserving sparse ext4 holes,
    /// and atomically commits files into `Documents/Linux/<profile>/`.
    @discardableResult
    func installBundle(
        from sourceDir: URL,
        profile: String = OnDeviceLinux.defaultProfile,
        verifyChecksums: Bool = true,
        removeCompressedSources: Bool = false
    ) throws -> ResolvedBundle {
        let fm = FileManager.default
        let cleanProfile = OnDeviceLinux.sanitizedProfile(profile)
        let destDir = profileDirectory(cleanProfile)
        try fm.createDirectory(at: destDir, withIntermediateDirectories: true)

        let manifestSrc = sourceDir.appendingPathComponent("manifest.json")
        guard fm.fileExists(atPath: manifestSrc.path) else {
            throw ImageError.missingFile("manifest.json")
        }
        let manifestData = try Data(contentsOf: manifestSrc)
        let manifest: OnDeviceLinuxManifest
        do {
            manifest = try JSONDecoder().decode(OnDeviceLinuxManifest.self, from: manifestData)
        } catch {
            throw ImageError.invalidManifest(error.localizedDescription)
        }

        let biosName = try Self.validateFilename(manifest.bootloader.file)
        let kernelName = try Self.validateFilename(manifest.kernel.file)
        let rootfsUnpackedName = try Self.validateFilename(manifest.rootfs.unpackedFileName)
        let rootfsSourceName = try Self.validateFilename(manifest.rootfs.file)

        let sameDir = sourceDir.standardizedFileURL.path == destDir.standardizedFileURL.path

        // 1. Bootloader (bbl64.bin)
        let biosSrc = sourceDir.appendingPathComponent(biosName)
        let biosDst = destDir.appendingPathComponent(biosName)
        guard fm.fileExists(atPath: biosSrc.path) else {
            throw ImageError.missingFile(biosName)
        }
        if verifyChecksums, let expected = manifest.bootloader.sha256 {
            try verify(fileURL: biosSrc, name: biosName, expectedSHA256: expected)
        }
        if !sameDir {
            try atomicCopy(from: biosSrc, to: biosDst)
        }

        // 2. Kernel (uncompressed .bin or streaming .bin.zst)
        let kernelUnpackedSrc = sourceDir.appendingPathComponent(kernelName)
        let kernelDst = destDir.appendingPathComponent(kernelName)
        if fm.fileExists(atPath: kernelUnpackedSrc.path) {
            if verifyChecksums, let expected = manifest.kernel.sha256 {
                try verify(fileURL: kernelUnpackedSrc, name: kernelName, expectedSHA256: expected)
            }
            if !sameDir {
                try atomicCopy(from: kernelUnpackedSrc, to: kernelDst)
            }
        } else if let comp = manifest.kernel.compressed {
            let compName = try Self.validateFilename(comp.file)
            let compSrc = sourceDir.appendingPathComponent(compName)
            guard fm.fileExists(atPath: compSrc.path) else {
                throw ImageError.missingFile(compName)
            }
            if verifyChecksums, let expectedComp = comp.sha256 {
                try verify(fileURL: compSrc, name: compName, expectedSHA256: expectedComp)
            }
            let tmp = destDir.appendingPathComponent(".\(kernelName).tmp-\(UUID().uuidString)")
            defer { try? fm.removeItem(at: tmp) }
            try Self.decompressZstd(from: compSrc, to: tmp)
            if verifyChecksums, let expectedRaw = manifest.kernel.sha256 {
                try verify(fileURL: tmp, name: kernelName, expectedSHA256: expectedRaw)
            }
            try atomicReplace(from: tmp, to: kernelDst)
            if removeCompressedSources && sameDir {
                try? fm.removeItem(at: compSrc)
            }
        } else {
            throw ImageError.missingFile(kernelName)
        }

        // 3. Rootfs (uncompressed .ext4 or streaming .ext4.zst)
        let rootfsUnpackedSrc = sourceDir.appendingPathComponent(rootfsUnpackedName)
        let rootfsDst = destDir.appendingPathComponent(rootfsUnpackedName)
        let rootfsCompSrc = sourceDir.appendingPathComponent(rootfsSourceName)
        if fm.fileExists(atPath: rootfsUnpackedSrc.path) {
            if verifyChecksums, let expected = manifest.rootfs.uncompressedSha256 ?? (!rootfsSourceName.hasSuffix(".zst") ? manifest.rootfs.sha256 : nil) {
                try verify(fileURL: rootfsUnpackedSrc, name: rootfsUnpackedName, expectedSHA256: expected)
            }
            if !sameDir {
                try atomicCopy(from: rootfsUnpackedSrc, to: rootfsDst)
            }
        } else if rootfsSourceName.hasSuffix(".zst"), fm.fileExists(atPath: rootfsCompSrc.path) {
            if verifyChecksums, let expectedComp = manifest.rootfs.sha256 {
                try verify(fileURL: rootfsCompSrc, name: rootfsSourceName, expectedSHA256: expectedComp)
            }
            let tmp = destDir.appendingPathComponent(".\(rootfsUnpackedName).tmp-\(UUID().uuidString)")
            defer { try? fm.removeItem(at: tmp) }
            try Self.decompressZstd(from: rootfsCompSrc, to: tmp)
            if verifyChecksums, let expectedRaw = manifest.rootfs.uncompressedSha256 {
                try verify(fileURL: tmp, name: rootfsUnpackedName, expectedSHA256: expectedRaw)
            }
            try atomicReplace(from: tmp, to: rootfsDst)
            if removeCompressedSources && sameDir {
                try? fm.removeItem(at: rootfsCompSrc)
            }
        } else {
            throw ImageError.missingFile(rootfsSourceName)
        }

        // 4. Persist manifest.json atomically
        let manifestDst = destDir.appendingPathComponent("manifest.json")
        if !sameDir {
            try manifestData.write(to: manifestDst, options: .atomic)
        }

        return try resolveBundle(profile: cleanProfile, verifyChecksums: verifyChecksums)
    }

    /// Resolves and verifies a bundle under `Documents/Linux/<profile>/`.
    /// Supports L1-B `manifest.json` (`schema: 1`), legacy flat manifests, and default filename discovery.
    func resolveBundle(
        profile: String = OnDeviceLinux.defaultProfile,
        verifyChecksums: Bool = true
    ) throws -> ResolvedBundle {
        let fm = FileManager.default
        let cleanProfile = OnDeviceLinux.sanitizedProfile(profile)
        let dir = profileDirectory(cleanProfile)
        let manifestURL = dir.appendingPathComponent("manifest.json")

        // Path A: L1-B schema-1 manifest.json
        if fm.fileExists(atPath: manifestURL.path),
           let data = try? Data(contentsOf: manifestURL),
           let manifest = try? JSONDecoder().decode(OnDeviceLinuxManifest.self, from: data) {
            let biosName = try Self.validateFilename(manifest.bootloader.file)
            let biosURL = dir.appendingPathComponent(biosName)
            guard fm.fileExists(atPath: biosURL.path) else {
                throw ImageError.missingFile(biosName)
            }

            let kernelName = try Self.validateFilename(manifest.kernel.file)
            let kernelURL = dir.appendingPathComponent(kernelName)
            guard fm.fileExists(atPath: kernelURL.path) else {
                throw ImageError.missingFile(kernelName)
            }

            let diskName = try Self.validateFilename(manifest.rootfs.unpackedFileName)
            let diskURL = dir.appendingPathComponent(diskName)
            guard fm.fileExists(atPath: diskURL.path) else {
                throw ImageError.missingFile(diskName)
            }

            // Immutable runtime artifacts are verified on boot; rootfs is mounted rw so only verified at install time.
            var checksums: [String: String] = [:]
            if let sha = manifest.bootloader.sha256 { checksums[biosName] = sha }
            if let sha = manifest.kernel.sha256 { checksums[kernelName] = sha }
            if verifyChecksums {
                for (name, expected) in checksums {
                    let safe = try Self.validateFilename(name)
                    try verify(fileURL: dir.appendingPathComponent(safe), name: safe, expectedSHA256: expected)
                }
            }

            let contract = manifest.hostBootContract
            let ramMiB = OnDeviceLinux.clampRAMMiB(contract?.memoryMbRecommended ?? Int(OnDeviceLinux.defaultRAMMiB))
            let cmdline = contract?.cmdlineTemplate ?? OnDeviceLinux.defaultCmdline
            let sharedTag = contract?.virtio9pTag ?? OnDeviceLinux.sharedTag

            return ResolvedBundle(
                profile: cleanProfile,
                directory: dir,
                biosURL: biosURL,
                kernelURL: kernelURL,
                initrdURL: nil,
                diskURL: diskURL,
                diskReadOnly: false,
                cmdline: cmdline,
                sharedTag: sharedTag,
                ramMiB: ramMiB,
                enableNet: true,
                sha256Checksums: checksums
            )
        }

        // Path B: Legacy flat manifest or automatic file discovery
        let manifest: OnDeviceLinuxBundle
        if fm.fileExists(atPath: manifestURL.path),
           let data = try? Data(contentsOf: manifestURL),
           let decoded = try? JSONDecoder().decode(OnDeviceLinuxBundle.self, from: data) {
            manifest = decoded
        } else {
            let discoveredKernel = Self.discoverFile(in: dir, preferred: ["kernel-riscv64-6.12.121.bin", "kernel-riscv64.bin", "kernel.bin"], prefix: "kernel-riscv64", suffix: ".bin")
            let discoveredDisk = Self.discoverFile(in: dir, preferred: ["rootfs-arch-codex.ext4", "rootfs-alpine-codex.ext4", "rootfs.ext4", "root-riscv64.bin"], prefix: "rootfs", suffix: ".ext4")
            let isLegacy2018 = discoveredDisk == "root-riscv64.bin"
            manifest = OnDeviceLinuxBundle(
                profile: cleanProfile,
                biosFile: "bbl64.bin",
                kernelFile: discoveredKernel ?? "kernel-riscv64-6.12.121.bin",
                initrdFile: nil,
                diskFile: discoveredDisk ?? "rootfs-arch-codex.ext4",
                diskReadOnly: isLegacy2018,
                cmdline: isLegacy2018 ? "console=hvc0 root=/dev/vda ro" : OnDeviceLinux.defaultCmdline,
                sharedTag: isLegacy2018 ? "workspace" : OnDeviceLinux.sharedTag,
                ramMiB: OnDeviceLinux.defaultRAMMiB
            )
        }

        let biosName = try Self.validateFilename(manifest.biosFile)
        let biosURL = dir.appendingPathComponent(biosName)
        guard fm.fileExists(atPath: biosURL.path) else {
            throw ImageError.missingFile(biosName)
        }

        let kernelURL: URL?
        if let rawKernel = manifest.kernelFile, !rawKernel.isEmpty {
            let name = try Self.validateFilename(rawKernel)
            let url = dir.appendingPathComponent(name)
            guard fm.fileExists(atPath: url.path) else { throw ImageError.missingFile(name) }
            kernelURL = url
        } else {
            kernelURL = nil
        }

        let initrdURL: URL?
        if let rawInitrd = manifest.initrdFile, !rawInitrd.isEmpty {
            let name = try Self.validateFilename(rawInitrd)
            let url = dir.appendingPathComponent(name)
            guard fm.fileExists(atPath: url.path) else { throw ImageError.missingFile(name) }
            initrdURL = url
        } else {
            initrdURL = nil
        }

        let diskURL: URL?
        if let rawDisk = manifest.diskFile, !rawDisk.isEmpty {
            let name = try Self.validateFilename(rawDisk)
            let url = dir.appendingPathComponent(name)
            guard fm.fileExists(atPath: url.path) else { throw ImageError.missingFile(name) }
            diskURL = url
        } else {
            diskURL = nil
        }

        let checksums = manifest.sha256Checksums ?? [:]
        if verifyChecksums && !checksums.isEmpty {
            for (name, expected) in checksums {
                let safeName = try Self.validateFilename(name)
                try verify(fileURL: dir.appendingPathComponent(safeName), name: safeName, expectedSHA256: expected)
            }
        }

        return ResolvedBundle(
            profile: cleanProfile,
            directory: dir,
            biosURL: biosURL,
            kernelURL: kernelURL,
            initrdURL: initrdURL,
            diskURL: diskURL,
            diskReadOnly: manifest.diskReadOnly ?? false,
            cmdline: manifest.cmdline ?? OnDeviceLinux.defaultCmdline,
            sharedTag: manifest.sharedTag ?? OnDeviceLinux.sharedTag,
            ramMiB: OnDeviceLinux.clampRAMMiB(Int(manifest.ramMiB ?? OnDeviceLinux.defaultRAMMiB)),
            enableNet: manifest.enableNet ?? true,
            sha256Checksums: checksums
        )
    }

    /// Convenience check used by UI/Control API to know if a profile is ready to boot.
    func resolveInstalledBundle(profile: String = OnDeviceLinux.defaultProfile) -> ResolvedBundle? {
        try? resolveBundle(profile: profile, verifyChecksums: false)
    }

    /// Deletes an installed Linux profile directory completely, freeing all disk space.
    func deleteBundle(profile: String = OnDeviceLinux.defaultProfile) throws {
        let dir = profileDirectory(profile)
        let fm = FileManager.default
        if fm.fileExists(atPath: dir.path) {
            try fm.removeItem(at: dir)
        }
    }

    /// Resets the mutable ext4 rootfs disk for `profile`.
    /// If the compressed `.zst` rootfs archive is still cached alongside `manifest.json`,
    /// immediately re-unpacks a fresh ext4 image and returns `false` (no re-download needed);
    /// otherwise removes the mutable disk and returns `true` (caller should re-download).
    @discardableResult
    func resetDisk(profile: String = OnDeviceLinux.defaultProfile) throws -> Bool {
        let fm = FileManager.default
        let dir = profileDirectory(profile)
        let manifestURL = dir.appendingPathComponent("manifest.json")
        if let data = try? Data(contentsOf: manifestURL),
           let manifest = try? JSONDecoder().decode(OnDeviceLinuxManifest.self, from: data) {
            let unpackedName = try Self.validateFilename(manifest.rootfs.unpackedFileName)
            let unpackedURL = dir.appendingPathComponent(unpackedName)
            if fm.fileExists(atPath: unpackedURL.path) {
                try fm.removeItem(at: unpackedURL)
            }
            let compressedName = try Self.validateFilename(manifest.rootfs.file)
            let compressedURL = dir.appendingPathComponent(compressedName)
            if compressedName.hasSuffix(".zst"), fm.fileExists(atPath: compressedURL.path) {
                _ = try installBundle(from: dir, profile: profile, verifyChecksums: true)
                return false
            }
            return true
        }
        // Fallback: remove any .ext4 / root-*.bin file in profile dir
        if let entries = try? fm.contentsOfDirectory(atPath: dir.path) {
            for name in entries where name.hasSuffix(".ext4") || name.hasPrefix("root-") {
                try? fm.removeItem(at: dir.appendingPathComponent(name))
            }
        }
        return true
    }

    /// Installed bundle version string from `Documents/Linux/<profile>/manifest.json`, if present.
    func installedManifestVersion(profile: String = OnDeviceLinux.defaultProfile) -> String? {
        let dir = profileDirectory(profile)
        let manifestURL = dir.appendingPathComponent("manifest.json")
        guard let data = try? Data(contentsOf: manifestURL),
              let manifest = try? JSONDecoder().decode(OnDeviceLinuxManifest.self, from: data) else {
            return nil
        }
        return manifest.version
    }

    /// Total logical bytes currently stored in `Documents/Linux/<profile>/`.
    func installedDiskBytes(profile: String = OnDeviceLinux.defaultProfile) -> Int64 {
        let dir = profileDirectory(profile)
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return 0 }
        var sum: Int64 = 0
        for name in entries {
            let url = dir.appendingPathComponent(name)
            if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? NSNumber {
                sum += size.int64Value
            }
        }
        return sum
    }

    private func verify(fileURL: URL, name: String, expectedSHA256: String) throws {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            throw ImageError.missingFile(name)
        }
        let actual = try Self.sha256Hex(of: fileURL)
        if actual.lowercased() != expectedSHA256.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            throw ImageError.checksumMismatch(file: name, expected: expectedSHA256, actual: actual)
        }
    }

    private func atomicCopy(from src: URL, to dst: URL) throws {
        let fm = FileManager.default
        let tmp = dst.deletingLastPathComponent().appendingPathComponent(".\(dst.lastPathComponent).tmp-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmp) }
        try fm.copyItem(at: src, to: tmp)
        try atomicReplace(from: tmp, to: dst)
    }

    private func atomicReplace(from tmp: URL, to dst: URL) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: dst.path) {
            _ = try fm.replaceItemAt(dst, withItemAt: tmp)
        } else {
            try fm.moveItem(at: tmp, to: dst)
        }
    }

    private static func discoverFile(in dir: URL, preferred: [String], prefix: String, suffix: String) -> String? {
        let fm = FileManager.default
        for name in preferred where fm.fileExists(atPath: dir.appendingPathComponent(name).path) {
            return name
        }
        guard let entries = try? fm.contentsOfDirectory(atPath: dir.path) else { return nil }
        return entries.sorted().first { $0.hasPrefix(prefix) && $0.hasSuffix(suffix) }
    }
}


// MARK: - Streaming On-Device Linux Bundle Downloader

enum OnDeviceLinuxDownloadPhase: Equatable, Sendable {
    case idle
    case fetchingManifest
    case downloading(file: String, bytesReceived: Int64, totalBytes: Int64)
    case verifying(file: String)
    case unpacking(file: String)
    case ready
    case cancelled
    case failed(String)
}

struct OnDeviceLinuxDownloadProgress: Equatable, Sendable {
    var phase: OnDeviceLinuxDownloadPhase
    var completedBytes: Int64
    var totalBytes: Int64

    static let idle = OnDeviceLinuxDownloadProgress(phase: .idle, completedBytes: 0, totalBytes: 0)

    var fraction: Double {
        switch phase {
        case .ready: return 1.0
        case .idle, .cancelled, .failed: return 0.0
        case .fetchingManifest: return 0.02
        case .downloading:
            guard totalBytes > 0 else { return 0.05 }
            return min(0.82, max(0.02, Double(completedBytes) / Double(totalBytes) * 0.82))
        case .verifying:
            return 0.88
        case .unpacking:
            return 0.94
        }
    }

    var summaryText: String {
        switch phase {
        case .idle:
            return "Ready to download"
        case .fetchingManifest:
            return "Fetching Linux + Codex manifest…"
        case .downloading(let file, _, _):
            let doneMB = Double(completedBytes) / (1024 * 1024)
            if totalBytes > 0 {
                let totMB = Double(totalBytes) / (1024 * 1024)
                return String(format: "Downloading %@ · %.1f / %.1f MiB", file, doneMB, totMB)
            }
            return String(format: "Downloading %@ · %.1f MiB", file, doneMB)
        case .verifying(let file):
            return "Verifying SHA-256 · \(file)…"
        case .unpacking(let file):
            return "Unpacking \(file)…"
        case .ready:
            return "Linux + Codex ready"
        case .cancelled:
            return "Download cancelled"
        case .failed(let msg):
            return msg
        }
    }
}

/// Streams `manifest.json` + RISC-V Linux + Codex artifacts directly to disk via `URLSessionDownloadDelegate`
/// (never buffers 71 MiB in RAM), verifies SHA-256 checksums, and unpacks `.zst` via `OPadCore` `ruzstd`.
final class OnDeviceLinuxDownloader: NSObject, @unchecked Sendable {
    enum DownloadError: Error, LocalizedError {
        case badHTTPStatus(file: String, status: Int)
        case cancelled
        case network(String)

        var errorDescription: String? {
            switch self {
            case .badHTTPStatus(let file, let code):
                return "Server returned HTTP \(code) for \(file)"
            case .cancelled:
                return "Download cancelled"
            case .network(let msg):
                return "Download failed: \(msg)"
            }
        }
    }

    private let lock = NSLock()
    private var activeTask: URLSessionTask?
    private var activeSession: URLSession?
    private var cancelledFlag = false

    func cancel() {
        lock.lock()
        cancelledFlag = true
        let task = activeTask
        let session = activeSession
        lock.unlock()
        task?.cancel()
        session?.invalidateAndCancel()
    }

    private var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelledFlag
    }

    /// Downloads, verifies, and unpacks the L1-B Linux + Codex bundle from `manifestURL`
    /// into `Documents/Linux/<profile>/`. Safe to call from any non-main background Task.
    func downloadAndInstall(
        manifestURL: URL,
        documents: URL,
        profile: String = OnDeviceLinux.defaultProfile,
        onProgress: @escaping @Sendable (OnDeviceLinuxDownloadProgress) -> Void
    ) async throws -> OnDeviceLinuxImageManager.ResolvedBundle {
        lock.lock()
        cancelledFlag = false
        lock.unlock()

        let fm = FileManager.default
        let manager = OnDeviceLinuxImageManager(documents: documents)
        try fm.createDirectory(at: manager.linuxRoot, withIntermediateDirectories: true)

        let stagingDir = manager.linuxRoot.appendingPathComponent(".staging-\(OnDeviceLinux.sanitizedProfile(profile))-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: stagingDir) }

        onProgress(OnDeviceLinuxDownloadProgress(phase: .fetchingManifest, completedBytes: 0, totalBytes: 0))

        // 1. Download manifest.json
        let manifestDst = stagingDir.appendingPathComponent("manifest.json")
        try await streamFile(from: manifestURL, to: manifestDst, fileName: "manifest.json", priorBytes: 0, totalBytes: 0, onProgress: nil)
        if isCancelled { throw DownloadError.cancelled }

        let manifestData = try Data(contentsOf: manifestDst)
        let manifest: OnDeviceLinuxManifest
        do {
            manifest = try JSONDecoder().decode(OnDeviceLinuxManifest.self, from: manifestData)
        } catch {
            throw OnDeviceLinuxImageManager.ImageError.invalidManifest(error.localizedDescription)
        }

        // 2. Plan artifact list (prefer compressed kernel when declared so download stays ~71 MiB)
        struct Item {
            let file: String
            let bytes: Int64
            let sha256: String?
        }
        var items: [Item] = [
            Item(file: manifest.bootloader.file, bytes: manifest.bootloader.bytes ?? 0, sha256: manifest.bootloader.sha256)
        ]
        if let compKernel = manifest.kernel.compressed {
            items.append(Item(file: compKernel.file, bytes: compKernel.bytes ?? 0, sha256: compKernel.sha256))
        } else {
            items.append(Item(file: manifest.kernel.file, bytes: manifest.kernel.bytes ?? 0, sha256: manifest.kernel.sha256))
        }
        items.append(Item(file: manifest.rootfs.file, bytes: manifest.rootfs.bytes ?? 0, sha256: manifest.rootfs.sha256))

        let totalExpected = items.reduce(Int64(0)) { $0 + max(0, $1.bytes) }
        var completedSoFar: Int64 = 0

        // 3. Stream each file directly to disk & verify SHA-256 immediately
        for item in items {
            if isCancelled { throw DownloadError.cancelled }
            let assetURL = try OnDeviceLinux.assetURL(for: item.file, relativeTo: manifestURL)
            let dstURL = stagingDir.appendingPathComponent(try OnDeviceLinuxImageManager.validateFilename(item.file))

            onProgress(OnDeviceLinuxDownloadProgress(
                phase: .downloading(file: item.file, bytesReceived: 0, totalBytes: item.bytes),
                completedBytes: completedSoFar,
                totalBytes: totalExpected
            ))

            try await streamFile(
                from: assetURL,
                to: dstURL,
                fileName: item.file,
                priorBytes: completedSoFar,
                totalBytes: totalExpected,
                onProgress: onProgress
            )
            if isCancelled { throw DownloadError.cancelled }

            let actualSize = (try? fm.attributesOfItem(atPath: dstURL.path)[.size] as? NSNumber)?.int64Value ?? item.bytes
            completedSoFar += max(item.bytes, actualSize)

            if let expectedSHA = item.sha256, !expectedSHA.isEmpty {
                onProgress(OnDeviceLinuxDownloadProgress(
                    phase: .verifying(file: item.file),
                    completedBytes: completedSoFar,
                    totalBytes: max(totalExpected, completedSoFar)
                ))
                let actualSHA = try OnDeviceLinuxImageManager.sha256Hex(of: dstURL)
                if actualSHA.lowercased() != expectedSHA.lowercased() {
                    throw OnDeviceLinuxImageManager.ImageError.checksumMismatch(
                        file: item.file,
                        expected: expectedSHA,
                        actual: actualSHA
                    )
                }
            }
        }

        if isCancelled { throw DownloadError.cancelled }

        // 4. Unpack .zst files atomically via pure-Rust MIT ruzstd & install into Documents/Linux/<profile>/
        onProgress(OnDeviceLinuxDownloadProgress(
            phase: .unpacking(file: manifest.rootfs.unpackedFileName),
            completedBytes: completedSoFar,
            totalBytes: max(totalExpected, completedSoFar)
        ))
        let installed = try manager.installBundle(from: stagingDir, profile: profile, verifyChecksums: true)

        onProgress(OnDeviceLinuxDownloadProgress(
            phase: .ready,
            completedBytes: max(totalExpected, completedSoFar),
            totalBytes: max(totalExpected, completedSoFar)
        ))
        return installed
    }

    private func streamFile(
        from url: URL,
        to destination: URL,
        fileName: String,
        priorBytes: Int64,
        totalBytes: Int64,
        onProgress: (@Sendable (OnDeviceLinuxDownloadProgress) -> Void)?
    ) async throws {
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let delegate = FileStreamDelegate(
                fileName: fileName,
                destination: destination,
                priorBytes: priorBytes,
                totalBytes: totalBytes,
                onProgress: onProgress,
                onComplete: { [weak self] result in
                    self?.lock.lock()
                    let session = self?.activeSession
                    self?.activeTask = nil
                    self?.activeSession = nil
                    self?.lock.unlock()
                    session?.finishTasksAndInvalidate()
                    cont.resume(with: result)
                }
            )
            let config = URLSessionConfiguration.ephemeral
            config.waitsForConnectivity = false
            config.timeoutIntervalForRequest = 30
            config.timeoutIntervalForResource = 900
            let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
            let task = session.downloadTask(with: url)

            self.lock.lock()
            if self.cancelledFlag {
                self.lock.unlock()
                session.invalidateAndCancel()
                cont.resume(throwing: DownloadError.cancelled)
                return
            }
            self.activeSession = session
            self.activeTask = task
            self.lock.unlock()

            task.resume()
        }
    }

    private final class FileStreamDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
        let fileName: String
        let destination: URL
        let priorBytes: Int64
        let totalBytes: Int64
        let onProgress: (@Sendable (OnDeviceLinuxDownloadProgress) -> Void)?
        private let lock = NSLock()
        private var completion: ((Result<Void, Error>) -> Void)?
        private var movedSuccessfully = false
        private var lastReportTime: TimeInterval = 0

        init(
            fileName: String,
            destination: URL,
            priorBytes: Int64,
            totalBytes: Int64,
            onProgress: (@Sendable (OnDeviceLinuxDownloadProgress) -> Void)?,
            onComplete: @escaping (Result<Void, Error>) -> Void
        ) {
            self.fileName = fileName
            self.destination = destination
            self.priorBytes = priorBytes
            self.totalBytes = totalBytes
            self.onProgress = onProgress
            self.completion = onComplete
        }

        private func finish(_ result: Result<Void, Error>) {
            lock.lock()
            let cb = completion
            completion = nil
            lock.unlock()
            cb?(result)
        }

        func urlSession(
            _ session: URLSession,
            downloadTask: URLSessionDownloadTask,
            didWriteData bytesWritten: Int64,
            totalBytesWritten: Int64,
            totalBytesExpectedToWrite: Int64
        ) {
            guard let onProgress else { return }
            let now = Date().timeIntervalSinceReferenceDate
            lock.lock()
            let shouldReport = (now - lastReportTime) >= 0.08 || (totalBytesExpectedToWrite > 0 && totalBytesWritten >= totalBytesExpectedToWrite)
            if shouldReport { lastReportTime = now }
            lock.unlock()
            guard shouldReport else { return }
            let overallTotal = totalBytes > 0 ? totalBytes : max(totalBytesExpectedToWrite, totalBytesWritten)
            onProgress(OnDeviceLinuxDownloadProgress(
                phase: .downloading(
                    file: fileName,
                    bytesReceived: totalBytesWritten,
                    totalBytes: totalBytesExpectedToWrite
                ),
                completedBytes: priorBytes + totalBytesWritten,
                totalBytes: overallTotal
            ))
        }

        func urlSession(
            _ session: URLSession,
            downloadTask: URLSessionDownloadTask,
            didFinishDownloadingTo location: URL
        ) {
            if let http = downloadTask.response as? HTTPURLResponse,
               !(200...299).contains(http.statusCode) {
                finish(.failure(DownloadError.badHTTPStatus(file: fileName, status: http.statusCode)))
                return
            }
            do {
                let fm = FileManager.default
                if fm.fileExists(atPath: destination.path) {
                    try fm.removeItem(at: destination)
                }
                try fm.moveItem(at: location, to: destination)
                lock.lock()
                movedSuccessfully = true
                lock.unlock()
            } catch {
                finish(.failure(error))
            }
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if let error {
                let nsErr = error as NSError
                if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
                    finish(.failure(DownloadError.cancelled))
                } else {
                    finish(.failure(DownloadError.network(error.localizedDescription)))
                }
                return
            }
            lock.lock()
            let ok = movedSuccessfully
            lock.unlock()
            if ok {
                finish(.success(()))
            } else {
                finish(.failure(DownloadError.network("empty download for \(fileName)")))
            }
        }
    }
}


// MARK: - Multi-PTY Loopback Mux Protocol (Zero Extra VM RAM)

/// Wire frame types exchanged between OPad's host-side loopback PTY broker (`127.0.0.1:<port>`)
/// and the guest-side Python 3 `pty`+`select` daemon (`/tmp/.opad-pty-mux.py`).
enum OnDeviceLinuxMuxType: UInt8, Equatable, Sendable {
    case auth = 0x01
    case open = 0x02
    case data = 0x03
    case resize = 0x04
    case close = 0x05
    case exit = 0x06
    case syncFile = 0x07
    case syncManagedSSH = 0x08
    case syncManagedFile = 0x09
    case execPipe = 0x0A
    case stderrData = 0x0B
}

struct OnDeviceLinuxMuxFrame: Equatable, Sendable {
    var type: OnDeviceLinuxMuxType
    var sessionId: UInt32
    var payload: Data
}

/// Big-endian 9-byte framed codec: `[type: u8][sessionId: u32 BE][length: u32 BE][payload]`.
enum OnDeviceLinuxMuxCodec {
    static let headerSize = 9
    static let maxPayloadBytes = 1_048_576

    static func encode(_ frame: OnDeviceLinuxMuxFrame) -> Data {
        var out = Data(capacity: headerSize + frame.payload.count)
        out.append(frame.type.rawValue)
        var sid = frame.sessionId.bigEndian
        withUnsafeBytes(of: &sid) { out.append(contentsOf: $0) }
        var len = UInt32(frame.payload.count).bigEndian
        withUnsafeBytes(of: &len) { out.append(contentsOf: $0) }
        out.append(frame.payload)
        return out
    }

    static func encodeDimensions(cols: Int, rows: Int) -> Data {
        let c = UInt16(clamping: max(1, min(65535, cols))).bigEndian
        let r = UInt16(clamping: max(1, min(65535, rows))).bigEndian
        var data = Data(capacity: 4)
        withUnsafeBytes(of: c) { data.append(contentsOf: $0) }
        withUnsafeBytes(of: r) { data.append(contentsOf: $0) }
        return data
    }

    static func decodeExitCode(_ payload: Data) -> Int32 {
        guard payload.count >= 4 else { return 0 }
        let raw = payload.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        return Int32(bitPattern: raw)
    }

    static func encodeSyncFile(path: String, mode: UInt16, content: Data) -> Data {
        let pathData = Data(path.utf8)
        let pathLen = UInt16(clamping: pathData.count).bigEndian
        let modeBE = mode.bigEndian
        var payload = Data(capacity: 4 + pathData.count + content.count)
        withUnsafeBytes(of: pathLen) { payload.append(contentsOf: $0) }
        withUnsafeBytes(of: modeBE) { payload.append(contentsOf: $0) }
        payload.append(pathData)
        payload.append(content)
        return encode(OnDeviceLinuxMuxFrame(type: .syncFile, sessionId: 0, payload: payload))
    }

    static func encodeSyncManagedSSH(stanza: String) -> Data {
        encode(OnDeviceLinuxMuxFrame(type: .syncManagedSSH, sessionId: 0, payload: Data(stanza.utf8)))
    }

    static func encodeSyncManagedFile(
        path: String,
        mode: UInt16,
        beginMarker: String,
        endMarker: String,
        block: String
    ) -> Data {
        let pathData = Data(path.utf8)
        let beginData = Data(beginMarker.utf8)
        let endData = Data(endMarker.utf8)
        let blockData = Data(block.utf8)
        var payload = Data(capacity: 8 + pathData.count + beginData.count + endData.count + blockData.count)
        var pathLen = UInt16(clamping: pathData.count).bigEndian
        var modeBE = mode.bigEndian
        var beginLen = UInt16(clamping: beginData.count).bigEndian
        var endLen = UInt16(clamping: endData.count).bigEndian
        withUnsafeBytes(of: &pathLen) { payload.append(contentsOf: $0) }
        withUnsafeBytes(of: &modeBE) { payload.append(contentsOf: $0) }
        withUnsafeBytes(of: &beginLen) { payload.append(contentsOf: $0) }
        withUnsafeBytes(of: &endLen) { payload.append(contentsOf: $0) }
        payload.append(pathData)
        payload.append(beginData)
        payload.append(endData)
        payload.append(blockData)
        return encode(OnDeviceLinuxMuxFrame(type: .syncManagedFile, sessionId: 0, payload: payload))
    }

    static func encodeExecPipe(sessionId: UInt32, command: String, cwd: String? = nil) -> Data {
        let cwdData = Data((cwd ?? "").utf8)
        let cmdData = Data(command.utf8)
        var cwdLen = UInt16(clamping: cwdData.count).bigEndian
        var payload = Data(capacity: 2 + cwdData.count + cmdData.count)
        withUnsafeBytes(of: &cwdLen) { payload.append(contentsOf: $0) }
        payload.append(cwdData)
        payload.append(cmdData)
        return encode(OnDeviceLinuxMuxFrame(type: .execPipe, sessionId: sessionId, payload: payload))
    }
}

/// Incremental TCP stream decoder for `OnDeviceLinuxMuxFrame`.
struct OnDeviceLinuxMuxParser: Sendable {
    private var buffer = Data()

    mutating func append(_ chunk: Data) -> [OnDeviceLinuxMuxFrame] {
        guard !chunk.isEmpty else { return [] }
        buffer.append(chunk)
        var frames: [OnDeviceLinuxMuxFrame] = []
        while buffer.count >= OnDeviceLinuxMuxCodec.headerSize {
            let start = buffer.startIndex
            let typeByte = buffer[start]
            let sid: UInt32 =
                (UInt32(buffer[start + 1]) << 24) |
                (UInt32(buffer[start + 2]) << 16) |
                (UInt32(buffer[start + 3]) << 8) |
                UInt32(buffer[start + 4])
            let len: UInt32 =
                (UInt32(buffer[start + 5]) << 24) |
                (UInt32(buffer[start + 6]) << 16) |
                (UInt32(buffer[start + 7]) << 8) |
                UInt32(buffer[start + 8])
            if Int(len) > OnDeviceLinuxMuxCodec.maxPayloadBytes {
                buffer.removeAll(keepingCapacity: false)
                break
            }
            let total = OnDeviceLinuxMuxCodec.headerSize + Int(len)
            guard buffer.count >= total else { break }
            let payload = Data(buffer[(start + OnDeviceLinuxMuxCodec.headerSize)..<(start + total)])
            buffer.removeFirst(total)
            if let frameType = OnDeviceLinuxMuxType(rawValue: typeByte) {
                frames.append(OnDeviceLinuxMuxFrame(type: frameType, sessionId: sid, payload: payload))
            }
        }
        return frames
    }
}

// MARK: - Guest SSH Config Sync & Codex Device-Auth Wrapper

enum OnDeviceLinuxMuxKind: String, Equatable, Sendable {
    case unknown
    case nativeC = "C mux"
    case pythonFallback = "Python"
}

enum OnDeviceLinuxProvisioner {
    static let sshBeginMarker = "# BEGIN OPAD MANAGED HOSTS"
    static let sshEndMarker = "# END OPAD MANAGED HOSTS"
    static let codexAgentsPath = "/root/.codex/AGENTS.md"
    static let agentsBeginMarker = "<!-- # BEGIN OPAD GUIDE -->"
    static let agentsEndMarker = "<!-- # END OPAD GUIDE -->"
    static let codexProfilePath = "/etc/profile.d/opad-codex.sh"
    static let promptProfilePath = "/etc/profile.d/opad-prompt.sh"
    static let skillsProfilePath = "/etc/profile.d/opad-skills.sh"
    static let opadUseSkillPath = "/root/.agents/skills/opad-use/SKILL.md"
    static let guestDaemonPath = "/tmp/.opad-pty-mux.py"

    /// Converts a human host name (e.g. `"Mac Pro"`, `"My Dev Box!"`) into a clean lowercase SSH alias (`"mac-pro"`).
    static func sanitizeAlias(_ raw: String) -> String {
        let lowered = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var out = ""
        var prevDash = false
        for scalar in lowered.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar) {
                out.unicodeScalars.append(scalar)
                prevDash = false
            } else if !prevDash && !out.isEmpty {
                out.append("-")
                prevDash = true
            }
        }
        while out.hasSuffix("-") { out.removeLast() }
        return String(out.prefix(48))
    }

    private static func isSafeExactToken(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 48 else { return false }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))
        return trimmed.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    private static func sanitizeSSHValue(_ raw: String) -> String {
        let forbidden = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
        let scalars = raw.trimmingCharacters(in: .whitespacesAndNewlines).unicodeScalars.filter { !forbidden.contains($0) }
        return String(String.UnicodeScalarView(scalars))
    }

    /// Renders the non-secret managed `# BEGIN/END OPAD MANAGED HOSTS` stanza for `/root/.ssh/config`.
    /// Never writes private keys, passwords, or bearer tokens.
    static func renderManagedSSHConfig(hosts: [Host]) -> String {
        var lines: [String] = [sshBeginMarker]
        var seenAliases = Set<String>()

        for host in hosts {
            let hostName = sanitizeSSHValue(host.hostname)
            guard !hostName.isEmpty, !LocalLinuxCompanion.isLocalhostAddress(hostName) else { continue }
            let user = sanitizeSSHValue(host.username)
            let port = min(max(host.port ?? 22, 1), 65535)

            var patterns: [String] = []
            let slug = sanitizeAlias(host.name)
            if !slug.isEmpty && seenAliases.insert(slug).inserted {
                patterns.append(slug)
            }
            let exact = host.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if isSafeExactToken(exact) && exact != slug && seenAliases.insert(exact).inserted {
                patterns.append(exact)
            }
            if patterns.isEmpty {
                let fallback = sanitizeAlias(hostName)
                if !fallback.isEmpty && seenAliases.insert(fallback).inserted {
                    patterns.append(fallback)
                }
            }
            guard !patterns.isEmpty else { continue }

            lines.append("Host \(patterns.joined(separator: " "))")
            lines.append("    HostName \(hostName)")
            if !user.isEmpty {
                lines.append("    User \(user)")
            }
            lines.append("    Port \(port)")
            lines.append("    ServerAliveInterval 30")
            lines.append("    StrictHostKeyChecking accept-new")
        }

        lines.append(sshEndMarker)
        return lines.joined(separator: "\n") + "\n"
    }

    /// Losslessly merges a marker-bounded managed block into an existing file, preserving all custom user edits outside the markers.
    static func mergeManagedBlock(
        existing: String,
        beginMarker: String,
        endMarker: String,
        managedBlock: String
    ) -> String {
        let block = managedBlock.trimmingCharacters(in: .newlines)
        if let startRange = existing.range(of: beginMarker),
           let endRange = existing.range(of: endMarker, range: startRange.upperBound..<existing.endIndex) {
            let before = existing[..<startRange.lowerBound]
            let after = existing[endRange.upperBound...]
            var result = String(before) + block + String(after)
            if !result.hasSuffix("\n") { result += "\n" }
            return result
        }
        let trimmed = existing.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return block + "\n"
        }
        return trimmed + "\n\n" + block + "\n"
    }

    /// Losslessly merges `managedBlock` into an existing `/root/.ssh/config`, preserving all custom user entries outside the markers.
    static func mergeManagedSSHConfig(existing: String, managedBlock: String) -> String {
        mergeManagedBlock(
            existing: existing,
            beginMarker: sshBeginMarker,
            endMarker: sshEndMarker,
            managedBlock: managedBlock
        )
    }

    /// Renders a concise MIT on-device environment guide synced into `/root/.codex/AGENTS.md` (bounded by managed markers
    /// so any user notes outside the markers are preserved across boots).
    static func renderCodexAgentsGuide() -> String {
        """
        \(agentsBeginMarker)
        # OPad On-Device Linux Environment

        You are running directly on-device inside **OPad** (Arch Linux RISC-V `riscv64` in TinyEMU).

        - Packages come from `pacman` (`pacman -Sy --noconfirm <pkg>`); the keyring is initialized on first boot.

        ## Workspace & Files
        - `~/ipad` (symlink to `/workspace`) is the iPad's live Documents folder (shared via `virtio-9p`).
        - Saved SSH host aliases from OPad are synced into `/root/.ssh/config` (`ssh <alias>`).

        ## Controlling OPad (`opad-ctl`)
        `opad-ctl` is installed on `PATH` and preconfigured with `OPAD_URL=http://10.0.2.2:8491`.
        Use it whenever the user asks about or wants to control their iPad workspaces, tiles, themes, or settings:

        - `opad-ctl what` — compact snapshot of active workspace, focused tile, panel, and theme
        - `opad-ctl state` — full workspace & tile list across all workspaces
        - `opad-ctl capabilities` — all supported API routes, actions, tile kinds, and setting keys
        - `opad-ctl ws <N>` — switch to workspace `N` (1–9)
        - `opad-ctl settings [KEY=VAL ...]` — inspect or live-update OPad settings
        - `opad-ctl open <kind> [args...]` — open a tile (e.g. `terminal`, `browser`, `files`, `notes`, `sketch`, `settings`)
        - `opad-ctl action <name>` — run a shell action (e.g. `toggle-menu`, `lock`, `toggle-float`, `screensaver`)
        - `opad-ctl notify "Title" "Body" --app Codex [--workspace N]` — send a clickable Omarchy notification (tapping jumps straight to Workspace `N`)
        - `opad-ctl open pencil --workspace N` / `opad-ctl pencil draw --workspace N --normalized --clear --json ...` — open Sketchpads silently on Workspace `N` and draw vector Apple PencilKit strokes across them
        - **Direct Loopback HTTP (`$OPAD_URL`)** — always works immediately on any installed image (even if baked `opad-ctl` predates newer flags):
          * **NEVER** call `opad-ctl workspace N` just to open, close, or draw on a background workspace — always pass `--workspace N` / `{"workspace":N}` so the user's active workspace never flickers!
          * Silent background workspace clear (1 call, closes all tiles on Workspace `N` without switching): `curl -sS -X POST "$OPAD_URL/v1/tile/close" -H 'Content-Type: application/json' -d '{"workspace":7}'` (or `opad-ctl close --workspace 7`, or `opad-ctl close <ID>` which is also silent for background tile IDs)
          * Silent background Sketchpad open: `curl -sS -X POST "$OPAD_URL/v1/open" -H 'Content-Type: application/json' -d '{"kind":"pencil","workspace":2}'`
          * Inspect background workspace tiles & frames: `curl -sS "$OPAD_URL/v1/what?tiles=1&workspace=2"`
          * Draw workspace-spanning (or per-tile `"id"`) PencilKit strokes (`normalized:true` maps `0..1` seamlessly across tiled borders): `curl -sS -X POST "$OPAD_URL/v1/pencil/draw" -H 'Content-Type: application/json' -d '{"workspace":2,"clear":true,"normalized":true,"strokes":[{"color":"#7aa2f7","width":8,"tool":"pen","points":[[0.2,0.2],[0.8,0.8]]}]}'`
          * Clickable notification jumping to Workspace `N`: `curl -sS -X POST "$OPAD_URL/v1/notify" -H 'Content-Type: application/json' -d '{"summary":"Done","body":"Ready on Workspace 2","app":"Codex","workspace":2}'`
          * Visual snapshot of background Workspace `N` (including Sketchpad drawings, zero workspace switch): `curl -sS "$OPAD_URL/v1/screen?workspace=2" -o /tmp/ws2.png` (or `opad-ctl screenshot --workspace 2 -o /tmp/ws2.png`)
          * Sketchpad art quality: preserve aspect ratio using ONE uniform scale from `/v1/what?tiles=1&workspace=N` (~1.48:1 landscape), center `(cx,cy)`, and use crisp `width: 4..10` outlines (`12..18` max bold accents; `pen`/`monoline`) instead of 40–64 pt blobs.
        - **Local Web / Landing Page Preview (`/sites/`):**
          * Write HTML/CSS/JS prototypes into `~/ipad/Sites/<name>/index.html` (`/workspace/Sites/<name>/index.html` = OPad `Documents/Sites/<name>/index.html`).
          * Open live preview in a tiled OPad Browser: `opad-ctl open web --url http://127.0.0.1:8491/sites/<name>/` (or `curl -sS -X POST "$OPAD_URL/v1/open" -H 'Content-Type: application/json' -d '{"kind":"web","address":"http://127.0.0.1:8491/sites/<name>/"}'`).
          * Visually inspect with `opad-ctl screenshot` and reload instantaneously after edits with `opad-ctl web reload` (`Cache-Control: no-store`).
        - **Skills:** Read `~/.agents/skills/opad-use/SKILL.md` for full OPad Use v3 recipes (`bg`, `batch`, `pipe`, `--som`, `fingerprint`); custom user skills in `~/ipad/Skills/<name>/SKILL.md` are auto-linked into `~/.agents/skills/` and `~/.codex/skills/`.
        \(agentsEndMarker)
        """
    }

    /// Renders the standalone MIT OPad Use v3 `SKILL.md` synced to `/root/.agents/skills/opad-use/SKILL.md` on VM boot.
    static func renderOPadUseSkill() -> String {
        #"""
        ---
        name: opad-use
        description: Drive an iPad running OPad hands-free over Control API v3 (:8491) using the standalone MIT `opad-ctl` CLI — 1-frame atomic batching, compact tabular output & persistent keep-alive `pipe`, semantic DOM refs (`--ref`/`--name`/`--clear`/`--enter`), deterministic `web wait` & `term send --wait-idle`, native CoreGraphics `--som`/`--grid` & `ETag 304` screenshots, and multi-session zero-interference hidden background workspaces (`opad-ctl bg [--session NAME]`) with `fingerprint` verification.
        ---

        # OPad Use (`opad-ctl`)

        Standalone, zero-dependency MIT CLI (`tools/opad-ctl`) for driving OPad over its opt-in Control API (`:8491`) over LAN, WireGuard/VPN, or loopback (`127.0.0.1:8491`) from an on-device Linux companion.

        ## Golden Rule — Zero Live Interference

        - **Background work stays in `opad-ctl bg`:** Never steal the user's live workspace, keyboard focus, pasteboard, or screensaver — and never pop preview or QA windows over their active screen — unless they explicitly ask you to act on their visible workspace.
        - **Always clean up:** Call `opad-ctl bg --session NAME clean` when finished so offscreen WebViews, isolated `WKWebsiteDataStore` cookies/storage, and the ambient Waybar `bg` indicator clear cleanly.
        - **Prove zero interference:** Compare `opad-ctl --compact fingerprint` before and after a `bg` workflow to confirm `activeWorkspace`, `focusedTileID`, `panel`, `screensaverActive`, `pasteboardChangeCount`, and `firstResponderClass` are unchanged.

        ## Fast Stack — Fastest Tier First

        1. **1-Call Compact Orientation (zero pixels):**
           ```bash
           opad-ctl --compact what --tiles     # workspace, focus, theme, counts, active tiles, bg sessions
           opad-ctl --compact fingerprint      # live seat state (workspace, focus, panel, saver, pasteboard)
           opad-ctl capabilities               # machine-readable routes, settings, actions, and keys
           ```
           Pass `--compact` (or set `OPAD_COMPACT=1`) for 50–70% fewer tokens; pass `--json` for full JSON.

        2. **Hidden Multi-Session Background Spaces (`opad-ctl bg [--session NAME]`):**
           Up to 4 parallel isolated sessions (`[a-z0-9_-]{1,24}`, default `"default"`). Each session runs offscreen at `1280x800` with its own `WKWebsiteDataStore(forIdentifier:)` and in-memory clipboard (`/v1/bg/clip`) — zero impact on the user's visible workspaces, cookies, or `UIPasteboard`. While active, an auto-hiding Waybar `bg` pill lets the user tap to peek or clean at any time.
           ```bash
           opad-ctl bg --session qa1 open browser --url https://example.com --wait-ready 4000
           opad-ctl --compact bg --session qa1 web elements
           opad-ctl bg --session qa1 web fill --name "Search" --clear --enter --value "rust" --return-read
           opad-ctl bg --session qa1 web click --ref 4 --wait-ms 200 --return-elements
           opad-ctl bg --session qa1 web wait --selector "#results" --return-read
           opad-ctl bg --session qa1 web wait --idle --settle-ms 300
           opad-ctl bg --session qa1 screenshot -o bg-som.png --som --grid
           opad-ctl bg --session qa1 clip "staging note"
           opad-ctl bg --session qa1 clip
           opad-ctl --compact bg sessions
           opad-ctl bg --session qa1 clean
           ```

        3. **T1 — Direct Typed Live Calls (only when driving the user's visible desktop):**
           ```bash
           # Live settings (atomic patch — never open Settings UI manually!)
           opad-ctl settings                                     # read all settings
           opad-ctl settings screensaverIdleSeconds=0            # turn screensaver off
           opad-ctl settings theme=kanagawa doNotDisturb=true

           # Semantic web driving + deterministic waits (no blind sleep!)
           opad-ctl --compact web elements                       # stamps data-opad-ref 1..60
           opad-ctl web click --ref 3 --wait-ms 200 --return-elements
           opad-ctl web fill --name "Query" --role textbox --clear --enter --value "opad" --return-read
           opad-ctl web wait --load --return-elements
           opad-ctl web wait --selector ".done" --timeout 5000 --return-read

           # Terminal send with inline quiet-idle diff (1 turn instead of send + sleep + read!)
           opad-ctl --compact term send "git status -sb" --wait-idle 200 --wait-timeout 4000
           opad-ctl term key ctrl-c

           # Clickable notifications (tapping jumps straight to workspace N or focuses tile UUID)
           opad-ctl notify "Build finished" "All tests green" --app Codex --workspace 2

           # Vision fallback: Set-of-Marks (--som), pixel ruler (--grid), ETag 304 caching
           opad-ctl screenshot -o shot.png --som --grid 200
           opad-ctl --json screenshot -o shot.png --etag '"<previous-etag>"'
           ```

        4. **T2 — 1-Frame Atomic Chains (`batch` / `bg batch`) & Persistent Keep-Alive (`pipe`):**
           Pure WM/settings batches execute inside ONE animation-free frame and automatically restore `(workspace, focus)` unless `--no-restore-focus` is passed.
           ```bash
           opad-ctl --compact batch '[
             {"route":"/v1/workspace","body":{"workspace":5}},
             {"route":"/v1/settings","body":{"screensaverIdleSeconds":0,"doNotDisturb":true}},
             {"route":"/v1/tile/open","body":{"kind":"gameStream","app":"steam","host":"gaming-pc"}}
           ]'

           # Stream multiple commands over ONE TCP_NODELAY HTTP/1.1 Keep-Alive socket:
           opad-ctl --compact pipe <<'EOF'
           what --tiles
           bg --session qa1 open browser --url https://example.com --wait-ready 3000
           bg --session qa1 web elements
           bg --session qa1 clean
           EOF
           ```

        5. **T3 — Saved Route Book (`~/.config/opad-ctl/routes.json`):**
           ```bash
           opad-ctl route save gaming '[{"route":"/v1/workspace","body":{"workspace":5}},{"route":"/v1/tile/open","body":{"kind":"gameStream","app":"steam"}}]'
           opad-ctl go gaming
           opad-ctl route list
           ```

        6. **Programmatic Apple PencilKit Sketchpad (`pencil draw`) & Silent Background Workspaces:**
           Open tiles silently on another workspace (`--workspace N`, never switching the user's active workspace or stealing focus!), inspect that workspace's tile IDs & frames via `what --tiles --workspace N`, and draw real PencilKit vector strokes onto a single Sketchpad (`--id`) or **spanning seamlessly across every Sketchpad on a workspace** (`--workspace N --normalized`, Liang-Barsky clipped cleanly across tile borders):
           ```bash
           # NEVER call `opad-ctl workspace N` just to clear, open, or draw on a background workspace!
           # CLI form (clear silently, open silently on Workspace 2, inspect frames, draw, notify with jump):
           opad-ctl close --workspace 2
           opad-ctl open pencil --workspace 2
           opad-ctl what --tiles --workspace 2
           opad-ctl pencil draw --workspace 2 --normalized --clear \
             --json '{"strokes":[{"color":"#7aa2f7","width":8,"tool":"pen","points":[[0.2,0.2],[0.8,0.8]]}]}'
           opad-ctl notify "Done" "Ready on Workspace 2" --app Codex --workspace 2

           # Direct loopback HTTP form (works immediately on any installed image, zero redownload):
           curl -sS -X POST "${OPAD_URL:-http://10.0.2.2:8491}/v1/tile/close" \
             -H 'Content-Type: application/json' -d '{"workspace":2}'
           curl -sS -X POST "${OPAD_URL:-http://10.0.2.2:8491}/v1/open" \
             -H 'Content-Type: application/json' -d '{"kind":"pencil","workspace":2}'
           curl -sS "${OPAD_URL:-http://10.0.2.2:8491}/v1/what?tiles=1&workspace=2"
           curl -sS -X POST "${OPAD_URL:-http://10.0.2.2:8491}/v1/pencil/draw" \
             -H 'Content-Type: application/json' \
             -d '{"workspace":2,"clear":true,"normalized":true,"strokes":[{"color":"#7aa2f7","width":8,"tool":"pen","points":[[0.2,0.2],[0.8,0.8]]}]}'
           curl -sS -X POST "${OPAD_URL:-http://10.0.2.2:8491}/v1/notify" \
             -H 'Content-Type: application/json' \
             -d '{"summary":"Done","body":"Ready on Workspace 2","app":"Codex","workspace":2}'
           # Inspect rendered Workspace 2 snapshot (including Sketchpad strokes) without switching workspaces:
           curl -sS "${OPAD_URL:-http://10.0.2.2:8491}/v1/screen?workspace=2" -o /tmp/ws2.png
           ```
           **Sketchpad Art Tips:**
           - **Preserve aspect ratio:** The workspace is landscape (~`1.48:1`, e.g. `1369×924` — read exact bounds from `/v1/what?tiles=1&workspace=N`). Map SVG `(x, y)` with ONE uniform scale (`scale = min(W*0.86/svgW, H*0.80/svgH)`) centered on `(cx, cy)` so wide wordmarks never stretch vertically!
           - **Crisp vector widths:** Use `width: 4..10` for outlines/lettering and `12..18` max for bold accents (`pen` / `monoline` crisp uniform ink — never 40–64 pt blobs). Trace clean outer contours or centerlines rather than thick overlapping scanlines.
           - **Verify visually offscreen:** Use `GET /v1/screen?workspace=N` (or `opad-ctl screenshot --workspace N -o ws.png`) to inspect the full tiled Sketchpad composite without ever disturbing the user's active workspace.


        ## Local Web / Landing Page Preview (`/sites/`)
        - Write HTML/CSS/JS prototypes into `~/ipad/Sites/<name>/index.html` (OPad `Documents/Sites/<name>/index.html`).
        - Open live preview in a tiled OPad Browser: `opad-ctl open web --url http://127.0.0.1:8491/sites/<name>/` (or `POST /v1/open {"kind":"web","address":"http://127.0.0.1:8491/sites/<name>/"}`).
        - Visually inspect with `opad-ctl screenshot` and reload after edits with `opad-ctl web reload` (served loopback-only with `Cache-Control: no-store`).

        ## Endpoint Setup

        ```bash
        opad-ctl config set --host http://<ipad-ip>:8491 --token <bearer-token>
        opad-ctl config show
        ```
        Or pass `--host` / `$OPAD_URL` and `--token` / `$OPAD_TOKEN`. Inside OPad On-Device Linux, `OPAD_URL` is preconfigured to `http://10.0.2.2:8491`; outside the VM, `opad-ctl` defaults to `http://127.0.0.1:8491`.

        ## Safety Boundaries (Enforced Server-Side)
        - Control API never reads or writes lock PINs, SSH private keys, passwords, cookies, clipboard contents (`fingerprint` reads only `pasteboardChangeCount`), or private/incognito window contents.
        - Private and incognito tiles are refused (`403`) on `web elements` / `returnElements` and strictly excluded from `--som` overlays and `X-OPad-Refs`.
        - `web elements` never reads `input[type=password]` values.
        - All `/v1/bg/*` and read endpoints are strictly passive: they never wake the screensaver or disturb the user's live seat.
        """# + "\n"
    }

    /// Renders `/etc/profile.d/opad-skills.sh` (100% POSIX `/bin/sh`) which links `opad-use` into `/root/.codex/skills/`
    /// and auto-symlinks any user-dropped `~/ipad/Skills/<name>/SKILL.md` folders into `~/.agents/skills/` & `~/.codex/skills/`.
    static func renderSkillsSyncProfile() -> String {
        #"""
        # OPad On-Device Linux — Codex Agent Skills discovery (~/.agents/skills, ~/.codex/skills, ~/ipad/Skills)
        _opad_sync_skills() {
          local _agents_dir="${OPAD_AGENTS_SKILLS_DIR:-/root/.agents/skills}"
          local _codex_dir="${OPAD_CODEX_SKILLS_DIR:-/root/.codex/skills}"
          local _ws_skills="${OPAD_WORKSPACE_SKILLS_DIR:-/workspace/Skills}"

          mkdir -p "$_agents_dir" "$_codex_dir" 2>/dev/null || true

          # 1. Link built-in opad-use skill into ~/.codex/skills/opad-use
          if [ -f "$_agents_dir/opad-use/SKILL.md" ]; then
            if [ -L "$_codex_dir/opad-use" ] || [ ! -e "$_codex_dir/opad-use" ]; then
              ln -sfn "$_agents_dir/opad-use" "$_codex_dir/opad-use" 2>/dev/null || true
            fi
          fi

          # 2. Prune stale symlinks that previously pointed into $_ws_skills
          local _link _target
          for _link in "$_agents_dir"/* "$_codex_dir"/*; do
            [ -L "$_link" ] || continue
            _target="$(readlink "$_link" 2>/dev/null || true)"
            case "$_target" in
              "$_ws_skills"/*)
                if [ ! -f "$_target/SKILL.md" ]; then
                  rm -f "$_link" 2>/dev/null || true
                fi
                ;;
            esac
          done

          # 3. Auto-link user-dropped ~/ipad/Skills/<name>/SKILL.md folders
          if [ -d "$_ws_skills" ]; then
            local _skill_md _dir _name
            for _skill_md in "$_ws_skills"/*/SKILL.md; do
              [ -f "$_skill_md" ] || continue
              _dir="${_skill_md%/SKILL.md}"
              _name="${_dir##*/}"
              case "$_name" in
                ""|.|..|opad-use|*/*) continue ;;
              esac
              if [ -L "$_agents_dir/$_name" ] || [ ! -e "$_agents_dir/$_name" ]; then
                ln -sfn "$_dir" "$_agents_dir/$_name" 2>/dev/null || true
              fi
              if [ -L "$_codex_dir/$_name" ] || [ ! -e "$_codex_dir/$_name" ]; then
                ln -sfn "$_dir" "$_codex_dir/$_name" 2>/dev/null || true
              fi
            done
          fi
        }

        _opad_sync_skills
        """# + "\n"
    }

    /// Renders `/etc/profile.d/opad-codex.sh` which:
    /// 1. Transparently rewrites bare `codex login` to `codex login --device-auth` (so OAuth works without a local browser).
    /// 2. Transparently passes `--no-daemon` for interactive Codex invocations (`codex`, `codex "prompt"`, `codex resume`,
    ///    `codex fork`, flag-first interactive calls) unless `--no-daemon`/`--daemon`/`-h`/`--help`/`-V`/`--version` or a
    ///    non-daemon subcommand is passed, avoiding the standalone-binary background-server error.
    /// 3. When `codex-code-mode-host` is not installed alongside standalone `codex`, generates and passes a cached
    ///    direct-tools model catalog (`models-direct.json`, clearing `"tool_mode": "code_mode_only"`) +
    ///    `features.remote_models=false` so GPT-5.6 / GPT-6.x models advertise and execute `exec_command` directly via
    ///    `/bin/bash` with zero Code Mode warnings and without clobbering user `config.toml`.
    static func renderCodexShellProfile() -> String {
        #"""
        # OPad On-Device Linux — native 120 Hz Codex TUI handoff, device-auth, --no-daemon & direct-tools helper
        _opad_ensure_codex_catalog() {
          local _bin="${OPAD_CODEX_BIN:-/usr/local/bin/codex}"
          local _home="${CODEX_HOME:-/root/.codex}"
          local _cache="$_home/models_cache.json"
          local _cat="$_home/models-direct.json"
          local _auth="$_home/auth.json"
          local _stamp="$_home/.models_sync_attempt"
          if [ -x "${OPAD_CODEX_HOST_BIN:-/usr/local/bin/codex-code-mode-host}" ] || [ ! -x "$_bin" ]; then
            return 1
          fi
          local _need_py=0
          if [ ! -s "$_cat" ] || [ "$_bin" -nt "$_cat" ]; then
            _need_py=1
          elif [ -s "$_cache" ] && [ "$_cache" -nt "$_cat" ]; then
            _need_py=1
          elif ! grep -q '"gpt-6.3-astra"' "$_cat" 2>/dev/null || grep -qE '"use_responses_lite"[[:space:]]*:[[:space:]]*true' "$_cat" 2>/dev/null; then
            _need_py=1
          elif [ -s "$_auth" ]; then
            if [ ! -s "$_cache" ]; then
              if [ ! -f "$_stamp" ] || [ "$_auth" -nt "$_stamp" ] || [ -n "$(find "$_stamp" -mmin +14 2>/dev/null)" ]; then
                _need_py=1
              fi
            elif [ -n "$(find "$_cache" -mmin +14 2>/dev/null)" ]; then
              if [ ! -f "$_stamp" ] || [ "$_auth" -nt "$_stamp" ] || [ -n "$(find "$_stamp" -mmin +14 2>/dev/null)" ]; then
                _need_py=1
              fi
            fi
          fi
          if [ "$_need_py" -eq 1 ]; then
            mkdir -p "$_home" 2>/dev/null || true
            python3 -c '
        import copy, json, os, re, subprocess, sys, time, urllib.request

        bin_path, cache_path, out_path, auth_path, stamp_path = sys.argv[1:6]
        now = time.time()

        def is_fresh(path, ttl):
            return os.path.isfile(path) and (now - os.path.getmtime(path)) < ttl

        auth_exists = os.path.isfile(auth_path) and os.path.getsize(auth_path) > 0
        cache_stale = (not os.path.isfile(cache_path)) or os.path.getsize(cache_path) == 0 or (not is_fresh(cache_path, 900))
        stamp_recent = is_fresh(stamp_path, 900) and ((not auth_exists) or os.path.getmtime(stamp_path) >= os.path.getmtime(auth_path))

        if auth_exists and cache_stale and not stamp_recent:
            try:
                with open(stamp_path, "w", encoding="utf-8") as sf:
                    sf.write(str(int(now)))
            except Exception:
                pass
            try:
                with open(auth_path, "r", encoding="utf-8") as af:
                    auth = json.load(af)
                tokens = auth.get("tokens") if isinstance(auth, dict) else None
                access_token = tokens.get("access_token") if isinstance(tokens, dict) else None
                account_id = tokens.get("account_id") if isinstance(tokens, dict) else None
                if isinstance(access_token, str) and access_token.strip():
                    ver = "0.177.1"
                    try:
                        vout = subprocess.check_output([bin_path, "--version"], text=True, stderr=subprocess.DEVNULL, timeout=3)
                        m = re.search(r"(\d+\.\d+\.\d+)", vout)
                        if m:
                            ver = m.group(1)
                    except Exception:
                        pass
                    url = os.environ.get("OPAD_CODEX_MODELS_URL") or ("https://chatgpt.com/backend-api/codex/models?client_version=" + ver)
                    hdrs = {
                        "Authorization": "Bearer " + access_token.strip(),
                        "User-Agent": "codex_cli_rs/" + ver,
                        "Accept": "application/json",
                    }
                    if isinstance(account_id, str) and account_id.strip():
                        hdrs["ChatGPT-Account-Id"] = account_id.strip()
                    req = urllib.request.Request(url, headers=hdrs, method="GET")
                    with urllib.request.urlopen(req, timeout=4) as resp:
                        raw = resp.read().decode("utf-8", errors="replace")
                    remote = json.loads(raw)
                    if isinstance(remote, dict) and isinstance(remote.get("models"), list) and len(remote["models"]) > 0:
                        ctmp = cache_path + ".opad.tmp"
                        with open(ctmp, "w", encoding="utf-8") as cf:
                            json.dump(remote, cf, separators=(",", ":"))
                        os.replace(ctmp, cache_path)
            except Exception:
                pass

        needs_rebuild = (not os.path.isfile(out_path)) or os.path.getsize(out_path) == 0
        if not needs_rebuild:
            try:
                out_mtime = os.path.getmtime(out_path)
                if os.path.getmtime(bin_path) > out_mtime:
                    needs_rebuild = True
                elif os.path.isfile(cache_path) and os.path.getsize(cache_path) > 0 and os.path.getmtime(cache_path) > out_mtime:
                    needs_rebuild = True
                else:
                    existing = json.load(open(out_path, "r", encoding="utf-8"))
                    mods = existing.get("models") if isinstance(existing, dict) else None
                    if not isinstance(mods, list) or not any(isinstance(m, dict) and m.get("slug") == "gpt-6.3-astra" for m in mods) or any(isinstance(m, dict) and m.get("use_responses_lite") for m in mods):
                        needs_rebuild = True
            except Exception:
                needs_rebuild = True

        if not needs_rebuild:
            sys.exit(0)

        data = None
        if os.path.isfile(cache_path) and os.path.getsize(cache_path) > 0:
            try:
                cand = json.load(open(cache_path, "r", encoding="utf-8"))
                if isinstance(cand, dict) and isinstance(cand.get("models"), list) and len(cand["models"]) > 0:
                    data = cand
            except Exception:
                data = None
        if data is None:
            raw = subprocess.check_output([bin_path, "debug", "models"], text=True, stderr=subprocess.DEVNULL)
            idx = raw.find("{")
            if idx < 0:
                sys.exit(1)
            data = json.loads(raw[idx:])

        models = data.get("models")
        if not isinstance(models, list):
            sys.exit(1)

        for m in models:
            if isinstance(m, dict):
                m.pop("tool_mode", None)
                m["use_responses_lite"] = False

        has_63 = any(isinstance(m, dict) and m.get("slug") == "gpt-6.3-astra" for m in models)
        if not has_63:
            base = next((m for m in models if isinstance(m, dict) and m.get("slug") == "gpt-6.2-astra"), None)
            if base is not None:
                m63 = copy.deepcopy(base)
                m63["slug"] = "gpt-6.3-astra"
                m63["display_name"] = "GPT-6.3-Astra"
                m63["description"] = "Our most capable and intuitive model."
                m63["priority"] = 0
                m63["visibility"] = "list"
                m63["minimal_client_version"] = "0.177.0"
                m63["default_reasoning_level"] = "low"
                m63.pop("tool_mode", None)
                m63["use_responses_lite"] = False
                levels = m63.get("supported_reasoning_levels")
                if not isinstance(levels, list):
                    levels = []
                if not any((isinstance(lv, dict) and lv.get("effort") == "persistent") or lv == "persistent" for lv in levels):
                    levels.append({"effort": "persistent", "description": "Keep working on long-running tasks"})
                m63["supported_reasoning_levels"] = levels
                models.insert(0, m63)

        tmp = out_path + ".opad.tmp"
        with open(tmp, "w", encoding="utf-8") as f:
            json.dump(data, f, separators=(",", ":"))
        os.replace(tmp, out_path)
        ' "$_bin" "$_cache" "$_cat" "$_auth" "$_stamp" 2>/dev/null || return 1
          fi
          [ -s "$_cat" ]
        }

        _opad_codex_inline() {
          local _req_cd="${1:-}"
          local _req_prompt="${2:-}"
          local _req_model="${3:-}"
          local _req_resume="${4:-0}"
          local _cwd
          if [ -n "$_req_cd" ]; then
            _cwd="$(cd "$_req_cd" 2>/dev/null && pwd || printf '%s' "$_req_cd")"
          else
            _cwd="$(pwd)"
          fi
          local _b64=""
          if command -v python3 >/dev/null 2>&1; then
            _b64="$(python3 -c '
        import base64, json, sys
        payload = {
            "action": "open",
            "cwd": sys.argv[1],
            "prompt": sys.argv[2],
            "model": sys.argv[3],
            "resume": sys.argv[4] == "1",
        }
        raw = json.dumps(payload, separators=(",", ":")).encode("utf-8")
        sys.stdout.write(base64.b64encode(raw).decode("ascii"))
        ' "$_cwd" "$_req_prompt" "$_req_model" "$_req_resume" 2>/dev/null || true)"
          fi
          if [ -z "$_b64" ]; then
            local _esc_cwd _esc_prompt _esc_model _res_bool
            _esc_cwd="$(printf '%s' "$_cwd" | sed 's/\\/\\\\/g; s/"/\\"/g')"
            _esc_prompt="$(printf '%s' "$_req_prompt" | sed 's/\\/\\\\/g; s/"/\\"/g')"
            _esc_model="$(printf '%s' "$_req_model" | sed 's/\\/\\\\/g; s/"/\\"/g')"
            [ "$_req_resume" = "1" ] && _res_bool="true" || _res_bool="false"
            _b64="$(printf '{"action":"open","cwd":"%s","prompt":"%s","model":"%s","resume":%s}' "$_esc_cwd" "$_esc_prompt" "$_esc_model" "$_res_bool" | base64 | tr -d '\r\n')"
          fi
          [ -n "$_b64" ] || return 1
          local _stty_saved=""
          if [ -t 0 ]; then
            _stty_saved="$(stty -g 2>/dev/null || true)"
            stty -echo 2>/dev/null || true
          fi
          printf '\033]1337;OPadCodex=%s\007' "$_b64"
          local _opad_codex_done=""
          IFS= read -r _opad_codex_done || true
          if [ -t 0 ]; then
            if [ -n "$_stty_saved" ]; then
              stty "$_stty_saved" 2>/dev/null || stty echo 2>/dev/null || true
            else
              stty echo 2>/dev/null || true
            fi
          fi
          return 0
        }

        codex() {
          if [ "${1:-}" = "login" ]; then
            shift
            local _needs_device_auth=1
            local _arg
            for _arg in "$@"; do
              case "$_arg" in
                --device-auth|--with-api-key|-h|--help)
                  _needs_device_auth=0
                  ;;
              esac
            done
            if [ "$_needs_device_auth" -eq 1 ]; then
              printf '\033[36mOPad:\033[0m using device auth — open the verification URL below in an OPad browser tile.\n' >&2
              command codex login --device-auth "$@"
              return $?
            fi
            command codex login "$@"
            return $?
          fi

          local _needs_no_daemon=1
          local _needs_direct_catalog=1
          local _force_tui=0
          local _force_inline=0
          local _is_help_or_version=0
          local _subcmd=""
          local _inline_model=""
          local _inline_cd=""
          local _inline_prompt=""
          local _inline_resume=0
          local _expect_val=""
          local _after_dd=0
          local _arg
          for _arg in "$@"; do
            if [ -n "$_expect_val" ]; then
              case "$_expect_val" in
                model) _inline_model="$_arg" ;;
                cd) _inline_cd="$_arg" ;;
                other)
                  case "$_arg" in
                    *model_catalog_json*) _needs_direct_catalog=0 ;;
                  esac
                  ;;
              esac
              _expect_val=""
              continue
            fi
            if [ "$_after_dd" -eq 1 ]; then
              if [ -z "$_inline_prompt" ]; then
                _inline_prompt="$_arg"
              else
                _inline_prompt="$_inline_prompt $_arg"
              fi
              continue
            fi
            case "$_arg" in
              --)
                _after_dd=1
                ;;
              --tui)
                _force_tui=1
                ;;
              --inline)
                _force_inline=1
                ;;
              -h|--help|-V|--version)
                _needs_no_daemon=0
                _needs_direct_catalog=0
                _is_help_or_version=1
                break
                ;;
              --no-daemon|--daemon)
                _needs_no_daemon=0
                ;;
              -m|--model)
                _expect_val="model"
                ;;
              -m=*|--model=*)
                _inline_model="${_arg#*=}"
                ;;
              -C|--cd)
                _expect_val="cd"
                ;;
              -c|--config|-s|--sandbox|-a|--ask-for-approval|-p|--profile|-i|--image|--enable|--disable|--add-dir)
                _expect_val="other"
                ;;
              *model_catalog_json*)
                _needs_direct_catalog=0
                ;;
              -*)
                ;;
              *)
                if [ -z "$_subcmd" ]; then
                  _subcmd="$_arg"
                else
                  if [ -z "$_inline_prompt" ]; then
                    _inline_prompt="$_arg"
                  else
                    _inline_prompt="$_inline_prompt $_arg"
                  fi
                fi
                ;;
            esac
          done

          local _is_interactive=0
          case "$_subcmd" in
            ""|resume|fork)
              _is_interactive=1
              if [ "$_subcmd" = "resume" ]; then
                _inline_resume=1
              fi
              ;;
            exec|e|review)
              _needs_no_daemon=0
              ;;
            logout|mcp|mcp-server|app-server|completion|sandbox|debug|apply|a|cloud|features|help|agents|plugin|remote-control|update|doctor|queue|archive|delete|migrate-rollouts|migrate-nfs-db|unarchive|exec-server)
              _needs_no_daemon=0
              _needs_direct_catalog=0
              ;;
            *)
              _is_interactive=1
              if [ -z "$_inline_prompt" ]; then
                _inline_prompt="$_subcmd"
              else
                _inline_prompt="$_subcmd $_inline_prompt"
              fi
              ;;
          esac

          if [ "$_is_interactive" -eq 1 ] && [ "$_force_tui" -eq 0 ] && [ "$_is_help_or_version" -eq 0 ] && { [ "$_force_inline" -eq 1 ] || [ "${OPAD_NATIVE_CODEX:-1}" = "1" ]; }; then
            if [ "${OPAD_NATIVE_CODEX_FORCE_TTY:-0}" = "1" ] || { [ -t 0 ] && [ -t 1 ]; }; then
              _opad_codex_inline "$_inline_cd" "$_inline_prompt" "$_inline_model" "$_inline_resume"
              return $?
            fi
          fi

          if [ "$_force_tui" -eq 1 ] || [ "$_force_inline" -eq 1 ]; then
            local _i=0
            local _n=$#
            local _keep_all=0
            while [ "$_i" -lt "$_n" ]; do
              _arg="$1"
              shift
              _i=$((_i + 1))
              if [ "$_keep_all" -eq 0 ] && [ "$_arg" = "--" ]; then
                _keep_all=1
                set -- "$@" "$_arg"
              elif [ "$_keep_all" -eq 0 ] && { [ "$_arg" = "--tui" ] || [ "$_arg" = "--inline" ]; }; then
                continue
              else
                set -- "$@" "$_arg"
              fi
            done
          fi

          local _cat="${CODEX_HOME:-/root/.codex}/models-direct.json"
          if [ "$_needs_direct_catalog" -eq 1 ] && _opad_ensure_codex_catalog; then
            if [ -z "$_inline_model" ]; then
              set -- -m gpt-6-astra "$@"
            fi
            if [ "$_needs_no_daemon" -eq 1 ]; then
              command codex -c "model_catalog_json=\"$_cat\"" -c "features.remote_models=false" --no-daemon "$@"
              return $?
            fi
            command codex -c "model_catalog_json=\"$_cat\"" -c "features.remote_models=false" "$@"
            return $?
          fi
          if [ "$_needs_no_daemon" -eq 1 ]; then
            command codex --no-daemon "$@"
            return $?
          fi
          command codex "$@"
        }
        """#
    }

    /// Renders `/etc/profile.d/opad-prompt.sh` matching Omarchy 4.6's native Starship prompt (`~ ❯ `):
    /// bold cyan 2-segment truncated path (`~`, `…/parent/dir`), optional fast italic cyan git branch,
    /// bold cyan `❯` (exit 0) or `✗` (non-zero), leading newline only on subsequent prompts, and OSC 2 title sync.
    static func renderOmarchyPromptProfile() -> String {
        #"""
        # Omarchy 4.6 terminal prompt (~ ❯ )
        case "$-" in
          *i*) ;;
          *) return 0 2>/dev/null || true ;;
        esac

        _opad_prompt_cmd() {
          local _ec=$?
          if [ "${_OPAD_PROMPT_SEEN:-0}" -eq 1 ]; then
            printf '\n'
          else
            _OPAD_PROMPT_SEEN=1
          fi

          local _dir="$PWD"
          if [ "$_dir" = "$HOME" ]; then
            _dir="~"
          elif [ "${_dir#"$HOME/"}" != "$_dir" ]; then
            _dir="~/${_dir#"$HOME/"}"
          fi
          if [ "$_dir" != "/" ] && [ "$_dir" != "~" ]; then
            local _trimmed="${_dir#/}"
            local _old_ifs="$IFS"
            IFS='/'
            set -f
            set -- $_trimmed
            set +f
            IFS="$_old_ifs"
            if [ "$#" -gt 2 ]; then
              shift $(($# - 2))
              _dir="…/$1/$2"
            fi
          fi

          local _branch=""
          local _g="$PWD"
          while [ -n "$_g" ]; do
            if [ -e "$_g/.git" ]; then
              _branch="$(git symbolic-ref --short HEAD 2>/dev/null || git rev-parse --short HEAD 2>/dev/null)"
              break
            fi
            [ "$_g" = "/" ] && break
            _g="${_g%/*}"
            [ -z "$_g" ] && _g="/"
          done

          _OPAD_DIR="$_dir"
          _OPAD_GIT="$_branch"
          if [ "$_ec" -eq 0 ]; then
            _OPAD_SYM="❯"
          else
            _OPAD_SYM="✗"
          fi

          if [ -n "$_OPAD_GIT" ]; then
            PS1='\[\e[1;36m\]${_OPAD_DIR}\[\e[0m\] \[\e[3;36m\]${_OPAD_GIT}\[\e[0m\] \[\e[1;36m\]${_OPAD_SYM}\[\e[0m\] '
          else
            PS1='\[\e[1;36m\]${_OPAD_DIR}\[\e[0m\] \[\e[1;36m\]${_OPAD_SYM}\[\e[0m\] '
          fi

          printf '\033]2;%s\007' "$_OPAD_DIR"
        }

        PROMPT_COMMAND=_opad_prompt_cmd
        PS1='\[\e[1;36m\]~\[\e[0m\] \[\e[1;36m\]❯\[\e[0m\] '
        """#
    }

    /// Compact pure-stdlib Python 3 multi-PTY mux daemon injected cleanly into `/tmp/.opad-pty-mux.py` on boot.
    /// Supports unlimited independent bash PTYs on 1 running TinyEMU VM with zero extra VM RAM.
    static let ptyMuxDaemonScript: String = #"""
import errno, fcntl, json, os, pty, select, signal, socket, struct, subprocess, sys, termios, threading, time

HDR = struct.Struct(">BII")
T_AUTH, T_OPEN, T_DATA, T_RESIZE, T_CLOSE, T_EXIT, T_SYNC_FILE, T_SYNC_SSH, T_SYNC_MANAGED, T_EXEC_PIPE, T_STDERR = 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11
SSH_BEGIN = "# BEGIN OPAD MANAGED HOSTS"
SSH_END = "# END OPAD MANAGED HOSTS"

def set_winsz(fd, cols, rows):
    try:
        fcntl.ioctl(fd, termios.TIOCSWINSZ, struct.pack("HHHH", max(1, rows), max(1, cols), 0, 0))
    except OSError:
        pass

def send_all(sock, data):
    view = memoryview(data)
    off = 0
    while off < len(view):
        try:
            n = sock.send(view[off:])
            if n <= 0:
                raise OSError("eof")
            off += n
        except BlockingIOError:
            select.select([], [sock], [], 1.0)

def send_frame(sock, typ, sid, payload=b""):
    send_all(sock, HDR.pack(typ, sid, len(payload)) + payload)

def ensure_profile_sources(path):
    line = f"[ -r {path} ] && . {path}\n"
    seen = set()
    for target in ("/root/.profile", "/root/.bashrc"):
        try:
            rp = os.path.realpath(target)
            if rp in seen:
                continue
            seen.add(rp)
            cur = open(target, "r", encoding="utf-8").read() if os.path.exists(target) else ""
            if path not in cur:
                with open(target, "a", encoding="utf-8") as f:
                    if cur and not cur.endswith("\n"):
                        f.write("\n")
                    f.write(line)
        except OSError:
            pass

def sync_file(payload):
    if len(payload) < 4:
        return
    plen, mode = struct.unpack(">HH", payload[:4])
    if len(payload) < 4 + plen:
        return
    path = payload[4:4+plen].decode("utf-8", "ignore")
    content = payload[4+plen:]
    if not path.startswith("/"):
        return
    parent = os.path.dirname(path)
    if parent:
        os.makedirs(parent, exist_ok=True)
    tmp = f"{path}.opad.tmp"
    with open(tmp, "wb") as f:
        f.write(content)
    os.chmod(tmp, mode)
    os.replace(tmp, path)
    if path.startswith("/etc/profile.d/") and path.endswith(".sh"):
        ensure_profile_sources(path)

def write_managed_block(path, mode, begin_marker, end_marker, block):
    stanza = block.strip("\n")
    parent = os.path.dirname(path)
    if parent:
        os.makedirs(parent, exist_ok=True)
        if parent == "/root/.ssh":
            os.chmod(parent, 0o700)
    existing = open(path, "r", encoding="utf-8").read() if os.path.exists(path) else ""
    i0 = existing.find(begin_marker)
    i1 = existing.find(end_marker, i0 + len(begin_marker)) if i0 >= 0 else -1
    if i0 >= 0 and i1 >= 0:
        merged = existing[:i0] + stanza + existing[i1 + len(end_marker):]
        if not merged.endswith("\n"):
            merged += "\n"
    elif existing.strip():
        merged = existing.rstrip() + "\n\n" + stanza + "\n"
    else:
        merged = stanza + "\n"
    tmp = path + ".opad.tmp"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(merged)
    os.chmod(tmp, mode)
    os.replace(tmp, path)

def sync_managed_ssh(payload):
    write_managed_block("/root/.ssh/config", 0o600, SSH_BEGIN, SSH_END, payload.decode("utf-8", "ignore"))

def sync_managed_file(payload):
    if len(payload) < 8:
        return
    plen, mode, blen, elen = struct.unpack(">HHHH", payload[:8])
    off = 8
    if len(payload) < off + plen + blen + elen:
        return
    path = payload[off:off+plen].decode("utf-8", "ignore"); off += plen
    begin_m = payload[off:off+blen].decode("utf-8", "ignore"); off += blen
    end_m = payload[off:off+elen].decode("utf-8", "ignore"); off += elen
    block = payload[off:].decode("utf-8", "ignore")
    if not path.startswith("/") or not begin_m or not end_m:
        return
    write_managed_block(path, mode, begin_m, end_m, block)

def prewarm_codex_direct_catalog():
    try:
        if os.path.isfile("/etc/profile.d/opad-codex.sh"):
            subprocess.run(
                ["/bin/sh", "-c", ". /etc/profile.d/opad-codex.sh && _opad_ensure_codex_catalog"],
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                timeout=20,
            )
            return
    except Exception:
        pass

def main():
    host, port, token = sys.argv[1], int(sys.argv[2]), sys.argv[3].encode("ascii")
    sock = None
    for _ in range(100):
        try:
            s = socket.create_connection((host, port), timeout=2.0)
            s.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
            sock = s
            break
        except OSError:
            time.sleep(0.05)
    if sock is None:
        sys.exit(1)

    send_frame(sock, T_AUTH, 0, token)
    sock.setblocking(False)
    threading.Thread(target=prewarm_codex_direct_catalog, daemon=True).start()

    sessions = {}      # sid -> [master_fd, pid]
    pipes = {}         # sid -> {"proc": Popen, "out_fd": int|None, "err_fd": int|None}
    reaped = {}        # pid -> exit_code captured by waitpid(-1)
    fd_to_sid = {}     # fd -> (kind, sid) where kind in ("pty", "out", "err")
    rx = bytearray()

    def close_pipe(sid, notify_exit=False, terminate=False):
        info = pipes.pop(sid, None)
        if not info:
            return
        proc = info["proc"]
        for key in ("out_fd", "err_fd"):
            fd = info.get(key)
            if fd is not None:
                fd_to_sid.pop(fd, None)
                try:
                    os.close(fd)
                except OSError:
                    pass
                info[key] = None
        if terminate and proc.poll() is None:
            try:
                os.killpg(proc.pid, signal.SIGTERM)
            except OSError:
                try:
                    proc.terminate()
                except OSError:
                    pass
        code = reaped.pop(proc.pid, None)
        if code is None:
            code = proc.poll()
        if code is None:
            try:
                code = proc.wait(timeout=0.3)
            except Exception:
                code = reaped.pop(proc.pid, None)
                if code is None:
                    try:
                        os.killpg(proc.pid, signal.SIGKILL)
                    except OSError:
                        pass
                    code = proc.poll()
                    if code is None:
                        code = -15
        if notify_exit:
            try:
                send_frame(sock, T_EXIT, sid, struct.pack(">i", int(code)))
            except OSError:
                pass

    def close_sid(sid, notify_exit=False):
        if sid in pipes:
            close_pipe(sid, notify_exit=notify_exit, terminate=not notify_exit)
            return
        info = sessions.pop(sid, None)
        if not info:
            return
        fd, pid = info
        fd_to_sid.pop(fd, None)
        try:
            os.close(fd)
        except OSError:
            pass
        code = 0
        try:
            if not notify_exit:
                os.killpg(pid, signal.SIGHUP)
        except OSError:
            pass
        try:
            wpid, status = os.waitpid(pid, os.WNOHANG)
            if wpid == pid:
                code = os.waitstatus_to_exitcode(status)
        except OSError:
            pass
        if notify_exit:
            try:
                send_frame(sock, T_EXIT, sid, struct.pack(">i", code))
            except OSError:
                pass

    def open_sid(sid, cols, rows):
        if sid in sessions:
            close_sid(sid, notify_exit=False)
        pid, mfd = pty.fork()
        if pid == 0:
            os.environ["HOME"] = "/root"
            os.environ["USER"] = "root"
            os.environ["SHELL"] = "/bin/bash" if os.path.exists("/bin/bash") else "/bin/sh"
            os.environ["TERM"] = "xterm-256color"
            os.environ["COLORTERM"] = "truecolor"
            os.environ["CODEX_HOME"] = "/root/.codex"
            os.environ["SSL_CERT_FILE"] = "/etc/ssl/certs/ca-certificates.crt"
            os.environ["OPAD_URL"] = "http://10.0.2.2:8491"
            os.environ["OPAD_BANNER_SHOWN"] = "1"
            os.environ["PATH"] = "/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
            set_winsz(0, cols, rows)
            try:
                os.chdir("/root")
            except OSError:
                pass
            shell = "/bin/bash" if os.path.exists("/bin/bash") else "/bin/sh"
            os.execv(shell, [shell, "-l"])
            os._exit(127)
        set_winsz(mfd, cols, rows)
        fl = fcntl.fcntl(mfd, fcntl.F_GETFL)
        fcntl.fcntl(mfd, fcntl.F_SETFL, fl | os.O_NONBLOCK)
        sessions[sid] = [mfd, pid]
        fd_to_sid[mfd] = ("pty", sid)

    def exec_pipe(sid, payload):
        if sid in sessions or sid in pipes:
            close_sid(sid, notify_exit=False)
        if len(payload) < 2:
            send_frame(sock, T_EXIT, sid, struct.pack(">i", 2))
            return
        clen = struct.unpack(">H", payload[:2])[0]
        if len(payload) < 2 + clen:
            send_frame(sock, T_EXIT, sid, struct.pack(">i", 2))
            return
        cwd = payload[2:2+clen].decode("utf-8", "ignore").strip() or "/root"
        cmd = payload[2+clen:].decode("utf-8", "ignore")
        if not os.path.isdir(cwd):
            cwd = "/root"
        env = dict(os.environ)
        env["HOME"] = "/root"
        env["USER"] = "root"
        env["SHELL"] = "/bin/bash" if os.path.exists("/bin/bash") else "/bin/sh"
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        env["CODEX_HOME"] = "/root/.codex"
        env["SSL_CERT_FILE"] = "/etc/ssl/certs/ca-certificates.crt"
        env["OPAD_URL"] = "http://10.0.2.2:8491"
        env["OPAD_BANNER_SHOWN"] = "1"
        env["PATH"] = "/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        shell = "/bin/bash" if os.path.exists("/bin/bash") else "/bin/sh"
        try:
            proc = subprocess.Popen(
                [shell, "-c", cmd],
                cwd=cwd,
                env=env,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                start_new_session=True,
                close_fds=True,
            )
            out_fd = os.dup(proc.stdout.fileno())
            err_fd = os.dup(proc.stderr.fileno())
            proc.stdout.close()
            proc.stderr.close()
            for pfd in (out_fd, err_fd):
                fl = fcntl.fcntl(pfd, fcntl.F_GETFL)
                fcntl.fcntl(pfd, fcntl.F_SETFL, fl | os.O_NONBLOCK)
            pipes[sid] = {"proc": proc, "out_fd": out_fd, "err_fd": err_fd}
            fd_to_sid[out_fd] = ("out", sid)
            fd_to_sid[err_fd] = ("err", sid)
        except Exception as e:
            try:
                send_frame(sock, T_STDERR, sid, (str(e) + "\n").encode("utf-8", "ignore"))
                send_frame(sock, T_EXIT, sid, struct.pack(">i", 127))
            except OSError:
                pass

    while True:
        # Reap exited children while preserving exit codes for pipes
        while True:
            try:
                wpid, wstatus = os.waitpid(-1, os.WNOHANG)
                if wpid <= 0:
                    break
                reaped[wpid] = os.waitstatus_to_exitcode(wstatus)
                if len(reaped) > 256:
                    reaped.clear()
            except ChildProcessError:
                break

        rlist = [sock] + list(fd_to_sid.keys())
        try:
            r, _, _ = select.select(rlist, [], [], 0.25)
        except InterruptedError:
            continue
        except ValueError:
            continue

        if sock in r:
            try:
                chunk = sock.recv(65536)
            except BlockingIOError:
                chunk = None
            except OSError:
                break
            if chunk == b"":
                break
            if chunk:
                rx.extend(chunk)
                while len(rx) >= 9:
                    typ, sid, plen = HDR.unpack_from(rx, 0)
                    if len(rx) < 9 + plen:
                        break
                    payload = bytes(rx[9:9+plen])
                    del rx[:9+plen]
                    if typ == T_OPEN:
                        cols, rows = struct.unpack(">HH", payload[:4]) if len(payload) >= 4 else (80, 24)
                        open_sid(sid, cols, rows)
                    elif typ == T_DATA:
                        info = sessions.get(sid)
                        if info:
                            mfd = info[0]
                            off = 0
                            while off < len(payload):
                                try:
                                    n = os.write(mfd, payload[off:])
                                    if n <= 0:
                                        break
                                    off += n
                                except BlockingIOError:
                                    select.select([], [mfd], [], 0.1)
                                except OSError:
                                    close_sid(sid, notify_exit=True)
                                    break
                    elif typ == T_RESIZE:
                        info = sessions.get(sid)
                        if info and len(payload) >= 4:
                            cols, rows = struct.unpack(">HH", payload[:4])
                            set_winsz(info[0], cols, rows)
                            try:
                                os.killpg(info[1], signal.SIGWINCH)
                            except OSError:
                                pass
                    elif typ == T_CLOSE:
                        close_sid(sid, notify_exit=False)
                    elif typ == T_SYNC_FILE:
                        sync_file(payload)
                    elif typ == T_SYNC_SSH:
                        sync_managed_ssh(payload)
                    elif typ == T_SYNC_MANAGED:
                        sync_managed_file(payload)
                    elif typ == T_EXEC_PIPE:
                        exec_pipe(sid, payload)

        for fd in r:
            if fd is sock:
                continue
            entry = fd_to_sid.get(fd)
            if entry is None:
                continue
            kind, sid = entry
            try:
                out = os.read(fd, 16384)
                if not out:
                    if kind == "pty":
                        close_sid(sid, notify_exit=True)
                    else:
                        pinfo = pipes.get(sid)
                        if pinfo:
                            fd_to_sid.pop(fd, None)
                            try:
                                os.close(fd)
                            except OSError:
                                pass
                            if kind == "out":
                                pinfo["out_fd"] = None
                            else:
                                pinfo["err_fd"] = None
                            if pinfo["out_fd"] is None and pinfo["err_fd"] is None:
                                close_pipe(sid, notify_exit=True, terminate=False)
                else:
                    send_frame(sock, T_STDERR if kind == "err" else T_DATA, sid, out)
            except BlockingIOError:
                pass
            except OSError as e:
                if e.errno in (errno.EIO, errno.EBADF):
                    if kind == "pty":
                        close_sid(sid, notify_exit=True)
                    else:
                        pinfo = pipes.get(sid)
                        if pinfo:
                            fd_to_sid.pop(fd, None)
                            try:
                                os.close(fd)
                            except OSError:
                                pass
                            if kind == "out":
                                pinfo["out_fd"] = None
                            else:
                                pinfo["err_fd"] = None
                            if pinfo["out_fd"] is None and pinfo["err_fd"] is None:
                                close_pipe(sid, notify_exit=True, terminate=False)

    for sid in list(sessions.keys()) + list(pipes.keys()):
        close_sid(sid, notify_exit=False)
    try:
        sock.close()
    except OSError:
        pass

if __name__ == "__main__":
    main()
"""#

    /// One-line shell command sent quietly over `hvc0` once `opad-init` reaches bash,
    /// installing and launching `/tmp/.opad-pty-mux.py` cleanly on any Arch Linux RISC-V rootfs (no re-download needed).
    static let guestNativeMuxPath = "/usr/local/bin/opad-pty-mux"
    static let nativeMuxMarker = "__OPAD_MUX_C__"
    static let pythonFallbackMarker = "__NEED_PY_MUX__"

    /// Stage 1 (~150 bytes): never overflows Linux `hvc0`'s 4096-byte canonical line buffer.
    /// Launches static C `/usr/local/bin/opad-pty-mux` directly on v2 images and reports `__OPAD_MUX_C__`;
    /// on legacy v1 images without the C binary, emits `__NEED_PY_MUX__` so host sends Stage 2.
    static func bootstrapCommand(port: UInt16, token: String) -> String {
        // Use printf with split arguments so Linux hvc0's initial TTY echo of this command line
        // never matches `nativeMuxMarker` or `pythonFallbackMarker` prematurely.
        "stty -echo 2>/dev/null; if [ -x \(guestNativeMuxPath) ]; then printf '__OPAD_%s__\\n' 'MUX_C'; (\(guestNativeMuxPath) 10.0.2.2 \(port) \(token) >/tmp/.opad-pty-mux.log 2>&1 &); else printf '__NEED_%s__\\n' 'PY_MUX'; fi\n"
    }

    /// Stage 2 (legacy v1 fallback only): writes `/tmp/.opad-pty-mux.py` in safe <=1024-byte base64 lines
    /// so `hvc0` canonical line discipline never truncates the payload, then starts python3.
    static func pythonFallbackBootstrapCommand(port: UInt16, token: String) -> String {
        let b64 = Data(ptyMuxDaemonScript.utf8).base64EncodedString()
        var lines: [String] = []
        var idx = b64.startIndex
        while idx < b64.endIndex {
            let next = b64.index(idx, offsetBy: 768, limitedBy: b64.endIndex) ?? b64.endIndex
            lines.append(String(b64[idx..<next]))
            idx = next
        }
        let chunked = lines.joined(separator: "\n")
        return "base64 -d <<'__OPAD_PY_EOF__' > \(guestDaemonPath)\n\(chunked)\n__OPAD_PY_EOF__\nchmod 700 \(guestDaemonPath) && (python3 \(guestDaemonPath) 10.0.2.2 \(port) \(token) >/tmp/.opad-pty-mux.log 2>&1 &)\n"
    }
}
