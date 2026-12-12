import Combine
import XCTest
@testable import DuoMix

@MainActor
final class MixerStoreTests: XCTestCase {
    func testVerifiedDeskRestoresFromFreshSnapshotOnLaunchAndCanBePaused() {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let original = SpyDesk(), restored = SpyDesk(), resumed = SpyDesk()
        let first = MixerStore(defaults: defaults, makeDriver: { _, _ in original })
        first.host = "192.0.2.20"
        first.port = "53123"
        first.connect()
        original.emitSnapshot(sends: [1: 0.25])
        first.selectMix(.aux(1))
        first.setLevel(0.9, channel: 2)

        let second = MixerStore(defaults: defaults, makeDriver: { host, port in
            XCTAssertEqual(host, "192.0.2.20")
            XCTAssertEqual(port, 53123)
            return restored
        })
        XCTAssertEqual(second.status, .connecting)
        XCTAssertTrue(second.channels.isEmpty)
        second.setMute(true, channel: 2)
        restored.emitSnapshot(sends: [1: 0.55])
        XCTAssertEqual(second.status, .live)
        XCTAssertEqual(second.selectedMix, .main)
        XCTAssertEqual(second.channels.first?.sends[1], 0.55)
        XCTAssertTrue(restored.commands.isEmpty)
        second.useDemo()

        let third = MixerStore(defaults: defaults, makeDriver: { _, _ in resumed })
        XCTAssertEqual(third.status, .demo)
        XCTAssertEqual(third.savedMixerName, "Test desk")
        third.suspend()
        third.resume()
        XCTAssertFalse(resumed.started)
        third.reconnectSaved()
        XCTAssertTrue(resumed.started)
        resumed.emitSnapshot()
        XCTAssertEqual(third.status, .live)
        third.disconnect()
        let afterDisconnect = MixerStore(defaults: defaults, makeDriver: { _, _ in XCTFail("Explicitly disconnected"); return SpyDesk() })
        XCTAssertEqual(afterDisconnect.status, .demo)
    }

    func testNewAddressIsDiscoveredBySerialThenVerifiedAgainBeforeMixing() async {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let original = SpyDesk()
        let first = MixerStore(defaults: defaults, makeDriver: { _, _ in original })
        first.host = "192.0.2.20"
        first.connect()
        original.emitSnapshot()

        let impostor = SpyDesk(), relocated = SpyDesk()
        impostor.mixerIdentity = MixerIdentity(name: "Test desk", serial: "other-unit")
        let opened = expectation(description: "Located saved desk on its new address")
        relocated.onStart = { opened.fulfill() }
        let store = MixerStore(defaults: defaults, findMixer: { serial, port in
            XCTAssertEqual(serial, "unit-01")
            XCTAssertEqual(port, 53000)
            return DiscoveredMixer(name: "Test desk", host: "192.0.2.99", port: port, serial: serial)
        }, makeDriver: { host, _ in host == "192.0.2.20" ? impostor : relocated })
        let stale = impostor.onEvent
        impostor.emitSnapshot()
        XCTAssertTrue(impostor.stopped)
        store.setLevel(0.9, channel: 2)
        XCTAssertTrue(impostor.commands.isEmpty)
        await fulfillment(of: [opened], timeout: 3)
        XCTAssertFalse(store.canMix)
        stale?(.snapshot([MixerChannel(id: 1, name: "Other", level: 1, isMuted: true)]))
        XCTAssertTrue(store.channels.isEmpty)
        relocated.emitSnapshot()
        XCTAssertEqual(store.status, .live)
        XCTAssertEqual(store.host, "192.0.2.99")
        XCTAssertTrue(relocated.commands.isEmpty)
        XCTAssertEqual(defaults.string(forKey: "mixerHost"), "192.0.2.99")
        let restarted = MixerStore(defaults: defaults, makeDriver: { host, _ in
            XCTAssertEqual(host, "192.0.2.99")
            return SpyDesk()
        })
        XCTAssertEqual(restarted.status, .connecting)
    }

