import Foundation
import CoreGraphics
import GhosttyTerminal

struct TerminalScrollDocument {
    let scrollbar: TerminalScrollbar
    let rowHeight: CGFloat
    let viewportHeight: CGFloat
    var maxRow: UInt64 { scrollbar.total > scrollbar.len ? scrollbar.total - scrollbar.len : 0 }
    var contentHeight: CGFloat { viewportHeight + CGFloat(maxRow) * rowHeight }
    func offset(for row: UInt64) -> CGFloat { CGFloat(min(row, maxRow)) * rowHeight }
    func row(at offset: CGFloat) -> UInt64 {
        guard rowHeight > 0, rowHeight.isFinite else { return 0 }
        return min(maxRow, UInt64(max(0, floor(offset / rowHeight))))
    }
}

struct TerminalScrollVelocityGain {
    static let baseGain = 1.5
    private var time: TimeInterval?
    private var speed: Double?
    private var direction = 0.0

    static func multiplier(speed: Double) -> Double {
        1 + min(1, max(0, (speed - 900) / 2600)) * 2.5
    }
    mutating func multiplier(delta: Double, at now: TimeInterval) -> Double {
        if delta != 0 {
            let nextDirection = delta.sign == .minus ? -1.0 : 1.0
            if direction != 0, nextDirection != direction { time = nil; speed = nil }
            direction = nextDirection
        }
        defer { time = now }
        guard let time, now > time else { return Self.multiplier(speed: speed ?? 0) }
        let sample = abs(delta) / (now - time)
        speed = speed.map { $0 * 0.7 + sample * 0.3 } ?? sample
        return Self.multiplier(speed: speed!)
    }
}

struct TerminalScrollTailCutoff {
    private var time: TimeInterval?
    private var speed: Double?

    mutating func shouldStop(delta: Double, at now: TimeInterval, rowHeight: Double) -> Bool {
        defer { time = now }
        guard let time, now > time else { return false }
        let sample = abs(delta) / (now - time)
        speed = speed.map { $0 * 0.7 + sample * 0.3 } ?? sample
        return speed! < 6 * rowHeight
    }
}

struct TerminalWheelBudget {
    static let reportsPerSecond = 60.0
    static let burstSeconds = 0.08
    private var tokens = reportsPerSecond * burstSeconds
    private var time: TimeInterval?

    mutating func clamp(_ rows: Double, at now: TimeInterval) -> Double {
        let capacity = Self.reportsPerSecond * Self.burstSeconds
        if let time { tokens = min(capacity, tokens + max(0, now - time) * Self.reportsPerSecond) }
        time = now
        let allowed = min(abs(rows), tokens)
        tokens -= allowed
        return rows < 0 ? -allowed : allowed
    }
}
