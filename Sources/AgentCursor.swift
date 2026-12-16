import AppKit
import QuartzCore

/// A blue "Baymac" pointer, as on the website, that shows where an agent is pointing, so the person at the Mac can tell the
/// agent's clicks from their own. It glides to each point before the agent acts, pulses on clicks, ignores
/// the mouse, and fades once the agent has stopped pointing for a moment. Agents' screenshots leave it out.
///
/// The control queue calls in; the window work runs on the main thread.
final class AgentCursor {
    static let shared = AgentCursor()

    /// How long the pointer stays after the agent's last pointer action.
    private static let linger: TimeInterval = 3
    /// How long the glide to a new point takes; the agent waits for it, so the person sees where it's going.
    private static let glide: TimeInterval = 0.25

    private var panel: NSPanel?
    private var view: AgentCursorView?
    /// Where the tip is, in global points with the origin at the top left of the main display.
    private var tip: CGPoint?
    private var hideGeneration = 0

    private init() {}

    private var enabled: Bool { Settings.shared.showAgentCursor }

    /// Glides to `point` and waits for the glide, before the agent's pointer event goes out.
    func moveTo(_ point: CGPoint) {
        guard enabled else { return }
        let glided = onMain { () -> Bool in
            setLabel(nil)
            // Set off from where the agent last pointed, or else from the person's own pointer.
            let start = tip ?? Input.cursor
            show(at: start)
            guard hypot(point.x - start.x, point.y - start.y) > 2 else { return false }
            place(point, animated: true)
            return true
        }
        if glided { delay(Self.glide + 0.03) }
    }

    /// Follows the pointer as it moves, without a glide: for drags.
    func follow(_ point: CGPoint) {
        guard enabled else { return }
        DispatchQueue.main.async { [self] in show(at: point) }
    }

    /// Glides to `point` to show the person something, with `note` on its label instead of "Baymac", and stays for
    /// `linger` seconds. point_at asks for this on purpose, so it shows even when the pointer is turned off for actions.
    func point(at point: CGPoint, note: String?, linger: TimeInterval) {
        onMain {
            let start = tip ?? Input.cursor
            show(at: start)
            setLabel(note)
            place(point, animated: hypot(point.x - start.x, point.y - start.y) > 2)
            scheduleHide(after: linger)
        }
        delay(Self.glide + 0.03)
        DispatchQueue.main.async { [self] in view?.pulse() }
    }

    /// A ring at the tip, for a click.
    func pulse() {
        guard enabled else { return }
        DispatchQueue.main.async { [self] in
            view?.pulse()
            scheduleHide()
        }
    }

    // MARK: Window

    private func show(at point: CGPoint) {
        let panel = self.panel ?? makePanel()
        place(point, animated: false)
        panel.alphaValue = 1
        panel.orderFrontRegardless()
    }

    private func place(_ point: CGPoint, animated: Bool) {
        guard let panel else { return }
        tip = point
        let frame = NSRect(origin: Self.panelOrigin(for: point), size: view?.size ?? AgentCursorView.minimumSize)
        if animated {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = Self.glide
                context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                panel.animator().setFrame(frame, display: true)
            }
        } else {
            panel.setFrame(frame, display: true)
        }
        scheduleHide()
    }

    /// Fades out once the agent has been still for `linger`. Each action starts the wait again.
    private func scheduleHide(after linger: TimeInterval = AgentCursor.linger) {
        hideGeneration += 1
        let generation = hideGeneration
        DispatchQueue.main.asyncAfter(deadline: .now() + linger) { [weak self] in
            guard let self, let panel = self.panel, generation == self.hideGeneration else { return }
            NSAnimationContext.runAnimationGroup({ context in
                context.duration = 0.4
                panel.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                // The agent pointed again while it faded: stay.
                guard let self, generation == self.hideGeneration else { return }
                panel.orderOut(nil)
                self.tip = nil
                self.setLabel(nil)
            })
        }
    }

    private func makePanel() -> NSPanel {
        let view = AgentCursorView(frame: NSRect(origin: .zero, size: AgentCursorView.minimumSize))
        let panel = NSPanel(contentRect: view.frame, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        panel.contentView = view
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        // Agents' screenshots leave it out, so it never hides what they look for.
        panel.sharingType = .none
        panel.setAccessibilityElement(false)
        self.panel = panel
        self.view = view
        return panel
    }

    /// The panel's bottom-left origin, in Cocoa's coordinates, that puts the tip on `point`.
    private static func panelOrigin(for point: CGPoint) -> NSPoint {
        let mainHeight = NSScreen.screens.first?.frame.height ?? 0
        let tip = AgentCursorView.tip
        return NSPoint(x: point.x - tip.x, y: mainHeight - point.y - (AgentCursorView.minimumSize.height - tip.y))
    }

    /// The pointer's label: a note from point_at, or "Baymac". The panel widens to fit it.
    private func setLabel(_ note: String?) {
        let text = note.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).cell(limit: 60) }.flatMap { $0.isEmpty ? nil : $0 }
            ?? "Baymac"
        guard let view, view.label != text else { return }
        view.label = text
        guard let panel else { return }
        var frame = panel.frame
        frame.size = view.size
        panel.setFrame(frame, display: true)
        view.frame = NSRect(origin: .zero, size: view.size)
    }
}

