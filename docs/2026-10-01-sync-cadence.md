# Sync cadence: one 30 s tick per device

**Rule.** Each device has ONE sync tick (`SyncTick`, `SyncCadence.tickInterval` = 30 s) and everything periodic batches into it: reads, publishes, position checkpoints, the intent index, pending-decision checks. Nothing runs faster. Local position checkpoints stay local and go up at the next round.

- A **playback or media action** (a media request, a play start, a seek, a pause, taking over playback) may send its write at once as a single operation, because another device acts on it. Any read that confirms it waits for the next round.
- A **library edit on the Mac** (queue, removals, decisions) and the **headline bulletin** send nothing on their own: they go out with the next round (`WiltedMacLibrarySyncController.tickRound`, `sendWithRound`). An edit still waiting at quit goes out with the first round of the next launch.
- After a **rate limit** (CKError 7/6) the whole tick backs off by the server's Retry-After, shared by every operation through `TransportGate`. The first round after the wait is the probe.
- **Automatic writes** (headline feed refreshes, Recent pruning, topic reconciliation) never start their own pass: they wait for the next round, and the headline catalog goes up as ONE atomic send (new pages and index saved, the previous generation's pages deleted, plus one small index read before it), so an interrupted publish changes nothing (`CloudKitHeadlineAtomicPublishTests`, `CloudKitHeadlineProjectionRequestCountTests`, `WiltedMacHeadlinePublishTimingTests`). A catalog over 150 records (saves plus deletes) or 1 MB of estimated payload (`CloudKitHeadlineAtomicLimits`; CloudKit allows 400 records and 2 MB per request) falls back to the older staged protocol: a staging-index send, one send per 100 pages, a final-index send, then retired-page deletes and a cleaned index. If CloudKit refuses an atomic request (`limitExceeded`, `invalidArguments`, `serverRejectedRequest`, or an unacknowledged batch), the transport falls back to the staged protocol for that publish and skips the atomic path for the rest of its lifetime. Both write the same records, so an older iPhone build reads either. Before 2026-12-03 every publish used the staged protocol (5 sends and about 12 requests with account lookups). The catalog keeps an expired story identity (what a phone still showing the story from cache needs to save it) only until its anchor is more than the 24 h window plus `WiltedMacHeadlineCatalogStore.expiredIdentityGrace` (3 days) old, so about 270 stories a day leave roughly 800 identities (17 pages) instead of 1,560 and growing (33 pages). Before 2026-12-02 each page was its own send, so one catalog change cost 60 or more requests (measured 2026-12-02: 150 `bulletins.sendChanges` in 5 minutes).
- **Headline catalog spacing.** The Mac sends an automatic headline catalog change at most once every 15 minutes (`WiltedMacLibraryPublisher.headlineCatalogMinimumSpacing`), because the catalog changes every 2 to 3 minutes while its feeds are only read every 15. A skipped change stays pending and the first round after the spacing sends everything waiting as one catalog. A save, unsave or mute on the Mac, a save or mute from the phone, a topic change by the owner and the first send after launch skip the spacing. The Mac never hands the phone a story it has not published: every story id in a Listen Next or bulletin audio status or offer echoes an id the phone sent (`WiltedMacListenNextCoordinator.swift:308`, `WiltedMacBulletinAudioCoordinator.swift:107`). Pinned by `WiltedMacHeadlineCatalogSpacingTests`.
- **Pull to refresh** runs a full round now and restarts the timer. While the gate is closed it sends nothing and the existing retry banner shows. Pulls made while a round runs join it.
- A silent push or the app coming forward runs a round only if one is due; the timer round covers it otherwise.
- A record known to be missing (the Mac's own `intentindex:mac-…`) is created once or skipped, never refetched.

Pinned in tests: `SyncTickTests` (WiltedKit), `LibraryPollRequestCountTests` (CloudSync), `WiltedMacSyncRoundTests`, `LibraryPhoneSyncTickTests`, `SyncCadenceTests`.

## What a round holds

| | Mac (runs while the app runs) | Phone (runs while in front or playing) |
|---|---|---|
| Read | `poll([.intents, .deviceRecords])`: one `fetch-records` for the intent indexes and the playback records, with progress names budgeted to fill it to 100 (SYNC-R1); stage 2 only for records that changed or a pair a now-playing record just made hot | `poll([.deviceRecords, .offers] + .outcomes while a decision waits)`: one request when nothing changed |
| Write | library state, statistics and the headline catalog when changed; the playing checkpoint (NowPlaying + Progress as one write); stored positions every 2nd round | the playing checkpoint; positions saved offline |
| State fetch | CKSyncEngine, on its own push | every 10th round, and at once on a foreground, push, pull, or while a decision waits |
| Scan | `discoverPeers` every 4 rounds while no peer is known, every 40 once one is; it reads the device directory and runs a throwaway scan engine only when the directory is missing or three reads in a row failed (SYNC-R1) | none |
| Handoff | decides from the round's own records | decides from the round's own records (no separate observe loop, no confirming fetch after a takeover) |

## Request-rate audit (Mac)

**Before (measured).** `/usr/bin/log show` of the Development Mac (pid 76289, sync on, idle, nothing playing), 2026-10-01 17:00–17:40, 39.9 min, counting `(CloudKit) client/<op>` lines (`scripts/sync-ops-rate.sh --file … 39.85`):

| operation | count | per min |
|---|---|---|
| fetch-records | 363 | 9.11 |
| fetch-record-changes | 95 | 2.38 |
| modify-records | 81 | 2.03 |
| nine engine-setup operations (zones, subscriptions, account, …) | 19 each | 0.48 each |
| **total** | **691** | **17.3** |

The loops behind it: the 30 s inbound poller (intent list, device records, offer reads, a refetch of the missing own intent index every cycle: 228 `intentindex:mac-…` misses in the capture), the publisher's own intent relay and retry timers, the handoff publisher and the stored-position refresh, the statistics write on every listening-clock change, and a throwaway scan engine every 4th poll (19 engines, nine setup operations each, about 4.3 per minute on their own).

**After (modeled by tests, to be measured on the installed build).** An idle Mac round is one operation (`LibraryPollRequestCountTests`: ten idle rounds, ten operations; `WiltedMacSyncRoundTests`: ten idle minutes, 21 reads, at most 2.1 per minute, nothing else touching the server). Add the scan: every 20 min once the phone has been seen (about 0.45 per minute), every 2 min before that. So the idle Mac is about 2 to 2.5 operations per minute, down from 17. (Later, the device directory replaced the periodic scan: while the directory exists, that slot is one directory read and no scan engine runs.)

## Request-rate audit (phone)

**Before (modeled from the code, not measured).** Each refresh was `fetchChanges` + device records + offers (+ outcomes while a decision waited) = 3 to 5 requests, run on launch, foreground, pull, push, a 5 s poll while a decision was unsettled (30 s once all were pending), a 2 s poll for an awaited offer, a 30 s observe fetch and a 30 s publish while playing, and a confirming fetch after each takeover.

**After (modeled by `LibraryPhoneSyncTickTests`).** Idle in front: one read per round plus a state fetch every 10th round, about 2.3 operations per minute (20 reads and three state-fetch requests in ten minutes); backgrounded and not playing: none. A decision sends once and is confirmed by the next round. Playing: the round's read and the checkpoint write.

## Measuring on a device

```bash
scripts/sync-ops-rate.sh <pid> 10
```

prints operations per minute by kind from the unified log. The Mac also logs one line per round (`Sync round N: intents n, scan yes/no, ok/failed`, subsystem `com.zerodelta.wilted`).

## Playback progress pair selection and discovery boundary (SYNC-R1)

To prevent request amplification and 100-record batch fanout beneath HTTP 429 / CKError 6 rate limits, `poll` and `fetchDeviceRecords` draw progress names from the same known pairs. Only `poll` is budgeted; `fetchDeviceRecords` stays a full, fresh read of every known pair and runs only off the round (stored-position publication, and takeover or observe without poller records).

- **Observed pairs & explicit seeds:** Named progress reads query only actual `(deviceID, entryID)` pairs learned from playback or now-playing records, scan ingestion, successful local playback publication, and explicit seeds from public `track(devices:entries:)`. Passive offer/index entry discoveries do not create speculative pairs.
- **Active now-playing discovery:** All known devices' now-playing records are read every round. A new device-entry pair introduced by a now-playing record is fetched for progress within that same round.
- **Budgeted progress reads:** A round's first request holds at most 100 names: the indexes, directory, link and now-playing names, then progress pairs chosen by `LibraryProgressSchedule`. First, hot pairs, whose entry a now-playing record named in the last poll result; they always go in, even past 100. Next, pairs never read since the cache was last cleared, seeds included. Last, other devices' pairs, least recently read first, in the slots left. This device's own pairs are read only until their first read: only this device writes them, and a successful own save updates the cache. A pair that a now-playing record in this round's first read makes hot, but that the first read left out, is read in the second request of the same round. Results list every known pair: the ones read this round plus cached copies of the rest; a pair read and found missing leaves the cache and the results. A pair counts as read while it has a cached record or was found missing; anything that clears the record cache (launch, account reset, quarantine, an engine rebuild) clears that history too, so the next poll reads every known pair once, batched.
- **Freshness bound:** S is the round's spare slots: 100 minus the mandatory names minus the hot pairs. When S > 0, a peer pair that is not hot is read again at least once every `ceil(P / S)` rounds, where P is the number of non-hot peer pairs. With 2 to 4 devices S is about 85, so about 164 pairs means every 2 rounds. When mandatory and hot names exceed 100, the hot pairs still go in (an extra batch) and the other reads wait. Hot pairs and now-playing records are read every round.
- **Explicit seeds:** Cold-start Cartesian seeds via `track(devices:entries:)` retain intentional Cartesian pairing across successive calls and later passive device discovery.
- **Reset boundaries:** Account quarantine or explicit account reset clears devices, observed pairs and explicit seeds; a caller using `track` must seed the new account again. A token/zone bootstrap reset within the same account retains known pairs and seeds.
- **Discovery boundary for inactive progress-only pairs:** While a device directory exists, no periodic whole-zone scan runs (`discoverPeers` scans only when the directory is missing or three directory reads failed in a row). A progress-only pair never named by a now-playing record, an explicit seed, or this device's own publication is found on the phone by its incremental fetch, and on the Mac not at all. Polling does not promise that offline progress-only pairs appear within 30 seconds. No new timers, schema/index records, or remote migrations are introduced.
- **Phone discovery:** The phone ingests playback records through its normal incremental library fetch, every 10 rounds / 5 minutes while its tick runs (foreground or playing audio), and during a full refresh. It then polls learned pairs normally. Suspension, network failures and backoff can extend either platform's discovery intervals; these are cadence figures, not delivery deadlines.
- **History growth:** An idle round stays one request however many pairs are known; a longer history only lengthens the `ceil(P / S)` freshness bound. Known pairs stay known for the launch (their server records are not expired). Only the first poll after a cache clear, a round whose mandatory and hot names exceed 100, and the existing new-discovery paths make more than one request.
