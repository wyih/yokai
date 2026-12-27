import Foundation

struct RepositoryExtension: Identifiable {
    struct Download {
        let url: URL
        let format: String
    }

    var id: String { package }
    let package, name, version, versionCode, repository: String
    let downloads: [Download]

    init?(entry: [String: Any], index: URL, repository: String) {
        guard let package = (entry["packageName"] ?? entry["pkg"]) as? String else { return nil }
        let resources = entry["resources"] as? [String: Any]
        var candidates: [Download] = []
        func add(_ url: URL?, format: String) {
            guard let url, url.scheme?.lowercased() == "https", url.host != nil,
                  !candidates.contains(where: { $0.url == url }) else { return }
            candidates.append(Download(url: url, format: format))
        }
        // Prefer the publisher's JVM build. Keep the APK from this same release
        // for repositories with incomplete mirrors or incompatible JARs.
        for format in ["jar", "apk"] {
            if let raw = resources?[format + "Url"] as? String { add(URL(string: raw), format: format) }
        }
        if let apk = entry["apk"] as? String, !apk.isEmpty {
            add(index.deletingLastPathComponent().appendingPathComponent("apk").appendingPathComponent(apk), format: "apk")
        }
        guard !candidates.isEmpty else { return nil }
        self.package = package
        self.repository = repository
        name = entry["name"] as? String ?? package
        version = (entry["versionName"] ?? entry["version"]) as? String ?? ""
        versionCode = String(describing: entry["versionCode"] ?? entry["code"] ?? "0")
        downloads = candidates
    }

    func matches(package: String, version: String, versionCode: String) -> Bool {
        guard package == self.package else { return false }
        if let expected = Int(self.versionCode), expected > 0 { return Int(versionCode) == expected }
        return self.version.isEmpty || self.version == version
    }

    @MainActor
    func installFirstAvailable(_ install: (Download) async throws -> Void) async throws {
        for (i, download) in downloads.enumerated() {
            try Task.checkCancellation()
            do {
                try await install(download)
                return
            } catch {
                if i == downloads.count - 1 || error is CancellationError || (error as? URLError)?.code == .cancelled {
                    throw error
                }
            }
        }
    }
}
