import XCTest
@testable import SottoCore
@testable import SottoViewModels

final class TranscriptionDeletionCleanupTests: XCTestCase {
    override func setUpWithError() throws {
        try AppPaths.ensureDirectories()
    }

    func testMeetingDeletionRemovesSessionFolder() throws {
        let folderURL = try makeTemporaryManagedMeetingFolder()

        let mixedURL = folderURL.appendingPathComponent("meeting-playback.m4a")
        let micURL = folderURL.appendingPathComponent("microphone-raw.m4a")
        FileManager.default.createFile(atPath: mixedURL.path, contents: Data("mix".utf8))
        FileManager.default.createFile(atPath: micURL.path, contents: Data("mic".utf8))

        let transcription = Transcription(
            fileName: "Meeting.m4a",
            filePath: mixedURL.path,
            status: .completed,
            sourceType: .meeting
        )

        try TranscriptionDeletionCleanup.removeOwnedAssets(for: transcription)

        XCTAssertFalse(FileManager.default.fileExists(atPath: folderURL.path))
    }

    func testMeetingDeletionRefusesLockedAwaitingTranscriptionFolder() throws {
        let folderURL = try makeTemporaryManagedMeetingFolder()
        defer { try? FileManager.default.removeItem(at: folderURL) }

        let mixedURL = folderURL.appendingPathComponent("meeting-playback.m4a")
        XCTAssertTrue(FileManager.default.createFile(atPath: mixedURL.path, contents: Data("mix".utf8)))
        try MeetingRecordingLockFileStore().write(
            MeetingRecordingLockFile(
                sessionId: UUID(),
                startedAt: Date(timeIntervalSince1970: 1_700_000_000),
                pid: 99,
                displayName: "Queued Meeting",
                state: .awaitingTranscription
            ),
            folderURL: folderURL
        )

        let transcription = Transcription(
            fileName: "Queued Meeting",
            filePath: mixedURL.path,
            status: .processing,
            sourceType: .meeting
        )

        XCTAssertThrowsError(try TranscriptionDeletionCleanup.removeOwnedAssets(for: transcription))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folderURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: mixedURL.path))
    }

    func testRemoveOwnedMeetingAudioReturnsTrueForStaleManagedPath() throws {
        let folderURL = try makeTemporaryManagedMeetingFolder()
        let missingAudioURL = folderURL.appendingPathComponent("meeting-playback.m4a")

        let transcription = Transcription(
            fileName: "Meeting.m4a",
            filePath: missingAudioURL.path,
            status: .completed,
            sourceType: .meeting
        )

        let removed = try TranscriptionDeletionCleanup.removeOwnedMeetingAudio(for: transcription)

        XCTAssertTrue(removed)
    }

    func testDetachMeetingAudioRemovesAudioBeforeRepositoryUpdate() throws {
        let folderURL = try makeTemporaryManagedMeetingFolder()
        defer { try? FileManager.default.removeItem(at: folderURL) }

        let mixedURL = folderURL.appendingPathComponent("meeting-playback.m4a")
        XCTAssertTrue(FileManager.default.createFile(atPath: mixedURL.path, contents: Data("mix".utf8)))

        let transcription = Transcription(
            fileName: "Meeting",
            filePath: mixedURL.path,
            status: .completed,
            sourceType: .meeting
        )
        let repo = MockTranscriptionRepository()
        repo.transcriptions = [transcription]
        repo.updateFilePathError = NSError(domain: "test", code: 1)

        XCTAssertThrowsError(try TranscriptionAssetCleanup.detachOwnedMeetingAudio(
            for: transcription,
            repository: repo
        ))
        XCTAssertFalse(FileManager.default.fileExists(atPath: mixedURL.path))
        XCTAssertEqual(repo.transcriptions.first?.filePath, mixedURL.path)
        XCTAssertEqual(repo.transcriptions.first?.meetingArtifactFolderPath, folderURL.standardizedFileURL.path)
    }

    func testDetachMeetingAudioStoresArtifactFolderBeforeClearingAudioPath() throws {
        let folderURL = try makeTemporaryManagedMeetingFolder()
        defer { try? FileManager.default.removeItem(at: folderURL) }

        let mixedURL = folderURL.appendingPathComponent("meeting-playback.m4a")
        XCTAssertTrue(FileManager.default.createFile(atPath: mixedURL.path, contents: Data("mix".utf8)))

        let transcription = Transcription(
            fileName: "Meeting",
            filePath: mixedURL.path,
            status: .completed,
            sourceType: .meeting
        )
        let repo = MockTranscriptionRepository()
        repo.transcriptions = [transcription]

        let result = try TranscriptionAssetCleanup.detachOwnedMeetingAudio(
            for: transcription,
            repository: repo
        )

        XCTAssertTrue(result.detached)
        let fetched = try XCTUnwrap(repo.transcriptions.first)
        XCTAssertNil(fetched.filePath)
        XCTAssertEqual(fetched.meetingArtifactFolderPath, folderURL.standardizedFileURL.path)
        XCTAssertFalse(FileManager.default.fileExists(atPath: mixedURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folderURL.path))
    }

    func testDetachMeetingAudioRefusesProcessingMeeting() throws {
        let folderURL = try makeTemporaryManagedMeetingFolder()
        defer { try? FileManager.default.removeItem(at: folderURL) }

        let mixedURL = folderURL.appendingPathComponent("meeting-playback.m4a")
        XCTAssertTrue(FileManager.default.createFile(atPath: mixedURL.path, contents: Data("mix".utf8)))

        let transcription = Transcription(
            fileName: "Meeting",
            filePath: mixedURL.path,
            status: .processing,
            sourceType: .meeting
        )
        let repo = MockTranscriptionRepository()
        repo.transcriptions = [transcription]

        XCTAssertThrowsError(try TranscriptionAssetCleanup.detachOwnedMeetingAudio(
            for: transcription,
            repository: repo
        )) { error in
            guard case TranscriptionAssetCleanupError.meetingAudioFinalizationInProgress = error else {
                return XCTFail("Expected finalization-in-progress error, got \(error)")
            }
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: mixedURL.path))
        XCTAssertEqual(repo.transcriptions.first?.filePath, mixedURL.path)
        XCTAssertTrue(repo.updateFilePathCalls.isEmpty)
        XCTAssertTrue(repo.updateMeetingArtifactFolderPathCalls.isEmpty)
    }

    func testDetachMeetingAudioRefusesLockedErrorMeeting() throws {
        let folderURL = try makeTemporaryManagedMeetingFolder()
        defer { try? FileManager.default.removeItem(at: folderURL) }

        let mixedURL = folderURL.appendingPathComponent("meeting-playback.m4a")
        XCTAssertTrue(FileManager.default.createFile(atPath: mixedURL.path, contents: Data("mix".utf8)))
        try MeetingRecordingLockFileStore().write(
            MeetingRecordingLockFile(
                sessionId: UUID(),
                startedAt: Date(timeIntervalSince1970: 1_700_000_000),
                pid: 99,
                displayName: "Recovering Meeting",
                state: .awaitingTranscription
            ),
            folderURL: folderURL
        )

        let transcription = Transcription(
            fileName: "Meeting",
            filePath: mixedURL.path,
            status: .error,
            sourceType: .meeting
        )
        let repo = MockTranscriptionRepository()
        repo.transcriptions = [transcription]

        XCTAssertThrowsError(try TranscriptionAssetCleanup.detachOwnedMeetingAudio(
            for: transcription,
            repository: repo
        )) { error in
            guard case TranscriptionAssetCleanupError.meetingAudioFinalizationInProgress = error else {
                return XCTFail("Expected finalization-in-progress error, got \(error)")
            }
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: mixedURL.path))
        XCTAssertEqual(repo.transcriptions.first?.filePath, mixedURL.path)
        XCTAssertTrue(repo.updateFilePathCalls.isEmpty)
        XCTAssertTrue(repo.updateMeetingArtifactFolderPathCalls.isEmpty)
    }

    func testMeetingDeletionRemovesArtifactFolderAfterAudioWasDetached() throws {
        let folderURL = try makeTemporaryManagedMeetingFolder()
        try Data("notes".utf8).write(to: folderURL.appendingPathComponent("notes.md"))

        let transcription = Transcription(
            fileName: "Meeting",
            meetingArtifactFolderPath: folderURL.path,
            status: .completed,
            sourceType: .meeting
        )

        try TranscriptionDeletionCleanup.removeOwnedAssets(for: transcription)

        XCTAssertFalse(FileManager.default.fileExists(atPath: folderURL.path))
    }

    func testCleanupPreviewMatchesOwnedFilesAndPreservesExcludedPaths() throws {
        let folder = try makeTemporaryManagedMeetingFolder()
        let root = folder.deletingLastPathComponent()
        let repo = try TranscriptionRepository(dbQueue: DatabaseManager().dbQueue)
        let playback = folder.appendingPathComponent("meeting-playback.m4a")
        let mic = folder.appendingPathComponent("microphone-raw.m4a")
        let unrelated = folder.appendingPathComponent("personal.wav")
        let album = root.appendingPathComponent("album")
        try FileManager.default.createDirectory(at: album, withIntermediateDirectories: false)
        let song = album.appendingPathComponent("meeting.m4a")
        for file in [playback, mic, unrelated, song] { try Data([1, 2, 3]).write(to: file) }
        try repo.save(Transcription(fileName: "Standup", filePath: playback.path, status: .completed, sourceType: .meeting))
        let skipped = Transcription(fileName: "Missing", filePath: root.appendingPathComponent("missing/a.m4a").path,
                                    status: .completed, sourceType: .meeting)
        try repo.save(skipped)

        let preview = try TranscriptionAssetCleanup.previewMeetingAudio(under: root.path, repository: repo)
        XCTAssertEqual(preview.meetings.map(\.title), ["Standup"])
        XCTAssertEqual(preview.fileCount, 2)
        XCTAssertEqual(preview.estimatedBytes, 6)
        XCTAssertEqual(preview.excludedAudioCount, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: playback.path))
        try TranscriptionAssetCleanup.clearManagedMeetingAudio(under: root.path, repository: repo, reviewed: preview)
        XCTAssertFalse(FileManager.default.fileExists(atPath: playback.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: mic.path))
        XCTAssertEqual(try Data(contentsOf: unrelated), Data([1, 2, 3]))
        XCTAssertEqual(try Data(contentsOf: song), Data([1, 2, 3]))
        XCTAssertEqual(try repo.fetch(id: skipped.id)?.filePath, skipped.filePath)
    }

    func testReviewedCleanupRejectsNewLockAndChangedFilesBeforeRemoval() throws {
        let folder = try makeTemporaryManagedMeetingFolder()
        let root = folder.deletingLastPathComponent()
        let repo = MockTranscriptionRepository()
        let audio = folder.appendingPathComponent("meeting-playback.m4a")
        try Data([1]).write(to: audio)
        repo.transcriptions = [Transcription(fileName: "Call", filePath: audio.path, status: .completed, sourceType: .meeting)]
        let preview = try TranscriptionAssetCleanup.previewMeetingAudio(under: root.path, repository: repo)
        let lock = MeetingRecordingLockFileStore.lockFileURL(for: folder)
        try Data().write(to: lock)
        XCTAssertThrowsError(try TranscriptionAssetCleanup.clearManagedMeetingAudio(
            under: root.path, repository: repo, reviewed: preview))
        XCTAssertEqual(try Data(contentsOf: audio), Data([1]))
        try FileManager.default.removeItem(at: lock)
        let added = folder.appendingPathComponent("system-raw.m4a")
        try Data([2]).write(to: added)
        XCTAssertThrowsError(try TranscriptionAssetCleanup.clearManagedMeetingAudio(
            under: root.path, repository: repo, reviewed: preview))
        XCTAssertEqual(try Data(contentsOf: added), Data([2]))
        try FileManager.default.removeItem(at: added)
        try Data([3]).write(to: audio, options: .atomic)
        XCTAssertThrowsError(try TranscriptionAssetCleanup.clearManagedMeetingAudio(
            under: root.path, repository: repo, reviewed: preview))
        XCTAssertEqual(try Data(contentsOf: audio), Data([3]))
        XCTAssertEqual(repo.transcriptions.first?.filePath, audio.path)
    }

    func testBulkCleanupRequiresSessionAndFileOwnership() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let album = root.appendingPathComponent("album", isDirectory: true)
        let session = root.appendingPathComponent("legacy", isDirectory: true)
        for folder in [album, session] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let unrelated = [album.appendingPathComponent("song.wav"), album.appendingPathComponent("meeting.m4a"),
                         session.appendingPathComponent("personal.wav")]
        let playback = session.appendingPathComponent("meeting.m4a")
        let mic = session.appendingPathComponent("microphone.m4a")
        for url in unrelated + [playback, mic] { try Data([1]).write(to: url) }
        let repo = MockTranscriptionRepository()
        let meeting = Transcription(fileName: "Legacy", filePath: playback.path, status: .completed, sourceType: .meeting)
        repo.transcriptions = [meeting]
        let lock = MeetingRecordingLockFileStore.lockFileURL(for: session)
        try Data().write(to: lock)
        XCTAssertThrowsError(try TranscriptionAssetCleanup.clearManagedMeetingAudio(under: root.path, repository: repo))
        XCTAssertTrue(FileManager.default.fileExists(atPath: playback.path))
        try FileManager.default.removeItem(at: lock)
        XCTAssertEqual(try TranscriptionAssetCleanup.clearManagedMeetingAudio(under: root.path, repository: repo), [meeting.id])
        for url in unrelated { XCTAssertEqual(try Data(contentsOf: url), Data([1])) }
        for url in [playback, mic] { XCTAssertFalse(FileManager.default.fileExists(atPath: url.path)) }
    }

    func testBulkCleanupClearsSessionsOwnedOnlyByRecordingMetadata() throws {
        // Untranscribed sessions and rows already detached by a partial cleanup
        // have no Library audio path or manifest, but recording metadata.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = root.appendingPathComponent("orphan", isDirectory: true)
        try FileManager.default.createDirectory(at: session, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: session.appendingPathComponent(MeetingRecordingMetadata.fileName))
        let sources = ["microphone-raw.m4a", "system-raw.m4a"].map { session.appendingPathComponent($0) }
        let personal = session.appendingPathComponent("personal.wav")
        for url in sources + [personal] { try Data([1]).write(to: url) }

        try TranscriptionAssetCleanup.clearManagedMeetingAudio(
            under: root.path, repository: MockTranscriptionRepository())

        for url in sources { XCTAssertFalse(FileManager.default.fileExists(atPath: url.path)) }
        XCTAssertEqual(try Data(contentsOf: personal), Data([1]))
    }

    func testBulkMeetingAudioCleanupRefusesLockedFolderBeforeRemovingAudio() throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let healthyFolderURL = rootURL.appendingPathComponent("healthy", isDirectory: true)
        let lockedFolderURL = rootURL.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: healthyFolderURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: lockedFolderURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootURL) }

        let healthyAudioURL = healthyFolderURL.appendingPathComponent("meeting-playback.m4a")
        let lockedAudioURL = lockedFolderURL.appendingPathComponent("meeting-playback.m4a")
        XCTAssertTrue(FileManager.default.createFile(atPath: healthyAudioURL.path, contents: Data("mix".utf8)))
        XCTAssertTrue(FileManager.default.createFile(atPath: lockedAudioURL.path, contents: Data("mix".utf8)))
        try MeetingRecordingLockFileStore().write(
            MeetingRecordingLockFile(
                sessionId: UUID(),
                startedAt: Date(timeIntervalSince1970: 1_700_000_000),
                pid: 99,
                displayName: "Queued Meeting",
                state: .awaitingTranscription
            ),
            folderURL: lockedFolderURL
        )

        XCTAssertThrowsError(try TranscriptionAssetCleanup.removeManagedMeetingAudioFiles(under: rootURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: healthyAudioURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: lockedAudioURL.path))
    }

    func testBulkMeetingAudioCleanupThrowsWhenAudioRemovalFails() throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let failingFolderURL = rootURL.appendingPathComponent("failing", isDirectory: true)
        try FileManager.default.createDirectory(at: failingFolderURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootURL) }

        let failingAudioURL = failingFolderURL.appendingPathComponent("meeting-playback.m4a")
        XCTAssertTrue(FileManager.default.createFile(atPath: failingAudioURL.path, contents: Data("mix".utf8)))

        XCTAssertThrowsError(try TranscriptionAssetCleanup.removeManagedMeetingAudioFiles(
            under: rootURL.path,
            fileManager: ThrowingRemoveFileManager(failingURLs: [failingAudioURL])
        ))
        XCTAssertTrue(FileManager.default.fileExists(atPath: failingAudioURL.path))
    }

    func testPartialBulkCleanupDetachesOnlyRemovedAudioAndReportsFailure() throws {
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let root = sandbox.appendingPathComponent("recordings", isDirectory: true)
        let alias = sandbox.appendingPathComponent("alias", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
        let database = try DatabaseManager()
        let repository = TranscriptionRepository(dbQueue: database.dbQueue)
        var meetings: [Transcription] = []
        for name in ["first", "second", "already-missing"] {
            let folder = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let audio = folder.appendingPathComponent("meeting-playback.m4a")
            if name != "already-missing" {
                try Data("audio".utf8).write(to: audio)
            }
            let storedAudio = alias.appendingPathComponent(name, isDirectory: true)
                .appendingPathComponent(audio.lastPathComponent)
            let meeting = Transcription(
                fileName: name, filePath: storedAudio.path, status: .completed, sourceType: .meeting)
            try repository.save(meeting)
            meetings.append(meeting)
        }
        let fileManager = ThrowingRemoveFileManager(failingURLs: [], successfulRemovalLimit: 1)

        XCTAssertThrowsError(
            try TranscriptionAssetCleanup.clearManagedMeetingAudio(
                under: root.path, repository: repository, fileManager: fileManager
            )
        ) { error in
            guard case TranscriptionAssetCleanupError.removalFailed = error else {
                return XCTFail("Expected the removal error, got \(error)")
            }
        }
        let audit = try XCTUnwrap(repository.fetchRetentionAudit().first)
        XCTAssertEqual(audit.outcome, .manualPartial)
        XCTAssertEqual(audit.count, 1)
        let removedURL = try XCTUnwrap(fileManager.removedURLs.first)
        XCTAssertEqual(fileManager.removedURLs.count, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: removedURL.path))
        for meeting in meetings {
            let saved = try XCTUnwrap(repository.fetch(id: meeting.id))
            if meeting.fileName == removedURL.deletingLastPathComponent().lastPathComponent {
                XCTAssertNil(saved.filePath)
                XCTAssertEqual(saved.meetingArtifactFolderPath, alias.appendingPathComponent(meeting.fileName).path)
            } else {
                XCTAssertEqual(saved.filePath, meeting.filePath)
                if meeting.fileName != "already-missing" {
                    XCTAssertTrue(FileManager.default.fileExists(atPath: try XCTUnwrap(saved.filePath)))
                }
            }
        }
    }

    func testBulkCleanupReportsUnreadableFolderAndFileMetadata() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("session", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let audio = folder.appendingPathComponent("meeting-playback.m4a")
        try Data([1]).write(to: audio)
        let repo = MockTranscriptionRepository()
        repo.transcriptions = [Transcription(
            fileName: "Meeting", filePath: audio.path, status: .completed, sourceType: .meeting)]
        for directory in [root, folder] {
            let manager = MissingMetadataFileManager()
            manager.directory = directory
            XCTAssertThrowsError(try TranscriptionAssetCleanup.clearManagedMeetingAudio(
                under: root.path, repository: repo, fileManager: manager))
            XCTAssertEqual(repo.transcriptions.first?.filePath, audio.path)
            XCTAssertTrue(FileManager.default.fileExists(atPath: audio.path))
        }
    }

    func testSkippedAudioStaysAttachedWhileRemovedAliasIsCleared() throws {
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let root = sandbox.appendingPathComponent("recordings", isDirectory: true)
        let alias = sandbox.appendingPathComponent("alias", isDirectory: true)
        let folder = root.appendingPathComponent("session", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
        let audio = folder.appendingPathComponent("meeting-playback.m4a")
        try Data("audio".utf8).write(to: audio)
        let database = try DatabaseManager()
        let repository = TranscriptionRepository(dbQueue: database.dbQueue)
        let storedAudio = alias.appendingPathComponent("session", isDirectory: true)
            .appendingPathComponent(audio.lastPathComponent)
        let meeting = Transcription(
            fileName: "session", filePath: storedAudio.path, status: .completed, sourceType: .meeting)
        try repository.save(meeting)

        let missing = Transcription(
            fileName: "missing", filePath: folder.appendingPathComponent("missing.wav").path,
            status: .completed, sourceType: .meeting)
        try repository.save(missing)
        let hidden = folder.appendingPathComponent(".surviving.wav")
        try Data([1]).write(to: hidden)
        let skipped = Transcription(
            fileName: "skipped", filePath: hidden.path, status: .completed, sourceType: .meeting)
        try repository.save(skipped)
        XCTAssertThrowsError(try TranscriptionAssetCleanup.clearManagedMeetingAudio(
            under: root.path, repository: repository, fileManager: .default
        ))
        XCTAssertNil(try XCTUnwrap(repository.fetch(id: missing.id)).filePath)
        XCTAssertEqual(try repository.fetch(id: skipped.id)?.filePath, hidden.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: hidden.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: audio.path))
        XCTAssertNil(try XCTUnwrap(repository.fetch(id: meeting.id)).filePath)
    }

    func testSuccessfulBulkCleanupDetachesAudioStoredThroughFolderAlias() throws {
        let sandbox = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let root = sandbox.appendingPathComponent("recordings", isDirectory: true)
        let alias = sandbox.appendingPathComponent("alias", isDirectory: true)
        let folder = root.appendingPathComponent("session", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: sandbox) }
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: root)
        let audio = folder.appendingPathComponent("meeting-playback.m4a")
        try Data("audio".utf8).write(to: audio)
        let database = try DatabaseManager()
        let repository = TranscriptionRepository(dbQueue: database.dbQueue)
        let storedAudio = alias.appendingPathComponent("session", isDirectory: true)
            .appendingPathComponent(audio.lastPathComponent)
        let meeting = Transcription(
            fileName: "session", filePath: storedAudio.path, status: .completed, sourceType: .meeting)
        try repository.save(meeting)

        let cleared = try TranscriptionAssetCleanup.clearManagedMeetingAudio(
            under: root.path, repository: repository, fileManager: .default
        )

        XCTAssertFalse(FileManager.default.fileExists(atPath: audio.path))
        XCTAssertEqual(cleared, [meeting.id])
        XCTAssertNil(try XCTUnwrap(repository.fetch(id: meeting.id)).filePath)
    }

    func testBulkMeetingAudioCleanupRemovesManagedNonStandardAudioFiles() throws {
        let rootURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let folderURL = rootURL.appendingPathComponent("meeting", isDirectory: true)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootURL) }

        let customAudioURL = folderURL.appendingPathComponent("source-capture.wav")
        let canonicalAudioURL = folderURL.appendingPathComponent("meeting-playback.m4a")
        let notesURL = folderURL.appendingPathComponent("notes.md")
        XCTAssertTrue(FileManager.default.createFile(atPath: customAudioURL.path, contents: Data("wav".utf8)))
        XCTAssertTrue(FileManager.default.createFile(atPath: canonicalAudioURL.path, contents: Data("mix".utf8)))
        try Data("notes".utf8).write(to: notesURL)

        try TranscriptionAssetCleanup.removeManagedMeetingAudioFiles(under: rootURL.path)

        XCTAssertFalse(FileManager.default.fileExists(atPath: customAudioURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: canonicalAudioURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: notesURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folderURL.path))
    }

    func testDetachMeetingAudioKeepsFilePathWhenFileRemovalFails() throws {
        let folderURL = try makeTemporaryManagedMeetingFolder()
        defer { try? FileManager.default.removeItem(at: folderURL) }

        let mixedURL = folderURL.appendingPathComponent("meeting-playback.m4a")
        XCTAssertTrue(FileManager.default.createFile(atPath: mixedURL.path, contents: Data("mix".utf8)))

        let transcription = Transcription(
            fileName: "Meeting",
            filePath: mixedURL.path,
            status: .completed,
            sourceType: .meeting
        )
        let repo = MockTranscriptionRepository()
        repo.transcriptions = [transcription]

        XCTAssertThrowsError(try TranscriptionAssetCleanup.detachOwnedMeetingAudio(
            for: transcription,
            repository: repo,
            fileManager: ThrowingRemoveFileManager(failingURLs: [mixedURL])
        ))
        XCTAssertTrue(FileManager.default.fileExists(atPath: mixedURL.path))
        XCTAssertEqual(repo.transcriptions.first?.filePath, mixedURL.path)
        XCTAssertEqual(repo.transcriptions.first?.meetingArtifactFolderPath, folderURL.standardizedFileURL.path)
    }

    func testDetachMeetingAudioClearsFilePathWhenMixedFileGoneButSiblingRemovalFails() throws {
        // Regression: the canonical mixed recording (meeting-playback.m4a, the file
        // `filePath` points at) is already gone -- e.g. removed by an earlier
        // partial detach -- while a sibling (microphone-raw.m4a) remains and fails to
        // delete. The detach must still heal the DB pointer: clear `filePath` so a
        // row never advertises playable audio that no longer exists. The
        // durable repository tracks source retries independently of playback.
        // Still surface the partial-failure error to the caller.
        let folderURL = try makeTemporaryManagedMeetingFolder()
        defer { try? FileManager.default.removeItem(at: folderURL) }

        // filePath points at meeting-playback.m4a, but that file is intentionally absent.
        let mixedURL = folderURL.appendingPathComponent("meeting-playback.m4a")
        let siblingURL = folderURL.appendingPathComponent("microphone-raw.m4a")
        XCTAssertTrue(FileManager.default.createFile(atPath: siblingURL.path, contents: Data("mic".utf8)))

        let transcription = Transcription(
            fileName: "Meeting",
            filePath: mixedURL.path,
            status: .completed,
            sourceType: .meeting
        )
        let repo = MockTranscriptionRepository()
        repo.transcriptions = [transcription]

        XCTAssertThrowsError(try TranscriptionAssetCleanup.detachOwnedMeetingAudio(
            for: transcription,
            repository: repo,
            fileManager: ThrowingRemoveFileManager(failingURLs: [siblingURL])
        ))
        XCTAssertNil(repo.transcriptions.first?.filePath)
        XCTAssertEqual(repo.transcriptions.first?.meetingArtifactFolderPath, folderURL.standardizedFileURL.path)
        // The undeletable sibling is left on disk (the partial-failure residue);
        // the folder stays visible so the meeting remains recoverable.
        XCTAssertTrue(FileManager.default.fileExists(atPath: siblingURL.path))
    }

    func testMeetingDeletionOutsideAppSupportIsIgnored() throws {
        let folderURL = try makeTemporaryUnmanagedMeetingFolder()

        let mixedURL = folderURL.appendingPathComponent("meeting-playback.m4a")
        FileManager.default.createFile(atPath: mixedURL.path, contents: Data("mix".utf8))

        let transcription = Transcription(
            fileName: "Meeting.m4a",
            filePath: mixedURL.path,
            status: .completed,
            sourceType: .meeting
        )

        try TranscriptionDeletionCleanup.removeOwnedAssets(for: transcription)

        XCTAssertTrue(FileManager.default.fileExists(atPath: folderURL.path))
        try? FileManager.default.removeItem(at: folderURL)
    }

    func testMeetingDeletionRemovesSessionFolderWithMetadataMarkerOutsideCurrentRoot() throws {
        let folderURL = try makeTemporaryUnmanagedMeetingFolder()

        let mixedURL = folderURL.appendingPathComponent("meeting-playback.m4a")
        FileManager.default.createFile(atPath: mixedURL.path, contents: Data("mix".utf8))
        try MeetingRecordingMetadataStore.save(
            MeetingRecordingMetadata(sourceAlignment: MeetingSourceAlignment(
                meetingOriginHostTime: nil,
                microphone: nil,
                system: nil
            )),
            folderURL: folderURL
        )

        let transcription = Transcription(
            fileName: "Meeting.m4a",
            filePath: mixedURL.path,
            status: .completed,
            sourceType: .meeting
        )

        try TranscriptionDeletionCleanup.removeOwnedAssets(for: transcription)

        XCTAssertFalse(FileManager.default.fileExists(atPath: folderURL.path))
    }

    func testMeetingDeletionRemovesSessionFolderWithArtifactManifestOutsideCurrentRoot() throws {
        let folderURL = try makeTemporaryUnmanagedMeetingFolder()

        let mixedURL = folderURL.appendingPathComponent("meeting-playback.m4a")
        FileManager.default.createFile(atPath: mixedURL.path, contents: Data("mix".utf8))
        let manifestURL = folderURL.appendingPathComponent(MeetingArtifactStore.manifestFileName)
        try Data(#"{"schema":"com.sotto.meeting-session"}"#.utf8).write(to: manifestURL)

        let transcription = Transcription(
            fileName: "Meeting.m4a",
            filePath: mixedURL.path,
            status: .completed,
            sourceType: .meeting
        )

        try TranscriptionDeletionCleanup.removeOwnedAssets(for: transcription)

        XCTAssertFalse(FileManager.default.fileExists(atPath: folderURL.path))
    }

    func testYouTubeDeletionRemovesDownloadedFileInsideAppSupport() throws {
        let fileURL = URL(fileURLWithPath: AppPaths.youtubeDownloadsDir, isDirectory: true)
            .appendingPathComponent("\(UUID().uuidString).m4a")
        FileManager.default.createFile(atPath: fileURL.path, contents: Data("audio".utf8))

        let transcription = Transcription(
            fileName: "YouTube.m4a",
            filePath: fileURL.path,
            status: .completed,
            sourceType: .youtube
        )

        try TranscriptionAssetCleanup.removeOwnedAssets(for: transcription)

        XCTAssertFalse(FileManager.default.fileExists(atPath: fileURL.path))
    }

    func testYouTubeDeletionOutsideAppSupportIsIgnored() throws {
        let fileURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(UUID().uuidString).m4a")
        FileManager.default.createFile(atPath: fileURL.path, contents: Data("audio".utf8))
        defer { try? FileManager.default.removeItem(at: fileURL) }

        let transcription = Transcription(
            fileName: "YouTube.m4a",
            filePath: fileURL.path,
            status: .completed,
            sourceType: .youtube
        )

        try TranscriptionAssetCleanup.removeOwnedAssets(for: transcription)

        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path))
    }

    func testEmptyFilePathIsIgnored() throws {
        let currentDirectory = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)

        let transcription = Transcription(
            fileName: "Empty.m4a",
            filePath: "",
            status: .completed,
            sourceType: .youtube
        )

        try TranscriptionAssetCleanup.removeOwnedAssets(for: transcription)

        XCTAssertTrue(FileManager.default.fileExists(atPath: currentDirectory.path))
    }

}

