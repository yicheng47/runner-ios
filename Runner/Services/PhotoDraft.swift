import Observation
import UIKit

@MainActor @Observable final class PhotoDraft {
    struct Item: Identifiable {
        let id = UUID()
        var photo: PreparedPhoto?
        var preparing = true
    }
    struct Progress: Equatable {
        var item: Int
        var bytes: Int
        var total: Int
    }

    private(set) var items: [Item] = []
    private(set) var progress: Progress?
    private(set) var confirming = false
    private(set) var unconfirmed = false
    private(set) var failure: String?
    var notice: String?
    @ObservationIgnored private var batch: PhotoBatch?
    var locked: Bool { progress != nil || confirming }
    var remaining: Int { PreparedPhoto.maxCount - items.count }
    var total: Int { items.reduce(0) { $0 + ($1.photo?.data.count ?? 0) } }
    var preparing: Bool { items.contains(where: \.preparing) }
    var overTotal: Bool { total > PreparedPhoto.maxTotal }
    var ready: Bool {
        !items.isEmpty && !locked && !unconfirmed && !preparing && !overTotal &&
            items.allSatisfy { $0.photo != nil && $0.photo?.limit == nil }
    }

    func add(_ inputs: [PhotoInput]) {
        guard !locked, !unconfirmed else { return }
        guard inputs.count <= remaining else {
            notice = AppLocale.string("Remove a photo first. The limit is 8.")
            return
        }
        guard !inputs.isEmpty else { return }
        let slots = inputs.map { _ in Item() }
        items += slots
        failure = nil
        notice = nil
        Task { [weak self] in
            for (slot, input) in zip(slots, inputs) {
                guard self?.items.contains(where: { $0.id == slot.id }) == true else { continue }
                let data = await input.load()
                let name = input.name
                let result = await Task.detached(priority: .userInitiated) {
                    data.flatMap { PreparedPhoto.prepare($0, name: name) }
                }.value
                self?.finish(slot.id, result)
            }
        }
    }

    private func finish(_ id: UUID, _ photo: PreparedPhoto?) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        items[i].preparing = false
        items[i].photo = photo
        if photo == nil { announce(AppLocale.string("Choose a PNG, JPEG or HEIC photo.")) }
    }

    func shrink(_ id: UUID) {
        guard !locked, !unconfirmed, let i = items.firstIndex(where: { $0.id == id }),
              let photo = items[i].photo, !items[i].preparing else { return }
        items[i].preparing = true
        notice = nil
        Task { [weak self] in
            let copy = await Task.detached(priority: .userInitiated) {
                PreparedPhoto.prepare(photo.data, name: photo.name, smaller: true)
            }.value
            guard let self, items.contains(where: { $0.id == id }) else { return }
            finish(id, copy ?? photo)
            if copy == nil { notice = AppLocale.string("Couldn’t resize this photo.") }
        }
    }

    func remove(_ id: UUID) {
        guard !locked, !unconfirmed else { return }
        items.removeAll { $0.id == id }
        failure = nil
        notice = nil
    }

    func discard() {
        guard !locked else { return }
        items = []
        failure = nil
        unconfirmed = false
        notice = nil
    }

    func checkedDestination() { unconfirmed = false }

    func cancel(interrupted: Bool = false) {
        guard let batch, !confirming else { return }
        self.batch = nil
        progress = nil
        batch.cancel()
        if interrupted { fail(nil) }
    }

    private func fail(_ message: String?) {
        let text = message ?? AppLocale.string("Upload interrupted. Try again.")
        failure = text
        announce(text)
    }

    func deliver(
        on connection: any PhotoChannel, generation: UInt64, terminal: String? = nil,
        eligible: @escaping @MainActor () -> Bool,
        final: @escaping @Sendable (UInt64, [String]) -> Companion.ClientMessage,
        validate: (JSONValue) throws -> Bool
    ) async -> Bool {
        guard ready, eligible() else { return false }
        let photos = items.compactMap(\.photo)
        let current = PhotoBatch(connection: connection, generation: generation)
        batch = current
        failure = nil
        notice = nil
        progress = Progress(item: 1, bytes: 0, total: total)
        var dispatched = false
        defer {
            if batch === current {
                batch = nil
                progress = nil
                confirming = false
            }
        }
        do {
            try await current.stage(photos, terminal: terminal, eligible: eligible) { [weak self] item, bytes in
                guard let self, batch === current else { return }
                if progress?.item != item || bytes == 0 { announce(AppLocale.string("Uploading photo \(item) of \(photos.count)")) }
                progress?.item = item
                progress?.bytes = bytes
            }
            guard batch === current, eligible(), !Task.isCancelled else { throw CancellationError() }
            confirming = true
            progress = nil
            let ids = current.ids
            let reply = try await connection.submit(on: generation) { final($0, ids) }
            dispatched = true
            guard try validate(await reply.value) else { throw PhotoError.invalidReply }
            items = []
            announce(terminal == nil ? AppLocale.string("Photos posted") : Self.pasted(photos.count))
            return true
        } catch {
            let rejection = error as? ServiceFailure
            if dispatched && (rejection == nil || rejection?.code == "timeout") {
                unconfirmed = true
                announce(AppLocale.string("Delivery unconfirmed"))
            } else {
                current.cancel()
                if batch === current { fail(rejection?.message) }
            }
            return false
        }
    }

    static func pasted(_ count: Int) -> String {
        count == 1 ? AppLocale.string("Pasted 1 path") : AppLocale.string("Pasted \(count) paths")
    }

    private func announce(_ message: String) {
        UIAccessibility.post(notification: .announcement, argument: message)
    }
}

