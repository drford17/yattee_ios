//
//  IPTVHome.swift
//  Yattee
//
//  IPTV on Home, Apple TV app style: a row of favourite channels, then one row per category
//  you pinned ("Show on Home") — live channels as 16:9 cards, films as posters.
//  Also the film pages (Movies, a film's detail page) and playback of channels and films.
//

import SwiftUI

// MARK: - Pinned sections

struct IPTVPinnedSection: Codable, Hashable, Identifiable, Sendable {
    enum Kind: String, Codable, Sendable { case live, movies }
    let kind: Kind
    let categoryID: String
    let name: String
    var id: String { "\(kind.rawValue).\(categoryID)" }
}

/// Which IPTV categories show as rows on Home (this device only).
@MainActor @Observable
final class IPTVHomeStore {
    static let shared = IPTVHomeStore()
    private static let key = "xtream.homeSections"
    private static let seededKey = "xtream.homeSeeded"

    private(set) var sections: [IPTVPinnedSection]

    private init() {
        sections = UserDefaults.standard.data(forKey: Self.key)
            .flatMap { try? JSONDecoder().decode([IPTVPinnedSection].self, from: $0) } ?? []
    }

    func contains(_ kind: IPTVPinnedSection.Kind, _ categoryID: String) -> Bool {
        sections.contains { $0.kind == kind && $0.categoryID == categoryID }
    }

    func toggle(_ kind: IPTVPinnedSection.Kind, _ category: XtreamCategory) {
        if let i = sections.firstIndex(where: { $0.kind == kind && $0.categoryID == category.id }) {
            sections.remove(at: i)
        } else {
            sections.append(IPTVPinnedSection(kind: kind, categoryID: category.id, name: category.name))
        }
        UserDefaults.standard.set(try? JSONEncoder().encode(sections), forKey: Self.key)
    }

    /// First run: pin the provider's films of this year ("… 2026"), if it has such a category.
    func seedIfNeeded() async {
        guard !UserDefaults.standard.bool(forKey: Self.seededKey), XtreamClient.shared.account != nil else { return }
        let year = String(Calendar.current.component(.year, from: .now))
        guard let cats = try? await XtreamClient.shared.movieCategories() else { return }
        UserDefaults.standard.set(true, forKey: Self.seededKey)
        if let cat = cats.first(where: { $0.name.contains(year) }), !contains(.movies, cat.id) { toggle(.movies, cat) }
    }
}

// MARK: - Playback

@MainActor
enum XtreamPlayback {
    static func play(_ channel: XtreamChannel, in env: AppEnvironment?) async throws {
        let url = try await XtreamClient.shared.streamURL(for: channel)
        let now = await XtreamClient.shared.nowNext(channel).first
        let format = url.pathExtension.lowercased()
        // The identity carries no password: watch history only ever sees xtream://live/<id>.
        let identity = URL(string: "xtream://live/\(channel.id)")!
        let video = Video(
            id: VideoID(source: .extracted(extractor: "xtream", originalURL: identity), videoID: "xtream-\(channel.id)"),
            title: channel.name, description: now?.title,
            author: Author(id: "xtream", name: now?.title ?? "Live TV", hasRealChannelInfo: false),
            duration: 0, publishedAt: nil, publishedText: nil, viewCount: nil, likeCount: nil,
            thumbnails: channel.logo.map { [Thumbnail(url: $0, quality: .medium)] } ?? [],
            isLive: true, isUpcoming: false, scheduledStartTime: nil
        )
        let stream = Stream(url: url, format: format, isLive: true,
                            mimeType: format == "m3u8" ? "application/x-mpegURL" : "video/mp2t")
        env?.playerService.openVideo(video, stream: stream)
    }

    static func play(_ movie: XtreamMovie, info: XtreamMovieInfo?, in env: AppEnvironment?) async throws {
        let url = try await XtreamClient.shared.movieURL(for: movie)
        let identity = URL(string: "xtream://movie/\(movie.id)")!
        let video = Video(
            id: VideoID(source: .extracted(extractor: "xtream", originalURL: identity), videoID: "xtream-movie-\(movie.id)"),
            title: movie.title, description: info?.plot,
            author: Author(id: "xtream-movies", name: movie.year.map { "Movie · \($0)" } ?? "Movie", hasRealChannelInfo: false),
            duration: info?.duration ?? 0, publishedAt: nil, publishedText: nil, viewCount: nil, likeCount: nil,
            thumbnails: (info?.backdrop ?? movie.poster).map { [Thumbnail(url: $0, quality: .high)] } ?? [],
            isLive: false, isUpcoming: false, scheduledStartTime: nil
        )
        let ext = movie.container.lowercased()
        let mime = ext == "mp4" || ext == "m4v" ? "video/mp4" : ext == "mkv" ? "video/x-matroska" : nil
        env?.playerService.openVideo(video, stream: Stream(url: url, format: ext, mimeType: mime))
    }
}

