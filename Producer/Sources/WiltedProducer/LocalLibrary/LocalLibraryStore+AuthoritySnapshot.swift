import Foundation
import SwiftData
import WiltedDomain
import WiltedLibrary

enum LocalPreparationAuthorityCaptureError: Error, Equatable, Sendable {
    case preparedAudioUnavailable(ItemID)
}

/// Explicit, feed-scoped owner approval for an authority snapshot.
/// The selected episode IDs must exactly match the store plus any already
/// acknowledged supplemental identities; the URL itself never enters the wire payload.
public struct PreparationAuthorityFeedConsent: Sendable {
    public let feedID: ItemID
    public let publicFeedURL: URL
    public let episodeIDs: Set<ItemID>
    public let globalDefaults: FeedAutomationGlobalDefaults
    public let removeAds: Bool
    public let syntheticFixtureLabelsApproved: Bool
    public let timezone: String
    public let offPeakStartMinute: Int?
    public let offPeakEndMinute: Int?

    public init(
        ownerConfirmedPublicFeedURL: URL, feedID: ItemID, episodeIDs: Set<ItemID>,
        globalDefaults: FeedAutomationGlobalDefaults, removeAds: Bool, timezone: String,
        offPeakStartMinute: Int?, offPeakEndMinute: Int?,
        syntheticFixtureLabelsApproved: Bool = false
    ) throws {
        guard Self.isPublicHTTPSFeed(ownerConfirmedPublicFeedURL) else {
            throw PreparationAuthorityError.invalidScope
        }
        guard !syntheticFixtureLabelsApproved || removeAds else {
            throw PreparationAuthorityError.invalidSnapshot
        }
        self.feedID = feedID
        self.publicFeedURL = ownerConfirmedPublicFeedURL
        self.episodeIDs = episodeIDs
        self.globalDefaults = globalDefaults
        self.removeAds = removeAds
        self.syntheticFixtureLabelsApproved = syntheticFixtureLabelsApproved
        self.timezone = timezone
        self.offPeakStartMinute = offPeakStartMinute
        self.offPeakEndMinute = offPeakEndMinute
    }

    private static func isPublicHTTPSFeed(_ url: URL) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https", components.user == nil,
              components.password == nil, components.port == nil,
              components.percentEncodedQuery == nil, components.percentEncodedFragment == nil,
              let host = components.host?.lowercased(), Self.isPublicDNSName(host),
              Self.rawAuthority(url.absoluteString) == host,
              Self.hasNoPathCredential(components.percentEncodedPath) else {
            return false
        }
        return true
    }

    private static func isPublicDNSName(_ host: String) -> Bool {
        guard host.utf8.count <= 253, host.unicodeScalars.allSatisfy({ $0.isASCII }),
              !host.hasSuffix("."), !host.contains(":"), !host.contains("%"),
              !host.contains(".."), !host.contains("xn--"),
              !["localhost", "local", "test", "invalid", "internal", "home.arpa"].contains(host),
              ![".localhost", ".local", ".test", ".invalid", ".internal", ".home.arpa"].contains(where: host.hasSuffix) else {
            return false
        }
        let labels = host.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
        guard labels.count >= 2, labels.allSatisfy({ label in
            label.utf8.count <= 63 && label.range(of: #"^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?$"#,
                                                   options: .regularExpression) != nil
        }), let topLevel = labels.last, topLevel.count >= 2,
              topLevel.utf8.allSatisfy({ (97...122).contains($0) }) else {
            return false
        }
        let numericAddressLabels = labels.allSatisfy { label in
            label.range(of: #"^(?:[0-9]+|0x[0-9a-f]+)$"#,
                        options: .regularExpression) != nil
        }
        return !numericAddressLabels
    }

    private static func rawAuthority(_ absoluteString: String) -> String? {
        guard let scheme = absoluteString.range(of: "://") else { return nil }
        let authorityStart = scheme.upperBound
        let authorityEnd = absoluteString[authorityStart...].firstIndex(where: { "/?#".contains($0) })
            ?? absoluteString.endIndex
        return String(absoluteString[authorityStart..<authorityEnd])
    }

    private static func hasNoPathCredential(_ encodedPath: String) -> Bool {
        guard encodedPath.utf8.count <= 2048, !encodedPath.contains("\\") else { return false }
        let lowered = encodedPath.lowercased()
        guard !["%2f", "%5c", "%2e", "%00", "%25", "%3f", "%23"].contains(where: lowered.contains),
              let path = encodedPath.removingPercentEncoding,
              path.utf8.allSatisfy({ $0 >= 0x20 && $0 < 0x7f }),
              !path.contains("%"), !path.contains("\\") else {
            return false
        }
        let deniedSegments: Set<String> = ["token", "access_token", "auth", "api-key", "apikey",
                                           "secret", "password", "credential", "private"]
        let deniedSubstrings = ["token=", "access_token", "api_key", "api-key", "apikey", "auth=",
                                "secret", "password", "credential", "private"]
        let segments = path.split(separator: "/", omittingEmptySubsequences: false)
        guard !segments.contains(where: { $0 == "." || $0 == ".." }) else { return false }
        return segments.allSatisfy { segment in
            let value = segment.lowercased()
            return !deniedSegments.contains(value)
                && !deniedSubstrings.contains(where: value.contains)
        }
    }
}

