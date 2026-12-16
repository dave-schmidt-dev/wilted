# Siri voice commands

## How Siri starts playback

Wilted exposes classic [App Shortcuts](https://developer.apple.com/documentation/appintents/appshortcutsprovider)
on iOS 26 and later. On iOS 27 it also handles natural-language requests through the audio schema.
Both use [AudioPlaybackIntent](https://developer.apple.com/documentation/appintents/audioplaybackintent)
in the app process.

For [SiriKit](https://developer.apple.com/documentation/sirikit) media requests, the Intents extension
passes the request to the app. The extension never starts audio. `project.yml` embeds it only in
non-Release builds. All three paths use the same player. Check the voice routing log to see which
handler ran for a particular request.

## Layers

1. `WiltedKit/Sources/WiltedLibrary/Voice/`: framework-free `VoiceCommand`, `VoiceSnapshot`,
   `VoiceShowMatcher`, `VoiceCommandPlanner` (command + snapshot -> `VoicePlan`). Tested with `swift test`.
2. `WiltediOS/Siri/`: `VoiceCommandTarget` protocol (snapshot + perform), an adapter over
   `LibraryAppModel` and `LibraryPlayer`, and thin App Intent shells. Tested in `WiltediOSTests`.

## Planner semantics and dialog (every line is one short sentence)

| Command | Condition | Action | Dialog |
|---|---|---|---|
| playNext(show) | show given, no title matches | none | "I can't find a show called <spoken>." |
| | show given, ambiguous | none | "Did you mean <A> or <B>?" |
| | show matched, none downloaded | none | "No <Show> episodes are downloaded." |
| | show matched, playing episode is of that show | play the next downloaded episode of that show after it, in Larder order | "Playing <title>." |
| | ... and it is the last one | none | "That was the last downloaded episode of <Show>." |
| | show matched, playing episode is another show (or nothing) | play the first downloaded episode of that show | "Playing <title>." |
| (all lists) | order | The shared play order (also the phone list's order): downloaded episodes someone is partway through (here, on the Mac or elsewhere) first, newest play first; then not-started ones, oldest published first (ties keep the Larder order); then completed ones last. While the iPhone's Mac order sort is selected these lists follow the Mac Larder's order as last synced, with finished episodes last. "Next", "what's downloaded" and the disambiguation lists follow it; "play something" takes the head of this order; only the car's "newest" request (`playLatest`) is the newest published | |
| playNext(nil) | nothing downloaded | none | "No episodes are downloaded." |
| | otherwise | next downloaded episode after the playing one (first when nothing plays or the playing one is not listed); last one -> none | "Playing <title>." / "That was the last downloaded episode." |
| pause | playing | pause | "Paused." |
| | paused or nothing | none | "Nothing is playing." |
| resume | paused episode loaded | resume | "Resuming <title>." |
| | ended episode or nothing loaded | resume the first unfinished episode on the phone, in the shared Larder order; an episode finished here is skipped | "Resuming <title>." |
| | ended episode or nothing loaded, with no unfinished episode | none | "Nothing to resume." |
| | already playing | none | "Already playing." |
| skipForward / skipBack | episode loaded | skipForward / skipBack | "Skipped forward." / "Skipped back." |
| | nothing loaded | none | "Nothing is playing." |
| restart | episode loaded | restart | "Starting over." |
| | nothing loaded | none | "Nothing is playing." |
| markCompleted | episode loaded and canMarkCompleted | markCompleted(id) | "Marked <title> completed." |
| | episode loaded, cannot yet | none | "I can't mark that completed yet." |
| | nothing loaded | none | "Nothing is playing." |
| whatsPlaying | episode loaded | none | "<title>, from <Show>." (omit the show when empty) |
| | nothing loaded | none | "Nothing is playing." |
| listDownloaded | none | none | "No episodes are downloaded." |
| | n episodes | none | "<n> episode(s) downloaded: <t1>, <t2>, <t3>." (first 3; "and <n-3> more" when more) |

"Playing" means the player holds the episode (playing or paused). The next-episode rules use the
loaded episode, not whether it is audible.

## Playback replies

The table gives the classic shortcuts' replies. After a successful play, a shortcut says “Playing”
when iOS reports an active `.carAudio` output. Other routes, including generic Bluetooth audio,
keep the title. Explicit resume and “What's playing?” still name the episode. Reading the current
route does not change the audio session.

SiriKit supplies one title in the resolved media item. Its play handler returns a status.
The iOS 27 audio intent below leaves the confirmation to Siri.

## Coverage map (TASKS.md v1 set)

Siri also handles transport words itself ("pause", "resume", "skip") through the lock-screen remote
commands `LibraryPlayer` installs on `MPRemoteCommandCenter` when Wilted is the Now Playing app; the
App Intents below add the phrases that name Wilted and the commands the remote center cannot express.
The app keeps its existing 10 App Shortcuts and their phrase templates. Pause, resume and the two skips are handled by
remote commands. The sleep timer and **Resume Interrupted Car Playback** have no phrase. The latter is
an optional silent action in the Shortcuts app for a head unit that does not send Play. Add it manually
to a Shortcut. You can use it in a personal automation with the CarPlay Connects trigger. Wilted does not
create that automation. The marker expires after seven days. It resumes only the exact unfinished item
saved for the same car output, and stays silent when that evidence is absent or no longer eligible. An
explicit remote Play or paused Toggle waits for route settling and uses normal playback only after one
ordinary non-car route stays stable and no CarPlay scene is connected. The conditional action never
falls back to another item.

| v1 command | Path | Intent | Planner command | Tests |
|---|---|---|---|---|
| play next episode of a show | App Intent | `PlayNextEpisodeIntent` | `playNext(show:)` | `VoiceCommandPlannerTests`, `LibraryVoiceTargetTests` |
| play a named episode | App Intent | `PlayEpisodeIntent` | `playEpisodeByID(id)`; `playEpisode(title:show:)` for title-only callers | `VoiceCommandPlannerTests` |
| play something | App Intent | `PlayFirstEpisodeIntent` | `playFirst(show:)` | `VoicePlayLookupPlannerTests`, `VoiceRealRuntimeTests` |
| newest (SiriKit "play the newest ...", the car) | `INPlayMediaIntent` | `PlayMediaIntentHandler` | `playLatest(show:)` | `PlayMediaIntentTests` |
| pause | remote command (spoken); App Intent in Shortcuts app | `PauseEpisodeIntent` | `pause` | planner, runner, adapter |
| resume | remote command (spoken); App Intent in Shortcuts app | `ResumeEpisodeIntent` | `resume` | planner, runner, adapter |
| skip forward / back | remote command (spoken); App Intent in Shortcuts app | `SkipForwardIntent`, `SkipBackIntent` | `skipForward`, `skipBack` | planner, adapter |
| restart this episode | App Intent | `RestartEpisodeIntent` | `restart` | planner, adapter |
| mark this episode completed (at once, no question) | App Intent | `MarkCompletedIntent` | `markCompleted` | planner, runner, adapter |
| what's playing | App Intent | `WhatsPlayingIntent` | `whatsPlaying` | planner |
| list downloaded | App Intent | `ListDownloadedIntent` | `listDownloaded` | planner |
| resume interrupted car playback | optional silent App Intent in Shortcuts | `ResumeInterruptedCarPlaybackIntent` | conditional exact-item car resume | `AppIntentsMetadataTests`, `LibraryCarResumeTests` |

### Added rows for play a named episode and play latest

| Command | Condition | Action | Dialog |
|---|---|---|---|
| playEpisode(title, show) | show given, no title matches | none | "I can't find a show called <show>." |
| | show given, ambiguous | none | "Did you mean <A> or <B>?" |
| | show matched, none downloaded | none | "No <Show> episodes are downloaded." |
| | no episodes downloaded | none | "No episodes are downloaded." |
| | title matches none of the candidate episodes (all downloaded, or the matched show's) | none | "I can't find a downloaded episode called <title>." |
| | title ambiguous (distinct titles tie) | none | "Did you mean <A> or <B>?" |
| | title matches | play it (first in Larder order when two episodes share a title); a playing episode is played again from where it is, never toggled | "Playing <title>." |
| playEpisodeByID(id) | id not among the downloaded episodes | none | "That episode isn't downloaded." |
| | id downloaded (an `EpisodeEntity` Siri resolved; the id decides, so equal titles are never confused) | play it | "Playing <title>." |
| playLatest(show) | show rules as playNext (no match, ambiguous, none downloaded) | none | same lines as playNext |
| | no episodes downloaded (no show) | none | "No episodes are downloaded." |
| | otherwise | play the newest download by `publishedAt`, keeping Larder order for ties. SiriKit uses this for "newest" and the iOS 27 audio intent uses it for a selected show | "Playing <title>." |
| playFirst(show) | show rules as playNext (no match, ambiguous, none downloaded) | none | same lines as playNext |
| | otherwise | play the first downloaded episode (of the show, if given) in the shared play order: partway through first (newest play first), then not-started oldest first, then completed; never `publishedAt` | "Playing <title>." |

Episode titles are matched with `VoiceShowMatcher.match` over the candidate episodes' titles, so
the same tolerance (case, punctuation, accents, leading "the", whole-word runs, close spelling) applies.

## Real-runtime tests

`WiltediOSTests/VoiceRealRuntimeTests.swift` calls each intent's `perform()` through the default
`VoiceRuntime.provider` against a real `LibraryRuntime`: a library persisted on disk
(`FileLibraryStore`), a real WAV in `FileMediaCache`, the real `LibraryAudioEngine`, and
`UnavailableLibraryTransport` (no network, nothing synced; only `prepare()` runs). It asserts the engine
itself plays, pauses, skips (30 s forward, 15 s back) and restarts, that an episode not on the phone is
never started or fetched, and that an empty phone plays nothing. Only the AVAudioSession, Now Playing
and remote-command hooks are fakes, because they need a device. Mark completed asks nothing (a spoken
"Mark <title> completed?" sounded like the answer, and left unanswered it recorded nothing); the adapter
tests and `LibraryCompletedNeverReplaysTests` cover it.

## App Intents metadata

`WiltediOSTests/AppIntentsMetadataTests.swift` reads `Metadata.appintents/extract.actionsdata` from the
test host. It checks the exported intents, entities, queries and enums, including the discoverable
`WiltedPlayAudioIntent` and four hidden test intents. It verifies that all ten App Shortcuts name
the app in every phrase and that no phrase starts with pause, resume, continue, stop or skip.

## Outcomes and races

`VoiceCommandTarget.perform` returns `VoiceOutcome` (`done`, `queued`, `failed`), not a Bool.
- Siri and CarPlay both call `startCached` with `.select`. A play request for an already playing
  episode keeps it playing. Concurrent selections of the same episode share a pending start.
- Mark completed says "Marked completed." only when the decision was sent to the Mac, "Queued. It will go to
  your Mac when it's reachable." when it exists but the send failed (it is retried), and "That didn't work."
  when no markDone decision exists (not offered, or another action owns the row).

## Phase 3: time left, speed, sleep timer (Shortcuts app only)

The sleep timer has no App Shortcut. On a device (phone and CarPlay, the PCC Siri planner) every phrase tried,
including ones without the word "timer", was handled as a system sleep timer by the Clock (a 30 second timer
was created, and "end of episode" was refused), so Wilted's intent was never reached. David does not expect to
use it, so the slot is free (9 of 10). The `SleepTimerIntent` stays available in the Shortcuts app and works
from there. The planner, `SleepTimer` and `LibraryPlayer.stopsAfterCurrentItem` are unchanged.

| Command | Condition | Action | Dialog |
|---|---|---|---|
| timeLeft | nothing loaded | none | "Nothing is playing." |
| | episode loaded, length unknown | none | "I can't tell how long is left." |
| | under a second left | none | "<title> has finished." |
| | otherwise | none | "About <n> minutes left." / "About 1 hour 5 minutes left." / "Less than a minute left." (under 30 s) |
| setSpeed(rate) | rate not one of `PlaybackSpeeds.all` | none | "That speed isn't available." |
| | episode loaded | set the speed now and as the app's default speed | "Speed set to 1.5 times." ("normal" for 1) |
| | nothing loaded | set the default speed | "Default speed set to 1.5 times." |
| sleepTimer(minutes) | 1 to 720 minutes, episode loaded | pause after that long | "Sleep timer set for 30 minutes." |
| | nothing loaded | none | "Nothing is playing." |
| | out of range | none | "Pick a sleep timer between 1 minute and 12 hours." |
| sleepTimer(endOfEpisode) | episode loaded, not already finished | stop after it, no auto-play next | "Sleep timer set for the end of this episode." |
| | nothing loaded | none | "Nothing is playing." |
| | already at its end | none | "<title> has finished." |
| sleepTimer(off) | always | cancel the timer (minutes or end of episode) | "Sleep timer is off." |
| saveThat | current episode loaded | capture the trailing 30 seconds through the phone's durable Notebook outbox | "Saved to Notebook." after durable capture; an unavailable capture reports failure |

- Time left is wall time at the current speed (`(duration - position) / rate`), so it matches what the listener
  will sit through, and it is the same while paused.
- Speed persists as `LibrarySettingsStore.defaultSpeed` (the Settings speed, kept in `UserDefaults`) and is also
  applied to the loaded episode with `LibraryPlayer.setRate`. `player.setRate` alone would be reset by the next
  `start()`. `SpeedOption` (an `AppEnum`, because a phrase may only carry an enum or entity parameter) has exactly
  the player's six rates. `VoiceStateTests` keeps `SpeedOption`, `LibraryPlayer.rates` and
  `VoiceCommandPlanner.supportedSpeeds` equal.
- The sleep timer (`SleepTimer`, one per process) is deadline-based: it wakes, checks the clock and sleeps the
  remainder. A wake more than 30 s past the deadline (the app was suspended while paused) is dropped, so it never
  pauses something started since. Starting again replaces it. "off" cancels it. Presets are 5, 10, 15, 20, 30,
  45, 60 and 90 minutes (`SleepTimerOption`, an `AppEnum` with "off" as a case so one intent covers cancel).
  "End of episode" is a `SleepTimerOption` too: it sets `LibraryPlayer.stopsAfterCurrentItem`, which makes the
  next natural end report auto-play off (once) through `onFinished`, so the episode finishes, its bookkeeping
  runs, and `autoContinue` never starts the next one. It is cleared when used, by "off", by a minutes timer
  and by `stop()`. The minutes and end-of-episode timers replace each other.

## Siri readiness (iOS 26 path)

Availability checked against Apple's documentation data (developer.apple.com/documentation, `IndexedEntity`
iOS 18.0, `IntentDonationManager` iOS 16.0, `CSSearchableIndex` iOS 9.0) and the iOS SDK's `AppIntents`
module interface (`CSSearchableIndex.indexAppEntities` and `deleteAppEntities` iOS 18.0). The existing
`EpisodeEntity`, `ShowEntity`, donations, and shortcuts remain the iOS 26 path; the iOS 27 audio schema below
is an add-on and does not replace those commands.

- **Spotlight.** `EpisodeEntity` and `ShowEntity` are `IndexedEntity`. `SpotlightIndexer` keeps the index equal to
  the episodes on the phone and their shows, observing the model like `ShortcutParameterRefresher`: the first
  non-empty state resets the index and indexes everything (so an episode removed while the app was not running
  cannot linger), an empty first state (model not loaded yet) does nothing, and later states index what is new or
  changed and delete what left. A renamed show is deleted under its old id (the id is the title) and added
  again. Index failures are logged and retried by the next change.
- **Donations.** `IntentDonor` donates `PlayEpisodeIntent` when an episode starts playing (once until another
  one plays) and `MarkCompletedIntent` when the loaded episode is marked completed in the app, through
  `IntentDonationManager`. It watches `LibraryPlayer` and the model's decisions, so the model is untouched.
  A play or mark Siri itself ran is skipped (the system already counted it), and a decision restored at launch
  is not donated (nothing is loaded then).

## iOS 27 natural-language audio requests

The iOS 27 app target adds Apple's `.audio.podcastShow`, `.audio.podcastEpisode`, and `.audio.playAudio`
schemas in `WiltediOS/Siri/AudioSchema27.swift`. The two entity types have distinct default queries that
conform to both `EntityStringQuery` and `IntentValueQuery`; their indexed queries reindex only local Larder
metadata. Search and URL matching never fetch a feed, episode, or audio file.

- A show search returns every matching feed, including feeds with the same title. Its subtitle uses publisher
  or feed details so the system can distinguish choices. Selecting a show starts its newest downloaded episode
  by publication date, using the stable feed ID; an ambiguous query does not start playback before selection.
  When the selected feed has no downloads, Wilted names that show in the error.
- An episode search returns every matching downloaded episode. Same-title episodes retain distinct IDs and show
  names. Playback uses the selected ID and rechecks that the episode is still downloaded.
- An unspecified search offers at most one download using the planner's Play Next rule.
- A successful play returns an empty result. Wilted supplies no extra spoken title or supporting dialog.
- Unsupported queue insertion, shuffle and repeat requests stop before playback. These refusals,
  stale choices and failed starts return a localized `AppIntentError` for Siri to explain.
- On iOS 27, Now Playing publishes the selected podcast episode and its feed as App Entity identifiers; the
  iOS 26 Now Playing payload and Siri shortcuts remain available as before.

The iOS 27.2 `AppIntentsTesting` suite checks search, selection, ambiguity, Now Playing identifiers
and the durable Mark completed outbox. It verifies that the play result has no custom dialog,
plays the suggested episode by ID and checks the refusal message and idle player for both
queue positions with an episode and a show.
Actual speech and routing need a physical check.

## Parked CarPlay check

1. With an updated phone connected to CarPlay and the car parked, say “Play Wilted.”
   Listen for at most one episode title. The selected download should start once.
2. Ask for a specific downloaded episode and check the selection in Now Playing.
   Ask “What's playing in Wilted?” to hear the episode and show.
3. Ask to add an episode to the queue. Listen for an explanation and check that the request
   does not start it immediately.
4. If the title repeats, note the time and check Settings > Diagnostics for the matching voice route.

## Voice routing log

`VoiceRoutingLog` records each classic shortcut handled by `speak`. For iOS 27 audio play requests it
records only fixed episode or show categories and the outcome, without titles, queries or IDs.
SiriKit records `resolveMediaItems` and `handle` of `PlayMediaIntentHandler`, including requests
that resolve to nothing. A SiriKit line carries
the `INMediaSearch` fields (`mediaType`, `mediaName`, `artistName`, `albumName`, `sortOrder`) and whether
Siri had already chosen an item. Lines go to the system log (category `VoiceRouting`; readable there only in Development device builds, redacted in every other build) and the last
50, each with a local time, are kept in `Application Support/Wilted/voice-routing.log` and shown under
Settings > Diagnostics, newest first, with a copy button. The Intents extension has no app group, so its
`resolveMediaItems` line goes to the system log only. Both targets format lines with `VoiceRoutingLine`.

## App Selection inputs

Apple's App Selection guidance (written with music apps as its examples) lists inputs that help Siri choose an app when a spoken media request does not name one. Wilted supplies these three, in builds that carry the Siri entitlement (`WILTED_SIRI`). Whether they change routing in the car is not yet verified on a device:

1. **Donations.** Every episode playback that starts from the app or the car list donates an `INInteraction(intent: INPlayMediaIntent)` with the episode as `INMediaItem` (type `.podcastEpisode`, artist = show title) and the show as `mediaContainer` (type `.podcastShow`). Plays initiated by Siri are skipped to avoid double-counting. `deleteAllSearchableItems` is never called anywhere because Apple documents that it deletes donated interactions.
2. **Library count.** `MediaSiriContext` sets `INMediaUserContext.numberOfLibraryItems` to the count of episodes downloaded on the phone and calls `becomeCurrent()`.
3. **Show vocabulary.** `MediaSiriContext` registers the current show titles with `INVocabulary.shared().setVocabularyStrings(showTitles, of: .mediaShowTitle)` so Siri recognizes the user's podcast shows when spoken. Both context signals refresh whenever the library queue or media states change.

## App Shortcut phrases (10 of 10)

Every phrase names the app, none starts with pause, resume, continue, stop or skip, and none stands in
for "resume" (Siri's own "resume" covers it; Play next would skip ahead).

| Shortcut | Phrases |
|---|---|
| Play next | "Play the next episode of <show> in Wilted", "Play the next Wilted episode", "Play my next podcast in Wilted", "Play the next podcast of <show> in Wilted" |
| Play episode | "Play <episode> in Wilted", "Put on <episode> in Wilted" |
| Play something | "Play something in Wilted", "Play an episode of <show> in Wilted", "Play the first episode of <show> in Wilted", "Play my top Wilted episode" (the app's own pick: partway through first, otherwise the oldest not started; it replaced the "latest" and "newest" phrases, which played the newest published and so disagreed with the phone list and autoplay) |
| Restart | "Restart this episode in Wilted", "Start this episode over in Wilted" |
| Mark completed | "Mark this episode completed in Wilted", "Mark this episode as done in Wilted" |
| What's playing | "What's playing in Wilted", "What am I listening to in Wilted" |
| Downloaded | "What's downloaded in Wilted", "What episodes do I have in Wilted" |
| Time left | "How much is left in Wilted", "How much time is left in Wilted", "How long is left in Wilted" |
| Set speed | "Set speed to <0.5, 0.75, 1, 1.25, 1.5, 1.75 or 2> in Wilted", "Set the speed to <speed> in Wilted" |
| Save clip | "Save that in Wilted" |

Unverified on a physical iPhone: how Siri's speech recognition matches the numeric speed titles and the
minute presets (the enum cases carry spoken synonyms such as "one and a half" and "an hour"). The
enums, phrases and exported metadata are covered by tests. Recognition is not.
