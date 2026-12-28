import XCTest
import ApplicationServices
import os
@testable import SottoCore

final class NativeVoiceControlAdapterTests: XCTestCase {
    private actor TypedText {
        private(set) var chunks: [[UInt16]] = []
        func append(_ chunk: [UInt16]) { chunks.append(chunk) }
        var text: String { String(decoding: chunks.flatMap { $0 }, as: UTF16.self) }
    }

    func testKeyboardFallbackTypesLongTextInOrder() async throws {
        let typed = TypedText()
        let text = "A dictated sentence that is longer than two keyboard event chunks."
        let finished = try await NativeVoiceControlAdapter.typeChunks(
            text, recipientIsCurrent: { true },
            post: { await typed.append($0); return true })
        XCTAssertTrue(finished)
        let result = await typed.text
        XCTAssertEqual(result, text)
        let count = await typed.chunks.count
        XCTAssertEqual(count, 4)
    }

    func testKeyboardFallbackChecksTheRecipientBeforeEveryChunk() async throws {
        let typed = TypedText()
        let checks = OSAllocatedUnfairLock(initialState: 0)
        let finished = try await NativeVoiceControlAdapter.typeChunks(
            String(repeating: "a", count: 60),
            recipientIsCurrent: { checks.withLock { $0 += 1; return $0 < 2 } },
            post: { await typed.append($0); return true })
        XCTAssertFalse(finished)
        let count = await typed.chunks.count
        XCTAssertEqual(count, 1, "Nothing may be typed after focus moves")
    }

    func testKeyboardFallbackStopsWhenDispatchRefuses() async throws {
        let attempts = TypedText()
        let finished = try await NativeVoiceControlAdapter.typeChunks(
            String(repeating: "a", count: 60), recipientIsCurrent: { true },
            post: { await attempts.append($0); return false })
        XCTAssertFalse(finished)
        let count = await attempts.chunks.count
        XCTAssertEqual(count, 1)
    }

    func testAwaitingReturnsBeforeASlowTaskFinishes() async {
        let task = Task {
            try? await Task.sleep(for: .seconds(2))
            return "late"
        }
        let started = ContinuousClock.now
        let value = await NativeVoiceControlAdapter.awaiting(task, budget: .milliseconds(40))
        let elapsed = started.duration(to: .now)
        XCTAssertNil(value)
        XCTAssertLessThan(elapsed, .milliseconds(500))
        task.cancel()
    }

    func testPressableStaticTextUsesVisibleValueAsItsName() {
        XCTAssertEqual(NativeVoiceControlAdapter.actionLabel("", value: "One way", role: kAXStaticTextRole, pressable: true), "One way")
        XCTAssertEqual(NativeVoiceControlAdapter.actionLabel("Ticket type", value: "One way", role: kAXStaticTextRole, pressable: true), "Ticket type")
        XCTAssertEqual(NativeVoiceControlAdapter.actionLabel("", value: "Private text", role: kAXStaticTextRole, pressable: false), "")
        XCTAssertEqual(NativeVoiceControlAdapter.actionLabel("", value: "One way", role: kAXMenuItemRole, pressable: true), "One way")
    }

    func testAccountBadgeIdentityIsNotNeededForControl() {
        XCTAssertEqual(NativeVoiceControlAdapter.contextLabel("Google Account: Example Person (person@example.test)", role: kAXButtonRole), "Account menu")
        XCTAssertEqual(NativeVoiceControlAdapter.contextLabel("Profile: Example Person", role: kAXPopUpButtonRole), "Browser profile menu")
        XCTAssertEqual(NativeVoiceControlAdapter.contextLabel("Where from?", role: kAXComboBoxRole), "Where from?")
    }
    func testRichTextRequiresSelectionSetterAndNeverOffersWholeValueRewrite() {
        XCTAssertEqual(NativeVoiceControlAdapter.textOperations(role: kAXTextAreaRole, readableValue: true,
            valueSettable: true, selectionSettable: true), [.insertText])
        XCTAssertEqual(NativeVoiceControlAdapter.textOperations(role: kAXTextAreaRole, readableValue: true,
            valueSettable: true, selectionSettable: false), [])
    }
    func testUnreadableTextCannotAuthorizeDestructiveReplacement() {
        XCTAssertEqual(NativeVoiceControlAdapter.textOperations(role: kAXTextFieldRole, readableValue: false,
            valueSettable: true, selectionSettable: true), [])
    }
    func testPlainFieldSupportsKnownValueReplacement() {
        XCTAssertEqual(NativeVoiceControlAdapter.textOperations(role: kAXTextFieldRole, readableValue: true,
            valueSettable: true, selectionSettable: false), [.setValue, .insertText])
    }
    func testListOptionsAreOrdinaryNavigation() {
        XCTAssertTrue(NativeVoiceControlAdapter.isOrdinaryControl(role: kAXStaticTextRole, pressable: true))
        XCTAssertFalse(NativeVoiceControlAdapter.isOrdinaryControl(role: kAXStaticTextRole, pressable: false))
        XCTAssertTrue(NativeVoiceControlAdapter.isOrdinaryControl(role: kAXMenuItemRole, pressable: true))
        XCTAssertTrue(NativeVoiceControlAdapter.isOrdinaryControl(role: kAXComboBoxRole, pressable: true))
        XCTAssertTrue(NativeVoiceControlAdapter.isOrdinaryControl(role: kAXRadioButtonRole, pressable: true))
        XCTAssertFalse(NativeVoiceControlAdapter.isOrdinaryControl(role: kAXButtonRole, pressable: true))
    }
    func testBrowserChromeNoiseIsDroppedWhenThePageHasControls() {
        XCTAssertTrue(NativeVoiceControlAdapter.isBrowserBundle("com.google.Chrome"))
        XCTAssertFalse(NativeVoiceControlAdapter.isBrowserBundle("com.apple.Notes"))
        XCTAssertTrue(
            NativeVoiceControlAdapter.isBrowserShellNoise(
                label: "Find Cheap Flights Worldwide & Book Your Ticket - Google Flights - Memory usage - 305 MB",
                role: kAXStaticTextRole))
        XCTAssertTrue(
            NativeVoiceControlAdapter.isBrowserShellNoise(label: "Address and search bar", role: kAXTextFieldRole))
        XCTAssertTrue(NativeVoiceControlAdapter.isBrowserShellNoise(label: "Tab search", role: kAXPopUpButtonRole))
        XCTAssertFalse(NativeVoiceControlAdapter.isBrowserShellNoise(label: "Where from?", role: kAXComboBoxRole))
        XCTAssertTrue(
            NativeVoiceControlAdapter.keepOfferedControl(
                isBrowser: true, inWebArea: true, hasWebContent: true, label: "Where from?", role: kAXComboBoxRole))
        XCTAssertFalse(
            NativeVoiceControlAdapter.keepOfferedControl(
                isBrowser: true, inWebArea: false, hasWebContent: true, label: "Address and search bar",
                role: kAXTextFieldRole))
        XCTAssertTrue(
            NativeVoiceControlAdapter.keepOfferedControl(
                isBrowser: false, inWebArea: false, hasWebContent: false, label: "New Note", role: kAXButtonRole))
    }
}
