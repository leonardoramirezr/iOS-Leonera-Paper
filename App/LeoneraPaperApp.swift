import SwiftUI

@main
struct LeoneraPaperApp: App {
    @State private var library: Library
    @State private var drive: DriveSync
    @State private var dictionary = DictionaryService()
    @State private var preferences = ReaderPreferences()
    @State private var blogs = BlogStore()
    @State private var youtube: YouTubeSettings
    @State private var channels: ChannelStore
    @Environment(\.scenePhase) private var scenePhase

    init() {
        let library = Library()
        let drive = DriveSync()
        let youtube = YouTubeSettings()
        library.drive = drive
        library.youtube = youtube
        let channels = ChannelStore()
        channels.library = library
        channels.youtube = youtube
        _library = State(initialValue: library)
        _drive = State(initialValue: drive)
        _youtube = State(initialValue: youtube)
        _channels = State(initialValue: channels)
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(library)
                .environment(drive)
                .environment(dictionary)
                .environment(preferences)
                .environment(blogs)
                .environment(youtube)
                .environment(channels)
                .onOpenURL { url in
                    library.handleIncoming(url)
                }
                .onChange(of: scenePhase) { _, phase in
                    if phase == .active {
                        library.drainSharedQueue()
                        channels.appDidOpen()
                    }
                }
                .task {
                    library.drainSharedQueue()
                    channels.appDidOpen()
                }
        }
    }
}
