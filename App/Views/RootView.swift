import SwiftUI

/// Pantalla principal con la barra inferior «Artículos» / «Canales» / «Blogs».
struct RootView: View {
    enum Tab: String, Hashable { case articles, channels, blogs }

    @Environment(Library.self) private var library
    @SceneStorage("selectedTab") private var selection: Tab = .articles

    var body: some View {
        @Bindable var library = library

        TabView(selection: $selection) {
            LibraryView()
                .tabItem { Label("Artículos", systemImage: "doc.richtext") }
                .tag(Tab.articles)
            ChannelsView()
                .tabItem { Label("Canales", systemImage: "play.rectangle.on.rectangle") }
                .tag(Tab.channels)
            BlogsView()
                .tabItem { Label("Blogs", systemImage: "books.vertical") }
                .tag(Tab.blogs)
        }
        .sheet(item: $library.channelToAdd) { link in
            ChannelEditorView(link: link.url) { selection = .channels }
        }
    }
}
