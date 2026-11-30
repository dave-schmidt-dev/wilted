import Foundation
import SwiftUI

/// Settings > Library & Sync > Tools & Models.
struct WiltedMacToolsModelsView: View {
    let model: WiltedMacModel
    var assetsOverride: WiltedManagedAssets? = nil
    @Environment(\.colorScheme) private var colorScheme

    private var assets: WiltedManagedAssets { assetsOverride ?? model.managedAssets }

    var body: some View {
        WiltedSettingsCard(title: "On this Mac") {
            Text("Wilted can download its transcription model here. 8-bit transcription reuses the same model files; Remove deletes only Wilted’s verified copy.")
                .wiltedFont(.utility)
                .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("wilted-managed-assets-purpose")

            ForEach(assets.rows) { row in
                Divider()
                WiltedMacManagedAssetRow(
                    row: row,
                    onDownload: { await assets.download(row.id) },
                    onCancel: { assets.cancel(row.id) },
                    onRemove: { await assets.remove(row.id) }
                )
            }
        }
        .task(id: model.settingsSection) {
            guard model.settingsSection == .toolsAndModels else { return }
            await assets.refresh()
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("wilted-managed-assets")
    }
}

/// Displays only the status and actions supplied by the managed asset store.
struct WiltedMacManagedAssetRow: View {
    let row: WiltedManagedAssets.Row
    var onDownload: @MainActor () async -> Void = {}
    var onCancel: @MainActor () -> Void = {}
    var onRemove: @MainActor () async -> Void = {}
    @Environment(\.colorScheme) private var colorScheme
    @State private var isConfirmingRemoval = false
    @State private var isRemoving = false

    private var progressFraction: Double? {
        guard let progress = row.progress, progress.isFinite else { return nil }
        return min(1, max(0, progress))
    }

    private var sizeLabel: String? {
        guard progressFraction == nil, let bytes = row.bytes, bytes > 0 else { return nil }
        return ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    private var downloadLabel: String {
        row.status == "Available in shared Hugging Face cache" ? "Make a Wilted copy" : "Download"
    }

    private var downloadHelp: String {
        row.status == "Available in shared Hugging Face cache"
            ? "Verify and copy the shared model for Wilted"
            : "Download \(row.title)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: WiltedTheme.Spacing.small) {
            Text(row.title)
                .wiltedFont(.body)
                .fontWeight(.semibold)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("wilted-managed-asset-title-\(row.id)")
            Text(row.detail)
                .wiltedFont(.utility)
                .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("wilted-managed-asset-detail-\(row.id)")

            HStack(spacing: WiltedTheme.Spacing.small) {
                if row.status == "Checking…" || isRemoving {
                    ProgressView()
                        .controlSize(.mini)
                        .accessibilityHidden(true)
                }
                Text(row.status)
                    .wiltedFont(.utility)
                    .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                    .accessibilityLabel("Status, \(row.status)")
                    .accessibilityIdentifier("wilted-managed-asset-status-\(row.id)")
                if let sizeLabel {
                    Text(sizeLabel)
                        .wiltedFont(.utility)
                        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                        .accessibilityLabel("Size, \(sizeLabel)")
                        .accessibilityIdentifier("wilted-managed-asset-size-\(row.id)")
                }
            }

            if let progressFraction {
                HStack(spacing: WiltedTheme.Spacing.small) {
                    ProgressView(value: progressFraction)
                        .tint(WiltedTheme.color(.progress, scheme: colorScheme))
                        .frame(maxWidth: 240)
                    Text("\(Int((progressFraction * 100).rounded()))%")
                        .wiltedFont(.utility)
                        .monospacedDigit()
                        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Download progress for \(row.title)")
                .accessibilityValue("\(Int((progressFraction * 100).rounded())) percent")
                .accessibilityIdentifier("wilted-managed-asset-progress-\(row.id)")
            }

            HStack(spacing: WiltedTheme.Spacing.small) {
                if row.canDownload {
                    Button(downloadLabel) { Task { await onDownload() } }
                        .help(downloadHelp)
                        .accessibilityHint(downloadHelp)
                        .accessibilityIdentifier("wilted-managed-asset-download-\(row.id)")
                }
                if row.canCancel {
                    Button("Cancel", action: onCancel)
                        .help("Cancel downloading \(row.title)")
                        .accessibilityHint("Cancels downloading \(row.title)")
                        .accessibilityIdentifier("wilted-managed-asset-cancel-\(row.id)")
                }
                if row.canRemove {
                    Button("Remove") { isConfirmingRemoval = true }
                        .disabled(isRemoving)
                        .help("Remove \(row.title) from this Mac")
                        .accessibilityHint("Removes \(row.title) from this Mac")
                        .accessibilityIdentifier("wilted-managed-asset-remove-\(row.id)")
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("wilted-managed-asset-\(row.id)")
        .alert("Remove \(row.title)?", isPresented: $isConfirmingRemoval) {
            Button("Remove", role: .destructive) {
                Task {
                    isRemoving = true
                    await onRemove()
                    isRemoving = false
                }
            }
            .accessibilityIdentifier("wilted-managed-asset-confirm-remove-\(row.id)")
            Button("Cancel", role: .cancel) {}
                .accessibilityIdentifier("wilted-managed-asset-cancel-remove-\(row.id)")
        } message: {
            Text("This deletes Wilted’s verified copy from this Mac. You can download it again later.")
        }
    }
}
