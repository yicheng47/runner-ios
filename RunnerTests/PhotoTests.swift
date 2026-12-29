import ImageIO
import Testing
import UIKit
import UniformTypeIdentifiers
@testable import Runner

actor TestPhotoChannel: PhotoChannel {
    enum Fault { case none, zero, middle, timeout, reject, holdStart, holdFinal }
    let fault: Fault
    private(set) var sent: [Companion.ClientMessage] = []
    private var counter = 0
    private var generation: UInt64 = 1
    private var release: CheckedContinuation<Void, Never>?
    var waiting: Bool { release != nil }

    init(_ fault: Fault = .none) { self.fault = fault }
    func resume(replace: Bool = false) {
        if replace { generation += 1 }
        release?.resume()
        release = nil
    }

    func submit(on generation: UInt64, _ make: @Sendable (UInt64) -> Companion.ClientMessage) throws -> Task<JSONValue, Error> {
        guard self.generation == generation else { throw RouteFailure(state: .disconnected) }
        let request = make(UInt64(sent.count))
        sent.append(request)
        switch request {
        case .uploadStart:
            counter += 1
            let name = "id-\(counter)"
            return Task {
                if fault == .holdStart { await withCheckedContinuation { release = $0 } }
                return .object(["uploadId": .string(name), "chunkSize": .integer(fault == .zero ? 0 : 128)])
            }
        case .uploadChunk where fault == .middle && counter == 2:
            return Task { throw ServiceFailure(code: "failed", message: "Rejected") }
        case .terminalPasteUploads(let paste):
            return Task {
                if fault == .holdFinal { await withCheckedContinuation { release = $0 } }
                if fault == .timeout || fault == .reject { throw ServiceFailure(code: fault == .timeout ? "timeout" : "failed", message: "Test") }
                return .object(["count": .integer(Int64(paste.uploads.count))])
            }
        default: return Task { .null }
        }
    }
}

