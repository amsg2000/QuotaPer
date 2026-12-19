import XCTest
@testable import QuotaPer

@MainActor
final class IntervalTests: XCTestCase {
    private let suite = "QuotaPerTests.IntervalTests"
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        UserDefaults().removePersistentDomain(forName: suite)
        defaults = UserDefaults(suiteName: suite)
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        defaults = nil
        super.tearDown()
    }

    private func makeStore() -> QuotaStore { QuotaStore(autoRefresh: false, defaults: defaults) }

    func testDefaultIs100() {
        XCTAssertEqual(makeStore().refreshInterval, 100)
    }

    func testStoredValueIsClampedOnLoad() {
        defaults.set(5, forKey: "refreshInterval")
        XCTAssertEqual(makeStore().refreshInterval, 15)
        defaults.set(99999, forKey: "refreshInterval")
        XCTAssertEqual(makeStore().refreshInterval, 3600)
    }

    func testStoredValueIsReadBack() {
        defaults.set(240, forKey: "refreshInterval")
        XCTAssertEqual(makeStore().refreshInterval, 240)
    }

    func testChangeIsClampedAndPersisted() {
        let store = makeStore()
        store.refreshInterval = 200
        XCTAssertEqual(defaults.integer(forKey: "refreshInterval"), 200)
        store.refreshInterval = 1
        XCTAssertEqual(store.refreshInterval, 15)
        XCTAssertEqual(defaults.integer(forKey: "refreshInterval"), 15)
        store.refreshInterval = 100_000
        XCTAssertEqual(store.refreshInterval, 3600)
        XCTAssertEqual(defaults.integer(forKey: "refreshInterval"), 3600)
        XCTAssertEqual(makeStore().refreshInterval, 3600)
    }

    func testEmptyOrNonNumericKeepsPreviousValue() {
        let store = makeStore()
        store.setRefreshInterval("120")
        XCTAssertEqual(store.refreshInterval, 120)
        store.setRefreshInterval("")
        store.setRefreshInterval("  ")
        store.setRefreshInterval("abc")
        store.setRefreshInterval("12.5")
        XCTAssertEqual(store.refreshInterval, 120)
        XCTAssertEqual(defaults.integer(forKey: "refreshInterval"), 120)
    }

    func testIdleIntervalIsAtLeast300() {
        let store = makeStore()
        store.refreshInterval = 100
        XCTAssertEqual(store.pollInterval(idle: false), 100)
        XCTAssertEqual(store.pollInterval(idle: true), 300)
        store.refreshInterval = 900
        XCTAssertEqual(store.pollInterval(idle: false), 900)
        XCTAssertEqual(store.pollInterval(idle: true), 900)
    }

    func testChangeReschedulesAtOnce() {
        let store = makeStore()
        store.schedule("Claude", idle: false)
        let first = try! XCTUnwrap(store.nextAllowed["Claude"])
        XCTAssertEqual(first.timeIntervalSinceNow, 100, accuracy: 2)

        store.refreshInterval = 30
        XCTAssertNil(store.nextAllowed["Claude"], "old schedule must be dropped so the next poll runs at once")

        store.schedule("Claude", idle: false)
        XCTAssertEqual(try XCTUnwrap(store.nextAllowed["Claude"]).timeIntervalSinceNow, 30, accuracy: 2)
    }
}
