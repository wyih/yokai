import Foundation

struct ComicBookmark: Codable, Identifiable, Equatable, Sendable {
    var id = UUID().uuidString
    let page: Int
    var title: String
    var modifiedAt = Date()
    var deleted = false
    var chapterURL: String?
    var pageCount: Int?
}

struct ComicOrigin: Codable, Equatable, Sendable {
    let sourceID: String
    let mangaURL: String
    var thumbnail: String?
    var mangaMemo: String?
    var chapterURL: String?
    var chapterTitle: String?
    var chapterMemo: String?
}

struct ChapterProgress: Codable, Identifiable, Equatable, Sendable {
    var id: String { url }
    let url: String
    var title: String
    var pageCount: Int
    var lastPage: Int
    var completed: Bool
    // Progress only. A row created solely to hold a bookmark starts at .distantPast.
    var modifiedAt = Date() {
        didSet { separateProgressClock = true }
    }
    var lastRead: Date?
    var bookmarked: Bool?
    var bookmarkModifiedAt: Date?
    var historyModifiedAt: Date?
    // Missing in old JSON. New rows (including imports) and edits to old rows
    // have an independent progress clock, even when two timestamps are equal.
    var separateProgressClock: Bool? = true

    fileprivate mutating func separateBookmarkClock() {
        guard separateProgressClock == nil else { return }
        // Legacy bookmark-only rows had a synthetic first page. For other old
        // rows the original progress timestamp cannot be reconstructed.
        if pageCount == 1, lastPage == 0, !completed, lastRead == nil,
           historyModifiedAt == nil, bookmarkModifiedAt != nil {
            modifiedAt = .distantPast
        }
        separateProgressClock = true
    }

    mutating func toggleBookmark(at date: Date = Date()) {
        separateBookmarkClock()
        bookmarked = bookmarked != true
        bookmarkModifiedAt = date
    }
}

struct ComicBook: Codable, Identifiable, Equatable, Sendable {
    enum Format: String, Codable, Sendable { case images, pdf }
    let id: String
    var title: String
    let format: Format
    var pageCount: Int
    var lastPage = 0
    var lastRead: Date?
    let importedAt: Date
    var modifiedAt = Date()
    var progressRevision = UUID().uuidString
    var bookmarks: [ComicBookmark] = []
    var origin: ComicOrigin?
    var chapters: [ChapterProgress]?
    var categories: [String]?
    var inLibrary: Bool?
    var readerSettings: MangaReaderSettings?
    var mangaInfo: MangaMetadata?
    // Original protobuf fields not interpreted by iOS (e.g. tracker records).
    var androidBackupData: String?
    var historyModifiedAt: Date?
}

struct MangaMetadata: Codable, Equatable, Sendable {
    var author: String?
    var artist: String?
    var genre: String?
    var status: Int?
    var chapterCount: Int
    var latestUpload: Int64
    var fetchedAt: Date
}

struct MangaReaderSettings: Codable, Equatable, Sendable {
    var mode: String?
    var orientation: String?
    var trimBorders: Bool?
    var doublePage: Bool?
    var scale: String?
    var layout: String?
}

struct ShelfCategory: Codable, Identifiable, Equatable, Sendable {
    var id = UUID().uuidString
    var name: String
    var order: Int
    var modifiedAt = Date()
    var deleted = false
}

struct ShelfState: Codable, Equatable, Sendable {
    var schema = 2
    var books: [ComicBook] = []
    var deleted: [String: Date] = [:]
    var categories: [ShelfCategory]?
}

struct ProgressConflict: Identifiable {
    var id: String { local.id }
    let local: ComicBook
    let remote: ComicBook
}

struct ProgressChoice {
    let localRevision: String
    let remoteRevision: String
    let keepLocal: Bool

    init(conflict: ProgressConflict, keepLocal: Bool) {
        localRevision = conflict.local.progressRevision
        remoteRevision = conflict.remote.progressRevision
        self.keepLocal = keepLocal
    }

    func matches(local: ComicBook, remote: ComicBook) -> Bool {
        localRevision == local.progressRevision && remoteRevision == remote.progressRevision
    }
}

struct ShelfMergeResult {
    let state: ShelfState
    let conflicts: [ProgressConflict]
}

