import AppKit
import Foundation
import SottoCore
import SottoViewModels

@MainActor
final class MeetingRecoveryCoordinator {
    private var currentActivity: BackgroundActivity?
    /// A failed recovery or discard leaves its recordings pending, so the failure is over once none remain.
    /// A failed discovery says nothing about the count and stays until the next check.
    private var failureEndsWhenNonePending = false
    var activity: BackgroundActivity {
        let pending = settingsViewModel.pendingMeetingRecoveryCount
        if let currentActivity {
            let isResolvedFailure = currentActivity.phase == .failed && failureEndsWhenNonePending && pending == 0
            if !isResolvedFailure { return currentActivity }
        }
        return pending > 0
            ? BackgroundActivity(.blocked, "Awaiting review in Settings · \(pending).")
            : BackgroundActivity(.idle, "No pending recoveries.")
    }

    private let environmentProvider: () -> AppEnvironment?
    private let settingsViewModel: SettingsViewModel
    private let libraryViewModel: TranscriptionLibraryViewModel
    private let onRecoveredTranscriptionsChanged: () -> Void
    private let onPresentRecoveredTranscription: (Transcription) -> Void
    private let alertPresenter: (@MainActor (NSAlert) async -> NSApplication.ModalResponse)?

    init(
        environmentProvider: @escaping () -> AppEnvironment?,
        settingsViewModel: SettingsViewModel,
        libraryViewModel: TranscriptionLibraryViewModel,
        onRecoveredTranscriptionsChanged: @escaping () -> Void = {},
        alertPresenter: (@MainActor (NSAlert) async -> NSApplication.ModalResponse)? = nil,
        onPresentRecoveredTranscription: @escaping (Transcription) -> Void
    ) {
        self.environmentProvider = environmentProvider
        self.settingsViewModel = settingsViewModel
        self.libraryViewModel = libraryViewModel
        self.onRecoveredTranscriptionsChanged = onRecoveredTranscriptionsChanged
        self.onPresentRecoveredTranscription = onPresentRecoveredTranscription
        self.alertPresenter = alertPresenter
    }

    @discardableResult
    func scheduleLaunchRecoveryScanIfReady(environment env: AppEnvironment) -> Task<Void, Never>? {
        let onboardingDone = UserDefaults.standard.string(forKey: OnboardingViewModel.onboardingCompletedKey) != nil
        guard onboardingDone else { return nil }

        let task = Task { [weak self] in
            guard let self else { return }
            await self.discoverAndPresentRecoveries(
                recoveryService: env.meetingRecordingRecoveryService,
                source: .launch
            )
        }
        return task
    }

    func presentPendingMeetingRecoveryDialog() {
        guard let env = environmentProvider() else { return }

        Task { [weak self] in
            await self?.discoverAndPresentRecoveries(
                recoveryService: env.meetingRecordingRecoveryService,
                source: .settings
            )
        }
    }

    func discoverAndPresentRecoveries(
        recoveryService: MeetingRecordingRecoveryServicing,
        source: TelemetryMeetingRecoverySource
    ) async {
        currentActivity = BackgroundActivity(.active, "Checking interrupted recordings.")
        defer { if currentActivity?.phase == .active { currentActivity = nil } }
        do {
            let recoveries = try await recoveryService.discoverPendingRecoveries()
            settingsViewModel.refreshPendingMeetingRecoveries()
            // Awaiting review is reported from the live pending count, which a stored count would outlive.
            currentActivity = nil
            guard !recoveries.isEmpty else { return }
            Telemetry.send(.meetingRecoveryDiscovered(
                count: recoveries.count,
                source: source,
                phases: Self.telemetryPhases(for: recoveries)
            ))
            await presentMeetingRecoveryDialog(recoveries, recoveryService: recoveryService, source: source)
        } catch {
            await presentMeetingRecoveryError(error.localizedDescription, failureEndsWhenNonePending: false)
        }
    }

