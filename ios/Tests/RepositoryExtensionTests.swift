import XCTest
@testable import SyncCore

final class RepositoryExtensionTests: XCTestCase {
    private let index = URL(string: "https://example.org/repo/index.pb")!

    private func item(_ resources: [String: String]) throws -> RepositoryExtension {
        try XCTUnwrap(RepositoryExtension(entry: ["packageName": "fixture", "versionName": "1.6.4",
            "versionCode": 106004, "resources": resources], index: index, repository: index.absoluteString))
    }

    @MainActor
    func testPreferJarAndRetryOnlyAfterFailure() async throws {
        let release = try item(["jarUrl": "https://example.org/source.jar", "apkUrl": "https://example.org/source.apk"])
        var attempts: [String] = []
        try await release.installFirstAvailable { attempts.append($0.format) }
        XCTAssertEqual(attempts, ["jar"])
        attempts.removeAll()
        try await release.installFirstAvailable {
            attempts.append($0.format)
            if $0.format == "jar" { throw URLError(.cannotDecodeContentData) }
        }
        XCTAssertEqual(attempts, ["jar", "apk"])
        XCTAssertTrue(release.matches(package: "fixture", version: "1.6.4", versionCode: "106004"))
        XCTAssertFalse(release.matches(package: "other", version: "1.6.4", versionCode: "106004"))
        XCTAssertFalse(release.matches(package: "fixture", version: "1.6.3", versionCode: "106003"))
    }

    @MainActor
    func testFailureAndCancellationPropagate() async throws {
        let release = try item(["jarUrl": "https://example.org/a.jar", "apkUrl": "https://example.org/b.apk"])
        for code in [URLError.cancelled, .badServerResponse] {
            var attempts = 0
            do {
                try await release.installFirstAvailable { _ in attempts += 1; throw URLError(code) }
                XCTFail("A failed install must not report success")
            } catch let error as URLError { XCTAssertEqual(error.code, code) }
            XCTAssertEqual(attempts, code == .cancelled ? 1 : 2)
        }
    }

    func testOldAndIncompleteCatalogs() throws {
        let legacy = try XCTUnwrap(RepositoryExtension(entry: ["pkg": "fixture", "code": 53, "apk": "file.apk"],
                                                        index: index, repository: index.absoluteString))
        XCTAssertEqual(legacy.downloads.map { $0.url.absoluteString }, ["https://example.org/repo/apk/file.apk"])
        for jar in ["", "http://example.org/a.jar", "/missing.jar"] {
            let release = try item(["jarUrl": jar, "apkUrl": "https://example.org/a.apk"])
            XCTAssertEqual(release.downloads.map { $0.format }, ["apk"])
        }
        XCTAssertEqual(try item(["jarUrl": "https://example.org/source.jar"]).downloads.count, 1)
    }
}

