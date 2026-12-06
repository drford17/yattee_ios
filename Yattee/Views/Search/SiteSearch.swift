//
//  SiteSearch.swift
//  Yattee
//
//  Fork: per-site search for Yattee Server. The site list comes from the
//  server's /info endpoint, so sites added in the server admin appear here
//  automatically. YouTube keeps using the native search; other sites are
//  searched by turning the query into a site page that yt-dlp can list
//  (via /api/v1/extract/channel).
//

import Foundation
import SwiftUI

// MARK: - Site Model

/// How a site turns the text in the search field into something to list.
enum SiteSearchMode: Sendable, Equatable {
    /// YouTube: the app's built-in search.
    case native
    /// Free-text search page that yt-dlp can list. `{q}` is the URL-encoded query.
    case query(template: String)
    /// The query is a channel/user name. `{q}` is the name as typed.
    case user(template: String)
    /// No search possible: paste a link instead.
    case linkOnly
}

struct SiteSearchSite: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let symbol: String
    let mode: SiteSearchMode
    let prompt: String

    static func == (lhs: SiteSearchSite, rhs: SiteSearchSite) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }

    /// The URL to list for this query, or nil for native/link-only sites.
    func listURL(for query: String) -> URL? {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        switch mode {
        case .native, .linkOnly:
            return nil
        case .query(let template):
            let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? trimmed
            return URL(string: template.replacingOccurrences(of: "{q}", with: encoded))
        case .user(let template):
            let slug = trimmed
                .replacingOccurrences(of: "@", with: "")
                .replacingOccurrences(of: " ", with: "")
            let encoded = slug.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? slug
            return URL(string: template.replacingOccurrences(of: "{q}", with: encoded))
        }
    }
}

// MARK: - Known Sites

enum SiteSearchRegistry {
    static let youtube = SiteSearchSite(
        id: "youtube", name: "YouTube", symbol: "play.rectangle.fill",
        mode: .native, prompt: "Search YouTube"
    )

    /// Maps a server site (name + extractor pattern) to a search definition.
    /// Unknown sites still show up, as link-only.
    static func site(name: String, pattern: String?) -> SiteSearchSite {
        let key = ((pattern ?? "") + " " + name).lowercased()

        func has(_ needle: String) -> Bool { key.contains(needle) }

        if has("youtube") { return youtube }
        if has("twitch") {
            return SiteSearchSite(
                id: "twitch", name: name, symbol: "dot.radiowaves.left.and.right",
                mode: .user(template: "https://www.twitch.tv/{q}/videos"),
                prompt: "Twitch channel name"
            )
        }
        if has("vimeo") {
            return SiteSearchSite(
                id: "vimeo", name: name, symbol: "film",
                mode: .user(template: "https://vimeo.com/{q}"),
                prompt: "Vimeo user name"
            )
        }
        if has("soundcloud") {
            return SiteSearchSite(
                id: "soundcloud", name: name, symbol: "waveform",
                mode: .user(template: "https://soundcloud.com/{q}"),
                prompt: "SoundCloud artist name"
            )
        }
        if has("dailymotion") {
            return SiteSearchSite(
                id: "dailymotion", name: name, symbol: "play.tv",
                mode: .query(template: "https://www.dailymotion.com/search/{q}/videos"),
                prompt: "Search Dailymotion"
            )
        }
        if has("nico") {
            return SiteSearchSite(
                id: "niconico", name: name, symbol: "play.circle",
                mode: .query(template: "https://www.nicovideo.jp/search/{q}"),
                prompt: "Search Niconico"
            )
        }
        if has("youporn") {
            return SiteSearchSite(
                id: "youporn", name: name, symbol: "tag",
                mode: .user(template: "https://www.youporn.com/porntags/{q}/"),
                prompt: "YouPorn tag"
            )
        }
        let id = (pattern?.isEmpty == false ? pattern! : name).lowercased()
        return SiteSearchSite(
            id: id, name: name, symbol: "link",
            mode: .linkOnly, prompt: "Paste a \(name) link"
        )
    }
}

// MARK: - Model