// MARK: - Home rows

#if os(iOS)

struct IPTVHomeShelves: View {
    @Environment(\.appEnvironment) private var appEnvironment
    @State private var store = IPTVHomeStore.shared
    @State private var favourites: [XtreamChannel] = []
    @State private var live: [String: [XtreamChannel]] = [:]
    @State private var films: [String: [XtreamMovie]] = [:]
    @State private var allChannels: [XtreamChannel] = []

    var body: some View {
        if XtreamClient.shared.account != nil {
            VStack(alignment: .leading, spacing: 0) {
                if !favourites.isEmpty {
                    header("Live TV") { LiveTVView() }
                    channelRow(favourites)
                }
                ForEach(store.sections) { section in
                    switch section.kind {
                    case .live:
                        if let list = live[section.categoryID], !list.isEmpty {
                            header(section.name) { LiveTVView(initialCategory: section.categoryID) }
                            channelRow(list)
                        }
                    case .movies:
                        if let list = films[section.categoryID], !list.isEmpty {
                            header(section.name) { MoviesView(initialCategory: section.categoryID) }
                            ScrollView(.horizontal, showsIndicators: false) {
                                LazyHStack(alignment: .top, spacing: 14) {
                                    ForEach(list.prefix(30)) { movie in
                                        NavigationLink { MovieDetailView(movie: movie) } label: { MoviePoster(movie: movie) }
                                            .buttonStyle(.plain)
                                    }
                                }
                                .padding(.horizontal)
                                .padding(.vertical, 8)
                            }
                        }
                    }
                }
            }
            .task(id: store.sections) { await load() }
            .onAppear { favourites = Self.favourites(from: allChannels) }
        }
    }

    private func header<D: View>(_ title: String, @ViewBuilder destination: @escaping () -> D) -> some View {
        NavigationLink(destination: destination) {
            HStack(spacing: 4) {
                Text(title).font(.title2.bold()).foregroundStyle(.primary).lineLimit(1)
                Image(systemName: "chevron.right").font(.title3.weight(.bold)).foregroundStyle(.secondary)
            }
        }
        .buttonStyle(.plain)
        .padding(.horizontal)
        .padding(.top, 16)
        .padding(.bottom, 8)
    }

    private func channelRow(_ list: [XtreamChannel]) -> some View {
        let favs = LiveTVFavourites.load()
        return ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(alignment: .top, spacing: 14) {
                ForEach(list.prefix(30)) { channel in
                    ChannelCard(channel: channel, favourite: favs.contains(channel.id)) {
                        Task { try? await XtreamPlayback.play(channel, in: appEnvironment) }
                    } toggleFavourite: {
                        var f = LiveTVFavourites.load(); f.toggle(channel.id)
                        favourites = Self.favourites(from: allChannels)
                    }
                    .frame(width: 170)
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 8)
        }
    }

    private static func favourites(from all: [XtreamChannel]) -> [XtreamChannel] {
        let ids = LiveTVFavourites.load().ids
        let byID = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        return ids.compactMap { byID[$0] }
    }

    private func load() async {
        await store.seedIfNeeded()
        if allChannels.isEmpty, !LiveTVFavourites.load().isEmpty,
           let all = try? await XtreamClient.shared.channels() {
            allChannels = all
        }
        favourites = Self.favourites(from: allChannels)
        for section in store.sections {
            switch section.kind {
            case .live where live[section.categoryID] == nil:
                live[section.categoryID] = ((try? await XtreamClient.shared.channels(in: section.categoryID)) ?? [])
                    .filter { !$0.name.hasPrefix("***") }
            case .movies where films[section.categoryID] == nil:
                films[section.categoryID] = (try? await XtreamClient.shared.movies(in: section.categoryID)) ?? []
            default: break
            }
        }
    }
}

// MARK: - Poster

struct MoviePoster: View {
    let movie: XtreamMovie
    var width: CGFloat? = 130

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color.secondary.opacity(0.16))
                .aspectRatio(2 / 3, contentMode: .fit)
                .overlay {
                    AsyncImage(url: movie.poster) { image in
                        image.resizable().scaledToFill()
                    } placeholder: {
                        Text(movie.title).font(.caption.weight(.semibold)).multilineTextAlignment(.center)
                            .foregroundStyle(.secondary).padding(8)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            Text(movie.title).font(.caption.weight(.semibold)).lineLimit(1)
            Text(meta).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(width: width)
        .contentShape(Rectangle())
    }

    private var meta: String {
        [movie.year.map(String.init), movie.rating.map { String(format: "★ %.1f", $0) }].compactMap { $0 }.joined(separator: " · ")
    }
}

// MARK: - Film page (Apple TV app style)

