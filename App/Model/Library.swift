import Foundation
import Observation

/// Biblioteca de artículos guardados e importaciones en curso.
@MainActor
@Observable
final class Library {
    struct ImportJob: Identifiable, Equatable {
        let id = UUID()
        /// Página web o copia local de un PDF.
        let url: URL
        var status: String
        var error: String?
        /// Size of the summary when the link is a YouTube video.
        var summaryLength = SummaryLength.medium

        var displayName: String {
            if YouTubeLink.isVideo(url) { return "Vídeo de YouTube" }
            return url.isFileURL ? url.lastPathComponent : (url.host ?? url.absoluteString)
        }
    }

    /// Link to a YouTube channel that waits for its options.
    struct ChannelLink: Identifiable, Equatable {
        let url: URL
        var id: URL { url }
    }

    private(set) var articles: [Article] = []
    private(set) var jobs: [ImportJob] = []
    /// Mensaje breve para mostrar en la parte inferior de la biblioteca.
    var notice: String?
    /// Link to a YouTube channel that was pasted or shared: `RootView` asks how to follow it.
    var channelToAdd: ChannelLink?

    let storage = ArticleStorage()
    @ObservationIgnored weak var drive: DriveSync?
    @ObservationIgnored weak var youtube: YouTubeSettings?
    /// Videos that the channel queue is summarizing now.
    @ObservationIgnored private var channelImports: Set<String> = []
    @ObservationIgnored private var pendingDriveUpdates: [UUID: Task<Void, Never>] = [:]

    init() {
        articles = storage.loadIndex().sorted { $0.savedAt > $1.savedAt }
    }

    func article(id: UUID) -> Article? {
        articles.first { $0.id == id }
    }

    func article(videoID: String) -> Article? {
        articles.first { $0.videoID == videoID }
    }

    /// Articles shown in the main list: everything not archived, except the summaries of the
    /// followed channels, which have their own tab.
    var activeArticles: [Article] {
        articles.filter { !$0.isArchived && $0.channelID == nil }
    }

    /// Summaries that a followed channel brought.
    func articles(channelID: String) -> [Article] {
        articles.filter { !$0.isArchived && $0.channelID == channelID }
    }

    var archivedArticles: [Article] {
        articles.filter(\.isArchived)
    }

    func markdownURL(for article: Article) -> URL {
        storage.markdownURL(for: article)
    }

    func folderURL(for article: Article) -> URL {
        storage.folderURL(for: article)
    }

    func pdfURL(for article: Article) -> URL? {
        storage.pdfURL(for: article)
    }

    // MARK: - Entrada de enlaces

    func handleIncoming(_ url: URL) {
        if url.isFileURL {
            // PDF abierto desde Archivos, Mail, etc. («Abrir en Leonera Paper»).
            importPDF(at: url)
        } else if let target = AppLinks.articleURL(from: url) {
            importArticle(from: target, summaryLength: AppLinks.summaryLength(from: url) ?? .medium)
        }
        drainSharedQueue()
    }

    /// Importa un PDF local: primero se copia a una carpeta temporal propia.
    func importPDF(at url: URL) {
        Task {
            do {
                let staged = try await Task.detached(priority: .userInitiated) {
                    try ArticleStorage.stagePDF(from: url)
                }.value
                importArticle(from: staged)
            } catch {
                notice = "No se pudo abrir «\(url.lastPathComponent)»: \(error.localizedDescription)"
            }
        }
    }

    func drainSharedQueue() {
        for item in SharedQueue.drain() {
            importArticle(from: item.url, summaryLength: item.summaryLength ?? .medium)
        }
    }

    // MARK: - Importación

    func importArticle(from url: URL, summaryLength: SummaryLength = .medium) {
        if YouTubeLink.isChannel(url) {
            channelToAdd = ChannelLink(url: url)
            return
        }
        let url = YouTubeLink.canonicalURL(for: url) ?? url
        if let videoID = YouTubeLink.videoID(from: url), channelImports.contains(videoID) {
            notice = "Ese vídeo ya se está resumiendo en la pestaña Canales."
            return
        }
        guard !jobs.contains(where: { $0.url == url && $0.error == nil }) else { return }
        if !url.isFileURL, let existing = articles.first(where: { $0.sourceURL == url }) {
            notice = existing.channelID == nil
                ? "«\(existing.title)» ya está en tu biblioteca."
                : "«\(existing.title)» ya está resumido en la pestaña Canales."
            return
        }
        jobs.removeAll { $0.url == url }
        let job = ImportJob(url: url, status: "Preparando…", summaryLength: summaryLength)
        jobs.append(job)
        Task { await runImport(jobID: job.id, url: url, summaryLength: summaryLength) }
    }

    func retry(_ job: ImportJob) {
        jobs.removeAll { $0.id == job.id }
        importArticle(from: job.url, summaryLength: job.summaryLength)
    }

    func dismiss(_ job: ImportJob) {
        jobs.removeAll { $0.id == job.id }
        removeStagedPDF(job.url)
        YouTubeImporter.discardWorkFiles(for: job.url)
    }

