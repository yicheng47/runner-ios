import Foundation

struct TerminalByteStream {
    private enum Mode { case ground, escape, charset, csi, string(Bool), stringEscape(Bool) }
    private static let maxCSIBuffer = 512
    private var mode = Mode.ground
    private var repeatEligible = true
    private var privateCSI = false
    private var hasCSIIntermediate = false
    private var csiOverflowed = false
    private var downstreamInEscape = false
    private var pendingCSI: [UInt8] = []
    private(set) var inputModes = TerminalInputModes()
    private var resetSeen = false
    private var preceding: String?
    private var utf8: [UInt8] = []
    private var utf8Length = 0

    mutating func restorePreceding(_ value: String?) { preceding = value }
    mutating func takeReset() -> Bool {
        defer { resetSeen = false }
        return resetSeen
    }

    mutating func feed(_ bytes: ArraySlice<UInt8>, maxRepeat: Int) -> [UInt8] {
        var output: [UInt8] = []
        for byte in bytes {
            switch mode {
            case .ground:
                if byte == 27 { mode = .escape; utf8 = []; pendingCSI = [27]; csiOverflowed = false; continue }
                if byte >= 32 && byte != 127 { graphic(byte) }
                output.append(byte)
            case .escape:
                switch byte {
                case 91:
                    mode = .csi; repeatEligible = true; privateCSI = false; hasCSIIntermediate = false; csiOverflowed = false; downstreamInEscape = false
                    pendingCSI.append(91)
                case 27:
                    if csiOverflowed || downstreamInEscape { output += [27, 92]; csiOverflowed = false; downstreamInEscape = false }
                    pendingCSI = [27]
                case 24, 26:
                    output += pendingCSI; pendingCSI.removeAll(keepingCapacity: true); csiOverflowed = false; downstreamInEscape = false
                    output.append(byte); mode = .ground
                case 0..<32:
                    output.append(byte)
                default:
                    output += pendingCSI; pendingCSI.removeAll(keepingCapacity: true); csiOverflowed = false
                    output.append(byte)
                    switch byte {
                    case 40...43: mode = .charset; downstreamInEscape = false
                    case 93: mode = .string(true); downstreamInEscape = false
                    case 80, 88, 94, 95: mode = .string(false); downstreamInEscape = false
                    case 99: preceding = nil; inputModes = TerminalInputModes(); resetSeen = true; mode = .ground; downstreamInEscape = false
                    case 0x30...0x7e: mode = .ground; downstreamInEscape = false
                    default: downstreamInEscape = true
                    }
                }
            case .charset:
                mode = .ground
                output.append(byte)
            case .csi:
                if byte == 27 {
                    // Close any already-flushed CSI/ESC before buffering the new sequence so dropping it never strands Ghostty.
                    if csiOverflowed || downstreamInEscape { output += [27, 92]; csiOverflowed = false; downstreamInEscape = false }
                    pendingCSI = [27]; mode = .escape
                } else if byte == 24 || byte == 26 {
                    output += pendingCSI; pendingCSI.removeAll(keepingCapacity: true); csiOverflowed = false
                    output.append(byte); mode = .ground
                } else if (0x40...0x7e).contains(byte) {
                    if !csiOverflowed, byte == 98 && repeatEligible {
                        let first = pendingCSI.dropFirst(2).split(separator: 59, omittingEmptySubsequences: false).first ?? []
                        let count = min(maxRepeat, max(1, Int(String(bytes: first, encoding: .ascii) ?? "") ?? 1))
                        // REP uses the original scalar before the renderer maps its charset.
                        pendingCSI.removeAll(keepingCapacity: true)
                        output += [27, 92]
                        if let preceding { for _ in 0..<count { output += preceding.utf8 } }
                    } else if !csiOverflowed, privateCSI && !hasCSIIntermediate && (byte == 104 || byte == 108) {
                        finishPrivateModeCSI(byte: byte, output: &output)
                    } else {
                        output += pendingCSI; pendingCSI.removeAll(keepingCapacity: true)
                        output.append(byte)
                    }
                    csiOverflowed = false; mode = .ground
                } else if byte >= 32 {
                    if !csiOverflowed {
                        if !((48...57).contains(byte) || byte == 59) {
                            repeatEligible = false
                            if byte == 63 && pendingCSI.count == 2 && !hasCSIIntermediate { privateCSI = true }
                            else { hasCSIIntermediate = true }
                        }
                        pendingCSI.append(byte)
                        if pendingCSI.count >= Self.maxCSIBuffer {
                            output += pendingCSI; pendingCSI.removeAll(keepingCapacity: true)
                            csiOverflowed = true; repeatEligible = false
                        }
                    } else {
                        output.append(byte)
                    }
                } else {
                    output.append(byte)
                }
            case .string(let osc):
                if byte == 27 { mode = .stringEscape(osc) }
                else if byte == 24 || byte == 26 || osc && byte == 7 { mode = .ground }
                output.append(byte)
            case .stringEscape(let osc):
                if byte == 92 { mode = .ground }
                else if byte != 27 { mode = .string(osc) }
                output.append(byte)
            }
        }
        return output
    }

