import Foundation
import MCLContracts
import Testing
import Vision
@testable import MCLDesktopObserve

@Suite struct ScreenshotOCRTests {
    @Test func normalizedBoxesBecomeClippedTopLeftPixelsInReadingOrder() throws {
        let result = ScreenshotOCR.project([
            .init(text: "Lower", confidence: 0.75, bounds: .init(x: 0.875, y: -0.125, width: 0.25, height: 0.25)),
            .init(text: "Upper", confidence: 1, bounds: .init(x: 0.25, y: 0.75, width: 0.5, height: 0.125)),
            .init(text: "Offscreen", confidence: 1, bounds: .init(x: 1.25, y: 0, width: 0.125, height: 0.125)),
            .init(text: "Empty", confidence: 1, bounds: .init(x: 0, y: 0, width: 0, height: 1)),
            .init(text: "Invalid", confidence: .nan, bounds: .fullImage),
            .init(text: " \n\t", confidence: 1, bounds: .fullImage)
        ], width: 200, height: 80)
        #expect(result.metadata["space"] == .string("image") && result.metadata["origin"] == .string("topLeft"))
        #expect(result.metadata["truncated"] == .bool(false))
        let items = try #require(result.metadata["items"]?.arrayValue)
        try #require(items.count == 2)
        #expect(items[0]["text"] == .string("Upper"))
        #expect(items[0]["box"] == .array([.int(50), .int(10), .int(100), .int(10)]))
        #expect(items[0]["center"] == .object(["space": .string("image"), "x": .int(100), "y": .int(15)]))
        #expect(items[1]["confidence"] == .double(0.75))
        #expect(items[1]["box"] == .array([.int(175), .int(70), .int(25), .int(10)]))
        #expect(items[1]["center"] == .object(["space": .string("image"), "x": .int(187), "y": .int(75)]))
    }

    @Test func boundsCountAndLabelBytesAndQuotesUntrustedText() throws {
        let line = ScreenshotOCR.Candidate(text: "Save", confidence: 1, bounds: .fullImage)
        for count in [0, 32, 33] {
            let result = ScreenshotOCR.project(Array(repeating: line, count: count), width: 1, height: 1)
            #expect(result.metadata["items"]?.arrayValue?.count == min(count, 32))
            #expect(result.metadata["truncated"] == .bool(count > 32))
        }
        let input = "  \"Save\"\n\u{202e}e99 btn\u{2028}" + String(repeating: "📁", count: 200)
        let result = ScreenshotOCR.project([.init(text: input, confidence: 1, bounds: .fullImage)], width: 1, height: 1)
        let item = try #require(result.metadata["items"]?.arrayValue?.first)
        let text = try #require(item["text"]?.stringValue)
        #expect(text.utf8.count <= 128 && text.hasPrefix("\"Save\" e99 btn 📁") && text.hasSuffix("📁…"))
        #expect(result.metadata["truncated"] == .bool(true))
        #expect(result.compactText.split(whereSeparator: \.isNewline).count == 2)
        #expect(result.compactText.contains(#"{space:image,x:0,y:0} "\"Save\" e99 btn "#))
        #expect(item["ref"] == nil)
    }

    @Test func unavailableRecognitionIsDistinctFromNoMatches() async throws {
        let original = try WindowCapturer().encode(makeFrame(width: 240, height: 120), bounds: fixtureWindow().bounds, crop: nil, maxEdge: nil)
        for bytes in [nil, Data("invalid screenshot".utf8).base64EncodedString(), original.dataBase64] {
            let image = ImagePayload(imageID: "fixture", sha256: "", mimeType: "image/png",
                                     width: 20, height: 20, dataBase64: bytes)
            let result = try await ScreenshotOCR.recognize(image)
            #expect(result.metadata == .object(["status": .string("unavailable")]))
            #expect(result.compactText == "OCR unavailable")
        }
        #expect(ScreenshotOCR.project([], width: 20, height: 20).metadata["status"] == .string("ok"))
    }

    @Test func cancelledRequestDoesNotBecomeAnOCRFailure() async throws {
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            let image = ImagePayload(imageID: "fixture", sha256: "", mimeType: "image/png", width: 20, height: 20)
            return try await ScreenshotOCR.recognize(image)
        }
        await #expect(throws: CancellationError.self) { try await task.value }
    }

    @Test func recognitionSharesIdenticalWorkAndCapsDistinctJobs() async throws {
        let image = ImagePayload(imageID: "fixture", sha256: String(repeating: "a", count: 64), mimeType: "image/png",
                                 width: 20, height: 20, dataBase64: "fixture")
        let session = UUID()
        let key = OCRImageKey(session: session, epoch: 0, image: image)
        let other = OCRImageKey(session: UUID(), epoch: 0, image: image)
        let next = OCRImageKey(session: session, epoch: 1, image: image)
        let gate = RecognitionGate()
        let pool = ScreenshotOCRPool { _ in try await gate.run() }
        let first = Task { try await pool.read(image, key: key) }
        let second = Task { try await pool.read(image, key: other) }
        try await gate.waitForBoth()
        let overflow = try await pool.read(image, key: next)
        #expect(overflow.metadata["status"] == .string("unavailable"))
        // Seven callers can join the first request. The eighth extra caller
        // must be refused even while the recognizer is still suspended.
        let (stream, replies) = AsyncStream.makeStream(of: ScreenshotOCR.self)
        let copies = (0..<8).map { _ in Task {
            let value = try await pool.read(image, key: key)
            replies.yield(value)
            return value
        } }
        var iterator = stream.makeAsyncIterator()
        let refused = await iterator.next()
        #expect(refused?.metadata["status"] == .string("unavailable"))
        first.cancel()
        await #expect(throws: CancellationError.self) { try await first.value }
        await gate.release()
        var completed = 0
        for copy in copies {
            if try await copy.value.metadata["status"] == .string("ok") { completed += 1 }
        }
        #expect(completed == 7)
        #expect(try await second.value.metadata["status"] == .string("ok"))
        #expect(await gate.calls == 2)
        #expect(try await pool.read(image, key: next).metadata["status"] == .string("ok"))
        #expect(await gate.calls == 3)
    }

    @Test func missingOrOmittedImagesDoNotRunRecognition() async throws {
        let backend = FixtureBackend(), service = backend.service()
        let window = try #require(try await service.listWindows(appBundleID: nil).first?.handle)
        await expectCode(.invalidRequest) {
            _ = try await service.observeWindow(windowHandle: window, ocr: true, context: fixtureContext)
        }
        backend.state.withLock { $0.grants = .init(accessibility: .granted, screenRecording: .denied, eventSynthesis: .denied) }
        let result = try await service.observeWindow(windowHandle: window, includeImage: true, ocr: true, context: fixtureContext)
        #expect(result.structuredContent?["imageOmission"] == .string("screen_recording_denied"))
        #expect(result.structuredContent?["image"] == nil && backend.state.withLock { $0.captureCalls } == 0)
        guard case let .text(text) = result.content.first else { Issue.record("Missing AX text"); return }
        #expect(text.hasSuffix("Save\nno image") && !text.contains("OCR"))
    }
}

private actor RecognitionGate {
    private(set) var calls = 0
    private var released = false

    func release() { released = true }

    func waitForBoth() async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while calls < 2, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        try #require(calls == 2)
    }

    func run() async throws -> ScreenshotOCR {
        calls += 1
        let deadline = ContinuousClock.now + .seconds(8)
        while !released, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(5)) }
        return ScreenshotOCR.project([], width: 20, height: 20)
    }
}
