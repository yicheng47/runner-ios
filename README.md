# Runner for iPhone

[Runner](https://github.com/yicheng47/runner) runs terminal agents on your computer. This app lets you check what needs your attention, answer a crew’s questions, start a mission, or take control of a live terminal from your iPhone.

## Connect a computer

1. Install [Runner on your computer](https://github.com/yicheng47/runner/releases/latest) and enable remote access in Settings.
2. On your iPhone, choose **Pair a computer** and scan the QR code or paste the pairing link. You can connect over your local network or Tailscale without a Runner account.
3. Open **Sessions** and select a chat, mission, or shell. Use **Live** to send individual keys or **Draft** to compose a reply before sending it.

You can also sign in to find computers through Runner Hub and connect through Runner Relay. Each computer has its own pairing and route preferences. The phone and computer encrypt session traffic end to end.

## Build and test

The app targets iPhone with iOS 18 or later. Use Xcode 26 or newer with an iPhone simulator runtime and [XcodeGen](https://github.com/yonaskolb/XcodeGen). The first build downloads the Swift packages and the prebuilt Ghostty framework.

```sh
brew install xcodegen
git clone https://github.com/yicheng47/runner-ios.git
cd runner-ios
make build
make test
make sim
```

`make sim` installs and launches the app on the newest available iPhone Pro simulator. Pass a device name with `SIM="iPhone 17 Pro"` to choose a different simulator for either `make test` or `make sim`. The app starts with no paired computers.

Open `Runner.xcodeproj` directly or run `make xcode`. Edit [project.yml](project.yml) and run `make project` to regenerate the Xcode project and Info.plist. For a physical device, create an untracked `Signing.local.xcconfig` in the repository root with `DEVELOPMENT_TEAM = YOUR_TEAM_ID`. Set unique bundle identifiers for both targets in `project.yml` before building with your own team.

## Code guide

- [Runner/Models](Runner/Models) defines the Swift types for the [companion protocol](https://github.com/yicheng47/runner/tree/main/crates/runner-core/src/companion).
- [Runner/Services](Runner/Services) handles pairing, encrypted connections, route selection, and terminal rendering with [libghostty-spm](https://github.com/Lakr233/libghostty-spm).
- [Runner/Stores](Runner/Stores) manages computers, sessions, and mission state. [Runner/Views](Runner/Views) contains the iPhone interface.
- [RunnerTests](RunnerTests) exercises the app with mock connections and [shared protocol fixtures](RunnerTests/Fixtures/companion).

## License

Copyright © 2026 Yicheng Wang (Jason Wang). Runner for iPhone is licensed under the [GNU Affero General Public License, version 3 only](LICENSE) (`AGPL-3.0-only`).

Third-party software and assets retain their respective licenses. See the [bundled notices](Runner/Resources/TerminalLicenses.txt) and [additional notices](THIRD_PARTY_NOTICES.md).