    private mutating func finishPrivateModeCSI(byte: UInt8, output: inout [UInt8]) {
        let paramBytes = pendingCSI.dropFirst(3)
        if byte == 104 {
            for value in paramBytes.split(separator: 59) {
                if let mode = Int(String(decoding: value, as: UTF8.self)) {
                    inputModes.set(mode, enabled: true)
                }
            }
            output += pendingCSI; pendingCSI.removeAll(keepingCapacity: true)
            output.append(byte)
            return
        }
        var kept: [ArraySlice<UInt8>] = []
        var dropped = false
        for value in paramBytes.split(separator: 59, omittingEmptySubsequences: false) {
            if let mode = Int(String(decoding: value, as: UTF8.self)), !inputModes.resetPrivateMode(mode) {
                dropped = true
            } else {
                kept.append(value)
            }
        }
        if dropped {
            if !kept.isEmpty {
                output += [27, 91, 63]
                for (index, value) in kept.enumerated() {
                    if index > 0 { output.append(59) }
                    output += value
                }
                output.append(byte)
            }
        } else {
            output += pendingCSI
            output.append(byte)
        }
        pendingCSI.removeAll(keepingCapacity: true)
    }

    private mutating func graphic(_ byte: UInt8) {
        if !utf8.isEmpty {
            if (0x80...0xbf).contains(byte) {
                utf8.append(byte)
                if utf8.count == utf8Length { preceding = String(bytes: utf8, encoding: .utf8); utf8 = [] }
                return
            }
            utf8 = []
        }
        if byte < 128 {
            preceding = String(UnicodeScalar(byte))
        } else if (0xc2...0xf4).contains(byte) {
            utf8 = [byte]; utf8Length = byte < 0xe0 ? 2 : byte < 0xf0 ? 3 : 4
        }
    }
}

struct TerminalOutputActivity: Equatable, Sendable {
    var lastSeq: UInt64 = 0
    var lastOutputSeq: UInt64 = 0
    var tuiReadySeq: UInt64 = 0
    var lastPaintSeq: UInt64 = 0
    var lastOutputAt: ContinuousClock.Instant? = nil
}

enum StartingTransitionPolicy {
    static let minVisible: Duration = .seconds(1)
    static let outputIdle: Duration = .milliseconds(400)
    static let hardTimeout: Duration = .seconds(10)
    static let pollInterval: Duration = .milliseconds(100)

    static func shouldSettle(
        elapsed: Duration,
        firstPaintSeen: Bool,
        tuiReadySeen: Bool,
        outputSeen: Bool,
        outputIdleFor: Duration?
    ) -> Bool {
        firstPaintSeen
            || elapsed >= hardTimeout
            || (outputSeen
                && !tuiReadySeen
                && elapsed >= minVisible
                && (outputIdleFor.map { $0 >= outputIdle } ?? false))
    }

