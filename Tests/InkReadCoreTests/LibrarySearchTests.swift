import Foundation
import XCTest
@testable import InkReadCore

final class LibrarySearchTests: XCTestCase {
    func testRecordsMatchEveryWordAndAreGroupedByKind() {
        let book = Book(title: "Elements of Statistical Learning", pageCount: 10, tags: ["统计"])
        let other = Book(title: "随机过程", pageCount: 5)
        let anchor = SourceAnchor(documentID: book.id, pageIndex: 3, rects: [PageRect(x: 1, y: 2, width: 3, height: 4)],
                                  selectedText: "bias–variance tradeoff")
        let discussion = Discussion(documentID: book.id, title: "误差分解", anchor: anchor,
                                    messages: [ChatMessage(role: .user, body: "偏差和方差怎么权衡？")])
        let note = Note(documentID: book.id, discussionID: discussion.id, title: "复习", body: "模型越复杂，偏差越小、方差越大。", anchors: [anchor])
        let otherNote = Note(documentID: other.id, title: "无关", body: "马尔可夫链的方差")
        let term = GlossaryEntry(documentID: book.id, term: "Variance", meaning: "估计量的波动")
        let orphan = Note(documentID: UUID(), title: "已删除的书", body: "偏差 方差")

        let hits = LibrarySearch.metadata("偏差 方差", books: [book, other], discussions: [discussion], notes: [note, otherNote, orphan],
                                          terms: [term], annotations: [], questions: [])
        XCTAssertEqual(hits.map(\.kind), [.note, .discussion], "both words must occur; notes come before discussions")
        XCTAssertEqual(hits.first?.noteID, note.id)
        XCTAssertEqual(hits.first?.pageIndex, 3)
        XCTAssertEqual(hits.first?.rects, anchor.rects)
        XCTAssertEqual(hits.last?.discussionID, discussion.id)

        let english = LibrarySearch.metadata("VARIANCE", books: [book, other], discussions: [discussion], notes: [], terms: [term],
                                             annotations: [], questions: [])
        XCTAssertEqual(english.map(\.kind), [.term, .discussion], "case-insensitive, and the selection text counts")
        XCTAssertTrue(LibrarySearch.metadata("  ", books: [book], discussions: [], notes: [note], terms: [], annotations: [], questions: []).isEmpty)
        XCTAssertEqual(LibrarySearch.metadata("统计", books: [book], discussions: [], notes: [], terms: [], annotations: [], questions: []).map(\.kind),
                       [.book], "tags are searched")
    }

    func testPageTextIsSearchedWithoutItsHeaderAndSnippetsAreShort() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("InkReadSearch-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let book = Book(title: "扫描书", pageCount: 3)
        let pages = root.appendingPathComponent("books/\(book.id.uuidString)/pages", isDirectory: true)
        try FileManager.default.createDirectory(at: pages, withIntermediateDirectories: true)
        let filler = String(repeating: "填充文字", count: 60)
        try "PDF 第 1 页；原始页标签：1\n\n\(filler)正交投影把向量分解\(filler)".write(to: pages.appendingPathComponent("page-0001.txt"), atomically: true, encoding: .utf8)
        try "PDF 第 2 页；原始页标签：2\n\n没有相关内容".write(to: pages.appendingPathComponent("page-0002.txt"), atomically: true, encoding: .utf8)
        try "PDF 第 3 页；原始页标签：3（扫描页，文字由 OCR 识别，可能有误）\n\n第三章 正交投影".write(to: pages.appendingPathComponent("page-0003.txt"), atomically: true, encoding: .utf8)

        let hits = LibrarySearch.pages("正交投影", books: [book], libraryRoot: root)
        XCTAssertEqual(hits.map(\.pageIndex), [0, 2])
        XCTAssertTrue(hits[0].snippet.hasPrefix("…") && hits[0].snippet.hasSuffix("…"))
        XCTAssertLessThan(hits[0].snippet.count, 200)
        XCTAssertTrue(LibrarySearch.pages("原始页标签", books: [book], libraryRoot: root).isEmpty, "the header line is not page text")
        XCTAssertEqual(LibrarySearch.pages("正交投影", books: [book], libraryRoot: root, perBook: 1).count, 1)
    }
}
