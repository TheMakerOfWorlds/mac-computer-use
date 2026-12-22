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
    static let unavailable = Self(metadata: .object(["status": .string("unavailable")]), compactText: "OCR unavailable")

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

/// Match only trusted, freshly captured pixels in one observation session.
struct OCRImageKey: Hashable, Sendable {
    let session: UUID
    let epoch: UInt64
    let digest: String
    let width: Int
    let height: Int

    init(session: UUID, epoch: UInt64, image: ImagePayload) {
        self.session = session
        self.epoch = epoch
        digest = image.sha256.count == 64 && image.dataBase64 != nil ? image.sha256 : UUID().uuidString
        width = image.width
        height = image.height
    }
}

/// Bound Vision work before decoding pixels. OCR is optional, so excess requests
/// still receive the normal observation without queuing more screenshots.
actor ScreenshotOCRPool {
    static let shared = ScreenshotOCRPool()
    private struct Job {
        let task: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<ScreenshotOCR, Error>]
    }
    private var jobs: [OCRImageKey: Job] = [:]
    private let recognize: @Sendable (ImagePayload) async throws -> ScreenshotOCR

    init(recognize: @escaping @Sendable (ImagePayload) async throws -> ScreenshotOCR = ScreenshotOCR.recognize) {
        self.recognize = recognize
    }

    func read(_ image: ImagePayload, key: OCRImageKey) async throws -> ScreenshotOCR {
        try Task.checkCancellation()
        let id = UUID()
        let result: ScreenshotOCR = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if let job = jobs[key] {
                    guard !job.task.isCancelled, job.waiters.count < 8 else {
                        return continuation.resume(returning: .unavailable)
                    }
                    jobs[key]?.waiters[id] = continuation
                    return
                }
                guard jobs.count < 2 else { return continuation.resume(returning: .unavailable) }
                let task = Task {
                    let outcome: Result<ScreenshotOCR, Error>
                    do { outcome = .success(try await recognize(image)) }
                    catch { outcome = .failure(error) }
                    if let job = jobs.removeValue(forKey: key) {
                        for waiter in job.waiters.values { waiter.resume(with: outcome) }
                    }
                }
                jobs[key] = Job(task: task, waiters: [id: continuation])
            }
        } onCancel: {
            Task { await self.cancel(key, id) }
        }
        try Task.checkCancellation()
        return result
    }

    private func cancel(_ key: OCRImageKey, _ id: UUID) {
        guard let waiter = jobs[key]?.waiters.removeValue(forKey: id) else { return }
        waiter.resume(throwing: CancellationError())
        // Keep the slot until Vision actually exits, even if cancellation is slow.
        if jobs[key]?.waiters.isEmpty == true { jobs[key]?.task.cancel() }
    }
}
