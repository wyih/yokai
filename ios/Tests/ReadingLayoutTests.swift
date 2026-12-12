import XCTest
@testable import SyncCore

final class ReadingLayoutTests: XCTestCase {
    func testScrolledPageOverridesOldFrameAndAdvancesToNextPage() throws {
        let frames = ReadingLayout.frames(count: 6, wide: [], double: false, split: false, rightFirst: false, shift: false)
        let page = 4
        XCTAssertNil(ReadingLayout.frameID(for: page, in: []))
        let selected = try XCTUnwrap(ReadingLayout.frameID(for: page, in: frames, preserving: frames[0].segments.first))
        XCTAssertEqual(selected, ReadingLayout.frameID(for: page, in: frames))
        XCTAssertEqual(frames[selected].segments, [ReadingSegment(page: 4)])
        XCTAssertEqual(frames[selected + 1].segments, [ReadingSegment(page: 5)])
    }

    func testScrolledPageSelectsContainingSpreadOrFirstHalfInReadingOrder() throws {
        let spreads = ReadingLayout.frames(count: 6, wide: [], double: true, split: false, rightFirst: false, shift: true)
        XCTAssertEqual(ReadingLayout.frameID(for: 4, in: spreads), 2)
        for rightFirst in [false, true] {
            let frames = ReadingLayout.frames(count: 6, wide: [1, 4], double: false, split: true, rightFirst: rightFirst, shift: false)
            let selected = try XCTUnwrap(ReadingLayout.frameID(for: 4, in: frames, preserving: frames[2].segments.first))
            XCTAssertEqual(frames[selected].segments, [ReadingSegment(page: 4, half: rightFirst ? 1 : 0)])
            let second = frames[selected + 1].segments.first
            XCTAssertEqual(ReadingLayout.frameID(for: 4, in: frames, preserving: second), selected + 1)
            XCTAssertEqual(ReadingLayout.frameID(for: 4, in: spreads, preserving: second), 2)
        }
    }

    func testDoubleLayoutKeepsWidePagesAloneAndCanShowCoverAlone() {
        let frames = ReadingLayout.frames(count: 6, wide: [3], double: true, split: false, rightFirst: false, shift: false)
        XCTAssertEqual(frames.map { $0.segments.map(\.page) }, [[0, 1], [2], [3], [4, 5]])
        let shifted = ReadingLayout.frames(count: 6, wide: [], double: true, split: false, rightFirst: true, shift: true)
        XCTAssertEqual(shifted.map { $0.segments.map(\.page) }, [[0], [1, 2], [3, 4], [5]])
    }
    func testSplitUsesSourcePageIdentityAndReadingDirection() {
        let frames = ReadingLayout.frames(count: 3, wide: [1, 2], double: false, split: true, rightFirst: true, shift: false)
        XCTAssertEqual(frames.map(\.id), [0, 1, 2, 3, 4])
        XCTAssertEqual(frames.flatMap(\.segments), [ReadingSegment(page: 0), ReadingSegment(page: 1, half: 1),
            ReadingSegment(page: 1, half: 0), ReadingSegment(page: 2, half: 1), ReadingSegment(page: 2, half: 0)])
        XCTAssertEqual(frames.last?.segments.first?.page, 2)
        let ltr = ReadingLayout.frames(count: 1, wide: [0], double: false, split: true, rightFirst: false, shift: false)
        XCTAssertEqual(ltr.flatMap(\.segments).map(\.half), [0, 1])
    }
}
