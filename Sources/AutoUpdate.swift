import AppKit

/// Installs a newer release without asking: downloads its disk image, mounts it and opens Baymac
/// from there. That copy installs itself the same way a manual install does (see SelfInstall): it
/// quits this one, replaces it in Applications, reopens and ejects the disk.
enum AutoUpdate {
    /// Downloads and mounts the disk image, then hands back the Baymac inside it on the main queue,
    /// or nil when any step fails.
    static func prepare(_ diskImage: URL, completion: @escaping (URL?) -> Void) {
        let finish = { (app: URL?) in DispatchQueue.main.async { completion(app) } }
        let request = URLRequest(url: diskImage, timeoutInterval: 120)
        URLSession.shared.downloadTask(with: request) { file, response, _ in
            guard let file, (response as? HTTPURLResponse)?.statusCode == 200 else { return finish(nil) }
            let image = FileManager.default.temporaryDirectory
                .appendingPathComponent("Baymac-update-\(UUID().uuidString).dmg")
            guard (try? FileManager.default.moveItem(at: file, to: image)) != nil else { return finish(nil) }
            let volume = attach(image)
            // A mounted image keeps its file open, so the download can go now either way.
            try? FileManager.default.removeItem(at: image)
            guard let volume else { return finish(nil) }
            let app = volume.appendingPathComponent("Baymac.app")
            guard Bundle(url: app)?.bundleIdentifier == Bundle.main.bundleIdentifier else {
                detach(volume)
                return finish(nil)
            }
            finish(app)
        }.resume()
    }

    /// Opens the mounted Baymac, which takes over from this copy.
    static func launch(_ app: URL, completion: @escaping (Bool) -> Void) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: app, configuration: configuration) { running, _ in
            DispatchQueue.main.async {
                if running == nil { detach(app.deletingLastPathComponent()) }
                completion(running != nil)
            }
        }
    }

    static func detach(_ volume: URL) {
        DispatchQueue.global(qos: .utility).async { _ = hdiutil(["detach", volume.path, "-quiet"]) }
    }

    /// Mounts read-only and visible under /Volumes, which is where SelfInstall looks for the disk
    /// it was opened from.
    private static func attach(_ image: URL) -> URL? {
        guard let output = hdiutil(["attach", image.path, "-readonly", "-noautoopen", "-plist"]),
              let plist = try? PropertyListSerialization.propertyList(from: output, format: nil) as? [String: Any],
              let entities = plist["system-entities"] as? [[String: Any]],
              let mountPoint = entities.compactMap({ $0["mount-point"] as? String }).first,
              mountPoint.hasPrefix("/Volumes/") else { return nil }
        return URL(fileURLWithPath: mountPoint, isDirectory: true)
    }

    private static func hdiutil(_ arguments: [String]) -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return process.terminationStatus == 0 ? output : nil
    }
}
