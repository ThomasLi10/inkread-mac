import AppKit
import PDFKit
import SwiftUI
import InkReadCore
import InkReadPDF

struct ReaderSelection {
    var pageIndex: Int
    var pageLabel: String
    var text: String
    var rects: [PageRect]
    var imageData: Data?
    var surroundingText: String
}

/// Viewport points with a top-left origin, for the SwiftUI selection tools only.
/// PDFKit remains responsible for all page, rotation and zoom transforms.
struct ReaderSelectionGeometry: Equatable {
    var bounds: CGRect
    var pageIndex: Int
    var rects: [PageRect]
}

struct ReaderJump: Equatable {
    var token: UUID = UUID()
    var pageIndex: Int
    var rects: [PageRect] = []
}

/// A model-driven marker. The app saves this model; the reader never rewrites its PDF.
struct ReaderHighlight: Equatable, Identifiable {
    var id: UUID = UUID()
    var pageIndex: Int
    var rects: [PageRect]
    var colorHex: String = "F8CE46"
    var isRegion: Bool = false
    var style: ReadingAnnotation.Style = .highlight
}

struct PDFReaderView: NSViewRepresentable {
    var url: URL
    var captureRegion: Bool
    var jump: ReaderJump?
    var onSelection: (ReaderSelection) -> Void
    var onPageChanged: (Int) -> Void
    var highlights: [ReaderHighlight] = []
    var nightReading: Bool = false
    var command: ReaderCommand? = nil
    var onMetrics: (ReaderMetrics) -> Void = { _ in }
    var onSearchResults: ([ReaderSearchHit]) -> Void = { _ in }
    var onSearchStatus: (Bool) -> Void = { _ in }
    var onAnnotationClicked: (UUID) -> Void = { _ in }
    var activeSelection: ReaderSelection? = nil
    var onSelectionGeometry: (ReaderSelectionGeometry?) -> Void = { _ in }
    var onSelectionCleared: () -> Void = {}

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> SelectionPDFView {
        let view = SelectionPDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.displaysPageBreaks = true
        view.backgroundColor = .windowBackgroundColor
        view.minScaleFactor = 0.1
        view.maxScaleFactor = 8
        context.coordinator.connect(view)
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: SelectionPDFView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        let identity = url.standardizedFileURL
        if coordinator.loadedURL != identity {
            coordinator.selectionTask?.cancel()
            coordinator.suppressesSelection = true
            coordinator.lastSelectionSignature = nil
            coordinator.lastJump = nil
            coordinator.lastHighlights = []
            coordinator.resetNavigationForDocument()
            view.removeManagedHighlights()
            let document = PDFDocument(url: identity)
            coordinator.documentDelegate.nightState.isEnabled = nightReading
            // Set the public page factory before PDFView requests its first page.
            document?.delegate = coordinator.documentDelegate
            view.document = document
            coordinator.loadedURL = identity
            coordinator.suppressesSelection = false
        }
        view.setNightReading(nightReading)
        view.capturesRegion = captureRegion
        view.onRegionCaptured = { [weak coordinator] selection in
            coordinator?.selectionTask?.cancel()
            coordinator?.lastSelectionSignature = nil
            coordinator?.parent.onSelection(selection)
        }
        view.onAnnotationClicked = { [weak coordinator] id in
            coordinator?.parent.onAnnotationClicked(id)
        }
        view.onSelectionGeometry = { [weak coordinator] geometry in
            coordinator?.parent.onSelectionGeometry(geometry)
        }
        view.toolSelection = activeSelection
        if coordinator.lastHighlights != highlights {
            view.setManagedHighlights(highlights)
            coordinator.lastHighlights = highlights
        }
        if let jump, jump != coordinator.lastJump {
            coordinator.lastJump = jump
            coordinator.performJump(jump)
        }
        if let command, command.token != coordinator.lastCommandToken {
            coordinator.lastCommandToken = command.token
            coordinator.perform(command)
        }
        coordinator.scheduleMetrics()
    }

    static func dismantleNSView(_ nsView: SelectionPDFView, coordinator: Coordinator) {
        coordinator.disconnect()
        nsView.onRegionCaptured = nil
        nsView.onViewportChanged = nil
        nsView.onAnnotationClicked = nil
        nsView.onSelectionFinished = nil
        nsView.onSelectionGeometry = nil
        nsView.stopInteractionMonitoring()
        nsView.closeLinkPreview()
    }

    @MainActor
    final class Coordinator: NSObject {
        var parent: PDFReaderView
        weak var reader: SelectionPDFView?
        var loadedURL: URL?
        var lastJump: ReaderJump?
        var lastHighlights: [ReaderHighlight] = []
        var lastSelectionSignature: String?
        var selectionTask: Task<Void, Never>?
        var suppressesSelection = false
        let documentDelegate = ReaderPDFDocumentDelegate()
        var lastCommandToken: UUID?
        private var programmaticSelection: PDFSelection?
        private var metricsTask: Task<Void, Never>?
        private var lastMetrics: ReaderMetrics?
        private var searchTask: Task<Void, Never>?
        private var searchGeneration = UUID()
        private var searchMatches: [ReaderSearchMatch] = []
        private var activeMatchIndex = -1
        private var searchHighlightTask: Task<Void, Never>?
        private var visibleHighlightSignature = ""
        private enum ZoomMode { case manual, width, page }
        private var zoomMode = ZoomMode.manual
        private var lastViewportSize = NSSize.zero
        private var refitTask: Task<Void, Never>?

        init(_ parent: PDFReaderView) { self.parent = parent }

