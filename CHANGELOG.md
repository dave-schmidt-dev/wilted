# Changelog

All notable changes to this project are documented in this file.

## [Unreleased]

## [0.18.0] - 2026-12-30

### Changed

- On Mac, switch between Work and Transcript beside the Larder queue. Read along or jump to a line without leaving the queue. Wilted remembers your choice.

## [0.17.1] - 2026-12-30

### Fixed

- On Mac, marking a playing episode complete keeps the player visible and shows the next episode as it opens. Playback can start before the full library refresh.

## [0.17.0] - 2026-12-29

### Changed

- Keep playback and the actual next item in view across Mac tasks. Open Work, track a newly kept episode, add to a playlist or read a transcript and return to the same queue position.
- Switch between Larder, New and Notebook on iPhone with one player. Cancel a Mac handoff without losing a newer selection. On either platform, review a conflicting saved note before replacing a draft.

## [0.16.2] - 2026-12-28

### Added
- Keeping an episode with Transcription set to Google Cloud now starts a full preparation run on Google at once (including from iPhone and automatic Keep, without downloading on your Mac first), shows live progress in Active work with "You can quit Wilted", lets you quit Wilted while Google works, and collects the finished audio within 14 days. A one-time confirmation covers Google's Gemini finding ads and correcting spelling for episodes Google downloads while episodes already on this Mac keep your chosen provider; reaching the 30-day limit hands the episode to this Mac, and download or decoding failures fall back once to a Mac download.
- Shrink the Mac window's height and it becomes a mini player: artwork, title, show, time, and back, play and forward buttons above the headline ticker. Make it taller to return to where you were.
- `scripts/wilted-ctl` lists, follows, unfollows, renames, replaces and refreshes feeds in the running Mac app from the command line, and turns Headlines only on or off. Unfollowing or replacing a feed needs `--yes`.
- `scripts/wilted-ctl` now shows status and episodes, downloads, prepares, re-prepares, cancels and removes episodes, and controls playback.
- `scripts/wilted-ctl` also reads and changes one show's settings (`show`, `show-set`) and the app's automation settings (`settings`, `set`). Sending a show to the online ad finder, switching transcription to Cloud and raising a Cloud limit need `--yes`.
- `make worktree-setup` gives a new worktree a copy-on-write clone of the main checkout's `.build/cloud-server` (pinned cloud wheels, model, sample), so phase 0's cloud legs run there without a fresh download. With none in the main checkout it names `make prepare-cloud-runtime`.

- A read-only `scripts/setup-footprint.py` command measures how much disk space a self-contained Wilted setup needs (app, helper tools and models) so it can be checked on an 8 GB Mac.
- `scripts/measure-load.py` samples memory, swap, memory pressure and thermal state for a process tree into a JSONL file, read-only, so the 8 GB Mac playback measurement is one command.
- Mac Settings → Preparing can send transcription to your own Google Cloud Run job instead of this Mac. It is off until you run `scripts/cloud-transcription.py setup --project PROJECT_ID --apply`, is limited to $5 per 30 days unless you change that, and cleans up after each job. Quit stops a Cloud job at once and the next launch cancels anything still running.
- Wilted checks each Off-peak window's readiness 30 minutes before it opens and alerts once if something will fail. Settings shows the last seven windows with each episode's outcome and, for Google Cloud, its cost.
- Each completed transcript correction now keeps a private local record of every suggested change and its outcome, including held and refused suggestions, in `<library>.transcript-corrections/YYYY-MM.jsonl` beside the library so you can review them. Only the six newest months are kept and it is never synced or uploaded.

### Changed
- The morning report goes straight into each middle headline and keeps “First” and “Finally” for the opening and closing stories.
- Off-peak windows and the after-Quit helper are now local only and never start Google Cloud transcription jobs, and the per-window Cloud spending limit is removed (the 30-day limit is the only one; saved per-window limits are ignored and existing spend rows still load and count).
- When settled 30-day Google Cloud spending plus a job's worst case passes the limit, this Mac takes over that episode with your last local model (Parakeet if unavailable) under your local schedule, showing "Preparing on this Mac: Cloud limit reached" (waiting for Off-peak when Off-peak is chosen, across relaunches, while the next episode tries Google Cloud again). When only open reservations are in the way, the episode waits and retries on Google Cloud once one settles. Missing setup, a changed image or an unreadable spend ledger still fail closed.

### Fixed
- The Mac now wakes your iPhone for library changes at most once every 20 minutes, and playback position, bulletin and headline updates never wake it. Each device keeps one iCloud subscription limited to that wake and removes any older, broader one.
- Long Google Cloud preparations can use time left over from transcription. If voice leveling runs out of time, you still get the episode with its finished edits and matching transcript. The spending reservation stays the same.
- Wilted can recover a paid transcript after a lost reply or a Mac restart, even when Google reports success without timing details.
- Narration reads “1am” as “one A.M.” and uses the long i in broadcast phrases such as “watch live” and headlines ending in “– live.”
- Google preparation now finds ads in long, fast-talking episodes. A three-hour episode came back with its ads still in because its transcript passed the size Wilted allowed for one request.
- Turning "Remove the show's own promotion" on or off now updates which episodes offer Prepare Again, as the ad-free and loudness switches do.
- Changing another setting in Settings no longer resets the Google Cloud spending limits to their defaults.
- The Mac player no longer draws a box around Play/Pause when it opens. Space still plays and pauses, and the focus ring still shows when Keyboard navigation is on in macOS Settings.
- Refreshing feeds no longer keeps a processor core busy for minutes. Cleaning up show notes that hold long web addresses rescanned each address once per character, which took over a minute for one feed alone; the notes read the same as before.
- When Wilted reopens after quitting during a Google Cloud job, it now waits long enough for Google to confirm the cancellation, so the job's real cost is recorded right away instead of its worst-case cost.
- When a feed fails during an automatic refresh, the message now names it, for example "Fark.com RSS could not be read (the site refused access)", instead of saying the whole refresh could not finish.
- An automatic feed refresh now reads the library once at the end instead of once for every followed feed, so Wilted no longer keeps a processor core busy for minutes after launch.
- A direct Mac-to-iPhone download now finishes about a quarter second after its last byte instead of waiting two seconds. The phone still rejects any byte sent past the end of the file, and older Macs and phones keep working.
- The Mac now waits for its saved iCloud owner before its first library sync lookup. If a different account is signed in first, sync stays paused with nothing sent or removed, and you can still approve that account in review.
- A new morning report now removes the audio of earlier reports you never started, once the save succeeds and only when no other episode uses the file. A report that is playing, loading, partly played or current in the queue keeps its place and its audio.
- History now shows where you stopped in an unfinished episode, including after it was marked finished on another device, with its finish, remove and restore events. Search also matches the show name, and Restore puts the episode back in your queue once without starting playback; Play resumes from the saved spot.
- The Mac no longer runs near full CPU for many minutes after launch. A sync round with no library change now reuses the last read of the library instead of decoding every episode several times, so an idle round costs about the same at 200 or 2,000 episodes.
- Retrying a Google Cloud transcription no longer risks paying twice. Before a retry, Wilted asks Cloud whether the earlier job exists: a job it can find is adopted and settled, a job it can't confirm blocks the retry (never resubmitted over), and a paid result that was never saved is downloaded and saved instead of transcribing again. The paid result now stays in the bucket until it is saved.
- Google Cloud spending: the Off-peak readiness check now refuses a window whose spend plus one worst-case job would pass the window limit; one Cloud config location is used everywhere; a refused window still shows as Cloud; Settings → Preparing has steppers for the per-window and 30-day limits; runs outside a window are bounded only by the 30-day limit; and the app and the after-Quit helper never run two Cloud jobs at once (a second one waits at most 10 s, then stays queued and retries in 5 minutes).
- With Transcription set to Google Cloud, automatic preparation under the Off-peak policy now starts at once instead of waiting for 01:00, since Cloud does not load the Mac. Switching to Google Cloud also starts episodes already waiting for Off-peak or for the speech service; held episodes stay held.
- A Google Cloud job's execution name is now recorded the moment it is submitted, and Quit waits (within its 1.5 s budget) for that record to be written, so a Quit just after submission still lets the next launch find and cancel the job. Prepare Again runs on Google Cloud are tracked too.
- Codex is no longer offered as an ad finder or transcript corrector: it can't be limited to text only, so Wilted won't send transcripts to it. A saved Codex "Ready" is cleared and its row says why.
- A failed preparation worker no longer copies its error output into the visible failure message. The private Mac log gets one plain line with the failure kind, request ID, exit status and time taken, and the raw error output stays out of it.
- Switching Transcription back to On this Mac now restores the local model you used last (Parakeet or Cohere) instead of always choosing Parakeet. If Cohere isn't installed any more, Parakeet is used for now and Cohere is still remembered.
- The per-feed Cloud card in Settings → Library & Sync is now titled "Per-feed Cloud handoff" and, when not set up, points to Preparing → Transcription for Google Cloud transcription.
- An Off-peak Larder row now reads "Waiting for off-peak · <where>" with a "Prepare now" button, and a queued row reads "Queued · <where>" with a "Cancel" button, so the button names what it does.
- The weekly ad-feedback report now records whether each report matches the exact original it was made against (`matchStatus`, `matchEvidence`, recomputed original time) without changing the recorded time.
- When the local speech service stays down for the whole 30-minute wait, the episode now waits for it instead of failing: it is not counted as a failed attempt, Wilted checks the service every 5 minutes and resumes the episode when it answers. Prepare Again ends cancelled with the Ready audio kept.
- `tests/test-pipeline-worker.sh` now points its Python suites' temporary folders at its own owned work root. Run directly, it used to leave unmarked folders in the shared `$TMPDIR`, and a gate running at the same time in another checkout counted them as its own leaks and stopped phase 0.
- The Mac narrow-layout test failed on some calendar days: its fixture used today's date, and on 2026-12-21 Vision split the one-line readout `1:00 of 30:00` into two boxes that overlap by 2pt, which the test's join refused. The join now accepts a small overlap or gap on the same baseline (with unit tests), and the fixture date is fixed.
- A failing hosted Mac unit test is reported in seconds again. The test gate now refuses to run hosted Mac tests from a checkout inside ~/Documents, ~/Desktop, ~/Downloads or iCloud Drive, where the test host waited forever for file access while XCTest described the failure.
- `make validate` no longer fails on its own load: phase 0 runs at most half as many test legs at once as the Mac has cores, a timed-out or interrupted command gets up to 5 seconds to finish its cleanup before it is killed, and test waits that only guard against hangs no longer fail a slow but correct run.
- A local speech-service stall during transcription now waits for the service to recover and retries the same transcription with the same model and settings, showing "Waiting · Speech service not responding" on the Larder row while it waits. If the model fails repeatedly on the episode or the service does not recover within 30 minutes, the row says why in plain words, including after Prepare Again.
- A successful Google Cloud transcription was thrown away as "Preparation failed: the finished execution is missing timing or counts", because Cloud Run leaves zero counts out of its reply.
- The Mac installer no longer refuses to install because some unrelated command line mentions `wilted_pipeline`; it now waits only for a Python process actually running the worker.
- When the only breaks left in an episode are the show's own promotion or optional cuts, the Mac no longer says "Some ads may remain". A kept show promotion reads "Show's own promotion kept", and episodes prepared earlier update from their journal.
- A scheduled morning report that fails for a passing reason, such as the speech engine being briefly unavailable, now tries once more five minutes later while its two-hour window is still open.
- An off-peak job saved before a relaunch is no longer lost when launch cannot hand it to its waiting ticket.

- Switching transcription to Google Cloud now applies to episodes already queued, and the app shows where queued episodes will run and where each overnight episode ran.
- A morning report finished just before a pause or handoff, or played outside the queue, no longer stays in the Larder as played with no Mark completed button. Launch also clears any finished report left there.
- On iPhone, playback paused by a Maps prompt or another interruption resumes on its own again. Since 0.14.0 the iPhone ignored every system interruption and route-change notice, so it never got the signal to resume.

## [0.16.1] - 2026-12-17

### Changed

- When transcript correction finishes or is skipped, the Mac journal shows each cloud request’s timing, observed byte count and outcome. It keeps this information on timeout or Stop without storing transcript or reply text.
- When a spoken report or queued story fails to get its voice audio, the Mac log now records the speech helper's error code, its cause and how it exited, instead of only "synthesisFailed". Story text and file paths are never logged.
- A morning report's transcript now reads as paragraphs: a blank line between the greeting, weather and stories, and one line per forecast period and story. Reports built before this stay as one block.
- A Larder row now shows only the total time saved, such as "Saved 13 min 43 sec", so it no longer gets cut off. Hover over it for the split between ads and pauses. The player still shows the full line.

## [0.16.0] - 2026-12-16

### Added

- Build 45 lets you choose Gemma on this Mac or a cloud provider for name and spelling correction, independently of ad finding. Correction starts off on new installations. Local correction uses the installed Gemma 4 E4B model without downloading anything or switching to the cloud. The next transcription may need to reload its speech model.

### Changed

- The cloud provider you select and approve receives two requests per eligible preparation, including ad-free shows. Both include the transcript, title and up to 4,000 characters of notes. They fall outside the daily ad limit and may incur charges. Deferred preparations send neither request. Falling back to original audio never adds a second pair.
- Wilted preserves timing and leaves the original text in place if correction fails or takes longer than four minutes after audio processing. Existing episodes stay unchanged until you use **Prepare Again**.
- Changing the ad provider leaves the correction destination in place. Upgrades keep explicitly selected OpenCode providers. Older setups that used Go by default need a saved correction opt-in and a previous Go configuration to stay enabled. Build 45 disables the old correction switch. Turn correction off before downgrading to 0.15.0 (build 44).

## [0.15.0] - 2026-12-15

### Added

- On Mac, **Settings → Ads & Providers → Providers → Name and spelling correction** controls a check for each newly prepared or re-prepared podcast transcript. The check is on by default, even with ad finding off. Each attempt sends two requests containing the transcript to the selected provider. Falling back to the original audio can start another pair. Wilted applies only matching suggestions that pass its checks. You can change the correction model and thinking level without changing ad finding.

## [0.14.0] - 2026-12-15

### Added

- On iPhone, losing a confirmed car audio output during active playback pauses at the saved position. A later request from the same car can resume only that exact unfinished downloaded item. Explicit remote Play and paused Toggle wait for route settling, then use normal playback on a stable non-car output when no CarPlay scene is connected. Conditional Shortcut and interruption-hint requests remain silent without the matching car. Head units that do not send Play can use the optional silent **Resume Interrupted Car Playback** Shortcuts action. Wilted creates no automation.

## [0.13.1] - 2026-12-15

### Fixed

- **Tools & Models** no longer stays on "Checking…" for both transcription models when you scroll to it within **Library & Sync**; it now checks as soon as the card appears.

## [0.13.0] - 2026-12-14

### Added

- In **Settings → Library & Sync → Tools & Models**, choose between **Parakeet 0.6B** (default, using the 16-bit or 8-bit precision set under **Listening → Preparing**) and **Cohere 2B Q4** (fixed 4-bit, installed with a `speech-stack` command that the row shows and lets you copy, selectable once the speech service reports it installed, with M5 Max benchmark details). Changing the model applies only to new preparations and explicit **Prepare again** runs without re-preparing existing episodes or falling back across models.
- A Cohere preparation is bound to the revision it was queued under, and Cohere failures show fixed recovery steps that name the install command on the failed episode row.

### Fixed

