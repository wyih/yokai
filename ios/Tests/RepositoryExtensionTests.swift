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