private struct AuthorityDuplicateChoice {
    let state: PreparationAuthorityEpisode.DuplicateState
    let members: [String]
}

extension LocalLibraryStore {
    /// Captures only one explicitly approved public podcast feed. Fingerprints
    /// are SHA-256 over the UTF-8 bytes of `PodcastEpisodeIdentityMatcher.normalizedTitle`;
    /// dates and durations are rounded to milliseconds. Titles, URLs, listening
    /// history and removal reasons stay on this device.
    public func capturePreparationAuthoritySnapshot(
        scope: PreparationAuthorityScope, consent: PreparationAuthorityFeedConsent
    ) throws -> PreparationAuthoritySnapshot {
        guard scope.feedID == consent.feedID.rawValue else { throw PreparationAuthorityError.wrongScope }
        let journalStore = try PreparationAuthorityJournalStore(
            libraryURL: url, feedID: consent.feedID.rawValue, environment: preparationAuthorityEnvironment
        )
        if consent.syntheticFixtureLabelsApproved,
           try journalStore.requireLocalAdmissionIfProductionStore() {
            throw PreparationAuthorityError.activeStoreCannotUseSyntheticTransfer
        }
        let priorSupplement = try journalStore.supplementalSnapshotForOptInCapture()
        if let priorSupplement {
            try priorSupplement.validate()
            guard Self.authorityScopeIdentityMatches(priorSupplement.scope, scope) else {
                throw PreparationAuthorityError.wrongScope
            }
        }

        let context = ModelContext(container)
        let feedRaw = consent.feedID.rawValue
        var feedQuery = FetchDescriptor<LocalLibrarySchemaV17Models.PodcastFeedRecord>(
            predicate: #Predicate { $0.id == feedRaw }
        )
        feedQuery.fetchLimit = 1
        guard let feed = try context.fetch(feedQuery).first,
              feed.resolvedSourceKind == LocalLibrarySchemaV17Models.PodcastFeedRecord.podcastSourceKind,
              feed.canonicalURL == consent.publicFeedURL.absoluteString else {
            throw PreparationAuthorityError.invalidSnapshot
        }

        let storedEpisodes = try context.fetch(FetchDescriptor<LocalLibrarySchemaV13Models.PodcastEpisodeRecord>(
            predicate: #Predicate { $0.feedID == feedRaw },
            sortBy: [SortDescriptor(\.id)]
        ))
        let storedIDs = storedEpisodes.compactMap { try? ItemID(rawValue: $0.id) }
        guard storedIDs.count == storedEpisodes.count, Set(storedIDs).count == storedIDs.count else {
            throw PreparationAuthorityError.invalidSnapshot
        }
        let storedSet = Set(storedIDs)
        let priorRecords = Dictionary(uniqueKeysWithValues: (priorSupplement?.records ?? []).compactMap { record in
            record.episode.map { ($0.episodeID, $0) }
        })
        let expectedIDs = storedSet.union(priorRecords.keys.compactMap { try? ItemID(rawValue: $0) })
        guard expectedIDs == consent.episodeIDs else {
            throw PreparationAuthorityError.invalidSnapshot
        }

        let episodeRawIDs = Set(storedIDs.map(\.rawValue))
        let listening = try context.fetch(FetchDescriptor<LocalLibrarySchemaV10Models.PodcastListeningRecord>(
            predicate: #Predicate { episodeRawIDs.contains($0.id) }
        ))
        let completedIDs = Set(listening.compactMap { $0.completedAt == nil ? nil : $0.id })

        let decisions = try context.fetch(FetchDescriptor<LocalLibrarySchemaV16Models.EpisodeDecisionRecord>(
            predicate: #Predicate { episodeRawIDs.contains($0.episodeID) }
        ))
        var decisionByID: [String: PreparationAuthorityEpisode.Decision] = [:]
        for record in decisions {
            guard let decision = EpisodeDecision(rawValue: record.decision),
                  EpisodeDecisionSource(rawValue: record.source) != nil,
                  decisionByID[record.episodeID] == nil else {
                throw PreparationAuthorityError.invalidSnapshot
            }
            // The wire needs only a current owner choice, never its source, rule or timestamp.
            decisionByID[record.episodeID] = record.source == EpisodeDecisionSource.manual.rawValue
                ? Self.authorityDecision(decision) : .undecided
        }

        let policy = try Self.authorityPolicy(for: feedRaw, in: context, consent: consent)
        let localDuplicates = try Self.authorityDuplicateChoices(
            feedID: feedRaw, episodeIDs: Set(consent.episodeIDs.map(\.rawValue)), in: context
        )
        let latestPreparedRevision = try Self.latestPreparedRevisionIDs(for: episodeRawIDs, in: context)

        var episodesByID: [String: PreparationAuthorityEpisode] = [:]
        for record in storedEpisodes {
            guard let itemID = try? ItemID(rawValue: record.id), record.feedID == feedRaw,
                  URL(string: record.feedURL) == consent.publicFeedURL else {
                throw PreparationAuthorityError.invalidSnapshot
            }
            let normalized = PodcastEpisodeIdentityMatcher.normalizedTitle(record.title)
            guard !normalized.isEmpty else { throw PreparationAuthorityError.invalidSnapshot }
            let fingerprint = MediaHash.sha256(text: normalized)
            let duplicate = localDuplicates[record.id] ?? priorRecords[record.id].map {
                AuthorityDuplicateChoice(state: $0.duplicateState, members: $0.duplicateMembers)
            } ?? AuthorityDuplicateChoice(state: .none, members: [])
            let prior = priorRecords[record.id]
            let locallyExcluded = completedIDs.contains(record.id) || record.removalKind != nil
            episodesByID[record.id] = try PreparationAuthorityEpisode(
                episodeID: itemID.rawValue, fingerprint: fingerprint,
                publishedAtMilliseconds: try Self.authorityMilliseconds(record.publishedTime),
                durationMilliseconds: try Self.authorityMilliseconds(record.durationSeconds),
                byteCount: record.enclosureByteCount,
                eligibility: locallyExcluded ? .excluded : .eligible,
                decision: decisionByID[record.id].flatMap { $0 == .undecided ? nil : $0 } ?? prior?.decision ?? .undecided,
                duplicateState: duplicate.state, duplicateMembers: duplicate.members,
                preparedRevisionID: latestPreparedRevision[record.id] ?? prior?.preparedRevisionID
            )
        }
        for (id, episode) in priorRecords where episodesByID[id] == nil {
            episodesByID[id] = episode
        }

        let priorCursor = priorSupplement?.records.first(where: { $0.kind == .cursor })?.cursor
        let cursor = try priorCursor ?? PreparationAuthorityCursor(sequence: 0, tokenDigest: nil)
        var records: [PreparationAuthoritySnapshotRecord] = episodesByID.values.map { .episode($0) }
        records.append(.cursor(cursor))
        records.append(policy)
        let snapshot = try PreparationAuthoritySnapshot(scope: scope, records: records)
        try snapshot.validate(expectedScope: scope)
        return snapshot
    }

