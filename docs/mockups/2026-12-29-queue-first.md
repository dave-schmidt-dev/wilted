# Queue first

The current recording owns one player. Its controls stay put while the listener changes tasks. With nothing loaded, the Mac opens directly on the task.

## Mac

1. Larder starts with **Ready**. The current recording keeps its place in the saved order. **Next** identifies the first eligible successor, including an earlier unfinished episode. **Reveal** clears a filter hiding that row. A pending preparation never substitutes for a ready recording.
2. **Work** collects active, stopped and outstanding jobs. It sits beside the waiting list when space permits and opens from the queue header in a smaller window. The same work commands and recovery actions apply in both layouts. With a recording loaded, switch to **Transcript** to search, follow playback or jump to a line beside Ready. The panel opens on **Work** during a Larder search or when jobs are active or need attention. Otherwise it opens on **Transcript**. A tab you select takes priority.
3. **New episodes** keeps each Keep and Skip pair together. **Just kept** shows saving until the decision commits, then offers the next available action for that recording. A failed save leaves a decision to retry.
4. **Transcript** or **More → Notes** uses the task area. **Save clip** opens the saved excerpt for its exact audio revision. Return takes the listener back to the task and its scroll position. If the saved note changes during editing, compare it with the draft before reapplying.
5. Use **Control-Command-S** to reach destinations and playlists at any width. Settings closes back to the previous task. A sync hold opens Library & Sync for review. Opening the section does not approve a change.

### Native reference images

| Mac surface | Light | Dark |
| --- | --- | --- |
| Compact queue | [Minimum](../../WiltedMacTests/__Snapshots__/WiltedPixelSnapshotTests/testRealSizeLarderHeaderPixelBaselines.mac-shell-larder-real-size-minimum-light.png) | [Minimum](../../WiltedMacTests/__Snapshots__/WiltedPixelSnapshotTests/testRealSizeLarderHeaderPixelBaselines.mac-shell-larder-real-size-minimum-dark.png) |
| Wide queue | [Full](../../WiltedMacTests/__Snapshots__/WiltedPixelSnapshotTests/testRealSizeLarderHeaderPixelBaselines.mac-shell-larder-real-size-full-light.png) | [Full](../../WiltedMacTests/__Snapshots__/WiltedPixelSnapshotTests/testRealSizeLarderHeaderPixelBaselines.mac-shell-larder-real-size-full-dark.png) |
| Inbox | [Feeds](../../WiltedMacTests/__Snapshots__/WiltedPixelSnapshotTests/testFeedsRowPixelBaselines.mac-shell-feeds-row-light.png) | [Feeds](../../WiltedMacTests/__Snapshots__/WiltedPixelSnapshotTests/testFeedsRowPixelBaselines.mac-shell-feeds-row-dark.png) |
| Transcript | [Reader](../../WiltedMacTests/__Snapshots__/WiltedPixelSnapshotTests/testNowPlayingPanePixelBaselines.mac-shell-now-playing-pane-light.png) | [Reader](../../WiltedMacTests/__Snapshots__/WiltedPixelSnapshotTests/testNowPlayingPanePixelBaselines.mac-shell-now-playing-pane-dark.png) |
| Chapters | [More](../../WiltedMacTests/__Snapshots__/WiltedPixelSnapshotTests/testPlayerChaptersPixelBaselines.mac-shell-player-chapters-light.png) | [More](../../WiltedMacTests/__Snapshots__/WiltedPixelSnapshotTests/testPlayerChaptersPixelBaselines.mac-shell-player-chapters-dark.png) |

## iPhone

1. Larder, New and Notebook share one player. Compact controls keep both held skips and Save clip within reach. Expand for transcript, chapters, speed and cut feedback.
2. The listening area shows local playback, an offer from the Mac or the requested transfer. A tap requests a handoff. Cancel keeps the local selection. Finishing an earlier request after selecting something else never takes over the new selection.
3. New shows 25 decisions at a time. The phone queues each decision for the Mac and leaves preparation there. Notebook keeps dirty text through refresh, with a choice of accepting the incoming note or reapplying the draft.
4. At 320 and 390 points, keep the first waiting Play button above the tabs. During note editing, give the field and insertion point priority over the saved excerpt. Use the real controls in the mounted tab tests for both sizes.
