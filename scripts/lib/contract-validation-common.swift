import Foundation

enum ContractValidationError: Error, CustomStringConvertible {
    case invalid(String)

    var description: String {
        if case .invalid(let message) = self { return message }
        return "invalid contract"
    }
}

typealias JSON = [String: Any]
typealias JSONObject = JSON

enum TimestampStringPolicy {
    case timestampStringOrNull
    case nonEmptyString
}

func fail(_ message: String) throws -> Never {
    throw ContractValidationError.invalid(message)
}

func object(_ value: Any?, _ path: String) throws -> JSON {
    guard let value = value as? JSON else { try fail("\(path) must be an object") }
    return value
}

func nonEmptyString(_ value: Any?, _ path: String) throws -> String {
    guard let value = value as? String, !value.isEmpty else {
        try fail("\(path) must be a non-empty string")
    }
    return value
}

func string(_ object: JSONObject, _ key: String, _ path: String) throws -> String {
    try nonEmptyString(object[key], "\(path).\(key)")
}

func bool(_ value: Any?, _ path: String) throws -> Bool {
    guard let value = value as? NSNumber, String(cString: value.objCType) == "c" else {
        try fail("\(path) must be a boolean")
    }
    return value.boolValue
}

func bool(_ object: JSONObject, _ key: String, _ path: String) throws -> Bool {
    guard let value = object[key] as? Bool else {
        try fail("\(path).\(key) must be a boolean")
    }
    return value
}

func number(_ value: Any?, _ path: String) throws -> Double {
    guard let value = value as? NSNumber, String(cString: value.objCType) != "c" else {
        try fail("\(path) must be a number")
    }
    return value.doubleValue
}

func number(_ object: JSONObject, _ key: String, _ path: String) throws -> Double {
    guard let value = object[key] as? NSNumber else {
        try fail("\(path).\(key) must be a number")
    }
    return value.doubleValue
}

func integer(_ value: Any?, _ path: String) throws -> Int {
    let parsedValue = try number(value, path)
    guard parsedValue.isFinite, parsedValue.rounded() == parsedValue else {
        try fail("\(path) must be an integer")
    }
    return Int(parsedValue)
}

func integer(_ object: JSONObject, _ key: String, _ path: String) throws -> Int {
    let parsedValue = try number(object, key, path)
    guard parsedValue.rounded() == parsedValue else {
        try fail("\(path).\(key) must be an integer")
    }
    return Int(parsedValue)
}

func assertEqual<T: Equatable>(_ actual: T, _ expected: T, _ label: String) throws {
    guard actual == expected else { try fail("\(label): expected \(expected), got \(actual)") }
}

private let timestampKeySuffixes = ["At", "Time"]
private let timestampPattern = try! NSRegularExpression(
    pattern: #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?Z$"#
)
private let timestampFormatter: ISO8601DateFormatter = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter
}()
private let timestampFormatterWithoutFractions: ISO8601DateFormatter = {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime]
    return formatter
}()

func validateTimestamps(
    _ value: Any,
    path: String = "fixture",
    stringPolicy: TimestampStringPolicy = .timestampStringOrNull
) throws {
    if let object = value as? JSON {
        for key in object.keys.sorted() {
            let child = object[key]!
            if timestampKeySuffixes.contains(where: { key.hasSuffix($0) }), !(child is NSNull) {
                let timestamp: String
                switch stringPolicy {
                case .timestampStringOrNull:
                    guard let stringValue = child as? String else {
                        try fail("\(path).\(key) must be a timestamp string or null")
                    }
                    timestamp = stringValue
                case .nonEmptyString:
                    timestamp = try nonEmptyString(child, "\(path).\(key)")
                }

                let range = NSRange(timestamp.startIndex..<timestamp.endIndex, in: timestamp)
                let shapeMatches = timestampPattern.firstMatch(in: timestamp, range: range) != nil
                let parses = timestampFormatter.date(from: timestamp) != nil
                    || timestampFormatterWithoutFractions.date(from: timestamp) != nil
                guard shapeMatches && parses else {
                    try fail("\(path).\(key) must be UTC ISO 8601 ending in Z")
                }
            }
            try validateTimestamps(child, path: "\(path).\(key)", stringPolicy: stringPolicy)
        }
    } else if let array = value as? [Any] {
        for (index, child) in array.enumerated() {
            try validateTimestamps(child, path: "\(path)[\(index)]", stringPolicy: stringPolicy)
        }
    }
}

