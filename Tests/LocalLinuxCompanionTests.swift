import XCTest

final class LocalLinuxCompanionTests: XCTestCase {

    func testCompanionProfilesDefaultsAndBootstrapCommands() {
        XCTAssertEqual(LocalLinuxCompanion.allCases, [.kernarium, .utm, .ish, .andarium])
        XCTAssertEqual(LocalLinuxCompanion.probePorts, [2222, 8022, 2200, 22])

        XCTAssertEqual(LocalLinuxCompanion.kernarium.connectHost, "127.0.0.1")
        XCTAssertEqual(LocalLinuxCompanion.kernarium.defaultPort, 2222)
        XCTAssertEqual(LocalLinuxCompanion.kernarium.pairingHostFromGuest, "10.0.2.2")
        XCTAssertTrue(LocalLinuxCompanion.kernarium.tip.contains("PiP"))

        XCTAssertEqual(LocalLinuxCompanion.utm.defaultPort, 2222)
        XCTAssertEqual(LocalLinuxCompanion.utm.pairingHostFromGuest, "10.0.2.2")

        XCTAssertEqual(LocalLinuxCompanion.ish.defaultPort, 2222)
        XCTAssertEqual(LocalLinuxCompanion.ish.pairingHostFromGuest, "127.0.0.1")

        XCTAssertEqual(LocalLinuxCompanion.andarium.defaultPort, 8022)
        XCTAssertEqual(LocalLinuxCompanion.andarium.pairingHostFromGuest, "10.0.2.2")

        let kernCmd = LocalLinuxCompanion.buildBootstrapCommand(
            companion: .kernarium,
            pairingCode: "482913",
            pairingPort: 8492
        )
        XCTAssertEqual(
            kernCmd,
            "curl -fsSL https://raw.githubusercontent.com/0xkaitou/opad/main/scripts/local-linux-init.sh | sh -s -- 10.0.2.2:8492 482913 2222"
        )

        let ishCmd = LocalLinuxCompanion.buildBootstrapCommand(
            companion: .ish,
            pairingCode: "112233",
            pairingPort: 8492
        )
        XCTAssertTrue(ishCmd.contains("127.0.0.1:8492 112233 2222"))

        let andariumCmd = LocalLinuxCompanion.buildBootstrapCommand(
            companion: .andarium,
            pairingCode: "654321",
            pairingPort: 8492
        )
        XCTAssertTrue(andariumCmd.contains("10.0.2.2:8492 654321 8022"))
    }

    func testLocalhostAndSlirpAddressHelpersAndProbeClassification() {
        XCTAssertTrue(LocalLinuxCompanion.isLocalhostAddress("127.0.0.1"))
        XCTAssertTrue(LocalLinuxCompanion.isLocalhostAddress(" localhost "))
        XCTAssertTrue(LocalLinuxCompanion.isLocalhostAddress("::1"))
        XCTAssertFalse(LocalLinuxCompanion.isLocalhostAddress("192.168.1.20"))
        XCTAssertFalse(LocalLinuxCompanion.isLocalhostAddress("100.64.0.42"))

        XCTAssertTrue(LocalLinuxCompanion.isSlirpGuestIP("10.0.2.15"))
        XCTAssertTrue(LocalLinuxCompanion.isSlirpGuestIP("10.0.2.2"))
        XCTAssertFalse(LocalLinuxCompanion.isSlirpGuestIP("10.0.3.15"))
        XCTAssertFalse(LocalLinuxCompanion.isSlirpGuestIP("10.0.2.999"))
        XCTAssertFalse(LocalLinuxCompanion.isSlirpGuestIP("192.168.1.15"))

        let r8022 = LocalLinuxCompanion.classify(port: 8022, reachable: true, sshBanner: "SSH-2.0-OpenSSH_9.9\r\n")
        XCTAssertEqual(r8022.suggestedCompanion, .andarium)
        XCTAssertEqual(r8022.bannerSummary, "OpenSSH_9.9")

        let rArch = LocalLinuxCompanion.classify(port: 2222, reachable: true, sshBanner: "SSH-2.0-OpenSSH_9.8 Arch Linux ARM")
        XCTAssertEqual(rArch.suggestedCompanion, .ish)

        let rKern = LocalLinuxCompanion.classify(port: 2222, reachable: true, sshBanner: "SSH-2.0-OpenSSH_10.0")
        XCTAssertEqual(rKern.suggestedCompanion, .kernarium)
        XCTAssertEqual(rKern.suggestedName, "Local Linux")
    }

    func testMakeLocalHostAndAgentPairingAcceptsLocalhostCustomPorts() throws {
        let host = LocalLinuxCompanion.makeLocalHost(username: "root", port: 2222)
        XCTAssertEqual(host.hostname, "127.0.0.1")
        XCTAssertEqual(host.port, 2222)
        XCTAssertEqual(host.username, "root")
        XCTAssertEqual(host.name, "Local Linux")
        XCTAssertEqual(host.viaTailscale, false)

                // Even when iPad has a Tailscale address, an explicit localhost request stays 127.0.0.1:<port> with viaTailscale=false.
        let ipadAddrs = AgentPairing.LocalAddresses(lanIP: "192.168.1.50", tailscaleIP: "100.64.0.50")

        let req2222 = AgentPairing.Request(
            code: "778899",
            name: "",
            hostname: "127.0.0.1",
            lanIp: "10.0.2.15",
            tailscaleIp: nil,
            username: "root",
            port: 2222
        )
        let res2222 = try AgentPairing.validateAndResolve(request: req2222, expectedCode: "778899", peerIP: "127.0.0.1", ipadAddresses: ipadAddrs).get()
        XCTAssertEqual(res2222.hostname, "127.0.0.1")
        XCTAssertEqual(res2222.port, 2222)
        XCTAssertEqual(res2222.name, "Local Linux")
        XCTAssertFalse(res2222.viaTailscale)

        let req8022 = AgentPairing.Request(
            code: "778899",
            name: "Andarium",
            hostname: "localhost",
            lanIp: nil,
            tailscaleIp: nil,
            username: "u0_a0",
            port: 8022
        )
        let res8022 = try AgentPairing.validateAndResolve(request: req8022, expectedCode: "778899", peerIP: "127.0.0.1", ipadAddresses: ipadAddrs).get()
        XCTAssertEqual(res8022.hostname, "127.0.0.1")
        XCTAssertEqual(res8022.port, 8022)
        XCTAssertEqual(res8022.name, "Andarium")
        XCTAssertFalse(res8022.viaTailscale)
    }

    func testOnDeviceLinuxAppearsInSetupLaunchAndIconResolver() {
        XCTAssertEqual(SetupTUIItem.Section.launch.items, [.sshHost, .onDeviceLinux, .shareFiles, .guidedAccess, .theme])

        var state = SetupTUIState(status: SetupTUIStatus(onDeviceLinux: .notInstalled))
        let plain = SetupTUI.stripANSI(state.render(cols: 80, rows: 34))
        XCTAssertTrue(plain.contains("On-Device Linux"))
        XCTAssertTrue(plain.contains("Arch Linux + Codex (~380 MB)"))
        XCTAssertTrue(plain.contains("~380 MB"))

        XCTAssertEqual(AppIconResolver.known(app: "Local Linux"), .glyph(BarGlyph.g(0xF0EC0)))
    }
}
