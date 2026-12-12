//
//  LiveTVView.swift
//  Yattee
//
//  Live TV from the Xtream IPTV provider, Apple TV app style: favourites shelf, category chips,
//  a grid of channel cards with what's on now. Tap to watch in Yattee's player, hold for favourite.
//

import SwiftUI

struct LiveTVView: View {
    var initialCategory: String? = nil
    @Environment(\.appEnvironment) private var appEnvironment
    @State private var store = IPTVHomeStore.shared
    @State private var signedIn = XtreamClient.shared.account != nil
    @State private var categories: [XtreamCategory] = []
    @State private var channels: [XtreamChannel] = []
    @State private var selected: String = LiveTVView.allID
    @State private var query = ""
    @State private var loading = false
    @State private var error: String?
    @State private var favourites = LiveTVFavourites.load()
    @State private var editingProvider = false

    static let favouritesID = "★"
    static let allID = "*"

    var body: some View {
        Group {
            if signedIn {
                guide
            } else {
                XtreamLoginView { signedIn = true; Task { await load() } }
            }
        }
        .navigationTitle(String(localized: "liveTV.title", defaultValue: "Live TV"))
        #if !os(tvOS)
        .toolbarTitleDisplayMode(.inlineLarge)
        #endif
        .toolbar {
            if signedIn {
                ToolbarItem(placement: .primaryAction) {
                    Menu {
                        Button(String(localized: "liveTV.reload", defaultValue: "Reload channels"), systemImage: "arrow.clockwise") { Task { await load() } }
                        Button(String(localized: "liveTV.changeProvider", defaultValue: "Change provider"), systemImage: "pencil") { editingProvider = true }
                        Button(String(localized: "liveTV.signOut", defaultValue: "Sign out"), systemImage: "rectangle.portrait.and.arrow.right", role: .destructive) {
                            Task { await XtreamClient.shared.signOut(); signedIn = false; channels = []; categories = [] }
                        }
                    } label: {
                        Label(String(localized: "liveTV.options", defaultValue: "Options"), systemImage: "ellipsis.circle")
                    }
                }
            }
        }
        .sheet(isPresented: $editingProvider) {
            NavigationStack { XtreamLoginView { editingProvider = false; Task { await load() } } }
        }
        .task {
            if let initialCategory { selected = initialCategory }
            if signedIn && channels.isEmpty { await load() }
        }
    }

    // MARK: - Guide

    private var shown: [XtreamChannel] {
        // Providers put "*** Name ***" separator entries between channel blocks; they don't play.
        var list = channels.filter { !$0.name.hasPrefix("***") && !$0.name.hasPrefix("###") && !$0.name.hasPrefix("---") }
        if selected == Self.favouritesID { list = list.filter { favourites.contains($0.id) } }
        else if selected != Self.allID { list = list.filter { $0.categoryID == selected } }
        if !query.isEmpty { list = channels.filter { !$0.name.hasPrefix("***") && $0.name.localizedCaseInsensitiveContains(query) } }
        return list
    }

