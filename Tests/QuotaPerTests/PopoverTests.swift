import XCTest
import AppKit
@testable import QuotaPer

@MainActor
final class PopoverTests: XCTestCase {
    private let suite = "QuotaPerTests.PopoverTests"
    private var defaults: UserDefaults!
    private var store: QuotaStore!

    override func setUp() {
        super.setUp()
        UserDefaults().removePersistentDomain(forName: suite)
        defaults = UserDefaults(suiteName: suite)
        store = QuotaStore(autoRefresh: false, defaults: defaults)
        setWindows("Claude", [
            QuotaWindow(label: "5-hour limit", pct: 36, reset: soon(3600)),
            QuotaWindow(label: "Weekly · all models", pct: 87, reset: soon(2 * 86400)),
        ])
        setWindows("ChatGPT", [
            QuotaWindow(label: "5-hour limit", pct: 0, reset: soon(7200)),
            QuotaWindow(label: "Weekly · all models", pct: 97, reset: nil),
        ])
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        store = nil
        defaults = nil
        super.tearDown()
    }

    // MARK: Helpers

    private func soon(_ s: TimeInterval) -> Date { Date().addingTimeInterval(s) }

    private func setWindows(_ id: String, _ ws: [QuotaWindow], error: String? = nil) {
        let i = store.states.firstIndex { $0.id == id }!
        store.states[i].windows = ws
        store.states[i].error = error
    }

    private func antigravity(groups: [String]) {
        setWindows("Antigravity", groups.flatMap { g in [
            QuotaWindow(label: "5-hour", pct: 20, reset: soon(3600), group: g, note: "Models in \(g)"),
            QuotaWindow(label: "Weekly", pct: 75, reset: soon(86400), group: g, note: "Models in \(g)"),
        ] })
    }

    private func makeController() -> PopoverController {
        let c = PopoverController(store: store)
        c.loadView()
        c.view.layoutSubtreeIfNeeded()
        return c
    }

    private func all(in v: NSView) -> [NSView] { [v] + v.subviews.flatMap { all(in: $0) } }

    private func views(in v: NSView, idPrefix: String) -> [NSView] {
        all(in: v).filter { $0.identifier?.rawValue.hasPrefix(idPrefix) == true }
    }

    private func card(_ c: PopoverController, _ name: String) throws -> GlassCard {
        try XCTUnwrap(views(in: c.view, idPrefix: PopoverID.providerCard + name).first as? GlassCard)
    }

    /// (label, percent text, tooltip) of every data row below `root`.
    private func rows(in root: NSView) -> [(label: String, pct: String, tip: String)] {
        views(in: root, idPrefix: PopoverID.row).filter { $0.identifier?.rawValue == PopoverID.row }.map { row in
            let l = all(in: row).first { $0.identifier?.rawValue == PopoverID.rowLabel } as! NSTextField
            let p = all(in: row).first { $0.identifier?.rawValue == PopoverID.rowPercent } as! NSTextField
            XCTAssertEqual(row.toolTip, p.toolTip)
            return (l.stringValue, p.stringValue, row.toolTip ?? "")
        }
    }

    private func field(_ c: PopoverController) throws -> NSTextField {
        try XCTUnwrap(views(in: c.view, idPrefix: PopoverID.intervalField).first as? NSTextField)
    }

    private func stepper(_ c: PopoverController) throws -> NSStepper {
        try XCTUnwrap(views(in: c.view, idPrefix: PopoverID.intervalStepper).first as? NSStepper)
    }

    private func button(_ c: PopoverController, _ id: String) throws -> GlassButton {
        try XCTUnwrap(views(in: c.view, idPrefix: id).first as? GlassButton)
    }

    private func intervalLabel(_ c: PopoverController) throws -> NSTextField {
        try XCTUnwrap(views(in: c.view, idPrefix: PopoverID.intervalLabel).first as? NSTextField)
    }

    /// Visible = neither the view nor any ancestor up to the popover root is hidden.
    private func isShown(_ v: NSView, in root: NSView) -> Bool {
        var cur: NSView? = v
        while let x = cur {
            if x.isHidden { return false }
            if x === root { return true }
            cur = x.superview
        }
        return false
    }

    private func visibleButtons(_ c: PopoverController) -> [GlassButton] {
        all(in: c.view).compactMap { $0 as? GlassButton }.filter { isShown($0, in: c.view) }
    }