/// The blue pointer and its "Baymac" label, drawn as on the website's demo. Flipped, so it lays out like the SVG.
private final class AgentCursorView: NSView {
    static let minimumSize = NSSize(width: 168, height: 112)

    /// "Baymac", or a note while pointing something out.
    var label = "Baymac" { didSet { needsDisplay = true } }

    /// Room for the pointer, the click ring and the label.
    var size: NSSize {
        NSSize(width: max(Self.minimumSize.width, ceil(pillRect.maxX) + 12), height: Self.minimumSize.height)
    }

    private var labelText: NSAttributedString {
        NSAttributedString(string: label, attributes: [.font: Self.labelFont, .foregroundColor: NSColor.white])
    }

    /// The label's pill, tucked under the pointer's tail as on the site (left 2.7, top 2.8 of a 3.9-wide pointer).
    private var pillRect: NSRect {
        let textSize = labelText.size()
        let width = 36 * Self.scale   // the artwork's width in points
        return NSRect(x: Self.origin.x + width * 2.7 / 3.9, y: Self.origin.y + width * 2.8 / 3.9,
                      width: ceil(textSize.width) + 18, height: ceil(textSize.height) + 7)
    }
    /// Where the pointer's 36-unit artwork starts; the margin leaves room for the click ring.
    private static let origin = NSPoint(x: 40, y: 40)
    /// Points per unit of the artwork.
    private static let scale: CGFloat = 30 / 36
    /// The hot spot: the rounded tip of the artwork, at about (2.4, 2.4).
    static let tip = NSPoint(x: origin.x + 2.4 * scale, y: origin.y + 2.4 * scale)

    private static let blue = NSColor(srgbRed: 0x15 / 255.0, green: 0x4e / 255.0, blue: 0xf9 / 255.0, alpha: 1)

    override var isFlipped: Bool { true }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    /// The website's pointer: M2 4 Q1 1 4 2 L32 14 Q35 15.5 32 17 L20 20 17 32 Q15.5 35 14 32 Z.
    private static func pointerPath() -> CGPath {
        func p(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: origin.x + x * scale, y: origin.y + y * scale) }
        let path = CGMutablePath()
        path.move(to: p(2, 4))
        path.addQuadCurve(to: p(4, 2), control: p(1, 1))
        path.addLine(to: p(32, 14))
        path.addQuadCurve(to: p(32, 17), control: p(35, 15.5))
        path.addLine(to: p(20, 20))
        path.addLine(to: p(17, 32))
        path.addQuadCurve(to: p(14, 32), control: p(15.5, 35))
        path.closeSubpath()
        return path
    }

    private static let labelFont: NSFont = {
        let base = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        guard let rounded = base.fontDescriptor.withDesign(.rounded) else { return base }
        return NSFont(descriptor: rounded, size: 12.5) ?? base
    }()

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let shadow = NSColor.black.withAlphaComponent(0.22).cgColor

        // A soft shadow under the whole mark, as the site's drop-shadow.
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        context.setShadow(offset: CGSize(width: 0, height: 2.5), blur: 5, color: shadow)

        let arrow = Self.pointerPath()
        context.addPath(arrow)
        context.setFillColor(Self.blue.cgColor)
        context.fillPath()
        context.addPath(arrow)
        context.setStrokeColor(NSColor.white.cgColor)
        context.setLineWidth(2.2 * Self.scale)
        context.setLineJoin(.round)
        context.strokePath()

        // The label, under the pointer's tail.
        let text = labelText
        let textSize = text.size()
        let pill = pillRect
        let shape = NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2)
        Self.blue.setFill()
        shape.fill()
        context.endTransparencyLayer()

        // A hairline so the pill holds its edge on blue backgrounds.
        NSColor.white.withAlphaComponent(0.85).setStroke()
        shape.lineWidth = 1
        shape.stroke()
        text.draw(at: NSPoint(x: pill.minX + 9, y: pill.midY - textSize.height / 2))
    }

    /// A ring that spreads from the tip and fades, for a click: white, as on the site, with a blue edge so it
    /// shows on white windows too.
    func pulse() {
        guard let layer else { return }
        // The layer isn't flipped: measure the tip from the bottom.
        let center = CGPoint(x: Self.tip.x, y: bounds.height - Self.tip.y)
        let radius: CGFloat = 13
        func ring(_ color: NSColor, width: CGFloat) -> CAShapeLayer {
            let ring = CAShapeLayer()
            ring.frame = CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
            ring.path = CGPath(ellipseIn: CGRect(x: 0, y: 0, width: radius * 2, height: radius * 2), transform: nil)
            ring.fillColor = nil
            ring.strokeColor = color.cgColor
            ring.lineWidth = width
            ring.opacity = 0
            return ring
        }
        let rings = [ring(Self.blue.withAlphaComponent(0.9), width: 4.5), ring(.white, width: 2.5)]
        let group = CAAnimationGroup()
        let grow = CABasicAnimation(keyPath: "transform.scale")
        grow.fromValue = 0.4
        grow.toValue = 2.4
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        group.animations = [grow, fade]
        group.duration = 0.48
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        CATransaction.begin()
        CATransaction.setCompletionBlock { rings.forEach { $0.removeFromSuperlayer() } }
        for ring in rings {
            layer.addSublayer(ring)
            ring.add(group, forKey: "pulse")
        }
        CATransaction.commit()
    }
}
