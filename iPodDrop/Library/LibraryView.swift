import SwiftUI

enum SidebarItem: Hashable {
    case songs, albums, artists, genres, recentlyAdded, marked, duplicates
    /// The iPod page (storage and listening), from the iPod at the top of the sidebar.
    case device
    case spoken(SpokenKind)
    case playlist(String)
}

/// The Manage window: sidebar of library sections and playlists, content, and inspector.
struct LibraryView: View {
    private let store = LibraryStore.shared
    // `-openSection duplicates`, `podcasts`, `audiobooks` or `device` opens a section at launch (for testing the window).
    @State private var section: SidebarItem? =
        ["duplicates": .duplicates, "podcasts": .spoken(.podcast),
         "audiobooks": .spoken(.audiobook), "device": .device][UserDefaults.standard.string(forKey: "openSection") ?? ""] ?? .songs
    @State private var selection = Set<Track.ID>()
    @State private var search = ""
    @State private var showInspector = false

    var body: some View {
        NavigationSplitView {
            Sidebar(selection: $section)
            .navigationSplitViewColumnWidth(min: 190, ideal: 230, max: 360)
        } detail: {
            detail
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    if store.device.connected { NowPlayingBar() }
                }
                // Floats above the player instead of sitting in the safe area: progress
                // changes many times a second and must never resize the column (a column
                // whose minimum size keeps changing sends AppKit into a layout loop).
                .overlay(alignment: .bottom) {
                    statusOverlay
                        .padding(.bottom, store.device.connected ? NowPlayingBar.reservedHeight : 0)
                }
                .inspector(isPresented: $showInspector) {
                    InspectorView(trackIDs: selection)
                        .inspectorColumnWidth(min: 250, ideal: 300, max: 460)
                }
        }
        .searchable(text: $search, placement: .toolbar, prompt: "Search songs, artists, albums")
        .toolbar { toolbar }
        .overlay {
            if PlayerController.shared.showsNowPlaying, PlayerController.shared.current != nil, store.device.connected {
                NowPlayingPage()
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .overlay { if !store.device.connected { DeviceStateView() } }
        .navigationTitle(title)
        .navigationSubtitle(subtitle)
        .onChange(of: section) { selection.removeAll() }
        // Forget selected songs that were removed, so the table never points at rows that are gone.
        .onChange(of: store.tracks) {
            let kept = selection.filter { store.tracksByID[$0] != nil }
            if kept.count != selection.count { selection = kept }
            if section == .marked, store.markedTracks.isEmpty { section = .songs }  // all reviewed
            if section == .duplicates, store.duplicateGroups.isEmpty { section = .songs }  // all removed
        }
        .sheet(isPresented: Binding(get: { store.showAddMusic }, set: { store.showAddMusic = $0 })) {
            AddMusicSheet(initialTarget: currentTarget)
        }
        .modifier(LibraryDialogs(section: $section))
        .tint(.brand)
        .onChange(of: store.infoRequest) { _, ids in
            guard let ids else { return }
            // Asked from the Now Playing page: show the info there instead of behind it.
            let player = PlayerController.shared
            if player.showsNowPlaying, let current = player.current, ids == [current.id] {
                player.nowPlayingPanel = .info
                store.infoRequest = nil
                return
            }
            selection = ids
            showInspector = true
            store.infoRequest = nil
        }
    }

    // MARK: Content

    @ViewBuilder
    private var detail: some View {
        switch section ?? .songs {
        case .songs:
            SongsTable(tracks: filtered(store.songs), selection: $selection, showInspector: $showInspector)
        case .recentlyAdded:
            SongsTable(tracks: filtered(store.recentlyAdded), selection: $selection, showInspector: $showInspector,
                       groupedByDay: true, initialSort: [])
        case .marked:
            // Songs rated 1 star. Change a rating (Info panel) to keep a song.
            SongsTable(tracks: filtered(store.markedTracks), selection: $selection, showInspector: $showInspector)
        case .device:
            DeviceOverview()
        case .duplicates:
            DuplicatesView(groups: filteredGroups, selection: $selection, showInspector: $showInspector)
        case .albums:
            AlbumsView(tracks: filtered(store.songs), selection: $selection, showInspector: $showInspector)
        case .artists:
            GroupedView(kind: .artist, tracks: filtered(store.songs), selection: $selection, showInspector: $showInspector)
        case .genres:
            GroupedView(kind: .genre, tracks: filtered(store.songs), selection: $selection, showInspector: $showInspector)
        case .spoken(let kind):
            SongsTable(tracks: filtered(store.spoken(kind)), selection: $selection, showInspector: $showInspector,
                       sections: sections(kind), spoken: kind, initialSort: [])
                .id(kind)
        case .playlist(let id):
            if let playlist = store.playlist(id: id) {
                // Live playlists fill themselves, so they can't be edited or reordered by hand.
                SongsTable(tracks: filtered(store.tracks(in: playlist)), selection: $selection,
                           showInspector: $showInspector, playlist: playlist.isRegular ? playlist : nil,
                           initialSort: [])
            } else {
                ContentUnavailableView("Playlist Not Found", systemImage: "music.note.list")
            }
        }
    }

    private func filtered(_ tracks: [Track]) -> [Track] {
        let query = search.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return tracks }
        return tracks.filter {
            $0.title.localizedStandardContains(query) || $0.artist.localizedStandardContains(query)
                || $0.album.localizedStandardContains(query) || $0.genre.localizedStandardContains(query)
                || $0.albumArtist.localizedStandardContains(query)
        }
    }

