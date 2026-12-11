//
//  XtreamClient.swift
//  Yattee
//
//  Live TV from an Xtream Codes IPTV provider: login, categories, channels, now/next (short EPG),
//  and each channel's stream URL for Yattee's own player.
//

import Foundation

// MARK: - Models

/// The provider login. The password lives in the Keychain (device only, never iCloud), not in here.
struct XtreamAccount: Codable, Hashable, Sendable {
    var server: URL
    var username: String
    /// Container the provider allows for live streams: m3u8 when offered, else ts.
    var liveFormat: String = "m3u8"
}

struct XtreamCategory: Codable, Hashable, Sendable, Identifiable {
    let id: String
    let name: String
}

struct XtreamChannel: Codable, Hashable, Sendable, Identifiable {
    let id: Int
    let name: String
    let logo: URL?
    let categoryID: String?
    let number: Int?
    let epgChannelID: String?
}

struct XtreamProgramme: Hashable, Sendable {
    let title: String
    let start: Date
    let end: Date

    func progress(at now: Date = .now) -> Double {
        guard end > start else { return 0 }
        return min(1, max(0, now.timeIntervalSince(start) / end.timeIntervalSince(start)))
    }
}

enum XtreamError: Error, LocalizedError, Equatable, Sendable {
    case notSignedIn
    case badServer
    case wrongLogin
    case expired
    case http(Int)
    case unreadable

    var errorDescription: String? {
        switch self {
        case .notSignedIn: "Add your IPTV provider first."
        case .badServer: "That server address doesn't look right."
        case .wrongLogin: "The provider refused the user name or password."
        case .expired: "The IPTV subscription has expired."
        case .http(let code): "The provider answered with error \(code)."
        case .unreadable: "The provider's answer couldn't be read."
        }
    }
}

// MARK: - Client

