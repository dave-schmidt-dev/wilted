import SwiftUI

/// Polls for foreground ownership on a stable task so a request written just
/// after the loading view appears is still shown.
struct WiltedBackgroundWaitingView: View {
    let directory: URL

    @State private var status: WiltedBackgroundHandoff.Status?
    @State private var isWaiting = false

    var body: some View {
        VStack(spacing: 0) {
            if isWaiting {
                WiltedBackgroundWaitingCard(directory: directory, status: status)
                    .id(status?.runID)
            }
        }
        .task(id: directory) { await watchHandoff() }
    }

    @MainActor
    private func watchHandoff() async {
        while !Task.isCancelled {
            isWaiting = WiltedBackgroundHandoff.foregroundIsWaiting(in: directory)
            status = isWaiting ? WiltedBackgroundHandoff.waitingStatus(in: directory) : nil
            try? await Task.sleep(for: .milliseconds(200))
        }
    }
}

/// Renderable independently so the cancellable and noncancellable states can
/// be checked without launching the owner or taking the screen.
struct WiltedBackgroundWaitingCard: View {
    let directory: URL
    let status: WiltedBackgroundHandoff.Status?

    @Environment(\.colorScheme) private var colorScheme
    @State private var stopMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: WiltedTheme.Spacing.small) {
            Label("Waiting for the current task", systemImage: "hourglass")
                .wiltedFont(.body)
                .foregroundStyle(WiltedTheme.color(.primaryText, scheme: colorScheme))
            if let status {
                Text(status.ownership)
                    .wiltedFont(.utility)
                    .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                Text(status.title)
                    .wiltedFont(.body)
                    .foregroundStyle(WiltedTheme.color(.primaryText, scheme: colorScheme))
                Text(status.status)
                    .wiltedFont(.utility)
                    .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                if status.cancellable {
                    Button("Stop") {
                        do {
                            if try WiltedBackgroundHandoff.requestStop(runID: status.runID, in: directory) {
                                stopMessage = "Stopping this task…"
                            } else {
                                stopMessage = "This task can no longer be stopped."
                            }
                        } catch {
                            stopMessage = "Wilted could not send the Stop request."
                        }
                    }
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("wilted-background-wait-stop")
                }
            } else {
                Text("Progress details are unavailable while the other process finishes.")
                    .wiltedFont(.utility)
                    .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
            }
            if let stopMessage {
                Text(stopMessage)
                    .wiltedFont(.utility)
                    .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
            }
        }
        .padding(WiltedTheme.Spacing.medium)
        .frame(maxWidth: 520, alignment: .leading)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
        .overlay {
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
        }
        .accessibilityIdentifier("wilted-background-waiting")
    }
}
