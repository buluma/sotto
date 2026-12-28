import AppKit
import XCTest

import SottoCore
import SottoViewModels
@testable import Sotto

@MainActor
final class MeetingRecoveryCoordinatorTests: XCTestCase {
    func testTelemetryPhasesAggregateByLockStateOrder() {
        let recoveries = [
            makeLock(state: .awaitingTranscription),
            makeLock(state: .recording),
            makeLock(state: .recording),
        ]

        XCTAssertEqual(
            TelemetryMeetingRecoveryPhases.aggregate(
                lockStates: MeetingRecoveryCoordinator.telemetryPhases(for: recoveries)
            ),
            "recording:2,awaitingTranscription:1"
        )
    }

    func testRecoveryContinuesAfterFailureAndRefreshesSuccessfulRecordings() async throws {
        _ = NSApplication.shared
        let first = makeLock(state: .recording, name: "First recording")
        let broken = makeLock(state: .recording, name: "Damaged recording")
        let last = makeLock(state: .recording, name: "Last recording")
        let service = RecoveryServiceStub(recoveries: [first, broken, last], failingID: broken.sessionId)
        var alerts: [NSAlert] = []
        var refreshes = 0
        var presented: [String] = []
        let coordinator = MeetingRecoveryCoordinator(
            environmentProvider: { nil },
            settingsViewModel: try await makeSettingsViewModel(recoveryService: service),
            libraryViewModel: TranscriptionLibraryViewModel(),
            onRecoveredTranscriptionsChanged: { refreshes += 1 },
            alertPresenter: { alert in
                alerts.append(alert)
                return .alertFirstButtonReturn
            },
            onPresentRecoveredTranscription: { presented.append($0.fileName) }
        )

        await coordinator.discoverAndPresentRecoveries(recoveryService: service, source: .settings)

        XCTAssertEqual(coordinator.activity.phase, .failed)
        XCTAssertFalse(coordinator.activity.detail.contains("Damaged recording"))
        let attempts = await service.recoveryAttempts
        let discards = await service.discards
        XCTAssertEqual(attempts, [first.sessionId, broken.sessionId, last.sessionId])
        XCTAssertTrue(discards.isEmpty)
        XCTAssertEqual(refreshes, 1)
        XCTAssertEqual(presented, [first.displayName])
        let summary = try XCTUnwrap(alerts.dropFirst().first)
        XCTAssertTrue(summary.informativeText.contains("2 of 3 recordings recovered"))
        XCTAssertTrue(summary.informativeText.contains("Damaged recording"))
        XCTAssertFalse(summary.informativeText.contains("Last recording"))
        XCTAssertEqual(summary.buttons.map(\.title), ["OK"])
    }

    func testDiscardRequiresConfirmationNamingEveryRecording() async throws {
        _ = NSApplication.shared
        let recoveries = (1...6).map { makeLock(state: .recording, name: "Recording \($0)") }
        let service = RecoveryServiceStub(recoveries: recoveries)
        var alerts: [NSAlert] = []
        var confirm = false
        let settings = try await makeSettingsViewModel(recoveryService: service)
        let coordinator = MeetingRecoveryCoordinator(
            environmentProvider: { nil },
            settingsViewModel: settings,
            libraryViewModel: TranscriptionLibraryViewModel(),
            alertPresenter: { alert in
                alerts.append(alert)
                if alert.buttons.count == 3 { return .alertThirdButtonReturn }
                return confirm ? .alertSecondButtonReturn : .alertFirstButtonReturn
            },
            onPresentRecoveredTranscription: { _ in }
        )

        await coordinator.discoverAndPresentRecoveries(recoveryService: service, source: .settings)

        XCTAssertEqual(coordinator.activity.phase, .blocked)
        XCTAssertEqual(alerts.count, 2)
        let confirmation = alerts.dropFirst().first
        for recovery in recoveries {
            XCTAssertTrue(confirmation?.informativeText.contains(recovery.displayName) == true)
        }
        XCTAssertEqual(confirmation?.buttons.last?.hasDestructiveAction, true)
        let discards = await service.discards
        XCTAssertTrue(discards.isEmpty)

        confirm = true
        await coordinator.discoverAndPresentRecoveries(recoveryService: service, source: .settings)
        try await waitForPendingCount(0, in: settings)
        XCTAssertEqual(coordinator.activity.phase, .idle)
        let confirmedDiscards = await service.discards
        XCTAssertEqual(confirmedDiscards, recoveries.map(\.sessionId))
    }

    func testPostponedRecoveryFollowsLivePendingCount() async throws {
        _ = NSApplication.shared
        let service = RecoveryServiceStub(recoveries: [makeLock(state: .recording), makeLock(state: .recording)])
        let settings = try await makeSettingsViewModel(recoveryService: service)
        let coordinator = makeCoordinator(settings: settings, response: .alertSecondButtonReturn)

        await coordinator.discoverAndPresentRecoveries(recoveryService: service, source: .launch)
        XCTAssertEqual(
            coordinator.activity, BackgroundActivity(.blocked, "Awaiting review in Settings · 2."))

        await service.resolveAll()
        settings.refreshPendingMeetingRecoveries()
        try await waitForPendingCount(0, in: settings)
        XCTAssertEqual(coordinator.activity.phase, .idle)
    }