    func testMissingOrMismatchedSerialOnDiscoveredEndpointKeepsControlsOffline() async {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let original = SpyDesk()
        let first = MixerStore(defaults: defaults, makeDriver: { _, _ in original })
        first.host = "192.0.2.20"
        first.connect()
        original.emitSnapshot()

        let missing = SpyDesk(), wrong = SpyDesk()
        missing.mixerIdentity = nil
        wrong.mixerIdentity = MixerIdentity(name: "Test desk", serial: "other-unit")
        let opened = expectation(description: "Try the discovered address")
        wrong.onStart = { opened.fulfill() }
        let store = MixerStore(defaults: defaults, findMixer: { serial, port in
            DiscoveredMixer(name: "Test desk", host: "192.0.2.99", port: port, serial: serial)
        }, makeDriver: { host, _ in host == "192.0.2.20" ? missing : wrong })
        missing.emitSnapshot()
        await fulfillment(of: [opened], timeout: 3)
        wrong.emitSnapshot()
        XCTAssertTrue(wrong.stopped)
        XCTAssertFalse(store.canMix)
        XCTAssertTrue(store.channels.isEmpty)
        XCTAssertEqual(defaults.string(forKey: "mixerHost"), "192.0.2.20")
        XCTAssertEqual(store.savedMixerName, "Test desk")
    }

    func testDemoCancelsInFlightDiscoveryAndLegacyAddressRequiresSelection() async {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        defaults.set("192.0.2.20", forKey: "mixerHost")
        let desk = SpyDesk()
        let discoveryStarted = expectation(description: "Discovery started")
        var finishDiscovery: CheckedContinuation<DiscoveredMixer?, Never>?
        var connections = 0
        let store = MixerStore(defaults: defaults, findMixer: { _, _ in
            await withCheckedContinuation {
                finishDiscovery = $0
                discoveryStarted.fulfill()
            }
        }, makeDriver: { _, _ in connections += 1; return desk })
        XCTAssertEqual(store.status, .demo)
        XCTAssertEqual(connections, 0)
        XCTAssertEqual(store.host, "192.0.2.20")
        store.connect()
        desk.emitSnapshot()
        store.suspend()
        store.resume()
        desk.onEvent?(.failure("Old address timed out"))
        await fulfillment(of: [discoveryStarted], timeout: 3)
        store.useDemo()
        finishDiscovery?.resume(returning: DiscoveredMixer(name: "Test desk", host: "192.0.2.99", port: 53000, serial: "unit-01"))
        await Task.yield()
        XCTAssertEqual(store.status, .demo)
        XCTAssertEqual(connections, 2)
    }

    func testManualDeskWithoutSerialWorksOnlyForExplicitSession() {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let desk = SpyDesk()
        desk.mixerIdentity = MixerIdentity(name: "Anonymous", serial: nil)
        let store = MixerStore(defaults: defaults, makeDriver: { _, _ in desk })
        store.host = "192.0.2.20"
        store.connect()
        desk.emitSnapshot()
        XCTAssertEqual(store.status, .live)
        store.setMute(true, channel: 2)
        XCTAssertEqual(desk.commands, ["mute 2 true"])
        store.suspend()
        store.resume()
        XCTAssertFalse(store.canMix)
        let next = MixerStore(defaults: defaults, makeDriver: { _, _ in XCTFail("No serial was saved"); return SpyDesk() })
        XCTAssertEqual(next.status, .demo)
    }

    func testDisconnectAfterDiscoveryMissPausesSavedMixerAcrossForegroundAndLaunch() async {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        let original = SpyDesk()
        let first = MixerStore(defaults: defaults, makeDriver: { _, _ in original })
        first.host = "192.0.2.20"
        first.connect()
        original.emitSnapshot()
        let absent = SpyDesk()
        var attempts = 0
        let store = MixerStore(defaults: defaults, findMixer: { _, _ in nil }, makeDriver: { _, _ in
            attempts += 1
            return absent
        })
        let unavailable = expectation(description: "Saved mixer unavailable after bounded lookup")
        let observer = store.$status.sink { if case .offline = $0 { unavailable.fulfill() } }
        absent.onEvent?(.failure("No response"))
        await fulfillment(of: [unavailable], timeout: 3)
        observer.cancel()
        XCTAssertFalse(store.canMix)
        store.disconnect()
        store.suspend()
        store.resume()
        XCTAssertEqual(attempts, 1)
        let next = MixerStore(defaults: defaults, makeDriver: { _, _ in
            XCTFail("A canceled connection must not restart on launch")
            return SpyDesk()
        })
        XCTAssertEqual(next.status, .demo)
        XCTAssertEqual(next.savedMixerName, "Test desk")
    }

