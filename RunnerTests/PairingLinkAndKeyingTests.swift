import Foundation
import os
import SwiftUI
import Testing
import UIKit
@testable import Runner

private struct SaveFailure: Error {}

struct PairingLinkAndKeyingTests {
    private static let fp = "300c 9c96 03b9 2a4b 39ed"
    private static let fpHex = "300c9c9603b92a4b39ed"
    private static let secret16 = PairingLink.encodeBase64URLNoPad(Data(repeating: 0x42, count: 16))
    private static let secret64 = PairingLink.encodeBase64URLNoPad(Data(repeating: 0xab, count: 64))

    private func baseRelayLink() -> PairingLink {
        PairingLink(
            fingerprint: Self.fp,
            secret: Self.secret16,
            relayHostID: "7383920468475904"
        )
    }

    // MARK: - PairingLink parse, encode & redaction (desktop pairing_uri.rs vectors)

    @Test func roundTripsMinimalAndFullLinksWithDefaultOmission() throws {
        let minimal = baseRelayLink()
        let encoded = try minimal.encode()
        #expect(encoded == "runner://pair?v=1&fp=\(Self.fpHex)&k=\(minimal.secret)&r=7383920468475904")
        #expect(!encoded.contains("&p="))
        #expect(!encoded.contains("&o="))
        #expect(!encoded.contains("&n="))
        #expect(try PairingLink.parse(encoded) == minimal)
        #expect(minimal.routes == [.relay])

        let full = PairingLink(
            fingerprint: Self.fp,
            secret: Self.secret64,
            name: "Mac Studio + C++ 主机",
            lan: "192.168.1.42",
            tailscale: "mac-studio.tail1a2b.ts.net",
            port: 41921,
            relayHostID: "42",
            origin: "https://relay.example.com"
        )
        let encodedFull = try full.encode()
        #expect(encodedFull.contains("&n=Mac%20Studio%20%2B%20C%2B%2B%20"))
        #expect(encodedFull.contains("&lan=192.168.1.42"))
        #expect(encodedFull.contains("&ts=mac-studio.tail1a2b.ts.net"))
        #expect(encodedFull.contains("&p=41921"))
        #expect(encodedFull.contains("&r=42"))
        #expect(encodedFull.contains("&o=https%3A%2F%2Frelay.example.com"))
        let parsed = try PairingLink.parse(encodedFull)
        #expect(parsed == full)
        #expect(parsed.routes == [.lan, .tailscale, .relay])

        // Forward-compatible: unknown query parameters are ignored.
        let withUnknown = "\(encoded)&future=1&other=abc"
        #expect(try PairingLink.parse(withUnknown) == minimal)
    }

    @Test func roundTripsEveryOptionalFieldIndependently() throws {
        var withName = baseRelayLink(); withName.name = "Studio"
        var lanOnly = baseRelayLink(); lanOnly.lan = "10.0.0.5"; lanOnly.relayHostID = nil
        var tsV4 = baseRelayLink(); tsV4.tailscale = "100.88.14.2"; tsV4.relayHostID = nil
        var tsV6 = baseRelayLink(); tsV6.tailscale = "fd7a:115c:a1e0::1"; tsV6.relayHostID = nil
        var customPort = baseRelayLink(); customPort.lan = "192.168.1.10"; customPort.port = 50000; customPort.relayHostID = nil
        var localOrigin = baseRelayLink(); localOrigin.origin = "http://127.0.0.1:8080"

        for link in [withName, lanOnly, tsV4, tsV6, customPort, localOrigin] {
            let encoded = try link.encode()
            #expect(try PairingLink.parse(encoded) == link)
        }
    }

    @Test func enforcesEveryDesktopParseRejectionRule() {
        let k = Self.secret16
        let shortK = PairingLink.encodeBase64URLNoPad(Data(repeating: 1, count: 15))
        let longK = PairingLink.encodeBase64URLNoPad(Data(repeating: 1, count: 65))
        let paddedK = "\(PairingLink.encodeBase64URLNoPad(Data(repeating: 1, count: 16)))=="
        let stdB64K = Data(repeating: 0xfb, count: 16).base64EncodedString().replacingOccurrences(of: "=", with: "")
        // 16 bytes -> 22 base64url chars; trailing char 'B' has non-zero low 4 bits (0x01).
        let nonCanonicalTrailingK = String(k.dropLast()) + "B"

        let invalid: [(String, PairingLinkError)] = [
            ("https://pair?v=1&fp=\(Self.fpHex)&k=\(k)&r=42", .invalidFormat),
            ("runner://other?v=1&fp=\(Self.fpHex)&k=\(k)&r=42", .invalidFormat),
            ("runner://pair/extra?v=1&fp=\(Self.fpHex)&k=\(k)&r=42", .invalidFormat),
            ("runner://pair:41920?v=1&fp=\(Self.fpHex)&k=\(k)&r=42", .invalidFormat),
            ("runner://user@pair?v=1&fp=\(Self.fpHex)&k=\(k)&r=42", .invalidFormat),
            ("runner://pair?v=1&fp=\(Self.fpHex)&k=\(k)&r=42#frag", .invalidFormat),
            ("runner://pair?v=1&fp=\(Self.fpHex)&k=\(k)&r=42\n", .invalidFormat),
            ("runner://pair?fp=\(Self.fpHex)&k=\(k)&r=42", .invalidFormat),
            ("runner://pair?v=2&fp=\(Self.fpHex)&k=\(k)&r=42", .unsupportedVersion),
            ("runner://pair?v=1&k=\(k)&r=42", .invalidFingerprint),
            ("runner://pair?v=1&fp=300C9C9603B92A4B39ED&k=\(k)&r=42", .invalidFingerprint),
            ("runner://pair?v=1&fp=300c9c96&k=\(k)&r=42", .invalidFingerprint),
            ("runner://pair?v=1&fp=300c%209c96%2003b9%202a4b%2039ed&k=\(k)&r=42", .invalidFingerprint),
            ("runner://pair?v=1&fp=\(Self.fpHex)&r=42", .invalidSecret),
            ("runner://pair?v=1&fp=\(Self.fpHex)&k=\(shortK)&r=42", .invalidSecret),
            ("runner://pair?v=1&fp=\(Self.fpHex)&k=\(longK)&r=42", .invalidSecret),
            ("runner://pair?v=1&fp=\(Self.fpHex)&k=\(paddedK)&r=42", .invalidSecret),
            ("runner://pair?v=1&fp=\(Self.fpHex)&k=\(stdB64K)&r=42", .invalidSecret),
            ("runner://pair?v=1&fp=\(Self.fpHex)&k=\(nonCanonicalTrailingK)&r=42", .invalidSecret),
            ("runner://pair?v=1&fp=\(Self.fpHex)&k=\(k)", .missingRoute),
            ("runner://pair?v=1&fp=\(Self.fpHex)&k=\(k)&r=42&p=0", .invalidPort),
            ("runner://pair?v=1&fp=\(Self.fpHex)&k=\(k)&r=42&p=70000", .invalidPort),
            ("runner://pair?v=1&fp=\(Self.fpHex)&k=\(k)&r=42&p=041920", .invalidPort),
            ("runner://pair?v=1&fp=\(Self.fpHex)&k=\(k)&r=42&o=http://example.com", .invalidOrigin),
            ("runner://pair?v=1&fp=\(Self.fpHex)&k=\(k)&r=42&o=https://example.com/path", .invalidOrigin),
            ("runner://pair?v=1&fp=\(Self.fpHex)&k=\(k)&lan=not-an-ip", .invalidLanAddress),
            ("runner://pair?v=1&fp=\(Self.fpHex)&k=\(k)&ts=bad host!", .invalidTailscaleAddress),
            ("runner://pair?v=1&fp=\(Self.fpHex)&k=\(k)&r=abc", .invalidRelayHostId),
            ("runner://pair?v=1&fp=\(Self.fpHex)&k=\(k)&r=42&n=", .invalidName),
            ("runner://pair?v=1&fp=\(Self.fpHex)&k=\(k)&r=42&r=43", .duplicateParameter),
        ]

        for (uri, expected) in invalid {
            do {
                _ = try PairingLink.parse(uri)
                Issue.record("Expected \(expected) for \(PairingLink.redact(uri))")
            } catch let error as PairingLinkError {
                #expect(error == expected, "Wrong error for \(PairingLink.redact(uri))")
            } catch {
                Issue.record("Unexpected error type for \(PairingLink.redact(uri))")
            }
        }
    }

    @Test func secretsAreRedactedFromDescriptionsErrorsAndStrings() throws {
        let link = baseRelayLink()
        let canary = link.secret
        for text in [String(describing: link), String(reflecting: link)] {
            #expect(!text.contains(canary))
            #expect(text.contains("[redacted]"))
        }

        let badURI = "runner://pair?v=2&fp=\(Self.fpHex)&k=\(canary)&r=42"
        do {
            _ = try PairingLink.parse(badURI)
            Issue.record("Expected unsupportedVersion")
        } catch let error as PairingLinkError {
            #expect(error == .unsupportedVersion)
            #expect(!error.description.contains(canary))
            #expect(!error.debugDescription.contains(canary))
            #expect(!error.localizedDescription.contains(canary))
        }

        let mixed = "open 'RUNNER://PAIR?v=1&fp=\(Self.fpHex)&%6b=\(canary)&r=42' with token rhc_secretToken_123!"
        let redacted = PairingLink.redact(mixed)
        #expect(!redacted.contains(canary))
        #expect(!redacted.contains("rhc_secretToken_123"))
        #expect(redacted.contains("%6b=[redacted]"))
        #expect(redacted.contains("[redacted]!"))
    }

    @Test func canonicalOriginNormalization() {
        #expect(CanonicalOrigin.canonicalize("HTTPS://Runner.Yeelinks.com.cn:443/") == CanonicalOrigin.defaultOrigin)
        #expect(CanonicalOrigin.canonicalize("http://localhost:80") == "http://localhost")
        #expect(CanonicalOrigin.canonicalize("http://127.0.0.1:7777/") == "http://127.0.0.1:7777")
        #expect(CanonicalOrigin.canonicalize("https://relay.example.com:8443") == "https://relay.example.com:8443")
        #expect(CanonicalOrigin.canonicalize("http://example.com") == nil)
        #expect(CanonicalOrigin.canonicalize("https://example.com/path") == nil)
        #expect(CanonicalOrigin.canonicalize("https://user@example.com") == nil)
        #expect(CanonicalOrigin.canonicalize("https://example.com:") == nil)
    }

    // MARK: - Fingerprint keying, re-enrollment, identity reset & local survival

    @Test func selectRelayHostsDeduplicatesReEnrollmentsByRankAndOrder() {
        let base = AccountComputer(
            id: Self.fp,
            relayHostID: "2",
            name: "Studio",
            info: .init(platform: "macos"),
            fingerprint: Self.fp,
            online: true,
            lastSeenAt: "2026-10-23T00:00:00Z"
        )
        var older = base; older.relayHostID = "42"
        var newer = base; newer.connectedAt = "2026-10-24T00:00:00Z"

        var offlineNewer = newer; offlineNewer.online = false
        var offlineOlder = older; offlineOlder.online = false
        var offlineNewerSeen = newer; offlineNewerSeen.online = false; offlineNewerSeen.lastSeenAt = "2026-10-25T00:00:00Z"

        for (a, b, expected) in [
            (older, newer, "2"),
            (offlineNewer, older, "42"),
            (offlineOlder, offlineNewerSeen, "2"),
            (older, base, "42"),
        ] {
            for rows in [[a, b], [b, a]] {
                let selected = LocalComputerDirectory.selectRelayHosts(rows)
                #expect(selected.count == 1)
                #expect(selected[0].relayHostID == expected)
                #expect(selected[0].matchesRelayID("2") && selected[0].matchesRelayID("42"))
            }
        }
    }