        func connect(_ view: SelectionPDFView) {
            reader = view
            view.onViewportChanged = { [weak self] in self?.viewportChanged() }
            view.onSelectionFinished = { [weak self] in
                guard let self, !self.readerIsProgrammaticallySelected else { return }
                if self.reader?.currentSelection?.string?.isEmpty != false {
                    self.lastSelectionSignature = nil
                    self.parent.onSelectionCleared()
                } else {
                    self.selectionChanged(Notification(name: .PDFViewSelectionChanged))
                }
            }
            let center = NotificationCenter.default
            center.addObserver(self, selector: #selector(selectionChanged(_:)),
                               name: .PDFViewSelectionChanged, object: view)
            center.addObserver(self, selector: #selector(pageChanged(_:)),
                               name: .PDFViewPageChanged, object: view)
            center.addObserver(self, selector: #selector(displayChanged(_:)),
                               name: .PDFViewScaleChanged, object: view)
            center.addObserver(self, selector: #selector(displayChanged(_:)),
                               name: .PDFViewChangedHistory, object: view)
            center.addObserver(self, selector: #selector(displayChanged(_:)),
                               name: NSView.boundsDidChangeNotification, object: nil)
        }

        func disconnect() {
            selectionTask?.cancel()
            searchTask?.cancel()
            metricsTask?.cancel()
            searchHighlightTask?.cancel()
            refitTask?.cancel()
            reader?.onViewportChanged = nil
            reader?.onSelectionFinished = nil
            NotificationCenter.default.removeObserver(self)
            reader = nil
        }

        @objc private func selectionChanged(_ notification: Notification) {
            guard !suppressesSelection, let reader, !reader.capturesRegion else { return }
            selectionTask?.cancel()
            if let programmaticSelection, reader.currentSelection === programmaticSelection { return }
            if reader.currentSelection?.string?.isEmpty != false {
                lastSelectionSignature = nil
                return
            }
            // PDFKit posts while the mouse drags. Debounce so the surrounding SwiftUI
            // view does not continually rebuild and interrupt the actual selection.
            selectionTask = Task { @MainActor [weak self] in
                do { try await Task.sleep(nanoseconds: 200_000_000) }
                catch { return }
                guard let self, !self.suppressesSelection,
                      let reader = self.reader, !reader.capturesRegion,
                      NSEvent.pressedMouseButtons & 1 == 0,
                      let selected = reader.currentSelection,
                      selected !== self.programmaticSelection,
                      let page = selected.pages.first,
                      let document = reader.document else { return }

                let index = document.index(for: page)
                guard index != NSNotFound else { return }
                // One source anchor belongs to one page. For a selection crossing a
                // page break, keep only the first page instead of misattributing text.
                let local = PDFSelection(document: document)
                for i in 0..<selected.numberOfTextRanges(on: page) {
                    if let part = page.selection(for: selected.range(at: i, on: page)) {
                        local.add(part)
                    }
                }
                let text = (local.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return }
                let rectangles = local.selectionsByLine().map { $0.bounds(for: page) }
                    .filter { !$0.isEmpty && !$0.isNull }
                let rects = (rectangles.isEmpty ? [local.bounds(for: page)] : rectangles)
                    .filter { !$0.isEmpty && !$0.isNull }.map(PageRect.init)
                guard !rects.isEmpty else { return }
                let signature = "\(index)|\(text)|\(rects)"
                reader.revealSelectionTools()
                guard signature != self.lastSelectionSignature else { return }
                self.lastSelectionSignature = signature
                self.parent.onSelection(ReaderSelection(
                    pageIndex: index, pageLabel: page.label ?? String(index + 1),
                    text: text, rects: rects, imageData: nil,
                    surroundingText: SelectionPDFView.contextText(on: page, selection: local)))
            }
        }

        private var readerIsProgrammaticallySelected: Bool {
            suppressesSelection || (programmaticSelection != nil && reader?.currentSelection === programmaticSelection)
        }

        @objc private func pageChanged(_ notification: Notification) {
            reader?.refreshOverlay()
            scheduleMetrics()
            scheduleSearchHighlights()
            guard let reader, let document = reader.document, let page = reader.currentPage else { return }
            let index = document.index(for: page)
            guard index != NSNotFound else { return }
            // The first notification can occur inside updateNSView. Deliver outside
            // that update before mutating the app's observable reading position.
            Task { @MainActor [weak self] in
                await Task.yield()
                guard let self, let reader = self.reader, reader.document === document,
                      let currentPage = reader.currentPage, document.index(for: currentPage) == index else { return }
                self.parent.onPageChanged(index)
            }
        }

        @objc private func displayChanged(_ notification: Notification) {
            guard let reader else { return }
            if let changed = notification.object as? NSView,
               changed !== reader, !changed.isDescendant(of: reader) { return }
            reader.refreshOverlay()
            scheduleMetrics()
            scheduleSearchHighlights()
            viewportChanged()
        }

        func resetNavigationForDocument() {
            searchTask?.cancel()
            searchTask = nil
            searchGeneration = UUID()
            searchMatches = []
            activeMatchIndex = -1
            visibleHighlightSignature = ""
            programmaticSelection = nil
            lastCommandToken = nil
            lastMetrics = nil
            zoomMode = .manual
            lastViewportSize = .zero
            refitTask?.cancel()
            publishSearchResults([])
        }