- A failed Prepare Again no longer marks a Ready episode Failed, a late Cohere availability check can no longer overwrite a newer model choice, and damaged Cohere files show their own repair state with the install command.
- Cohere preparations skip gap refill. They transcribe the file once, fold any zero-length sentence into the neighbouring timed cue, and fail with a clear message, publishing and caching nothing, if any text cannot be timed. Parakeet is unchanged. The update-required state keeps the install command and Copy command, a first-time Cohere job whose model changed is told to Retry, and a superseded availability check can no longer switch the model.
- Cohere hardening: a saved Cohere job with no recorded revision is refused on every route instead of resuming under the current one, a transcript whose full text differs from its timed sentences fails instead of dropping words, per-word token data is no longer read for Cohere, show-notes cleanup no longer rewrites Cohere words, the Settings check and the worker find the speech service the same way, a speech service on a different Cohere revision gets its own guidance, and a Prepare Again of an uncut episode keeps it Ready and playable while a provider is unavailable.
- A Cohere transcript with a sentence too long to store, or timed beyond the end of the audio, now fails with a clear message instead of publishing a transcript with a hole (a Prepare Again keeps the previous one), a queued job saved by a newer Wilted with an unknown speech model fails with its own guidance instead of running as Parakeet, and an empty Cohere reply shows the timing guidance.

## [0.12.3] - 2026-12-14

### Fixed

- Ad breaks now skip a second headline when a video and its companion article describe the same event using matching phrases in a different order. Both links remain in Recent stories.

## [0.12.2] - 2026-12-14

### Fixed

- The Mac installer now recognizes a podcast preparation that is still running even if an earlier attempt for the same episode finished. It checks the journal by attempt without rescanning it for each entry.
- Test cleanup now rechecks an exited process group before reporting a permission failure. The simulator lock test reports when the first worktree exits before its test starts.

## [0.12.1] - 2026-12-14

### Fixed

- On iPhone, the next episode of the same show keeps your listening speed even if the Mac removes the finished episode while the phone checks its downloads. A saved show speed still takes precedence.

## [0.12.0] - 2026-12-14

### Added

- Add opt-in after-Quit podcast preparation and Daily reports. Preparation requires saved Off-peak hours and only admits first-time work for downloaded episodes. The Processing card shows recent local outcomes. Reopening Wilted during helper work shows Stop for that run. The history points to the existing episode Retry action when needed. The low-priority setting controls CPU scheduling for the app and helper. The helper cannot wake a sleeping Mac.
- Add an explicit synthetic cloud session and offline Swift-to-Python authorization path with scoped device proofs, owner-approved enrollment, rotation, revocation, and replay checks. Local mode stays offline; live sign-in and deployment remain disabled.
- Add injected synthetic Settings controls for per-feed consent, optional fixed sponsor labels, handoff retry and acknowledged return, with cached versus verified ownership status on iPhone.
- Add an injectable public HTTPS fetch boundary with per-feed and per-asset origins, pinned public DNS, verified TLS, redirect rechecks, bounded downloads, and streaming media output.
- Prepare synthetic podcasts on Linux with pinned Parakeet and FFmpeg assets. Fixed test labels exercise sponsor removal without contacting a live provider.
- In isolated test libraries, opt one public feed into cloud preparation. Download verified episodes on demand on Mac and iPhone, keep listening offline, and carry the exact playback position and saved decisions back to Local.
- Add a fixed offline-only pilot evaluator, inert bounded template, and recovery runbook. Its simulation can never authorize live activity.

### Changed

- Mac and iPhone show the Larder shelf while loading transcripts, saving playlists and verifying downloads. With Reduce Motion enabled the shelf stays still. Measured transfers keep their progress bars.
- Wilted checks once a day at the Off-peak start set on this Mac. Episodes that finish downloading later wait for the next day, even if Wilted stays open. The Daily report keeps its own schedule.
- During a feed handoff, the Mac reports when work pauses or a library change could not be saved. Playback progress is preserved.
- The WiltedKit test suite checks for a local Docker endpoint, the pinned Linux image and verified wheels before building. Tests never pull images automatically.
- Cloud speech assets now have a fixed clean-checkout preparation recipe; normal gates remain cache-only and reject unreviewed model, wheel, or fixture files.

### Fixed

- Wilted no longer adds a second episode title when Siri starts playback through the iOS 27 audio intent. Older play shortcuts say “Playing” when iOS identifies the output as car audio. Other outputs keep the full title.
- On iPhone, switching episodes no longer briefly shows the previous episode’s playhead or marks the next episode finished.

## [0.11.7] - 2026-12-13

### Added

- The private iPhone playback log records how an episode was marked complete, which system command arrived and whether the player accepted a reported end.

### Fixed

- The iPhone keeps your listening position if the audio player reports an end before the episode could have finished.
- A feed refresh now preserves the information Restore needs to return a completed episode to its place in the Larder. This protects future refreshes only.

## [0.11.6] - 2026-12-12

### Fixed

- Morning reports now group matching news articles, live updates and video headlines into one story, leaving room for other news.

## [0.11.5] - 2026-12-12

### Changed

- The app now asks iOS for an hourly background library refresh while the iPhone is idle. iOS chooses whether and when to run it. Active and playback sync remain at 30 seconds. Idle push spacing and a connected paused CarPlay check remain five minutes.
- On iPhone, Headlines sits collapsed at the bottom of the Larder. Open it to see up to three secondary story cards, notices, and the Recent headlines link. Spoken headline playback during episodes is unchanged. The Mac keeps its headline ticker outside the Larder.

## [0.11.4] - 2026-12-12

### Fixed

- When a library update fails, the Mac error log now records the causes CloudKit supplies. The Mac also notes in Console when CloudKit acknowledges a previously pending update.

## [0.11.3] - 2026-12-12

### Changed

- Podcast preparation now measures the episode and its leveled voices at the same time. Wilted still checks the encoded audio before saving it.

### Fixed

- Wilted removes temporary audio left by a failed or cancelled loudness correction.

## [0.11.2] - 2026-12-11

### Fixed

- Article narration now stops the encoder promptly when it receives invalid audio.

- In Mac Settings, Off-peak now turns off immediate Larder preparation, including for previously saved settings. The schedule shows how to enable automatic downloads.

- Mac Feeds keeps the next episode’s Keep and Skip buttons under the pointer when titles wrap or the refresh status changes.

- On Mac, queued episodes keep their original Off-peak hours across restarts. If worker startup is interrupted before processing begins, Wilted can retry during those hours.

- The Larder shows which step of voice leveling is running and how long that step has taken.

- Episodes with no ads can finish leveling even when no pauses need trimming. If a warning requires keeping the original audio, Wilted skips leveling.

- Wilted avoids repeatedly scanning long preparation histories between episodes.

## [0.11.1] - 2026-12-09

### Fixed

- Mac playback resumes after mid-episode headlines when the podcast advances between detecting the ad break and pausing the audio.
- Headlines finish before a completed episode advances. An unavailable clip no longer blocks ready headlines at the same break. A delayed playback timer can still deliver a crossed ad break.
- On Mac, restarting stops the headline first. If playback refuses to resume, the player keeps the listening position and offers a retry.
- On iPhone, switching episodes keeps the last listening position after the audio engine stops. Seeking and pressing Play discards stale completion callbacks, and repeated system interruptions preserve the listener’s intent to resume.

## [0.11.0] - 2026-12-08

### Added

- In a test that sends three phone commands and reads their Mac replies, each device now makes one account lookup and two writes through the CloudKit driver, down from six of each. Replaying the confirmed commands makes zero driver calls.

### Changed

- The iPhone sends all of a round's unsent decisions in one batch, and only after they are saved in its outbox. If the save fails, the decision stays pending with the "could not be saved on this phone" status and goes out on a later round. A tap and a sync round can no longer send the same decision twice.
- iCloud commands and replies go out in batches with one account check each. A reply already stored is never overwritten, a failed index write is repaired on the next scan, and an account change, sign-out or server reset clears the cached command state, so records from the old library are never used.
- Narration now uses Kokoro as its only voice provider, with 13 voices you can choose separately for headlines, weather alerts, the morning report, and queued stories. Settings groups them as American and British. The cloned announcer voices are gone, and any stored clone selection resets to Heart. Update the Mac and iPhone together, because the iPhone accepts bulletin audio only in the new voices.
- The push gate reruns only the app test groups a change can affect: a Mac-only change skips the three iPhone groups. A full run measured 31 minutes on 2026-12-01, down from 37.6.
- Producer tests no longer wait on real retry and termination delays.
- The push gate runs the four Swift-package test groups beside the app test groups instead of before them.
- The iPhone screen-test group launches the app 22 times instead of 40: 13 pixel baselines (dark variants and the rejected Add screen are covered in-process), the five normal-scenario journeys share one launch, and the two held-account journeys share another.
- iPhone unit tests wait less: hosted views return from `settle` once the screen stops changing, and five auto-continue tests no longer wait out a 4 s cache hold.
- Mac tests run faster: pixel counting reads bitmap bytes, settle waits end early, state-card baselines are recorded once per appearance (116 baselines instead of 230), and duplicate renders and a design-mockup test are gone.
- The test suite is 497 tests smaller (6,636 to 6,139) after a review of every test. Tests fully covered by another were deleted, near-identical tests were merged into one test with labelled cases, and fixed waits were replaced by waits on the event itself. Every invariant keeps its test. The Siri test group runs 3 tests instead of 4.
- The shell test scripts run their independent stubbed gate cases side by side instead of one after another.

### Fixed

- Some paired phones fell back to iCloud on every local download because the transfer handshake truncated their pairing identifier. Updating both devices enables direct downloads for those pairs. Existing working pairs still connect when one device updates first.
- The Mac now saves a phone's download acknowledgment before marking the command complete. If the Mac restarts between those steps, it can replay the acknowledgment without counting it twice.
- Reordering the Mac Larder now moves episodes by ID in one saved step. Drops, keyboard moves, VoiceOver moves and phone reorders keep episodes added at the same moment and hidden entries in place, and a group moves all its queued episodes together. Before, a slow save could report failure and still land, and a calculated sort could redraw a queue you had just moved. A refused move now restores your earlier sort and order.
- A phone decision (Keep, Skip, Mark completed, Remove, Restore, reorder) is applied on the Mac at most once, even after a crash or restart. The Mac saves the result before it acts and replays that first result instead of answering "failed" for work that already happened. Intents an older build left unanswered are marked failed or expired and are not applied again.
- Mac article and episode preparation counts one attempt per run that actually starts, not two. A request that only waited in line, or a run interrupted by a relaunch, no longer uses up its three attempts. A request the Mac showed as failed is no longer restarted at launch.
- On Mac, headlines in the final tenth of a second now finish the podcast and follow the normal queue order, preventing a replay from the beginning.
- On iPhone, a show's start time and playback speed stay at the accepted value while Mac sync catches up. If the Mac resets its saved settings, the phone can pick up the reset.
- Changing iCloud accounts during a show settings edit stops the old account's edit. One unreadable saved setting no longer prevents other shows' settings from loading.
- On Mac, a headline at the final ad break can now hand playback back to the episode even if the audio player resets its position to zero. The episode can finish and the next Ready episode can start.
- A morning report played to the end now leaves the Larder queue, and each new report clears every earlier one from the queue, played or not. Before, a report you had heard stayed queued behind the next day's.
- The Mac sends the headline bulletin with the 30-second sync instead of on its own timer.
- The Mac sends the headline bulletin once per refresh instead of twice.
- An edit on the Mac now goes to iCloud with the next 30-second sync instead of in its own send.
- The Mac publishes the headline catalog to iCloud in one all-or-nothing request instead of five sends in a row, and no longer re-downloads the old pages (about 350 KB) before replacing them. A catalog too large for one request, or one iCloud refuses, still uses the staged publish.
- The automatic feed refresh no longer uses minutes of CPU converting the show notes of every episode in every feed; it now converts only the episodes it keeps.
- The Mac no longer re-reads the whole iCloud library history at every launch (about 560 requests and 41,000 old headline page deletions). It saves what it last published with its fetch position, per account, and a relaunch fetches only the changes since then. It also keeps the list of phone playback positions it watches, so a relaunch still notices progress the phone changes while idle.
- The Mac headline ticker no longer costs most of a CPU core while idle. The moving crawl is now plain text slid by one Core Animation, so the window does no per-frame work, and the clickable copies take over, in the same place, whenever it pauses. The crawl also stands still while the window is minimized, hidden or covered.
- Automatic headline catalog changes (new or expired stories, publisher updates) now go to iCloud at most once every 15 minutes instead of on every 30-second sync round that saw a change, which had re-sent the whole catalog about twice a minute. A story you act on from the phone still goes up on the next round.
- The Mac's headline catalog now keeps expired story identities for 3 days past the 24-hour window instead of without a time limit, so it no longer grows by a day of stories every day and each iCloud update carries fewer pages. A phone can still save a cached story for those 3 days.
- The Mac no longer sends the headline catalog to iCloud as dozens of separate requests, and feed refreshes no longer trigger an immediate send. The catalog goes up at most once per 30-second sync round in about three requests, which ends bursts of 60 or more requests a few times an hour.
- Spoken headlines, weather alerts, the morning report and queued stories now play at one consistent loudness. The quieter Kokoro voices had failed the bulletin loudness check, which dropped the bulletin.
- The push gate no longer fails when a Time Machine network volume is mounted, or when the installed Wilted app writes headline audio while the gate runs.
- The Mac no longer asks iCloud which account is signed in on every 30-second sync round that sends nothing (about 2 extra requests a minute), and neither device asks twice more for every library read. Reads and idle checks reuse the answer for at most 15 minutes of elapsed time, including sleep, and ask again sooner when iCloud or the system reports an account change, the account is reset after review, a request or a single record fails because the account is unavailable, or the iPhone app comes to the front. Every write to iCloud, including audio, transcripts and device links, still asks iCloud once immediately before it is sent and is stopped if the account changes before the send starts; a record rejected for an unavailable account is kept for a later retry instead of failing for good.

## [0.10.5] - 2026-12-01

### Added

- Mac Settings now lists local tools and models under Library & Sync → Tools & Models. Wilted can download its pinned transcription model or verify and copy an existing shared-cache copy; removing Wilted’s verified copy leaves shared models untouched. Refreshing the page restores the current installation status after a cancelled download or a failed removal.
- The Mac app now carries its podcast preparation scripts. A compatible Python environment, speech service, and media tools are still required for local transcription and audio processing.

### Changed

- An ad break reads at most three headlines. Any others wait for later breaks. Weather alerts are always read.
- Mac Settings is easier to scan. Long explanations moved into each card's info button. The two "Automation" cards are now "Feed checks" and "Ad removal". Ad finding counts appear only while ad finding is on. Ad finding services now read "Not checked" or "No key" instead of "Readiness unknown", hide Check until a key is saved, and warn when the chosen service can't be used.
- Mac Settings > Reports now shows four open cards (Bulletins, Weather, Headlines, Morning report) instead of hiding most settings in one collapsed group. Longer explanations moved to the help button.
- The morning report's weather no longer reads wind speeds, directions or gusts; a windy period just says “Breezy” or “Windy.” Its stories now come from the last 12 hours instead of the last hour, put stories that several of your news sources carry first, and are read one at a time (“First… Next… Finally…”) with their sources named.
- Clickable titles and names on Mac drop the blue underlined link look. Episode titles and feed names keep their normal color with a small green info icon, short inline actions are green, and every one shows a soft green highlight and a pointing-hand cursor on hover. Wrapped titles stay left-aligned.
- Wilted looks for FFmpeg and FFprobe in the app first, then on the system path, then in Homebrew, and uses that same order for podcast preparation, article narration, and Tools & Models. Article narration no longer falls back to a Homebrew copy when FFmpeg is missing, and Tools & Models now reports a bundled worker as incomplete when any of its files is missing.

### Fixed

- Headline announcements use the name you gave a feed instead of the publisher's original title.
- A morning report you finished is no longer marked removed when the next report is built.
- Mark completed now works on a morning report or audiobook row in the Mac Larder. Before, it did nothing for those rows.
- Morning reports now save a transcript, so you can read along or search them.
- A new morning report now appears at the top of the Mac Larder right away, even when the Larder is sorted by age or title. Before, a sorted Larder could push it to the bottom or hide it until the next refresh.

