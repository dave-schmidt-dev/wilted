import AppKit
import SwiftUI
import WiltedDomain
import WiltedProducer
import XCTest
@testable import WiltedMac

extension WiltedPixelSnapshotTests {
    private static let cloudKeepSnapshotDate = Date(timeIntervalSince1970: 1_700_000_900)

    private func cloudKeepSnapshotModel(_ name: String) -> WiltedMacModel {
        let model = WiltedMacModel(
            arguments: ["--wilted-ui-fixture-ready"],
            stateDirectoryOverride: wiltedTemporaryDirectory(name),
            preferences: WiltedMacTestPreferences.ephemeral())
        model.automationSettings = model.automationSettings.settingTranscriptionModel(.cloud)
        return model
    }

    private func cloudKeepRow(
        id: String,
        title: String,
        download: WiltedMacEpisodeDownloadState = .notDownloaded,
        preparation: WiltedMacEpisodePreparationState
    ) -> WiltedMacEpisode {
        WiltedMacEpisode(
            id: id,
            title: title,
            feedTitle: "Field Notes",
            summary: "",
            artworkURL: nil,
            releasedAt: Self.cloudKeepSnapshotDate,
            publishedAt: Self.cloudKeepSnapshotDate,
            sourceDurationSeconds: 2_700,
            durationSeconds: 2_700,
            playbackSeconds: 0,
            downloadState: download,
            preparationState: preparation
        )
    }