    private func presentMeetingRecoveryDialog(
        _ recoveries: [MeetingRecordingLockFile],
        recoveryService: MeetingRecordingRecoveryServicing,
        source: TelemetryMeetingRecoverySource
    ) async {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "We found \(recoveries.count) interrupted recording\(recoveries.count == 1 ? "" : "s")"
        alert.informativeText = recoveryDialogMessage(for: recoveries)
        alert.addButton(withTitle: "Recover")
        alert.addButton(withTitle: "Later")
        alert.addButton(withTitle: "Discard…")

        let response = await presentAlert(alert)
        guard !Task.isCancelled else { return }
        switch response {
        case .alertFirstButtonReturn:
            await recoverMeetingRecordings(
                recoveries,
                recoveryService: recoveryService,
                source: source
            )
        case .alertThirdButtonReturn:
            if await confirmDiscard(recoveries), !Task.isCancelled {
                await discardMeetingRecoveries(
                    recoveries,
                    recoveryService: recoveryService,
                    source: source
                )
            }
        default:
            settingsViewModel.refreshPendingMeetingRecoveries()
        }
    }

    private func recoveryDialogMessage(for recoveries: [MeetingRecordingLockFile]) -> String {
        let sessionLines = recoverySessionLines(for: Array(recoveries.prefix(5)))
        let extraCount = max(0, recoveries.count - sessionLines.count)
        let extraLine = extraCount > 0 ? ["and \(extraCount) more"] : []
        return (sessionLines + extraLine).joined(separator: "\n")
            + "\n\nRecovery transcribes the saved audio again and marks the result as recovered."
    }

    private func recoverySessionLines(for recoveries: [MeetingRecordingLockFile]) -> [String] {
        let formatter = DateFormatter()
        formatter.locale = .autoupdatingCurrent
        formatter.dateStyle = .medium
        formatter.timeStyle = .short

        return recoveries.map { recovery in
            let stamp = formatter.string(from: recovery.startedAt)
            // Default-named meetings already bake the formatted start date
            // into displayName ("Meeting <stamp>"); avoid rendering it twice.
            let defaultName = "Meeting \(stamp)"
            return recovery.displayName == defaultName
                ? recovery.displayName
                : "\(stamp) — \(recovery.displayName)"
        }
    }

