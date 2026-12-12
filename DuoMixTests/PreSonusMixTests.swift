import XCTest
@testable import DuoMix

final class PreSonusMixTests: XCTestCase {
    // Independently encoded UBJSON. The line nodes advertise sends beyond the real
    // outputs. Bus 2 is a Subgroup, 3 is a Matrix, and the 5/6 pair is linked.
    private let state = Data(base64Encoded: "eJyVkdFOgzAUhhvH5tQn8M5HGLCR7UJQr70w4QlqTyMnUkgKNVNCstfQp/EB5jtZaIloyIa9+vv379dzeio8QYjxIn7NWCLzDN84zlmCKUieVeikmPGq70xY4lY4e6Gp4kUj8lQJDtH9/gsdoUotd4SgQ9XWhbCTHoTESh/CTyuXEHXuCqIHKwMgnbv+yW4gvHz/wGnDXcD1Xj/X6gCiG0LqGh2W+N6IyrpbmlbrhRO9P9Th6aMqRA7cVqU/5NnKjAoe4/RWba9cnKuCS+vEJX3iDZol3hAp+k0ySX8wuRtILkdUZ5KrI8kWf95IQYuSS2P0Wjm7kzkFpg8NMPgvsD07AFz3gH+r34x4zAzeXYyPHmuhP9tZO9ugbtc3mOEHew==")!

    private func synchronize(_ stream: PreSonusStream) throws -> [MixerEvent] {
        let reply = Array(#"{"id":"SubscriptionReply"}"#.utf8)
        _ = try stream.feed(PreSonusWire.frame("JM", body: PreSonusWire.littleEndian(UInt32(reply.count)) + reply))
        return try stream.feed(PreSonusWire.frame("ZB", body: PreSonusWire.littleEndian(UInt32(state.count)) + state))
    }

    func testSnapshotExposesConfirmedMonoAndStereoMasterSendsAndLabels() throws {
        let events = try synchronize(PreSonusStream())
        guard events.count == 3, case .snapshot(let inputs) = events[0], case .mixNames(let names) = events[1],
              case .linkedMixes(let linked) = events[2] else {
            return XCTFail("Expected input and mix state")
        }
        XCTAssertEqual(inputs[0].sends, [1: 0.25, 4: 0.5, 5: 0.8125, 16: 0.75])
        XCTAssertEqual(Set(inputs[1].sends.keys), [16])
        XCTAssertEqual(names, [1: "Stage", 5: "Broadcast", 16: "Aux 16"])
        XCTAssertEqual(linked, [5: 6])
    }

    func testSendUpdatesStayOnTheirRouteAndRequireSnapshotSupport() throws {
        let stream = PreSonusStream()
        _ = try synchronize(stream)
        let frame = PreSonusWire.parameter("aux16", channel: 32, value: 0.875)
        XCTAssertEqual(Data(frame.dropFirst(12)), Data("line/ch32/aux16".utf8) + Data([0, 0, 0, 0, 0, 0x60, 0x3f]))
        let events = try stream.feed(frame)
        guard events.count == 1, case let .sendLevel(mix, channel, level) = events[0] else {
            return XCTFail("Expected exactly one send update")
        }
        XCTAssertEqual(mix, 16)
        XCTAssertEqual(channel, 32)
        XCTAssertEqual(level, 0.875)
        for (field, input) in [("aux2", 1), ("aux6", 1), ("aux7", 1), ("aux9", 1), ("aux1", 32), ("aux16", 2),
                               ("aux12_pan", 1), ("assign_aux1", 1)] {
            XCTAssertTrue(try stream.feed(PreSonusWire.parameter(field, channel: input, value: 1)).isEmpty)
        }
    }

    func testConsoleRenameAndTopologyChange() throws {
        let stream = PreSonusStream()
        _ = try synchronize(stream)
        let label = PreSonusWire.frame("PS", body: Array("aux/ch1/username\0\0\0Band\0".utf8))
        guard case .mixNames(let names) = try stream.feed(label).first else { return XCTFail("Expected mix labels") }
        XCTAssertEqual(names[1], "Band")
        let path = Array("aux/ch1/busmode\0\0\0".utf8)
        XCTAssertTrue(try stream.feed(PreSonusWire.frame("PV", body: path + [0, 0, 0, 0])).isEmpty)
        XCTAssertThrowsError(try stream.feed(PreSonusWire.frame("PV", body: path + [0, 0, 0, 0x3f]))) {
            XCTAssertEqual($0 as? PreSonusError, .mixConfigurationChanged)
        }
        let linkedStream = PreSonusStream()
        _ = try synchronize(linkedStream)
        let master = Array("aux/ch5/linkmaster\0\0\0".utf8)
        XCTAssertThrowsError(try linkedStream.feed(PreSonusWire.frame("PV", body: master + [0, 0, 0, 0]))) {
            XCTAssertEqual($0 as? PreSonusError, .mixConfigurationChanged)
        }
    }
}
