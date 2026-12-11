import AppKit
import CoreGraphics
import CoreText
import ImageIO

struct Display {
    let id: CGDirectDisplayID
    let name: String
    /// In global points, origin at the top left of the main display (the coordinate space CGEvent uses).
    let frame: CGRect
}

/// How screenshot pixels map to the screen. Every coordinate an agent sees or sends is in these pixels.
struct ScreenMapping {
    let display: Display
    /// Image pixels per screen point.
    let scale: CGFloat

    /// Images stay within what vision models take without resizing them again (which would shift
    /// every coordinate): at most 1568 pixels on the long edge and about 1.15 megapixels.
    static let maxEdge: CGFloat = 1568
    static let maxPixels: CGFloat = 1_150_000

    init(display: Display) {
        let frame = display.frame
        let byEdge = Self.maxEdge / max(frame.width, frame.height, 1)
        let byArea = (Self.maxPixels / max(frame.width * frame.height, 1)).squareRoot()
        self.display = display
        self.scale = min(1, byEdge, byArea)
    }

    var imageSize: CGSize {
        CGSize(width: (display.frame.width * scale).rounded(), height: (display.frame.height * scale).rounded())
    }

    /// Image pixel to global point, kept on the display.
    func screenPoint(_ x: Double, _ y: Double) -> CGPoint {
        let frame = display.frame
        let px = frame.minX + CGFloat(x) / scale
        let py = frame.minY + CGFloat(y) / scale
        return CGPoint(x: min(max(px, frame.minX), frame.maxX - 1), y: min(max(py, frame.minY), frame.maxY - 1))
    }

    func imagePoint(_ point: CGPoint) -> CGPoint {
        CGPoint(x: ((point.x - display.frame.minX) * scale).rounded(),
                y: ((point.y - display.frame.minY) * scale).rounded())
    }

    func imageRect(_ rect: CGRect) -> CGRect {
        let origin = imagePoint(rect.origin)
        return CGRect(x: origin.x, y: origin.y, width: (rect.width * scale).rounded(), height: (rect.height * scale).rounded())
    }

    var description: String {
        let size = imageSize
        return "display \"\(display.name)\" · coordinates are pixels of its \(Int(size.width))x\(Int(size.height)) screenshot"
    }
}

/// A box to draw on a screenshot: an element's bounds and its id.
struct Annotation {
    let rect: CGRect
    let label: String
    let interactive: Bool
}

/// Displays, the coordinate mapping agents work in, and screen capture.
final class Screen {
    static let shared = Screen()

    private let lock = NSLock()
    private var pinnedDisplayID: CGDirectDisplayID?
    private var lastMapping: ScreenMapping?

