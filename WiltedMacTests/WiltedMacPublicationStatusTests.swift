import AppKit
import SwiftUI
import Vision
import WiltedCloudKit
import WiltedDomain
import WiltedLibrary
import WiltedProducer
import XCTest
@testable import WiltedMac

@MainActor
final class WiltedMacPublicationStatusTests: XCTestCase {
    func testKnownAndUnknownPublicationStatusIsOneSidebarFooterLine() async throws {
        let model = await WiltedMacHeadless.model(self, ["--wilted-ui-fixture-ready", "--wilted-ui-fixture-podcasts"])
        for scale in [WiltedTheme.TextScale.standard, .large] {
            model.setTextScale(scale)
            let width = WiltedTheme.scaled(WiltedMacShellLayout.sidebarIdealWidth, scale: scale)
            let sidebar = WiltedMacSidebar(model: model, mode: .full, onSelect: { _ in })
                .environment(\.wiltedTextScale, scale)
            model.librarySyncActivity.publication = nil
            let unknown = try capturePublicationEvidence(sidebar, model: model, size: CGSize(width: width, height: 700), name: "isolated-unknown-\(scale)").text
            XCTAssertTrue(unknown.localizedCaseInsensitiveContains("Sync activity"), "actual width=\(width): \(unknown)")
            model.librarySyncActivity.publication = try LibraryPublication(id: "sidebar-known",
                publishedAt: Date().addingTimeInterval(-300), writerDeviceID: "synthetic-mac")
            let known = try capturePublicationEvidence(sidebar, model: model, size: CGSize(width: width, height: 700), name: "isolated-known-\(scale)").text
            let expected = WiltedPublicationAge.macSidebarSummary(
                model.librarySyncActivity.publication?.publishedAt, verified: model.libraryPublicationVerified,
                held: model.libraryAccountStatus?.needsReview == true)
            XCTAssertTrue(known.localizedCaseInsensitiveContains(expected), "actual width=\(width), expected=\(expected): \(known)")
            XCTAssertFalse(model.libraryPublicationVerified)
            XCTAssertTrue(known.localizedCaseInsensitiveContains("Sync activity"), known)
        }
        await model.close()
    }

    func testShippingRootHasNoFullWidthPublicationBand() throws {
        let root = try WiltedMacHeadless.viewSource("WiltedMacRootView.swift")
        XCTAssertFalse(root.contains("WiltedPublicationNotice("))
        XCTAssertTrue(root.contains("ToolbarItem(placement: .navigation) { sidebarToggleContent }"))
        XCTAssertTrue(root.contains(".popover(isPresented: $ui.pickerPresented) { destinationPicker }"))
        XCTAssertTrue(root.contains("WiltedMacQueueUtilities(model: model, compact: shell.sidebar == .rail)"))
        let toolbar = try WiltedMacHeadless.viewSource("WiltedMacQueueToolbar.swift")
        XCTAssertTrue(toolbar.contains(".accessibilityValue(activity.publicationSummary)"))
        XCTAssertTrue(toolbar.contains(".help(activity.publicationHelp)"))
        let sidebar = try WiltedMacHeadless.viewSource("WiltedMacSidebar.swift")
        XCTAssertTrue(sidebar.contains("wilted-sidebar-publication-status"))
    }