enum ShelfMerge {
    static func merge(local: ShelfState, remote: ShelfState, baseline: [String: String],
                      choices: [String: ProgressChoice] = [:]) -> ShelfMergeResult {
        var deleted = local.deleted
        for (id, date) in remote.deleted { deleted[id] = max(deleted[id] ?? .distantPast, date) }
        var books = Dictionary(uniqueKeysWithValues: remote.books.map { ($0.id, $0) })
        var conflicts: [ProgressConflict] = []
        for book in local.books {
            guard let other = books[book.id] else { books[book.id] = book; continue }
            var merged = book.modifiedAt >= other.modifiedAt ? book : other
            let localChanged = (book.lastRead != nil || book.historyModifiedAt != nil) && book.progressRevision != baseline[book.id]
            let remoteChanged = (other.lastRead != nil || other.historyModifiedAt != nil) && other.progressRevision != baseline[book.id]
            let divergent = localChanged && remoteChanged && book.progressRevision != other.progressRevision
                && (book.lastPage != other.lastPage || book.origin?.chapterURL != other.origin?.chapterURL)
            let choice = choices[book.id].flatMap { $0.matches(local: book, remote: other) ? $0 : nil }
            if divergent && choice == nil { conflicts.append(ProgressConflict(local: book, remote: other)) }
            let progress = choice.map { $0.keepLocal ? book : other } ?? (localChanged ? book : other)
            merged.lastPage = progress.lastPage
            let localHistory = historyOrder(book.lastRead, book.historyModifiedAt)
            let remoteHistory = historyOrder(other.lastRead, other.historyModifiedAt)
            let history = localHistory >= remoteHistory ? book : other
            merged.lastRead = history.lastRead
            merged.historyModifiedAt = history.historyModifiedAt
            merged.progressRevision = progress.progressRevision
            merged.pageCount = progress.pageCount
            if merged.origin != nil {
                merged.origin?.chapterURL = progress.origin?.chapterURL
                merged.origin?.chapterTitle = progress.origin?.chapterTitle
                merged.origin?.chapterMemo = progress.origin?.chapterMemo
            }
            var bookmarks = Dictionary(uniqueKeysWithValues: other.bookmarks.map { ($0.id, $0) })
            for mark in book.bookmarks {
                if mark.modifiedAt >= (bookmarks[mark.id]?.modifiedAt ?? .distantPast) { bookmarks[mark.id] = mark }
            }
            merged.bookmarks = bookmarks.values.sorted { $0.id < $1.id }
            // On the next sync the device that lost a conflict still has its old
            // chapter timestamp. Follow the changed book revision if both rows
            // mirror the same current chapter and the other side is at baseline.
            let currentMoved = book.origin?.chapterURL == other.origin?.chapterURL && book.lastPage != other.lastPage
                && ((localChanged && other.progressRevision == baseline[book.id])
                    || (remoteChanged && book.progressRevision == baseline[book.id]))
            var chapters = Dictionary(uniqueKeysWithValues: (other.chapters ?? []).map { ($0.id, $0) })
            for chapter in book.chapters ?? [] {
                guard let remote = chapters[chapter.id] else { chapters[chapter.id] = chapter; continue }
                var keepLocal: Bool?
                if chapter.url == progress.origin?.chapterURL {
                    if let choice { keepLocal = choice.keepLocal }
                    else if currentMoved, chapter.lastPage == book.lastPage, remote.lastPage == other.lastPage {
                        keepLocal = localChanged
                    }
                }
                chapters[chapter.id] = mergeChapter(chapter, remote, keepLocal: keepLocal)
            }
            merged.chapters = chapters.isEmpty ? nil : chapters.values.sorted { $0.id < $1.id }
            books[book.id] = merged
        }
        books = books.filter { id, book in (deleted[id] ?? .distantPast) < book.modifiedAt }
        var categories = Dictionary(uniqueKeysWithValues: (remote.categories ?? []).map { ($0.id, $0) })
        for category in local.categories ?? [] {
            if category.modifiedAt >= (categories[category.id]?.modifiedAt ?? .distantPast) { categories[category.id] = category }
        }
        return ShelfMergeResult(state: ShelfState(books: books.values.sorted { $0.id < $1.id }, deleted: deleted,
                                                 categories: categories.isEmpty ? nil : categories.values.sorted { $0.id < $1.id }),
                                conflicts: conflicts.filter { books[$0.id] != nil })
    }

