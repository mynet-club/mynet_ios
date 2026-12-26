import XCTest
final class Roam: XCTestCase {
    func testConnect() {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "club.mynet.gnb")
        app.activate()
        let stop = app.buttons["断开连接"]
        if stop.waitForExistence(timeout: 2) { return }
        let start = app.buttons["一键连接"]
        if !start.exists && app.staticTexts["连接"].exists { app.staticTexts["连接"].firstMatch.tap() }
        XCTAssertTrue(start.waitForExistence(timeout: 5))
        if !start.isHittable { app.swipeUp() }
        start.tap()
        XCTAssertTrue(stop.waitForExistence(timeout: 18))
    }
    func testCycle() throws {
        try wifi(true)
        testConnect()
        print("READY_START", Date().timeIntervalSince1970)
        sleep(40)
        try wifi(false)
        print("CELLULAR_START", Date().timeIntervalSince1970)
        sleep(90)
        try wifi(true)
        print("WIFI_RETURN", Date().timeIntervalSince1970)
    }
    func testWifiOn() throws { try wifi(true) }
    func testWifiOff() throws { try wifi(false) }
    private func wifi(_ enabled: Bool) throws {
        continueAfterFailure = false
        let app = XCUIApplication(bundleIdentifier: "club.mynet.gnb")
        let settings = XCUIApplication(bundleIdentifier: "com.apple.Preferences")
        settings.activate()
        defer { app.activate() }
        let names = ["Wi-Fi", "Wi‑Fi", "无线局域网", "無線區域網路", "WLAN"]
        let match = NSPredicate(format: "label IN %@", names)
        let toggle = settings.switches.matching(match).firstMatch
        if !toggle.waitForExistence(timeout: 1) {
            let row = settings.staticTexts.matching(match).firstMatch
            XCTAssertTrue(row.waitForExistence(timeout: 4))
            row.tap()
        }
        XCTAssertTrue(toggle.waitForExistence(timeout: 4))
        let old = try XCTUnwrap(toggle.value as? String)
        XCTAssertTrue(["0","1"].contains(old))
        if old != (enabled ? "1" : "0") {
            let frame = toggle.frame
            print("SWITCH_WIDTH", frame.width, "WAS", old)
            let x = frame.width > 110 ? 1.0 - 36.0/frame.width : 0.5
            toggle.coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.5)).tap()
            for _ in 0..<10 {
                sleep(1)
                if toggle.value as? String == (enabled ? "1" : "0") { break }
            }
        }
        let actual = toggle.value as? String
        app.activate()
        XCTAssertEqual(actual, enabled ? "1" : "0")
    }
}