    /// Verifies that a handback still contains every stored identity unchanged.
    /// Cloud-only identities remain in the confirmed sidecar; this does not
    /// create SwiftData episode, completion, or local revision rows.
    public func validatePreparationAuthorityHandback(_ snapshot: PreparationAuthoritySnapshot) throws {
        try snapshot.validate()
        let feedRaw = snapshot.scope.feedID
        var feedQuery = FetchDescriptor<LocalLibrarySchemaV17Models.PodcastFeedRecord>(
            predicate: #Predicate { $0.id == feedRaw }
        )
        feedQuery.fetchLimit = 1
        guard let feed = try ModelContext(container).fetch(feedQuery).first else {
            throw PreparationAuthorityError.snapshotMismatch
        }
        let canonicalURL = URL(string: feed.canonicalURL)
        let localRows = try ModelContext(container).fetch(FetchDescriptor<LocalLibrarySchemaV13Models.PodcastEpisodeRecord>(
            predicate: #Predicate { $0.feedID == feedRaw }
        ))
        let returned: [String: PreparationAuthoritySnapshotRecord] = Dictionary(uniqueKeysWithValues: snapshot.records.compactMap { record in
            record.episode.map { ($0.episodeID, record) }
        })
        for row in localRows {
            guard let url = URL(string: row.feedURL), url == canonicalURL,
                  let identity = returned[row.id]?.episode else {
                throw PreparationAuthorityError.snapshotMismatch
            }
            let normalized = PodcastEpisodeIdentityMatcher.normalizedTitle(row.title)
            guard !normalized.isEmpty,
                  identity.fingerprint == MediaHash.sha256(text: normalized),
                  identity.publishedAtMilliseconds == (try Self.authorityMilliseconds(row.publishedTime)),
                  identity.durationMilliseconds == (try Self.authorityMilliseconds(row.durationSeconds)),
                  identity.byteCount == row.enclosureByteCount else {
                throw PreparationAuthorityError.snapshotMismatch
            }
        }
    }

