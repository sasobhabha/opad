import XCTest
@testable import CoreTests

final class SetupTUITests: XCTestCase {
    func testContentWidthClamping() {
        XCTAssertEqual(SetupTUI.contentWidth(forCols: 40), 54)
        XCTAssertEqual(SetupTUI.contentWidth(forCols: 54), 54)
        XCTAssertEqual(SetupTUI.contentWidth(forCols: 64), 62)
        XCTAssertEqual(SetupTUI.contentWidth(forCols: 76), 74)
        XCTAssertEqual(SetupTUI.contentWidth(forCols: 120), 74)
    }

    func testOpenTerminalLayoutHasNoClosedModalBoxAndShowsLivePrompt() {
        var state = SetupTUIState(
            status: SetupTUIStatus(
                faceID: .granted("ENABLED"),
                localNetwork: .pending("ALLOW"),
                photos: .limited("LIMITED"),
                dictation: .denied("SETTINGS"),
                graveEscape: true,
                notesAutocorrect: false,
                pairedHostName: "archbox",
                guidedAccessActive: true
            ),
            themeName: "Tokyo Night"
        )
        state.log("Face ID lock enabled (Super+Ctrl+L)")
        state.log("Theme -> Kanagawa")

        for cols in [54, 68, 80, 120] {
            let raw = state.render(cols: cols, rows: 30)
            // Must show the real blinking terminal cursor at the bottom prompt.
            XCTAssertTrue(raw.hasSuffix(SetupTUI.showCursor), "Expected visible cursor at cols=\(cols)")
            XCTAssertFalse(raw.contains(SetupTUI.hideCursor), "Must not hide cursor in open terminal flow")

            let plain = SetupTUI.stripANSI(raw)
            // Zero closed GUI box borders!
            for forbiddenBoxGlyph in ["╭", "╮", "╰", "╯", "│", "├", "┤"] {
                XCTAssertFalse(plain.contains(forbiddenBoxGlyph), "Unexpected closed box glyph \(forbiddenBoxGlyph)")
            }
            // Authentic command echo, open hairlines, wordmark subtitle, activity log, and bottom prompt
            let lines = plain.components(separatedBy: "\r\n")
            XCTAssertEqual(lines.first, "~ > /setup")
            XCTAssertTrue(plain.contains("OPad · Omarchy 4.6 for iPadOS"))
            XCTAssertTrue(plain.contains("── Permissions "))
            XCTAssertTrue(plain.contains("── Keyboard & Feel "))
            XCTAssertTrue(plain.contains("── Launch "))
            XCTAssertTrue(plain.contains("› Face ID lock enabled (Super+Ctrl+L)"))
            XCTAssertTrue(plain.contains("› Theme -> Kanagawa"))
            XCTAssertEqual(lines.last, "~ > ")
        }
    }

    func testAllSectionsRowsCheckboxesAndStatusesAppear() {
        var state = SetupTUIState(
            status: SetupTUIStatus(
                faceID: .unavailable("N/A"),
                localNetwork: .granted("READY"),
                photos: .granted("GRANTED"),
                dictation: .pending("ALLOW"),
                graveEscape: false,
                notesAutocorrect: false,
                pairedHostName: "archbox",
                guidedAccessActive: false
            ),
            themeName: "Tokyo Night"
        )

        let plain = SetupTUI.stripANSI(state.render(cols: 90, rows: 30))
        for item in SetupTUIItem.allCases {
            XCTAssertTrue(plain.contains(item.title), "Missing row title: \(item.title)")
        }
        XCTAssertTrue(plain.contains("[—] Face ID Lock"))
        XCTAssertTrue(plain.contains("[✓] Local Network"))
        XCTAssertTrue(plain.contains("[✓] Photos"))
        XCTAssertTrue(plain.contains("[ ] Mic + Dictation"))
        XCTAssertTrue(plain.contains("[→] iPadOS Keyboard"))
        XCTAssertTrue(plain.contains("N/A"))
        XCTAssertTrue(plain.contains("READY"))
        XCTAssertTrue(plain.contains("GRANTED"))
        XCTAssertTrue(plain.contains("ALLOW"))
        XCTAssertTrue(plain.contains("OFF"))
        XCTAssertTrue(plain.contains("GUIDE"))
        XCTAssertTrue(plain.contains("PAIRED: archbox"))
        XCTAssertTrue(plain.contains("[→] Guided Access"))
    }

