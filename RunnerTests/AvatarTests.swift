import Testing
@testable import Runner

struct AvatarTests {
    private func grid(_ seed: String) -> String { String(Avatar.cells(for: seed).map { $0 ? "#" : "." }) }

    @Test func hueMatchesTheDesktopWidget() {
        #expect(Avatar.hue(for: "coder") == .accent)
        #expect(Avatar.hue(for: "reviewer") == .fixed(1))
        #expect(Avatar.hue(for: "human") == .warning)
        #expect(Avatar.hue(for: "lead") == .fixed(0))
        #expect(Avatar.hue(for: "qa") == .fixed(3))
        let dark = TerminalThemeID.runner.avatar, light = TerminalThemeID.runnerLight.avatar
        #expect(dark.color(for: "reviewer") == 0xc792ea)
        #expect(dark.color(for: "lead") == 0xff8a4c)
        #expect(dark.color(for: "qa") == 0x62d9f5)
        #expect(dark.color(for: "coder") == 0x00ff9c)
        #expect(dark.color(for: "human") == 0xffb020)
        #expect(light.color(for: "reviewer") == 0x7c3aed)
        #expect(light.color(for: "coder") == 0x007e51)
        #expect(light.color(for: "human") == 0x9a620b)
    }
    @Test func cellsFollowTheSeedsHash() {
        #expect(grid("coder") == ".#.#..###.##.####.###.#.#")
        #expect(grid("reviewer") == ".#.#.##.##.....#.#.#..#..")
        #expect(grid("human") == "#.#.#.###.##.##.###.#.#.#")
    }
    @Test(arguments: ["coder", "reviewer", "lead", "human", "", "a-very-long-handle"])
    func everyGridIsMirrored(_ seed: String) {
        let cells = Avatar.cells(for: seed)
        #expect(cells.count == 25)
        for row in 0..<5 {
            #expect(cells[row * 5] == cells[row * 5 + 4])
            #expect(cells[row * 5 + 1] == cells[row * 5 + 3])
        }
        #expect(cells.contains(true))
    }
    @Test func cornerRadiusScalesWithAFloor() {
        #expect(Avatar.cornerRadius(12) == 4)
        #expect(Avatar.cornerRadius(20) == 5)
        #expect(Avatar.cornerRadius(28) == 6)
        #expect(Avatar.cornerRadius(30) == 7)
    }
}