    /// Reads the exact acknowledged server snapshot for later supplemental-Larder projection.
    public func confirmedPreparationAuthoritySnapshot(for feedID: ItemID) throws -> PreparationAuthoritySnapshot? {
        try PreparationAuthorityJournalStore(
            libraryURL: url, feedID: feedID.rawValue, environment: preparationAuthorityEnvironment
        ).confirmedSupplementalSnapshot()
    }

    private static func authorityScopeIdentityMatches(
        _ left: PreparationAuthorityScope, _ right: PreparationAuthorityScope
    ) -> Bool {
        left.ownerID == right.ownerID && left.projectID == right.projectID
            && left.producerID == right.producerID && left.feedID == right.feedID
            && left.protocolVersion == right.protocolVersion
            && left.epoch < Int.max && right.epoch == left.epoch + 1
    }

    private static func authorityMilliseconds(_ date: Date?) throws -> Int64? {
        guard let date else { return nil }
        let scaled = date.timeIntervalSince1970 * 1_000
        guard scaled.isFinite, scaled >= 0, scaled < Double(Int64.max) else {
            throw PreparationAuthorityError.invalidSnapshot
        }
        return Int64(scaled.rounded(.toNearestOrAwayFromZero))
    }

    private static func authorityMilliseconds(_ seconds: Double?) throws -> Int64? {
        guard let seconds else { return nil }
        let scaled = seconds * 1_000
        guard scaled.isFinite, scaled >= 0, scaled < Double(Int64.max) else {
            throw PreparationAuthorityError.invalidSnapshot
        }
        return Int64(scaled.rounded(.toNearestOrAwayFromZero))
    }

    private static func authorityDecision(_ decision: EpisodeDecision) -> PreparationAuthorityEpisode.Decision {
        switch decision {
        case .keep: .keep
        case .skip: .skip
        }
    }

