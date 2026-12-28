import CryptoKit
import Foundation
import Security
import XCTest
@testable import SottoCore
@testable import SottoViewModels

final class GoogleDriveBackupTests: XCTestCase {
    func testDevGoogleDriveCredentialsUseAnIsolatedKeychainService() {
        XCTAssertEqual(
            GoogleDriveAccount.keychainService(bundleIdentifier: "com.sotto.dev"), "com.sotto.dev.google-drive")
        XCTAssertEqual(
            GoogleDriveAccount.keychainService(bundleIdentifier: "com.sotto.nightly"), "com.sotto.google-drive")
    }

    private var testIdentity: GoogleDriveIdentity {
        GoogleDriveIdentity(permissionID: "owner", email: "owner@example.test")
    }
    func testActivityReadsArePrivateAndDoNotAdvanceQueueAcrossRestart() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("queue.json")
        let transport = DriveStubTransport()
        let account = try connectedAccount(transport: transport)
        let queue = GoogleDriveAutomaticBackup(queueURL: url, account: account)
        let now = Date()
        try await queue.enable(identity: testIdentity, destination: .init(id: "root", name: "Private"), now: now)
        try await queue.discover([.init(id: UUID(), title: "Secret title", revision: "1", changedAt: now)])
        let pending = await queue.activity()
        XCTAssertEqual(pending.phase, .queued)
        let attempted = try await queue.uploadNext(now: now) { _ in
            let active = await queue.activity()
            XCTAssertEqual(active.phase, .active)
            XCTAssertFalse(active.detail.contains("pending"))
            throw URLError(.notConnectedToInternet)
        }
        XCTAssertTrue(attempted)
        let before = try Data(contentsOf: url)
        let reopened = GoogleDriveAutomaticBackup(queueURL: url, account: account)
        for _ in 0..<3 {
            let activity = await reopened.activity()
            XCTAssertEqual(activity.phase, .retrying)
            XCTAssertFalse(activity.detail.contains("Secret"))
            XCTAssertFalse(activity.detail.contains("Private"))
            XCTAssertFalse(activity.detail.contains("@"))
        }
        XCTAssertEqual(try Data(contentsOf: url), before)
        let requests = await transport.requestCount
        XCTAssertEqual(requests, 0)
        try await reopened.setPaused(true)
        let paused = await reopened.activity()
        XCTAssertEqual(paused.phase, .paused)
        try await reopened.disable()
        let disabled = await reopened.activity()
        XCTAssertEqual(disabled.phase, .off)
    }

    func testActivityDoesNotRepairCorruptQueue() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("queue.json")
        let bytes = Data("private invalid contents".utf8)
        try bytes.write(to: url)
        let activity = await GoogleDriveAutomaticBackup(queueURL: url).activity()
        XCTAssertEqual(activity.phase, .failed)
        XCTAssertFalse(activity.detail.contains("private"))
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }

    func testQueueSurvivesRestartAndCoalescesChangesWhilePaused() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("queue.json")
        let queue = GoogleDriveAutomaticBackup(queueURL: url)
        let identity = GoogleDriveIdentity(permissionID: "owner", email: "owner@example.test")
        let destination = GoogleDriveFolder(id: "folder", name: "Meetings")
        let start = Date(timeIntervalSince1970: 100)
        let id = UUID()
        let oldID = UUID()
        try await queue.enable(identity: identity, destination: destination, now: start)
        try await queue.setPaused(true)
        try await queue.discover([
            .init(id: oldID, title: "Old", revision: "one", changedAt: start.addingTimeInterval(-1)),
            .init(id: id, title: "Meeting", revision: "one", changedAt: start),
        ])

        let reopened = GoogleDriveAutomaticBackup(queueURL: url)
        try await reopened.discover([
            .init(id: id, title: "Renamed", revision: "two", changedAt: start.addingTimeInterval(1))
        ])
        let state = try await reopened.status()
        XCTAssertEqual(state.configuration?.identity, identity)
        XCTAssertEqual(state.configuration?.destination, destination)
        XCTAssertEqual(state.configuration?.paused, true)
        XCTAssertEqual(state.entries.map(\.id), [id])
        XCTAssertEqual(state.entries.first?.candidate.revision, "two")
        XCTAssertEqual(state.entries.first?.candidate.title, "Renamed")
        XCTAssertEqual(state.entries.first?.phase, .pending)
    }

    func testIdlePollSkipsScansButReconcilesManifestOnlyChangesAndRestart() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try TranscriptionRepository(dbQueue: DatabaseManager().dbQueue)
        let row = meeting(folder: root)
        try repository.save(row)
        let url = root.appendingPathComponent("queue.json")
        let queue = GoogleDriveAutomaticBackup(queueURL: url)
        let start = Date()
        try await queue.enable(identity: testIdentity, destination: .init(id: "folder", name: "Meetings"),
                               now: start.addingTimeInterval(-60))
        let initial = try await queue.poll(repository: repository, now: start)
        XCTAssertTrue(initial.scanned)
        let original = try await queue.status().entries.first?.candidate.revision
        let marker = Date(timeIntervalSince1970: 100)
        try FileManager.default.setAttributes([.modificationDate: marker], ofItemAtPath: url.path)
        var scans = 0
        for tick in 1...4 {
            let result = try await queue.poll(repository: repository, now: start.addingTimeInterval(Double(tick * 15)))
            if result.scanned { scans += 1 }
            XCTAssertTrue(result.hasWork, "Pending uploads must run even when discovery is skipped")
        }
        XCTAssertEqual(scans, 1)
        XCTAssertEqual(try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, marker)

        let manifest = root.appendingPathComponent(MeetingArtifactStore.manifestFileName)
        try Data("manifest only".utf8).write(to: manifest)
        let periodic = try await queue.poll(repository: repository, now: start.addingTimeInterval(120))
        XCTAssertTrue(periodic.scanned)
        let changed = try await queue.status().entries.first?.candidate.revision
        XCTAssertNotEqual(changed, original)
        let reopened = GoogleDriveAutomaticBackup(queueURL: url)
        let restarted = try await reopened.poll(repository: repository, now: start.addingTimeInterval(121))
        XCTAssertTrue(restarted.scanned)
        let restored = try await reopened.status()
        XCTAssertEqual(restored.entries.map(\.candidate.revision), [try XCTUnwrap(changed)])
    }

    func testPollReconcilesOnResumeAndDetectsLocalAndExternalWrites() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let path = root.appendingPathComponent("library.db").path
        let repository = try TranscriptionRepository(dbQueue: DatabaseManager(path: path).dbQueue)
        let other = try TranscriptionRepository(dbQueue: DatabaseManager(path: path).dbQueue)
        let queue = GoogleDriveAutomaticBackup(queueURL: root.appendingPathComponent("queue.json"))
        let start = Date()
        try await queue.enable(identity: testIdentity, destination: .init(id: "folder", name: "Meetings"),
                               now: start.addingTimeInterval(-60))
        let empty = try await queue.poll(repository: repository, now: start)
        XCTAssertFalse(empty.hasWork)
        try repository.save(meeting(folder: root))
        let local = try await queue.poll(repository: repository, now: start.addingTimeInterval(5))
        XCTAssertTrue(local.scanned)
        XCTAssertTrue(local.hasWork)
        try other.save(meeting(folder: root))
        let external = try await queue.poll(repository: repository, now: start.addingTimeInterval(10))
        XCTAssertTrue(external.scanned)
        try await queue.setPaused(true)
        try other.save(meeting(folder: root))
        let paused = try await queue.poll(repository: repository, now: start.addingTimeInterval(90))
        XCTAssertFalse(paused.scanned)
        XCTAssertFalse(paused.hasWork)
        let held = try await queue.status()
        XCTAssertEqual(held.entries.count, 2)
        try await queue.setPaused(false)
        let resumed = try await queue.poll(repository: repository, now: start.addingTimeInterval(91))
        XCTAssertTrue(resumed.scanned)
        XCTAssertTrue(resumed.hasWork)
        let after = try await queue.status()
        XCTAssertEqual(after.entries.count, 3)

        // A pause and resume between polls can hide a manifest-only change.
        try await queue.setPaused(true)
        try Data("changed".utf8).write(to: root.appendingPathComponent(MeetingArtifactStore.manifestFileName))
        try await queue.setPaused(false)
        let quickResume = try await queue.poll(repository: repository, now: start.addingTimeInterval(92))
        XCTAssertTrue(quickResume.scanned)
        let edited = try await queue.status()
        XCTAssertNotEqual(Set(edited.entries.map(\.candidate.revision)), Set(after.entries.map(\.candidate.revision)))
    }

    func testReenablingPausedBackupScansOnTheNextPoll() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try TranscriptionRepository(dbQueue: DatabaseManager().dbQueue)
        try repository.save(meeting(folder: root))
        let url = root.appendingPathComponent("queue.json")
        let queue = GoogleDriveAutomaticBackup(queueURL: url)
        let destination = GoogleDriveFolder(id: "folder", name: "Meetings")
        let start = Date()
        try await queue.enable(identity: testIdentity, destination: destination, now: start.addingTimeInterval(-60))
        let initial = try await queue.poll(repository: repository, now: start)
        XCTAssertTrue(initial.scanned)
        let before = try await queue.status()

        // Pausing through this instance would already clear its scan timer.
        try await GoogleDriveAutomaticBackup(queueURL: url).setPaused(true)
        let manifest = root.appendingPathComponent(MeetingArtifactStore.manifestFileName)
        try Data("manifest only".utf8).write(to: manifest)
        try await queue.enable(identity: testIdentity, destination: destination, now: start)

        let resumed = try await queue.poll(repository: repository, now: start.addingTimeInterval(1))
        XCTAssertTrue(resumed.scanned)
        let after = try await queue.status()
        XCTAssertEqual(after.configuration, before.configuration, "Re-enabling must keep the existing queue")
        XCTAssertEqual(after.entries.map(\.id), before.entries.map(\.id))
        XCTAssertNotEqual(after.entries.map(\.candidate.revision), before.entries.map(\.candidate.revision))
    }

    func testAutomaticBackupDiscoveryFindsFinalizedMeetingsAndArtifactOnlyEdits() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let database = try DatabaseManager()
        let repository = TranscriptionRepository(dbQueue: database.dbQueue)
        let row = meeting(folder: root)
        var processing = meeting(folder: root)
        processing.status = .processing
        try repository.save(row)
        try repository.save(processing)

        let candidates = try repository.fetchAutomaticDriveBackupCandidates()
        XCTAssertEqual(candidates.count, 1)
        let first = try XCTUnwrap(candidates.first)
        XCTAssertEqual(first.id, row.id)
        let manifest = root.appendingPathComponent(MeetingArtifactStore.manifestFileName)
        try Data("updated artifact".utf8).write(to: manifest)
        let editDate = row.updatedAt.addingTimeInterval(60)
        try FileManager.default.setAttributes([.modificationDate: editDate], ofItemAtPath: manifest.path)
        let changed = try XCTUnwrap(repository.fetchAutomaticDriveBackupCandidates().first)
        XCTAssertNotEqual(changed.revision, first.revision)
        XCTAssertEqual(changed.changedAt.timeIntervalSince1970, editDate.timeIntervalSince1970, accuracy: 0.1)
    }

    func testAutomaticBackupRecoversFromOfflineRestartAndUpdatesExistingFolder() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let queueURL = root.appendingPathComponent("automatic.json")
        let ledgerURL = root.appendingPathComponent("ledger.json")
        let transport = DriveStubTransport()
        let account = try connectedAccount(transport: transport)
        let destination = GoogleDriveFolder(id: "root", name: "My Drive")
        let now = Date()
        let row = meeting(folder: root)
        let initialSource = source(row)
        let initialUploader = GoogleDriveBackupService(account: account, transport: transport, ledgerURL: ledgerURL)
        let queue = GoogleDriveAutomaticBackup(queueURL: queueURL, account: account, uploader: initialUploader)
        try await queue.enable(identity: testIdentity, destination: destination, now: now)
        try await queue.discover([.init(id: row.id, title: row.fileName, revision: "one", changedAt: now)])
        await transport.setOffline(true)
        let offline = try await queue.uploadNext(now: now) { _ in initialSource }
        await transport.setOffline(false)
        XCTAssertTrue(offline)

        let service = GoogleDriveBackupService(account: account, transport: transport, ledgerURL: ledgerURL)
        let reopened = GoogleDriveAutomaticBackup(queueURL: queueURL, account: account, uploader: service)
        let premature = try await reopened.uploadNext(now: now) { _ in initialSource }
        XCTAssertFalse(premature)
        let retryTime = now.addingTimeInterval(15)
        let retried = try await reopened.uploadNext(now: retryTime) { _ in initialSource }
        XCTAssertTrue(retried)
        let uploaded = try await reopened.status()
        XCTAssertEqual(uploaded.entries.first?.phase, .uploaded)
        let idle = await reopened.activity()
        XCTAssertEqual(idle.phase, .idle)

        var edited = row
        edited.userNotes = "Changed after backup"
        let editedSource = source(edited)
        try await reopened.discover([.init(id: row.id, title: row.fileName, revision: "two", changedAt: retryTime)])
        let reuploaded = try await reopened.uploadNext(now: retryTime) { _ in editedSource }
        XCTAssertTrue(reuploaded)
        let updated = try await reopened.status()
        XCTAssertEqual(updated.entries.first?.phase, .uploaded)
        let createdFolders = await transport.createdFolders
        XCTAssertEqual(createdFolders, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.path))
    }

    func testAutomaticBackupRejectsAccountMismatchBeforeReadingMeeting() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = DriveStubTransport()
        let account = try connectedAccount(transport: transport)
        let queue = GoogleDriveAutomaticBackup(queueURL: root.appendingPathComponent("queue.json"), account: account)
        let now = Date()
        let other = GoogleDriveIdentity(permissionID: "other", email: "other@example.test")
        try await queue.enable(identity: other, destination: .init(id: "root", name: "My Drive"), now: now)
        try await queue.discover([.init(id: UUID(), title: "Meeting", revision: "one", changedAt: now)])
        let blocked = await queue.activity()
        XCTAssertEqual(blocked.phase, .blocked)
        let attempted = try await queue.uploadNext(now: now) { _ in
            XCTFail("Account mismatch must not read the source")
            return nil
        }
        XCTAssertFalse(attempted)
        let status = try await queue.status()
        XCTAssertEqual(status.entries.first?.phase, .pending)
        XCTAssertEqual(status.entries.first?.attempts, 0)
        let requests = await transport.requestCount
        XCTAssertEqual(requests, 0)
    }

    func testCorruptAutomaticQueueIsSetAsideSoBackupCanBeControlled() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("queue.json")
        try Data("{not json".utf8).write(to: url)
        let queue = GoogleDriveAutomaticBackup(queueURL: url)

        let status = try await queue.status()
        XCTAssertNil(status.configuration)
        XCTAssertTrue(status.entries.isEmpty)
        let names = try FileManager.default.contentsOfDirectory(atPath: root.path)
        XCTAssertTrue(names.contains { $0.hasPrefix("queue.json.corrupt-") }, "\(names)")
        try await queue.disable()
        try await queue.enable(identity: testIdentity, destination: .init(id: "root", name: "My Drive"))
        let enabled = try await queue.status()
        XCTAssertEqual(enabled.configuration?.identity, testIdentity)
    }

    func testUnreadableCredentialHoldsQueueWithoutFailingEntries() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = DriveStubTransport()
        let store = DriveTestStore()
        let account = try connectedAccount(transport: transport, store: store)
        let queue = GoogleDriveAutomaticBackup(queueURL: root.appendingPathComponent("queue.json"), account: account)
        let now = Date()
        try await queue.enable(identity: testIdentity, destination: .init(id: "root", name: "My Drive"), now: now)
        try await queue.discover([
            .init(id: UUID(), title: "One", revision: "one", changedAt: now),
            .init(id: UUID(), title: "Two", revision: "one", changedAt: now),
        ])
        store.failReads = true
        for _ in 0..<3 {
            do {
                _ = try await queue.uploadNext(now: now) { _ in
                    XCTFail("A locked Keychain must not read the source")
                    return nil
                }
                XCTFail("Expected the credential read to fail")
            } catch {}
        }
        let status = try await queue.status()
        XCTAssertEqual(status.entries.map(\.phase), [.pending, .pending])
        XCTAssertEqual(status.entries.map(\.attempts), [0, 0])
    }

    func testUnclassifiedErrorsBackOffBeforeFailing() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = DriveStubTransport()
        let account = try connectedAccount(transport: transport)
        let queue = GoogleDriveAutomaticBackup(queueURL: root.appendingPathComponent("queue.json"), account: account)
        var now = Date()
        try await queue.enable(identity: testIdentity, destination: .init(id: "root", name: "My Drive"), now: now)
        try await queue.discover([.init(id: UUID(), title: "Meeting", revision: "one", changedAt: now)])
        for attempt in 1...5 {
            let attempted = try await queue.uploadNext(now: now) { _ in throw CocoaError(.fileWriteOutOfSpace) }
            XCTAssertTrue(attempted)
            let entryStatus = try await queue.status()
            let entry = try XCTUnwrap(entryStatus.entries.first)
            if attempt < 5 {
                XCTAssertEqual(entry.phase, .pending)
                now = try XCTUnwrap(entry.retryAt)
            } else {
                XCTAssertEqual(entry.phase, .failed)
                let failed = await queue.activity()
                XCTAssertEqual(failed.phase, .failed)
            }
        }
    }

    func testPausingDuringStagingLetsTheCurrentUploadFinish() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = DriveStubTransport()
        let account = try connectedAccount(transport: transport)
        let uploader = GoogleDriveBackupService(
            account: account, transport: transport, ledgerURL: root.appendingPathComponent("ledger.json"))
        let queue = GoogleDriveAutomaticBackup(
            queueURL: root.appendingPathComponent("queue.json"), account: account, uploader: uploader)
        let now = Date()
        let row = meeting(folder: root)
        let rowSource = source(row)
        try await queue.enable(identity: testIdentity, destination: .init(id: "root", name: "My Drive"), now: now)
        try await queue.discover([.init(id: row.id, title: row.fileName, revision: "one", changedAt: now)])
        let attempted = try await queue.uploadNext(now: now) { _ in
            try await queue.setPaused(true)
            let finishing = await queue.activity()
            XCTAssertEqual(finishing.phase, .active)
            XCTAssertTrue(finishing.detail.contains("paused"))
            return rowSource
        }
        XCTAssertTrue(attempted)
        let status = try await queue.status()
        XCTAssertEqual(status.configuration?.paused, true)
        XCTAssertEqual(status.entries.first?.phase, .uploaded)
    }

    func testRetryDoesNotResetBackoffForPendingEntries() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = DriveStubTransport()
        let account = try connectedAccount(transport: transport)
        let queue = GoogleDriveAutomaticBackup(queueURL: root.appendingPathComponent("queue.json"), account: account)
        let now = Date()
        let repository = try TranscriptionRepository(dbQueue: DatabaseManager().dbQueue)
        let row = meeting(folder: root)
        try repository.save(row)
        let id = row.id
        try await queue.enable(
            identity: testIdentity, destination: .init(id: "root", name: "My Drive"), now: now.addingTimeInterval(-1))
        _ = try await queue.poll(repository: repository, now: now)
        _ = try await queue.uploadNext(now: now) { _ in throw URLError(.notConnectedToInternet) }
        let waitingStatus = try await queue.status()
        let waiting = try XCTUnwrap(waitingStatus.entries.first)
        XCTAssertNotNil(waiting.retryAt)
        try await queue.retry(id)
        let retriedStatus = try await queue.status()
        let retried = try XCTUnwrap(retriedStatus.entries.first)
        XCTAssertEqual(retried.attempts, waiting.attempts)
        XCTAssertEqual(retried.retryAt, waiting.retryAt)

        let early = try await queue.poll(repository: repository, now: now)
        XCTAssertFalse(early.hasWork)
        let due = try await queue.poll(repository: repository, now: XCTUnwrap(waiting.retryAt))
        XCTAssertFalse(due.scanned)
        XCTAssertTrue(due.hasWork)
    }

    func testDiscoveryPrunesUploadedEntriesForRemovedMeetings() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = DriveStubTransport()
        let account = try connectedAccount(transport: transport)
        let uploader = GoogleDriveBackupService(
            account: account, transport: transport, ledgerURL: root.appendingPathComponent("ledger.json"))
        let queue = GoogleDriveAutomaticBackup(
            queueURL: root.appendingPathComponent("queue.json"), account: account, uploader: uploader)
        let now = Date()
        let row = meeting(folder: root)
        let rowSource = source(row)
        let pendingID = UUID()
        try await queue.enable(identity: testIdentity, destination: .init(id: "root", name: "My Drive"), now: now)
        try await queue.discover([
            .init(id: row.id, title: row.fileName, revision: "one", changedAt: now),
            .init(id: pendingID, title: "Later", revision: "one", changedAt: now.addingTimeInterval(1)),
        ])
        let attempted = try await queue.uploadNext(now: now) { _ in rowSource }
        XCTAssertTrue(attempted)
        let uploaded = try await queue.status()
        XCTAssertEqual(uploaded.records[row.id]?.phase, .uploaded)
        let repository = try TranscriptionRepository(dbQueue: DatabaseManager().dbQueue)
        var pending = meeting(folder: root)
        pending.id = pendingID
        pending.status = .processing
        try repository.save(pending)
        try repository.save(row)
        try repository.updateStatus(id: row.id, status: .processing)
        let requests = await transport.requestCount
        try await queue.discover([])
        _ = try await queue.poll(repository: repository, now: now)
        let processing = try await queue.status()
        XCTAssertEqual(processing.records, uploaded.records)

        XCTAssertTrue(try repository.delete(id: row.id))
        _ = try await queue.poll(repository: repository, now: now.addingTimeInterval(15))
        let status = try await queue.status()
        XCTAssertEqual(status.entries.map(\.id), [pendingID])
        let after = await transport.requestCount
        XCTAssertEqual(after, requests, "Local cleanup must leave the remote backup untouched")
    }

    func testDeletionPrunesPendingUploadWithoutRetry() async throws {
        try await assertDeletionPrunes(.pending)
    }

    func testDeletionPrunesFailedUploadWithoutRetry() async throws {
        try await assertDeletionPrunes(.failed)
    }

    func testDeletionPrunesSignInRequiredUploadWithoutReconnect() async throws {
        try await assertDeletionPrunes(.signInRequired)
    }

    private func assertDeletionPrunes(_ phase: GoogleDriveAutomaticBackup.Entry.Phase) async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try TranscriptionRepository(dbQueue: DatabaseManager().dbQueue)
        let row = meeting(folder: root)
        try repository.save(row)
        let url = root.appendingPathComponent("queue.json")
        let transport = DriveStubTransport()
        let queue = try GoogleDriveAutomaticBackup(queueURL: url, account: connectedAccount(transport: transport))
        let now = Date()
        try await queue.enable(
            identity: testIdentity, destination: .init(id: "root", name: "My Drive"),
            now: now.addingTimeInterval(-60))
        _ = try await queue.poll(repository: repository, now: now)
        if phase != .pending {
            _ = try await queue.uploadNext(now: now) { _ in
                throw GoogleDriveError.http(phase == .failed ? 400 : 401)
            }
        }
        let before = try await queue.status()
        XCTAssertEqual(before.records[row.id]?.phase, phase)
        try repository.updateStatus(id: row.id, status: .processing)
        _ = try await queue.poll(repository: repository, now: now.addingTimeInterval(15))
        let processing = try await queue.status()
        XCTAssertEqual(processing.records, before.records)

        XCTAssertTrue(try repository.delete(id: row.id))
        let result = try await queue.poll(repository: repository, now: now.addingTimeInterval(30))
        XCTAssertFalse(result.hasWork)
        let reopened = try await GoogleDriveAutomaticBackup(queueURL: url).status()
        XCTAssertTrue(reopened.records.isEmpty, "Deleted meeting persisted in phase \(phase)")
    }

    func testResumePrunesBulkDeletionAcrossLookupBatches() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try TranscriptionRepository(dbQueue: DatabaseManager().dbQueue)
        var retained = meeting(folder: root)
        retained.status = .processing
        try repository.save(retained)
        let queue = GoogleDriveAutomaticBackup(queueURL: root.appendingPathComponent("queue.json"))
        let now = Date()
        try await queue.enable(identity: testIdentity, destination: .init(id: "root", name: "My Drive"), now: now)
        let ids = (0..<1000).map { _ in UUID() } + [retained.id]
        try await queue.discover(ids.map { .init(id: $0, title: "Meeting", revision: "one", changedAt: now) })
        try await queue.setPaused(true)
        let paused = try await queue.poll(repository: repository, now: now)
        XCTAssertFalse(paused.scanned)
        try await queue.setPaused(false)
        _ = try await queue.poll(repository: repository, now: now)
        let state = try await queue.status()
        XCTAssertEqual(state.entries.count, 1)
        XCTAssertNotNil(state.records[retained.id])
    }

    func testRecreatedLibraryKeepsQueueUntilTheOriginalIsRestored() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let libraryURL = root.appendingPathComponent("library.db")
        let queueURL = root.appendingPathComponent("queue.json")
        let setAside = root.appendingPathComponent("set-aside.db")
        let transport = DriveStubTransport()
        let account = try connectedAccount(transport: transport)
        let uploader = GoogleDriveBackupService(
            account: account, transport: transport, ledgerURL: root.appendingPathComponent("ledger.json"))
        let now = Date()
        let rows = (0..<3).map { index in
            var row = meeting(folder: root)
            row.updatedAt = now.addingTimeInterval(Double(index))
            return row
        }
        let uploadedSource = source(rows[0])
        do {
            let database = try DatabaseManager(path: libraryURL.path)
            let repository = TranscriptionRepository(dbQueue: database.dbQueue)
            for row in rows { try repository.save(row) }
            let queue = GoogleDriveAutomaticBackup(queueURL: queueURL, account: account, uploader: uploader)
            try await queue.enable(
                identity: testIdentity, destination: .init(id: "root", name: "My Drive"),
                now: now.addingTimeInterval(-60))
            _ = try await queue.poll(repository: repository, now: now)
            _ = try await queue.uploadNext(now: now) { _ in uploadedSource }
            _ = try await queue.uploadNext(now: now) { _ in throw GoogleDriveError.http(400) }
            try database.dbQueue.close()
        }
        let before = try await GoogleDriveAutomaticBackup(queueURL: queueURL).status()
        XCTAssertEqual(rows.map { before.records[$0.id]?.phase }, [.uploaded, .failed, .pending])

        // The app creates an empty Library at launch when the file is missing.
        try FileManager.default.moveItem(at: libraryURL, to: setAside)
        do {
            let database = try DatabaseManager(path: libraryURL.path)
            let repository = TranscriptionRepository(dbQueue: database.dbQueue)
            let queue = GoogleDriveAutomaticBackup(queueURL: queueURL, account: account, uploader: uploader)
            for tick in 0..<2 {
                let result = try await queue.poll(
                    repository: repository, now: now.addingTimeInterval(Double(tick * 90)))
                // Attempting a pending entry whose meeting is absent drops it too.
                XCTAssertFalse(result.hasWork)
            }
            let held = try await queue.status()
            XCTAssertEqual(held, before)
            try database.dbQueue.close()
        }

        try FileManager.default.removeItem(at: libraryURL)
        try FileManager.default.moveItem(at: setAside, to: libraryURL)
        let restored = try TranscriptionRepository(dbQueue: DatabaseManager(path: libraryURL.path).dbQueue)
        let queue = GoogleDriveAutomaticBackup(queueURL: queueURL, account: account, uploader: uploader)
        let resumed = try await queue.poll(repository: restored, now: now.addingTimeInterval(200))
        XCTAssertTrue(resumed.hasWork)
        let after = try await queue.status()
        XCTAssertEqual(after, before, "Restoring the Library must not queue finished uploads again")
    }

    func testLastMeetingDeletedBeforeRestartIsHeldThenPrunedWithTheNextMeeting() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try TranscriptionRepository(dbQueue: DatabaseManager().dbQueue)
        let row = meeting(folder: root)
        try repository.save(row)
        let url = root.appendingPathComponent("queue.json")
        let now = Date()
        let queue = GoogleDriveAutomaticBackup(queueURL: url)
        try await queue.enable(
            identity: testIdentity, destination: .init(id: "root", name: "My Drive"),
            now: now.addingTimeInterval(-60))
        _ = try await queue.poll(repository: repository, now: now)
        let before = try await queue.status()
        XCTAssertEqual(before.records[row.id]?.phase, .pending)

        // Quitting before the next poll leaves the deletion unobserved.
        XCTAssertTrue(try repository.delete(id: row.id))
        let reopened = GoogleDriveAutomaticBackup(queueURL: url)
        for tick in 1...3 {
            let result = try await reopened.poll(
                repository: repository, now: now.addingTimeInterval(Double(tick * 90)))
            XCTAssertFalse(result.hasWork, "A leftover entry must not be attempted or retried")
        }
        let held = try await reopened.status()
        XCTAssertEqual(held, before)

        let next = meeting(folder: root)
        try repository.save(next)
        let result = try await reopened.poll(repository: repository, now: now.addingTimeInterval(300))
        XCTAssertTrue(result.hasWork)
        let status = try await reopened.status()
        XCTAssertEqual(status.entries.map(\.id), [next.id])
    }

    func testAutomaticBackupDiscoveryIgnoresBlankArtifactFolderPath() throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let database = try DatabaseManager()
        let repository = TranscriptionRepository(dbQueue: database.dbQueue)
        var row = meeting(folder: root)
        row.meetingArtifactFolderPath = "  "
        row.filePath = root.appendingPathComponent("meeting.m4a").path
        try repository.save(row)
        let manifest = root.appendingPathComponent(MeetingArtifactStore.manifestFileName)
        try Data("artifact".utf8).write(to: manifest)
        let editDate = row.updatedAt.addingTimeInterval(60)
        try FileManager.default.setAttributes([.modificationDate: editDate], ofItemAtPath: manifest.path)

        let candidate = try XCTUnwrap(repository.fetchAutomaticDriveBackupCandidates().first)
        XCTAssertEqual(candidate.changedAt.timeIntervalSince1970, editDate.timeIntervalSince1970, accuracy: 0.1)
    }

    func testPreviewUsesCurrentTranscriptAndOnlyManagedArtifactsWithoutChangingSource() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("retained audio".utf8).write(to: root.appendingPathComponent("microphone-raw.m4a"))
        try Data("private lock".utf8).write(to: root.appendingPathComponent("session.lock"))
        try Data("unrelated".utf8).write(to: root.appendingPathComponent("personal.txt"))
        let original = Data("old derived view".utf8)
        try original.write(to: root.appendingPathComponent("meeting.md"))
        let row = meeting(folder: root)
        let preparer = MeetingDriveBackupPreparer()
        let snapshots = try await preparer.prepare([source(row)])
        let snapshot = try XCTUnwrap(snapshots.first)
        XCTAssertTrue(snapshot.files.contains { $0.relativePath == "microphone-raw.m4a" })
        XCTAssertFalse(
            snapshot.files.contains { $0.relativePath == "session.lock" || $0.relativePath == "personal.txt" })
        XCTAssertTrue(
            try String(contentsOf: snapshot.folder.appendingPathComponent("meeting.md")).contains("Current transcript"))
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("meeting.md")), original)
        try Data("changed after review".utf8).write(to: root.appendingPathComponent("microphone-raw.m4a"))
        XCTAssertEqual(
            try Data(contentsOf: snapshot.folder.appendingPathComponent("microphone-raw.m4a")),
            Data("retained audio".utf8))
        await preparer.cleanup(snapshots)
        XCTAssertFalse(FileManager.default.fileExists(atPath: snapshot.folder.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.path))
    }

    func testPreviewSupportsAudioRemovedMeetingsAndRejectsProcessingAndSymlinks() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let preparer = MeetingDriveBackupPreparer()
        var row = meeting(folder: root)
        row.filePath = nil
        let snapshots = try await preparer.prepare([source(row)])
        XCTAssertFalse(snapshots.flatMap(\.files).contains { $0.relativePath.hasSuffix("m4a") })
        await preparer.cleanup(snapshots)
        row.status = .processing
        do { _ = try await preparer.prepare([source(row)]); XCTFail("Processing meetings must not upload") } catch {
            XCTAssertTrue(error.localizedDescription.contains("finished processing"))
        }
        row.status = .completed
        let secret = root.appendingPathComponent("secret")
        try Data("not a recording".utf8).write(to: secret)
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("microphone-raw.m4a"), withDestinationURL: secret)
        do { _ = try await preparer.prepare([source(row)]); XCTFail("Symlinks must not upload") } catch {
            XCTAssertTrue(error.localizedDescription.contains("regular local file"))
        }
    }

    func testPreviewCreatesTranscriptOnlyBackupWhenLegacyMeetingHasNoArtifactPath() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        var row = meeting(folder: root)
        row.filePath = nil
        row.meetingArtifactFolderPath = nil

        let snapshots = try await MeetingDriveBackupPreparer().prepare([source(row)])
        let snapshot = try XCTUnwrap(snapshots.first)
        XCTAssertTrue(snapshot.files.contains { $0.relativePath == "transcript.json" })
        XCTAssertTrue(snapshot.files.contains { $0.relativePath == "meeting.md" })
        XCTAssertFalse(snapshot.files.contains { $0.relativePath.hasSuffix(".m4a") })
        await MeetingDriveBackupPreparer().cleanup(snapshots)
    }

    func testOAuthUsesPKCEOnlyDriveFileAndRejectsForgedCallbackWithoutNetwork() async throws {
        let transport = DriveStubTransport()
        let store = DriveTestStore()
        let account = GoogleDriveAccount(store: store, transport: transport)
        try await account.importClient(
            Data(
                #"{"installed":{"client_id":"test.apps.googleusercontent.com","client_secret":"desktop-client"}}"#.utf8)
        )
        let auth = try await account.authorization(redirectURI: "http://127.0.0.1:12345/oauth/callback")
        let query = URLComponents(url: auth.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(query.first { $0.name == "scope" }?.value, GoogleDriveAccount.scope)
        XCTAssertEqual(query.first { $0.name == "code_challenge_method" }?.value, "S256")
        XCTAssertEqual(query.first { $0.name == "access_type" }?.value, "offline")
        XCTAssertNil(query.first { $0.name == "client_secret" })
        do {
            _ = try await account.complete(
                auth, callback: URL(string: "http://127.0.0.1:12345/oauth/callback?state=forged&code=code")!)
            XCTFail("Forged callback must fail")
        } catch { XCTAssertTrue(error.localizedDescription.contains("verified")) }
        let count = await transport.requestCount
        XCTAssertEqual(count, 0)
        let identity = try await account.identity()
        XCTAssertNil(identity)
        XCTAssertEqual(String(decoding: googleDriveForm(["value": "a+b&c"]), as: UTF8.self), "value=a%2Bb%26c")
        XCTAssertFalse(
            GoogleDriveHTTPTransport.isTrusted(URL(string: "https://www.googleapis.com.attacker.test/upload")!))
        XCTAssertFalse(GoogleDriveHTTPTransport.isTrusted(URL(string: "https://attacker@www.googleapis.com/upload")!))
    }

    func testOAuthCompletionAndDisconnectStoreCredentialsOnlyUntilRevocation() async throws {
        let transport = DriveStubTransport()
        let store = DriveTestStore()
        let account = GoogleDriveAccount(store: store, transport: transport)
        try await account.importClient(Data(#"{"installed":{"client_id":"test.apps.googleusercontent.com"}}"#.utf8))
        let auth = try await account.authorization(redirectURI: "http://127.0.0.1:12345/oauth/callback")
        let identity = try await account.complete(
            auth, callback: URL(string: "http://127.0.0.1:12345/oauth/callback?state=\(auth.state)&code=test")!)
        XCTAssertEqual(identity.email, "owner@example.test")
        XCTAssertNotNil(try store.getString("credential"))
        try await account.disconnect()
        XCTAssertNil(try store.getString("credential"))
        let disconnected = try await account.identity()
        XCTAssertNil(disconnected)
        XCTAssertNotNil(try store.getString("client"))
    }

    func testExpiredRefreshTokenPromptsReconnectAndOtherHTTPFailuresPropagate() async throws {
        for status in [400, 401, 503] {
            let transport = DriveStubTransport()
            await transport.setTokenStatus(status)
            let store = DriveTestStore()
            let account = GoogleDriveAccount(store: store, transport: transport)
            try await account.importClient(
                Data(#"{"installed":{"client_id":"test.apps.googleusercontent.com"}}"#.utf8))
            let credential: [String: Any] = [
                "accessToken": "expired", "refreshToken": "refresh-token",
                "expiresAt": 0,
                "identity": ["permissionID": "owner", "email": "owner@example.test"],
            ]
            let data = try JSONSerialization.data(withJSONObject: credential)
            try store.setString(String(decoding: data, as: UTF8.self), forKey: "credential")

            do {
                _ = try await account.accessToken()
                XCTFail("Refresh status \(status) must fail")
            } catch let error as GoogleDriveError {
                if status == 400 || status == 401 {
                    XCTAssertTrue(error.localizedDescription.contains("Disconnect and connect again"))
                } else {
                    guard case .http(503) = error else { return XCTFail("Expected the original HTTP error") }
                }
            }
        }
    }

    func testFolderCreationErrorNamesFailedDriveOperationAndSanitizesReason() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = DriveStubTransport()
        await transport.failIDReservation()
        let service = GoogleDriveBackupService(
            account: try connectedAccount(transport: transport), transport: transport,
            ledgerURL: root.appendingPathComponent("ledger.json"))

        do {
            _ = try await service.createFolder(name: "Sotto", parent: "root", identity: testIdentity)
            XCTFail("An ID reservation failure must be visible")
        } catch let error as GoogleDriveError {
            guard case .api(status: 404, operation: "reserve an upload ID", reason: "notFound") = error else {
                return XCTFail("Expected a specific, sanitized Drive error")
            }
        }
    }

    func testRootFolderCreationUsesDriveFileCompatibleImplicitMyDriveParent() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = DriveStubTransport()
        let service = GoogleDriveBackupService(
            account: try connectedAccount(transport: transport), transport: transport,
            ledgerURL: root.appendingPathComponent("ledger.json"))

        let created = try await service.createFolder(name: "Sotto", parent: "root", identity: testIdentity)
        let repeated = try await service.createFolder(name: "Sotto", parent: "root", identity: testIdentity)

        XCTAssertEqual(created, repeated)
        let rootLookups = await transport.rootLookups
        let rootCreateHadParents = await transport.rootCreateHadParents
        XCTAssertEqual(rootLookups, 0)
        XCTAssertEqual(rootCreateHadParents, [false])
    }

    func testRejectedContentUploadAndRetryPreserveGoogleReasonWithoutRawResponse() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = DriveStubTransport()
        await transport.rejectContentUploads(reason: "storageQuotaExceeded")
        let service = GoogleDriveBackupService(
            account: try connectedAccount(transport: transport), transport: transport,
            ledgerURL: root.appendingPathComponent("ledger.json"))
        let snapshot = try uploadSnapshot(root: root, size: 12)
        let original = try Data(contentsOf: snapshot.files[0].url)

        for attempt in 0..<2 {
            do {
                try await service.upload(
                    snapshot, to: GoogleDriveFolder(id: "destination", name: "Backups"), identity: testIdentity
                ) { _ in }
                XCTFail("A rejected content upload must fail")
            } catch let error as GoogleDriveError {
                guard case .api(status: 403, operation: let operation, reason: "storageQuotaExceeded") = error else {
                    return XCTFail("The content response's safe reason must be preserved")
                }
                XCTAssertEqual(
                    operation, attempt == 0 ? "upload meeting-playback.m4a" : "check the upload of meeting-playback.m4a"
                )
                XCTAssertTrue(error.localizedDescription.contains("storage is full"))
                XCTAssertFalse(error.localizedDescription.contains("private-response-message"))
            }
        }
        XCTAssertEqual(try Data(contentsOf: snapshot.files[0].url), original)
    }

    func testContentCreationOmitsTrashStateAndUpdateOmitsCreationFields() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = DriveStubTransport()
        let service = GoogleDriveBackupService(
            account: try connectedAccount(transport: transport), transport: transport,
            ledgerURL: root.appendingPathComponent("ledger.json"))
        let snapshot = try uploadSnapshot(root: root, size: 12)
        let destination = GoogleDriveFolder(id: "destination", name: "Backups")

        try await service.upload(snapshot, to: destination, identity: testIdentity) { _ in }
        try await service.upload(snapshot, to: destination, identity: testIdentity) { _ in }

        let createdKeys = await transport.createdUploadMetadataKeys
        let updatedKeys = await transport.updatedUploadMetadataKeys
        XCTAssertEqual(createdKeys, [Set(["id", "name", "parents"])])
        XCTAssertEqual(updatedKeys, [Set(["name"])])
        let uploads = await transport.finishedUploads
        XCTAssertEqual(uploads.count, 2)
    }

    func testUploadReusesPersistedIDsAndUpdatesExistingFilesAfterReopeningService() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = DriveStubTransport()
        let account = try connectedAccount(transport: transport)
        let ledger = root.appendingPathComponent("ledger.json")
        let snapshot = try uploadSnapshot(root: root, size: 2_100_000)
        let folder = GoogleDriveFolder(id: "destination", name: "Backups")
        let service = GoogleDriveBackupService(account: account, transport: transport, ledgerURL: ledger)
        try await service.upload(snapshot, to: folder, identity: testIdentity) { _ in }
        let firstIDs = await transport.generated
        let firstCreates = await transport.createdFolders
        let reopened = GoogleDriveBackupService(account: account, transport: transport, ledgerURL: ledger)
        try await reopened.upload(snapshot, to: folder, identity: testIdentity) { _ in }
        let secondIDs = await transport.generated
        let secondCreates = await transport.createdFolders
        XCTAssertEqual(secondIDs, firstIDs)
        XCTAssertEqual(secondCreates, firstCreates)
        let uploads = await transport.finishedUploads
        XCTAssertEqual(uploads.count, 2)
        XCTAssertEqual(uploads.first, try Data(contentsOf: snapshot.files[0].url))
        XCTAssertEqual(uploads.last, uploads.first)
        XCTAssertFalse(try String(contentsOf: ledger).contains("access-token"))
    }

    func testLostFolderCreateResponseRetriesReservedIDWithoutDuplicate() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = DriveStubTransport()
        await transport.loseNextFolderResponse()
        let service = GoogleDriveBackupService(
            account: try connectedAccount(transport: transport), transport: transport,
            ledgerURL: root.appendingPathComponent("ledger.json"))
        let snapshot = try uploadSnapshot(root: root, size: 12)
        let destination = GoogleDriveFolder(id: "destination", name: "Backups")
        do {
            try await service.upload(snapshot, to: destination, identity: testIdentity) { _ in };
            XCTFail("Expected lost response")
        } catch {}
        try await service.upload(snapshot, to: destination, identity: testIdentity) { _ in }
        let creates = await transport.createdFolders
        XCTAssertEqual(creates, 1)
    }

    func testLostChunkResponseProbesOffsetAndContinuesWithoutDuplicatingBytes() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = DriveStubTransport()
        await transport.loseNextChunkResponse()
        let service = GoogleDriveBackupService(
            account: try connectedAccount(transport: transport), transport: transport,
            ledgerURL: root.appendingPathComponent("ledger.json"))
        let snapshot = try uploadSnapshot(root: root, size: 2_100_000)
        try await service.upload(
            snapshot, to: GoogleDriveFolder(id: "destination", name: "Backups"), identity: testIdentity
        ) { _ in }
        let probes = await transport.probes
        let uploads = await transport.finishedUploads
        XCTAssertEqual(probes, 1)
        XCTAssertEqual(uploads.last, try Data(contentsOf: snapshot.files[0].url))
    }

    func testInvalidResumableRangeFailsInsteadOfGuessing() throws {
        XCTAssertEqual(
            try GoogleDriveBackupService.nextOffset(
                .init(data: Data(), status: 308, headers: ["Range": "bytes=0-1048575"]), size: 2_000_000), 1_048_576)
        XCTAssertThrowsError(
            try GoogleDriveBackupService.nextOffset(
                .init(data: Data(), status: 308, headers: ["Range": "bytes=0-999"]), size: 2))
        XCTAssertThrowsError(
            try GoogleDriveBackupService.nextOffset(
                .init(data: Data(), status: 308, headers: ["Range": "bytes=50-60"]), size: 100))
    }

    func testReservationStoresMergeAcrossInstancesAndReuseExistingKeys() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let url = root.appendingPathComponent("ledger.json")
        let first = GoogleDriveReservationStore(url: url)
        let second = GoogleDriveReservationStore(url: url)
        XCTAssertTrue(try first.read().isEmpty)
        XCTAssertTrue(try second.read().isEmpty)
        XCTAssertEqual(try first.reserve("meeting-a", generatedID: "id-a"), "id-a")
        XCTAssertEqual(try second.reserve("meeting-b", generatedID: "id-b"), "id-b")
        XCTAssertEqual(try first.reserve("meeting-b", generatedID: "unused-id"), "id-b")
        XCTAssertEqual(try second.read(), ["meeting-a": "id-a", "meeting-b": "id-b"])
        let lease = try first.acquireUploadLease()
        XCTAssertThrowsError(try second.acquireUploadLease())
        lease.release()
        let next = try second.acquireUploadLease()
        next.release()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<16 {
                group.addTask {
                    _ = try GoogleDriveReservationStore(url: url).reserve(
                        "concurrent-\(index)", generatedID: "id-\(index)")
                }
            }
            try await group.waitForAll()
        }
        XCTAssertEqual(try first.read().count, 18)
    }

    func testUploadRejectsAccountDifferentFromPreviewBeforeSendingRequests() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = DriveStubTransport()
        let service = GoogleDriveBackupService(
            account: try connectedAccount(transport: transport), transport: transport,
            ledgerURL: root.appendingPathComponent("ledger.json"))
        do {
            try await service.upload(
                try uploadSnapshot(root: root, size: 12),
                to: GoogleDriveFolder(id: "root", name: "My Drive"),
                identity: GoogleDriveIdentity(permissionID: "other-owner", email: "other@example.test")
            ) { _ in }
            XCTFail("An open preview must not follow an account switch")
        } catch { XCTAssertTrue(error.localizedDescription.contains("account changed")) }
        let count = await transport.requestCount
        XCTAssertEqual(count, 0)
    }

    func testMovedRootLevelMeetingFolderIsNotUpdatedInNewLocation() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = DriveStubTransport()
        let service = GoogleDriveBackupService(
            account: try connectedAccount(transport: transport), transport: transport,
            ledgerURL: root.appendingPathComponent("ledger.json"))
        let snapshot = try uploadSnapshot(root: root, size: 12)
        let destination = GoogleDriveFolder(id: "root", name: "My Drive")
        try await service.upload(snapshot, to: destination, identity: testIdentity) { _ in }
        await transport.moveBackupFolder(to: "shared-folder")
        do {
            try await service.upload(snapshot, to: destination, identity: testIdentity) { _ in }
            XCTFail("A moved backup must not receive new content")
        } catch { XCTAssertTrue(error.localizedDescription.contains("moved")) }
        let uploads = await transport.finishedUploads
        XCTAssertEqual(uploads.count, 1)
    }

    func testReconciliationDoesNotTrashManagedFileMovedElsewhere() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = DriveStubTransport()
        let service = GoogleDriveBackupService(
            account: try connectedAccount(transport: transport), transport: transport,
            ledgerURL: root.appendingPathComponent("ledger.json"))
        let snapshot = try uploadSnapshot(root: root, size: 12)
        let destination = GoogleDriveFolder(id: "destination", name: "Backups")
        try await service.upload(snapshot, to: destination, identity: testIdentity) { _ in }
        await transport.moveUploadedFile(to: "separate-archive")
        let withoutAudio = MeetingDriveBackupSnapshot(id: snapshot.id, title: snapshot.title, folder: root, files: [])
        do {
            try await service.upload(withoutAudio, to: destination, identity: testIdentity) { _ in }
            XCTFail("Do not reconcile files outside the backup")
        } catch { XCTAssertTrue(error.localizedDescription.contains("moved")) }
        let trashed = await transport.trashedIDs
        XCTAssertTrue(trashed.isEmpty)
    }

    @MainActor
    func testViewModelOffersKeychainAccessAndReloadsAfterIt() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = DriveStubTransport()
        let store = DriveTestStore()
        let row = source(meeting(folder: root))
        let service = DriveViewModelService(failOnce: nil)
        let model = GoogleDriveBackupViewModel(
            account: try connectedAccount(transport: transport, store: store), service: service)
        store.failReads = true
        model.prepare { [row] in [row] }
        try await waitForIdle(model)
        XCTAssertTrue(model.keychainAccessBlocked)
        XCTAssertNil(model.identity)
        XCTAssertTrue(model.snapshots.isEmpty)

        // The test store stands in for the user choosing Always Allow.
        store.failReads = false
        model.requestKeychainAccess()
        try await waitForIdle(model)
        XCTAssertFalse(model.keychainAccessBlocked)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.identity, testIdentity)
        XCTAssertEqual(model.snapshots.count, 1)
        await model.close()
    }

    @MainActor
    func testViewModelRetriesOnlyFailuresAndResetsCompletionForAnotherAccount() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = DriveStubTransport()
        let first = source(meeting(folder: root))
        let second = source(meeting(folder: root))
        let service = DriveViewModelService(failOnce: first.projection.automaticTranscription.id)
        let model = GoogleDriveBackupViewModel(account: try connectedAccount(transport: transport), service: service)
        model.prepare { [first, second] in [first, second] }
        try await waitForIdle(model)
        XCTAssertEqual(model.snapshots.count, 2)
        model.upload()
        try await waitForIdle(model)
        XCTAssertEqual(model.completed.count, 1)
        XCTAssertEqual(model.failures.count, 1)
        model.upload()
        try await waitForIdle(model)
        XCTAssertEqual(model.completed.count, 2)
        let calls = await service.calls
        XCTAssertEqual(calls.count, 3)
        model.disconnect()
        try await waitForIdle(model)
        XCTAssertTrue(model.completed.isEmpty)
        XCTAssertTrue(model.failures.isEmpty)
        let other = GoogleDriveIdentity(permissionID: "other-owner", email: "other@example.test")
        model.connect { other }
        try await waitForIdle(model)
        model.upload()
        try await waitForIdle(model)
        let identities = await service.identities
        XCTAssertEqual(identities.suffix(2), [other, other])
        await model.close()
    }

    func testReconciliationDoesNotTrashChildrenOfMovedPromptResultsDirectory() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let transport = DriveStubTransport()
        let service = GoogleDriveBackupService(
            account: try connectedAccount(transport: transport), transport: transport,
            ledgerURL: root.appendingPathComponent("ledger.json"))
        let directory = root.appendingPathComponent("prompt-results")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let file = directory.appendingPathComponent("01-Summary.md")
        try Data("Summary".utf8).write(to: file)
        let snapshot = MeetingDriveBackupSnapshot(
            id: UUID(), title: "Meeting", folder: root,
            files: [.init(relativePath: "prompt-results/01-Summary.md", url: file, size: 7)])
        let destination = GoogleDriveFolder(id: "destination", name: "Backups")
        try await service.upload(snapshot, to: destination, identity: testIdentity) { _ in }
        await transport.moveNestedFolder(to: "separate-archive")
        let noResults = MeetingDriveBackupSnapshot(id: snapshot.id, title: snapshot.title, folder: root, files: [])
        do {
            try await service.upload(noResults, to: destination, identity: testIdentity) { _ in }
            XCTFail("Do not trash children of moved directories")
        } catch { XCTAssertTrue(error.localizedDescription.contains("moved")) }
        let trashed = await transport.trashedIDs
        XCTAssertTrue(trashed.isEmpty)
    }

    @MainActor
    func testNewDestinationClearsCompletionEvenWhenListingFails() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = source(meeting(folder: root))
        let service = DriveViewModelService()
        let model = GoogleDriveBackupViewModel(
            account: try connectedAccount(transport: DriveStubTransport()), service: service)
        model.prepare { [source] in [source] }
        try await waitForIdle(model)
        model.upload()
        try await waitForIdle(model)
        XCTAssertEqual(model.completed.count, 1)
        model.createFolder(name: "Another destination")
        try await waitForIdle(model)
        XCTAssertTrue(model.completed.isEmpty)
        XCTAssertEqual(model.destination.id, "new-destination")
        XCTAssertNotNil(model.errorMessage)
        await model.close()
    }

    @MainActor
    private func waitForIdle(_ model: GoogleDriveBackupViewModel) async throws {
        for _ in 0..<500 {
            if !model.isBusy { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Backup operation did not settle")
    }

    @MainActor
    func testCancellingUploadKeepsPreviewForRetryAndCloseOnlyRemovesStaging() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let source = source(meeting(folder: root))
        let model = GoogleDriveBackupViewModel(
            account: try connectedAccount(transport: DriveStubTransport()),
            service: DriveViewModelService(blockUploads: true))
        model.prepare { [source] in [source] }
        try await waitForIdle(model)
        let stagedFolder = try XCTUnwrap(model.snapshots.first?.folder)
        model.upload()
        for _ in 0..<100 where !model.isUploading { await Task.yield() }
        model.cancel()
        try await waitForIdle(model)
        XCTAssertFalse(model.isUploading)
        XCTAssertTrue(model.completed.isEmpty)
        XCTAssertEqual(model.snapshots.count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stagedFolder.path))
        await model.close()
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagedFolder.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: root.path))
    }

    func testRestoreRoundTripWithAndWithoutAudioAndRepeatImport() async throws {
        for audio in [true, false] {
            let root = try temporaryFolder()
            defer { try? FileManager.default.removeItem(at: root) }
            var row = meeting(folder: root)
            var playback = Data(repeating: 37, count: 4 * 1024 * 1024)
            playback.append(81)
            if audio {
                let url = root.appendingPathComponent("meeting-playback.m4a")
                try playback.write(to: url)
                row.filePath = url.path
            }
            let preparer = MeetingDriveBackupPreparer()
            let result = PromptResult(transcriptionId: row.id, promptName: "Summary",
                promptContent: "Summarize", content: "Saved output")
            let snapshots = try await preparer.prepare([
                MeetingDriveBackupSource(projection: source(row).projection, promptResults: [result])
            ])
            let transport = DriveStubTransport()
            try await transport.serve(snapshots[0])
            await preparer.cleanup(snapshots)
            let service = GoogleDriveBackupService(account: try connectedAccount(transport: transport), transport: transport)
            let database = try DatabaseManager()
            let repository = TranscriptionRepository(dbQueue: database.dbQueue)
            let results = PromptResultRepository(dbQueue: database.dbQueue)
            let target = root.appendingPathComponent("library")
            let preview = try await service.previewRestore(folder: "backup", identity: testIdentity)
            XCTAssertFalse(preview.legacy)
            XCTAssertEqual(preview.title, row.fileName)
            XCTAssertEqual(preview.files.contains("meeting-playback.m4a"), audio)
            XCTAssertEqual(try repository.count(), 0)
            try await service.restore(preview, repository: repository, root: target)
            let saved = try XCTUnwrap(repository.fetch(id: row.id))
            XCTAssertEqual(try results.fetchAll(transcriptionId: row.id).first?.content, result.content)
            XCTAssertEqual(saved.cleanTranscript, row.cleanTranscript)
            XCTAssertEqual(saved.userNotes, row.userNotes)
            XCTAssertEqual(saved.filePath != nil, audio)
            let folder = try XCTUnwrap(saved.meetingArtifactFolderPath)
            XCTAssertTrue(folder.hasPrefix(target.path + "/"))
            if let path = saved.filePath {
                XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), playback)
            }
            do {
                try await service.restore(preview, repository: repository, root: target)
                XCTFail("Duplicate restore succeeded")
            } catch GoogleDriveError.message(let message) {
                XCTAssertTrue(message.contains("already"))
            }
            XCTAssertEqual(try repository.count(), 1)
            XCTAssertEqual(try repository.fetch(id: row.id)?.meetingArtifactFolderPath, folder)
        }
    }

    func testRestoreRoundTripKeepsLegacyPlaybackAudio() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let playback = Data("legacy playback".utf8)
        let url = root.appendingPathComponent("meeting.m4a")
        try playback.write(to: url)
        var row = meeting(folder: root)
        row.filePath = url.path
        let preparer = MeetingDriveBackupPreparer()
        let snapshots = try await preparer.prepare([source(row)])
        XCTAssertTrue(snapshots[0].files.contains { $0.relativePath == "meeting.m4a" })
        let transport = DriveStubTransport()
        try await transport.serve(snapshots[0])
        let service = GoogleDriveBackupService(account: try connectedAccount(transport: transport), transport: transport)
        let repository = try TranscriptionRepository(dbQueue: DatabaseManager().dbQueue)
        let preview = try await service.previewRestore(folder: "backup", identity: testIdentity)
        XCTAssertTrue(preview.files.contains("meeting.m4a"))
        XCTAssertFalse(preview.playbackNotBackedUp)
        try await service.restore(preview, repository: repository, root: root.appendingPathComponent("library"))
        let path = try XCTUnwrap(repository.fetch(id: row.id)?.filePath)
        XCTAssertEqual(URL(fileURLWithPath: path).lastPathComponent, "meeting.m4a")
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), playback)

        // The checksum list names the file, so a missing or altered copy is damage.
        try await transport.serve(snapshots[0], excluding: "meeting.m4a")
        await assertPreviewRejected(service, "A lost legacy playback file was accepted")
        try await transport.serve(snapshots[0])
        await transport.change("meeting.m4a")
        await assertPreviewRejected(service, "An altered legacy playback file was accepted")
        await preparer.cleanup(snapshots)
    }

    func testRestoreAcceptsOlderBackupMadeWithoutLegacyPlaybackAudio() async throws {
        for withoutChecksums in [false, true] {
            let root = try temporaryFolder()
            defer { try? FileManager.default.removeItem(at: root) }
            let microphone = Data("raw microphone".utf8)
            try microphone.write(to: root.appendingPathComponent("microphone.m4a"))
            // Older versions named meeting.m4a in the manifest but never copied it.
            // Leaving the file out of the source folder produces the same backup.
            var row = meeting(folder: root)
            row.filePath = root.appendingPathComponent("meeting.m4a").path
            let preparer = MeetingDriveBackupPreparer()
            let snapshots = try await preparer.prepare([source(row)])
            let transport = DriveStubTransport()
            try await transport.serve(snapshots[0], legacy: withoutChecksums)
            let service = GoogleDriveBackupService(
                account: try connectedAccount(transport: transport), transport: transport)
            let repository = try TranscriptionRepository(dbQueue: DatabaseManager().dbQueue)
            let preview = try await service.previewRestore(folder: "backup", identity: testIdentity)
            XCTAssertTrue(preview.playbackNotBackedUp)
            XCTAssertFalse(preview.files.contains("meeting.m4a"))
            try await service.restore(preview, repository: repository, root: root.appendingPathComponent("library"))
            let saved = try XCTUnwrap(repository.fetch(id: row.id))
            XCTAssertNil(saved.filePath)
            XCTAssertEqual(saved.cleanTranscript, row.cleanTranscript)
            let folder = URL(fileURLWithPath: try XCTUnwrap(saved.meetingArtifactFolderPath))
            XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("microphone.m4a")), microphone)

            // The exception covers only the playback file those versions left out.
            try await transport.serve(snapshots[0], excluding: "microphone.m4a", legacy: withoutChecksums)
            await assertPreviewRejected(service, "A lost microphone track was accepted")
            await preparer.cleanup(snapshots)
        }
    }

    func testRestoreRejectsBackupMissingCurrentPlaybackAudio() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        var row = meeting(folder: root)
        row.filePath = root.appendingPathComponent("meeting-playback.m4a").path
        let preparer = MeetingDriveBackupPreparer()
        let snapshots = try await preparer.prepare([source(row)])
        let transport = DriveStubTransport()
        let service = GoogleDriveBackupService(account: try connectedAccount(transport: transport), transport: transport)
        for withoutChecksums in [false, true] {
            try await transport.serve(snapshots[0], legacy: withoutChecksums)
            await assertPreviewRejected(service, "A backup without its playback file was accepted")
        }
        await preparer.cleanup(snapshots)
    }

    func testOnlyMeetingsWithLegacyPlaybackAreBackedUpAgain() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = try TranscriptionRepository(dbQueue: DatabaseManager().dbQueue)
        var rows: [String: Transcription] = [:]
        for name in ["meeting.m4a", "meeting-playback.m4a"] {
            let folder = root.appendingPathComponent(name + "-session")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("audio".utf8).write(to: folder.appendingPathComponent(name))
            var row = meeting(folder: folder)
            row.filePath = folder.appendingPathComponent(name).path
            try repository.save(row)
            rows[name] = try XCTUnwrap(repository.fetch(id: row.id))
        }
        let account = try connectedAccount(transport: DriveStubTransport())
        let uploader = DriveViewModelService()
        let queueURL = root.appendingPathComponent("queue.json")
        let queue = GoogleDriveAutomaticBackup(queueURL: queueURL, account: account, uploader: uploader)
        let now = Date()
        try await queue.enable(
            identity: testIdentity, destination: .init(id: "folder", name: "Meetings"), now: now.addingTimeInterval(-60))
        // Receipts from a version that did not copy meeting.m4a.
        try await queue.discover(rows.values.map {
            .init(id: $0.id, title: $0.fileName,
                revision: "\($0.updatedAt.timeIntervalSinceReferenceDate)|\(Date.distantPast.timeIntervalSinceReferenceDate)",
                changedAt: $0.updatedAt)
        })
        let sources = Dictionary(uniqueKeysWithValues: rows.values.map { ($0.id, source($0)) })
        for _ in rows { _ = try await queue.uploadNext(now: now) { sources[$0] } }
        let before = try await queue.status()
        XCTAssertEqual(before.entries.map(\.phase), [.uploaded, .uploaded])

        let updated = GoogleDriveAutomaticBackup(queueURL: queueURL, account: account, uploader: uploader)
        _ = try await updated.poll(repository: repository, now: now)
        let after = try await updated.status()
        XCTAssertEqual(after.records[try XCTUnwrap(rows["meeting.m4a"]?.id)]?.phase, .pending)
        XCTAssertEqual(after.records[try XCTUnwrap(rows["meeting-playback.m4a"]?.id)]?.phase, .uploaded)

        // One new upload settles it; later scans must not queue the meeting again.
        _ = try await updated.uploadNext(now: now) { sources[$0] }
        let rescanned = try await updated.poll(repository: repository, now: now.addingTimeInterval(61))
        XCTAssertTrue(rescanned.scanned)
        XCTAssertFalse(rescanned.hasWork)
        let calls = await uploader.calls
        XCTAssertEqual(calls.count, 3)
        XCTAssertEqual(calls.last, rows["meeting.m4a"]?.id)
    }

    private func assertPreviewRejected(
        _ service: GoogleDriveBackupService, _ message: String, line: UInt = #line
    ) async {
        do {
            _ = try await service.previewRestore(folder: "backup", identity: testIdentity)
            XCTFail(message, line: line)
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("incomplete, damaged or changed"), line: line)
        }
    }

    func testRestoreRollsBackWhenPromptIDAlreadyExists() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let database = try DatabaseManager()
        let repo = TranscriptionRepository(dbQueue: database.dbQueue)
        let prompts = PromptResultRepository(dbQueue: database.dbQueue)
        let existing = meeting(folder: root)
        try repo.save(existing)
        let original = PromptResult(transcriptionId: existing.id, promptName: "Summary",
            promptContent: "Summarize", content: "Original")
        try prompts.save(original)
        let row = meeting(folder: root)
        var conflict = original
        conflict.transcriptionId = row.id
        conflict.content = "Replacement"
        let preparer = MeetingDriveBackupPreparer()
        let snapshots = try await preparer.prepare([
            MeetingDriveBackupSource(projection: source(row).projection, promptResults: [conflict])
        ])
        let transport = DriveStubTransport()
        try await transport.serve(snapshots[0])
        await preparer.cleanup(snapshots)
        let service = GoogleDriveBackupService(account: try connectedAccount(transport: transport), transport: transport)
        let preview = try await service.previewRestore(folder: "backup", identity: testIdentity)
        let target = root.appendingPathComponent("library")
        do {
            try await service.restore(preview, repository: repo, root: target)
            XCTFail("Conflicting result was accepted")
        } catch {
            XCTAssertNil(try repo.fetch(id: row.id))
            XCTAssertEqual(try prompts.fetchAll(transcriptionId: existing.id).first?.content, "Original")
            let visible = try FileManager.default.contentsOfDirectory(atPath: target.path).filter { !$0.hasPrefix(".") }
            XCTAssertTrue(visible.isEmpty)
        }
    }

    func testIncompleteAndInterruptedRestoreNeverPublishes() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let row = meeting(folder: root)
        let preparer = MeetingDriveBackupPreparer()
        let snapshots = try await preparer.prepare([source(row)])
        let transport = DriveStubTransport()
        let service = GoogleDriveBackupService(account: try connectedAccount(transport: transport), transport: transport)
        let repository = try TranscriptionRepository(dbQueue: DatabaseManager().dbQueue)
        let target = root.appendingPathComponent("library")
        try await transport.serve(snapshots[0], legacy: true)
        let older = try await service.previewRestore(folder: "backup", identity: testIdentity)
        XCTAssertTrue(older.legacy)
        try await transport.serve(snapshots[0], excluding: "transcript.json")
        do {
            _ = try await service.previewRestore(folder: "backup", identity: testIdentity)
            XCTFail("Incomplete backup accepted")
        } catch is GoogleDriveError {}
        try await transport.serve(snapshots[0])
        await transport.changeTranscript()
        do {
            _ = try await service.previewRestore(folder: "backup", identity: testIdentity)
            XCTFail("A mixed revision was accepted")
        } catch is GoogleDriveError {}
        try await transport.serve(snapshots[0])
        let preview = try await service.previewRestore(folder: "backup", identity: testIdentity)
        for interrupt in [true, false] {
            await transport.breakDownload(interrupt: interrupt)
            do {
                try await service.restore(preview, repository: repository, root: target)
                XCTFail("Invalid download accepted")
            } catch {
                XCTAssertTrue(interrupt ? error is CancellationError : error is GoogleDriveError)
            }
            XCTAssertNil(try repository.fetch(id: row.id))
        }
        try await transport.serve(snapshots[0])
        try await service.restore(preview, repository: repository, root: target)
        XCTAssertEqual(try repository.count(), 1)
        await preparer.cleanup(snapshots)
    }

    func testRunningRestoreStaysInsideRecordingsRootAndIsIgnoredByLibraryScans() async throws {
        let fm = FileManager.default
        let root = try temporaryFolder()
        // Like a volume root's parent: Sotto may write to the recordings folder but not beside it.
        let parent = root.appendingPathComponent("volumes", isDirectory: true)
        let target = parent.appendingPathComponent("recordings", isDirectory: true)
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: parent.path)
        defer {
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: parent.path)
            try? fm.removeItem(at: root)
        }
        var row = meeting(folder: root)
        let audio = root.appendingPathComponent("meeting-playback.m4a")
        try Data([1, 2, 3]).write(to: audio)
        row.filePath = audio.path
        let preparer = MeetingDriveBackupPreparer()
        let snapshots = try await preparer.prepare([source(row)])
        let transport = DriveStubTransport()
        try await transport.serve(snapshots[0])
        await preparer.cleanup(snapshots)
        let service = GoogleDriveBackupService(account: try connectedAccount(transport: transport), transport: transport)
        let database = root.appendingPathComponent("library.db").path
        let repository = try TranscriptionRepository(dbQueue: DatabaseManager(path: database).dbQueue)
        let preview = try await service.previewRestore(folder: "backup", identity: testIdentity)
        let scanned = expectation(description: "Library scanned during the download")
        await transport.beforeTranscriptDownload {
            let staged = try FileManager.default.contentsOfDirectory(atPath: target.path)
            XCTAssertEqual(staged.count, 1)
            XCTAssertTrue(staged.allSatisfy { $0.hasPrefix(".drive-restore-") })
            DriveRestoreStaging.removeStale(in: target)
            XCTAssertEqual(try MeetingRecordingLockFileStore().discoverAnySessions(meetingsRoot: target).count, 0)
            let report = try LibraryIntegrity.check(databasePath: database, recordingsRoot: target)
            XCTAssertTrue(report.findings.isEmpty)
            XCTAssertEqual(report.protectedCount, 0)
            try TranscriptionAssetCleanup.clearManagedMeetingAudio(under: target.path, repository: repository)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path).filter {
                $0.hasPrefix(".drive-restore-")
            }, staged)
            scanned.fulfill()
        }

        try await service.restore(preview, repository: repository, root: target)

        await fulfillment(of: [scanned], timeout: 0)
        let saved = try XCTUnwrap(repository.fetch(id: row.id))
        let folder = try XCTUnwrap(saved.meetingArtifactFolderPath)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: XCTUnwrap(saved.filePath))), Data([1, 2, 3]))
        XCTAssertEqual(
            try fm.contentsOfDirectory(atPath: target.path).filter { $0 != MeetingMediaMutationLease.lockFileName },
            [URL(fileURLWithPath: folder).lastPathComponent])
        XCTAssertFalse(fm.fileExists(atPath: folder + "/" + DriveRestoreStaging.ownerFileName))
    }

    func testFailedRestoreLeavesNoStagingFolder() async throws {
        let root = try temporaryFolder()
        defer { try? FileManager.default.removeItem(at: root) }
        let preparer = MeetingDriveBackupPreparer()
        let snapshots = try await preparer.prepare([source(meeting(folder: root))])
        let transport = DriveStubTransport()
        try await transport.serve(snapshots[0])
        await preparer.cleanup(snapshots)
        let service = GoogleDriveBackupService(account: try connectedAccount(transport: transport), transport: transport)
        let repository = try TranscriptionRepository(dbQueue: DatabaseManager().dbQueue)
        let target = root.appendingPathComponent("library")
        let preview = try await service.previewRestore(folder: "backup", identity: testIdentity)
        await transport.breakDownload(interrupt: true)
        do {
            try await service.restore(preview, repository: repository, root: target)
            XCTFail("Interrupted download accepted")
        } catch is CancellationError {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path), [])
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path).contains {
            $0.hasPrefix(".drive-restore-")
        })
    }

    private func temporaryFolder() throws -> URL {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(
            "DriveTests-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
    private func meeting(folder: URL) -> Transcription {
        Transcription(
            fileName: "Meeting", meetingArtifactFolderPath: folder.path,
            cleanTranscript: "Current transcript", status: .completed, sourceType: .meeting, userNotes: "Notes")
    }
    private func source(_ row: Transcription) -> MeetingDriveBackupSource {
        MeetingDriveBackupSource(
            projection: .init(
                automaticTranscription: row,
                attribution: SpeakerAttributionResolver.resolve(transcription: row), correctionsApplied: false),
            promptResults: [])
    }
    private func connectedAccount(
        transport: DriveStubTransport, store: DriveTestStore = DriveTestStore()
    ) throws -> GoogleDriveAccount {
        let value: [String: Any] = [
            "accessToken": "access-token", "refreshToken": "refresh-token",
            "expiresAt": Date().addingTimeInterval(3600).timeIntervalSinceReferenceDate,
            "identity": ["permissionID": "owner", "email": "owner@example.test"],
        ]
        try store.setString(
            String(decoding: JSONSerialization.data(withJSONObject: value), as: UTF8.self), forKey: "credential")
        return GoogleDriveAccount(store: store, transport: transport)
    }
    private func uploadSnapshot(root: URL, size: Int) throws -> MeetingDriveBackupSnapshot {
        let url = root.appendingPathComponent("meeting-playback.m4a")
        let data = Data((0..<size).map { UInt8($0 % 251) })
        try data.write(to: url)
        return MeetingDriveBackupSnapshot(
            id: UUID(), title: "Test", folder: root,
            files: [MeetingDriveBackupFile(relativePath: url.lastPathComponent, url: url, size: Int64(data.count))])
    }
}

private final class DriveTestStore: KeyValueStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [String: String] = [:]
    private var readsFail = false
    var failReads: Bool {
        get { lock.withLock { readsFail } }
        set { lock.withLock { readsFail = newValue } }
    }
    func getString(_ key: String) throws -> String? {
        try lock.withLock {
            if readsFail { throw KeychainError(status: errSecInteractionNotAllowed) }
            return values[key]
        }
    }
    func setString(_ value: String, forKey key: String) throws { lock.withLock { values[key] = value } }
    func delete(_ key: String) throws { _ = lock.withLock { values.removeValue(forKey: key) } }
}