    private var favouriteChannels: [XtreamChannel] {
        let byID = Dictionary(channels.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return favourites.ids.compactMap { byID[$0] }
    }

    private var guide: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                if let error {
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .padding(.horizontal)
                }
                if query.isEmpty && !favouriteChannels.isEmpty {
                    Text(String(localized: "liveTV.favourites", defaultValue: "Favourites"))
                        .font(.title2.bold())
                        .padding(.horizontal)
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(alignment: .top, spacing: Self.spacing) {
                            ForEach(favouriteChannels) { channel in
                                ChannelCard(channel: channel, favourite: true) { play(channel) } toggleFavourite: { favourites.toggle(channel.id) }
                                    .frame(width: Self.cardWidth)
                            }
                        }
                        .padding(.horizontal)
                    }
                }
                if query.isEmpty { chips }
                if loading && channels.isEmpty {
                    ProgressView().frame(maxWidth: .infinity).padding(.top, 60)
                } else if shown.isEmpty {
                    ContentUnavailableView(
                        selected == Self.favouritesID && query.isEmpty
                            ? String(localized: "liveTV.noFavourites", defaultValue: "No favourites yet")
                            : String(localized: "liveTV.noChannels", defaultValue: "No channels"),
                        systemImage: selected == Self.favouritesID ? "star" : "tv",
                        description: Text(selected == Self.favouritesID && query.isEmpty
                            ? String(localized: "liveTV.noFavourites.hint", defaultValue: "Hold a channel and choose Add to Favourites.")
                            : "")
                    )
                    .padding(.top, 40)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: Self.cardWidth), spacing: Self.spacing)], spacing: Self.spacing + 6) {
                        ForEach(shown) { channel in
                            ChannelCard(channel: channel, favourite: favourites.contains(channel.id)) {
                                play(channel)
                            } toggleFavourite: {
                                favourites.toggle(channel.id)
                            }
                        }
                    }
                    .padding(.horizontal)
                }
            }
            .padding(.vertical)
        }
        .searchable(text: $query, prompt: String(localized: "liveTV.search", defaultValue: "Channels"))
        .refreshable { await load() }
    }

    private var chips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                chip(Self.allID, String(localized: "liveTV.all", defaultValue: "All"), icon: nil)
                #if os(iOS)
                NavigationLink { MoviesView() } label: {
                    Label("Movies", systemImage: "film")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(Color.secondary.opacity(0.18), in: Capsule())
                }
                .buttonStyle(.plain)
                #endif
                ForEach(categories) { c in
                    chip(c.id, c.name, icon: store.contains(.live, c.id) ? "house.fill" : nil)
                        .contextMenu {
                            Button(store.contains(.live, c.id) ? "Remove from Home" : "Show on Home",
                                   systemImage: store.contains(.live, c.id) ? "house.slash" : "house") { store.toggle(.live, c) }
                        }
                }
            }
            .padding(.horizontal)
        }
        #if os(tvOS)
        .focusSection()
        #endif
    }

    private func chip(_ id: String, _ title: String, icon: String?) -> some View {
        Button {
            selected = id
        } label: {
            Label {
                Text(title).lineLimit(1)
            } icon: {
                if let icon { Image(systemName: icon) }
            }
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            #if !os(tvOS)
            .background(selected == id ? Color.primary : Color.secondary.opacity(0.18), in: Capsule())
            .foregroundStyle(selected == id ? Color(white: 0.08) : Color.primary)
            #endif
        }
        .buttonStyle(.plain)
    }

    // MARK: - Actions

    private func load() async {
        loading = true
        error = nil
        do {
            async let cats = XtreamClient.shared.categories()
            async let all = XtreamClient.shared.channels()
            categories = try await cats
            channels = try await all
            if selected == Self.favouritesID && favourites.isEmpty { selected = Self.allID }
        } catch {
            self.error = error.localizedDescription
        }
        loading = false
    }

    private func play(_ channel: XtreamChannel) {
        Task { @MainActor in
            do {
                let url = try await XtreamClient.shared.streamURL(for: channel)
                let now = await XtreamClient.shared.nowNext(channel).first
                let format = url.pathExtension.lowercased()
                // The identity carries no password: watch history only ever sees xtream://live/<id>.
                let identity = URL(string: "xtream://live/\(channel.id)")!
                let video = Video(
                    id: VideoID(source: .extracted(extractor: "xtream", originalURL: identity), videoID: "xtream-\(channel.id)"),
                    title: channel.name,
                    description: now?.title,
                    author: Author(id: "xtream", name: now?.title ?? String(localized: "liveTV.title", defaultValue: "Live TV"), hasRealChannelInfo: false),
                    duration: 0,
                    publishedAt: nil,
                    publishedText: nil,
                    viewCount: nil,
                    likeCount: nil,
                    thumbnails: channel.logo.map { [Thumbnail(url: $0, quality: .medium)] } ?? [],
                    isLive: true,
                    isUpcoming: false,
                    scheduledStartTime: nil
                )
                let stream = Stream(url: url, format: format, isLive: true,
                                    mimeType: format == "m3u8" ? "application/x-mpegURL" : "video/mp2t")
                appEnvironment?.playerService.openVideo(video, stream: stream)
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    #if os(tvOS)
    static let cardWidth: CGFloat = 300
    static let spacing: CGFloat = 40
    #else
    static let cardWidth: CGFloat = 160
    static let spacing: CGFloat = 14
    #endif
}

// MARK: - Channel card

/// Apple TV app style: a 16:9 tile with the channel's logo, then name, what's on now and its progress.
struct ChannelCard: View {
    let channel: XtreamChannel
    let favourite: Bool
    let play: () -> Void
    let toggleFavourite: () -> Void
    @State private var now: XtreamProgramme?

    var body: some View {
        Button(action: play) {
            VStack(alignment: .leading, spacing: 8) {
                ZStack(alignment: .topTrailing) {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(Color.secondary.opacity(0.16))
                        .aspectRatio(16 / 9, contentMode: .fit)
                        .overlay {
                            AsyncImage(url: channel.logo) { image in
                                image.resizable().scaledToFit()
                            } placeholder: {
                                Text(channel.name.prefix(3).uppercased())
                                    .font(.title3.weight(.heavy))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(18)
                        }
                    if favourite {
                        Image(systemName: "star.fill")
                            .font(.caption2)
                            .foregroundStyle(.yellow)
                            .padding(8)
                    }
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(channel.displayName)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(2)
                    Text(now?.title ?? " ")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if let now {
                        ProgressView(value: now.progress())
                            .tint(.red)
                            .scaleEffect(x: 1, y: 0.6, anchor: .center)
                    }
                }
            }
            .contentShape(Rectangle())
        }
        #if os(tvOS)
        .buttonStyle(.card)
        #else
        .buttonStyle(.plain)
        #endif
        .contextMenu {
            Button(favourite ? String(localized: "liveTV.unfavourite", defaultValue: "Remove from Favourites") : String(localized: "liveTV.favourite", defaultValue: "Add to Favourites"),
                   systemImage: favourite ? "star.slash" : "star") { toggleFavourite() }
        }
        .task(id: channel.id) { now = await XtreamClient.shared.nowNext(channel).first }
    }
}

// MARK: - Favourites (on this device)

struct LiveTVFavourites: Equatable {
    private(set) var ids: [Int]
    static let key = "xtream.favourites"

    static func load() -> LiveTVFavourites { LiveTVFavourites(ids: UserDefaults.standard.array(forKey: key) as? [Int] ?? []) }
    var isEmpty: Bool { ids.isEmpty }
    func contains(_ id: Int) -> Bool { ids.contains(id) }
    mutating func toggle(_ id: Int) {
        if let i = ids.firstIndex(of: id) { ids.remove(at: i) } else { ids.append(id) }
        UserDefaults.standard.set(ids, forKey: Self.key)
    }
}

// MARK: - Provider login

struct XtreamLoginView: View {
    let done: () -> Void
    @State private var server = XtreamClient.shared.account?.server.absoluteString ?? ""
    @State private var username = XtreamClient.shared.account?.username ?? ""
    @State private var password = ""
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        Form {
            Section {
                TextField(String(localized: "liveTV.server", defaultValue: "Server (http://host:port)"), text: $server)
                    #if os(iOS)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    #endif
                    .autocorrectionDisabled()
                TextField(String(localized: "liveTV.username", defaultValue: "User name"), text: $username)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .autocorrectionDisabled()
                SecureField(String(localized: "liveTV.password", defaultValue: "Password"), text: $password)
            } header: {
                Text(String(localized: "liveTV.provider", defaultValue: "Xtream IPTV provider"))
            } footer: {
                Text(String(localized: "liveTV.provider.footer", defaultValue: "The password is kept in this device's Keychain and never synced."))
            }
            if let error {
                Text(error).foregroundStyle(.red)
            }
            Button {
                busy = true
                error = nil
                Task {
                    do {
                        try await XtreamClient.shared.signIn(server: server, username: username, password: password)
                        done()
                    } catch {
                        self.error = error.localizedDescription
                    }
                    busy = false
                }
            } label: {
                HStack {
                    Text(String(localized: "liveTV.signIn", defaultValue: "Sign in"))
                    if busy { Spacer(); ProgressView() }
                }
            }
            .disabled(busy || server.isEmpty || username.isEmpty || password.isEmpty)
        }
        .navigationTitle(String(localized: "liveTV.title", defaultValue: "Live TV"))
    }
}

extension XtreamChannel {
    /// "DE: Das Erste HD (720p)" → "Das Erste HD (720p)": the country prefix is noise once you're in a category.
    var displayName: String {
        guard let r = name.range(of: #"^[A-Z]{2,3}\s*[:|]\s*"#, options: .regularExpression) else { return name }
        return String(name[r.upperBound...])
    }
}