    private func cloudKeepCard(
        model: WiltedMacModel,
        episodes: [WiltedMacEpisode],
        appearance: WiltedAppearance
    ) -> some View {
        let scheme: ColorScheme = appearance == .dark ? .dark : .light
        let larder = WiltedMacLarderView(model: model, paneMode: .side)
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(episodes.enumerated()), id: \.element.id) { index, episode in
                if index > 0 { Divider() }
                larder.larderRow(episode, position: index + 1, count: episodes.count, showsGroupName: false)
            }
        }
        .padding(.horizontal, WiltedTheme.Spacing.medium)
        .wiltedCard(scheme)
        .padding(WiltedTheme.Spacing.medium)
        .environment(\.wiltedTextScale, model.textScale)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(WiltedTheme.color(.page, scheme: scheme))
    }

    /// Every active Cloud Keep row stage in wide and narrow layouts, light and dark:
    /// starting, all five Google stages (with "You can quit Wilted"), downloading the
    /// finished file, saving, and waiting for another Google run to settle.
    func testCloudKeepRowStagesPixelBaselines() throws {
        let stageSpecs: [(id: String, title: String, stage: String)] = [
            ("ck-starting", "Morning Dispatch", WiltedCloudPrepareStageText.starting),
            ("ck-downloading", "Harbor Weather", WiltedCloudPrepareStageText.downloading),
            ("ck-transcribing", "City Council Notes", WiltedCloudPrepareStageText.transcribing),
            ("ck-finding-ads", "Weekly Science Hour", WiltedCloudPrepareStageText.findingAds),
            ("ck-finishing", "Transit Update", WiltedCloudPrepareStageText.finishing),
            ("ck-fallback", "Archive Episode", WiltedCloudPrepareStageText.fallback),
            ("ck-collecting", "Evening Review", WiltedCloudPrepareStageText.collecting),
            ("ck-saving", "Sunday Essay", WiltedCloudPrepareStageText.saving),
            ("ck-waiting", "Late Night Talk", WiltedCloudPrepareStageText.waitingForLimit),
        ]

        for appearance in WiltedAppearance.allCases {
            for (layout, width, height) in [("wide", 760.0, 860.0), ("narrow", 520.0, 1_400.0)] {
                let model = cloudKeepSnapshotModel("cloud-keep-stages-\(layout)-\(appearance)")
                let rows = stageSpecs.map {
                    cloudKeepRow(id: $0.id, title: $0.title, preparation: .preparing(stage: $0.stage))
                }
                for row in rows {
                    model.installEpisodeForTesting(row)
                    model.seedPodcastQueueMembershipForTesting(row)
                }
                let content = cloudKeepCard(model: model, episodes: rows, appearance: appearance)
                let image = render(
                    content,
                    variant: .init(appearance: appearance, dynamicType: .standard, reduceMotion: false),
                    size: CGSize(width: width, height: height))
                let bitmap = try XCTUnwrap(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
                XCTAssertGreaterThan(distinctColorCount(in: bitmap), 8, "stages drew in \(layout)/\(appearance)")
                assertSnapshot(
                    image,
                    named: WiltedSnapshotContract.shellName(
                        kind: "larder-cloud-keep-stages-\(layout)", appearance: appearance),
                    testName: "testCloudKeepRowStagesPixelBaselines")
            }
        }

        // Verify the rendered status text and quit note presence on wide light rows.
        let model = cloudKeepSnapshotModel("cloud-keep-stages-text")
        let larder = WiltedMacLarderView(model: model, paneMode: .side)
        let workingRow = cloudKeepRow(
            id: "ck-ocr-working", title: "City Council Notes",
            preparation: .preparing(stage: WiltedCloudPrepareStageText.transcribing))
        let workingText = try WiltedMacHeadless.recognizedText(
            larder.larderRow(workingRow, position: 1, count: 1, showsGroupName: false),
            size: CGSize(width: 760, height: 110)
        ).joined(separator: " ")
        XCTAssertTrue(workingText.contains("On Google: transcribing"), workingText)
        XCTAssertTrue(workingText.contains("You can quit Wilted"), workingText)
        XCTAssertFalse(workingText.contains("Preparing"), workingText)

        let collectingRow = cloudKeepRow(
            id: "ck-ocr-collecting", title: "Evening Review",
            preparation: .preparing(stage: WiltedCloudPrepareStageText.collecting))
        let collectingText = try WiltedMacHeadless.recognizedText(
            larder.larderRow(collectingRow, position: 1, count: 1, showsGroupName: false),
            size: CGSize(width: 760, height: 110)
        ).joined(separator: " ")
        XCTAssertTrue(collectingText.contains("Downloading finished episode"), collectingText)
        XCTAssertFalse(collectingText.contains("You can quit Wilted"), collectingText)
    }

    /// Kept-and-idle Prepare, failed with Retry, and Cloud-limit takeover on this Mac,
    /// in wide and narrow layouts, light and dark.
    func testCloudKeepOutcomesPixelBaselines() throws {
        let failureText = WiltedCloudPrepareFailureText.text(for: "transcription_failed")

        for appearance in WiltedAppearance.allCases {
            for (layout, width, height) in [("wide", 760.0, 340.0), ("narrow", 520.0, 460.0)] {
                let model = cloudKeepSnapshotModel("cloud-keep-outcomes-\(layout)-\(appearance)")
                let idle = cloudKeepRow(
                    id: "ck-idle", title: "Kept Under Cloud",
                    download: .notDownloaded, preparation: .notPrepared)
                let failed = cloudKeepRow(
                    id: "ck-failed", title: "Google Run Failed",
                    download: .notDownloaded, preparation: .failed(failureText))
                let takeover = cloudKeepRow(
                    id: "ck-takeover", title: "Limit Reached Episode",
                    download: .completed,
                    preparation: .preparing(stage: WiltedMacModel.cloudLimitTakeoverStage))
                let rows = [idle, failed, takeover]
                for row in rows {
                    model.installEpisodeForTesting(row)
                    model.seedPodcastQueueMembershipForTesting(row)
                }
                model.preparationFailureCauses[failed.id] = failureText

                let content = cloudKeepCard(model: model, episodes: rows, appearance: appearance)
                let image = render(
                    content,
                    variant: .init(appearance: appearance, dynamicType: .standard, reduceMotion: false),
                    size: CGSize(width: width, height: height))
                let bitmap = try XCTUnwrap(image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:)))
                XCTAssertGreaterThan(distinctColorCount(in: bitmap), 8, "outcomes drew in \(layout)/\(appearance)")
                assertSnapshot(
                    image,
                    named: WiltedSnapshotContract.shellName(
                        kind: "larder-cloud-keep-outcomes-\(layout)", appearance: appearance),
                    testName: "testCloudKeepOutcomesPixelBaselines")
            }
        }

        let model = cloudKeepSnapshotModel("cloud-keep-outcomes-text")
        let failed = cloudKeepRow(
            id: "ck-ocr-failed", title: "Google Run Failed",
            download: .notDownloaded, preparation: .failed(failureText))
        let takeover = cloudKeepRow(
            id: "ck-ocr-takeover", title: "Limit Reached Episode",
            download: .completed,
            preparation: .preparing(stage: WiltedMacModel.cloudLimitTakeoverStage))
        for row in [failed, takeover] {
            model.installEpisodeForTesting(row)
            model.seedPodcastQueueMembershipForTesting(row)
        }
        model.preparationFailureCauses[failed.id] = failureText
        let larder = WiltedMacLarderView(model: model, paneMode: .side)
        let failedShown = try WiltedMacHeadless.recognizedText(
            larder.larderRow(failed, position: 1, count: 2, showsGroupName: false),
            size: CGSize(width: 760, height: 110)
        ).joined(separator: " ")
        XCTAssertTrue(failedShown.contains("Google could not transcribe"), failedShown)

        let takeoverShown = try WiltedMacHeadless.recognizedText(
            larder.larderRow(takeover, position: 2, count: 2, showsGroupName: false),
            size: CGSize(width: 760, height: 110)
        ).joined(separator: " ")
        XCTAssertTrue(takeoverShown.contains("Cloud limit reached"), takeoverShown)
    }
}
