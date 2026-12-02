import Foundation

/// One match from searching the whole library.
public struct LibrarySearchHit: Identifiable, Equatable, Sendable {
    /// Declaration order is display order.
    public enum Kind: String, CaseIterable, Sendable {
        case book, note, term, discussion, annotation, question, page

        public var title: String {
            switch self {
            case .book: return "书籍"
            case .note: return "笔记"
            case .term: return "术语"
            case .discussion: return "讨论"
            case .annotation: return "批注"
            case .question: return "疑问"
            case .page: return "原文"
            }
        }
    }

    public var id: String
    public var kind: Kind
    public var bookID: UUID
    public var title: String
    public var snippet: String
    public var pageIndex: Int?
    public var rects: [PageRect] = []
    public var discussionID: UUID?
    public var noteID: UUID?
    public var date: Date?
}

/// Searching across every book. Library records are already in memory and are
/// searched directly; page text comes from the per-page files written at import
/// and by OCR. All words of the query must occur (case- and accent-insensitive).
public enum LibrarySearch {
    public static func words(_ query: String) -> [String] {
        query.split(whereSeparator: \.isWhitespace).map(String.init)
    }

    public static func metadata(_ query: String, books: [Book], discussions: [Discussion], notes: [Note],
                                terms: [GlossaryEntry], annotations: [ReadingAnnotation], questions: [ReadingQuestion],
                                limit: Int = 300) -> [LibrarySearchHit] {
        let words = Self.words(query)
        guard !words.isEmpty else { return [] }
        let known = Set(books.map(\.id))
        var hits: [LibrarySearchHit] = []
        func add(_ kind: LibrarySearchHit.Kind, id: UUID, book: UUID, title: String, fields: [String], anchor: SourceAnchor?,
                 date: Date, discussion: UUID? = nil, note: UUID? = nil) {
            guard known.contains(book), let snippet = match(words, in: fields) else { return }
            // Only a passage in the same book can be opened from the result.
            let anchor = anchor?.documentID == book ? anchor : nil
            hits.append(LibrarySearchHit(id: kind.rawValue + "-" + id.uuidString, kind: kind, bookID: book, title: title,
                                         snippet: snippet, pageIndex: anchor?.pageIndex, rects: anchor?.rects ?? [],
                                         discussionID: discussion, noteID: note, date: date))
        }
        for book in books {
            add(.book, id: book.id, book: book.id, title: book.title, fields: [book.title] + book.tags, anchor: nil, date: book.importedAt)
        }
        for note in notes {
            add(.note, id: note.id, book: note.documentID, title: note.title, fields: [note.title, note.body],
                anchor: note.anchors.first, date: note.updatedAt, discussion: note.discussionID, note: note.id)
        }
        for term in terms {
            add(.term, id: term.id, book: term.documentID, title: term.term, fields: [term.term, term.meaning, term.scope],
                anchor: term.anchors.first, date: term.updatedAt)
        }
        for discussion in discussions {
            let fields = [discussion.title, discussion.anchor?.selectedText ?? ""] + discussion.messages.map(\.body)
            add(.discussion, id: discussion.id, book: discussion.documentID, title: discussion.title, fields: fields,
                anchor: discussion.anchor, date: discussion.updatedAt, discussion: discussion.id)
        }
        for annotation in annotations {
            add(.annotation, id: annotation.id, book: annotation.documentID,
                title: annotation.anchor.selectedText.flatMap { $0.isEmpty ? nil : String($0.prefix(40)) }
                    ?? "\(annotation.style.title) · 第 \(annotation.anchor.pageIndex + 1) 页",
                fields: [annotation.body, annotation.anchor.selectedText ?? ""], anchor: annotation.anchor, date: annotation.updatedAt)
        }
        for question in questions {
            add(.question, id: question.id, book: question.documentID, title: question.title, fields: [question.title, question.detail],
                anchor: question.anchor, date: question.updatedAt, discussion: question.discussionID)
        }
        let kinds = LibrarySearchHit.Kind.allCases
        hits.sort { a, b in
            let left = kinds.firstIndex(of: a.kind) ?? 0, right = kinds.firstIndex(of: b.kind) ?? 0
            if left != right { return left < right }
            return (a.date ?? .distantPast) > (b.date ?? .distantPast)
        }
        return Array(hits.prefix(limit))
    }

    /// Scans `books/<id>/pages/page-NNNN.txt` for each book. Synchronous; run it
    /// off the main thread. Stops between files when the task is cancelled.
    public static func pages(_ query: String, books: [Book], libraryRoot: URL,
                             perBook: Int = 20, limit: Int = 200) -> [LibrarySearchHit] {
        let words = Self.words(query)
        guard !words.isEmpty else { return [] }
        var hits: [LibrarySearchHit] = []
        for book in books {
            let pages = libraryRoot.appendingPathComponent("books/\(book.id.uuidString)/pages", isDirectory: true)
            var found = 0
            for index in 0..<book.pageCount {
                if Task.isCancelled || hits.count >= limit { return hits }
                let file = pages.appendingPathComponent(String(format: "page-%04d.txt", index + 1))
                guard let raw = try? String(contentsOf: file, encoding: .utf8) else { continue }
                // Each file starts with a one-line page header, then a blank line.
                let text = raw.range(of: "\n\n").map { String(raw[$0.upperBound...]) } ?? raw
                guard let snippet = match(words, in: [text]) else { continue }
                hits.append(LibrarySearchHit(id: "page-\(book.id.uuidString)-\(index)", kind: .page, bookID: book.id,
                                             title: "\(book.title) · 第 \(index + 1) 页", snippet: snippet, pageIndex: index))
                found += 1
                if found >= perBook { break }
            }
        }
        return hits
    }

    /// A snippet around the first word when every word occurs somewhere in `fields`.
    static func match(_ words: [String], in fields: [String]) -> String? {
        let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        guard words.allSatisfy({ word in fields.contains { $0.range(of: word, options: options) != nil } }) else { return nil }
        for field in fields {
            if let range = field.range(of: words[0], options: options) { return snippet(field, around: range) }
        }
        return nil
    }

    static func snippet(_ text: String, around range: Range<String.Index>, radius: Int = 48) -> String {
        let lower = text.index(range.lowerBound, offsetBy: -radius, limitedBy: text.startIndex) ?? text.startIndex
        let upper = text.index(range.upperBound, offsetBy: radius * 2, limitedBy: text.endIndex) ?? text.endIndex
        let body = text[lower..<upper].split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
        return (lower > text.startIndex ? "…" : "") + body + (upper < text.endIndex ? "…" : "")
    }
}