@MainActor struct PhotoTests {
    static func data(_ type: UTType = .png, orientation: Int = 1, width: Int = 40, height: Int = 20) throws -> Data {
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
        let image = try #require(context.makeImage())
        let output = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: orientation] as CFDictionary)
        try #require(CGImageDestinationFinalize(destination))
        return output as Data
    }

    @Test func supportedFormatsAndLimits() throws {
        let png = try Self.data()
        #expect(PreparedPhoto.prepare(png, name: "a")?.data == png)
        let jpeg = try Self.data(.jpeg)
        #expect(PreparedPhoto.prepare(jpeg, name: "b")?.data == jpeg)
        for type in [UTType.jpeg, .heic] {
            let rotated = try #require(PreparedPhoto.prepare(Self.data(type, orientation: 6), name: "photo.heic"))
            #expect(rotated.width == 20 && rotated.height == 40 && rotated.mediaType == "image/jpeg" && rotated.name == "photo.jpg")
        }
        #expect(PreparedPhoto.prepare(Data([0, 1]), name: "broken") == nil)
        #expect(PreparedPhoto.prepare(try Self.data(.tiff), name: "image") == nil)
        #expect(PreparedPhoto.limit(width: 16_384, height: 2048, bytes: 10_485_760) == nil)
        #expect(PreparedPhoto.limit(width: 16_385, height: 1, bytes: 1) != nil)
        #expect(PreparedPhoto.limit(width: 8283, height: 4051, bytes: 1) != nil)
        #expect(PreparedPhoto.limit(width: 1, height: 1, bytes: 10_485_761) != nil)
        #expect(PreparedPhoto.size(10_485_761) != PreparedPhoto.size(10_485_760))
        #expect(PreparedPhoto.size(33_554_433) != PreparedPhoto.size(33_554_432))
    }

    @Test func oversizedPhotoNeedsExplicitResize() throws {
        let source = try Self.data(.jpeg, orientation: 6, width: 8000, height: 6000)
        let photo = try #require(PreparedPhoto.prepare(source, name: "camera"))
        #expect(photo.limit != nil && source.count < PreparedPhoto.maxBytes)
        #expect(photo.data == source && photo.width == 6000 && photo.height == 8000)
        let copy = try #require(PreparedPhoto.prepare(photo.data, name: photo.name, smaller: true))
        #expect(copy.limit == nil && copy.width == 1920 && copy.height == 2560)
    }

    @Test func outOfOrderLocalLoadsPreserveSelectionOrder() async throws {
        let draft = PhotoDraft(), gate = AsyncGate(), data = try Self.data()
        draft.add([PhotoInput(name: "first") { await gate.wait(); return data }])
        draft.add([PhotoInput(name: "second") { data }])
        for _ in 0..<200 where draft.items[1].preparing { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!draft.ready && draft.items.first?.preparing == true && draft.items.last?.photo?.name == "second.png")
        await gate.release()
        for _ in 0..<200 where draft.preparing { try await Task.sleep(for: .milliseconds(5)) }
        #expect(draft.ready && draft.items.map { $0.photo?.name } == ["first.png", "second.png"])
    }

    func prepared(_ count: Int = 2) async throws -> PhotoDraft {
        let draft = PhotoDraft(), data = try Self.data()
        draft.add((1...count).map { i in PhotoInput(name: "p\(i)") { data } })
        #expect(!draft.ready)
        for _ in 0..<300 where draft.preparing { try await Task.sleep(for: .milliseconds(5)) }
        try #require(draft.ready)
        return draft
    }

    func paste(_ draft: PhotoDraft, _ channel: TestPhotoChannel) async -> Bool {
        await draft.deliver(on: channel, generation: 1, terminal: "s", eligible: { true }) {
            .terminalPasteUploads(.init(id: $0, session: "s", uploads: $1))
        } validate: { try $0.decode(Companion.TerminalPasteUploadsResult.self).count == 2 }
    }

    @Test func orderedBatchAndCleanup() async throws {
        for fault in [TestPhotoChannel.Fault.none, .zero, .middle, .reject, .timeout] {
            let draft = try await prepared(), channel = TestPhotoChannel(fault)
            let success = await paste(draft, channel)
            #expect(success == (fault == .none))
            #expect(draft.items.isEmpty == success)
            #expect(draft.unconfirmed == (fault == .timeout))
            let expected = fault == .zero ? 1 : fault == .middle || fault == .reject ? 2 : 0
            for _ in 0..<100 where await channel.sent.filter({ $0.requestName == "uploadCancel" }).count < expected {
                try await Task.sleep(for: .milliseconds(2))
            }
            let sent = await channel.sent
            let starts = sent.compactMap { if case .uploadStart(let start) = $0 { return start }; return nil as Companion.UploadStartRequest? }
            #expect(starts.allSatisfy { $0.terminalSession == "s" })
            #expect(starts.map(\.name) == (fault == .zero ? ["p1.png"] : ["p1.png", "p2.png"]))
            #expect(sent.filter { $0.requestName == "uploadCancel" }.count == expected)
            let finals = sent.compactMap { if case .terminalPasteUploads(let final) = $0 { return final.uploads }; return nil as [String]? }
            #expect(finals == (fault == .zero || fault == .middle ? [] : [["id-1", "id-2"]]))
            #expect(!sent.contains { $0.requestName == "input" })
        }
    }

    @Test(arguments: [false, true]) func cancellationDuringStart(replace: Bool) async throws {
        let draft = try await prepared(), channel = TestPhotoChannel(.holdStart)
        let task = Task { await paste(draft, channel) }
        for _ in 0..<200 where !(await channel.waiting) { try await Task.sleep(for: .milliseconds(3)) }
        #expect(draft.locked && draft.progress?.bytes == 0)
        draft.add([PhotoInput(name: "stale") { nil }])
        #expect(draft.notice == nil)
        #expect(await !paste(draft, channel))
        draft.cancel()
        await channel.resume(replace: replace)
        #expect(await !task.value)
        #expect(draft.ready)
        for _ in 0..<100 where (await channel.sent).count < (replace ? 1 : 2) { try await Task.sleep(for: .milliseconds(2)) }
        #expect(await channel.sent.map(\.requestName) == (replace ? ["uploadStart"] : ["uploadStart", "uploadCancel"]))
    }
}