    private func enterEditMode(_ c: PopoverController) throws {
        try button(c, PopoverID.settings).click()
        c.view.layoutSubtreeIfNeeded()
    }

    // MARK: Cards

    func testThreeProviderCards() {
        antigravity(groups: ["Gemini"])
        let c = makeController()
        let cards = all(in: c.view).compactMap { $0 as? GlassCard }
        XCTAssertEqual(cards.count, 3)
        XCTAssertEqual(cards.compactMap { $0.identifier?.rawValue },
                       ["Claude", "ChatGPT", "Antigravity"].map { PopoverID.providerCard + $0 })
    }

    func testTopCardsAreEqualAndAntigravityIsFullWidth() throws {
        antigravity(groups: ["Gemini", "Claude and GPT"])
        let c = makeController()
        let claude = try card(c, "Claude"), chatgpt = try card(c, "ChatGPT"), anti = try card(c, "Antigravity")
        XCTAssertEqual(claude.frame.width, chatgpt.frame.width, accuracy: 0.5)
        XCTAssertEqual(claude.frame.height, chatgpt.frame.height, accuracy: 0.5)
        XCTAssertEqual(anti.frame.width, claude.frame.width * 2 + 8, accuracy: 0.5)
        XCTAssertGreaterThan(anti.convert(anti.bounds, to: c.view).maxY, 0)
        XCTAssertGreaterThan(c.preferredContentSize.height, 0)
    }

    func testClaudeAndChatGPTRowsMapLabelsAndOrderWeeklyFirst() throws {
        antigravity(groups: ["Gemini"])
        let c = makeController()

        let claude = rows(in: try card(c, "Claude"))
        XCTAssertEqual(claude.map(\.label), ["Weekly", "5-hour"])
        XCTAssertEqual(claude.map(\.pct), ["87%", "36%"])

        let chatgpt = rows(in: try card(c, "ChatGPT"))
        XCTAssertEqual(chatgpt.map(\.label), ["Weekly", "5-hour"])
        XCTAssertEqual(chatgpt.map(\.pct), ["97%", "0%"])
    }

    func testEveryRowHasPercentAndResetTooltip() throws {
        antigravity(groups: ["Gemini", "Claude and GPT", "Other"])
        let c = makeController()
        let rs = rows(in: c.view)
        XCTAssertEqual(rs.count, 4 + 6)
        for r in rs {
            XCTAssertTrue(r.pct.hasSuffix("%"), r.pct)
            XCTAssertTrue(r.tip.contains("Reset"), r.tip)
        }
        // A window without a reset time says so; one with a reset shows how long.
        let chatgpt = rows(in: try card(c, "ChatGPT"))
        XCTAssertEqual(chatgpt[0].tip, "Reset time unknown")
        XCTAssertTrue(chatgpt[1].tip.hasPrefix("Resets in "), chatgpt[1].tip)
    }

    /// The time left sits between the label and the percentage, fully visible; no reset time, no text.
    func testRowsShowTimeLeftBetweenLabelAndPercent() throws {
        setWindows("Claude", [
            QuotaWindow(label: "5-hour limit", pct: 100, reset: soon(4 * 3600 + 59 * 60 + 30)),
            QuotaWindow(label: "Weekly · all models", pct: 100, reset: soon(6 * 86400 + 23 * 3600 + 30)),
        ])
        antigravity(groups: ["Gemini", "Claude and GPT"])
        let c = makeController()
        let claude = try card(c, "Claude")
        let times = views(in: claude, idPrefix: PopoverID.rowReset) as! [NSTextField]
        XCTAssertEqual(times.map(\.stringValue), ["6d 23h", "4h 59m"])
        XCTAssertEqual(views(in: try card(c, "ChatGPT"), idPrefix: PopoverID.rowReset).count, 1, "unknown reset: no text")
        XCTAssertEqual(views(in: try card(c, "Antigravity"), idPrefix: PopoverID.rowReset).count, 4)
        for t in views(in: c.view, idPrefix: PopoverID.rowReset) as! [NSTextField] {
            let row = t.superview as! NSStackView
            XCTAssertTrue(row.arrangedSubviews[1] === t)
            XCTAssertEqual(row.arrangedSubviews.count, 3)
            for v in row.arrangedSubviews {
                XCTAssertGreaterThanOrEqual(v.frame.width, v.intrinsicContentSize.width - 0.5, "not truncated")
            }
            XCTAssertLessThanOrEqual(row.arrangedSubviews[0].frame.maxX, t.frame.minX)
            XCTAssertLessThanOrEqual(t.frame.maxX, row.arrangedSubviews[2].frame.minX)
        }
    }

