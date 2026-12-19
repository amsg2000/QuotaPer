import AppKit

// "Liquid Glass" surfaces. On macOS 26+ they are Apple's native glass (NSGlassEffectView, style .regular,
// content placed in its contentView, buttons interactive on macOS 27+), which draws its own edge
// highlight and shadow. On macOS 13-25 the glass is emulated from long-standing AppKit and Core Animation
// APIs: a blurred NSVisualEffectView, a translucent tint, a specular highlight at the top edge, a hairline
// light border and a soft shadow, all with continuous (squircle) corners. Only one of the two is ever
// built for a view. Everything re-resolves when the appearance changes.
//
// Metrics (points unless noted; "light/dark" are the appearance variants):
//   GlassCard    corner radius 16 (default)
//                emulated: material .popover, blend .withinWindow · tint white α 0.34 / 0.07
//                sheen white α 0.55 / 0.20 over the top 55 % · border 1 pt, white α 0.60 / 0.16
//                shadow black α 0.12 / 0.35, radius 8, offset (0, -2)
//   GlassButton  titled: capsule (radius = height / 2) · label 12 pt medium, symbol 11 pt medium,
//                insets 4 / 11 (v / h), symbol-title gap 5
//                icon-only: circle, diameter 24 (radius 12) · symbol 12 pt medium, centered
//                emulated: strength x1.5 of the card tint/sheen/border; hover = +1 emphasis step,
//                pressed = +2 (tint α +0.08 per step in dark, greyer white in light)
//                native: hover tints the glass with label colour α 0.06, pressed α 0.12

@MainActor
func glassIsDark(_ view: NSView) -> Bool {
    view.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
}

private extension NSView {
    /// Adds `view` with its edges pinned to this view's edges, inset by `insets`.
    func addPinned(_ view: NSView, insets: NSEdgeInsets = NSEdgeInsetsZero) {
        view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(view)
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: topAnchor, constant: insets.top),
            view.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -insets.bottom),
            view.leadingAnchor.constraint(equalTo: leadingAnchor, constant: insets.left),
            view.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -insets.right),
        ])
    }
}

/// Native Liquid Glass embedding `content` (pinned to its edges, so the content's size drives the glass),
/// or `nil` before macOS 26.
@MainActor
private func makeNativeGlass(content: NSView, cornerRadius: CGFloat, interactive: Bool) -> NSView? {
    guard #available(macOS 26.0, *) else { return nil }
    let glass = NSGlassEffectView()
    glass.style = .regular
    glass.cornerRadius = cornerRadius
    glass.contentView = content
    if interactive, #available(macOS 27.0, *) { glass.effectIsInteractive = true }
    content.translatesAutoresizingMaskIntoConstraints = false
    NSLayoutConstraint.activate([
        content.topAnchor.constraint(equalTo: glass.topAnchor),
        content.bottomAnchor.constraint(equalTo: glass.bottomAnchor),
        content.leadingAnchor.constraint(equalTo: glass.leadingAnchor),
        content.trailingAnchor.constraint(equalTo: glass.trailingAnchor),
    ])
    return glass
}

// MARK: - Surface

/// Layer-backed translucent surface: tint + top sheen + border. Never takes mouse events.
final class GlassSurfaceView: NSView {
    /// `nil` makes a capsule (radius = height / 2).
    var cornerRadius: CGFloat? { didSet { needsLayout = true } }
    /// Multiplies tint, sheen and border opacity (buttons are more pronounced than cards).
    var strength: CGFloat { didSet { applyAppearance() } }
    /// 0 normal, 1 hover, 2 pressed.
    var emphasis: CGFloat = 0 { didSet { applyAppearance() } }

    private let sheen = CAGradientLayer()

    init(cornerRadius: CGFloat?, strength: CGFloat = 1) {
        self.cornerRadius = cornerRadius
        self.strength = strength
        super.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.cornerCurve = .continuous
        layer?.borderWidth = 1
        sheen.startPoint = CGPoint(x: 0.5, y: 1)   // top (layer space is y-up)
        sheen.endPoint = CGPoint(x: 0.5, y: 0)
        sheen.locations = [0, 0.55, 1]
        layer?.addSublayer(sheen)
        applyAppearance()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        layer?.cornerRadius = cornerRadius ?? bounds.height / 2
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        sheen.frame = bounds
        CATransaction.commit()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyAppearance()
    }