    func testColdBoundReceiptIsShownSavedUnverifiedWithoutOpeningAccountGate() async throws {
        let model = WiltedMacModel(arguments: [], stateDirectoryOverride: wiltedTemporaryDirectory("publication-status-cold"), storeBootstrap: { try LocalLibraryStore(url: $0) }, preferences: WiltedMacTestPreferences.ephemeral())
        model.startStoreBootstrap(); await model.waitForStoreBootstrap()
        let store = try XCTUnwrap(model.store)
        let owner = CloudKitAccountIdentity.token(for: "synthetic-publication-owner")
        try await store.save(libraryAccountBinding: LocalLibraryAccountBinding(state: .bound, ownerToken: owner))
        let receipt = try LibraryPublication(id: "saved-author", publishedAt: Date(timeIntervalSince1970: 1700000000), writerDeviceID: "mac")
        try await WiltedMacLibraryPublicationStore.store(store).save(.init(ownerToken: owner, fulfilled: receipt))
        let fixture = WiltedMacLibraryAccountFixture()
        let transport = InMemoryLibraryTransport(deviceID: "mac", server: InMemoryLibraryServer(writerDeviceID: "mac"))
        XCTAssertTrue(model.startLibrarySyncIfEnabled(environment: ["WILTED_LIBRARY_SYNC": "1"], transport: transport, account: fixture.source))
        await WiltedMacHeadless.eventually("binding hydrated") { model.libraryAccount?.binding != nil }
        await model.librarySyncController?.publicationHydration?.value
        XCTAssertEqual(model.librarySyncActivity.publication, receipt)
        let text = try captureRootAndPicker(model, width: 1400, scheme: .light, name: "root-cold").lowercased()
        XCTAssertTrue(text.contains("sync activity"), text)
        XCTAssertTrue(model.libraryPublicationQualifier?.contains("unverified") == true)
        XCTAssertFalse(model.libraryAccount?.gate.isOpen ?? true)
        let durable = try await WiltedMacLibraryPublicationStore.store(store).load(owner: owner)
        XCTAssertEqual(durable.fulfilled, receipt)
        XCTAssertNil(durable.pending)
        await model.close()
    }
    func testLateSavedReceiptReadRejectsChangedOwnerBinding() async throws {
        let owner = CloudKitAccountIdentity.token(for: "owner-before")
        let nextOwner = CloudKitAccountIdentity.token(for: "owner-after")
        let binding = try LocalLibraryAccountBinding(state: .bound, ownerToken: owner)
        let box = StatusBindingBox(binding)
        let barrier = PublicationBarrier()
        let receipt = try LibraryPublication(id: "prior", publishedAt: Date(timeIntervalSince1970: 1000), writerDeviceID: "mac")
        let bytes = try JSONEncoder().encode(WiltedMacLibraryPublicationEnvelope(ownerToken: owner, fulfilled: receipt))
        let store = WiltedMacLibraryPublicationStore(loadBytes: { _ in await barrier.hold(); return bytes }, saveBytes: { _, _ in XCTFail("Display hydration must not write") })
        let read = Task { try await store.displayPublication(binding: binding, currentBinding: { await box.value }) }
        await barrier.wait()
        await box.set(try LocalLibraryAccountBinding(state: .quarantined, ownerToken: owner, candidateToken: nextOwner, reason: .ownerMismatch))
        await barrier.release()
        do { _ = try await read.value; XCTFail("Late old-owner receipt was accepted") }
        catch { XCTAssertEqual(error as? LibraryTransportError, .superseded) }
    }
    func testFuturePublicationDateAndMissingReceiptNeverClaimFreshness() {
        let now = Date(timeIntervalSince1970: 2000)
        XCTAssertEqual(WiltedPublicationAge.summary(now.addingTimeInterval(1), verified: true, now: now), "The Mac’s last send time is in the future.")
        XCTAssertEqual(WiltedPublicationAge.summary(nil, verified: true, now: now), "No Mac send time recorded")
        let old = WiltedPublicationAge.summary(now.addingTimeInterval(-100), verified: false, now: now)
        XCTAssertTrue(old.hasPrefix("Saved: Mac last sent library changes"))
        XCTAssertFalse(old.lowercased().contains("fresh"))
        XCTAssertTrue(WiltedPublicationAge.summary(now.addingTimeInterval(-100), verified: true, now: now)
            .hasPrefix("Mac last sent library changes"))
        XCTAssertEqual(WiltedPublicationAge.macSidebarSummary(nil, verified: true, held: false, now: now), "Sync activity")
        XCTAssertEqual(WiltedPublicationAge.macSidebarSummary(now.addingTimeInterval(1), verified: true, held: false, now: now), "Check Mac clock")
    }
    func testSidebarPublicationRequiresVerifiedUnheldOwnerEvenWithSavedTime() {
        let now = Date(timeIntervalSince1970: 2000)
        let saved = now.addingTimeInterval(-300)
        let unknown = "Sync activity"
        XCTAssertEqual(WiltedPublicationAge.macSidebarSummary(saved, verified: false, held: false, now: now), unknown)
        XCTAssertEqual(WiltedPublicationAge.macSidebarSummary(saved, verified: true, held: true, now: now), "Account review needed")
        XCTAssertEqual(WiltedPublicationAge.macSidebarSummary(saved, verified: false, held: true, now: now), "Account review needed")
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        XCTAssertEqual(WiltedPublicationAge.macSidebarSummary(saved, verified: true, held: false, now: now),
                       "Library changes sent \(formatter.localizedString(for: saved, relativeTo: now))")
        XCTAssertEqual(WiltedPublicationAge.macSidebarSummary(nil, verified: true, held: false, now: now), unknown)
        XCTAssertEqual(WiltedPublicationAge.macSidebarSummary(now.addingTimeInterval(1), verified: true, held: false, now: now), "Check Mac clock")
    }