extension PhotoTests {
    @Test func pausedTerminalRejectsTypingReturnCompositionAndShortcuts() {
        let responder = TerminalKeyboardResponder()
        responder.inputAllowed = true
        var bytes: [UInt8] = []
        var forwarded = false
        responder.onInput = { bytes += $0 }
        responder.onKey = { _, _ in forwarded = true }
        responder.insertText("before")
        let before = responder.document
        responder.paused = true
        responder.insertText("\n")
        responder.deleteBackward()
        responder.setMarkedText("hello", selectedRange: .init(location: 5, length: 0))
        responder.forwardKey(UIKeyCommand(input: "c", modifierFlags: .control, action: #selector(TerminalKeyboardResponder.forwardKey(_:))))
        responder.replace(TerminalTextRange(NSRange(location: 0, length: 1)), withText: "x")
        #expect(responder.document == before && !forwarded)
        responder.paused = false
        responder.insertText("after")
        #expect(String(decoding: bytes, as: UTF8.self) == "beforeafter")
    }

    @Test func mixedClipboardPrefersImage() throws {
        let board = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: board.name) }
        let png = try Self.data()
        board.items = [[UTType.png.identifier: png, UTType.utf8PlainText.identifier: "caption"]]
        var inputs: [PhotoInput] = []
        #expect(PhotoInput.pasteImage({ inputs = $0 }, from: board))
        #expect(inputs.count == 1)
        board.string = "plain"
        #expect(!PhotoInput.pasteImage({ _ in Issue.record("Unexpected photo") }, from: board))
    }
}

private actor ImageChannel: PhotoChannel {
    let data: Data
    private(set) var requests: [Companion.AttachmentFetchRequest] = []
    private var pending: CheckedContinuation<Void, Never>?
    var waiting: Bool { pending != nil }
    var hold = false

    init(data: Data) { self.data = data }
    func holdNext() { hold = true }
    func resume() { pending?.resume(); pending = nil }
    func submit(on generation: UInt64, _ make: @Sendable (UInt64) -> Companion.ClientMessage) throws -> Task<JSONValue, Error> {
        guard case .attachmentFetch(let request) = make(1) else { throw PhotoError.invalidReply }
        requests.append(request)
        return Task {
            if hold {
                hold = false
                await withCheckedContinuation { pending = $0 }
            }
            let start = Int(request.offset), end = min(start + 100, data.count)
            let chunk = Companion.AttachmentFetchResult(totalBytes: UInt64(data.count), offset: request.offset,
                data: .init(data.subdata(in: start..<end)), eof: end == data.count, mediaType: "image/png")
            return try CompanionFixtures.json(chunk)
        }
    }
}

extension PhotoTests {
    @Test func validatesAttachmentOffsetsLengthAndEndMarker() throws {
        func chunk(_ total: UInt64, _ offset: UInt64, _ count: Int, _ eof: Bool) -> Companion.AttachmentFetchResult {
            .init(totalBytes: total, offset: offset, data: .init(Data(repeating: 1, count: count)), eof: eof, mediaType: nil)
        }
        for bad in [chunk(0, 0, 0, true), chunk(1, 0, 0, false), chunk(1, 0, 2, true), chunk(1, 0, 1, false),
                    chunk(2, 0, 1, true), chunk(2, 1, 1, true), chunk(65_537, 0, 65_537, true),
                    chunk(10_485_761, 0, 1, false)] {
            var buffer = AttachmentBuffer()
            #expect(throws: PhotoError.self) { try buffer.append(bad) }
        }
        var buffer = AttachmentBuffer()
        try buffer.append(chunk(10_485_760, 0, 65_536, false))
        #expect(throws: PhotoError.self) { try buffer.append(chunk(65_537, 65_536, 1, true)) }
    }

