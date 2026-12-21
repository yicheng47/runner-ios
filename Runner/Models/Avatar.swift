import Foundation

/// The desktop's seeded pixel avatar (Runner `crates/runner-app/src/ui/avatar.rs`), so a handle looks the same on both.
enum Avatar {
    enum Hue: Equatable { case fixed(Int), accent, warning }

    struct Colors: Sendable {
        let fixed: [UInt]
        let accent: UInt
        let warning: UInt

        func color(for seed: String) -> UInt {
            switch Avatar.hue(for: seed) {
            case .fixed(let slot): fixed[slot]
            case .accent: accent
            case .warning: warning
            }
        }
    }

    private static let hues: [Hue] = [.fixed(0), .fixed(1), .fixed(2), .accent, .fixed(3), .fixed(4), .fixed(5), .fixed(6), .fixed(7)]
    private static let humanCells = [true, false, true, false, true, true, true, true, false, false, true, true, true, false, true]

    static func hue(for seed: String) -> Hue {
        seed == "human" ? .warning : hues[Int((fnv1a(seed) >> 16) % UInt32(hues.count))]
    }
    /// 25 cells, row by row: a 5×3 source grid mirrored to 5×5.
    static func cells(for seed: String) -> [Bool] {
        let hash = fnv1a(seed)
        var source = seed == "human" ? humanCells : (0..<15).map { hash & (1 << $0) != 0 }
        if !source.contains(true) { source[8] = true }
        return (0..<25).map { index in
            let column = index % 5
            return source[index / 5 * 3 + (column < 3 ? column : 4 - column)]
        }
    }
    static func cornerRadius(_ size: Double) -> Double { max(4, (size * 0.23).rounded()) }

    private static func fnv1a(_ seed: String) -> UInt32 {
        seed.utf8.reduce(0x811c9dc5) { ($0 ^ UInt32($1)) &* 0x01000193 }
    }
}
