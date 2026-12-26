import XCTest
import Network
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
        let cellular = monitorCellular()
        defer { cellular.cancel() }
        try wifi(true)
        testConnect()
        print("READY_START", Date().timeIntervalSince1970)
        sleep(85)
        try wifi(false)
        print("CELLULAR_START", Date().timeIntervalSince1970)
        sleep(12)
        checkHealth()
        sleep(118)
        try wifi(true)
        print("WIFI_RETURN", Date().timeIntervalSince1970)
    }
    private func monitorCellular() -> NWPathMonitor {
        let cellular = NWPathMonitor(requiredInterfaceType: .cellular)
        cellular.pathUpdateHandler = { path in
            print("CELL_PATH", Date().timeIntervalSince1970, path.status, path.unsatisfiedReason, "IPv4", path.supportsIPv4, "IPv6", path.supportsIPv6)
        }
        cellular.start(queue: DispatchQueue(label: "roam.path"))
        return cellular
    }
    private func checkHealth() {
        let done = expectation(description: "API health result")
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let request = URLRequest(url: URL(string: "https://api.mynet.club/up")!,
                                 cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 12)
        session.dataTask(with: request) { _, response, error in
            defer { done.fulfill() }
            print("API_HEALTH", Date().timeIntervalSince1970,
                  (response as? HTTPURLResponse)?.statusCode ?? 0, (error as NSError?)?.code ?? 0)
        }.resume()
        _ = XCTWaiter.wait(for: [done], timeout: 16)
    }
    func testUnderlay() throws {
        let cellular = monitorCellular()
        defer { cellular.cancel() }
        try wifi(true)
        try wifi(false)
        sleep(10)
        checkHealth()
        try wifi(true)
        sleep(6)
        checkHealth()
        testConnect()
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