actor XtreamClient {
    static let shared = XtreamClient()

    private let store = KeychainCredentialStore(service: "stream.yattee.xtream")
    private let accountKey = "xtream.account"
    private let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.timeoutIntervalForRequest = 20
        return URLSession(configuration: c)
    }()
    private var epgCache: [Int: (at: Date, items: [XtreamProgramme])] = [:]

    // MARK: Account

    nonisolated var account: XtreamAccount? {
        guard let data = UserDefaults.standard.data(forKey: "xtream.account") else { return nil }
        return try? JSONDecoder().decode(XtreamAccount.self, from: data)
    }

    private var password: String? { store.value(forKey: "xtream.password") }

    /// Checks the login with the provider, then keeps it (password in the Keychain, this device only).
    func signIn(server: String, username: String, password: String) async throws {
        var text = server.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.contains("://") { text = "http://" + text }
        while text.hasSuffix("/") { text.removeLast() }
        guard let url = URL(string: text), url.host != nil else { throw XtreamError.badServer }
        var account = XtreamAccount(server: url, username: username.trimmingCharacters(in: .whitespaces))
        account.liveFormat = try await checkLogin(account, password: password)
        _ = store.set(password, forKey: "xtream.password", synchronizable: false)
        UserDefaults.standard.set(try JSONEncoder().encode(account), forKey: accountKey)
        epgCache = [:]
    }

    func signOut() {
        _ = store.delete(key: "xtream.password")
        UserDefaults.standard.removeObject(forKey: accountKey)
        epgCache = [:]
    }

    /// Checks the login; returns the live-stream container the provider allows.
    private func checkLogin(_ account: XtreamAccount, password: String) async throws -> String {
        let json = try await get(account, password: password, action: nil)
        guard let info = (json as? [String: Any])?["user_info"] as? [String: Any] else { throw XtreamError.wrongLogin }
        if (info["auth"] as? Int ?? Int("\(info["auth"] ?? "0")") ?? 0) != 1 { throw XtreamError.wrongLogin }
        if let status = info["status"] as? String, status.lowercased() == "expired" { throw XtreamError.expired }
        guard let formats = info["allowed_output_formats"] as? [String], !formats.isEmpty else { return "m3u8" }
        return formats.contains("m3u8") ? "m3u8" : (formats.contains("ts") ? "ts" : formats[0])
    }

    // MARK: Catalogue

    func categories() async throws -> [XtreamCategory] {
        let (account, password) = try signedIn()
        let rows = try await get(account, password: password, action: "get_live_categories") as? [[String: Any]] ?? []
        return rows.compactMap { r in
            guard let id = Self.string(r["category_id"]), let name = r["category_name"] as? String else { return nil }
            return XtreamCategory(id: id, name: name)
        }
    }

    /// All channels, or those of one category.
    func channels(in categoryID: String? = nil) async throws -> [XtreamChannel] {
        let (account, password) = try signedIn()
        var extra: [URLQueryItem] = []
        if let categoryID { extra.append(URLQueryItem(name: "category_id", value: categoryID)) }
        let rows = try await get(account, password: password, action: "get_live_streams", extra: extra) as? [[String: Any]] ?? []
        return rows.compactMap { r in
            guard let id = Self.int(r["stream_id"]), let name = r["name"] as? String else { return nil }
            let icon = (r["stream_icon"] as? String).flatMap { $0.isEmpty ? nil : URL(string: $0) }
            return XtreamChannel(id: id, name: name, logo: icon, categoryID: Self.string(r["category_id"]),
                                 number: Self.int(r["num"]), epgChannelID: r["epg_channel_id"] as? String)
        }
    }

    /// What's on now and next (cached for 5 minutes).
    func nowNext(_ channel: XtreamChannel) async -> [XtreamProgramme] {
        if let hit = epgCache[channel.id], Date.now.timeIntervalSince(hit.at) < 300 { return hit.items }
        guard let login = try? signedIn(),
              let json = try? await get(login.0, password: login.1, action: "get_short_epg",
                                       extra: [URLQueryItem(name: "stream_id", value: "\(channel.id)"), URLQueryItem(name: "limit", value: "2")]),
              let list = (json as? [String: Any])?["epg_listings"] as? [[String: Any]]
        else { return [] }
        let items: [XtreamProgramme] = list.compactMap { r in
            guard let start = Self.int(r["start_timestamp"]), let end = Self.int(r["stop_timestamp"]) else { return nil }
            // Titles come base64-encoded.
            let raw = r["title"] as? String ?? ""
            let title = Data(base64Encoded: raw).flatMap { String(data: $0, encoding: .utf8) } ?? raw
            return XtreamProgramme(title: title, start: Date(timeIntervalSince1970: TimeInterval(start)), end: Date(timeIntervalSince1970: TimeInterval(end)))
        }
        epgCache[channel.id] = (.now, items)
        return items
    }

    /// The live stream: `<server>/live/<user>/<password>/<id>.<m3u8|ts>`.
    func streamURL(for channel: XtreamChannel) throws -> URL {
        let (account, password) = try signedIn()
        let enc = { (s: String) in s.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/"))) ?? s }
        guard let url = URL(string: "\(account.server.absoluteString)/live/\(enc(account.username))/\(enc(password))/\(channel.id).\(account.liveFormat)")
        else { throw XtreamError.badServer }
        return url
    }

    // MARK: Plumbing

    private func signedIn() throws -> (XtreamAccount, String) {
        guard let account = account, let password = password else { throw XtreamError.notSignedIn }
        return (account, password)
    }

    private func get(_ account: XtreamAccount, password: String, action: String?, extra: [URLQueryItem] = []) async throws -> Any {
        guard var c = URLComponents(url: account.server.appendingPathComponent("player_api.php"), resolvingAgainstBaseURL: false)
        else { throw XtreamError.badServer }
        c.queryItems = [URLQueryItem(name: "username", value: account.username), URLQueryItem(name: "password", value: password)]
            + (action.map { [URLQueryItem(name: "action", value: $0)] } ?? []) + extra
        guard let url = c.url else { throw XtreamError.badServer }
        let (data, response) = try await session.data(from: url)
        if let code = (response as? HTTPURLResponse)?.statusCode, code != 200 {
            throw code == 401 || code == 403 ? XtreamError.wrongLogin : XtreamError.http(code)
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) else { throw XtreamError.unreadable }
        return json
    }

    private static func int(_ v: Any?) -> Int? {
        if let i = v as? Int { return i }
        if let s = v as? String { return Int(s) }
        if let d = v as? Double { return Int(d) }
        return nil
    }

    private static func string(_ v: Any?) -> String? {
        if let s = v as? String { return s }
        if let i = v as? Int { return String(i) }
        return nil
    }
}
