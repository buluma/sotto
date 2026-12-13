import Foundation
import XCTest

@testable import SottoCore

final class MeetingAudioRetentionSweeperTests: XCTestCase {
    private var repo: TranscriptionRepository!
    private var rootURL: URL!
    private let now = Date(timeIntervalSinceReferenceDate: 1_000_000)

    override func setUp() async throws {
        let manager = try DatabaseManager()
        repo = TranscriptionRepository(dbQueue: manager.dbQueue)
        rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("meeting-retention-sweeper-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let rootURL {
            try? FileManager.default.removeItem(at: rootURL)
        }
        rootURL = nil
        repo = nil
    }

    func testAuditPersistsMixedDecisionsWithoutMeetingContent() throws {
        let path = rootURL.appendingPathComponent("audit.db").path
        repo = try TranscriptionRepository(dbQueue: DatabaseManager(path: path).dbQueue)
        let expired = try makeMeeting(ageDays: 31)
        let locked = try makeMeeting(ageDays: 32, lockState: .recording)
        var fresh = try makeMeeting(ageDays: 90).transcription
        fresh.audioRetentionStartedAt = now
        var row = expired.transcription
        row.rawTranscript = "private words"
        for item in [row, locked.transcription, fresh] { try repo.save(item) }

        _ = try MeetingAudioRetentionSweeper(repository: repo).sweep(retention: .deleteAfterDays(30), now: now)
        repo = try TranscriptionRepository(dbQueue: DatabaseManager(path: path).dbQueue)
        let entries = try repo.fetchRetentionAudit()
        XCTAssertEqual(entries.count, 3)
        XCTAssertEqual(entries.first { $0.meetingID == row.id }?.outcome, .removed)
        XCTAssertEqual(entries.first { $0.meetingID == locked.transcription.id }?.outcome, .locked)
        XCTAssertEqual(entries.first { $0.outcome == .retained }?.count, 1)
        XCTAssertTrue(entries.allSatisfy { $0.days == 30 && $0.date == now })
        let data = String(decoding: try JSONEncoder().encode(entries), as: UTF8.self)
        XCTAssertFalse(data.contains("private words"))
        XCTAssertFalse(data.contains("meeting-playback"))
    }

    func testRepeatedSweepsRecordOnlyChangedDecisions() throws {
        let locked = try makeMeeting(ageDays: 32, lockState: .recording)
        var fresh = try makeMeeting(ageDays: 90).transcription
        fresh.audioRetentionStartedAt = now
        for item in [locked.transcription, fresh] { try repo.save(item) }
        let sweeper = MeetingAudioRetentionSweeper(repository: repo)

        // A failed sweep reruns on every foreground activation; unchanged
        // decisions must not evict older history.
        for _ in 0..<3 { _ = try sweeper.sweep(retention: .deleteAfterDays(30), now: now) }
        XCTAssertEqual(Set(try repo.fetchRetentionAudit().map(\.outcome)), [.locked, .retained])
        XCTAssertEqual(try repo.fetchRetentionAudit().count, 2)

        try FileManager.default.removeItem(at: MeetingRecordingLockFileStore.lockFileURL(for: locked.folderURL))
        _ = try sweeper.sweep(retention: .deleteAfterDays(30), now: now)
        let latest = try XCTUnwrap(repo.fetchRetentionAudit().first)
        XCTAssertEqual(latest.meetingID, locked.transcription.id)
        XCTAssertEqual(latest.outcome, .removed)
        XCTAssertEqual(try repo.fetchRetentionAudit().count, 3)
    }

    func testFailedRemovalKeepsPlaybackAndManualCleanupRecordsFileCount() throws {
        let meeting = try makeMeeting(ageDays: 31)
        try repo.save(meeting.transcription)
        let failing = MeetingAudioRetentionSweeper(repository: repo, fileManager: RetentionRemovalFailure())
        XCTAssertEqual(try failing.sweep(retention: .deleteAfterDays(30), now: now).failedCount, 1)
        XCTAssertEqual(try repo.fetchRetentionAudit().first?.outcome, .failed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: meeting.audioURL.path))

