import Foundation

struct SessionPlacement: Sendable {
    enum Kind: Equatable, Sendable {
        case newTab
        case split(beside: String)
    }

    let session: String
    let tab: String
    let pane: String
    let project: String?
    let name: String
    let panes: Companion.ActionPane
    let kind: Kind

    init(session: String, project: String?) {
        self.session = session; self.project = project
        let tabID = Self.newID(), paneID = Self.newID()
        tab = tabID; pane = paneID
        name = ""
        panes = .leaf(paneID, session)
        kind = .newTab
    }

    init(session: String, tab: Companion.Tab, beside: String) {
        self.session = session; self.project = tab.project
        let paneID = Self.newID()
        self.tab = tab.id; self.pane = paneID
        self.name = tab.name
        self.panes = tab.panes.insertingRight(session, beside: beside, newLeafID: paneID)
        self.kind = .split(beside: beside)
    }

    func request(_ id: UInt64) -> Companion.ClientMessage {
        .layout(.init(id: id, target: .init(kind: .tab, id: tab), project: project, name: name, panes: panes, shells: []))
    }

    private static let ulidAlphabet = Set("0123456789ABCDEFGHJKMNPQRSTVWXYZ".utf8)

    static func isULID(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        guard bytes.count == 26, (UInt8(ascii: "0")...UInt8(ascii: "7")).contains(bytes[0]) else { return false }
        return bytes.dropFirst().allSatisfy { ulidAlphabet.contains($0) }
    }

    static func newID() -> String {
        let milliseconds = UInt64(Date().timeIntervalSince1970 * 1_000)
        let bytes = (0..<6).map { UInt8(truncatingIfNeeded: milliseconds >> ((5 - $0) * 8)) } + (0..<10).map { _ in UInt8.random(in: .min ... .max) }
        let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ".utf8)
        var buffer: UInt32 = 0, bits = 2, result: [UInt8] = []
        for byte in bytes {
            buffer = (buffer << 8) | UInt32(byte); bits += 8
            while bits >= 5 { bits -= 5; result.append(alphabet[Int((buffer >> bits) & 31)]) }
            buffer &= (1 << bits) - 1
        }
        return String(decoding: result, as: UTF8.self)
    }
}
struct SessionPlacementFailure: LocalizedError {
    let placement: SessionPlacement
    let message: String
    var errorDescription: String? {
        switch placement.kind {
        case .newTab:
            AppLocale.string("The session started but could not be placed in Sessions. \(message) Retry places the same session.")
        case .split:
            AppLocale.string("The session started but could not be added to this tab. \(message) Retry places the same session.")
        }
    }
}
