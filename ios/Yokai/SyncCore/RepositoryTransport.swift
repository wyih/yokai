import Foundation

struct ExtensionRepository: Codable, Identifiable {
    var id: String { url }
    let name: String
    let url: String
    let catalogURL: String
    var mirrorURL: String?

    // Only mirror files below this index on a publisher endpoint explicitly
    // listed in the app. Never infer a mirror from a matching package name.
    func mirror(for resource: URL) -> URL? {
        guard let mirrorURL, let mirror = URL(string: mirrorURL), mirror.scheme == "https", mirror.host != nil,
              let index = URL(string: catalogURL), resource.query == nil, resource.fragment == nil else { return nil }
        if resource == index { return mirror }
        let root = index.deletingLastPathComponent().absoluteString
        guard resource.absoluteString.hasPrefix(root) else { return nil }
        let relative = resource.absoluteString.dropFirst(root.count)
        guard relative.hasPrefix("apk/"), relative == "apk/" + resource.lastPathComponent else { return nil }
        return mirror.deletingLastPathComponent().appendingPathComponent("apk").appendingPathComponent(resource.lastPathComponent)
    }
}

/// Keep the catalog URL as the repository identity and as the base for relative APK paths.
/// GitHub's Contents API is only an alternate transport for that same file and ref.
enum RepositoryTransport {
    static func githubFallback(for url: URL) -> URLRequest? {
        guard url.scheme == "https", url.port == nil, url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil else { return nil }
        var parts = url.pathComponents.dropFirst()
        guard parts.count >= 4 else { return nil }
        let owner = parts.removeFirst(), repo = parts.removeFirst()
        switch url.host?.lowercased() {
        case "github.com":
            guard parts.removeFirst() == "raw" else { return nil }
        case "raw.githubusercontent.com": break
        default: return nil
        }
        if parts.starts(with: ["refs", "heads"]) || parts.starts(with: ["refs", "tags"]) {
            parts = parts.dropFirst(2)
        }
        guard parts.count >= 2, ([owner, repo] + parts).allSatisfy({
            !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/") && !$0.contains("\\")
        }) else { return nil }
        let ref = parts.removeFirst()
        var api = URLComponents()
        api.scheme = "https"
        api.host = "api.github.com"
        api.path = "/repos/\(owner)/\(repo)/contents/" + parts.joined(separator: "/")
        api.queryItems = [URLQueryItem(name: "ref", value: ref)]
        guard let endpoint = api.url else { return nil }
        var request = URLRequest(url: endpoint)
        request.setValue("application/vnd.github.raw+json", forHTTPHeaderField: "Accept")
        return request
    }

    struct HTTPFailure: LocalizedError {
        let status: Int
        var errorDescription: String? { "服务器返回 HTTP \(status)，请稍后重试。" }
    }

    static func cancelled(_ error: Error) -> Bool {
        Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled
    }

    static func read<T>(_ url: URL, mirror: URL? = nil, timeout: TimeInterval = 12,
                        fetch: (URLRequest) async throws -> (Data, URLResponse) = { try await URLSession.shared.data(for: $0) },
                        decode: (Data) async throws -> T) async throws -> T {
        guard url.scheme == "https", url.host != nil else { throw URLError(.badURL) }
        func attempt(_ request: URLRequest) async throws -> T {
            try Task.checkCancellation()
            var request = request
            request.timeoutInterval = timeout
            request.cachePolicy = .reloadIgnoringLocalCacheData
            let (data, response) = try await fetch(request)
            guard let http = response as? HTTPURLResponse, http.url?.scheme == "https" else {
                throw URLError(.badServerResponse)
            }
            guard http.statusCode == 200 else { throw HTTPFailure(status: http.statusCode) }
            return try await decode(data)
        }
        let original = URLRequest(url: url)
        var requests = [original]
        if let mirror, mirror.scheme == "https", mirror != url { requests.append(URLRequest(url: mirror)) }
        if let api = githubFallback(for: url) { requests.append(api) }
        var retryPrimary = false
        for (index, request) in requests.enumerated() {
            do { return try await attempt(request) }
            catch {
                if cancelled(error) { throw error }
                if index == 0, let failure = error as? HTTPFailure {
                    retryPrimary = [502, 503, 504].contains(failure.status)
                }
                if index == requests.count - 1 && !retryPrimary { throw error }
            }
        }
        // The primary CDN can recover while the alternate API is rate limited.
        try await Task.sleep(nanoseconds: 500_000_000)
        return try await attempt(original)
    }
}
