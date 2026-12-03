import Foundation
import PDFKit
import Vision
import InkReadCore

/// One recognized line, positioned in PDF page space like a text selection.
public struct OCRLine: Codable, Equatable, Sendable {
    public var text: String
    public var rect: PageRect

    public init(text: String, rect: PageRect) {
        self.text = text
        self.rect = rect
    }
}

/// Text recognition for scanned pages with the system Vision framework. It runs
/// on the device, needs no network and never edits the PDF: results are stored
/// beside the book as `ocr/page-0001.json` (lines with positions, for search)
/// and folded into `pages/page-0001.txt` (what Codex reads).
public enum ScannedPageOCR {
    /// Fewer extractable characters than this marks a page as scanned.
    public static let minimumTextLength = 20

    public static func needsOCR(_ page: PDFPage) -> Bool {
        (page.string ?? "").trimmingCharacters(in: .whitespacesAndNewlines).count < minimumTextLength
    }

    /// Recognizes Chinese and English text on one page. Lines keep Vision's
    /// reading order, which follows columns better than sorting by position.
    public static func recognize(page: PDFPage, languages: [String] = ["zh-Hans", "en-US"]) throws -> [OCRLine] {
        let display = page.bounds(for: .cropBox).applying(page.transform(for: .cropBox)).standardized
        guard display.width > 0, display.height > 0 else { return [] }
        // About 200 dpi, bounded for very large pages.
        let scale = min(200.0 / 72.0, 6000 / max(display.width, display.height))
        let width = Int(ceil(display.width * scale)), height = Int(ceil(display.height * scale))
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return [] }
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.scaleBy(x: scale, y: scale)
        page.draw(with: .cropBox, to: context)
        guard let image = context.makeImage() else { return [] }

        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = true
        request.recognitionLanguages = languages
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        // Vision's normalized boxes share the display space's bottom-left origin.
        let toPage = page.transform(for: .cropBox).inverted()
        return (request.results ?? []).compactMap { observation in
            guard let candidate = observation.topCandidates(1).first else { return nil }
            let text = candidate.string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            let box = observation.boundingBox
            let displayRect = CGRect(x: box.minX * display.width, y: box.minY * display.height,
                                     width: box.width * display.width, height: box.height * display.height)
            return OCRLine(text: text, rect: PageRect(displayRect.applying(toPage).standardized))
        }
    }

    public static func linesURL(bookDirectory: URL, pageIndex: Int) -> URL {
        bookDirectory.appendingPathComponent("ocr", isDirectory: true)
            .appendingPathComponent(String(format: "page-%04d.json", pageIndex + 1))
    }

    public static func loadLines(bookDirectory: URL, pageIndex: Int) -> [OCRLine]? {
        guard let data = try? Data(contentsOf: linesURL(bookDirectory: bookDirectory, pageIndex: pageIndex)) else { return nil }
        return try? JSONDecoder().decode([OCRLine].self, from: data)
    }

    /// Recognizes missing or damaged page results and repairs their derived text
    /// from valid cached lines, so interrupted writes can resume without repeating
    /// OCR. Returns the number of recognized or repaired pages.
    @discardableResult
    public static func run(pdfURL: URL, bookDirectory: URL,
                           progress: @Sendable (Int, Int) -> Void = { _, _ in }) throws -> Int {
        guard let document = PDFDocument(url: pdfURL), !document.isLocked else { return 0 }
        let pagesDirectory = bookDirectory.appendingPathComponent("pages", isDirectory: true)
        func pageTextURL(_ index: Int) -> URL {
            pagesDirectory.appendingPathComponent(String(format: "page-%04d.txt", index + 1))
        }
        let pending = (0..<document.pageCount).filter { index in
            guard let page = document.page(at: index), needsOCR(page) else { return false }
            guard let lines = loadLines(bookDirectory: bookDirectory, pageIndex: index) else { return true }
            let existing = try? String(contentsOf: pageTextURL(index), encoding: .utf8)
            return existing != pageText(lines, page: page, pageIndex: index)
        }
        guard !pending.isEmpty else { return 0 }
        try FileManager.default.createDirectory(at: bookDirectory.appendingPathComponent("ocr", isDirectory: true),
                                                withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: pagesDirectory, withIntermediateDirectories: true)
        var done = 0
        for index in pending {
            if Task.isCancelled { break }
            guard let page = document.page(at: index) else { continue }
            let lines: [OCRLine]
            if let cached = loadLines(bookDirectory: bookDirectory, pageIndex: index) {
                lines = cached
            } else {
                lines = try recognize(page: page)
                // Keep the expensive recognition as a reusable checkpoint. If
                // the following text write fails, retry can repair it from here.
                let encoded = try JSONEncoder().encode(lines)
                try encoded.write(to: linesURL(bookDirectory: bookDirectory, pageIndex: index), options: .atomic)
            }
            try pageText(lines, page: page, pageIndex: index)
                .write(to: pageTextURL(index), atomically: true, encoding: .utf8)
            done += 1
            progress(done, pending.count)
        }
        return done
    }

    private static func pageText(_ lines: [OCRLine], page: PDFPage, pageIndex: Int) -> String {
        let header = "PDF 第 \(pageIndex + 1) 页；原始页标签：\(page.label ?? String(pageIndex + 1))（扫描页，文字由 OCR 识别，可能有误）"
        let body = lines.isEmpty ? "本页没有识别到文字。请使用用户提供的页面截图。" : lines.map(\.text).joined(separator: "\n")
        return header + "\n\n" + body
    }
}