### Security

- Updated the Producer runtime's locked pytest to 9.2.0 and setuptools to 84.2.1 for advisories found by the 2026-12-01 OSV scan. diskcache 5.6.3 has no fixed release yet.
- Updated the preparation runtime's `lxml` (6.2.1), `lxml-html-clean` (0.4.7), and `msgpack` (1.2.4) dependencies to fixed releases.

## [0.10.4] - 2026-11-30

### Added

- Turn off Follow playback to read an iPhone transcript at your own pace. Scrolling by hand or exploring a cue with VoiceOver also pauses following. Turn it back on to return to the playing cue. Reduce Motion removes the scroll animation.

### Changed

- Enlarged text can wrap in narrow Mac views, and feed actions have distinct click areas and feed-specific accessibility names.

## [0.10.3] - 2026-11-29

### Added

- Choose OpenDyslexic for transcripts, Notebook excerpts, and editable notes on Mac or iPhone. Each device starts with the system font.
- Choose Higher contrast in Appearance, or leave contrast on System to follow Increase Contrast in light and dark appearances.

### Changed

- Clickable feed names, episode titles, and inline text actions on Mac now show a link color and underline before hover.

### Fixed

- Reopening Add now clears a saved address for a feed you already follow. Unfinished feed addresses still reopen for editing.

## [0.10.2] - 2026-11-28

### Added

- Choose 16-bit or 8-bit transcription under Settings → Listening → Processing. New preparations default to 16-bit. The 8-bit option uses less memory and can change names or wording.

### Changed

- Podcast transcription downloads the pinned bfloat16 model. Existing transcripts and prepared episodes remain usable.

## [0.10.1] - 2026-11-28

### Added

- Right-click an automatic playlist and choose Settings to edit its rules.
- Choose separate voices for headlines, the morning report, and weather alerts in Mac Settings.

### Changed

- The Mac app installs as `Wilted.app` (executable `Wilted`, same `com.zerodelta.wilted.mac` identifier and `WiltedMac` target and scheme names). `make install` verifies and moves a previous `WiltedMac.app` to the Trash instead of deleting it or leaving two bundles claiming the identifier.
- The Mac headline ticker scrolls continuously. Hover to pause, click for story actions, or right-click to add the article to Larder or save it to Notebook.
- Recent stories keeps the last 24 hours. Save a story to Notebook to keep it longer.
- Mac podcast shares include the episode page or a labeled Apple Podcasts search link. Shared summaries include the episode title, show name, and link. They use a host name when the transcript or a host credit in the episode notes identifies one.
- Mac headline alerts appear at the bottom of the window, below the player controls.
- Select an ad-finding provider and configure its model directly in its Providers row.

### Fixed

- Skip sports removes recognized sports feeds before refresh and removes category-only sports cards from Recent without deleting saved Notebook copies.
- Mac Reports opens Recent stories in groups of 25. Report settings and spoken bulletins check local voice files in the background so those checks can’t block clicks.
- Provider check results survive reopening Wilted.
- Podcast preparation checks for the current Python runtime module at startup.

## [0.10.0] - 2026-11-26

### Added

- On iOS 27, Wilted makes downloaded shows and episodes available to Siri’s audio search. Selecting a show plays its latest downloaded episode.
- Playback journals on Mac and iPhone record pauses, audio-route changes, bulletin playback and handoff decisions with matching item tags so an interruption can be traced across both devices.
- Mac and iPhone sync diagnostics break down named record reads by record type and whether the record changed. Five-minute estimates and since-launch totals are labelled separately.
- The weekly ad-feedback report tracks listener reports across runs and shows which still need replay evidence.

## [0.9.0] - 2026-11-25

### Added

- On Mac, **Share with summary** starts a local transcript summary. Close the panel or switch episodes while it runs, then return to the episode to preview and share it.
- An optional scrolling news ticker on Mac opens a headline’s article, Listen next, and Notebook actions. Scrolling pauses for keyboard focus and pointer hover and respects Reduce Motion.
- The ad-tuning workflow can mark a listening report handled after a verified replay. The original report remains in its history.

### Changed

- Spoken weather alerts identify the event, area and timing and preserve official safety instructions. The original alert remains available to read.
- If iPhone cannot verify a bulletin’s narration, its story or weather card explains how to get a fresh clip. Automatic playback still waits for an ad break.
- Ad-removal replay reports now distinguish labelled seconds beyond the end of a recording from ads left in the audio.

## [0.8.1] - 2026-11-25

### Changed

- Automatic weather alerts and headlines play together at marked ad breaks. New arrivals wait for the next break.
- Mac Settings scrolls through all four groups on one page. The tabs stay at the top, follow your position, and jump to a group when clicked.
- New Mac headlines appear over the current screen and fade after 15 seconds by default. Adjust the duration in Feeds & Reports.
- Saved headlines appear alongside podcast clips in Notebook on Mac and iPhone. Existing bookmarks appear there automatically.

### Fixed

- Mac weather announcements use the selected story voice. Spoken weather and headlines use the podcast loudness target and respect the player volume.
- iPhone and CarPlay weather alerts and headlines use the Mac's selected Story voice. The phone plays only verified narration clips cached on the phone; if a clip is not ready, the bulletin waits instead of using an iPhone system voice.
- iPhone playback preserves its last confirmed position when an audio-session interruption stops the audio engine, then resumes when iOS allows playback again.

## [0.8.0] - 2026-11-24

### Added

- Search an episode’s transcript on the Mac and jump to a timed match. The player and Larder show how much audio preparation removed from that episode.
- Set a preferred playback speed for a show on Mac or iPhone. Open publisher chapters from the player and jump to their positions in the prepared recording.
- Feeds can flag likely trailers, promos and reruns and explain each label. On iPhone, New Episodes lets you Keep or Skip an episode while away from the Mac.
- Voice leveling brings quiet and loud passages closer together in newly prepared podcasts. It starts on and can be turned off in Mac Settings or for an individual show.
- Save the last 30 seconds of a podcast to Notebook from Mac, iPhone, Watch or Siri. Clips keep their transcript excerpt, time and optional note.

### Fixed

- Live Mac headlines use the selected local story voice. The main window shows the story being read and offers the original article and **Listen next**.
- Mac settings explain daily report sources and timing, the weather contact field, and which ad-finding requests count toward the daily limit.
- The Mac’s device list distinguishes device announcements from unidentified sync activity.

## [0.7.7] - 2026-11-24

### Added

- Mac and iPhone headline cards show the publisher and link, with seven-day history, Save, and Mute this source. Spoken headlines can be turned off separately from weather alerts.
- Headline cards offer **Listen next**: the Mac narrates the story with the selected approved local voice, then makes completed audio available only to the requesting device.
- Mac and iPhone show per-show **Start new episodes at** / **New episode starts** controls. They apply to fresh episode starts while saved playback resumes normally.

## [0.7.6] - 2026-11-23

### Fixed
- Mac **Prepare Again** retries transient connection failures while staging original audio and shows the final HTTP status or a safe connection cause when it stops.

## [0.7.5] - 2026-11-23

### Fixed
- Mac Larder group actions count and act on the displayed rows, including the selected kind. The control names podcast completion or article deletion, and a mixed group explains each action before confirmation.
- The Mac player has one Share menu for the page link, title and show text when a link is missing, and transcript summaries.
- Local transcript summaries now retry shorter passages when the model reaches its 512-token output limit, including during reduction, while preserving whole-transcript coverage.
- The Mac transcript summary panel can now be closed while generating without cancelling the job. Reopening shows current progress or the finished preview without restarting, and playback controls remain usable while summarizing.

### Changed

- A podcast’s title and feed address no longer trigger an ad-free prompt on Add. Show settings has an explicit **This show is already ad-free** choice.
- Mac ad settings distinguish the selected service, its checks and each reason for waiting. Episode preparation reports whether ads were checked or removed, lists passages left in, and identifies the transcript source when recorded.
- The **News** switch is now **Headlines only**. It moves an article feed’s posts out of the Keep/Skip inbox. Feeds groups these sources under **Headline feeds**, and Show settings hides their unused automation controls.
- Reports can add a headline feed by address or use one you already follow. The morning report reads those feeds directly for stories published in the past hour.
- Show settings lists the choices Reset all will change and offers Undo. Restoring cut episodes asks you to confirm the number of downloads.
- Ad feedback shows how many reports still need review. Marking a report handled keeps its label and count.
- On iPhone, Add keeps pasted links while the Mac identifies them, shows when a request has been sent, and offers Try again after a refusal.
- Watch Play and Siri Resume use the car’s next-episode choice after an episode ends. CarPlay keeps same-named shows separate and shows when the library is loading in either tab.
- The iPhone Larder shows sync problems as they occur. The last Mac send time is under Devices. Now Playing groups Mark completed and Remove from Larder in the Episode actions menu.

## [0.7.4] - 2026-11-23

### Added
- Mac Settings › Processing has a **Prepare in the background** switch, on by default: episode preparation (speech-to-text, ad finding and the tools they start) runs at a low priority so it doesn't slow down the rest of the Mac. Playback and the app stay at normal priority.

### Fixed
- Closing a Skip's Undo offer now takes the same hold on the episode's audio from the player as a rule Skip, so audio that is still opening is never deleted under it; the cleanup waits for the next try instead.
- A skipped episode now stays off the feed for good: a download that finishes late, or after an unsubscribe, is refused instead of bringing its audio back. Closing a Skip also frees the episode's slot and stops its waiting preparation, including after a relaunch, and Cmd-Z keeps working across several Skips.
- Mac Skip with Undo: while the Undo window is open, a refresh can no longer fill the slot of a skipped kept episode, a second Command-Z after a busy Undo no longer takes back an older action, a download that finishes after the audio was cleared no longer brings it back, and a quit between the Skip and its offer still gets the audio cleared at the next launch, with waiting preparation withdrawn and the freed slot given to the feed's next waiting episode.
- When a Skip rule holds an episode's audio for deletion, playback keeps its media status and automatic advance tries the next episode. A linked copy that is still opening also blocks the Skip.
- A rule Skip and the player can no longer race: the Skip takes a short hold on the episode's audio, a load that is already starting blocks the Skip, and an episode on hold cannot start loading. A link made after the Mac last read the library no longer hides a playing twin from the check.

## [0.7.3] - 2026-11-22

### Changed
- Installing Wilted while a test run is using a test copy of the app now waits for the run instead of quitting that copy mid-test.
- Each test run now quits the test copies of Wilted it started when it finishes, so they no longer pile up in the Dock. It never touches another run's copies or the installed app.
- Feed refresh now flags a possible repeat of an episode you already have, before anything is downloaded or prepared. A new feed entry that looks like another episode of the same show (same title, published within a minute, nearly the same length: a clearly different length is not flagged) is saved as its own row with a **Possible duplicate of …** badge in Feeds and the Larder, including rows that are downloading or preparing. One central check holds a flagged row out of every automatic download and preparation path: the download-everything and prepare-everything settings, per-feed switches, download after Keep, Keep rules and Apply Rules, preparation recovery, relaunch recovery of an interrupted download, pipeline invalidation, and download arrival. If the check cannot read the flags it blocks the work it cannot clear, and work waiting for an unrelated episode stays put until the flags can be read. A flag that cannot be read still shows the badge with its two answers. Apply Rules counts only what it can change. Skip rules never retire or delete a flagged row. Downloading or preparing it by hand works as for any episode. **Same episode** skips or removes the newcomer, and **Different** clears the flag and then catches up on the work that was held, including a download a manual Keep asked for; the catch-up is remembered and finished at the next launch if Wilted quits first. Nothing is linked, merged or shared between the two episodes, and a feed that re-lists episodes you already have changes nothing.
- Mac Feeds now lists every episode link an earlier version made under **Linked episodes**, with an **Unlink** for each, even when the pair is finished or not waiting and so has no row elsewhere. The unlink review names two episodes with the same title apart.
- A match rule's Skip, whether from Apply Rules or a refresh, now rechecks playback inside the store's own save and leaves an episode alone if it is the current one, has a saved position, or was finished, so its audio is never deleted under a race.
- Apply Rules checks playback again right before it skips an episode, so audio is never deleted for something that started playing while the rules were being applied.
- A rule Skip, from Apply Rules or a refresh, now also leaves alone an episode the player has loaded even before anything about it was saved (Play Now and playlists start audio first), and one whose listening record says it was finished.

### Fixed
- A news headline no longer cuts into an episode mid-sentence. It waits for a real break in speech, however long that takes, and when the episode has no timed transcript it waits until the next episode starts. Previously it played anyway once the one-minute wait ran out. Weather alerts are unchanged.
- A landed download whose flag list could not be read stays on the retry list while the library reload after it is still running.
- Answering "Different" on a possible duplicate no longer forgets the answer if the flag list cannot be read just before preparation would start; the note stays and the work finishes once the list reads.
- A downloaded episode whose flag list could not be read at arrival is retried on the next tick instead of waiting for a relaunch.
- Apply Rules no longer counts or offers Undo for a Keep that the library refused because you decided that episode in the meantime, and reports "Nothing needed to change" when everything was left alone.
- Mac: choosing **Different** and then quitting before Wilted finishes no longer loses the answer. The next launch clears the flag and does the held work.
- Mac: Apply Rules reports only the changes it wrote, and a download that a possible-duplicate flag held at recovery is no longer counted as downloaded.
- Mac: a download that lands while the possible-duplicate list cannot be read no longer cancels its waiting preparation.

### Removed
- The older Review Possible Duplicate flow (a Larder context-menu item that compared an exact same-show pair and linked the two episodes) is gone, and nothing in the app links episodes any more. A possible duplicate is answered on the row itself. A link an earlier version made can still be undone: right-click the Larder row and choose **Unlink Episodes…**, which names what each episode keeps or loses before anything changes.

## [0.7.2] - 2026-11-22

### Changed
- At launch, the Mac now clears out old preparation history (the step-by-step log of past preparation runs) while it closes runs a quit interrupted, so the log stops growing without limit. It removes only log entries, never audio, transcripts, decisions or queue items, and only when it has positive proof: either the episode's Ready audio, its current result and the clean successful run behind it all agree, or nothing shows the episode was ever prepared. The run that proves the Ready audio, recent failures, anything still running and anything a queued retry needs are always kept. If any of that evidence is missing, damaged or contradictory, that episode's history is left whole. If the cleanup itself fails, launch carries on and closes interrupted runs as before.
- **Skip** with Undo on the Mac now keeps the episode's audio until the Undo window closes, and Undo puts back exactly what was there: the same earlier decision, the same audio and listening history, not a new Keep. An Undo that is no longer the latest word on an episode (you kept or skipped it again since) does nothing, and a toast past its time does nothing. Undoing a Skip of one episode from a linked pair now puts back both, as the toast says; before, it reported done without restoring anything. Undoing a playlist removal puts the entry back in its old place without reviving dismissed items, and a playlist that is still saving keeps the Undo offer open instead of using it up. A quit inside the window is closed out at the next launch. Clearing a skipped episode's audio never deletes an episode that is playing (it waits for the next launch), unsubscribing one feed no longer ends the Undo offer or clears the audio for episodes skipped from other feeds, and hovering the toast after its time is up no longer brings it back.

## [0.7.1] - 2026-11-22

Every build installed since 0.6.0 was labelled 0.7.0, and no 0.7.0 section was ever written, so this section holds everything since 0.6.0. From this release on, each push and install raises the version.