    private static func mergeChapter(_ local: ChapterProgress, _ remote: ChapterProgress,
                                     keepLocal: Bool?) -> ChapterProgress {
        // A second sync must not migrate identical, previously one-sided legacy rows.
        guard local != remote else { return local }
        var local = local, remote = remote
        local.separateBookmarkClock()
        remote.separateBookmarkClock()
        // Only break exact clock ties within the same kind of edit. Prefer the
        // known page count, then an unread mark or a rewind over advancing.
        func progressOrder(_ row: ChapterProgress) -> (Date, Int, Int, Int, String) {
            (row.modifiedAt, row.pageCount, row.completed ? 0 : 1, -row.lastPage, row.title)
        }
        let useLocal = keepLocal ?? (progressOrder(local) >= progressOrder(remote))
        var merged = useLocal ? local : remote

        func bookmarkOrder(_ row: ChapterProgress) -> (Date, Int, Int) {
            // Keep undated legacy bookmarks. For simultaneous dated edits removal wins.
            if let date = row.bookmarkModifiedAt {
                return (date, 1, row.bookmarked.map { $0 ? 1 : 2 } ?? 0)
            }
            return (.distantPast, 0, row.bookmarked.map { $0 ? 2 : 1 } ?? 0)
        }
        let bookmark = bookmarkOrder(local) >= bookmarkOrder(remote) ? local : remote
        merged.bookmarked = bookmark.bookmarked
        merged.bookmarkModifiedAt = bookmark.bookmarkModifiedAt

        let localHistory = historyOrder(local.lastRead, local.historyModifiedAt)
        let remoteHistory = historyOrder(remote.lastRead, remote.historyModifiedAt)
        let history = localHistory >= remoteHistory ? local : remote
        merged.lastRead = history.lastRead
        merged.historyModifiedAt = history.historyModifiedAt
        return merged
    }

    private static func historyOrder(_ read: Date?, _ edited: Date?) -> (Date, Date, Date) {
        // An explicit clear wins a tie with a read at the same time.
        (edited ?? read ?? .distantPast, edited ?? .distantPast, read ?? .distantFuture)
    }

    static func validate(_ state: ShelfState) throws {
        guard [1, 2].contains(state.schema),
              Set(state.books.map(\.id)).count == state.books.count else { throw SyncError.invalidData }
        for book in state.books {
            guard validID(book.id), book.pageCount > 0, (0..<book.pageCount).contains(book.lastPage),
                  !book.progressRevision.isEmpty,
                  Set(book.bookmarks.map(\.id)).count == book.bookmarks.count,
                  Set((book.chapters ?? []).map(\.id)).count == (book.chapters ?? []).count,
                  (book.chapters ?? []).allSatisfy({ $0.pageCount > 0 && (0..<$0.pageCount).contains($0.lastPage) }),
                  book.bookmarks.allSatisfy({ $0.page >= 0 && $0.page < ($0.pageCount ?? book.pageCount) }) else { throw SyncError.invalidData }
        }
        guard state.deleted.keys.allSatisfy(validID) else { throw SyncError.invalidData }
        let categories = state.categories ?? []
        guard Set(categories.map(\.id)).count == categories.count else { throw SyncError.invalidData }
    }

    private static func validID(_ id: String) -> Bool {
        id.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil
    }
}

enum SyncError: LocalizedError {
    case invalidData, weakETag, conflict, server(Int), invalidURL, keychain(Int32)
    var errorDescription: String? {
        switch self {
        case .invalidData: "远端书架数据格式不兼容。"
        case .weakETag: "服务器未提供强 ETag，无法保护并发写入。"
        case .conflict: "其他设备正在更新书架，请稍后重试。"
        case .server(let code): "WebDAV 请求失败（HTTP \(code)），请检查地址、账户和权限。"
        case .invalidURL: "请填写 HTTPS 地址和相对个人目录。"
        case .keychain: "无法保存同步密码，请重试。"
        }
    }
}
