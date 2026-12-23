import Foundation

/// The labelled policy digest a fresh preparation would store under the owner's
/// current ad-finding settings, and whether a recorded digest is stale against it.
public enum LabelledPolicyDigestInForce {
    /// The digest a fresh labelled cut would store, or `nil` when the run would
    /// not enter the labelled path: ad removal off or an ad-free feed, or any
    /// not-sent reason (a private show, labeller off, no key or not confirmed).
    /// A run that was not sent records the plain digest, so once its show is sent
    /// this digest differs and Prepare Again is offered.
    ///
    /// While Transcription is Cloud, Google's Gemini finds ads for new episodes,
    /// so the `google-cloud` digest for the current prompt version counts as well.
    /// Both digests are returned, joined by `|`. Compare with `accepts`.
    /// Prepare Again still uses this Mac's provider, so without one it could not
    /// find ads: this returns nil and nothing is offered.
    ///
    /// The daily request cap is ignored (`dailyCapReached` is evaluated as false)
    /// so reaching the cap never changes which episodes are stale.
    public static func digest(
        policy: PodcastPreparationPolicySnapshot,
        input: RemoteLabellingInput,
        preferences: AdLabellerPreferences,
        hasKey: Bool
    ) -> String? {
        let local = localProviderDigest(
            policy: policy, input: input, preferences: preferences, hasKey: hasKey)
        guard let local else { return nil }
        return joined(local, policy: policy, input: input, preferences: preferences)
    }

    /// The digests any fresh preparation under `policy` would store, labelled or
    /// not, joined by `|`. Without a Mac provider the plain digest is in force,
    /// together with Google's while Transcription is Cloud.
    public static func policyDigests(
        policy: PodcastPreparationPolicySnapshot,
        input: RemoteLabellingInput,
        preferences: AdLabellerPreferences,
        hasKey: Bool
    ) -> String {
        let local = localProviderDigest(
            policy: policy, input: input, preferences: preferences, hasKey: hasKey)
            ?? PodcastPreparationPipeline.policyDigest(policy)
        return joined(local, policy: policy, input: input, preferences: preferences)
    }

    private static func joined(
        _ local: String,
        policy: PodcastPreparationPolicySnapshot,
        input: RemoteLabellingInput,
        preferences: AdLabellerPreferences
    ) -> String {
        guard policy.transcriptionModel == .cloud,
              let cloud = cloudDigest(policy: policy, input: input, preferences: preferences)
        else { return local }
        return cloud + "|" + local
    }

    /// Whether `recorded` is one of the digests in `digestInForce`.
    public static func accepts(_ recorded: String, digestInForce: String) -> Bool {
        digestInForce.split(separator: "|").contains { $0 == recorded }
    }

    private static func cloudDigest(
        policy: PodcastPreparationPolicySnapshot,
        input: RemoteLabellingInput,
        preferences: AdLabellerPreferences
    ) -> String? {
        let context = RemoteLabellingContext(
            switchOn: preferences.isEnabled,
            hasKey: true,
            confirmedFeedIDs: Set(preferences.confirmedFeedIDs),
            adFreeFeedIDs: Set(preferences.adFreeFeedIDs),
            dailyCapReached: false
        )
        guard case .labelled = PodcastPreparationPipeline.labellingGate(input: input, context: context)
        else { return nil }
        return PodcastPreparationPipeline.policyDigest(
            policy, labelled: PodcastPreparationPipeline.cloudLabelledRunProvenance)
    }

    /// Whether prepared audio is stale because a digest is in force and differs
    /// from a non-empty recorded digest. An empty recorded digest (backfilled
    /// rows) or a nil digest in force (not labelled) is never stale by digest.
    public static func isStale(recordedDigest: String?, digestInForce: String?) -> Bool {
        guard let digestInForce, !digestInForce.isEmpty else { return false }
        guard let recordedDigest, !recordedDigest.isEmpty else { return false }
        return !accepts(recordedDigest, digestInForce: digestInForce)
    }

    private static func localProviderDigest(
        policy: PodcastPreparationPolicySnapshot,
        input: RemoteLabellingInput,
        preferences: AdLabellerPreferences,
        hasKey: Bool
    ) -> String? {
        let context = RemoteLabellingContext(
            switchOn: preferences.isEnabled,
            hasKey: hasKey,
            confirmedFeedIDs: Set(preferences.confirmedFeedIDs),
            adFreeFeedIDs: Set(preferences.adFreeFeedIDs),
            dailyCapReached: false
        )
        guard case .labelled = PodcastPreparationPipeline.labellingGate(input: input, context: context)
        else { return nil }
        return PodcastPreparationPipeline.policyDigest(
            policy, labelled: PodcastPreparationPipeline.labelledRunProvenance(preferences: preferences))
    }
}
