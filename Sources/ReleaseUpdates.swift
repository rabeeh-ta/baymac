import Foundation

struct ReleaseUpdates {
    /// A newer release: its page, and the disk image to install from.
    struct Update {
        let page: URL
        let diskImage: URL
    }

    private struct Release: Decodable {
        let tag_name: String
        let draft: Bool
        let prerelease: Bool
        let assets: [Asset]

        struct Asset: Decodable {
            let name: String
            let browser_download_url: URL
        }
    }

    let repository: String
    let installedBuild: Int

    init?(bundle: Bundle = .main) {
        guard let repository = bundle.object(forInfoDictionaryKey: "BaymacGitHubRepository") as? String,
              repository.range(of: #"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$"#, options: .regularExpression) != nil,
              let build = bundle.object(forInfoDictionaryKey: "BaymacReleaseBuild") as? String,
              let installedBuild = Int(build), installedBuild > 0 else { return nil }
        self.repository = repository
        self.installedBuild = installedBuild
    }

    enum CheckResult {
        case update(Update)
        case upToDate
        case failed
    }

    func check(completion: @escaping (CheckResult) -> Void) {
        let url = URL(string: "https://api.github.com/repos/\(repository)/releases/latest")!
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        URLSession.shared.dataTask(with: request) { data, response, _ in
            guard (response as? HTTPURLResponse)?.statusCode == 200, let data else { return completion(.failed) }
            if let update = Self.update(data: data, repository: repository, installedBuild: installedBuild) {
                completion(.update(update))
            } else {
                completion(.upToDate)
            }
        }.resume()
    }

    /// The version people see, such as "0.2.0 (build 9)", or "0.2.0 · local build" outside releases.
    static func versionLabel(bundle: Bundle = .main) -> String {
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        guard let build = bundle.object(forInfoDictionaryKey: "BaymacReleaseBuild") as? String else {
            return "\(version) · local build"
        }
        return "\(version) (build \(build))"
    }

    static func update(data: Data, repository: String, installedBuild: Int) -> Update? {
        guard let release = try? JSONDecoder().decode(Release.self, from: data),
              !release.draft, !release.prerelease,
              let diskImage = release.assets.first(where: { $0.name == "Baymac.dmg" })?.browser_download_url,
              diskImage.scheme == "https", diskImage.host == "github.com" else { return nil }
        let tag = release.tag_name
        guard tag.range(of: #"^build-[0-9]+-[a-f0-9]{40}$"#, options: .regularExpression) != nil,
              let build = Int(tag.split(separator: "-")[1]),
              build > installedBuild else { return nil }
        guard let page = URL(string: "https://github.com/\(repository)/releases/tag/\(tag)") else { return nil }
        return Update(page: page, diskImage: diskImage)
    }
}

/// Where updating stands, shown in the menu and in Settings.
enum UpdateStatus: Equatable {
    /// A local build. Only GitHub releases update.
    case unavailable
    case notChecked
    case checking
    case upToDate
    case updating
    case checkFailed
    /// Holds the release page, to download the update by hand.
    case installFailed(URL)

    var label: String {
        switch self {
        case .unavailable: return "Updates come with GitHub releases."
        case .notChecked: return "Checks for updates every six hours."
        case .checking: return "Checking for updates…"
        case .upToDate: return "Up to date."
        case .updating: return "Installing an update. Baymac restarts when it's done."
        case .checkFailed: return "Couldn't check for updates."
        case .installFailed: return "Couldn't install the update."
        }
    }

    var isBusy: Bool { self == .checking || self == .updating }
}
