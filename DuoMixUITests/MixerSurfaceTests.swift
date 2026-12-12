import XCTest

final class MixerSurfaceTests: XCTestCase {
    func testSwitchToMixAdjustSendAndReturnToMain() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-pauseSavedMixer", "YES"]
        app.launch()
        continueAfterFailure = false
        let selector = app.buttons["mix-selector"]
        XCTAssertTrue(selector.waitForExistence(timeout: 8))
        assertTouchSize(selector)
        XCTAssertEqual(selector.value as? String, "Main")
        let snare = app.buttons["channel-2"]
        snare.tap()
        let fader = app.descendants(matching: .any).matching(identifier: "fader-2").firstMatch
        let mainPosition = try XCTUnwrap(fader.value as? String)
        let mute = app.buttons["mute-2"]
        let mainMute = try XCTUnwrap(mute.value as? String)

        func choose(_ id: String) {
            selector.tap()
            let choice = app.buttons[id]
            XCTAssertTrue(choice.waitForExistence(timeout: 3))
            choice.tap()
        }

        choose("mix-1")
        let destination = try XCTUnwrap(selector.value as? String)
        XCTAssertTrue(destination.hasPrefix("Mix 1"))
        XCTAssertTrue(snare.isSelected)
        XCTAssertEqual(fader.label, "Snare send to \(destination)")
        XCTAssertFalse(mute.exists)
        let startPosition = try XCTUnwrap(fader.value as? String)
        let startValue = try XCTUnwrap(Int(startPosition.dropLast()))
        let start = fader.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let end = fader.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: startValue < 50 ? 0.2 : 0.8))
        start.press(forDuration: 0.1, thenDragTo: end)
        let sendPosition = try XCTUnwrap(fader.value as? String)
        XCTAssertNotEqual(sendPosition, startPosition)
        let pad = app.descendants(matching: .any).matching(identifier: "fine-pad").firstMatch
        if pad.exists {
            XCTAssertEqual(pad.label, "Fine send for Snare to \(destination)")
            XCTAssertEqual(pad.value as? String, sendPosition)
        }
        let screenshot = XCTAttachment(screenshot: app.screenshot())
        screenshot.name = pad.exists ? "Tabletop mix send" : "Mix send"
        screenshot.lifetime = .keepAlways
        add(screenshot)
        choose("mix-main")
        XCTAssertEqual(selector.value as? String, "Main")
        XCTAssertEqual(fader.value as? String, mainPosition)
        XCTAssertEqual(mute.value as? String, mainMute)
        choose("mix-1")
        XCTAssertEqual(fader.value as? String, sendPosition)
    }

    func testPracticeMixSelectionMuteFinePadAndBanking() {
        let app = XCUIApplication()
        app.launchArguments = ["-pauseSavedMixer", "YES"]
        app.launch()
        continueAfterFailure = false
        let snare = app.buttons["channel-2"]
        XCTAssertTrue(snare.waitForExistence(timeout: 8))
        let connection = app.buttons["connections"]
        XCTAssertEqual(connection.label, "Mixer connection, Demo")
        XCTAssertFalse(app.staticTexts["demo-desk-title"].exists)
        snare.tap()
        XCTAssertTrue(snare.isSelected)
        app.buttons["channel-1"].tap()
        let range = app.staticTexts["visible-inputs"]
        let originalRange = range.label
        let strips = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "channel-"))
        let originalCount = strips.count
        XCTAssertFalse(app.buttons["zoom-out"].exists)
        XCTAssertFalse(app.buttons["zoom-in"].exists)
        let previous = app.buttons["previous-bank"]
        let next = app.buttons["next-bank"]
        let selector = app.buttons["mix-selector"]
        for control in [connection, selector, previous, next] { assertTouchSize(control) }
        XCTAssertLessThanOrEqual(connection.frame.maxX, selector.frame.minX)
        XCTAssertLessThanOrEqual(selector.frame.maxX, previous.frame.minX)
        let mute = app.buttons["mute-2"]
        let fader = app.descendants(matching: .any).matching(identifier: "fader-2").firstMatch
        for control in [snare, fader, mute] { assertTouchSize(control) }
        XCTAssertGreaterThanOrEqual(snare.frame.width, 72)

        XCTAssertEqual(fader.label, "Snare fader position")
        XCTAssertEqual(fader.value as? String, "63%")
        let meter = app.descendants(matching: .any).matching(identifier: "meter-2").firstMatch
        XCTAssertEqual(meter.label, "Snare input meter")
        XCTAssertTrue((meter.value as? String)?.contains("decibels") == true)
        let nearBottom = fader.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.87))
        nearBottom.tap()
        XCTAssertTrue(snare.isSelected)
        XCTAssertEqual(fader.value as? String, "63%", "Tapping the lane selects the channel at its current level")

        let pad = app.descendants(matching: .any).matching(identifier: "fine-pad").firstMatch
        if pad.exists {
            let toolbarBottom = [connection, selector, previous, range, next].map { $0.frame.maxY }.max()!
            let upperSpan = pad.frame.minY - app.frame.minY
            XCTAssertLessThanOrEqual(connection.frame.minY - app.frame.minY, upperSpan * 0.25,
                                     "Keep the toolbar near the top of the tabletop display")
            XCTAssertLessThanOrEqual(toolbarBottom, snare.frame.minY,
                                     "The upper display should place navigation above its strips")
            for element in [snare, fader, meter, mute] {
                XCTAssertLessThanOrEqual(element.frame.maxY, pad.frame.minY,
                                         "\(element.identifier) crosses into the lower pad")
            }
            XCTAssertEqual(pad.label, "Fine fader position for Snare")
            for control in [pad, app.buttons["fine-up"], app.buttons["fine-down"]] { assertTouchSize(control) }
            XCTAssertEqual(pad.value as? String, "63%")
            app.buttons["fine-up"].tap()
            XCTAssertEqual(pad.value as? String, "64%")
            let start = pad.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.75))
            let end = pad.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.25))
            start.press(forDuration: 0.1, thenDragTo: end)
            let fine = (pad.value as? String).flatMap { Int($0.dropLast()) } ?? 0
            XCTAssertGreaterThan(fine, 64)
            XCTAssertLessThan(fine, 80)
        } else {
            let percentages = app.staticTexts.matching(NSPredicate(format: "label MATCHES %@", #"^\d+\s*%$"#))
            XCTAssertEqual(percentages.count, 0)
        }
        let value = (fader.value as? String).flatMap { Int($0.dropLast()) } ?? 0
        let lower = fader.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85))
        let upper = fader.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35))
        upper.press(forDuration: 0.1, thenDragTo: lower)
        let afterDrag = (fader.value as? String).flatMap { Int($0.dropLast()) } ?? 100
        XCTAssertLessThan(afterDrag, value)

        mute.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.12)).tap()
        XCTAssertEqual(mute.value as? String, "On")
        next.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.12)).tap()
        XCTAssertFalse(snare.exists)
        XCTAssertNotEqual(range.label, originalRange)
        XCTAssertTrue(app.buttons["channel-\(originalCount + 1)"].isSelected)
        previous.tap()
        XCTAssertEqual(range.label, originalRange)
        XCTAssertEqual(strips.count, originalCount)
        XCTAssertEqual(mute.value as? String, "On")
        app.buttons["connections"].tap()
        XCTAssertTrue(app.textFields["mixer-host"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["connect-mixer"].exists)
        app.buttons["use-demo"].tap()
        XCTAssertTrue(connection.waitForExistence(timeout: 5))
        XCTAssertEqual(connection.label, "Mixer connection, Demo")
        XCTAssertEqual(mute.value as? String, "On")
    }

    private func assertTouchSize(_ control: XCUIElement, file: StaticString = #filePath, line: UInt = #line) {
        let frame = control.frame
        XCTAssertGreaterThanOrEqual(frame.width, 44, "\(control.identifier) width", file: file, line: line)
        XCTAssertGreaterThanOrEqual(frame.height, 44, "\(control.identifier) height", file: file, line: line)
    }
}
