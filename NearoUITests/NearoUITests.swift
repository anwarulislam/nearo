//
//  TetherUITests.swift
//  TetherUITests
//
//  Created by subhashh on 9/29/26.
//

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
    func testLaunchPerformance() throws {
        // This measures how long it takes to launch your application.
        measure(metrics: [XCTApplicationLaunchMetric()]) {
            XCUIApplication().launch()
        }
    }
}