    func testLivePromptTypingAndChecklistNavigation() {
        var state = SetupTUIState()
        XCTAssertEqual(state.selectedIndex, 0)

        // Arrow navigation when prompt is empty
        XCTAssertEqual(state.handleInput(Data([0x1B, 0x5B, 0x41])), .move)
        XCTAssertEqual(state.selectedIndex, 0)
        XCTAssertEqual(state.handleInput(Data([0x1B, 0x5B, 0x42])), .move)
        XCTAssertEqual(state.selectedIndex, 1)

        // Enter & Space activate selected row when prompt is empty
        XCTAssertEqual(state.handleInput(Data("\r".utf8)), .activate(.localNetwork))
        XCTAssertEqual(state.handleInput(Data(" ".utf8)), .activate(.localNetwork))

        // Typing commands fills live bottom prompt (`~ > ssh user@host`)
        XCTAssertEqual(state.handleInput(Data("ssh user@host".utf8)), .editPrompt)
        XCTAssertEqual(state.promptBuffer, "ssh user@host")
        let renderedPrompt = SetupTUI.stripANSI(state.render(cols: 90, rows: 30)).components(separatedBy: "\r\n").last
        XCTAssertEqual(renderedPrompt, "~ > ssh user@host")

        // Arrow keys do not jump checklist while typing a command
        XCTAssertEqual(state.handleInput(Data([0x1B, 0x5B, 0x42])), .none)
        XCTAssertEqual(state.selectedIndex, 1)

        // Backspace edits prompt
        XCTAssertEqual(state.handleInput(Data([0x7F])), .editPrompt)
        XCTAssertEqual(state.promptBuffer, "ssh user@hos")
        XCTAssertEqual(state.handleInput(Data("t".utf8)), .editPrompt)

        // Enter submits typed command and clears prompt
        XCTAssertEqual(state.handleInput(Data("\r".utf8)), .runCommand("ssh user@host"))
        XCTAssertEqual(state.promptBuffer, "")

        // Esc clears non-empty prompt first, then exits cleanly when prompt is empty
        XCTAssertEqual(state.handleInput(Data("theme".utf8)), .editPrompt)
        XCTAssertEqual(state.handleInput(Data([0x1B])), .editPrompt)
        XCTAssertEqual(state.promptBuffer, "")
        XCTAssertEqual(state.handleInput(Data([0x1B])), .exit)

        // Clamp at bottom
        state.selectedIndex = SetupTUIItem.allCases.count - 1
        XCTAssertEqual(state.handleInput(Data([0x1B, 0x5B, 0x42])), .move)
        XCTAssertEqual(state.selectedIndex, SetupTUIItem.allCases.count - 1)
    }

    func testActivityLogCapsAtThreeEntries() {
        var state = SetupTUIState()
        state.log("One")
        state.log("Two")
        state.log("Three")
        state.log("Four")
        XCTAssertEqual(state.activityLog, ["Two", "Three", "Four"])
    }

    func testAutoAdvanceOnPermissionGrant() {
        var state = SetupTUIState()
        let before = SetupTUIStatus(
            faceID: .pending("ALLOW"),
            localNetwork: .granted("READY"),
            photos: .pending("ALLOW"),
            dictation: .pending("ALLOW")
        )
        let after = SetupTUIStatus(
            faceID: .granted("ENABLED"),
            localNetwork: .granted("READY"),
            photos: .pending("ALLOW"),
            dictation: .pending("ALLOW")
        )
        state.status = before
        state.selectedIndex = SetupTUIItem.faceID.rawValue
        state.autoAdvance(from: before, to: after)
        XCTAssertEqual(state.selectedItem, .photos)

        let allGranted = SetupTUIStatus(
            faceID: .granted("ENABLED"),
            localNetwork: .granted("READY"),
            photos: .granted("GRANTED"),
            dictation: .granted("GRANTED")
        )
        state.autoAdvance(from: after, to: allGranted)
        XCTAssertEqual(state.selectedItem, .graveEscape)
    }

    func testTouchRowHitTestingMatchesRenderedLines() {
        var state = SetupTUIState()
        let output = state.render(cols: 90, rows: 30)
        let lines = SetupTUI.stripANSI(output).components(separatedBy: "\r\n")

        XCTAssertEqual(state.itemRows.count, SetupTUIItem.allCases.count)
        for item in SetupTUIItem.allCases {
            let matchingRow = state.itemRows.first { $0.value == item.rawValue }?.key
            XCTAssertNotNil(matchingRow, "No rendered row mapped for \(item)")
            if let row = matchingRow {
                XCTAssertEqual(state.rowIndex(forTerminalRow: row), item.rawValue)
                XCTAssertTrue(lines[row].contains(item.title), "Row \(row) should contain \(item.title), got: \(lines[row])")
            }
        }
        // Line 0 (`~ > /setup`) and wordmark lines are not item rows
        XCTAssertNil(state.rowIndex(forTerminalRow: 0))
        XCTAssertNil(state.rowIndex(forTerminalRow: 2))
    }

    func testShouldAutoStartGuardsTestsAndDismissedState() {
        let suite = "org.omarchypad.test.setuptui.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertFalse(SetupTUI.shouldAutoStart(defaults: defaults, environment: [:], isXCTest: true))
        XCTAssertFalse(SetupTUI.shouldAutoStart(defaults: defaults, environment: ["OPAD_TEST_WORKSPACE": "1"], isXCTest: false))
        XCTAssertFalse(SetupTUI.shouldAutoStart(defaults: defaults, environment: ["XCTestConfigurationFilePath": "/x"], isXCTest: false))
        XCTAssertTrue(SetupTUI.shouldAutoStart(defaults: defaults, environment: [:], isXCTest: false))

        // Configured SSH hosts must never be hijacked into auto-setup unless explicitly forced.
        XCTAssertFalse(SetupTUI.shouldAutoStart(hasConfiguredHosts: true, defaults: defaults, environment: [:], isXCTest: false))
        XCTAssertTrue(SetupTUI.shouldAutoStart(hasConfiguredHosts: true, defaults: defaults, environment: ["OPAD_FORCE_SETUP_TUI": "1"], isXCTest: false))

        // First-run without hosts returns true once, then false after markCompleted() even without Esc.
        XCTAssertTrue(SetupTUI.shouldAutoStart(hasConfiguredHosts: false, defaults: defaults, environment: [:], isXCTest: false))
        SetupTUI.markCompleted(defaults: defaults)
        XCTAssertTrue(defaults.bool(forKey: SetupTUI.dismissedKey))
        XCTAssertFalse(SetupTUI.shouldAutoStart(hasConfiguredHosts: false, defaults: defaults, environment: [:], isXCTest: false))
        XCTAssertTrue(SetupTUI.shouldAutoStart(hasConfiguredHosts: false, defaults: defaults, environment: ["OPAD_FORCE_SETUP_TUI": "1"], isXCTest: true))
    }

