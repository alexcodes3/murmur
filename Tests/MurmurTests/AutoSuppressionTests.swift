import XCTest
@testable import murmur

final class AutoSuppressionTests: XCTestCase {
    func testBackgroundAppDoesNotExtendNextCalls() {
        var gate = AutoSuppression()
        gate.stop(["Telegram"])
        XCTAssertEqual(gate.update(["Telegram"], independent: true), [])
        for call in ["Telemost", "Chrome"] {
            XCTAssertEqual(gate.update(["Telegram", call], independent: true), [call])
            XCTAssertEqual(gate.update(["Telegram"], independent: true), [])
        }
        XCTAssertEqual(gate.update([], independent: true), [])
        XCTAssertEqual(gate.update(["Telegram"], independent: true), ["Telegram"])
    }

    func testReleaseAndRejoinWhileAnotherAppIsBusy() {
        var gate = AutoSuppression()
        gate.stop(["A", "B"])
        XCTAssertEqual(gate.update(["B"], independent: true), [])
        XCTAssertEqual(gate.update(["A", "B"], independent: true), ["A"])
    }

    func testLegacyWaitsForAllInputsToStop() {
        var gate = AutoSuppression()
        gate.stop(["A"])
        XCTAssertEqual(gate.update(["A", "B"], independent: false), [])
        XCTAssertEqual(gate.update(["B"], independent: false), [])
        XCTAssertEqual(gate.update([], independent: false), [])
        XCTAssertEqual(gate.update(["B"], independent: false), ["B"])
    }
}