    /// A header per show (newest episode first) or per book (parts in order).
    private func sections(_ kind: SpokenKind) -> [TrackSection] {
        Dictionary(grouping: filtered(store.spoken(kind)), by: \.displayAlbum)
            .map { name, tracks in
                let sorted = kind == .podcast
                    ? tracks.sorted { $0.releaseDate > $1.releaseDate }
                    : tracks.sorted { a, b in
                        (a.discNumber, a.trackNumber) != (b.discNumber, b.trackNumber)
                            ? (a.discNumber, a.trackNumber) < (b.discNumber, b.trackNumber)
                            : a.title.localizedStandardCompare(b.title) == .orderedAscending
                    }
                let time = Format.longDuration(ms: tracks.reduce(0) { $0 + $1.lengthMs })
                let detail = switch (kind, tracks.count) {
                case (.podcast, _): kind.count(tracks.count)
                case (.audiobook, 1): time
                case (.audiobook, _): "\(tracks.count) parts, \(time)"
                }
                return TrackSection(id: name, title: "\(name) · \(detail)", tracks: sorted)
            }
            .sorted { $0.id.localizedStandardCompare($1.id) == .orderedAscending }
    }

    /// Duplicate groups with at least one copy matching the search.
    private var filteredGroups: [DuplicateGroup] {
        let shown = Set(filtered(store.duplicateGroups.flatMap(\.all)).map(\.id))
        return store.duplicateGroups.filter { $0.all.contains { shown.contains($0.id) } }
    }

    /// Where "Add Music" sends files by default: the playlist, Podcasts or Audiobooks on screen, else the library.
    private var currentTarget: SendTarget {
        if case .spoken(let kind) = section { return .spoken(kind) }
        if case .playlist(let id) = section, let playlist = store.playlist(id: id), playlist.isRegular {
            return .playlist(id: playlist.id, name: playlist.name)
        }
        return .library
    }

    private var title: String {
        switch section ?? .songs {
        case .songs: "Songs"
        case .recentlyAdded: "Recently Added"
        case .marked: LibraryStore.markedPlaylistName
        case .duplicates: "Duplicates"
        case .device: store.device.name ?? "iPod"
        case .albums: "Albums"
        case .artists: "Artists"
        case .genres: "Genres"
        case .spoken(let kind): kind.title
        case .playlist(let id): store.playlist(id: id)?.name ?? "Playlist"
        }
    }

