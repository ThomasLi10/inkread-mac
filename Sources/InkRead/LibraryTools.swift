import AppKit
import InkReadCore
import InkReadPDF

/// Library-wide tools: scanned-page OCR, the portable notes export and opening
/// a result of the library search.
extension AppModel {
    /// Recognizes the scanned pages of a book in the background, one book at a
    /// time. Pages already recognized are skipped, so a stopped run resumes.
    func recognizeScannedPages(of book: Book, manual: Bool = false) {
        guard !ocrIsStopping, let store, store.books.contains(where: { $0.id == book.id }) else { return }
        if ocrBookID == book.id {
            if manual { notice = "正在识别本书的扫描页" }
            return
        }
        if let index = ocrQueue.firstIndex(where: { $0.bookID == book.id }) {
            if manual {
                ocrQueue[index].manual = true
                notice = "本书已在识别队列中，会在前面的书完成后开始"
            }
            return
        }
        ocrQueue.append((book.id, manual))
        if manual, ocrTask != nil { notice = "已加入扫描页识别队列，会在前面的书完成后开始" }
        startNextOCR()
    }

    private func startNextOCR() {
        guard !ocrIsStopping, ocrTask == nil, let store else { return }
        while !ocrQueue.isEmpty {
            let request = ocrQueue.removeFirst()
            guard let book = store.books.first(where: { $0.id == request.bookID }) else { continue }
            startOCR(of: book, manual: request.manual)
            return
        }
    }

    private func startOCR(of book: Book, manual: Bool) {
        guard let store else { return }
        let pdfURL = store.pdfURL(for: book), directory = store.workspaceURL(for: book)
        let jobID = UUID()
        ocrJobID = jobID
        ocrBookID = book.id
        ocrStatus = "正在识别扫描页…"
        let model = self
        ocrTask = Task.detached(priority: .utility) {
            let result = Result {
                try ScannedPageOCR.run(pdfURL: pdfURL, bookDirectory: directory) { done, total in
                    Task { @MainActor in
                        guard !model.ocrIsStopping, model.ocrJobID == jobID else { return }
                        model.ocrStatus = "正在识别扫描页 \(done)/\(total)"
                    }
                }
            }
            await model.finishOCR(of: book, jobID: jobID, result: result, manual: manual)
        }
    }

    private func finishOCR(of book: Book, jobID: UUID, result: Result<Int, Error>, manual: Bool) {
        guard !ocrIsStopping, ocrJobID == jobID else { return }
        ocrTask = nil
        ocrBookID = nil
        ocrJobID = nil
        ocrStatus = nil
        switch result {
        case .success(let count) where count > 0:
            notice = "《\(book.title)》已识别 \(count) 个扫描页，可以查找和讨论了"
        case .success:
            if manual { notice = "本书没有待识别的扫描页" }
        case .failure(let error):
            report(error, prefix: "扫描页识别失败")
        }
        startNextOCR()
    }

    /// Shutdown is terminal for this model. Invalidate ownership before asking
    /// the worker to stop so a late completion cannot restart a queued book.
    func stopOCR() {
        ocrIsStopping = true
        ocrQueue.removeAll()
        ocrJobID = nil
        ocrTask?.cancel()
        ocrTask = nil
        ocrBookID = nil
        ocrStatus = nil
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
                var annotated: Data?
                if includeAnnotated {
                    annotated = await Task.detached(priority: .userInitiated) {
                        AnnotatedPDFExport.data(source: source, annotations: marks, notes: bookNotes)
                    }.value
                }
                // The save panel confirms replacement; Core keeps the previous
                // folder intact until the new package is ready to install.
                let markdown = try store.exportBundle(for: book, to: folder, includePDF: includeOriginal,
                                                      annotatedPDF: annotated, replaceExisting: true)
                notice = includeAnnotated && annotated == nil ? "已导出笔记包；这本 PDF 无法生成带批注的副本" : "已导出笔记包"
                NSWorkspace.shared.activateFileViewerSelecting([markdown])
            } catch {
                notice = ""
                report(error, prefix: "导出失败")
            }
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
