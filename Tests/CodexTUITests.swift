import XCTest

final class CodexTUITests: XCTestCase {

    // MARK: - Visual-Row Editor Tests

    func testEditorWordWrapVerticalGoalHistorySelectionAndPaste() {
        var ed = CodexTUIEditor()
        // 1. Word wrap + visual-row Up/Down preserving goal column
        ed.setText("alpha beta gamma delta epsilon", cursorAtEnd: true)
        let rows = CodexTUIEditor.layout(value: ed.value, width: 12)
        XCTAssertGreaterThanOrEqual(rows.count, 3)

        // Move to col 4 on last row, then moveUp twice preserving goal
        ed.moveRowStart(select: false, width: 12)
        for _ in 0..<4 { ed.moveRight(select: false) }
        let startPos = CodexTUIEditor.posOf(rows: rows, value: ed.value, at: ed.cursor)
        XCTAssertEqual(startPos.col, 4)

        ed.moveUp(select: false, width: 12)
        let midPos = CodexTUIEditor.posOf(rows: rows, value: ed.value, at: ed.cursor)
        XCTAssertEqual(midPos.row, startPos.row - 1)
        XCTAssertEqual(midPos.col, 4)
        XCTAssertEqual(ed.goalCol, 4)

        // 2. Word jumps + Row edges
        ed.moveRowStart(select: false, width: 12)
        XCTAssertEqual(CodexTUIEditor.posOf(rows: rows, value: ed.value, at: ed.cursor).col, 0)
        ed.moveWordRight(select: false)
        let afterWord = ed.cursor
        ed.moveWordLeft(select: false)
        XCTAssertLessThan(ed.cursor, afterWord)

        // 3. Selection via Shift+Arrows, cut, and typing replacement
        ed.setText("hello world", cursorAtEnd: true)
        for _ in 0..<5 { ed.moveLeft(select: true) }
        XCTAssertEqual(ed.selectedText(), "world")
        XCTAssertEqual(ed.cutSelection(), "world")
        XCTAssertEqual(ed.value, "hello ")

        ed.moveWordLeft(select: true)
        ed.insert("codex ")
        XCTAssertEqual(ed.value, "codex ")

        // 4. History recall at top/bottom row + draft restore
        ed.commitToHistory("first prompt")
        ed.commitToHistory("second prompt")
        ed.setText("wip draft", cursorAtEnd: true)
        ed.moveUp(select: false, width: 40)
        XCTAssertEqual(ed.value, "second prompt")
        ed.moveUp(select: false, width: 40)
        XCTAssertEqual(ed.value, "first prompt")
        ed.moveDown(select: false, width: 40)
        XCTAssertEqual(ed.value, "second prompt")
        ed.moveDown(select: false, width: 40)
        XCTAssertEqual(ed.value, "wip draft")

        // 5. Giant paste viewport windowing (`maxRows` + `viewTop`)
        let twentyLines = (1...20).map { "line \($0)" }.joined(separator: "\n")
        ed.clear()
        ed.insert(twentyLines)
        let lay = ed.visibleLayout(width: 40, maxRows: 6)
        XCTAssertEqual(lay.allRows.count, 20)
        XCTAssertEqual(lay.visibleRows.count, 6)
        XCTAssertEqual(lay.viewTop, 14)
        XCTAssertEqual(lay.cursorRow, 5)
    }

    func testKeyDecoderBracketedPasteModifiersAndUTF8() {
        var dec = CodexTUIKeyDecoder()
        let keys1 = dec.decode(Data("\u{1B}[200~line1\nline2\u{1B}[201~".utf8))
        XCTAssertEqual(keys1, [.paste("line1\nline2")])

        // Split bracketed paste across two chunks
        let k2a = dec.decode(Data("\u{1B}[200~partA".utf8))
        XCTAssertTrue(k2a.isEmpty)
        let k2b = dec.decode(Data("\npartB\u{1B}[201~".utf8))
        XCTAssertEqual(k2b, [.paste("partA\npartB")])

        // Shift+Left, Opt+Right, Shift+Enter (Kitty & Alt+CR), Ctrl+O
        XCTAssertEqual(dec.decode(Data("\u{1B}[1;2D".utf8)), [.left(shift: true, word: false)])
        XCTAssertEqual(dec.decode(Data("\u{1B}[1;3C".utf8)), [.right(shift: false, word: true)])
        XCTAssertEqual(dec.decode(Data("\u{1B}[13;2u".utf8)), [.shiftEnter])
        XCTAssertEqual(dec.decode(Data("\u{1B}\r".utf8)), [.shiftEnter])
        XCTAssertEqual(dec.decode(Data([0x0F])), [.ctrlO])
        XCTAssertEqual(dec.decode(Data("café 🚀".utf8)), [.text("café 🚀")])
    }

    // MARK: - Markdown & Code/Link Extraction