        func scheduleMetrics() {
            metricsTask?.cancel()
            metricsTask = Task { @MainActor [weak self] in
                await Task.yield()
                guard !Task.isCancelled, let self, let reader = self.reader,
                      let document = reader.document, let page = reader.currentPage else { return }
                let index = document.index(for: page)
                guard index != NSNotFound else { return }
                let metrics = ReaderMetrics(scaleFactor: Double(reader.scaleFactor), currentPageIndex: index,
                    pageLabel: page.label ?? String(index + 1), canGoBack: reader.canGoBack, canGoForward: reader.canGoForward)
                guard metrics != self.lastMetrics else { return }
                self.lastMetrics = metrics
                self.parent.onMetrics(metrics)
            }
        }

        func perform(_ command: ReaderCommand) {
            guard let reader else { return }
            // SwiftUI menu commands can bypass PDFView.keyDown.
            reader.closeLinkPreview()
            switch command.action {
            case .zoomIn:
                zoomMode = .manual
                applyScale(reader.scaleFactor * 1.2)
            case .zoomOut:
                zoomMode = .manual
                applyScale(reader.scaleFactor / 1.2)
            case .actualSize:
                zoomMode = .manual
                applyScale(1)
            case .fitWidth:
                zoomMode = .width
                fitViewport()
            case .fitPage:
                zoomMode = .page
                fitViewport()
            case .search(let query): startSearch(query)
            case .nextMatch: moveMatch(by: 1)
            case .previousMatch: moveMatch(by: -1)
            case .clearSearch: clearSearch()
            case .clearSelection:
                internally { reader.clearSelection() }
                lastSelectionSignature = nil
            case .back:
                if reader.canGoBack { internally { reader.goBack(nil) } }
            case .forward:
                if reader.canGoForward { internally { reader.goForward(nil) } }
            }
            scheduleMetrics()
        }

        private func internally(_ action: () -> Void) {
            let previous = suppressesSelection
            suppressesSelection = true
            selectionTask?.cancel()
            action()
            // PDFKit retains this actual selection instance. Late notifications
            // for a search/jump/zoom remain suppressed after this call returns.
            programmaticSelection = reader?.currentSelection
            suppressesSelection = previous
        }

        private func viewportSize() -> NSSize {
            guard let reader else { return .zero }
            // PDFKit scales the clip view's bounds into document coordinates.
            // Its frame stays in viewport points; using bounds creates a zoom
            // feedback loop when a fit command responds to a layout change.
            return reader.documentView?.enclosingScrollView?.contentView.frame.size ?? reader.bounds.size
        }

        func viewportChanged() {
            scheduleMetrics()
            scheduleSearchHighlights()
            guard zoomMode != .manual, viewportSize() != lastViewportSize else { return }
            refitTask?.cancel()
            refitTask = Task { @MainActor [weak self] in
                await Task.yield()
                guard !Task.isCancelled else { return }
                self?.fitViewport()
            }
        }

        private func applyScale(_ value: CGFloat) {
            guard let reader, value.isFinite, value > 0 else { return }
            let scale = min(max(value, reader.minScaleFactor), reader.maxScaleFactor)
            let destination = reader.currentDestination
            let selection = reader.currentSelection
            internally {
                reader.autoScales = false
                if abs(reader.scaleFactor - scale) > 0.0001 { reader.scaleFactor = scale }
                if let destination { reader.go(to: destination) }
                if let selection, reader.currentSelection !== selection {
                    reader.setCurrentSelection(selection, animate: false)
                }
            }
            scheduleMetrics()
            scheduleSearchHighlights()
        }

        private func fitViewport() {
            guard zoomMode != .manual, let reader, let page = reader.currentPage else { return }
            let viewport = viewportSize()
            guard viewport.width > 40, viewport.height > 40 else { return }
            lastViewportSize = viewport
            let pageSize = page.bounds(for: reader.displayBox).applying(page.transform(for: reader.displayBox)).size
            guard pageSize.width > 0, pageSize.height > 0 else { return }
            let margins = reader.pageBreakMargins
            let widthScale = max(1, viewport.width - margins.left - margins.right - 8) / pageSize.width
            let heightScale = max(1, viewport.height - margins.top - margins.bottom - 8) / pageSize.height
            applyScale(zoomMode == .width ? widthScale : min(widthScale, heightScale))
        }

        private func publishSearchResults(_ hits: [ReaderSearchHit]) {
            let generation = searchGeneration
            Task { @MainActor [weak self] in
                await Task.yield()
                guard let self, self.reader != nil, self.searchGeneration == generation else { return }
                guard self.searchMatches.map(\.hit.id) == hits.map(\.id) else { return }
                self.parent.onSearchResults(hits)
            }
        }

        private func publishSearchStatus(_ searching: Bool) {
            let generation = searchGeneration
            Task { @MainActor [weak self] in
                await Task.yield()
                guard let self, self.reader != nil, self.searchGeneration == generation else { return }
                self.parent.onSearchStatus(searching)
            }
        }

        private func clearSearch() {
            searchTask?.cancel()
            searchTask = nil
            searchGeneration = UUID()
            searchMatches = []
            activeMatchIndex = -1
            visibleHighlightSignature = ""
            if let reader {
                internally {
                    reader.highlightedSelections = nil
                    if reader.currentSelection === programmaticSelection { reader.clearSelection() }
                }
            }
            programmaticSelection = nil
            publishSearchResults([])
            publishSearchStatus(false)
        }

        private func startSearch(_ value: String) {
            clearSearch()
            let query = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty, let url = loadedURL else { return }
            let generation = searchGeneration
            publishSearchStatus(true)
            searchTask = Task.detached(priority: .userInitiated) { [weak self] in
                await ReaderDocumentSearch.search(url: url, query: query) { [weak self] matches in
                    await self?.receiveSearch(matches, generation: generation)
                }
                await self?.finishSearch(generation: generation)
            }
        }

