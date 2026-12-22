import SwiftUI

/// Adds a YouTube channel or changes its options: how many of its latest videos are summarized and
/// how long the summaries are. They apply to every video from then on, without asking again.
struct ChannelEditorView: View {
    @Environment(ChannelStore.self) private var store
    @Environment(YouTubeSettings.self) private var youtube
    @Environment(\.dismiss) private var dismiss

    private let original: YouTubeChannel?
    private let onSave: () -> Void
    @State private var text: String
    @State private var found: ChannelFeed.Channel?
    @State private var isSearching = false
    @State private var searchError: String?
    @State private var videoCount: Int
    @State private var summaryLength: SummaryLength
    @FocusState private var focused: Bool

    /// - Parameters:
    ///   - channel: the channel to edit, or nil to add one.
    ///   - link: link to the new channel, when it was pasted or shared somewhere else.
    init(channel: YouTubeChannel? = nil, link: URL? = nil, onSave: @escaping () -> Void = {}) {
        original = channel
        self.onSave = onSave
        _text = State(initialValue: link?.absoluteString ?? "")
        _found = State(initialValue: channel.map { ChannelFeed.Channel(id: $0.id, title: $0.title, avatarURL: $0.avatarURL) })
        _videoCount = State(initialValue: channel?.videoCount ?? YouTubeChannel.videoCounts[0])
        _summaryLength = State(initialValue: channel?.summaryLength ?? .medium)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if original == nil {
                        TextField("https://www.youtube.com/@canal", text: $text)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .focused($focused)
                        PasteButton(payloadType: URL.self) { urls in
                            if let url = urls.first { text = url.absoluteString }
                        }
                    }
                    if let found {
                        HStack(spacing: 12) {
                            ChannelAvatar(url: found.avatarURL, size: 44)
                            Text(found.title).font(.headline)
                        }
                    } else if isSearching {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text("Buscando el canal…").foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("Canal")
                } footer: {
                    if let searchError {
                        Text(searchError).foregroundStyle(.orange)
                    } else if original == nil, let found, store.channel(id: found.id) != nil {
                        Text("Ya sigues este canal: al guardar solo cambian sus opciones.")
                    } else if original == nil {
                        Text("El enlace del canal, su @nombre o el enlace de uno de sus vídeos.")
                    }
                }

                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Últimos vídeos")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Picker("Últimos vídeos", selection: $videoCount) {
                            ForEach(YouTubeChannel.videoCounts, id: \.self) { count in
                                Text("\(count)").tag(count)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Tamaño del resumen")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                        Picker("Tamaño del resumen", selection: $summaryLength) {
                            ForEach(SummaryLength.allCases) { length in
                                Text(length.title).tag(length)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        Text(summaryLength.detail)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Resúmenes")
                } footer: {
                    Text("Se resumen de uno en uno, del más nuevo al más antiguo, mientras la app está abierta. Si se alcanza el límite de uso de Groq o del modelo, la cola se pausa y continúa sola después. No se incluyen los Shorts.")
                }

                if !youtube.canSummarizeVideos {
                    Section {
                        Label("Para resumir los vídeos, añade las claves de Groq y de \(youtube.summaryProvider.name) en Ajustes › Resúmenes de YouTube.",
                              systemImage: "key")
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                }
            }
            .navigationTitle(original == nil ? "Añadir canal" : "Editar canal")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancelar") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Guardar", action: save)
                        .disabled(found == nil)
                }
            }
            .task(id: text) { await search() }
            .onAppear { if original == nil && text.isEmpty { focused = true } }
        }
        .presentationDetents([.medium, .large])
    }

    /// The address in the text field. It also takes a name such as «@canal».
    private var url: URL? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return BlogEditorView.webURL(from: trimmed.hasPrefix("@") ? "https://www.youtube.com/\(trimmed)" : trimmed)
    }

    private func search() async {
        guard original == nil else { return }
        found = nil
        searchError = nil
        isSearching = url != nil
        guard let url else { return }
        // Waits until the user stops typing.
        try? await Task.sleep(nanoseconds: 600_000_000)
        guard !Task.isCancelled else { return }
        do {
            let channel = try await ChannelFeed.channel(at: url)
            guard !Task.isCancelled else { return }
            found = channel
            if let followed = store.channel(id: channel.id) {
                videoCount = followed.videoCount
                summaryLength = followed.summaryLength
            }
        } catch {
            guard !Task.isCancelled else { return }
            searchError = error.localizedDescription
        }
        isSearching = false
    }

    private func save() {
        guard let found else { return }
        store.save(found, videoCount: videoCount, summaryLength: summaryLength)
        onSave()
        dismiss()
    }
}
