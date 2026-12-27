import Foundation

enum SourceEngine {
    static func call<T: Decodable>(_ action: String, _ arguments: [String: Any] = [:], as type: T.Type) async throws -> T {
        #if DEBUG && targetEnvironment(simulator)
        if LocalUIFixture.enabled {
            let value = try await LocalUIFixture.response(action, arguments)
            return try JSONDecoder().decode(type, from: JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]))
        }
        #endif
        var request = arguments
        request["action"] = action
        let text = String(decoding: try JSONSerialization.data(withJSONObject: request), as: UTF8.self)
        let response: String = try await withCheckedThrowingContinuation { continuation in
            JavaBridge.execute(text) { result, error in
                if let error { continuation.resume(throwing: error) }
                else if let result { continuation.resume(returning: result) }
                else { continuation.resume(throwing: SourceError.message("插件未返回结果。")) }
            }
        }
        let object = try JSONSerialization.jsonObject(with: Data(response.utf8)) as? [String: Any]
        if let error = object?["error"] as? String { throw SourceError.message(error) }
        guard let value = object?["value"] else { throw SourceError.message("插件返回的数据无法读取。") }
        return try JSONDecoder().decode(type, from: JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]))
    }

    static func object<T: Encodable>(_ value: T) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as! [String: Any]
    }
}

enum SourceError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let text) = self { return text }; return nil }
}

struct MangaSource: Codable, Identifiable {
    var id: String { sourceID ?? package }
    let sourceID: String?
    let name: String?
    let lang: String?
    let latest: Bool?
    let baseURL: String?
    let package: String
    let error: String?
    enum CodingKeys: String, CodingKey { case sourceID = "id", name, lang, latest, baseURL, package, error }
}

struct SourceManga: Codable, Identifiable, Equatable {
    var id: String { url }
    var url: String
    var title: String
    var thumbnail: String?
    var author: String?
    var artist: String?
    var description: String?
    var genre: String?
    var status: Int?
    var memo: String?
}
struct SourceChapter: Codable, Identifiable, Equatable {
    var id: String { url }
    var url: String
    var name: String
    var number: Double
    var uploaded: Int64
    var memo: String?
    var scanlator: String? = nil