        private func finishSearch(generation: UUID) {
            guard searchGeneration == generation else { return }
            publishSearchStatus(false)
        }

        private func receiveSearch(_ matches: [ReaderSearchMatch], generation: UUID) {
            guard searchGeneration == generation, reader != nil else { return }
            searchMatches = matches
            publishSearchResults(matches.map(\.hit))
            if activeMatchIndex < 0, !matches.isEmpty { selectMatch(at: 0) }
            scheduleSearchHighlights()
        }

        private func moveMatch(by offset: Int) {
            guard !searchMatches.isEmpty else { return }
            let count = searchMatches.count
            let next = activeMatchIndex < 0 ? (offset < 0 ? count - 1 : 0) : (activeMatchIndex + offset + count) % count
            selectMatch(at: next)
        }

        private func selectMatch(at index: Int) {
            guard searchMatches.indices.contains(index), let reader,
                  let page = reader.document?.page(at: searchMatches[index].hit.pageIndex) else { return }
            let match = searchMatches[index]
            if let range = match.range {
                guard let selection = page.selection(for: range) else { return }
                activeMatchIndex = index
                selection.color = NSColor.systemOrange.withAlphaComponent(0.65)
                internally {
                    reader.setCurrentSelection(selection, animate: true)
                    reader.go(to: selection)
                }
            } else {
                // An OCR line on a scanned page has no text layer to select.
                guard let rect = match.hit.rects.first?.cgRect else { return }
                activeMatchIndex = index
                internally { reader.go(to: rect.insetBy(dx: -16, dy: -24), on: page) }
                reader.flash(page: page, rectangles: match.hit.rects.map(\.cgRect))
            }
            visibleHighlightSignature = ""
            scheduleSearchHighlights()
            scheduleMetrics()
        }

        private func scheduleSearchHighlights() {
            guard !searchMatches.isEmpty else { return }
            searchHighlightTask?.cancel()
            searchHighlightTask = Task { @MainActor [weak self] in
                await Task.yield()
                guard !Task.isCancelled else { return }
                self?.updateSearchHighlights()
            }
        }

        private func updateSearchHighlights() {
            guard let reader, let document = reader.document else { return }
            let visibleIndices = Set(reader.visiblePages.map { document.index(for: $0) })
            let signature = "\(searchGeneration)|\(searchMatches.count)|\(activeMatchIndex)|\(visibleIndices.sorted())"
            guard signature != visibleHighlightSignature else { return }
            visibleHighlightSignature = signature
            // Reconstitute PDFSelections only for visible pages. A large book's
            // other page text never needs decoding on the UI thread for search.
            reader.highlightedSelections = searchMatches.compactMap { match in
                guard visibleIndices.contains(match.hit.pageIndex),
                      let page = document.page(at: match.hit.pageIndex), let range = match.range,
                      let selection = page.selection(for: range) else { return nil }
                selection.color = NSColor.systemYellow.withAlphaComponent(0.45)
                return selection
            }
        }

        func performJump(_ jump: ReaderJump) {
            guard let reader, let page = reader.document?.page(at: jump.pageIndex) else { return }
            reader.closeLinkPreview()
            suppressesSelection = true
            selectionTask?.cancel()
            reader.clearSelection()
            programmaticSelection = nil
            if let first = jump.rects.first {
                let region = jump.rects.dropFirst().reduce(first.cgRect) { $0.union($1.cgRect) }
                reader.go(to: region.insetBy(dx: -16, dy: -24), on: page)
            } else {
                reader.go(to: page)
            }
            reader.flash(page: page, rectangles: jump.rects.map(\.cgRect))
            lastSelectionSignature = nil
            suppressesSelection = false
            scheduleMetrics()
            scheduleSearchHighlights()
        }
    }
}

/// PDFKit may draw page tiles away from the main thread. The drawing path only
/// reads this small locked state and never reaches SwiftUI or AppKit appearance.
final class ReaderNightState: @unchecked Sendable {
    private let lock = NSLock()
    private var enabled = false

    var isEnabled: Bool {
        get { lock.lock(); defer { lock.unlock() }; return enabled }
        set { lock.lock(); enabled = newValue; lock.unlock() }
    }
}

final class ReaderPDFDocumentDelegate: NSObject, PDFDocumentDelegate {
    let nightState = ReaderNightState()
    func classForPage() -> AnyClass { ReaderPDFPage.self }
}

/// Transform colors inside PDFKit's original drawing context, after the native
/// PDF vectors/text have been rendered at that tile's actual resolution.
/// There is no intermediate whole-document bitmap or Core Animation filter.
final class ReaderPDFPage: PDFPage {
    override func draw(with box: PDFDisplayBox, to context: CGContext) {
        guard (document?.delegate as? ReaderPDFDocumentDelegate)?.nightState.isEnabled == true else {
            super.draw(with: box, to: context)
            return
        }
        let paper = bounds(for: box).applying(transform(for: box)).standardized
        context.saveGState()
        // A PDF can leave its paper transparent. Establish opaque white in the
        // same rotated/cropped display space before drawing and inverting it.
        context.setBlendMode(.normal)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(paper)
        super.draw(with: box, to: context)
        context.setBlendMode(.difference)
        context.setAlpha(0.93)
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(paper)
        context.restoreGState()
    }
}

