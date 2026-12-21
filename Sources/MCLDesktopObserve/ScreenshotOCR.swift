import CoreGraphics
import Foundation
import ImageIO
import MCLContracts
import Vision

struct ScreenshotOCR: Sendable {
    let metadata: JSONValue
    let compactText: String

    private static let maxItems = 32
    private static let maxLabelBytes = 128
    private static let unavailable = Self(metadata: .object(["status": .string("unavailable")]), compactText: "OCR unavailable")

    static func recognize(_ image: ImagePayload) async throws -> Self {
        try Task.checkCancellation()
        guard let encoded = image.dataBase64, let data = Data(base64Encoded: encoded),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let pixels = CGImageSourceCreateImageAtIndex(source, 0, nil),
              pixels.width == image.width, pixels.height == image.height else { return unavailable }
        var request = RecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.automaticallyDetectsLanguage = true
        request.usesLanguageCorrection = false
        let observations: [RecognizedTextObservation]
        do {
            observations = try await request.perform(on: pixels, orientation: .up)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            try Task.checkCancellation()
            return unavailable
        }
        try Task.checkCancellation()
        let candidates = observations.compactMap { observation -> Candidate? in
            guard let best = observation.topCandidates(1).first else { return nil }
            return Candidate(text: best.string, confidence: best.confidence, bounds: observation.boundingBox)
        }
        return project(candidates, width: image.width, height: image.height)
    }

    struct Candidate {
        let text: String
        let confidence: Float
        let bounds: NormalizedRect
    }

    static func project(_ candidates: [Candidate], width: Int, height: Int) -> Self {
        let extent = CGRect(x: 0, y: 0, width: width, height: height)
        let lines = candidates.compactMap { candidate -> (box: CGRect, text: String, confidence: Float)? in
            let size = candidate.bounds.cgRect.size
            guard (0...1).contains(candidate.confidence), size.width > 0, size.height > 0 else { return nil }
            let pixels = candidate.bounds.toImageCoordinates(extent.size, origin: .upperLeft)
            guard [pixels.minX, pixels.minY, pixels.maxX, pixels.maxY].allSatisfy(\.isFinite) else { return nil }
            let box = pixels.intersection(extent)
            guard !box.isEmpty else { return nil }
            return (box.integral, candidate.text, candidate.confidence)
        }.sorted { ($0.box.minY, $0.box.minX) < ($1.box.minY, $1.box.minX) }

        var items: [JSONValue] = []
        var summary: [String] = []
        var truncated = false
        let separators = CharacterSet.whitespacesAndNewlines.union(.controlCharacters)
        for line in lines {
            var label = line.text.components(separatedBy: separators).filter { !$0.isEmpty }.joined(separator: " ")
            guard !label.isEmpty else { continue }
            guard items.count < maxItems else { truncated = true; break }
            if label.utf8.count > maxLabelBytes {
                var remaining = maxLabelBytes - "…".utf8.count
                label = String(label.prefix {
                    remaining -= $0.utf8.count
                    return remaining >= 0
                }) + "…"
                truncated = true
            }
            let box = line.box
            let x = Int64(box.midX), y = Int64(box.midY)
            items.append(.object([
                "text": .string(label),
                "confidence": .double((Double(line.confidence) * 100).rounded() / 100),
                "box": .array([box.minX, box.minY, box.width, box.height].map { .int(Int64($0)) }),
                "center": .object(["space": .string("image"), "x": .int(x), "y": .int(y)])
            ]))
            summary.append("  {space:image,x:\(x),y:\(y)} \(String(reflecting: label))")
        }
        let title = "OCR hints (top-left image pixels, no AX refs) \(items.count)" + (truncated ? " truncated" : "")
        return Self(metadata: .object([
            "status": .string("ok"), "space": .string("image"), "origin": .string("topLeft"),
            "items": .array(items), "truncated": .bool(truncated)
        ]), compactText: ([title] + summary).joined(separator: "\n"))
    }
}
