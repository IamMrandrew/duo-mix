import Network
import XCTest

final class LiveSessionTests: XCTestCase {
    func testConnectMixAndDisconnectFromDesk() throws {
        continueAfterFailure = false
        let ready = expectation(description: "Loopback desk is listening")
        let registered = expectation(description: "App registers its UDP meter port")
        let unmute = expectation(description: "Desk receives the UI's unmute command")
        let disconnected = expectation(description: "App closes its TCP session")
        let queue = DispatchQueue(label: "DuoMixUITests.desk")
        let listener = try DeskWire.listener()
        var meterPort: NWEndpoint.Port?
        defer { listener.cancel() }
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.fulfill() }
            if case let .failed(error) = state { XCTFail("Desk listener failed: \(error)") }
        }
        listener.newConnectionHandler = { peer in
            peer.start(queue: queue)
            DeskWire.receive(from: peer, onClose: { disconnected.fulfill() }) { type, body in
                switch type {
                case "JM":
                    let json = try XCTUnwrap(JSONSerialization.jsonObject(with: body.dropFirst(4)) as? [String: Any])
                    if json["id"] as? String == "Subscribe" { DeskWire.sendInitialState(to: peer) }
                case "UM":
                    guard body.count == 2 else { XCTFail("Invalid meter registration"); return false }
                    meterPort = NWEndpoint.Port(rawValue: UInt16(body[0]) | (UInt16(body[1]) << 8))
                    registered.fulfill()
                case "PV":
                    let expected = Data("line/ch1/mute".utf8) + [0, 0, 0, 0, 0, 0, 0]
                    XCTAssertEqual(body, expected)
                    unmute.fulfill()
                    peer.send(content: DeskWire.frame("PV", expected), completion: .contentProcessed { error in
                        if let error { XCTFail("Sending desk confirmation failed: \(error)") }
                    })
                default: break
                }
                return true
            }
        }
        listener.start(queue: queue)
        wait(for: [ready], timeout: 5)
        let port = try XCTUnwrap(listener.port).rawValue

        let app = XCUIApplication()
        app.launchArguments = ["-pauseSavedMixer", "YES"]
        app.launch()
        let connections = app.buttons["connections"]
        connections.tap()
        replace(app.textFields["mixer-host"], with: "127.0.0.1")
        replace(app.textFields["mixer-port"], with: String(port))
        let connect = app.buttons["connect-mixer"]
        if !connect.isHittable {
            // The number pad can cover the form's last row in a compact window.
            app.buttons["Done"].tap()
            connections.tap()
        }
        connect.tap()

        let live = NSPredicate(format: "label == %@", "Mixer connection, Live")
        wait(for: [XCTNSPredicateExpectation(predicate: live, object: connections)], timeout: 10)
        wait(for: [registered], timeout: 5)
        let meter = app.descendants(matching: .any).matching(identifier: "meter-1").firstMatch
        XCTAssertEqual(meter.label, "Kick input meter")
        XCTAssertEqual(meter.value as? String, "Unavailable")
        let destination = try XCTUnwrap(queue.sync { meterPort })
        // One input group. Raw linear magnitude 32768/65535 is approximately −6 dBFS.
        let sample = Data([0x55, 0x43, 0, 1, UInt8(truncatingIfNeeded: port), UInt8(port >> 8),
                           0x4d, 0x53, 0x65, 0, 0x6a, 0, 0x6c, 0x65, 0x76, 0x6c,
                           0, 0, 1, 0, 0, 0x80, 1, 0, 0, 0, 0, 1, 0])
        let feed = try DeskWire.meterStream(from: XCTUnwrap(listener.port), to: destination, sample: sample, queue: queue)
        defer { feed.cancel() }
        let signal = NSPredicate(format: "value == %@", "Approximately −6 decibels full scale")
        wait(for: [XCTNSPredicateExpectation(predicate: signal, object: meter)], timeout: 8)
        let fader = app.descendants(matching: .any).matching(identifier: "fader-1").firstMatch
        XCTAssertEqual(fader.label, "Kick fader position")
        XCTAssertEqual(fader.value as? String, "25%")
        let mute = app.buttons["mute-1"]
        XCTAssertEqual(mute.value as? String, "On")
        mute.tap()
        let off = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value == %@", "Off"), object: mute)
        wait(for: [unmute, off], timeout: 5)

        connections.tap()
        app.buttons["Disconnect"].tap()
        wait(for: [disconnected], timeout: 5)
        app.buttons["use-demo"].tap()
        let demo = NSPredicate(format: "label == %@", "Mixer connection, Demo")
        wait(for: [XCTNSPredicateExpectation(predicate: demo, object: connections)], timeout: 5)
    }

    func testMixFaderWritesOnlyToSelectedSend() throws {
        continueAfterFailure = false
        let ready = expectation(description: "Loopback desk is listening")
        let changed = expectation(description: "Desk received a Mix 1 send change")
        let queue = DispatchQueue(label: "DuoMixUITests.mixRouting")
        let listener = try DeskWire.listener()
        defer { listener.cancel() }
        var connection: NWConnection?
        var allowFaderWrite = false
        var lastSend: Data?
        listener.stateUpdateHandler = { state in
            if case .ready = state { ready.fulfill() }
            if case let .failed(error) = state { XCTFail("Desk listener failed: \(error)") }
        }
        listener.newConnectionHandler = { peer in
            connection = peer
            peer.start(queue: queue)
            var receivedChange = false
            DeskWire.receive(from: peer, onClose: {}) { type, body in
                if type == "JM" {
                    let message = try XCTUnwrap(JSONSerialization.jsonObject(with: body.dropFirst(4)) as? [String: Any])
                    if message["id"] as? String == "Subscribe" {
                        DeskWire.sendInitialState(to: peer, configuration: .auxes)
                    }
                } else if type == "PV" {
                    XCTAssertTrue(allowFaderWrite, "Opening the mixer and choosing a mix must only read the desk")
                    let end = try XCTUnwrap(body.firstIndex(of: 0))
                    let path = String(decoding: body[..<end], as: UTF8.self)
                    XCTAssertEqual(path, "line/ch1/aux1", "Only a send on Mix 1 should change")
                    lastSend = body
                    peer.send(content: DeskWire.frame("PV", body), completion: .contentProcessed { error in
                        XCTAssertNil(error)
                    })
                    if !receivedChange {
                        receivedChange = true
                        changed.fulfill()
                    }
                }
                return true
            }
        }
        listener.start(queue: queue)
        wait(for: [ready], timeout: 5)
        let app = XCUIApplication()
        app.launchEnvironment["DUOMIX_TEST_SCAN_PORT"] = String(try XCTUnwrap(listener.port).rawValue)
        app.launchArguments = ["-pauseSavedMixer", "YES"]
        app.launch()
        let connections = app.buttons["connections"]
        connections.tap()
        app.buttons["scan-mixers"].tap()
        let result = app.buttons["discovered-127.0.0.1"]
        XCTAssertTrue(result.waitForExistence(timeout: 10))
        for _ in 0..<3 where !result.isHittable {
            app.swipeUp()
        }
        XCTAssertTrue(result.isHittable, "The discovered mixer must be visible before selection")
        result.tap()
        let live = NSPredicate(format: "label == %@", "Mixer connection, Live")
        wait(for: [XCTNSPredicateExpectation(predicate: live, object: connections)], timeout: 10)
        let menu = app.buttons["mix-selector"]
        let fader = app.descendants(matching: .any).matching(identifier: "fader-1").firstMatch
        func select(_ option: String) {
            menu.tap()
            app.buttons[option].tap()
        }
        func expectPosition(_ percentage: String) {
            let match = NSPredicate(format: "value == %@", percentage)
            wait(for: [XCTNSPredicateExpectation(predicate: match, object: fader)], timeout: 5)
        }
        expectPosition("25%")
        select("mix-1")
        expectPosition("63%")
        XCTAssertFalse(app.buttons["mute-1"].exists)
        let start = fader.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let end = fader.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
        queue.sync { allowFaderWrite = true }
        start.press(forDuration: 0.1, thenDragTo: end)
        wait(for: [changed], timeout: 5)
        let afterDrag = try XCTUnwrap(fader.value as? String)
        XCTAssertNotEqual(afterDrag, "63%")
        let sent = try XCTUnwrap(queue.sync { lastSend })
        let bits = sent.suffix(4).reversed().reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        let level = Float(bitPattern: bits)
        let trace = XCTAttachment(string: """
            Local TCP test desk
            App to desk: PV line/ch1/aux1 = \(level)
            Desk to app: PV line/ch1/aux1 = \(level)
            Reply bytes: \(DeskWire.frame("PV", sent).map { String(format: "%02x", $0) }.joined(separator: " "))
            """)
        trace.name = "Fader request and response"
        trace.lifetime = .keepAlways
        add(trace)

        select("mix-2")
        expectPosition("13%")
        let peer = try XCTUnwrap(queue.sync { connection })
        // A remote change to Mix 1 arrives while the phone is showing Mix 2.
        let half = Data("line/ch1/aux1".utf8) + [0, 0, 0, 0, 0, 0, 0x3f]
        peer.send(content: DeskWire.frame("PV", half), completion: .contentProcessed { error in
            XCTAssertNil(error)
        })
        select("mix-1")
        expectPosition("50%")
        select("mix-main")
        expectPosition("25%")
        XCTAssertEqual(app.buttons["mute-1"].value as? String, "On")
        app.terminate()
    }

    private func replace(_ field: XCUIElement, with value: String) {
        let current = field.value as? String ?? ""
        guard current != value else { return }
        // Both fields are trailing-aligned. Tap after the final character, then erase the
        // previous endpoint. Command-A can leave a caret in the URL keyboard on iPhone.
        field.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.5)).tap()
        if !current.isEmpty {
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: current.count))
        }
        field.typeText(value)
        XCTAssertEqual(field.value as? String, value, "Check the entered endpoint before connecting")
    }
}
