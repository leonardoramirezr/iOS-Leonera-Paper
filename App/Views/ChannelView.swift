import SwiftUI

/// The latest videos of a channel with their summaries, and the earlier summaries below.
struct ChannelView: View {
    @Environment(ChannelStore.self) private var store
    @Environment(Library.self) private var library
    @Environment(DriveSync.self) private var drive
    @Environment(\.openURL) private var openURL

    let channelID: String
    @State private var editing: YouTubeChannel?

    var body: some View {
        if let channel = store.channel(id: channelID) {
            list(of: channel)
        } else {
            ContentUnavailableView("Canal eliminado", systemImage: "play.rectangle.on.rectangle")
        }
    }

    private func list(of channel: YouTubeChannel) -> some View {
        List {
            ChannelQueueStatus()
            Section {
                ForEach(channel.latestVideos) { video in
                    row(for: video, in: channel)
                }
            } header: {
                Text("Últimos \(channel.videoCount) vídeos")
            } footer: {
                if let error = store.checkErrors[channel.id] {
                    Text(error).foregroundStyle(.orange)
                }
            }
            let earlier = earlierArticles(of: channel)
            if !earlier.isEmpty {
                Section("Anteriores") {
                    ForEach(earlier) { article in
                        articleRow(article)
                    }
                }
            }
        }
        .listStyle(.plain)
        .navigationTitle(channel.title)
        .navigationBarTitleDisplayMode(.inline)
        .refreshable {
            // In a task of its own: SwiftUI cancels this one when the list changes.
            await Task { await store.refresh(channelID) }.value
        }
        .overlay {
            if channel.videos.isEmpty && store.checking.contains(channel.id) {
                ProgressView("Buscando los últimos vídeos…")
            }
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button {
                        editing = channel
                    } label: {
                        Label("Editar", systemImage: "pencil")
                    }
                    Button {
                        openURL(channel.url)
                    } label: {
                        Label("Ver en YouTube", systemImage: "play.rectangle")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
                .accessibilityLabel("Opciones del canal")
            }
        }
        .sheet(item: $editing) { channel in
            ChannelEditorView(channel: channel)
        }
    }

    /// Summaries of videos that are no longer among the latest ones.
    private func earlierArticles(of channel: YouTubeChannel) -> [Article] {
        let latest = Set(channel.latestVideos.map(\.id))
        return library.articles(channelID: channel.id).filter { !latest.contains($0.videoID ?? "") }
    }

    @ViewBuilder
    private func row(for video: ChannelVideo, in channel: YouTubeChannel) -> some View {
        let state = store.state(of: video, in: channel)
        if case .ready(let article) = state {
            articleRow(article)
        } else {
            PendingVideoRow(video: video, state: state) { store.retry(video, in: channel) }
                .contextMenu {
                    Button {
                        openURL(YouTubeLink.watchURL(for: video.id))
                    } label: {
                        Label("Ver en YouTube", systemImage: "play.rectangle")
                    }
                }
                .swipeActions(edge: .trailing) {
                    if state.canSkip {
                        Button {
                            store.skip(video, in: channel)
                        } label: {
                            Label("Omitir", systemImage: "forward.end")
                        }
                        .tint(.orange)
                    }
                }
        }
    }

    private func articleRow(_ article: Article) -> some View {
        NavigationLink(value: article.id) {
            ArticleRow(article: article, imageFolder: library.folderURL(for: article))
        }
        .contextMenu {
            ShareLink(item: library.markdownURL(for: article)) {
                Label("Compartir Markdown", systemImage: "square.and.arrow.up")
            }
            if let source = article.sourceURL {
                Button {
                    openURL(source)
                } label: {
                    Label("Ver en YouTube", systemImage: "play.rectangle")
                }
            }
            if drive.isConnected {
                Button {
                    library.uploadToDrive(article)
                } label: {
                    Label(article.drive == nil ? "Subir a Google Drive" : "Actualizar en Google Drive",
                          systemImage: "icloud.and.arrow.up")
                }
            }
            Button(role: .destructive) {
                library.delete(article)
            } label: {
                Label("Eliminar", systemImage: "trash")
            }
        }
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            Button(role: .destructive) {
                library.delete(article)
            } label: {
                Label("Eliminar", systemImage: "trash")
            }
        }
    }
}

/// A video whose summary is not ready: waiting, in progress, failed or skipped.
private struct PendingVideoRow: View {
    let video: ChannelVideo
    let state: ChannelStore.VideoState
    let summarize: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(video.title)
                    .font(.headline)
                    .foregroundStyle(.secondary)
                    .lineLimit(3)
                if let published = video.published {
                    Text(published, format: .dateTime.day().month(.abbreviated).year())
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                status
                    .font(.caption)
            }
            Spacer(minLength: 0)
            AsyncImage(url: video.thumbnailURL) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                Color.secondary.opacity(0.12)
            }
            .frame(width: 72, height: 72)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .opacity(0.6)
            .accessibilityHidden(true)
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var status: some View {
        switch state {
        case .ready:
            EmptyView()
        case .working(let text):
            HStack(spacing: 6) {
                ProgressView().controlSize(.small)
                Text(text)
            }
        case .queued:
            Label("En cola", systemImage: "clock")
                .foregroundStyle(.secondary)
        case .failed(let failure):
            Label(failure.message, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .lineLimit(4)
            Button("Reintentar", action: summarize)
                .buttonStyle(.borderless)
        case .skipped:
            Button("Resumir", action: summarize)
                .buttonStyle(.borderless)
        }
    }
}

private extension ChannelStore.VideoState {
    var canSkip: Bool {
        switch self {
        case .working, .queued, .failed: return true
        case .ready, .skipped: return false
        }
    }
}
