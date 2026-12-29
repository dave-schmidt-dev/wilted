import XCTest

@MainActor
extension XCUIApplication {
    func openDestinationPicker() {
        let sidebar = descendants(matching: .any)["wilted-mac-sidebar"]
        guard !sidebar.exists else { return }
        let picker = buttons["wilted-sidebar-toggle"]
        XCTAssertTrue(picker.waitForExistence(timeout: 5))
        picker.click()
        XCTAssertTrue(sidebar.waitForExistence(timeout: 5))
    }

    func closeDestinationPicker() {
        let sidebar = descendants(matching: .any)["wilted-mac-sidebar"]
        if sidebar.exists { typeKey(.escape, modifierFlags: []) }
        XCTAssertTrue(sidebar.waitForNonExistence(timeout: 5))
    }

    /// The compact layout lists destinations only while its picker is open.
    func queueDestination(_ route: String) -> XCUIElement {
        let all = descendants(matching: .any)
        let direct = all[route == "settings" ? "wilted-open-settings" : "wilted-destination-\(route)"]
        if direct.exists && direct.isHittable { return direct }
        openDestinationPicker()
        let choice = all["wilted-navigation-\(route)"]
        XCTAssertTrue(choice.waitForExistence(timeout: 5))
        return choice
    }

    func openWaitingGroup(_ group: String) {
        let all = descendants(matching: .any)
        let work = all["wilted-queue-work"]
        if work.exists { work.click() }
        let choice = all["wilted-work-status-\(group)"]
        XCTAssertTrue(choice.waitForExistence(timeout: 5))
        choice.click()
    }
}

/// Retain the runner's discovered journey name across the toolbar migration.
@MainActor
extension WiltedMacJourneyUITests {
    func test03CollapsedSidebarKeepsContentBelowWindowControls() throws {
        let app = try openFixture([
            "--wilted-ui-fixture-ready", "--wilted-ui-fixture-podcasts", "--wilted-ui-fixture-window-width", "1400",
        ], prefix: "wilted-ui-chrome")
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        let picker = app.buttons["wilted-sidebar-toggle"]
        let full = element(app, "wilted-destination-larder")
        let detail = element(app, "wilted-mac-larder-detail")
        let first = element(app, "wilted-larder-sort")
        let controls = [XCUIIdentifierCloseWindow, XCUIIdentifierMinimizeWindow, "_XCUI:FullScreenWindow"]
            .map { window.buttons[$0] }
        for control in controls { XCTAssertTrue(control.exists) }
        XCTAssertTrue(full.waitForExistence(timeout: 5))
        for _ in 0..<2 {
            for compact in [true, false] {
                app.openDestinationPicker()
                let layout = element(app, "wilted-navigation-layout")
                XCTAssertEqual(layout.label, compact ? "Use compact navigation" : "Show destination labels")
                layout.click()
                XCTAssertTrue(element(app, "wilted-mac-sidebar").waitForNonExistence(timeout: 5))
                XCTAssertTrue(compact ? full.waitForNonExistence(timeout: 5) : full.waitForExistence(timeout: 5))
                XCTAssertTrue(picker.isHittable)
                XCTAssertTrue(first.waitForExistence(timeout: 5))
                XCTAssertGreaterThan(detail.frame.width, window.frame.width * 0.95)
                for control in controls {
                    XCTAssertGreaterThanOrEqual(first.frame.minY, control.frame.maxY)
                    XCTAssertFalse(picker.frame.intersects(control.frame))
                }
                if compact {
                    app.queueDestination("feeds").click()
                    XCTAssertTrue(element(app, "wilted-mac-feeds-detail").waitForExistence(timeout: 5))
                    app.queueDestination("larder").click()
                    XCTAssertTrue(first.waitForExistence(timeout: 5))
                }
            }
        }
    }
}
