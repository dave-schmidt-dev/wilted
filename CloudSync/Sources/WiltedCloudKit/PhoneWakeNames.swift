/// Names of the single phone wake record the Mac writes and the subscription the phone registers.
public enum PhoneWakeNames {
    /// The CloudKit record type of the wake record.
    public static let recordType = "PhoneWakeRecord"
    /// Whether the wake subscription filters to `recordType`. When off, the subscription hears every
    /// library change and the identifier changes so a stale subscription is replaced.
    public static let filterEnabled = true
    /// The one wake subscription identifier, following `filterEnabled`.
    public static var subscriptionID: String {
        filterEnabled ? "wilted.phone-wake.v1" : "wilted.phone-wake.unfiltered.v1"
    }
}
