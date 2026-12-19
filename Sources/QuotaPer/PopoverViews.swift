import AppKit
import Combine

// Popover metrics (points):
//   width 360 · outer padding 12 · gap between cards 8 · gap cards → footer 10
//   card: corner radius 16 (Glass.swift) · insets top 10 / sides 12 / bottom 12 · header → rows 7 · row gap 6
//   header 13 pt semibold, centered · group header 11.5 pt medium · row label 12 pt · percentage 13 pt medium, monospaced digits
//   time left 11 pt secondary, right aligned before the percentage column (as wide as "100%")
//   Antigravity columns: equal width, 18 apart · footer: circular icon buttons 24 wide (Glass.swift);
//   view mode: interval label (12 pt) + gear; edit mode: field 44 wide (12 pt, right aligned) + stepper
//   + green confirm + red cancel
private let popoverWidth: CGFloat = 360
private let outerPad: CGFloat = 12
private let cardGap: CGFloat = 8
private let footerGap: CGFloat = 10
private let cardInsets = NSEdgeInsets(top: 10, left: 12, bottom: 12, right: 12)
private let columnGap: CGFloat = 18
private let rowGap: CGFloat = 6
private let percentFont = NSFont.monospacedDigitSystemFont(ofSize: 13, weight: .medium)
private let percentWidth = ceil(("100%" as NSString).size(withAttributes: [.font: percentFont]).width) + 4   // + label padding
private let errorRed = NSColor(red: 0.90, green: 0.28, blue: 0.30, alpha: 1)

/// Accessibility identifiers (also what the UI tests look for).
enum PopoverID {
    static let providerCard = "quotaper.card."        // + provider name
    static let column = "quotaper.column."            // + group name
    static let placeholder = "quotaper.placeholder"
    static let row = "quotaper.row"
    static let rowLabel = "quotaper.row.label"
    static let rowReset = "quotaper.row.reset"
    static let rowPercent = "quotaper.row.percent"
    static let quit = "quotaper.footer.quit"
    static let refresh = "quotaper.footer.refresh"
    static let intervalField = "quotaper.footer.interval.field"
    static let intervalStepper = "quotaper.footer.interval.stepper"
    static let intervalLabel = "quotaper.footer.interval.label"
    static let settings = "quotaper.footer.settings"
    static let confirm = "quotaper.footer.confirm"
    static let cancel = "quotaper.footer.cancel"
}

private extension NSView {
    func tagged(_ id: String) -> Self {
        identifier = NSUserInterfaceItemIdentifier(id)
        return self
    }
}

private extension NSStackView {
    /// Adds `view` stretched to this stack's width (minus its horizontal insets).
    func addFilled(_ view: NSView) {
        addArrangedSubview(view)
        view.widthAnchor.constraint(equalTo: widthAnchor,
                                    constant: -(edgeInsets.left + edgeInsets.right)).isActive = true
    }
}

private func vstack(spacing: CGFloat) -> NSStackView {
    let s = NSStackView()
    s.orientation = .vertical
    s.alignment = .leading
    s.spacing = spacing
    return s
}

// MARK: - Popover content

@MainActor
final class PopoverController: NSViewController, NSTextFieldDelegate {
    private let store: QuotaStore
    /// Rebuilt by `render()`; the footer next to it is built once.
    private let cards = vstack(spacing: cardGap)
    private let intervalField = NSTextField()
    private let stepper = NSStepper()
    private let intervalLabel = NSTextField(labelWithString: "")
    /// Footer mode: read-only interval + gear (false), or field + stepper + confirm + cancel (true).
    private var editingInterval = false
    private lazy var gearButton = GlassButton(symbol: "gearshape", label: "Refresh interval") { [weak self] in
        self?.beginEditingInterval()
    }.tagged(PopoverID.settings)
    private lazy var confirmButton = GlassButton(symbol: "checkmark", label: "Confirm", tint: .systemGreen) {
        [weak self] in self?.confirmInterval()
    }.tagged(PopoverID.confirm)
    private lazy var cancelButton = GlassButton(symbol: "xmark", label: "Cancel", tint: .systemRed) {
        [weak self] in self?.cancelIntervalEditing()
    }.tagged(PopoverID.cancel)
    private var subscription: AnyCancellable?
    private var timer: Timer?
    /// What the cards currently show; they are rebuilt only when this changes.
    private var shown: [String]?