    func testShippingRootAgeStatusRendersAtSystemAndLargeMinimumWidths() async throws {
        for context in ["unknown", "pending", "failed", "held"] {
            let scenario = context == "held" ? "unbound" : "sent"
            let model = await WiltedMacHeadless.model(self, ["--wilted-ui-fixture-ready", "--wilted-ui-fixture-podcasts", "--wilted-ui-fixture-library-sync", scenario])
            if context != "unknown" {
                model.librarySyncActivity.publication = try LibraryPublication(id: "render-saved", publishedAt: Date(timeIntervalSince1970: 1700000000), writerDeviceID: "mac")
            }
            model.librarySyncActivity.isSyncing = context == "pending"
            model.librarySyncActivity.sendFailed = context == "failed"
            for (scale, width) in [(WiltedTheme.TextScale.standard, CGFloat(576)), (.large, 672), (.large, 1400)] {
                model.textScale = scale
                for scheme in [ColorScheme.light, .dark] {
                    let text = try captureRootAndPicker(
                        model, width: width, scheme: scheme,
                        name: "root-\(context)-\(scale)-\(Int(width))-\(scheme)").lowercased()
                    let expected = WiltedPublicationAge.macSidebarSummary(
                        model.librarySyncActivity.publication?.publishedAt, verified: model.libraryPublicationVerified,
                        held: model.libraryAccountStatus?.needsReview == true).lowercased()
                    XCTAssertTrue(text.contains(expected), text)
                    if context == "pending" { XCTAssertTrue(model.libraryPublicationQualifier?.contains("refresh pending") == true) }
                    if context == "failed" { XCTAssertTrue(model.libraryPublicationQualifier?.contains("refresh failed") == true) }
                    if context == "held" { XCTAssertTrue(model.libraryPublicationQualifier?.contains("account review required") == true) }
                }
            }
            await model.close()
        }
    }
    func testRecordedSummaryNamesKeptShowPromotionInsteadOfAdsMayRemain() throws {
        let run = try recordedRun(
            workerOutcome: "cut", storedAdsMayRemain: true,
            leftInReasons: ["house-promotion-disabled"])
        let summary = try XCTUnwrap(WiltedMacModel.recordedSummary(of: run))
        XCTAssertTrue(summary.contains("Show's own promotion kept"), summary)
        XCTAssertFalse(summary.contains("Some ads may remain"), summary)
        XCTAssertTrue(summary.contains("Ads removed"), summary)
    }

    func testRecordedSummaryTreatsAcceptableCutAsPolicyLeftIn() throws {
        let run = try recordedRun(
            workerOutcome: "cut", storedAdsMayRemain: true,
            leftInReasons: ["acceptable-cut"])
        let summary = try XCTUnwrap(WiltedMacModel.recordedSummary(of: run))
        XCTAssertFalse(summary.contains("Some ads may remain"), summary)
        XCTAssertFalse(summary.contains("Show's own promotion kept"), summary)
    }

    func testRecordedSummaryWarnsForOutOfRangeLeftIn() throws {
        let run = try recordedRun(
            workerOutcome: "cut", storedAdsMayRemain: false,
            leftInReasons: ["out-of-range"])
        let summary = try XCTUnwrap(WiltedMacModel.recordedSummary(of: run))
        XCTAssertTrue(summary.contains("Some ads may remain"), summary)
        XCTAssertFalse(summary.contains("Show's own promotion kept"), summary)
    }

    func testRecordedSummaryKeepsStoredFlagWithoutLeftInEvidence() throws {
        let run = try recordedRun(
            workerOutcome: "cut", storedAdsMayRemain: true, leftInReasons: [])
        let summary = try XCTUnwrap(WiltedMacModel.recordedSummary(of: run))
        XCTAssertTrue(summary.contains("Some ads may remain"), summary)
    }

