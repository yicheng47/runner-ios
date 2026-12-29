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

enum TerminalScrollRoute {
    case history, wheel, arrows
}

struct TerminalScrollMotion {
    private var remainder: CGFloat = 0
    private var direction: FloatingPointSign?
    private var arrowCredit = 3.0
    private var lastArrowTime: TimeInterval?
    private var lastWheelStep: TimeInterval?
    private var coastDeadline: TimeInterval?
    private var coastRemaining = 12
    var isCoasting: Bool { coastDeadline != nil }

    mutating func coast(at time: TimeInterval) -> Bool {
        if isCoasting { return true }
        // UIKit can retain velocity through a stationary hold before lift.
        guard let lastWheelStep, time - lastWheelStep <= 0.08 else { return false }
        coastDeadline = time + 0.18
        return true
    }

    mutating func move(delta: CGFloat, rowHeight: CGFloat, route: TerminalScrollRoute, at time: TimeInterval) -> (lines: Int, reversed: Bool, finished: Bool) {
        guard route != .history, rowHeight.isFinite, rowHeight > 0, delta.isFinite, delta != 0 else { return (0, false, false) }
        let reversed = direction != nil && direction != delta.sign
        if let coastDeadline, time >= coastDeadline || reversed { return (0, reversed, true) }
        if reversed { remainder = 0; lastWheelStep = nil }
        direction = delta.sign
        remainder += delta / rowHeight
        let whole = (abs(remainder) + 1e-9).rounded(.down)
        let sign = delta < 0 ? -1 : 1
        remainder -= CGFloat(sign) * whole
        var count = Int(min(whole, 64))
        if route == .arrows {
            if let lastArrowTime { arrowCredit = min(3, arrowCredit + max(0, time - lastArrowTime) * 24) }
            lastArrowTime = time
            count = min(count, Int(arrowCredit))
            arrowCredit -= Double(count)
        } else if isCoasting {
            count = min(count, coastRemaining)
            coastRemaining -= count
        } else if count > 0 {
            lastWheelStep = time
        }
        return (sign * count, reversed, coastRemaining == 0)
    }
}
