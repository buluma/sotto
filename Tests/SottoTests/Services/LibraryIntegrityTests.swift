import Foundation
import XCTest
@testable import SottoCore

final class LibraryIntegrityTests: XCTestCase {
    func testMixedLibrarySeparatesRecoveryAndRetentionWithoutChangingFiles() async throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let database = root.appendingPathComponent("library.db")
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        let manager = try DatabaseManager(path: database.path)
        let repo = TranscriptionRepository(dbQueue: manager.dbQueue)
        func session(_ name: String) throws -> URL {
            let url = root.appendingPathComponent(name, isDirectory: true)
            try fm.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }
        func meeting(_ folder: URL, detached: Bool = false) -> Transcription {
            Transcription(
                fileName: "Private title", filePath: detached ? nil : folder.appendingPathComponent("meeting.m4a").path,
                meetingArtifactFolderPath: folder.path, rawTranscript: "Private transcript",
                status: .completed, sourceType: .meeting)
        }
        let retained = meeting(try session("retained"), detached: true)
        try repo.save(retained)
        try await MeetingArtifactStore().materialize(transcription: retained)
        let broken = try session("broken")
        let missing = meeting(broken)
        try repo.save(missing)
        try Data("{}".utf8).write(to: broken.appendingPathComponent("manifest.json"))
        let shared = try session("shared")
        let first = meeting(shared)
        let second = meeting(shared)
        try repo.save(first)
        try repo.save(second)
        try Data([1]).write(to: shared.appendingPathComponent("meeting.m4a"))
        try await MeetingArtifactStore().materialize(transcription: first)
        let orphan = try session("orphan")
        try await MeetingArtifactStore().materialize(transcription: meeting(orphan, detached: true))
        let raw = try session("raw-only")
        try Data([1]).write(to: raw.appendingPathComponent("microphone-raw.m4a"))
        let locked = try session("locked")
        try repo.save(meeting(locked))
        try Data("unreadable".utf8).write(to: MeetingRecordingLockFileStore.lockFileURL(for: locked))
        let active = try session("active")
        try MeetingRecordingLockFileStore().write(
            MeetingRecordingLockFile(sessionId: UUID(), startedAt: Date(), pid: getpid(), displayName: "Active",
                                     state: .recording), folderURL: active)
        let album = try session("album")
        try Data([1]).write(to: album.appendingPathComponent("song.wav"))
        try Data([1]).write(to: album.appendingPathComponent("meeting.m4a"))

        func snapshot() throws -> [String: Date] {
            let paths = try fm.subpathsOfDirectory(atPath: root.path)
            return try Dictionary(uniqueKeysWithValues: paths.map { path in
                let url = root.appendingPathComponent(path)
                return (path, try XCTUnwrap(url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate))
            })
        }
        let before = try snapshot()
        let report = try LibraryIntegrity.check(databasePath: database.path, recordingsRoot: root)
        XCTAssertEqual(try snapshot(), before)
        XCTAssertEqual(report.meetingsChecked, 5)
        XCTAssertEqual(report.detachedCount, 1)
        XCTAssertEqual(report.protectedCount, 2)
        XCTAssertEqual(report.findings.filter { $0.kind == .missingAudio }.map(\.meetingID), [missing.id])
        XCTAssertEqual(report.findings.filter { $0.kind == .brokenManifest }.map(\.meetingID), [missing.id])
        XCTAssertEqual(report.findings.filter { $0.kind == .orphanedSession }.count, 2)
        XCTAssertEqual(report.findings.filter { $0.kind == .missingManifest }.count, 1)
        XCTAssertEqual(report.findings.filter { $0.kind == .sharedAudio }.count, 2)
        XCTAssertEqual(report.findings.count, 10)
        XCTAssertEqual(Set(report.findings.filter { $0.kind == .sharedFolder }.compactMap(\.meetingID)), [first.id, second.id])
        XCTAssertEqual(report.findings.filter { $0.kind == .manifestMismatch }.map(\.meetingID), [second.id])
        XCTAssertFalse(report.findings.contains { $0.meetingID == retained.id })
        let json = String(decoding: try JSONEncoder().encode(report), as: UTF8.self)
        XCTAssertFalse(json.contains("Private"))
        XCTAssertEqual(try LibraryIntegrity.check(databasePath: database.path, recordingsRoot: root), report)
    }

    func testMissingDatabaseDoesNotCreateDirectories() {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        XCTAssertThrowsError(try LibraryIntegrity.check(
            databasePath: root.appendingPathComponent("missing.db").path, recordingsRoot: root))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.path))
    }
}
