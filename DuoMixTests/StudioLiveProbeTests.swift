import Network
import XCTest
@testable import DuoMix

final class StudioLiveProbeTests: XCTestCase {
    func testAcceptsMixerSnapshotAndClosesAfterSubscriptionOnly() async throws {
        let closed = expectation(description: "Probe closed the read-only session")
        let listener = try await listen { peer in
            var requests = 0
            DeskWire.receive(from: peer, onClose: {
                XCTAssertEqual(requests, 1)
                closed.fulfill()
            }) { kind, body in
                requests += 1
                XCTAssertEqual(kind, "JM")
                let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: body.dropFirst(4)) as? [String: Any])
                XCTAssertEqual(fields["id"] as? String, "Subscribe")
                XCTAssertEqual(fields["clientIdentifier"] as? String, "test-installation")
                DeskWire.sendInitialState(to: peer)
                return true
            }
        }
        defer { listener.cancel() }
        let found = try await identify(listener)
        XCTAssertEqual(found, MixerIdentity(name: "StudioLive", serial: nil))
        await fulfillment(of: [closed], timeout: 3)
    }

    func testReportsConsoleSerialAndIgnoresUninitializedSerial() async throws {
        // Independent UBJSON fixtures use the string field observed in the 16R recording.
        let fixtures = [
            ("eJxNjcsKgkAYhYcSiTJ6BR8htX27aCG0mI27mGZ+8sBcYHQkG3r3FDee1ce5cCI2UBwHPlrZemfxJexkC6082YhEw1JcO1vZFhHpIHSgbgangyF1ZYwhMaEnNRH7TUL61u4l9Kq9N/iQf1phiOPIhZV9EH7Mb4879ooGSFqyE++DgqsxUF6VvEG2LDvyEJoj43XRnCcVZXWZz/7jdkXz",
             MixerIdentity(name: "Sanctuary FOH", serial: "SL1X00001234")),
            ("eJxNjEsKwjAURYMtpVTBLWQJfhbgBpxl4kxi8rAXXhJIm6AG925LHfSMLofDLdjAKmzV25s+Bo8PoTU92EbyBTXDU1mbyvTHgiZrTjTMI3ByZC9CCNQujWSnJb4TaJ4cHppXdefwonj32pFCJaVEZynD0GL2akwW4YpM8nxSN+yWfqAIzQrt4c98/wPx/kBc",
             MixerIdentity(name: "StudioLive 32SX", serial: nil))
        ]
        for (base64, identity) in fixtures {
            let state = try XCTUnwrap(Data(base64Encoded: base64))
            let reply = Data(#"{"id":"SubscriptionReply"}"#.utf8)
            let frames = DeskWire.frame("ZB", Data([UInt8(state.count), 0, 0, 0]) + state)
                + DeskWire.frame("JM", Data([UInt8(reply.count), 0, 0, 0]) + reply)
            let listener = try await listen { peer in
                DeskWire.receive(from: peer, onClose: {}) { _, _ in
                    peer.send(content: frames, completion: .contentProcessed { error in
                        XCTAssertNil(error)
                    })
                    return true
                }
            }
            defer { listener.cancel() }
            let found = try await identify(listener)
            XCTAssertEqual(found, identity)
        }
    }

    @MainActor
    func testSavedMixerLookupRequiresOneMatchingSerial() {
        let old = DiscoveredMixer(name: "FOH", host: "192.0.2.1", port: 53000, serial: "OTHER-1")
        let moved = DiscoveredMixer(name: "New name", host: "192.0.2.2", port: 53001, serial: "SAVED-1")
        let duplicate = DiscoveredMixer(name: "FOH", host: "192.0.2.3", port: 53000, serial: "SAVED-1")
        XCTAssertNil(MixerDiscovery.uniqueMixer(serial: "SAVED-1", among: [old]))
        let found = MixerDiscovery.uniqueMixer(serial: "SAVED-1", among: [old, moved])
        XCTAssertEqual(found?.host, moved.host)
        XCTAssertEqual(found?.port, moved.port)
        XCTAssertNil(MixerDiscovery.uniqueMixer(serial: "SAVED-1", among: [moved, duplicate]))
    }

    func testRejectsUnrelatedTCPService() async throws {
        let listener = try await listen { peer in
            peer.send(content: Data("HTTP/1.1 400 Bad Request\r\n\r\n".utf8),
                      completion: .contentProcessed { _ in peer.cancel() })
        }
        defer { listener.cancel() }
        let found = try await identify(listener)
        XCTAssertNil(found)
    }

    func testCancellingSilentPeerClosesSocket() async throws {
        let subscribed = expectation(description: "Probe subscribed")
        let closed = expectation(description: "Cancelled connection closed")
        let listener = try await listen { peer in
            DeskWire.receive(from: peer, onClose: { closed.fulfill() }) { _, _ in
                subscribed.fulfill()
                return true
            }
        }
        defer { listener.cancel() }
        let probe = Task { try await self.identify(listener) }
        await fulfillment(of: [subscribed], timeout: 3)
        probe.cancel()
        do {
            _ = try await probe.value
            XCTFail("A cancelled probe must throw")
        } catch is CancellationError {}
        await fulfillment(of: [closed], timeout: 3)
    }

    private func identify(_ listener: NWListener) async throws -> MixerIdentity? {
        let port = try XCTUnwrap(listener.port).rawValue
        return try await StudioLiveProbe.identify(host: "127.0.0.1", port: port,
                                                  interface: nil, clientID: "test-installation")
    }

    private func listen(_ handle: @escaping (NWConnection) -> Void) async throws -> NWListener {
        let listener = try DeskWire.listener()
        let ready = expectation(description: "Loopback TCP listener ready")
        let queue = DispatchQueue(label: "DuoMixTests.probe")
        listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        listener.newConnectionHandler = { peer in
            peer.start(queue: queue)
            handle(peer)
        }
        listener.start(queue: queue)
        await fulfillment(of: [ready], timeout: 5)
        return listener
    }
}
