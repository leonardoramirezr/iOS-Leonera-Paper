import SwiftUI

/// Followed YouTube channels. Each one opens the summaries of its latest videos.
struct ChannelsView: View {
    @Environment(ChannelStore.self) private var store
    @Environment(Library.self) private var library
    @Environment(\.openURL) private var openURL

    @State private var showsAdd = false
    @State private var editing: YouTubeChannel?
    @State private var deleting: YouTubeChannel?

    var body: some View {
        NavigationStack {
            List {
                ChannelQueueStatus()
                Section {
                    ForEach(store.channels) { channel in
                        NavigationLink(value: channel.id) {
                            ChannelRow(channel: channel)
                        }
                        .contextMenu {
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
                            Button(role: .destructive) {
                                deleting = channel
                            } label: {
                                Label("Eliminar", systemImage: "trash")
                            }
                        }
                        .swipeActions(edge: .trailing) {
                            // Without the destructive role: the row must stay until it is confirmed.
                            Button {
                                deleting = channel
                            } label: {
                                Label("Eliminar", systemImage: "trash")
                            }
                            .tint(.red)
                            Button {
                                editing = channel
                            } label: {
                                Label("Editar", systemImage: "pencil")
                            }
                            .tint(.blue)
                        }
                    }
                    .onMove { store.move(from: $0, to: $1) }
                }
            }
            .listStyle(.plain)
            .navigationTitle("Canales")
            .navigationDestination(for: String.self) { id in
                ChannelView(channelID: id)
            }
            .navigationDestination(for: UUID.self) { id in
                if let article = library.article(id: id) {
                    ReaderView(article: article, library: library)
                } else {
                    ContentUnavailableView("Artículo no encontrado", systemImage: "doc.questionmark")
                }
            }
            .refreshable {
                // In a task of its own: SwiftUI cancels this one when the list changes.
                await Task { await store.refreshAll(force: true) }.value
            }
            // Not with `.task`, which would cancel the requests when the user leaves the tab.
            .onAppear { Task { await store.refreshAll() } }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if !store.channels.isEmpty { EditButton() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showsAdd = true
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("Añadir canal")
                }
            }
            .overlay {
                if store.channels.isEmpty {
                    ContentUnavailableView {
                        Label("Sin canales", systemImage: "play.rectangle.on.rectangle")
                    } description: {
                        Text("Añade un canal de YouTube y sus últimos vídeos se resumirán solos cada vez que abras la app.")
                    } actions: {
                        Button("Añadir canal") { showsAdd = true }
                            .buttonStyle(.borderedProminent)
                    }
                }
            }
            .sheet(isPresented: $showsAdd) {
                ChannelEditorView()
            }
            .sheet(item: $editing) { channel in
                ChannelEditorView(channel: channel)
            }
            .confirmationDialog("Eliminar canal", isPresented: isDeleting, titleVisibility: .visible, presenting: deleting) { channel in
                Button("Eliminar canal y resúmenes", role: .destructive) {
                    store.delete(channel, keepingSummaries: false)
                }
                Button("Eliminar solo el canal") {
                    store.delete(channel, keepingSummaries: true)
                }
            } message: { channel in
                Text("«\(channel.title)» dejará de actualizarse. Si eliminas solo el canal, sus resúmenes pasan al archivo de artículos.")
            }
        }
    }

    private var isDeleting: Binding<Bool> {
        Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })
    }
}

private struct ChannelRow: View {
    @Environment(ChannelStore.self) private var store
    let channel: YouTubeChannel

    var body: some View {
        HStack(spacing: 12) {
            ChannelAvatar(url: channel.avatarURL, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(channel.title)
                    .font(.headline)
                    .lineLimit(2)
                Text("Últimos \(channel.videoCount) vídeos · Resumen \(channel.summaryLength.title.lowercased())")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                progress
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 0)
            if store.checking.contains(channel.id) || store.current?.channelID == channel.id {
                ProgressView()
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var progress: some View {
        if let current = store.current, current.channelID == channel.id {
            Text(current.status)
        } else if let error = store.checkErrors[channel.id] {
            Text(error)
        } else if !channel.videos.isEmpty {
            Text("\(store.readyCount(in: channel)) de \(channel.latestVideos.count) resumidos")
        }
    }
}

/// Round picture of a channel, with a placeholder while it loads or if it fails.
struct ChannelAvatar: View {
    let url: URL?
    var size: CGFloat = 44

    var body: some View {
        AsyncImage(url: url) { phase in
            if let image = phase.image {
                image.resizable().scaledToFill()
            } else {
                Image(systemName: "play.rectangle.fill")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.secondary.opacity(0.12))
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .accessibilityHidden(true)
    }
}

/// Why the queue is not moving, when it is not: missing keys, a limit or an error of the account.
struct ChannelQueueStatus: View {
    @Environment(ChannelStore.self) private var store
    @Environment(YouTubeSettings.self) private var youtube

    var body: some View {
        if store.pendingCount > 0 {
            if !youtube.canSummarizeVideos {
                Section {
                    Label("Para resumir los vídeos, añade las claves de Groq y de \(youtube.summaryProvider.name) en Ajustes › Resúmenes de YouTube.",
                          systemImage: "key")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
            } else if let reason = store.stopReason {
                notice(reason, systemImage: "exclamationmark.triangle", action: "Reintentar")
            } else if let pause = store.pause {
                notice("\(pause.reason) \(store.pendingCount) en cola; se reanuda: \(time(pause.until)).",
                       systemImage: "pause.circle", action: "Continuar ahora")
            }
        }
    }

    private func notice(_ text: String, systemImage: String, action: String) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                Label(text, systemImage: systemImage)
                Button(action) { store.resume() }
                    .buttonStyle(.borderless)
            }
            .font(.footnote)
        }
    }

    private func time(_ date: Date) -> String {
        Calendar.current.isDateInToday(date)
            ? date.formatted(.dateTime.hour().minute())
            : date.formatted(.dateTime.weekday(.wide).hour().minute())
    }
}