enum PhotoError: Error { case invalidReply }

@MainActor private final class PhotoBatch {
    let connection: any PhotoChannel
    let generation: UInt64
    private(set) var ids: [String] = []
    private var staging: Task<Void, Error>?
    private var pending: CheckedContinuation<JSONValue, Error>?

    init(connection: any PhotoChannel, generation: UInt64) {
        self.connection = connection
        self.generation = generation
    }

    func stage(_ photos: [PreparedPhoto], terminal: String?, eligible: @escaping @MainActor () -> Bool,
               progress: @escaping @MainActor (Int, Int) -> Void) async throws {
        let task = Task {
            var acknowledged = 0
            for (i, photo) in photos.enumerated() {
                guard eligible(), !Task.isCancelled else { throw CancellationError() }
                progress(i + 1, acknowledged)
                let startReply = try await connection.submit(on: generation) {
                    .uploadStart(.init(id: $0, name: photo.name, size: UInt64(photo.data.count),
                                       mediaType: photo.mediaType, terminalSession: terminal))
                }
                let start = try await waitForReply(startReply, starting: true).decode(Companion.UploadStartResult.self)
                ids.append(start.uploadId)
                guard start.chunkSize > 0 else { throw PhotoError.invalidReply }
                var offset = 0
                while offset < photo.data.count {
                    guard eligible(), !Task.isCancelled else { throw CancellationError() }
                    let end = min(photo.data.count, offset + min(Int(start.chunkSize), 65_536))
                    let chunk = Companion.TerminalBytes(photo.data.subdata(in: offset..<end))
                    let position = UInt64(offset)
                    let chunkReply = try await connection.submit(on: generation) {
                        .uploadChunk(.init(id: $0, uploadId: start.uploadId, offset: position, data: chunk))
                    }
                    guard try await waitForReply(chunkReply, starting: false) == .null else { throw PhotoError.invalidReply }
                    acknowledged += end - offset
                    progress(i + 1, acknowledged)
                    offset = end
                }
            }
        }
        staging = task
        defer { staging = nil }
        try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
    }

    // Release the composer immediately, but collect an in-flight start's ID for cleanup even after cancellation.
    private func waitForReply(_ reply: Task<JSONValue, Error>, starting: Bool) async throws -> JSONValue {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending = continuation
                Task {
                    let result = await reply.result
                    if let pending {
                        self.pending = nil
                        pending.resume(with: result)
                    } else if starting, let start = try? result.get().decode(Companion.UploadStartResult.self) {
                        _ = try? await connection.submit(on: generation) { .uploadCancel(.init(id: $0, uploadId: start.uploadId)) }
                    }
                }
            }
        } onCancel: {
            if !starting { reply.cancel() }
            Task { @MainActor in
                self.pending?.resume(throwing: CancellationError())
                self.pending = nil
            }
        }
    }

    func cancel() {
        staging?.cancel()
        let uploads = ids
        ids = []
        Task { [connection, generation] in
            for id in uploads {
                _ = try? await connection.submit(on: generation) { .uploadCancel(.init(id: $0, uploadId: id)) }
            }
        }
    }
}

struct PhotoInput {
    let name: String
    let load: @MainActor () async -> Data?
}