    var scanlatorKey: String { (scanlator ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
}
struct SourcePage: Codable, Identifiable {
    var id: Int { index }
    let index: Int
    let url: String?
    let imageURL: String?
}
struct SourceResults: Decodable { let manga: [SourceManga]; let hasNext: Bool }
struct SourceDetails: Codable, Equatable { let manga: SourceManga; let chapters: [SourceChapter] }
struct SourceWebInfo: Decodable { let url: String; let headers: [String: String] }

private struct ArtifactInfo: Decodable { let package, className, version, versionCode: String }

@MainActor
final class ExtensionStore: ObservableObject {
    @Published private(set) var installed: [InstalledExtension] = []
    @Published private(set) var sources: [MangaSource] = []
    @Published private(set) var busy = false
    @Published var message: String?
    @Published private(set) var updates: [RepositoryExtension] = []
    @Published private(set) var catalog: [RepositoryExtension] = []
    @Published private(set) var catalogErrors: [String: String] = [:]
    @Published private(set) var repositories: [ExtensionRepository]
    let root: URL
    private let metadata: URL
    private var started = false
    private var bundled: [InstalledExtension] = []
    private let bundleDirectory = Bundle.main.resourceURL!.appendingPathComponent("Extensions", isDirectory: true)

    init() {
        let data = try? Data(contentsOf: Bundle.main.url(forResource: "ExtensionRepositories", withExtension: "json")!)
        let saved = YokaiStorage.defaults.data(forKey: "extension.repositories")
        let defaults = data.flatMap { try? JSONDecoder().decode([ExtensionRepository].self, from: $0) } ?? []
        let configured = saved.flatMap { try? JSONDecoder().decode([ExtensionRepository].self, from: $0) } ?? defaults
        repositories = configured.map { repo in
            var repo = repo
            repo.mirrorURL = defaults.first { $0.id == repo.id && $0.catalogURL == repo.catalogURL }?.mirrorURL
            return repo
        }
        root = YokaiStorage.support.appendingPathComponent("Extensions", isDirectory: true)
        metadata = root.appendingPathComponent("installed.json")
    }

    func start() async {
        guard !started else { return }
        started = true
        busy = true
        defer { busy = false }
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let manifest = Bundle.main.url(forResource: "BundledExtensions", withExtension: "json")!
            bundled = try JSONDecoder().decode([InstalledExtension].self, from: Data(contentsOf: manifest))
            if FileManager.default.fileExists(atPath: metadata.path) {
                let records = try JSONDecoder().decode([InstalledExtension].self, from: Data(contentsOf: metadata))
                installed = records.map { $0.resolvingBundle(in: bundled) }
                if installed != records { try save() }
            } else {
                installed = bundled
                for item in installed {
                    let source = bundleDirectory.appendingPathComponent(item.file)
                    let target = root.appendingPathComponent(item.file)
                    if !FileManager.default.fileExists(atPath: target.path) { try FileManager.default.copyItem(at: source, to: target) }
                }
                try save()
            }
            try await load()
        } catch { message = error.localizedDescription; started = false }
    }

    private func load(_ records: [InstalledExtension]? = nil) async throws {
        let items: [[String: Any]] = (records ?? installed).map { ["path": root.appendingPathComponent($0.file).path, "package": $0.package, "className": $0.className] }
        let result = try await SourceEngine.call("load", ["dataPath": root.path, "extensions": items], as: [MangaSource].self)
        if records != nil, let failure = result.first(where: { $0.error != nil }) {
            throw SourceError.message(failure.error ?? "插件加载失败。")
        }
        sources = result
    }
    private func save() throws { try JSONEncoder().encode(installed).write(to: metadata, options: .atomic) }

    func reloadPreferences() async throws { try await load() }

    func addRepository(name: String, address: String) {
        guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)), url.scheme == "https", url.host != nil,
              ["json", "pb"].contains(url.pathExtension) else { message = "请填写 HTTPS 扩展仓库索引地址（index.min.json 或 index.pb）。"; return }
        guard !repositories.contains(where: { $0.url == url.absoluteString }) else { message = "此仓库已添加。"; return }
        let catalog = url.pathExtension == "pb" ? url.deletingLastPathComponent().appendingPathComponent("index.min.json").absoluteString : url.absoluteString
        repositories.append(ExtensionRepository(name: name.isEmpty ? url.host! : name, url: url.absoluteString, catalogURL: catalog)); saveRepositories()
    }
    func removeRepository(_ id: String) { repositories.removeAll { $0.id == id }; catalog.removeAll { $0.repository == id }; updates.removeAll { $0.repository == id }; saveRepositories() }
    private func saveRepositories() { if let data = try? JSONEncoder().encode(repositories) { YokaiStorage.defaults.set(data, forKey: "extension.repositories") } }
    func uninstall(_ package: String) async {
        guard !busy, let extensionFile = installed.first(where: { $0.package == package }) else { return }
        busy = true; defer { busy = false }
        let old = installed, candidate = old.filter { $0.package != package }
        do {
            try await load(candidate); try JSONEncoder().encode(candidate).write(to: metadata, options: .atomic)
            installed = candidate; updates.removeAll { $0.package == package }
            try? FileManager.default.removeItem(at: root.appendingPathComponent(extensionFile.file))
        } catch { try? await load(old); message = error.localizedDescription }
    }

    func automaticUpdatesIfDue() async {
        let defaults = YokaiStorage.defaults
        guard defaults.bool(forKey: "extensions.autoCheck"), !busy,
              Date().timeIntervalSince(defaults.object(forKey: "extensions.lastCheck") as? Date ?? .distantPast) >= 86400 else { return }
        await checkUpdates(); defaults.set(Date(), forKey: "extensions.lastCheck")
        if defaults.bool(forKey: "extensions.autoInstall") { for update in updates { await self.update(update) } }
    }

    func importExtension(_ input: URL) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        let accessed = input.startAccessingSecurityScopedResource()
        defer { if accessed { input.stopAccessingSecurityScopedResource() } }
        do { try await install(input, catalog: nil) }
        catch { message = error.localizedDescription }
    }

    private func install(_ input: URL, catalog: RepositoryExtension?) async throws {
        let temporary = root.appendingPathComponent(UUID().uuidString + ".jar")
        do {
            let info = try await SourceEngine.call("inspect", ["input": input.path, "output": temporary.path], as: ArtifactInfo.self)
            guard info.package.range(of: "^[A-Za-z0-9_.]+$", options: .regularExpression) != nil,
                  catalog?.matches(package: info.package, version: info.version, versionCode: info.versionCode) != false
            else { throw SourceError.message("插件包名或版本与仓库不匹配，已保留原有插件。") }
            let _: Bool = try await SourceEngine.call("validateArtifact", ["dataPath": root.path, "path": temporary.path, "className": info.className], as: Bool.self)
            let old = installed
            let previous = old.first { $0.package == info.package }
            let inherited = previous?.repository == InstalledExtension.bundledRepository ? nil : previous?.repository
            let record = InstalledExtension(package: info.package, className: info.className,
                version: catalog?.version ?? info.version, versionCode: catalog?.versionCode ?? info.versionCode,
                file: temporary.lastPathComponent, repository: catalog?.repository ?? inherited)
            let candidate = old.filter { $0.package != info.package } + [record]
            let originalIDs = sourceIDs(for: info.package)
            do {
                try await load(candidate)
                if catalog != nil, !originalIDs.isSubset(of: sourceIDs(for: info.package)) {
                    throw SourceError.message("更新会改变原图源的 ID，已保留原有插件。")
                }
                try JSONEncoder().encode(candidate).write(to: metadata, options: .atomic)
                installed = candidate
            } catch {
                try? await load(old)
                throw error
            }
            if let previous { try? FileManager.default.removeItem(at: root.appendingPathComponent(previous.file)) }
            updates.removeAll { $0.package == info.package }
            message = "已安装 \(catalog?.name ?? info.package) \(record.version)。"
        } catch { try? FileManager.default.removeItem(at: temporary); throw error }
    }

    private func sourceIDs(for package: String) -> Set<String> {
        Set(sources.filter { $0.package == package && $0.error == nil }.compactMap(\.sourceID))
    }

    private func pluginName(_ item: InstalledExtension) -> String {
        sources.first { $0.package == item.package }?.name ?? item.package.components(separatedBy: ".").last ?? item.package
    }

    func repositoryName(for item: InstalledExtension) -> String {
        if item.repository == InstalledExtension.bundledRepository { return "随应用更新" }
        if let owner = item.repository { return repositories.first { $0.id == owner }?.name ?? "仓库已移除" }
        return "手动导入"
    }

    private func fetchCatalog(_ selection: [ExtensionRepository]) async -> Bool {
        var all: [RepositoryExtension] = [], errors: [String: String] = [:]
        for repository in selection {
            do {
                all += try await repositoryEntries(repository)
            } catch {
                if RepositoryTransport.cancelled(error) { return false }
                errors[repository.id] = error.localizedDescription
            }
        }
        catalog = all
        catalogErrors = errors
        return true
    }

    func loadCatalog() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        message = nil
        _ = await fetchCatalog(repositories)
    }

    func checkUpdates() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        let owners = Set(installed.compactMap(\.repository))
        let selection = repositories.filter { owners.contains($0.id) }
        guard await fetchCatalog(selection) else { return }
        let releases = catalog + bundled.compactMap {
            RepositoryExtension(bundled: $0, name: pluginName($0), directory: bundleDirectory)
        }
        var available: [RepositoryExtension] = [], manual: [String] = [], missing: [String] = []
        var checked = 0
        for item in installed {
            guard let owner = item.repository else { manual.append(pluginName(item)); continue }
            guard catalogErrors[owner] == nil else { continue }
            guard let release = item.release(in: releases) else { missing.append(pluginName(item)); continue }
            checked += 1
            if (Int(release.versionCode) ?? 0) > (Int(item.versionCode) ?? 0) { available.append(release) }
        }
        updates = available
        var result = checked > 0 ? ["已检查 \(checked) 个插件，" + (updates.isEmpty ? "暂无更新。" : "发现 \(updates.count) 个更新。")] : []
        if !manual.isEmpty { result.append(manual.joined(separator: "、") + "需手动导入更新。") }
        if !missing.isEmpty { result.append(missing.joined(separator: "、") + "在原仓库中未找到。") }
        for repo in selection {
            if let error = catalogErrors[repo.id] { result.append(repo.name + "，" + error) }
        }
        message = result.isEmpty ? "没有已安装的插件。" : result.joined(separator: "\n")
    }

    private func repositoryEntries(_ repository: ExtensionRepository) async throws -> [RepositoryExtension] {
        if let url = URL(string: repository.url), url.pathExtension == "pb" {
            do {
                return try await RepositoryTransport.read(url) { data in
                    let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".pb")
                    try data.write(to: file)
                    defer { try? FileManager.default.removeItem(at: file) }
                    let parsed = try await SourceEngine.call("readRepositoryIndex", ["path": file.path], as: String.self)
                    return try RepositoryExtension.catalog(Data(parsed.utf8), index: url, repository: repository.id)
                }
            } catch {
                if RepositoryTransport.cancelled(error) { throw error }
                // Legacy repositories may only provide a JSON catalog.
            }
        }
        guard let url = URL(string: repository.catalogURL) else { throw SourceError.message("扩展仓库地址无效。") }
        return try await RepositoryTransport.read(url, mirror: repository.mirror(for: url)) { data in
            try RepositoryExtension.catalog(data, index: url, repository: repository.id)
        }
    }

    func update(_ item: RepositoryExtension) async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            try await item.installFirstAvailable { download in
                if item.repository == InstalledExtension.bundledRepository, download.url.isFileURL {
                    try await install(download.url, catalog: item)
                    return
                }
                let mirror = repositories.first { $0.id == item.repository }?.mirror(for: download.url)
                let data = try await RepositoryTransport.read(download.url, mirror: mirror, timeout: 45) { bytes in
                    guard bytes.starts(with: [0x50, 0x4b, 0x03, 0x04]) else {
                        throw SourceError.message("下载内容不是有效的插件，原有版本保留。")
                    }
                    return bytes
                }
                let input = root.appendingPathComponent(UUID().uuidString).appendingPathExtension(download.format)
                defer { try? FileManager.default.removeItem(at: input) }
                try data.write(to: input, options: .atomic)
                try await install(input, catalog: item)
            }
        } catch { message = error.localizedDescription }
    }
}
