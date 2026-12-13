import SottoCore
import SwiftUI

struct BackgroundActivitySheet: View {
    let read: @MainActor () async -> LibraryActivity?
    @Environment(\.dismiss) private var dismiss
    @State private var snapshot: LibraryActivity?
    @State private var loaded = false

    var body: some View {
        VStack(alignment: .leading, spacing: DesignSystem.Spacing.md) {
            HStack {
                Text("Background activity").font(.title2.weight(.semibold))
                Spacer()
                Button("Done") { dismiss() }
                    .sottoAction(.secondary)
                    .keyboardShortcut(.cancelAction)
            }
            if let snapshot {
                row("Transcription", icon: "waveform", activity: snapshot.transcription)
                Divider()
                row("Recording recovery", icon: "arrow.counterclockwise", activity: snapshot.recovery)
                Divider()
                row("Meeting audio retention", icon: "clock", activity: snapshot.retention)
                Divider()
                row("Automatic Drive backup", icon: "externaldrive", activity: snapshot.backup)
            } else if loaded {
                Text("Activity is unavailable. Waiting for the Library.")
            } else {
                ProgressView("Reading activity…")
            }
        }
        .padding(24)
        .frame(width: 510)
        .task {
            while !Task.isCancelled {
                let latest = await read()
                guard !Task.isCancelled else { return }
                snapshot = latest
                loaded = true
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
            }
        }
    }

    private func row(_ title: String, icon: String, activity: BackgroundActivity) -> some View {
        VStack(alignment: .leading, spacing: DesignSystem.Spacing.xs) {
            HStack {
                Label(title, systemImage: icon).font(.headline)
                Spacer()
                Text(activity.phase.rawValue)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(color(activity.phase))
            }
            Text(activity.detail)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityElement(children: .combine)
    }

    private func color(_ phase: BackgroundActivity.Phase) -> Color {
        switch phase {
        case .failed: .red
        case .blocked, .paused: .orange
        case .active, .retrying, .queued: .accentColor
        case .idle, .off: .secondary
        }
    }
}
