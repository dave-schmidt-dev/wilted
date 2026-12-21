import Foundation
import XCTest
@testable import WiltedMac

/// The Cloud readiness checks, run against a fake gcloud runner and temporary
/// directories. No test starts a process, reaches the network or reads the
/// real Application Support folder.
@MainActor
final class WiltedCloudTranscriptionChecksTests: XCTestCase {
    private typealias Readiness = WiltedWindowReadiness

    private let project = "wilted-test-proj"
    private let bucket = "wilted-transcription-abc123"
    private let account = "owner@example.com"
    private let digest = "sha256:" + String(repeating: "a", count: 64)
    private let otherDigest = "sha256:" + String(repeating: "b", count: 64)

    // MARK: Fixtures

    /// A fake gcloud that records every call. `handler` answers by arguments.
    private final class FakeGcloud: @unchecked Sendable {
        private let lock = NSLock()
        private var log: [[String]] = []
        let handler: @Sendable ([String]) -> WiltedGcloudResponse

        init(_ handler: @escaping @Sendable ([String]) -> WiltedGcloudResponse) { self.handler = handler }

        var calls: [[String]] { lock.withLock { log } }
        var runner: WiltedGcloudRunner {
            { [self] arguments, _ in
                lock.withLock { log.append(arguments) }
                return handler(arguments)
            }
        }
    }

    private func healthy(
        deployed: String? = nil, roles: String = "roles/run.developer\n", accounts: String? = nil,
        override: (@Sendable ([String]) -> WiltedGcloudResponse?)? = nil
    ) -> FakeGcloud {
        let deployedDigest = deployed ?? digest
        let signedIn = accounts ?? "\(account)\n"
        let projectID = project
        return FakeGcloud { arguments in
            if let answer = override?(arguments) { return answer }
            switch arguments.prefix(2).joined(separator: " ") {
            case "version": return .ok("Google Cloud SDK 1.0.0")
            case "auth list": return .ok(signedIn)
            case "run jobs":
                let image = "us-central1-docker.pkg.dev/\(projectID)/repo/worker@\(deployedDigest)"
                let json = #"{"spec":{"template":{"spec":{"template":{"spec":{"containers":[{"image":"\#(image)"}]}}}}}}"#
                return .ok(json)
            case "storage ls", "storage cp", "storage rm": return .ok()
            case "projects get-iam-policy": return .ok(roles)
            default: return .failure("unexpected call")
            }
        }
    }

