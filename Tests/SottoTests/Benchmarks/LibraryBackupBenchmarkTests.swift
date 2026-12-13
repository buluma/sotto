import Darwin
import Foundation
import GRDB
import XCTest

@testable import SottoCore

final class LibraryBackupBenchmarkTests: XCTestCase {
    func testFixture() async throws {
        try await run(meetings: 12, samples: 0)
    }

    func testLargeLibraries() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["SOTTO_LIBRARY_BACKUP_BENCH"] == "1")
        for count in [1_000, 10_000] {
            try await run(meetings: count, samples: 7)
        }
    }

    private func run(meetings: Int, samples: Int) async throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let database = try DatabaseManager(path: root.appendingPathComponent("library.sqlite").path)
        let repository = TranscriptionRepository(dbQueue: database.dbQueue)
        let epoch = Date(timeIntervalSince1970: 1_700_000_000)
        let text = String(repeating: "Review project progress and agree on next steps. ", count: 20)
        try await database.dbQueue.write { db in
            let files = FileManager.default
            for index in 0..<meetings {
                let date = epoch.addingTimeInterval(Double(index))
                let folder = root.appendingPathComponent("meeting-\(index)")
                try files.createDirectory(at: folder, withIntermediateDirectories: false)
                let manifest = folder.appendingPathComponent(MeetingArtifactStore.manifestFileName)
                try Data("{}".utf8).write(to: manifest)
                // A later manifest date makes a missing metadata lookup observable.
                try files.setAttributes([.modificationDate: date.addingTimeInterval(1)], ofItemAtPath: manifest.path)
                let id = try XCTUnwrap(UUID(uuidString: String(format: "00000000-0000-4000-8000-%012d", index)))
                let row = Transcription(
                    id: id, createdAt: date, fileName: "Meeting \(index)", meetingArtifactFolderPath: folder.path,
                    rawTranscript: text + (index.isMultiple(of: 1_000) ? "quartz" : "granite"),
                    status: .completed, sourceType: .meeting, updatedAt: date)
                try row.insert(db)
            }
        }

        let queueURL = root.appendingPathComponent("queue.json")
        let backup = GoogleDriveAutomaticBackup(queueURL: queueURL)
        try await backup.enable(
            identity: GoogleDriveIdentity(permissionID: "fixture", email: "fixture@example.test"),
            destination: GoogleDriveFolder(id: "fixture", name: "Meetings"),
            now: epoch.addingTimeInterval(Double(meetings + 1)))
        let original = try Data(contentsOf: queueURL)
        let inode = try XCTUnwrap(files.attributesOfItem(atPath: queueURL.path)[.systemFileNumber] as? NSNumber)

        for term in [nil, "quartz"] {
            let query = TranscriptionLibraryQuery(searchText: term, includeProcessingMeetings: true, payload: .summary)
            try await benchmark(term == nil ? "load" : "search", meetings: meetings, samples: samples) {
                try repository.fetchLibraryPage(query: query)
            } verify: { page in
                let stride = term == nil ? 1 : 1_000
                let expected = (0..<meetings).reversed().filter { $0.isMultiple(of: stride) }
                XCTAssertEqual(page.items.map(\.fileName), expected.prefix(100).map { "Meeting \($0)" })
                XCTAssertEqual(page.hasMore, expected.count > 100)
            }
        }

        let expectedDates = Set((1...meetings).map { epoch.addingTimeInterval(Double($0)) })
        // Isolate the cost of a warm metadata sweep from the database and queue.
        try await benchmark("manifests", meetings: meetings, samples: samples) {
            try (0..<meetings).map { index in
                let url = root.appendingPathComponent("meeting-\(index)", isDirectory: true)
                    .appendingPathComponent(MeetingArtifactStore.manifestFileName)
                return try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
            }
        } verify: { dates in
            XCTAssertEqual(Set(dates.compactMap { $0 }), expectedDates)
        }

        try await benchmark("idle", meetings: meetings, samples: samples) {
            _ = try await backup.status()
            let candidates = try repository.fetchAutomaticDriveBackupCandidates()
            try await backup.discover(candidates)
            return candidates
        } verify: { candidates in
            XCTAssertEqual(candidates.count, meetings)
            XCTAssertEqual(Set(candidates.map(\.changedAt)), expectedDates)
            let status = try await backup.status()
            XCTAssertTrue(status.entries.isEmpty)
            XCTAssertEqual(try Data(contentsOf: queueURL), original)
            XCTAssertEqual(try files.attributesOfItem(atPath: queueURL.path)[.systemFileNumber] as? NSNumber, inode)
        }
    }

    private func benchmark<T>(
        _ name: String, meetings: Int, samples: Int,
        operation: () async throws -> T, verify: (T) async throws -> Void
    ) async throws {
        try await verify(operation())
        guard samples > 0 else { return }
        var times: [Double] = []
        var rss: [UInt64] = []
        for _ in 0..<samples {
            let start = DispatchTime.now().uptimeNanoseconds
            let result = try await operation()
            times.append(Double(DispatchTime.now().uptimeNanoseconds - start) / 1_000_000)
            rss.append(try residentBytes())
            try await verify(result)
        }
        times.sort()
        let range = [times[0], times[samples / 2], times[samples - 1]].map { String(format: "%.2f", $0) }
        print("meetings=\(meetings) workload=\(name) ms[min,median,max]=\(range) maxRSSBytes=\(rss.max() ?? 0)")
    }

    private func residentBytes() throws -> UInt64 {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { rebound in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), rebound, &count)
            }
        }
        guard result == KERN_SUCCESS else { throw NSError(domain: NSMachErrorDomain, code: Int(result)) }
        return UInt64(info.resident_size)
    }
}
