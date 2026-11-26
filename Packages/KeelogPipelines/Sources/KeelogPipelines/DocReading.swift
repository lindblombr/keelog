import Foundation
import CoreGraphics
import ImageIO
import KeelogDomain
import KeelogKeychain
import PDFKit
import Vision
import os

/// Document reading (architecture §6 hop `Pipe->>Read`, design L1/FR-3):
/// **text-layer first** — PDFKit per-page extraction with character counts;
/// a document whose pages average below ``imageOnlyCharsPerPageThreshold``
/// characters is treated as image-only, rasterized at 150 dpi and read with
/// on-device Vision OCR (`VNRecognizeTextRequest`, `.accurate`, revision 3
/// when supported). Rasterized PNGs are also what feeds the provider's
/// vision mode; a provider with the `pdf` flag gets the original bytes
/// instead (capability routing lives in `InvoiceExtraction`).
///
/// No UI frameworks (AppKit/UIKit) in this package — rasterization draws
/// each `PDFPage` into a bitmap `CGContext` and PNG-encodes via ImageIO.
public enum DocReading {
    /// "≈0 characters" operationalized (design L1): a document averaging
    /// fewer printable characters per page than this is image-only.
    public static let imageOnlyCharsPerPageThreshold = 20

    /// Raster resolution for the vision/OCR fallback (architecture card:
    /// 150 dpi is enough for printed invoice text and keeps payloads sane).
    public static let rasterDPI = 150

    private static let log = Logger(subsystem: "com.keelog.app", category: "extract")

    // MARK: - Types

    /// One page's extracted text (1-based `pageNumber`, documents are
    /// 1-based everywhere the user sees a page number — FR-3/§5.1 gold).
    public struct ReadPage: Sendable, Equatable {
        public var pageNumber: Int
        /// Extracted text (text layer or OCR), trimmed.
        public var text: String
        /// Printable characters in ``text`` (the L1 routing measurement).
        public var charCount: Int
        /// True when the text came from on-device OCR instead of the layer.
        public var fromOCR: Bool

        public init(pageNumber: Int, text: String, charCount: Int? = nil, fromOCR: Bool) {
            self.pageNumber = pageNumber
            self.text = text
            self.charCount = charCount ?? text.trimmingCharacters(in: .whitespacesAndNewlines).count
            self.fromOCR = fromOCR
        }
    }

    /// A rasterized page, PNG-encoded, ready for a vision-mode request.
    public struct RasterizedPage: Sendable, Equatable {
        public var pageNumber: Int
        public var pngData: Data

        public init(pageNumber: Int, pngData: Data) {
            self.pageNumber = pageNumber
            self.pngData = pngData
        }
    }

    /// The outcome of reading one stored document.
    public struct DocumentReading: Sendable {
        public var pages: [ReadPage]
        /// PDFKit page count / 1 for image files.
        public var pageCount: Int
        /// True when pages carry a usable text layer (L1 cheap path).
        public var usesTextLayer: Bool
        /// True when Vision OCR contributed text (either mode).
        public var usedOCR: Bool

        public init(pages: [ReadPage], usesTextLayer: Bool, usedOCR: Bool) {
            self.pages = pages
            self.pageCount = pages.count
            self.usesTextLayer = usesTextLayer
            self.usedOCR = usedOCR
        }

        public var averageCharsPerPage: Double {
            guard pageCount > 0 else { return 0 }
            return Double(pages.reduce(0) { $0 + $1.charCount }) / Double(pageCount)
        }

        /// The full-document prompt text: per-page blocks the model can
        /// cite pages from ("Page 3: …"), used by text-mode calls and the
        /// Vision-only path.
        public var promptText: String {
            pages.map { "Page \($0.pageNumber):\n\($0.text)" }
                .joined(separator: "\n\n")
        }
    }

    // MARK: - Read

    /// Read a stored document. PDFs get the text-layer pass first; image
    /// files (and text-poor PDFs) get Vision OCR. Never throws for "couldn't
    /// read" — an empty/failed read surfaces as `pages` with empty text so
    /// the pipeline can decide between vision-mode and a visible failure.
    public static func read(fileURL: URL, mime: String) -> DocumentReading {
        if mime.lowercased() == "application/pdf" {
            return readPDF(fileURL: fileURL)
        }
        // FR-2 image types: one "page", OCR only (nothing has a text layer).
        let ocr = ocrText(pngData: try? Data(contentsOf: fileURL))
        let page = ReadPage(pageNumber: 1, text: ocr ?? "", fromOCR: ocr != nil)
        return DocumentReading(pages: [page], usesTextLayer: false, usedOCR: ocr != nil)
    }