    func testTimeLeftIsDroppedWhenTheRowIsTooNarrow() throws {
        antigravity(groups: ["Gemini", "Claude and GPT", "Other"])
        let anti = try card(makeController(), "Antigravity")
        XCTAssertTrue(views(in: anti, idPrefix: PopoverID.rowReset).isEmpty)
        XCTAssertTrue(rows(in: anti).allSatisfy { $0.tip.hasPrefix("Resets in ") })
    }

    func testResetText() {
        func text(_ s: TimeInterval?) -> String? { QuotaWindow(label: "", pct: 0, reset: s.map { soon($0 + 0.5) }).resetText }
        XCTAssertNil(text(nil))
        XCTAssertEqual(text(-5), "now")
        XCTAssertEqual(text(20), "1m")
        XCTAssertEqual(text(45 * 60), "45m")
        XCTAssertEqual(text(3600), "1h")
        XCTAssertEqual(text(2 * 3600 + 600), "2h 10m")
        XCTAssertEqual(text(86400 + 600), "1d")
        XCTAssertEqual(text(3 * 86400 + 4 * 3600), "3d 4h")
    }

    func testRenderKeepsCardsWhenNothingVisibleChanged() throws {
        antigravity(groups: ["Gemini"])
        let c = makeController()
        let old = try card(c, "Claude")
        store.states[0].lastGood = Date()
        c.render()
        XCTAssertTrue(try card(c, "Claude") === old)
    }

    func testExtraWindowIsShownNotDropped() throws {
        setWindows("Claude", [
            QuotaWindow(label: "5-hour limit", pct: 36, reset: soon(3600)),
            QuotaWindow(label: "Weekly · Opus", pct: 12, reset: soon(86400)),
            QuotaWindow(label: "Weekly · all models", pct: 87, reset: soon(86400)),
        ])
        antigravity(groups: ["Gemini"])
        let c = makeController()
        let claude = rows(in: try card(c, "Claude"))
        XCTAssertEqual(claude.map(\.label), ["Weekly", "5-hour", "Weekly · Opus"])
        XCTAssertEqual(claude.last?.pct, "12%")
    }

    func testHighUsageIsTintedAndLowIsNot() throws {
        antigravity(groups: ["Gemini"])
        let c = makeController()
        let claude = try card(c, "Claude")
        let pcts = all(in: claude).filter { $0.identifier?.rawValue == PopoverID.rowPercent } as! [NSTextField]
        XCTAssertEqual(pcts.map(\.stringValue), ["87%", "36%"])
        XCTAssertEqual(pcts[0].textColor, QuotaWindow(label: "", pct: 87, reset: nil).color)
        XCTAssertEqual(pcts[1].textColor, .labelColor)
        XCTAssertEqual(pcts[0].font, .monospacedDigitSystemFont(ofSize: 13, weight: .medium))
    }

    func testErrorIsShownAndEmptyProviderGetsPlaceholder() throws {
        setWindows("Claude", [], error: "boom")
        antigravity(groups: ["Gemini"])
        let c = makeController()
        let claude = try card(c, "Claude")
        XCTAssertEqual(views(in: claude, idPrefix: PopoverID.placeholder).count, 1)
        let err = all(in: claude).compactMap { $0 as? NSTextField }.first { $0.stringValue.contains("boom") }
        XCTAssertNotNil(err)
        XCTAssertEqual(err?.textColor, NSColor(red: 0.90, green: 0.28, blue: 0.30, alpha: 1))
    }

    // MARK: Antigravity columns

    func testAntigravityOneColumnPerGroup() throws {
        for groups in [["Gemini"], ["Gemini", "Claude and GPT"], ["Gemini", "Claude and GPT", "Other"]] {
            antigravity(groups: groups)
            let c = makeController()
            let anti = try card(c, "Antigravity")
            let cols = views(in: anti, idPrefix: PopoverID.column)
            XCTAssertEqual(cols.map { $0.identifier!.rawValue }, groups.map { PopoverID.column + $0 })
            XCTAssertTrue(views(in: anti, idPrefix: PopoverID.placeholder).isEmpty)
            // Equal column widths, each with a header and two rows.
            for col in cols {
                XCTAssertEqual(col.frame.width, cols[0].frame.width, accuracy: 0.5)
                XCTAssertEqual(rows(in: col).map(\.label), ["Weekly", "5-hour"])
                let header = all(in: col).compactMap { $0 as? NSTextField }.first
                XCTAssertEqual(header?.stringValue, col.identifier!.rawValue.replacingOccurrences(of: PopoverID.column, with: ""))
                XCTAssertTrue(header?.toolTip?.hasPrefix("Models in") == true)
            }
        }
    }

