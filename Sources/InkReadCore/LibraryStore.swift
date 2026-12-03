import CryptoKit
import Foundation
import Observation

public enum LibraryStoreError: LocalizedError {
    case unsupportedSchema(Int)
    case invalidLibrary(String)
    case missingBook(UUID)
    case invalidPDF
    case unsafeAssetPath

    public var errorDescription: String? {
        switch self {
        case .unsupportedSchema(let version): return "知识库格式版本 \(version) 暂不受支持。原有文件未被修改。"
        case .invalidLibrary(let detail): return "知识库数据异常：\(detail)。原有文件未被修改。"
        case .missingBook: return "找不到对应的 PDF 知识库。"
        case .invalidPDF: return "所选文件不是可导入的 PDF，或 PDF 没有可阅读的页面。"
        case .unsafeAssetPath: return "知识库附件路径无效。"
        }
    }
}

/// The manifest is the sole metadata authority. Every commit is an atomic file
/// replacement, and published state changes only after that replacement succeeds.
/// Each book has an isolated directory for the PDF, rendered selections and context.
@MainActor
@Observable
public final class LibraryStore {
    public private(set) var books: [Book]
    public private(set) var discussions: [Discussion]
    public private(set) var notes: [Note]
    public private(set) var annotations: [ReadingAnnotation]
    public private(set) var questions: [ReadingQuestion]
    public private(set) var terms: [GlossaryEntry]
    public private(set) var workspaces: [BookWorkspace]
    public let rootURL: URL

    private struct Manifest: Codable {
        var schemaVersion: Int = 2
        var books: [Book] = []
        var discussions: [Discussion] = []
        var notes: [Note] = []
        var annotations: [ReadingAnnotation] = []
        var questions: [ReadingQuestion] = []
        var terms: [GlossaryEntry] = []
        var workspaces: [BookWorkspace] = []
        /// UUID string -> SHA256 of the original imported PDF.
        var fingerprints: [String: String] = [:]

        enum CodingKeys: String, CodingKey {
            case schemaVersion, books, discussions, notes, fingerprints
            case annotations, questions, terms, workspaces
        }

