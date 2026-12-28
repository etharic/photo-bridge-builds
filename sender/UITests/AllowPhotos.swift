import XCTest

/// Used by scripts/e2e.sh: opens the app paired as given and answers iOS's photo access question.
final class AllowPhotos: XCTestCase {
    func testAllowFullAccess() {
        let app = XCUIApplication()
        app.launchEnvironment["PB_PAIR"] = ProcessInfo.processInfo.environment["PB_PAIR"] ?? ""
        if let backlog = ProcessInfo.processInfo.environment["PB_BACKLOG"], !backlog.isEmpty { app.launchEnvironment["PB_BACKLOG"] = backlog }
        app.launch()
        let button = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Allow Full Access"]
        XCTAssertTrue(button.waitForExistence(timeout: 30))
        button.tap()
        sleep(8)
    }
}
