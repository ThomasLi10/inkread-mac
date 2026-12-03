import Foundation
import XCTest
@testable import InkReadCore

private final class RejectExportInstallation: FileManager, @unchecked Sendable {
    private let staging: URL
    private let destination: URL
    private(set) var rejectedAfterBackup = false

    init(staging: URL, destination: URL) {
        self.staging = staging
        self.destination = destination
        super.init()
    }

    override func moveItem(at srcURL: URL, to dstURL: URL) throws {
        if srcURL == staging, dstURL == destination {
            let siblings = try contentsOfDirectory(atPath: destination.deletingLastPathComponent().path)
            rejectedAfterBackup = !fileExists(atPath: destination.path)
                && siblings.contains { $0.hasPrefix(".inkread-export-backup-") }
            throw CocoaError(.fileWriteUnknown)
        }
        try super.moveItem(at: srcURL, to: dstURL)
    }
}

final class LibraryStoreTests: XCTestCase {
    private func makeFixture() throws -> (directory: URL, root: URL, pdf: URL) {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("InkReadCoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let source = directory.appendingPathComponent("sample.pdf")
        try Data("%PDF-1.4\nfixture-\(UUID().uuidString)\n%%EOF\n".utf8).write(to: source)
        return (directory, directory.appendingPathComponent("library", isDirectory: true), source)
    }

    @MainActor
    func testLibrarySurvivesRestartWithSelectionConversationAndNote() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let store = try LibraryStore(rootURL: fixture.root)
        var book = try await store.importPDF(from: fixture.pdf, title: "因子研究", pageCount: 12)
        book.currentPage = 4
        book.tags = ["量化", "待阅读"]
        try store.updateBook(book)
        let path = try store.saveImage(Data([137, 80, 78, 71]), for: book)
        let anchor = SourceAnchor(documentID: book.id, pageIndex: 4, pageLabel: "iv",
                                  rects: [PageRect(x: 12, y: 40, width: 200, height: 64)],
                                  selectedText: "为什么需要样本外验证？", imageRelativePath: path,
                                  surroundingText: "模型选择的上下文")
        let discussion = Discussion(documentID: book.id, title: "理解样本外验证", anchor: anchor,
                                    codexThreadID: "thread-fixture",
                                    messages: [ChatMessage(role: .user, body: "解释一下"),
                                               ChatMessage(role: .assistant, body: "避免过拟合。")])
        try store.upsert(discussion)
        let note = Note(documentID: book.id, discussionID: discussion.id, title: "结论",
                        body: "研究流程需要保留独立测试集。", anchors: [anchor])
        try store.upsert(note)

        let reopened = try LibraryStore(rootURL: fixture.root)
        XCTAssertEqual(reopened.books.count, 1)
        XCTAssertEqual(reopened.books.first?.id, book.id)
        XCTAssertEqual(reopened.books.first?.currentPage, 4)
        XCTAssertEqual(reopened.books.first?.tags, ["量化", "待阅读"])
        XCTAssertEqual(reopened.discussions.first?.codexThreadID, "thread-fixture")
        XCTAssertEqual(reopened.discussions.first?.messages.map(\.body), ["解释一下", "避免过拟合。"])
        XCTAssertEqual(reopened.notes.first?.discussionID, discussion.id)
        XCTAssertEqual(reopened.notes.first?.anchors, [anchor])
        XCTAssertEqual(try Data(contentsOf: reopened.pdfURL(for: book)), try Data(contentsOf: fixture.pdf))
        XCTAssertEqual(try Data(contentsOf: reopened.assetURL(relativePath: path)), Data([137, 80, 78, 71]))
    }