struct MovieDetailView: View {
    let movie: XtreamMovie
    @Environment(\.appEnvironment) private var appEnvironment
    @State private var info: XtreamMovieInfo?
    @State private var error: String?

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                ZStack(alignment: .bottom) {
                    AsyncImage(url: info?.backdrop ?? movie.poster) { image in
                        image.resizable().scaledToFill()
                    } placeholder: { Color.secondary.opacity(0.15) }
                    .frame(height: 520)
                    .frame(maxWidth: .infinity)
                    .clipped()
                    LinearGradient(colors: [.clear, .black.opacity(0.6), .black], startPoint: .center, endPoint: .bottom)
                    VStack(spacing: 12) {
                        Text(movie.title)
                            .font(.largeTitle.weight(.heavy))
                            .multilineTextAlignment(.center)
                            .lineLimit(3)
                        Text(metaLine).font(.subheadline).foregroundStyle(.secondary)
                        Button(action: play) {
                            Label("Play", systemImage: "play.fill")
                                .font(.headline)
                                .frame(maxWidth: .infinity, minHeight: 50)
                                .foregroundStyle(.black)
                                .background(.white, in: Capsule())
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .padding(.horizontal, 40)
                        if let error { Text(error).font(.footnote).foregroundStyle(.red) }
                    }
                    .padding(.horizontal)
                    .padding(.bottom, 16)
                }
                VStack(alignment: .leading, spacing: 16) {
                    if let plot = info?.plot { Text(plot).font(.callout) }
                    if let cast = info?.cast { detail("Cast", cast) }
                    if let director = info?.director { detail("Director", director) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
        }
        .background(Color.black)
        .ignoresSafeArea(edges: .top)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarBackground(.hidden, for: .navigationBar)
        .task { info = await XtreamClient.shared.movieInfo(movie) }
    }

    private var metaLine: String {
        var parts = ["Movie"]
        if let genre = info?.genre { parts.append(genre.components(separatedBy: ",").prefix(2).map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " · ")) }
        if let y = movie.year { parts.append(String(y)) }
        if let d = info?.duration, d > 0 { parts.append("\(Int(d) / 3600)h \(Int(d) % 3600 / 60)m") }
        return parts.joined(separator: " · ")
    }

    private func detail(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label).font(.headline)
            Text(value).font(.subheadline).foregroundStyle(.secondary)
        }
    }

    private func play() {
        Task { @MainActor in
            do { try await XtreamPlayback.play(movie, info: info, in: appEnvironment) }
            catch { self.error = error.localizedDescription }
        }
    }
}

// MARK: - All films

struct MoviesView: View {
    var initialCategory: String? = nil
    @State private var store = IPTVHomeStore.shared
    @State private var categories: [XtreamCategory] = []
    @State private var selected: String?
    @State private var movies: [XtreamMovie] = []
    @State private var query = ""
    @State private var loading = false

    private var shown: [XtreamMovie] {
        query.isEmpty ? movies : movies.filter { $0.name.localizedCaseInsensitiveContains(query) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(categories) { c in
                            Button { selected = c.id } label: {
                                HStack(spacing: 4) {
                                    if store.contains(.movies, c.id) { Image(systemName: "house.fill").font(.caption2) }
                                    Text(c.name).lineLimit(1)
                                }
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 14).padding(.vertical, 8)
                                .background(selected == c.id ? Color.primary : Color.secondary.opacity(0.18), in: Capsule())
                                .foregroundStyle(selected == c.id ? Color(white: 0.08) : Color.primary)
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button(store.contains(.movies, c.id) ? "Remove from Home" : "Show on Home",
                                       systemImage: store.contains(.movies, c.id) ? "house.slash" : "house") { store.toggle(.movies, c) }
                            }
                        }
                    }
                    .padding(.horizontal)
                }
                if loading && movies.isEmpty {
                    ProgressView().frame(maxWidth: .infinity).padding(.top, 60)
                } else {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 105), spacing: 14)], spacing: 18) {
                        ForEach(shown) { movie in
                            NavigationLink { MovieDetailView(movie: movie) } label: { MoviePoster(movie: movie, width: nil) }
                                .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal)
                }
            }
            .padding(.vertical)
        }
        .navigationTitle("Movies")
        .toolbarTitleDisplayMode(.inlineLarge)
        .searchable(text: $query, prompt: "Movies")
        .task {
            if categories.isEmpty {
                categories = (try? await XtreamClient.shared.movieCategories()) ?? []
                let year = String(Calendar.current.component(.year, from: .now))
                selected = initialCategory ?? categories.first(where: { $0.name.contains(year) })?.id ?? categories.first?.id
            }
        }
        .task(id: selected) {
            guard let selected else { return }
            loading = true
            movies = (try? await XtreamClient.shared.movies(in: selected)) ?? []
            loading = false
        }
    }
}
#endif
