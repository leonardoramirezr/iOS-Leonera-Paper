import Foundation
import Observation

/// Followed YouTube channels, kept in Application Support/channels.json, and the queue that
/// summarizes their latest videos.
///
/// The queue takes one video at a time, the newest first. Two at once would not finish sooner:
/// what runs out is the quota of the APIs (Groq limits the seconds of audio per hour and per day,
/// and the free tiers of the language models a few requests per minute), and YouTube blocks
/// addresses that download without a break. When a limit is reached the queue pauses for as long as
/// the API asks and then goes on, also after the app is closed and opened again.
@MainActor
@Observable
final class ChannelStore {
    /// The video that is being summarized.
    struct Work: Equatable {
        var channelID: String
        var videoID: String
        var status: String
    }

    struct Pause: Codable, Equatable {
        var until: Date
        var reason: String
        /// Limits last until their time. Anything else, such as a lost connection, ends when the
        /// app is opened again.
        var isLimit: Bool
    }

    enum VideoState {
        case ready(Article)
        case working(String)
        case queued
        case failed(YouTubeChannel.Failure)
        /// Its summary was deleted, or the user skipped it.
        case skipped
    }

    private struct Item {
        var channelID: String
        var summaryLength: SummaryLength
        var video: ChannelVideo
    }

    private struct SavedState: Codable {
        var channels: [YouTubeChannel]
        var pause: Pause?
    }

    /// What an error means for the queue.
    private enum Reaction {
        /// Every video would fail: wait for the user (a key, a model, the account's balance).
        case stop
        /// `blamesVideo` when the cause may be the video itself, so that it cannot hold up the rest.
        case pause(seconds: Double?, reason: String, isLimit: Bool, blamesVideo: Bool)
        /// Only this video fails. `counts` is false when trying again later is expected.
        case fail(counts: Bool)
    }

    /// yt-dlp recommends 5 to 10 seconds between videos to stay under YouTube's limit.
    private static let videoInterval: TimeInterval = 8
    /// YouTube keeps each feed for 15 minutes, so checking it more often finds nothing new.
    private static let checkInterval: TimeInterval = 5 * 60
    /// After this many failures a video waits for the user.
    private static let maxAttempts = 3
    /// Shortest pause after each limit or lost connection in a row.
    private static let pauses: [TimeInterval] = [60, 5 * 60, 15 * 60, 60 * 60]

    private(set) var channels: [YouTubeChannel] = []
    private(set) var current: Work?
    private(set) var pause: Pause?
    /// Why the queue stopped until the user does something.
    private(set) var stopReason: String?
    /// Channels whose latest videos are being looked up.
    private(set) var checking: Set<String> = []
    private(set) var checkErrors: [String: String] = [:]

    @ObservationIgnored weak var library: Library?
    @ObservationIgnored weak var youtube: YouTubeSettings?
    @ObservationIgnored private let fileURL: URL
    @ObservationIgnored private var isRunning = false
    @ObservationIgnored private var importTask: Task<Article, Error>?
    /// When the next video can start.
    @ObservationIgnored private var nextStart = Date.distantPast
    @ObservationIgnored private var pausesInARow = 0
    @ObservationIgnored private var failuresInARow = 0
    /// Pauses that each video may have caused.
    @ObservationIgnored private var pausesByVideo: [String: Int] = [:]

    init(fileManager: FileManager = .default) {
        let support = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? fileManager.createDirectory(at: support, withIntermediateDirectories: true)
        fileURL = support.appendingPathComponent("channels.json")
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        if let data = try? Data(contentsOf: fileURL), let state = try? decoder.decode(SavedState.self, from: data) {
            channels = state.channels
            pause = state.pause
        }
    }

    func channel(id: String) -> YouTubeChannel? {
        channels.first { $0.id == id }
    }