@MainActor
@Observable
final class SiteSearchModel {
    private(set) var sites: [SiteSearchSite] = []
    var selectedSite: SiteSearchSite = SiteSearchRegistry.youtube

    private(set) var videos: [Video] = []
    private(set) var isLoading = false
    private(set) var errorMessage: String?
    private(set) var hasSearched = false
    private var nextPage: Int?
    private var lastURL: URL?

    @ObservationIgnored private var loadedForInstanceID: UUID?
    @ObservationIgnored private var searchTask: Task<Void, Never>?

    private static let selectedSiteKey = "fork.siteSearch.selectedSiteID"

    /// True when the selected site is searched by this model, not the built-in search.
    var isActive: Bool { selectedSite.mode != .native }

    var hasMore: Bool { nextPage != nil }

    // MARK: Sites

    func loadSites(instance: Instance?, appEnvironment: AppEnvironment?) async {
        guard let instance, instance.isYatteeServerInstance, let appEnvironment else {
            sites = []
            selectedSite = SiteSearchRegistry.youtube
            return
        }
        guard loadedForInstanceID != instance.id || sites.isEmpty else { return }

        do {
            let api = await makeAPI(instance: instance, appEnvironment: appEnvironment)
            let info = try await api.fetchServerInfo(for: instance)
            var result: [SiteSearchSite] = [SiteSearchRegistry.youtube]
            for site in info.sites ?? [] {
                let mapped = SiteSearchRegistry.site(name: site.name, pattern: site.extractorPattern)
                if !result.contains(mapped) { result.append(mapped) }
            }
            sites = result
            loadedForInstanceID = instance.id

            let savedID = UserDefaults.standard.string(forKey: Self.selectedSiteKey)
            selectedSite = result.first(where: { $0.id == savedID }) ?? SiteSearchRegistry.youtube
        } catch {
            sites = []
            selectedSite = SiteSearchRegistry.youtube
        }
    }

    /// Forces a reload next time (e.g. pull to refresh after adding a site on the server).
    func invalidateSites() {
        loadedForInstanceID = nil
    }

    func select(_ site: SiteSearchSite) {
        selectedSite = site
        UserDefaults.standard.set(site.id, forKey: Self.selectedSiteKey)
        clear()
    }

    // MARK: Search

    func clear() {
        searchTask?.cancel()
        videos = []
        errorMessage = nil
        hasSearched = false
        isLoading = false
        nextPage = nil
        lastURL = nil
    }

    func search(query: String, instance: Instance?, appEnvironment: AppEnvironment?) {
        guard isActive, let instance, let appEnvironment else { return }
        clear()

        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        // A pasted link always works, whatever the selected site.
        let pastedURL = URL(string: trimmed).flatMap { $0.scheme?.hasPrefix("http") == true ? $0 : nil }
        guard let url = pastedURL ?? selectedSite.listURL(for: trimmed) else {
            hasSearched = true
            errorMessage = "\(selectedSite.name) can't be searched. Paste a link to a video or channel instead."
            return
        }

        lastURL = url
        hasSearched = true
        isLoading = true
        searchTask = Task {
            await self.fetch(url: url, page: 1, instance: instance, appEnvironment: appEnvironment, allowSingleVideo: true)
        }
    }

    func loadMore(instance: Instance?, appEnvironment: AppEnvironment?) {
        guard let page = nextPage, let url = lastURL, let instance, let appEnvironment, !isLoading else { return }
        isLoading = true
        searchTask = Task {
            await self.fetch(url: url, page: page, instance: instance, appEnvironment: appEnvironment, allowSingleVideo: false)
        }
    }

    private func fetch(url: URL, page: Int, instance: Instance, appEnvironment: AppEnvironment, allowSingleVideo: Bool) async {
        let api = await makeAPI(instance: instance, appEnvironment: appEnvironment)
        do {
            let result = try await api.extractChannel(url: url, page: page, instance: instance)
            guard !Task.isCancelled else { return }
            videos.append(contentsOf: result.videos)
            nextPage = result.continuation.flatMap(Int.init)
            if videos.isEmpty { errorMessage = "No results on \(selectedSite.name)." }
        } catch {
            guard !Task.isCancelled else { return }
            // Not a list page: maybe it is a single video link (e.g. a Twitch live stream).
            if allowSingleVideo, let single = try? await api.extractURL(url, instance: instance) {
                videos = [single.video]
                nextPage = nil
            } else if videos.isEmpty {
                errorMessage = Self.friendlyMessage(for: error, site: selectedSite)
            }
        }
        isLoading = false
    }