    /// NSHostingView omits native toolbar popovers. Capture the root and its actual
    /// Choose destination content separately, at the popover's own fitted size.
    private func captureRootAndPicker(_ model: WiltedMacModel, width: CGFloat, scheme: ColorScheme,
                                      name: String) throws -> String {
        let root = WiltedMacRootView(model: model)
        let bitmap = try WiltedMacHeadless.render(
            root.environment(\.colorScheme, scheme), size: CGSize(width: width, height: 900))
        XCTAssertEqual(bitmap.pixelsWide, Int(width))
        let image = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                                  uniformTypeIdentifier: "public.png")
        image.name = "window-\(name)"
        image.lifetime = .keepAlways
        add(image)
        let picker = root.destinationPicker.environment(\.colorScheme, scheme)
            .environment(\.wiltedTextScale, model.textScale)
            .background(WiltedTheme.color(.page, scheme: scheme))
        let fitted = NSHostingView(rootView: picker).fittingSize
        XCTAssertLessThanOrEqual(fitted.width, width)
        XCTAssertLessThanOrEqual(fitted.height, bitmap.size.height)
        return try capturePublicationEvidence(picker, model: model, size: fitted, name: "picker-\(name)").text
    }

    /// Uses the actual content proposal. The general OCR helper's 24-point internal margin
    /// would turn a 168-point sidebar into a 120-point sidebar and create test-only clipping.
    private func capturePublicationEvidence<V: View>(
        _ view: V, model: WiltedMacModel, size: CGSize, name: String
    ) throws -> (text: String, bitmap: NSBitmapImageRep) {
        let content = view.frame(width: size.width, height: size.height)
        let mounted = WiltedMacHeadless.hosted(content, size: size)
        defer { mounted.window.contentView = nil }
        let bitmap = try WiltedMacHeadless.snapshot(of: mounted.view)
        let image = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])), uniformTypeIdentifier: "public.png")
        image.name = "footer-native-\(name)"; image.lifetime = .keepAlways; add(image)

        let host = mounted.view
        let nodes = nativeAccessibilityNodes(host)
        let footer = nodes.first { $0.identifier == "wilted-sidebar-publication-status" }
        let summary = WiltedPublicationAge.macSidebarSummary(
            model.librarySyncActivity.publication?.publishedAt, verified: model.libraryPublicationVerified,
            held: model.libraryAccountStatus?.needsReview == true)
        let pointSize = WiltedTheme.scaled(NSFont.preferredFont(forTextStyle: .caption1).pointSize, scale: model.textScale)
        let font = NSFont.systemFont(ofSize: pointSize)
        let textWidth = (summary as NSString).size(withAttributes: [.font: font]).width
        let sidebarWidth = size.width
        let available = sidebarWidth - 2 * WiltedTheme.Spacing.small
        XCTAssertLessThanOrEqual(textWidth, available, "Native font must fit without shrinking or ellipsis")
        if let footer {
            XCTAssertTrue(footer.label.hasPrefix(summary), "Native AX must preserve the exact footer text")
            // Offscreen screen coordinates can differ; a vended footer still needs real extent.
            XCTAssertFalse(footer.frame.isEmpty, "A native AX footer must have a nonempty frame")
            XCTAssertGreaterThanOrEqual(footer.frame.width, textWidth)
        }
        let metrics = XCTAttachment(string: "hostBounds=\(host.bounds) sidebarWidth=\(sidebarWidth) footerAvailable=\(available) font=\(font.fontName) pointSize=\(pointSize) textWidth=\(textWidth) AXFooter=\(String(describing: footer)) AXNodes=\(nodes)")
        metrics.name = "footer-measurements-\(name)"; metrics.lifetime = .keepAlways; add(metrics)

        // Rasterize the short native caption at high resolution without scaling the layout.
        let detail = try WiltedMacHeadless.render(content, size: size, scale: 4)
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate; request.usesLanguageCorrection = true
        request.recognitionLanguages = ["en-US"]; request.minimumTextHeight = 0.004
        try VNImageRequestHandler(cgImage: XCTUnwrap(detail.cgImage)).perform([request])
        let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
        let line = try XCTUnwrap(lines.first(where: { $0.localizedCaseInsensitiveContains(summary) }),
                                 "The actual full sidebar must draw a recognized device sync footer line: \(lines)")
        XCTAssertFalse(line.contains("...") || line.contains("…"), "Actual pixels must not truncate the footer: \(line)")
        let ocr = XCTAttachment(string: lines.joined(separator: "\n"))
        ocr.name = "footer-OCR-\(name)"; ocr.lifetime = .keepAlways; add(ocr)
        // Where AppKit vends the native tree, AX establishes exact spelling. Pixel capture and
        // font/bounds checks above independently establish fit; absent AX still requires exact OCR.
        return (lines.joined(separator: " ") + (footer.map { " " + $0.label } ?? ""), bitmap)
    }

    private func nativeAccessibilityNodes(_ root: Any) -> [(identifier: String, label: String, frame: CGRect)] {
        var seen = Set<ObjectIdentifier>()
        var result: [(identifier: String, label: String, frame: CGRect)] = []
        func visit(_ value: Any, depth: Int) {
            guard depth < 32, let node = value as? NSAccessibilityProtocol,
                  seen.insert(ObjectIdentifier(node as AnyObject)).inserted else { return }
            result.append((node.accessibilityIdentifier() ?? "", WiltedMacHeadless.accessibilityLabel(of: node) ?? "",
                           node.accessibilityFrame()))
            for child in node.accessibilityChildren() ?? [] { visit(child, depth: depth + 1) }
        }
        visit(root, depth: 0)
        return result
    }

    func testReviewNamesUnavailableIdentityAndPublicationConsequence() {
        XCTAssertTrue(WiltedMacLibrarySyncStatus.reviewExplanation.lowercased().contains("name unavailable"))
        XCTAssertTrue(WiltedMacLibrarySyncStatus.reviewExplanation.lowercased().contains("send"))
        XCTAssertTrue(WiltedMacLibrarySyncStatus.reviewExplanation.lowercased().contains("keep held"))
    }

    private func recordedRun(
        workerOutcome: String = "cut",
        storedAdsMayRemain: Bool = false,
        leftInReasons: [String],
        removalKinds: [String] = ["paid advertising"]
    ) throws -> PreparationRunSummary {
        let itemID = try ItemID(rawValue: "summary-episode")
        let requestID = WiltedMacModel.podcastRequestPrefix + itemID.rawValue
        let origin = Date(timeIntervalSince1970: 1_700_000_000)
        var entries: [PreparationJournalEntry] = []
        var emitted = 0.0
        func stamp() -> Timestamp {
            let value = Timestamp(origin.addingTimeInterval(emitted))
            emitted += 1
            return value
        }
        for (index, kind) in removalKinds.enumerated() {
            let ordinal = index + 1
            entries.append(PreparationJournalEntry(
                id: "\(requestID)|ads.detect.span.\(ordinal)#1",
                itemID: itemID, requestID: requestID,
                status: try PreparationStatus(
                    stage: .assembling, detail: "span \(ordinal)", fraction: 0.5, cancellable: true,
                    emittedAt: stamp(),
                    evidence: try PreparationEvidence(kind: "advertisement", fields: [
                        "ordinal": String(ordinal), "startSeconds": "10.000",
                        "endSeconds": "40.000", "label": "sponsor", "confidence": "0.9000",
                        "removalKind": kind,
                    ])
                )
            ))
        }
        for (index, reason) in leftInReasons.enumerated() {
            let ordinal = index + 1
            entries.append(PreparationJournalEntry(
                id: "\(requestID)|ads.left-in.\(ordinal)#1",
                itemID: itemID, requestID: requestID,
                status: try PreparationStatus(
                    stage: .assembling, detail: "left in", fraction: 0.8, cancellable: true,
                    emittedAt: stamp(),
                    evidence: try PreparationEvidence(kind: "advertisement-left-in", fields: [
                        "ordinal": String(ordinal), "reason": reason,
                    ])
                )
            ))
        }
        entries.append(PreparationJournalEntry(
            id: "\(requestID)|pipeline.result#1",
            itemID: itemID, requestID: requestID,
            status: try PreparationStatus(
                stage: .assembling, detail: "worker result", fraction: 0.8, cancellable: true,
                emittedAt: stamp(),
                evidence: try PreparationEvidence(kind: "worker-result", fields: [
                    "adRemovalOutcome": workerOutcome,
                    "adsMayRemain": storedAdsMayRemain ? "true" : "false",
                    "audioChanged": removalKinds.isEmpty ? "false" : "true",
                    "advertisements": String(removalKinds.count),
                    "removedSeconds": removalKinds.isEmpty ? "0.000" : "30.000",
                    "timing": "aligned",
                ])
            )
        ))
        let terminal = try PreparationStatus(
            stage: .completed, detail: "Prepared.", fraction: 1, cancellable: false,
            terminalResult: try PreparationTerminalResult(
                outcome: .succeeded, revisionID: RevisionID(rawValue: "rev-summary")
            ),
            emittedAt: stamp()
        )
        entries.append(PreparationJournalEntry(
            id: "\(requestID)|pipeline.complete", itemID: itemID, requestID: requestID, status: terminal))
        return PreparationRunSummary(
            requestID: requestID, itemID: itemID,
            startedAt: Timestamp(origin), updatedAt: terminal.emittedAt,
            stage: .completed, detail: "Prepared.", fraction: 1, isTerminal: true,
            outcome: .succeeded, failure: nil, entries: entries)
    }
}

private actor StatusBindingBox {
    var value: LocalLibraryAccountBinding
    init(_ value: LocalLibraryAccountBinding) { self.value = value }
    func set(_ value: LocalLibraryAccountBinding) { self.value = value }
}
