import UIKit
import ImageIO
import ZIPFoundation

extension ChapterArchive {
    /// Scan only uncached pages. A repaired loose file takes precedence over
    /// its old CBZ entry, just as it does when loading the image for display.
    static func imageSizes(directory: URL, count: Int, known: [Int: CGSize] = [:]) -> [Int: CGSize] {
        var sizes = known
        var missing: [String: Int] = [:]
        for index in 0..<count where sizes[index] == nil {
            if Task.isCancelled { return sizes }
            let name = String(format: "%06d", index)
            let file = directory.appendingPathComponent(name)
            if let size = pixelSize(CGImageSourceCreateWithURL(file as CFURL, nil)) {
                sizes[index] = size
            } else {
                missing[name] = index
            }
        }
        guard !missing.isEmpty, !Task.isCancelled,
              let archive = try? Archive(url: directory.appendingPathComponent("chapter.cbz"), accessMode: .read, pathEncoding: nil) else { return sizes }
        for entry in archive {
            if Task.isCancelled { break }
            let name = URL(fileURLWithPath: entry.path).deletingPathExtension().lastPathComponent
            // Match readerImage's first entry for duplicate basenames.
            guard let index = missing.removeValue(forKey: name) else { continue }
            sizes[index] = autoreleasepool {
                var data = Data()
                guard (try? archive.extract(entry, consumer: { data.append($0) })) != nil else { return nil }
                return pixelSize(CGImageSourceCreateWithData(data as CFData, nil))
            }
            if missing.isEmpty { break }
        }
        return sizes
    }

    private static func pixelSize(_ source: CGImageSource?) -> CGSize? {
        guard let source, let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else { return nil }
        return CGSize(width: width, height: height)
    }
}

enum ReaderPageFailure {
    case missing, unreadable

    static func inspect(directory: URL, index: Int) -> Self {
        let name = String(format: "%06d", index)
        if FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path) { return .unreadable }
        let file = directory.appendingPathComponent("chapter.cbz")
        guard FileManager.default.fileExists(atPath: file.path) else { return .missing }
        guard let archive = try? Archive(url: file, accessMode: .read, pathEncoding: nil) else { return .unreadable }
        return archive.contains { URL(fileURLWithPath: $0.path).deletingPathExtension().lastPathComponent == name } ? .unreadable : .missing
    }
}

enum ReaderPageRecovery {
    // Completed downloads cannot be resumed. Repair only this page, keeping the other
    // pages and any CBZ intact; ChapterArchive reads a repaired loose image first.
    static func reload(sourceID: String, chapter: SourceChapter, index: Int, directory: URL) async throws {
        let pages = try await SourceEngine.call("pages", ["source": sourceID, "chapter": SourceEngine.object(chapter)], as: [SourcePage].self)
        guard pages.indices.contains(index) else { throw SourceError.message("图源中已找不到这一页，请打开章节网页查看。") }
        let fetched = pages[index]
        let page = SourcePage(index: index, url: fetched.url, imageURL: fetched.imageURL)
        let output = directory.appendingPathComponent(String(format: "%06d", index))
        let temporary = directory.appendingPathComponent(UUID().uuidString + ".retry")
        defer { try? FileManager.default.removeItem(at: temporary) }
        let _: Bool = try await SourceEngine.call("image", ["source": sourceID, "page": SourceEngine.object(page), "path": temporary.path], as: Bool.self)
        try Task.checkCancellation()
        guard UIImage(contentsOfFile: temporary.path) != nil else { throw SourceError.message("图源仍返回无法解码的图片，请打开章节网页查看或更新图源。") }
        if FileManager.default.fileExists(atPath: output.path) { _ = try FileManager.default.replaceItemAt(output, withItemAt: temporary) }
        else { try FileManager.default.moveItem(at: temporary, to: output) }
    }
}

struct ReaderChapterWebPage: Identifiable {
    let id = UUID()
    let source: MangaSource
    let address: URL

    static func isWebReference(_ value: String) -> Bool {
        if value.hasPrefix("/") { return true }
        return address(value, base: nil) != nil
    }

    static func address(_ value: String, base: String?) -> URL? {
        let value = value.trimmingCharacters(in: .whitespacesAndNewlines)
        // Opaque chapter IDs are common in extensions; never turn one into a guessed URL.
        let url: URL?
        if value.hasPrefix("/"), let base = base.flatMap(URL.init(string:)) {
            url = URL(string: value, relativeTo: base)?.absoluteURL
        } else {
            url = URL(string: value)
        }
        guard let url, ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
              let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else { return nil }
        return url
    }
}