    func displays() -> [Display] {
        var count: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &count)
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        CGGetActiveDisplayList(count, &ids, &count)
        let names: [CGDirectDisplayID: String] = onMain {
            var names: [CGDirectDisplayID: String] = [:]
            for screen in NSScreen.screens {
                if let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                    names[CGDirectDisplayID(number.uint32Value)] = screen.localizedName
                }
            }
            return names
        }
        return ids.prefix(Int(count)).map { id in
            let fallback = CGDisplayIsBuiltin(id) != 0 ? "Built-in Display" : "Display \(id)"
            return Display(id: id, name: names[id] ?? fallback, frame: CGDisplayBounds(id))
        }
    }

    /// The display agents are looking at: the pinned one, else the one with the frontmost window.
    func targetDisplay(near point: CGPoint? = nil) -> Display {
        let all = displays()
        let fallback = Display(id: CGMainDisplayID(), name: "Display", frame: CGDisplayBounds(CGMainDisplayID()))
        let main: Display = all.first(where: { CGDisplayIsMain($0.id) != 0 }) ?? all.first ?? fallback
        lock.lock()
        let pinned = pinnedDisplayID
        lock.unlock()
        if let pinned, let display = all.first(where: { $0.id == pinned }) { return display }
        if let point = point ?? frontmostWindowCenter(), let display = all.first(where: { $0.frame.contains(point) }) {
            return display
        }
        return main
    }

    /// The mapping a screenshot taken now would have; it becomes the one coordinates refer to.
    @discardableResult
    func currentMapping(near point: CGPoint? = nil) -> ScreenMapping {
        let mapping = ScreenMapping(display: targetDisplay(near: point))
        lock.lock()
        lastMapping = mapping
        lock.unlock()
        return mapping
    }

    /// The mapping of the latest screenshot or UI state, which incoming coordinates refer to.
    func mappingForInput() -> ScreenMapping {
        lock.lock()
        let mapping = lastMapping
        lock.unlock()
        return mapping ?? currentMapping()
    }

    func pin(_ display: Display?) {
        lock.lock()
        pinnedDisplayID = display?.id
        lock.unlock()
    }

    private func frontmostWindowCenter() -> CGPoint? {
        guard let pid = onMain({ NSWorkspace.shared.frontmostApplication?.processIdentifier }) else { return nil }
        if let frame = AXUI.focusedWindowFrame(pid: pid) { return CGPoint(x: frame.midX, y: frame.midY) }
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[CFString: Any]] else { return nil }
        for window in windows {
            guard (window[kCGWindowOwnerPID] as? pid_t) == pid, (window[kCGWindowLayer] as? Int) == 0,
                  let bounds = window[kCGWindowBounds] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { continue }
            return CGPoint(x: rect.midX, y: rect.midY)
        }
        return nil
    }

    // MARK: Capture

    static var canRecord: Bool { CGPreflightScreenCaptureAccess() }

    static func requireRecording() throws {
        guard canRecord else {
            throw ToolError("Baymac can't see the screen yet: it needs Screen Recording permission. Ask the user to "
                + "turn on Baymac in System Settings › Privacy & Security › Screen & System Audio Recording, then "
                + "quit and reopen Baymac. Until then, get_ui_state works without screenshots.")
        }
    }

    /// The whole display, scaled to the mapping, as JPEG, optionally with boxes drawn on it.
    func screenshot(_ mapping: ScreenMapping, annotations: [Annotation] = []) throws -> Data {
        try Self.requireRecording()
        let image = try capture(rect: mapping.display.frame)
        return try render(image, size: mapping.imageSize, annotations: annotations, mapping: mapping)
    }

    /// Part of the screen at up to its full resolution, within the image limits.
    func zoom(rect: CGRect) throws -> (Data, CGSize) {
        try Self.requireRecording()
        let image = try capture(rect: rect)
        let width = CGFloat(image.width), height = CGFloat(image.height)
        let fit = min(1, ScreenMapping.maxEdge / max(width, height), (ScreenMapping.maxPixels / (width * height)).squareRoot())
        let size = CGSize(width: max(1, (width * fit).rounded()), height: max(1, (height * fit).rounded()))
        return (try render(image, size: size, annotations: [], mapping: nil), size)
    }

    private func capture(rect: CGRect) throws -> CGImage {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("baymac-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: file) }
        let area = [rect.minX, rect.minY, rect.width, rect.height].map { String(Int($0.rounded())) }.joined(separator: ",")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-t", "png", "-R", area, file.path]
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            process.waitUntilExit()
        } catch {
            throw ToolError("Couldn't run screencapture: \(error.localizedDescription)")
        }
        // Read the file into memory and decode it now: the image is otherwise decoded lazily, after the
        // deferred removal above has deleted the file, and comes out black.
        guard let data = try? Data(contentsOf: file),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else {
            throw ToolError("The screenshot failed. Baymac may need Screen Recording permission.")
        }
        return image
    }

    private func render(_ image: CGImage, size: CGSize, annotations: [Annotation], mapping: ScreenMapping?) throws -> Data {
        let width = Int(size.width), height = Int(size.height)
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipFirst.rawValue) else {
            throw ToolError("Couldn't prepare the screenshot.")
        }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        if !annotations.isEmpty { draw(annotations, in: context, height: CGFloat(height)) }
        guard let output = context.makeImage() else { throw ToolError("Couldn't render the screenshot.") }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else {
            throw ToolError("Couldn't encode the screenshot.")
        }
        CGImageDestinationAddImage(destination, output, [kCGImageDestinationLossyCompressionQuality: 0.8] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw ToolError("Couldn't encode the screenshot.") }
        return data as Data
    }

    /// Dashed boxes with their ids, in image pixels (origin top left), as on the Android server.
    private func draw(_ annotations: [Annotation], in context: CGContext, height: CGFloat) {
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 10, nil)
        for annotation in annotations {
            let color = annotation.interactive
                ? CGColor(red: 0.93, green: 0.1, blue: 0.2, alpha: 0.9)
                : CGColor(red: 0.1, green: 0.4, blue: 0.95, alpha: 0.75)
            // Flip to Core Graphics' bottom-left origin.
            let rect = CGRect(x: annotation.rect.minX, y: height - annotation.rect.maxY,
                              width: annotation.rect.width, height: annotation.rect.height)
            context.setStrokeColor(color)
            context.setLineWidth(1.5)
            context.setLineDash(phase: 0, lengths: [4, 2])
            context.stroke(rect.insetBy(dx: 0.75, dy: 0.75))
            context.setLineDash(phase: 0, lengths: [])

            let attributes: [NSAttributedString.Key: Any] = [
                NSAttributedString.Key(kCTFontAttributeName as String): font,
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(red: 1, green: 1, blue: 1, alpha: 1),
            ]
            let line = CTLineCreateWithAttributedString(NSAttributedString(string: annotation.label, attributes: attributes))
            let bounds = CTLineGetBoundsWithOptions(line, [])
            let pill = CGRect(x: rect.minX, y: rect.maxY - bounds.height - 4, width: bounds.width + 6, height: bounds.height + 4)
            context.setFillColor(color)
            context.fill(pill)
            context.textMatrix = .identity
            context.textPosition = CGPoint(x: pill.minX + 3, y: pill.minY + 2 - bounds.minY)
            CTLineDraw(line, context)
        }
    }
}