    private var subtitle: String {
        guard store.device.connected else { return "" }
        let tracks: [Track] = switch section ?? .songs {
        case .playlist(let id): store.playlist(id: id).map { store.tracks(in: $0) } ?? []
        case .marked: store.markedTracks
        case .recentlyAdded: store.recentlyAdded
        case .duplicates: store.duplicateGroups.flatMap(\.all)
        case .spoken(let kind): store.spoken(kind)
        default: store.songs
        }
        let total = tracks.reduce(0) { $0 + $1.lengthMs }
        let count = if case .spoken(let kind) = section { kind.count(tracks.count) } else { Format.songs(tracks.count) }
        return "\(count), \(Format.longDuration(ms: total))"
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .primaryAction) {
            Button("Add Music", systemImage: "plus") { store.showAddMusic = true }
                .help("Add music to the iPod")
                .disabled(store.editBlocker != nil)
            Button("Eject", systemImage: "eject") { store.eject() }
                .help("Eject the iPod")
                .disabled(!store.device.connected || store.isBusy)
        }
        ToolbarItem(placement: .primaryAction) {
            Button("Fix Info", systemImage: "wand.and.sparkles") { fixInfo() }
                .help(selection.isEmpty ? "Look up song info and cover art for every song here"
                                        : "Look up song info and cover art for the selected songs")
                .disabled(store.editBlocker != nil || store.tracks.isEmpty || fixInfoIsForSpoken)
        }
        ToolbarItem(placement: .primaryAction) {
            Button("Info", systemImage: "info.circle") { showInspector.toggle() }
                .help("Show song info")
        }
    }

    /// Fix Info searches music catalogues, so it's off for podcasts and audiobooks.
    private var fixInfoIsForSpoken: Bool {
        if case .spoken = section { return true }
        return selection.contains { store.tracksByID[$0]?.spokenKind != nil }
    }

    /// The selected songs, or everything in the current view (filtered by search).
    private func fixInfo() {
        if !selection.isEmpty {
            store.fixInfoRequest = Array(selection)
            return
        }
        let shown: [Track] = switch section ?? .songs {
        case .playlist(let id): store.playlist(id: id).map { store.tracks(in: $0) } ?? []
        case .recentlyAdded: store.recentlyAdded
        case .marked: store.markedTracks
        case .duplicates: store.duplicateGroups.flatMap(\.all)
        case .spoken(let kind): store.spoken(kind)
        default: store.songs
        }
        store.fixInfoRequest = filtered(shown).filter { $0.spokenKind == nil }.map(\.id)
    }

    @ViewBuilder
    private var statusOverlay: some View {
        VStack(spacing: 8) {
            if let error = store.lastError {
                ErrorBanner(message: error).frame(maxWidth: 460)
            }
            if store.device.otherWriter {
                Label("iOpenPod is open. Quit it to make changes here.", systemImage: "exclamationmark.triangle")
                    .padding(.horizontal, 14).padding(.vertical, 10)
                    .adaptiveGlass(in: .capsule, tint: .orange.opacity(0.15))
            }
            if let activity = store.activity {
                ActivityRow(activity: activity).frame(maxWidth: 420)
            } else if store.device.connected, !store.markedTracks.isEmpty, !store.markedBannerDismissed {
                MarkedBanner(count: store.markedTracks.count, reviewing: section == .marked) {
                    section = .marked
                }
                .frame(maxWidth: 460)
            }
        }
        .padding(16)
        .animation(.smooth, value: store.activity)
        .animation(.smooth, value: store.lastError)
    }
}

private struct Sidebar: View {
    private let store = LibraryStore.shared
    @Binding var selection: SidebarItem?