        try TranscriptionAssetCleanup.clearManagedMeetingAudio(under: rootURL.path, repository: repo)
        let event = try XCTUnwrap(repo.fetchRetentionAudit().first)
        XCTAssertEqual(event.outcome, .manualRemoved)
        XCTAssertNil(event.days)
        XCTAssertEqual(event.count, 1)
    }

    func testAlreadyMissingAudioIsDetachedWithoutClaimingRemoval() throws {
        let meeting = try makeMeeting(ageDays: 31)
        try repo.save(meeting.transcription)
        try FileManager.default.removeItem(at: meeting.audioURL)
        _ = try MeetingAudioRetentionSweeper(repository: repo).sweep(retention: .deleteAfterDays(30), now: now)
        XCTAssertEqual(try repo.fetchRetentionAudit().first?.outcome, .missing)
        XCTAssertNil(try XCTUnwrap(repo.fetch(id: meeting.transcription.id)).filePath)
    }

    func testAuditPrunesOldestEntries() throws {
        for index in 0...MeetingRetentionEvent.limit {
            try repo.recordRetentionAudit([MeetingRetentionEvent(
                date: now.addingTimeInterval(Double(index)), days: 30, outcome: .failed)])
        }
        let entries = try repo.fetchRetentionAudit()
        XCTAssertEqual(entries.count, MeetingRetentionEvent.limit)
        XCTAssertEqual(entries.last?.date, now.addingTimeInterval(1))
    }

    func testPartialRemovalRetriesAfterRestartAndRespectsLocks() throws {
        let databasePath = rootURL.appendingPathComponent("retention.db").path
        repo = try TranscriptionRepository(dbQueue: DatabaseManager(path: databasePath).dbQueue)
        let meeting = try makeMeeting(ageDays: 31)
        try repo.save(meeting.transcription)
        try FileManager.default.removeItem(at: meeting.audioURL)
        let raw = meeting.folderURL.appendingPathComponent("microphone-raw.m4a")
        try Data([1]).write(to: raw)
        let failing = MeetingAudioRetentionSweeper(repository: repo, fileManager: RetentionRemovalFailure())
        XCTAssertEqual(try failing.sweep(retention: .deleteAfterDays(30), now: now).failedCount, 1)
        XCTAssertNil(try XCTUnwrap(repo.fetch(id: meeting.transcription.id)).filePath)

        repo = try TranscriptionRepository(dbQueue: DatabaseManager(path: databasePath).dbQueue)
        let restarted = MeetingAudioRetentionSweeper(repository: repo)
        let lock = MeetingRecordingLockFileStore.lockFileURL(for: meeting.folderURL)
        try Data().write(to: lock)
        XCTAssertEqual(try restarted.sweep(retention: .deleteAfterDays(30), now: now).skippedLockedCount, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: raw.path))
        try FileManager.default.removeItem(at: lock)
        let stillFailing = MeetingAudioRetentionSweeper(repository: repo, fileManager: RetentionRemovalFailure())
        XCTAssertEqual(try stillFailing.sweep(retention: .deleteAfterDays(30), now: now).failedCount, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: raw.path))
        XCTAssertEqual(try restarted.sweep(retention: .deleteAfterDays(30), now: now).detachedCount, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: raw.path))
        XCTAssertNil(try XCTUnwrap(repo.fetch(id: meeting.transcription.id)).filePath)
        XCTAssertEqual(try restarted.sweep(retention: .deleteAfterDays(30), now: now).eligibleCount, 0)
        XCTAssertEqual(try repo.fetchRetentionAudit().map(\.outcome), [.retryRemoved, .retryFailed, .locked, .partial])
    }

    func testPendingRetrySkipsUnreachableFolderWithoutFailingAndResumesLater() throws {
        let meeting = try makeMeeting(ageDays: 31)
        try repo.save(meeting.transcription)
        try FileManager.default.removeItem(at: meeting.audioURL)
        let raw = meeting.folderURL.appendingPathComponent("microphone-raw.m4a")
        try Data([1]).write(to: raw)
        let failing = MeetingAudioRetentionSweeper(repository: repo, fileManager: RetentionRemovalFailure())
        XCTAssertEqual(try failing.sweep(retention: .deleteAfterDays(30), now: now).failedCount, 1)

        // An unmounted or moved folder cannot be proven to be a meeting folder.
        // The retry must skip it instead of failing every sweep.
        let parked = rootURL.appendingPathComponent("parked", isDirectory: true)
        try FileManager.default.moveItem(at: meeting.folderURL, to: parked)
        let sweeper = MeetingAudioRetentionSweeper(repository: repo)
        let unreachable = try sweeper.sweep(retention: .deleteAfterDays(30), now: now)
        XCTAssertEqual(unreachable.failedCount, 0)
        XCTAssertEqual(unreachable.skippedUnmanagedCount, 1)
        XCTAssertEqual(unreachable.detachedCount, 0)
        _ = try sweeper.sweep(retention: .deleteAfterDays(30), now: now)
        let skips = try repo.fetchRetentionAudit().filter { $0.meetingID == meeting.transcription.id && $0.outcome == .unmanaged }
        XCTAssertEqual(skips.count, 1, "Repeated skips of the same retry must not flood history")

        try FileManager.default.moveItem(at: parked, to: meeting.folderURL)
        XCTAssertEqual(try sweeper.sweep(retention: .deleteAfterDays(30), now: now).detachedCount, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: raw.path))
        XCTAssertEqual(try sweeper.sweep(retention: .deleteAfterDays(30), now: now).eligibleCount, 0)
    }

    func testHistoricalImportKeepsFreshAudioAndExpiredImportUsesManagedClock() throws {
        let fresh = try makeMeeting(ageDays: 3650)
        var freshRow = fresh.transcription
        freshRow.audioRetentionStartedAt = now
        try repo.save(freshRow)
        let expired = try makeMeeting(ageDays: 0)
        var expiredRow = expired.transcription
        expiredRow.audioRetentionStartedAt = now.addingTimeInterval(-31 * 86_400)
        try repo.save(expiredRow)

        let result = try MeetingAudioRetentionSweeper(repository: repo)
            .sweep(retention: .deleteAfterDays(30), now: now)

        XCTAssertEqual(result.evaluatedCount, 1)
        XCTAssertEqual(result.detachedCount, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.audioURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: expired.audioURL.path))
        XCTAssertEqual(try repo.fetch(id: freshRow.id)?.filePath, fresh.audioURL.path)
        XCTAssertNil(try repo.fetch(id: expiredRow.id)?.filePath)
    }

    func testSweepDetachesEligibleMeetingAudioAndKeepsTranscriptRow() throws {
        let eligible = try makeMeeting(ageDays: 31, recoveredFromCrash: true)
        let lockedRecording = try makeMeeting(ageDays: 31, lockState: .recording)
        let lockedAwaiting = try makeMeeting(ageDays: 31, lockState: .awaitingTranscription)
        try repo.save(eligible.transcription)
        try repo.save(lockedRecording.transcription)
        try repo.save(lockedAwaiting.transcription)

        let result = try MeetingAudioRetentionSweeper(repository: repo)
            .sweep(retention: .deleteAfterDays(30), now: now)

        XCTAssertEqual(result.evaluatedCount, 3)
        XCTAssertEqual(result.eligibleCount, 1)
        XCTAssertEqual(result.detachedCount, 1)
        XCTAssertEqual(result.skippedLockedCount, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: eligible.folderURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: eligible.audioURL.path))
        XCTAssertTrue(FileManager.default.fileExists(
            atPath: MeetingRecordingMetadataStore.metadataURL(for: eligible.folderURL).path
        ))
        let retainedOut = try XCTUnwrap(repo.fetch(id: eligible.transcription.id))
        XCTAssertNil(retainedOut.filePath)
        XCTAssertEqual(retainedOut.meetingArtifactFolderPath, eligible.folderURL.standardizedFileURL.path)
        XCTAssertNotNil(try repo.fetch(id: eligible.transcription.id))
        XCTAssertTrue(FileManager.default.fileExists(atPath: lockedRecording.folderURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: lockedAwaiting.folderURL.path))
        XCTAssertEqual(try repo.fetch(id: lockedRecording.transcription.id)?.filePath, lockedRecording.audioURL.path)
        XCTAssertEqual(try repo.fetch(id: lockedAwaiting.transcription.id)?.filePath, lockedAwaiting.audioURL.path)
    }

    func testSweepWithDeleteImmediatelyLeavesSavedAudioUntouched() throws {
        // `.deleteImmediately` is enforced at capture time; the sweeper must
        // not use it to retroactively destroy previously saved audio.
        let old = try makeMeeting(ageDays: 90)
        let recent = try makeMeeting(ageDays: 0)
        try repo.save(old.transcription)
        try repo.save(recent.transcription)

        let result = try MeetingAudioRetentionSweeper(repository: repo)
            .sweep(retention: .deleteImmediately, now: now)

        XCTAssertEqual(result.evaluatedCount, 0)
        XCTAssertEqual(result.eligibleCount, 0)
        XCTAssertEqual(result.detachedCount, 0)
        for meeting in [old, recent] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: meeting.audioURL.path))
            XCTAssertEqual(try repo.fetch(id: meeting.transcription.id)?.filePath, meeting.audioURL.path)
        }
    }

    func testSweepSkipsUnmanagedMeetingAudioPath() throws {
        let externalPath = FileManager.default.temporaryDirectory
            .appendingPathComponent("external-meeting-\(UUID().uuidString).m4a")
            .path
        let external = Transcription(
            createdAt: now.addingTimeInterval(-31 * 24 * 60 * 60),
            fileName: "external",
            filePath: externalPath,
            status: .completed,
            sourceType: .meeting,
            updatedAt: now.addingTimeInterval(-31 * 24 * 60 * 60)
        )
        try repo.save(external)

        let result = try MeetingAudioRetentionSweeper(repository: repo)
            .sweep(retention: .deleteAfterDays(30), now: now)

        XCTAssertEqual(result.eligibleCount, 1)
        XCTAssertEqual(result.detachedCount, 0)
        XCTAssertEqual(result.skippedUnmanagedCount, 1)
        XCTAssertEqual(try repo.fetch(id: external.id)?.filePath, externalPath)
        XCTAssertEqual(try repo.fetchRetentionAudit().first?.outcome, .unmanaged)
    }

    func testSweepSkipsAnyRecordingLockFileEvenWhenUnreadable() throws {
        let zeroByte = try makeMeeting(ageDays: 31, rawLockData: Data())
        let corrupt = try makeMeeting(ageDays: 31, rawLockData: Data("{not-json".utf8))
        let futureSchema = try makeMeeting(ageDays: 31, rawLockData: Data("""
        {
          "schemaVersion": 999,
          "sessionId": "\(UUID().uuidString)",
          "startedAt": "2026-06-19T12:00:00Z",
          "pid": -1,
          "displayName": "Future Session",
          "state": "awaitingTranscription"
        }
        """.utf8))
        let eligible = try makeMeeting(ageDays: 31)
        for meeting in [zeroByte, corrupt, futureSchema, eligible] {
            try repo.save(meeting.transcription)
        }

        let result = try MeetingAudioRetentionSweeper(repository: repo)
            .sweep(retention: .deleteAfterDays(30), now: now)

        XCTAssertEqual(result.evaluatedCount, 4)
        XCTAssertEqual(result.skippedLockedCount, 3)
        XCTAssertEqual(result.eligibleCount, 1)
        XCTAssertEqual(result.detachedCount, 1)
        for locked in [zeroByte, corrupt, futureSchema] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: locked.folderURL.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: locked.audioURL.path))
            XCTAssertEqual(try repo.fetch(id: locked.transcription.id)?.filePath, locked.audioURL.path)
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: eligible.folderURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: eligible.audioURL.path))
        XCTAssertNil(try repo.fetch(id: eligible.transcription.id)?.filePath)
    }

    private func makeMeeting(
        ageDays: Int,
        recoveredFromCrash: Bool = false,
        lockState: MeetingRecordingLockState? = nil,
        rawLockData: Data? = nil
    ) throws -> (transcription: Transcription, folderURL: URL, audioURL: URL) {
        let folderURL = rootURL.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        let audioURL = folderURL.appendingPathComponent("meeting-playback.m4a")
        XCTAssertTrue(FileManager.default.createFile(atPath: audioURL.path, contents: Data("audio".utf8)))
        XCTAssertTrue(FileManager.default.createFile(
            atPath: MeetingRecordingMetadataStore.metadataURL(for: folderURL).path,
            contents: Data("{}".utf8)
        ))

        if let lockState {
            try MeetingRecordingLockFileStore().write(
                MeetingRecordingLockFile(
                    sessionId: UUID(),
                    startedAt: now.addingTimeInterval(-TimeInterval(ageDays * 24 * 60 * 60)),
                    pid: -1,
                    displayName: "Locked",
                    state: lockState
                ),
                folderURL: folderURL
            )
        }
        if let rawLockData {
            try rawLockData.write(to: MeetingRecordingLockFileStore.lockFileURL(for: folderURL))
        }

        return (
            Transcription(
                createdAt: now.addingTimeInterval(-TimeInterval(ageDays * 24 * 60 * 60)),
                fileName: "Meeting",
                filePath: audioURL.path,
                rawTranscript: "",
                status: .completed,
                sourceType: .meeting,
                recoveredFromCrash: recoveredFromCrash,
                updatedAt: now.addingTimeInterval(-TimeInterval(ageDays * 24 * 60 * 60))
            ),
            folderURL,
            audioURL
        )
    }
}

private final class RetentionRemovalFailure: FileManager, @unchecked Sendable {
    override func removeItem(at url: URL) throws {
        throw CocoaError(.fileWriteNoPermission)
    }
}