    private func confirmDiscard(_ recoveries: [MeetingRecordingLockFile]) async -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Permanently discard interrupted recordings?"
        let sessionList = recoverySessionLines(for: recoveries).joined(separator: "\n")
        alert.informativeText = "This permanently deletes recoverable audio for these recordings.\n\n" + sessionList
        alert.addButton(withTitle: "Keep Recordings")
        // Discard can delete session folders, so mark the confirmation action as destructive.
        alert.addButton(withTitle: "Discard Recordings").hasDestructiveAction = true
        return await presentAlert(alert) == .alertSecondButtonReturn
    }

    private func recoverMeetingRecordings(
        _ recoveries: [MeetingRecordingLockFile],
        recoveryService: MeetingRecordingRecoveryServicing,
        source: TelemetryMeetingRecoverySource
    ) async {
        currentActivity = BackgroundActivity(.active, "Recovering interrupted recordings.")
        let startedAt = Date()
        Telemetry.send(.meetingRecoveryStarted(
            count: recoveries.count,
            source: source,
            phases: Self.telemetryPhases(for: recoveries)
        ))
        var recovered: [(recording: MeetingRecordingLockFile, transcription: Transcription)] = []
        var failed: [(recording: MeetingRecordingLockFile, error: Error)] = []
        for recovery in recoveries {
            guard !Task.isCancelled else { break }
            do {
                let transcription = try await recoveryService.recover(recovery)
                recovered.append((recovery, transcription))
            } catch {
                guard !Task.isCancelled else { break }
                failed.append((recovery, error))
            }
        }
        settingsViewModel.refreshPendingMeetingRecoveries()
        if !recovered.isEmpty {
            Telemetry.send(
                .meetingRecoveryCompleted(
                    count: recovered.count,
                    durationSeconds: Date().timeIntervalSince(startedAt),
                    source: source,
                    phases: Self.telemetryPhases(for: recovered.map { $0.recording })
                ))
            libraryViewModel.loadTranscriptions()
            onRecoveredTranscriptionsChanged()
        }
        guard !Task.isCancelled else { return }
        if let firstFailure = failed.first {
            let failedRecordings = failed.map { $0.recording }
            Telemetry.send(
                .meetingRecoveryFailed(
                    count: failed.count,
                    source: source,
                    phases: Self.telemetryPhases(for: failedRecordings),
                    errorType: TelemetryErrorClassifier.classify(firstFailure.error),
                    errorDetail: TelemetryErrorClassifier.errorDetail(firstFailure.error)
                ))
            let failureLines = zip(recoverySessionLines(for: failedRecordings), failed).map { name, failure in
                "\(name)\n\(failure.error.localizedDescription)"
            }
            await presentMeetingRecoveryError(
                "\(recovered.count) of \(recoveries.count) recordings recovered.\n\n"
                    + failureLines.joined(separator: "\n\n"),
                title: recovered.isEmpty ? "Meeting Recovery Failed" : "Some Recordings Couldn’t Be Recovered"
            )
        }
        if !Task.isCancelled, let first = recovered.first?.transcription {
            onPresentRecoveredTranscription(first)
        }
    }

    private func discardMeetingRecoveries(
        _ recoveries: [MeetingRecordingLockFile],
        recoveryService: MeetingRecordingRecoveryServicing,
        source: TelemetryMeetingRecoverySource
    ) async {
        currentActivity = BackgroundActivity(.active, "Discarding selected recordings.")
        var lastDiscardedIndex = -1
        do {
            for (index, recovery) in recoveries.enumerated() {
                try await recoveryService.discard(recovery)
                lastDiscardedIndex = index
            }
            Telemetry.send(.meetingRecoveryDiscarded(
                count: recoveries.count,
                source: source,
                phases: Self.telemetryPhases(for: recoveries)
            ))
            settingsViewModel.refreshPendingMeetingRecoveries()
        } catch {
            let pending = Array(recoveries.dropFirst(lastDiscardedIndex + 1))
            Telemetry.send(.meetingRecoveryFailed(
                count: pending.count,
                source: source,
                phases: Self.telemetryPhases(for: pending),
                errorType: TelemetryErrorClassifier.classify(error),
                errorDetail: TelemetryErrorClassifier.errorDetail(error)
            ))
            settingsViewModel.refreshPendingMeetingRecoveries()
            await presentMeetingRecoveryError(error.localizedDescription)
        }
    }

    private func presentMeetingRecoveryError(
        _ message: String,
        title: String = "Meeting Recovery Failed",
        failureEndsWhenNonePending: Bool = true
    ) async {
        self.failureEndsWhenNonePending = failureEndsWhenNonePending
        currentActivity = BackgroundActivity(.failed, "Recovery failed. Review interrupted recordings in Settings.")
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        _ = await presentAlert(alert)
    }

    private func presentAlert(_ alert: NSAlert) async -> NSApplication.ModalResponse {
        if let alertPresenter {
            return await alertPresenter(alert)
        }
        NSApp.activate(ignoringOtherApps: true)

        if let window = [NSApp.keyWindow, NSApp.mainWindow].compactMap({ $0 }).first(where: \.isVisible) {
            return await withCheckedContinuation { continuation in
                alert.beginSheetModal(for: window) { response in
                    continuation.resume(returning: response)
                }
            }
        }

        // Launch recovery can happen before there is a window to host a sheet.
        return alert.runModal()
    }

    nonisolated static func telemetryPhases(for recoveries: [MeetingRecordingLockFile]) -> [MeetingRecordingLockState] {
        recoveries.map(\.state)
    }
}
