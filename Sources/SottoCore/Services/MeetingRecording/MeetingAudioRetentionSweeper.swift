import Foundation
import os

public struct MeetingAudioRetentionSweepResult: Sendable, Equatable {
    public let evaluatedCount: Int
    public let eligibleCount: Int
    public let detachedCount: Int
    public let skippedLockedCount: Int
    public let skippedUnmanagedCount: Int
    public let failedCount: Int
}

public final class MeetingAudioRetentionSweeper: @unchecked Sendable {
    private let repository: TranscriptionRepositoryProtocol
    private let fileManager: FileManager
    private let logger = Logger(
        subsystem: "com.sotto.core",
        category: "MeetingAudioRetention"
    )

    public init(
        repository: TranscriptionRepositoryProtocol,
        fileManager: FileManager = .default
    ) {
        self.repository = repository
        self.fileManager = fileManager
    }

    public func sweep(
        retention: MeetingAudioRetention,
        now: Date = Date()
    ) throws -> MeetingAudioRetentionSweepResult {
        // Only the age-based mode sweeps saved audio. `.deleteImmediately`
        // applies at capture time to new recordings and must never
        // retroactively remove previously saved audio (see
        // spec/contracts/meeting-artifacts-v1.md).
        guard retention.mode == .deleteAfterDays else {
            return MeetingAudioRetentionSweepResult(
                evaluatedCount: 0,
                eligibleCount: 0,
                detachedCount: 0,
                skippedLockedCount: 0,
                skippedUnmanagedCount: 0,
                failedCount: 0
            )
        }

        let cutoff = now.addingTimeInterval(-TimeInterval(retention.deleteAfterDays * 24 * 60 * 60))
        var events: [MeetingRetentionEvent] = []
        func record(_ outcome: MeetingRetentionEvent.Outcome, _ id: UUID? = nil, count: Int = 1) {
            events.append(MeetingRetentionEvent(
                date: now, days: retention.deleteAfterDays, meetingID: id, outcome: outcome, count: count))
        }
        defer {
            let history = (try? repository.fetchRetentionAudit()) ?? []
            MeetingRetentionEvent.record(MeetingRetentionEvent.changed(events, since: history), in: repository)
        }

        let transcriptions: [Transcription]
        do {
            transcriptions = try repository.fetchMeetingAudioRetentionCandidates(createdAtOrBefore: cutoff)
        } catch {
            record(.scanFailed)
            throw error
        }
        do {
            let retained = try repository.countRetainedMeetingAudio(after: cutoff)
            if retained > 0 { record(.retained, count: retained) }
        } catch {
            logger.warning("Could not count meetings within the retention window")
        }

        var candidates: [MeetingAudioRetentionPolicy.Candidate] = []
        var skippedLockedCount = 0

        for transcription in transcriptions {
            let hasLock = MeetingAudioFile.isFinalizationInProgress(for: transcription, fileManager: fileManager)
            if hasLock {
                skippedLockedCount += 1
                record(.locked, transcription.id)
            }
            candidates.append(MeetingAudioRetentionPolicy.Candidate(
                id: transcription.id,
                // The candidate query includes detached rows only for pending source cleanup.
                hasAudioOnDisk: true,
                isCompleted: transcription.status == .completed,
                ageReferenceDate: transcription.audioRetentionStartedAt ?? transcription.createdAt,
                hasRecoveryLock: hasLock
            ))
        }

        let eligibleIDs = Set(MeetingAudioRetentionPolicy.sweep(candidates, config: retention, now: now))
        var detachedCount = 0
        var skippedUnmanagedCount = 0
        var failedCount = 0

        for transcription in transcriptions where eligibleIDs.contains(transcription.id) {
            var removedFiles = 0
            do {
                if transcription.filePath == nil {
                    if try TranscriptionAssetCleanup.retryMeetingAudioCleanup(
                        for: transcription, repository: repository, fileManager: fileManager) {
                        detachedCount += 1
                        record(.retryRemoved, transcription.id)
                    } else {
                        skippedUnmanagedCount += 1
                        record(.unmanaged, transcription.id)
                    }
                    continue
                }
                let result = try TranscriptionAssetCleanup.detachOwnedMeetingAudio(
                    for: transcription,
                    repository: repository,
                    fileManager: fileManager
                ) { _ in removedFiles += 1 }
                if result.detached {
                    record(removedFiles == 0 ? .missing : .removed, transcription.id, count: removedFiles)
                    detachedCount += 1
                } else {
                    skippedUnmanagedCount += 1
                    record(.unmanaged, transcription.id)
                }
            } catch {
                failedCount += 1
                if let path = transcription.filePath {
                    let partial = removedFiles > 0 || !fileManager.fileExists(atPath: path)
                    record(partial ? .partial : .failed, transcription.id, count: removedFiles)
                } else {
                    record(.retryFailed, transcription.id)
                }
                logger.warning(
                    "meeting_audio_retention_detach_failed id=\(transcription.id.uuidString, privacy: .public) error=\(error.localizedDescription, privacy: .private)"
                )
            }
        }

        return MeetingAudioRetentionSweepResult(
            evaluatedCount: transcriptions.count,
            eligibleCount: eligibleIDs.count,
            detachedCount: detachedCount,
            skippedLockedCount: skippedLockedCount,
            skippedUnmanagedCount: skippedUnmanagedCount,
            failedCount: failedCount
        )
    }
}
