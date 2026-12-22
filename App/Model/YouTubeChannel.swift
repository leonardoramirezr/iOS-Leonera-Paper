import Foundation

/// One of the latest videos of a followed channel.
struct ChannelVideo: Identifiable, Codable, Hashable, Sendable {
    /// YouTube video ID.
    var id: String
    var title: String
    /// Nil when the list came from a source without dates (see `ChannelFeed`).
    var published: Date?

    var thumbnailURL: URL? {
        URL(string: "https://i.ytimg.com/vi/\(id)/mqdefault.jpg")
    }
}

/// YouTube channel whose latest videos are summarized without asking anything.
struct YouTubeChannel: Identifiable, Codable, Hashable {
    /// How many of the latest videos can be followed. YouTube's feed lists 15 at most.
    static let videoCounts = [5, 10, 15]

    /// Why a video has no summary yet, and when it can be tried again.
    struct Failure: Codable, Hashable {
        var message: String
        var attempts: Int
        var retryAt: Date
    }

    /// Channel ID (`UC…`).
    var id: String
    var title: String
    var avatarURL: URL?
    /// How many of the latest videos are summarized: one of `videoCounts`.
    var videoCount: Int
    var summaryLength: SummaryLength
    var addedAt: Date
    /// Everything the feed lists, newest first. `latestVideos` holds the ones that count.
    var videos: [ChannelVideo] = []
    var checkedAt: Date?
    /// Videos that are not summarized automatically any more: they were summarized once (so that
    /// deleting a summary does not bring it back) or the user skipped them.
    var settledIDs: Set<String> = []
    /// Failures by video ID.
    var failures: [String: Failure] = [:]

    var latestVideos: [ChannelVideo] {
        Array(videos.prefix(videoCount))
    }

    var url: URL {
        URL(string: "https://www.youtube.com/channel/\(id)")!
    }
}