func cloudExactKeys(_ value: JSONObject, _ expected: Set<String>, _ path: String) throws {
    let actual = Set(value.keys)
    guard actual == expected else {
        let missing = expected.subtracting(actual).sorted().joined(separator: ",")
        let extra = actual.subtracting(expected).sorted().joined(separator: ",")
        try fail("\(path) keys mismatch; missing=[\(missing)] extra=[\(extra)]")
    }
}

func cloudSyntheticURL(_ value: Any?, _ path: String) throws -> URLComponents {
    let raw = try nonEmptyString(value, path)
    guard let components = URLComponents(string: raw), components.scheme?.lowercased() == "https",
          components.host?.lowercased().hasSuffix(".example.test") == true,
          components.user == nil, components.password == nil else {
        try fail("\(path) must be a credential-free synthetic HTTPS URL")
    }
    return components
}

func cloudID(_ value: Any?, _ prefix: String, _ path: String) throws -> String {
    let raw = try nonEmptyString(value, path)
    guard raw.range(of: "^\(prefix)-[0-9a-f]{64}$", options: .regularExpression) != nil else {
        try fail("\(path) must be a valid \(prefix) identity")
    }
    return raw
}

func validateCloudParity(input: JSONObject, expected: JSONObject, path: String) throws {
    try cloudExactKeys(input, ["identityVectors", "articleFeedURL", "mediaExamples", "labelExamples", "catalog", "labelPromptVersion", "labelVectors"], "\(path).input")
    try cloudExactKeys(expected, ["identityVectors", "labelExamples", "namespace", "mediaExamples", "catalog", "rejections"], "\(path).expected")
    let names: Set<String> = [
        "guid-canonical", "guid-churn", "guid-other-feed", "fallback-one", "fallback-churn", "query-changed",
        "unicode-url", "empty-query", "percent-ascii", "space-url", "fallback-unicode", "punctuation-url"
    ]
    guard let vectors = input["identityVectors"] as? [Any], vectors.count == names.count else {
        try fail("\(path) must contain all twelve identity vectors")
    }
    var seenNames = Set<String>()
    for (index, raw) in vectors.enumerated() {
        let vectorPath = "\(path).input.identityVectors[\(index)]"
        let vector = try object(raw, vectorPath)
        try cloudExactKeys(vector, ["name", "feedURL", "xml"], vectorPath)
        let name = try nonEmptyString(vector["name"], "\(vectorPath).name")
        guard names.contains(name), seenNames.insert(name).inserted else { try fail("\(path) has an unknown or duplicate identity vector") }
        _ = try cloudSyntheticURL(vector["feedURL"], "\(vectorPath).feedURL")
        let xml = try nonEmptyString(vector["xml"], "\(vectorPath).xml")
        let upper = xml.uppercased()
        guard xml.utf8.count <= 32_768, xml.hasPrefix("<rss"), xml.contains("<channel>"),
              xml.contains("<item>"), xml.contains("<enclosure"), xml.hasSuffix("</rss>"),
              !upper.contains("<!DOCTYPE"), !upper.contains("<!ENTITY") else {
            try fail("\(vectorPath).xml is not a bounded synthetic RSS item")
        }
    }
    guard seenNames == names else { try fail("\(path) is missing an identity vector") }
    _ = try cloudSyntheticURL(input["articleFeedURL"], "\(path).input.articleFeedURL")

    guard let outputs = expected["identityVectors"] as? [Any], outputs.count == vectors.count else {
        try fail("\(path) input and expected identity counts differ")
    }
    var outputNames = Set<String>()
    var identityOutputs: [String: JSONObject] = [:]
    for (index, raw) in outputs.enumerated() {
        let outputPath = "\(path).expected.identityVectors[\(index)]"
        let output = try object(raw, outputPath)
        try cloudExactKeys(output, ["name", "canonicalFeedURL", "feedID", "itemID", "normalizedGUID", "canonicalEnclosureURL"], outputPath)
        let name = try nonEmptyString(output["name"], "\(outputPath).name")
        guard names.contains(name), outputNames.insert(name).inserted else { try fail("\(path) has an unknown or duplicate expected identity") }
        for key in ["canonicalFeedURL", "canonicalEnclosureURL"] {
            let url = try cloudSyntheticURL(output[key], "\(outputPath).\(key)")
            guard url.scheme == "https", url.host == url.host?.lowercased(), url.fragment == nil, url.port != 443 else {
                try fail("\(outputPath).\(key) is not canonical")
            }
        }
        _ = try cloudID(output["feedID"], "item", "\(outputPath).feedID")
        _ = try cloudID(output["itemID"], "item", "\(outputPath).itemID")
        if !(output["normalizedGUID"] is NSNull) { _ = try nonEmptyString(output["normalizedGUID"], "\(outputPath).normalizedGUID") }
        identityOutputs[name] = output
    }
    guard outputNames == names else { try fail("\(path) is missing an expected identity") }
    let guid = identityOutputs["guid-canonical"]!
    let churn = identityOutputs["guid-churn"]!
    let otherFeed = identityOutputs["guid-other-feed"]!
    let fallback = identityOutputs["fallback-one"]!
    let fallbackChurn = identityOutputs["fallback-churn"]!
    let queryChanged = identityOutputs["query-changed"]!
    guard guid["feedID"] as? String == churn["feedID"] as? String,
          guid["itemID"] as? String == churn["itemID"] as? String,
          guid["canonicalEnclosureURL"] as? String != churn["canonicalEnclosureURL"] as? String,
          guid["itemID"] as? String != otherFeed["itemID"] as? String,
          fallback["itemID"] as? String != fallbackChurn["itemID"] as? String,
          guid["feedID"] as? String != queryChanged["feedID"] as? String,
          guid["itemID"] as? String != queryChanged["itemID"] as? String else {
        try fail("identity vectors do not preserve the documented GUID and URL churn rules")
    }

    let mediaInput = try object(input["mediaExamples"], "\(path).input.mediaExamples")
    let mediaExpected = try object(expected["mediaExamples"], "\(path).expected.mediaExamples")
    try cloudExactKeys(mediaInput, ["primary", "changed"], "\(path).input.mediaExamples")
    try cloudExactKeys(mediaExpected, ["primary", "changed"], "\(path).expected.mediaExamples")
    var mediaOutputs: [String: JSONObject] = [:]
    for key in ["primary", "changed"] {
        let source = try object(mediaInput[key], "\(path).input.mediaExamples.\(key)")
        try cloudExactKeys(source, ["utf8", "range"], "media source")
        let bytes = Data(try nonEmptyString(source["utf8"], "media UTF-8 sample").utf8)
        let requestedRange = try object(source["range"], "media range")
        try cloudExactKeys(requestedRange, ["start", "end"], "media range")
        let start = try integer(requestedRange["start"], "media range start")
        let end = try integer(requestedRange["end"], "media range end")
        guard start >= 0, end >= start, end < bytes.count else { try fail("media range is outside the synthetic bytes") }

        let output = try object(mediaExpected[key], "\(path).expected.mediaExamples.\(key)")
        try cloudExactKeys(output, ["byteCount", "contentHash", "revisionID", "range"], "expected media")
        guard try integer(output["byteCount"], "media byteCount") == bytes.count else { try fail("media byteCount does not match the sample") }
        let hash = try nonEmptyString(output["contentHash"], "media contentHash")
        guard hash.range(of: #"^sha256:[0-9a-f]{64}$"#, options: .regularExpression) != nil else { try fail("media contentHash must be lowercase SHA-256") }
        _ = try cloudID(output["revisionID"], "rev", "media revisionID")
        let range = try object(output["range"], "expected media range")
        try cloudExactKeys(range, ["start", "end", "base64"], "expected media range")
        guard try integer(range["start"], "range start") == start,
              try integer(range["end"], "range end") == end,
              let rangeBytes = Data(base64Encoded: try nonEmptyString(range["base64"], "range base64")),
              rangeBytes == bytes.subdata(in: start..<(end + 1)) else { try fail("expected range does not match the media bytes") }
        mediaOutputs[key] = output
    }
    let primaryMedia = mediaOutputs["primary"]!
    let changedMedia = mediaOutputs["changed"]!
    guard primaryMedia["contentHash"] as? String != changedMedia["contentHash"] as? String,
          primaryMedia["revisionID"] as? String != changedMedia["revisionID"] as? String else {
        try fail("changed media must have a new immutable revision")
    }

    guard let labels = input["labelExamples"] as? [Any], labels.count == 2 else { try fail("two label examples are required") }
    var states = Set<String>()
    for raw in labels {
        let label = try object(raw, "label example")
        try cloudExactKeys(label, ["state"], "label example")
        let state = try nonEmptyString(label["state"], "label state")
        guard ["ready", "preparing"].contains(state), states.insert(state).inserted else { try fail("unsupported or duplicate label state") }
    }
    guard let labelOutputs = expected["labelExamples"] as? [Any], labelOutputs.count == labels.count else {
        try fail("two expected label examples are required")
    }
    var outputStates = Set<String>()
    for raw in labelOutputs {
        let label = try object(raw, "expected label example")
        try cloudExactKeys(label, ["state", "label"], "expected label example")
        let state = try nonEmptyString(label["state"], "expected label state")
        let output = try nonEmptyString(label["label"], "expected label output")
        guard states.contains(state), outputStates.insert(state).inserted,
              output == (state == "ready" ? "Ready" : "Preparing") else {
            try fail("expected label example is not deterministic")
        }
    }
    guard outputStates == states else { try fail("input and expected label states differ") }

    let promptVersion = try nonEmptyString(input["labelPromptVersion"], "\(path).input.labelPromptVersion")
    guard promptVersion == "labeller-prompt-v1" else { try fail("unsupported label prompt version") }
    guard let labelVectors = input["labelVectors"] as? [Any], labelVectors.count == 4 else {
        try fail("cloud parity must contain exactly four label vectors")
    }
    let expectedVectorNames: Set<String> = [
        "mixed-valid-and-unknown", "acceptable-house-promo", "overlong-break", "invalid-envelope"
    ]
    var seenLabelVectorNames = Set<String>()
    for (index, rawVector) in labelVectors.enumerated() {
        let vectorPath = "\(path).input.labelVectors[\(index)]"
        let vector = try object(rawVector, vectorPath)
        try cloudExactKeys(vector, ["name", "durationSeconds", "cues", "cueDigest", "reply", "expected"], vectorPath)
        let name = try nonEmptyString(vector["name"], "\(vectorPath).name")
        guard expectedVectorNames.contains(name), seenLabelVectorNames.insert(name).inserted else {
            try fail("cloud parity has an unknown or duplicate label vector")
        }
        let duration = try number(vector["durationSeconds"], "\(vectorPath).durationSeconds")
        guard duration.isFinite, duration > 0, duration <= 24 * 60 * 60 else {
            try fail("\(vectorPath).durationSeconds is outside the supported range")
        }
        guard let cues = vector["cues"] as? [Any], cues.count <= 100_000 else {
            try fail("\(vectorPath).cues must be a bounded array")
        }
        var cueIDs = Set<Int>()
        var previousEnd = -Double.infinity
        for (cueIndex, rawCue) in cues.enumerated() {
            let cuePath = "\(vectorPath).cues[\(cueIndex)]"
            let cue = try object(rawCue, cuePath)
            try cloudExactKeys(cue, ["id", "start", "end", "text"], cuePath)
            let cueID = try integer(cue["id"], "\(cuePath).id")
            let start = try number(cue["start"], "\(cuePath).start")
            let end = try number(cue["end"], "\(cuePath).end")
            let text = try nonEmptyString(cue["text"], "\(cuePath).text")
            guard cueID >= 0, cueIDs.insert(cueID).inserted,
                  start.isFinite, end.isFinite, start >= previousEnd, end > start, end <= duration,
                  text.utf8.count <= 4_096 else {
                try fail("\(cuePath) is not a bounded chronological cue")
            }
            previousEnd = end
        }
        let digest = try nonEmptyString(vector["cueDigest"], "\(vectorPath).cueDigest")
        guard digest.range(of: #"^[0-9a-f]{64}$"#, options: .regularExpression) != nil else {
            try fail("\(vectorPath).cueDigest must be lowercase SHA-256")
        }
        let reply = try nonEmptyString(vector["reply"], "\(vectorPath).reply")
        guard reply.utf8.count <= 16_384 else { try fail("\(vectorPath).reply is too large") }
        let expectedOutcome = try object(vector["expected"], "\(vectorPath).expected")
        if name == "invalid-envelope" {
            try cloudExactKeys(expectedOutcome, ["unusable"], "\(vectorPath).expected")
            guard try bool(expectedOutcome["unusable"], "\(vectorPath).expected.unusable"), cues.isEmpty else {
                try fail("invalid-envelope vector must describe an unusable empty-cue reply")
            }
        } else {
            try cloudExactKeys(expectedOutcome, ["accepted", "rejected"], "\(vectorPath).expected")
            guard let accepted = expectedOutcome["accepted"] as? [Any],
                  let rejected = expectedOutcome["rejected"] as? [Any],
                  accepted.count + rejected.count <= 256 else {
                try fail("\(vectorPath).expected outcomes must be bounded arrays")
            }
            for (outcomeName, values) in [("accepted", accepted), ("rejected", rejected)] {
                for (outcomeIndex, rawOutcome) in values.enumerated() {
                    let outcomePath = "\(vectorPath).expected.\(outcomeName)[\(outcomeIndex)]"
                    let outcome = try object(rawOutcome, outcomePath)
                    let keys: Set<String> = outcomeName == "accepted"
                        ? ["startSegment", "endSegment", "kind", "label", "advertisers", "startSeconds", "endSeconds"]
                        : ["startSegment", "endSegment", "kind", "label", "advertisers", "reason"]
                    try cloudExactKeys(outcome, keys, outcomePath)
                    let first = try integer(outcome["startSegment"], "\(outcomePath).startSegment")
                    let last = try integer(outcome["endSegment"], "\(outcomePath).endSegment")
                    guard first >= 0, last >= first,
                          ["sponsor", "house-promo"].contains(try nonEmptyString(outcome["kind"], "\(outcomePath).kind")),
                          ["must-cut", "acceptable-cut"].contains(try nonEmptyString(outcome["label"], "\(outcomePath).label")),
                          let advertisers = outcome["advertisers"] as? [Any], advertisers.count <= 32 else {
                        try fail("\(outcomePath) has an invalid segment or label")
                    }
                    for (advertiserIndex, advertiser) in advertisers.enumerated() {
                        let value = try nonEmptyString(advertiser, "\(outcomePath).advertisers[\(advertiserIndex)]")
                        guard value.utf8.count <= 256 else { try fail("\(outcomePath) advertiser is too large") }
                    }
                    if outcomeName == "accepted" {
                        let start = try number(outcome["startSeconds"], "\(outcomePath).startSeconds")
                        let end = try number(outcome["endSeconds"], "\(outcomePath).endSeconds")
                        guard start.isFinite, end.isFinite, start >= 0, end > start, end <= duration else {
                            try fail("\(outcomePath) is outside the source clock")
                        }
                    } else {
                        let reason = try nonEmptyString(outcome["reason"], "\(outcomePath).reason")
                        guard reason.utf8.count <= 256 else { try fail("\(outcomePath).reason is too large") }
                    }
                }
            }
        }
    }
    guard seenLabelVectorNames == expectedVectorNames else { try fail("cloud parity is missing a label vector") }

    let catalog = try object(input["catalog"], "\(path).input.catalog")
    try cloudExactKeys(catalog, ["initial", "advanced"], "\(path).input.catalog")
    var snapshots: [String: JSONObject] = [:]
    for key in ["initial", "advanced"] {
        let snapshot = try object(catalog[key], "catalog.\(key)")
        try cloudExactKeys(snapshot, ["version", "identityVector", "mediaExample", "title", "label", "cues"], "catalog.\(key)")
        guard try integer(snapshot["version"], "catalog version") == (key == "initial" ? 1 : 2),
              names.contains(try nonEmptyString(snapshot["identityVector"], "catalog identityVector")),
              try nonEmptyString(snapshot["mediaExample"], "catalog mediaExample") == "primary" else {
            try fail("catalog snapshot version or reference is unsupported")
        }
        _ = try nonEmptyString(snapshot["title"], "catalog title")
        guard try nonEmptyString(snapshot["label"], "catalog label") == "Ready" else { try fail("catalog label is unsupported") }
        guard let cues = snapshot["cues"] as? [Any], !cues.isEmpty else { try fail("catalog cue examples are required") }
        for rawCue in cues {
            let cue = try object(rawCue, "catalog cue")
            try cloudExactKeys(cue, ["startSeconds", "endSeconds", "text"], "catalog cue")
            let start = try number(cue["startSeconds"], "cue start")
            guard try number(cue["endSeconds"], "cue end") > start, start >= 0 else { try fail("catalog cue range is invalid") }
            _ = try nonEmptyString(cue["text"], "cue text")
        }
        snapshots[key] = snapshot
    }
    guard snapshots["initial"]?["identityVector"] as? String == "guid-canonical",
          snapshots["advanced"]?["identityVector"] as? String == "guid-churn" else {
        try fail("catalog snapshots must use the GUID churn pair")
    }
    let initialCues = snapshots["initial"]?["cues"] as? [Any] ?? []
    let advancedCues = snapshots["advanced"]?["cues"] as? [Any] ?? []
    guard initialCues.count == advancedCues.count else { try fail("catalog cue examples must remain stable across feed churn") }

    let namespace = try object(expected["namespace"], "expected.namespace")
    try cloudExactKeys(namespace, ["articleFeedID", "podcastFeedID", "articleEnclosureID"], "expected.namespace")
    let articleFeedID = try cloudID(namespace["articleFeedID"], "item", "articleFeedID")
    let podcastFeedID = try cloudID(namespace["podcastFeedID"], "item", "podcastFeedID")
    _ = try cloudID(namespace["articleEnclosureID"], "item", "articleEnclosureID")
    guard articleFeedID != podcastFeedID, podcastFeedID == guid["feedID"] as? String else {
        try fail("article and podcast feed namespaces must remain distinct")
    }

    let expectedCatalog = try object(expected["catalog"], "expected.catalog")
    try cloudExactKeys(expectedCatalog, ["latestVersion", "itemID", "revisionID", "title", "label", "cues", "renderCount"], "expected.catalog")
    let catalogItemID = try cloudID(expectedCatalog["itemID"], "item", "expected catalog itemID")
    let catalogRevisionID = try cloudID(expectedCatalog["revisionID"], "rev", "expected catalog revisionID")
    let catalogTitle = try nonEmptyString(expectedCatalog["title"], "expected catalog title")
    let catalogLabel = try nonEmptyString(expectedCatalog["label"], "expected catalog label")
    guard let expectedCues = expectedCatalog["cues"] as? [Any] else { try fail("expected catalog cues must be an array") }
    guard expectedCues.count == advancedCues.count else { try fail("expected and published catalog cue counts differ") }
    for (rawCue, rawExpectedCue) in zip(advancedCues, expectedCues) {
        let cue = try object(rawCue, "catalog cue")
        let expectedCue = try object(rawExpectedCue, "expected catalog cue")
        try cloudExactKeys(expectedCue, ["startSeconds", "endSeconds", "text"], "expected catalog cue")
        try assertEqual(try number(cue["startSeconds"], "cue start"), try number(expectedCue["startSeconds"], "expected cue start"), "catalog cue start")
        try assertEqual(try number(cue["endSeconds"], "cue end"), try number(expectedCue["endSeconds"], "expected cue end"), "catalog cue end")
        try assertEqual(try nonEmptyString(cue["text"], "cue text"), try nonEmptyString(expectedCue["text"], "expected cue text"), "catalog cue text")
    }
    guard try integer(expectedCatalog["latestVersion"], "latestVersion") == 2,
          try integer(expectedCatalog["renderCount"], "renderCount") == 1,
          catalogTitle == snapshots["advanced"]?["title"] as? String,
          catalogLabel == snapshots["advanced"]?["label"] as? String,
          catalogItemID == guid["itemID"] as? String, catalogItemID == churn["itemID"] as? String,
          catalogRevisionID == primaryMedia["revisionID"] as? String else { try fail("expected catalog outputs are invalid") }

    let rejections = try object(expected["rejections"], "expected.rejections")
    try cloudExactKeys(rejections, ["corruptBytes", "invalidRange", "staleRevision"], "expected.rejections")
    for key in ["corruptBytes", "invalidRange", "staleRevision"] {
        guard try bool(rejections[key], "rejection expectation") else { try fail("cloud parity must reject \(key)") }
    }
}
