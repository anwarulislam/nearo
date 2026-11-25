//
//  TetherUITests.swift
//  TetherUITests
//
//  Created by subhashh on 9/29/26.
//

import AppKit
import XCTest

final class NearoUITests: XCTestCase {

    override func setUpWithError() throws {
        // Put setup code here. This method is called before the invocation of each test method in the class.

        // In UI tests it is usually best to stop immediately when a failure occurs.
        continueAfterFailure = false

        // In UI tests it’s important to set the initial state - such as interface orientation - required for your tests before they run. The setUp method is a good place to do this.
    }

    override func tearDownWithError() throws {
        // Put teardown code here. This method is called after the invocation of each test method in the class.
    }

    @MainActor
    func testSettingsOpensInsideMainWindowAndReturnsToDevice() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-NearoDemoData"]
        app.launch()

        let window = app.windows.firstMatch
        let deviceSettings = window.buttons["Device Settings…"]
        XCTAssertTrue(deviceSettings.waitForExistence(timeout: 8))
        deviceSettings.click()
        XCTAssertTrue(window.buttons["Back"].waitForExistence(timeout: 3))
        XCTAssertEqual(app.windows.count, 1)

        window.buttons["Back"].click()
        XCTAssertTrue(deviceSettings.waitForExistence(timeout: 3))
        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(window.buttons["Back"].waitForExistence(timeout: 3))
        XCTAssertEqual(app.windows.count, 1)

        window.buttons["Messages"].click()
        XCTAssertTrue(window.textFields["Search conversations"].waitForExistence(timeout: 3))
        XCTAssertFalse(window.buttons["Back"].exists)
    }

    @MainActor
    func testToolbarSearchFiltersContactsAndClearsWhenSwitchingSections() {
        let app = XCUIApplication()
        app.launchArguments = ["-NearoDemoData", "-NearoDemoSection", "contacts", "-workspaceTheme", "Solarized"]
        app.launch()
        let window = app.windows.firstMatch
        if !window.waitForExistence(timeout: 2) {
            app.typeKey(",", modifierFlags: .command)
            let back = window.buttons["Back"]
            XCTAssertTrue(back.waitForExistence(timeout: 4))
            back.click()
        }
        let contacts = window.buttons["Contacts"]
        if !contacts.exists && window.buttons["Show sidebar"].exists { window.buttons["Show sidebar"].click() }
        if contacts.exists { contacts.click() }
        let toolbar = window.toolbars.firstMatch
        let search = toolbar.textFields["Search contacts"]
        XCTAssertTrue(search.waitForExistence(timeout: 8))
        search.click()
        search.typeText("Rivera")
        XCTAssertTrue(window.staticTexts["1 match"].waitForExistence(timeout: 3))
        let picture = XCTAttachment(screenshot: window.screenshot())
        picture.name = "Themed contact search"
        picture.lifetime = .keepAlways
        add(picture)
        window.buttons["Photos"].click()
        let photos = toolbar.textFields["Search photos"]
        XCTAssertTrue(photos.waitForExistence(timeout: 3))
        XCTAssertEqual(photos.value as? String, "")

        let searchX = photos.frame.minX
        let actionsX = toolbar.buttons["Ring phone"].frame.minX
        window.buttons["Overview"].click()
        XCTAssertTrue(toolbar.textFields.allElementsBoundByIndex.isEmpty)
        XCTAssertEqual(toolbar.buttons["Ring phone"].frame.minX, actionsX, accuracy: 1)

        for (section, prompt) in [("Calls", "Search calls"), ("Contacts", "Search contacts"), ("Messages", "Search conversations")] {
            window.buttons[section].click()
            let field = toolbar.textFields[prompt]
            XCTAssertTrue(field.waitForExistence(timeout: 3))
            XCTAssertEqual(field.frame.minX, searchX, accuracy: 1)
            XCTAssertEqual(toolbar.buttons["Ring phone"].frame.minX, actionsX, accuracy: 1)
        }
        let heading = window.staticTexts["Conversations"].firstMatch
        let title = toolbar.staticTexts["Messages"]
        XCTAssertTrue(heading.exists)
        XCTAssertTrue(title.exists)
        XCTAssertEqual(title.frame.minX, heading.frame.minX, accuracy: 1)
        let messages = XCTAttachment(screenshot: window.screenshot())
        messages.name = "Messages column alignment"
        messages.lifetime = .keepAlways
        add(messages)
        let expandedX = title.frame.minX
        toolbar.buttons["Hide sidebar"].click()
        XCTAssertTrue(toolbar.buttons["Show sidebar"].waitForExistence(timeout: 3))
        XCTAssertLessThan(title.frame.minX, expandedX)
        toolbar.buttons["Show sidebar"].click()
        XCTAssertEqual(title.frame.minX, heading.frame.minX, accuracy: 1)
    }

    @MainActor
    func testMenuDeviceHeaderOpensDisplayedPhoneFromSettings() {
        let app = XCUIApplication()
        app.launchArguments = ["-NearoDemoData"]
        app.launch()
        app.typeKey(",", modifierFlags: .command)
        XCTAssertTrue(app.windows.firstMatch.buttons["Back"].waitForExistence(timeout: 4))
        let statusItem = app.descendants(matching: .statusItem).firstMatch
        statusItem.click()
        let choose = app.buttons["Devices, Pixel 9 Pro"].firstMatch
        XCTAssertTrue(choose.waitForExistence(timeout: 3))
        choose.click()
        XCTAssertFalse(choose.exists)
        app.typeKey(.escape, modifierFlags: [])
        app.buttons["Open Pixel 9 Pro in Nearo"].firstMatch.click()
        XCTAssertTrue(app.windows.firstMatch.buttons["Device Settings…"].waitForExistence(timeout: 3))
    }

    @MainActor
    func testSystemAppearanceFollowsMacAfterManualOverride() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-NearoDemoData"]
        app.launch()
        app.typeKey(",", modifierFlags: .command)
        let window = app.windows.firstMatch
        window.buttons["Themes"].click()
        let choices = window.radioButtons
        let original = try XCTUnwrap(choices.allElementsBoundByIndex.first {
            ($0.value as? NSNumber)?.boolValue == true || $0.value as? String == "1"
        })
        defer { original.click() }

        let systemIsDark = NSApplication.shared.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let manual = choices[systemIsDark ? "Light" : "Dark"]
        func brightness() throws -> Double {
            let image = try XCTUnwrap(NSBitmapImageRep(data: window.screenshot().pngRepresentation))
            let color = try XCTUnwrap(image.colorAt(x: image.pixelsWide / 2, y: 12)?.usingColorSpace(.deviceRGB))
            return Double(color.redComponent + color.greenComponent + color.blueComponent) / 3
        }
        manual.click()
        let overridden = try brightness()
        choices["System"].click()
        let restored = try brightness()
        XCTAssertGreaterThan(systemIsDark ? overridden - restored : restored - overridden, 0.2)
    }

    @MainActor
    func testLaunchPerformance() throws {
        // This measures how long it takes to launch your application.
        measure(metrics: [XCTApplicationLaunchMetric()]) {
            XCUIApplication().launch()
        }
    }
}
