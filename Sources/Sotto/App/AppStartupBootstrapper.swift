import Foundation
import SottoCore

@MainActor
final class AppStartupBootstrapper {
    func bootstrapEnvironment() async throws -> AppEnvironment {
        let bootstrapTask = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            try AppPaths.ensureDirectories()
            try Task.checkCancellation()

            let manager = try DatabaseManager(path: AppPaths.databasePath)
            try Task.checkCancellation()

            // Keep one-time launch cleanup off the main actor.
            let dictationRepo = DictationRepository(dbQueue: manager.dbQueue)
            _ = try? dictationRepo.deleteEmpty()
            try? dictationRepo.clearMissingAudioPaths()

            try Task.checkCancellation()
            return manager
        }

        let databaseManager = try await withTaskCancellationHandler {
            try await bootstrapTask.value
        } onCancel: {
            bootstrapTask.cancel()
        }

        try Task.checkCancellation()
        // Launch does not wait for this. Leftovers can be large or on a slow volume.
        Task.detached(priority: .utility) {
            DriveRestoreStaging.removeStale(in: URL(fileURLWithPath: AppPaths.meetingRecordingsDir, isDirectory: true))
        }
        return try AppEnvironment(databaseManager: databaseManager)
    }
}