@MainActor
final class SelectionPDFView: PDFView {
    var capturesRegion = false {
        didSet {
            if capturesRegion != oldValue {
                cancelRegion()
                window?.invalidateCursorRects(for: self)
            }
        }
    }
    var onRegionCaptured: ((ReaderSelection) -> Void)?
    var onViewportChanged: (() -> Void)?
    var onSelectionFinished: (() -> Void)?
    var onSelectionGeometry: ((ReaderSelectionGeometry?) -> Void)?
    var toolSelection: ReaderSelection? {
        didSet {
            if toolSelection?.pageIndex != oldValue?.pageIndex || toolSelection?.rects != oldValue?.rects
                || toolSelection?.text != oldValue?.text || (toolSelection?.imageData != nil) != (oldValue?.imageData != nil) {
                toolsDismissed = false
            }
            scheduleSelectionGeometry()
        }
    }
    var onAnnotationClicked: ((UUID) -> Void)? {
        didSet { updateInteractionMonitoring() }
    }
    private var startPoint: NSPoint?
    private var dragPage: PDFPage?
    fileprivate var dragRect: NSRect?
    fileprivate var flashedPage: PDFPage?
    fileprivate var flashedRects: [NSRect] = []
    private var flashTask: Task<Void, Never>?
    private var managedHighlights: [UUID: (highlight: ReaderHighlight, annotations: [(PDFPage, PDFAnnotation)])] = [:]
    private var managedAnnotationIDs: [ObjectIdentifier: UUID] = [:]
    private var interactionMonitor: Any?
    private var modifierClickMarker: UUID?
    private var modifierClickStart: NSPoint?
    private var nightReadingEnabled = false
    private var selectingWithMouse = false
    private var toolsDismissed = false
    private var geometryTask: Task<Void, Never>?
    private var lastToolGeometry: ReaderSelectionGeometry?
    private var hoverTrackingArea: NSTrackingArea?
    private weak var hoveredLink: PDFAnnotation?
    private var linkPreviewTask: Task<Void, Never>?
    private var linkPreview: NSPopover?
    private lazy var overlay: ReaderOverlayView = {
        let view = ReaderOverlayView()
        view.reader = self
        view.autoresizingMask = [.width, .height]
        return view
    }()

    override func layout() {
        super.layout()
        if subviews.last !== overlay { addSubview(overlay, positioned: .above, relativeTo: nil) }
        overlay.frame = bounds
        overlay.needsDisplay = true
        scheduleSelectionGeometry()
        onViewportChanged?()
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        backgroundColor = .windowBackgroundColor
        refreshOverlay()
        needsDisplay = true
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        updateInteractionMonitoring()
    }