    @MainActor
    func testStreamingCheckpointSurvivesACrashAndIsRetiredByTheFinalSave() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let store = try LibraryStore(rootURL: fixture.root)
        let book = try await store.importPDF(from: fixture.pdf, title: "检查点", pageCount: 2)
        let reply = ChatMessage(role: .assistant, body: "", status: .inProgress)
        var discussion = Discussion(documentID: book.id, messages: [ChatMessage(role: .user, body: "问"), reply])
        try store.upsert(discussion)
        let checkpointURL = fixture.root.appendingPathComponent("reply-checkpoint.json")
        let manifestURL = fixture.root.appendingPathComponent("manifest.json")
        let manifestBefore = try Data(contentsOf: manifestURL)
        try store.checkpointReply(discussionID: discussion.id, messageID: reply.id, body: "部分回答")
        XCTAssertEqual(try Data(contentsOf: manifestURL), manifestBefore, "a checkpoint must not rewrite the library")

        // Simulate a crash: reopen without a final save.
        let reopened = try LibraryStore(rootURL: fixture.root)
        let recovered = try XCTUnwrap(reopened.discussions.first?.messages.last)
        XCTAssertEqual(recovered.body, "部分回答")
        XCTAssertEqual(recovered.status, .interrupted)
        XCTAssertFalse(FileManager.default.fileExists(atPath: checkpointURL.path))