    private func writeConfig(_ directory: URL, digest imageDigest: String? = nil) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let object: [String: Any] = [
            "version": 1, "project": project, "region": "us-central1", "bucket": bucket,
            "repository": "wilted-transcription", "job": "wilted-transcription",
            "serviceAccount": "wilted-transcription@\(project).iam.gserviceaccount.com",
            "imageDigest": imageDigest ?? digest,
        ]
        let url = directory.appendingPathComponent("cloud-transcription.json")
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600]))
        return url
    }

    private func run(
        _ fake: FakeGcloud, directory: URL, config: URL? = nil, caps: WiltedCloudSpendCaps = .defaults,
        windowOpening: Date? = nil
    ) async throws -> WiltedWindowReadiness.Result {
        let configURL = try config ?? writeConfig(directory)
        let checks = WiltedCloudTranscriptionChecks(
            configURL: configURL, directory: directory, runner: fake.runner, caps: caps,
            windowOpening: windowOpening, scratch: directory)
        return await Readiness().run(
            checks.checks(),
            binding: .init(opening: Date(timeIntervalSince1970: 1_800_000_000), mode: .cloud, configDigest: "d")
        )
    }

    private func check(_ id: String, in result: WiltedWindowReadiness.Result) throws -> WiltedWindowReadiness.CheckResult {
        try XCTUnwrap(result.checks.first { $0.id == id }, "missing check \(id)")
    }

    // MARK: Checks

    func testHealthyCloudSetupPassesEveryCheck() async throws {
        let directory = wiltedTemporaryDirectory("cloud-checks-healthy")
        let fake = healthy()
        let result = try await run(fake, directory: directory)

        XCTAssertEqual(result.checks.map(\.id), [
            "cloud-gcloud", "cloud-login", "cloud-config", "cloud-job",
            "cloud-bucket", "cloud-probe", "cloud-role", "cloud-cap",
        ])
        XCTAssertEqual(result.status, .ready, result.summary)

        let calls = fake.calls
        XCTAssertFalse(calls.contains { $0.contains("print-access-token") }, "a token is never requested")
        let upload = try XCTUnwrap(calls.first { $0.starts(with: ["storage", "cp"]) })
        let object = try XCTUnwrap(upload.first { $0.hasPrefix("gs://") })
        XCTAssertTrue(object.hasPrefix("gs://\(bucket)/probe/"), "the probe lives under probe/")
        XCTAssertTrue(calls.contains { $0.starts(with: ["storage", "rm"]) && $0.contains(object) }, "and is deleted")
        XCTAssertTrue(calls.contains {
            $0.starts(with: ["run", "jobs", "describe", "wilted-transcription", "--region", "us-central1", "--format=json"])
        })
        XCTAssertTrue(calls.contains {
            $0.starts(with: ["auth", "list", "--filter=status:ACTIVE", "--format=value(account)"])
        })
        XCTAssertTrue(calls.contains {
            $0.starts(with: ["projects", "get-iam-policy", project, "--flatten=bindings[].members"])
                && $0.contains("--filter=bindings.members:user:\(account)")
                && $0.contains("--format=value(bindings.role)")
        })
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        XCTAssertFalse(leftovers.contains { $0.hasPrefix("wilted-cloud-probe-") }, "the local probe file is removed")
    }

    func testExpiredLoginFailsReadinessWithTheLoginCommand() async throws {
        let directory = wiltedTemporaryDirectory("cloud-checks-expired")
        let expired = WiltedGcloudResponse.failure(
            "ERROR: There was a problem refreshing your current auth tokens: Reauthentication failed. Please run: gcloud auth login")
        let result = try await run(healthy(override: { _ in expired }), directory: directory)

        XCTAssertEqual(result.status, .failed)
        for id in ["cloud-login", "cloud-job", "cloud-bucket", "cloud-probe"] {
            let outcome = try check(id, in: result)
            XCTAssertEqual(outcome.status, .failed, id)
            XCTAssertEqual(outcome.fix, "gcloud auth login", "\(id) names the exact command")
        }
        XCTAssertTrue(try check("cloud-login", in: result).reason?.contains("sign-in") == true)
    }

    func testNoActiveAccountFailsWithTheLoginCommand() async throws {
        let directory = wiltedTemporaryDirectory("cloud-checks-no-account")
        let result = try await run(healthy(accounts: "\n"), directory: directory)

        let login = try check("cloud-login", in: result)
        XCTAssertEqual(login.status, .failed)
        XCTAssertEqual(login.fix, "gcloud auth login")
        XCTAssertEqual(try check("cloud-role", in: result).status, .failed, "no account means no role to check")
    }

    func testMissingJobFailsWithTheSetupCommand() async throws {
        let directory = wiltedTemporaryDirectory("cloud-checks-missing-job")
        let fake = healthy(override: { arguments in
            arguments.starts(with: ["run", "jobs"])
                ? .failure("ERROR: (gcloud.run.jobs.describe) NOT_FOUND: Resource 'wilted-transcription' of kind 'JOB' not found")
                : nil
        })
        let result = try await run(fake, directory: directory)

        let job = try check("cloud-job", in: result)
        XCTAssertEqual(job.status, .failed)
        XCTAssertEqual(job.fix, "scripts/cloud-transcription.py setup --project PROJECT_ID --apply")
        XCTAssertEqual(result.status, .failed)
    }

    func testDeployedImageThatDiffersFromTheConfigFailsReadiness() async throws {
        let directory = wiltedTemporaryDirectory("cloud-checks-digest")
        let result = try await run(healthy(deployed: otherDigest), directory: directory)

        let job = try check("cloud-job", in: result)
        XCTAssertEqual(job.status, .failed)
        XCTAssertEqual(job.fix, "scripts/cloud-transcription.py setup --project PROJECT_ID --apply")
        XCTAssertTrue(job.reason?.contains("not the one") == true, job.reason ?? "")
        XCTAssertEqual(try check("cloud-bucket", in: result).status, .ready, "the other checks are unaffected")
    }

    func testMissingConfigFailsEveryConfigDependentCheckWithTheSetupCommand() async throws {
        let directory = wiltedTemporaryDirectory("cloud-checks-no-config")
        let missing = directory.appendingPathComponent("cloud-transcription.json")
        let result = try await run(healthy(), directory: directory, config: missing)

        for id in ["cloud-config", "cloud-job", "cloud-bucket", "cloud-probe", "cloud-role"] {
            let outcome = try check(id, in: result)
            XCTAssertEqual(outcome.status, .failed, id)
            XCTAssertEqual(outcome.fix, "scripts/cloud-transcription.py setup --project PROJECT_ID --apply", id)
        }
    }

    func testAccountWithoutARunRoleFailsAndAcceptedRolesPass() async throws {
        let directory = wiltedTemporaryDirectory("cloud-checks-roles")
        let viewer = try await run(healthy(roles: "roles/viewer\nroles/storage.objectViewer\n"), directory: directory)
        XCTAssertEqual(try check("cloud-role", in: viewer).status, .failed)

        for role in ["roles/run.developer", "roles/run.admin", "roles/run.invoker", "roles/editor", "roles/owner"] {
            let result = try await run(healthy(roles: "roles/viewer\n\(role)\n"), directory: directory)
            XCTAssertEqual(try check("cloud-role", in: result).status, .ready, role)
        }
    }

    func testNetworkFailureNamesTheNetworkNotTheLogin() async throws {
        let directory = wiltedTemporaryDirectory("cloud-checks-network")
        let fake = healthy(override: { $0.starts(with: ["run", "jobs"]) ? .timedOut : nil })
        let result = try await run(fake, directory: directory)

        let job = try check("cloud-job", in: result)
        XCTAssertEqual(job.status, .failed)
        XCTAssertTrue(job.reason?.contains("could not reach") == true, job.reason ?? "")
        XCTAssertEqual(job.fix, WiltedCloudTranscriptionChecks.networkFix)
    }

    func testMissingGcloudFailsTheInstallCheck() async throws {
        let directory = wiltedTemporaryDirectory("cloud-checks-no-gcloud")
        let result = try await run(FakeGcloud { _ in .notInstalled }, directory: directory)

        let installed = try check("cloud-gcloud", in: result)
        XCTAssertEqual(installed.status, .failed)
        XCTAssertTrue(installed.fix?.contains("gcloud auth login") == true)
    }

    func testCapHeadroomWarnsWhenTheNextWorstCaseJobWouldNotFit() async throws {
        let directory = wiltedTemporaryDirectory("cloud-checks-headroom")
        let ledger = WiltedCloudSpendLedger(directory: directory)
        let roomy = WiltedCloudSpendCaps(perWindowUSD: 5, perThirtyDaysUSD: 5)
        for index in 0..<2 {
            _ = try await ledger.reserve(
                episodeID: "e\(index)", windowOpening: Date(), duration: nil, caps: roomy)
        }
        let tight = WiltedCloudSpendCaps(perWindowUSD: 0.50, perThirtyDaysUSD: 0.60)
        let warned = try await run(healthy(), directory: directory, caps: tight)
        let cap = try check("cloud-cap", in: warned)
        XCTAssertEqual(cap.status, .warning)
        XCTAssertTrue(cap.reason?.contains("30-day") == true, cap.reason ?? "")
        XCTAssertEqual(warned.status, .warning, "a tight cap warns and never fails the window")

        let small = WiltedCloudSpendCaps(perWindowUSD: 0.10, perThirtyDaysUSD: 5)
        let opening = Date(timeIntervalSince1970: 1_800_000_000)
        let belowOneJob = try await run(healthy(), directory: directory, caps: small, windowOpening: opening)
        XCTAssertEqual(try check("cloud-cap", in: belowOneJob).status, .warning)
        let noWindow = try await run(healthy(), directory: directory, caps: small)
        XCTAssertEqual(try check("cloud-cap", in: noWindow).status, .ready, "no window limit applies outside a window")

        let fine = try await run(healthy(), directory: directory, caps: .defaults)
        XCTAssertEqual(try check("cloud-cap", in: fine).status, .ready)
    }

    func testWindowSpendPlusTheWorstCaseOverTheWindowCapRefusesReadiness() async throws {
        let directory = wiltedTemporaryDirectory("cloud-checks-window-spend")
        let opening = Date(timeIntervalSince1970: 1_800_000_000)
        let ledger = WiltedCloudSpendLedger(directory: directory)
        let roomy = WiltedCloudSpendCaps(perWindowUSD: 5, perThirtyDaysUSD: 5)
        let spent = try await ledger.reserve(
            episodeID: "e1", windowOpening: opening, duration: nil, caps: roomy, now: opening)
        try await ledger.settle(id: spent.id, seconds: 0.45 / WiltedCloudPricing.usdPerExecutionSecond, executionName: "x", now: opening)

        let caps = WiltedCloudSpendCaps(perWindowUSD: 0.50, perThirtyDaysUSD: 5)
        let refused = try await run(healthy(), directory: directory, caps: caps, windowOpening: opening)
        let cap = try check("cloud-cap", in: refused)
        XCTAssertEqual(cap.status, .failed, "$0.45 of $0.50 spent leaves no room for a long episode")
        XCTAssertTrue(cap.reason?.contains("$0.45") == true && cap.reason?.contains("$0.50") == true, cap.reason ?? "")
        XCTAssertEqual(refused.status, .failed)

        let otherWindow = try await run(
            healthy(), directory: directory, caps: caps, windowOpening: opening.addingTimeInterval(86_400))
        XCTAssertEqual(try check("cloud-cap", in: otherWindow).status, .ready, "another window starts empty")
        let raised = try await run(
            healthy(), directory: directory, caps: WiltedCloudSpendCaps(perWindowUSD: 1, perThirtyDaysUSD: 5),
            windowOpening: opening)
        XCTAssertEqual(try check("cloud-cap", in: raised).status, .ready)
    }

    @MainActor
    func testTheModelTheCoordinatorAndTheChecksShareOneConfigLocation() async throws {
        let root = wiltedTemporaryDirectory("cloud-checks-config-location")
        let model = WiltedMacModel(
            arguments: [], stateDirectoryOverride: root, preferences: WiltedMacTestPreferences.ephemeral())
        addTeardownBlock { await model.close() }
        let state = model.libraryURL.deletingLastPathComponent()
        XCTAssertEqual(WiltedCloudConfig.url(in: state), model.cloudTranscriptionConfigURL)
        XCTAssertNil(model.cloudTranscriptionConfiguration)
        let written = try writeConfig(state)
        XCTAssertEqual(written.standardizedFileURL, model.cloudTranscriptionConfigURL.standardizedFileURL)
        XCTAssertEqual(model.cloudTranscriptionConfiguration?.imageDigest, digest)
        XCTAssertEqual(WiltedCloudConfig.current(in: state)?.imageDigest, digest)
        XCTAssertEqual(WiltedCloudConfig.current(at: written)?.imageDigest, digest)

        // The checks read the file the helper names, so a config written there makes "cloud-config" ready.
        let checks = WiltedCloudTranscriptionChecks(
            configURL: WiltedCloudConfig.url(in: state), directory: state, runner: healthy().runner, scratch: state)
        let result = await Readiness().run(
            checks.checks(), binding: .init(opening: Date(timeIntervalSince1970: 1_800_000_000), mode: .cloud, configDigest: "d"))
        XCTAssertEqual(try check("cloud-config", in: result).status, .ready)
    }

    func testNoResultRevealsConfigurationOrAccountValues() async throws {
        let directory = wiltedTemporaryDirectory("cloud-checks-private")
        let secret = WiltedGcloudResponse.failure("ERROR: forbidden on \(project) \(bucket) \(account)")
        let result = try await run(healthy(override: { _ in secret }), directory: directory)

        XCTAssertEqual(result.status, .failed)
        let text = result.checks.flatMap { [$0.reason, $0.fix, $0.title] }.compactMap { $0 }.joined(separator: " ") + result.summary
        for value in [project, bucket, account, "wilted-transcription@"] {
            XCTAssertFalse(text.contains(value), "\(value) must not appear in a stored result")
        }
    }

    // MARK: Mode wiring

    func testCloudModeAddsTheCloudChecksAndSkipsTheLocalSpeechChecks() throws {
        let directory = wiltedTemporaryDirectory("cloud-checks-mode")
        let cloud = WiltedCloudTranscriptionChecks(
            configURL: directory.appendingPathComponent("cloud-transcription.json"), directory: directory,
            runner: healthy().runner)
        let probes = Readiness.Probes(
            helper: { .ready() }, speechService: { .ready() }, models: { .ready() },
            worker: { .ready() }, ffmpeg: { .ready() }, labeller: { .ready() })

        let cloudIDs = Readiness.checks(for: .cloud, probes: probes, cloud: cloud.checks()).map(\.id)
        XCTAssertEqual(cloudIDs.prefix(4), ["helper", "worker", "ffmpeg", "labeller"], "FFmpeg and the labeller still apply")
        XCTAssertEqual(Array(cloudIDs.dropFirst(4)), cloud.checks().map(\.id))
        XCTAssertFalse(cloudIDs.contains("speech-service"))
        XCTAssertFalse(cloudIDs.contains("models"))

        let localIDs = Readiness.checks(for: .local, probes: probes, cloud: cloud.checks()).map(\.id)
        XCTAssertEqual(localIDs, ["helper", "speech-service", "models", "worker", "ffmpeg", "labeller"],
                       "Local never takes Cloud checks")
    }

    func testLocalConfigurationDigestIsUnchangedByCloudInputsAndCloudDigestFollowsTheImage() {
        let settings = WiltedAutomationSettings.defaults
        let plain = Readiness.configDigest(mode: .local, settings: settings, labeller: "x", afterQuitEnabled: true)
        XCTAssertEqual(
            plain,
            Readiness.configDigest(mode: .local, settings: settings, labeller: "x", afterQuitEnabled: true, cloudImageDigest: digest),
            "Local readiness is not bound to a Cloud image")

        let first = Readiness.configDigest(mode: .cloud, settings: settings, cloudImageDigest: digest)
        let second = Readiness.configDigest(mode: .cloud, settings: settings, cloudImageDigest: otherDigest)
        XCTAssertNotEqual(first, second, "a new image reruns the checks")
        XCTAssertNotEqual(first, Readiness.configDigest(
            mode: .cloud, settings: settings.updatingCloudCaps(windowUSD: 0.25), cloudImageDigest: digest))
    }

    func testCombinedOutcomeIsTheWorstCloudCheck() async throws {
        let directory = wiltedTemporaryDirectory("cloud-checks-combined")
        let healthyChecks = WiltedCloudTranscriptionChecks(
            configURL: try writeConfig(directory), directory: directory, runner: healthy().runner, scratch: directory)
        let ready = await healthyChecks.combinedOutcome()
        XCTAssertEqual(ready.status, .ready)

        let broken = WiltedCloudTranscriptionChecks(
            configURL: try writeConfig(directory), directory: directory,
            runner: healthy(deployed: otherDigest).runner, scratch: directory)
        let failed = await broken.combinedOutcome()
        XCTAssertEqual(failed.status, .failed)
    }
}
