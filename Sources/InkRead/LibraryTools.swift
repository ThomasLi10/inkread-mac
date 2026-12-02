import AppKit
import InkReadCore
import InkReadPDF

/// Library-wide tools: scanned-page OCR, the portable notes export and opening
/// a result of the library search.
extension AppModel {
    /// Recognizes the scanned pages of a book in the background, one book at a
    /// time. Pages already recognized are skipped, so a stopped run resumes.
    func recognizeScannedPages(of book: Book, manual: Bool = false) {
        guard let store else { return }
        guard ocrTask == nil else {
            if manual { notice = ocrBookID == book.id ? "正在识别本书的扫描页" : "正在识别另一本书的扫描页，完成后再试" }
            return
        }
        let pdfURL = store.pdfURL(for: book), directory = store.workspaceURL(for: book)
        ocrBookID = book.id
        ocrStatus = "正在识别扫描页…"
        let model = self
        ocrTask = Task.detached(priority: .utility) {
            let result = Result {
                try ScannedPageOCR.run(pdfURL: pdfURL, bookDirectory: directory) { done, total in
                    Task { @MainActor in if model.ocrTask != nil { model.ocrStatus = "正在识别扫描页 \(done)/\(total)" } }
                }
            }
            await model.finishOCR(of: book, result: result, manual: manual)
        }
    }

    private func finishOCR(of book: Book, result: Result<Int, Error>, manual: Bool) {
        ocrTask = nil
        ocrBookID = nil
        ocrStatus = nil
        switch result {
        case .success(let count) where count > 0:
            notice = "《\(book.title)》已识别 \(count) 个扫描页，可以查找和讨论了"
        case .success:
            if manual { notice = "本书没有需要识别的扫描页" }
        case .failure(let error):
            report(error, prefix: "扫描页识别失败")
        }
    }

    /// Exports a folder that works anywhere: Markdown with relative links, the
    /// selection images it shows, and optionally the PDF and an annotated copy.
    func exportNotesBundle() {
        guard let book = selectedBook, let store else { return }
        let panel = NSSavePanel()
        panel.title = "导出笔记包"
        panel.message = "生成一个文件夹，内含 Markdown 笔记和其中的图片，可整体拷到别处或发给别人。"
        panel.nameFieldStringValue = LibraryStore.exportFileName(book.title) + "-读书笔记"
        panel.canCreateDirectories = true
        let annotatedBox = NSButton(checkboxWithTitle: "包含带批注的 PDF（预览等阅读器可查看高亮和笔记）", target: nil, action: nil)
        annotatedBox.state = .on
        let originalBox = NSButton(checkboxWithTitle: "包含原始 PDF", target: nil, action: nil)
        originalBox.state = .off
        let options = NSStackView(views: [annotatedBox, originalBox])
        options.orientation = .vertical
        options.alignment = .leading
        options.edgeInsets = NSEdgeInsets(top: 10, left: 20, bottom: 10, right: 20)
        panel.accessoryView = options
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        let includeOriginal = originalBox.state == .on, includeAnnotated = annotatedBox.state == .on
        let source = store.pdfURL(for: book)
        let marks = store.annotations.filter { $0.documentID == book.id }
        let bookNotes = store.notes.filter { $0.documentID == book.id }
        notice = "正在导出笔记包…"
        Task {
            do {
                // The save panel has already confirmed replacing an existing item.
                if FileManager.default.fileExists(atPath: folder.path) {
                    try FileManager.default.trashItem(at: folder, resultingItemURL: nil)
                }
                var annotated: Data?
                if includeAnnotated {
                    annotated = await Task.detached(priority: .userInitiated) {
                        AnnotatedPDFExport.data(source: source, annotations: marks, notes: bookNotes)
                    }.value
                }
                let markdown = try store.exportBundle(for: book, to: folder, includePDF: includeOriginal, annotatedPDF: annotated)
                notice = includeAnnotated && annotated == nil ? "已导出笔记包；这本 PDF 无法生成带批注的副本" : "已导出笔记包"
                NSWorkspace.shared.activateFileViewerSelecting([markdown])
            } catch { report(error, prefix: "导出失败") }
        }
    }

    /// Opens the book of a library search result and shows the record or page.
    func openSearchHit(_ hit: LibrarySearchHit, query: String) {
        guard let store, let book = store.books.first(where: { $0.id == hit.bookID }) else { return }
        showLibrarySearch = false
        if selectedBookID != book.id {
            guard !isBusy else { notice = "正在生成回答，完成后再打开其他书"; return }
            selectedBookID = book.id
            restoreSelection()
        }
        if let index = hit.pageIndex, hit.kind != .page {
            readerJump = ReaderJump(pageIndex: index, rects: hit.rects)
        }
        switch hit.kind {
        case .book:
            break
        case .note:
            showInspector = true
            rightTab = 1
        case .discussion, .question:
            if let id = hit.discussionID, !isBusy {
                selectedDiscussionID = id
                showInspector = true
                rightTab = 0
            } else if hit.kind == .question {
                openKnowledge(.questions)
            }
        case .term:
            openKnowledge(.terms)
        case .annotation:
            openKnowledge(.annotations)
        case .page:
            guard let index = hit.pageIndex else { return }
            let url = store.pdfURL(for: book), word = LibrarySearch.words(query).first ?? ""
            Task {
                let rects = await Task.detached(priority: .userInitiated) {
                    ReaderDocumentSearch.rects(of: word, url: url, pageIndex: index)
                }.value
                guard selectedBookID == book.id else { return }
                readerJump = ReaderJump(pageIndex: index, rects: rects)
            }
        }
    }
}
