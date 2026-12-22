import Foundation

enum ChannelFeedError: LocalizedError {
    case notAChannel
    case noVideos
    case httpStatus(Int)
    case badResponse

    var errorDescription: String? {
        switch self {
        case .notAChannel: return "No se encontró ningún canal de YouTube en ese enlace."
        case .noVideos: return "El canal no tiene vídeos para resumir (los Shorts no se incluyen)."
        case .httpStatus(let code): return "YouTube respondió con el error HTTP \(code)."
        case .badResponse: return "YouTube devolvió una respuesta inesperada."
        }
    }
}

/// Finds a YouTube channel from a link and lists its latest videos. It needs no API key: the list
/// is the channel's public RSS feed, and InnerTube (the API of YouTube's own website) does the rest.
enum ChannelFeed {
    struct Channel: Equatable, Sendable {
        /// Channel ID (`UC…`).
        var id: String
        var title: String
        var avatarURL: URL?
    }

    private static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 15_7_3) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"
    /// InnerTube client of the YouTube website. YouTube accepts old versions of it.
    private static let webClientVersion = "2.20261218.00.00"

    // MARK: - Channel

    /// The channel behind `url`: a link to the channel, with any of the forms YouTube uses
    /// (`/@handle`, `/channel/UC…`, `/c/name`, `/user/name`), or to one of its videos.
    static func channel(at url: URL) async throws -> Channel {
        var url = url
        if let video = YouTubeLink.canonicalURL(for: url) {
            url = try await channelURL(ofVideo: video)
        }
        guard YouTubeLink.isYouTube(url) else { throw ChannelFeedError.notAChannel }

        let resolved = try await innerTube("navigation/resolve_url", ["url": url.absoluteString])
        let browse = (resolved["endpoint"] as? [String: Any])?["browseEndpoint"] as? [String: Any]
        // Playlists and other pages are browse endpoints too; only channel IDs start with «UC».
        guard let id = browse?["browseId"] as? String, isChannelID(id) else { throw ChannelFeedError.notAChannel }

        let page = try await innerTube("browse", ["browseId": id])
        guard let metadata = (page["metadata"] as? [String: Any])?["channelMetadataRenderer"] as? [String: Any],
              let title = metadata["title"] as? String, !title.isEmpty else { throw ChannelFeedError.notAChannel }
        let thumbnails = (metadata["avatar"] as? [String: Any])?["thumbnails"] as? [[String: Any]] ?? []
        // The address holds the size in pixels: 900 is far more than the list needs.
        let avatar = (thumbnails.last?["url"] as? String)?.replacingOccurrences(of: "=s900-", with: "=s176-")
        return Channel(id: id, title: title, avatarURL: avatar.flatMap(URL.init(string:)))
    }

    /// The address of the channel that published a video, from YouTube's oEmbed data.
    private static func channelURL(ofVideo video: URL) async throws -> URL {
        var components = URLComponents(string: "https://www.youtube.com/oembed")!
        components.queryItems = [URLQueryItem(name: "format", value: "json"),
                                 URLQueryItem(name: "url", value: video.absoluteString)]
        let json = try object(in: try await load(URLRequest(url: components.url!, timeoutInterval: 30)))
        guard let author = (json["author_url"] as? String).flatMap(URL.init(string:)) else {
            throw ChannelFeedError.notAChannel
        }
        return author
    }

    // MARK: - Videos

    /// The latest videos of a channel, newest first and 15 at most, without Shorts.
    static func latestVideos(channelID: String) async throws -> [ChannelVideo] {
        // «UULF» + the ID without «UC» is the playlist behind the channel's Videos tab: no Shorts
        // and no live streams.
        let playlistID = "UULF" + channelID.dropFirst(2)
        if let entries = try await feed("playlist_id", playlistID), !entries.isEmpty {
            return entries.map(\.video)
        }
        // That playlist does not exist when the channel only streams or only has Shorts: its
        // general feed has the streams, with links that tell the Shorts apart.
        if let entries = try await feed("channel_id", channelID) {
            let videos = entries.filter { !$0.isShort }.map(\.video)
            guard !videos.isEmpty else { throw ChannelFeedError.noVideos }
            return videos
        }
        // YouTube's feeds answer 404 for hours now and then; the website keeps working.
        let videos = playlistVideos(in: try await innerTube("browse", ["browseId": "VL" + playlistID]))
        guard !videos.isEmpty else { throw ChannelFeedError.noVideos }
        return Array(videos.prefix(15))
    }

    /// The entries of one RSS feed, or nil when YouTube does not serve it.
    private static func feed(_ parameter: String, _ value: String) async throws -> [FeedParser.Entry]? {
        let url = URL(string: "https://www.youtube.com/feeds/videos.xml?\(parameter)=\(value)")!
        do {
            return FeedParser.entries(in: try await load(URLRequest(url: url, timeoutInterval: 30)))
        } catch ChannelFeedError.httpStatus {
            return nil
        }
    }

    /// The videos in the InnerTube page of a playlist, which has no exact dates.
    static func playlistVideos(in page: [String: Any]) -> [ChannelVideo] {
        var videos: [ChannelVideo] = []
        func visit(_ value: Any) {
            if let object = value as? [String: Any] {
                if let lockup = object["lockupViewModel"] as? [String: Any] {
                    let metadata = (lockup["metadata"] as? [String: Any])?["lockupMetadataViewModel"] as? [String: Any]
                    if let id = lockup["contentId"] as? String, YouTubeLink.isValidID(id),
                       let title = (metadata?["title"] as? [String: Any])?["content"] as? String {
                        videos.append(ChannelVideo(id: id, title: title, published: nil))
                    }
                } else {
                    object.values.forEach(visit)
                }
            } else if let list = value as? [Any] {
                list.forEach(visit)
            }
        }
        visit(page["contents"] ?? [:])
        return videos
    }

    // MARK: - Requests

    private static func innerTube(_ endpoint: String, _ parameters: [String: Any]) async throws -> [String: Any] {
        var body = parameters
        body["context"] = ["client": ["clientName": "WEB", "clientVersion": webClientVersion, "hl": "en"]]
        var request = URLRequest(url: URL(string: "https://www.youtube.com/youtubei/v1/\(endpoint)?prettyPrint=false")!,
                                 timeoutInterval: 30)
        request.httpMethod = "POST"
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        do {
            return try object(in: try await load(request))
        } catch ChannelFeedError.httpStatus(let code) where code == 400 || code == 404 {
            throw ChannelFeedError.notAChannel
        }
    }

    private static func load(_ request: URLRequest) async throws -> Data {
        var request = request
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw ChannelFeedError.badResponse }
        guard http.statusCode == 200 else { throw ChannelFeedError.httpStatus(http.statusCode) }
        return data
    }

    private static func object(in data: Data) throws -> [String: Any] {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ChannelFeedError.badResponse
        }
        return json
    }

    private static func isChannelID(_ id: String) -> Bool {
        id.count == 24 && id.hasPrefix("UC") && id.dropFirst(2).unicodeScalars.allSatisfy {
            $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_")
        }
    }
}

