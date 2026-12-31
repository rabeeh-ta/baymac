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

/// How screenshot pixels map to the screen. Every coordinate an agent sees or sends is in these pixels. The
/// image is a whole display, or one app's window alone (as it looks even when other windows cover it).
struct ScreenMapping {
    let display: Display
    /// Set when the image is this one window.
    let window: WindowRef?
    /// Image pixels per screen point.
    let scale: CGFloat

    /// Images stay within what vision models take without resizing them again (which would shift
    /// every coordinate): at most 1568 pixels on the long edge and about 1.15 megapixels.
    static let maxEdge: CGFloat = 1568
    static let maxPixels: CGFloat = 1_150_000

    init(display: Display, window: WindowRef? = nil) {
        let frame = window?.frame ?? display.frame
        let byEdge = Self.maxEdge / max(frame.width, frame.height, 1)
        let byArea = (Self.maxPixels / max(frame.width * frame.height, 1)).squareRoot()
        self.display = display
        self.window = window
        self.scale = min(1, byEdge, byArea)
    }

    /// The part of the screen the image shows, in global points.
    var area: CGRect { window?.frame ?? display.frame }

    var imageSize: CGSize {
        CGSize(width: (area.width * scale).rounded(), height: (area.height * scale).rounded())
    }

    /// Image pixel to global point, kept inside the image.
    func screenPoint(_ x: Double, _ y: Double) -> CGPoint {
        let frame = area
        let px = frame.minX + CGFloat(x) / scale
        let py = frame.minY + CGFloat(y) / scale
        return CGPoint(x: min(max(px, frame.minX), frame.maxX - 1), y: min(max(py, frame.minY), frame.maxY - 1))
    }

    func imagePoint(_ point: CGPoint) -> CGPoint {
        CGPoint(x: ((point.x - area.minX) * scale).rounded(),
                y: ((point.y - area.minY) * scale).rounded())
    }

    func imageRect(_ rect: CGRect) -> CGRect {
        let origin = imagePoint(rect.origin)
        return CGRect(x: origin.x, y: origin.y, width: (rect.width * scale).rounded(), height: (rect.height * scale).rounded())
    }

    var description: String {
        let size = imageSize
        if let window {
            let title = window.title.isEmpty ? "" : " \"\(window.title.cell(limit: 60))\""
            return "window\(title) of \(window.appName) · coordinates are pixels of its \(Int(size.width))x\(Int(size.height)) "
                + "screenshot, which shows that window alone, even when other windows cover it"
        }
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
    /// Each agent's latest screenshot or UI state, which its coordinates refer to.
    private var lastMappings: [String: ScreenMapping] = [:]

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
        remember(ScreenMapping(display: targetDisplay(near: point)))
    }

    /// The mapping for a screenshot of one window; it becomes the one the agent's coordinates refer to.
    @discardableResult
    func windowMapping(_ window: WindowRef) -> ScreenMapping {
        let center = CGPoint(x: window.frame.midX, y: window.frame.midY)
        let display = displays().first { $0.frame.contains(center) } ?? targetDisplay(near: center)
        return remember(ScreenMapping(display: display, window: window))
    }

    private func remember(_ mapping: ScreenMapping) -> ScreenMapping {
        lock.lock()
        lastMappings[Caller.current.key] = mapping
        lock.unlock()
        return mapping
    }

    /// The mapping of this agent's latest screenshot or UI state, which its coordinates refer to.
    func mappingForInput() -> ScreenMapping {
        lock.lock()
        let mapping = lastMappings[Caller.current.key]
        lock.unlock()
        guard let mapping else { return currentMapping() }
        // A window moves; keep its pixels on the window rather than on where it used to be.
        if let window = mapping.window, let moved = Windows.info(window.id), moved.frame.size == window.frame.size,
           moved.frame.origin != window.frame.origin {
            return remember(ScreenMapping(display: mapping.display, window: moved))
        }
        return mapping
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

    /// The display or window, scaled to the mapping, as JPEG, optionally with boxes drawn on it.
    func screenshot(_ mapping: ScreenMapping, annotations: [Annotation] = []) throws -> Data {
        try Self.requireRecording()
        let image = try mapping.window.map(Windows.capture) ?? capture(rect: mapping.display.frame)
        return try render(image, size: mapping.imageSize, annotations: annotations, mapping: mapping)
    }

    /// Writes a full-size picture of a window, or of a display, to a PNG or JPEG file. Returns its size and path.
    func save(window: WindowRef?, display: Display, to path: String, overwrite: Bool) throws -> (CGSize, String) {
        try Self.requireRecording()
        let expanded = (path as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else { throw ToolError("save_to must be a full path, such as ~/Desktop/page.png.") }
        let type: String
        switch (expanded as NSString).pathExtension.lowercased() {
        case "png": type = "public.png"
        case "jpg", "jpeg": type = "public.jpeg"
        default: throw ToolError("save_to must end in .png or .jpg.")
        }
        let image = try window.map(Windows.capture) ?? capture(rect: display.frame)
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, type as CFString, 1, nil) else {
            throw ToolError("Couldn't encode the screenshot.")
        }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { throw ToolError("Couldn't encode the screenshot.") }
        do {
            try (data as Data).write(to: URL(fileURLWithPath: expanded), options: overwrite ? .atomic : .withoutOverwriting)
        } catch CocoaError.fileWriteFileExists {
            throw ToolError("\(expanded) already exists. Pick another name, or pass overwrite=true.")
        } catch {
            throw ToolError("Couldn't save the screenshot: \(error.localizedDescription)")
        }
        return (CGSize(width: image.width, height: image.height), expanded)
    }

    /// Part of the screen, or of the mapping's window, at up to its full resolution, within the image limits.
    func zoom(rect: CGRect, in mapping: ScreenMapping) throws -> (Data, CGSize) {
        try Self.requireRecording()
        var image: CGImage
        if let window = mapping.window {
            let whole = try Windows.capture(window)
            let pixels = CGFloat(whole.width) / max(window.frame.width, 1)
            let crop = CGRect(x: (rect.minX - window.frame.minX) * pixels, y: (rect.minY - window.frame.minY) * pixels,
                              width: rect.width * pixels, height: rect.height * pixels).integral
            guard let part = whole.cropping(to: crop) else { throw ToolError("That region is outside the window.") }
            image = part
        } else {
            image = try capture(rect: rect)
        }
        let width = CGFloat(image.width), height = CGFloat(image.height)
        let fit = min(1, ScreenMapping.maxEdge / max(width, height), (ScreenMapping.maxPixels / (width * height)).squareRoot())
        let size = CGSize(width: max(1, (width * fit).rounded()), height: max(1, (height * fit).rounded()))
        return (try render(image, size: size, annotations: [], mapping: nil), size)
    }

    private func capture(rect: CGRect) throws -> CGImage {
        let area = [rect.minX, rect.minY, rect.width, rect.height].map { String(Int($0.rounded())) }.joined(separator: ",")
        return try Self.runScreencapture(["-x", "-t", "png", "-R", area])
    }

    /// Runs screencapture with `arguments` and the output file, and decodes what it wrote.
    static func runScreencapture(_ arguments: [String]) throws -> CGImage {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("baymac-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: file) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = arguments + [file.path]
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
