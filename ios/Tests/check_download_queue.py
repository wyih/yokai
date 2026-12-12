#!/usr/bin/env python3
"""Exercise DownloadStore and its real atomic writer using isolated files and local page fixtures."""
from pathlib import Path
import subprocess
import tempfile


src = Path(__file__).resolve().parents[1] / "Yokai"


def section(text, start, end):
    offset = text.index(start)
    return text[offset:text.index(end, offset)]


downloads = (src / "Downloads.swift").read_text()
store = section(downloads, "struct ChapterDownload:", "enum ChapterArchive {")
store += section(downloads, "struct CachedChapter:", "\n")
store = store.replace("    private let monitor = NWPathMonitor()\n", "")
store = store.replace(section(store, "        monitor.pathUpdateHandler", "\n    }\n    func connect"), "")
store = store.replace("    private func resumeWorker() {", """    var schedules = 0
    private func resumeWorker() {
        schedules += 1""")
writer = (src / "JSONFileWriter.swift").read_text().replace(
    "    private func persist(_ value: Value) {",
    """    private var count = 0
    var writes: Int { queue.sync { count } }
    private func persist(_ value: Value) {
        count += 1""")
models = section((src / "SyncCore/Models.swift").read_text(), "struct ComicBookmark:", "struct ShelfCategory:")
sources = (src / "SourceEngine.swift").read_text()
types = section(sources, "enum SourceError:", "struct SourceResults:")
library = (src / "ComicLibrary.swift").read_text()
view = (src / "MangaDetailsView.swift").read_text()

# Use macOS Combine/SwiftUI for the actual Published updates. Replace UIKit,
# OS background services, the plugin and image decoding at their boundaries.
fixtures = r'''
import SwiftUI
import Combine
import CryptoKit
import Foundation

enum UIBackgroundTaskIdentifier { case invalid, running }
@MainActor final class UIApplication {
    static let shared = UIApplication()
    enum State { case active, background }
    var applicationState = State.active
    func beginBackgroundTask(withName: String, expirationHandler: () -> Void) -> UIBackgroundTaskIdentifier { .running }
    func endBackgroundTask(_ id: UIBackgroundTaskIdentifier) {}
}
@MainActor final class DownloadBackgroundExecution {
    var changed: ((String?) -> Void)?
    var granted: (() -> Void)?
    var expired: ((Set<String>) -> Void)?
    var requests: [Set<String>] = []
    var active = false
    func request(_ ids: Set<String>, jobs: [ChapterDownload]) { requests.append(ids) }
    func report(_ jobs: [ChapterDownload]) {}
    func contains(_ id: String) -> Bool { requests.contains { $0.contains(id) } }
}
@MainActor final class ExtensionStore: ObservableObject {
    @Published var busy = false
    var sources: [MangaSource] = []
}
@MainActor enum YokaiStorage {
    static var support: URL { fatalError("A temporary directory is mandatory") }
    static let defaults = YokaiStorageDefaults()
}
@MainActor final class YokaiStorageDefaults {
    var wifiOnly = false
    func bool(forKey key: String) -> Bool { key == "downloads.wifiOnly" && wifiOnly }
    func object(forKey: String) -> Any? { nil }
    func stringArray(forKey: String) -> [String]? { nil }
}
struct UIImage {
    init?(contentsOfFile path: String) {
        guard FileManager.default.fileExists(atPath: path) else { return nil }
    }
}
enum ChapterArchive {
    static func imageSizes(directory: URL, count: Int) -> [Int: CGSize] {
        var result: [Int: CGSize] = [:]
        for i in 0..<count where FileManager.default.fileExists(atPath: directory.appendingPathComponent(String(format: "%06d", i)).path) {
            result[i] = .zero
        }
        return result
    }
    static func hasCompleteArchive(directory: URL, count: Int) -> Bool { fatalError("CBZ disabled") }
    static func create(directory: URL, count: Int) throws -> URL { fatalError("CBZ disabled") }
}
@MainActor enum SourceEngine {
    static var pages = 20, lists = 0, images = 0
    static var holdFirst = true, failFirst = false
    static var waiting: [CheckedContinuation<Void, Never>] = []
    static func release() {
        holdFirst = false
        waiting.forEach { $0.resume() }
        waiting.removeAll()
    }
    static func call<T>(_ action: String, _ arguments: [String: Any], as type: T.Type) async throws -> T {
        if action == "pages" {
            lists += 1
            return (0..<pages).map { SourcePage(index: $0, url: nil, imageURL: nil) } as! T
        }
        precondition(action == "image")
        images += 1
        let index = (arguments["page"] as! [String: Any])["index"] as! Int
        if index == 0 && holdFirst { await withCheckedContinuation { waiting.append($0) } }
        if index == 0 && failFirst { throw SourceError.message("fixture failure") }
        try Data([1]).write(to: URL(fileURLWithPath: arguments["path"] as! String))
        return true as! T
    }
''' + section(sources, "    static func object<", "\n}") + r'''
}
@MainActor final class ComicLibrary {
    let root: URL
    var books: [ComicBook] = []
    var errorMessage: String?
    init(_ root: URL) { self.root = root }
    func addOnline(_ manga: SourceManga, source: MangaSource, favorite: Bool) -> ComicBook {
        ComicBook(id: Self.hash(source.id + "\n" + manga.url), title: manga.title,
                  format: .images, pageCount: 1, importedAt: Date())
    }
    func downloadedChapterChanged(bookID: String, chapterURL: String, available: Bool) {}
''' + section(library, "    nonisolated static func hash(", "\n") + "\n" + section(
    library, "    func chapterDirectory(", "\n    func isAvailable(") + r'''
}
@MainActor final class Details {
    var ensures = 0
    let downloads: DownloadStore, source: MangaSource, information: SourceManga
    init(_ downloads: DownloadStore, _ source: MangaSource, _ manga: SourceManga) {
        self.downloads = downloads; self.source = source; self.information = manga
    }
    func ensureBook() -> Int { ensures += 1; return ensures }
    func tap(_ chapters: [SourceChapter]) { enqueue(chapters) }
''' + section(view, "    private func enqueue(", "    private func load()") + r'''
}
extension DownloadStore {
    var background: DownloadBackgroundExecution { continued }
    var writes: Int { writer.writes }
    var idle: Bool { workers.isEmpty }
    var restored: [ChapterDownload] { DownloadStore(directory: file.deletingLastPathComponent()).jobs }
}
'''