    func testDemoShellAndMenuIntegration() {
        XCTAssertEqual(DemoShell.command("setup"), .setup)
        XCTAssertEqual(DemoShell.command("/setup"), .setup)
        XCTAssertEqual(DemoShell.command("/opad"), .setup)
        XCTAssertTrue(DemoShell.help(leader: "⌥").joined(separator: "\n").contains("/setup"))

        let ctx = OmarchyMenuContext(
            webApps: [], tuiApps: [], themes: [], activeThemeID: "builtin:tokyo-night",
            showsHeaders: true, animationsEnabled: true, barHidden: false,
            telemetryEnabled: false, waybarImportEnabled: false, scratchpadVisible: false,
            monocleActive: false, followFocus: false, leader: .option, customWidgets: []
        )
        let menu = OmarchyMenuCatalog.buildRoot(context: ctx)
        let setupNode = (menu.children ?? []).first { $0.id == "root.setup" }
        let checklistItem = setupNode?.children?.first { $0.id == "setup.tuiChecklist" }
        XCTAssertEqual(checklistItem?.action, .openSetupTUI)
        XCTAssertTrue(checklistItem?.aliases.contains("/setup") == true)
        XCTAssertTrue(checklistItem?.aliases.contains("permissions") == true)
    }

    func testSetupSlashCommandMatcher() {
        XCTAssertTrue(SetupSlashCommand.matches(line: "/setup", inAlternateScreen: false))
        XCTAssertTrue(SetupSlashCommand.matches(line: "  /setup  ", inAlternateScreen: false))
        XCTAssertTrue(SetupSlashCommand.matches(line: "/opad", inAlternateScreen: false))
        XCTAssertFalse(SetupSlashCommand.matches(line: "/setup/foo", inAlternateScreen: false))
        XCTAssertFalse(SetupSlashCommand.matches(line: "/usr/bin/env", inAlternateScreen: false))
        XCTAssertFalse(SetupSlashCommand.matches(line: "/setup", inAlternateScreen: true))
        XCTAssertFalse(SetupSlashCommand.matches(line: "/opad", inAlternateScreen: true))
    }

    func testSetupSlashLineTrackerLiveSSHFlow() {
        var tracker = SetupSlashLineTracker()
        for b in Array("/setx".utf8) {
            XCTAssertFalse(tracker.consume([b][...], inAlternateScreen: false))
        }
        XCTAssertFalse(tracker.consume([0x7F][...], inAlternateScreen: false))
        XCTAssertFalse(tracker.consume(Array("up".utf8)[...], inAlternateScreen: false))
        XCTAssertTrue(tracker.consume([0x0D][...], inAlternateScreen: false))
        XCTAssertFalse(tracker.consume([0x0D][...], inAlternateScreen: false))

        XCTAssertFalse(tracker.consume(Array("/setup".utf8)[...], inAlternateScreen: false))
        XCTAssertFalse(tracker.consume([0x03][...], inAlternateScreen: false))
        XCTAssertFalse(tracker.consume([0x0D][...], inAlternateScreen: false))

        XCTAssertFalse(tracker.consume(Array("/opad".utf8)[...], inAlternateScreen: false))
        XCTAssertFalse(tracker.consume([0x1B, 0x5B, 0x44][...], inAlternateScreen: false))
        XCTAssertFalse(tracker.consume([0x0D][...], inAlternateScreen: false))

        XCTAssertFalse(tracker.consume(Array("/setup".utf8)[...], inAlternateScreen: true))
        XCTAssertFalse(tracker.consume([0x0D][...], inAlternateScreen: true))
    }

    func testOSC777SetupTriggerBELAndSTAndChunked() {
        var scanner = SetupOSCScanner()
        XCTAssertTrue(scanner.feed(Array("\u{1b}]777;opad;setup\u{07}".utf8)))
        XCTAssertFalse(scanner.feed(Array("hello \u{1b}]777;op".utf8)))
        XCTAssertTrue(scanner.feed(Array("ad;setup\u{1b}\\done".utf8)))
    }

    func testOSC777NotifyStillRoutesToNotificationsAndDoesNotTriggerSetup() {
        var setupScanner = SetupOSCScanner()
        var notifScanner = TerminalNotificationScanner()
        let payload = Array("\u{1b}]777;notify;Build done;All green\u{07}".utf8)

        XCTAssertFalse(setupScanner.feed(payload))
        let notes = notifScanner.feed(payload)
        XCTAssertEqual(notes.count, 1)
        XCTAssertEqual(notes.first?.title, "Build done")
        XCTAssertEqual(notes.first?.body, "All green")

        let setupPayload = Array("\u{1b}]777;opad;setup\u{07}".utf8)
        XCTAssertTrue(setupScanner.feed(setupPayload))
        XCTAssertTrue(notifScanner.feed(setupPayload).isEmpty)
    }