    init(store: QuotaStore) {
        self.store = store
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        let root = NSView()
        let outer = vstack(spacing: footerGap)
        outer.edgeInsets = NSEdgeInsets(top: outerPad, left: outerPad, bottom: outerPad, right: outerPad)
        outer.translatesAutoresizingMaskIntoConstraints = false
        outer.addFilled(cards)
        outer.addFilled(makeFooter())
        root.addSubview(outer)
        NSLayoutConstraint.activate([
            outer.topAnchor.constraint(equalTo: root.topAnchor),
            outer.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            outer.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            outer.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            root.widthAnchor.constraint(equalToConstant: popoverWidth),
        ])
        view = root
        render()
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        // Live updates while open: data changes, and relative times ("Resets in 1h") tick over.
        subscription = store.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.render() }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.render() }
        }
    }

    override func viewDidDisappear() {
        super.viewDidDisappear()
        subscription = nil
        timer?.invalidate()
        timer = nil
    }

    /// Everything visible in the cards (tooltips included), as text.
    private var snapshot: [String] {
        store.states.flatMap { s in
            [s.id, "\(s.closed)", s.error ?? "", statusNote(s) ?? ""] + s.windows.flatMap { w in
                [w.label, "\(Int(w.pct.rounded()))", w.resetText ?? "", w.group ?? "", w.note ?? ""]
            }
        }
    }

    /// Syncs the footer controls and rebuilds the cards if anything they show has changed: glass views
    /// are costly to build, and the store publishes far more often than the visible text changes.
    func render() {
        syncFooter()
        let now = snapshot
        guard now != shown else { return }
        shown = now

        for v in cards.arrangedSubviews {
            cards.removeArrangedSubview(v)
            v.removeFromSuperview()
        }

        let topWidth = (popoverWidth - 2 * outerPad - cardGap) / 2
        let top = NSStackView(views: [providerCard("Claude", width: topWidth),
                                      providerCard("ChatGPT", width: topWidth)])
        top.orientation = .horizontal
        top.alignment = .top
        top.distribution = .fillEqually
        top.spacing = cardGap
        top.arrangedSubviews[0].heightAnchor.constraint(equalTo: top.arrangedSubviews[1].heightAnchor).isActive = true
        cards.addFilled(top)
        cards.addFilled(antigravityCard(width: popoverWidth - 2 * outerPad))

        view.layoutSubtreeIfNeeded()
        preferredContentSize = NSSize(width: popoverWidth, height: view.fittingSize.height)
    }

    // MARK: Provider cards

    private func state(_ id: String) -> ProviderState {
        store.states.first { $0.id == id } ?? ProviderState(id: id)
    }

    /// Claude and ChatGPT: centered name, then Weekly / 5-hour (and any other) rows.
    private func providerCard(_ id: String, width: CGFloat) -> GlassCard {
        let state = state(id)
        let body = vstack(spacing: 7)
        body.addFilled(header(id, tooltip: statusNote(state)))
        let rows = vstack(spacing: 6)
        if state.windows.isEmpty {
            rows.addFilled(placeholder(for: state))
        } else {
            let inner = width - cardInsets.left - cardInsets.right
            for w in ordered(state.windows) { rows.addFilled(quotaRow(w, width: inner, dimmed: state.closed)) }
        }
        body.addFilled(rows)
        if let err = state.error { body.addFilled(errorLabel(err, width: width)) }
        return GlassCard(content: body, insets: cardInsets).tagged(PopoverID.providerCard + id)
    }

    /// Antigravity: full width, one equal column per distinct group (order of first appearance).
    private func antigravityCard(width: CGFloat) -> GlassCard {
        let state = state("Antigravity")
        let body = vstack(spacing: 7)
        body.addFilled(header("Antigravity", tooltip: statusNote(state)))

        var groups: [(name: String, windows: [QuotaWindow])] = []
        for w in state.windows {
            let g = w.group ?? "Quota"
            if let i = groups.firstIndex(where: { $0.name == g }) {
                groups[i].windows.append(w)
            } else {
                groups.append((g, [w]))
            }
        }

        let columns = NSStackView()
        columns.orientation = .horizontal
        columns.alignment = .top
        columns.distribution = .fillEqually
        columns.spacing = columnGap
        let inner = width - cardInsets.left - cardInsets.right
        let columnWidth = (inner - columnGap * CGFloat(max(groups.count - 1, 0))) / CGFloat(max(groups.count, 1))
        if groups.isEmpty {
            columns.addArrangedSubview(placeholder(for: state))
        }
        for g in groups {
            let col = vstack(spacing: 6).tagged(PopoverID.column + g.name)
            let head = label(g.name, size: 11.5, weight: .medium)
            head.alignment = .center
            head.toolTip = g.windows.compactMap(\.note).first(where: { !$0.isEmpty })
            col.addFilled(head)
            for w in ordered(g.windows) { col.addFilled(quotaRow(w, width: columnWidth, dimmed: state.closed)) }
            columns.addArrangedSubview(col)
        }
        body.addFilled(columns)
        if let err = state.error { body.addFilled(errorLabel(err, width: width)) }
        return GlassCard(content: body, insets: cardInsets).tagged(PopoverID.providerCard + "Antigravity")
    }

    private func header(_ name: String, tooltip: String?) -> NSTextField {
        let l = label(name, size: 13, weight: .semibold)
        l.alignment = .center
        l.toolTip = tooltip
        return l
    }

    /// "Not running" / "Closed · seen 5m ago" / "Idle · …" / "Showing 3m ago" — as the header's tooltip.
    private func statusNote(_ state: ProviderState) -> String? {
        if state.closed {
            guard !state.windows.isEmpty, let t = state.lastGood else { return "Not running" }
            return "Closed · seen \(ago(t))"
        }
        if state.idle, state.error == nil, let t = state.lastGood { return "Idle · \(ago(t))" }
        if state.isStale, let t = state.lastGood { return "Showing \(ago(t))" }
        return nil
    }

    private func placeholder(for state: ProviderState) -> NSTextField {
        let text = state.closed ? "Not running" : state.error != nil ? "No data" : "Waiting…"
        let l = label(text, size: 11, secondary: true).tagged(PopoverID.placeholder)
        l.alignment = .center
        return l
    }

    private func errorLabel(_ text: String, width: CGFloat) -> NSTextField {
        let l = NSTextField(wrappingLabelWithString: "⚠︎ " + text)
        l.font = .systemFont(ofSize: 10.5)
        l.textColor = errorRed
        l.maximumNumberOfLines = 4
        l.preferredMaxLayoutWidth = width - cardInsets.left - cardInsets.right
        return l
    }

    // MARK: Rows

    /// View-only labels: the providers' own wording is shortened, anything else is shown as is.
    nonisolated static func displayLabel(_ label: String) -> String {
        switch label {
        case "5-hour limit": return "5-hour"
        case "Weekly · all models": return "Weekly"
        default: return label
        }
    }

    /// Weekly first, then 5-hour, then everything else (stable within each rank).
    private func ordered(_ windows: [QuotaWindow]) -> [QuotaWindow] {
        func rank(_ w: QuotaWindow) -> Int {
            switch Self.displayLabel(w.label) {
            case "Weekly": return 0
            case "5-hour": return 1
            default: return 2
            }
        }
        return windows.enumerated()
            .sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }
            .map(\.element)
    }

    private func resetTip(_ w: QuotaWindow) -> String {
        guard let left = w.resetText else { return "Reset time unknown" }
        return left == "now" ? "Resets now" : "Resets in \(left)"
    }

    /// Label left, then the time left until the reset, then the percentage. In a row too narrow for all
    /// three (`width`), the time is left out; the tooltip always has it.
    private func quotaRow(_ w: QuotaWindow, width: CGFloat, dimmed: Bool) -> NSView {
        let tip = resetTip(w)

        let title = label(Self.displayLabel(w.label), size: 12).tagged(PopoverID.rowLabel)
        title.setContentHuggingPriority(.defaultLow, for: .horizontal)
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        title.toolTip = tip

        let pct = label("\(Int(w.pct.rounded()))%", size: 13, weight: .medium).tagged(PopoverID.rowPercent)
        pct.font = percentFont
        pct.widthAnchor.constraint(greaterThanOrEqualToConstant: percentWidth).isActive = true
        pct.textColor = w.pct >= 70 ? w.color : .labelColor
        pct.alignment = .right
        pct.setContentHuggingPriority(.required, for: .horizontal)
        pct.setContentCompressionResistancePriority(.required, for: .horizontal)
        pct.toolTip = tip

        var views = [title, pct]
        if let left = w.resetText {
            let time = label(left, size: 11, secondary: true).tagged(PopoverID.rowReset)
            time.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
            time.alignment = .right
            time.setContentHuggingPriority(.required, for: .horizontal)
            time.setContentCompressionResistancePriority(.required, for: .horizontal)
            time.toolTip = tip
            let needed = title.intrinsicContentSize.width + time.intrinsicContentSize.width + percentWidth + 2 * rowGap
            if needed <= width { views.insert(time, at: 1) }
        }

        let row = NSStackView(views: views).tagged(PopoverID.row)
        row.orientation = .horizontal
        row.alignment = .firstBaseline
        row.distribution = .fill
        row.spacing = rowGap
        row.alphaValue = dimmed ? 0.7 : 1
        row.toolTip = tip
        return row
    }

    // MARK: Footer (built once)

    private func makeFooter() -> NSView {
        let quit = GlassButton(symbol: "power", label: "Quit") { NSApplication.shared.terminate(nil) }
            .tagged(PopoverID.quit)
        quit.toolTip = "Quit QuotaPer"
        let refresh = GlassButton(symbol: "arrow.clockwise", label: "Refresh") { [store] in
            Task { await store.refresh(force: true) }
        }.tagged(PopoverID.refresh)
        refresh.toolTip = "Refresh now"
        gearButton.toolTip = "Edit refresh interval"
        confirmButton.toolTip = "Confirm refresh interval"
        cancelButton.toolTip = "Cancel editing"

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        intervalLabel.identifier = NSUserInterfaceItemIdentifier(PopoverID.intervalLabel)
        intervalLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        intervalLabel.textColor = .secondaryLabelColor
        intervalLabel.toolTip = "Refresh interval in seconds"
        intervalLabel.setContentHuggingPriority(.required, for: .horizontal)

        intervalField.identifier = NSUserInterfaceItemIdentifier(PopoverID.intervalField)
        intervalField.isEditable = true
        intervalField.isBezeled = true
        intervalField.bezelStyle = .roundedBezel
        intervalField.controlSize = .small
        intervalField.alignment = .right
        intervalField.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        intervalField.cell?.sendsActionOnEndEditing = false   // Return confirms; leaving the field does not
        intervalField.target = self
        intervalField.action = #selector(intervalFieldReturned)
        intervalField.delegate = self
        intervalField.toolTip = "Refresh interval in seconds"
        intervalField.translatesAutoresizingMaskIntoConstraints = false
        intervalField.widthAnchor.constraint(equalToConstant: 44).isActive = true

        stepper.identifier = NSUserInterfaceItemIdentifier(PopoverID.intervalStepper)
        stepper.minValue = Double(QuotaStore.refreshIntervalRange.lowerBound)
        stepper.maxValue = Double(QuotaStore.refreshIntervalRange.upperBound)
        stepper.increment = 1
        stepper.valueWraps = false
        stepper.controlSize = .small
        stepper.target = self
        stepper.action = #selector(stepperChanged)
        stepper.toolTip = "Refresh interval in seconds"

        let row = NSStackView(views: [quit, refresh, spacer, intervalLabel, gearButton,
                                      intervalField, stepper, confirmButton, cancelButton])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.distribution = .fill
        row.spacing = 6
        row.setCustomSpacing(2, after: intervalField)
        for b in [quit, refresh, gearButton, confirmButton, cancelButton] {
            b.setContentHuggingPriority(.required, for: .horizontal)
        }

        setEditingInterval(false)
        syncFooter()
        return row
    }

    /// Shows the view-mode controls (label, gear) or the edit-mode ones (field, stepper, confirm, cancel);
    /// the hidden ones leave the layout and the key-view loop.
    private func setEditingInterval(_ editing: Bool) {
        editingInterval = editing
        for v in [intervalLabel, gearButton] as [NSView] { v.isHidden = editing }
        for v in [intervalField, stepper, confirmButton, cancelButton] as [NSView] { v.isHidden = !editing }
    }

    /// Mirrors the store into the footer; the field and stepper are left alone while the interval is being edited.
    private func syncFooter() {
        intervalLabel.stringValue = "\(store.refreshInterval)s"
        guard !editingInterval else { return }
        intervalField.stringValue = "\(store.refreshInterval)"
        stepper.integerValue = store.refreshInterval
    }

    private func beginEditingInterval() {
        intervalField.stringValue = "\(store.refreshInterval)"
        stepper.integerValue = store.refreshInterval
        setEditingInterval(true)
        if view.window != nil { intervalField.selectText(nil) }   // focus with the number selected
    }

    /// Applies the field's text (clamped; non-numeric keeps the current interval) and leaves edit mode.
    func confirmInterval() {
        guard editingInterval else { return }
        store.setRefreshInterval(intervalField.stringValue)
        endEditingInterval()
    }

    /// Discards the pending edit and leaves edit mode.
    func cancelIntervalEditing() {
        guard editingInterval else { return }
        endEditingInterval()
    }

    private func endEditingInterval() {
        view.window?.makeFirstResponder(nil)
        setEditingInterval(false)
        syncFooter()
    }

    /// Stepper: only changes the pending value in the field; the store changes on confirm.
    @objc private func stepperChanged() {
        intervalField.stringValue = "\(stepper.integerValue)"
    }

    @objc private func intervalFieldReturned() { confirmInterval() }

    func controlTextDidChange(_ obj: Notification) {
        if let n = Int(intervalField.stringValue.trimmingCharacters(in: .whitespaces)) { stepper.integerValue = n }
    }

    /// Return in the field confirms and Escape cancels. Both are handled here (returning true) so AppKit
    /// does not re-select the field after it has been hidden.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)): confirmInterval()
        case #selector(NSResponder.cancelOperation(_:)): cancelIntervalEditing()
        default: return false
        }
        return true
    }
}

private func label(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular,
                   secondary: Bool = false) -> NSTextField {
    let l = NSTextField(labelWithString: text)
    l.font = .systemFont(ofSize: size, weight: weight)
    l.textColor = secondary ? .secondaryLabelColor : .labelColor
    l.lineBreakMode = .byTruncatingTail
    l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    return l
}
