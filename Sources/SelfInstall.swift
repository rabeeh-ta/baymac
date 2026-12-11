import AppKit

/// Opening Baymac from its disk image installs it: Baymac quits any older copy, copies itself into
/// Applications, reopens from there, and the new copy ejects the disk. No dragging needed.
enum SelfInstall {
    static let destination = URL(fileURLWithPath: "/Applications/Baymac.app")
    /// Passed to the installed copy, followed by the disk image's mount point (possibly empty).
    static let installedFlag = "--installed-from"

    /// Whether this copy runs from a disk image. Disk images, and the read-only copies macOS
    /// translocates downloaded apps to, are read-only; a build or an installed copy isn't.
    static var isRunningFromDiskImage: Bool {
        let bundle = Bundle.main.bundleURL
        guard bundle.standardizedFileURL.path != destination.path else { return false }
        return (try? bundle.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly == true
    }

    /// The mount point the installed copy should eject, when this launch came from the installer.
    static var volumeToEject: String? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: installedFlag) else { return nil }
        return index + 1 < arguments.count ? arguments[index + 1] : ""
    }

    /// Copies this app into Applications and opens the copy, which takes over. Returns false when
    /// it couldn't, so this copy carries on running instead.
    static func install(completion: @escaping (Bool) -> Void) {
        let source = Bundle.main.bundleURL
        let volume = diskImageVolume()?.path ?? ""
        quitOtherCopies()
        let files = FileManager.default
        var previous: NSURL?
        if files.fileExists(atPath: destination.path) {
            do { try files.trashItem(at: destination, resultingItemURL: &previous) } catch { return completion(false) }
        }
        guard run("/usr/bin/ditto", [source.path, destination.path]) else {
            // Put the old copy back rather than leave nothing installed.
            if let previous = previous as URL? { try? files.moveItem(at: previous, to: destination) }
            return completion(false)
        }
        // The person already chose to open this copy, so macOS needn't ask again for the installed one.
        _ = run("/usr/bin/xattr", ["-dr", "com.apple.quarantine", destination.path])
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        configuration.arguments = [installedFlag, volume]
        NSWorkspace.shared.openApplication(at: destination, configuration: configuration) { app, _ in
            DispatchQueue.main.async { completion(app != nil) }
        }
    }

    /// Ejects the installer disk once the copy that ran from it has quit.
    static func eject(_ volume: String) {
        guard volume.hasPrefix("/Volumes/") else { return }
        DispatchQueue.global(qos: .utility).async {
            for _ in 0..<10 {
                Thread.sleep(forTimeInterval: 1)
                if !FileManager.default.fileExists(atPath: volume) || run("/usr/bin/hdiutil", ["detach", volume, "-quiet"]) { return }
            }
        }
    }

    /// The disk image this copy came from. A translocated copy hides its real path, so look for a
    /// read-only volume with Baymac at its top level.
    private static func diskImageVolume() -> URL? {
        // Opened straight from the disk (as updates are), the path names it, even when an older
        // Baymac disk is also mounted.
        let parent = Bundle.main.bundleURL.standardizedFileURL.deletingLastPathComponent()
        if parent.deletingLastPathComponent().path == "/Volumes" { return parent }
        let name = Bundle.main.bundleURL.lastPathComponent
        let volumes = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeIsReadOnlyKey],
                                                            options: [.skipHiddenVolumes]) ?? []
        return volumes.first { volume in
            volume.path.hasPrefix("/Volumes/")
                && (try? volume.resourceValues(forKeys: [.volumeIsReadOnlyKey]))?.volumeIsReadOnly == true
                && FileManager.default.fileExists(atPath: volume.appendingPathComponent(name).path)
        }
    }

    /// Quits an older Baymac so it releases the shortcut and its files can be replaced.
    private static func quitOtherCopies() {
        let me = ProcessInfo.processInfo.processIdentifier
        let others = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .filter { $0.processIdentifier != me }
        others.forEach { $0.terminate() }
        let deadline = Date().addingTimeInterval(3)
        while others.contains(where: { !$0.isTerminated }), Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        others.filter { !$0.isTerminated }.forEach { $0.forceTerminate() }
    }

    @discardableResult
    private static func run(_ tool: String, _ arguments: [String]) -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return false }
        process.waitUntilExit()
        return process.terminationStatus == 0
    }
}