    private static func authorityPolicy(
        for feedID: String, in context: ModelContext, consent: PreparationAuthorityFeedConsent
    ) throws -> PreparationAuthoritySnapshotRecord {
        let records = try context.fetch(FetchDescriptor<LocalLibrarySchemaV17Models.PodcastFeedPolicyRecord>(
            predicate: #Predicate { $0.feedID == feedID }
        ))
        guard records.count <= 1 else { throw PreparationAuthorityError.invalidSnapshot }
        let local = try records.first.map { record -> FeedAutomationPolicy in
            guard let autoKeep = FeedAutomationOverride(rawValue: record.autoKeep),
                  let autoDownload = FeedAutomationOverride(rawValue: record.autoDownload),
                  let autoPrepare = FeedAutomationOverride(rawValue: record.autoPrepare),
                  record.keptLimit == nil || record.keptLimit! > 0 else {
                throw PreparationAuthorityError.invalidSnapshot
            }
            return FeedAutomationPolicy(
                autoKeep: autoKeep, autoDownload: autoDownload, autoPrepare: autoPrepare,
                keptLimit: record.keptLimit.map(FeedKeptLimitOverride.explicit) ?? .useGlobal
            )
        } ?? FeedAutomationPolicy()
        let effective = local.resolved(using: consent.globalDefaults)
        return .policy(try PreparationAuthorityPolicy(
            autoKeep: effective.autoKeep, autoDownload: effective.autoDownload,
            autoPrepare: effective.autoPrepare, keptLimit: effective.keptLimit,
            removeAds: consent.removeAds, timezone: consent.timezone,
            offPeakStartMinute: consent.offPeakStartMinute, offPeakEndMinute: consent.offPeakEndMinute,
            adFree: consent.syntheticFixtureLabelsApproved ? false : nil,
            removeSelfPromotion: consent.syntheticFixtureLabelsApproved ? false : nil,
            cloudLabellingApproved: consent.syntheticFixtureLabelsApproved ? true : nil,
            cloudLabelProvider: consent.syntheticFixtureLabelsApproved ? "fixture" : nil
        ))
    }

    private static func authorityDuplicateChoices(
        feedID: String, episodeIDs: Set<String>, in context: ModelContext
    ) throws -> [String: AuthorityDuplicateChoice] {
        let records = try context.fetch(FetchDescriptor<LocalLibrarySchemaV20Models.EpisodeAssociationRecord>(
            predicate: #Predicate { $0.feedID == feedID }
        ))
        var result: [String: AuthorityDuplicateChoice] = [:]
        for record in records {
            guard let evidence = try? decodeEpisodeAssociationEvidence(record.evidence),
                  let members = try? JSONDecoder().decode([ItemID].self, from: record.members) else {
                throw PreparationAuthorityError.invalidSnapshot
            }
            let sorted = members.map(\.rawValue).sorted()
            guard members.count >= 2, Set(members).count == members.count,
                  members.contains(where: { $0.rawValue == record.representativeID }),
                  members.allSatisfy({ episodeIDs.contains($0.rawValue) }) else {
                throw PreparationAuthorityError.invalidSnapshot
            }
            let choice: AuthorityDuplicateChoice
            let targets: [String]
            switch evidence {
            case .pendingPossibleDuplicate(let flag):
                guard !record.isActive, record.reversedAt == nil,
                      flag.feedID.rawValue == feedID, flag.incomingID.rawValue == record.representativeID,
                      Set([flag.incomingID] + flag.candidateIDs) == Set(members) else {
                    throw PreparationAuthorityError.invalidSnapshot
                }
                choice = AuthorityDuplicateChoice(state: .held, members: sorted)
                targets = [record.representativeID]
            case .ownerConfirmed:
                choice = AuthorityDuplicateChoice(state: record.isActive ? .same : .different, members: sorted)
                targets = sorted
            case .explicitlyDifferent(let flag):
                guard !record.isActive, record.reversedAt != nil,
                      flag.feedID.rawValue == feedID, flag.incomingID.rawValue == record.representativeID,
                      Set([flag.incomingID] + flag.candidateIDs) == Set(members) else {
                    throw PreparationAuthorityError.invalidSnapshot
                }
                choice = AuthorityDuplicateChoice(state: .different, members: sorted)
                targets = [record.representativeID]
            }
            for target in targets {
                if let prior = result[target], prior.state != choice.state || prior.members != choice.members {
                    throw PreparationAuthorityError.invalidSnapshot
                }
                result[target] = choice
            }
        }
        return result
    }