private final class ThrowingRemoveFileManager: FileManager {
    private let failingPaths: Set<String>
    private let successfulRemovalLimit: Int?
    private(set) var removedURLs: [URL] = []

    init(failingURLs: [URL], successfulRemovalLimit: Int? = nil) {
        failingPaths = Set(failingURLs.map { $0.standardizedFileURL.path })
        self.successfulRemovalLimit = successfulRemovalLimit
        super.init()
    }

    override func removeItem(at url: URL) throws {
        if failingPaths.contains(url.standardizedFileURL.path) || removedURLs.count == successfulRemovalLimit {
            throw CocoaError(.fileWriteNoPermission)
        }
        try super.removeItem(at: url)
        removedURLs.append(url)
    }
}

// Simulate an entry disappearing after enumeration but before its metadata read.
private final class MissingMetadataFileManager: FileManager {
    var directory: URL?

    override func contentsOfDirectory(
        at url: URL, includingPropertiesForKeys keys: [URLResourceKey]?, options mask: DirectoryEnumerationOptions = []
    ) throws -> [URL] {
        var entries = try super.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: mask)
        if url.standardizedFileURL.path == directory?.standardizedFileURL.path {
            entries.append(url.appendingPathComponent("vanished.wav"))
        }
        return entries
    }
}