    func testAntigravityPlaceholderWhenNoGroups() throws {
        setWindows("Antigravity", [])
        let c = makeController()
        let anti = try card(c, "Antigravity")
        XCTAssertTrue(views(in: anti, idPrefix: PopoverID.column).isEmpty)
        XCTAssertEqual(views(in: anti, idPrefix: PopoverID.placeholder).count, 1)
        XCTAssertTrue(rows(in: anti).isEmpty)
    }

    func testUngroupedAntigravityRowsShareOneColumn() throws {
        setWindows("Antigravity", [QuotaWindow(label: "5-hour", pct: 5, reset: soon(60)),
                                   QuotaWindow(label: "Weekly", pct: 6, reset: soon(60))])
        let anti = try card(makeController(), "Antigravity")
        XCTAssertEqual(views(in: anti, idPrefix: PopoverID.column).map { $0.identifier!.rawValue }, [PopoverID.column + "Quota"])
    }

    // MARK: Look

    func testNoBars() {
        antigravity(groups: ["Gemini", "Claude and GPT"])
        let c = makeController()
        let classes = all(in: c.view).map { String(describing: type(of: $0)) }
        XCTAssertFalse(classes.contains("UsageBar"))
        XCTAssertFalse(all(in: c.view).contains { $0 is NSProgressIndicator || $0 is NSLevelIndicator })
    }