### Removed
- Online ad finding now accepts confirmed shows regardless of their feed or audio address, publisher title or custom name.
- The local ad finder (on-device classifier, its recovery rules, corpus replay, placement profiles, the "Find ads on this Mac only" setting, the shadow recorder and "Label now" backfill): ads are cut only on a validated reply from the online labeller.
- Mac show settings: **Find ads on this Mac only** is replaced by **Send this show for ad finding**. On sends the show's transcripts to the labelling provider; off sends nothing, keeps its ads in, and is remembered, so no later confirm sheet offers the show as sent. Settings > Ad finding no longer has **Label now** or shadow records.
- Weekly maintenance now expires inactive, uncited incomplete or unknown Xcode results after 14 quiet days without archiving them, retaining small deletion receipts.
- Removed 79 obsolete local Xcode result bundles and reconciled their evidence references after explicit owner approval.
- Retired the standalone manual ad-gold review page and its commands; ad-reference labeling now uses independent model review and adjudication without requiring owner confirmation.

### Changed
- Mac Settings remembers the last of four tabs. Providers now shows one compact row per provider. Check tests one provider, and Check all tests all seven. Checking a saved key sends a short test message.
- The native gate can record a private, per-leg shell trace with source locations for diagnosing hangs.
- Online ad finding remembers the model ID and thinking level separately for each provider in user defaults, restoring a provider's choices when switched back.
- Online ad finding uses the chosen provider and key slot at every request, so setting changes take effect immediately without relaunching the app.
- Mac Show settings opens from Feeds, a Larder row or Settings > Ads > All shows. Each show lists its defaults and custom choices together. Reset all preserves an existing refusal to send transcripts.
- Reports shows what you need to hear bulletins, where to set up headlines and weather alerts, and a short sample you can play. On the Mac, **Try again** checks the sound output immediately.
- **Prepare Again** on the Mac now tries the download of the original again when the podcast server answers with a server error (HTTP 500 to 599): up to three more times, waiting 2, 4 and 8 seconds. Before, one such answer ended the run with "Could not download the original, so nothing changed".
- Project docs rewritten in plain English with no token growth.
- README and INVARIANTS cite local evidence and the private Apple guide as paths, not dead links.
- A show that is not sent for online ad finding now keeps its ads and says why, instead of being cut on the Mac.
- The Mac makes fewer iCloud calls while playing: starting an episode is one write instead of four reads and a write, and the time-saved and ad-time totals go up at most once every 5 minutes.
- Each sync round on the Mac and the iPhone reads playback positions in one iCloud request again, however many episodes have been played. Positions of episodes not playing anywhere are refreshed in turn, about every minute with today's history, and episodes being played are read every round.
- The Mac sidebar now says "Library changes sent …" and the iPhone says "Mac last sent library changes …", instead of "Sent to devices" and "Mac last published". The time covers library changes only; playback positions sync every round.

