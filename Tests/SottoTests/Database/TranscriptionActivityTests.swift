import XCTest
@testable import SottoCore

final class TranscriptionActivityTests: XCTestCase {
    func testTranscriptionActivityDeduplicatesQueueAndRestoresFailures() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("activity.db").path
        let repo = try TranscriptionRepository(dbQueue: DatabaseManager(path: path).dbQueue)
        var row = Transcription(fileName: "Private title", rawTranscript: "Current transcript",
            status: .error, sourceType: .meeting)
        row.errorMessage = "Private error"
        try repo.save(row)
        let active = try repo.transcriptionActivity(meetingQueue: [row.id], fileActive: false, fileRetryAvailable: false)
        XCTAssertEqual(active.phase, .active)
        XCTAssertFalse(active.detail.contains("Failed"))
        let restarted = try TranscriptionRepository(dbQueue: DatabaseManager(path: path).dbQueue)
        let failed = try restarted.transcriptionActivity(meetingQueue: [], fileActive: false, fileRetryAvailable: false)
        XCTAssertEqual(failed.phase, .failed)
        XCTAssertFalse(failed.detail.contains("Private"))
        XCTAssertFalse(failed.detail.contains("Current transcript"))
        try restarted.updateStatus(id: row.id, status: .completed, errorMessage: nil)
        let idle = try restarted.transcriptionActivity(meetingQueue: [], fileActive: false, fileRetryAvailable: false)
        XCTAssertEqual(idle.phase, .idle)
    }

    func testPersistedProcessingRowWithoutKnownWorkerIsNotReportedAsQueued() throws {
        let repo = try TranscriptionRepository(dbQueue: DatabaseManager().dbQueue)
        try repo.save(Transcription(fileName: "Private title", status: .processing, sourceType: .meeting))

        let activity = try repo.transcriptionActivity(meetingQueue: [], fileActive: false, fileRetryAvailable: false)

        XCTAssertEqual(activity.phase, .idle)
        XCTAssertTrue(activity.detail.contains("Marked processing · 1."))
        XCTAssertFalse(activity.detail.contains("Private"))
    }
}
