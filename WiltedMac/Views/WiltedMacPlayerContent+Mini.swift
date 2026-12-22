import AppKit
import SwiftUI
import WiltedDomain

extension WiltedMacPlayerContent {
    /// Artwork, what is playing, the transport and the time, on one line. A spoken alert or
    /// headline takes the line while it is read, because its Skip is the control that matters then.
    @ViewBuilder var miniRow: some View {
        #if canImport(WiltedProducer)
        if let bulletin = model.speakingBulletin {
            WiltedMacBulletinBanner(text: bulletin.text, isAlert: bulletin.kind == .alert) {
                model.skipSpokenBulletin()
            }
        } else {
            miniNowPlaying
        }
        #else
        miniNowPlaying
        #endif
    }

    /// Play/Pause takes focus on its own so Space works at once. A ring nobody asked for reads as a
    /// stray box, so it is drawn only for people who move through controls with the keyboard.
    var hidesTransportFocusRing: Bool { !NSApplication.shared.isFullKeyboardAccessEnabled }

    private var miniNowPlaying: some View {
        HStack(spacing: WiltedTheme.Spacing.medium) {
            artwork
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .lineLimit(1)
                    .wiltedFont(.body)
                    .foregroundStyle(WiltedTheme.color(.primaryText, scheme: colorScheme))
                    .help(title)
                    .accessibilityIdentifier("wilted-player-item-title")
                if showsMiniStatus {
                    playbackStatus.lineLimit(1)
                } else if model.hasCurrentPlayback {
                    Text(detail)
                        .lineLimit(1)
                        .wiltedFont(.utility)
                        .foregroundStyle(WiltedTheme.color(.secondaryText, scheme: colorScheme))
                } else {
                    WiltedMacPlaybackStartResult(model: model)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if model.hasCurrentPlayback {
                miniTransport
                progressReadout
            }
        }
    }

    /// Playing and Paused are already told by the button.
    private var showsMiniStatus: Bool {
        model.hasCurrentPlayback && model.playbackStatusMessage != "Playing" && model.playbackStatusMessage != "Paused"
            && model.playbackCommands.pending?.usesPlayPauseButtonFeedback != true
    }

    private var miniTransport: some View {
        HStack(spacing: WiltedTheme.Spacing.small) {
            transport("gobackward.15", label: "Rewind 15 seconds", id: WiltedScreenCopy.playerRewindIdentifier) {
                model.rewind()
            }
            .keyboardShortcut(.leftArrow, modifiers: .command)
            transport(
                model.isPlaying ? "pause.fill" : "play.fill", label: model.isPlaying ? "Pause" : "Play",
                id: WiltedScreenCopy.playerPlayPauseIdentifier
            ) {
                model.togglePlayback()
            }
            .focusable()
            .focused($primaryTransportFocused)
            .focusEffectDisabled(hidesTransportFocusRing)
            .onKeyPress(.space) {
                model.togglePlayback()
                return .handled
            }
            transport("goforward.30", label: "Skip forward 30 seconds", id: WiltedScreenCopy.playerForwardIdentifier) {
                model.forward()
            }
            .keyboardShortcut(.rightArrow, modifiers: .command)
        }
    }
}