    private func updateInteractionMonitoring() {
        guard window != nil, onAnnotationClicked != nil else {
            stopInteractionMonitoring()
            return
        }
        guard interactionMonitor == nil else { return }
        // Observe, rather than intercept, native left-button selection/link
        // handling. Editing is available through a marker's context menu or
        // Option-click, so normal clicks, word selection and drags stay native.
        interactionMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .leftMouseDragged, .leftMouseUp, .rightMouseDown]
        ) { [weak self] event in
            guard let self else { return event }
            self.observeSelectionEvent(event)
            return self.handleMarkerEvent(event)
        }
    }

    func stopInteractionMonitoring() {
        if let interactionMonitor { NSEvent.removeMonitor(interactionMonitor) }
        interactionMonitor = nil
        modifierClickMarker = nil
        modifierClickStart = nil
        geometryTask?.cancel()
        selectingWithMouse = false
    }

    /// Observe PDFKit's internal text view as well as our region view. A SwiftUI
    /// tool button overlays this view but is not its descendant: leave it alone.
    private func observeSelectionEvent(_ event: NSEvent) {
        guard event.window === window else { return }
        if event.type == .leftMouseDown, let content = window?.contentView {
            let point = content.superview?.convert(event.locationInWindow, from: nil) ?? event.locationInWindow
            if let target = content.hitTest(point), target === self || target.isDescendant(of: self) {
                selectingWithMouse = true
                toolsDismissed = true
                scheduleSelectionGeometry()
            }
        } else if event.type == .leftMouseUp, selectingWithMouse {
            // PDFKit handles the actual event after this observer. Read its final
            // selection on the next run loop, even if the pointer left the page.
            selectingWithMouse = false
            guard !capturesRegion else { return }
            Task { @MainActor [weak self] in
                await Task.yield()
                guard let self, !self.capturesRegion else { return }
                self.onSelectionFinished?()
            }
        }
    }

    func revealSelectionTools() {
        toolsDismissed = false
        scheduleSelectionGeometry()
    }

    private func scheduleSelectionGeometry() {
        geometryTask?.cancel()
        geometryTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard !Task.isCancelled, let self else { return }
            let geometry = self.selectionGeometry()
            guard geometry != self.lastToolGeometry else { return }
            self.lastToolGeometry = geometry
            self.onSelectionGeometry?(geometry)
        }
    }

    private func selectionGeometry() -> ReaderSelectionGeometry? {
        guard !selectingWithMouse, !toolsDismissed, !capturesRegion,
              let toolSelection, let page = document?.page(at: toolSelection.pageIndex) else { return nil }
        // Use each selected line separately. A union intersecting the viewport
        // can otherwise be nonempty even when none of the real lines is visible.
        let viewport = visibleRect.intersection(bounds).insetBy(dx: 5, dy: 5)
        let visible = toolSelection.rects.map { convert($0.cgRect, from: page).standardized.intersection(viewport) }
            .filter { !$0.isNull && $0.width > 1 && $0.height > 1 }
        guard let first = visible.first else { return nil }
        let rect = visible.dropFirst().reduce(first) { $0.union($1) }
        let top = isFlipped ? rect.minY - bounds.minY : bounds.maxY - rect.maxY
        return ReaderSelectionGeometry(bounds: CGRect(x: rect.minX - bounds.minX, y: top,
            width: rect.width, height: rect.height), pageIndex: toolSelection.pageIndex, rects: toolSelection.rects)
    }

    /// Native PDF page coordinates drive hit testing at any zoom/rotation.
    /// A box only claims its border; links always keep their existing behavior.
    func managedAnnotationID(at point: NSPoint) -> UUID? {
        guard let page = page(for: point, nearest: false) else { return nil }
        let pagePoint = convert(point, to: page)
        if page.annotations.contains(where: { $0.type == "Link" && $0.bounds.contains(pagePoint) }) { return nil }
        let tolerance = 4 / max(scaleFactor, 0.1)
        for annotation in page.annotations.reversed() {
            guard let id = managedAnnotationIDs[ObjectIdentifier(annotation)],
                  annotation.bounds.insetBy(dx: -tolerance, dy: -tolerance).contains(pagePoint) else { continue }
            if annotation.type == "Square",
               annotation.bounds.insetBy(dx: tolerance, dy: tolerance).contains(pagePoint) { continue }
            return id
        }
        return nil
    }

    private func handleMarkerEvent(_ event: NSEvent) -> NSEvent? {
        guard event.window === window, !capturesRegion else { return event }
        let point = convert(event.locationInWindow, from: nil)
        switch event.type {
        case .rightMouseDown:
            guard bounds.contains(point), let id = managedAnnotationID(at: point) else { return event }
            let menu = (super.menu(for: event)?.copy() as? NSMenu) ?? NSMenu()
            let edit = NSMenuItem(title: "编辑这条标记…", action: #selector(editManagedAnnotation(_:)), keyEquivalent: "")
            edit.target = self
            edit.representedObject = id.uuidString
            if !menu.items.isEmpty { menu.insertItem(.separator(), at: 0) }
            menu.insertItem(edit, at: 0)
            NSMenu.popUpContextMenu(menu, with: event, for: self)
            return nil
        case .leftMouseDown:
            modifierClickMarker = event.modifierFlags.contains(.option) && event.clickCount == 1 && bounds.contains(point)
                ? managedAnnotationID(at: point) : nil
            modifierClickStart = modifierClickMarker == nil ? nil : point
        case .leftMouseDragged:
            if let start = modifierClickStart, hypot(point.x - start.x, point.y - start.y) > 3 {
                modifierClickMarker = nil
            }
        case .leftMouseUp:
            if let id = modifierClickMarker, let start = modifierClickStart,
               event.modifierFlags.contains(.option), hypot(point.x - start.x, point.y - start.y) <= 3 {
                onAnnotationClicked?(id)
            }
            modifierClickMarker = nil
            modifierClickStart = nil
        default: break
        }
        return event
    }

    @objc private func editManagedAnnotation(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let id = UUID(uuidString: raw) else { return }
        onAnnotationClicked?(id)
    }

    /// Toggle the original PDFPage renderer's color transform and invalidate its
    /// native page tiles. Document identity, scale, scroll and selection survive.
    func setNightReading(_ enabled: Bool) {
        let state = (document?.delegate as? ReaderPDFDocumentDelegate)?.nightState
        let stateChanged = state?.isEnabled != enabled
        state?.isEnabled = enabled
        guard nightReadingEnabled != enabled || stateChanged else { return }
        nightReadingEnabled = enabled
        func invalidate(_ layer: CALayer) {
            layer.setNeedsDisplay()
            for child in layer.sublayers ?? [] { invalidate(child) }
        }
        func invalidate(_ view: NSView) {
            view.needsDisplay = true
            if let layer = view.layer { invalidate(layer) }
            for child in view.subviews { invalidate(child) }
        }
        if let documentView { invalidate(documentView) }
        needsDisplay = true
        refreshOverlay()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let target = super.hitTest(point)
        // PDFView hosts its document in internal subviews. Claim region-capture
        // mouse events here; otherwise PDFKit would begin a text selection instead.
        return capturesRegion && target != nil ? self : target
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if capturesRegion { addCursorRect(visibleRect, cursor: .crosshair) }
    }

    override func mouseDown(with event: NSEvent) {
        closeLinkPreview()
        guard capturesRegion else { super.mouseDown(with: event); return }
        let point = convert(event.locationInWindow, from: nil)
        guard let page = page(for: point, nearest: false) else { return }
        window?.makeFirstResponder(self)
        startPoint = point
        dragPage = page
        dragRect = NSRect(origin: point, size: .zero)
        refreshOverlay()
    }

    override func mouseDragged(with event: NSEvent) {
        guard capturesRegion else { super.mouseDragged(with: event); return }
        guard let startPoint, let dragPage else { return }
        let point = convert(event.locationInWindow, from: nil)
        let pageBounds = convert(dragPage.bounds(for: .cropBox), from: dragPage)
        let clamped = NSPoint(x: min(max(point.x, pageBounds.minX), pageBounds.maxX),
                              y: min(max(point.y, pageBounds.minY), pageBounds.maxY))
        dragRect = NSRect(x: min(startPoint.x, clamped.x), y: min(startPoint.y, clamped.y),
                          width: abs(startPoint.x - clamped.x), height: abs(startPoint.y - clamped.y))
        refreshOverlay()
    }

    override func mouseUp(with event: NSEvent) {
        guard capturesRegion else { super.mouseUp(with: event); return }
        defer { cancelRegion() }
        guard let dragPage, let dragRect, dragRect.width >= 6, dragRect.height >= 6,
              let document else { return }
        let region = convert(dragRect, to: dragPage).standardized
            .intersection(dragPage.bounds(for: .cropBox))
        let index = document.index(for: dragPage)
        guard !region.isNull, !region.isEmpty, index != NSNotFound,
              let data = Self.pngRegion(on: dragPage, rectangle: region) else { return }
        let selection = dragPage.selection(for: region)
        onRegionCaptured?(ReaderSelection(
            pageIndex: index, pageLabel: dragPage.label ?? String(index + 1),
            text: (selection?.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            rects: [PageRect(region)], imageData: data,
            surroundingText: Self.contextText(on: dragPage, selection: selection)))
        revealSelectionTools()
    }

    override func keyDown(with event: NSEvent) {
        closeLinkPreview()
        if event.keyCode == 53, startPoint != nil { cancelRegion(); return }
        super.keyDown(with: event)
    }

    // MARK: Link preview

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea { removeTrackingArea(hoverTrackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverTrackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        updateLinkPreview(at: convert(event.locationInWindow, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        closeLinkPreview()
    }

    override func scrollWheel(with event: NSEvent) {
        closeLinkPreview()
        super.scrollWheel(with: event)
    }

    /// Resting on an internal link (a figure, equation, citation or section
    /// reference) for a moment shows where it leads without leaving the page.
    private func updateLinkPreview(at point: NSPoint) {
        guard !capturesRegion, startPoint == nil, let page = page(for: point, nearest: false) else { closeLinkPreview(); return }
        let pagePoint = convert(point, to: page)
        // Markers may lie over a link, so look past them instead of taking the top annotation.
        guard let link = page.annotations.last(where: { $0.bounds.contains(pagePoint) && Self.internalDestination(of: $0) != nil }) else {
            closeLinkPreview(); return
        }
        guard link !== hoveredLink else { return }
        closeLinkPreview()
        hoveredLink = link
        linkPreviewTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled, let self, self.hoveredLink === link else { return }
            self.showLinkPreview(for: link, on: page)
        }
    }

    func closeLinkPreview() {
        linkPreviewTask?.cancel()
        linkPreviewTask = nil
        hoveredLink = nil
        linkPreview?.close()
        linkPreview = nil
    }

    static func internalDestination(of annotation: PDFAnnotation) -> PDFDestination? {
        if let destination = annotation.destination, destination.page != nil { return destination }
        if let action = annotation.action as? PDFActionGoTo, action.destination.page != nil { return action.destination }
        return nil
    }

    private func showLinkPreview(for link: PDFAnnotation, on page: PDFPage) {
        guard window != nil, let destination = Self.internalDestination(of: link), let target = destination.page,
              let image = Self.previewImage(of: target, at: destination.point) else { return }
        let width: CGFloat = 440
        let height = min(560, (width * image.size.height / max(1, image.size.width)).rounded())
        let index = document.map { $0.index(for: target) } ?? NSNotFound
        let label = target.label ?? (index == NSNotFound ? "" : String(index + 1))
        let caption = NSTextField(labelWithString: "第 \(label) 页 · 点击链接前往")
        caption.font = .systemFont(ofSize: 11)
        caption.textColor = .secondaryLabelColor
        let imageView = NSImageView(image: image)
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.translatesAutoresizingMaskIntoConstraints = false
        imageView.widthAnchor.constraint(equalToConstant: width).isActive = true
        imageView.heightAnchor.constraint(equalToConstant: height).isActive = true
        let stack = NSStackView(views: [caption, imageView])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 6
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        let controller = NSViewController()
        controller.view = stack
        let popover = NSPopover()
        popover.behavior = .applicationDefined
        popover.animates = false
        popover.contentViewController = controller
        popover.show(relativeTo: convert(link.bounds, from: page), of: self, preferredEdge: .maxY)
        linkPreview = popover
    }

    /// The part of the target page a link points at: a band from just above the
    /// destination point, or the whole page when the link names no point. It is
    /// drawn through the page itself, so night reading inverts it like the reader.
    static func previewImage(of page: PDFPage, at point: NSPoint) -> NSImage? {
        let transform = page.transform(for: .cropBox)
        let display = page.bounds(for: .cropBox).applying(transform).standardized
        guard display.width > 0, display.height > 0 else { return nil }
        var region = display
        let unspecified = point.x >= CGFloat(kPDFDestinationUnspecifiedValue) || point.y >= CGFloat(kPDFDestinationUnspecifiedValue)
        if !unspecified {
            let target = point.applying(transform)
            let top = min(display.maxY, target.y + display.height * 0.03)
            let bottom = max(display.minY, top - display.height * 0.38)
            if top - bottom > 24 { region = CGRect(x: display.minX, y: bottom, width: display.width, height: top - bottom) }
        }
        let scale = min(2.0, 1600 / max(region.width, region.height))
        let width = Int(ceil(region.width * scale)), height = Int(ceil(region.height * scale))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.setFillColor(NSColor.white.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: display.minX - region.minX, y: display.minY - region.minY)
        page.draw(with: .cropBox, to: context)
        guard let image = context.makeImage() else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: region.width, height: region.height))
    }

    private func cancelRegion() {
        startPoint = nil
        dragPage = nil
        dragRect = nil
        refreshOverlay()
    }

    func refreshOverlay() {
        overlay.needsDisplay = true
        scheduleSelectionGeometry()
    }

    func flash(page: PDFPage, rectangles: [NSRect]) {
        flashTask?.cancel()
        flashedPage = page
        flashedRects = rectangles
        refreshOverlay()
        flashTask = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: 1_400_000_000) }
            catch { return }
            self?.flashedPage = nil
            self?.flashedRects = []
            self?.refreshOverlay()
        }
    }

    func removeManagedHighlights() {
        for id in Array(managedHighlights.keys) { removeManagedHighlight(id) }
    }

    /// Apply only the markers that changed. Editing one marker leaves every other
    /// annotation, and the page tiles PDFKit rendered for it, untouched.
    func setManagedHighlights(_ highlights: [ReaderHighlight]) {
        var wanted: [UUID: ReaderHighlight] = [:]
        for highlight in highlights where wanted[highlight.id] == nil { wanted[highlight.id] = highlight }
        let stale = managedHighlights.filter { wanted[$0.key] != $0.value.highlight }.map(\.key)
        for id in stale { removeManagedHighlight(id) }
        var changed = !stale.isEmpty
        for highlight in highlights where managedHighlights[highlight.id] == nil {
            addManagedHighlight(highlight)
            changed = true
        }
        if changed { needsDisplay = true }
    }

    private func removeManagedHighlight(_ id: UUID) {
        guard let entry = managedHighlights.removeValue(forKey: id) else { return }
        for (page, annotation) in entry.annotations {
            page.removeAnnotation(annotation)
            managedAnnotationIDs.removeValue(forKey: ObjectIdentifier(annotation))
        }
    }

    private func addManagedHighlight(_ highlight: ReaderHighlight) {
        var added: [(PDFPage, PDFAnnotation)] = []
        defer { managedHighlights[highlight.id] = (highlight, added) }
        guard let page = document?.page(at: highlight.pageIndex) else { return }
        let style: ReadingAnnotation.Style = highlight.isRegion ? .box : highlight.style
        for rect in highlight.rects where rect.width > 0 && rect.height > 0 {
            let annotation = PDFMarkup.annotation(rect: rect.cgRect, style: style, color: .inkReadHex(highlight.colorHex))
            annotation.userName = "InkRead"
            annotation.setValue(highlight.id.uuidString, forAnnotationKey: .name)
            page.addAnnotation(annotation)
            added.append((page, annotation))
            managedAnnotationIDs[ObjectIdentifier(annotation)] = highlight.id
        }
    }

    /// Render original PDF content, independently of zoom and the capture overlay.
    /// The transform handles inherited page rotation and nonzero crop-box origins.
    static func pngRegion(on page: PDFPage, rectangle: CGRect) -> Data? {
        guard let source = page.pageRef else { return nil }
        let box = source.getBoxRect(.cropBox)
        let rotated = (source.rotationAngle % 180) != 0
        let size = rotated ? CGSize(width: box.height, height: box.width) : box.size
        guard size.width > 0, size.height > 0 else { return nil }
        let transform = source.getDrawingTransform(.cropBox,
            rect: CGRect(origin: .zero, size: size), rotate: 0, preserveAspectRatio: false)
        let renderedRect = rectangle.applying(transform).standardized
        guard renderedRect.width > 0, renderedRect.height > 0 else { return nil }
        // About 144 dpi, with a cap for unusually large engineering pages.
        let scale = min(2.0, sqrt(20_000_000 / (renderedRect.width * renderedRect.height)),
                        8000 / max(renderedRect.width, renderedRect.height))
        let width = max(1, Int(ceil(renderedRect.width * scale)))
        let height = max(1, Int(ceil(renderedRect.height * scale)))
        guard let context = CGContext(data: nil, width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.setFillColor(NSColor.white.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: -renderedRect.minX, y: -renderedRect.minY)
        context.concatenate(transform)
        context.drawPDFPage(source)
        guard let image = context.makeImage() else { return nil }
        return NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    }

    static func contextText(on page: PDFPage, selection: PDFSelection?) -> String {
        let fullText = (page.string ?? "") as NSString
        guard fullText.length > 0 else { return "" }
        guard let selection, selection.numberOfTextRanges(on: page) > 0 else {
            return fullText.substring(to: min(fullText.length, 6000))
        }
        let selected = selection.range(at: 0, on: page)
        guard selected.location != NSNotFound, selected.location <= fullText.length else {
            return fullText.substring(to: min(fullText.length, 6000))
        }
        let lower = max(0, selected.location - 1600)
        let upper = min(fullText.length, selected.location + min(selected.length, fullText.length - selected.location) + 1600)
        return fullText.substring(with: NSRange(location: lower, length: min(upper - lower, 8000)))
    }
}

@MainActor
private final class ReaderOverlayView: NSView {
    weak var reader: SelectionPDFView?
    override var isOpaque: Bool { false }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let reader else { return }
        if let page = reader.flashedPage {
            for rectangle in reader.flashedRects {
                let rect = reader.convert(rectangle, from: page)
                NSColor.systemYellow.withAlphaComponent(0.28).setFill()
                NSBezierPath(rect: rect).fill()
                NSColor.systemOrange.withAlphaComponent(0.9).setStroke()
                let border = NSBezierPath(rect: rect)
                border.lineWidth = 1.5
                border.stroke()
            }
        }
        if let rect = reader.dragRect {
            NSColor.controlAccentColor.withAlphaComponent(0.16).setFill()
            NSBezierPath(rect: rect).fill()
            NSColor.controlAccentColor.setStroke()
            let path = NSBezierPath(rect: rect)
            path.lineWidth = 1.5
            path.setLineDash([5, 3], count: 2, phase: 0)
            path.stroke()
        }
    }
}
