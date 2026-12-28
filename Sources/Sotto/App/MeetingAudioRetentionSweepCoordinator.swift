import Foundation
import SottoCore
import OSLog

@MainActor
final class MeetingAudioRetentionSweepCoordinator {
    private let defaults: UserDefaults
    private let now: @Sendable () -> Date
    private let minimumSweepInterval: TimeInterval
    private let logger = Logger(
        subsystem: "com.sotto.app",
        category: "MeetingAudioRetention"
    )

    private var runningGeneration: UUID?
    private var lastOutcome: BackgroundActivity?

    func activity(for retention: MeetingAudioRetention) -> BackgroundActivity {
        switch retention.mode {
        case .keepForever: return BackgroundActivity(.off, "Meeting audio is kept indefinitely.")
        case .deleteImmediately: return BackgroundActivity(.idle, "Audio is removed after transcription.")
        case .deleteAfterDays: break
        }
        if runningGeneration == sweepGeneration {
            if lastOutcome?.phase == .failed {
                return BackgroundActivity(.retrying, "Retrying expired audio cleanup.")
            }
            return BackgroundActivity(.active, "Checking expired meeting audio.")
        }
        if launchRecoveryTask != nil {
            return BackgroundActivity(.blocked, "Waiting for the launch recovery check.")
        }
        let isDue = shouldRunSweep(now: now())
        // A failed sweep is also due; keep its failure visible until the retry.
        if let lastOutcome, lastOutcome.phase == .failed || !isDue { return lastOutcome }
        if isDue {
            return BackgroundActivity(.queued, "Due at the next retention check.")
        }
        return BackgroundActivity(.idle, "No scheduled check due.")
    }

    private func beginSweep(generation: UUID) -> Bool {
        guard generation == sweepGeneration, !Task.isCancelled else { return false }
        runningGeneration = generation
        return true
    }

    private(set) var sweepTask: Task<Void, Never>?
    private var launchRecoveryTask: Task<Void, Never>?
    private var sweepGeneration = UUID()

    init(
        defaults: UserDefaults = .standard,
        now: @escaping @Sendable () -> Date = { Date() },
        minimumSweepInterval: TimeInterval = 24 * 60 * 60
    ) {
        self.defaults = defaults
        self.now = now
        self.minimumSweepInterval = minimumSweepInterval
    }

    deinit {
        sweepTask?.cancel()
    }

    func scheduleLaunchSweep(
        environment env: AppEnvironment,
        after recoveryTask: Task<Void, Never>?
    ) {
        scheduleLaunchSweep(
            repository: env.transcriptionRepo,
            retention: env.runtimePreferences.meetingAudioRetention,
            after: recoveryTask
        )
    }

    func scheduleForegroundSweepIfDue(environment env: AppEnvironment) {
        scheduleForegroundSweepIfDue(
            repository: env.transcriptionRepo,
            retention: env.runtimePreferences.meetingAudioRetention
        )
    }

    func schedulePreferenceChangeSweep(environment env: AppEnvironment) {
        schedulePreferenceChangeSweep(
            repository: env.transcriptionRepo,
            retention: env.runtimePreferences.meetingAudioRetention
        )
    }

    func scheduleLaunchSweep(
        repository: TranscriptionRepositoryProtocol,
        retention: MeetingAudioRetention,
        after recoveryTask: Task<Void, Never>?
    ) {
        launchRecoveryTask = recoveryTask
        scheduleSweep(repository: repository, retention: retention, force: false, after: recoveryTask)
    }

    func scheduleForegroundSweepIfDue(
        repository: TranscriptionRepositoryProtocol,
        retention: MeetingAudioRetention
    ) {
        scheduleSweep(repository: repository, retention: retention, force: false, after: launchRecoveryTask)
    }

    func schedulePreferenceChangeSweep(
        repository: TranscriptionRepositoryProtocol,
        retention: MeetingAudioRetention
    ) {
        scheduleSweep(repository: repository, retention: retention, force: true, after: launchRecoveryTask)
    }

