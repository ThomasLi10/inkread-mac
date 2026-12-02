import AppKit
import PDFKit
import InkReadCore

public extension NSColor {
    /// "F8CE46"-style sRGB hex as stored in the library; invalid values fall back to yellow.
    static func inkReadHex(_ string: String) -> NSColor {
        let cleaned = string.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard cleaned.count == 6, let value = UInt32(cleaned, radix: 16) else { return .systemYellow }
        return NSColor(srgbRed: CGFloat((value >> 16) & 255) / 255,
                       green: CGFloat((value >> 8) & 255) / 255,
                       blue: CGFloat(value & 255) / 255, alpha: 1)
    }
}

public extension PageRect {
    init(_ rect: CGRect) {
        self.init(x: rect.origin.x, y: rect.origin.y, width: rect.width, height: rect.height)
    }
    var cgRect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}

/// The PDF markup for one stored rectangle, shared by the live reader and by
/// exported copies so both draw a marker the same way.
public enum PDFMarkup {
    public static func annotation(rect: CGRect, style: ReadingAnnotation.Style, color: NSColor) -> PDFAnnotation {
        let subtype: PDFAnnotationSubtype
        switch style {
        case .highlight: subtype = .highlight
        case .underline: subtype = .underline
        case .box: subtype = .square
        }
        let annotation = PDFAnnotation(bounds: rect, forType: subtype, withProperties: nil)
        annotation.color = color.withAlphaComponent(style == .highlight ? 0.35 : 1)
        if style == .box {
            annotation.interiorColor = nil
            let border = PDFBorder()
            border.lineWidth = 1.5
            annotation.border = border
        } else {
            // PDFKit's native markup quads use a Z order relative to
            // the annotation origin, preserving each selected text line.
            annotation.quadrilateralPoints = [
                NSValue(point: NSPoint(x: 0, y: rect.height)),
                NSValue(point: NSPoint(x: rect.width, y: rect.height)),
                NSValue(point: .zero), NSValue(point: NSPoint(x: rect.width, y: 0))
            ]
        }
        return annotation
    }
}

/// A copy of a book's PDF with the reader's markers and notes written in as
/// standard PDF annotations, readable in Preview or any PDF reader. The
/// library's own PDF is never modified.
public enum AnnotatedPDFExport {
    public static func data(source: URL, annotations: [ReadingAnnotation], notes: [Note]) -> Data? {
        guard let document = PDFDocument(url: source), !document.isLocked else { return nil }
        for item in annotations {
            guard let page = document.page(at: item.anchor.pageIndex) else { continue }
            let rects = item.anchor.rects.map(\.cgRect).filter { $0.width > 0 && $0.height > 0 }
            for rect in rects {
                let markup = PDFMarkup.annotation(rect: rect, style: item.style, color: .inkReadHex(item.color.hex))
                markup.userName = "墨读"
                if !item.body.isEmpty { markup.contents = item.body }
                page.addAnnotation(markup)
            }
            if !item.body.isEmpty, let first = rects.first {
                page.addAnnotation(comment(item.body, near: first))
            }
        }
        for note in notes {
            for anchor in note.anchors where anchor.documentID == note.documentID {
                guard let page = document.page(at: anchor.pageIndex) else { continue }
                let target = anchor.rects.first?.cgRect
                    ?? CGRect(x: page.bounds(for: .cropBox).minX + 24, y: page.bounds(for: .cropBox).maxY - 48, width: 1, height: 1)
                page.addAnnotation(comment(note.title + "\n\n" + note.body, near: target))
            }
        }
        return document.dataRepresentation()
    }

    /// A sticky-note comment just left of the marked text, opened from its icon.
    private static func comment(_ text: String, near rect: CGRect) -> PDFAnnotation {
        let icon = CGRect(x: max(0, rect.minX - 22), y: rect.maxY - 18, width: 18, height: 18)
        let annotation = PDFAnnotation(bounds: icon, forType: .text, withProperties: nil)
        annotation.contents = text
        annotation.userName = "墨读"
        annotation.iconType = .comment
        annotation.color = .systemYellow
        return annotation
    }
}
