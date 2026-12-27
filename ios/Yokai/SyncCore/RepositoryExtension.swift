import Foundation

struct InstalledExtension: Codable, Identifiable, Equatable {
    static let bundledRepository = "bundle://extensions"
    var id: String { package }
    let package: String
    var className: String
    var version: String
    var versionCode: String
    var file: String
    var repository: String?

    // Legacy built-ins kept their original filenames. Imports have UUID filenames.
    // A remote extension can share the package and version but have different source IDs.
    func resolvingBundle(in manifest: [InstalledExtension]) -> Self {
        guard repository == nil, let original = manifest.first(where: {
            $0.repository == Self.bundledRepository && $0.package == package &&
            $0.file == file && $0.className == className
        }) else { return self }
        var result = self
        result.repository = Self.bundledRepository
        if original.version == version { result.versionCode = original.versionCode }
        return result
    }

    func release(in catalog: [RepositoryExtension]) -> RepositoryExtension? {
        catalog.filter { $0.package == package && $0.repository == repository }
            .max { (Int($0.versionCode) ?? 0) < (Int($1.versionCode) ?? 0) }
    }
}

struct RepositoryExtension: Identifiable {
    struct Download {
        let url: URL
        let format: String
    }

    var id: String { package }
    let package, name, version, versionCode, repository: String
    let downloads: [Download]

    init?(bundled item: InstalledExtension, name: String, directory: URL) {
        guard item.repository == InstalledExtension.bundledRepository, directory.isFileURL,
              (item.file as NSString).lastPathComponent == item.file, item.file.hasSuffix(".jar") else { return nil }
        package = item.package
        self.name = name
        version = item.version
        versionCode = item.versionCode
        repository = InstalledExtension.bundledRepository
        downloads = [Download(url: directory.appendingPathComponent(item.file), format: "jar")]
    }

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

    static func catalog(_ data: Data, index: URL, repository: String) throws -> [Self] {
        let parsed = try JSONSerialization.jsonObject(with: data)
        let list = (parsed as? [String: Any])?["extensionList"] as? [String: Any]
        let entries = (parsed as? [[String: Any]]) ?? (list?["extensions"] as? [[String: Any]]) ?? []
        let items = entries.compactMap { Self(entry: $0, index: index, repository: repository) }
        guard !items.isEmpty else { throw URLError(.cannotParseResponse) }
        return items
    }

    @MainActor
    func installFirstAvailable(_ install: (Download) async throws -> Void) async throws {
        for (i, download) in downloads.enumerated() {
            try Task.checkCancellation()
            do {
                try await install(download)
                return
            } catch {
                if i == downloads.count - 1 || RepositoryTransport.cancelled(error) {
                    throw error
                }
            }
        }
    }
}