    private func runImport(jobID: UUID, url: URL, summaryLength: SummaryLength) async {
        let update: @MainActor (String) -> Void = { [weak self] status in
            guard let self, let index = self.jobs.firstIndex(where: { $0.id == jobID }) else { return }
            self.jobs[index].status = status
        }
        do {
            let article: Article
            if url.isFileURL {
                article = try await PDFImporter.importPDF(at: url, sourceURL: nil, suggestedName: url.lastPathComponent,
                                                          storage: storage, progress: update)
            } else if let videoID = YouTubeLink.videoID(from: url) {
                article = try await YouTubeImporter.importVideo(id: videoID,
                                                                settings: youtube?.configuration ?? YouTubeSettings.Configuration(),
                                                                summaryLength: summaryLength,
                                                                storage: storage, progress: update)
            } else {
                article = try await ArticleImporter.importArticle(from: url, storage: storage, progress: update)
            }
            jobs.removeAll { $0.id == jobID }
            removeStagedPDF(url)
            add(article)
            notice = "Guardado: \(article.title)"
        } catch {
            if let index = jobs.firstIndex(where: { $0.id == jobID }) {
                jobs[index].error = error.localizedDescription
            }
        }
    }

    private func add(_ article: Article) {
        articles.insert(article, at: 0)
        persist()
        if drive?.autoUpload == true {
            uploadToDrive(article)
        }
    }

    // MARK: - YouTube channels

    /// Summarizes a video of a followed channel. The article shows in its channel, not in the main list.
    func importChannelVideo(_ videoID: String, channelID: String, summaryLength: SummaryLength,
                            progress: @escaping @MainActor (String) -> Void) async throws -> Article {
        channelImports.insert(videoID)
        defer { channelImports.remove(videoID) }
        var article = try await YouTubeImporter.importVideo(id: videoID,
                                                            settings: youtube?.configuration ?? YouTubeSettings.Configuration(),
                                                            summaryLength: summaryLength,
                                                            storage: storage, progress: progress)
        article.channelID = channelID
        add(article)
        return article
    }

    /// The import of a video that the user saved by hand and is still running.
    func runningJob(forVideo videoID: String) -> ImportJob? {
        jobs.first { $0.error == nil && YouTubeLink.videoID(from: $0.url) == videoID }
    }

    /// What to do with the summaries of a channel that is no longer followed: they are deleted, or
    /// moved to the archive.
    func removeChannel(_ channelID: String, keepingSummaries: Bool) {
        if keepingSummaries {
            for index in articles.indices where articles[index].channelID == channelID {
                articles[index].channelID = nil
                articles[index].archivedAt = Date()
            }
        } else {
            for article in articles where article.channelID == channelID {
                try? FileManager.default.removeItem(at: storage.folderURL(for: article))
            }
            articles.removeAll { $0.channelID == channelID }
        }
        persist()
    }

    /// Borra la copia temporal de un PDF (se conserva mientras se pueda reintentar).
    private func removeStagedPDF(_ url: URL) {
        guard url.isFileURL else { return }
        let staging = ArticleStorage.pdfStagingDirectory.standardizedFileURL.path
        let folder = url.deletingLastPathComponent().standardizedFileURL
        guard folder.path.hasPrefix(staging + "/") else { return }
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: - Cambios

    func delete(_ article: Article) {
        try? FileManager.default.removeItem(at: storage.folderURL(for: article))
        articles.removeAll { $0.id == article.id }
        persist()
    }

    /// Moves an article to or from the archive. Nothing is removed from disk.
    func setArchived(_ article: Article, _ archived: Bool) {
        guard let index = articles.firstIndex(where: { $0.id == article.id }) else { return }
        articles[index].archivedAt = archived ? Date() : nil
        persist()
        if archived {
            notice = "«\(article.title)» archivado."
        }
    }

    /// Cambia el título que se ve en la biblioteca y el del Markdown guardado. La carpeta
    /// y el archivo conservan su nombre, así que las rutas de las imágenes no cambian.
    func rename(_ id: UUID, to newTitle: String) {
        let title = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, let index = articles.firstIndex(where: { $0.id == id }),
              articles[index].title != title else { return }
        let url = storage.markdownURL(for: articles[index])
        do {
            let markdown = try String(contentsOf: url, encoding: .utf8)
            try ArticleImporter.retitle(markdown, to: title).write(to: url, atomically: true, encoding: .utf8)
        } catch {
            notice = "No se pudo cambiar el título: \(error.localizedDescription)"
            return
        }
        articles[index].title = title
        persist()
        markdownDidChange(id)
    }

    func updateProgress(_ id: UUID, progress: Double) {
        guard let index = articles.firstIndex(where: { $0.id == id }) else { return }
        articles[index].readingProgress = min(max(progress, 0), 1)
        persist()
    }

    /// Se llama cuando el Markdown cambia (resaltados) para sincronizarlo con Drive.
    func markdownDidChange(_ id: UUID) {
        guard let drive, drive.isConnected, let article = article(id: id) else { return }
        guard article.drive != nil || drive.autoUpload else { return }
        pendingDriveUpdates[id]?.cancel()
        pendingDriveUpdates[id] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard !Task.isCancelled, let self, let current = self.article(id: id) else { return }
            self.uploadToDrive(current)
        }
    }

    func uploadToDrive(_ article: Article) {
        guard let drive else { return }
        Task {
            do {
                let info = try await drive.upload(article: article, storage: storage)
                if let index = articles.firstIndex(where: { $0.id == article.id }) {
                    articles[index].drive = info
                    persist()
                }
            } catch {
                notice = "Google Drive: \(error.localizedDescription)"
            }
        }
    }

    func uploadAllToDrive() {
        for article in articles where article.drive == nil {
            uploadToDrive(article)
        }
    }

    private func persist() {
        storage.saveIndex(articles)
    }
}