        // A normal run: the final save of the message removes its checkpoint.
        discussion = try XCTUnwrap(reopened.discussions.first)
        discussion.messages.append(ChatMessage(role: .assistant, body: "", status: .inProgress))
        let next = try XCTUnwrap(discussion.messages.last)
        try reopened.upsert(discussion)
        try reopened.checkpointReply(discussionID: discussion.id, messageID: next.id, body: "一半")
        discussion.messages[discussion.messages.count - 1].body = "完整回答"
        discussion.messages[discussion.messages.count - 1].status = .completed
        try reopened.upsert(discussion)
        XCTAssertFalse(FileManager.default.fileExists(atPath: checkpointURL.path))
        XCTAssertEqual(try LibraryStore(rootURL: fixture.root).discussions.first?.messages.last?.body, "完整回答")
    }

    @MainActor
    func testExportBundleCarriesImagesAndPDFsWithRelativeLinks() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let store = try LibraryStore(rootURL: fixture.root)
        let book = try await store.importPDF(from: fixture.pdf, title: "统计学习: 第二版", pageCount: 3)
        let image = try store.saveImage(Data([137, 80, 78, 71]), for: book)
        let anchor = SourceAnchor(documentID: book.id, pageIndex: 1, rects: [PageRect(x: 1, y: 2, width: 3, height: 4)],
                                  selectedText: "偏差与方差", imageRelativePath: image)
        try store.upsert(Note(documentID: book.id, title: "图解", body: "看图", anchors: [anchor]))
        let folder = fixture.directory.appendingPathComponent("导出", isDirectory: true)
        let markdownURL = try store.exportBundle(for: book, to: folder, includePDF: true, annotatedPDF: Data("annotated".utf8))

        let markdown = try String(contentsOf: markdownURL, encoding: .utf8)
        let imageName = (image as NSString).lastPathComponent
        XCTAssertEqual(markdownURL.lastPathComponent, "统计学习- 第二版-读书笔记.md")
        XCTAssertTrue(markdown.contains("](images/\(imageName))"))
        XCTAssertTrue(markdown.contains("-%E6%89%B9%E6%B3%A8.pdf#page=2"), "links the annotated copy, percent-encoded")
        XCTAssertFalse(markdown.contains("file://"), "nothing points back into the library")
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("images/\(imageName)")), Data([137, 80, 78, 71]))
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("统计学习- 第二版.pdf")), try Data(contentsOf: fixture.pdf))
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("统计学习- 第二版-批注.pdf")), Data("annotated".utf8))
        XCTAssertThrowsError(try store.exportBundle(for: book, to: folder, includePDF: false, annotatedPDF: nil),
                             "an existing folder is not overwritten without explicit replacement")
        XCTAssertEqual(try String(contentsOf: markdownURL, encoding: .utf8), markdown)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path).filter { $0.hasPrefix(".inkread-export") }
        XCTAssertTrue(leftovers.isEmpty)
    }

    @MainActor
    func testExportBundleBuildFailurePreservesPreviousFolder() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let store = try LibraryStore(rootURL: fixture.root)
        let book = try await store.importPDF(from: fixture.pdf, title: "导出失败", pageCount: 3)
        let folder = fixture.directory.appendingPathComponent("previous-export", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let sentinel = folder.appendingPathComponent("keep.txt")
        let previous = Data("previous complete export".utf8)
        try previous.write(to: sentinel)
        try FileManager.default.removeItem(at: store.pdfURL(for: book))

        XCTAssertThrowsError(try store.exportBundle(for: book, to: folder, includePDF: true,
                                                   annotatedPDF: Data("annotated".utf8), replaceExisting: true))
        XCTAssertEqual(try Data(contentsOf: sentinel), previous)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["keep.txt"])
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path)
            .filter { $0.hasPrefix(".inkread-export") }
        XCTAssertTrue(leftovers.isEmpty, "failed preparation must not leave staging or move the previous folder")
    }

    @MainActor
    func testExportBundleMissingImageFailsWithoutPublishingOrReplacingAndCanRetry() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let store = try LibraryStore(rootURL: fixture.root)
        let book = try await store.importPDF(from: fixture.pdf, title: "图片完整性", pageCount: 3)
        let png = Data([137, 80, 78, 71])
        let imagePath = try store.saveImage(png, for: book)
        let imageURL = store.assetURL(relativePath: imagePath)
        let anchor = SourceAnchor(documentID: book.id, pageIndex: 2, imageRelativePath: imagePath)
        try store.upsert(Note(documentID: book.id, title: "带图笔记", body: "导出必须带上这张截图", anchors: [anchor]))
        let previous = fixture.directory.appendingPathComponent("previous-export", isDirectory: true)
        let markdown = try store.exportBundle(for: book, to: previous, includePDF: true, annotatedPDF: nil)
        let exportedImage = previous.appendingPathComponent("images").appendingPathComponent(imageURL.lastPathComponent)
        let previousMarkdown = try Data(contentsOf: markdown)
        let sentinel = previous.appendingPathComponent("keep.txt")
        let sentinelBytes = Data("previous complete package".utf8)
        try sentinelBytes.write(to: sentinel)
        try FileManager.default.removeItem(at: imageURL)

        let fresh = fixture.directory.appendingPathComponent("new-export", isDirectory: true)
        XCTAssertThrowsError(try store.exportBundle(for: book, to: fresh, includePDF: true, annotatedPDF: nil))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fresh.path), "a missing image must not publish an incomplete package")
        XCTAssertThrowsError(try store.exportBundle(for: book, to: previous, includePDF: true,
                                                   annotatedPDF: nil, replaceExisting: true))
        XCTAssertEqual(try Data(contentsOf: markdown), previousMarkdown)
        XCTAssertEqual(try Data(contentsOf: exportedImage), png)
        XCTAssertEqual(try Data(contentsOf: sentinel), sentinelBytes)
        var leftovers = try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path)
            .filter { $0.hasPrefix(".inkread-export") }
        XCTAssertTrue(leftovers.isEmpty, "both failed exports must clean their staging and preserve the previous package")

        try png.write(to: imageURL)
        let retried = try store.exportBundle(for: book, to: previous, includePDF: true,
                                             annotatedPDF: nil, replaceExisting: true)
        XCTAssertEqual(retried, markdown)
        XCTAssertTrue(try String(contentsOf: retried, encoding: .utf8).contains("images/" + imageURL.lastPathComponent))
        XCTAssertEqual(try Data(contentsOf: exportedImage), png)
        XCTAssertFalse(FileManager.default.fileExists(atPath: sentinel.path), "restoring the image allows a complete replacement")
        leftovers = try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path)
            .filter { $0.hasPrefix(".inkread-export") }
        XCTAssertTrue(leftovers.isEmpty)
    }

    @MainActor
    func testExportBundleReplacesPreviousFolderAfterPreparingTheNewPackage() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let store = try LibraryStore(rootURL: fixture.root)
        let book = try await store.importPDF(from: fixture.pdf, title: "完整替换", pageCount: 3)
        try store.upsert(Note(documentID: book.id, title: "新笔记", body: "完整的新导出内容"))
        let folder = fixture.directory.appendingPathComponent("previous-export", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let sentinel = folder.appendingPathComponent("old.txt")
        try Data("old export".utf8).write(to: sentinel)

        let markdown = try store.exportBundle(for: book, to: folder, includePDF: true,
                                              annotatedPDF: Data("annotated".utf8), replaceExisting: true)
        XCTAssertTrue(try String(contentsOf: markdown, encoding: .utf8).contains("完整的新导出内容"))
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("完整替换.pdf")), try Data(contentsOf: fixture.pdf))
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("完整替换-批注.pdf")), Data("annotated".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sentinel.path))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path)
            .filter { $0.hasPrefix(".inkread-export") }
        XCTAssertTrue(leftovers.isEmpty, "successful replacement retires its staging and backup")
    }

    @MainActor
    func testExportBundleInstallationFailureRestoresPreviousFolder() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let folder = fixture.directory.appendingPathComponent("previous-export", isDirectory: true)
        let staging = fixture.directory.appendingPathComponent(".inkread-export-ready", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let previous = Data("keep the old package".utf8)
        try previous.write(to: folder.appendingPathComponent("keep.txt"))
        try Data("new package".utf8).write(to: staging.appendingPathComponent("new.txt"))
        let manager = RejectExportInstallation(staging: staging, destination: folder)

        XCTAssertThrowsError(try LibraryStore.installExportBundle(from: staging, to: folder,
                                                                 replaceExisting: true, fileManager: manager))
        XCTAssertTrue(manager.rejectedAfterBackup, "exercise rollback after the old folder was actually moved aside")
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("keep.txt")), previous)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: folder.path), ["keep.txt"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: staging.path))
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: fixture.directory.path)
            .filter { $0.hasPrefix(".inkread-export") }
        XCTAssertTrue(leftovers.isEmpty, "installation failure restores the old folder and removes staging")
    }

    @MainActor
    func testIdenticalContentsAreDeduplicatedAcrossPathsAndRestarts() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let store = try LibraryStore(rootURL: fixture.root)
        let first = try await store.importPDF(from: fixture.pdf, title: "首次导入", pageCount: 5)
        let copiedSource = fixture.directory.appendingPathComponent("renamed.pdf")
        try FileManager.default.copyItem(at: fixture.pdf, to: copiedSource)
        let reopened = try LibraryStore(rootURL: fixture.root)
        let second = try await reopened.importPDF(from: copiedSource, title: "另一个名字", pageCount: 5)
        XCTAssertEqual(first.id, second.id)
        XCTAssertEqual(reopened.books.count, 1)
        XCTAssertEqual(reopened.books.first?.title, "首次导入")
    }

    @MainActor
    func testExportIncludesOriginalReferenceLinkedNoteAndBothConversationRoles() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let store = try LibraryStore(rootURL: fixture.root)
        let book = try await store.importPDF(from: fixture.pdf, title: "统计学习", pageCount: 3)
        let anchor = SourceAnchor(documentID: book.id, pageIndex: 1, selectedText: "风险的偏差与方差")
        let discussion = Discussion(documentID: book.id, title: "误差分解", anchor: anchor,
                                    messages: [ChatMessage(role: .user, body: "如何理解？"),
                                               ChatMessage(role: .assistant, body: "分别考察偏差、方差和噪声。")])
        try store.upsert(discussion)
        try store.upsert(Note(documentID: book.id, discussionID: discussion.id, title: "复习卡片",
                              body: "模型复杂度影响偏差与方差。", anchors: [anchor]))
        let exportedURL = fixture.directory.appendingPathComponent("reading.md")
        try store.exportMarkdown(for: book, to: exportedURL)
        let markdown = try String(contentsOf: exportedURL, encoding: .utf8)
        XCTAssertTrue(markdown.contains("# 统计学习"))
        XCTAssertTrue(markdown.contains("复习卡片"))
        XCTAssertTrue(markdown.contains(discussion.id.uuidString))
        XCTAssertTrue(markdown.contains("#page=2"))
        XCTAssertTrue(markdown.contains("> 风险的偏差与方差"))
        XCTAssertTrue(markdown.contains("**我**"))
        XCTAssertTrue(markdown.contains("**Codex**"))
        XCTAssertTrue(markdown.contains("分别考察偏差、方差和噪声。"))
    }

    @MainActor
    func testCorruptManifestIsReportedAndNeverOverwritten() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        try FileManager.default.createDirectory(at: fixture.root, withIntermediateDirectories: true)
        let manifestURL = fixture.root.appendingPathComponent("manifest.json")
        let damaged = Data("{broken-library".utf8)
        try damaged.write(to: manifestURL)
        XCTAssertThrowsError(try LibraryStore(rootURL: fixture.root))
        XCTAssertEqual(try Data(contentsOf: manifestURL), damaged)
    }

    @MainActor
    func testFailedCommitDoesNotPublishUnsavedNote() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let store = try LibraryStore(rootURL: fixture.root)
        let book = try await store.importPDF(from: fixture.pdf, title: "持久化测试", pageCount: 1)
        let manifestURL = fixture.root.appendingPathComponent("manifest.json")
        try FileManager.default.removeItem(at: manifestURL)
        // A directory at the destination forces an atomic-write failure without
        // depending on POSIX permissions (which differ for privileged test runners).
        try FileManager.default.createDirectory(at: manifestURL, withIntermediateDirectories: false)
        XCTAssertThrowsError(try store.upsert(Note(documentID: book.id, body: "不能假装已保存")))
        XCTAssertTrue(store.notes.isEmpty)
        XCTAssertEqual(store.books.count, 1)
    }

    @MainActor
    func testInvalidForeignKeysAndEscapingAssetPathDoNotCommit() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let store = try LibraryStore(rootURL: fixture.root)
        let book = try await store.importPDF(from: fixture.pdf, title: "引用测试", pageCount: 1)
        XCTAssertThrowsError(try store.upsert(Note(documentID: book.id, discussionID: UUID())))
        let anchor = SourceAnchor(documentID: book.id, pageIndex: 0, imageRelativePath: "../../private.png")
        XCTAssertThrowsError(try store.upsert(Discussion(documentID: book.id, anchor: anchor)))
        XCTAssertTrue(store.notes.isEmpty)
        XCTAssertTrue(store.discussions.isEmpty)
        XCTAssertTrue(store.assetURL(relativePath: "../../private.png").path.hasPrefix(fixture.root.path + "/"))
    }

    @MainActor
    func testRestartMarksUnfinishedResponsesInterruptedAndPreservesPartialText() async throws {
        let fixture = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let store = try LibraryStore(rootURL: fixture.root)
        let book = try await store.importPDF(from: fixture.pdf, title: "恢复测试", pageCount: 1)
        let discussion = Discussion(documentID: book.id, messages: [
            ChatMessage(role: .user, body: "解释这段内容"),
            ChatMessage(role: .assistant, body: "已经生成的片段", status: .inProgress),
            ChatMessage(role: .assistant, body: "", status: .inProgress)
        ])
        try store.upsert(discussion)

        let reopened = try LibraryStore(rootURL: fixture.root)
        let recovered = try XCTUnwrap(reopened.discussions.first)
        XCTAssertEqual(recovered.messages[0].status, .completed)
        XCTAssertEqual(recovered.messages[1].status, .interrupted)
        XCTAssertEqual(recovered.messages[1].body, "已经生成的片段")
        XCTAssertEqual(recovered.messages[2].status, .interrupted)
        XCTAssertFalse(recovered.messages[2].body.isEmpty)
        let reopenedAgain = try LibraryStore(rootURL: fixture.root)
        XCTAssertEqual(reopenedAgain.discussions.first?.messages[1].body, "已经生成的片段")
        XCTAssertEqual(reopenedAgain.discussions.first?.messages[1].status, .interrupted)
    }
}
