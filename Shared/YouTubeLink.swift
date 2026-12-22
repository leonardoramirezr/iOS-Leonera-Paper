import Foundation

/// Recognizes links to YouTube videos and turns them into one canonical URL, so the same
/// video shared as `youtu.be/…`, `/shorts/…` or `watch?v=…&si=…` is detected as a duplicate.
/// It also tells links to channels apart.
enum YouTubeLink {
    /// The 11-character video ID in `url`, or nil when it is not a link to a YouTube video.
    static func videoID(from url: URL) -> String? {
        guard let host = webHost(of: url) else { return nil }
        let parts = url.pathComponents.filter { $0 != "/" }

        var candidate: String?
        if host == "youtu.be" {
            candidate = parts.first
        } else if isYouTube(url) || host == "youtube-nocookie.com" {
            if parts == ["watch"] {
                candidate = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first { $0.name == "v" }?.value
            } else if parts.count >= 2, ["shorts", "live", "embed", "v", "e"].contains(parts[0]) {
                candidate = parts[1]
            }
        }
        guard let id = candidate, isValidID(id) else { return nil }
        return id
    }

    static func isVideo(_ url: URL) -> Bool {
        videoID(from: url) != nil
    }

    /// Whether `url` is a page of YouTube's website.
    static func isYouTube(_ url: URL) -> Bool {
        guard let host = webHost(of: url) else { return false }
        return host == "youtube.com" || host.hasSuffix(".youtube.com")
    }

    /// Whether `url` is a link to a channel: `/@handle`, `/channel/UC…`, `/c/name` or `/user/name`.
    static func isChannel(_ url: URL) -> Bool {
        guard isYouTube(url) else { return false }
        let parts = url.pathComponents.filter { $0 != "/" }
        guard let first = parts.first else { return false }
        return (first.hasPrefix("@") && first.count > 1) || (parts.count >= 2 && ["channel", "c", "user"].contains(first))
    }

    /// `https://www.youtube.com/watch?v=<id>` for any YouTube video link, nil for other links.
    static func canonicalURL(for url: URL) -> URL? {
        videoID(from: url).map(watchURL(for:))
    }

    static func watchURL(for id: String) -> URL {
        URL(string: "https://www.youtube.com/watch?v=\(id)")!
    }

    /// «1:02:03» or «2:03».
    static func formatDuration(_ seconds: Int) -> String {
        let hours = seconds / 3600
        let minutes = seconds / 60 % 60
        let rest = seconds % 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, rest)
            : String(format: "%d:%02d", minutes, rest)
    }

    /// The host of an `http` or `https` link, in lowercase and without `www.`.
    private static func webHost(of url: URL) -> String? {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host?.lowercased() else { return nil }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    static func isValidID(_ id: String) -> Bool {
        id.count == 11 && id.unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_")
        }
    }
}