    @Test func fetchedPhotosUseHostIndicesAndEvictAndIgnoreLateWrites() async throws {
        let data = try Self.data(), channel = ImageChannel(data: data)
        let cache = FeedImages(budget: data.count)
        let mission = MissionID(host: MockData.mac, local: "m")
        let key = FeedImageKey(mission: mission, event: "e", index: 7, variant: .thumbnail)
        let full = FeedImageKey(mission: mission, event: "e", index: 7, variant: .original)
        #expect(try await cache.load(key, on: channel, generation: 1) == data)
        let first = await channel.requests
        #expect(first.allSatisfy { $0.eventId == "e" && $0.index == 7 && $0.maxBytes == 65_536 && $0.variant == .thumbnail })
        _ = try await cache.load(key, on: channel, generation: 1)
        #expect(await channel.requests == first)
        _ = try await cache.load(full, on: channel, generation: 1)
        _ = try await cache.load(key, on: channel, generation: 1)
        #expect(await channel.requests.count == first.count * 3)
        cache.clear()
        await channel.holdNext()
        let task = Task { try await cache.load(key, on: channel, generation: 1) }
        for _ in 0..<200 where !(await channel.waiting) { try await Task.sleep(for: .milliseconds(5)) }
        cache.clear()
        await channel.resume()
        await #expect(throws: CancellationError.self) { try await task.value }
        let before = await channel.requests.count
        _ = try await cache.load(key, on: channel, generation: 1)
        #expect(await channel.requests.count > before)
        cache.clear()
        await #expect(throws: PhotoError.self) {
            try await cache.load(key, on: ImageChannel(data: Data([0, 1])), generation: 1)
        }
    }

    @Test func loadedImagesRemainAvailableAcrossRouteChangesUntilCacheRelease() async throws {
        let account = try await MockAccount([.init(id: MockData.mac, name: "Mac", features: ["postAttachments"])]).start()
        defer { account.finish() }
        let host = try #require(account.hosts.computer(MockData.mac))
        let channel = account.connection(MockData.mac)
        let mission = MissionID(host: MockData.mac, local: "m")
        let data = try Self.data(), images = ImageChannel(data: data)
        let keys = [Companion.AttachmentVariant.thumbnail, .original].map {
            FeedImageKey(mission: mission, event: "e", index: 5, variant: $0)
        }
        var welcome = Companion.Welcome(version: 1, name: "Mac", runnerVersion: "1", platform: "macos", features: ["postAttachments"])
        welcome.channelGeneration = 1
        await channel.push(.welcome(welcome))
        #expect(host.photoGeneration == 1)
        for key in keys { _ = try await host.feedImages.load(key, on: images, generation: 1) }
        let requests = await images.requests
        await channel.event(.routeSwitching)
        #expect(host.photoGeneration == nil && keys.allSatisfy { host.feedImages.cached($0) == data })
        welcome.channelGeneration = 2
        await channel.event(.routeSwitched(.relay, nil, welcome))
        #expect(host.photoGeneration == 2)
        for key in keys { #expect(try await host.feedImages.load(key, on: images, generation: 2) == data) }
        #expect(await images.requests == requests)
        host.releaseCachedState()
        #expect(keys.allSatisfy { host.feedImages.cached($0) == nil })
    }

    @Test func eightReadyItemsAndNoSilentSubset() async throws {
        let draft = try await prepared(8)
        draft.add([PhotoInput(name: "extra") { nil }])
        #expect(draft.remaining == 0 && draft.items.count == 8 && draft.notice != nil)
        draft.remove(draft.items[2].id)
        draft.add([PhotoInput(name: "broken") { Data() }])
        for _ in 0..<200 where draft.preparing { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!draft.ready)
        let channel = TestPhotoChannel()
        #expect(await !paste(draft, channel))
        #expect(await channel.sent.isEmpty)
    }
}

extension PhotoTests {
    @Test func terminalPasteLeavesDraftAndSendsNoReturnUntilCompose() async throws {
        let connection = MockConnection(scripted: true)
        let terminal = TerminalSession(id: "s", connection: connection)
        terminal.connectionChanged(.connected)
        terminal.attach(columns: 100, rows: 30)
        terminal.receive(try CompanionFixtures.host("snapshot_final"), applied: AppliedMessage())
        terminal.receive(.resized(.init(session: "s", seq: 10, cols: 100, rows: 30, controller: .you)), applied: AppliedMessage())
        terminal.draft = "check these"
        terminal.draftSelection = NSRange(location: 2, length: 3)
        let data = try Self.data()
        terminal.photos.add([PhotoInput(name: "1") { data }, PhotoInput(name: "2") { data }])
        for _ in 0..<200 where terminal.photos.preparing { try await Task.sleep(for: .milliseconds(5)) }
        await connection.hold("uploadChunk")
        let task = Task { await terminal.pastePhotos(generation: 0, eligible: { true }) }
        for _ in 0..<200 where await connection.held == nil { try await Task.sleep(for: .milliseconds(5)) }
        #expect(terminal.photos.locked)
        terminal.compose("no", allowed: true)
        terminal.send([13], allowed: true)
        terminal.send([27, 91, 65], allowed: true)
        await connection.release()
        #expect(await task.value)
        #expect(terminal.draft == "check these" && terminal.draftSelection == NSRange(location: 2, length: 3))
        await connection.expectInputs([], from: terminal)
        terminal.compose(terminal.draft, allowed: terminal.canInput)
        await connection.expectInputs(["check these\r"], from: terminal)
        #expect(await connection.messages.filter { $0.requestName == "terminalPasteUploads" }.count == 1)
    }
}