    func state(of video: ChannelVideo, in channel: YouTubeChannel) -> VideoState {
        if let article = library?.article(videoID: video.id) { return .ready(article) }
        if let current, current.videoID == video.id { return .working(current.status) }
        if let job = library?.runningJob(forVideo: video.id) { return .working(job.status) }
        if let failure = channel.failures[video.id] { return .failed(failure) }
        return channel.settledIDs.contains(video.id) ? .skipped : .queued
    }

    /// How many of the videos that count already have a summary.
    func readyCount(in channel: YouTubeChannel) -> Int {
        channel.latestVideos.filter { library?.article(videoID: $0.id) != nil }.count
    }

    /// Videos waiting for their turn.
    var pendingCount: Int { pendingItems().count }

    // MARK: - Channels

    /// Follows a channel, or changes the options of one that is already followed, and starts with
    /// its latest videos.
    func save(_ found: ChannelFeed.Channel, videoCount: Int, summaryLength: SummaryLength) {
        if let index = index(of: found.id) {
            channels[index].title = found.title
            channels[index].avatarURL = found.avatarURL
            channels[index].videoCount = videoCount
            channels[index].summaryLength = summaryLength
        } else {
            channels.insert(YouTubeChannel(id: found.id, title: found.title, avatarURL: found.avatarURL,
                                           videoCount: videoCount, summaryLength: summaryLength, addedAt: Date()), at: 0)
        }
        persist()
        Task { await refresh(found.id) }
    }

    func delete(_ channel: YouTubeChannel, keepingSummaries: Bool) {
        channels.removeAll { $0.id == channel.id }
        checkErrors[channel.id] = nil
        persist()
        if current?.channelID == channel.id { importTask?.cancel() }
        for video in channel.videos { discardWork(for: video.id) }
        library?.removeChannel(channel.id, keepingSummaries: keepingSummaries)
    }

    func move(from source: IndexSet, to destination: Int) {
        channels.move(fromOffsets: source, toOffset: destination)
        persist()
    }

    // MARK: - Latest videos

    /// Called every time the app is opened or comes back to the foreground.
    func appDidOpen() {
        stopReason = nil
        if let pause, !pause.isLimit { resume() }
        Task { await refreshAll() }
    }

    /// Goes on with the queue and looks up the latest videos of the channels: all of them with
    /// `force`, or else the ones that were not checked in the last few minutes.
    func refreshAll(force: Bool = false) async {
        runQueue()
        for id in channels.map(\.id) {
            // Read again on every turn: another call may have checked it meanwhile.
            guard let channel = channel(id: id),
                  force || Date().timeIntervalSince(channel.checkedAt ?? .distantPast) > Self.checkInterval else { continue }
            await refresh(id)
        }
    }

    /// Looks up the latest videos of one channel now.
    func refresh(_ channelID: String) async {
        guard index(of: channelID) != nil, checking.insert(channelID).inserted else { return }
        defer { checking.remove(channelID) }
        do {
            let videos = try await ChannelFeed.latestVideos(channelID: channelID)
            // The channel may have been deleted meanwhile.
            guard let index = index(of: channelID) else { return }
            let gone = Set(channels[index].videos.map(\.id)).subtracting(videos.map(\.id))
            for id in gone {
                channels[index].failures[id] = nil
                discardWork(for: id)
            }
            channels[index].videos = videos
            channels[index].checkedAt = Date()
            checkErrors[channelID] = nil
            persist()
        } catch {
            checkErrors[channelID] = error.localizedDescription
        }
        runQueue()
    }

    // MARK: - Queue

    /// Goes on without waiting for the end of a pause.
    func resume() {
        pause = nil
        stopReason = nil
        pausesInARow = 0
        nextStart = .distantPast
        persist()
        runQueue()
    }

    /// Summarizes a video that failed or was skipped.
    func retry(_ video: ChannelVideo, in channel: YouTubeChannel) {
        guard let index = index(of: channel.id) else { return }
        channels[index].failures[video.id] = nil
        channels[index].settledIDs.remove(video.id)
        stopReason = nil
        persist()
        runQueue()
    }