    private static func latestPreparedRevisionIDs(
        for episodeIDs: Set<String>, in context: ModelContext
    ) throws -> [String: String] {
        guard !episodeIDs.isEmpty else { return [:] }
        let revisions = try context.fetch(FetchDescriptor<LocalLibrarySchemaV3Models.RevisionRecord>(
            predicate: #Predicate { episodeIDs.contains($0.itemID) },
            sortBy: [SortDescriptor(\.createdAt, order: .reverse)]
        ))
        var newest: [String: LocalLibrarySchemaV3Models.RevisionRecord] = [:]
        for revision in revisions where newest[revision.itemID] == nil {
            newest[revision.itemID] = revision
        }
        let currentEligibility = PodcastPreparationEligibility.current.rawValue
        let outcomes = try context.fetch(FetchDescriptor<LocalLibrarySchemaV10Models.PodcastPreparationOutcomeRecord>(
            predicate: #Predicate { episodeIDs.contains($0.episodeID) && $0.eligibility == currentEligibility }
        ))
        var currentOutcomeByItem: [String: String] = [:]
        for outcome in outcomes {
            guard currentOutcomeByItem[outcome.episodeID] == nil else {
                throw PreparationAuthorityError.invalidSnapshot
            }
            currentOutcomeByItem[outcome.episodeID] = outcome.revisionID
        }
        var result: [String: String] = [:]
        for itemRaw in currentOutcomeByItem.keys where newest[itemRaw] == nil {
            guard let itemID = try? ItemID(rawValue: itemRaw) else {
                throw PreparationAuthorityError.invalidSnapshot
            }
            throw LocalPreparationAuthorityCaptureError.preparedAudioUnavailable(itemID)
        }
        for (itemRaw, revision) in newest {
            guard let currentOutcome = currentOutcomeByItem[itemRaw] else { continue }
            guard let itemID = try? ItemID(rawValue: itemRaw),
                  let revisionID = try? RevisionID(rawValue: revision.id) else {
                throw PreparationAuthorityError.invalidSnapshot
            }
            guard currentOutcome == revision.id,
                  let mediaURLString = revision.mediaURL,
                  let mediaURL = URL(string: mediaURLString), mediaURL.isFileURL,
                  let mediaValues = try? mediaURL.resourceValues(
                    forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
                  ), mediaValues.isRegularFile == true, mediaValues.isSymbolicLink != true,
                  let mediaFileSize = mediaValues.fileSize,
                  Int64(exactly: mediaFileSize) == revision.byteCount else {
                throw LocalPreparationAuthorityCaptureError.preparedAudioUnavailable(itemID)
            }
            let audio: AudioRevision
            do {
                audio = try AudioRevision(
                    itemID: itemID, revisionID: revisionID, durationSeconds: revision.durationSeconds,
                    byteCount: revision.byteCount, contentHash: revision.contentHash,
                    mediaType: revision.mediaType, createdAt: Timestamp(revision.createdAt),
                    schemaVersion: revision.schemaVersion
                )
            } catch {
                throw LocalPreparationAuthorityCaptureError.preparedAudioUnavailable(itemID)
            }
            let namespaced = try RevisionID.derive(podcastDownloadedAudioItemID: audio.itemID,
                                                   contentHash: audio.contentHash)
            let legacy = try RevisionID.derive(downloadedAudioContentHash: audio.contentHash)
            guard revisionID == namespaced || revisionID == legacy else {
                throw LocalPreparationAuthorityCaptureError.preparedAudioUnavailable(itemID)
            }
            guard (try? MediaHash.sha256(fileAt: mediaURL)) == audio.contentHash else {
                throw LocalPreparationAuthorityCaptureError.preparedAudioUnavailable(itemID)
            }
            result[itemRaw] = revisionID.rawValue
        }
        return result
    }
}