    /// Native Liquid Glass on macOS 26+, the emulated NSVisualEffectView glass before; never both.
    func testGlassMatchesSystem() {
        antigravity(groups: ["Gemini"])
        let c = makeController()
        let cards = all(in: c.view).compactMap { $0 as? GlassCard }
        let buttons = all(in: c.view).compactMap { $0 as? GlassButton }
        XCTAssertEqual(cards.count, 3)
        XCTAssertEqual(buttons.count, 5)   // quit, refresh, gear, confirm, cancel
        for v in cards as [NSView] + buttons {
            let inside = all(in: v).dropFirst()
            if #available(macOS 26.0, *) {
                XCTAssertTrue(v.subviews.contains { $0 is NSGlassEffectView }, "\(v) uses native glass")
                XCTAssertFalse(inside.contains { $0 is GlassSurfaceView }, "no emulated highlight/border in \(v)")
                XCTAssertFalse(v.subviews.contains { $0 is NSVisualEffectView }, "no emulated blur in \(v)")
            } else {
                XCTAssertFalse(inside.contains { String(describing: type(of: $0)).contains("GlassEffect") })
                XCTAssertTrue(v.subviews.contains { $0 is GlassSurfaceView }, "\(v) uses emulated glass")
                if v is GlassCard { XCTAssertTrue(v.subviews.contains { $0 is NSVisualEffectView }) }
            }
        }
        // Card content is still reachable and laid out inside the glass.
        XCTAssertEqual(rows(in: cards[0]).count, 2)
        XCTAssertGreaterThan(cards[0].frame.height, 40)
    }

    func testFooterButtonsAreCircularIconsQuitRefreshGear() throws {
        antigravity(groups: ["Gemini"])
        let c = makeController()
        let buttons = visibleButtons(c)
        XCTAssertEqual(buttons.compactMap { $0.identifier?.rawValue },
                       [PopoverID.quit, PopoverID.refresh, PopoverID.settings])
        XCTAssertEqual(buttons.map(\.title), ["Quit", "Refresh", "Refresh interval"])
        XCTAssertEqual(buttons.map(\.symbol), ["power", "arrow.clockwise", "gearshape"])
        XCTAssertEqual(buttons.map(\.toolTip), ["Quit QuotaPer", "Refresh now", "Edit refresh interval"])
        let xs = buttons.map { $0.convert($0.bounds, to: c.view).minX }
        XCTAssertLessThan(xs[0], xs[1], "Quit sits left of Refresh")
        XCTAssertLessThan(xs[1], xs[2], "the gear sits at the right")
        for b in buttons {
            XCTAssertTrue(b.isIconOnly)
            XCTAssertTrue(all(in: b).compactMap { $0 as? NSTextField }.isEmpty, "no visible text in \(b.title)")
            XCTAssertTrue(all(in: b).contains { $0 is NSImageView })
            XCTAssertEqual(b.frame.width, 24, accuracy: 0.5)
            XCTAssertEqual(b.frame.height, b.frame.width, accuracy: 0.5)
            XCTAssertEqual(b.accessibilityRole(), .button)
            XCTAssertEqual(b.accessibilityLabel(), b.title)
            // A click in the circle lands on the button itself, not the glass or symbol inside.
            XCTAssertTrue(b.hitTest(NSPoint(x: b.frame.midX, y: b.frame.midY)) === b)
        }
    }

    /// A click at the center of each visible footer button reaches that button, not a hidden one over it.
    func testClicksReachTheVisibleFooterButtonInBothModes() throws {
        let (c, w) = makeWindowedController()   // hit testing needs the window's coordinates
        defer { w.close() }
        let root = try XCTUnwrap(c.view.superview)
        func check(_ mode: String) throws {
            c.view.layoutSubtreeIfNeeded()
            for b in visibleButtons(c) {
                let center = b.convert(NSPoint(x: b.bounds.midX, y: b.bounds.midY), to: root)
                let hit = c.view.hitTest(center)
                XCTAssertTrue(hit === b, "\(mode): \(b.title) click went to \((hit as? GlassButton)?.title ?? "nothing")")
            }
        }
        try check("view mode")
        try enterEditMode(c)
        try check("edit mode")
        try button(c, PopoverID.cancel).click()
        try check("after cancel")
    }

    func testButtonPressRunsAction() {
        var presses = 0
        let icon = GlassButton(symbol: "power", label: "Quit") { presses += 1 }
        XCTAssertTrue(icon.accessibilityPerformPress())
        icon.click()
        XCTAssertEqual(presses, 2)
    }

    func testTitledButtonStillShowsTitle() {
        let b = GlassButton(title: "Open", symbol: "power") {}
        XCTAssertFalse(b.isIconOnly)
        XCTAssertEqual(all(in: b).compactMap { $0 as? NSTextField }.map(\.stringValue), ["Open"])
        XCTAssertGreaterThan(b.fittingSize.width, b.fittingSize.height)
    }

    // MARK: Footer

    func testViewModeShowsLabelAndGearOnly() throws {
        antigravity(groups: ["Gemini"])
        let c = makeController()
        let label = try intervalLabel(c)
        XCTAssertTrue(isShown(label, in: c.view))
        XCTAssertEqual(label.stringValue, "100s")
        XCTAssertFalse(label.isEditable)
        XCTAssertEqual(label.toolTip, "Refresh interval in seconds")
        XCTAssertEqual(label.textColor, .secondaryLabelColor)

        let gear = try button(c, PopoverID.settings)
        XCTAssertTrue(isShown(gear, in: c.view))
        XCTAssertEqual(gear.symbol, "gearshape")
        XCTAssertEqual(gear.toolTip, "Edit refresh interval")
        XCTAssertEqual(gear.accessibilityLabel(), "Refresh interval")
        XCTAssertTrue(gear.isIconOnly)
        XCTAssertEqual(gear.frame.width, 24, accuracy: 0.5)

        for id in [PopoverID.confirm, PopoverID.cancel] {
            XCTAssertFalse(isShown(try button(c, id), in: c.view), id)
        }
        XCTAssertFalse(isShown(try field(c), in: c.view))
        XCTAssertFalse(isShown(try stepper(c), in: c.view))
        // Nothing editable is visible, so opening the popover cannot focus a number.
        let editable = all(in: c.view).compactMap { $0 as? NSTextField }
            .filter { $0.isEditable && isShown($0, in: c.view) }
        XCTAssertTrue(editable.isEmpty)
    }

    func testViewModeReflectsStoredInterval() throws {
        defaults.set(240, forKey: "refreshInterval")
        store = QuotaStore(autoRefresh: false, defaults: defaults)
        let c = makeController()
        XCTAssertEqual(try intervalLabel(c).stringValue, "240s")
    }

    func testGearEntersEditMode() throws {
        antigravity(groups: ["Gemini"])
        let c = makeController()
        try enterEditMode(c)

        let f = try field(c), s = try stepper(c)
        XCTAssertTrue(isShown(f, in: c.view))
        XCTAssertEqual(f.stringValue, "100")
        XCTAssertTrue(f.isEditable)
        XCTAssertEqual(f.alignment, .right)
        XCTAssertEqual(f.frame.width, 44, accuracy: 0.5)
        XCTAssertTrue(isShown(s, in: c.view))
        XCTAssertEqual(s.integerValue, 100)
        XCTAssertEqual(s.minValue, 15)
        XCTAssertEqual(s.maxValue, 3600)

        let confirm = try button(c, PopoverID.confirm), cancel = try button(c, PopoverID.cancel)
        XCTAssertTrue(isShown(confirm, in: c.view))
        XCTAssertEqual(confirm.symbol, "checkmark")
        XCTAssertEqual(confirm.symbolTint, .systemGreen)
        XCTAssertEqual(confirm.toolTip, "Confirm refresh interval")
        XCTAssertEqual(confirm.accessibilityLabel(), "Confirm")
        XCTAssertTrue(isShown(cancel, in: c.view))
        XCTAssertEqual(cancel.symbol, "xmark")
        XCTAssertEqual(cancel.symbolTint, .systemRed)
        XCTAssertEqual(cancel.toolTip, "Cancel editing")
        XCTAssertEqual(cancel.accessibilityLabel(), "Cancel")

        XCTAssertFalse(isShown(try intervalLabel(c), in: c.view))
        XCTAssertFalse(isShown(try button(c, PopoverID.settings), in: c.view))
        // Quit and refresh stay, and every button is still a 24 pt circle.
        let buttons = visibleButtons(c)
        XCTAssertEqual(buttons.compactMap { $0.identifier?.rawValue },
                       [PopoverID.quit, PopoverID.refresh, PopoverID.confirm, PopoverID.cancel])
        for b in buttons {
            XCTAssertEqual(b.frame.width, 24, accuracy: 0.5)
            XCTAssertEqual(b.frame.height, 24, accuracy: 0.5)
        }
        let xs = [f, s, confirm, cancel].map { $0.convert($0.bounds, to: c.view).minX }
        XCTAssertEqual(xs, xs.sorted(), "field, stepper, confirm, cancel from left to right")
    }

    func testDefaultTintIsLabelColor() throws {
        let c = makeController()
        XCTAssertEqual(try button(c, PopoverID.quit).symbolTint, .labelColor)
        XCTAssertNil(GlassButton(title: "Open", symbol: "power") {}.tint)
    }

    func testStepperChangesPendingValueOnly() throws {
        let c = makeController()
        try enterEditMode(c)
        let f = try field(c), s = try stepper(c)
        s.integerValue = 121
        XCTAssertTrue(s.sendAction(s.action, to: s.target))
        XCTAssertEqual(f.stringValue, "121")
        XCTAssertEqual(store.refreshInterval, 100, "the store changes on confirm only")
        XCTAssertEqual(defaults.object(forKey: "refreshInterval") as? Int, nil)

        try button(c, PopoverID.confirm).click()
        XCTAssertEqual(store.refreshInterval, 121)
        XCTAssertEqual(defaults.integer(forKey: "refreshInterval"), 121)
        XCTAssertEqual(try intervalLabel(c).stringValue, "121s")
    }

    func testConfirmStoresAndReturnsToViewMode() throws {
        let c = makeController()
        try enterEditMode(c)
        let f = try field(c), s = try stepper(c)
        f.stringValue = "250"
        try button(c, PopoverID.confirm).click()
        c.view.layoutSubtreeIfNeeded()

        XCTAssertEqual(store.refreshInterval, 250)
        XCTAssertEqual(defaults.integer(forKey: "refreshInterval"), 250)
        XCTAssertEqual(try intervalLabel(c).stringValue, "250s")
        XCTAssertEqual(f.stringValue, "250")
        XCTAssertEqual(s.integerValue, 250)
        XCTAssertTrue(isShown(try intervalLabel(c), in: c.view))
        XCTAssertTrue(isShown(try button(c, PopoverID.settings), in: c.view))
        XCTAssertFalse(isShown(f, in: c.view))
        XCTAssertFalse(isShown(s, in: c.view))
        XCTAssertFalse(isShown(try button(c, PopoverID.confirm), in: c.view))
        XCTAssertFalse(isShown(try button(c, PopoverID.cancel), in: c.view))
    }

    func testConfirmClampsAndIgnoresNonNumeric() throws {
        let c = makeController()
        try enterEditMode(c)
        try field(c).stringValue = "3"
        try button(c, PopoverID.confirm).click()
        XCTAssertEqual(store.refreshInterval, 15)
        XCTAssertEqual(try intervalLabel(c).stringValue, "15s")

        try enterEditMode(c)
        XCTAssertEqual(try field(c).stringValue, "15")
        try field(c).stringValue = "abc"
        try button(c, PopoverID.confirm).click()
        XCTAssertEqual(store.refreshInterval, 15, "non-numeric text keeps the interval")
        XCTAssertEqual(try intervalLabel(c).stringValue, "15s")

        try enterEditMode(c)
        try field(c).stringValue = "99999"
        try button(c, PopoverID.confirm).click()
        XCTAssertEqual(store.refreshInterval, 3600)
    }

    func testCancelDiscardsEditsAndRestoresControls() throws {
        let c = makeController()
        try enterEditMode(c)
        let f = try field(c), s = try stepper(c)
        s.integerValue = 400
        _ = s.sendAction(s.action, to: s.target)
        f.stringValue = "250"
        try button(c, PopoverID.cancel).click()

        XCTAssertEqual(store.refreshInterval, 100)
        XCTAssertNil(defaults.object(forKey: "refreshInterval"))
        XCTAssertEqual(try intervalLabel(c).stringValue, "100s")
        XCTAssertEqual(f.stringValue, "100")
        XCTAssertEqual(s.integerValue, 100)
        XCTAssertTrue(isShown(try button(c, PopoverID.settings), in: c.view))
        XCTAssertFalse(isShown(f, in: c.view))

        // Editing again starts from the stored value, not the discarded one.
        try enterEditMode(c)
        XCTAssertEqual(f.stringValue, "100")
    }

    func testReturnConfirmsAndEscapeCancels() throws {
        let c = makeController()
        try enterEditMode(c)
        let f = try field(c)

        f.stringValue = "180"
        XCTAssertTrue(f.sendAction(f.action, to: f.target), "Return in the field")
        XCTAssertEqual(store.refreshInterval, 180)
        XCTAssertFalse(isShown(f, in: c.view))

        try enterEditMode(c)
        f.stringValue = "500"
        let handled = c.control(f, textView: NSTextView(), doCommandBy: #selector(NSResponder.cancelOperation(_:)))
        XCTAssertTrue(handled, "Escape in the field")
        XCTAssertEqual(store.refreshInterval, 180)
        XCTAssertEqual(try intervalLabel(c).stringValue, "180s")
        XCTAssertFalse(isShown(f, in: c.view))

        try enterEditMode(c)
        XCTAssertFalse(c.control(f, textView: NSTextView(), doCommandBy: #selector(NSResponder.moveLeft(_:))))
        XCTAssertTrue(isShown(f, in: c.view), "other commands leave edit mode alone")
    }

    // MARK: Footer focus (hosted in a real window)

    /// The controller's view hosted in a key-capable window (no app activation needed).
    private func makeWindowedController() -> (PopoverController, NSWindow) {
        let c = makeController()
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 360, height: 300),
                         styleMask: [.titled], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.contentView = c.view
        w.makeKeyAndOrderFront(nil)
        c.view.layoutSubtreeIfNeeded()
        return (c, w)
    }

    private func assertViewModeUnfocused(_ c: PopoverController, _ w: NSWindow, _ f: NSTextField,
                                         file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertNil(f.currentEditor(), "no field editor on the interval field", file: file, line: line)
        XCTAssertFalse(w.firstResponder is NSTextView, "first responder: \(String(describing: w.firstResponder))",
                       file: file, line: line)
        XCTAssertFalse(isShown(f, in: c.view), file: file, line: line)
    }

    func testWindowedFocusLifecycle() throws {
        let (c, w) = makeWindowedController()
        defer { w.close() }
        let f = try field(c)

        // Open: view mode, nothing focused or editable.
        assertViewModeUnfocused(c, w, f)
        XCTAssertTrue(all(in: c.view).compactMap { $0 as? NSTextField }
            .filter { $0.isEditable && isShown($0, in: c.view) }.isEmpty)

        // Gear: field focused with its text selected.
        func openEditor() throws -> NSTextView {
            try button(c, PopoverID.settings).click()
            c.view.layoutSubtreeIfNeeded()
            let editor = try XCTUnwrap(f.currentEditor() as? NSTextView, "field editor after the gear")
            XCTAssertTrue(w.firstResponder === editor)
            XCTAssertEqual(editor.selectedRange, NSRange(location: 0, length: (f.stringValue as NSString).length))
            XCTAssertGreaterThan(editor.selectedRange.length, 0)
            return editor
        }
        var editor = try openEditor()

        // Return (the real command on the active field editor) confirms.
        editor.string = "180"
        XCTAssertTrue(c.control(f, textView: editor, doCommandBy: #selector(NSResponder.insertNewline(_:))))
        XCTAssertEqual(store.refreshInterval, 180)
        assertViewModeUnfocused(c, w, f)
        // A stray key to the old editor must not change anything.
        editor.insertText("9", replacementRange: editor.selectedRange)
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        XCTAssertEqual(store.refreshInterval, 180)
        XCTAssertEqual(try intervalLabel(c).stringValue, "180s")
        assertViewModeUnfocused(c, w, f)

        // Confirm button.
        editor = try openEditor()
        editor.string = "200"
        try button(c, PopoverID.confirm).click()
        XCTAssertEqual(store.refreshInterval, 200)
        assertViewModeUnfocused(c, w, f)

        // Escape cancels.
        editor = try openEditor()
        editor.string = "300"
        XCTAssertTrue(c.control(f, textView: editor, doCommandBy: #selector(NSResponder.cancelOperation(_:))))
        XCTAssertEqual(store.refreshInterval, 200)
        XCTAssertEqual(try intervalLabel(c).stringValue, "200s")
        assertViewModeUnfocused(c, w, f)

        // Cancel button.
        editor = try openEditor()
        editor.string = "400"
        try button(c, PopoverID.cancel).click()
        XCTAssertEqual(store.refreshInterval, 200)
        assertViewModeUnfocused(c, w, f)
    }

    func testRealReturnKeyPathDoesNotRefocusHiddenField() throws {
        let (c, w) = makeWindowedController()
        defer { w.close() }
        let f = try field(c)
        try button(c, PopoverID.settings).click()
        let editor = try XCTUnwrap(f.currentEditor() as? NSTextView)
        editor.string = "150"
        editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))   // through the text view's delegate
        XCTAssertEqual(store.refreshInterval, 150)
        assertViewModeUnfocused(c, w, f)
    }

    func testConfirmAndCancelAreIgnoredInViewMode() throws {
        let c = makeController()
        try field(c).stringValue = "250"
        c.confirmInterval()
        XCTAssertEqual(store.refreshInterval, 100)
        c.cancelIntervalEditing()
        XCTAssertEqual(try intervalLabel(c).stringValue, "100s")
        XCTAssertFalse(isShown(try field(c), in: c.view))
    }

    func testRenderKeepsFooterAndRebuildsCards() throws {
        antigravity(groups: ["Gemini"])
        let c = makeController()
        let label = try intervalLabel(c), gear = try button(c, PopoverID.settings)
        let oldClaude = try card(c, "Claude")

        setWindows("Claude", [QuotaWindow(label: "5-hour limit", pct: 50, reset: soon(60))])
        store.refreshInterval = 300
        c.render()

        XCTAssertTrue(try intervalLabel(c) === label)
        XCTAssertTrue(try button(c, PopoverID.settings) === gear)
        XCTAssertEqual(label.stringValue, "300s")
        let newClaude = try card(c, "Claude")
        XCTAssertFalse(newClaude === oldClaude)
        XCTAssertEqual(rows(in: newClaude).map(\.pct), ["50%"])
    }

    func testRenderDoesNotOverwritePendingEdit() throws {
        let c = makeController()
        try enterEditMode(c)
        let f = try field(c)
        f.stringValue = "222"
        store.refreshInterval = 300
        c.render()

        XCTAssertEqual(f.stringValue, "222", "the pending edit survives a re-render")
        XCTAssertTrue(isShown(f, in: c.view))
        XCTAssertEqual(try intervalLabel(c).stringValue, "300s")
        XCTAssertEqual(visibleButtons(c).count, 4)
    }

    func testFooterRowHeightIsTheSameInBothModes() throws {
        let c = makeController()
        let quit = try button(c, PopoverID.quit)
        let before = c.preferredContentSize.height
        try enterEditMode(c)
        c.render()
        XCTAssertEqual(c.preferredContentSize.height, before, accuracy: 0.5)
        XCTAssertEqual(quit.frame.height, 24, accuracy: 0.5)
    }
}