    /// Leaves a video without a summary, for example a long one that would use up the quota.
    func skip(_ video: ChannelVideo, in channel: YouTubeChannel) {
        guard let index = index(of: channel.id) else { return }
        channels[index].failures[video.id] = nil
        channels[index].settledIDs.insert(video.id)
        persist()
        if current?.videoID == video.id {
            importTask?.cancel()
        } else {
            discardWork(for: video.id)
        }
    }

    private func runQueue() {
        guard !isRunning, stopReason == nil, youtube?.canSummarizeVideos == true, !pendingItems().isEmpty else { return }
        isRunning = true
        Task { await processQueue() }
    }

    private func processQueue() async {
        defer { isRunning = false }
        while stopReason == nil, youtube?.canSummarizeVideos == true, !pendingItems().isEmpty {
            let wait = max(pause?.until ?? .distantPast, nextStart).timeIntervalSinceNow
            if wait > 0 {
                // Short naps, so that `resume` and changes to the list take effect soon.
                try? await Task.sleep(nanoseconds: UInt64(min(wait, 2) * 1_000_000_000))
                continue
            }
            if pause != nil {
                pause = nil
                persist()
            }
            guard let item = nextItem() else { return }
            await summarize(item)
            nextStart = Date().addingTimeInterval(Self.videoInterval)
        }
    }

    /// Videos without a summary that can be tried now.
    private func pendingItems() -> [Item] {
        guard let library else { return [] }
        let now = Date()
        return channels.flatMap { channel in
            channel.latestVideos
                .filter { video in
                    if let failure = channel.failures[video.id],
                       failure.attempts >= Self.maxAttempts || failure.retryAt > now { return false }
                    return !channel.settledIDs.contains(video.id)
                        && library.article(videoID: video.id) == nil
                        && library.runningJob(forVideo: video.id) == nil
                }
                .map { Item(channelID: channel.id, summaryLength: channel.summaryLength, video: $0) }
        }
    }

    /// A video that was left halfway or, if there is none, the newest one.
    private func nextItem() -> Item? {
        let items = pendingItems()
        if let started = items.first(where: { YouTubeImporter.hasWorkFiles(forVideo: $0.video.id) }) { return started }
        var newest = items.first
        for item in items.dropFirst()
        where item.video.published ?? .distantPast > newest?.video.published ?? .distantPast {
            newest = item
        }
        return newest
    }

    private func summarize(_ item: Item) async {
        guard let library else { return }
        let videoID = item.video.id
        current = Work(channelID: item.channelID, videoID: videoID, status: "Preparando…")
        let task = Task {
            try await library.importChannelVideo(videoID, channelID: item.channelID,
                                                 summaryLength: item.summaryLength) { [weak self] status in
                guard self?.current?.videoID == videoID else { return }
                self?.current?.status = status
            }
        }
        importTask = task
        let result = await task.result
        importTask = nil
        current = nil

        guard let index = index(of: item.channelID), !channels[index].settledIDs.contains(videoID) else {
            // The channel was deleted or the video skipped meanwhile.
            if case .success(let article) = result { library.delete(article) }
            YouTubeImporter.discardWorkFiles(forVideo: videoID)
            return
        }
        switch result {
        case .success:
            channels[index].settledIDs.insert(videoID)
            channels[index].failures[videoID] = nil
            pausesByVideo[videoID] = nil
            pausesInARow = 0
            failuresInARow = 0
        case .failure(let error):
            handle(error, videoID: videoID, channelIndex: index)
        }
        persist()
    }