    private func scheduleSweep(
        repository: TranscriptionRepositoryProtocol,
        retention: MeetingAudioRetention,
        force: Bool,
        after recoveryTask: Task<Void, Never>? = nil
    ) {
        guard retention.automaticallyDeletesAudio else {
            if force {
                sweepGeneration = UUID()
                sweepTask?.cancel()
                sweepTask = nil
                lastOutcome = nil
            }
            return
        }
        guard force || recoveryTask != nil || shouldRunSweep(now: now()) else { return }

        sweepTask?.cancel()
        let generation = UUID()
        sweepGeneration = generation
        let nowProvider = now
        sweepTask = Task.detached(priority: .utility) { [weak self, repository, retention, nowProvider, recoveryTask] in
            if let recoveryTask {
                await recoveryTask.value
                await self?.clearLaunchRecoveryTask(generation: generation)
            }
            guard !Task.isCancelled else { return }

            let sweepNow = nowProvider()
            if !force {
                guard await self?.shouldRunSweep(now: sweepNow) == true else { return }
            }
            guard !Task.isCancelled else { return }

            guard await self?.beginSweep(generation: generation) == true else { return }
            do {
                let result = try MeetingAudioRetentionSweeper(repository: repository)
                    .sweep(retention: retention, now: sweepNow)
                await self?.finishSweep(result, at: sweepNow, generation: generation)
            } catch {
                await self?.failSweep(error, generation: generation)
            }
        }
    }

    private func shouldRunSweep(now: Date) -> Bool {
        guard let lastSweepAt = defaults.object(
            forKey: UserDefaultsAppRuntimePreferences.lastMeetingAudioRetentionSweepAtKey
        ) as? Date else {
            return true
        }
        return now.timeIntervalSince(lastSweepAt) >= minimumSweepInterval
    }

    private func finishSweep(_ result: MeetingAudioRetentionSweepResult, at date: Date, generation: UUID) {
        if runningGeneration == generation { runningGeneration = nil }
        logSweepResult(result)
        // Synchronous cleanup may finish after cancellation or a replacement sweep.
        guard generation == sweepGeneration, !Task.isCancelled else { return }
        if result.failedCount == 0 {
            if result.skippedLockedCount > 0 {
                lastOutcome = BackgroundActivity(.blocked, "Last check skipped locked sessions · \(result.skippedLockedCount).")
            } else {
                let noun = result.detachedCount == 1 ? "meeting" : "meetings"
                lastOutcome = BackgroundActivity(.idle, "Last check removed audio from \(result.detachedCount) \(noun).")
            }
            defaults.set(date, forKey: UserDefaultsAppRuntimePreferences.lastMeetingAudioRetentionSweepAtKey)
        } else {
            markSweepDue()
        }
    }

    private func failSweep(_ error: Error, generation: UUID) {
        if runningGeneration == generation { runningGeneration = nil }
        logSweepFailure(error)
        guard generation == sweepGeneration, !Task.isCancelled else { return }
        markSweepDue()
    }

    private func markSweepDue() {
        lastOutcome = BackgroundActivity(.failed, "Cleanup failed. Sotto will retry on the next launch or activation.")
        defaults.removeObject(forKey: UserDefaultsAppRuntimePreferences.lastMeetingAudioRetentionSweepAtKey)
    }

    private func clearLaunchRecoveryTask(generation: UUID) {
        guard generation == sweepGeneration, !Task.isCancelled else { return }
        launchRecoveryTask = nil
    }

    private func logSweepResult(_ result: MeetingAudioRetentionSweepResult) {
        // .notice persists to the unified log store (.info is memory-only);
        // sweeps delete user audio, so they must be reconstructable later.
        logger.notice(
            "meeting_audio_retention_sweep_completed evaluated=\(result.evaluatedCount, privacy: .public) eligible=\(result.eligibleCount, privacy: .public) detached=\(result.detachedCount, privacy: .public) locked=\(result.skippedLockedCount, privacy: .public) unmanaged=\(result.skippedUnmanagedCount, privacy: .public) failed=\(result.failedCount, privacy: .public)"
        )
    }

    private func logSweepFailure(_ error: Error) {
        logger.warning(
            "meeting_audio_retention_sweep_failed error=\(error.localizedDescription, privacy: .private)"
        )
    }
}
