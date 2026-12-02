import SwiftUI
import InkReadCore

/// Search across every book. Notes, discussions, terms, markers and questions
/// are in memory and show at once; page text is read from disk afterwards.
struct LibrarySearchPanel: View {
    @Bindable var model: AppModel

    @State private var query = ""
    @State private var hits: [LibrarySearchHit] = []
    @State private var searchingPages = false
    @State private var selectedIndex = 0

    private let rowHeight: CGFloat = 58

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "text.magnifyingglass")
                    .font(.system(size: 16, weight: .medium)).foregroundStyle(.secondary).accessibilityHidden(true)
                PaletteSearchField(text: $query, move: moveSelection, submit: openSelection, dismiss: dismiss,
                                   placeholder: "在全部书籍的笔记、讨论和原文中查找…")
                    .frame(height: 28)
                if searchingPages { ProgressView().controlSize(.small).help("正在查找原文") }
            }
            .padding(.horizontal, 18).frame(height: 56)
            Divider()
            results
            Divider()
            footer
        }
        .frame(width: 640)
        .background(Color(nsColor: .controlBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color(nsColor: .separatorColor).opacity(0.7), lineWidth: 1)
        }
        .shadow(color: .black.opacity(0.18), radius: 24, x: 0, y: 12)
        .task(id: query) { await search() }
        .onExitCommand(perform: dismiss)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("全库搜索")
    }

    @ViewBuilder private var results: some View {
        if hits.isEmpty {
            VStack(spacing: 8) {
                Text(query.trimmingCharacters(in: .whitespaces).isEmpty ? "输入关键词，多个词用空格分开"
                     : searchingPages ? "正在查找…" : "没有找到")
                    .font(.system(size: 13, weight: .medium))
                Text("笔记、讨论、术语、批注、疑问和每一页原文（含 OCR 识别的扫描页）")
                    .font(.system(size: 12)).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity).frame(height: 118)
        } else {
            let titles = Dictionary((model.store?.books ?? []).map { ($0.id, $0.title) }, uniquingKeysWith: { first, _ in first })
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(hits.enumerated()), id: \.element.id) { index, hit in
                            row(hit, bookTitle: titles[hit.bookID] ?? "", selected: index == selectedIndex)
                                .id(hit.id)
                                .onHover { if $0 { selectedIndex = index } }
                        }
                    }
                    .padding(4)
                }
                .scrollIndicators(.automatic)
                .frame(height: CGFloat(min(8, hits.count)) * rowHeight + 8)
                .onChange(of: selectedIndex) { _, index in
                    if hits.indices.contains(index) { proxy.scrollTo(hits[index].id) }
                }
            }
        }
    }

    private func row(_ hit: LibrarySearchHit, bookTitle: String, selected: Bool) -> some View {
        Button { open(hit) } label: {
            HStack(alignment: .top, spacing: 10) {
                Text(hit.kind.title)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(selected ? Color.accent : .secondary)
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Color(nsColor: .quaternaryLabelColor).opacity(0.35), in: RoundedRectangle(cornerRadius: 4))
                    .frame(width: 44, alignment: .leading)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(hit.title).font(.system(size: 13, weight: .medium)).lineLimit(1)
                        if hit.kind != .book && hit.kind != .page {
                            Text(bookTitle).font(.system(size: 11)).foregroundStyle(.tertiary).lineLimit(1)
                        }
                        Spacer(minLength: 6)
                        if let page = hit.pageIndex, hit.kind != .page {
                            Text("第 \(page + 1) 页").font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.tertiary)
                        }
                    }
                    Text(hit.snippet).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(2)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            .frame(height: rowHeight).frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .background(selected ? Color.accent.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 6))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
    }

    private var footer: some View {
        HStack(spacing: 14) {
            Text("↑ ↓ 选择   ↩ 打开   esc 关闭").font(.system(size: 10)).foregroundStyle(.secondary)
            Spacer()
            Text(searchingPages ? "\(hits.count) 条 · 正在查找原文" : "\(hits.count) 条")
                .font(.system(size: 10, design: .monospaced)).foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 14).frame(height: 34)
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.6))
    }

    /// Restarted on every keystroke by `.task(id:)`, which also cancels the
    /// previous run, so the pause below debounces typing.
    private func search() async {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let store = model.store else { hits = []; searchingPages = false; return }
        try? await Task.sleep(nanoseconds: 250_000_000)
        guard !Task.isCancelled else { return }
        let records = LibrarySearch.metadata(text, books: store.books, discussions: store.discussions, notes: store.notes,
                                             terms: store.terms, annotations: store.annotations, questions: store.questions)
        hits = records
        selectedIndex = 0
        searchingPages = true
        let pages = await Self.searchPages(text, books: store.books, root: store.rootURL)
        guard !Task.isCancelled else { return }
        hits = records + pages
        searchingPages = false
    }

    /// Nonisolated, so the file reads run off the main thread while staying a
    /// child of the view's task and stopping when it is cancelled.
    nonisolated private static func searchPages(_ query: String, books: [Book], root: URL) async -> [LibrarySearchHit] {
        LibrarySearch.pages(query, books: books, libraryRoot: root)
    }

    private func moveSelection(_ step: Int) {
        guard !hits.isEmpty else { return }
        selectedIndex = min(max(0, selectedIndex + step), hits.count - 1)
    }

    private func openSelection() {
        if hits.indices.contains(selectedIndex) { open(hits[selectedIndex]) }
    }

    private func open(_ hit: LibrarySearchHit) { model.openSearchHit(hit, query: query) }

    private func dismiss() { model.showLibrarySearch = false }
}