    static func evaluateSettle(
        baselineSeq: UInt64,
        elapsed: Duration,
        activity: TerminalOutputActivity?,
        now: ContinuousClock.Instant
    ) -> Bool {
        let outputSeen = activity.map { $0.lastOutputSeq > baselineSeq } ?? false
        let firstPaintSeen = activity.map { $0.lastPaintSeq > baselineSeq } ?? false
        let tuiReadySeen = activity.map { $0.tuiReadySeq > baselineSeq } ?? false
        let outputIdleFor: Duration? = outputSeen ? activity?.lastOutputAt.map { last in
            now > last ? last.duration(to: now) : .zero
        } : nil
        return shouldSettle(
            elapsed: elapsed,
            firstPaintSeen: firstPaintSeen,
            tuiReadySeen: tuiReadySeen,
            outputSeen: outputSeen,
            outputIdleFor: outputIdleFor
        )
    }
}

/// Tracks output cadence and TUI-ready mode setup across companion snapshots and live output chunks so client-side
/// Starting transitions drive the 1 s + 400 ms non-TUI backstop and TUI-ready guard while Ghostty's applied viewport
/// (`readViewportText()`) remains the sole source of truth for visible paint. Allocated only during active Starting.
struct TerminalActivityTracker: Sendable {
    private enum Mode { case ground, escape, charset, csi, string(Bool), stringEscape(Bool) }
    private static let maxCSIBuffer = 512
    private static let maxColumns = 512
    private static let maxRows = 256
    private static let maxKittyStackDepth = 64

    private(set) var activity = TerminalOutputActivity()
    private var mode = Mode.ground
    private var csiBuffer: [UInt8] = []
    private var csiOverflowed = false
    private var utf8: [UInt8] = []
    private var utf8Expected = 0
    private var altScreen = false
    private var bracketedPaste = false
    private var mouseModes: Set<Int> = []
    private var focusInOut = false
    private var showCursor = true
    private var syncOutput = false
    private var colorSchemeReport = false
    private var kittyKeyboardStack: [Int] = []
    private var screenColumns = 120
    private var screenRows = 40
    private var cursorRow = 1
    private var cursorCol = 1
    private var sawVisibleGraphicInFeed = false
    private var sawTuiReadySignalInFeed = false

    private var isKittyKeyboardActive: Bool {
        (kittyKeyboardStack.last ?? 0) != 0
    }

    private var isTuiReady: Bool {
        altScreen
            || bracketedPaste
            || !mouseModes.isEmpty
            || focusInOut
            || !showCursor
            || syncOutput
            || colorSchemeReport
            || isKittyKeyboardActive
    }

