import AppKit

/// Small AppKit building blocks shared by Settings and the setup guide.
enum UI {
    static func heading(_ text: String, size: CGFloat = 20) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: size, weight: .semibold)
        return label
    }

    static func label(_ text: String, size: CGFloat = 13, weight: NSFont.Weight = .regular, color: NSColor = .labelColor) -> NSTextField {
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: size, weight: weight)
        label.textColor = color
        label.lineBreakMode = .byTruncatingMiddle
        return label
    }

    static func paragraph(_ text: String, width: CGFloat, size: CGFloat = 13, color: NSColor = .secondaryLabelColor) -> NSTextField {
        let label = NSTextField(wrappingLabelWithString: text)
        label.font = .systemFont(ofSize: size)
        label.textColor = color
        label.isSelectable = false
        label.preferredMaxLayoutWidth = width
        label.translatesAutoresizingMaskIntoConstraints = false
        label.widthAnchor.constraint(equalToConstant: width).isActive = true
        return label
    }

    static func mono(_ text: String, width: CGFloat) -> NSTextField {
        let field = NSTextField(wrappingLabelWithString: text)
        field.font = .monospacedSystemFont(ofSize: 11.5, weight: .regular)
        field.isSelectable = true
        field.preferredMaxLayoutWidth = width
        field.translatesAutoresizingMaskIntoConstraints = false
        field.widthAnchor.constraint(equalToConstant: width).isActive = true
        return field
    }

    static func button(_ title: String, _ target: AnyObject, _ action: Selector, primary: Bool = false) -> NSButton {
        let button = NSButton(title: title, target: target, action: action)
        button.bezelStyle = .rounded
        if primary { button.keyEquivalent = "\r" }
        return button
    }

    static func confirmCopy(_ button: NSButton) {
        let original = button.title
        guard original != "Copied" else { return }
        button.title = "Copied"
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak button] in
            button?.title = original
        }
    }

    static func checkbox(_ title: String, _ target: AnyObject, _ action: Selector, on: Bool) -> NSButton {
        let box = NSButton(checkboxWithTitle: title, target: target, action: action)
        box.state = on ? .on : .off
        return box
    }

    static func row(_ views: [NSView], spacing: CGFloat = 8) -> NSStackView {
        let row = NSStackView(views: views)
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = spacing
        return row
    }

    static func column(_ views: [NSView], spacing: CGFloat = 10) -> NSStackView {
        let column = NSStackView(views: views)
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = spacing
        return column
    }

    static func symbol(_ name: String, _ color: NSColor, size: CGFloat = 15) -> NSImageView {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: size, weight: .medium))
        let view = NSImageView(image: image ?? NSImage())
        view.contentTintColor = color
        view.setContentHuggingPriority(.required, for: .horizontal)
        return view
    }

    static func status(_ ok: Bool, _ text: String, pending: Bool = false) -> NSStackView {
        let symbol = ok ? "checkmark.circle.fill" : pending ? "circle.dotted" : "exclamationmark.circle.fill"
        let color: NSColor = ok ? .systemGreen : pending ? .secondaryLabelColor : .systemOrange
        return row([self.symbol(symbol, color), label(text, weight: .medium)])
    }

    static func separator() -> NSBox {
        let box = NSBox()
        box.boxType = .separator
        return box
    }

    /// A tinted card around a view, for notes, warnings and code. Sized by its content.
    static func card(_ content: NSView, tint: NSColor) -> NSView {
        let card = CardView(tint: tint)
        content.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(content)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: card.topAnchor, constant: 9),
            content.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -9),
            content.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
            content.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12),
        ])
        return card
    }

    static func callout(_ symbol: String, _ text: String, tint: NSColor, width: CGFloat) -> NSView {
        let content = row([self.symbol(symbol, tint), paragraph(text, width: width - 54, size: 12, color: .labelColor)], spacing: 8)
        content.alignment = .top
        return card(content, tint: tint)
    }

    /// A big rounded tile with a symbol, at the top of a guide page.
    static func tile(_ symbol: String, _ color: NSColor) -> NSView {
        let view = TileView(symbol: symbol, color: color)
        view.translatesAutoresizingMaskIntoConstraints = false
        view.widthAnchor.constraint(equalToConstant: 64).isActive = true
        view.heightAnchor.constraint(equalToConstant: 64).isActive = true
        return view
    }
}

private final class CardView: NSView {
    private let tint: NSColor

    init(tint: NSColor) {
        self.tint = tint
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 8, yRadius: 8)
        tint.withAlphaComponent(0.07).setFill()
        path.fill()
        tint.withAlphaComponent(0.3).setStroke()
        path.stroke()
    }
}

private final class TileView: NSView {
    private let symbol: String
    private let color: NSColor

    init(symbol: String, color: NSColor) {
        self.symbol = symbol
        self.color = color
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds, xRadius: 15, yRadius: 15)
        let gradient = NSGradient(starting: color.blended(withFraction: 0.25, of: .white) ?? color, ending: color)
        gradient?.draw(in: path, angle: -90)
        guard let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 28, weight: .semibold)) else { return }
        let white = NSImage(size: image.size, flipped: false) { rect in
            image.draw(in: rect)
            NSColor.white.set()
            rect.fill(using: .sourceAtop)
            return true
        }
        let size = white.size
        white.draw(in: NSRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2, width: size.width, height: size.height))
    }
}

/// Dots under the guide showing which page you're on.
final class PageDots: NSView {
    private let count: Int
    var current = 0 { didSet { needsDisplay = true } }

    init(count: Int) {
        self.count = count
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { nil }

    override var intrinsicContentSize: NSSize { NSSize(width: CGFloat(count) * 14, height: 8) }

    override func draw(_ dirtyRect: NSRect) {
        for index in 0..<count {
            (index == current ? NSColor.controlAccentColor : NSColor.labelColor.withAlphaComponent(0.2)).setFill()
            NSBezierPath(ovalIn: NSRect(x: CGFloat(index) * 14 + 1, y: bounds.midY - 3, width: 6, height: 6)).fill()
        }
    }
}

/// Uses the same mascot as the landing page, with a native gradient in both appearances.
final class WelcomeBanner: NSView {
    private let mascot = Bundle.main.url(forResource: "Welcome", withExtension: "png").flatMap { NSImage(contentsOf: $0) }

    init(width: CGFloat) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(equalToConstant: width).isActive = true
        heightAnchor.constraint(equalToConstant: 144).isActive = true
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { nil }

    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds, xRadius: 18, yRadius: 18)
        shape.addClip()
        let dark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let start = dark ? NSColor(srgbRed: 0.08, green: 0.16, blue: 0.32, alpha: 1)
                         : NSColor(srgbRed: 0.91, green: 0.96, blue: 1, alpha: 1)
        NSGradient(starting: start, ending: .systemBlue.withAlphaComponent(0.44))?.draw(in: bounds, angle: 10)
        mascot?.draw(in: NSRect(x: bounds.maxX - 191, y: -28, width: 163, height: 163))
        let font = NSFont.systemFont(ofSize: 29, weight: .bold)
        let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor]
        ("Give your AI" as NSString).draw(at: NSPoint(x: 26, y: 71), withAttributes: attrs)
        ("agents " as NSString).draw(at: NSPoint(x: 26, y: 38), withAttributes: attrs)
        let offset = ("agents " as NSString).size(withAttributes: attrs).width
        ("hands." as NSString).draw(at: NSPoint(x: 26 + offset, y: 38), withAttributes: [
            .font: font, .foregroundColor: dark ? NSColor.systemTeal : NSColor.systemBlue,
        ])
    }
}