### Added
- Mac Settings adds a Providers page for command-line tools and API keys, and the Ads page lets you choose the ad finding model, thinking level, and readiness.
- The Mac app has a provider settings model for online ad finding that manages provider choice, models, thinking levels, command-line tool checks and saved keys.
- Command-line tool readiness is checked without touching episode records. Providers need no acceptance step.
- Mac Settings > Devices shows each device’s last announcement and lets you name it on this Mac. Removing a device asks first. A newer announcement can link it again, with direct downloads still stopped.
- Online ad finding supports key-based requests to OpenRouter, OpenAI, and Anthropic, each with its own Keychain slot and wire format.
- Online ad finding can send requests through Claude Code or Codex command-line tools in a private, tool-less session.
- Online ad finding now supports choosing the provider, model, and thinking level, refusing unusable command-line tools without falling back, and recording provider details on each result.
- iPhone: the app now keeps its own record (`Library/Logs/playback-journal.log`, about the last 2 MB) of every play, pause and skip command it receives from the car, the lock screen, a headset, Siri or the Watch, every start and stop with the position and whether that position was the phone's own, another device's or zero, what auto-continue picked or passed over, and every Mark completed or Remove request from the tap to the Mac's answer. `scripts/pull-iphone-cloudkit-log.sh` copies it to the Mac and prints its last 40 lines, with the voice request log when the phone has one.
- iPhone: Settings > Diagnostics now lists the last 50 voice requests (time, which Siri path answered, what Siri asked for, and the result), with a copy button. Requests Wilted turned down are listed too.
- iPhone: Wilted now tells Siri which episodes you play, how many are downloaded and what your shows are called, so Siri has what Apple asks for to pick Wilted for a spoken play request that does not name the app. Development device builds only (the builds that carry the Siri entitlement). Not yet checked in a car.
- The iPhone Larder has a quiet note under the list that says what a swipe does, one line for each direction: "Swipe right: Mark completed or Remove from Larder" and "Swipe left: Play or Download". It lists only the actions the episodes shown have.
- The Mac has an Activity popover (click the sidebar's sync line) that shows what the Mac is doing in the background, including how many of the episodes it uploads ahead of time are already in iCloud.
- The iPhone Larder's Sort menu has Mac order: the list, CarPlay, Siri and the Watch follow the Mac Larder's order as last synced, and the next episode is picked by the Mac's rule. Play order stays the default; the other sorts stay display-only.
- The Mac uploads the next 10 prepared Larder entries that are not finished and not yet on a device to iCloud ahead of time, one at a time, so **Get audio** on the iPhone for those works with the Mac asleep or away; other entries still upload when asked.
- Removing an episode from the Mac Larder, or marking it completed, now shows a toast at the bottom of the window with **Undo** for 5 seconds, wherever the list is scrolled and on every destination. Edit > Undo (Command-Z) takes back the same thing, and a second removal can be undone as well, newest first. The toast waits while the pointer rests on it or VoiceOver is running, up to the 10 seconds the undo itself lasts. It replaces the **Undo completion** button in the Larder's filter bar and in Feeds, which was easy to miss.
- A podcast feed's settings on the Mac have a **This show has no ads** switch, off by default. Turned on, preparing that feed's episodes leaves the audio uncut. Episodes Wilted already cut are listed under the switch as **Restore N Cut Episodes**, which downloads each original again and puts back what was cut, keeping your place; the same episodes offer **Restore Full Episode** in their Larder menu.
- Adding a podcast feed on the Mac that looks paid or ad-free (by its title or a private-looking address) now asks, before the feed is saved, whether to exclude it from ad removal. Feeds added from the iPhone are not asked about; use the feed's **This show has no ads** switch.
- Mac Settings > Ad finding > **Label now** sends the transcripts still stored on this Mac, for episodes prepared earlier, to the online labeller trial, with progress and Stop. It changes no audio and downloads nothing.
- The online labeller trial can send its requests through the signed-in OpenCode command-line tool instead of a provider key (a hidden preference, off by default). Shadow records say which route produced them.
- A refused ad-labeller request now records the provider's status code and error type (never its message text) in the shadow record and attempt log, so an invalid key can be told from a blocked model.
- Online ad labeller, trial only: Mac Settings > **Ad finding** takes a provider key (kept in the Keychain and never shown again), a **Find ads with the online labeller** switch, and a one-time list of which shows' transcripts are sent. Private, subscriber and not-yet-confirmed shows stay on this Mac, and each feed has a **Find ads on this Mac only** switch. In this trial the labeller's proposed breaks are only saved beside the local engine's result for comparison (`Producer/Workers/labeller_shadow_report.py` prints the comparison); audio is cut exactly as before. Off by default, at most 60 requests a day.
- Weekly local storage maintenance compacts old development evidence, bounds idle build caches to a 4-GiB target, and retains the newest three automatic database backups plus all backups younger than 30 days. Original library media and ad feedback stay untouched.
- Ad removal uses private feed profiles to find recurring ad placements. New feeds learn automatically during preparation, with each proposed cut checked against the current episode.
- Download from your Mac over Wi-Fi: when the Mac is nearby, the iPhone fetches prepared audio straight from it over an encrypted local connection only your own devices can open, resumes a cut transfer, can finish in the background, and falls back to iCloud on any failure. The iPhone asks once at onboarding (on by default) and has a switch in Settings; the Mac has a **Direct downloads from this Mac** switch and can stop direct downloads for one iPhone.
- Settings on the Mac and the iPhone show a diagnostics line counting CloudKit operations per kind.
- The iPhone keeps its CloudKit operation counts in a small file (`Library/Logs/cloudkit-operations.log`, at most 1 MB plus one older file), because its system log holds only a few hours. `scripts/pull-iphone-cloudkit-log.sh` copies it over Wi-Fi and prints requests and iCloud limits per launch.
- A documented ad-feedback investigation and tuning procedure that preserves available evidence, distinguishes reported positions from verified ad boundaries, and keeps unresolved reports visible through regression checks and listening acceptance.
- Right-click a prepared episode in the Mac Larder and choose **Show in Finder** to select its prepared audio file, so it can be AirDropped or copied. If the file is gone, the Mac beeps.
- Mac Settings > Appearance > **Show counts in the sidebar** (off by default) numbers the episodes ready to play beside Larder and the episodes still to decide beside Feeds.
- Ad feedback while listening: the Mac Now Playing pane and the iPhone full player offer **Ad here** at the playhead, plus **Good cut** and **Not an ad** for 30 seconds after a cut. Each press is confirmed at once with Undo. iPhone presses reach the Mac through iCloud after an 8-second undo hold, and an older Mac holds them until it is updated. The Mac records where each press falls in the original episode, which cut it is about and which engine prepared it. Every press counts with its default label at once; Settings > Ad feedback lists them so you can change a label, remove a press or restore one, and `make ad-feedback-drafts` turns the counted presses into draft ad-corpus labels.
- Episodes an older ad engine prepared can be prepared again with the current one: right-click the Larder row and choose Prepare Again, or use File > Prepare Again With Current Engine for all of them after one confirmation. An episode that was cut is downloaded again as a temporary copy while the old cut stays playable, with the download shown on its row; if the download or the run fails, or is stopped, nothing changes. Your place in each episode is kept; if the publisher's file has changed or the old cut has no record of what was removed, the episode is left as it is and its row says why.
- Verify-once gate: `scripts/verify-once-gate.sh` runs each native gate leg through release receipts keyed on its input files, toolchain and simulator runtime, so `make validate`, the release local gate and other worktrees reuse a passing leg instead of rerunning it. `app/verify-release-ui` (and `make native-ui`) records the screen-seizing Mac UI leg separately. A failed local gate writes a diagnostic with the failing tests.
- `app/release-testflight` and `app/release-status` run in a tool-owned release checkout; `speech-stack` is linked into it.
- With ad removal on, preparation shortens pauses longer than half a second to half a second and removes silence at the very start and end. The longest pauses take priority on heavily cut episodes, where some shorter pauses may remain. Shortened pauses are not counted as removed ads, a saved position inside one resumes where the speech does, and episodes prepared earlier are left as they are. If the pauses cannot be measured, the episode is still prepared with them left in.
- A podcast feed's settings on the Mac have a **Remove the show's own promotion** switch, off by default. Turned on, preparing that feed's episodes also cuts the show's sponsor roll call, ad-free or Patreon pitches, events and webinars, which are otherwise kept as part of the show; an episode already queued keeps the choice it was queued with.
- `make native-mac-unit TEST=<Class[/testMethod],...> ITERATIONS=<n>` and `make native-ios-unit` run one Mac or iOS unit test class or method up to 100 times through the native gate (`WILTED_MAC_UNIT_SELECTORS`/`WILTED_MAC_UNIT_ITERATIONS` and the `WILTED_IOS_UNIT_*` pair); malformed values fail before any leg starts, a selected Mac run's test-count floor drops to 1, and the run reports as filtered, so it never mints a receipt.
- The Mac app keeps its own warnings, errors and faults in `~/Library/Application Support/Wilted/logs/wilted.log` (at most 1 MiB, with three older files), so a problem can still be read after the system log has dropped it. Only values the app already logs as public (such as episode IDs, feed hosts and error descriptions) are written; everything else appears as `<private>`.
- Every podcast preparation run records which Wilted build (version, build number and source commit), which ad engine version and which ad-removal code revision processed it, and the Mac episode info popover shows it (with the build and reason when the newest attempt failed), so a missed ad or an error can be checked against the fix that addressed it. `make install` stamps the app with the commit it was built from and refuses a build that does not carry it.
- The iPhone Larder shows read-only Mac preparation reports before audio is available, with stage-local progress and separate associated-copy status; media filters and playback admission retain their existing meaning.
- The Mac publishes current preparation progress for kept episodes through the existing debounced library sync, with exact retry identity, curated stage/count text and automatic success/withdrawal clearing. Older attempts cannot replace current status or invalidate a newer Ready revision.
- Library entries carry an optional, versioned, display-only preparation status (attempt ID, state, stage, detail, fraction, update time, optional revision) bounded to 128/64/240 UTF-8 bytes; a missing, unsupported or malformed value is ignored so the entry remains fully usable, and the field never changes media admission, playback or phone authority.
- A Larder row's context menu offers Review Possible Duplicate for podcast copies: an exact same-show pair is shown with read-only evidence (raw episode IDs and publisher GUIDs, original-download and prepared-revision proof, progress, decisions, queue slots and ambiguity hints), nothing changes until you compare the pair, confirm it, and review the prepared consequences before Apply. Changing the pair or representative voids the old comparison and confirmation. Stale previews are refused, and reversal is equally explicit, naming each member that loses inherited Keep or suppression before later feed automation can retire it and delete unprotected media.
- The feed settings popover explains inline when Auto prepare On is suppressed by global Processing Manual while Prepare everything downloaded is Off.
- Reports (off by default): spoken news headlines and National Weather Service alerts interrupt playback at the next pause in speech, then resume where you were, on the Mac and the iPhone; each device uses its own approximate location, never your IP address. The Mac can build a morning report with the forecast and headlines, and Settings shows its status with Build now.
- Article feeds: follow a feed without audio, refresh it for new posts, and add the ones you want from the Feeds inbox; a News switch in the feed popover marks news feeds.
- Audiobooks and books on the Mac: Import book in the Add sheet (or drop files) imports audio files or a folder as one audiobook with chapters, and turns EPUB or PDF text into a spoken book; progress shows with Cancel, and refused files say why. Importing the same files again finds the same book.
- Chapters: book rows show their chapter, and the Mac player and iPhone player step between chapters.
- Playlists on the Mac: a Playlists section in the sidebar holds manual playlists (Add to Playlist from a Larder row, reorder, remove) and automatic playlists built from rules. Playing a playlist never changes the Larder order.
- iPhone Add (Larder toolbar): search Apple Podcasts or paste a link, and the phone asks your Mac to subscribe or add the article, showing "Sent to your Mac" until the Mac answers; an older Mac shows "Update Wilted on your Mac to add from iPhone" and nothing is sent.
- One Add sheet on the Mac (toolbar Add or ⌘N) replaces the Feeds Subscribe popover and the Larder article field: paste a podcast or article link, or search Apple Podcasts by name, and shows you already follow are marked.
- The Mac answers subscribe and add-article requests sent from a phone, and rejects requests it cannot read instead of silently dropping them.
- An Apple Watch remote for the iPhone (Development builds): Now Playing with play, pause, skip, speed and sleep, and Up Next; it always shows the phone's last update and its age, and disables its controls with a note while the phone is out of reach.
- Per-feed automation on the Mac: each feed in Feeds has a settings popover for Auto keep, Auto download, Auto prepare (On, Off or Use global) and a Kept limit, with resolved values shown inline beside Use global. Settings holds the global defaults (Auto keep Off, download Off, prepare Off, no limit), so nothing changes until you turn something on.
- A full feed makes new episodes wait for space instead of removing anything: an existing, playing or part-heard episode is never removed to make room, and finishing, completing or removing a kept episode lets the oldest waiting one in.
- Per-feed match rules: ordered patterns on title or notes that Keep or Skip new episodes, with inline errors, a preview of every episode's verdict, and "Apply to existing", which changes only undecided and automatically decided episodes, never your own choices or anything you have started, and can be undone.
- Your own Keep, Skip and Restore, on the Mac or the iPhone, are recorded as yours, and automation never reverses them.
- Mac automatic-playlist rule editor: stable numbered rules combine with case-insensitive AND, OR and NOT and parentheses (for example `(1 OR 2 OR 3 OR 4 OR 5) AND 6 AND 7` over feed, Unplayed and Ready leaves), preview the matching count and titles live, and explain an invalid formula inline.
- The Mac sidebar can be collapsed to its icon rail and expanded again from a toolbar button or Control-Command-S, and the choice is remembered; a collapsed sidebar gives its room to the side player.
- The Mac reopens where you left it: the Feeds selection and Off the list disclosure, each page's scroll position, the Larder filter and search, and unsent drafts are restored at launch. View > Clear Saved View resets them.
- Share in the Mac players and the iPhone episode detail shares the episode's own web page when the feed gives one; otherwise it shares the title and show and says "No episode page", never the feed address.
- The iPhone Larder has a Sort menu (Play order, Newest, Oldest, Shortest, Title) and a Group menu (None, Feed). They only change how the list is shown and are remembered on the phone; while a sort other than Play order is active the list says playback and Next still follow the play order, which is unchanged for auto-continue, CarPlay and Siri.
- The Mac records lifetime listening totals in its library: minutes played, audio downloaded, and minutes manually skipped (forward seeks and Next), alongside the existing four totals.
- Mac Settings shows seven lifetime totals (the existing four plus minutes played, GB downloaded and minutes manually skipped) with the date tracking started. While the totals load or rebuild after the upgrade, Settings says so; if they cannot be read, Settings offers a retry and the Larder still opens normally.
- Mac Settings shows library sync status: changes waiting to send, when this Mac last sent and read changes, errors, rate limits and account problems, with one Sync now button and an account review step. It describes this Mac's own sends; whether the phone has fetched them is shown on the phone.
- The Now Playing position bar is a real scrubber, on the full player and the mini player's line: drag or tap to pick a time, the chosen time shows live, playback moves once on release, and VoiceOver adjusts it by the skip lengths.
- Mark completed and Remove from Larder on Now Playing and the episode detail, each asking first; the Larder rows now use swipes (not downloaded: right removes, left downloads; downloaded: right marks the episode completed, started or not, left plays), a full swipe only opens the question, and VoiceOver gets each action by name. The inline completion tick is gone.
- The iPhone shows only what the Mac reports ready (Larder, CarPlay, Siri, play order); an episode the Mac says it has no ready audio for leaves the list at once and returns when the Mac offers it.
- A soft wash of the playing episode's artwork across the top of Now Playing, from the local cache only, with text contrast pinned in a test.
- Transcripts show who is speaking when the Mac's transcript names speakers (the speaker is optional on the wire, so an older Mac or phone is unaffected).
- Hosted headless UI tests for the Larder list, episode detail, Settings, transcript and Now Playing (touch-target sizes, VoiceOver actions, swipe states and their confirmations).
- W-INV-016: the Mac, iPhone, CarPlay and Siri surfaces keep one Wilted look, design and behavior (shared symbols, watermark, palette, episode rows and play order); platform differences are limited to the Mac's rich sorting and two-pane layout, the iPhone's simplicity, CarPlay's templates and Siri being voice-only.
- A Siri Intents extension (`WiltediOSIntents`, `com.zerodelta.wilted.ios.intents`) confirms spoken "play ..." requests ("Hey Siri", the car's Siri button) and hands them to the app, which plays the downloaded episode. Release ships without it until Siri does.
- CarPlay now opens on a tab bar: Downloaded (the episode list) and Shows (one row per show with downloaded episodes, its artwork and "N downloaded"; a tap opens that show's episodes). Episode rows show the time left (or the full length marked New), a listened-progress bar, the playing flag and artwork, from local data only.
- One play order for CarPlay (both tabs and each show's list, the Shows tab), Siri's lists and auto-continue: episodes you are partway through first (newest play first, counting positions synced from the Mac and other devices), then not-started ones, oldest published first (ties keep the Larder order), then completed ones last, most recently completed first and marked "Played". An episode played to its end counts as completed before the Mac marks it. The phone's Larder list now uses the same order, so the phone, CarPlay, Siri and auto-continue always agree: the phone's drag-to-reorder handles are gone and its Sort menu only changes how the list is shown (filter and search stay; the Mac keeps its own custom order and sort, and nothing in the shared Larder data changes). One shared rule, `InProgressOrdering` in WiltedLibrary.
- Auto-play next episode (Settings > Playback, on by default): when an episode finishes on the phone, the next one in the play order that is not completed starts from its saved position at the speed you were using, using audio already on the phone only; playback stops when none remain. A pause, a stop or a stale finish never advances.
- Episode artwork on the iPhone's Now Playing and in the CarPlay list, from a local artwork cache that is filled while the app is online and read from disk only (never fetched in the car or with the phone locked).
- Added Siri voice control of the iPhone player through App Intents (no entitlement or extension needed): play the next downloaded episode of a show, play a named episode, play the latest episode (of a show or overall) (spoken variants such as "tech crunch daily" match the feed title), pause, resume, skip forward or back, restart this episode, mark this episode completed (asks first, like the Larder button), what's playing, and list the episodes downloaded on the phone. Commands act only on audio already on the phone and never start a download; a spoken play never pauses an episode something else just started, and mark completed says "queued" rather than "marked completed" when the request could not be sent to the Mac yet; replies are one short sentence. Hosted tests run each intent against the real runtime, an on-disk library and the real audio engine, and check the exported App Intents metadata. The logic is framework-free in `WiltedLibrary` (`VoiceShowMatcher`, `VoiceCommandPlanner`) with unit tests; see `docs/siri-voice-commands.md`.
- Made the phone Larder populate on a real phone: the Mac now publishes an `available` media offer (revision, size, type, duration; no audio uploaded) for every prepared queued episode, and Get audio on the phone triggers the upload that flips it to `ready`. Once every requesting device has cached the audio the offer returns to `available` instead of vanishing, and offers for episodes that leave the Larder are withdrawn. An offer state an older reader does not know decodes as not ready.
- Added a `removeFromLarder` intent: the phone's Larder rows offer Remove from Larder (queue removal only, nothing deleted) instead of Skip, and the Mac applies it through the Larder row's own method with the usual once-only ledger, outcome and expiry.
- Published a compact transcript (timed cues, or plain text when the Mac has no timing, capped at 512 KB with truncation flagged) for a revision when the Mac answers that entry's media request, and withdrew it with the audio; it lives in the media zone as a named asset record, so no library fetch stages it and older readers never see it.
- Added the tracked transcript on the phone: after audio is verified the phone fetches the Mac's transcript for that revision (best effort; a missing or failed fetch never affects the audio) and caches it beside the audio, removed with it including Remove all in Settings, retried once per session when the detail opens. The episode detail and the full player (inline under its controls, no button) show a follow-along cue list (current cue bold with a leading marker, auto-scroll that pauses while you drag, tap a cue to seek the playing episode) or prose when the transcript has no timing.
- Published the Mac's lifetime statistics to the library as one named record the phone reads without a zone scan; the Mac republishes it on change through the existing publisher debounce.
- Made play position sync both ways: the Mac now adopts the phone's NowPlaying and Progress records as its own stored position (on sync start and every device-records poll) when the record is for the revision the Mac offers, is newer than the Mac's stored position and not below the entry's highest epoch, and the episode is neither finished nor playing, so an episode listened to on the phone starts at the phone's position when played on the Mac. A loaded, paused episode is moved without starting playback; a playing episode is never touched. A phone position that could not be published (offline, a failed write, a listen with no takeover) is now republished on the next sync instead of being lost. An idle checkpoint of an unchanged paused position keeps its original time, so backgrounding the Mac cannot make an old position look newer than the phone's.
- Added `LibraryRuntime.shared`, one process-wide library model, player and settings store that start without the iPhone window scene; the phone Larder now uses it, so CarPlay and Siri will share the same model, transport and audio session.
- Made the audio cache, transcripts and library snapshot explicitly readable while the phone is locked (`completeUntilFirstUserAuthentication`, the class CarPlay needs), (audio downloaded by earlier builds is repaired on the first listing), with a source audit that fails on any stronger class, `WhenUnlocked` keychain item or default-data-protection entitlement.
- Added the CarPlay audio entitlement (`com.apple.developer.carplay-audio`) to the iOS Development entitlements only and switched the Development configuration to manual signing with the "Wilted iOS Development" profile; the Production entitlements get the key when CarPlay is ready for every user.
- Added the framework-free car episode list model: only episodes already on the phone, in the Larder's order, capped to the car's list limit, with plain empty and loading statements that never ask the driver to use the phone.
- Made a launch with no signal list and play what is already downloaded: `LibraryRuntime.prepare()` loads the persisted library and the on-phone audio without any network call (`start()` adds the sync), so CarPlay and Siri do not wait on iCloud.
- Added the CarPlay audio scene: a `CPTemplateApplicationScene` (declared in the Info.plist scene manifest) with one list of the episodes on the phone and the system Now Playing template with a playback-rate button, driving the same shared player; it needs no iPhone window scene and never activates the audio session itself. Headless conformance tests (templates, depth, audio session, handlers, entitlement) plus `tests/test-carplay-config.sh`, and W-INV-015.
- Made offline resume work: the phone now keeps its own last position per episode on disk (readable while locked), so playing a downloaded episode with no signal resumes where the phone left off instead of at 0; a newer Mac position still wins by the handoff epoch rules. Seam tests cover one prepare across scenes, no audio session before play, and playback surviving the phone scene going to the background.
- Raised the iOS deployment target from 17.0 to 26.0 (app, tests, WiltedKit, Listener and CloudSync packages at `.iOS(.v26)`, swift-tools-version 6.2) and dropped the iOS 17 confirmation fallback in the Siri mark-completed intent; macOS targets are unchanged.
- Added in-app `INPlayMediaIntent` handling for spoken play requests: requests map onto the existing voice planner and play only downloaded episodes through the shared runtime. The Siri capability is in the App ID and the "Wilted iOS Development" profile, `com.apple.developer.siri` is in the Development entitlements (not Production), `NSSiriUsageDescription` is declared, and the phone asks for SiriKit authorization once. Whether the system routes the cell's request to the app (not an Intents extension) still needs a check in a car.
- Added two Siri commands (9 of 10 App Shortcut slots; one slot is free): "How much is left in Wilted" (time left on the loaded episode at the current speed, honest when nothing is loaded or the length is unknown), "Set speed to <0.75 to 2> in Wilted" (the player's six speeds; it sets the app's speed setting too, so it persists). The sleep timer (pause after 5 to 90 minutes or at the end of the episode, off cancels) is an intent for the Shortcuts app only, with no Siri phrase: on a device Siri handed every "sleep timer" request to the Clock app, which cannot end an episode. Added phrase synonyms to the existing shortcuts; none can collide with Siri's own pause and resume.
- Indexed downloaded episodes and their shows in Spotlight as App Intents indexed entities, kept in step with downloads and removals, and donated the play and mark-completed intents the person uses in the app so Siri can learn them (using only APIs available since iOS 18).
- Episodes now keep their own web page address from the feed's item link: it is read when a feed loads, stored in the library (store schema V15, migrated with the usual backup), and published in the library sync so the phone can offer it. Relative, non-web, credentialed or self-referential links are ignored.

### Changed
- Charter: on a show routed to the online labeller, one validated whole-episode labelling reply now permits cutting the sponsor and network-promo breaks it labels must-cut, with no audio review (new invariant W-INV-042, "Labelled ad removal"). The ad-recovery invariant W-INV-013 now covers the local engine only. A show marked ad-free, or an episode admitted with ad removal off, sends nothing and is never cut.
- Reduced Mac background work with narrow sync reads, reusable timestamp formatters and unchanged publication/media projections. Player surfaces share a clock that stops while paused; log reads use a recent overlap and unchanged media accounting avoids repeated durable writes.
- Prep limits history decoding to selected display runs and combines overlapping refreshes; startup recovery keeps the full history. Current preparation status and work-ticket queries avoid unrelated records while preserving generation checks.
- iCloud audio requests survive a relaunch on both devices and wait through an iCloud throttle with a time shown instead of failing; Cancel is always available. The apps honour iCloud's retry wait, read offers only when they change, round every 5 minutes on an idle iPhone, and re-announce linked iPhones weekly, cutting steady CloudKit load.
- Cloud sync stops requesting playback positions for every device and offered episode combination. Active playback and known positions keep their normal cadence; a previously unseen inactive position may take up to 20 minutes to be discovered on a Mac with known peers.
- Mac Settings > Ad feedback labels a press in the player's words, Ad, Not an ad or Either is fine, instead of Must cut and Must keep.
- Ad recovery shares one programme-evidence contract across boundary review, tail and credits trimming, late-start recovery, and the final conflict check, preserving the existing cut and original-audio fallback rules.
- Episodes are transcribed with parakeet-tdt-0.6b-v3 instead of parakeet-tdt-1.1b, for both ad detection and the displayed transcript. Transcripts now have punctuation and capitals, and ad cuts land closer to the sponsor's words: over five test episodes, programme cut by mistake fell from about 7.5 minutes to about 2. New preparations record engine v13; episodes already prepared keep their cuts.
- A started episode on the Mac Larder shows a small progress bar and the time left beside its date, wherever it was last played; before, the only sign was the Mark completed button.
- `make validate` no longer stops at the first failing step: every check, meta-test, Phase 0 and the native gate run to the end, and the run then fails once with `validate.failed count=<n> steps=<names>`.
- Mac launch still resumes downloads already scheduled for preparation recovery, even when no fingerprint comparison is needed.
- Commercial ad reviews fit their complete transcript cues to the local model before inference and reuse the exact counted request. Surrounding context can shrink, while a proposed ad and required programme boundaries stay intact; a review that still cannot fit keeps the original audio. New preparations record engine v10, and existing prepared copies remain unchanged.
- Preparation journals keep bounded reasons, original timings and exact cue numbers for unresolved ad reviews, without storing model replies.
- The Mac skips launch-time preparation fingerprints when no saved invalidation rule or explicit override needs one. Feed settings start loading before the Feeds page opens and become usable one complete feed at a time.
- Durable intent and media bookkeeping keeps a successfully replaced file authoritative if the final folder sync fails, records the warning and retries that sync without rewriting the landed outcome.
- Cutting an episode into many pieces is much faster: the cut now reads the original audio once instead of once per kept piece (450 pieces of a 30-minute episode took 7.5 s instead of over 9 minutes), and the audio it produces is unchanged.
- The iPhone no longer makes you wait for background work: the Larder lists your saved episodes at once on launch (Download and Play appear a moment later, once the phone has checked the audio it holds), an Add shows "Not sent yet" right away while it asks your Mac, and Remove from phone clears the row at once, showing the usual error if the delete fails.
- On the Mac, the playback slider follows your drag at once, and Play right after Pause starts straight away. Saving the position now happens in the background, in order, and is still finished before the app quits.
- iPhone: resuming, seeking, starting a downloaded episode, the next episode after one ends, and Continue from Mac no longer re-read the whole audio file first when the app already checked that file since it opened. A file that changed in any way is still checked again before it plays, and one that fails the check never plays.
- Wording now fits whichever device you use: the iPad app says "this iPad" (Settings, the playing line, the Add update message), the Mac says "your devices" where it means every linked iPhone or iPad, downloaded audio is labelled "Downloaded" instead of "On phone", and Siri says an episode "isn't downloaded". CarPlay and the Apple Watch still say iPhone.
- iPhone Larder rows now show the Mac's three info lines: the title on one line, "Feed - duration" (the feed gives way first and the duration is never cut), and the publication date on its own line, which VoiceOver reads after the feed and duration.
- Mac playlists: the Manual or Smart under a playlist's name is now a coloured tag (Smart in green, Manual in grey) so it no longer reads as part of the name, and the icons are Wilted's own basket (manual) and colander (smart). The playlist page shows the same tag, and New Playlist offers New Smart Playlist.
- The Mac pauses when its speakers or headphones go away (unplugged, disconnected, or the output device vanishes), saves the position and stays paused, as the iPhone does. Switching to another output that is still connected keeps playing.
- Preparation journals keep one row per heartbeat stage instead of one per tick, and a worker-unavailable or malformed-response error keeps its one-line detail.
- Removing an article writes its deleted flag and drops its playlist entry in one save; it no longer queues a sync tombstone, and removing an already removed article changes nothing.
- Mac episode listings now share Larder sorting and factual episode details across Feeds, playlists, History, and rule previews; playlists show Manual/Smart indicators, and Play uses the displayed ready-item order.
- Startup and existing player/review waits use the approved larder shelf serpentine at native 20/64-point sizes, with a 1.6-second indeterminate trace and a settled Reduce Motion frame. Startup recovery retains its actual counts in text. Feeds Refresh gains the approved circular arrow while active refresh keeps native progress and Cancel.
- Untrusted XML from followed feeds, articles, and dropped EPUBs now passes one linear bounded classifier before any parser exists, replacing the duplicate byte and regex scanners. Comments end at the first `-->` and processing instructions at the first `?>`, regardless of quotes; quotes hide `>` and `[` only inside tags and DOCTYPE literals; and a document's BOM or byte signature must agree with its XML declaration. UTF-8, UTF-16, UTF-32, ISO-8859-1, and windows-1252 are read; other, ambiguous, truncated, or contradictory encodings (including the UTF-7 shifted declaration the old scanners missed) are refused with a typed reason before parsing, and the original bytes still reach `XMLParser` unchanged. Podcast feeds refuse every DOCTYPE; article feeds and EPUB XML keep accepting a bare public/system DOCTYPE; entity declarations and internal subsets stay refused everywhere; both no-resolution controls are set and existing consumer-specific resolver behavior is retained; the canary checks do not trace resource I/O.
- Preparation progress now updates the journal row by exact event ID; library publication on download-byte updates skips full transcript and preparation-history reads.
- An unresolved ad review retains the proven original playable audio with a durable warning and truthful request, failure, and unresolved-segment counts; genuine audio, render, and proof errors remain fatal.
- Mac audio commands no longer wait for older transcript or preparation-cut presentation; stale reads cannot replace the loaded selection, and Pause stays immediate (timings only dispatch-to-audio-call, never audible proof).
- Podcast Remove and Mark completed share a reversible finish that retains downloaded audio and measured progress. Undo restores prior queue placement and decision provenance without playing for 10 seconds, holding the freed automatic slot until the window is durably sealed. Restart recovers waiting admissions, and a later explicit Restore may exceed the kept limit without evicting another episode; automatic Keep waits until capacity returns. Phone Restore reuses verified retained audio offline.
- V20 reversible confirmed same-feed association keeps all raw identities, media, checkpoints, and queue slots, folds display, and expands logical actions and capacity; original phone timestamps and newest choice guards are preserved, preferring exact-source handoff first and alternate only with matching prepared hash, bytes, media type, revisions, and duration within 0.05 seconds, without destructive merge or live association application.
- Mac Status view places active work after actionable rows and displays live observed status in active metadata space (up to two lines for stage detail); it removes the redundant empty-state article reminder while keeping toolbar Add and File New actions intact.
- Feed names can be edited inline: Return saves, Escape cancels, and an empty name restores the publisher title. Refresh preserves a saved name; Unsubscribe retains its confirmation.
- Larder counts belong to the lifecycle filters and global Download/Prepare actions; groups retain Play first and Remove without repeating download/preparation controls.
- Natural podcast completion chooses the first displayed eligible Ready row, including earlier unfinished episodes. Playlist and audiobook completion keep their own rules.
- Alphabetical sorting on Mac and iPhone ignores a leading “The” case-insensitively without changing displayed titles.
- Share keeps its normal control when a page address is unavailable and sends `title - show` as text instead.
- Subscribing on the Mac no longer asks how many episodes to list; new feeds use the Episodes listed default in Settings.
- A pasted feed with no audio episodes is offered as an article feed to follow instead of being refused; a feed with neither audio nor posts says "This feed has no audio and no posts to follow."
- The Mac Larder is one list grouped Ready, Active work, Downloaded, then Not downloaded, with articles and books in the same list and a kind filter (All, Podcasts, Articles, Audiobooks); the iPhone Larder has the same kind filter.
- Mac startup and work recovery show counted progress for each step instead of a single waiting message.
- The Mac Now Playing pane's episode title is smaller, and the narrow sidebar rail shows the Ready audio time under a play icon.
- iPhone Larder: rows grouped by feed no longer repeat the feed name, Sort and Group are titled sections ("None" is now "No Grouping"), Sort and Filter show a filled icon while active, and episode detail puts Share below Play and Download.
- iPhone Settings: the device ID moves into a Diagnostics disclosure, sync detail appears inline only when sync has an error, and the listening totals are titled "This iPhone".
- Records equal audio: finishing an episode, or skipping it from Feeds, or retiring it, now deletes its downloaded audio, and unsubscribing deletes the feed's audio, once the change is saved (a file another episode still uses stays); a manual Mark completed is the exception, keeping its audio, transcript and revisions so Undo restores it. A restored episode comes back as not downloaded; Feeds keeps the history so it can be downloaded again. The unsubscribe confirmation says so.
- Re-downloading an episode deletes the copy it replaces, and the Mac startup has a "Reclaiming storage" step that deletes audio no record names and clears records whose audio is missing.
- Mac playlist create, rename, delete, add, remove, reorder and rules edits appear immediately while their write runs and roll back only the playlist that failed; Add to Playlist, the playlist's title actions and a labelled Share options panel stay visible.
- Per-feed match rules match case-insensitively, and their preview names the rule that decided each episode.
- The Mac UI receipt check moved from the pre-push hook to `make install`: a push now runs `make validate` only, while `make install` refuses unless a green `make native-ui` receipt covers the Mac UI surface of the tree being installed (`WILTED_SKIP_UI_RECEIPT=1` installs anyway with a warning naming the receipt it ignores). `WILTED_GATE_LEGS=<legs>` reruns single legs of the native gate; such a filtered run is reported as `filtered=<n>` and can never record a receipt.
- First launch with schema V20 upgrades older Mac libraries for confirmed same-feed episode associations. Migration checkpoints the source, retains a verified backup, rehearses migration on a disposable copy, and verifies row counts before opening. If migration or verification fails, it restores the untouched retained backup; backups are never deleted automatically. A store newer than the running build is refused untouched.
- Removing an episode or unsubscribing on the Mac now asks first. Unsubscribe "Removes this subscription, its episodes, their saved positions and their downloaded audio."
- `make install` now builds the Development configuration with live iCloud, and the library publisher is the default sync engine (`WILTED_LIBRARY_SYNC=0` keeps the legacy path, `=1` forces the publisher).
- Library sync is bound to the iCloud account it started with. Signing out, switching accounts, or an account that cannot be confirmed stops sending and asks for review; pending changes stay with their original account until review resumes them.
- iPhone Settings reports "Fetched" with the time of this phone's last successful library read, instead of claiming "Up to date".
- The Mac player stays in the same position across Larder, Feeds and Settings at a given window width, and preserves its selected section across navigation and resizing. Feed setup now shows 5, 10 or Custom episodes to list, with a numeric field only for Custom.
- Mac Larder episode titles open the same linked, scrollable show notes as Feeds, without changing playback or the queue. Larder sorting now offers Length, Age, Alphabetical and Custom, with a saved ascending/descending direction for ordered modes and unknown lengths or publication dates last.
- The Mac Feeds page has one heading and one place for its operation message and Undo. It lists active operations first, then New episodes, Subscriptions and Off the list. Skip uses an outlined style beside the filled Keep, and a relative "Last refreshed" time shows on Feeds and, after a refresh, on the Larder.
- Larder episode rows on Mac and iOS show the feed title and total source duration ("Feed - duration") under the title, with the publication date on its own line below; the iPhone keeps New or remaining-time status on a separate line, with completion and lifecycle feedback distinct.
- Each device now has one 30 s sync tick and everything periodic batches into it. The Mac's round is one batched read (intents and the phone's playback records in a single request) followed by its own writes; the phone's round runs only while the app is in front or playing and reads the playback records and the Mac's offers in one request, the library state every 10th round, and the Mac's answer to a pending decision in the same read. The 5 s decision poll, the 2 s offer poll, the separate handoff observe loop, the confirming fetch after a takeover, the Mac's per-change retry timers and the statistics write on every listening-clock change are gone. A user action still sends its one write at once; confirmation waits for the next round. A rate limit now holds the whole tick for the server's Retry-After, and the Mac no longer refetches its own intent index record while it is known to be missing. Idle, the Mac made about 17 CloudKit requests a minute (measured over 40 minutes); modeled by tests it now makes about 2 to 2.5 and the phone about 2.3, still a little over the 1 to 2 a minute goal, since one read per 30 s round is already 2 a minute (to be measured on the installed builds); see `docs/2026-10-01-sync-cadence.md`.
- Pull to refresh (Larder and Settings) runs a full round at once and restarts the 30 s timer; while iCloud is rate limiting it sends nothing and the retry banner shows, and pulls made during a round share it.
- The Mac Larder count line reads "Ready: N episodes", the one term the iPhone uses, instead of "Waiting for you"; it counts the Ready group, the same figure as the sidebar's Ready row, not every episode in the Larder.
- One shared playback speed list (`PlaybackSpeeds` in WiltedKit): 0.5 to 2.0 in 0.25 steps, used by the Mac speed menus and media keys, the iPhone default-speed setting, Now Playing, CarPlay and the Siri speed intent. The Mac gains 1.75 and the iPhone and Siri gain 0.5; a stored value off the step shows on the nearest one.
- The Siri "play latest" shortcut is now "Play something in Wilted" (also "Play an episode of <show> in Wilted", "Play the first episode of <show> in Wilted", "Play my top Wilted episode"): it plays the first downloaded episode in the app's play order (partway through first, then not-started oldest first), like the phone list and auto-continue, not the newest published. The car's spoken "newest" request still plays the newest published.
- Removed the "Skip forward in Wilted" and "Skip back in Wilted" Siri phrases: plain "skip" and the car's skip buttons already do it. The skip intents stay in the Shortcuts app.
- Rebuilt the iPhone Larder as one list of episodes the Mac has prepared (a ready or available media offer, or audio already on the phone), with an All / Downloaded / Available filter, search over title, show and notes, artwork thumbnails, publication dates, and Play that resumes from the Mac's last position. New and Removed sections and the Keep action are gone from the phone; a just-completed episode can be brought back with Restore completion. The rows now use Wilted type and a faint lettuce watermark, with SF Symbol controls: download or delete the local copy (delete asks first), play or pause, and Mark completed (asks first, and completes the episode on the Mac too). Swiping a row that is not downloaded offers Remove from Larder, which also asks first.

### Removed
- `scripts/native-ui-receipt.py`, `scripts/mac-ui-surface.paths` and `.logs/native-ui-receipt.json`: the verify-once ui receipt replaces them. `make install` now needs a fresh receipt for the whole source, not only the former Mac UI surface paths.
- The Apple Podcasts library importer (`wilted-podcast-import`). Importing from other podcast apps is a possible future feature.
- The unused iPhone platform-contract reducers, the CloudKit transport spike app, and the old credential-free probes (speech IPC, signed speech runtime, article extraction, persistence and audio contract) with their gate legs. The article extraction fixtures moved to `Producer/Tests/Fixtures/ArticleExtraction`.
- The unused nominated-pod share bound in ad detection and the ad corpus bracketing measurement that only existed to calibrate it.
- The legacy article sync engine in every project: the Mac `WiltedMacSyncLifecycle` and its publication queue, the `WiltedSync` and `WiltedSyncTesting` packages, the Producer's outbound sync queue (tombstones, playback sidecars, sync status, snapshots), CloudSync's article record transport and mapper, and the frozen record contract in `contracts/cloudkit` with its gate leg. Library sync is the only sync path; `WILTED_LIBRARY_SYNC=0` turns it off. The audio publication budget moved to `contracts/audio/publication-budget.json`. Library schema V21 deletes the leftover legacy sync rows (tombstones and repository state) and the unused sync columns on first launch, after the usual verified backup.
- Four transcript-cleanup worker modules that only tests imported, and the hand-copied preparation source-hash pins.
- The Batch 1 HTML prototype and its Playwright test leg are gone; UX is now reviewed in the native app.
- The preparation runtime no longer resolves private feeds through Bitwarden Secrets Manager references (`bws:` feed URLs and their opaque episode identities); nothing had used them since the Python app was retired, and they could not work in a distributed app. The `feedparser` dependency went with them.
- The episode-page prose extraction tier from episode preparation (90b07cc).
- The Runtime nightly, scheduler and weather launchd jobs, their wrapper scripts, and the `install-launchd` and `uninstall-launchd` targets (5c38890).
- The legacy Python app: its CLI, TUI, station runtime, scheduler, database, launcher and policy scripts (6d87838).
- The legacy iOS listener model and the `Listener` package; the shared playback engine now lives in the `Playback` package (`WiltedPlayback`).
- Unused Python runtime code and dependencies (`sounddevice`, `peewee`, `rich`, `playwright`, `textual`).

### Fixed
- On the Mac, headlines already heard stay skipped for 24 hours across relaunches and changes to interruption settings. Reworded copies from other feeds are skipped too. Major updates can still play.
- Mac bulletin speech follows episode playback volume with extra attenuation for the spoken voice.
- Mac bulletins automatically retry sound output monitoring after a failure. Audio held during route loss stays paused.
- An episode paused on the Mac could start from the beginning on the iPhone. An iPhone app opened afresh while the Mac was idle did not know the Mac existed until the Mac next published something, so its sync read nothing from the Mac and replaced the positions it had saved with that nothing. The iPhone now tells its sync about the Mac and the episodes it holds positions for, and starting an episode reads that episode's position from iCloud first (for up to 2 seconds, then it starts on what the phone already has).
- Pressing play on the iPhone for an episode it had paused, after the Mac played that episode further, resumed at the iPhone's old pause and handed that older place back to the Mac. When its pause is more than 30 seconds old, the iPhone now checks iCloud first (waiting 1 second at most) and resumes where the Mac stopped. A quick pause and play, a skip made on the iPhone after the Mac stopped, and a resume with no signal all stay where the iPhone was.
- An episode on the iPhone could resume minutes behind where it was paused. After iOS suspended the paused app (a short stop with the car off), the audio player came back at the last skip instead of the pause. The iPhone player now keeps its own position while paused and writes it back on every resume, so a pause, a repeated pause, a lost audio route, a skip while paused and a switch to another episode all work from where you paused.
- The iPhone could play on without publishing its position, so the Mac showed an old one. A pause for the episode that just finished, arriving late, marked the next episode paused. An iPhone that is playing with nothing to publish now takes playback over again at the next sync. And a sync that read iCloud before a pause no longer puts that older position back over the pause.
- An episode finished on the iPhone (Mark completed, Remove from Larder, or played to its end) could start again by itself: after another episode ended, from the car's play button, or from Siri's "play something". The Larder shows the Mac's library, and until that library showed the finish the iPhone listed the episode as downloaded again 90 seconds after an unanswered request, 90 seconds after the Mac's answer, or right after the app was relaunched. The iPhone now keeps its own record of episodes finished on it. Auto-continue and the car's play button skip them, and Siri's "play something" picks one only when nothing else is downloaded. Playing it yourself, Restore, Stop waiting, or the Mac declining the request makes it an ordinary episode again.
- "Mark this episode completed", said to Siri, could record nothing, and the episode came back later. Siri first asked "Mark <title> completed?", which spoken aloud sounds like the answer, and a question left unanswered (in the car) dropped the request without a trace. Siri now marks the episode at once and says "Marked <title> completed." Restore undoes a mark made by mistake. The Mark completed buttons in the iPhone app still ask first.
- An episode that had played to its end and was still the loaded one started again from the beginning when the car, lock screen or headset sent Play (a car sends it by itself when it connects). Play now starts the next unfinished episode on the iPhone, or nothing when none is left. The Play button in the iPhone app still plays the finished episode again.
- Ahead-of-time uploads to iCloud resume after the iCloud account is confirmed again, without restarting the Mac app.
- The online labeller no longer receives transcripts for a show marked **This show has no ads**, or for an episode prepared with ad removal off; such episodes stay on this Mac.
- On a show sent to the online labeller, the labeller's reply now decides the cut. Preparation transcribes the episode, asks once about the whole transcript, and removes the sponsor and network-promo breaks the reply marks must-cut (the show's own promotion only when that feed's switch is on). The local ad classifier is not loaded for those episodes. A break that cannot be placed stays in the audio, and a reply that does not match the transcript keeps the whole original. Shows not sent to the labeller use the local engine as before. Ad engine version is now v17.
- When the labelling provider is rate-limited, unavailable or over its usage limit, the episode waits and is asked again after 2, 5, 15 and 30 minutes, then hourly, for up to two hours in all. At the daily request cap it waits for midnight. A rejected key, an unavailable model or an unusable answer stops at once. A stopped episode is prepared with its ads left in and records why. After three episodes run out the wait limit, further waits stop at once until the provider answers again.
- An episode prepared through the online labeller is offered for Prepare Again when the labelling model, level, prompt or route has changed since, and its info popover says "Prepared with an earlier ad-finding setting." Reaching the daily cap changes no episode's offer.
- The Mac library store moves to schema 22 (a one-way migration; the usual backup is kept): a work ticket records when its request was first parked and how many times.
- While ad removal waits on the labelling provider, the Mac Larder row reads "Waiting on the provider · retrying <time>" (or "Reached today's labelling limit · retrying <time>"), the info popover gives the full sentence with how many tries so far and notes the episode is not playable on iPhone until it finishes, and the iPhone Larder shows "Ad removal is waiting on the provider. Retrying at <time>." An iPhone build from before this change shows no status line for a waiting episode. An episode whose ad removal stopped says "Ads left in: <reason>" in its info popover, and Mac Settings > Ad finding shows a Provider row while the provider is paused.
- A finished preparation is no longer refused with "inconsistent ad-removal report" when two ad cuts meet at one point in the speech timing. The worker left a kept sliver far shorter than a millisecond between them; it could not be reported, so the app saw two advertisements touching and discarded the whole result. A kept piece under 10 ms beside a cut now joins that cut.
- The online labeller's keep-local rule now reads both the publisher's title and your own name for a show. Before, only the publisher's title decided what was sent while Settings judged your name alone, so a renamed paid feed was listed as sendable and a show you renamed "(ad-free)" could have been sent.

- The online labeller trial now keeps a subscriber feed on this Mac when its private address contains hyphens, underscores or dots, or its title says Plus or ad-free. Before, such a feed could be treated as public.
- The Mac player keeps **Ad here** available when loaded podcast audio has no cut timeline, so missed ads can still be reported.
- A narrow Mac window, such as one sized for a phone over remote desktop, now shows **Ad here**, **Good cut** and **Not an ad** in the bottom player and the full-window player; before, only the side pane had them, and a narrow window has no side pane.
- A paid opening with malformed evidence quotes gets one source-bound quote repair while retaining its classification, evidence IDs, programme protections and strict final validation.
- Adjacent-ad recovery independently checks proposed extensions before cutting programme, and known house-promotion cues no longer shield unrelated confirmed advertisements.
- Programme-conflict and excessive-ad-share refusals preserve their held-span diagnostics instead of becoming unrelated dropped-anchor failures.
- A seed wholly inside a kept house promotion no longer suppresses unrelated confirmed ad cuts when no cut overlaps that promotion.
- Preparation accepts valid reports containing a positive kept gap between a pause and an ad; rejection logs now distinguish outcome and timeline failures using categories and counts.
- Closing and other cue-ID ad reviews measure the complete request before inference. An oversized closing review preserves its audio without discarding independently confirmed cuts elsewhere. Opening-review failures now record bounded reason codes without model replies or transcript text.
- Opening ad recovery reviews complete passages with source-exact evidence while keeping uncertain gaps audible. Preparation rechecks short gaps in the opening transcript for missed speech before classifying ads, and older cached transcripts are refreshed. Later profile suggestions respect the reviewed gaps, and the preparation journal retains a compact evidence receipt without raw quotes. Partially overlapping feed-profile windows now retain the unique cues from each window.
- Ad removal lead-in recovery walks backward from verified break cores and extends only across contiguous commercial cues, stopping at any programme or mixed cue rather than cutting across earlier programme lines to an isolated commercial match.
- Ad recovery now blocks candidates tagged with the known house-promotion kind or house label when show-promotion removal is disabled, carries known kinds through merges, and prevents later recovery from re-cutting those held regions. This metadata safeguard does not classify untagged promotion, which may still be recovered as paid advertising.
- Recorded ad-corpus scoring no longer borrows a timeline from another download of the same episode. It requires a successful preparation with the labelled source hash and optional revision, and reports unavailable evidence instead of treating malformed cuts as a pass.
- Ad detection no longer misses speech the transcriber dropped. The v3 speech model sometimes went silent for 40 to 55 seconds of clear speech; any stretch of 8 seconds or more with no words is now transcribed again on its own, so ads read there can be found. Episodes prepared earlier keep their gaps until they are prepared again.
- The Mac no longer re-uploads every episode's offer and transcript to iCloud each time it starts, and no longer removes and re-uploads a transcript when an episode's offer is republished at the same audio revision. Both added avoidable iCloud requests (about 20 transcripts removed and uploaded again at one launch on 2026-10-28, the day iCloud throttled the Mac). A phone asking again for audio the Mac already offers no longer makes it upload the file again.
- A phone download request no longer fails while iCloud is briefly refusing uploads from the Mac. The Mac now waits until iCloud says it will accept uploads again, up to 10 minutes, and only then reports a failure.
- Marking a paused episode completed on the Mac no longer starts the next episode; the next one starts only if the finished episode was playing.
- After you mark an episode completed on the Mac, the Larder's "Undo completion is available for 10 seconds" notice now goes away when the 10 seconds end; before, it stayed until another message replaced it.
- During an iCloud outage that refuses a request every few minutes, the Mac and iPhone no longer stay paused for 5 minutes after each refusal: after a minute without errors the next refusal waits only as long as iCloud asks (or 5 s), while a device refused every round still backs off up to 5 minutes.
- Tapping Download on the iPhone while iCloud is briefly refusing requests no longer fails at once with "The download failed": the phone sends the same request again (up to three more times, at least as long as iCloud asks it to wait) and shows "Retrying". It also waits up to six minutes for the Mac's answer, longer than the Mac's longest iCloud hold, before saying the Mac did not send the episode.
- The App Store Connect bridge read and wrote release state under a literal `root/.git`, which fails in a linked worktree; it now resolves the git common directory. The local gate passes `TMPDIR` through.
- Ad removal no longer leaves the opening moments of a break audible when the cut starts a line or more too late: a host-read lead-in or a postroll's first spot that follows a longer pause can be reviewed and cut with the rest of the break. Each line of that lead-in is then checked on its own, and the cut reaches back only to the first line that is advertising, so a show's opening, a host's sign-off and its credits stay audible. The cut is left exactly as it was whenever the pause or either review is unclear.
- Ad removal no longer cuts a show's sign-off or first words back when the break's own pause falls one line inside the cut, such as The Headlines' "those are the headlines" line before its closing sponsor.
- Ad removal no longer keeps every advertisement because of one unclear passage elsewhere in the episode. A passage the ad review cannot settle now stays in by itself while the confirmed breaks are removed, including one right at the edge of a break, such as a sign-off or closing credit before the final ads; a passage a cut would remove, a share ceiling or an unresolved programme boundary still keeps the whole original. Episodes prepared earlier are left as they are.
- Mac: old interrupted preparations are closed even beyond Prep's 200-run display limit, and the current prepared revision keeps its cut markers after many newer failed attempts.
- Mac UI fixture windows stay wholly on the primary screen after switching to a wider fixture, keeping player controls reachable during the single-launch test run.
- After a relaunch, account verification obeys iCloud's shared retry wait; an unavailable account check keeps the saved library unverified until a later successful check.
- Ad removal keeps the recovered cuts when a long transcript needs a second, smaller classifier check.
- Sponsor spots at the edges of an ad break are retained in the cut rather than left in the audio.
- iPhone, iPad and Mac: "iCloud is rate limiting sync" now clears. Before, a retry whose first request went through restarted the wait at 5 s even when the next request was refused, so a device asked again every 5 s and kept iCloud limiting it. The wait now keeps doubling until requests go through for a full sync round, and it honours the wait iCloud asks for.
- iPhone and iPad: after a relaunch the phone syncs again, and leaves "Connecting to your Mac" once the Mac has linked it. Before, every sync after a relaunch stopped at its account check, because nothing had checked the iCloud account yet that launch, so the phone never synced, never announced itself to the Mac and never saw the Mac's link. The link is also applied before the sync's offer step, which can end a sync early.
- Ad removal no longer gives up on a sponsor spot just because the show's transcript lines are long: the review keeps the whole spot and trims the surrounding show text to fit, instead of refusing. This hit 7 of 11 recent AI Daily Brief episodes.
- Ad removal no longer misses a sponsor spot inside a run of ads when it ends with only a web address ("blitzy dot com") and no "visit" or "go to": a spot like that beside another ad or a cut is now checked too. A confirmed spot that runs into the next cut is joined to it instead of being dropped, so the tail of an ad is no longer left in.
- Mac: clicking the middle of a playlist in the sidebar, between its name and its Smart or Manual tag, opens it again; only the name and tag answered clicks.
- The Mac no longer silently drops a request from the iPhone or iPad (such as Keep, Skip or an episode download) when it saves its note of the request but cannot flush the folder holding it: it applies the request once, and still knows it after a restart.
- Mac: when a podcast plays to its end, the next Larder episode now starts right away instead of after 5 to 10 seconds of silence. The finished episode still leaves the Larder, just after the next one starts, and quitting at that moment still records it as finished.
- A new iPhone or iPad is linked by the Mac in its next sync round, not after the Mac's half-hourly scan: each device announces itself once, the Mac links it, and the Mac Sync card lists every linked device with the episodes it is sending or has queued for it. The Mac also reports each download request back to the device as it reads, sends, answers or fails it, and a request sent while the Mac is uploading another episode is now read in the next round instead of waiting for that upload to finish.
- The iPhone deletes downloaded audio it can never play again (downloads from before preparation proofs, and episodes removed from the Larder) the next time it opens, so Settings > Storage no longer counts episodes that the On phone filter does not show.
- Mac: downloading several Larder episodes in a row no longer flips some of them back to Download (where clicking again did nothing), and the Larder no longer stalls while downloads report progress.
- A gate run in one worktree no longer fails its temp audit because a gate in another worktree is running: tests that used `mktemp -t` or a template-less `mktemp` (which macOS places in the shared per-user temp root, ignoring `TMPDIR`) now keep their files in a `TMPDIR` root they mark as owned, so the audit attributes them to their live owner, while an unmarked or orphaned entry is still a leak. `scripts/check-no-global-tmp.py` rejects the escaping forms and unmarked top-level roots, and `tests/test-temp-attribution.sh` covers both sides.
- A fresh `.claude/worktrees/*` checkout can pass `make validate`: `make worktree-setup` links the `speech-stack` and `apple_developer` sibling projects beside the worktree, syncs `Producer/Runtime/.venv` from the lock, and proves the speech stack's GPU lock is still the shared one (`tests/test-worktree-setup.sh`).
- Steering-wheel, Bluetooth and CarPlay play buttons now start playback when the iPhone app has nothing loaded, including right after it launches: the iPhone registers its transport commands at launch and keeps them registered with nothing loaded, and a play press with nothing loaded resumes the on-phone episode with the newest in-progress position (else the first one not yet completed), never restarting a finished one. Every received command and its result is now logged.
- On the Mac, a speed you pick after choosing an episode or playlist entry, while it is still opening, is the speed it plays at and the speed saved for it. The episode's older saved speed no longer overwrites your pick, and the episode you were leaving keeps its own speed.
- Mac preparation, download and playback log lines name their episode by feed and title, with the request sequence and attempt where they apply, instead of an opaque item ID alone. Titles are shortened to one line; notes and transcript text never appear.
- Closing or losing the iPhone app no longer drops a Keep, Skip, Remove, Mark completed, reorder or Add that had not reached the Mac yet, or the note that an episode finished downloading: the phone saves each one before sending, removes it only once iCloud has it, and sends what is left after the next launch with its original request ID, so the Mac applies it once. A decision the Mac has not seen stays owed when the Mac's own list changes meanwhile, and Siri says "Queued" only for a request already saved on the phone.
- An Xcode build through `build-with-cache.py run xcode` now clears File Provider metadata from its cache's `Build` tree first and, when CodeSign still reports resource-fork detritus, clears again and retries once (`native.xattr.retry`), as `run swiftpm` already did.
- The Mac no longer fails to open a library that needs an upgrade when another Wilted process holds the store for a moment; the upgrade check waits up to 5 seconds for the lock.
- After a crash, force quit or failed preparation, the Mac's next launch removes the leftover prepared episode copy, worker render file and article or audiobook encode temp, so the full-size audio they held no longer fills the disk; committed audio and anything the library names are never touched.
- A crashed or stopped preparation worker now says why: the "produced no result" error carries the worker's last stderr lines, a worker failure names its innermost frame, and summary failures name the exception class without transcript text.
- Cancelling or timing out a preparation stops the worker's ffmpeg children and lets the worker clean up its temporary output, instead of leaving them rendering.
- Malformed transcript cues are counted and journaled instead of vanishing; a response that loses more than 20 cues and 5% of them fails as malformed instead of storing a gutted transcript.
- ffprobe runs with a timeout, so a hung probe cannot hold the GPU slot.
- Compact feed rule previews keep the audio deletion warning and episode count beside Apply while results scroll, retaining row flags and confirmation.
- Podcast preparation no longer mistakes one floating-point endpoint step for an uncovered ad cue. Boundary recovery stays inside its proposal, preserves whole programme/mixed cues through later recovery, and checks the opening of closing-credit cuts; unresolved reviews keep the original audio.
- Seeking during a spoken bulletin on the Mac keeps the selected position and prior playing intent, including repeated seeks and a failed checkpoint; a newer pause, stop, seek, item change or output-route invalidation prevents an obsolete resume. The iPhone seek behavior is unchanged.
- Mac spoken bulletins stop without resuming when the held output changes or becomes unavailable. Output monitoring is scoped to enabled announcements, Reports shows monitoring failures, and close or quit tears down held speech without restarting audio.
- Applied duplicate-episode associations remain readable after capture/reopen when source creation dates contain fractional seconds. Generation checks compare canonical captured instants at the existing timestamp precision while retaining exact raw identity, feed and membership guards.
- Marking the playing episode completed now shows the existing Wilted animated feedback, “Loading next episode…”, while the next episode opens; it honors Reduce Motion and clears if the advance is cancelled or fails.
- Feed-owned unreferenced artwork is reclaimed after an unsubscribe commit finishes, with existing shared-file guards preserved.
- AudioAssembler atomic temporary output retains `.m4a` to prevent AVURLAsset inspection and playback regression.
- An older failed News save cannot overwrite a newer optimistic choice in feed settings.
- Larder sort preferences (such as Age, oldest first) persist across playback, natural continuation, and app relaunch without resetting to Custom; explicit manual drag and reorder operations continue to select Custom.
- Ready-media reconciliation and export use the existing publication snapshot to skip unrelated transcript and preparation-history decoding while retaining exact prepared-media proof.
- The Mac transcript panel shows when the selected saved transcript is loading, distinguishes read failure from confirmed absence, and offers Retry after a failed read.
- An ad-review call that hits the model context limit preserves original audio and reports a warning instead of failing preparation, even when other review calls succeed.
- Startup recovery resumes saved pending preparations for kept, downloaded episodes in their original order and with saved settings through the normal admission gate, respecting off-peak; malformed saved policies show a retry message.
- Quit-interrupted downloads resume on relaunch with a three-attempt automatic bound, while an explicit Cancel stays cancelled and a new explicit request resets its own attempt count.
- A playlist read that settles after a newer edit no longer reverts the edit, and a settling read no longer resurrects a playlist row a delete removed.
- Playback checkpoints remain ordered without delaying audio controls; a newer selection or Pause supersedes natural continuation, and a removed Ready candidate is skipped.
- SwiftPM package test builds recover from Finder metadata signing failures by clearing File Provider metadata and retrying once within the shared work budget.
- Mac Play/Pause pending feedback now stays inside the initiating button without shifting the player layout.
- Collapsing the Mac sidebar now retains its icon rail and current selection; the same setting and control restore labels when width permits.
- Mac prepared-media export no longer exposes raw or unprepared, off-Larder, retired, or mismatched-download audio.
- iPhone storage totals and explicit removal now account for retained physical audio even when that audio is not admitted for playback.
- Mac Larder and Active work rows use three lines: a one-line title with full-title help, feed and length, then date (Mac active work displays live observed status in active metadata space). Download, preparation and playback share a fixed action slot; queued work says Queued. Search has no placeholder, no redundant article hint is rendered, and publication status is one sidebar footer line.
- Apple Watch Up Next show names now use the system secondary color, so they stay readable on the grey row background.
- Local source-qualified Siri behavior now rejects stale nameless selected requests, preserves the cached-list boundary while refusing unavailable media before playback, skips an ineligible automatic candidate, and keeps an explicitly removed loaded item unloaded even if its decision later rolls back. This local checkpoint does not claim installed or accepted device behavior.
- iPhone playback now refuses stale, corrupt, unavailable, or no-longer-eligible audio before loading or resuming it, while verified offline downloads remain playable after the Mac withdraws its offer. Continue from Mac keeps the Mac playback rate and refuses a mismatched revision.
- iPhone remote controls step 30 seconds forward or 15 seconds back; holding seeks at 8x, stops cleanly on release, and restores the prior rate and play or pause state.
- Mac dismiss and iPhone Remove from Larder, reordering, and Restore preserve any operation that already committed if its manual decision cannot be recorded, identify that committed operation while stating when the choice could not be saved, and only call the choice recorded after durable confirmation. Automation keeps confirmed manual choices, including accepted no-op requests.
- iOS snapshot recording now preserves existing baselines until every requested image succeeds, then publishes the complete requested set atomically.
- Native gate work no longer stalls behind shared-host queueing or times out while waiting for it: independent legs use retained per-leg caches, shared test destinations wait with visible heartbeats, and iOS legs reuse a persistent project-owned simulator.
- Attended iPhone builds now fail when the embedded Watch app's signature no longer verifies, instead of installing a Watch app the Watch silently refuses.
- Ad removal no longer cuts most of a short episode when two sponsor reads bracket the programme: a confirmed cut that would push the episode past the total advertising ceiling, or a pod extension that would reach the next read, is now kept in the audio and recorded as held instead of removed.
- An episode whose opening sponsor read cannot be told apart from the show's spoken ident is no longer refused outright: the opening is kept, the decision is recorded as held, and the rest of the episode (including its closing promo) is still prepared. The preparation report now also lists every commercial cue the review declined to cut, with its reason. Preparations made before this change are re-prepared once (`podcast-preparation-v6`).
- Running the Mac unit tests (including the pre-push check) no longer opens or writes the real Wilted library: the test host now uses its own temporary library and deletes it when the tests finish.
- Cancelling a Mac feed refresh right after starting it no longer leaves feed rows reading "Waiting to refresh", and a search typed before quitting the Mac app finds transcript-only matches again after relaunch.
- A feed with an over-long episode page address (resolved length past 2,048 characters, or a `<link>` past the 4,096-byte text limit) now loses only that link instead of the whole feed, and the iPhone applies the same address rules as the Mac, so an address with credentials or no host is never shared: Share falls back to "No episode page".
- The Mac player bar fits the window from its minimum width: the scrubber row wraps instead of running past the right edge, so the position readout, Transcript, Notes, the volume and Share stay reachable; the Now Playing action row wraps the same way. With no episode page, Share reads "No episode page" beside its icon, and the scrubber's "Playback position" label is for VoiceOver only.
- Changing the Mac Larder sort quickly no longer races its saves: the list follows every choice at once and the newest one is saved after any save in progress. A save that fails keeps the stored order, says so once, and switches the sort to Custom so the caption names the order shown. Playback notes show the same "no notes" state as the row popup, and the players show the publication date or "Date unknown".
- Larder drag and drop accepts only a single queued episode, and the slot after the last row is a drop target; empty, unknown, mixed or multi-episode drops are refused with the queue unchanged.
- Feed toggles on the Mac show a pending state while their change saves: a repeat of the same change is dropped, a different one is saved once afterwards, and Unsubscribe waits until the save finishes. Refresh marks each feed refreshing, done or failed, and Cancel or a failure settles every row. Subscribing from an Apple Podcasts link that cannot be used now says why instead of failing silently.
- Mac playback commands (play, pause, next, Larder starts and automatic continuation) now go through one owner: the newest command wins, a Pause pressed after an episode ends keeps the next one from starting, and a queued episode removed while the next one is being looked up is skipped instead of ending the run.
- Quitting the Mac app (Cmd-Q or the menu) now pauses at once, saves the playback position and listening totals, and stops library syncing before it exits, within 10 seconds. If saving fails or runs out of time, the quit is cancelled with a message and can be retried rather than reporting the work saved. A forced quit or crash can still lose the last few seconds.
- iPhone and CarPlay starts report what happened. CarPlay opens Now Playing only when the episode actually started, and an episode whose audio is missing shows "Audio isn't on this iPhone." instead of failing silently.
- A playback position saved just after its episode was removed no longer brings the removed episode back.
- Mac Larder row numbers now start at 01 for the visible list and continue across sections after listening, removal, filtering, or grouping; VoiceOver counts the same visible rows.
- When manually starting an episode in the Larder on Mac or iOS, natural playback completion continues forward through subsequent eligible queued episodes and stops at the end without wrapping backwards or restarting earlier unfinished episodes.
- Play from the Larder now uses the selected episode's existing queue position and continues forward; it no longer moves the interrupted episode immediately next.
- An episode no longer starts over after the phone sat locked in the car: its position is saved on the phone when playback pauses or the app backgrounds, without waiting for a network call that could hang until suspension. While playing, the phone saves again whenever its position has moved at least 10 seconds since its previous local save. Switching episodes no longer discards a pending save for the previous episode, and a saved position still outranks the older copy the server held at the next sync.
- The Mac window's toolbar no longer shows a grey band when the pointer is over it: the toolbar background and the top scroll-edge effect are hidden, so the window keeps its transparent look. Not yet confirmed on a real hover; to be checked on the next install.
- An episode that plays to its end on the iPhone is now marked completed on the Mac (W-INV-011) and leaves the Larder, as when it finishes on the Mac. The phone saved only a final position, which can sit a few seconds short of the feed's length, so the Mac kept showing "10 seconds left"; it now also sends one silent Mark completed request. The request is retried while the app runs; one still unsent when the app quits is not (the saved position remains).
- The Mac's iCloud sync banner shows the rate-limit message with its resume time from the same state as the phone and never a "Resumes at" time that has already passed.
- A rate-limited or unavailable iCloud no longer leaves the phone showing a retry time that has already passed: the phone now retries on its own when the time arrives (and when a refresh starts after it), the banner reads "Retrying now…" with an activity indicator while it runs, then clears on success or shows the new future time. A retry that fails without iCloud saying why is tried again 30 s later. The Larder shows one sync banner at a time (account review, iCloud pause or retry, or a plain failure), never two.
- Settings and episode controls are full-size touch targets: the "More information" button and the text-size options respond over their whole area, not just the glyph.
- CarPlay's speed button no longer reads "0x" while an episode plays: it follows the system's playback-rate command, which the app never enabled. The app now enables it, lists the offered speeds, and applies a speed chosen there.
- Closing the Mac library during sync startup or maintenance now waits for the work to stop before removing temporary state, preventing late writes from recreating a closed root.
- CarPlay no longer crashes on launch: no Siri assistant cell is configured. A cell without an Intents extension made CarPlay raise from `clientAssistantCellUnavailableWithError:`; and David does not want a Siri button on the car screen at all.
- CarPlay and lock-screen Now Playing: the speed button no longer reads "0x" while paused (the chosen speed is published as the default playback rate), and the CarPlay speed button steps from a Settings speed the picker does not offer instead of jumping to 1x.
- Redesigned the iPhone Settings sheet in the Wilted style: one-row Rewind and Fast forward pills, explanations moved into info popovers, one sync status row, and this phone's own lifetime statistics (listening time, downloaded from the Mac, time saved at faster speeds) counted on the device instead of the Mac's. While iCloud rate limits sync, the Larder and the Sync status say so with the resume time.
- Fixed the Mac not following the phone's position at Play: Play now makes one bounded read of the phone's records (2 s limit; a failure plays from the stored position) and adopts a newer phone position before the audio starts, a playing phone's position is carried forward by the time since its last record (at most 45 s), the Mac no longer republishes an adopted phone position as its own, and every adopt, keep or skip is logged once per change.
- Cut CloudKit request volume and made throttling visible: all steady-state sync work is now 30 s or slower on both devices (Mac poll, playing-position publish, phone observe; stored positions about every 60 s), the Mac's handoff tick reuses the poll's records instead of fetching, seeks and pauses still publish at once, and one gate per device honours rate-limit and service-unavailable replies with exponential backoff (5 s doubling to 300 s, or the server's longer wait), pausing every caller together. The Mac Sync card and the iPhone model (`throttleNotice`) say "iCloud is rate limiting sync. Retrying at ..." until a call succeeds.
- Fixed phone Play starting at 0 for an episode the Mac had paused: the Mac now publishes the stored position of every started, unfinished, prepared queued episode as a paused Progress record (through `HandoffCoordinator`, on sync start, after each pause and about every minute), with no takeover, no NowPlaying write and no epoch raise, so a phone that is playing is never asked to relinquish. Play picks the newest same-revision position among the Mac's and the phone's own records.
- Fixed the phone's Mark completed being rejected for an episode the Mac never played: the Mac now completes and retires any live entry the phone marks done.
- Fixed a transcript never reaching an episode downloaded before transcripts shipped: the Mac now publishes the transcript of every prepared queued entry that has one without waiting for a request, keeps it after the phone acknowledges the audio (it leaves with the entry, not with the acknowledgement), and the phone asks again at most once a minute instead of once per session.
- Audited Phase 0 and native-gate temporary entries by identity before and after each owned run, so a new leak cannot hide behind shrinking totals.
- Required positive ownership and inactivity before the crash backstop removes stale Wilted scratch, and registered migration validation cleanup before copying.
- Feed admission collapses repeated canonical episode IDs before creating rows or download claims.

## [0.6.0] - 2026-10-13

### Added
- Mac episode information popovers: the episode name opens a popover whose Notes are shown by default and whose Transcript tab shows the episode's saved transcript text, including a retired or already-played episode while its text is retained, with a neutral line when nothing is saved and a Retry action when the read fails. The same popover opens from Larder, Feeds, History (Off the list and feed details), the rules preview, Playlists, and the player pane and rail; articles keep ordinary titles. Opening it prepares no transcript and leaves Now Playing's transcript and playback independent, and dismissing or unsubscribing still deletes transcripts as before. iPhone parity is follow-up.

## [0.5.0] - 2026-10-13

### Changed
- Now Playing uses compact 48-point artwork and one transport row. Mark completed is a bordered button, Share sits beside the episode title, Speed sits at the end of the Transcript and Notes row, and Restart and Recover audio are in a labelled More menu.
- A feed's Skip rule now acts on every refresh, automatic or manual: a new matching episode leaves Feeds at once and shows in History as "Skipped by rule", even with Auto keep Off. Keep rules still act only with Auto keep On.
- A manual refresh applies Auto keep and rules to new episodes the same way an automatic refresh does.
- Match rules open in their own resizable sheet from the feed gear, with the rules beside their results. Results update as you edit (the Preview button is gone), and Apply asks before it deletes downloaded audio.
- The feed rules preview covers every episode of the feed, including skipped and finished ones (shown, never changed), and updates as you type. Apply's Skip moves the episode to History and deletes its downloaded audio, as a manual Skip does, and the preview marks those rows; Undo brings the episode back without its audio. Apply also moves to History an episode a Skip rule matched earlier that was still in Feeds, and its audio confirmation counts every episode it changes, not only those shown.
- History loads one page at a time from the library, so it stays fast with thousands of episodes. Rule skips say "Skipped by rule" and are included under Skipped; search matches episode titles, and All feeds History includes feeds that are turned off.

### Fixed
- When a feed setting or rule change fails to save while a later change to the same feed is waiting, the popover keeps your later choice instead of snapping back and saving the old value on your next edit.
- Turning on a feed's Auto download or Auto prepare in its popover now acts on the episodes that feed already keeps: they download, or prepare under your processing schedule, right away instead of only on the next new episode. Turning either off leaves running work alone.
- Opening the Mac app runs a due feed refresh before it resumes unfinished downloads, and Feeds shows Refreshing while it runs, instead of "Last refreshed 23 hours ago" until those downloads finished. An automatic refresh skips itself while a manual one is running, and closing the app stops an automatic pass in progress.
- Returning to Feeds keeps each feed's capacity on screen while it updates, instead of showing "Capacity loading" on every visit.
- Feed History says Played for an episode you finished and Skipped for one you skipped, replacing Skipped and Removed, which read the same; the status filter offers Played and Skipped.
- An empty Larder status group, such as Downloaded with nothing in it, keeps its heading and info button and says "No episode is in this group right now." Selecting an empty group's chip also keeps its heading and info button above the explanation. A search, or the Articles or Audiobooks view, still shows only groups with rows.
- Pause on the Mac stops audio at once without a spinner, and Play no longer waits on its own read of the iPhone's position before starting.
- New transcripts no longer split a word across two lines (such as "meas" and "urable") where speech recognition cut a long passage mid-word. Existing transcripts keep the split until they are transcribed again.

## [0.4.0] - 2026-10-11

### Added
- Feed titles open native details with source, status, publisher, automation, and per-feed history; the adjacent pencil opens rename. Off-the-list history is searchable, filterable, paged 25 rows at a time, and retains Restore.
- Mac and iOS startup show the native Wilted W motif through actual local readiness, with real progress, reduced-motion settled art, and actionable initialization errors.

### Changed
- Keep and Skip immediately hide decided rows while asynchronous saves run; failed, partial, or cancelled writes restore only unresolved rows with error and retry state. Feed renames update immediately, recover the draft on error, and publish saved names to iPhone through normal library publishing.
- Now Playing keeps Mark completed beside the transport and puts Speed and secondary actions in a plain-ellipsis native popover. Normal quit hides the window before the bounded safe drain and restores the app if the drain fails or times out.

### Fixed
- Feed-capacity loading follows actual board/store readiness and reports observable failures with Retry instead of remaining in a fabricated loading state.