    private func applyAppearance() {
        let dark = glassIsDark(self)
        let s = strength
        let pressed = emphasis >= 2
        effectiveAppearance.performAsCurrentDrawingAppearance {
            let tintAlpha = min((dark ? 0.07 : 0.34) * s + (dark ? 0.08 : 0.10) * emphasis, 0.9)
            let tintWhite: CGFloat = dark ? 1 : 1 - 0.06 * emphasis
            layer?.backgroundColor = NSColor(white: tintWhite, alpha: tintAlpha).cgColor
            layer?.borderColor = NSColor.white.withAlphaComponent(min((dark ? 0.16 : 0.60) * s, 0.9)).cgColor

            let top = min((dark ? 0.20 : 0.55) * s, 0.95) * (pressed ? 0.5 : 1)
            sheen.colors = [NSColor.white.withAlphaComponent(top).cgColor,
                            NSColor.white.withAlphaComponent(top * 0.15).cgColor,
                            NSColor.white.withAlphaComponent(0).cgColor]
        }
    }
}

// MARK: - Card

/// A glass panel hosting `content` inside `insets`.
final class GlassCard: NSView {
    private let radius: CGFloat
    /// Emulated glass only: the card draws its own shadow (native glass brings one).
    private let drawsShadow: Bool

    init(content: NSView, insets: NSEdgeInsets, cornerRadius: CGFloat = 16) {
        radius = cornerRadius
        let host = NSView()
        host.addPinned(content, insets: insets)
        let native = makeNativeGlass(content: host, cornerRadius: cornerRadius, interactive: false)
        drawsShadow = native == nil
        super.init(frame: .zero)

        if let native {
            addPinned(native)
            return
        }

        wantsLayer = true
        layer?.masksToBounds = false          // the shadow lives outside the bounds
        layer?.shadowRadius = 8
        layer?.shadowOffset = CGSize(width: 0, height: -2)

        let blur = NSVisualEffectView()
        blur.material = .popover
        blur.blendingMode = .withinWindow
        blur.state = .active
        blur.wantsLayer = true
        blur.layer?.cornerRadius = cornerRadius
        blur.layer?.cornerCurve = .continuous
        blur.layer?.masksToBounds = true

        addPinned(blur)
        addPinned(GlassSurfaceView(cornerRadius: cornerRadius))
        addPinned(host)
        applyShadow()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func layout() {
        super.layout()
        guard drawsShadow else { return }
        layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: radius, cornerHeight: radius, transform: nil)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyShadow()
    }

    private func applyShadow() {
        guard drawsShadow else { return }
        let dark = glassIsDark(self)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            layer?.shadowColor = NSColor.black.cgColor
            layer?.shadowOpacity = dark ? 0.35 : 0.12
        }
    }
}

// MARK: - Button

/// Glass button with hover and press highlight. Either a capsule with a title and an optional leading
/// SF Symbol, or a circle showing only an SF Symbol. The whole shape is one hit target.
final class GlassButton: NSView {
    /// The visible title; for an icon-only button, its accessibility label (nothing is shown as text).
    let title: String
    /// The SF Symbol name shown, if any.
    let symbol: String?
    /// Tint of the symbol of an icon-only button (`nil`: the default label colour).
    let tint: NSColor?
    let isIconOnly: Bool
    private let action: () -> Void
    /// Exactly one of these backs the button: emulated surface (macOS 13-25) or native glass (26+).
    private var surface: GlassSurfaceView?
    private var nativeGlass: NSView?
    private var symbolImageView: NSImageView?
    private var pressed = false
    private var hovered = false

    /// Capsule button: `title` with an optional leading SF Symbol.
    convenience init(title: String, symbol: String? = nil, action: @escaping () -> Void) {
        self.init(title: title, symbol: symbol, diameter: nil, tint: nil, action: action)
    }

    /// Circular icon-only button showing `symbol`; `label` is what accessibility reads out and `tint`
    /// colours the symbol (default: label colour).
    convenience init(symbol: String, label: String, diameter: CGFloat = 24, tint: NSColor? = nil,
                     action: @escaping () -> Void) {
        self.init(title: label, symbol: symbol, diameter: diameter, tint: tint, action: action)
    }