    private func makeAPI(instance: Instance, appEnvironment: AppEnvironment) async -> YatteeServerAPI {
        let httpClient = HTTPClient()
        if let authHeader = appEnvironment.basicAuthCredentialsManager.basicAuthHeader(for: instance) {
            await httpClient.setDefaultHeaders(["Authorization": authHeader])
        }
        return YatteeServerAPI(httpClient: httpClient)
    }

    private static func friendlyMessage(for error: Error, site: SiteSearchSite) -> String {
        let text = String(describing: error)
        if text.contains("403") {
            return "\(site.name) is not enabled on your server. Turn it on under Sites in the server admin."
        }
        if text.contains("422") {
            return "Nothing found on \(site.name) for that. Check the spelling, or paste a link."
        }
        return "Couldn't load \(site.name) right now. Pull to try again."
    }
}

// MARK: - Site Picker

/// Horizontally scrolling site chips, styled with Liquid Glass on iOS 26+.
struct SiteSearchPicker: View {
    let sites: [SiteSearchSite]
    let selected: SiteSearchSite
    let onSelect: (SiteSearchSite) -> Void

    var body: some View {
        if sites.count > 1 {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(sites) { site in
                        chip(for: site)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 6)
            }
            .scrollClipDisabled()
            .accessibilityLabel("Search site")
        }
    }

    @ViewBuilder
    private func chip(for site: SiteSearchSite) -> some View {
        let isSelected = site == selected
        Button {
            withAnimation(.snappy) { onSelect(site) }
        } label: {
            Label(site.name, systemImage: site.symbol)
                .font(.subheadline.weight(isSelected ? .semibold : .regular))
                .lineLimit(1)
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .foregroundStyle(isSelected ? Color.white : Color.primary)
        .glassBackground(
            isSelected ? .tinted(.accentColor) : .regular,
            in: .capsule,
            fallback: .thinMaterial
        )
        #if os(iOS)
        .sensoryFeedback(.selection, trigger: isSelected)
        #endif
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityHint(site.prompt)
    }
}

// MARK: - Results

struct SiteSearchResultsView: View {
    let model: SiteSearchModel
    let rowStyle: VideoRowStyle
    let onLoadMore: () -> Void
    let onRetry: () -> Void

    var body: some View {
        Group {
            if model.isLoading && model.videos.isEmpty {
                VStack(spacing: 12) {
                    ProgressView()
                    Text("Searching \(model.selectedSite.name)…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let message = model.errorMessage, model.videos.isEmpty {
                ContentUnavailableView {
                    Label(model.selectedSite.name, systemImage: model.selectedSite.symbol)
                } description: {
                    Text(message)
                } actions: {
                    Button("Try Again", action: onRetry)
                        .buttonStyle(.borderedProminent)
                }
            } else if model.hasSearched {
                List {
                    ForEach(Array(model.videos.enumerated()), id: \.offset) { index, video in
                        VideoRowView(video: video, style: rowStyle)
                            .tappableVideo(
                                video,
                                sourceLabel: model.selectedSite.name,
                                videoList: model.videos,
                                videoIndex: index
                            )
                            .onAppear {
                                if index >= model.videos.count - 3 { onLoadMore() }
                            }
                    }
                    if model.isLoading {
                        HStack { Spacer(); ProgressView(); Spacer() }
                            #if !os(tvOS)
                            .listRowSeparator(.hidden)
                            #endif
                    }
                }
                .listStyle(.plain)
                .refreshable { onRetry() }
            } else {
                ContentUnavailableView(
                    model.selectedSite.name,
                    systemImage: model.selectedSite.symbol,
                    description: Text(model.selectedSite.prompt)
                )
            }
        }
    }
}
