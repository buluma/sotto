import Foundation
import XCTest
@testable import SottoCore

final class DriveRestoreStagingTests: XCTestCase {
    private let fm = FileManager.default
    private var parent: URL!
    private var root: URL!

    override func setUpWithError() throws {
        parent = fm.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("DriveRestoreStaging-\(UUID())", isDirectory: true)
        root = parent.appendingPathComponent("recordings", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try fm.removeItem(at: parent)
    }

    func testCleanupRemovesWorkspaceOfKilledRestoreOnly() throws {
        let stale = try killedRestore(in: root)
        let meeting = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: meeting, withIntermediateDirectories: false)
        try Data([1]).write(to: meeting.appendingPathComponent("meeting-playback.m4a"))

        DriveRestoreStaging.removeStale(in: root)

        XCTAssertFalse(exists(stale))
        XCTAssertTrue(exists(meeting.appendingPathComponent("meeting-playback.m4a")))
    }

    func testCleanupKeepsWorkspaceOfRunningRestore() throws {
        let running = try DriveRestoreStaging(in: root)
        let file = running.payload.appendingPathComponent("transcript.json")
        try Data([1]).write(to: file)

        DriveRestoreStaging.removeStale(in: root)

        XCTAssertTrue(exists(file))
        running.discard()
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: root.path), [])
    }

    func testCleanupKeepsWorkspaceLockedByAnotherProcess() throws {
        let folder = try killedRestore(in: root)
        let process = Process()
        let input = Pipe()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/lockf")
        process.arguments = [
            "-k", folder.appendingPathComponent(DriveRestoreStaging.ownerFileName).path,
            "/bin/sh", "-c", "echo locked; read -r line",
        ]
        process.standardInput = input
        process.standardOutput = output
        try process.run()
        XCTAssertEqual(output.fileHandleForReading.availableData, Data("locked\n".utf8))

        DriveRestoreStaging.removeStale(in: root)
        XCTAssertTrue(exists(folder))

        try input.fileHandleForWriting.close()
        process.waitUntilExit()
        DriveRestoreStaging.removeStale(in: root)
        XCTAssertFalse(exists(folder))
    }

    func testCleanupKeepsFoldersWithOtherNames() throws {
        let id = UUID().uuidString
        for name in [
            ".drive-restore-", ".drive-restore-not-a-uuid", ".drive-restore-\(id)-copy", ".drive-restore-\(id) 2",
            ".drive-restore-\(id.lowercased())", "drive-restore-\(id)", ".meeting-import-\(id)", id,
        ] {
            let folder = root.appendingPathComponent(name, isDirectory: true)
            try fm.moveItem(at: killedRestore(in: root), to: folder)
            DriveRestoreStaging.removeStale(in: root)
            XCTAssertTrue(exists(folder), name)
            try fm.removeItem(at: folder)
        }
    }

    func testCleanupLooksOnlyAtDirectChildrenOfTheRoot() throws {
        let beside = try killedRestore(in: parent)
        let meeting = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fm.createDirectory(at: meeting, withIntermediateDirectories: false)
        let nested = try killedRestore(in: meeting)

        DriveRestoreStaging.removeStale(in: root)

        XCTAssertTrue(exists(beside))
        XCTAssertTrue(exists(nested))
    }

    func testCleanupNeverFollowsOrRemovesSymlinksAndPlainFiles() throws {
        let outside = parent.appendingPathComponent("outside", isDirectory: true)
        try fm.createDirectory(at: outside, withIntermediateDirectories: false)
        let target = try killedRestore(in: outside)
        let link = root.appendingPathComponent(target.lastPathComponent)
        try fm.createSymbolicLink(at: link, withDestinationURL: target)
        let file = root.appendingPathComponent(".drive-restore-\(UUID().uuidString)")
        try Data([1]).write(to: file)
        let linkedOwner = try killedRestore(in: root)
        let owner = linkedOwner.appendingPathComponent(DriveRestoreStaging.ownerFileName)
        try fm.removeItem(at: owner)
        try fm.createSymbolicLink(
            at: owner, withDestinationURL: target.appendingPathComponent(DriveRestoreStaging.ownerFileName))

        DriveRestoreStaging.removeStale(in: root)

        XCTAssertTrue(exists(target.appendingPathComponent(DriveRestoreStaging.ownerFileName)))
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: link.path), target.path)
        XCTAssertTrue(exists(file))
        XCTAssertTrue(exists(linkedOwner))
    }

    func testCleanupKeepsWorkspacesItCannotVerify() throws {
        let unowned = try killedRestore(in: root)
        try fm.removeItem(at: unowned.appendingPathComponent(DriveRestoreStaging.ownerFileName))
        let anotherMac = try killedRestore(in: root)
        try Data(UUID().uuidString.utf8).write(
            to: anotherMac.appendingPathComponent(DriveRestoreStaging.ownerFileName))
        let unexpected = try killedRestore(in: root)
        try Data([1]).write(to: unexpected.appendingPathComponent("my notes.txt"))

        DriveRestoreStaging.removeStale(in: root)

        XCTAssertTrue(exists(unowned))
        XCTAssertTrue(exists(anotherMac))
        XCTAssertTrue(exists(unexpected.appendingPathComponent("my notes.txt")))
    }

    func testCleanupFailureIsNotFatalAndDoesNotStopTheRest() throws {
        DriveRestoreStaging.removeStale(in: parent.appendingPathComponent("missing"))
        XCTAssertFalse(exists(parent.appendingPathComponent("missing")))

        let folders = try (0..<3).map { _ in try killedRestore(in: root) }
        let stuck = folders[1].appendingPathComponent(DriveRestoreStaging.payloadName)
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: stuck.path)
        DriveRestoreStaging.removeStale(in: root)
        XCTAssertEqual(folders.map(exists), [false, true, false])

        // The owner file survives a failed attempt, so a later launch can finish the job.
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: stuck.path)
        DriveRestoreStaging.removeStale(in: root)
        XCTAssertFalse(exists(folders[1]))
    }

    func testAudioCleanupLeavesStagedRecordingsAlone() throws {
        let staging = try DriveRestoreStaging(in: root)
        defer { staging.discard() }
        let audio = staging.payload.appendingPathComponent("meeting-playback.m4a")
        try Data([1]).write(to: audio)
        try Data("{}".utf8).write(to: MeetingRecordingMetadataStore.metadataURL(for: staging.payload))
        let repository = try TranscriptionRepository(dbQueue: DatabaseManager().dbQueue)

        let preview = try TranscriptionAssetCleanup.previewMeetingAudio(under: root.path, repository: repository)
        XCTAssertTrue(preview.meetings.isEmpty)
        XCTAssertEqual(preview.excludedAudioCount, 0)
        try TranscriptionAssetCleanup.clearManagedMeetingAudio(under: root.path, repository: repository)
        try TranscriptionAssetCleanup.removeManagedMeetingAudioFiles(under: root.path)
        XCTAssertTrue(exists(audio))
    }

    /// A workspace whose owner is gone: dropping the instance releases the lock without cleaning up,
    /// which is what the kernel does when the process is killed.
    private func killedRestore(in root: URL) throws -> URL {
        let staging = try DriveRestoreStaging(in: root)
        try Data([1]).write(to: staging.payload.appendingPathComponent("transcript.json"))
        return staging.folder
    }

    private func exists(_ url: URL) -> Bool {
        fm.fileExists(atPath: url.path)
    }
}