private actor DriveStubTransport: GoogleDriveTransport {
    struct Resource { let parent: String; let mimeType: String }
    struct Session { let id: String; let parent: String; var bytes = Data() }
    var generated = 0
    var createdFolders = 0
    var finishedUploads: [Data] = []
    var probes = 0
    private var remote: [String: Data] = [:]
    private var interruptDownload: Bool?
    func serve(_ snapshot: MeetingDriveBackupSnapshot, excluding: String? = nil, legacy: Bool = false) throws {
        interruptDownload = nil
        remote = [:]
        for file in snapshot.files where file.relativePath != excluding && !file.relativePath.contains("/") {
            remote[file.relativePath] = try Data(contentsOf: file.url)
        }
        if legacy {
            var manifest = try XCTUnwrap(JSONSerialization.jsonObject(
                with: XCTUnwrap(remote["manifest.json"])) as? [String: Any])
            manifest["driveSHA256"] = nil
            remote["manifest.json"] = try JSONSerialization.data(withJSONObject: manifest)
        }
    }
    func changeTranscript() { remote["transcript.json"]?.append(32) }
    func change(_ name: String) { remote[name]?.append(32) }
    func breakDownload(interrupt: Bool) { interruptDownload = interrupt }

    var requestCount = 0
    var rootLookups = 0
    var rootCreateHadParents: [Bool] = []
    var createdUploadMetadataKeys: [Set<String>] = []
    var updatedUploadMetadataKeys: [Set<String>] = []
    var tokenStatus: Int?
    var failIDReservationRequest = false
    var rejectedContentReason: String?
    var trashedIDs: [String] = []
    var resources: [String: Resource] = [:]
    var sessions: [String: Session] = [:]
    var loseFolder = false
    var loseChunk = false
    private var transcriptDownloadHook: (@Sendable () throws -> Void)?
    func beforeTranscriptDownload(_ hook: @escaping @Sendable () throws -> Void) { transcriptDownloadHook = hook }
    private var isOffline = false
    func setOffline(_ enabled: Bool) { isOffline = enabled }
    func loseNextFolderResponse() { loseFolder = true }
    func loseNextChunkResponse() { loseChunk = true }
    func setTokenStatus(_ status: Int?) { tokenStatus = status }
    func failIDReservation() { failIDReservationRequest = true }
    func rejectContentUploads(reason: String) { rejectedContentReason = reason }
    func moveBackupFolder(to parent: String) {
        if let item = resources.first(where: { $0.value.mimeType == "application/vnd.google-apps.folder" }) {
            resources[item.key] = Resource(parent: parent, mimeType: item.value.mimeType)
        }
    }
    func moveUploadedFile(to parent: String) {
        if let item = resources.first(where: { $0.value.mimeType == "audio/mp4" }) {
            resources[item.key] = Resource(parent: parent, mimeType: item.value.mimeType)
        }
    }
    func moveNestedFolder(to parent: String) {
        if let item = resources.first(where: {
            $0.value.mimeType == "application/vnd.google-apps.folder" && $0.value.parent.hasPrefix("id")
        }) {
            resources[item.key] = Resource(parent: parent, mimeType: item.value.mimeType)
        }
    }

    func send(_ request: URLRequest) async throws -> GoogleDriveResponse {
        requestCount += 1
        if isOffline { throw URLError(.notConnectedToInternet) }
        let url = try XCTUnwrap(request.url)
        if !remote.isEmpty {
            let names = remote.keys.sorted()
            if url.path.hasSuffix("/files") {
                let items: [[String: String]] = names.enumerated().map { index, name in
                    let bytes = remote[name]!
                    return ["id": "file\(index)", "name": name, "size": String(bytes.count),
                        "sha256Checksum": SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()]
                }
                return try json(["files": items])
            }
            let index = try XCTUnwrap(Int(url.lastPathComponent.dropFirst(4)))
            let name = names[index]
            var bytes = try XCTUnwrap(remote[name])
            if name == "transcript.json" { try transcriptDownloadHook?() }
            if name == "transcript.json", let interruptDownload {
                if interruptDownload { throw CancellationError() }
                bytes[0] ^= 1
            }
            let header = try XCTUnwrap(request.value(forHTTPHeaderField: "Range"))
            let range = header.dropFirst(6).split(separator: "-").compactMap { Int($0) }
            guard header.hasPrefix("bytes="), range.count == 2, range[0] <= range[1],
                range[1] < bytes.count, range[1] - range[0] < 4 * 1024 * 1024
            else { throw GoogleDriveError.http(416) }
            return .init(data: bytes.subdata(in: range[0]..<(range[1] + 1)), status: 206)
        }
        if url.path == "/token" {
            if let tokenStatus { return .init(data: Data(), status: tokenStatus) }
            return try json([
                "access_token": "access-token", "refresh_token": "refresh-token", "expires_in": 3600,
                "scope": GoogleDriveAccount.scope,
            ])
        }
        if url.path == "/revoke" { return .init(data: Data(), status: 200) }
        if url.path.hasSuffix("/about") {
            return try json(["user": ["emailAddress": "owner@example.test", "permissionId": "owner"]])
        }
        if url.path.hasSuffix("/files/root") { rootLookups += 1; return try json(["id": "real-root-id"]) }
        if url.path.hasSuffix("generateIds") {
            if failIDReservationRequest {
                failIDReservationRequest = false
                let body = Data(#"{"error":{"errors":[{"reason":"notFound"}]}}"#.utf8)
                return .init(data: body, status: 404)
            }
            generated += 1
            return try json(["ids": ["id\(generated)"]])
        }
        if url.path.hasPrefix("/upload/") {
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            if let sessionID = query.first(where: { $0.name == "upload_id" })?.value {
                if let rejectedContentReason {
                    let body: [String: Any] = [
                        "error": ["message": "private-response-message", "errors": [["reason": rejectedContentReason]]]
                    ]
                    return .init(data: try JSONSerialization.data(withJSONObject: body), status: 403)
                }
                var session = try XCTUnwrap(sessions[sessionID])
                let range = request.value(forHTTPHeaderField: "Content-Range") ?? ""
                let total = Int64(range.split(separator: "/").last ?? "0") ?? 0
                if range.hasPrefix("bytes */") {
                    probes += 1
                } else {
                    let start = Int64(range.dropFirst(6).split(separator: "-").first ?? "-1")
                    XCTAssertEqual(start, Int64(session.bytes.count))
                    session.bytes.append(request.httpBody ?? Data())
                    sessions[sessionID] = session
                    if loseChunk { loseChunk = false; throw URLError(.networkConnectionLost) }
                }
                if Int64(session.bytes.count) == total {
                    resources[session.id] = Resource(parent: session.parent, mimeType: "audio/mp4")
                    finishedUploads.append(session.bytes)
                    return try json(["id": session.id])
                }
                return .init(
                    data: Data(), status: 308,
                    headers: session.bytes.isEmpty ? [:] : ["range": "bytes=0-\(session.bytes.count - 1)"])
            }
            let body = try XCTUnwrap(
                try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
            if request.httpMethod == "POST" {
                createdUploadMetadataKeys.append(Set(body.keys))
                if body["trashed"] != nil {
                    return .init(
                        data: Data(#"{"error":{"errors":[{"reason":"fieldNotWritable"}]}}"#.utf8), status: 403)
                }
            } else {
                updatedUploadMetadataKeys.append(Set(body.keys))
            }
            let id = body["id"] as? String ?? url.lastPathComponent
            let parent = (body["parents"] as? [String])?.first ?? resources[id]?.parent ?? "destination"
            let sessionID = "s\(sessions.count)"
            sessions[sessionID] = Session(id: id, parent: parent)
            return .init(
                data: Data(), status: 200,
                headers: ["Location": "https://www.googleapis.com/upload/drive/v3/files?upload_id=\(sessionID)"])
        }
        if url.path.hasSuffix("/files") && request.httpMethod == "GET" {
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let isRootQuery = query.first(where: { $0.name == "q" })?.value?.contains("'root' in parents") == true
            if isRootQuery {
                let children = resources.filter { $0.value.parent == "root" }.map {
                    ["id": $0.key, "name": $0.key, "mimeType": $0.value.mimeType]
                }
                return try json(["files": children])
            }
        }
        if request.httpMethod == "POST" {
            let body = try XCTUnwrap(
                try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
            let id = try XCTUnwrap(body["id"] as? String)
            if body["mimeType"] as? String == "application/vnd.google-apps.folder",
                body["parents"] == nil
            {
                rootCreateHadParents.append(false)
            } else if body["mimeType"] as? String == "application/vnd.google-apps.folder",
                (body["parents"] as? [String])?.first == "root"
            {
                rootCreateHadParents.append(true)
            }
            resources[id] = Resource(
                parent: (body["parents"] as? [String])?.first ?? "root",
                mimeType: body["mimeType"] as? String ?? "")
            createdFolders += 1
            if loseFolder { loseFolder = false; throw URLError(.networkConnectionLost) }
            return try json(["id": id])
        }
        let id = url.lastPathComponent
        if request.httpMethod == "PATCH" {
            let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
            if body?["trashed"] as? Bool == true { trashedIDs.append(id) }
            return try json(["id": id])
        }
        if let resource = resources[id] {
            return try json(["parents": [resource.parent], "mimeType": resource.mimeType, "trashed": false])
        }
        return .init(data: Data(), status: 404)
    }
    private func json(_ value: [String: Any]) throws -> GoogleDriveResponse {
        .init(data: try JSONSerialization.data(withJSONObject: value), status: 200)
    }
}

private actor DriveViewModelService: GoogleDriveBackingUp {
    func previewRestore(folder: String, identity: GoogleDriveIdentity) async throws -> DriveRestorePreview {
        throw GoogleDriveError.http(404)
    }
    func restore(_ preview: DriveRestorePreview, repository: TranscriptionRepositoryProtocol, root: URL) async throws {
        throw GoogleDriveError.http(404)
    }

    var failOnce: UUID?
    let blockUploads: Bool
    var calls: [UUID] = []
    var identities: [GoogleDriveIdentity] = []
    init(failOnce: UUID? = nil, blockUploads: Bool = false) {
        self.failOnce = failOnce
        self.blockUploads = blockUploads
    }
    func folders(parent: String, identity: GoogleDriveIdentity) async throws -> [GoogleDriveFolder] {
        if parent == "new-destination" { throw GoogleDriveError.http(503) }
        return []
    }
    func createFolder(name: String, parent: String, identity: GoogleDriveIdentity) async throws -> GoogleDriveFolder {
        GoogleDriveFolder(id: "new-destination", name: name)
    }
    func upload(
        _ snapshot: MeetingDriveBackupSnapshot, to destination: GoogleDriveFolder, identity: GoogleDriveIdentity,
        progress: @escaping @Sendable (GoogleDriveBackupProgress) async -> Void
    ) async throws {
        calls.append(snapshot.id)
        identities.append(identity)
        if blockUploads {
            do { try await Task.sleep(for: .seconds(60)) } catch { throw URLError(.cancelled) }
        }
        if failOnce == snapshot.id {
            failOnce = nil
            throw GoogleDriveError.http(503)
        }
        try Task.checkCancellation()
    }
}