    func testRenderedOutputContainsNoDeviceSpecificStrings() {
        var state = SetupTUIState()
        let rendered = SetupTUI.stripANSI(state.render(cols: 90, rows: 30))
        XCTAssertNil(rendered.range(of: #"\b\d{1,3}(\.\d{1,3}){3}\b"#, options: .regularExpression), "no IP addresses")
        XCTAssertFalse(rendered.replacingOccurrences(of: "user@host", with: "").contains("@"), "no concrete user@host")
        XCTAssertFalse(rendered.contains("/Users/"), "no local user paths")
        XCTAssertFalse(rendered.lowercased().contains(".ts.net"), "no mesh hostnames")
    }
    func testLocalNetworkStartsPendingAllowUntilConfirmedAndDetectsPolicyDenied() {
        let initial = SetupTUIStatus()
        XCTAssertEqual(initial.localNetwork, .pending("ALLOW"))
        XCTAssertEqual(SetupTUI.localNetworkBadge(confirmed: false), .pending("ALLOW"))
        XCTAssertEqual(SetupTUI.localNetworkBadge(confirmed: false, denied: true), .denied("SETTINGS"))
        XCTAssertEqual(SetupTUI.localNetworkBadge(confirmed: true), .granted("READY"))
        XCTAssertTrue(SetupTUI.isLocalNetworkPolicyDenied(dnsCode: -65570, description: ""))
        XCTAssertTrue(SetupTUI.isLocalNetworkPolicyDenied(dnsCode: nil, description: "DNSServiceErrorType(-65570): PolicyDenied"))
        XCTAssertFalse(SetupTUI.isLocalNetworkPolicyDenied(dnsCode: 0, description: "ready"))
    }

    func testInlineAgentPairingRenderAndConfirmRejectCancelFlow() {
        var state = SetupTUIState()
        state.pairing = SetupTUIState.PairingViewState(ip: "192.168.1.50", port: 8492, code: "482913")

        let waitingPlain = SetupTUI.stripANSI(state.render(cols: 80, rows: 34))
        XCTAssertTrue(waitingPlain.contains("── Pair Your Computer "))
        XCTAssertTrue(waitingPlain.contains("192.168.1.50:8492"))
        XCTAssertTrue(waitingPlain.contains("482913"))
        XCTAssertTrue(waitingPlain.contains("scripts/pair.sh"))
        XCTAssertTrue(waitingPlain.contains("[c] Copy"))
        for forbiddenBoxGlyph in ["╭", "╮", "╰", "╯", "│", "├", "┤"] {
            XCTAssertFalse(waitingPlain.contains(forbiddenBoxGlyph))
        }

        // [c] copies prompt while waiting
        XCTAssertEqual(state.handleInput(Data("c".utf8)), .copyPairingPrompt)

        // Incoming pairing request prompts [Y/n]
        let incoming = AgentPairing.ResolvedHost(name: "archbox", hostname: "100.64.0.42", username: "alice", port: 22, viaTailscale: true)
        state.pairing?.pending = incoming
        let confirmPlain = SetupTUI.stripANSI(state.render(cols: 80, rows: 34))
        XCTAssertTrue(confirmPlain.contains("alice@archbox"))
        XCTAssertTrue(confirmPlain.contains("Accept? [Y/n]"))

        // [n] rejects request and keeps waiting
        XCTAssertEqual(state.handleInput(Data("n".utf8)), .rejectPairing)
        XCTAssertNotNil(state.pairing)
        XCTAssertNil(state.pairing?.pending)

        // Re-deliver and accept with Enter and with y
        state.pairing?.pending = incoming
        XCTAssertEqual(state.handleInput(Data("y".utf8)), .confirmPairing(incoming))
        XCTAssertEqual(state.handleInput(Data("\r".utf8)), .confirmPairing(incoming))

        // Esc cancels pairing cleanly
        XCTAssertEqual(state.handleInput(Data([0x1B])), .cancelPairing)
        XCTAssertNil(state.pairing)
    }
    func testHalfBlockShaderGeometryTruecolorANSIThemeResponsivenessAndDeterminism() {
        let tokyo = SetupShaderPalette.default
        let gruvbox = SetupShaderPalette(
            bg: SetupRGB(hex: 0x282828),
            accent: SetupRGB(hex: 0xFE8019),
            blue: SetupRGB(hex: 0x83A598),
            magenta: SetupRGB(hex: 0xD3869B),
            cyan: SetupRGB(hex: 0x8EC07C)
        )

        let rowsA = SetupTUI.renderShaderRows(width: 22, rows: 3, phase: 0, palette: tokyo)
        let rowsB = SetupTUI.renderShaderRows(width: 22, rows: 3, phase: 0, palette: tokyo)
        XCTAssertEqual(rowsA, rowsB, "phase=0 shader render must be deterministic")
        XCTAssertEqual(rowsA.count, 3)

        let dualPixelPattern = #"\u{001B}\[38;2;\d{1,3};\d{1,3};\d{1,3};48;2;\d{1,3};\d{1,3};\d{1,3}m▀"#
        let upperHalfOnlyPattern = #"\u{001B}\[38;2;\d{1,3};\d{1,3};\d{1,3};49m▀"#
        for (idx, row) in rowsA.enumerated() {
            XCTAssertEqual(SetupTUI.stripANSI(row), String(repeating: "▀", count: 22))
            XCTAssertTrue(row.hasSuffix("\u{1b}[0m"))
            if idx < 2 {
                XCTAssertNotNil(row.range(of: dualPixelPattern, options: .regularExpression))
            } else {
                // Row 3 renders ONLY upper half-block with transparent/default bg (`49m`) to match OPAD's baseline.
                XCTAssertNotNil(row.range(of: upperHalfOnlyPattern, options: .regularExpression))
                XCTAssertFalse(row.contains(";48;2;"), "row 3 must keep bottom half transparent")
            }
        }
        // Seamless loop: phase == 0 and phase == 4π render identically.
        XCTAssertEqual(rowsA, SetupTUI.renderShaderRows(width: 22, rows: 3, phase: 4 * .pi, palette: tokyo))

        // Different theme palette produces distinct 24-bit colors.
        let rowsGruvbox = SetupTUI.renderShaderRows(width: 22, rows: 3, phase: 0, palette: gruvbox)
        XCTAssertNotEqual(rowsA, rowsGruvbox)

        // Advancing phase animates the wave.
        let rowsMoved = SetupTUI.renderShaderRows(width: 22, rows: 3, phase: 1.2, palette: tokyo)
        XCTAssertNotEqual(rowsA, rowsMoved)
    }

    func testSetupSpringSmoothConvergenceAndReduceMotionSnap() {
        var spring = SetupSpring(initial: 0)
        spring.setTarget(0.75, animated: true)
        XCTAssertEqual(spring.position, 0, accuracy: 1e-6)
        XCTAssertFalse(spring.isSettled)

        var midValue = 0.0
        for step in 1...14 { // 700 ms at 20 fps (50 ms/step)
            spring.step(dt: 0.05)
            if step == 3 { midValue = spring.position }
        }
        XCTAssertGreaterThan(midValue, 0.1)
        XCTAssertLessThan(midValue, 0.75)
        XCTAssertEqual(spring.position, 0.75, accuracy: 0.01)
        XCTAssertTrue(spring.isSettled)

        // Reduce Motion: instant snap with zero velocity.
        var reduced = SetupSpring(initial: 0.25)
        reduced.setTarget(1.0, animated: false)
        XCTAssertEqual(reduced.position, 1.0, accuracy: 1e-9)
        XCTAssertEqual(reduced.velocity, 0, accuracy: 1e-9)
        XCTAssertTrue(reduced.isSettled)
    }

    func testSubCellFractionalBlockProgressMeterAcrossPercentages() {
        let zero = SetupTUI.stripANSI(SetupTUI.renderProgressMeter(progress: 0.0, width: 16))
        XCTAssertEqual(zero, String(repeating: "░", count: 16))

        let quarter = SetupTUI.stripANSI(SetupTUI.renderProgressMeter(progress: 0.25, width: 16))
        XCTAssertEqual(quarter, String(repeating: "█", count: 4) + String(repeating: "░", count: 12))

        let half = SetupTUI.stripANSI(SetupTUI.renderProgressMeter(progress: 0.50, width: 16))
        XCTAssertEqual(half, String(repeating: "█", count: 8) + String(repeating: "░", count: 8))

        let threeQuarters = SetupTUI.stripANSI(SetupTUI.renderProgressMeter(progress: 0.75, width: 16))
        XCTAssertEqual(threeQuarters, String(repeating: "█", count: 12) + String(repeating: "░", count: 4))

        let full = SetupTUI.stripANSI(SetupTUI.renderProgressMeter(progress: 1.0, width: 16))
        XCTAssertEqual(full, String(repeating: "█", count: 16))

        // Intermediate value uses a genuine 8x sub-cell fractional block (▏▎▍▌▋▊▉).
        let fractional = SetupTUI.stripANSI(SetupTUI.renderProgressMeter(progress: 0.34, width: 16))
        XCTAssertEqual(fractional.count, 16)
        XCTAssertTrue(fractional.contains { "▏▎▍▌▋▊▉".contains($0) }, "expected fractional block in \(fractional)")

        // Completion sweep at 4/4 alters RGB highlight without changing cell width.
        let baseFull = SetupTUI.renderProgressMeter(progress: 1.0, width: 16, sweepProgress: nil)
        let sweptFull = SetupTUI.renderProgressMeter(progress: 1.0, width: 16, sweepProgress: 0.5)
        XCTAssertEqual(SetupTUI.stripANSI(sweptFull), full)
        XCTAssertNotEqual(baseFull, sweptFull)
    }

    func testBrailleSpinnerFramesDuringProbeAndAgentPairing() {
        XCTAssertEqual(SetupTUI.brailleFrames.count, 10)
        XCTAssertEqual(SetupTUI.brailleFrame(for: 0), "⠋")
        XCTAssertEqual(SetupTUI.brailleFrame(for: 1), "⠙")
        XCTAssertEqual(SetupTUI.brailleFrame(for: 10), "⠋")

        var state = SetupTUIState()
        state.probingItem = .localNetwork
        state.spinnerStep = 2 // ⠹
        let probingPlain = SetupTUI.stripANSI(state.render(cols: 80, rows: 32))
        XCTAssertTrue(probingPlain.contains(" ⠹  Local Network"))
        XCTAssertTrue(probingPlain.contains("PROBING"))

        // Pairing listening shows live braille spinner; incoming request stops spinner for [Y/n].
        state.probingItem = nil
        state.pairing = SetupTUIState.PairingViewState(ip: "192.168.1.50", port: 8492, code: "482913")
        let listeningPlain = SetupTUI.stripANSI(state.render(cols: 80, rows: 34))
        XCTAssertTrue(listeningPlain.contains("⠹ Listening on 192.168.1.50:8492"))
        XCTAssertNotNil(state.pairingStatusRow)

        state.pairing?.pending = AgentPairing.ResolvedHost(name: "archbox", hostname: "100.64.0.42", username: "alice", port: 22, viaTailscale: true)
        let handshakePlain = SetupTUI.stripANSI(state.render(cols: 80, rows: 34))
        XCTAssertFalse(handshakePlain.contains("⠹ Listening on"))
        XCTAssertTrue(handshakePlain.contains("Accept? [Y/n]"))
        XCTAssertNil(state.pairingStatusRow)
    }

    func testPartialAnimationTickPatchNeverWipesFullScreen() {
        var state = SetupTUIState(
            status: SetupTUIStatus(faceID: .granted("ENABLED"), localNetwork: .pending("ALLOW")),
            themeName: "Kanagawa"
        )
        state.probingItem = .localNetwork
        state.pairing = SetupTUIState.PairingViewState(ip: "192.168.1.50", port: 8492, code: "482913")
        _ = state.render(cols: 80, rows: 34)

        XCTAssertTrue(state.advanceAnimation(dt: 0.05, animated: true))
        let patch = state.renderAnimationPatch(cols: 80)

        // Must NEVER emit full-screen \e[2J wipe or rely on \e[s/\e[u save/restore!
        XCTAssertFalse(patch.contains("\u{1b}[2J"), "animation tick must not clear screen")
        XCTAssertFalse(patch.contains(SetupTUI.saveCursor), "must use explicit prompt coordinates, not ESC[s")
        XCTAssertFalse(patch.contains(SetupTUI.restoreCursor), "must use explicit prompt coordinates, not ESC[u")
        XCTAssertTrue(patch.hasPrefix(SetupTUI.hideCursor), "patch must hide cursor while updating")
        XCTAssertTrue(patch.hasSuffix("\u{1b}[\(state.promptRow);\(state.promptCol)H" + SetupTUI.showCursor),
                      "patch must explicitly restore live prompt cursor and re-show cursor")
        // Patches 3 shader rows at col 25 + meter row + probing row + pairing row.
        XCTAssertTrue(patch.contains("\u{1b}[3;25H"))
        XCTAssertTrue(patch.contains("\u{1b}[4;25H"))
        XCTAssertTrue(patch.contains("\u{1b}[5;25H"))
        XCTAssertTrue(patch.contains("▀"))
    }
    func testSettingsWalkthroughCopyAndInAppGuideMapping() {
        XCTAssertEqual(SetupTUIItem.ipadKeyboard.description, "Optional hardware keyboard tweaks")
        XCTAssertEqual(SetupTUIItem.guidedAccess.description, "Lock out iPadOS swipe bars")

        // Guided Access shows GUIDE when inactive and ACTIVE when live.
        let inactive = SetupTUIStatus(guidedAccessActive: false)
        XCTAssertEqual(inactive.badge(for: .guidedAccess), .guide("GUIDE"))
        let active = SetupTUIStatus(guidedAccessActive: true)
        XCTAssertEqual(active.badge(for: .guidedAccess), .granted("ACTIVE"))

        // iPadOS Keyboard shows GUIDE until reviewed, then DONE.
        XCTAssertEqual(SetupTUIStatus(keyboardGuideReviewed: false).badge(for: .ipadKeyboard), .guide("GUIDE"))
        XCTAssertEqual(SetupTUIStatus(keyboardGuideReviewed: true).badge(for: .ipadKeyboard), .granted("DONE"))

        // Activating either row maps to an in-app walkthrough card (never jumping straight to iPadOS Settings).
        XCTAssertEqual(SetupSettingsGuide.guide(for: .ipadKeyboard), .keyboard)
        XCTAssertEqual(SetupSettingsGuide.guide(for: .guidedAccess), .guidedAccess)
        XCTAssertNil(SetupSettingsGuide.guide(for: .localNetwork))
        XCTAssertEqual(SetupSettingsGuide(panelName: SetupSettingsGuide.keyboard.panelName), .keyboard)
        XCTAssertEqual(SetupSettingsGuide(panelName: SetupSettingsGuide.guidedAccess.panelName), .guidedAccess)
        XCTAssertNil(SetupSettingsGuide(panelName: "Omarchy Menu"))
    }
    func testLocalNetworkProbeDecisionNeverGrantsWhileAlertInactive() {
        var decision = LocalNetworkProbeDecision(appActive: true)

        // NWBrowser hits .ready immediately before the iPadOS alert pops -> must NOT resolve yet.
        decision.noteBrowserReady()
        XCTAssertNil(decision.immediateOutcome())

        // iPadOS Local Network alert appears -> app resigns active.
        decision.appDidResignActive()
        XCTAssertFalse(decision.appActive)
        XCTAssertTrue(decision.sawAlertResign)
        // Even if dwell expires or a result arrives while inactive, NEVER grant!
        XCTAssertNil(decision.outcomeAfterDwell())
        decision.noteBrowseResult()
        XCTAssertNil(decision.immediateOutcome())
        XCTAssertNil(decision.outcomeAfterDwell())

        // User taps Allow -> app becomes active again, no PolicyDenied -> granted!
        decision.appDidBecomeActive()
        XCTAssertTrue(decision.returnedActiveAfterAlert)
        XCTAssertEqual(decision.outcomeAfterDwell(), .granted)

        // User taps Don't Allow -> PolicyDenied (-65570) after returning active -> denied!
        var deniedFlow = LocalNetworkProbeDecision(appActive: true)
        deniedFlow.noteBrowserReady()
        deniedFlow.appDidResignActive()
        XCTAssertNil(deniedFlow.outcomeAfterDwell())
        deniedFlow.appDidBecomeActive()
        deniedFlow.notePolicyDenied()
        XCTAssertEqual(deniedFlow.immediateOutcome(), .denied)
        XCTAssertEqual(deniedFlow.outcomeAfterDwell(), .denied)

        // Already-granted device (no alert resign): stays active and browser ready -> granted after dwell.
        var alreadyGranted = LocalNetworkProbeDecision(appActive: true)
        alreadyGranted.noteBrowserReady()
        XCTAssertEqual(alreadyGranted.outcomeAfterDwell(), .granted)
    }

    func testAutoWalkOrderSkipsGrantedStopsOnCancelAndRunsOnceOnly() {
        XCTAssertEqual(SetupPermissionAutoWalk.order, [.faceID, .localNetwork, .photos, .dictation])
        XCTAssertEqual(SetupPermissionAutoWalk.settleDelayMilliseconds, 600)

        // Fresh status: all 4 permissions queued in exact order.
        let fresh = SetupTUIStatus()
        var runner = SetupPermissionAutoWalk.Runner(status: fresh)
        XCTAssertEqual(runner.queue, [.faceID, .localNetwork, .photos, .dictation])
        XCTAssertEqual(runner.nextItem(currentStatus: fresh), .faceID)
        XCTAssertEqual(runner.nextItem(currentStatus: fresh), .localNetwork)
        XCTAssertEqual(runner.nextItem(currentStatus: fresh), .photos)
        XCTAssertEqual(runner.nextItem(currentStatus: fresh), .dictation)
        XCTAssertNil(runner.nextItem(currentStatus: fresh))
        XCTAssertTrue(runner.isFinished)

        // Already-granted / limited / unavailable items are skipped cleanly.
        let partial = SetupTUIStatus(
            faceID: .unavailable("N/A"),
            localNetwork: .pending("ALLOW"),
            photos: .limited("LIMITED"),
            dictation: .pending("ALLOW")
        )
        XCTAssertEqual(SetupPermissionAutoWalk.pendingItems(from: partial), [.localNetwork, .dictation])

        // Canceling mid-walk stops immediately.
        var cancelRunner = SetupPermissionAutoWalk.Runner(status: fresh)
        XCTAssertEqual(cancelRunner.nextItem(currentStatus: fresh), .faceID)
        cancelRunner.cancel()
        XCTAssertTrue(cancelRunner.isFinished)
        XCTAssertNil(cancelRunner.nextItem(currentStatus: fresh))

        // One-time guard + XCTest/env suppression.
        let suiteName = "org.omarchypad.autowalk.test." + UUID().uuidString
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        XCTAssertTrue(SetupPermissionAutoWalk.shouldRun(defaults: defaults, environment: [:], isXCTest: false))
        XCTAssertFalse(SetupPermissionAutoWalk.shouldRun(defaults: defaults, environment: [:], isXCTest: true))
        XCTAssertFalse(SetupPermissionAutoWalk.shouldRun(defaults: defaults, environment: ["OPAD_SKIP_AUTO_PERMISSIONS": "1"], isXCTest: false))
        XCTAssertFalse(SetupPermissionAutoWalk.shouldRun(defaults: defaults, environment: ["OPAD_PREVIEW_SETUP_GUIDE": "keyboard"], isXCTest: false))

        defaults.set(true, forKey: SetupPermissionAutoWalk.completedKey)
        XCTAssertFalse(SetupPermissionAutoWalk.shouldRun(defaults: defaults, environment: [:], isXCTest: false))
    }

    func testLaunchThemeRowDisplaysActiveThemeAndUpdatesLive() {
        XCTAssertEqual(SetupTUIItem.allCases.count, 13)
        XCTAssertEqual(SetupTUIItem.Section.launch.items, [.sshHost, .onDeviceLinux, .shareFiles, .guidedAccess, .theme])
        XCTAssertEqual(SetupTUIItem.allCases.last, .theme)
        XCTAssertEqual(SetupTUIItem.theme.title, "Theme")
        XCTAssertEqual(SetupTUIItem.theme.description, "Pick from 24 Omarchy themes")

        // Badge formatting uppercases and truncates >14 chars cleanly with ellipsis.
        XCTAssertEqual(SetupTUIStatus.formattedThemeBadge("Tokyo Night"), "TOKYO NIGHT")
        XCTAssertEqual(SetupTUIStatus.formattedThemeBadge("Catppuccin Latte"), "CATPPUCCIN LA…")
        XCTAssertEqual(SetupTUIStatus.formattedThemeBadge("   "), "THEME")

        var state = SetupTUIState(selectedIndex: SetupTUIItem.theme.rawValue, themeName: "Tokyo Night")
        XCTAssertEqual(state.status.badge(for: .theme), .guide("TOKYO NIGHT"))

        let firstPlain = SetupTUI.stripANSI(state.render(cols: 74, rows: 30))
        XCTAssertTrue(firstPlain.contains("[→] Theme"), firstPlain)
        XCTAssertTrue(firstPlain.contains("Pick from 24 Omarchy themes"), firstPlain)
        XCTAssertTrue(firstPlain.contains("TOKYO NIGHT"), firstPlain)
        // Compact height fits comfortably with bottom live prompt visible.
        let renderedLines = firstPlain.split(separator: "\r\n", omittingEmptySubsequences: false)
        XCTAssertLessThanOrEqual(renderedLines.count, 32, "Setup TUI should stay compact on iPad screens")
        XCTAssertTrue(firstPlain.hasSuffix("~ > "), firstPlain)

        // Pressing Enter on Theme row activates .theme (which opens OPad's Theme Picker).
        XCTAssertEqual(state.handleInput(Data([0x0D])), .activate(.theme))

        // Switching theme live updates both the Theme row badge and rendered output.
        state.themeName = "Everforest"
        XCTAssertEqual(state.status.badge(for: .theme), .guide("EVERFOREST"))
        let updatedPlain = SetupTUI.stripANSI(state.render(cols: 74, rows: 30))
        XCTAssertTrue(updatedPlain.contains("EVERFOREST"), updatedPlain)
        XCTAssertFalse(updatedPlain.contains("TOKYO NIGHT"), updatedPlain)
    }

    func testShareIPadFilesWebDAVLaunchRowBadgesAndActivation() {
        XCTAssertEqual(SetupTUIItem.shareFiles.title, "Share iPad Files")
        XCTAssertEqual(SetupTUIItem.shareFiles.description, "Mount iPad via WebDAV (:8490)")

        let off = SetupTUIStatus(fileServerActive: false)
        XCTAssertEqual(off.badge(for: .shareFiles), .guide("WEBDAV"))

        let live = SetupTUIStatus(fileServerActive: true)
        XCTAssertEqual(live.badge(for: .shareFiles), .granted("LIVE"))

        var state = SetupTUIState(selectedIndex: SetupTUIItem.shareFiles.rawValue, status: off)
        XCTAssertEqual(state.handleInput(Data([0x0D])), .activate(.shareFiles))
    }

    func testUniversalClipboardRowInSetupTUIShowsSetupAndToggleStates() {
        XCTAssertTrue(SetupTUIItem.Section.keyboard.items.contains(.universalClipboard))
        XCTAssertEqual(SetupTUIItem.universalClipboard.title, "Universal Clipboard")
        XCTAssertEqual(SetupTUIItem.universalClipboard.description, "Sync text & images (opad-clip)")

        let unconfigured = SetupTUIStatus(universalClipboardConfigured: false, universalClipboardEnabled: false)
        XCTAssertEqual(unconfigured.badge(for: .universalClipboard), .guide("SETUP"))

        let disabled = SetupTUIStatus(universalClipboardConfigured: true, universalClipboardEnabled: false)
        XCTAssertEqual(disabled.badge(for: .universalClipboard), .toggle(false))

        let enabled = SetupTUIStatus(universalClipboardConfigured: true, universalClipboardEnabled: true)
        XCTAssertEqual(enabled.badge(for: .universalClipboard), .toggle(true))

        var state = SetupTUIState(selectedIndex: SetupTUIItem.universalClipboard.rawValue, status: enabled)
        let plain = SetupTUI.stripANSI(state.render(cols: 74, rows: 30))
        XCTAssertTrue(plain.contains("[✓] Universal Clipboard"), plain)
        XCTAssertTrue(plain.contains("ON"), plain)
        XCTAssertEqual(state.handleInput(Data([0x0D])), .activate(.universalClipboard))
    }

    func testOnDeviceLinuxLaunchRowBadgesCursorOrderAnd80ColWidth() {
        XCTAssertEqual(SetupTUIItem.Section.launch.items, [.sshHost, .onDeviceLinux, .shareFiles, .guidedAccess, .theme])
        XCTAssertEqual(SetupTUIItem.onDeviceLinux.rawValue, SetupTUIItem.sshHost.rawValue + 1)
        XCTAssertEqual(SetupTUIItem.onDeviceLinux.title, "On-Device Linux")
        XCTAssertEqual(SetupTUIItem.onDeviceLinux.description, "Arch Linux + Codex (~380 MB)")

        let notInstalled = SetupTUIStatus(onDeviceLinux: .notInstalled)
        XCTAssertEqual(notInstalled.badge(for: .onDeviceLinux), .guide("~380 MB"))

        let downloading = SetupTUIStatus(onDeviceLinux: .downloading(percent: 42))
        XCTAssertEqual(downloading.badge(for: .onDeviceLinux), .pending("42%"))

        let ready = SetupTUIStatus(onDeviceLinux: .ready)
        XCTAssertEqual(ready.badge(for: .onDeviceLinux), .granted("READY"))

        let running = SetupTUIStatus(onDeviceLinux: .running)
        XCTAssertEqual(running.badge(for: .onDeviceLinux), .granted("RUNNING"))

        // Cursor navigation from SSH Host & Agent steps directly onto On-Device Linux
        var state = SetupTUIState(selectedIndex: SetupTUIItem.sshHost.rawValue, status: notInstalled)
        XCTAssertEqual(state.handleInput(Data([0x1B, 0x5B, 0x42])), .move)
        XCTAssertEqual(state.selectedItem, .onDeviceLinux)
        XCTAssertEqual(state.handleInput(Data([0x0D])), .activate(.onDeviceLinux))

        // Verify zero wrap and zero description clipping at 80 columns across every badge state
        for status in [notInstalled, downloading, ready, running] {
            var renderState = SetupTUIState(selectedIndex: SetupTUIItem.onDeviceLinux.rawValue, status: status)
            let plain = SetupTUI.stripANSI(renderState.render(cols: 80, rows: 34))
            let lines = plain.components(separatedBy: "\r\n")
            guard let row = lines.first(where: { $0.contains("On-Device Linux") }) else {
                return XCTFail("Missing On-Device Linux row")
            }
            XCTAssertTrue(row.contains("Arch Linux + Codex (~380 MB)"), "Description clipped at 80 cols: \(row)")
            XCTAssertTrue(row.contains(status.badge(for: .onDeviceLinux).statusPlain), "Badge missing: \(row)")
            XCTAssertLessThanOrEqual(row.count, 80, "Row exceeds 80 columns: \(row.count)")
        }
    }
}