        init() {}

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            schemaVersion = try values.decode(Int.self, forKey: .schemaVersion)
            guard (1...2).contains(schemaVersion) else { throw LibraryStoreError.unsupportedSchema(schemaVersion) }
            books = try values.decode([Book].self, forKey: .books)
            discussions = try values.decode([Discussion].self, forKey: .discussions)
            notes = try values.decode([Note].self, forKey: .notes)
            fingerprints = try values.decode([String: String].self, forKey: .fingerprints)
            annotations = try values.decodeIfPresent([ReadingAnnotation].self, forKey: .annotations) ?? []
            questions = try values.decodeIfPresent([ReadingQuestion].self, forKey: .questions) ?? []
            terms = try values.decodeIfPresent([GlossaryEntry].self, forKey: .terms) ?? []
            workspaces = try values.decodeIfPresent([BookWorkspace].self, forKey: .workspaces) ?? []
        }
    }

    @ObservationIgnored private var manifest: Manifest
    @ObservationIgnored private var legacyManifestData: Data?
    @ObservationIgnored private let fileManager = FileManager.default
    /// Image paths already resolved inside the library; a commit checks only new ones.
    @ObservationIgnored private var checkedAssetPaths = Set<String>()
    /// The streaming reply whose partial text lives in `reply-checkpoint.json`.
    @ObservationIgnored private var replyCheckpoint: ReplyCheckpoint?
    private var manifestURL: URL { rootURL.appendingPathComponent("manifest.json") }
    private var replyCheckpointURL: URL { rootURL.appendingPathComponent("reply-checkpoint.json") }

    private struct ReplyCheckpoint: Codable, Equatable {
        var discussionID: UUID
        var messageID: UUID
        var body: String
    }

    private static let manifestEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        // Sorted keys keep the file deterministic; no indentation, which only
        // added size and encoding time to every save of a large library.
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    public init(rootURL: URL? = nil) throws {
        let base = try rootURL ?? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true
        ).appendingPathComponent("InkRead", isDirectory: true)
        self.rootURL = base.standardizedFileURL

        let manifestURL = self.rootURL.appendingPathComponent("manifest.json")
        let loaded: Manifest
        var originalData: Data?
        if FileManager.default.fileExists(atPath: manifestURL.path) {
            do {
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .iso8601
                let bytes = try Data(contentsOf: manifestURL)
                loaded = try decoder.decode(Manifest.self, from: bytes)
                if loaded.schemaVersion == 1 { originalData = bytes }
            } catch let error as LibraryStoreError {
                throw error
            } catch {
                throw LibraryStoreError.invalidLibrary("manifest.json 无法读取（\(error.localizedDescription)）")
            }
            try Self.validate(loaded)
        } else {
            // Never silently reconstruct an empty library over existing book data.
            let booksURL = self.rootURL.appendingPathComponent("books", isDirectory: true)
            if FileManager.default.fileExists(atPath: booksURL.path),
               !(try FileManager.default.contentsOfDirectory(atPath: booksURL.path)).isEmpty {
                throw LibraryStoreError.invalidLibrary("发现书籍目录，但缺少 manifest.json")
            }
            loaded = Manifest()
        }
        manifest = loaded
        legacyManifestData = originalData
        books = loaded.books
        discussions = loaded.discussions
        notes = loaded.notes
        annotations = loaded.annotations
        questions = loaded.questions
        terms = loaded.terms
        workspaces = loaded.workspaces
        try validateAssetPaths(in: loaded)
        try FileManager.default.createDirectory(at: self.rootURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: self.rootURL.appendingPathComponent("books", isDirectory: true),
            withIntermediateDirectories: true
        )
        // A process restart cannot have a live response task. Preserve checkpointed
        // text but make unfinished messages visibly resumable rather than leaving
        // a permanent spinner. Persist the recovery once, atomically.
        var recovered = loaded
        var didRecover = false
        // A streaming reply checkpoints beside the manifest. Fold a leftover
        // checkpoint into its still-unfinished message before marking it interrupted.
        let checkpointURL = self.rootURL.appendingPathComponent("reply-checkpoint.json")
        if let data = try? Data(contentsOf: checkpointURL),
           let checkpoint = try? JSONDecoder().decode(ReplyCheckpoint.self, from: data),
           let discussionIndex = recovered.discussions.firstIndex(where: { $0.id == checkpoint.discussionID }),
           let messageIndex = recovered.discussions[discussionIndex].messages.firstIndex(where: { $0.id == checkpoint.messageID }),
           recovered.discussions[discussionIndex].messages[messageIndex].status == .inProgress,
           checkpoint.body.count >= recovered.discussions[discussionIndex].messages[messageIndex].body.count {
            recovered.discussions[discussionIndex].messages[messageIndex].body = checkpoint.body
        }
        for discussionIndex in recovered.discussions.indices {
            for messageIndex in recovered.discussions[discussionIndex].messages.indices {
                guard recovered.discussions[discussionIndex].messages[messageIndex].status == .inProgress else { continue }
                recovered.discussions[discussionIndex].messages[messageIndex].status = .interrupted
                if recovered.discussions[discussionIndex].messages[messageIndex].body.isEmpty {
                    recovered.discussions[discussionIndex].messages[messageIndex].body = "上次生成因应用关闭而中断。"
                }
                didRecover = true
            }
        }
        if didRecover { try commit(recovered) }
        try? FileManager.default.removeItem(at: checkpointURL)
    }

    /// Saves a streaming reply's partial text without rewriting the library.
    /// The next manifest commit that finishes this message supersedes it, and
    /// startup folds a leftover checkpoint back into the interrupted message.
    public func checkpointReply(discussionID: UUID, messageID: UUID, body: String) throws {
        let checkpoint = ReplyCheckpoint(discussionID: discussionID, messageID: messageID, body: body)
        try JSONEncoder().encode(checkpoint).write(to: replyCheckpointURL, options: .atomic)
        replyCheckpoint = checkpoint
    }

    /// Hashing and copying a large PDF run off the main thread; only the
    /// duplicate check and the manifest commit touch published state.
    @discardableResult
    public func importPDF(from sourceURL: URL, title: String, pageCount: Int) async throws -> Book {
        guard pageCount > 0 else { throw LibraryStoreError.invalidPDF }
        let digest = try await Task.detached(priority: .userInitiated) { try Self.pdfFingerprint(at: sourceURL) }.value
        if let existing = try existingBook(fingerprint: digest) { return existing }

        let trimmedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let book = Book(title: trimmedTitle.isEmpty ? sourceURL.deletingPathExtension().lastPathComponent : trimmedTitle,
                        pageCount: pageCount)
        let directory = bookDirectory(for: book.id)
        let assets = directory.appendingPathComponent("assets", isDirectory: true)
        let destination = pdfURL(for: book)
        do {
            try await Task.detached(priority: .userInitiated) {
                try FileManager.default.createDirectory(at: assets, withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: sourceURL, to: destination)
                guard try Self.pdfFingerprint(at: destination) == digest else {
                    throw LibraryStoreError.invalidLibrary("导入过程中原 PDF 发生变化，请重新导入")
                }
            }.value
            // The same contents may have been imported while this copy ran.
            if let existing = try existingBook(fingerprint: digest) {
                try? fileManager.removeItem(at: directory)
                return existing
            }

            var next = manifest
            next.books.append(book)
            next.fingerprints[book.id.uuidString] = digest
            try commit(next)
        } catch {
            // This directory belongs to the new UUID and cannot contain existing data.
            try? fileManager.removeItem(at: directory)
            throw error
        }
        return book
    }

    private func existingBook(fingerprint digest: String) throws -> Book? {
        guard let existing = books.first(where: { manifest.fingerprints[$0.id.uuidString] == digest }) else { return nil }
        guard fileManager.fileExists(atPath: pdfURL(for: existing).path) else {
            throw LibraryStoreError.invalidLibrary("已导入书籍的原始 PDF 丢失，请恢复文件后重试")
        }
        return existing
    }

    public func pdfURL(for book: Book) -> URL {
        bookDirectory(for: book.id).appendingPathComponent("source.pdf")
    }

    /// Codex's working directory is the entire per-book directory, so source.pdf
    /// and assets are available beside context files the app chooses to generate.
    public func workspaceURL(for book: Book) -> URL {
        bookDirectory(for: book.id)
    }

    @discardableResult
    public func saveImage(_ data: Data, for book: Book) throws -> String {
        guard books.contains(where: { $0.id == book.id }) else { throw LibraryStoreError.missingBook(book.id) }
        let relativePath = "books/\(book.id.uuidString)/assets/\(UUID().uuidString).png"
        let url = try checkedAssetURL(relativePath: relativePath)
        try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        return relativePath
    }

    public func assetURL(relativePath: String) -> URL {
        // The nonthrowing lookup never resolves an untrusted path outside the library.
        (try? checkedAssetURL(relativePath: relativePath))
            ?? rootURL.appendingPathComponent("__invalid_asset__")
    }

    public func upsert(_ discussion: Discussion) throws {
        var next = manifest
        if let index = next.discussions.firstIndex(where: { $0.id == discussion.id }) {
            next.discussions[index] = discussion
        } else {
            next.discussions.append(discussion)
        }
        // New snapshots must point to real source items. Once submitted, an
        // unchanged historical snapshot may outlive deletion of its source note.
        let previous = manifest.discussions.first(where: { $0.id == discussion.id })
        for message in discussion.messages {
            let oldContext = previous?.messages.first(where: { $0.id == message.id })?.contextItems ?? []
            for item in message.contextItems ?? [] where !oldContext.contains(item) {
                if let id = item.noteID, !next.notes.contains(where: { $0.id == id }) {
                    throw LibraryStoreError.invalidLibrary("新消息上下文引用的笔记不存在")
                }
                if let id = item.discussionID, !next.discussions.contains(where: { $0.id == id }) {
                    throw LibraryStoreError.invalidLibrary("新消息上下文引用的讨论不存在")
                }
            }
        }
        try commit(next)
    }

    public func upsert(_ note: Note) throws {
        var next = manifest
        if let index = next.notes.firstIndex(where: { $0.id == note.id }) {
            next.notes[index] = note
        } else {
            next.notes.append(note)
        }
        try commit(next)
    }

    public func upsert(_ annotation: ReadingAnnotation) throws {
        var next = manifest
        if let index = next.annotations.firstIndex(where: { $0.id == annotation.id }) {
            next.annotations[index] = annotation
        } else { next.annotations.append(annotation) }
        try commit(next)
    }

    public func upsert(_ question: ReadingQuestion) throws {
        var next = manifest
        if let index = next.questions.firstIndex(where: { $0.id == question.id }) {
            next.questions[index] = question
        } else { next.questions.append(question) }
        try commit(next)
    }

    public func upsert(_ term: GlossaryEntry) throws {
        var next = manifest
        if let index = next.terms.firstIndex(where: { $0.id == term.id }) {
            next.terms[index] = term
        } else { next.terms.append(term) }
        try commit(next)
    }

    public func upsert(_ workspace: BookWorkspace) throws {
        var next = manifest
        if let index = next.workspaces.firstIndex(where: { $0.documentID == workspace.documentID }) {
            next.workspaces[index] = workspace
        } else { next.workspaces.append(workspace) }
        try commit(next)
    }

    public func workspace(for bookID: UUID) -> BookWorkspace {
        workspaces.first(where: { $0.documentID == bookID }) ?? BookWorkspace(documentID: bookID)
    }

    public func updateBook(_ book: Book) throws {
        guard let index = manifest.books.firstIndex(where: { $0.id == book.id }) else {
            throw LibraryStoreError.missingBook(book.id)
        }
        var next = manifest
        next.books[index] = book
        try commit(next)
    }

    public func deleteNote(id: UUID) throws {
        guard manifest.notes.contains(where: { $0.id == id }) else { return }
        var next = manifest
        next.notes.removeAll { $0.id == id }
        // Keep selected content usable after its source note is deleted, while
        // removing the live pointer. Submitted message snapshots stay untouched.
        for workspaceIndex in next.workspaces.indices {
            for itemIndex in next.workspaces[workspaceIndex].contextItems.indices
                where next.workspaces[workspaceIndex].contextItems[itemIndex].noteID == id {
                next.workspaces[workspaceIndex].contextItems[itemIndex].noteID = nil
            }
        }
        try commit(next)
    }

    public func deleteAnnotation(id: UUID) throws {
        guard manifest.annotations.contains(where: { $0.id == id }) else { return }
        var next = manifest
        next.annotations.removeAll { $0.id == id }
        try commit(next)
    }

    public func deleteQuestion(id: UUID) throws {
        guard manifest.questions.contains(where: { $0.id == id }) else { return }
        var next = manifest
        next.questions.removeAll { $0.id == id }
        try commit(next)
    }

    public func deleteTerm(id: UUID) throws {
        guard manifest.terms.contains(where: { $0.id == id }) else { return }
        var next = manifest
        next.terms.removeAll { $0.id == id }
        try commit(next)
    }

    /// Where exported Markdown points for a PDF page and for a selection image.
    private struct ExportLinks {
        var pdf: (Book, Int?) -> String?
        var image: (String) -> String?
    }

    /// A single Markdown file whose links point into this Mac's library.
    public func exportMarkdown(for book: Book, to url: URL) throws {
        let links = ExportLinks(
            pdf: { [unowned self] target, page in
                self.pdfURL(for: target).absoluteString + (page.map { "#page=\($0 + 1)" } ?? "") },
            image: { [unowned self] path in self.assetURL(relativePath: path).absoluteString })
        try Data(markdownExport(for: book, links: links).utf8).write(to: url, options: .atomic)
    }

    /// A folder that travels: Markdown with relative links, every image it
    /// shows, and optionally the original PDF and an annotated copy. It is
    /// assembled beside the destination and moved into place only when complete.
    /// Replacement is opt-in and preserves the previous folder if installation fails.
    @discardableResult
    public func exportBundle(for book: Book, to folder: URL, includePDF: Bool, annotatedPDF: Data?,
                             replaceExisting: Bool = false) throws -> URL {
        guard let current = books.first(where: { $0.id == book.id }) else { throw LibraryStoreError.missingBook(book.id) }
        guard replaceExisting || !fileManager.fileExists(atPath: folder.path) else {
            throw LibraryStoreError.invalidLibrary("导出位置已有同名文件夹")
        }
        let base = Self.exportFileName(current.title)
        let pdfName = includePDF ? base + ".pdf" : nil
        let annotatedName = annotatedPDF == nil ? nil : base + "-批注.pdf"
        let linkedPDF = (annotatedName ?? pdfName)?.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)
        var images: [String] = []
        var seen = Set<String>()
        let links = ExportLinks(
            pdf: { target, page in
                guard target.id == current.id, let linkedPDF else { return nil }
                return linkedPDF + (page.map { "#page=\($0 + 1)" } ?? "")
            },
            image: { path in
                if seen.insert(path).inserted { images.append(path) }
                return "images/" + (path as NSString).lastPathComponent
            })
        let text = try markdownExport(for: current, links: links)
        let staging = folder.deletingLastPathComponent()
            .appendingPathComponent(".inkread-export-\(UUID().uuidString)", isDirectory: true)
        let markdownName = base + "-读书笔记.md"
        do {
            let imagesURL = staging.appendingPathComponent("images", isDirectory: true)
            try fileManager.createDirectory(at: imagesURL, withIntermediateDirectories: true)
            for path in images {
                let source = try checkedAssetURL(relativePath: path)
                guard fileManager.fileExists(atPath: source.path) else { continue }
                try fileManager.copyItem(at: source, to: imagesURL.appendingPathComponent((path as NSString).lastPathComponent))
            }
            try Data(text.utf8).write(to: staging.appendingPathComponent(markdownName), options: .atomic)
            if let pdfName { try fileManager.copyItem(at: pdfURL(for: current), to: staging.appendingPathComponent(pdfName)) }
            if let annotatedName, let annotatedPDF {
                try annotatedPDF.write(to: staging.appendingPathComponent(annotatedName), options: .atomic)
            }
            try Self.installExportBundle(from: staging, to: folder, replaceExisting: replaceExisting, fileManager: fileManager)
        } catch {
            try? fileManager.removeItem(at: staging)
            throw error
        }
        return folder.appendingPathComponent(markdownName)
    }

    /// Commit a prepared package using same-directory moves. Keep the old folder
    /// recoverable until installation succeeds, and never delete it after a failed rollback.
    static func installExportBundle(from staging: URL, to folder: URL, replaceExisting: Bool,
                                    fileManager: FileManager = .default) throws {
        defer { try? fileManager.removeItem(at: staging) }
        guard fileManager.fileExists(atPath: folder.path) else {
            try fileManager.moveItem(at: staging, to: folder)
            return
        }
        guard replaceExisting else { throw LibraryStoreError.invalidLibrary("导出位置已有同名文件夹") }
        let backup = folder.deletingLastPathComponent()
            .appendingPathComponent(".inkread-export-backup-\(UUID().uuidString)", isDirectory: true)
        try fileManager.moveItem(at: folder, to: backup)
        do {
            try fileManager.moveItem(at: staging, to: folder)
        } catch {
            let installationError = error
            do {
                try fileManager.moveItem(at: backup, to: folder)
            } catch {
                throw CocoaError(.fileWriteUnknown, userInfo: [
                    NSLocalizedDescriptionKey: "导出替换失败，旧文件夹未能自动恢复，已保留在“\(backup.path)”。恢复失败：\(error.localizedDescription)",
                    NSUnderlyingErrorKey: installationError,
                    NSFilePathErrorKey: backup.path
                ])
            }
            throw installationError
        }
        // The new package is committed. A backup cleanup failure must not report
        // a failed export after the destination has already been replaced.
        try? fileManager.removeItem(at: backup)
    }

    /// A book title as a file name: no path separators, colons or newlines.
    public static func exportFileName(_ title: String) -> String {
        let cleaned = title.components(separatedBy: CharacterSet(charactersIn: "/\\:").union(.newlines))
            .joined(separator: "-").trimmingCharacters(in: .whitespacesAndNewlines)
        let name = String(cleaned.prefix(80))
        return name.isEmpty || name.hasPrefix(".") ? "墨读笔记" : name
    }

    private func markdownExport(for book: Book, links: ExportLinks) throws -> String {
        guard let currentBook = books.first(where: { $0.id == book.id }) else {
            throw LibraryStoreError.missingBook(book.id)
        }
        let dateFormatter = ISO8601DateFormatter()
        let bookNotes = notes.filter { $0.documentID == book.id }.sorted { $0.createdAt < $1.createdAt }
        let bookDiscussions = discussions.filter { $0.documentID == book.id }.sorted { $0.createdAt < $1.createdAt }
        let pdfLine: String = links.pdf(currentBook, nil).map { "- [PDF 原文](\($0))" } ?? "- PDF 原文未随导出附带"
        var lines: [String] = ["# \(Self.heading(currentBook.title))", "",
                     "- 标签：\(currentBook.tags.joined(separator: "、"))",
                     "- 导入时间：\(dateFormatter.string(from: currentBook.importedAt))",
                     pdfLine, "",
                     "## 阅读笔记", ""]
        for note in bookNotes {
            lines += ["### \(Self.heading(note.title))", "", note.body, ""]
            if let discussionID = note.discussionID {
                lines += ["关联讨论：\(discussionID.uuidString)", ""]
            }
            for anchor in note.anchors { lines += markdown(for: anchor, links: links) }
        }
        if bookNotes.isEmpty { lines += ["暂无笔记。", ""] }
        lines += ["## 阅读批注", ""]
        let bookAnnotations = annotations.filter { $0.documentID == book.id }.sorted { $0.createdAt < $1.createdAt }
        for annotation in bookAnnotations {
            lines += ["### \(annotation.style.title) · \(annotation.color.title)", "", annotation.body, ""]
            lines += markdown(for: annotation.anchor, links: links)
        }
        if bookAnnotations.isEmpty { lines += ["暂无批注。", ""] }
        lines += ["## 阅读疑问", ""]
        let bookQuestions = questions.filter { $0.documentID == book.id }.sorted { $0.createdAt < $1.createdAt }
        for question in bookQuestions {
            lines += ["### [\(question.status.title)] \(Self.heading(question.title))", "", question.detail, ""]
            if let discussionID = question.discussionID { lines += ["关联讨论：\(discussionID.uuidString)", ""] }
            if let anchor = question.anchor { lines += markdown(for: anchor, links: links) }
        }
        if bookQuestions.isEmpty { lines += ["暂无疑问。", ""] }
        lines += ["## 术语表", ""]
        let bookTerms = terms.filter { $0.documentID == book.id }.sorted { $0.term.localizedStandardCompare($1.term) == .orderedAscending }
        for term in bookTerms {
            lines += ["### \(Self.heading(term.term))", "", term.meaning, ""]
            if !term.scope.isEmpty { lines += ["适用范围：\(term.scope)", ""] }
            for anchor in term.anchors { lines += markdown(for: anchor, links: links) }
        }
        if bookTerms.isEmpty { lines += ["暂无术语。", ""] }
        lines += ["## 讨论记录", ""]
        for discussion in bookDiscussions {
            lines += ["### \(Self.heading(discussion.title))", "", "讨论 ID：\(discussion.id.uuidString)", ""]
            if let anchor = discussion.anchor { lines += markdown(for: anchor, links: links) }
            for message in discussion.messages {
                let role = message.role == .user ? "我" : "Codex"
                let state = message.status == .completed ? "" : "（\(message.status.rawValue)）"
                lines += ["**\(role)\(state)**", "", message.body, ""]
                if message.role == .user, let context = message.contextItems, !context.isEmpty {
                    lines += ["本次提问附带的上下文快照：", ""]
                    for item in context {
                        lines += ["#### \(Self.heading(item.title))", "", item.body, ""]
                        if let noteID = item.noteID { lines += ["来源笔记 ID：\(noteID.uuidString)", ""] }
                        if let discussionID = item.discussionID { lines += ["来源讨论 ID：\(discussionID.uuidString)", ""] }
                        for anchor in item.anchors { lines += markdown(for: anchor, links: links) }
                    }
                }
            }
        }
        if bookDiscussions.isEmpty { lines += ["暂无讨论。", ""] }
        return lines.joined(separator: "\n")
    }

    private func markdown(for anchor: SourceAnchor, links: ExportLinks) -> [String] {
        guard let book = books.first(where: { $0.id == anchor.documentID }) else { return [] }
        let label = anchor.pageLabel ?? String(anchor.pageIndex + 1)
        let source = "\(Self.heading(book.title)) · 第 \(label) 页"
        let sourceLine: String = links.pdf(book, anchor.pageIndex).map { "来源：[\(source)](\($0))" } ?? "来源：\(source)"
        var lines: [String] = [sourceLine, ""]
        if let text = anchor.selectedText, !text.isEmpty {
            lines += text.components(separatedBy: .newlines).map { "> \($0)" }
            lines.append("")
        }
        if let path = anchor.imageRelativePath, let image = links.image(path) {
            lines += ["![PDF 选区](\(image))", ""]
        }
        return lines
    }

    private func bookDirectory(for id: UUID) -> URL {
        rootURL.appendingPathComponent("books", isDirectory: true)
            .appendingPathComponent(id.uuidString, isDirectory: true)
    }

    private func checkedAssetURL(relativePath: String) throws -> URL {
        guard Self.isSafeRelativePath(relativePath) else { throw LibraryStoreError.unsafeAssetPath }
        let base = rootURL.resolvingSymlinksInPath().standardizedFileURL
        let resolved = rootURL.appendingPathComponent(relativePath).resolvingSymlinksInPath().standardizedFileURL
        guard resolved.path.hasPrefix(base.path + "/") else { throw LibraryStoreError.unsafeAssetPath }
        return resolved
    }

    private static func isSafeRelativePath(_ path: String) -> Bool {
        !path.isEmpty && !path.hasPrefix("/") && !path.hasPrefix("~")
            && !path.contains("\0") && !path.contains("\\") && !path.contains(":")
            && !path.split(separator: "/", omittingEmptySubsequences: false)
                .contains(where: { $0.isEmpty || $0 == "." || $0 == ".." })
    }

    private func commit(_ proposed: Manifest) throws {
        var next = proposed
        next.schemaVersion = 2
        try Self.validate(next)
        try validateAssetPaths(in: next)
        let data = try Self.manifestEncoder.encode(next)
        if manifest.schemaVersion == 1 { try preserveLegacyManifest() }
        try data.write(to: manifestURL, options: .atomic)
        manifest = next
        legacyManifestData = nil
        // Notify observers only for collections that changed: a page-turn save
        // must not re-render every view that lists discussions or notes.
        if books != next.books { books = next.books }
        if discussions != next.discussions { discussions = next.discussions }
        if notes != next.notes { notes = next.notes }
        if annotations != next.annotations { annotations = next.annotations }
        if questions != next.questions { questions = next.questions }
        if terms != next.terms { terms = next.terms }
        if workspaces != next.workspaces { workspaces = next.workspaces }
        if let checkpoint = replyCheckpoint,
           next.discussions.first(where: { $0.id == checkpoint.discussionID })?
               .messages.first(where: { $0.id == checkpoint.messageID })?.status != .inProgress {
            replyCheckpoint = nil
            try? fileManager.removeItem(at: replyCheckpointURL)
        }
    }

    private func preserveLegacyManifest() throws {
        let backup = rootURL.appendingPathComponent("manifest-v1-backup.json")
        if fileManager.fileExists(atPath: backup.path) {
            let attributes = try backup.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard attributes.isRegularFile == true, attributes.isSymbolicLink != true else {
                throw LibraryStoreError.invalidLibrary("旧版本备份路径不是普通文件，不能安全迁移")
            }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            guard let previous = try? decoder.decode(Manifest.self, from: Data(contentsOf: backup)),
                  previous.schemaVersion == 1 else {
                throw LibraryStoreError.invalidLibrary("旧版本备份文件无效，不能安全迁移")
            }
            return
        }
        guard let original = legacyManifestData else {
            throw LibraryStoreError.invalidLibrary("缺少旧版本原始数据，不能安全迁移")
        }
        try original.write(to: backup, options: .atomic)
    }

    /// Resolving a path touches the filesystem, so each distinct image path is
    /// resolved once; later commits check only paths they introduce.
    private func validateAssetPaths(in data: Manifest) throws {
        var anchors = data.discussions.compactMap(\.anchor) + data.notes.flatMap(\.anchors)
        anchors += data.annotations.map(\.anchor) + data.questions.compactMap(\.anchor) + data.terms.flatMap(\.anchors)
        anchors += data.workspaces.compactMap(\.pinnedAnchor) + data.workspaces.flatMap { $0.contextItems.flatMap(\.anchors) }
        anchors += data.discussions.flatMap { $0.messages.flatMap { ($0.contextItems ?? []).flatMap(\.anchors) } }
        for anchor in anchors {
            guard let path = anchor.imageRelativePath, !checkedAssetPaths.contains(path) else { continue }
            _ = try checkedAssetURL(relativePath: path)
            checkedAssetPaths.insert(path)
        }
    }

    private static func validate(_ data: Manifest) throws {
        guard (1...2).contains(data.schemaVersion) else { throw LibraryStoreError.unsupportedSchema(data.schemaVersion) }
        let bookIDs = Set(data.books.map(\.id))
        let discussionIDs = Set(data.discussions.map(\.id))
        guard bookIDs.count == data.books.count,
              discussionIDs.count == data.discussions.count,
              Set(data.notes.map(\.id)).count == data.notes.count,
              Set(data.annotations.map(\.id)).count == data.annotations.count,
              Set(data.questions.map(\.id)).count == data.questions.count,
              Set(data.terms.map(\.id)).count == data.terms.count,
              Set(data.workspaces.map(\.documentID)).count == data.workspaces.count else {
            throw LibraryStoreError.invalidLibrary("条目 ID 重复")
        }
        for book in data.books {
            guard book.pageCount > 0, book.currentPage >= 0, book.currentPage < book.pageCount else {
                throw LibraryStoreError.invalidLibrary("书籍页码超出范围")
            }
        }
        // Owner lookups by ID; the checks below run on every commit.
        let pageCounts = Dictionary(uniqueKeysWithValues: data.books.map { ($0.id, $0.pageCount) })
        let noteOwners = Dictionary(uniqueKeysWithValues: data.notes.map { ($0.id, $0.documentID) })
        let discussionOwners = Dictionary(uniqueKeysWithValues: data.discussions.map { ($0.id, $0.documentID) })
        func validateAnchor(_ anchor: SourceAnchor) throws {
            guard let pageCount = pageCounts[anchor.documentID],
                  anchor.pageIndex >= 0, anchor.pageIndex < pageCount,
                  anchor.rects.allSatisfy({ $0.x.isFinite && $0.y.isFinite && $0.width.isFinite
                      && $0.height.isFinite && $0.width >= 0 && $0.height >= 0 }) else {
                throw LibraryStoreError.invalidLibrary("原文引用的文档、页码或坐标无效")
            }
            if let path = anchor.imageRelativePath, !isSafeRelativePath(path) {
                throw LibraryStoreError.unsafeAssetPath
            }
        }
        func validateOwnedAnchor(_ anchor: SourceAnchor, owner: UUID) throws {
            guard anchor.documentID == owner else {
                throw LibraryStoreError.invalidLibrary("原文引用不属于该条目的书籍")
            }
            try validateAnchor(anchor)
        }
        func validateContext(_ item: ContextItem, snapshot: Bool) throws {
            guard bookIDs.contains(item.documentID) else { throw LibraryStoreError.missingBook(item.documentID) }
            // Repeated identities may be deduplicated, but conflicting copies
            // must never hide a bad extra source behind a valid primary source.
            var sourcesByID: [UUID: SourceAnchor] = [:]
            for anchor in (item.anchor.map { [$0] } ?? []) + (item.sourceAnchors ?? []) {
                if let previous = sourcesByID[anchor.id], previous != anchor {
                    throw LibraryStoreError.invalidLibrary("上下文中同一来源 ID 的内容不一致")
                }
                sourcesByID[anchor.id] = anchor
            }
            for anchor in item.anchors { try validateOwnedAnchor(anchor, owner: item.documentID) }
            if let id = item.noteID {
                if let owner = noteOwners[id] {
                    guard owner == item.documentID else {
                        throw LibraryStoreError.invalidLibrary("上下文引用的笔记属于另一书籍")
                    }
                } else if !snapshot { throw LibraryStoreError.invalidLibrary("上下文引用的笔记不存在") }
            }
            if let id = item.discussionID {
                if let owner = discussionOwners[id] {
                    guard owner == item.documentID else {
                        throw LibraryStoreError.invalidLibrary("上下文引用的讨论属于另一书籍")
                    }
                } else if !snapshot { throw LibraryStoreError.invalidLibrary("上下文引用的讨论不存在") }
            }
        }
        for discussion in data.discussions {
            guard bookIDs.contains(discussion.documentID) else {
                throw LibraryStoreError.missingBook(discussion.documentID)
            }
            guard Set(discussion.messages.map(\.id)).count == discussion.messages.count else {
                throw LibraryStoreError.invalidLibrary("讨论中的消息 ID 重复")
            }
            if let anchor = discussion.anchor {
                guard anchor.documentID == discussion.documentID else {
                    throw LibraryStoreError.invalidLibrary("讨论的原文引用不属于该书籍")
                }
                try validateAnchor(anchor)
            }
            for message in discussion.messages {
                if let context = message.contextItems {
                    guard Set(context.map(\.id)).count == context.count else {
                        throw LibraryStoreError.invalidLibrary("消息上下文 ID 重复")
                    }
                    for item in context { try validateContext(item, snapshot: true) }
                }
            }
        }
        for note in data.notes {
            guard bookIDs.contains(note.documentID) else { throw LibraryStoreError.missingBook(note.documentID) }
            if let id = note.discussionID, !discussionIDs.contains(id) {
                throw LibraryStoreError.invalidLibrary("笔记关联的讨论不存在")
            }
            // A note may deliberately cite another book, enabling cross-book context.
            for anchor in note.anchors { try validateAnchor(anchor) }
        }
        for annotation in data.annotations {
            guard bookIDs.contains(annotation.documentID) else { throw LibraryStoreError.missingBook(annotation.documentID) }
            try validateOwnedAnchor(annotation.anchor, owner: annotation.documentID)
        }
        for question in data.questions {
            guard bookIDs.contains(question.documentID) else { throw LibraryStoreError.missingBook(question.documentID) }
            if let id = question.discussionID {
                guard discussionOwners[id] == question.documentID else {
                    throw LibraryStoreError.invalidLibrary("疑问关联的讨论不存在或属于另一书籍")
                }
            }
            if let anchor = question.anchor { try validateOwnedAnchor(anchor, owner: question.documentID) }
        }
        for term in data.terms {
            guard bookIDs.contains(term.documentID) else { throw LibraryStoreError.missingBook(term.documentID) }
            for anchor in term.anchors { try validateOwnedAnchor(anchor, owner: term.documentID) }
        }
        for workspace in data.workspaces {
            guard bookIDs.contains(workspace.documentID) else { throw LibraryStoreError.missingBook(workspace.documentID) }
            if let anchor = workspace.pinnedAnchor { try validateOwnedAnchor(anchor, owner: workspace.documentID) }
            guard Set(workspace.contextItems.map(\.id)).count == workspace.contextItems.count else {
                throw LibraryStoreError.invalidLibrary("上下文篮子条目 ID 重复")
            }
            for item in workspace.contextItems { try validateContext(item, snapshot: false) }
        }
    }

    nonisolated private static func pdfFingerprint(at url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let prefix = try handle.read(upToCount: 1024) ?? Data()
        guard prefix.range(of: Data("%PDF-".utf8)) != nil else { throw LibraryStoreError.invalidPDF }
        var hasher = SHA256()
        hasher.update(data: prefix)
        while let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func heading(_ value: String) -> String {
        value.components(separatedBy: .newlines).joined(separator: " ")
            .replacingOccurrences(of: "[", with: "\\[")
            .replacingOccurrences(of: "]", with: "\\]")
    }
}