final class RepositoryRecoveryTests: XCTestCase {
    private let index = URL(string: "https://raw.githubusercontent.com/owner/project/repo/index.min.json")!
    private let sample = Data(#"[{"pkg":"test.copy","version":"1.4.53","code":53,"apk":"test.apk"}]"#.utf8)

    private func response(_ request: URLRequest, _ code: Int, _ data: Data) -> (Data, URLResponse) {
        (data, HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!)
    }

    func testAlternateIsSameGitHubFileAndRefOnly() throws {
        for address in [
            "https://github.com/owner/project/raw/repo/index.pb",
            "https://raw.githubusercontent.com/owner/project/repo/index.pb",
            "https://github.com/owner/project/raw/refs/heads/repo/index.pb"
        ] {
            let fallback = try XCTUnwrap(RepositoryTransport.githubFallback(for: URL(string: address)!))
            XCTAssertEqual(fallback.url?.absoluteString, "https://api.github.com/repos/owner/project/contents/index.pb?ref=repo")
            XCTAssertEqual(fallback.value(forHTTPHeaderField: "Accept"), "application/vnd.github.raw+json")
        }
        for address in [
            "https://github.com/owner/project/releases/download/v1/plugin.apk",
            "https://github.com.evil.example/owner/project/raw/repo/index.pb",
            "https://example.org/owner/project/repo/index.pb",
            "https://user@raw.githubusercontent.com/owner/project/repo/index.pb",
            index.absoluteString + "?private=1", "http://raw.githubusercontent.com/owner/project/repo/index.pb"
        ] {
            XCTAssertNil(RepositoryTransport.githubFallback(for: URL(string: address)!))
        }
    }

    func testHTTP503AndInvalidBodyRecoverWithoutChangingOwnerOrRelativeURLs() async throws {
        for status in [503, 200] {
            var requests = [URL]()
            let catalog = try await RepositoryTransport.read(index, fetch: { request in
                requests.append(request.url!)
                if requests.count == 1 { return self.response(request, status, Data("<html>busy</html>".utf8)) }
                return self.response(request, 200, self.sample)
            }) { try RepositoryExtension.catalog($0, index: self.index, repository: self.index.absoluteString) }
            XCTAssertEqual(requests.map { $0.host }, ["raw.githubusercontent.com", "api.github.com"])
            let release = try XCTUnwrap(catalog.first)
            XCTAssertEqual(release.repository, index.absoluteString)
            XCTAssertEqual(release.downloads.first?.url.absoluteString, "https://raw.githubusercontent.com/owner/project/repo/apk/test.apk")
            let file = try XCTUnwrap(release.downloads.first?.url)
            XCTAssertEqual(RepositoryTransport.githubFallback(for: file)?.url?.absoluteString,
                           "https://api.github.com/repos/owner/project/contents/apk/test.apk?ref=repo")
        }
    }

    func testCancellationSuccessAndFailureDoNotMaskEachOther() async throws {
        var calls = 0
        let bytes = try await RepositoryTransport.read(index, fetch: { request in
            calls += 1
            return self.response(request, 200, self.sample)
        }) { $0 }
        XCTAssertEqual(bytes, sample)
        XCTAssertEqual(calls, 1)
        calls = 0
        do {
            _ = try await RepositoryTransport.read(index, fetch: { _ in
                calls += 1
                throw URLError(.cancelled)
            }) { $0 }
            XCTFail("Cancellation should propagate")
        } catch { XCTAssertTrue(RepositoryTransport.cancelled(error)) }
        XCTAssertEqual(calls, 1)
        calls = 0
        do {
            _ = try await RepositoryTransport.read(index, fetch: { request in
                calls += 1
                return self.response(request, 503, Data())
            }) { $0 }
            XCTFail("A failed repository is not an empty catalog")
        } catch { XCTAssertEqual((error as? RepositoryTransport.HTTPFailure)?.status, 503) }
        XCTAssertEqual(calls, 3)
    }

    func testPublisherMirrorHandlesRelativeFilesAndDoesNotRedirectOtherOrigins() async throws {
        let repo = ExtensionRepository(name: "Test", url: index.absoluteString, catalogURL: index.absoluteString,
                                       mirrorURL: "https://owner.github.io/project/index.min.json")
        let mirror = try XCTUnwrap(repo.mirror(for: index))
        let apk = index.deletingLastPathComponent().appendingPathComponent("apk/file.apk")
        XCTAssertEqual(repo.mirror(for: apk)?.absoluteString, "https://owner.github.io/project/apk/file.apk")
        XCTAssertNil(repo.mirror(for: URL(string: "https://raw.githubusercontent.com/other/project/repo/apk/file.apk")!))
        XCTAssertNil(repo.mirror(for: URL(string: "https://raw.githubusercontent.com/owner/project/repo/apk/file.apk?token=test")!))
        var hosts = [String]()
        let data = try await RepositoryTransport.read(index, mirror: mirror, fetch: { request in
            hosts.append(request.url!.host!)
            if request.url == mirror { return self.response(request, 200, self.sample) }
            return self.response(request, 503, Data())
        }) { $0 }
        XCTAssertEqual(data, sample)
        XCTAssertEqual(hosts, ["raw.githubusercontent.com", "owner.github.io"])
    }

    func testTemporaryOutageAndLimitedAPIRecheckPrimaryOnce() async throws {
        var hosts: [String] = []
        let result = try await RepositoryTransport.read(index, fetch: { request in
            hosts.append(request.url!.host!)
            if hosts.count == 1 { return self.response(request, 503, Data()) }
            if request.url?.host == "api.github.com" { return self.response(request, 403, Data()) }
            return self.response(request, 200, self.sample)
        }) { $0 }
        XCTAssertEqual(result, sample)
        XCTAssertEqual(hosts, ["raw.githubusercontent.com", "api.github.com", "raw.githubusercontent.com"])
    }

    func testBundledUpgradesNeverAdoptSamePackageFromAnotherOwner() throws {
        let source = InstalledExtension(package: "test.copy", className: "Factory", version: "1.6.2",
                                        versionCode: "106002", file: "source.jar", repository: InstalledExtension.bundledRepository)
        var legacy = source
        legacy.repository = nil
        legacy.versionCode = "2"
        let current = legacy.resolvingBundle(in: [source])
        XCTAssertEqual(current, source)
        XCTAssertEqual(current.resolvingBundle(in: [source]), current)
        var imported = legacy
        imported.file = UUID().uuidString + ".jar"
        XCTAssertNil(imported.resolvingBundle(in: [source]).repository)
        var next = source
        next.versionCode = "106003"
        next.version = "1.6.3"
        let local = try XCTUnwrap(RepositoryExtension(bundled: next, name: "Local", directory: URL(fileURLWithPath: "/bundle")))
        let remote = try XCTUnwrap(RepositoryExtension(entry: ["pkg":"test.copy","code":999999,"apk":"wrong.apk"],
                                                       index: index, repository: index.absoluteString))
        XCTAssertNil(current.release(in: [remote]))
        XCTAssertEqual(current.release(in: [remote,local])?.versionCode, "106003")
        XCTAssertTrue(local.downloads[0].url.isFileURL)
        XCTAssertEqual(legacy.resolvingBundle(in: [next]).versionCode, "2")
        XCTAssertNil(imported.release(in: [remote,local]))
        imported.repository = index.absoluteString
        XCTAssertEqual(imported.release(in: [remote,local])?.versionCode, "999999")
    }
}
