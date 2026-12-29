import Foundation
import ImageIO
import Observation

struct FeedImageKey: Hashable, Sendable {
    let mission: MissionID
    let event: String
    let index: UInt32
    let variant: Companion.AttachmentVariant
}

struct AttachmentBuffer {
    private var total: UInt64?
    private(set) var data = Data()
    var offset: UInt64 { UInt64(data.count) }

    mutating func append(_ chunk: Companion.AttachmentFetchResult) throws {
        let bytes = chunk.data.data
        guard chunk.totalBytes > 0, chunk.totalBytes <= PreparedPhoto.maxBytes,
              total == nil || total == chunk.totalBytes, offset == chunk.offset,
              !bytes.isEmpty, bytes.count <= 65_536, offset + UInt64(bytes.count) <= chunk.totalBytes,
              chunk.eof == (offset + UInt64(bytes.count) == chunk.totalBytes) else { throw PhotoError.invalidReply }
        total = chunk.totalBytes
        data.append(bytes)
    }
}

@MainActor @Observable final class FeedImages {
    private(set) var epoch = 0
    @ObservationIgnored private var cache: [FeedImageKey: Data] = [:]
    @ObservationIgnored private var order: [FeedImageKey] = []
    @ObservationIgnored private var active = 0
    @ObservationIgnored private var queue: [(UUID, CheckedContinuation<Void, Error>)] = []
    private let budget: Int

    init(budget: Int = 32 * 1_048_576) { self.budget = budget }

    func cached(_ key: FeedImageKey) -> Data? { cache[key] }

    func clear() {
        epoch += 1
        cache.removeAll()
        order.removeAll()
        for (_, waiter) in queue { waiter.resume(throwing: CancellationError()) }
        queue.removeAll()
    }

    private func reserve() async throws {
        if active < 3 { active += 1; return }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { queue.append((id, $0)) }
        } onCancel: {
            Task { @MainActor in
                if let i = self.queue.firstIndex(where: { $0.0 == id }) {
                    self.queue.remove(at: i).1.resume(throwing: CancellationError())
                }
            }
        }
    }

    private func release() {
        if queue.isEmpty { active -= 1 } else { queue.removeFirst().1.resume() }
    }

    func load(_ key: FeedImageKey, on channel: any PhotoChannel, generation: UInt64) async throws -> Data {
        let token = epoch
        if let hit = cache[key] { return hit }
        // The selected original bypasses the thumbnail queue.
        if key.variant == .thumbnail { try await reserve() }
        defer { if key.variant == .thumbnail { release() } }
        var buffer = AttachmentBuffer()
        while true {
            guard !Task.isCancelled, token == epoch else { throw CancellationError() }
            let offset = buffer.offset
            let reply = try await channel.submit(on: generation) {
                .attachmentFetch(.init(id: $0, mission: key.mission.local, eventId: key.event,
                                       index: key.index, variant: key.variant, offset: offset))
            }
            let value = try await withTaskCancellationHandler { try await reply.value } onCancel: { reply.cancel() }
            let chunk = try value.decode(Companion.AttachmentFetchResult.self)
            try buffer.append(chunk)
            if chunk.eof { break }
        }
        let data = buffer.data
        let valid = await Task.detached(priority: key.variant == .original ? .userInitiated : .utility) {
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  CGImageSourceGetStatus(source) == .statusComplete,
                  PreparedPhoto.thumbnail(source, side: 128) != nil else { return false }
            return CGImageSourceGetStatusAtIndex(source, 0) == .statusComplete
        }.value
        guard !Task.isCancelled, token == epoch else { throw CancellationError() }
        guard valid else { throw PhotoError.invalidReply }
        cache[key] = data
        order.removeAll { $0 == key }
        order.append(key)
        while order.count > 128 || cache.values.reduce(0, { $0 + $1.count }) > budget {
            cache.removeValue(forKey: order.removeFirst())
        }
        return data
    }
}
