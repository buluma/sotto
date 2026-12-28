import ApplicationServices
import XCTest
@testable import SottoCore

final class KeyboardFocusTests: XCTestCase {
    // Application elements compare equal by process ID and need no Accessibility permission.
    private let field = AXUIElementCreateApplication(101)
    private let otherField = AXUIElementCreateApplication(102)
    private let window = AXUIElementCreateApplication(201)
    private let otherWindow = AXUIElementCreateApplication(202)

    func testAnotherAppOrNoAppIsAChange() {
        let start = KeyboardFocus(processID: 1)
        XCTAssertTrue(start.isUnchanged(in: KeyboardFocus(processID: 1)))
        XCTAssertFalse(start.isUnchanged(in: KeyboardFocus(processID: 2)))
        XCTAssertFalse(start.isUnchanged(in: nil))
    }

    func testAnotherFieldInTheSameWindowIsAChange() {
        let start = KeyboardFocus(processID: 1, control: field, controlTakesText: true, window: window)
        XCTAssertTrue(
            start.isUnchanged(
                in: KeyboardFocus(
                    processID: 1, control: AXUIElementCreateApplication(101), controlTakesText: true, window: window)))
        XCTAssertFalse(
            start.isUnchanged(
                in: KeyboardFocus(processID: 1, control: otherField, controlTakesText: true, window: window)))
        XCTAssertFalse(
            start.isUnchanged(in: KeyboardFocus(processID: 1, window: window)),
            "A field that can no longer be read is not known to be the same")
    }

    func testAppThatExposesItsFieldLateIsComparedByWindow() {
        let start = KeyboardFocus(processID: 1, control: otherField, controlTakesText: false, window: window)
        XCTAssertTrue(
            start.isUnchanged(
                in: KeyboardFocus(processID: 1, control: field, controlTakesText: true, window: window)))
        XCTAssertFalse(start.isUnchanged(in: KeyboardFocus(processID: 1, window: otherWindow)))
    }

    func testAppWithoutReadableFocusIsComparedByProcess() {
        let start = KeyboardFocus(processID: 1)
        XCTAssertTrue(
            start.isUnchanged(in: KeyboardFocus(processID: 1, control: field, controlTakesText: true, window: window)))
    }
}