    var body: some View {
        List(selection: $selection) {
            Section {
                HStack(alignment: .top, spacing: 4) {
                    DeviceHeader(compact: true)
                    if store.device.connected { syncButton }
                }
                    .padding(.vertical, 6)
                    .tag(SidebarItem.device)
                    .help("Show storage and listening for this iPod")
            }
            Section("Library") {
                libraryRow("Recently Added", "clock", .recentlyAdded, tracks: store.recentlyAdded)
                libraryRow("Songs", "music.note", .songs, tracks: store.songs)
                libraryRow("Albums", "square.stack", .albums, tracks: store.songs)
                libraryRow("Artists", "music.microphone", .artists, tracks: store.songs)
                libraryRow("Genres", "guitars", .genres, tracks: store.songs)
                ForEach(SpokenKind.allCases) { kind in
                    SpokenRow(kind: kind)
                        .tag(SidebarItem.spoken(kind))
                        .contextMenu {
                            Button("Open", systemImage: "arrow.right.circle") { selection = .spoken(kind) }
                            Button("Add \(kind.title)…", systemImage: "plus") {
                                selection = .spoken(kind)
                                store.showAddMusic = true
                            }
                            .disabled(store.editBlocker != nil)
                        }
                }
                if !store.markedTracks.isEmpty {
                    Label(LibraryStore.markedPlaylistName, systemImage: "star.slash")
                        .badge(store.markedTracks.count)
                        .tag(SidebarItem.marked)
                        .help("Songs rated 1 star, on the iPod or here. Review them, then remove them from the iPod.")
                }
                if !store.duplicateGroups.isEmpty {
                    Label("Duplicates", systemImage: "square.on.square")
                        .badge(store.duplicateGroups.reduce(0) { $0 + $1.extras.count })
                        .tag(SidebarItem.duplicates)
                        .help("Songs that are on the iPod more than once")
                }
            }
            Section("Playlists") {
                ForEach(store.autoPlaylists) { playlist in
                    AutoPlaylistRow(playlist: playlist)
                        .tag(SidebarItem.playlist(playlist.id))
                }
                ForEach(store.regularPlaylists) { playlist in
                    PlaylistRow(playlist: playlist)
                        .tag(SidebarItem.playlist(playlist.id))
                        .contextMenu { playlistMenu(playlist) }
                }
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            // A solid bar so the playlist list scrolls under it instead of overlapping it.
            VStack(spacing: 0) {
                Divider()
                HStack {
                    Button("New Playlist", systemImage: "plus") { store.newPlaylistRequest = [] }
                        .buttonStyle(.borderless)
                        .disabled(store.editBlocker != nil)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
            .background(.bar)
        }
    }

    /// Beside the iPod: brings "Recently Added", "Never Played" and "On Repeat" up to date from the latest
    /// listening (turning them on the first time).
    private var syncButton: some View {
        Button {
            Task { await store.syncListeningPlaylists() }
        } label: {
            Group {
                if store.syncingPlaylists {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 13, weight: .semibold))
                }
            }
            .frame(width: 26, height: 26)
            .contentShape(.circle)
        }
        .buttonStyle(.borderless)
        .disabled(store.editBlocker != nil || store.isBusy || store.syncingPlaylists)
        .help("Sync: update “Recently Added”, “Never Played” and “On Repeat” on the iPod")
    }

    private func libraryRow(_ title: String, _ symbol: String, _ item: SidebarItem, tracks: [Track],
                            badge: Int = 0) -> some View {
        Label(title, systemImage: symbol)
            .badge(badge)
            .tag(item)
            .contextMenu {
                Button("Open", systemImage: "arrow.right.circle") { selection = item }
                Button("Add Music…", systemImage: "plus") { store.showAddMusic = true }
                .disabled(store.editBlocker != nil)
                Button("Fix Info for \(title)…", systemImage: "wand.and.sparkles") {
                    store.fixInfoRequest = tracks.map(\.id)
                }
                .disabled(store.editBlocker != nil || tracks.isEmpty)
                Button("New Playlist from \(title)…", systemImage: "text.badge.plus") {
                    store.newPlaylistRequest = tracks.map(\.id)
                }
                .disabled(store.editBlocker != nil || tracks.isEmpty)
            }
    }

    @ViewBuilder
    private func playlistMenu(_ playlist: Playlist) -> some View {
        let blocked = store.editBlocker != nil
        Button("Open", systemImage: "arrow.right.circle") { selection = .playlist(playlist.id) }
        Button("Play Playlist", systemImage: "play.fill") {
            PlayerController.shared.shuffle = false
            PlayerController.shared.play(store.tracks(in: playlist))
        }
        .disabled(playlist.trackIds.isEmpty)
        Button("Shuffle Playlist", systemImage: "shuffle") {
            PlayerController.shared.shuffle = true
            PlayerController.shared.play(store.tracks(in: playlist).shuffled())
        }
        .disabled(playlist.trackIds.isEmpty)
        Divider()
        Button("Add Music to Playlist…", systemImage: "plus") {
            selection = .playlist(playlist.id)
            store.showAddMusic = true
        }
        .disabled(blocked)
        Button("Duplicate", systemImage: "plus.square.on.square") {
            Task { _ = await store.createPlaylist(named: "\(playlist.name) copy", with: playlist.trackIds) }
        }
        .disabled(blocked)
        Divider()
        Button("Rename…", systemImage: "pencil") { store.renameRequest = playlist }
            .disabled(blocked)
        Button("Delete Playlist…", systemImage: "trash", role: .destructive) { store.deleteRequest = playlist }
            .disabled(blocked)
    }
}

/// "N songs are marked for removal": the songs rated 1 star, with Review and Remove.
private struct MarkedBanner: View {
    private let store = LibraryStore.shared
    let count: Int
    let reviewing: Bool
    let review: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "star.slash.fill").foregroundStyle(Color.brand)
            VStack(alignment: .leading, spacing: 1) {
                Text("\(Format.songs(count)) marked for removal").font(.callout.weight(.semibold))
                Text(reviewing ? "Change a song's rating to keep it." : "Rated 1 star on the iPod or here.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if !reviewing {
                Button("Review", action: review)
            }
            Button("Remove…") { store.removalRequest = store.markedTracks.map(\.id) }
                .glassProminentButtonStyle()
                .disabled(store.editBlocker != nil)
            Button("Not Now", systemImage: "xmark") { store.markedBannerDismissed = true }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
        }
        .controlSize(.small)
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .adaptiveGlass(in: .rect(cornerRadius: 16, style: .continuous))
    }
}