extension PhotoTests {
    @Test func retryStartsFreshAndConfirmationCannotBeCancelled() async throws {
        let retry = TestPhotoChannel(.middle), draft = try await prepared()
        #expect(await !paste(draft, retry))
        #expect(await paste(draft, retry))
        let uploads = await retry.sent.compactMap { message -> [String]? in
            if case .terminalPasteUploads(let request) = message { return request.uploads }
            return nil
        }
        #expect(uploads == [["id-3", "id-4"]])

        let delayed = TestPhotoChannel(.holdFinal), pending = try await prepared()
        let send = Task { await paste(pending, delayed) }
        for _ in 0..<200 where !(await delayed.waiting) { try await Task.sleep(for: .milliseconds(5)) }
        pending.cancel()
        #expect(pending.locked && pending.confirming)
        #expect(await !paste(pending, delayed))
        await delayed.resume()
        #expect(await send.value)
        #expect(await delayed.sent.filter { $0.requestName == "terminalPasteUploads" }.count == 1)
    }

    @Test func inclusiveBatchLimitAfterPreparation() async throws {
        let png = try Self.data()
        func padded(_ size: Int) -> Data { png + Data(repeating: 0, count: size - png.count) }
        let eight = padded(8 * 1_048_576)
        let draft = PhotoDraft()
        draft.add((1...4).map { i in PhotoInput(name: "\(i)") { eight } })
        for _ in 0..<300 where draft.preparing { try await Task.sleep(for: .milliseconds(5)) }
        #expect(draft.ready && draft.total == 33_554_432)
        draft.remove(draft.items[0].id)
        draft.add([PhotoInput(name: "larger") { eight + Data([0]) }])
        for _ in 0..<300 where draft.preparing { try await Task.sleep(for: .milliseconds(5)) }
        #expect(!draft.ready && draft.overTotal && draft.total == 33_554_433)
        draft.shrink(draft.items[0].id)
        #expect(!draft.ready)
        for _ in 0..<300 where draft.preparing { try await Task.sleep(for: .milliseconds(5)) }
        #expect(draft.ready && !draft.overTotal)
    }

    #if targetEnvironment(simulator)
    @Test func cameraUnavailableOffersLibraryWithoutLosingSelection() async throws {
        let draft = try await prepared()
        let sources = PhotoSources()
        sources.choose(camera: true, limit: draft.remaining)
        for _ in 0..<100 where !sources.cameraUnavailable { try await Task.sleep(for: .milliseconds(5)) }
        #expect(sources.cameraUnavailable && sources.request == nil)
        sources.choose(camera: false, limit: draft.remaining)
        #expect(sources.request?.limit == 6 && draft.items.count == 2)
    }
    #endif

    @Test func dismissedPickerCannotPopulateAnotherDraft() {
        let sources = PhotoSources()
        sources.choose(camera: false, limit: 3)
        let previous = sources.request!
        sources.invalidate()
        sources.choose(camera: false, limit: 1)
        sources.finish(previous, [PhotoInput(name: "stale") { nil }]) { _ in Issue.record("Accepted old picker") }
        #expect(sources.request?.limit == 1)
        let dismissed = sources.request!
        sources.request = nil
        sources.finish(dismissed, [PhotoInput(name: "stale") { nil }]) { _ in Issue.record("Accepted dismissed picker") }
    }
}
