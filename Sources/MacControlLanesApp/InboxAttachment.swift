import Foundation
import ImageIO
import MCLContracts
import PDFKit
import UniformTypeIdentifiers

enum InboxAttachment {
    static func render(_ value: JSONValue, fields: [String: JSONValue]) throws -> MCPCallResult {
        guard fields["op"] == .string("files"), fields["part"] != nil,
              let encoded = value["data"]?.stringValue,
              let data = Data(base64Encoded: encoded), data.count <= 8 * 1024 * 1024 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let offset = fields["offset"]?.intValue ?? 0
        if value["format"] == .string("pdf") {
            guard let document = PDFDocument(data: data), !document.isLocked else {
                return .text("Locked or invalid PDF.", isError: true)
            }
            guard offset < document.pageCount else { return .text("No more PDF pages.") }
            let end = min(document.pageCount, offset + 40)
            let query = fields["q"]?.stringValue
            for i in offset..<end {
                guard let page = document.page(at: i) else { continue }
                let text = page.string ?? ""
                var next = i + 1 < document.pageCount ? " [next offset=\(i + 1)]" : ""
                if let query {
                    guard let hit = text.range(of: query, options: .caseInsensitive) else { continue }
                    let lo = text.index(hit.lowerBound, offsetBy: -80, limitedBy: text.startIndex) ?? text.startIndex
                    let hi = text.index(hit.upperBound, offsetBy: 120, limitedBy: text.endIndex) ?? text.endIndex
                    return .text("Page \(i + 1)\(next)\n\(text[lo..<hi])")
                }
                if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let rect = page.bounds(for: .mediaBox)
                    guard rect.width.isFinite, rect.height.isFinite, rect.width > 0, rect.height > 0 else { break }
                    let scale = 1200 / max(rect.width, rect.height)
                    let preview = page.thumbnail(of: CGSize(width: rect.width * scale, height: rect.height * scale), for: .mediaBox)
                    guard let image = preview.cgImage(forProposedRect: nil, context: nil, hints: nil) else { break }
                    return thumbnail(image, label: "Page \(i + 1)\(next)")
                }
                if text.utf8.count > 12000 { next += " [truncated; use q to find text]" }
                return .text("Page \(i + 1)\(next)\n" + String(decoding: text.utf8.prefix(12000), as: UTF8.self))
            }
            return .text(end < document.pageCount ? "No match. [next offset=\(end)]" : "No matching PDF text.")
        }
        guard value["format"] == .string("image"), let source = CGImageSourceCreateWithData(data as CFData, nil),
              let size = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = size[kCGImagePropertyPixelWidth] as? Int, let height = size[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 100_000_000 / height,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 1200
              ] as CFDictionary) else { return .text("Cannot decode attachment.", isError: true) }
        return thumbnail(image, label: "Image preview")
    }

    private static func thumbnail(_ image: CGImage, label: String) -> MCPCallResult {
        let bytes = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(bytes, UTType.jpeg.identifier as CFString, 1, nil) else {
            return .text("Preview unavailable.", isError: true)
        }
        CGImageDestinationAddImage(writer, image, [kCGImageDestinationLossyCompressionQuality: 0.82] as CFDictionary)
        guard CGImageDestinationFinalize(writer), bytes.length < 2_000_000 else {
            return .text("Preview too large.", isError: true)
        }
        return MCPCallResult(content: [.text(label), .image(dataBase64: bytes.base64EncodedString(), mimeType: "image/jpeg")])
    }
}