checks = r'''
@main @MainActor struct Checks {
    static func check(_ condition: Bool, line: Int = #line) {
        if !condition { print("FAIL at Swift line \(line)"); exit(1) }
    }
    static func wait(_ condition: () -> Bool, line: Int = #line) async throws {
        let deadline = Date().addingTimeInterval(5)
        while !condition() {
            check(Date() < deadline, line: line)
            try await Task.sleep(for: .milliseconds(5))
        }
    }
    static func main() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let library = ComicLibrary(root.appendingPathComponent("comics"))
        let plugins = ExtensionStore()
        plugins.sources = (0..<6).map { MangaSource(sourceID: "source\($0)", name: nil, lang: nil,
            latest: nil, baseURL: nil, package: "mock", error: nil) }
        let source = plugins.sources[0], manga = SourceManga(url: "book", title: "Book")
        let chapters = (0..<500).map { SourceChapter(url: "c\($0)", name: "Ch \($0)", number: Double($0), uploaded: 0) }
        let bulk = DownloadStore(directory: root.appendingPathComponent("bulk"))
        bulk.connect(library: library, extensions: plugins)
        let initialSchedules = bulk.schedules
        let details = Details(bulk, source, manga)
        var publications = 0
        let observer = bulk.$jobs.dropFirst().sink { _ in publications += 1 }
        details.tap([])
        check(details.ensures == 0 && bulk.writes == 0 && bulk.schedules == initialSchedules)
        let start = Date()
        details.tap(chapters)
        let elapsed = Date().timeIntervalSince(start) * 1000
        observer.cancel()
        let ids = bulk.jobs.map(\.id)
        check(details.ensures == 1 && publications == 1 && bulk.writes == 1 && bulk.schedules == initialSchedules + 1 && !bulk.idle)
        check(bulk.jobs.map(\.chapter) == chapters && Set(ids).count == 500 && bulk.restored.map(\.id) == ids)
        check(bulk.background.requests == [Set(ids)])
        print(String(format: "PASS 500 chapters in %.2f ms: one book check, publication, write, background request and schedule", elapsed))

        let repeatIDs = bulk.enqueue(source: source, manga: manga, chapters: [chapters[3], chapters[0], chapters[3]])
        check(repeatIDs == [ids[3], ids[0]] && bulk.jobs.count == 500)
        let other = SourceManga(url: "other", title: "Other")
        var book = library.addOnline(other, source: source, favorite: false)
        book.chapters = [ChapterProgress(url: "c1", title: "read", pageCount: 1, lastPage: 0, completed: true)]
        let newestFirst = [chapters[2], chapters[1], chapters[0], chapters[0]]
        bulk.enqueueUnread(source: source, manga: other, newestFirst: newestFirst, book: book, userInitiated: false)
        check(bulk.jobs.count == 502 && bulk.jobs.suffix(2).map(\.chapter.url) == ["c0", "c2"])
        check(bulk.background.requests.count == 2 && bulk.writes == 3 && bulk.schedules == initialSchedules + 3)
        bulk.enqueueUnread(source: plugins.sources[1], manga: other, newestFirst: newestFirst, book: book)
        check(bulk.jobs.count == 504 && bulk.background.requests.last == Set(bulk.jobs.suffix(2).map(\.id)))
        bulk.pauseAll()
        try await wait { bulk.idle }
        check(bulk.restored.allSatisfy { $0.state == .paused } && SourceEngine.lists == 0)
        print("PASS duplicates, source/book isolation, manual and automatic unread ordering")

        let queue = DownloadStore(directory: root.appendingPathComponent("worker"))
        queue.connect(library: library, extensions: plugins)
        let id = queue.enqueue(source: source, manga: manga, chapter: chapters[0])
        queue.pause(id)
        try await wait { queue.idle }
        check(queue.restored.first?.state == .paused && SourceEngine.lists == 0)
        queue.resume(id)
        try await wait { queue.jobs.first?.received == 19 }
        check(queue.jobs.first?.completed == 0 && SourceEngine.waiting.count == 1)
        try await wait { queue.writes >= 5 }
        let checkpoint = queue.restored[0]
        check(checkpoint.received == 19 && checkpoint.completed == 0 && checkpoint.state == .queued)
        check(queue.writes == 5) // enqueue, pause, resume, downloading, one progress write
        queue.pause(id)
        SourceEngine.release()
        try await wait { queue.idle }
        check(queue.restored.first?.state == .paused && queue.restored.first?.received == 19)
        queue.resume(id)
        try await wait { queue.idle }
        check(queue.restored.first?.state == .completed && queue.restored.first?.completed == 20)
        check(SourceEngine.lists == 1 && SourceEngine.images == 20)
        print("PASS immediate pause, out-of-order progress, timer, restart, resume from disk and completion")

        let folder = library.chapterDirectory(bookID: ComicLibrary.hash(source.id + "\n" + manga.url), chapterURL: "c0")
        try FileManager.default.removeItem(at: folder.appendingPathComponent("chapter.json"))
        let recovered = queue.enqueue(source: source, manga: manga, chapters: [chapters[0], chapters[0]])
        check(recovered == [id] && queue.jobs[0].state == .queued && queue.jobs[0].received == 0)
        try await wait { queue.idle }
        check(queue.restored[0].state == .completed && SourceEngine.lists == 1 && SourceEngine.images == 20)
        SourceEngine.holdFirst = true
        let batch = queue.enqueue(source: source, manga: manga, chapters: [chapters[0], chapters[1], chapters[2]])
        check(queue.background.requests.last == Set(batch.dropFirst()))
        try await wait { queue.jobs[1].received == 19 }
        queue.background.active = true
        UIApplication.shared.applicationState = .background
        queue.beginBackground()
        check(queue.restored[1].received == 19 && queue.restored[1].state == .queued)
        queue.background.expired?([batch[1]])
        check(queue.restored[1].interruption == .system && queue.restored[2].state == .queued)
        queue.background.active = false
        queue.interruptForBackground(.backgroundTime)
        SourceEngine.release()
        try await wait { queue.idle }
        check(queue.restored[2].interruption == .backgroundTime)
        UIApplication.shared.applicationState = .active
        queue.foreground()
        try await wait { queue.idle }
        check(queue.restored[1].state == .paused && queue.restored[2].state == .completed)
        queue.resumeAll()
        try await wait { queue.idle }
        check(queue.restored.allSatisfy { $0.state == .completed })
        print("PASS missing manifest recovery, background checkpoint, system pause and foreground continuation")

        SourceEngine.holdFirst = true
        let cancelID = queue.enqueue(source: source, manga: manga, chapter: chapters[3])
        try await wait { queue.jobs.last?.received == 19 }
        queue.cancel(cancelID)
        check(!queue.restored.contains { $0.id == cancelID })
        let cancellationWrites = queue.writes
        SourceEngine.release()
        try await wait { queue.idle }
        try await Task.sleep(for: .milliseconds(550))
        check(queue.writes == cancellationWrites && !queue.restored.contains { $0.id == cancelID })
        SourceEngine.holdFirst = true; SourceEngine.failFirst = true
        let retryID = queue.enqueue(source: source, manga: manga, chapter: chapters[4])
        try await wait { queue.jobs.last?.received == 19 }
        SourceEngine.release()
        try await wait { queue.idle }
        let failure = queue.restored.last!
        check(failure.state == .failed && failure.error == "fixture failure" && failure.received == 19)
        let lists = SourceEngine.lists, images = SourceEngine.images
        SourceEngine.failFirst = false
        check(queue.enqueue(source: source, manga: manga, chapters: [chapters[4]]) == [retryID])
        check(queue.jobs.last?.state == .queued && queue.jobs.last?.error == nil)
        try await wait { queue.idle }
        check(queue.restored.last?.state == .completed && SourceEngine.lists == lists + 1 && SourceEngine.images == images + 1)
        print("PASS cancellation survives late images and timer, failed job retries only the missing image with fresh URLs")

        SourceEngine.pages = 2; SourceEngine.holdFirst = true
        let concurrent = DownloadStore(directory: root.appendingPathComponent("parallel"))
        plugins.busy = true
        concurrent.connect(library: library, extensions: plugins)
        for plugin in plugins.sources {
            concurrent.enqueue(source: plugin, manga: manga, chapters: [chapters[6], chapters[7]], userInitiated: false)
        }
        let priority = concurrent.enqueue(source: source, manga: manga, chapter: chapters[7], forReading: true)
        check(priority == concurrent.jobs[1].id && concurrent.background.requests.isEmpty)
        YokaiStorage.defaults.wifiOnly = true
        plugins.busy = false
        try await wait { SourceEngine.waiting.count == 1 }
        check(concurrent.jobs.filter { $0.state == .downloading }.map(\.id) == [priority])
        YokaiStorage.defaults.wifiOnly = false
        plugins.busy = true
        plugins.busy = false
        try await wait { SourceEngine.waiting.count == 5 }
        let active = concurrent.jobs.filter { $0.state == .downloading }
        check(active.count == 5 && Set(active.map(\.sourceID)).count == 5 && active.contains { $0.id == priority })
        SourceEngine.release()
        try await wait { concurrent.idle }
        check(concurrent.restored.count == 12 && concurrent.restored.allSatisfy { $0.state == .completed })
        print("PASS priority read, one worker per source, five active sources, no background requests for prefetch")

        let url = root.appendingPathComponent("ordering.json")
        let writer = JSONFileWriter<[Int]>(file: url)
        writer.write([1]) { error in check(error == nil) }
        try writer.writeSynchronously([2])
        try await writer.flush()
        check(try JSONDecoder().decode([Int].self, from: Data(contentsOf: url)) == [2])
        let bad = JSONFileWriter<[Int]>(file: root)
        do { try bad.writeSynchronously([]); check(false) } catch {}
        do { try await bad.flush(); check(false) } catch {}
        check(library.errorMessage == nil)
        print("PASS final state follows pending writes, errors propagate on write and flush")
    }
}
'''

with tempfile.TemporaryDirectory(prefix="yokai-queue-") as temp:
    folder = Path(temp)
    swift = folder / "Check.swift"
    executable = folder / "check"
    swift.write_text("\n".join([fixtures, types, models, writer, store, checks]))
    subprocess.run(["swiftc", "-O", "-parse-as-library", str(swift), "-o", str(executable)],
                   cwd=folder, check=True)
    subprocess.run([str(executable), temp], cwd=folder, check=True, timeout=45)