    static func hasVisibleText(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            !scalar.properties.isWhitespace && scalar.properties.generalCategory != .control
        }
    }

    mutating func reset() {
        activity = TerminalOutputActivity()
        resetTerminalState()
    }

    @discardableResult
    mutating func applySnapshot<Bytes: RandomAccessCollection>(
        seq: UInt64,
        bytes: Bytes,
        split: Int,
        columns: Int = 120,
        rows: Int = 40,
        now: ContinuousClock.Instant = .now
    ) -> TerminalOutputActivity where Bytes.Element == UInt8, Bytes.Index == Int {
        updateBounds(columns: columns, rows: rows)
        let wasTuiReady = activity.lastSeq > 0 && seq >= activity.lastSeq && isTuiReady
        let previousOutputSeq: UInt64
        if seq < activity.lastSeq {
            activity = TerminalOutputActivity()
            previousOutputSeq = 0
        } else {
            previousOutputSeq = activity.lastOutputSeq
        }

        let clampedSplit = max(bytes.startIndex, min(bytes.startIndex + max(0, split), bytes.endIndex))
        resetTerminalState()
        parse(bytes[bytes.startIndex..<clampedSplit])
        sawTuiReadySignalInFeed = false
        parse(bytes[clampedSplit..<bytes.endIndex])

        let unfinishedTuiReady = sawTuiReadySignalInFeed
        let snapshotTuiReady = isTuiReady || unfinishedTuiReady
        let cursorMoved = cursorRow != 1 || cursorCol != 1
        let hasUnfinished = clampedSplit < bytes.endIndex
        let snapshotActive = !bytes.isEmpty && (snapshotTuiReady || sawVisibleGraphicInFeed || cursorMoved || hasUnfinished)

        activity.lastSeq = seq
        if seq > 0 && snapshotActive {
            activity.lastOutputSeq = max(activity.lastOutputSeq, seq)
            if seq > previousOutputSeq || activity.lastOutputAt == nil {
                activity.lastOutputAt = now
            }
            if (activity.tuiReadySeq == 0 || !wasTuiReady) && snapshotTuiReady {
                activity.tuiReadySeq = max(activity.tuiReadySeq, seq)
            }
        }
        return activity
    }

    @discardableResult
    mutating func applyOutput<Bytes: Sequence>(
        seq: UInt64,
        bytes: Bytes,
        columns: Int = 120,
        rows: Int = 40,
        now: ContinuousClock.Instant = .now
    ) -> TerminalOutputActivity where Bytes.Element == UInt8 {
        updateBounds(columns: columns, rows: rows)
        activity.lastSeq = seq
        let wasTuiReady = isTuiReady
        sawVisibleGraphicInFeed = false
        sawTuiReadySignalInFeed = false
        let sawBytes = parse(bytes)
        guard sawBytes else { return activity }

        if seq > 0 {
            activity.lastOutputSeq = max(activity.lastOutputSeq, seq)
            activity.lastOutputAt = now
            if sawTuiReadySignalInFeed || ((activity.tuiReadySeq == 0 || !wasTuiReady) && isTuiReady) {
                activity.tuiReadySeq = max(activity.tuiReadySeq, seq)
            }
        }
        return activity
    }

    @discardableResult
    mutating func applyResized(seq: UInt64, columns: Int? = nil, rows: Int? = nil) -> TerminalOutputActivity {
        if let columns, let rows {
            updateBounds(columns: columns, rows: rows)
        }
        activity.lastSeq = seq
        return activity
    }

    private mutating func updateBounds(columns: Int, rows: Int) {
        screenColumns = max(1, min(Self.maxColumns, columns))
        screenRows = max(1, min(Self.maxRows, rows))
        cursorRow = clampRow(cursorRow)
        cursorCol = clampCol(cursorCol)
    }

    private func clampRow(_ value: Int) -> Int {
        max(1, min(screenRows, value))
    }

    private func clampCol(_ value: Int) -> Int {
        max(1, min(screenColumns, value))
    }

    private mutating func resetTerminalState() {
        mode = .ground
        csiBuffer.removeAll(keepingCapacity: true)
        csiOverflowed = false
        utf8.removeAll(keepingCapacity: true)
        utf8Expected = 0
        altScreen = false
        bracketedPaste = false
        mouseModes.removeAll(keepingCapacity: true)
        focusInOut = false
        showCursor = true
        syncOutput = false
        colorSchemeReport = false
        kittyKeyboardStack.removeAll(keepingCapacity: true)
        cursorRow = 1
        cursorCol = 1
        sawVisibleGraphicInFeed = false
        sawTuiReadySignalInFeed = false
    }

    @discardableResult
    private mutating func parse<Bytes: Sequence>(_ bytes: Bytes) -> Bool where Bytes.Element == UInt8 {
        var sawBytes = false
        for byte in bytes {
            sawBytes = true
            switch mode {
            case .ground:
                if byte == 27 {
                    utf8.removeAll(keepingCapacity: true)
                    utf8Expected = 0
                    mode = .escape
                    continue
                }
                if byte == 10 || byte == 11 || byte == 12 {
                    cursorRow = clampRow(cursorRow + 1)
                    continue
                }
                if byte == 13 {
                    cursorCol = 1
                    continue
                }
                if byte == 8 {
                    cursorCol = clampCol(cursorCol - 1)
                    continue
                }
                if byte == 9 {
                    let nextTab = ((cursorCol - 1) / 8 + 1) * 8 + 1
                    cursorCol = clampCol(nextTab)
                    continue
                }
                if byte >= 32 && byte != 127 {
                    handleGraphic(byte)
                }
            case .escape:
                switch byte {
                case 91: // '[' CSI
                    mode = .csi
                    csiBuffer.removeAll(keepingCapacity: true)
                    csiOverflowed = false
                case 27:
                    mode = .escape
                case 24, 26:
                    mode = .ground
                case 0..<32:
                    break
                case 40...43:
                    mode = .charset
                case 93: // ']' OSC
                    mode = .string(true)
                case 80, 88, 94, 95: // DCS, SOS, PM, APC
                    mode = .string(false)
                case 99: // 'c' RIS full reset
                    resetTerminalState()
                case 0x30...0x7e:
                    mode = .ground
                default:
                    break
                }
            case .charset:
                mode = .ground
            case .csi:
                if byte == 27 {
                    csiBuffer.removeAll(keepingCapacity: true)
                    csiOverflowed = false
                    mode = .escape
                } else if byte == 24 || byte == 26 {
                    csiBuffer.removeAll(keepingCapacity: true)
                    csiOverflowed = false
                    mode = .ground
                } else if (0x40...0x7e).contains(byte) {
                    if !csiOverflowed {
                        finishCSI(final: byte)
                    }
                    csiBuffer.removeAll(keepingCapacity: true)
                    csiOverflowed = false
                    mode = .ground
                } else if byte >= 32 {
                    if !csiOverflowed {
                        if csiBuffer.count < Self.maxCSIBuffer {
                            csiBuffer.append(byte)
                        } else {
                            csiOverflowed = true
                        }
                    }
                }
            case .string(let osc):
                if byte == 27 {
                    mode = .stringEscape(osc)
                } else if byte == 24 || byte == 26 || (osc && byte == 7) {
                    mode = .ground
                }
            case .stringEscape(let osc):
                if byte == 92 { // '\' ST
                    mode = .ground
                } else if byte != 27 {
                    mode = .string(osc)
                }
            }
        }
        return sawBytes
    }

    private mutating func handleGraphic(_ byte: UInt8) {
        if !utf8.isEmpty {
            if (0x80...0xbf).contains(byte) {
                utf8.append(byte)
                if utf8.count == utf8Expected {
                    let text = String(decoding: utf8, as: UTF8.self)
                    utf8.removeAll(keepingCapacity: true)
                    utf8Expected = 0
                    if Self.hasVisibleText(text) { sawVisibleGraphicInFeed = true }
                    cursorCol = clampCol(cursorCol + 1)
                }
                return
            }
            utf8.removeAll(keepingCapacity: true)
            utf8Expected = 0
        }
        if byte < 128 {
            if byte > 32 { sawVisibleGraphicInFeed = true }
            cursorCol = clampCol(cursorCol + 1)
        } else if (0xc2...0xf4).contains(byte) {
            utf8 = [byte]
            utf8Expected = byte < 0xe0 ? 2 : byte < 0xf0 ? 3 : 4
        }
    }

    private mutating func finishCSI(final: UInt8) {
        let prefix: UInt8? = csiBuffer.first.flatMap { (0x3c...0x3f).contains($0) ? $0 : nil }
        let body = prefix == nil ? csiBuffer[...] : csiBuffer.dropFirst()

        switch (prefix, final) {
        case (63, 104), (63, 108): // CSI ? ... h / l (DECSET / DECRST)
            let enabled = final == 104
            for param in Self.parseParams(body) {
                switch param {
                case 47, 1047, 1049:
                    if enabled {
                        altScreen = true
                        cursorRow = 1
                        cursorCol = 1
                        sawTuiReadySignalInFeed = true
                    } else {
                        altScreen = false
                    }
                case 2004:
                    bracketedPaste = enabled
                    if enabled { sawTuiReadySignalInFeed = true }
                case 9, 1000, 1002, 1003:
                    if enabled {
                        mouseModes.insert(param)
                        sawTuiReadySignalInFeed = true
                    } else {
                        mouseModes.remove(param)
                    }
                case 1004:
                    focusInOut = enabled
                    if enabled { sawTuiReadySignalInFeed = true }
                case 25:
                    showCursor = enabled
                    if !enabled { sawTuiReadySignalInFeed = true }
                case 2026:
                    syncOutput = enabled
                    if enabled { sawTuiReadySignalInFeed = true }
                case 2031:
                    colorSchemeReport = enabled
                    if enabled { sawTuiReadySignalInFeed = true }
                default:
                    break
                }
            }
        case (nil, 72), (nil, 102): // CSI r;c H / f (CUP / HVP)
            let params = Self.parseOptionalParams(body)
            cursorRow = clampRow(params.first.flatMap { $0 } ?? 1)
            cursorCol = clampCol((params.count > 1 ? params[1] : nil) ?? 1)
        case (62, 117): // CSI > flags u (Kitty keyboard push)
            let flags = Self.parseParams(body).first ?? 0
            if kittyKeyboardStack.count >= Self.maxKittyStackDepth {
                kittyKeyboardStack.removeFirst()
            }
            kittyKeyboardStack.append(flags)
            if flags != 0 { sawTuiReadySignalInFeed = true }
        case (61, 117): // CSI = flags [; mode] u (Kitty keyboard set)
            let params = Self.parseParams(body)
            let flags = params.first ?? 0
            let mode = params.count > 1 ? params[1] : 1
            let current = kittyKeyboardStack.last ?? 0
            let next: Int
            switch mode {
            case 2: next = current | flags
            case 3: next = current & ~flags
            default: next = flags
            }
            if kittyKeyboardStack.isEmpty {
                kittyKeyboardStack.append(next)
            } else {
                kittyKeyboardStack[kittyKeyboardStack.count - 1] = next
            }
            if next != 0 { sawTuiReadySignalInFeed = true }
        case (60, 117): // CSI < [count] u (Kitty keyboard pop)
            let count = max(1, min(Self.maxKittyStackDepth, Self.parseClampedPositive(body, max: Self.maxKittyStackDepth)))
            kittyKeyboardStack.removeLast(min(count, kittyKeyboardStack.count))
        default:
            break
        }
    }

    private static func parseClampedPositive(_ slice: ArraySlice<UInt8>, max limit: Int) -> Int {
        guard let first = slice.split(separator: 59, omittingEmptySubsequences: false).first, !first.isEmpty else {
            return 1
        }
        return parseSaturatingInt(first, cap: limit) ?? 1
    }

    private static func parseParams(_ slice: ArraySlice<UInt8>) -> [Int] {
        guard !slice.isEmpty else { return [] }
        return slice.split(separator: 59, omittingEmptySubsequences: false).compactMap { part in
            guard !part.isEmpty else { return 0 }
            return parseSaturatingInt(part, cap: 65_535)
        }
    }

    private static func parseOptionalParams(_ slice: ArraySlice<UInt8>) -> [Int?] {
        guard !slice.isEmpty else { return [] }
        return slice.split(separator: 59, omittingEmptySubsequences: false).map { part in
            guard !part.isEmpty else { return nil }
            return parseSaturatingInt(part, cap: 65_535)
        }
    }

    private static func parseSaturatingInt(_ part: ArraySlice<UInt8>, cap: Int) -> Int? {
        var value = 0
        var sawDigit = false
        for byte in part {
            guard (48...57).contains(byte) else { return nil }
            sawDigit = true
            let digit = Int(byte - 48)
            if value >= cap {
                value = cap
            } else {
                value = min(cap, value * 10 + digit)
            }
        }
        return sawDigit ? value : nil
    }
}
