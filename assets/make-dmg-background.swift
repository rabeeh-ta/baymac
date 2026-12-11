// Draws the installer window background: swift assets/make-dmg-background.swift Resources
import AppKit

func draw(scale: CGFloat, to path: String) {
    let size = NSSize(width: 520, height: 420)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(size.width * scale), pixelsHigh: Int(size.height * scale),
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = size
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSColor(white: 0.97, alpha: 1).setFill()
    NSRect(origin: .zero, size: size).fill()
    func text(_ string: String, size font: CGFloat, weight: NSFont.Weight, color: NSColor, y: CGFloat) {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: font, weight: weight), .foregroundColor: color, .paragraphStyle: style]
        (string as NSString).draw(in: NSRect(x: 20, y: y, width: size.width - 40, height: font * 1.6), withAttributes: attributes)
    }
    text("Double-click Baymac to install", size: 22, weight: .semibold, color: NSColor(white: 0.13, alpha: 1), y: 350)
    text("It moves itself to Applications and opens.", size: 13, weight: .regular, color: NSColor(white: 0.4, alpha: 1), y: 326)
    let card = NSRect(x: 44, y: 74, width: 432, height: 80)
    NSColor.white.setFill()
    let box = NSBezierPath(roundedRect: card, xRadius: 12, yRadius: 12)
    box.fill()
    NSColor(white: 0.88, alpha: 1).setStroke()
    box.stroke()
    text("Mac says Apple could not verify Baymac?", size: 12.5, weight: .semibold, color: NSColor(white: 0.13, alpha: 1), y: 124)
    text("Click Done, then open System Settings › Privacy & Security.", size: 12, weight: .regular, color: NSColor(white: 0.35, alpha: 1), y: 104)
    text("Scroll down to Security and click Open Anyway.", size: 12, weight: .regular, color: NSColor(white: 0.35, alpha: 1), y: 86)
    NSGraphicsContext.restoreGraphicsState()
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
}

let folder = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "."
draw(scale: 1, to: "\(folder)/DMGBackground.png")
draw(scale: 2, to: "\(folder)/DMGBackground@2x.png")
print("wrote backgrounds to \(folder)")