    func testDemoMixesKeepIndependentLevelsAcrossSwitchingAndResume() throws {
        let store = makeStore { _, _ in SpyDesk() }
        XCTAssertEqual(store.mixes, [.main] + (1...16).map(MixerMix.aux))
        let main = try XCTUnwrap(store.selected?.level)
        store.selectMix(.aux(1))
        store.setLevel(0.81, channel: 1, mix: .aux(1))
        store.selectMix(.aux(16))
        store.setLevel(0.24, channel: 1, mix: .aux(16))
        store.suspend()
        store.resume()
        XCTAssertEqual(store.selectedMix, .aux(16))
        XCTAssertEqual(store.selected?.level, 0.24)
        store.selectMix(.aux(1))
        XCTAssertEqual(store.selected?.level, 0.81)
        store.selectMix(.main)
        XCTAssertEqual(store.selected?.level, main)
    }

    func testLiveMixSwitchDoesNotWriteAndReadbackOnlyAcknowledgesItsOwnMix() {
        let spy = SpyDesk()
        let store = makeStore { _, _ in spy }
        store.host = "desk.local"
        store.connect()
        spy.emitSnapshot(sends: [1: 0.7, 3: 0.25])
        spy.onEvent?(.mixNames([1: "Choir"]))
        XCTAssertEqual(store.mixes, [.main, .aux(1), .aux(3)])
        XCTAssertEqual(store.mixName(.aux(1)), "Mix 1 · Choir")
        spy.onEvent?(.linkedMixes([1: 2]))
        XCTAssertEqual(store.mixShortName(.aux(1)), "Mix 1/2")
        XCTAssertEqual(store.mixName(.aux(1)), "Mix 1/2 · Choir")
        store.selectMix(.aux(1))
        store.selectMix(.aux(2))
        XCTAssertEqual(store.selectedMix, .aux(1))
        XCTAssertEqual(store.selected?.level, 0.7)
        store.setMute(true, channel: 2)
        XCTAssertTrue(spy.commands.isEmpty)
        store.setLevel(0.5, channel: 2, mix: .aux(1))
        store.selectMix(.aux(3))
        store.setLevel(0.9, channel: 2, mix: .aux(1)) // An old drag ended on Mix 1.
        store.setLevel(0.6, channel: 2, mix: .aux(3))
        XCTAssertEqual(spy.commands, ["send 1 2 0.5", "send 3 2 0.6"])
        spy.onEvent?(.level(channel: 2, value: 0.5))
        spy.onEvent?(.sendLevel(mix: 1, channel: 2, value: 0.5))
        XCTAssertEqual(store.selected?.level, 0.6)
        XCTAssertTrue(store.hasPendingWrites)
        spy.onEvent?(.sendLevel(mix: 3, channel: 2, value: 0.35))
        XCTAssertTrue(store.hasPendingWrites)
        XCTAssertEqual(store.selected?.level, 0.6)
        spy.onEvent?(.sendLevel(mix: 3, channel: 2, value: 0.6))
        XCTAssertFalse(store.hasPendingWrites)
        store.selectMix(.main)
        XCTAssertEqual(store.selected?.level, 0.5)
    }