/// "iPod Drop" wordmark with the iPod logo, in Apple Music red. Shown beside the
/// window buttons by an AppKit title bar accessory (see `AppDelegate.showLibrary`),
/// outside the split view so it never takes part in the columns' size calculations.
struct Wordmark: View {
    var body: some View {
        HStack(spacing: 7) {
            Image("iPodLogo")
                .resizable()
                .scaledToFit()
                .frame(width: 16, height: 24)
                .foregroundStyle(.brandGradient)
            HStack(spacing: 0) {
                Text("iPod")
                    .font(.system(size: 18, weight: .semibold, design: .rounded))
                Text(" Drop")
                    .font(.system(size: 18, weight: .light, design: .rounded))
                    .foregroundStyle(Color.brand)
            }
            .kerning(-0.3)
        }
        .fixedSize()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("iPod Drop")
    }
}

/// The library window's dialogs, opened by any right-click menu through the store.
private struct LibraryDialogs: ViewModifier {
    private let store = LibraryStore.shared
    @Binding var section: SidebarItem?

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: Binding(get: { store.fixInfoRequest != nil },
                                        set: { if !$0 { store.fixInfoRequest = nil } })) {
                FixInfoSheet(trackIDs: store.fixInfoRequest ?? [])
            }
            .sheet(isPresented: Binding(get: { store.showWelcome }, set: { store.showWelcome = $0 })) {
                WelcomeSheet()
            }
            .sheet(isPresented: Binding(get: { store.showRecentlyRemoved }, set: { store.showRecentlyRemoved = $0 })) {
                RecentlyRemovedSheet()
            }
            .sheet(item: Binding(get: { store.renameRequest }, set: { store.renameRequest = $0 })) { playlist in
                NameSheet(title: "Rename Playlist", initial: playlist.name, action: "Rename") { name in
                    Task { await store.renamePlaylist(playlist, to: name) }
                }
            }
            .sheet(isPresented: Binding(get: { store.newPlaylistRequest != nil },
                                        set: { if !$0 { store.newPlaylistRequest = nil } })) {
                let ids = store.newPlaylistRequest ?? []
                NameSheet(title: ids.isEmpty ? "New Playlist" : "New Playlist with \(Format.songs(ids.count))",
                          initial: "", action: "Create") { name in
                    Task {
                        if await store.createPlaylist(named: name, with: ids),
                           let created = store.regularPlaylists.first(where: { $0.name == name }) {
                            section = .playlist(created.id)
                        }
                    }
                }
            }
            .confirmationDialog(
                "Delete “\(store.deleteRequest?.name ?? "")”?",
                isPresented: Binding(get: { store.deleteRequest != nil }, set: { if !$0 { store.deleteRequest = nil } }),
                presenting: store.deleteRequest
            ) { playlist in
                Button("Delete Playlist", role: .destructive) {
                    if section == .playlist(playlist.id) { section = .songs }
                    Task { await store.deletePlaylist(playlist) }
                }
            } message: { _ in
                Text("The songs stay on your iPod.")
            }
            .confirmationDialog(
                removalTitle,
                isPresented: Binding(get: { store.removalRequest != nil }, set: { if !$0 { store.removalRequest = nil } }),
                presenting: store.removalRequest
            ) { ids in
                Button("Remove from iPod", role: .destructive) {
                    Task { await store.removeFromIPod(Set(ids)) }
                }
            } message: { _ in
                Text(LibraryStore.keepsRemovedCopies
                     ? "They're deleted from the iPod and every playlist. A copy of each is kept on this Mac in Recently Removed for 30 days."
                     : "They're deleted from the iPod and from every playlist. Files on your Mac aren't affected.")
            }
            .confirmationDialog(
                duplicateRemovalTitle,
                isPresented: Binding(get: { store.duplicateRemovalRequest != nil },
                                     set: { if !$0 { store.duplicateRemovalRequest = nil } }),
                presenting: store.duplicateRemovalRequest
            ) { groups in
                Button("Remove Extra Copies", role: .destructive) {
                    var replacing: [String: String] = [:]
                    for group in groups { for extra in group.extras { replacing[extra.id] = group.keep.id } }
                    Task { await store.removeFromIPod(Array(replacing.keys), replacing: replacing) }
                }
            } message: { groups in
                Text("One copy of each of \(Format.songs(groups.count)) stays on the iPod and takes the others' place in playlists."
                     + (LibraryStore.keepsRemovedCopies ? " The removed copies are kept on this Mac in Recently Removed for 30 days." : ""))
            }
    }

    private var duplicateRemovalTitle: String {
        let extras = store.duplicateRemovalRequest?.reduce(0) { $0 + $1.extras.count } ?? 0
        return extras == 1 ? "Remove 1 extra copy from your iPod?" : "Remove \(extras) extra copies from your iPod?"
    }

    private var removalTitle: String {
        let count = store.removalRequest?.count ?? 0
        if count == 1, let id = store.removalRequest?.first, let track = store.tracksByID[id] {
            return "Remove “\(track.displayTitle)” from your iPod?"
        }
        return "Remove \(count) songs from your iPod?"
    }
}

