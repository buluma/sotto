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

    func testLockedFolderSharedByMeetingsReportsNothing() throws {
        let library = try makeLibrary()
        let locked = try library.session("locked")
        let other = try library.session("other")
        try Data("lock".utf8).write(to: MeetingRecordingLockFileStore.lockFileURL(for: locked))
        try library.addMeeting(folder: locked, audio: locked.appendingPathComponent("meeting.m4a"))
        try library.addMeeting(folder: locked, audio: locked.appendingPathComponent("meeting.m4a"))
        try library.addMeeting(folder: locked, audio: other.appendingPathComponent("meeting.m4a"))

        let report = try library.check()

        XCTAssertEqual(report.findings, [])
        XCTAssertEqual(report.protectedCount, 1)
    }

    func testUnlockedMeetingStillReportsAudioItSharesWithLockedSession() throws {
        let library = try makeLibrary()
        let locked = try library.session("locked")
        let open = try library.session("open")
        let audio = locked.appendingPathComponent("meeting.m4a")
        try Data([1]).write(to: audio)
        try Data("lock".utf8).write(to: MeetingRecordingLockFileStore.lockFileURL(for: locked))
        try library.addMeeting(folder: locked, audio: audio)
        let unlocked = try library.addMeeting(folder: open, audio: audio)

        let report = try library.check()

        XCTAssertEqual(report.findings.map(\.kind), [.sharedAudio, .audioOutsideFolder, .missingManifest])
        XCTAssertEqual(Set(report.findings.map(\.meetingID)), [unlocked])
        XCTAssertEqual(report.protectedCount, 1)
    }

    func testSymlinkedAudioIsMissingOnlyWhenItsTargetIsMissing() throws {
        let library = try makeLibrary()
        let target = library.base.appendingPathComponent("target.m4a")
        try Data([1]).write(to: target)
        let linked = try library.session("linked").appendingPathComponent("meeting.m4a")
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: target)
        let dangling = try library.session("dangling").appendingPathComponent("meeting.m4a")
        try FileManager.default.createSymbolicLink(
            at: dangling, withDestinationURL: library.base.appendingPathComponent("gone.m4a"))
        try library.addMeeting(folder: linked.deletingLastPathComponent(), audio: linked)
        let missing = try library.addMeeting(folder: dangling.deletingLastPathComponent(), audio: dangling)

        let report = try library.check()

        XCTAssertEqual(report.findings.filter { $0.kind == .missingAudio }.map(\.meetingID), [missing])
    }

    func testRecordingsRootThatIsAFileIsReportedAsUnreadable() throws {
        let library = try makeLibrary()
        try FileManager.default.removeItem(at: library.root)
        try Data([1]).write(to: library.root)

        try assertOnlyUnreadableRoot(library)
    }

    func testRecordingsRootWithoutReadPermissionIsReportedAsUnreadable() throws {
        let library = try makeLibrary()
        let path = library.root.path
        // Runs before makeLibrary's removal, which needs the permission back.
        addTeardownBlock {
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
        }
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: path)

        try assertOnlyUnreadableRoot(library)
    }

    private func assertOnlyUnreadableRoot(
        _ library: TestLibrary, file: StaticString = #filePath, line: UInt = #line
    ) throws {
        let report = try library.check()
        XCTAssertEqual(report.findings.map(\.kind), [.unreadable], file: file, line: line)
        XCTAssertEqual(
            report.findings.map(\.path), [library.root.standardizedFileURL.resolvingSymlinksInPath().path],
            file: file, line: line)
        XCTAssertEqual(report.findings.compactMap(\.meetingID), [], file: file, line: line)
    }

    /// The database sits beside the recordings root so a test can make the root unreadable.
    private struct TestLibrary {
        let base: URL
        let repo: TranscriptionRepository
        var database: URL { base.appendingPathComponent("library.db") }
        var root: URL { base.appendingPathComponent("recordings", isDirectory: true) }

        func session(_ name: String) throws -> URL {
            let url = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }

        @discardableResult
        func addMeeting(folder: URL, audio: URL) throws -> UUID {
            let meeting = Transcription(
                fileName: "Meeting", filePath: audio.path, meetingArtifactFolderPath: folder.path,
                status: .completed, sourceType: .meeting)
            try repo.save(meeting)
            return meeting.id
        }

        func check() throws -> LibraryIntegrity.Report {
            try LibraryIntegrity.check(databasePath: database.path, recordingsRoot: root)
        }
    }

    private func makeLibrary() throws -> TestLibrary {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        addTeardownBlock { try FileManager.default.removeItem(at: base) }
        try FileManager.default.createDirectory(
            at: base.appendingPathComponent("recordings"), withIntermediateDirectories: true)
        let manager = try DatabaseManager(path: base.appendingPathComponent("library.db").path)
        return TestLibrary(base: base, repo: TranscriptionRepository(dbQueue: manager.dbQueue))
    }
}
