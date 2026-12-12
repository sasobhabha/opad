import Foundation

/// Supported on-device iPadOS Linux companions reachable over localhost SSH (`127.0.0.1`).
/// Keeps OPad 100% MIT and lightweight while enabling always-on local Linux coding agents on 5G iPads.
enum LocalLinuxCompanion: String, CaseIterable, Identifiable, Equatable, Sendable {
    case kernarium
    case utm
    case ish
    case andarium

    static let panelName = "Local Linux"
    static let probePorts: [UInt16] = [2222, 8022, 2200, 22]

    var id: String { rawValue }

    var title: String {
        switch self {
        case .kernarium: return "Kernarium"
        case .utm:       return "UTM"
        case .ish:       return "iSH"
        case .andarium:  return "Andarium"
        }
    }

    var subtitle: String {
        switch self {
        case .kernarium: return "Linux 6.18 UML"
        case .utm:       return "QEMU / SLiRP VM"
        case .ish:       return "Arch Linux ARM (iSH-AoK)"
        case .andarium:  return "Termux / Userland"
        }
    }

    /// Loopback host OPad dials from iPadOS.
    var connectHost: String { "127.0.0.1" }

    /// Default SSH port exposed on `127.0.0.1`.
    var defaultPort: UInt16 {
        switch self {
        case .kernarium, .utm, .ish: return 2222
        case .andarium:              return 8022
        }
    }

    /// Host IP the guest uses to reach OPad's ephemeral pairing server (`:8492`).
    /// SLiRP guests use `10.0.2.2`; iSH shares iPadOS loopback (`127.0.0.1`).
    var pairingHostFromGuest: String {
        switch self {
        case .kernarium, .utm, .andarium: return "10.0.2.2"
        case .ish:                        return "127.0.0.1"
        }
    }

    var defaultUser: String {
        switch self {
        case .kernarium, .ish: return "root"
        case .utm:             return "linux"
        case .andarium:        return "u0_a0"
        }
    }

    var tip: String {
        switch self {
        case .kernarium:
            return "Tip: Enable PiP keepalive in Kernarium so local coding agents (claude, codex, opencode) stay alive on 5G."
        case .utm:
            return "Tip: In UTM Network settings (Emulated VLAN / SLiRP), forward guest port 22 to host 127.0.0.1:2222."
        case .ish:
            return "Tip: iSH-AoK shares iPadOS loopback directly — run sshd on port 2222, keep it active or in Split View, and use the native /AOK/native binaries."
        case .andarium:
            return "Tip: Termux/Andarium OpenSSH listens on port 8022 by default; paste the command below to pair automatically."
        }
    }

    // MARK: - Pure Address & Probe Helpers

    static func isLocalhostAddress(_ raw: String) -> Bool {
        let host = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return host == "127.0.0.1" || host == "localhost" || host == "::1"
    }

    /// True for QEMU/libslirp guest NAT addresses (`10.0.2.0/24`, e.g. `10.0.2.15`, `10.0.2.2`).
    static func isSlirpGuestIP(_ raw: String) -> Bool {
        let parts = raw.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ".")
        guard parts.count == 4,
              parts[0] == "10", parts[1] == "0", parts[2] == "2",
              let last = Int(parts[3]), (0...255).contains(last) else {
            return false
        }
        return true
    }

    /// Classifies a probed localhost port + optional SSH banner into a structured result.
    static func classify(port: UInt16, reachable: Bool, sshBanner: String?) -> LocalLinuxProbeResult {
        let cleanBanner = sshBanner?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(whereSeparator: \.isNewline)
            .first
            .map(String.init)

        let companion: LocalLinuxCompanion
        if port == 8022 {
            companion = .andarium
        } else if let b = cleanBanner?.lowercased(),
                  b.contains("arch") || b.contains("alarm") || b.contains("alpine") {
            companion = .ish
        } else if let b = cleanBanner?.lowercased(), b.contains("ubuntu") || b.contains("debian") {
            companion = .utm
        } else {
            companion = .kernarium
        }

        let name: String
        switch companion {
        case .kernarium: name = "Local Linux"
        case .utm:       name = "Local Linux (UTM)"
        case .ish:       name = "Local Linux (iSH)"
        case .andarium:  name = "Local Linux (Andarium)"
        }

        return LocalLinuxProbeResult(
            port: port,
            reachable: reachable,
            sshBanner: cleanBanner,
            suggestedCompanion: companion,
            suggestedName: name
        )
    }

    /// Builds the 1-line zero-form bootstrap command pasted inside Kernarium / UTM / iSH / Andarium.
    static func buildBootstrapCommand(
        companion: LocalLinuxCompanion,
        pairingCode: String,
        pairingPort: UInt16 = AgentPairing.defaultPort,
        sshPort: UInt16? = nil
    ) -> String {
        let port = sshPort ?? companion.defaultPort
        return "curl -fsSL https://raw.githubusercontent.com/0xkaitou/opad/main/scripts/local-linux-init.sh | sh -s -- \(companion.pairingHostFromGuest):\(pairingPort) \(pairingCode) \(port)"
    }

    /// Builds a clean `Host` entry targeting `127.0.0.1:<port>` (never Tailscale).
    static func makeLocalHost(
        username: String,
        port: UInt16 = 2222,
        name: String = "Local Linux"
    ) -> Host {
        let cleanUser = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return Host(
            name: cleanName.isEmpty ? "Local Linux" : cleanName,
            hostname: "127.0.0.1",
            username: cleanUser.isEmpty ? "root" : cleanUser,
            port: Int(port),
            viaTailscale: false
        )
    }
}

struct LocalLinuxProbeResult: Identifiable, Equatable, Sendable {
    var port: UInt16
    var reachable: Bool
    var sshBanner: String?
    var suggestedCompanion: LocalLinuxCompanion
    var suggestedName: String

    var id: UInt16 { port }

    var bannerSummary: String {
        guard let sshBanner, !sshBanner.isEmpty else { return "SSH" }
        // Strip leading "SSH-2.0-" for concise HUD pill display (e.g. "OpenSSH_9.9").
        if sshBanner.hasPrefix("SSH-2.0-") {
            return String(sshBanner.dropFirst("SSH-2.0-".count))
        }
        return sshBanner
    }
}