/// Reads the entries of a YouTube RSS (Atom) feed.
private final class FeedParser: NSObject, XMLParserDelegate {
    struct Entry {
        var video: ChannelVideo
        var isShort: Bool
    }

    private var entries: [Entry] = []
    private var isInEntry = false
    private var text = ""
    private var id: String?
    private var title: String?
    private var published: Date?
    private var isShort = false
    private let dates = ISO8601DateFormatter()

    static func entries(in data: Data) -> [Entry] {
        let reader = FeedParser()
        let parser = XMLParser(data: data)
        parser.delegate = reader
        parser.parse()
        return reader.entries
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes: [String: String] = [:]) {
        text = ""
        if elementName == "entry" {
            isInEntry = true
            id = nil
            title = nil
            published = nil
            isShort = false
        } else if isInEntry, elementName == "link", attributes["href"]?.contains("/shorts/") == true {
            isShort = true
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        text += string
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?) {
        guard isInEntry else { return }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        switch elementName {
        case "yt:videoId": id = value
        case "title": title = value
        case "published": published = dates.date(from: value)
        case "entry":
            isInEntry = false
            if let id, YouTubeLink.isValidID(id) {
                let name = title.flatMap { $0.isEmpty ? nil : $0 } ?? "Vídeo de YouTube"
                entries.append(Entry(video: ChannelVideo(id: id, title: name, published: published), isShort: isShort))
            }
        default: break
        }
    }
}