/// A playlist in the sidebar; accepts songs dragged from the table and files from Finder.
/// "Recently Added", "Never Played" or "On Repeat": live playlists the iPod keeps from your listening
/// (turned on in Settings). They fill themselves, so there's nothing to drop or rename.
private struct AutoPlaylistRow: View {
    private let store = LibraryStore.shared
    let playlist: Playlist

    var body: some View {
        let tracks = store.tracks(in: playlist)
        let (symbol, help) = switch playlist.name {
        case LibraryStore.autoPlaylistNames["neverPlayed"]:
            ("sparkles", "Songs you haven't played yet. The iPod updates this as you listen.")
        case LibraryStore.autoPlaylistNames["recentlyAdded"]:
            ("clock.badge", "Your 50 newest songs. The iPod updates this as songs are added.")
        default:
            ("repeat", "Your 50 most played songs. The iPod updates this as you listen.")
        }
        Label(playlist.name, systemImage: symbol)
            .badge(tracks.count)
            .help(help)
            .contextMenu {
                Button("Play", systemImage: "play.fill") {
                    PlayerController.shared.shuffle = false
                    PlayerController.shared.play(tracks)
                }
                .disabled(tracks.isEmpty)
                Button("Shuffle", systemImage: "shuffle") {
                    PlayerController.shared.shuffle = true
                    PlayerController.shared.play(tracks.shuffled())
                }
                .disabled(tracks.isEmpty)
                Divider()
                Button("New Playlist from \(playlist.name)…", systemImage: "text.badge.plus") {
                    store.newPlaylistRequest = tracks.map(\.id)
                }
                .disabled(store.editBlocker != nil || tracks.isEmpty)
                SettingsLink { Label("Change in Settings…", systemImage: "gearshape") }
            }
    }
}