    private func handle(_ error: Error, videoID: String, channelIndex: Int) {
        switch Self.reaction(to: error) {
        case .stop:
            stopReason = error.localizedDescription
        case .pause(let seconds, let reason, let isLimit, let blamesVideo):
            startPause(atLeast: seconds, reason: reason, isLimit: isLimit)
            guard blamesVideo else { return }
            pausesByVideo[videoID, default: 0] += 1
            if pausesByVideo[videoID, default: 0] >= Self.maxAttempts {
                pausesByVideo[videoID] = nil
                recordFailure(error, videoID: videoID, channelIndex: channelIndex, counts: true)
            }
        case .fail(let counts):
            recordFailure(error, videoID: videoID, channelIndex: channelIndex, counts: counts)
            guard counts else { return }
            failuresInARow += 1
            if failuresInARow >= 3 {
                // Something that affects every video, such as a change in YouTube: stop spending
                // quota on the rest of the list.
                failuresInARow = 0
                startPause(atLeast: 30 * 60, reason: "Fallaron varios vídeos seguidos.", isLimit: true)
            }
        }
    }

    private func recordFailure(_ error: Error, videoID: String, channelIndex: Int, counts: Bool) {
        let attempts = (channels[channelIndex].failures[videoID]?.attempts ?? 0) + (counts ? 1 : 0)
        channels[channelIndex].failures[videoID] = YouTubeChannel.Failure(
            message: error.localizedDescription, attempts: attempts,
            retryAt: Date().addingTimeInterval(3600 * Double(max(attempts, 1))))
    }

    private func startPause(atLeast seconds: Double?, reason: String, isLimit: Bool) {
        // The wait that the API asks for can be too short: Gemini's is a few seconds even when the
        // quota of the day is used up.
        let shortest = Self.pauses[min(pausesInARow, Self.pauses.count - 1)]
        pausesInARow += 1
        let wait = min(max(seconds ?? 0, shortest), 24 * 3600)
        pause = Pause(until: Date().addingTimeInterval(wait), reason: reason, isLimit: isLimit)
    }

    private static func reaction(to error: Error) -> Reaction {
        switch error {
        case let error as AIServiceError:
            switch error.status {
            case 401, 402, 403, 404:
                return .stop
            case 429:
                return .pause(seconds: error.retryAfter, reason: "\(error.service): se alcanzó el límite de uso.",
                              isLimit: true, blamesVideo: false)
            case 500...599:
                return .pause(seconds: error.retryAfter, reason: "\(error.service) no responde ahora.",
                              isLimit: false, blamesVideo: true)
            default:
                return .fail(counts: true)
            }
        case YouTubeImportError.missingGroqKey, YouTubeImportError.missingSummaryKey,
             YouTubeImportError.incompleteSummarySettings:
            return .stop
        case YouTubeError.liveStream:
            return .fail(counts: false)
        case YouTubeError.blocked, YouTubeError.httpStatus:
            return .pause(seconds: 15 * 60, reason: "YouTube rechaza las descargas por ahora.",
                          isLimit: true, blamesVideo: true)
        case YouTubeError.unavailable(let reason) where reason.contains("not a bot") || reason.contains("try again later"):
            return .pause(seconds: 15 * 60, reason: "YouTube limita las descargas por ahora.",
                          isLimit: true, blamesVideo: false)
        case let error as URLError:
            // These happen without a network or when iOS suspends the app, whatever the video is.
            let isOffline = [.notConnectedToInternet, .networkConnectionLost, .dataNotAllowed,
                             .internationalRoamingOff].contains(error.code)
            return .pause(seconds: nil, reason: "Se perdió la conexión.", isLimit: false, blamesVideo: !isOffline)
        default:
            return .fail(counts: true)
        }
    }

    // MARK: - Storage

    private func index(of channelID: String) -> Int? {
        channels.firstIndex { $0.id == channelID }
    }

    /// Deletes what an unfinished attempt left, unless the video is being summarized now.
    private func discardWork(for videoID: String) {
        guard current?.videoID != videoID, library?.runningJob(forVideo: videoID) == nil else { return }
        YouTubeImporter.discardWorkFiles(forVideo: videoID)
    }

    private func persist() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(SavedState(channels: channels, pause: pause)) else { return }
        try? data.write(to: fileURL, options: .atomic)
    }
}