    @MainActor @Test func reEnrollmentKeepsOnePairedRowAndIdentityResetCleansOrphanedKeychain() async throws {
        let suite = "KeyingReEnroll.\(UUID().uuidString)"
        let domain = "reenroll-\(UUID().uuidString.lowercased())"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let key = Data(repeating: 0x21, count: 32)
        let pairing = PairedComputer(privateKey: Data(repeating: 0x09, count: 32), publicKey: key, name: "Studio", pairedAt: Date())
        let fp = pairing.fingerprint
        let hostID = HostID(rawValue: fp)
        try keychain.saveDeviceCredential("secret")
        try keychain.saveComputer(pairing)

        let row1 = AccountComputer(id: fp, relayHostID: "10", name: "Studio", info: .init(platform: "macos"), fingerprint: fp, online: true, lastSeenAt: "2026-10-23T00:00:00Z")
        MockDirectory.serve([row1], at: domain)

        var seenRelayIDs: [String?] = []
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockDirectory.self]
        let hosts = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: "https://\(domain).test")!, session: URLSession(configuration: config)),
            keychain: keychain,
            connectionFactory: { info, _ in
                seenRelayIDs.append(info.relayHostID)
                return MockConnection()
            }
        )
        defer {
            hosts.setActive(false)
            MockDirectory.remove(domain)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteDeviceCredential()
            try? keychain.deleteComputer(fingerprint: fp)
        }

        hosts.setActive(true)
        for _ in 0..<200 where hosts.computer(hostID)?.state != .connected {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(hosts.computers.count == 1 && hosts.isPaired(hostID))
        #expect(hosts.computer(hostID)?.computer.relayHostID == "10")

        // Re-enrollment: stale row "10" (offline) + new row "42" (online) with SAME fingerprint.
        var stale = row1; stale.online = false
        let reenacted = AccountComputer(id: fp, relayHostID: "42", name: "Studio Renamed", info: .init(platform: "macos"), fingerprint: fp, online: true, connectedAt: "2026-10-24T00:00:00Z")
        MockDirectory.serve([stale, reenacted], at: domain)
        await hosts.refreshComputers()
        for _ in 0..<200 where hosts.computer(hostID)?.state != .connected {
            try await Task.sleep(for: .milliseconds(5))
        }

        #expect(hosts.computers.count == 1)
        #expect(hosts.isPaired(hostID))
        #expect(hosts.computer(hostID)?.computer.relayHostID == "42")
        #expect(hosts.computer(hostID)?.computer.name == "Studio Renamed")
        #expect(hosts.localDirectory.relayHostID(for: fp) == "42")
        #expect(try keychain.computer(fingerprint: fp) == pairing)
        #expect(seenRelayIDs == ["10", "42"])

        // Desktop identity reset: SAME relay host_id "42", NEW fingerprint.
        let newKey = Data(repeating: 0x77, count: 32)
        let newFP = ComputerFingerprint.format(newKey)
        let resetRow = AccountComputer(id: newFP, relayHostID: "42", name: "Studio Renamed", info: .init(platform: "macos"), fingerprint: newFP, online: true)
        MockDirectory.serve([resetRow], at: domain)
        await hosts.refreshComputers()

        #expect(try keychain.computer(fingerprint: fp) == nil)
        #expect(hosts.localDirectory.computers[fp] == nil)
        #expect(hosts.computers.count == 1)
        #expect(hosts.computers[0].computer.fingerprint == newFP)
        #expect(!hosts.isPaired(HostID(rawValue: newFP)))
        #expect(!hosts.isPaired(hostID))
    }

    @MainActor @Test func pairedComputerSurvivesMissingRelayListAndCorruptLocalStoreKeepsKeychain() async throws {
        let suite = "LocalSurvive.\(UUID().uuidString)"
        let domain = "survive-\(UUID().uuidString.lowercased())"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let key = Data(repeating: 0x31, count: 32)
        let pairing = PairedComputer(privateKey: Data(repeating: 0x05, count: 32), publicKey: key, name: "Studio", pairedAt: Date(timeIntervalSince1970: 1_792_000_000))
        let fp = pairing.fingerprint
        let hostID = HostID(rawValue: fp)
        try keychain.saveDeviceCredential("secret")
        try keychain.saveComputer(pairing)

        let origin = "https://\(domain).test"
        let localURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("runner-survive-\(UUID().uuidString).json")
        let localStore = LocalComputerStore.file(at: localURL)
        var initialLocal = LocalComputerDirectory()
        initialLocal.upsert(
            fingerprint: fp,
            name: "Studio",
            info: .init(platform: "macos", runnerVersion: "0.22.0"),
            relay: .init(hostID: "7", origin: origin),
            pairedAt: pairing.pairedAt,
            lastSeenAt: "2026-10-23T00:00:00Z"
        )
        try localStore.save(initialLocal)

        // Relay list returns empty hosts: locally paired computer survives as offline, never losing its Keychain key.
        MockDirectory.serve([], at: domain)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockDirectory.self]
        let hosts = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: origin)!, session: URLSession(configuration: config)),
            keychain: keychain,
            localDirectoryStore: localStore,
            connectionFactory: { _, _ in MockConnection() }
        )
        defer {
            hosts.setActive(false)
            MockDirectory.remove(domain)
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: localURL)
            try? FileManager.default.removeItem(at: localURL.appendingPathExtension("bad"))
            try? keychain.deleteDeviceCredential()
            try? keychain.deleteComputer(fingerprint: fp)
        }

        // Seeded immediately from local directory before any relay response.
        #expect(hosts.pairedHosts.map(\.id) == [hostID])
        #expect(hosts.localPairedAt(hostID) == pairing.pairedAt)

        hosts.setActive(true)
        for _ in 0..<200 where hosts.isLoadingDirectory { try await Task.sleep(for: .milliseconds(5)) }
        #expect(hosts.pairedHosts.map(\.id) == [hostID])
        #expect(hosts.computer(hostID)?.computer.online == false)
        #expect(hosts.computer(hostID)?.computer.relayHostID == nil)
        #expect(!hosts.needsPairing)

        // Corrupt local directory data falls back cleanly (preserved as .bad) without touching Keychain.
        try Data("{not json".utf8).write(to: localURL)
        let recovered = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: origin)!, session: URLSession(configuration: config)),
            keychain: keychain,
            localDirectoryStore: localStore,
            connectionFactory: { _, _ in MockConnection() }
        )
        #expect(recovered.localDirectory.computers.isEmpty)
        #expect(FileManager.default.fileExists(atPath: localURL.appendingPathExtension("bad").path))
        #expect(try keychain.computer(fingerprint: fp) == pairing)
    }

    @MainActor @Test func transientLocalDirectoryReadAndSaveFailuresGuardWritesAndRetry() async throws {
        let suite = "LocalRetry.\(UUID().uuidString)"
        let domain = "localretry-\(UUID().uuidString.lowercased())"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let pairingA = PairedComputer(privateKey: Data(repeating: 0x01, count: 32), publicKey: MockData.macKey, name: "Alpha", pairedAt: Date(timeIntervalSince1970: 1_792_000_000))
        let pairingB = PairedComputer(privateKey: Data(repeating: 0x02, count: 32), publicKey: MockData.studioKey, name: "Beta", pairedAt: Date())
        let fpA = pairingA.fingerprint
        let fpB = pairingB.fingerprint
        let origin = "https://\(domain).test"
        try keychain.saveDeviceCredential("secret")
        try keychain.saveComputer(pairingA)

        var existingOnDisk = LocalComputerDirectory()
        existingOnDisk.upsert(
            fingerprint: fpA,
            name: "Alpha",
            info: .init(platform: "macos"),
            relay: .init(hostID: "1", origin: origin),
            pairedAt: pairingA.pairedAt,
            lastSeenAt: "2026-10-23T00:00:00Z"
        )

        let box = StubLocalStoreBox(stored: existingOnDisk, failLoad: true, failSave: false)
        let store = LocalComputerStore(
            load: { try box.load() },
            save: { try box.save($0) }
        )

        let rowA = AccountComputer(id: fpA, relayHostID: "1", name: "Alpha Renamed", info: .init(platform: "macos"), fingerprint: fpA, online: true)
        MockDirectory.serve([rowA], at: domain)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockDirectory.self]
        let hosts = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: origin)!, session: URLSession(configuration: config)),
            keychain: keychain,
            localDirectoryStore: store,
            connectionFactory: { _, _ in MockConnection() }
        )
        defer {
            hosts.setActive(false)
            MockDirectory.remove(domain)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteDeviceCredential()
            try? keychain.deleteComputer(fingerprint: fpA)
            try? keychain.deleteComputer(fingerprint: fpB)
        }

        // 1. Initial load failed -> savePairedAtomically refuses to overwrite the existing on-disk directory.
        do {
            try hosts.savePairedAtomically(
                pairingB,
                relay: .init(hostID: "2", origin: origin),
                lan: nil,
                welcome: nil,
                fallbackName: "Beta",
                fallbackInfo: .init()
            )
            Issue.record("Expected load failure to guard against overwriting existing directory")
        } catch {}
        #expect(box.saveCalls == 0)
        #expect(try keychain.computer(fingerprint: fpB) == nil)
        #expect(box.stored.computers[fpA] != nil)

        // 2. Refresh while load still fails also skips overwriting the file and surfaces directoryError.
        hosts.setActive(true)
        for _ in 0..<200 where hosts.isLoadingDirectory { try await Task.sleep(for: .milliseconds(5)) }
        #expect(box.saveCalls == 0)
        #expect(hosts.directoryError != nil)

        // 3. Load recovers, but save transiently fails -> localDirectory stays unmutated and dirty, error is surfaced.
        box.setFailures(failLoad: false, failSave: true)
        await hosts.refreshComputers()
        #expect(box.saveCalls == 1)
        #expect(hosts.directoryError != nil)
        #expect(box.stored.computers[fpA]?.name == "Alpha")

        // 4. Next identical poll retries the dirty save, persists "Alpha Renamed", and clears directoryError.
        box.setFailures(failLoad: false, failSave: false)
        await hosts.refreshComputers()
        #expect(box.saveCalls == 2)
        #expect(hosts.directoryError == nil)
        #expect(box.stored.computers[fpA]?.name == "Alpha Renamed")
        #expect(hosts.localDirectory.computers[fpA]?.name == "Alpha Renamed")
    }

    // MARK: - Legacy host_id -> fingerprint migration (including pending case)

    @MainActor @Test func legacyHostIDStoresStayPendingWhileDirectoryUnavailableThenMigrateOrDrop() async throws {
        let suite = "MigrateStores.\(UUID().uuidString)"
        let domain = "migrate-\(UUID().uuidString.lowercased())"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let keyA = Data(repeating: 0x41, count: 32)
        let pairingA = PairedComputer(privateKey: Data(repeating: 0x07, count: 32), publicKey: keyA, name: "Studio", pairedAt: Date())
        let fpA = pairingA.fingerprint
        let idA = HostID(rawValue: fpA)
        try keychain.saveDeviceCredential("secret")
        try keychain.saveComputer(pairingA)

        // Pre-populate legacy numeric host_id stores: "10" will resolve (via alias after re-enrollment to "42"), "999" will not exist.
        defaults.set("10", forKey: "sessionsComputer.v1")
        defaults.set("Studio", forKey: "sessionsComputerName.v1")
        defaults.set(["10": ["project:runner": true], "999": ["project:gone": true]], forKey: "sessionsOpen.v1")
        let recency = NewSessionPickerRecency(defaults: defaults)
        recency.record(id: "runner", computerID: "10", kind: .project)
        recency.record(id: "gone", computerID: "999", kind: .project)

        FailingDirectoryStub.setMode(.fail, at: domain)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FailingDirectoryStub.self]
        let hosts = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: "https://\(domain).test")!, session: URLSession(configuration: config)),
            keychain: keychain,
            connectionFactory: { _, _ in MockConnection() }
        )
        defer {
            hosts.setActive(false)
            FailingDirectoryStub.remove(domain)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteDeviceCredential()
            try? keychain.deleteComputer(fingerprint: fpA)
        }

        // Initial directory failure keeps every legacy key pending (nothing dropped prematurely).
        hosts.setActive(true)
        for _ in 0..<200 where hosts.isLoadingDirectory { try await Task.sleep(for: .milliseconds(5)) }
        #expect(hosts.isDirectoryUnavailable)
        #expect(defaults.string(forKey: "sessionsComputer.v1") == "10")
        #expect(hosts.sessionsComputerName == "Studio")
        let pendingOpen = defaults.dictionary(forKey: "sessionsOpen.v1") as? [String: [String: Bool]]
        #expect(pendingOpen?["10"]?["project:runner"] == true)
        #expect(pendingOpen?["999"]?["project:gone"] == true)

        // Relay list succeeds with re-enrolled host ("10" offline + "42" online for same fingerprint) and no "999".
        let staleRow = AccountComputer(id: fpA, relayHostID: "10", name: "Studio", info: .init(platform: "macos"), fingerprint: fpA, online: false)
        let freshRow = AccountComputer(id: fpA, relayHostID: "42", name: "Studio", info: .init(platform: "macos"), fingerprint: fpA, online: true)
        FailingDirectoryStub.setMode(.hosts([staleRow, freshRow]), at: domain)
        await hosts.refreshComputers()

        #expect(hosts.openSessionsHost == idA)
        #expect(defaults.string(forKey: "sessionsComputer.v1") == fpA)
        #expect(hosts.isProjectOpen("runner", on: idA))
        let migratedOpen = defaults.dictionary(forKey: "sessionsOpen.v1") as? [String: [String: Bool]]
        #expect(migratedOpen?[fpA]?["project:runner"] == true)
        #expect(migratedOpen?["10"] == nil)
        #expect(migratedOpen?["999"] == nil)
        #expect(hosts.pickerRecency.recentIDs(computerID: fpA, kind: .project, validIDs: ["runner", "gone"]) == ["runner"])
        #expect(hosts.pickerRecency.recentIDs(computerID: "10", kind: .project, validIDs: ["runner", "gone"]).isEmpty)
        #expect(hosts.pickerRecency.recentIDs(computerID: "999", kind: .project, validIDs: ["runner", "gone"]).isEmpty)
    }

    // MARK: - Save rollback on failure

    @MainActor @Test func saveFailureRollsBackFreshPairAndRestoresPreviousKeyOnRePair() async throws {
        let suite = "SaveRollback.\(UUID().uuidString)"
        let domain = "rollback-\(UUID().uuidString.lowercased())"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let hostKey = MockData.studioKey
        let fp = MockData.studio.rawValue
        let hostID = MockData.studio
        try keychain.saveDeviceCredential("secret")

        let failingStore = LocalComputerStore(
            load: { LocalComputerDirectory() },
            save: { _ in throw SaveFailure() }
        )

        MockDirectory.serve([AccountComputer(id: fp, relayHostID: "5", name: "Mac Studio", info: .init(platform: "macos"), fingerprint: fp, online: true)], at: domain)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockDirectory.self]
        let hosts = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: "https://\(domain).test")!, session: URLSession(configuration: config)),
            keychain: keychain,
            localDirectoryStore: failingStore,
            connectionFactory: { _, _ in MockConnection() }
        )
        defer {
            hosts.setActive(false)
            MockDirectory.remove(domain)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteDeviceCredential()
            try? keychain.deleteComputer(fingerprint: fp)
        }

        let link = PairingLink(
            fingerprint: fp,
            secret: MockConnection.pairingSecret,
            name: "Mac Studio",
            relayHostID: "5",
            origin: hosts.account.service.canonicalOrigin
        )

        // 1. Fresh pair fails to save local directory -> Keychain entry is deleted (rolled back).
        await hosts.pair(link: link)
        for _ in 0..<200 where hosts.pairingAttempt != .failed(.saveFailed(rollbackFailed: false)) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(hosts.pairingAttempt == .failed(.saveFailed(rollbackFailed: false)))
        #expect(try keychain.computer(fingerprint: fp) == nil)
        #expect(hosts.localDirectory.computers.isEmpty)
        #expect(!hosts.isPaired(hostID))

        // 2. Revoked re-pair when a previous Keychain key already existed -> previous Keychain entry is restored intact.
        let original = PairedComputer(
            privateKey: Data(repeating: 0xaa, count: 32),
            publicKey: hostKey,
            name: "Original Studio",
            pairedAt: Date(timeIntervalSince1970: 1_790_000_000)
        )
        try keychain.saveComputer(original)
        let revokedConn = MockConnection(connects: false)
        var createdForRevoked = 0
        let hostsForRevoked = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: "https://\(domain).test")!, session: URLSession(configuration: config)),
            keychain: keychain,
            localDirectoryStore: failingStore,
            connectionFactory: { _, _ in
                createdForRevoked += 1
                return createdForRevoked == 1 ? revokedConn : MockConnection()
            }
        )
        defer { hostsForRevoked.setActive(false) }
        hostsForRevoked.setActive(true)
        for _ in 0..<200 {
            let hasClient = await revokedConn.hasClient
            if hostsForRevoked.computer(hostID) != nil, hasClient { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        await revokedConn.state(.unknownDevice)
        for _ in 0..<200 where hostsForRevoked.computer(hostID)?.state != .unknownDevice {
            try await Task.sleep(for: .milliseconds(5))
        }
        await hostsForRevoked.pair(link: link)
        for _ in 0..<200 where hostsForRevoked.pairingAttempt != .failed(.saveFailed(rollbackFailed: false)) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(hostsForRevoked.pairingAttempt == .failed(.saveFailed(rollbackFailed: false)))
        #expect(try keychain.computer(fingerprint: fp) == original)

        // 3. Real throwing atomic file write failure (after clean initial load) triggers rollback as well.
        let fileDir = FileManager.default.temporaryDirectory.appendingPathComponent("runner-block-\(UUID().uuidString)")
        let fileURL = fileDir.appendingPathComponent("paired-computers.json")
        defer { try? FileManager.default.removeItem(at: fileDir) }
        let fileStore = LocalComputerStore.file(at: fileURL)
        let hostsWithFile = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: "https://\(domain).test")!, session: URLSession(configuration: config)),
            keychain: keychain,
            localDirectoryStore: fileStore,
            connectionFactory: { _, _ in MockConnection() }
        )
        defer { hostsWithFile.setActive(false) }
        // Block the parent path with a regular file after init loaded cleanly so the atomic write fails.
        try Data("not-a-dir".utf8).write(to: fileDir)
        let replacement = PairedComputer(
            privateKey: Data(repeating: 0xbb, count: 32),
            publicKey: hostKey,
            name: "New Studio",
            pairedAt: Date()
        )
        do {
            try hostsWithFile.savePairedAtomically(
                replacement,
                relay: .init(hostID: "5", origin: hostsWithFile.account.service.canonicalOrigin),
                lan: nil,
                welcome: nil,
                fallbackName: "New Studio",
                fallbackInfo: .init()
            )
            Issue.record("Expected PairingSaveError from unwritable atomic file path")
        } catch let error as PairingSaveError {
            #expect(!error.rollbackFailed)
        }
        #expect(try keychain.computer(fingerprint: fp) == original)
        #expect(hostsWithFile.localDirectory.computers.isEmpty)
    }

    @Test func fileLocalComputerStoreWritesAtomicallyAndPreservesCorruptFileAside() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("runner-localdir-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("paired-computers.json")
        let store = LocalComputerStore.file(at: url)

        // Missing file loads empty without error.
        #expect(try store.load() == LocalComputerDirectory())

        var directory = LocalComputerDirectory()
        directory.upsert(
            fingerprint: Self.fp,
            name: "Studio",
            info: .init(platform: "macos", runnerVersion: "0.22.0"),
            relay: .init(hostID: "42", origin: CanonicalOrigin.defaultOrigin),
            pairedAt: Date(timeIntervalSince1970: 1_792_000_000),
            lastSeenAt: "2026-10-23T00:00:00Z"
        )
        try store.save(directory)
        #expect(try store.load() == directory)

        // Corrupt JSON is moved to .bad and returns an empty directory.
        try Data("{corrupt".utf8).write(to: url)
        #expect(try store.load() == LocalComputerDirectory())
        let badURL = url.appendingPathExtension("bad")
        #expect(try String(contentsOf: badURL, encoding: .utf8) == "{corrupt")
    }

    // MARK: - Explicit target, healthy already-paired guard & revoked re-pair (Finding 1)

    @MainActor @Test func linkReviewAddsAndRefreshesAutomaticRoutesWithoutPairingOrChangingKeys() async throws {
        let id = MockData.mac
        let account = try await MockAccount([.init(id: id, name: "Mac")]).start()
        defer { account.finish() }
        let hosts = account.hosts
        let connection = account.connection(id)
        let host = try #require(hosts.computer(id))
        let saved = try #require(try hosts.account.keychain.computer(fingerprint: id.rawValue))
        let initial = try #require(hosts.localDirectory.computers[id.rawValue])
        var link = account.pairingLink(for: id, secret: MockConnection.expiredSecret)
        link.name = "Untrusted name"
        link.lan = "192.168.1.42"
        link.tailscale = "mac.example.ts.net"
        link.port = 42000
        let review = try #require(hosts.routeUpdate(for: link, target: id))
        #expect(review.name == "Mac")
        #expect(review.direct.map(\.status) == [.new, .new])
        #expect(review.relay == .active)
        let before = await connection.policyChanges
        await hosts.pair(link: link)
        #expect(hosts.pairingAttempt == .idle && hosts.activePairingHost == nil)
        #expect(host.lanEndpoint == nil && host.tailscaleEndpoint == nil)
        try hosts.applyRouteUpdate(review, from: link)
        for _ in 0..<50 where await connection.policyChanges == before { await Task.yield() }
        #expect(await connection.policyChanges == before + 1)
        #expect(host.lanEndpoint == DirectEndpoint(address: "192.168.1.42", port: 42000))
        #expect(host.tailscaleEndpoint == DirectEndpoint(address: "mac.example.ts.net", port: 42000))
        #expect(hosts.effectiveRoutes(for: id) == [.lan, .tailscale, .relay])

        let identical = try #require(hosts.routeUpdate(for: link))
        #expect(identical.changes.isEmpty)
        #expect(identical.direct.map(\.status) == [.unchanged, .unchanged])
        try hosts.applyRouteUpdate(identical, from: link)
        #expect(await connection.policyChanges == before + 1)

        link.tailscale = "100.64.0.13"
        link.relayHostID = "999"
        let refresh = try #require(hosts.routeUpdate(for: link))
        #expect(refresh.direct.map(\.status) == [.updated, .unchanged])
        #expect(refresh.relay == .unavailable)
        try hosts.applyRouteUpdate(refresh, from: link)
        #expect(host.tailscaleEndpoint?.address == link.tailscale)
        #expect(hosts.localDirectory.computers[id.rawValue]?.relay == initial.relay)
        #expect(hosts.localDirectory.computers[id.rawValue]?.pairedAt == initial.pairedAt)
        #expect(try hosts.account.keychain.computer(fingerprint: id.rawValue) == saved)
        #expect(await connection.lastPairMode == nil)
        #expect(hosts.computer(id) === host && host.state == .connected)
    }

    @MainActor @Test func oneApprovedReviewReplacesLANAndAddsTailscaleWithoutEnablingLAN() async throws {
        let id = MockData.mac
        let account = try await MockAccount([.init(id: id, name: "Mac")]).start()
        defer { account.finish() }
        let hosts = account.hosts
        let host = try #require(hosts.computer(id))
        try hosts.applyTestRouteUpdate(for: id, lan: DirectEndpoint(address: "192.168.1.2", port: 43000))
        var fixture = account.pairingLink(for: id)
        fixture.lan = "192.168.1.42"
        fixture.tailscale = "mac.example.ts.net"
        fixture.port = 42000

        let link = try PairingLink.parse(fixture.encode())
        let review = try #require(hosts.routeUpdate(for: link, target: id))
        #expect(review.changes.map(\.status) == [.updated, .new])
        try hosts.setRoutePolicy(.init(disabled: [.lan]), for: id)
        try hosts.applyRouteUpdate(review, from: link)
        #expect(host.lanEndpoint == DirectEndpoint(address: "192.168.1.42", port: 42000))
        #expect(host.tailscaleEndpoint == DirectEndpoint(address: "mac.example.ts.net", port: 42000))
        #expect(hosts.routeUpdate(for: link)?.changes.isEmpty == true)
        #expect(hosts.effectiveRoutes(for: id) == [.tailscale, .relay])
        #expect(host.routeOverride?.disabled == [.lan])
    }

    @MainActor @Test func routeReviewRejectsStaleAddressesAndAllowsSignedOutDirectUpdates() async throws {
        let id = MockData.mac
        let account = try await MockAccount([.init(id: id, name: "Mac")]).start()
        defer { account.finish() }
        let hosts = account.hosts
        let host = try #require(hosts.computer(id))
        var link = account.pairingLink(for: id)
        link.lan = "192.168.1.2"
        link.tailscale = "mac.example.ts.net"
        let stale = try #require(hosts.routeUpdate(for: link))
        try hosts.applyTestRouteUpdate(for: id, tailscale: DirectEndpoint(address: "100.64.0.12", port: 43000))
        #expect(throws: RoutePolicyError.self) {
            try hosts.applyRouteUpdate(stale, from: link)
        }
        await hosts.signOut()
        let review = try #require(hosts.routeUpdate(for: link))
        #expect(review.relay == .signIn)
        #expect(review.direct.map(\.status) == [.new, .updated])
        try hosts.applyRouteUpdate(review, from: link)
        #expect(host.lanEndpoint?.address == link.lan)
        #expect(!hosts.effectiveRoutes(for: id).contains(.relay))
        #expect(host.tailscaleEndpoint == DirectEndpoint(address: "mac.example.ts.net"))
        #expect(hosts.routeUpdate(for: link)?.changes.isEmpty == true)
        #expect(hosts.routeUpdate(for: link)?.relay == .signIn)
        link.origin = "https://other.test"
        #expect(hosts.routeUpdate(for: link)?.relay == .unavailable)
    }

    @MainActor @Test func directoryWriterRunsOffMainAndSerializesQueuedAndTransactionalSaves() throws {
        let box = StubLocalStoreBox(stored: .init(), failLoad: false, failSave: false)
        let store = LocalComputerStore(load: { try box.load() }, save: { directory in
            #expect(!Thread.isMainThread)
            try box.save(directory)
        })
        var directory = LocalComputerDirectory()
        directory.upsert(fingerprint: Self.fp, name: "Queued", info: .init(), relay: nil, pairedAt: Date(), lastSeenAt: nil)
        store.enqueueSave(directory) { error in #expect(error == nil) }
        directory.computers[Self.fp]?.name = "Transactional"
        try store.save(directory)
        #expect(box.saveCalls == 2)
        #expect(try store.load() == directory)
    }

    @MainActor @Test func directoryWriteErrorsRespectNewerSavesAndHubFailures() async throws {
        let suite = "QueuedSave.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let id = MockData.mac
        let pairing = PairedComputer(privateKey: Data(repeating: 1, count: 32), publicKey: MockData.macKey, name: "Mac", pairedAt: Date())
        try keychain.saveComputer(pairing)
        defer {
            try? keychain.deleteComputer(fingerprint: id.rawValue)
            try? keychain.deleteDeviceCredential()
            defaults.removePersistentDomain(forName: suite)
        }
        let endpoint = DirectEndpoint(address: "192.168.1.2")
        var initial = LocalComputerDirectory()
        initial.upsert(fingerprint: id.rawValue, name: pairing.name, info: .init(), relay: nil,
                       lan: LearnedEndpoint(endpoint: endpoint, autoLearned: false), pairedAt: pairing.pairedAt, lastSeenAt: nil)
        let box = StubLocalStoreBox(stored: initial, failLoad: false, failSave: true)
        let store = LocalComputerStore(load: { try box.load() }, save: { try box.save($0) })
        let hosts = Hosts(
            defaults: defaults,
            keychain: keychain,
            localDirectoryStore: store,
            connectionFactory: { _, _ in MockConnection() },
            directRouteProbe: { _, _, _ in .reachable(milliseconds: 2) }
        )
        let policy = ComputerRoutePolicy(useDefault: false, order: [.relay, .lan, .tailscale])
        func drainCallbacks() async throws {
            _ = try store.load()
            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
        }

        // Drain the writer but keep the failure callback behind a synchronous durable save on the main actor.
        try hosts.setRoutePolicy(policy, for: id)
        #expect(try store.load() == initial)
        box.setFailures(failLoad: false, failSave: false)
        let updated = DirectEndpoint(address: "192.168.1.3")
        try hosts.applyTestRouteUpdate(for: id, lan: updated)
        try await drainCallbacks()
        #expect(hosts.directoryError == nil)
        #expect(box.stored == hosts.localDirectory)
        try hosts.setRoutePolicy(policy, for: id)
        try await drainCallbacks()
        #expect(box.saveCalls == 2)

        var expectedAfterReset = initial
        expectedAfterReset.computers[id.rawValue]?.lan = LearnedEndpoint(endpoint: updated)
        box.setFailures(failLoad: false, failSave: true)
        try hosts.setRoutePolicy(.init(), for: id)
        try await drainCallbacks()
        #expect(hosts.directoryError != nil)
        box.setFailures(failLoad: false, failSave: false)
        try hosts.setRoutePolicy(.init(), for: id)
        try await drainCallbacks()
        #expect(hosts.directoryError == nil)
        #expect(box.stored == expectedAfterReset)

        box.setFailures(failLoad: false, failSave: true)
        try hosts.setRoutePolicy(policy, for: id)
        try await drainCallbacks()
        #expect(hosts.directoryError != nil)
        box.setFailures(failLoad: false, failSave: false)
        #expect(await hosts.verifyAndSaveManualDirectEndpoint(for: id, route: .lan, address: endpoint.address, port: String(endpoint.port)) == .saved(endpoint: endpoint, milliseconds: 2))
        #expect(hosts.directoryError == nil)
        #expect(box.stored == hosts.localDirectory)

        // A successful local save must not dismiss a Hub outage.
        try keychain.saveDeviceCredential("mock")
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FailingDirectoryStub.self]
        let signedIn = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: "https://queued-\(UUID().uuidString).test")!, session: URLSession(configuration: config)),
            keychain: keychain,
            localDirectoryStore: store,
            connectionFactory: { _, _ in MockConnection(connects: false) },
            directRouteProbe: { _, _, _ in .reachable(milliseconds: 2) }
        )
        signedIn.setActive(true)
        defer { signedIn.setActive(false) }
        for _ in 0..<200 where signedIn.isLoadingDirectory { try await Task.sleep(for: .milliseconds(5)) }
        let hubError = try #require(signedIn.directoryError)
        try signedIn.setRoutePolicy(.init(), for: id)
        try await drainCallbacks()
        #expect(signedIn.directoryError == hubError)
        #expect(await signedIn.verifyAndSaveManualDirectEndpoint(for: id, route: .lan, address: endpoint.address, port: String(endpoint.port)) == .saved(endpoint: endpoint, milliseconds: 2))
        #expect(signedIn.directoryError == hubError)
    }

    @MainActor @Test func explicitTargetMismatchRouteReviewAndRevokedRePair() async throws {
        let suite = "TargetGuards.\(UUID().uuidString)"
        let domain = "target-\(UUID().uuidString.lowercased())"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let keyA = MockData.macKey
        let fpA = MockData.mac.rawValue
        let fpB = MockData.studio.rawValue
        let idA = MockData.mac
        let idB = MockData.studio
        let pairingA = PairedComputer(privateKey: Data(repeating: 0x11, count: 32), publicKey: keyA, name: "Alpha", pairedAt: Date())
        try keychain.saveDeviceCredential("secret")
        try keychain.saveComputer(pairingA)

        // Alpha is paired with primary relay ID "10" and alias "11"; Beta is unpaired at relay ID "20".
        let rowAStale = AccountComputer(id: fpA, relayHostID: "11", name: "Alpha", info: .init(platform: "macos"), fingerprint: fpA, online: false)
        let rowA = AccountComputer(id: fpA, relayHostID: "10", name: "Alpha", info: .init(platform: "macos"), fingerprint: fpA, online: true)
        let rowB = AccountComputer(id: fpB, relayHostID: "20", name: "Beta", info: .init(platform: "macos"), fingerprint: fpB, online: true)
        MockDirectory.serve([rowAStale, rowA, rowB], at: domain)

        let connA = MockConnection()
        let connB = MockConnection()
        var startedCount: [String: Int] = [:]
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockDirectory.self]
        let hosts = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: "https://\(domain).test")!, session: URLSession(configuration: config)),
            keychain: keychain,
            connectionFactory: { info, _ in
                startedCount[info.id, default: 0] += 1
                return info.id == fpA ? connA : connB
            }
        )
        defer {
            hosts.setActive(false)
            MockDirectory.remove(domain)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteDeviceCredential()
            try? keychain.deleteComputer(fingerprint: fpA)
            try? keychain.deleteComputer(fingerprint: fpB)
        }

        hosts.setActive(true)
        for _ in 0..<200 where hosts.computer(idA)?.state != .connected {
            try await Task.sleep(for: .milliseconds(5))
        }
        let origin = hosts.account.service.canonicalOrigin
        let linkA = PairingLink(fingerprint: fpA, secret: MockConnection.pairingSecret, name: "Alpha", relayHostID: "10", origin: origin)
        let linkAAlias = PairingLink(fingerprint: fpA, secret: MockConnection.pairingSecret, name: "Alpha", relayHostID: "11", origin: origin)
        let linkAWrongRelay = PairingLink(fingerprint: fpA, secret: MockConnection.pairingSecret, name: "Alpha", relayHostID: "99", origin: origin)
        let linkB = PairingLink(fingerprint: fpB, secret: MockConnection.pairingSecret, name: "Beta", relayHostID: "20", origin: origin)

        // 1. Explicit target Beta rejects a link for Alpha.
        hosts.presentPairing(target: idB)
        await hosts.pair(link: linkA)
        #expect(hosts.pairingAttempt == .failed(.targetMismatch(expectedName: "Beta")))
        #expect(hosts.computer(idA)?.state == .connected && hosts.computer(idA)?.isRunning == true)

        // 2. Explicit target Alpha rejects a link with Alpha's fingerprint but wrong relay ID.
        hosts.presentPairing(target: idA)
        await hosts.pair(link: linkAWrongRelay)
        #expect(hosts.pairingAttempt == .failed(.targetMismatch(expectedName: "Alpha")))

        // 3. The same link can switch to review for Alpha without stopping it or replacing its key.
        hosts.presentPairing(target: idB)
        #expect(hosts.routeUpdate(for: linkA, target: idB) == nil)
        hosts.switchPairingComputer(to: linkA)
        #expect(hosts.pairingPresentation?.targetHost == nil)
        #expect(hosts.routeUpdate(for: linkA)?.relay == .active)
        let startsBeforeReview = startedCount[fpA] ?? 0
        await hosts.pair(link: linkA)
        #expect(hosts.pairingAttempt == .idle)
        #expect(hosts.pairingPresentation?.start == .link(parsed: linkA))
        #expect(hosts.computer(idA)?.state == .connected && hosts.computer(idA)?.isRunning == true)
        #expect((startedCount[fpA] ?? 0) == startsBeforeReview)
        #expect(try keychain.computer(fingerprint: fpA) == pairingA)

        // 4. An incoming URL in targeted scan also needs an explicit switch before pairing Beta.
        hosts.presentPairing(target: idA)
        hosts.handleIncomingURL(URL(string: try linkB.encode())!)
        #expect(hosts.pairingPresentation?.targetHost == idA)
        #expect(hosts.pairingValidationFailure(for: linkB, target: idA) == .targetMismatch(expectedName: "Alpha"))
        hosts.switchPairingComputer(to: linkB)
        #expect(hosts.pairingPresentation?.targetHost == nil)
        await hosts.pair(link: linkB)
        for _ in 0..<200 where !hosts.isPaired(idB) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(hosts.isPaired(idB))

        // 5. After Alpha is revoked (.unknownDevice), re-pairing Alpha (including via a relay alias) succeeds.
        await connA.state(.unknownDevice)
        for _ in 0..<200 where hosts.computer(idA)?.state != .unknownDevice {
            try await Task.sleep(for: .milliseconds(5))
        }
        hosts.presentPairing(target: idA)
        #expect(hosts.routeUpdate(for: linkAAlias, target: idA) == nil)
        await hosts.pair(link: linkAAlias)
        for _ in 0..<200 where hosts.computer(idA)?.state != .connected || hosts.pairingPresentation != nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(hosts.isPaired(idA) && hosts.computer(idA)?.state == .connected)
    }

    // MARK: - Stale directory response across successful pair (Finding 2)

    @MainActor @Test func staleDirectoryResponseStartedBeforePairDoesNotDeleteJustSavedKey() async throws {
        let suite = "StaleDir.\(UUID().uuidString)"
        let domain = "staledir-\(UUID().uuidString.lowercased())"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let oldFP = MockData.mac.rawValue
        let newFP = MockData.studio.rawValue
        let newID = MockData.studio
        try keychain.saveDeviceCredential("secret")

        let staleOldRow = AccountComputer(id: oldFP, relayHostID: "42", name: "Studio", info: .init(platform: "macos"), fingerprint: oldFP, online: true)
        let freshNewRow = AccountComputer(id: newFP, relayHostID: "42", name: "Studio", info: .init(platform: "macos"), fingerprint: newFP, online: true)

        let gate = DispatchSemaphore(value: 0)
        let counter = RequestCounter()
        GatedStubProtocol.register(domain: domain) { request in
            if request.url?.path.hasSuffix("SignOutClient") == true {
                return (200, Data("{}".utf8))
            }
            let call = counter.increment()
            if call == 1 {
                _ = gate.wait(timeout: .now() + 5)
                return (200, GatedStubProtocol.encodeHosts([staleOldRow]))
            }
            return (200, GatedStubProtocol.encodeHosts([freshNewRow]))
        }
        defer {
            gate.signal()
            GatedStubProtocol.unregister(domain: domain)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteDeviceCredential()
            try? keychain.deleteComputer(fingerprint: newFP)
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [GatedStubProtocol.self]
        let hosts = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: "https://\(domain).test")!, session: URLSession(configuration: config)),
            keychain: keychain,
            connectionFactory: { _, _ in MockConnection() }
        )
        defer { hosts.setActive(false) }

        hosts.setActive(true)
        // Wait until the first ListAccountHosts request is in flight (holding the stale oldFP for relay ID "42").
        for _ in 0..<200 where counter.current == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }

        // Complete link pairing for the NEW fingerprint on the SAME relay ID "42" while that fetch is in flight.
        let link = PairingLink(
            fingerprint: newFP,
            secret: MockConnection.pairingSecret,
            name: "Studio",
            relayHostID: "42",
            origin: hosts.account.service.canonicalOrigin
        )
        await hosts.pair(link: link)
        for _ in 0..<200 where !hosts.isPaired(newID) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(try keychain.computer(fingerprint: newFP) != nil)

        // Release the stale response; Hosts must discard it, re-fetch, and keep the just-saved key intact.
        gate.signal()
        for _ in 0..<200 where counter.current < 2 || hosts.isLoadingDirectory {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(counter.current >= 2)
        #expect(try keychain.computer(fingerprint: newFP) != nil)
        #expect(hosts.localDirectory.computers[newFP]?.relay?.hostID == "42")
        #expect(hosts.isPaired(newID))
    }

    // MARK: - Pending legacy host_id preserved across 401 and sign-out (Finding 3)

    @MainActor @Test func unauthorizedBeforeFirstDirectoryPreservesPendingLegacySessionsHost() async throws {
        let suite = "Pending401.\(UUID().uuidString)"
        let domain = "pending401-\(UUID().uuidString.lowercased())"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let pairingAlpha = PairedComputer(privateKey: Data(repeating: 0x01, count: 32), publicKey: MockData.macKey, name: "Alpha", pairedAt: Date())
        let pairingBeta = PairedComputer(privateKey: Data(repeating: 0x02, count: 32), publicKey: MockData.pcKey, name: "Beta", pairedAt: Date())
        let fpAlpha = pairingAlpha.fingerprint
        let fpBeta = pairingBeta.fingerprint
        try keychain.saveDeviceCredential("expired-cred")
        try keychain.saveComputer(pairingAlpha)
        try keychain.saveComputer(pairingBeta)

        // Remember Beta ("2"), which will appear SECOND in the relay list so fallback to Alpha ("1") cannot mask loss.
        defaults.set("2", forKey: "sessionsComputer.v1")
        defaults.set("Beta", forKey: "sessionsComputerName.v1")
        defaults.set(["2": ["project:beta-repo": true]], forKey: "sessionsOpen.v1")

        let rowAlpha = AccountComputer(id: fpAlpha, relayHostID: "1", name: "Alpha", info: .init(platform: "macos"), fingerprint: fpAlpha, online: true)
        let rowBeta = AccountComputer(id: fpBeta, relayHostID: "2", name: "Beta", info: .init(platform: "macos"), fingerprint: fpBeta, online: true)
        let origin = "https://\(domain).test"

        GatedStubProtocol.register(domain: domain) { request in
            if request.url?.path.hasSuffix("SignOutClient") == true {
                return (200, Data("{}".utf8))
            }
            if request.url?.path.hasSuffix("StartEnrollment") == true {
                return (200, Data(#"{"deviceCode":"dev-401","userCode":"BCDF-GHJK","verificationUri":"https://\#(domain).test/add","verificationUriComplete":"https://\#(domain).test/add?code=BCDF-GHJK","expiresIn":600,"interval":1}"#.utf8))
            }
            if request.url?.path.hasSuffix("PollEnrollment") == true {
                return (200, Data(#"{"state":"ENROLLMENT_STATE_APPROVED","clientId":"108000000000000001","credential":"fresh-cred","relayUrl":"wss://\#(domain).test/relay/client","account":{"username":"demo","displayName":"Demo"}}"#.utf8))
            }
            if request.value(forHTTPHeaderField: "Authorization") == "Bearer fresh-cred" {
                return (200, GatedStubProtocol.encodeHosts([rowAlpha, rowBeta]))
            }
            return (401, Data(#"{"code":"unauthenticated","message":"Unauthorized"}"#.utf8))
        }
        defer {
            GatedStubProtocol.unregister(domain: domain)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteDeviceCredential()
            try? keychain.savePendingSignOuts([])
            try? keychain.deleteComputer(fingerprint: fpAlpha)
            try? keychain.deleteComputer(fingerprint: fpBeta)
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [GatedStubProtocol.self]
        let service = AccountService(origin: URL(string: origin)!, session: URLSession(configuration: config))
        let account = AccountStore(service: service, keychain: keychain, presentWebSession: false, sleep: { _ in })
        let hosts = Hosts(
            defaults: defaults,
            service: service,
            keychain: keychain,
            account: account,
            connectionFactory: { _, _ in MockConnection() }
        )
        defer { hosts.setActive(false) }

        hosts.setActive(true)
        for _ in 0..<200 where hosts.account.credential != nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        // After 401 before any successful directory list, pending numeric sessionsComputer.v1 and name must survive.
        #expect(defaults.string(forKey: "sessionsComputer.v1") == "2")
        #expect(defaults.string(forKey: "sessionsComputerName.v1") == "Beta")

        // Explicit signOut while still unresolved also preserves the pending legacy preference.
        await hosts.signOut()
        #expect(defaults.string(forKey: "sessionsComputer.v1") == "2")
        #expect(defaults.string(forKey: "sessionsComputerName.v1") == "Beta")

        // Re-authenticate and settle directory: Beta (second in list) is selected and migrated to its fingerprint.
        account.signIn()
        for _ in 0..<200 where account.credential != "fresh-cred" {
            try await Task.sleep(for: .milliseconds(5))
        }
        hosts.handleCredentialChanged()
        hosts.setActive(true)
        for _ in 0..<200 where hosts.openSessionsHost != HostID(rawValue: fpBeta) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(hosts.openSessionsHost == HostID(rawValue: fpBeta))
        #expect(defaults.string(forKey: "sessionsComputer.v1") == fpBeta)
        #expect(defaults.string(forKey: "sessionsComputerName.v1") == "Beta")
        #expect(hosts.isProjectOpen("beta-repo", on: HostID(rawValue: fpBeta)))
    }

    // MARK: - Deep link, genuine sign-in handoff & credential switch (Finding 4)

    @MainActor @Test func deepLinkSignInHandoffRequiresNewApprovalAndUpdatesRouteCredentials() async throws {
        let suite = "DeepLinkFlow.\(UUID().uuidString)"
        let domain = "signin-\(UUID().uuidString.lowercased())"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let origin = "https://\(domain).test"
        try keychain.saveDeviceCredential("cred-account-a")

        let approveGate = DispatchSemaphore(value: 0)
        let approval = ApprovalFlag()
        let rowA = AccountComputer(id: MockData.mac.rawValue, relayHostID: "1", name: "Mac A", info: .init(platform: "macos"), fingerprint: MockData.mac.rawValue, online: true)
        let rowB = AccountComputer(id: MockData.studio.rawValue, relayHostID: "5", name: "Mac Studio", info: .init(platform: "macos"), fingerprint: MockData.studio.rawValue, online: true)
        GatedStubProtocol.register(domain: domain) { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("SignOutClient") {
                return (200, Data("{}".utf8))
            }
            if path.hasSuffix("StartEnrollment") {
                return (200, Data(#"{"deviceCode":"dev-switch","userCode":"BCDF-GHJK","verificationUri":"https://\#(domain).test/add","verificationUriComplete":"https://\#(domain).test/add?code=BCDF-GHJK","expiresIn":600,"interval":1}"#.utf8))
            }
            if path.hasSuffix("PollEnrollment") {
                if !approval.isApproved {
                    _ = approveGate.wait(timeout: .now() + 2)
                }
                if approval.isApproved {
                    return (200, Data(#"{"state":"ENROLLMENT_STATE_APPROVED","clientId":"108000000000000002","credential":"cred-account-b","relayUrl":"wss://\#(domain).test/relay/client","account":{"username":"accountb","displayName":"Account B"}}"#.utf8))
                }
                return (200, Data(#"{"state":"ENROLLMENT_STATE_PENDING"}"#.utf8))
            }
            if request.value(forHTTPHeaderField: "Authorization") == "Bearer cred-account-b" {
                return (200, GatedStubProtocol.encodeHosts([rowB]))
            }
            return (200, GatedStubProtocol.encodeHosts([rowA]))
        }
        defer {
            approveGate.signal()
            GatedStubProtocol.unregister(domain: domain)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteDeviceCredential()
            try? keychain.savePendingSignOuts([])
            try? keychain.deleteComputer(fingerprint: MockData.studio.rawValue)
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [GatedStubProtocol.self]
        let service = AccountService(origin: URL(string: origin)!, session: URLSession(configuration: config))
        let account = AccountStore(service: service, keychain: keychain, presentWebSession: false, sleep: { _ in try await Task.sleep(for: .milliseconds(5)) })
        var credentialsSeen: [String] = []
        let hosts = Hosts(
            defaults: defaults,
            service: service,
            keychain: keychain,
            account: account,
            connectionFactory: { _, credential in
                credentialsSeen.append(credential)
                return MockConnection()
            }
        )
        defer { hosts.setActive(false) }

        hosts.setActive(true)
        for _ in 0..<200 where hosts.computers.isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(credentialsSeen == ["cred-account-a"])

        // Non-runner URLs are ignored; malformed runner://pair opens Link screen with error.
        hosts.handleIncomingURL(URL(string: "https://example.com/pair")!)
        #expect(hosts.pairingPresentation == nil)
        hosts.handleIncomingURL(URL(string: "runner://pair?v=2&fp=\(Self.fpHex)&k=\(Self.secret16)&r=1")!)
        #expect(hosts.pairingPresentation?.start == .link(parsed: nil, error: .unsupportedVersion))
        let firstRevision = hosts.pairingPresentation?.revision ?? -1

        // Valid runner://pair deep link updates the open sheet and bumps revision.
        let validLink = PairingLink(
            fingerprint: MockData.studio.rawValue,
            secret: MockConnection.pairingSecret,
            name: "Mac Studio",
            relayHostID: "5",
            origin: origin
        )
        hosts.handleIncomingURL(URL(string: try validLink.encode())!)
        #expect(hosts.pairingPresentation?.start == .link(parsed: validLink, error: nil))
        #expect((hosts.pairingPresentation?.revision ?? 0) > firstRevision)

        // Cancelling sign-in while an OLD credential is still present must NOT falsely resume Confirm.
        hosts.signInForPairing(validLink)
        #expect(hosts.pairingPresentation == nil)
        #expect(hosts.pendingPairingLinkAfterSignIn == validLink)
        #expect(account.showingSignIn)
        account.cancel()
        hosts.handleSignInDismissed()
        #expect(hosts.pendingPairingLinkAfterSignIn == nil)
        #expect(hosts.pairingPresentation == nil)

        // Completing a genuine NEW sign-in updates credential, discards old-credential HostStores, and resumes Confirm.
        approval.approve()
        approveGate.signal()
        hosts.signInForPairing(validLink)
        for _ in 0..<200 where account.credential != "cred-account-b" || account.showingSignIn {
            try await Task.sleep(for: .milliseconds(5))
        }
        hosts.handleCredentialChanged()
        hosts.handleSignInDismissed()
        #expect(account.credential == "cred-account-b")
        #expect(hosts.pendingPairingLinkAfterSignIn == nil)
        #expect(hosts.pairingPresentation?.start == .link(parsed: validLink, error: nil))
        for _ in 0..<200 where !credentialsSeen.contains("cred-account-b") {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(credentialsSeen.last == "cred-account-b")

        // Link without any usable route reports .noRelayRoute; wrong origin reports .wrongOrigin.
        let noRoute = PairingLink(fingerprint: MockData.studio.rawValue, secret: MockConnection.pairingSecret, lan: nil, tailscale: nil, relayHostID: nil, origin: origin)
        await hosts.pair(link: noRoute)
        #expect(hosts.pairingAttempt == .failed(.noRelayRoute))

        let foreignOrigin = PairingLink(fingerprint: MockData.studio.rawValue, secret: MockConnection.pairingSecret, relayHostID: "5", origin: "https://other.example.test")
        await hosts.pair(link: foreignOrigin)
        #expect(hosts.pairingAttempt == .failed(.wrongOrigin("https://other.example.test")))

        // A 401/4401 (.signedOut) during pairing clears the dead credential and removes old-credential HostStores.
        let signedOutConn = MockConnection(connects: false)
        let hostsWithDeadCred = Hosts(
            defaults: defaults,
            service: service,
            keychain: keychain,
            account: account,
            connectionFactory: { _, _ in signedOutConn }
        )
        defer { hostsWithDeadCred.setActive(false) }
        await hostsWithDeadCred.pair(link: validLink)
        for _ in 0..<200 where !(await signedOutConn.hasClient) {
            try await Task.sleep(for: .milliseconds(5))
        }
        await signedOutConn.state(.signedOut)
        for _ in 0..<200 where hostsWithDeadCred.pairingAttempt != .failed(.notSignedIn) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(hostsWithDeadCred.pairingAttempt == .failed(.notSignedIn))
        #expect(account.credential == nil)
        #expect(hostsWithDeadCred.computers.isEmpty)
    }

    @MainActor @Test func signedOutPhoneWithSavedKeyOffersSignInThenEnforcesAlreadyPaired() async throws {
        let suite = "SignedOutSavedKey.\(UUID().uuidString)"
        let domain = "signedoutkey-\(UUID().uuidString.lowercased())"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let origin = "https://\(domain).test"
        let saved = PairedComputer(
            privateKey: Data(repeating: 0x33, count: 32),
            publicKey: MockData.studioKey,
            name: "Mac Studio",
            pairedAt: Date(timeIntervalSince1970: 1_792_000_000)
        )
        let fp = saved.fingerprint
        try keychain.saveComputer(saved)

        let rowStudio = AccountComputer(id: fp, relayHostID: "5", name: "Mac Studio", info: .init(platform: "macos"), fingerprint: fp, online: true)
        GatedStubProtocol.register(domain: domain) { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("SignOutClient") {
                return (200, Data("{}".utf8))
            }
            if path.hasSuffix("StartEnrollment") {
                return (200, Data(#"{"deviceCode":"dev-saved","userCode":"BCDF-GHJK","verificationUri":"https://\#(domain).test/add","verificationUriComplete":"https://\#(domain).test/add?code=BCDF-GHJK","expiresIn":600,"interval":1}"#.utf8))
            }
            if path.hasSuffix("PollEnrollment") {
                return (200, Data(#"{"state":"ENROLLMENT_STATE_APPROVED","clientId":"108000000000000003","credential":"cred-restored","relayUrl":"wss://\#(domain).test/relay/client","account":{"username":"demo","displayName":"Demo"}}"#.utf8))
            }
            return (200, GatedStubProtocol.encodeHosts([rowStudio]))
        }
        defer {
            GatedStubProtocol.unregister(domain: domain)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteDeviceCredential()
            try? keychain.savePendingSignOuts([])
            try? keychain.deleteComputer(fingerprint: fp)
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [GatedStubProtocol.self]
        let service = AccountService(origin: URL(string: origin)!, session: URLSession(configuration: config))
        let account = AccountStore(service: service, keychain: keychain, presentWebSession: false, sleep: { _ in })
        let hosts = Hosts(
            defaults: defaults,
            service: service,
            keychain: keychain,
            account: account,
            connectionFactory: { _, _ in MockConnection() },
            directRouteProbe: stubDirectProbe
        )
        defer { hosts.setActive(false) }

        let link = PairingLink(
            fingerprint: fp,
            secret: MockConnection.pairingSecret,
            name: "Mac Studio",
            relayHostID: "5",
            origin: origin
        )
        hosts.handleIncomingURL(URL(string: try link.encode())!)
        #expect(hosts.pairingPresentation?.start == .link(parsed: link, error: nil))

        // While signed out, even though computer.<fp> is in Keychain, Sign in is offered first (NOT .alreadyPaired).
        #expect(hosts.pairingValidationFailure(for: link) == .notSignedIn)
        await hosts.pair(link: link)
        #expect(hosts.pairingAttempt == .failed(.notSignedIn))

        // After signing in, Confirm resumes and now protects the healthy saved key with .alreadyPaired.
        hosts.signInForPairing(link)
        for _ in 0..<200 where account.credential != "cred-restored" || account.showingSignIn {
            try await Task.sleep(for: .milliseconds(5))
        }
        hosts.handleCredentialChanged()
        hosts.handleSignInDismissed()
        #expect(hosts.pairingPresentation?.start == .link(parsed: link, error: nil))
        #expect(hosts.pairingValidationFailure(for: link) == .alreadyPaired)
        await hosts.pair(link: link)
        #expect(hosts.pairingAttempt == .failed(.alreadyPaired))
        #expect(try keychain.computer(fingerprint: fp) == saved)

        let id = HostID(rawValue: fp)
        hosts.dismissPairing()
        hosts.setActive(true)
        await hosts.refreshComputers()
        try hosts.applyTestRouteUpdate(for: id, lan: DirectEndpoint(address: "192.168.1.2"))
        func toggle(_ route: RouteKind) throws {
            let policy = hosts.computer(id)?.routeOverride ?? .init()
            try hosts.setRoutePolicy(policy.toggling(route, configured: hosts.availableRoutes(for: id)), for: id)
        }
        for relayEnabled in [true, false] {
            if !relayEnabled { try toggle(.relay) }
            await hosts.signOut()
            try toggle(.lan)
            #expect(hosts.routesTurnedOff(for: id))
            try toggle(.lan)
            #expect(!hosts.routesTurnedOff(for: id))
            #expect((hosts.computer(id)?.routeOverride == nil) == relayEnabled)
            account.signIn()
            for _ in 0..<200 where account.credential == nil {
                try await Task.sleep(for: .milliseconds(5))
            }
            hosts.handleCredentialChanged()
            await hosts.refreshComputers()
            #expect(hosts.effectiveRoutes(for: id) == (relayEnabled ? [.lan, .relay] : [.lan]))
        }
        try toggle(.relay)
        await hosts.signOut()
        try toggle(.lan)
        #expect(hosts.routesTurnedOff(for: id))
        account.signIn()
        for _ in 0..<200 where account.credential == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        hosts.handleCredentialChanged()
        await hosts.refreshComputers()
        #expect(hosts.hasUsableRelay(for: fp))
        #expect(hosts.routesTurnedOff(for: id))
        #expect(hosts.dialPlan(for: fp).targets.isEmpty)
        #expect(hosts.computer(id)?.isRunning == false)
        #expect(try keychain.computer(fingerprint: fp) == saved)
        try toggle(.lan)
        #expect(hosts.effectiveRoutes(for: id) == [.lan])
        #expect(hosts.isRouteDisabled(.relay, for: id))
    }

    @Test func wireErrorsMapCleanlyForLinkAndPinModes() {
        #expect(HostClient.failure(ChannelReject.pinLocked).state == .pinLocked)
        #expect(HostClient.failure(ChannelReject.noPin).state == .noPin)
        #expect(HostClient.failure(ChannelReject.wrongPin).state == .wrongPin)
        #expect(HostClient.failure(HostKeyMismatchError()).state == .keyMismatch)
        #expect(HostClient.failure(ChannelReject.badHandshake).state == .badHandshake)
        #expect(PairingFailure.from(mode: .link, state: .noPin, saveError: nil) == .expired)
        #expect(PairingFailure.from(mode: .link, state: .pinLocked, saveError: nil) == .expired)
        #expect(PairingFailure.from(mode: .link, state: .wrongPin, saveError: nil) == .replaced)
        #expect(PairingFailure.from(mode: .link, state: .unknownDevice, saveError: nil) == .connection(.badHandshake))
        #expect(PairingFailure.from(mode: .pin, state: .wrongPin, saveError: nil) == .wrongPin)
        #expect(PairingFailure.from(mode: .pin, state: .pinLocked, saveError: nil) == .pinLocked)
        #expect(PairingFailure.from(mode: .pin, state: .noPin, saveError: nil) == .noPin)
        #expect(PairingFailure.from(mode: .pin, state: .unknownDevice, saveError: nil) == .connection(.badHandshake))
        for transient: ConnectionState? in [.reconnecting, .connecting, .disconnected, nil] {
            let mapped = PairingFailure.from(mode: .pin, state: transient, saveError: nil)
            #expect(mapped == .connection(.disconnected))
            let message = mapped.pinMessage(for: "Mac Studio")
            #expect(!message.localizedCaseInsensitiveContains("reconnecting"))
            #expect(message == "Couldn’t reach Mac Studio over Runner relay. Enter the PIN again.")
        }
        #expect(PairingFailure.from(state: .keyMismatch, saveError: nil) == .keyMismatch)
        #expect(PairingFailure.from(state: .badHandshake, saveError: nil) == .connection(.badHandshake))
        #expect(ConnectionState.unknownDevice.message == "This computer no longer recognizes this iPhone")
        for error in [PairingLinkError.invalidLanAddress, .invalidTailscaleAddress] {
            #expect(!error.message.localizedCaseInsensitiveContains("tailscale"))
            #expect(!error.message.localizedCaseInsensitiveContains("local network"))
        }
    }

    @MainActor @Test func nonEchoingManualPairingFieldHidesValidAndMalformedLinksAndSuppressesVoiceOverValue() async throws {
        var hasInput = false
        var submitted: [String] = []
        var typingNotifications = 0
        let fieldView = NonEchoingPairingLinkField(
            placeholder: "Paste runner://pair link…",
            isDisabled: false,
            textColor: .label,
            placeholderColor: .secondaryLabel,
            tintColor: .systemGreen,
            font: .monospacedSystemFont(ofSize: 13, weight: .regular),
            clearToken: 0,
            submitToken: 0,
            hasInput: Binding(get: { hasInput }, set: { hasInput = $0 }),
            onTypingChanged: { typingNotifications += 1 },
            onSubmit: { submitted.append($0) }
        )
        let coordinator = fieldView.makeCoordinator()
        let textField = NonEchoingLinkTextField(frame: .zero)
        textField.delegate = coordinator
        textField.isSecureTextEntry = true
        textField.onPasteFallback = { [weak coordinator, weak textField] value in
            coordinator?.consumeSubmitted(value, field: textField)
        }

        #expect(textField.isSecureTextEntry)
        #expect(!textField.canPerformAction(#selector(UIResponderStandardEditActions.copy(_:)), withSender: nil))
        #expect(!textField.canPerformAction(#selector(UIResponderStandardEditActions.cut(_:)), withSender: nil))
        #expect(!textField.canPerformAction(#selector(UIResponderStandardEditActions.selectAll(_:)), withSender: nil))

        // Native Paste of a valid link never echoes into textField.text or accessibilityValue.
        let canarySecret = PairingLink.encodeBase64URLNoPad(Data(repeating: 0x5a, count: 24))
        let validLink = PairingLink(fingerprint: Self.fp, secret: canarySecret, name: "Studio", lan: "192.168.1.42")
        let encodedValid = try validLink.encode()
        textField.isHandlingPaste = true
        let allowValid = coordinator.textField(textField, shouldChangeCharactersIn: NSRange(location: 0, length: 0), replacementString: encodedValid)
        textField.isHandlingPaste = false
        #expect(!allowValid)
        #expect(textField.text == "")
        #expect(textField.accessibilityValue == nil)
        #expect(!hasInput)
        #expect(submitted.last == encodedValid)
        let parsed = try PairingLink.parse(try #require(submitted.last))
        #expect(parsed.fingerprint == Self.fp)
        #expect(!String(describing: parsed).contains(canarySecret))

        // Native Paste of a malformed link with a secret marker never echoes or retains raw text.
        let malformedMarker = "runner://pair?v=1&fp=notvalid&k=CANARY_MALFORMED_SECRET_987654"
        textField.isHandlingPaste = true
        let allowMalformed = coordinator.textField(textField, shouldChangeCharactersIn: NSRange(location: 0, length: 0), replacementString: malformedMarker)
        textField.isHandlingPaste = false
        #expect(!allowMalformed)
        #expect(textField.text == "")
        #expect(textField.accessibilityValue == nil)
        #expect(!hasInput)
        do {
            _ = try PairingLink.parse(try #require(submitted.last))
            Issue.record("Expected malformed link parse error")
        } catch let error as PairingLinkError {
            #expect(!error.message.contains("CANARY_MALFORMED_SECRET_987654"))
            #expect(!error.description.contains("CANARY_MALFORMED_SECRET_987654"))
        }

        // Single-character typing masks immediately, hides accessibilityValue, and clears on Return.
        _ = coordinator.textField(textField, shouldChangeCharactersIn: NSRange(location: 0, length: 0), replacementString: "r")
        _ = coordinator.textField(textField, shouldChangeCharactersIn: NSRange(location: 1, length: 0), replacementString: "x")
        #expect(hasInput)
        #expect(typingNotifications == 2)
        #expect(textField.accessibilityValue == nil)
        _ = coordinator.textFieldShouldReturn(textField)
        #expect(textField.text == "")
        #expect(!hasInput)
        #expect(submitted.last == "rx")

        // Hosted Review button (submitToken increment) clears textField immediately and delivers asynchronously outside updateUIView.
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let prev = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 200)
        var reviewSubmitted: [String] = []
        var reviewHasInput = false
        var reviewSubmitToken = 0
        func makeHosted() -> NonEchoingPairingLinkField {
            NonEchoingPairingLinkField(
                placeholder: "Paste runner://pair link…",
                isDisabled: false,
                textColor: .label,
                placeholderColor: .secondaryLabel,
                tintColor: .systemGreen,
                font: .monospacedSystemFont(ofSize: 13, weight: .regular),
                clearToken: 0,
                submitToken: reviewSubmitToken,
                hasInput: Binding(get: { reviewHasInput }, set: { reviewHasInput = $0 }),
                onTypingChanged: {},
                onSubmit: { reviewSubmitted.append($0) }
            )
        }
        let hostVC = UIHostingController(rootView: makeHosted())
        window.rootViewController = hostVC
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            prev?.makeKey()
        }
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(30))
        func findLinkField(in view: UIView) -> NonEchoingLinkTextField? {
            if let found = view as? NonEchoingLinkTextField { return found }
            for sub in view.subviews {
                if let found = findLinkField(in: sub) { return found }
            }
            return nil
        }
        let liveField = try #require(findLinkField(in: hostVC.view))
        _ = liveField.delegate?.textField?(liveField, shouldChangeCharactersIn: NSRange(location: 0, length: 0), replacementString: "a")
        _ = liveField.delegate?.textField?(liveField, shouldChangeCharactersIn: NSRange(location: 1, length: 0), replacementString: "b")
        #expect(reviewHasInput)
        #expect(liveField.accessibilityValue == nil)
        reviewSubmitToken = 1
        hostVC.rootView = makeHosted()
        window.layoutIfNeeded()
        // Synchronously cleared during updateUIView; delivery happens asynchronously outside the update pass.
        for _ in 0..<40 where reviewSubmitted.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(liveField.text == "")
        #expect(!reviewHasInput)
        #expect(reviewSubmitted == ["ab"])
    }

    @MainActor @Test func orphanedSavedKeyWithoutDirectoryRowOffersConfirmedForgetAndPreservesHealthyGuard() async throws {
        let suite = "OrphanSavedKey.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let saved = PairedComputer(
            privateKey: Data(repeating: 0x33, count: 32),
            publicKey: MockData.studioKey,
            name: "Mac Studio",
            pairedAt: Date(timeIntervalSince1970: 1_792_000_000)
        )
        let fp = saved.fingerprint
        let hostID = HostID(rawValue: fp)
        let localURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("runner-orphan-\(UUID().uuidString).json")
        let localStore = LocalComputerStore.file(at: localURL)

        defer {
            defaults.removePersistentDomain(forName: suite)
            try? FileManager.default.removeItem(at: localURL)
            try? FileManager.default.removeItem(at: localURL.appendingPathExtension("bad"))
            try? keychain.deleteDeviceCredential()
            try? keychain.deleteComputer(fingerprint: fp)
        }

        // 1) Signed out + corrupt/missing directory + surviving Keychain key + fresh LAN link.
        try keychain.saveComputer(saved)
        try Data("{corrupt".utf8).write(to: localURL)

        let lanLink = PairingLink(
            fingerprint: fp,
            secret: MockConnection.pairingSecret,
            name: "Mac Studio",
            lan: "192.168.1.42"
        )
        let hostsCorrupt = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: CanonicalOrigin.defaultOrigin)!),
            keychain: keychain,
            localDirectoryStore: localStore,
            connectionFactory: { _, _ in MockConnection(connects: true) }
        )
        defer { hostsCorrupt.setActive(false) }

        #expect(hostsCorrupt.computers.isEmpty)
        #expect(hostsCorrupt.pairingValidationFailure(for: lanLink) == .orphanedSavedKey)
        // Normal pair(link:) still refuses without explicit confirmation and keeps Keychain untouched.
        await hostsCorrupt.pair(link: lanLink)
        #expect(hostsCorrupt.pairingAttempt == .failed(.orphanedSavedKey))
        #expect(try keychain.computer(fingerprint: fp) == saved)

        // Explicit confirmed forget removes the orphaned key and pairs fresh.
        await hostsCorrupt.forgetOrphanedSavedKeyAndPair(link: lanLink)
        for _ in 0..<200 where hostsCorrupt.computer(hostID)?.pairing == nil {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(hostsCorrupt.computer(hostID)?.pairing != nil)
        #expect(hostsCorrupt.pairingAttempt == .idle)

        // Now that the computer IS really paired and present in computers, the healthy-pair guard holds.
        #expect(hostsCorrupt.pairingValidationFailure(for: lanLink) == .alreadyPaired)
        let freshKey = try #require(try keychain.computer(fingerprint: fp))
        await hostsCorrupt.forgetOrphanedSavedKeyAndPair(link: lanLink)
        #expect(hostsCorrupt.pairingAttempt == .failed(.alreadyPaired))
        #expect(try keychain.computer(fingerprint: fp) == freshKey)

        // 2) Signed out + previous relay-only local directory row (omitted from signed-out computers) + surviving key.
        var relayOnlyDir = LocalComputerDirectory()
        relayOnlyDir.upsert(
            fingerprint: fp,
            name: "Mac Studio",
            info: .init(platform: "macos"),
            relay: .init(hostID: "5", origin: CanonicalOrigin.defaultOrigin),
            routeOverride: ComputerRoutePolicy(useDefault: false, order: [.relay, .lan], disabled: []),
            pairedAt: freshKey.pairedAt,
            lastSeenAt: nil
        )
        try localStore.save(relayOnlyDir)
        let hostsRelayOnlySignedOut = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: CanonicalOrigin.defaultOrigin)!),
            keychain: keychain,
            localDirectoryStore: localStore,
            connectionFactory: { _, _ in MockConnection(connects: true) }
        )
        defer { hostsRelayOnlySignedOut.setActive(false) }

        #expect(hostsRelayOnlySignedOut.computers.isEmpty)
        let review = try #require(hostsRelayOnlySignedOut.routeUpdate(for: lanLink))
        await hostsRelayOnlySignedOut.forgetOrphanedSavedKeyAndPair(link: lanLink)
        #expect(hostsRelayOnlySignedOut.pairingAttempt == .failed(.alreadyPaired))
        try hostsRelayOnlySignedOut.applyRouteUpdate(review, from: lanLink)
        #expect(hostsRelayOnlySignedOut.computer(hostID)?.pairing == freshKey)
        #expect(hostsRelayOnlySignedOut.localDirectory.computers[fp]?.routeOverride == relayOnlyDir.computers[fp]?.routeOverride)
        #expect(try keychain.computer(fingerprint: fp) == freshKey)

        // 3) Transient initial local-directory load failure recovering with a healthy paired LAN row
        // must restore the visible healthy-pair guard instead of deleting the key.
        let survivingKey = try #require(try keychain.computer(fingerprint: fp))
        var healthyLanDir = LocalComputerDirectory()
        healthyLanDir.upsert(
            fingerprint: fp,
            name: "Mac Studio",
            info: .init(platform: "macos"),
            relay: nil,
            lan: LearnedEndpoint(endpoint: DirectEndpoint(address: "192.168.1.42", port: 41920), autoLearned: true),
            pairedAt: survivingKey.pairedAt,
            lastSeenAt: nil
        )
        let transientBox = StubLocalStoreBox(stored: healthyLanDir, failLoad: true, failSave: false)
        let transientStore = LocalComputerStore(load: { try transientBox.load() }, save: { try transientBox.save($0) })
        let hostsTransient = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: CanonicalOrigin.defaultOrigin)!),
            keychain: keychain,
            localDirectoryStore: transientStore,
            connectionFactory: { _, _ in MockConnection(connects: true) }
        )
        defer { hostsTransient.setActive(false) }

        // While still unreadable, never classify as orphaned, never point at a nonexistent row, and never delete Keychain.
        #expect(hostsTransient.computers.isEmpty)
        #expect(hostsTransient.pairingValidationFailure(for: lanLink) == .saveFailed(rollbackFailed: false))
        await hostsTransient.forgetOrphanedSavedKeyAndPair(link: lanLink)
        #expect(hostsTransient.pairingAttempt == .failed(.saveFailed(rollbackFailed: false)))
        #expect(try keychain.computer(fingerprint: fp) == survivingKey)

        // Once the disk read recovers, checking or invoking orphan forget hydrates the healthy LAN row
        // and enforces the healthy-pair guard without deleting the saved key.
        transientBox.setFailures(failLoad: false, failSave: false)
        await hostsTransient.forgetOrphanedSavedKeyAndPair(link: lanLink)
        #expect(hostsTransient.pairingAttempt == .failed(.alreadyPaired))
        #expect(hostsTransient.computer(hostID)?.pairing != nil)
        #expect(hostsTransient.pairingValidationFailure(for: lanLink) == .alreadyPaired)
        #expect(try keychain.computer(fingerprint: fp) == survivingKey)
    }

    @MainActor @Test func legacyIDMergePreservesDisjointFlagsAndRecencyDeterministically() async throws {
        let suite = "LegacyMerge.\(UUID().uuidString)"
        let domain = "legacymerge-\(UUID().uuidString.lowercased())"
        let origin = "https://\(domain).test"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let pairing = PairedComputer(
            privateKey: Data(repeating: 0x0a, count: 32),
            publicKey: MockData.studioKey,
            name: "Studio",
            pairedAt: Date(timeIntervalSince1970: 1_792_000_000)
        )
        let fp = pairing.fingerprint
        let hostID = HostID(rawValue: fp)
        try keychain.saveDeviceCredential("tok")
        try keychain.saveComputer(pairing)

        // Seed canonical fingerprint + current relay ID "5" + older alias "4" with overlapping AND disjoint keys.
        defaults.set([
            fp: ["project:canonical": false, "project:shared": true],
            "5": ["project:shared": false, "project:fromCurrent": false, "project:overlap": true],
            "4": ["project:overlap": false, "project:fromAlias": true],
        ], forKey: "sessionsOpen.v1")
        defaults.set([
            fp: ["project": ["p-fp"]],
            "5": ["project": ["p-cur", "p-fp"], "role": ["r-cur"]],
            "4": ["project": ["p-alias", "p-cur", "p-extra"], "crew": ["c-alias"]],
        ], forKey: NewSessionPickerRecency.storageKey)

        // Serve re-enrolled host with current relay ID "5" and older alias "4" sharing fingerprint `fp`.
        let olderRow = AccountComputer(id: fp, relayHostID: "4", name: "Studio", info: .init(platform: "macos"), fingerprint: fp, online: false, lastSeenAt: "2026-10-20T00:00:00Z")
        let currentRow = AccountComputer(id: fp, relayHostID: "5", name: "Studio", info: .init(platform: "macos"), fingerprint: fp, online: true, lastSeenAt: "2026-10-24T00:00:00Z")
        FailingDirectoryStub.setMode(.hosts([olderRow, currentRow]), at: domain)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FailingDirectoryStub.self]
        let service = AccountService(origin: URL(string: origin)!, session: URLSession(configuration: config))
        let hosts = Hosts(
            defaults: defaults,
            service: service,
            keychain: keychain,
            localDirectoryStore: .testIsolated(for: defaults),
            connectionFactory: { _, _ in MockConnection() }
        )
        defer {
            hosts.setActive(false)
            FailingDirectoryStub.remove(domain)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteDeviceCredential()
            try? keychain.deleteComputer(fingerprint: fp)
        }

        hosts.setActive(true)
        for _ in 0..<200 where hosts.isLoadingDirectory { try await Task.sleep(for: .milliseconds(5)) }

        // sessionsOpen prefers fingerprint > current relay ID "5" > alias "4", preserving disjoint flags.
        #expect(hosts.isProjectOpen("canonical", on: hostID) == false)
        #expect(hosts.isProjectOpen("shared", on: hostID) == true)
        #expect(hosts.isProjectOpen("fromCurrent", on: hostID) == false)
        #expect(hosts.isProjectOpen("overlap", on: hostID) == true)
        #expect(hosts.isProjectOpen("fromAlias", on: hostID) == true)

        // NewSessionPickerRecency merges disjoint kinds and deduplicates capped lists (max 3) deterministically.
        let recency = hosts.pickerRecency
        #expect(recency.recentIDs(computerID: fp, kind: .project, validIDs: ["p-fp", "p-cur", "p-alias", "p-extra"]) == ["p-fp", "p-cur", "p-alias"])
        #expect(recency.recentIDs(computerID: fp, kind: .role, validIDs: ["r-cur"]) == ["r-cur"])
        #expect(recency.recentIDs(computerID: fp, kind: .crew, validIDs: ["c-alias"]) == ["c-alias"])
        let rawRecency = defaults.dictionary(forKey: NewSessionPickerRecency.storageKey) as? [String: [String: [String]]]
        #expect(rawRecency?["4"] == nil && rawRecency?["5"] == nil)

        // 2) Local row pointing at older alias "4" must NOT promote "4" ahead of unresolved current "5"
        // before the remote directory arrives; current "5" must win conflicts and not be crowded out by "4"'s 3 recents.
        let suite2 = "LegacyMergeLocalAlias.\(UUID().uuidString)"
        let defaults2 = UserDefaults(suiteName: suite2)!
        defer { defaults2.removePersistentDomain(forName: suite2) }
        defaults2.set([
            "4": ["project:overlap": false, "project:fromAlias": true],
            "5": ["project:overlap": true, "project:fromCurrent": false],
        ], forKey: "sessionsOpen.v1")
        defaults2.set([
            "4": ["project": ["p-4a", "p-4b", "p-4c"], "crew": ["c-4"]],
            "5": ["project": ["p-5a", "p-5b"], "role": ["r-5"]],
        ], forKey: NewSessionPickerRecency.storageKey)

        let localStore2 = LocalComputerStore.testIsolated(for: defaults2)
        var localPointingAtOld = LocalComputerDirectory()
        localPointingAtOld.upsert(
            fingerprint: fp,
            name: "Studio",
            info: .init(platform: "macos"),
            relay: .init(hostID: "4", origin: origin),
            pairedAt: pairing.pairedAt,
            lastSeenAt: nil
        )
        try localStore2.save(localPointingAtOld)

        let hosts2 = Hosts(
            defaults: defaults2,
            service: service,
            keychain: keychain,
            localDirectoryStore: localStore2,
            connectionFactory: { _, _ in MockConnection() }
        )
        defer { hosts2.setActive(false) }

        hosts2.setActive(true)
        for _ in 0..<200 where hosts2.isLoadingDirectory { try await Task.sleep(for: .milliseconds(5)) }

        #expect(hosts2.isProjectOpen("overlap", on: hostID) == true, "current relay ID 5 must beat cached alias 4 on conflicts")
        #expect(hosts2.isProjectOpen("fromCurrent", on: hostID) == false)
        #expect(hosts2.isProjectOpen("fromAlias", on: hostID) == true)
        #expect(
            hosts2.pickerRecency.recentIDs(computerID: fp, kind: .project, validIDs: ["p-5a", "p-5b", "p-4a", "p-4b", "p-4c"])
                == ["p-5a", "p-5b", "p-4a"],
            "cached alias 4's three recents must not crowd out current relay ID 5"
        )
        #expect(hosts2.pickerRecency.recentIDs(computerID: fp, kind: .role, validIDs: ["r-5"]) == ["r-5"])
        #expect(hosts2.pickerRecency.recentIDs(computerID: fp, kind: .crew, validIDs: ["c-4"]) == ["c-4"])
    }

    @MainActor @Test func forgetHostAfterFailedDirectoryWriteKeepsRemovalInMemoryAndPreventsResurrection() async throws {
        let suite = "ForgetFailedWrite.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let pairing = PairedComputer(
            privateKey: Data(repeating: 0x11, count: 32),
            publicKey: MockData.studioKey,
            name: "Studio",
            pairedAt: Date(timeIntervalSince1970: 1_792_000_000)
        )
        let fp = pairing.fingerprint
        let hostID = HostID(rawValue: fp)
        try keychain.saveComputer(pairing)

        var initial = LocalComputerDirectory()
        initial.upsert(
            fingerprint: fp,
            name: "Studio",
            info: .init(platform: "macos"),
            relay: nil,
            lan: LearnedEndpoint(endpoint: DirectEndpoint(address: "10.0.0.99", port: 41925), autoLearned: false),
            routeOverride: ComputerRoutePolicy(useDefault: false, order: [.relay, .lan], disabled: []),
            pairedAt: pairing.pairedAt,
            lastSeenAt: nil
        )
        let box = StubLocalStoreBox(stored: initial, failLoad: false, failSave: true)
        let localStore = LocalComputerStore(load: { try box.load() }, save: { try box.save($0) })

        let hosts = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: CanonicalOrigin.defaultOrigin)!),
            keychain: keychain,
            localDirectoryStore: localStore,
            connectionFactory: { _, _ in MockConnection(connects: true) }
        )
        defer {
            hosts.setActive(false)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteComputer(fingerprint: fp)
        }

        // Forget deletes Keychain key; localDirectoryStore.save throws, but in-memory removal must persist.
        await hosts.forgetHost(hostID)
        #expect(try keychain.computer(fingerprint: fp) == nil)
        #expect(hosts.localDirectory.computers[fp] == nil)
        #expect(hosts.directoryError != nil)

        // Once disk writes recover, re-pairing must NOT resurrect the forgotten manual LAN endpoint or override.
        box.setFailures(failLoad: false, failSave: false)
        let newPairing = PairedComputer(
            privateKey: Data(repeating: 0x22, count: 32),
            publicKey: MockData.studioKey,
            name: "Studio",
            pairedAt: Date(timeIntervalSince1970: 1_793_000_000)
        )
        let freshLAN = DirectEndpoint(address: "192.168.1.50", port: 41920)
        try hosts.savePairedAtomically(
            newPairing,
            relay: nil,
            lan: freshLAN,
            welcome: nil,
            fallbackName: "Studio",
            fallbackInfo: .init(platform: "macos")
        )
        let savedEntry = try #require(hosts.localDirectory.computers[fp])
        #expect(savedEntry.lan == LearnedEndpoint(endpoint: freshLAN, autoLearned: true))
        #expect(savedEntry.routeOverride == nil)
    }

    @MainActor @Test func credentialLossStopsPairingStoreSeparatelyAndExitsDirectoryPolling() async throws {
        let suite = "CredLossCleanup.\(UUID().uuidString)"
        let domain = "credloss-\(UUID().uuidString.lowercased())"
        let origin = "https://\(domain).test"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let pairing = PairedComputer(
            privateKey: Data(repeating: 0x44, count: 32),
            publicKey: MockData.studioKey,
            name: "Studio",
            pairedAt: Date(timeIntervalSince1970: 1_792_000_000)
        )
        let fp = pairing.fingerprint
        try keychain.saveDeviceCredential("live-cred")

        // 1) 401 on refreshComputers exits the directory poll loop instead of continuing to wake every 10 s.
        let unauthFlag = OSAllocatedUnfairLock(initialState: false)
        GatedStubProtocol.register(domain: domain) { request in
            if request.url?.path.hasSuffix("SignOutClient") == true {
                return (200, Data("{}".utf8))
            }
            if unauthFlag.withLock({ $0 }) {
                return (401, Data(#"{"code":"unauthenticated","message":"Removed"}"#.utf8))
            }
            return (200, GatedStubProtocol.encodeHosts([]))
        }
        defer {
            GatedStubProtocol.unregister(domain: domain)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteDeviceCredential()
            try? keychain.savePendingSignOuts([])
            try? keychain.deleteComputer(fingerprint: fp)
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [GatedStubProtocol.self]
        let service = AccountService(origin: URL(string: origin)!, session: URLSession(configuration: config))
        let account = AccountStore(service: service, keychain: keychain, presentWebSession: false, sleep: { _ in })
        let localStore = LocalComputerStore.testIsolated(for: defaults)
        var initialLocal = LocalComputerDirectory()
        initialLocal.upsert(
            fingerprint: fp,
            name: "Studio",
            info: .init(platform: "macos"),
            relay: .init(hostID: "5", origin: origin),
            lan: LearnedEndpoint(endpoint: DirectEndpoint(address: "192.168.1.42", port: 41920), autoLearned: true),
            pairedAt: pairing.pairedAt,
            lastSeenAt: nil
        )
        try localStore.save(initialLocal)

        let pairingConn = MockConnection(connects: false)
        let hosts = Hosts(
            defaults: defaults,
            service: service,
            keychain: keychain,
            account: account,
            localDirectoryStore: localStore,
            connectionFactory: { _, _ in pairingConn },
            directRouteProbe: stubDirectProbe
        )
        defer { hosts.setActive(false) }

        unauthFlag.withLock { $0 = true }
        hosts.setActive(true)
        for _ in 0..<200 where account.credential != nil || hosts.isDirectoryPollingActive {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(account.credential == nil)
        #expect(!hosts.isDirectoryPollingActive)

        // 2) handleCredentialChanged(nil) stops an active pairing store separately (never keeping it in computers)
        // and stops polling even when localDirectory has a LAN entry for that fingerprint.
        try keychain.saveDeviceCredential("live-cred-2")
        unauthFlag.withLock { $0 = false }
        let account2 = AccountStore(service: service, keychain: keychain, presentWebSession: false, sleep: { _ in })
        let pairingConn2 = MockConnection(connects: false)
        let hosts2 = Hosts(
            defaults: defaults,
            service: service,
            keychain: keychain,
            account: account2,
            localDirectoryStore: localStore,
            connectionFactory: { _, _ in pairingConn2 },
            directRouteProbe: stubDirectProbe
        )
        defer { hosts2.setActive(false) }

        hosts2.setActive(true)
        for _ in 0..<200 where hosts2.isLoadingDirectory {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(hosts2.isDirectoryPollingActive)

        let link = PairingLink(fingerprint: fp, secret: MockConnection.pairingSecret, name: "Studio", lan: "192.168.1.42", relayHostID: "5", origin: origin)
        await hosts2.pair(link: link)
        for _ in 0..<200 where !(await pairingConn2.hasClient) {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(hosts2.activePairingRunning)

        account2.clearInvalidCredential()
        hosts2.handleCredentialChanged()
        for _ in 0..<200 where hosts2.activePairingRunning || hosts2.isDirectoryPollingActive {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(!hosts2.activePairingRunning)
        #expect(!hosts2.isDirectoryPollingActive)
        #expect(hosts2.computers.isEmpty)
    }

    @MainActor @Test func linkPairingTimeoutMapsToUnreachableWithRetryInsteadOfReconnecting() async throws {
        // Transient states in .link mode map to unreachable (.connection(.disconnected)) without "Reconnecting".
        for transient: ConnectionState? in [.reconnecting, .connecting, .disconnected, nil] {
            let mapped = PairingFailure.from(mode: .link, state: transient, saveError: nil)
            #expect(mapped == .connection(.disconnected))
            let lanOnlyMsg = mapped.linkConnectionMessage(for: "Mac Studio", hasLAN: true, hasRelay: false)
            let relayOnlyMsg = mapped.linkConnectionMessage(for: "Mac Studio", hasLAN: false, hasRelay: true)
            let bothMsg = mapped.linkConnectionMessage(for: "Mac Studio", hasLAN: true, hasRelay: true)
            for msg in [lanOnlyMsg, relayOnlyMsg, bothMsg] {
                #expect(!msg.localizedCaseInsensitiveContains("reconnecting"))
                #expect(msg.localizedCaseInsensitiveContains("try again"))
            }
        }
        // ConnectionState messages do not mix link and PIN wording.
        #expect(!ConnectionState.noPin.message.localizedCaseInsensitiveContains("link"))
        #expect(!ConnectionState.wrongPin.message.localizedCaseInsensitiveContains("link"))
        #expect(!ConnectionState.pinLocked.message.localizedCaseInsensitiveContains("pin"))

        // End-to-end one-shot link pairing timeout through HostClient resolves to .connection(.disconnected).
        actor HangDirectRoute: ChannelRoute {
            private var openWaiter: CheckedContinuation<Void, Error>?
            func open() async throws {
                try await withCheckedThrowingContinuation { openWaiter = $0 }
            }
            func send(_ frame: Data) async throws {}
            func receive() async throws -> Data { throw RouteFailure(state: .disconnected) }
            func sendPing() async -> Bool { false }
            func close() async {
                let w = openWaiter
                openWaiter = nil
                w?.resume(throwing: RouteFailure(state: .reconnecting))
            }
        }
        let suite = "LinkTimeout.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)
        let hosts = Hosts(
            defaults: defaults,
            service: AccountService(origin: URL(string: CanonicalOrigin.defaultOrigin)!),
            keychain: keychain,
            localDirectoryStore: .testIsolated(for: defaults),
            connectionFactory: { _, _ in
                HostClient(
                    route: HangDirectRoute(),
                    routeKind: .lan,
                    directBudget: 0.1
                )
            }
        )
        defer {
            hosts.setActive(false)
            defaults.removePersistentDomain(forName: suite)
        }
        let link = PairingLink(fingerprint: Self.fp, secret: MockConnection.pairingSecret, name: "Studio", lan: "192.168.1.42")
        await hosts.pair(link: link)
        for _ in 0..<200 where hosts.pairingAttempt != .failed(.connection(.disconnected)) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(hosts.pairingAttempt == .failed(.connection(.disconnected)))
    }

    @Test func foreignOriginRelayIDCollisionDoesNotHidePairedLanComputer() {
        let localFP = Self.fp
        let otherFP = "aaaa bbbb cccc dddd eeee"
        var dir = LocalComputerDirectory()
        dir.upsert(
            fingerprint: localFP,
            name: "LAN Studio",
            info: .init(platform: "macos"),
            relay: .init(hostID: "1", origin: "https://staging.example.test"),
            lan: LearnedEndpoint(endpoint: DirectEndpoint(address: "192.168.1.42", port: 41920), autoLearned: true),
            pairedAt: Date(timeIntervalSince1970: 1_792_000_000),
            lastSeenAt: nil
        )
        let currentHubHost = AccountComputer(
            id: otherFP,
            relayHostID: "1",
            name: "Prod Mac",
            info: .init(platform: "macos"),
            fingerprint: otherFP,
            online: true
        )
        let merged = dir.merged(
            origin: "https://prod.example.test",
            relayHosts: [currentHubHost],
            isPaired: { $0 == localFP }
        )
        #expect(merged.contains(where: { $0.fingerprint == localFP }))
        #expect(merged.contains(where: { $0.fingerprint == otherFP }))
    }

    @MainActor @Test func signInDuringPairingAndIncomingLinkWhileSignInShowingReopenPairingSheet() async throws {
        let suite = "SignInSheetSerial.\(UUID().uuidString)"
        let domain = "signinsheet-\(UUID().uuidString.lowercased())"
        let origin = "https://\(domain).test"
        let defaults = UserDefaults(suiteName: suite)!
        let keychain = KeychainStore(service: suite)

        let approval = ApprovalFlag()
        let approveGate = DispatchSemaphore(value: 0)
        GatedStubProtocol.register(domain: domain) { request in
            let path = request.url?.path ?? ""
            if path.hasSuffix("SignOutClient") {
                return (200, Data("{}".utf8))
            }
            if path.hasSuffix("StartEnrollment") {
                return (200, Data(#"{"deviceCode":"dev-sheet","userCode":"WXYZ-1234","verificationUri":"https://\#(domain).test/add","verificationUriComplete":"https://\#(domain).test/add?code=WXYZ-1234","expiresIn":600,"interval":1}"#.utf8))
            }
            if path.hasSuffix("PollEnrollment") {
                if !approval.isApproved {
                    _ = approveGate.wait(timeout: .now() + .seconds(5))
                }
                if approval.isApproved {
                    return (200, Data(#"{"state":"ENROLLMENT_STATE_APPROVED","clientId":"108000000000000009","credential":"cred-sheet-new","relayUrl":"wss://\#(domain).test/relay/client","account":{"username":"demo","displayName":"Demo"}}"#.utf8))
                }
                return (200, Data(#"{"state":"ENROLLMENT_STATE_PENDING"}"#.utf8))
            }
            return (200, GatedStubProtocol.encodeHosts([]))
        }
        defer {
            approveGate.signal()
            GatedStubProtocol.unregister(domain: domain)
            defaults.removePersistentDomain(forName: suite)
            try? keychain.deleteDeviceCredential()
            try? keychain.savePendingSignOuts([])
        }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [GatedStubProtocol.self]
        let service = AccountService(origin: URL(string: origin)!, session: URLSession(configuration: config))
        let account = AccountStore(service: service, keychain: keychain, presentWebSession: false, sleep: { _ in })
        let store = Hosts(
            defaults: defaults,
            service: service,
            keychain: keychain,
            account: account,
            localDirectoryStore: .testIsolated(for: defaults),
            connectionFactory: { _, _ in MockConnection() }
        )
        defer { store.setActive(false) }

        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let prev = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 393, height: 852)
        let controller = UIHostingController(rootView: ContentView().environment(store))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            prev?.makeKey()
        }

        func pump(_ ms: Int = 50) async throws {
            window.setNeedsLayout()
            window.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(ms))
            window.setNeedsLayout()
            window.layoutIfNeeded()
        }

        // 1) Relay-only link -> Sign in -> approval flips credential & showingSignIn together.
        // PairingView must reopen cleanly (not dropped while SignInView is still dismissing).
        let relayLink = PairingLink(fingerprint: Self.fp, secret: Self.secret16, name: "Studio", relayHostID: "5", origin: origin)
        store.handleIncomingURL(URL(string: try relayLink.encode())!)
        for _ in 0..<40 where controller.presentedViewController == nil { try await pump(30) }
        let initialPairVC = try #require(controller.presentedViewController)

        store.signInForPairing(relayLink)
        // Wait for the original pairing sheet to dismiss and a distinct SignInView controller to present.
        for _ in 0..<80 where !account.showingSignIn || controller.presentedViewController == nil || controller.presentedViewController === initialPairVC {
            try await pump(30)
        }
        let signInVC = try #require(controller.presentedViewController)
        #expect(signInVC !== initialPairVC)

        approval.approve()
        approveGate.signal()
        for _ in 0..<60 where account.credential != "cred-sheet-new" { try await pump(30) }
        // Give UIKit full sheet dismissal + re-presentation time (real animations enabled!).
        for _ in 0..<80 where controller.presentedViewController == nil || controller.presentedViewController === signInVC {
            try await pump(30)
        }
        #expect(store.pairingPresentation?.start == .link(parsed: relayLink, error: nil))
        #expect(controller.presentedViewController != nil && controller.presentedViewController !== signInVC,
                "PairingView must re-present cleanly after SignInView finishes dismissing")

        // 2) Opening an incoming runner://pair link while SignInView is showing must dismiss SignIn and present PairingView.
        store.dismissPairing()
        for _ in 0..<60 where controller.presentedViewController != nil { try await pump(30) }
        account.showingSignIn = true
        for _ in 0..<60 where controller.presentedViewController == nil { try await pump(30) }
        let secondSignInVC = try #require(controller.presentedViewController)

        let incomingLAN = PairingLink(fingerprint: Self.fp, secret: Self.secret16, name: "Studio", lan: "192.168.1.42")
        store.handleIncomingURL(URL(string: try incomingLAN.encode())!)
        for _ in 0..<80 where controller.presentedViewController == nil || controller.presentedViewController === secondSignInVC {
            try await pump(30)
        }
        #expect(store.pairingPresentation?.start == .link(parsed: incomingLAN, error: nil))
        #expect(controller.presentedViewController != nil && controller.presentedViewController !== secondSignInVC,
                "Incoming pairing link during sign-in must cleanly dismiss SignInView and present PairingView")
    }
}

private final class StubLocalStoreBox: @unchecked Sendable {
    private let lock = NSLock()
    private var directory: LocalComputerDirectory
    private var shouldFailLoad: Bool
    private var shouldFailSave: Bool
    private var saves = 0

    init(stored: LocalComputerDirectory, failLoad: Bool, failSave: Bool) {
        self.directory = stored
        self.shouldFailLoad = failLoad
        self.shouldFailSave = failSave
    }

    var stored: LocalComputerDirectory { lock.withLock { directory } }
    var saveCalls: Int { lock.withLock { saves } }

    func setFailures(failLoad: Bool, failSave: Bool) {
        lock.withLock {
            shouldFailLoad = failLoad
            shouldFailSave = failSave
        }
    }

    func load() throws -> LocalComputerDirectory {
        try lock.withLock {
            if shouldFailLoad { throw SaveFailure() }
            return directory
        }
    }

    func save(_ next: LocalComputerDirectory) throws {
        try lock.withLock {
            saves += 1
            if shouldFailSave { throw SaveFailure() }
            directory = next
        }
    }
}

private final class ApprovalFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var approved = false
    var isApproved: Bool { lock.withLock { approved } }
    func approve() { lock.withLock { approved = true } }
}

private final class RequestCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var current: Int { lock.withLock { value } }
    @discardableResult func increment() -> Int {
        lock.withLock {
            value += 1
            return value
        }
    }
}

private final class GatedStubProtocol: URLProtocol, @unchecked Sendable {
    typealias Handler = @Sendable (URLRequest) -> (Int, Data)
    private static let lock = NSLock()
    nonisolated(unsafe) private static var handlers: [String: Handler] = [:]

    static func register(domain: String, handler: @escaping Handler) {
        lock.lock(); handlers["\(domain).test"] = handler; lock.unlock()
    }
    static func unregister(domain: String) {
        lock.lock(); handlers["\(domain).test"] = nil; lock.unlock()
    }
    private static func handler(for host: String?) -> Handler? {
        lock.lock(); defer { lock.unlock() }; return host.flatMap { handlers[$0] }
    }
    static func encodeHosts(_ hosts: [AccountComputer]) -> Data {
        struct WireHost: Encodable {
            var id: String
            var name: String
            var info: AccountComputer.Info
            var fingerprint: String
            var online: Bool
            var connectedAt: String?
            var lastSeenAt: String?
            var isSelf: Bool
            enum CodingKeys: String, CodingKey { case id, name, info, fingerprint, online, connectedAt, lastSeenAt; case isSelf = "self" }
        }
        struct List: Encodable { var hosts: [WireHost] }
        let wire = hosts.map {
            WireHost(
                id: $0.relayHostID ?? "1",
                name: $0.name,
                info: $0.info,
                fingerprint: $0.fingerprint,
                online: $0.online,
                connectedAt: $0.connectedAt,
                lastSeenAt: $0.lastSeenAt,
                isSelf: $0.isSelf
            )
        }
        return try! JSONEncoder().encode(List(hosts: wire))
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        guard let handler = Self.handler(for: request.url?.host) else {
            client?.urlProtocol(self, didFailWithError: URLError(.cannotFindHost))
            return
        }
        let (status, body) = handler(request)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private final class FailingDirectoryStub: URLProtocol, @unchecked Sendable {
    enum Mode: Sendable {
        case fail
        case hosts([AccountComputer])
    }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var modes: [String: Mode] = [:]

    static func setMode(_ mode: Mode, at domain: String) {
        lock.lock(); modes["\(domain).test"] = mode; lock.unlock()
    }
    static func remove(_ domain: String) {
        lock.lock(); modes["\(domain).test"] = nil; lock.unlock()
    }
    private static func mode(for host: String?) -> Mode? {
        lock.lock(); defer { lock.unlock() }; return host.flatMap { modes[$0] }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let mode = Self.mode(for: request.url?.host) ?? .fail
        if request.url?.path.hasSuffix("SignOutClient") == true {
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data("{}".utf8))
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        switch mode {
        case .fail:
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 503, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(#"{"code":"unavailable","message":"Offline"}"#.utf8))
            client?.urlProtocolDidFinishLoading(self)
        case .hosts(let hosts):
            struct WireHost: Encodable {
                var id: String
                var name: String
                var info: AccountComputer.Info
                var fingerprint: String
                var online: Bool
                var connectedAt: String?
                var lastSeenAt: String?
                var isSelf: Bool
                enum CodingKeys: String, CodingKey { case id, name, info, fingerprint, online, connectedAt, lastSeenAt; case isSelf = "self" }
            }
            struct List: Encodable { var hosts: [WireHost] }
            let wire = hosts.map {
                WireHost(
                    id: $0.relayHostID ?? "1",
                    name: $0.name,
                    info: $0.info,
                    fingerprint: $0.fingerprint,
                    online: $0.online,
                    connectedAt: $0.connectedAt,
                    lastSeenAt: $0.lastSeenAt,
                    isSelf: $0.isSelf
                )
            }
            let data = try! JSONEncoder().encode(List(hosts: wire))
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }
    }
    override func stopLoading() {}
}