private struct PlaylistRow: View {
    private let store = LibraryStore.shared
    let playlist: Playlist
    @State private var isTargeted = false

    var body: some View {
        Label(playlist.name, systemImage: "music.note.list")
            .badge(playlist.trackIds.count)
            .padding(.vertical, 1)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(Color.brand, lineWidth: isTargeted ? 2 : 0)
                    .padding(-3)
            )
            .onDrop(of: [.fileURL, .plainText], isTargeted: $isTargeted) { providers in
                accept(providers)
                return true
            }
    }

    private func accept(_ providers: [NSItemProvider]) {
        let target = playlist
        Task {
            let (urls, ids) = await providers.dropped()
            if !ids.isEmpty { await store.add(ids, to: target) }
            if !urls.isEmpty { store.send(urls, to: .playlist(id: target.id, name: target.name)) }
        }
    }
}

/// Podcasts or Audiobooks in the sidebar: files dropped here go in that menu on the
/// iPod, and songs dragged here from a list move there.
private struct SpokenRow: View {
    private let store = LibraryStore.shared
    let kind: SpokenKind
    @State private var isTargeted = false

    var body: some View {
        Label(kind.title, systemImage: kind.symbol)
            .badge(store.spoken(kind).count)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(Color.brand, lineWidth: isTargeted ? 2 : 0)
                    .padding(-3)
            )
            .help("What's in the \(kind.title) menu on your iPod. Drop audio files here to add them.")
            .onDrop(of: [.fileURL, .plainText], isTargeted: $isTargeted) { providers in
                Task {
                    let (urls, ids) = await providers.dropped()
                    if !ids.isEmpty { await store.move(ids, to: kind) }
                    if !urls.isEmpty { store.send(urls, to: .spoken(kind)) }
                }
                return true
            }
    }
}

private extension [NSItemProvider] {
    /// Files from Finder and songs dragged from a list.
    func dropped() async -> (urls: [URL], trackIDs: [String]) {
        var urls: [URL] = []
        var strings: [String] = []
        for provider in self {
            if provider.hasItemConformingToTypeIdentifier("public.file-url"),
               let url = try? await provider.loadFileURL() {
                urls.append(url)
            } else if let text = try? await provider.loadString() {
                strings.append(text)
            }
        }
        return (urls, TrackDrag.ids(from: strings))
    }
}

private extension NSItemProvider {
    func loadFileURL() async throws -> URL? {
        try await withCheckedThrowingContinuation { continuation in
            _ = loadObject(ofClass: URL.self) { url, error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: url) }
            }
        }
    }

    func loadString() async throws -> String? {
        try await withCheckedThrowingContinuation { continuation in
            _ = loadObject(ofClass: String.self) { text, error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume(returning: text) }
            }
        }
    }
}

struct NameSheet: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    let initial: String
    let action: String
    let commit: (String) -> Void
    @State private var name = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(title).font(.headline)
            TextField("Name", text: $name)
                .textFieldStyle(.roundedBorder)
                .onSubmit(save)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(action, action: save)
                    .keyboardShortcut(.defaultAction)
                    .glassProminentButtonStyle()
                    .disabled(trimmed.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 340)
        .onAppear { name = initial }
    }

    private var trimmed: String { name.trimmingCharacters(in: .whitespaces) }

    private func save() {
        guard !trimmed.isEmpty else { return }
        commit(trimmed)
        dismiss()
    }
}
