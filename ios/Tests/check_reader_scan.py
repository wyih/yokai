#!/usr/bin/env python3
"""Check the real CBZ dimension readers using Swift, ImageIO and local ZIPFoundation.

Run on macOS with python3 ios/Tests/check_reader_scan.py [path/to/ZIPFoundation].
All generated data and compiler outputs live in a temporary directory.
"""
from pathlib import Path
import struct
import subprocess
import sys
import tempfile
import zipfile
import zlib


ios = Path(__file__).resolve().parents[1]
checkouts = sorted(ios.glob(".*/*/checkouts/ZIPFoundation"))
if len(sys.argv) > 1:
    checkouts = [Path(sys.argv[1]).resolve()]
if not checkouts:
    sys.exit("Pass the path to a local ZIPFoundation checkout as the first argument.")
sources = sorted((checkouts[0] / "Sources/ZIPFoundation").glob("*.swift"))
if not sources:
    sys.exit(f"No ZIPFoundation sources found in {checkouts[0]}")


def png(width, height):
    def chunk(tag, data):
        return struct.pack(">I", len(data)) + tag + data + struct.pack(">I", zlib.crc32(tag + data))

    header = struct.pack(">IIBBBBB", width, height, 8, 0, 0, 0, 0)
    pixels = zlib.compress(bytes((width + 1) * height))
    return b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + chunk(b"IDAT", pixels) + chunk(b"IEND", b"")


def extract(file, start, end):
    text = (ios / "Yokai" / file).read_text()
    begin = text.index(start)
    return text[begin:text.index(end, begin)]


imports = """
import Foundation
import ImageIO
import ZIPFoundation
"""

swift = imports + r"""
// Count archive operations without substituting the ZIP parser or image decoder.
struct Archive: Sequence {
    static var opens = 0, passes = 0, extractions = 0
    private let zip: ZIPFoundation.Archive
    init(url: URL, accessMode: ZIPFoundation.Archive.AccessMode, pathEncoding: String.Encoding?) throws {
        Self.opens += 1
        zip = try ZIPFoundation.Archive(url: url, accessMode: accessMode, pathEncoding: pathEncoding)
    }
    func makeIterator() -> AnyIterator<Entry> {
        Self.passes += 1
        return zip.makeIterator()
    }
    func extract(_ entry: Entry, consumer: Consumer) throws -> CRC32 {
        Self.extractions += 1
        return try zip.extract(entry, consumer: consumer)
    }
    static func expect(_ opened: Int, _ iterated: Int, _ extracted: Int) {
        precondition((opens, passes, extractions) == (opened, iterated, extracted),
                     "opens \(opens), passes \(passes), extractions \(extractions)")
        opens = 0; passes = 0; extractions = 0
    }
}

"""
methods = "enum ChapterArchive {\n" + extract("Downloads.swift", "    static func imageSize(", "    static func create(") + "}\n"
methods += extract("ReaderPageRecovery.swift", "extension ChapterArchive {", "enum ReaderPageFailure")
swift += methods + r"""
let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let expected = Dictionary(uniqueKeysWithValues: (0..<300).map { ($0, CGSize(width: $0 + 1, height: 32)) })
var single = [Double](), batch = [Double]()
for _ in 0..<3 {
    let before = Date()
    var reference = [Int: CGSize]()
    for index in 0..<300 { reference[index] = ChapterArchive.imageSize(directory: root, index: index) }
    single.append(-before.timeIntervalSinceNow * 1000)
    Archive.expect(300, 300, 300)
    let start = Date()
    let result = ChapterArchive.imageSizes(directory: root, count: 300)
    batch.append(-start.timeIntervalSinceNow * 1000)
    Archive.expect(1, 1, 300)
    precondition(result == reference && result == expected)
}
print(String(format: "300 pages, median of 3: %.1f ms -> %.1f ms, opens/passes 300 -> 1",
             single.sorted()[1], batch.sorted()[1]))
precondition(ChapterArchive.imageSizes(directory: root, count: 300, known: expected) == expected)
Archive.expect(0, 0, 0)
var partial = expected
partial.removeValue(forKey: 122)
precondition(ChapterArchive.imageSizes(directory: root, count: 300, known: partial) == expected)
Archive.expect(1, 1, 1)
let mixed = root.appendingPathComponent("mixed")
let repaired = CGSize(width: 91, height: 42)
let cached = CGSize(width: 10, height: 11)
let result = ChapterArchive.imageSizes(directory: mixed, count: 6, known: [1: cached])
precondition(result == [0: repaired, 1: cached, 2: CGSize(width: 3, height: 32), 5: CGSize(width: 6, height: 32)])
Archive.expect(1, 1, 3)
precondition(ChapterArchive.imageSizes(directory: mixed, count: 1) == [0: repaired])
Archive.expect(0, 0, 0)
let damaged = root.appendingPathComponent("damaged")
precondition(ChapterArchive.imageSizes(directory: damaged, count: 3) == [0: repaired])
Archive.expect(1, 0, 0)
print("PASS: incremental scan, loose repairs, nested and duplicate names, missing/bad pages, damaged archive")
"""

with tempfile.TemporaryDirectory(prefix="reader-scan-") as temp:
    root = Path(temp)
    with zipfile.ZipFile(root / "chapter.cbz", "w", zipfile.ZIP_DEFLATED) as archive:
        for index in range(300):
            archive.writestr(f"{index:06}.png", png(index + 1, 32))
    for name in ["mixed", "damaged"]:
        (root / name).mkdir()
        (root / name / "000000").write_bytes(png(91, 42))
    (root / "damaged/chapter.cbz").write_bytes(b"not a zip")
    with zipfile.ZipFile(root / "mixed/chapter.cbz", "w") as archive:
        for index in [2, 1, 0]:
            archive.writestr(f"pages/{index:06}.png", png(index + 1, 32))
        archive.writestr("000002.png", png(99, 99))
        archive.writestr("000003.png", b"unreadable")
        archive.writestr("000005.png", png(6, 32))
    (root / "Scan.swift").write_text(imports + methods)
    (root / "main.swift").write_text(swift)
    subprocess.run(["swiftc", "-O", "-whole-module-optimization", "-emit-library", "-static",
                    "-emit-module", "-module-name", "ZIPFoundation", *sources, "-o", "libZIPFoundation.a"],
                   cwd=root, check=True)
    # Also resolve the original initializer against ZIPFoundation with no counter wrapper.
    subprocess.run(["swiftc", "-warnings-as-errors", "-typecheck", "-I", ".", "Scan.swift"], cwd=root, check=True)
    subprocess.run(["swiftc", "-O", "-I", ".", "-L", ".", "-lZIPFoundation", "main.swift", "-o", "check"],
                   cwd=root, check=True)
    subprocess.run(["./check"], cwd=root, check=True)