    static func readPDF(fileURL: URL) -> DocumentReading {
        guard let pdf = PDFDocument(url: fileURL) else {
            Self.log.warning("PDFDocument could not open the stored file")
            return DocumentReading(pages: [ReadPage(pageNumber: 1, text: "", fromOCR: false)],
                                   usesTextLayer: false, usedOCR: false)
        }
        var pages: [ReadPage] = []
        pages.reserveCapacity(pdf.pageCount)
        for index in 0..<pdf.pageCount {
            let text = pdf.page(at: index)?.string ?? ""
            pages.append(ReadPage(pageNumber: index + 1, text: text.trimmingCharacters(in: .whitespacesAndNewlines), fromOCR: false))
        }
        let average = Double(pages.reduce(0) { $0 + $1.charCount }) / Double(max(1, pages.count))
        guard average < Double(imageOnlyCharsPerPageThreshold) else {
            return DocumentReading(pages: pages, usesTextLayer: true, usedOCR: false)
        }
        // Text-poor: rasterize + OCR per page, keeping any stray layer text.
        var usedOCR = false
        var ocrPages: [ReadPage] = []
        ocrPages.reserveCapacity(pages.count)
        for raster in rasterizePDF(fileURL: fileURL) {
            let ocr = ocrText(pngData: raster.pngData)
            if ocr != nil { usedOCR = true }
            let layerText = pages.first { $0.pageNumber == raster.pageNumber }?.text ?? ""
            let text = ocr.map { layerText.isEmpty ? $0 : layerText + "\n" + $0 } ?? layerText
            ocrPages.append(ReadPage(pageNumber: raster.pageNumber, text: text, fromOCR: !layerText.isEmpty ? false : ocr != nil))
        }
        if ocrPages.isEmpty { ocrPages = pages }
        return DocumentReading(pages: ocrPages, usesTextLayer: false, usedOCR: usedOCR)
    }

    // MARK: - Rasterization (150 dpi PNG per page)

    /// Rasterize each PDF page at ``rasterDPI``. Returns nothing for unreadable
    /// files (callers surface "couldn't read" states, never partial rasters).
    public static func rasterizePDF(fileURL: URL, dpi: Int = rasterDPI) -> [RasterizedPage] {
        guard let pdf = PDFDocument(url: fileURL) else { return [] }
        let scale = CGFloat(dpi) / 72.0
        var out: [RasterizedPage] = []
        out.reserveCapacity(pdf.pageCount)
        for index in 0..<pdf.pageCount {
            guard let page = pdf.page(at: index) else { continue }
            let box = page.bounds(for: .mediaBox)
            let width = max(1, Int((box.width * scale).rounded()))
            let height = max(1, Int((box.height * scale).rounded()))
            guard let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { continue }
            context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.scaleBy(x: scale, y: scale)
            context.translateBy(x: -box.origin.x, y: -box.origin.y)
            page.draw(with: .mediaBox, to: context)
            guard let image = context.makeImage(),
                  let png = pngData(from: image) else { continue }
            out.append(RasterizedPage(pageNumber: index + 1, pngData: png))
        }
        return out
    }

    static func pngData(from image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data, "public.png" as CFString, 1, nil
        ) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return data as Data
    }

    // MARK: - Vision OCR (architecture §2: VNRecognizeTextRequest rev 3)

    /// On-device OCR of PNG page data. nil when the bytes aren't a readable
    /// image; "" is a legitimate "nothing recognized" result.
    public static func ocrText(pngData: Data?) -> String? {
        guard let pngData, let image = cgImage(fromPNG: pngData) else { return nil }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        // revision 3 is in-baseline for the macOS 14 target (docs/02 §2).
        request.revision = VNRecognizeTextRequestRevision3
        request.recognitionLanguages = ["en-US"]
        request.usesLanguageCorrection = true
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
        } catch {
            Self.log.warning("Picture-text fallback failed: \(Self.redact(String(describing: error)), privacy: .public)")
            return nil
        }
        let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
        return lines.joined(separator: "\n")
    }

    static func cgImage(fromPNG data: Data) -> CGImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    static func redact(_ message: String) -> String {
        // OCR error strings carry no secrets; redact anyway (CONTEXT rule 5).
        SecretRedaction.shared.redact(message)
    }
}
