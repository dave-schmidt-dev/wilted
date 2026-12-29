import SwiftUI
import WiltedLibrary

/// "Continue listening": shown above the mini-player when another device outranks this phone.
/// Says what it will do in words, including the resumed position, and spells out a refusal.
struct LibraryContinueBanner: View {
    @ObservedObject var model: LibraryAppModel
    var compact = false
    var onDetails: (() -> Void)?
    var onBack: (() -> Void)?
    var backLabel = ""

    var body: some View {
        let offer = model.continuationRequest?.offer ?? model.continuation
        let media = offer.map { model.mediaState(for: $0.entryID) } ?? .available
        let busy = model.continuationRequest != nil
        LibraryContinueBannerContent(continuation: offer,
            title: offer.map { model.continuationTitle($0.entryID) } ?? "",
            media: media,
            message: model.handoffMessage, now: model.now(), clockOffset: model.handoffState.clockOffset,
            onContinue: { Task { await model.continueFromMac() } }, canRequestAudio: model.deviceLinked,
            compact: compact, busy: busy,
            onCancel: {
                guard let offer else { return }
                if media.isInFlight { model.cancelMediaRequest(entryID: offer.entryID) }
                else { model.withdrawContinuation(reason: "Continuation canceled.") }
            }, onDetails: onDetails, onBack: onBack, backLabel: backLabel)
    }

    /// True when there is anything to show.
    static func isVisible(_ model: LibraryAppModel) -> Bool { model.continuation != nil || model.handoffMessage != nil }

    static func detail(_ continuation: LibraryContinuation, media: LibraryMediaState, canRequest: Bool = true) -> String {
        LibraryContinueBannerContent.detail(continuation, media: media, canRequest: canRequest)
    }

    static func actionTitle(_ continuation: LibraryContinuation, media: LibraryMediaState, canRequest: Bool = true) -> String? {
        LibraryContinueBannerContent.actionTitle(continuation, media: media, canRequest: canRequest)
    }
}

/// The shipping banner contents; hosted rendering uses this same view with a fixed clock.
struct LibraryContinueBannerContent: View {
    let continuation: LibraryContinuation?
    let title: String
    let media: LibraryMediaState
    let message: String?
    let now: Date
    let clockOffset: TimeInterval
    let onContinue: () -> Void
    /// False until the Mac has linked this device; the banner then offers no request for audio.
    var canRequestAudio = true
    var compact = false
    var busy = false
    var onCancel: (() -> Void)?
    var onDetails: (() -> Void)?
    var onBack: (() -> Void)?
    var backLabel = ""
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: WiltedTheme.Spacing.small) {
            if let message, message != continuation.map({ Self.detail($0, media: media, canRequest: canRequestAudio) }) {
                Text(message)
                    .wiltedFont(.utility)
                    .fixedSize(horizontal: false, vertical: true)
                    .foregroundStyle(WiltedStatusTone.caution.color(colorScheme))
                    .accessibilityIdentifier("wilted-handoff-message")
            }
            if let continuation = continuation {
                VStack(alignment: .leading, spacing: WiltedTheme.Spacing.small) {
                    VStack(alignment: .leading, spacing: WiltedTheme.Spacing.xSmall) {
                        Text(title).wiltedFont(.body).lineLimit(compact ? 1 : nil).fixedSize(horizontal: false, vertical: true)
                        Text(Self.detail(continuation, media: media, canRequest: canRequestAudio))
                            .wiltedFont(.utility)
                            .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    let age = LibraryContinuationAge(source: continuation.source, now: now, clockOffset: clockOffset)
                    Text(age.text).wiltedFont(.utility)
                        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                        .fixedSize(horizontal: false, vertical: true)
                    if age.isStale {
                        Text(LibraryContinuationAge.staleText).wiltedFont(.utility)
                            .foregroundStyle(WiltedStatusTone.caution.color(colorScheme))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    HStack(spacing: WiltedTheme.Spacing.xSmall) {
                        if media.isInFlight || busy {
                            HStack {
                                if let fraction = media.fraction { ProgressView(value: fraction).accessibilityLabel("Transfer") }
                                else { WiltedLoadingMotif(size: .compact, label: "Checking playback") }
                                if busy && !media.isInFlight { Text("Checking playback…").wiltedFont(.utility) }
                                Spacer()
                                if let onCancel {
                                    Button("Cancel", action: onCancel)
                                        .frame(minHeight: WiltedTheme.Spacing.minimumTouchTarget)
                                        .accessibilityIdentifier("wilted-handoff-cancel")
                                }
                            }
                        } else if let title = Self.actionTitle(continuation, media: media, canRequest: canRequestAudio) {
                            Button(action: onContinue) {
                                Text(title)
                                    .foregroundStyle(WiltedTheme.color(.page, scheme: colorScheme))
                                    .frame(minHeight: WiltedTheme.Spacing.minimumTouchTarget)
                            }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .accessibilityIdentifier("wilted-handoff-continue")
                        }
                        if let onDetails {
                            Button(action: onDetails) {
                                Image(systemName: "info.circle")
                                    .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                            }
                            .accessibilityLabel("Episode details")
                            .accessibilityIdentifier("wilted-listening-details")
                        }
                        if let onBack {
                            Button(action: onBack) {
                                Image(systemName: "arrow.uturn.left")
                                    .frame(minWidth: 44, minHeight: 44).contentShape(Rectangle())
                            }
                            .accessibilityLabel(backLabel)
                            .accessibilityIdentifier("wilted-listening-local")
                        }
                    }
                }
            }
        }
        .padding(.horizontal, WiltedTheme.Spacing.large)
        .padding(.vertical, compact ? WiltedTheme.Spacing.xSmall : WiltedTheme.Spacing.small)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(WiltedTheme.color(.card, scheme: colorScheme))
        .overlay(alignment: .top) { Divider() }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("wilted-handoff-banner")
    }

    static func detail(_ continuation: LibraryContinuation, media: LibraryMediaState, canRequest: Bool = true) -> String {
        switch continuation {
        case let .ready(_, position, _, wasPlaying, _, _):
            "\(wasPlaying ? "Playing" : "Paused") on another device at \(LibraryClockFormat.duration(position))"
        case .needsAudio:
            switch media {
            case .failed, .notPrepared: media.statusText()
            case .requested, .downloading, .downloadingFromMac, .verifying: media.statusText()
            case .onPhone: "Downloaded. Check the position before continuing."
            case .available:
                canRequest ? "On another device. Get the audio from your Mac, then continue."
                    : "On another device. Connecting to your Mac first."
            }
        case let .refused(_, reason, _): reason
        }
    }

    /// Nil when nothing can be done: refused, a transfer is already running, or the Mac has not linked
    /// this device yet, so a request for audio could not be answered.
    static func actionTitle(_ continuation: LibraryContinuation, media: LibraryMediaState, canRequest: Bool = true) -> String? {
        switch continuation {
        case .ready: "Continue listening"
        case .needsAudio:
            switch media {
            case .onPhone: "Continue listening"
            case .failed: canRequest ? "Retry download and continue" : nil
            case .notPrepared: canRequest ? "Check again" : nil
            default: media.isInFlight || !canRequest ? nil : "Get audio and continue"
            }
        case .refused: nil
        }
    }
}