    func testMissingSendOnAnIndividualChannelCannotBeWritten() {
        let spy = SpyDesk()
        let store = makeStore { _, _ in spy }
        store.host = "desk.local"
        store.connect()
        spy.onEvent?(.snapshot([
            MixerChannel(id: 1, name: "One", level: 0.8, isMuted: false, sends: [1: 0]),
            MixerChannel(id: 2, name: "Two", level: 0.7, isMuted: false)
        ]))
        store.selectMix(.aux(1))
        XCTAssertTrue(store.canSetLevel(channel: 1))
        XCTAssertFalse(store.canSetLevel(channel: 2))
        spy.onEvent?(.sendLevel(mix: 1, channel: 2, value: 0.5))
        store.setLevel(0.9, channel: 2, mix: .aux(1))
        XCTAssertFalse(store.canSetLevel(channel: 2))
        XCTAssertTrue(spy.commands.isEmpty)
    }

    func testSilentMixSendReadsFreshSnapshotAndDiscardedMixCannotWriteToMain() async {
        let first = SpyDesk(), second = SpyDesk(), third = SpyDesk()
        let refresh = expectation(description: "Missing send readback triggers a fresh subscription")
        second.onStart = { refresh.fulfill() }
        var drivers = [first, second, third]
        let store = makeStore { _, _ in drivers.removeFirst() }
        store.host = "desk.local"
        store.connect()
        first.emitSnapshot(sends: [1: 0.25])
        store.selectMix(.aux(1))
        store.setLevel(0.8, channel: 2, mix: .aux(1))
        await fulfillment(of: [refresh], timeout: 5)
        second.emitSnapshot(sends: [1: 0.45])
        XCTAssertEqual(store.selectedMix, .aux(1))
        XCTAssertEqual(store.selected?.level, 0.45)
        XCTAssertFalse(store.hasPendingWrites)
        XCTAssertTrue(second.commands.isEmpty)
        store.suspend()
        store.resume()
        third.emitSnapshot(sends: [3: 0.5])
        XCTAssertEqual(store.selectedMix, .main)
        store.setLevel(0.8, channel: 2, mix: .aux(1))
        XCTAssertTrue(third.commands.isEmpty)
        XCTAssertEqual(store.selected?.level, 0.4)
    }

    func testDemoAndLiveCommandsStayInTheirSession() throws {
        let spy = SpyDesk()
        let store = makeStore { _, _ in spy }
        XCTAssertEqual(store.channels.count, 32)
        store.select(2)
        store.setLevel(0.86, channel: 2)
        XCTAssertEqual(store.selected?.level, 0.86)
        store.host = "127.0.0.1"
        store.connect()
        XCTAssertEqual(store.status, .connecting)
        XCTAssertTrue(store.channels.isEmpty)
        store.setMute(true, channel: 2)
        XCTAssertTrue(spy.commands.isEmpty)

        spy.emitSnapshot()
        XCTAssertEqual(store.status, .live)
        XCTAssertEqual(store.selected?.level, 0.4)
        store.setLevel(0.3, channel: 2)
        XCTAssertEqual(spy.commands, ["level 2 0.3"])
        XCTAssertTrue(store.hasPendingWrites)
        XCTAssertEqual(store.selected?.level, 0.3)
        spy.onEvent?(.level(channel: 2, value: 0.3))
        XCTAssertFalse(store.hasPendingWrites)
        XCTAssertEqual(store.selected?.level, 0.3)
        store.setMute(true, channel: 2)
        spy.onEvent?(.mute(channel: 2, muted: true))
        XCTAssertEqual(store.selected?.isMuted, true)
        let delayedCallback = try XCTUnwrap(spy.onEvent)
        store.useDemo()
        delayedCallback(.name(channel: 2, name: "Stale update"))
        XCTAssertEqual(store.selected?.name, "Snare")
        XCTAssertTrue(spy.stopped)
    }

    func testWakeReadsFreshStateWithoutReplayingCommands() {
        let first = SpyDesk(), second = SpyDesk()
        var drivers = [first, second]
        let store = makeStore { _, _ in drivers.removeFirst() }
        store.host = "desk.local"
        store.connect()
        first.emitSnapshot()
        store.setLevel(0.5, channel: 2)
        store.suspend()
        XCTAssertTrue(first.stopped)
        XCTAssertFalse(store.canMix)
        store.resume()
        XCTAssertEqual(store.status, .connecting)
        store.setLevel(0.9, channel: 2)
        second.emitSnapshot()
        XCTAssertEqual(store.channels.first?.level, 0.4)
        XCTAssertTrue(second.commands.isEmpty)
    }

