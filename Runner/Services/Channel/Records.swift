import Foundation

struct Records: CustomStringConvertible {
    struct Receipt: Equatable, Sendable {
        let bytes: Int
        let cost: Int
    }
    struct Received: Equatable, Sendable {
        let data: Data
        let receipt: Receipt
    }

    private var transport: NoiseTransport
    private(set) var sendCredit = ChannelLimits.initialCredit
    private var receiveCredit = ChannelLimits.initialCredit
    private var owed = 0
    private var owedCost = 0
    private var inFlight: [(bytes: Int, cost: Int)] = []
    private var inFlightHead = 0
    private(set) var inFlightCost = 0
    private var incoming = Data()
    private var unappliedBytes = 0
    private var unappliedCost = 0
    private var outgoing: Data?
    private var offset = 0
    var description: String { "Records([redacted])" }
    var sending: Bool { outgoing != nil }
    var queuedBytes: Int { (outgoing?.count ?? 0) - offset }

    init(_ transport: NoiseTransport) { self.transport = transport }

    mutating func queue(_ message: Data) throws {
        guard message.count <= ChannelLimits.maxMessage, outgoing == nil else { throw ChannelReject.badHandshake }
        outgoing = message
        offset = 0
    }

    mutating func discardUnsentOutgoing() {
        if offset == 0 { outgoing = nil }
    }

    mutating func nextFrame() throws -> Data? {
        let record: Data
        if owed > 0 && (owed >= ChannelLimits.creditThreshold || owedCost >= ChannelLimits.creditThreshold) {
            let n = owed
            owed = 0
            owedCost = 0
            receiveCredit += n
            var amount = UInt32(n).bigEndian
            record = Data([2]) + withUnsafeBytes(of: &amount) { Data($0) }
        } else if let message = outgoing {
            let left = message.count - offset
            if left > 0 && sendCredit == 0 { return nil }
            let n = min(left, ChannelLimits.maxRecordBody, sendCredit)
            let cost = n + 1 + 16 + 1 + 64
            if inFlightCost + cost > ChannelLimits.maxInFlight { return nil }
            inFlight.append((n, cost))
            inFlightCost += cost
            let end = n == left
            record = Data([end ? 1 : 0]) + message.subdata(in: offset..<(offset + n))
            offset += n
            sendCredit -= n
            if end { outgoing = nil; offset = 0 }
        } else { return nil }
        return ChannelFrame.make(.data, try transport.sending.seal(record))
    }

    mutating func receive(_ frame: Data) throws -> Received? {
        let cost = frame.count + 64
        let ciphertext = try ChannelFrame.body(frame, kind: .data)
        let record = try transport.receiving.open(ciphertext)
        guard let kind = record.first else { throw ChannelReject.badHandshake }
        let bytes = Data(record.dropFirst())
        switch kind {
        case 0, 1:
            guard bytes.count <= receiveCredit, incoming.count + bytes.count <= ChannelLimits.maxMessage else {
                throw ChannelReject.badHandshake
            }
            receiveCredit -= bytes.count
            incoming += bytes
            if kind == 0 {
                owed += bytes.count
                owedCost += cost
                return nil
            }
            unappliedBytes += bytes.count
            unappliedCost += cost
            let message = incoming
            incoming = Data()
            return Received(data: message, receipt: Receipt(bytes: bytes.count, cost: cost))
        case 2:
            guard bytes.count == 4 else { throw ChannelReject.badHandshake }
            let n = bytes.reduce(0) { ($0 << 8) | Int($1) }
            guard n > 0, n <= ChannelLimits.initialCredit - sendCredit else { throw ChannelReject.badHandshake }
            sendCredit += n
            var remaining = n
            while inFlightHead < inFlight.count {
                let credited = min(remaining, inFlight[inFlightHead].bytes)
                inFlight[inFlightHead].bytes -= credited
                remaining -= credited
                if inFlight[inFlightHead].bytes > 0 { break }
                inFlightCost -= inFlight[inFlightHead].cost
                inFlightHead += 1
            }
            if inFlightHead > 0 && inFlightHead * 2 >= inFlight.count {
                inFlight.removeFirst(inFlightHead)
                inFlightHead = 0
            }
            return nil
        default: throw ChannelReject.badHandshake
        }
    }

    mutating func handled(_ receipt: Receipt) {
        let bytes = min(receipt.bytes, unappliedBytes)
        let cost = min(receipt.cost, unappliedCost)
        unappliedBytes -= bytes
        unappliedCost -= cost
        owed += bytes
        owedCost += cost
    }
}
