import AppKit
import PDFKit
import XCTest
import InkReadCore
@testable import InkReadPDF

final class PDFProcessingTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("InkReadPDFTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    /// A page that is only an image of text, like a scanned book page.
    private func scannedPDF(text: String) throws -> URL {
        let width = 1400, height = 360
        let context = try XCTUnwrap(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                              space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(gray: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        (text as NSString).draw(at: NSPoint(x: 60, y: 130),
                                withAttributes: [.font: NSFont.systemFont(ofSize: 96), .foregroundColor: NSColor.black])
        NSGraphicsContext.restoreGraphicsState()
        let image = NSImage(cgImage: try XCTUnwrap(context.makeImage()), size: NSSize(width: width, height: height))
        let document = PDFDocument()
        document.insert(try XCTUnwrap(PDFPage(image: image)), at: 0)
        let url = directory.appendingPathComponent("source.pdf")
        XCTAssertTrue(document.write(to: url))
        return url
    }

    func testAnnotatedExportWritesMarkersAndCommentsIntoACopyOnly() throws {
        let source = try scannedPDF(text: "Annotated")
        let bookID = UUID()
        let anchor = SourceAnchor(documentID: bookID, pageIndex: 0, rects: [PageRect(x: 60, y: 120, width: 500, height: 100)])
        let marker = ReadingAnnotation(documentID: bookID, anchor: anchor, style: .highlight, color: .green, body: "关键定义")
        let note = Note(documentID: bookID, title: "笔记", body: "正文", anchors: [anchor])
        let data = try XCTUnwrap(AnnotatedPDFExport.data(source: source, annotations: [marker], notes: [note]))

        let exported = try XCTUnwrap(PDFDocument(data: data)?.page(at: 0))
        let types = exported.annotations.compactMap(\.type)
        XCTAssertTrue(types.contains("Highlight"), "\(types)")
        XCTAssertEqual(types.filter { $0 == "Text" }.count, 2, "one comment for the marker, one for the note")
        XCTAssertTrue(exported.annotations.contains { $0.contents == "关键定义" })
        XCTAssertEqual(PDFDocument(url: source)?.page(at: 0)?.annotations.count, 0, "the library PDF stays untouched")
    }

    func testScannedPageIsRecognizedStoredAndNotRecognizedTwice() throws {
        let source = try scannedPDF(text: "InkRead OCR 2026")
        let page = try XCTUnwrap(PDFDocument(url: source)?.page(at: 0))
        XCTAssertTrue(ScannedPageOCR.needsOCR(page))
        let recognized: Int
        do {
            recognized = try ScannedPageOCR.run(pdfURL: source, bookDirectory: directory)
        } catch {
            throw XCTSkip("Vision text recognition is unavailable on this machine: \(error)")
        }
        XCTAssertEqual(recognized, 1)
        let lines = try XCTUnwrap(ScannedPageOCR.loadLines(bookDirectory: directory, pageIndex: 0))
        XCTAssertTrue(lines.map(\.text).joined(separator: " ").contains("InkRead"), "\(lines)")
        let bounds = page.bounds(for: .cropBox)
        XCTAssertTrue(lines.allSatisfy { bounds.insetBy(dx: -1, dy: -1).contains($0.rect.cgRect) }, "lines are in page space")
        let text = try String(contentsOf: directory.appendingPathComponent("pages/page-0001.txt"), encoding: .utf8)
        XCTAssertTrue(text.contains("OCR 识别") && text.contains("InkRead"))
        XCTAssertEqual(try ScannedPageOCR.run(pdfURL: source, bookDirectory: directory), 0, "finished pages are skipped")
    }

    func testOCRRetryRepairsMissingTextWriteFailuresAndDamagedJSON() throws {
        let source = try scannedPDF(text: "InkRead OCR recovery")
        let json = ScannedPageOCR.linesURL(bookDirectory: directory, pageIndex: 0)
        let text = directory.appendingPathComponent("pages/page-0001.txt")
        try FileManager.default.createDirectory(at: json.deletingLastPathComponent(), withIntermediateDirectories: true)
        let cached = [OCRLine(text: "Cached recovery sentinel", rect: PageRect(x: 60, y: 120, width: 500, height: 100))]
        let encoded = try JSONEncoder().encode(cached)
        try encoded.write(to: json, options: .atomic)

        XCTAssertEqual(try ScannedPageOCR.run(pdfURL: source, bookDirectory: directory), 1)
        XCTAssertTrue(try String(contentsOf: text, encoding: .utf8).contains("Cached recovery sentinel"),
                      "missing text is rebuilt from the cache, not recognized again from the image")
        XCTAssertEqual(try Data(contentsOf: json), encoded, "repair preserves the cached lines")

        try FileManager.default.removeItem(at: text)
        try FileManager.default.createDirectory(at: text, withIntermediateDirectories: true)
        try Data("block the derived text write".utf8).write(to: text.appendingPathComponent("block.txt"))
        XCTAssertThrowsError(try ScannedPageOCR.run(pdfURL: source, bookDirectory: directory))
        XCTAssertEqual(try Data(contentsOf: json), encoded, "a failed text write keeps the reusable checkpoint")
        try FileManager.default.removeItem(at: text)
        XCTAssertEqual(try ScannedPageOCR.run(pdfURL: source, bookDirectory: directory), 1)
        XCTAssertTrue(try String(contentsOf: text, encoding: .utf8).contains("Cached recovery sentinel"))

        try Data("{ corrupt JSON".utf8).write(to: json, options: .atomic)
        XCTAssertNil(ScannedPageOCR.loadLines(bookDirectory: directory, pageIndex: 0))
        XCTAssertEqual(try ScannedPageOCR.run(pdfURL: source, bookDirectory: directory), 1)
        let recovered = try XCTUnwrap(ScannedPageOCR.loadLines(bookDirectory: directory, pageIndex: 0))
        XCTAssertTrue(recovered.map(\.text).joined(separator: " ").contains("InkRead"),
                      "damaged JSON triggers actual recognition of the source image")
        XCTAssertTrue(try String(contentsOf: text, encoding: .utf8).contains("InkRead"),
                      "the stale derived text is replaced after recognizing the source")
        XCTAssertEqual(try ScannedPageOCR.run(pdfURL: source, bookDirectory: directory), 0)

        try JSONEncoder().encode([OCRLine]()).write(to: json, options: .atomic)
        try FileManager.default.removeItem(at: text)
        XCTAssertEqual(try ScannedPageOCR.run(pdfURL: source, bookDirectory: directory), 1)
        XCTAssertEqual(ScannedPageOCR.loadLines(bookDirectory: directory, pageIndex: 0), [],
                       "an empty but valid result is reusable and does not trigger recognition")
        XCTAssertTrue(try String(contentsOf: text, encoding: .utf8).contains("本页没有识别到文字"))
        XCTAssertEqual(try ScannedPageOCR.run(pdfURL: source, bookDirectory: directory), 0)
    }
}