    func testLostSessionReconnectsFromNewSnapshot() async throws {
        let first = SpyDesk(), second = SpyDesk()
        let reopened = expectation(description: "Replacement connection")
        second.onStart = { reopened.fulfill() }
        var drivers = [first, second]
        let store = makeStore { _, _ in drivers.removeFirst() }
        store.host = "desk.local"
        store.connect()
        first.emitSnapshot()
        first.onEvent?(.failure("Lost connection."))
        store.setMute(true, channel: 2)
        XCTAssertFalse(store.canMix)
        await fulfillment(of: [reopened], timeout: 4)
        XCTAssertEqual(store.status, .connecting)
        second.emitSnapshot()
        XCTAssertEqual(store.status, .live)
        XCTAssertTrue(first.commands.isEmpty && second.commands.isEmpty)
    }

    func testInvalidEndpointAndUnreachableDeskStayOffline() {
        let desk = SpyDesk()
        let store = makeStore { _, _ in desk }
        store.host = "https://desk.local"
        store.connect()
        XCTAssertFalse(store.canMix)
        XCTAssertFalse(desk.started)
        store.host = "desk.local"
        store.port = "0"
        store.connect()
        XCTAssertFalse(desk.started)
        store.port = "53000"
        store.connect()
        XCTAssertTrue(desk.started)
        desk.onEvent?(.failure("Desk unavailable"))
        XCTAssertEqual(store.status, .offline("Desk unavailable"))
        XCTAssertTrue(store.channels.isEmpty)
    }

    func testSilentDeskReconcilesWithFreshSnapshotWithoutRepeatingWrite() async {
        let first = SpyDesk(), second = SpyDesk()
        let refresh = expectation(description: "Read back the silent desk")
        second.onStart = { refresh.fulfill() }
        var drivers = [first, second]
        let store = makeStore { _, _ in drivers.removeFirst() }
        store.host = "desk.local"
        store.connect()
        first.emitSnapshot()
        store.setLevel(0.65, channel: 2)
        first.onEvent?(.level(channel: 2, value: 0.42))
        XCTAssertTrue(store.hasPendingWrites)
        XCTAssertEqual(store.channels.first?.level, 0.65)
        await fulfillment(of: [refresh], timeout: 5)
        second.emitSnapshot()
        XCTAssertFalse(store.hasPendingWrites)
        XCTAssertEqual(store.channels.first?.level, 0.4)
        XCTAssertEqual(first.commands, ["level 2 0.65"])
        XCTAssertTrue(second.commands.isEmpty)
    }

    private func makeStore(factory: @escaping @MainActor (String, UInt16) -> MixerDriver) -> MixerStore {
        MixerStore(defaults: UserDefaults(suiteName: UUID().uuidString)!, makeDriver: factory)
    }
}

@MainActor
private final class SpyDesk: MixerDriver {
    var mixerIdentity: MixerIdentity? = MixerIdentity(name: "Test desk", serial: "unit-01")
    var onEvent: ((MixerEvent) -> Void)?
    var onStart: (() -> Void)?
    var started = false
    var stopped = false
    var commands: [String] = []
    func start() { started = true; onStart?() }
    func stop() { stopped = true }
    func emitSnapshot(sends: [Int: Double] = [:]) {
        onEvent?(.snapshot([MixerChannel(id: 2, name: "Desk input", level: 0.4, isMuted: false, sends: sends)]))
    }
    func setLevel(_ value: Double, channel: Int) { commands.append("level \(channel) \(value)") }
    func setSendLevel(_ value: Double, channel: Int, mix: Int) { commands.append("send \(mix) \(channel) \(value)") }
    func setMute(_ muted: Bool, channel: Int) { commands.append("mute \(channel) \(muted)") }
}