    func testRecoveryFailureClearsOnceNoRecordingsArePending() async throws {
        _ = NSApplication.shared
        let broken = makeLock(state: .recording)
        let service = RecoveryServiceStub(recoveries: [broken], failingID: broken.sessionId)
        let settings = try await makeSettingsViewModel(recoveryService: service)
        let coordinator = makeCoordinator(settings: settings, response: .alertFirstButtonReturn)

        await coordinator.discoverAndPresentRecoveries(recoveryService: service, source: .settings)
        XCTAssertEqual(coordinator.activity.phase, .failed)

        await service.resolveAll()
        settings.refreshPendingMeetingRecoveries()
        try await waitForPendingCount(0, in: settings)
        XCTAssertEqual(coordinator.activity.phase, .idle)
    }

    func testDiscoveryFailureStaysVisibleWithoutPendingRecordings() async throws {
        _ = NSApplication.shared
        let service = RecoveryServiceStub(recoveries: [], failsDiscovery: true)
        let settings = try await makeSettingsViewModel(recoveryService: service)
        let coordinator = makeCoordinator(settings: settings, response: .alertFirstButtonReturn)

        await coordinator.discoverAndPresentRecoveries(recoveryService: service, source: .launch)

        XCTAssertEqual(settings.pendingMeetingRecoveryCount, 0)
        XCTAssertEqual(coordinator.activity.phase, .failed)
    }

    private func makeCoordinator(
        settings: SettingsViewModel, response: NSApplication.ModalResponse
    ) -> MeetingRecoveryCoordinator {
        MeetingRecoveryCoordinator(
            environmentProvider: { nil },
            settingsViewModel: settings,
            libraryViewModel: TranscriptionLibraryViewModel(),
            alertPresenter: { _ in response },
            onPresentRecoveredTranscription: { _ in }
        )
    }

    /// Shares the recovery service with Settings, as the app does, so the live pending count is real.
    private func makeSettingsViewModel(recoveryService: RecoveryServiceStub) async throws -> SettingsViewModel {
        let suite = makeIsolatedDefaultsSuite("sotto-tests.meeting-recovery.")
        let settings = SettingsViewModel(
            defaults: UserDefaults(suiteName: suite)!,
            inputDevicesProvider: { [] },
            defaultInputDeviceUIDProvider: { nil }
        )
        settings.configure(
            permissionService: MockPermissionService(),
            dictationRepo: DictationRepository(dbQueue: try DatabaseManager().dbQueue),
            entitlementsService: EntitlementsService(
                config: LicensingConfig(checkoutURL: nil, expectedVariantID: nil),
                store: InMemoryKeyValueStore(), api: StubLicenseAPI()),
            checkoutURL: nil,
            meetingRecoveryService: recoveryService
        )
        try await waitForPendingCount(recoveryService.recoveries.count, in: settings)
        return settings
    }

    private func waitForPendingCount(
        _ count: Int, in settings: SettingsViewModel, file: StaticString = #filePath, line: UInt = #line
    ) async throws {
        for _ in 0..<200 where settings.pendingMeetingRecoveryCount != count {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(settings.pendingMeetingRecoveryCount, count, file: file, line: line)
    }

    private func makeLock(state: MeetingRecordingLockState, name: String = "Meeting") -> MeetingRecordingLockFile {
        MeetingRecordingLockFile(
            sessionId: UUID(),
            startedAt: Date(timeIntervalSince1970: 1_700_000_000),
            pid: 0,
            displayName: name,
            state: state
        )
    }

    private actor RecoveryServiceStub: MeetingRecordingRecoveryServicing {
        let recoveries: [MeetingRecordingLockFile]
        let failingID: UUID?
        let failsDiscovery: Bool
        private var resolved: Set<UUID> = []
        private(set) var recoveryAttempts: [UUID] = []
        private(set) var discards: [UUID] = []

        init(recoveries: [MeetingRecordingLockFile], failingID: UUID? = nil, failsDiscovery: Bool = false) {
            self.recoveries = recoveries
            self.failingID = failingID
            self.failsDiscovery = failsDiscovery
        }

        func discoverPendingRecoveries() async throws -> [MeetingRecordingLockFile] {
            if failsDiscovery { throw MeetingRecordingRecoveryError.noRecoverableAudio }
            return recoveries.filter { !resolved.contains($0.sessionId) }
        }

        func resolveAll() { resolved = Set(recoveries.map(\.sessionId)) }

        func recover(_ lock: MeetingRecordingLockFile) async throws -> Transcription {
            recoveryAttempts.append(lock.sessionId)
            if lock.sessionId == failingID { throw MeetingRecordingRecoveryError.noRecoverableAudio }
            resolved.insert(lock.sessionId)
            return Transcription(
                fileName: lock.displayName, rawTranscript: "Recovered", status: .completed, sourceType: .meeting
            )
        }

        func discard(_ lock: MeetingRecordingLockFile) async throws {
            discards.append(lock.sessionId)
            resolved.insert(lock.sessionId)
        }
    }
}
