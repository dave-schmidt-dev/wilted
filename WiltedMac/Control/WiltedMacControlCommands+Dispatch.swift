import Foundation

#if canImport(WiltedProducer)
import WiltedProducer

extension WiltedMacControlCommands {
    func resolveFeed(_ query: String) -> WiltedMacSubscription? {
        if let byID = model.subscriptions.first(where: { $0.id == query }) {
            return byID
        }
        return model.subscriptions.first(where: { $0.feedURL.absoluteString == query })
    }

    func runEpisodeOrPlayback(
        _ request: WiltedMacControlRequest,
        store: LocalLibraryStore
    ) async -> WiltedMacControlResponse {
        switch request {
        case .status:
            return await runStatus()
        case let .episodes(feed, state, search, limit):
            return await runEpisodes(feed: feed, state: state, search: search, limit: limit)
        case let .download(episode):
            return await runDownload(episode: episode)
        case let .prepare(episode):
            return await runPrepare(episode: episode)
        case let .prepareAgain(episode):
            return await runPrepareAgain(episode: episode)
        case let .cancel(episode):
            return await runCancel(episode: episode)
        case let .remove(episode, confirm):
            return await runRemove(episode: episode, confirm: confirm, store: store)
        case let .play(episode):
            return await runPlay(episode: episode)
        case .pause:
            return await runPause()
        case .rewind:
            return await runRewind()
        case .forward:
            return await runForward()
        case .next:
            return await runNext()
        case .previous:
            return await runPrevious()
        case let .seek(seconds):
            return await runSeek(seconds: seconds)
        default:
            return .error(.failed, "Unsupported command.")
        }
    }
}
#endif