    /// `diameter` non-nil makes the icon-only circle.
    private init(title: String, symbol: String?, diameter: CGFloat?, tint: NSColor?, action: @escaping () -> Void) {
        self.title = title
        self.symbol = symbol
        self.tint = tint
        self.isIconOnly = diameter != nil
        self.action = action
        super.init(frame: .zero)

        let content = diameter.map { Self.iconContent(symbol: symbol, fallback: title, diameter: $0, tint: tint) }
            ?? Self.titledContent(title: title, symbol: symbol)
        if let glass = makeNativeGlass(content: content, cornerRadius: (diameter ?? 0) / 2, interactive: true) {
            addPinned(glass)
            nativeGlass = glass
        } else {
            let s = GlassSurfaceView(cornerRadius: nil, strength: 1.5)
            addPinned(s)
            addPinned(content)
            surface = s
        }

        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
        symbolImageView = Self.allSubviews(of: content).compactMap { $0 as? NSImageView }.first
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private static func allSubviews(of v: NSView) -> [NSView] { [v] + v.subviews.flatMap { allSubviews(of: $0) } }

    /// The colour the symbol is drawn in (`nil` without a symbol).
    var symbolTint: NSColor? { symbolImageView?.contentTintColor }

    private static func symbolView(_ name: String?, pointSize: CGFloat, tint: NSColor? = nil) -> NSImageView? {
        guard let name, let img = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return nil }
        let iv = NSImageView(image: img)
        iv.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .medium)
        iv.contentTintColor = tint ?? .labelColor
        iv.setAccessibilityElement(false)
        return iv
    }

    private static func titleLabel(_ title: String) -> NSTextField {
        let text = NSTextField(labelWithString: title)
        text.font = .systemFont(ofSize: 12, weight: .medium)
        text.textColor = .labelColor
        text.setAccessibilityElement(false)
        return text
    }

    private static func titledContent(title: String, symbol: String?) -> NSView {
        let views: [NSView] = [symbolView(symbol, pointSize: 11), titleLabel(title)].compactMap { $0 }
        let row = NSStackView(views: views)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 5
        row.edgeInsets = NSEdgeInsets(top: 4, left: 11, bottom: 4, right: 11)
        return row
    }

    /// A `diameter` square with the symbol centered (the title, if the symbol doesn't exist).
    private static func iconContent(symbol: String?, fallback: String, diameter: CGFloat, tint: NSColor?) -> NSView {
        let box = NSView()
        let glyph: NSView = symbolView(symbol, pointSize: 12, tint: tint) ?? titleLabel(fallback)
        glyph.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(glyph)
        box.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            box.widthAnchor.constraint(equalToConstant: diameter),
            box.heightAnchor.constraint(equalToConstant: diameter),
            glyph.centerXAnchor.constraint(equalTo: box.centerXAnchor),
            glyph.centerYAnchor.constraint(equalTo: box.centerYAnchor),
        ])
        return box
    }

    /// Runs the button's action (what a click does).
    func click() { action() }

    /// The whole button is one hit target (the glass, label and symbol inside don't take clicks).
    /// A hidden button must refuse clicks itself: a stack view parks it at (0, 0), on top of Quit.
    override func hitTest(_ point: NSPoint) -> NSView? { !isHidden && frame.contains(point) ? self : nil }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func accessibilityPerformPress() -> Bool { click(); return true }

    override func layout() {
        super.layout()
        if #available(macOS 26.0, *), let glass = nativeGlass as? NSGlassEffectView {
            glass.cornerRadius = bounds.height / 2      // capsule, or circle when square
        }
    }

    override func mouseEntered(with event: NSEvent) { hovered = true; updateEmphasis() }
    override func mouseExited(with event: NSEvent) { hovered = false; updateEmphasis() }
    override func mouseDown(with event: NSEvent) { pressed = true; updateEmphasis() }

    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        pressed = false
        updateEmphasis()
        if inside { click() }
    }

    private func updateEmphasis() {
        let emphasis: CGFloat = pressed ? 2 : hovered ? 1 : 0
        surface?.emphasis = emphasis
        if #available(macOS 26.0, *), let glass = nativeGlass as? NSGlassEffectView {
            glass.tintColor = emphasis == 0 ? nil : NSColor.labelColor.withAlphaComponent(0.06 * emphasis)
        }
    }
}