    func testMarkdownRendersInlineCodeBlocksDiffsTablesAndExtractsNumberedRefs() {
        let md = """
        # Heading **Title**
        Use `foo_bar*baz` with **bold** and *italic* and [OpenAI](https://openai.com/docs) plus https://example.org/run.

        - item one
        > quoted thought

        | Col A | Col B |
        | --- | --- |
        | 1 | 2 |

        ```python
        print("hello")
        ```

        ```diff
        +added line
        -removed line
        ```
        """
        let tints = CodexTUITints(bandBG: 0x202030, diffAddBG: 0x102810, diffDelBG: 0x281010, isLight: false)
        let rendered = CodexTUIMarkdown.render(md, blockBase: 2, linkBase: 1, tints: tints)
        let plain = CodexTUIWidth.stripANSI(rendered.text)

        XCTAssertTrue(plain.contains("Heading Title"))
        XCTAssertTrue(plain.contains("foo_bar*baz"))
        XCTAssertTrue(plain.contains("• item one"))
        XCTAssertTrue(plain.contains("│ quoted thought"))
        XCTAssertTrue(plain.contains("Col A  │  Col B"))
        XCTAssertTrue(plain.contains("python · 3   [ copy ]"))
        XCTAssertTrue(plain.contains("diff · 4   [ copy ]"))

        XCTAssertEqual(rendered.codeBlocks.count, 2)
        XCTAssertEqual(rendered.codeBlocks[0], .init(number: 3, lang: "python", code: #"print("hello")"#))
        XCTAssertEqual(rendered.codeBlocks[1].number, 4)
        XCTAssertEqual(rendered.codeBlocks[1].lang, "diff")

        XCTAssertEqual(rendered.links.count, 2)
        XCTAssertEqual(rendered.links[0], .init(number: 2, label: "OpenAI", url: "https://openai.com/docs"))
        XCTAssertEqual(rendered.links[1], .init(number: 3, label: "https://example.org/run", url: "https://example.org/run"))

        // Diff lines carry green/red SGR + 24-bit soft tint
        XCTAssertTrue(rendered.text.contains("\u{1B}[48;2;16;40;16m"))
        XCTAssertTrue(rendered.text.contains("\u{1B}[48;2;40;16;16m"))
    }

    // MARK: - Rounded Card & Narrow Width Clamp

    func testRoundedCardExactWidthAndNarrowColumnGracefulClamp() {
        for width in [80, 52, 40, 28] {
            let lines = CodexTUICard.renderCard(
                width: width,
                dim: true,
                title: [.s("codex", color: .accent, bold: true), .s(" · GPT-6-Astra", dim: true)],
                right: [.s("~/ipad/very/long/project/path", dim: true)],
                foot: [.s("/ commands · ⏎ send · ctrl+o steps", dim: true)],
                footR: [.s("t_12345678", dim: true)],
                body: [[.s("❯ ", color: .accent, bold: true), .s("hello world")]]
            )
            XCTAssertEqual(lines.count, 3)
            for line in lines {
                // 1-cell left margin + exact `width` card columns
                XCTAssertEqual(CodexTUIWidth.displayWidth(line), width + 1, "Width mismatch at \(width): \(CodexTUIWidth.stripANSI(line))")
            }
            let topPlain = CodexTUIWidth.stripANSI(lines[0])
            XCTAssertTrue(topPlain.contains("┌─"))
            XCTAssertTrue(topPlain.contains("─┐"))
            XCTAssertTrue(topPlain.contains("codex"), "Title must survive narrow clamp at width \(width)")
        }
    }

    // MARK: - State Machine, Live-Region Erase Math, Cursor Parking, Folding, Queueing & Slash Palette

    func testStateStartHeaderStaticEmitCursorParkingAndExit() {
        var state = CodexTUIState(cols: 80, rows: 24, cwd: "/workspace", model: "gpt-6-astra", tints: .ansi16)
        let start = state.startFrame()
        let startPlain = CodexTUIWidth.stripANSI(start.ansiOutput)

        XCTAssertTrue(start.ansiOutput.contains(CodexTUIState.syncStart))
        XCTAssertTrue(start.ansiOutput.contains(CodexTUIState.syncEnd))
        XCTAssertTrue(start.ansiOutput.contains(CodexTUIState.bracketedPasteOn))
        XCTAssertTrue(startPlain.contains("█▀▀▀ █▀▀█ █▀▀▄ █▀▀▀ █  █"))
        XCTAssertTrue(startPlain.contains("Arch Linux · riscv64"))
        XCTAssertTrue(startPlain.contains("┌─ codex · GPT-6-Astra"))
        XCTAssertTrue(state.cursorParked)
        // Caret sits at col 6 (1-based after " │ ❯ ") on empty composer
        XCTAssertEqual(state.lastParkedCursor?.col, 6)

        // Type "abc" -> cursor parks at col 9 and live region erases previous lines in place
        let typed = state.handleRawInput(Data("abc".utf8))
        XCTAssertTrue(typed.ansiOutput.contains(CodexTUIState.cursorRestore))
        XCTAssertTrue(typed.ansiOutput.contains("\u{1B}[2K\u{1B}[1A"))
        XCTAssertEqual(state.lastParkedCursor?.col, 9)

        // Submit -> emits user band ONCE into static scrollback + requests sendPrompt
        let submitted = state.handleRawInput(Data("\r".utf8), now: 100.0)
        XCTAssertEqual(submitted.actions, [.sendPrompt(text: "abc", interruptActive: false)])
        XCTAssertTrue(state.isRunningTurn)

        // Exit cleans live composer and turns off bracketed paste
        let exitSeq = state.renderExitSequence()
        XCTAssertTrue(exitSeq.contains(CodexTUIState.bracketedPasteOff))
        XCTAssertTrue(exitSeq.contains(CodexTUIState.cursorShow))
        XCTAssertEqual(state.liveLineCount, 0)
    }

    func testStreamingHeightCapToolFoldCtrlOAndReceiptCard() {
        var state = CodexTUIState(cols: 76, rows: 18, cwd: "/workspace", model: "gpt-6-astra", tints: .ansi16)
        _ = state.startFrame()
        _ = state.beginTurn(prompt: "fix tests", now: 10.0)

        // Emit 6 tool steps -> live card caps at 4 shown ("… 2 earlier steps")
        for i in 1...6 {
            _ = state.applyCodexEvent(
                .itemStarted(.commandExecution(id: "c\(i)", command: "pytest test_\(i).py", output: "", exitCode: nil, status: .inProgress)),
                now: 10.0 + Double(i) * 0.2
            )
            _ = state.applyCodexEvent(
                .itemCompleted(.commandExecution(id: "c\(i)", command: "pytest test_\(i).py", output: "ok", exitCode: 0, status: .completed)),
                now: 10.0 + Double(i) * 0.2 + 0.1
            )
        }
        // Stream a 40-line reply inside an 18-row viewport -> live height MUST stay <= rows!
        let longReply = (1...40).map { "Streaming line number \($0)" }.joined(separator: "\n")
        let streamFrame = state.applyCodexEvent(.itemUpdated(.agentMessage(id: "m1", text: longReply)), now: 12.0)
        XCTAssertLessThanOrEqual(state.liveLineCount, state.rows, "Live region must never overflow viewport height")
        let streamPlain = CodexTUIWidth.stripANSI(streamFrame.ansiOutput)
        XCTAssertTrue(streamPlain.contains("lines above (shown whole when it finishes)") || state.liveLineCount <= state.rows)
        XCTAssertTrue(streamPlain.contains("2 earlier steps"))

        // Complete turn -> emits collapsed fold line + full reply + rounded receipt card with tokens & sparkline
        let doneFrame = state.applyCodexEvent(
            .turnCompleted(usage: CodexTurnUsage(inputTokens: 1200, cachedInputTokens: 200, outputTokens: 642)),
            now: 14.2
        )
        let donePlain = CodexTUIWidth.stripANSI(doneFrame.ansiOutput)
        XCTAssertFalse(state.isRunningTurn)
        XCTAssertTrue(donePlain.contains("╰ 6 steps"))
        XCTAssertTrue(donePlain.contains("● done"))
        XCTAssertTrue(donePlain.contains("1.8k tok"))
        XCTAssertTrue(donePlain.contains("Streaming line number 1"))
        XCTAssertTrue(donePlain.contains("Streaming line number 40"))

        // Ctrl+O toggles expanded step list on historical fold cleanly
        XCTAssertFalse(state.stepsExpanded)
        let expandedFrame = state.handleRawInput(Data([0x0F]), now: 15.0)
        XCTAssertTrue(state.stepsExpanded)
        XCTAssertTrue(CodexTUIWidth.stripANSI(expandedFrame.ansiOutput).contains("pytest test_1.py"))
    }

    func testQueuedFollowUpAnd60msSendNowBounceGuard() {
        var state = CodexTUIState(cols: 80, rows: 24, cwd: "/workspace")
        _ = state.startFrame()
        _ = state.beginTurn(prompt: "turn 1", now: 100.0)

        // Type & submit while turn 1 is running -> queues in outbox (no immediate sendPrompt)
        _ = state.handleRawInput(Data("follow up\r".utf8), now: 100.5)
        XCTAssertEqual(state.outbox.count, 1)
        XCTAssertEqual(state.outbox[0].text, "follow up")

        // Enter within 30ms (< 60ms bounce guard) -> ignored!
        let bounced = state.handleRawInput(Data("\r".utf8), now: 100.53)
        XCTAssertTrue(bounced.actions.isEmpty)
        XCTAssertEqual(state.outbox.count, 1)

        // Enter after 100ms (>= 60ms) -> interrupts active turn and sends queued prompt immediately!
        let sentNow = state.handleRawInput(Data("\r".utf8), now: 100.65)
        XCTAssertEqual(sentNow.actions, [.sendPrompt(text: "follow up", interruptActive: true)])
        XCTAssertTrue(state.outbox.isEmpty)
    }

    func testSlashPaletteCopyOpenLoginResumeAndResize() {
        var state = CodexTUIState(cols: 80, rows: 24, cwd: "/workspace")
        _ = state.startFrame()

        // Typing "/" opens slash palette; Down/Tab/Esc behave cleanly
        let fSlash = state.handleRawInput(Data("/".utf8))
        XCTAssertEqual(state.activePaletteMatches.count, CodexTUISlashCatalog.commands.count)
        XCTAssertTrue(CodexTUIWidth.stripANSI(fSlash.ansiOutput).contains("┌─ commands"))

        _ = state.handleRawInput(Data("\u{1B}[B".utf8)) // Down -> /resume
        XCTAssertEqual(state.paletteSelected, 1)
        _ = state.handleRawInput(Data("\u{1B}".utf8)) // Esc dismisses
        XCTAssertTrue(state.activePaletteMatches.isEmpty)

        // Double slash "//hello" submits literal "/hello"
        _ = state.handleRawInput(Data("\u{15}//hello\r".utf8), now: 200.0)
        XCTAssertEqual(state.items.last, .user(text: "/hello"))

        // Finish assistant reply with code block #1 & link #1
        let reply = "See [Guide](https://example.com/guide)\n```swift\nlet x = 42\n```"
        _ = state.applyCodexEvent(.itemCompleted(.agentMessage(id: "a1", text: reply)), now: 201.0)
        _ = state.applyCodexEvent(.turnCompleted(usage: nil), now: 201.5)

        // /copy 1 copies code block #1; /open 1 opens link #1
        let copyFrame = state.handleRawInput(Data("/copy 1\r".utf8), now: 202.0)
        XCTAssertEqual(copyFrame.actions, [.copyText("let x = 42", notice: "Copied code block #1")])

        let openFrame = state.handleRawInput(Data("/open 1\r".utf8), now: 202.5)
        XCTAssertEqual(openFrame.actions, [.openURL("https://example.com/guide")])

        // /login displays rounded sign-in card
        let loginFrame = state.handleRawInput(Data("/login\r".utf8), now: 203.0)
        XCTAssertEqual(loginFrame.actions, [.startLogin])
        let withCode = state.setLoginOverlay(url: "https://auth.openai.com/codex/device", code: "ABCD-12345", running: true)
        XCTAssertTrue(CodexTUIWidth.stripANSI(withCode.ansiOutput).contains("sign in with ChatGPT"))
        XCTAssertTrue(CodexTUIWidth.stripANSI(withCode.ansiOutput).contains("ABCD-12345"))
        _ = state.dismissLoginOverlay(authenticated: true)

        // Resize clears screen and re-emits at new width
        let resized = state.handleResize(cols: 46, rows: 20)
        XCTAssertEqual(state.cols, 46)
        XCTAssertEqual(state.rows, 20)
        XCTAssertTrue(resized.ansiOutput.contains("\u{1B}[2J\u{1B}[3J\u{1B}[H"))
    }

    func testDefaultModelSlashModelPickerAndRapid30HzBackspaceLatency() {
        var state = CodexTUIState(cols: 80, rows: 24, cwd: "/workspace")
        _ = state.startFrame()
        XCTAssertEqual(state.modelSlug, "gpt-6-astra")
        XCTAssertEqual(state.modelName, "GPT-6-Astra")

        // Feed a dynamic 11-model account catalog to verify scrolling + per-model effort cycling
        let dynModels = (1...11).map { idx -> CodexModelOption in
            if idx == 1 {
                return CodexModelOption(slug: "gpt-6-astra", displayName: "GPT-6-Astra", description: "Flagship", priority: 1, defaultEffort: "medium", supportedEfforts: ["low", "medium", "high"])
            } else if idx == 2 {
                return CodexModelOption(slug: "gpt-5.4", displayName: "GPT-5.4", description: "General", priority: 2, defaultEffort: "low", supportedEfforts: ["low", "medium", "high", "xhigh"])
            }
            return CodexModelOption(slug: "gpt-model-\(idx)", displayName: "GPT-Model-\(idx)", description: "Model \(idx)", priority: idx, defaultEffort: "medium", supportedEfforts: ["low", "medium"])
        }
        _ = state.updateModelCatalog(CodexModelCatalog(source: .accountCache, models: dynModels))

        // /model opens scrollable rounded model picker & requests background catalog refresh
        let openPicker = state.handleRawInput(Data("/model\r".utf8))
        XCTAssertEqual(openPicker.actions, [.requestModelCatalogRefresh])
        let pickerPlain = CodexTUIWidth.stripANSI(openPicker.ansiOutput)
        XCTAssertTrue(pickerPlain.contains("┌─ models"))
        XCTAssertTrue(pickerPlain.contains("account · 11"))
        XCTAssertTrue(pickerPlain.contains("gpt-6-astra"))
        XCTAssertTrue(pickerPlain.contains("effort"))

        // Down -> selects gpt-5.4 (preserves supported medium); Right cycles effort (medium -> high); Enter applies both!
        _ = state.handleRawInput(Data("\u{1B}[B".utf8))
        _ = state.handleRawInput(Data("\u{1B}[C".utf8)) // medium -> high
        let picked = state.handleRawInput(Data("\r".utf8))
        XCTAssertEqual(state.modelSlug, "gpt-5.4")
        XCTAssertEqual(state.modelName, "GPT-5.4")
        XCTAssertEqual(state.reasoningEffort, "high")
        XCTAssertEqual(picked.actions, [.selectModel(slug: "gpt-5.4", effort: "high")])
        let pickedPlain = CodexTUIWidth.stripANSI(picked.ansiOutput)
        XCTAssertTrue(pickedPlain.contains("GPT-5.4 · high"))

        // Direct `/effort low` updates reasoning effort on active model
        let effLow = state.handleRawInput(Data("/effort low\r".utf8))
        XCTAssertEqual(state.reasoningEffort, "low")
        XCTAssertEqual(effLow.actions, [.selectModel(slug: "gpt-5.4", effort: "low")])

        // Direct `/model gpt-6-astra high` switches both model and effort in one command
        let back = state.handleRawInput(Data("/model gpt-6-astra high\r".utf8))
        XCTAssertEqual(state.modelSlug, "gpt-6-astra")
        XCTAssertEqual(state.reasoningEffort, "high")
        XCTAssertEqual(back.actions, [.selectModel(slug: "gpt-6-astra", effort: "high")])

        // `/effort default` clears explicit effort override
        let effReset = state.handleRawInput(Data("/effort default\r".utf8))
        XCTAssertNil(state.reasoningEffort)
        XCTAssertEqual(effReset.actions, [.selectModel(slug: "gpt-6-astra", effort: nil)])

        // 30 consecutive rapid Backspace (0x7F) repeats delete cleanly at < 1.0 ms avg
        _ = state.handleRawInput(Data("012345678901234567890123456789".utf8))
        XCTAssertEqual(state.editor.value.count, 30)
        let t0 = Date()
        for _ in 0..<30 {
            _ = state.handleRawInput(Data([0x7F]))
        }
        let elapsedMs = Date().timeIntervalSince(t0) * 1000.0
        XCTAssertEqual(state.editor.value, "")
        XCTAssertLessThan(elapsedMs / 30.0, 1.0, "Per-backspace redraw exceeded 1 ms (\(elapsedMs / 30.0) ms)")
    }

    func testDoubleErrorAndTurnFailedDeduplicatesErrorLineAndReceipt() {
        var state = CodexTUIState(cols: 80, rows: 24, cwd: "/workspace")
        _ = state.startFrame()
        _ = state.beginTurn(prompt: "test unsupported model", now: 100.0)

        let errMsg = "The 'gpt-6.1-terra' model is not supported when using Codex with a ChatGPT account."
        let f1 = state.applyCodexEvent(.error(message: errMsg), now: 120.3)
        let plain1 = CodexTUIWidth.stripANSI(f1.ansiOutput)
        let unwrapped1 = plain1.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        XCTAssertTrue(unwrapped1.contains(errMsg))
        XCTAssertTrue(plain1.contains("failed"))
        XCTAssertFalse(state.isRunningTurn)

        // Codex CLI immediately emits trailing `turn.failed` with the identical message -> MUST be suppressed!
        let f2 = state.applyCodexEvent(.turnFailed(message: errMsg), now: 120.35)
        XCTAssertEqual(f2.ansiOutput, "")
        XCTAssertTrue(f2.actions.isEmpty)

        let errorItems = state.items.filter { if case .error = $0 { return true }; return false }
        let receiptItems = state.items.filter { if case .receipt = $0 { return true }; return false }
        XCTAssertEqual(errorItems.count, 1, "Expected exactly 1 error item, got \(errorItems.count)")
        XCTAssertEqual(receiptItems.count, 1, "Expected exactly 1 failed receipt, got \(receiptItems.count)")

        // Starting a new turn clears dedupe so a fresh error on Turn 2 renders once cleanly.
        _ = state.beginTurn(prompt: "retry", now: 130.0)
        let f3 = state.applyCodexEvent(.turnFailed(message: errMsg), now: 131.5)
        let unwrapped3 = CodexTUIWidth.stripANSI(f3.ansiOutput).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        XCTAssertTrue(unwrapped3.contains(errMsg))
        let errorItems2 = state.items.filter { if case .error = $0 { return true }; return false }
        XCTAssertEqual(errorItems2.count, 2)
    }

    func testMultilineBashCommandNeverCorruptsLiveLinesOrWidthAndFoldPolishOnProbeExit1() {
        // 1. CodexEventParser.cleanShellCommand sanitizes multi-line bash heredocs to a clean single line
        let multilineRaw = "/bin/sh -lc 'python3 - <<\'PY\'\nimport json\nprint(1)\nPY'"
        let cleaned = CodexEventParser.cleanShellCommand(multilineRaw)
        XCTAssertFalse(cleaned.contains("\n"))
        XCTAssertFalse(cleaned.contains("\r"))
        XCTAssertTrue(cleaned.contains("python3 - <<'PY' import json print(1) PY"))

        // 2. Feeding raw multi-line command_execution directly into CodexTUIState preserves ironclad liveLineCount & width!
        var state = CodexTUIState(cols: 76, rows: 24, cwd: "/workspace")
        _ = state.startFrame()
        _ = state.beginTurn(prompt: "draw omarchy", now: 100.0)

        let rawMultilineCmd = "python3 - <<'PY'\nimport json\n\tprint(1)\r\nPY"
        let workingFrame = state.applyCodexEvent(
            .itemStarted(.commandExecution(id: "c1", command: rawMultilineCmd, output: "", exitCode: nil, status: .inProgress)),
            now: 101.0
        )
        XCTAssertFalse(workingFrame.ansiOutput.isEmpty)

        let builtDuringTurn = state.buildLiveLines()
        XCTAssertEqual(state.liveLineCount, builtDuringTurn.lines.count, "liveLineCount must match built.lines.count exactly")
        for (idx, line) in builtDuringTurn.lines.enumerated() {
            XCTAssertFalse(line.contains("\n"), "Live line \(idx) must never contain embedded LF")
            XCTAssertFalse(line.contains("\r"), "Live line \(idx) must never contain embedded CR")
            let plain = CodexTUIWidth.stripANSI(line)
            XCTAssertLessThanOrEqual(CodexTUIWidth.displayWidth(plain), state.cols, "Live line \(idx) exceeded cols: \(plain)")
        }
        // Verify working card borders stayed intact on every row containing the command
        let plainWorking = builtDuringTurn.lines.map(CodexTUIWidth.stripANSI)
        XCTAssertTrue(plainWorking.contains { $0.contains("── working · 1 step") })
        XCTAssertTrue(plainWorking.contains { $0.contains("python3 - <<'PY'") })

        // 3. Exploratory probe step exits with code 1, followed by succeeded turn.completed ->
        //    eraseLiveRegion matches exact liveLineCount AND fold line does NOT emit conflicting red ✗ above green ● done!
        let prevLiveCount = state.liveLineCount
        _ = state.applyCodexEvent(
            .itemCompleted(.commandExecution(id: "c1", command: rawMultilineCmd, output: "", exitCode: 1, status: .failed)),
            now: 102.0
        )
        _ = state.applyCodexEvent(.itemCompleted(.agentMessage(id: "a1", text: "All done!")), now: 102.5)
        let doneFrame = state.applyCodexEvent(.turnCompleted(usage: nil), now: 103.0)

        let expectedRewind = String(repeating: "\u{1B}[2K\u{1B}[1A", count: max(0, prevLiveCount - 1))
        XCTAssertTrue(doneFrame.ansiOutput.contains(expectedRewind), "eraseLiveRegion must rewind exact liveLineCount - 1 rows")
        let builtAfterDone = state.buildLiveLines()
        XCTAssertEqual(state.liveLineCount, builtAfterDone.lines.count)
        for line in builtAfterDone.lines {
            XCTAssertFalse(line.contains("\n"))
            XCTAssertFalse(line.contains("\r"))
        }

        // Fold line for succeeded turn with an exploratory probe error must NOT show red ✗ above green ● done!
        let foldLinePlain = CodexTUIWidth.stripANSI(doneFrame.ansiOutput)
        XCTAssertTrue(foldLinePlain.contains("╰ "))
        XCTAssertTrue(foldLinePlain.contains("● done"))
        XCTAssertFalse(foldLinePlain.contains("✗"), "Succeeded turn fold line must not render conflicting red ✗ above ● done")
    }

    func testGPT63AstraAndPersistentEffortRenderInPickerAndComposerHeader() {
        var state = CodexTUIState(cols: 48, rows: 24, cwd: "/workspace", model: "gpt-6.3-astra", tints: .ansi16)
        state.updateModelCatalog(CodexModelCatalog.fallback)
        let _ = state.handleRawInput(Data("/model\r".utf8))
        let pickerPlain = CodexTUIWidth.stripANSI(state.buildLiveLines().lines.joined(separator: "\n"))
        XCTAssertTrue(pickerPlain.contains("GPT-6.3-Astra"), "Expected GPT-6.3-Astra in picker:\n\(pickerPlain)")
        XCTAssertTrue(pickerPlain.contains("persistent"), "Expected persistent effort visible even at 48 cols:\n\(pickerPlain)")

        let switched = state.handleRawInput(Data("\u{1B}/model gpt-6.3-astra persistent\r".utf8))
        XCTAssertEqual(state.modelSlug, "gpt-6.3-astra")
        XCTAssertEqual(state.reasoningEffort, "persistent")
        XCTAssertTrue(switched.actions.contains(.selectModel(slug: "gpt-6.3-astra", effort: "persistent")))
        let headerPlain = CodexTUIWidth.stripANSI(state.buildLiveLines().lines.joined(separator: "\n"))
        XCTAssertTrue(headerPlain.contains("codex · GPT-6.3-Astra · persistent"), "Expected header with GPT-6.3-Astra · persistent:\n\(headerPlain)")
    }

    func testDelightfulCraftHeroAnimationFreezeReceiptsRibbonAndLightDarkThemes() throws {
        let darkPalette = try OmarchyPalette("""
        background = "#1a1b26"
        foreground = "#c0caf5"
        accent = "#7aa2f7"
        color0 = "#15161e"
        color1 = "#f7768e"
        color2 = "#9ece6a"
        color3 = "#e0af68"
        color4 = "#7aa2f7"
        color5 = "#bb9af7"
        color6 = "#7dcfff"
        color7 = "#a9b1d6"
        color8 = "#414868"
        color9 = "#f7768e"
        color10 = "#9ece6a"
        color11 = "#e0af68"
        color12 = "#7aa2f7"
        color13 = "#bb9af7"
        color14 = "#7dcfff"
        color15 = "#c0caf5"
        """)
        let lightPalette = try OmarchyPalette("""
        background = "#faf4ed"
        foreground = "#575279"
        accent = "#907aa9"
        color0 = "#f2e9e1"
        color1 = "#b4637a"
        color2 = "#286983"
        color3 = "#ea9d34"
        color4 = "#56949f"
        color5 = "#907aa9"
        color6 = "#d7827e"
        color7 = "#575279"
        color8 = "#9893a5"
        color9 = "#b4637a"
        color10 = "#286983"
        color11 = "#ea9d34"
        color12 = "#56949f"
        color13 = "#907aa9"
        color14 = "#d7827e"
        color15 = "#575279"
        """)
        XCTAssertFalse(darkPalette.light)
        XCTAssertTrue(lightPalette.light)

        var state = CodexTUIState(
            cols: 96,
            rows: 26,
            cwd: "/workspace",
            model: "gpt-6.3-astra",
            reasoningEffort: "high",
            catalog: .fallback,
            tints: CodexTUITints(palette: darkPalette)
        )

        // 1. Fresh start renders living CODEX block wordmark + 24-bit aurora shader + metadata + session hairline
        let start = state.startFrame()
        XCTAssertTrue(state.heroLive)
        XCTAssertTrue(state.isHeroAnimating)
        XCTAssertTrue(start.ansiOutput.contains("\u{1B}[38;2;"), "Hero header must emit 24-bit aurora shader")
        let startPlain = CodexTUIWidth.stripANSI(start.ansiOutput)
        XCTAssertTrue(startPlain.contains("█▀▀▀ █▀▀█ █▀▀▄ █▀▀▀ █  █"))
        XCTAssertTrue(startPlain.contains("GPT-6.3-Astra · high"))
        XCTAssertTrue(startPlain.contains("Arch Linux · riscv64"))
        XCTAssertTrue(startPlain.contains("OPad · ~/ipad"))
        XCTAssertTrue(startPlain.contains("Arch Linux · riscv64 · 0.177.1"))
        XCTAssertTrue(startPlain.contains("OPad ─┐"))
        XCTAssertTrue(startPlain.contains("── session"))
        XCTAssertTrue(startPlain.contains("┌─ codex · GPT-6.3-Astra · high"))
        XCTAssertTrue(startPlain.contains("└─"))
        XCTAssertFalse(startPlain.contains("╭─"), "Must use sharp ┌─ borders, not rounded ╭─")

        // 2. Advancing tick animates hero shader phase smoothly before first prompt
        let tick1 = state.advanceTick()
        XCTAssertTrue(state.heroLive)
        XCTAssertNotEqual(tick1.ansiOutput, start.ansiOutput)
        for line in state.buildLiveLines().lines {
            XCTAssertFalse(line.contains("\n"))
            XCTAssertFalse(line.contains("\r"))
            XCTAssertLessThanOrEqual(CodexTUIWidth.displayWidth(CodexTUIWidth.stripANSI(line)), state.cols)
        }

        // 3. First prompt freezes hero header ONCE into static history + emits ┃ user band + working mini-aurora ribbon + Braille spinner
        let sent = state.handleRawInput(Data("audit perf\r".utf8), now: 50.0)
        XCTAssertFalse(state.heroLive)
        XCTAssertFalse(state.isHeroAnimating)
        let headerItems = state.items.filter { if case .header = $0 { return true }; return false }
        XCTAssertEqual(headerItems.count, 1, "Hero header must freeze into static history exactly once")
        let sentPlain = CodexTUIWidth.stripANSI(sent.ansiOutput)
        XCTAssertTrue(sentPlain.contains("┃  audit perf"), "User band must have ┃ accent left bar")
        XCTAssertTrue(sent.ansiOutput.contains("\u{1B}[38;2;"), "Working status must emit 10-cell 24-bit mini-aurora ribbon")
        XCTAssertTrue(sentPlain.contains("Thinking…"))
        XCTAssertTrue(sentPlain.contains("⠙"))

        // 4. Tool step renders hairline working header + color-coded badge + right-aligned duration
        _ = state.applyCodexEvent(
            .itemStarted(.commandExecution(id: "s1", command: "opad-ctl state", output: "", exitCode: nil, status: .inProgress)),
            now: 50.5
        )
        let workingStep = state.applyCodexEvent(
            .itemCompleted(.commandExecution(id: "s1", command: "opad-ctl state", output: "ok", exitCode: 0, status: .completed)),
            now: 50.9
        )
        let stepPlain = CodexTUIWidth.stripANSI(workingStep.ansiOutput)
        XCTAssertTrue(stepPlain.contains("── working · 1 step"))
        XCTAssertTrue(stepPlain.contains("0.4s ✓"))

        // 5. Assistant completion uses ◆ diamond + single-line editorial hairline done receipt (zero hollow box!)
        _ = state.applyCodexEvent(.itemCompleted(.agentMessage(id: "a1", text: "Looks great.")), now: 51.5)
        let done = state.applyCodexEvent(
            .turnCompleted(usage: CodexTurnUsage(inputTokens: 12_000, cachedInputTokens: 0, outputTokens: 2_200)),
            now: 52.4
        )
        let donePlain = CodexTUIWidth.stripANSI(done.ansiOutput)
        XCTAssertTrue(donePlain.contains("◆ Looks great."), "Assistant lead marker must be ◆")
        XCTAssertTrue(donePlain.contains("── ● done · 2.4s · 1 step · 14.2k tok ·"))
        XCTAssertTrue(donePlain.contains("GPT-6.3-Astra"))

        // 6. Failure receipt renders crisp red hairline
        _ = state.beginTurn(prompt: "fail test", now: 60.0)
        let fail = state.applyCodexEvent(.turnFailed(message: "timeout"), now: 62.1)
        let failPlain = CodexTUIWidth.stripANSI(fail.ansiOutput)
        XCTAssertTrue(failPlain.contains("── ✗ failed · 2.1s"))

        // 7. Model switch emits sleek ◆ Switched to badge; /clear revives living hero
        let sw = state.handleRawInput(Data("/model gpt-6.3-astra persistent\r".utf8))
        XCTAssertTrue(CodexTUIWidth.stripANSI(sw.ansiOutput).contains("◆ Switched to GPT-6.3-Astra · persistent"))
        _ = state.handleRawInput(Data("/clear\r".utf8))
        XCTAssertTrue(state.heroLive)
        XCTAssertTrue(state.isHeroAnimating)

        // 8. Light theme + narrow split widths stay strictly <= cols with zero crashes
        for width in [100, 72, 48, 28] {
            var lightState = CodexTUIState(
                cols: width,
                rows: 20,
                cwd: "/workspace",
                model: "gpt-6.3-astra",
                reasoningEffort: "low",
                catalog: .fallback,
                tints: CodexTUITints(palette: lightPalette)
            )
            _ = lightState.startFrame()
            for line in lightState.buildLiveLines().lines {
                XCTAssertFalse(line.contains("\n"))
                XCTAssertFalse(line.contains("\r"))
                XCTAssertLessThanOrEqual(
                    CodexTUIWidth.displayWidth(CodexTUIWidth.stripANSI(line)),
                    width,
                    "Light theme hero/composer exceeded width \(width): \(CodexTUIWidth.stripANSI(line))"
                )
            }
            _ = lightState.beginTurn(prompt: "hello", now: 10.0)
            for line in lightState.buildLiveLines().lines {
                XCTAssertLessThanOrEqual(
                    CodexTUIWidth.displayWidth(CodexTUIWidth.stripANSI(line)),
                    width,
                    "Light theme working ribbon exceeded width \(width): \(CodexTUIWidth.stripANSI(line))"
                )
            }
        }
    }

    // MARK: - Bottom-Anchored Composer (Sticky liveFloor + Scrolled-Thread Refill + Exact Visual Rows)

    func testBottomAnchorFreshNewClearAndShortThreadExpandShrink() {
        let rows = 24
        var state = CodexTUIState(cols: 80, rows: rows, cwd: "/workspace", model: "gpt-6.3-astra", catalog: .fallback, tints: .ansi16)

        // 1. Fresh start pins composer dead-flush on row `rows` (bottom border on index rows - 1)
        _ = state.startFrame()
        let fresh = state.buildLiveLines()
        XCTAssertEqual(fresh.lines.count, rows)
        XCTAssertTrue(CodexTUIWidth.stripANSI(fresh.lines[rows - 1]).contains("└─"))
        XCTAssertTrue(CodexTUIWidth.stripANSI(fresh.lines[rows - 1]).contains("─┘"))

        // 2. Short thread (`staticLineCount < rows`): opening & closing /model expands upward & shrinks downward with zero drift
        _ = state.beginTurn(prompt: "hello", now: 1.0)
        _ = state.applyCodexEvent(.itemCompleted(.agentMessage(id: "a1", text: "hi there")), now: 1.5)
        _ = state.applyCodexEvent(.turnCompleted(usage: nil), now: 2.0)
        XCTAssertLessThan(state.staticLineCount, rows)
        XCTAssertEqual(state.staticLineCount + state.liveLineCount, rows)

        _ = state.handleRawInput(Data("/model\r".utf8))
        let withPicker = state.buildLiveLines()
        XCTAssertTrue(CodexTUIWidth.stripANSI(withPicker.lines.last ?? "").contains("└─"))
        _ = state.handleRawInput(Data("\u{1B}".utf8)) // Esc closes /model
        XCTAssertEqual(state.staticLineCount + state.liveLineCount, rows)
        XCTAssertTrue(CodexTUIWidth.stripANSI(state.buildLiveLines().lines.last ?? "").contains("└─"))

        // Multi-line typing (Shift+Enter) expands upward and Backspace shrinks downward while staying pinned to row `rows`
        _ = state.handleRawInput(Data("line1\u{1B}[13;2uline2\u{1B}[13;2uline3".utf8))
        XCTAssertEqual(state.staticLineCount + state.liveLineCount, rows)
        _ = state.handleRawInput(Data(repeating: 0x7F, count: 17))
        XCTAssertEqual(state.staticLineCount + state.liveLineCount, rows)

        // 3. /new and /clear restore fresh hero + bottom-anchored composer at index rows - 1
        _ = state.handleRawInput(Data("/new\r".utf8))
        let afterNew = state.buildLiveLines()
        XCTAssertEqual(afterNew.lines.count, rows)
        XCTAssertEqual(state.liveFloor, 4)
        XCTAssertTrue(CodexTUIWidth.stripANSI(afterNew.lines[rows - 1]).contains("└─"))

        _ = state.handleRawInput(Data("/clear\r".utf8))
        let afterClear = state.buildLiveLines()
        XCTAssertEqual(afterClear.lines.count, rows)
        XCTAssertTrue(CodexTUIWidth.stripANSI(afterClear.lines[rows - 1]).contains("└─"))
    }

    func testLongScrolledThreadRefillsOnOverlayCloseTurnCompleteAndPinsFloorOnBackspace() {
        let rows = 20
        var state = CodexTUIState(cols: 76, rows: rows, cwd: "/workspace", model: "gpt-6.3-astra", catalog: .fallback, tints: .ansi16)
        _ = state.startFrame()

        // Push static history well past `rows` (20) so thread is scrolled
        for i in 1...6 {
            _ = state.beginTurn(prompt: "turn \(i)", now: Double(i * 10))
            _ = state.applyCodexEvent(.itemCompleted(.agentMessage(id: "m\(i)", text: "reply line \(i)a\nreply line \(i)b")), now: Double(i * 10 + 1))
            _ = state.applyCodexEvent(.turnCompleted(usage: nil), now: Double(i * 10 + 2))
        }
        XCTAssertGreaterThan(state.staticLineCount, rows, "Thread must be scrolled beyond viewport")
        XCTAssertEqual(state.liveLineCount, 4)
        XCTAssertEqual(state.liveFloor, 4)

        // 1. Open /model overlay on scrolled thread (grows liveFloor) -> Esc triggers atomic scrolled-thread refill
        _ = state.handleRawInput(Data("/model\r".utf8))
        XCTAssertGreaterThan(state.liveFloor, 8)
        let closedModel = state.handleRawInput(Data("\u{1B}".utf8))
        XCTAssertTrue(closedModel.ansiOutput.contains(CodexTUIState.syncStart))
        XCTAssertTrue(closedModel.ansiOutput.contains("\u{1B}[2J\u{1B}[3J\u{1B}[H"), "Closing /model on scrolled thread must refill chat area")
        XCTAssertTrue(closedModel.ansiOutput.contains(CodexTUIState.syncEnd))
        XCTAssertEqual(state.liveLineCount, 4, "Refilled composer must have zero stranded blank spacer")
        XCTAssertEqual(state.liveFloor, 4)
        XCTAssertTrue(CodexTUIWidth.stripANSI(state.buildLiveLines().lines.last ?? "").contains("└─"))

        // 2. Open `/` slash palette on scrolled thread -> Esc triggers atomic scrolled-thread refill
        _ = state.handleRawInput(Data("/".utf8))
        XCTAssertGreaterThan(state.liveFloor, 8)
        let closedSlash = state.handleRawInput(Data("\u{1B}".utf8))
        XCTAssertTrue(closedSlash.ansiOutput.contains("\u{1B}[2J\u{1B}[3J\u{1B}[H"), "Closing / palette on scrolled thread must refill chat area")
        XCTAssertEqual(state.liveLineCount, 4)
        _ = state.handleRawInput(Data([0x7F])) // delete "/"

        // 3. Tool-heavy turn with multiple live steps + streaming text completing into compact fold + receipt refills cleanly
        _ = state.beginTurn(prompt: "run diagnostics", now: 100.0)
        for s in 1...4 {
            _ = state.applyCodexEvent(
                .itemStarted(.commandExecution(id: "t\(s)", command: "check_\(s) --all", output: "", exitCode: nil, status: .inProgress)),
                now: 100.0 + Double(s) * 0.2
            )
            _ = state.applyCodexEvent(
                .itemCompleted(.commandExecution(id: "t\(s)", command: "check_\(s) --all", output: "ok", exitCode: 0, status: .completed)),
                now: 100.0 + Double(s) * 0.2 + 0.1
            )
        }
        _ = state.applyCodexEvent(
            .itemUpdated(.agentMessage(id: "final", text: (1...8).map { "stream \($0)" }.joined(separator: "\n"))),
            now: 102.0
        )
        XCTAssertGreaterThan(state.liveFloor, 12)
        // Complete with a compact 1-line final answer -> huge live-region shrink -> scrolled refill!
        _ = state.applyCodexEvent(.itemCompleted(.agentMessage(id: "final", text: "All checks green.")), now: 102.5)
        let doneRefill = state.applyCodexEvent(.turnCompleted(usage: nil), now: 103.0)
        XCTAssertTrue(doneRefill.ansiOutput.contains("\u{1B}[2J\u{1B}[3J\u{1B}[H"), "Tool-heavy turn collapsing on scrolled thread must refill cleanly")
        XCTAssertEqual(state.liveLineCount, 4)
        XCTAssertEqual(state.liveFloor, 4)
        XCTAssertTrue(CodexTUIWidth.stripANSI(state.buildLiveLines().lines.last ?? "").contains("└─"))

        // 4. Multi-line composer growing to 6 lines and backspacing down to 1 line keeps liveFloor pinning composer to row `rows`
        _ = state.handleRawInput(Data("a\u{1B}[13;2ub\u{1B}[13;2uc\u{1B}[13;2ud\u{1B}[13;2ue\u{1B}[13;2uf".utf8))
        let grownHeight = state.liveLineCount
        XCTAssertEqual(grownHeight, 9) // 1 blank + 2 borders + 6 editor rows
        XCTAssertEqual(state.liveFloor, 9)

        // Backspace back down to 1 line: must NOT fullRedraw per keystroke AND must keep liveLineCount == liveFloor (9) with composer at bottom!
        let shrunk = state.handleRawInput(Data(repeating: 0x7F, count: 10))
        XCTAssertFalse(shrunk.ansiOutput.contains("\u{1B}[2J\u{1B}[3J\u{1B}[H"), "Keystroke backspace must stay smooth without full redraw")
        XCTAssertEqual(state.liveFloor, 9)
        XCTAssertEqual(state.liveLineCount, 9, "Sticky liveFloor must hold erased height so composer never floats mid-screen")
        let builtAfterBackspace = state.buildLiveLines()
        XCTAssertEqual(builtAfterBackspace.lines.count, 9)
        XCTAssertTrue(CodexTUIWidth.stripANSI(builtAfterBackspace.lines.last ?? "").contains("└─"), "Composer bottom border must remain on the final row")
    }

    func testVisualRowCountTracksSoftWrappedStaticLines() {
        XCTAssertEqual(CodexTUIState.visualRowCount(of: "", cols: 40), 1)
        XCTAssertEqual(CodexTUIState.visualRowCount(of: String(repeating: "a", count: 40), cols: 40), 1)
        XCTAssertEqual(CodexTUIState.visualRowCount(of: String(repeating: "a", count: 41), cols: 40), 2)
        XCTAssertEqual(CodexTUIState.visualRowCount(of: "\u{1B}[36m" + String(repeating: "x", count: 85) + "\u{1B}[0m", cols: 40), 3)

        // Verify a long unbroken URL in a static assistant reply advances staticLineCount by its exact wrapped visual rows
        var state = CodexTUIState(cols: 40, rows: 30, cwd: "/workspace", tints: .ansi16)
        _ = state.startFrame()
        let before = state.staticLineCount
        let longToken = "https://example.com/" + String(repeating: "segment/", count: 12)
        _ = state.beginTurn(prompt: "link", now: 1.0)
        _ = state.applyCodexEvent(.itemCompleted(.agentMessage(id: "u1", text: longToken)), now: 2.0)
        _ = state.applyCodexEvent(.turnCompleted(usage: nil), now: 3.0)
        XCTAssertGreaterThan(state.staticLineCount - before, 10)
        XCTAssertEqual(state.staticLineCount + state.liveLineCount, 30, "Exact visual row counting must keep total height pinned to rows without overshooting")
    }

    func testOPadDeviceLabelInHeroHeaderAndComposerBorder() {
        // Home cwd (~ / /root) shows `OPad · Arch Linux · riscv64` in hero and `OPad` on composer right edge
        var homeState = CodexTUIState(cols: 92, rows: 24, cwd: "/root", model: "gpt-6.3-astra", reasoningEffort: "high", catalog: .fallback, tints: .ansi16)
        let homePlain = CodexTUIWidth.stripANSI(homeState.startFrame().ansiOutput)
        XCTAssertTrue(homePlain.contains("OPad · Arch Linux · riscv64"), "Expected OPad · Arch Linux · riscv64:\n\(homePlain)")
        XCTAssertTrue(homePlain.contains("on-device · 0.177.1"))
        XCTAssertTrue(homePlain.contains("OPad ─┐"), "Composer top-right border must display OPad:\n\(homePlain)")
        XCTAssertFalse(homePlain.contains(" ~ ─┐"), "Composer top-right border must never display bare ~")

        // Narrow home width shows `OPad · Arch Linux`
        var narrowHome = CodexTUIState(cols: 54, rows: 20, cwd: "~", model: "gpt-6.3-astra", catalog: .fallback, tints: .ansi16)
        let narrowPlain = CodexTUIWidth.stripANSI(narrowHome.startFrame().ansiOutput)
        XCTAssertTrue(narrowPlain.contains("OPad · Arch Linux"), "Expected narrow OPad · Arch Linux:\n\(narrowPlain)")

        // Non-home cwd shows `OPad · <cwd>` in hero while keeping `OPad` on composer top-right edge
        var projState = CodexTUIState(cols: 92, rows: 24, cwd: "/workspace/Sites/demo", model: "gpt-6.3-astra", catalog: .fallback, tints: .ansi16)
        let projPlain = CodexTUIWidth.stripANSI(projState.startFrame().ansiOutput)
        XCTAssertTrue(projPlain.contains("OPad · ~/ipad/Sites/demo"), "Expected folder context in hero:\n\(projPlain)")
        XCTAssertTrue(projPlain.contains("OPad ─┐"), "Composer top-right must stay OPad:\n\(projPlain)")
    }

    func testDoneReceiptHairlineNoSparklineAndUniformPadding() {
        var state = CodexTUIState(cols: 92, rows: 30, cwd: "/root", model: "gpt-6.3-astra", reasoningEffort: "high", catalog: .fallback, tints: .ansi16)
        _ = state.startFrame()
        _ = state.beginTurn(prompt: "check padding", now: 10.0)
        // Skewed step durations that previously produced an uneven ▁▁▁█ sparkline
        _ = state.applyCodexEvent(.itemStarted(.commandExecution(id: "s1", command: "ls", output: "", exitCode: nil, status: .inProgress)), now: 10.1)
        _ = state.applyCodexEvent(.itemCompleted(.commandExecution(id: "s1", command: "ls", output: "ok", exitCode: 0, status: .completed)), now: 10.2)
        _ = state.applyCodexEvent(.itemStarted(.commandExecution(id: "s2", command: "build", output: "", exitCode: nil, status: .inProgress)), now: 10.3)
        _ = state.applyCodexEvent(.itemCompleted(.commandExecution(id: "s2", command: "build", output: "ok", exitCode: 0, status: .completed)), now: 58.3)
        // Assistant text with trailing blank lines should trim cleanly to uniform 1-blank-line padding
        _ = state.applyCodexEvent(.itemCompleted(.agentMessage(id: "a1", text: "All done.\n\n\n")), now: 58.4)
        let doneFrame = state.applyCodexEvent(.turnCompleted(usage: CodexTurnUsage(inputTokens: 200_000, cachedInputTokens: 0, outputTokens: 24_400)), now: 58.5)
        let plain = CodexTUIWidth.stripANSI(doneFrame.ansiOutput)

        XCTAssertTrue(plain.contains("── ● done · 48.5s · 2 steps · 224.4k tok · GPT-6.3-Astra"), "Expected crisp hairline done receipt:\n\(plain)")
        for blockChar in ["▁", "▂", "▃", "▄", "▅", "▆", "▇", "█"] {
            XCTAssertFalse(plain.contains(blockChar), "Receipt hairline must not contain sparkline block \(blockChar):\n\(plain)")
        }

        // Verify exact 1-blank-line spacing between assistant reply and receipt (no double blank lines)
        let doneLines = plain.components(separatedBy: "\r\n")
        let replyIdx = doneLines.firstIndex { $0.contains("All done.") }
        let receiptIdx = doneLines.firstIndex { $0.contains("── ● done") }
        XCTAssertNotNil(replyIdx)
        XCTAssertNotNil(receiptIdx)
        if let rIdx = replyIdx, let recIdx = receiptIdx {
            XCTAssertEqual(recIdx - rIdx, 2, "Expected exactly 1 blank line between assistant reply and done hairline:\n\(plain)")
            XCTAssertEqual(CodexTUIWidth.displayWidth(doneLines[recIdx]), state.cardWidth + 1, "Hairline receipt should align to cardWidth")
        }

        // Verify consecutive turns have uniform single-blank-line spacing with no double-blank gaps
        _ = state.beginTurn(prompt: "second turn", now: 130.0)
        _ = state.applyCodexEvent(.itemCompleted(.agentMessage(id: "a2", text: "Second reply.\n\n")), now: 131.0)
        let secondDone = state.applyCodexEvent(.turnCompleted(usage: nil), now: 131.5)
        let secondPlain = CodexTUIWidth.stripANSI(secondDone.ansiOutput)
        let secondLines = secondPlain.components(separatedBy: "\r\n")
        let reply2Idx = secondLines.firstIndex { $0.contains("Second reply.") }
        let receipt2Idx = secondLines.firstIndex { $0.contains("── ● done") }
        XCTAssertNotNil(reply2Idx)
        XCTAssertNotNil(receipt2Idx)
        if let r2 = reply2Idx, let rec2 = receipt2Idx {
            XCTAssertEqual(rec2 - r2, 2, "Expected exactly 1 blank line between second reply and done hairline:\n\(secondPlain)")
        }
    }

    func testSplitLivePaneKeepsComposerPinnedWithoutTouchingTranscript() {
        var state = CodexTUIState(
            cols: 88,
            rows: 26,
            cwd: "/root",
            model: "gpt-6.3-astra",
            reasoningEffort: "high",
            catalog: .fallback,
            tints: .ansi16,
            splitLivePane: true
        )

        // 1. Start frame: hero only in transcript, pinned 3-row composer in livePaneANSI with explicit inverse caret
        let start = state.startFrame()
        let startTranscript = CodexTUIWidth.stripANSI(start.ansiOutput)
        let startLive = CodexTUIWidth.stripANSI(start.livePaneANSI)
        XCTAssertTrue(start.scrollTranscriptToBottom)
        XCTAssertTrue(startTranscript.contains("OPad · Arch Linux · riscv64"), "Top transcript must render hero header")
        XCTAssertFalse(startTranscript.contains("OPad ─┐"), "Top transcript must NOT render composer in split mode")
        XCTAssertEqual(start.livePaneRows, 3)
        XCTAssertTrue(startLive.contains("OPad ─┐"), "Bottom pinned pane must render OPad composer")
        XCTAssertTrue(startLive.contains("└─"), "Bottom pinned pane must render composer bottom border")
        XCTAssertFalse(start.livePaneANSI.hasSuffix("\r\n"), "Bottom pinned pane must not end with trailing newline")
        XCTAssertTrue(start.livePaneANSI.contains("\u{1B}[1;7;35m"), "Pinned pane must draw explicit accent inverse caret cell")

        // 2. Typing updates only the bottom pinned pane (transcript untouched!)
        let typed = state.handleRawInput(Data("hello".utf8))
        XCTAssertEqual(typed.ansiOutput, "", "Typing in composer must not write to top transcript")
        XCTAssertEqual(typed.livePaneRows, 3)
        XCTAssertTrue(CodexTUIWidth.stripANSI(typed.livePaneANSI).contains("hello"))
        XCTAssertTrue(typed.livePaneANSI.contains("\u{1B}[1;7;35m"))

        // 3. Opening /model grows bottom pane while leaving top transcript 100% untouched
        _ = state.handleRawInput(Data(repeating: 0x7F, count: 5))
        let openModel = state.handleRawInput(Data("/model\r".utf8))
        XCTAssertEqual(openModel.ansiOutput, "", "Opening /model must not touch or clear transcript scrollback")
        XCTAssertGreaterThan(openModel.livePaneRows, 5)
        XCTAssertTrue(CodexTUIWidth.stripANSI(openModel.livePaneANSI).contains("effort:"))

        // Height-only resize (triggered when pinned pane grows) must NEVER clear transcript!
        let heightResize = state.handleResize(cols: 88, rows: 16)
        XCTAssertEqual(heightResize.ansiOutput, "", "Height-only resize in split mode must never clear or redraw transcript")
        XCTAssertEqual(state.rows, 16)

        // Pressing Esc closes /model and shrinks bottom pane back to 3 rows with zero transcript output
        let closeModel = state.handleRawInput(Data([0x1B]))
        XCTAssertEqual(closeModel.ansiOutput, "", "Closing /model must not touch transcript")
        XCTAssertEqual(closeModel.livePaneRows, 3)

        // 4. Submitting a prompt snaps transcript to bottom, commits user prompt to transcript, shows working ribbon in pinned pane
        let turnStart = state.beginTurn(prompt: "summarize repo", now: 50.0)
        XCTAssertTrue(turnStart.scrollTranscriptToBottom)
        let turnTranscript = CodexTUIWidth.stripANSI(turnStart.ansiOutput)
        XCTAssertTrue(turnTranscript.contains("summarize repo"))
        XCTAssertGreaterThan(turnStart.livePaneRows, 3)
        let turnLive = CodexTUIWidth.stripANSI(turnStart.livePaneANSI)
        XCTAssertTrue(turnLive.contains("esc to stop"), "Working ribbon should render in pinned pane")
        XCTAssertTrue(turnLive.contains("OPad ─┐"), "Composer remains pinned during active turn")

        // 5. Streaming assistant reply goes to transcript; completion commits hairline receipt without sparkline
        let stream = state.applyCodexEvent(.itemUpdated(.agentMessage(id: "m1", text: "Streaming answer...")), now: 51.0)
        XCTAssertTrue(CodexTUIWidth.stripANSI(stream.ansiOutput).contains("Streaming answer..."))
        _ = state.applyCodexEvent(.itemCompleted(.agentMessage(id: "m1", text: "Final answer.")), now: 52.0)
        let done = state.applyCodexEvent(.turnCompleted(usage: CodexTurnUsage(inputTokens: 1200, cachedInputTokens: 0, outputTokens: 300)), now: 52.5)
        let doneTranscript = CodexTUIWidth.stripANSI(done.ansiOutput)
        XCTAssertTrue(doneTranscript.contains("Final answer."))
        XCTAssertTrue(doneTranscript.contains("── ● done · 2.5s · 1.5k tok · GPT-6.3-Astra"))
        XCTAssertEqual(done.livePaneRows, 3)

        // 6. /clear clears transcript, snaps to bottom, and preserves pinned 3-row composer
        let cleared = state.handleRawInput(Data("/clear\r".utf8))
        XCTAssertTrue(cleared.scrollTranscriptToBottom)
        XCTAssertTrue(cleared.ansiOutput.contains("\u{1B}[2J\u{1B}[3J\u{1B}[H"))
        XCTAssertEqual(cleared.livePaneRows, 3)
        XCTAssertTrue(CodexTUIWidth.stripANSI(cleared.livePaneANSI).contains("OPad ─┐"))
    }
}
