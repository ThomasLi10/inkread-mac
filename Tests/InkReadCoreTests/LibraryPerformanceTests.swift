import Foundation
import XCTest
@testable import InkReadCore

/// Reports how the library behaves at a heavy but realistic size. The numbers
/// are printed as `INKREAD_PERF` lines for CI summaries; they never fail a run,
/// because shared runners vary too much for timing assertions.
final class LibraryPerformanceTests: XCTestCase {
    /// About a year of heavy use: 30 books, 400 discussions of 8 messages, 200 notes.
    /// Every user turn carries the discussion's source as a material snapshot,
    /// exactly as the app sends it, including the page's surrounding text.
    static func writeLargeLibrary(at root: URL, books bookCount: Int = 30, discussions discussionCount: Int = 400,
                                  turns: Int = 4, notes noteCount: Int = 200) throws -> (books: [Book], discussions: [Discussion]) {
        let pageText = String(repeating: "Out-of-sample validation keeps the test period untouched. ", count: 100)
        let answer = String(repeating: "样本外验证用于估计模型在未见数据上的表现，避免过拟合。", count: 55)
        let books = (0..<bookCount).map { Book(title: "Book \($0)", pageCount: 400, currentPage: $0) }
        var discussions: [Discussion] = []
        for index in 0..<discussionCount {
            let book = books[index % books.count]
            let image = index % 5 == 0 ? "books/\(book.id.uuidString)/assets/\(UUID().uuidString).png" : nil
            let anchor = SourceAnchor(documentID: book.id, pageIndex: index % 400, pageLabel: String(index % 400 + 1),
                                      rects: [PageRect(x: 72, y: 300, width: 420, height: 48)],
                                      selectedText: "Why keep the test period untouched?", imageRelativePath: image,
                                      surroundingText: pageText)
            var messages: [ChatMessage] = []
            for turn in 0..<turns {
                let material = ContextItem(documentID: book.id, title: "Why keep the test period untouched?",
                                           body: anchor.selectedText ?? "", anchor: anchor)
                messages.append(ChatMessage(role: .user, body: "第 \(turn + 1) 个问题：为什么？", contextItems: [material]))
                messages.append(ChatMessage(role: .assistant, body: answer))
            }
            discussions.append(Discussion(documentID: book.id, title: "Discussion \(index)", anchor: anchor, messages: messages))
        }
        let notes = (0..<noteCount).map { index -> Note in
            let discussion = discussions[index % discussions.count]
            return Note(documentID: discussion.documentID, discussionID: discussion.id, title: "Note \(index)",
                        body: answer, anchors: discussion.anchor.map { [$0] } ?? [])
        }
        let manifest = ManifestFixture(books: books, discussions: discussions, notes: notes,
            fingerprints: Dictionary(uniqueKeysWithValues: books.map { ($0.id.uuidString, UUID().uuidString) }))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        try FileManager.default.createDirectory(at: root.appendingPathComponent("books", isDirectory: true),
                                                withIntermediateDirectories: true)
        for path in discussions.compactMap({ $0.anchor?.imageRelativePath }) {
            let url = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([137, 80, 78, 71]).write(to: url)
        }
        try encoder.encode(manifest).write(to: root.appendingPathComponent("manifest.json"), options: .atomic)
        return (books, discussions)
    }

    @MainActor
    func testLargeLibraryBaseline() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("InkReadPerf-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let root = directory.appendingPathComponent("library", isDirectory: true)
        let fixture = try Self.writeLargeLibrary(at: root)
        let manifestURL = root.appendingPathComponent("manifest.json")
        let bytes = try FileManager.default.attributesOfItem(atPath: manifestURL.path)[.size] as? Int ?? 0
        report("manifest_mb", Double(bytes) / 1_048_576)

        let clock = ContinuousClock()
        var store: LibraryStore?
        report("load_s", clock.measure { store = try? LibraryStore(rootURL: root) }.seconds)
        let library = try XCTUnwrap(store)
        XCTAssertEqual(library.discussions.count, fixture.discussions.count)

        // A page turn saves the reading position once the reader settles.
        var book = fixture.books[0]
        let pageTurn = clock.measure {
            for page in 1...5 { book.currentPage = page; try? library.updateBook(book) }
        }
        report("page_turn_save_s", pageTurn.seconds / 5)

        // A streaming reply checkpoints its partial text about once per second.
        var discussion = fixture.discussions[0]
        let checkpoint = clock.measure {
            for step in 1...5 {
                discussion.messages[discussion.messages.count - 1].body += String(repeating: "增量", count: step * 50)
                try? library.upsert(discussion)
            }
        }
        report("stream_checkpoint_s", checkpoint.seconds / 5)

        // Since 3a a streaming reply checkpoints into a small side file instead.
        let message = discussion.messages[discussion.messages.count - 1]
        let journal = clock.measure {
            for step in 1...5 {
                try? library.checkpointReply(discussionID: discussion.id, messageID: message.id,
                                             body: message.body + String(repeating: "增量", count: step * 50))
            }
        }
        report("reply_checkpoint_file_s", journal.seconds / 5)
        XCTAssertEqual(try LibraryStore(rootURL: root).books.first(where: { $0.id == book.id })?.currentPage, 5)
    }

    private func report(_ name: String, _ value: Double) {
        print("INKREAD_PERF \(name)=\(String(format: "%.4f", value))")
    }
}

private struct ManifestFixture: Encodable {
    var schemaVersion = 2
    var books: [Book]
    var discussions: [Discussion]
    var notes: [Note]
    var annotations: [ReadingAnnotation] = []
    var questions: [ReadingQuestion] = []
    var terms: [GlossaryEntry] = []
    var workspaces: [BookWorkspace] = []
    var fingerprints: [String: String]
}

private extension Duration {
    var seconds: Double {
        Double(components.seconds) + Double(components.attoseconds) / 1e18
    }
}
