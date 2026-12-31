import Foundation
import Combine

@MainActor
final class MusicLibrary: ObservableObject {
    @Published private(set) var songs: [Song] = []
    @Published private(set) var server: URL?
    static let liveServer = "https://madinenimusic.madineni.xyz"
    /// Set per build by MUSIC_DEFAULT_SERVER, so a beta build can start on staging instead of the live server.
    static let defaultServer: String = {
        let value = Bundle.main.object(forInfoDictionaryKey: "MusicDefaultServer") as? String ?? ""
        return value.isEmpty ? liveServer : value
    }()
    /// A build with another default keeps its own saved address, so it never inherits the live one from an earlier install.
    static let serverKey = defaultServer == liveServer ? "musicServerURL" : "musicServerURL@" + defaultServer
    @Published var serverText: String
    @Published private(set) var loading = false
    @Published private(set) var hasLoaded = false
    @Published private(set) var lastRefreshed: Date?
    @Published var error: String?
    @Published private(set) var playlists: [MusicPlaylist] = []
    @Published var playlistError: String?
    /// Optional bearer token for playlist changes. Typed by the user, kept in memory only (never persisted or logged),
    /// sent only on POST/DELETE over HTTPS, and cleared when the app switches to a different server.
    @Published var writeToken = ""

    @Published private(set) var albums: [AlbumGroup] = []
    @Published private(set) var favoriteIDs: Set<Int>
    @Published private(set) var loadMessage = "Connecting to your music server…"
    @Published private(set) var loadIssue: String?
    struct Account: Equatable { let server: URL; let token: String; let userID: String }
    /// Set while signed in: favorites, history and playlists then belong to this account.
    @Published private(set) var account: Account?
    @Published private(set) var serverHistory: [Song] = []
    private var loadTask: Task<Bool, Never>?
    private var timedOut = false
    /// Changes when a load is abandoned, so its cleanup cannot disturb the next one.
    private var loadID = 0
    private var resumeBase: URL?
    private var resumeCatalog: SongCatalogAccumulator?
    private var resumeOffset = 0
    private var artworkTask: Task<Void, Never>?
    @Published private(set) var albumArtwork: [Int: String] = [:]
    private let session: URLSession
    private let defaults: UserDefaults
    private let pageSize: Int
    private let fetchArtwork: Bool

    init(session: URLSession = .shared, fetchArtwork: Bool = true, defaults: UserDefaults = .standard, pageSize: Int = 500) {
        self.session = session
        self.fetchArtwork = fetchArtwork
        self.defaults = defaults
        self.pageSize = max(1, pageSize)
        self.favoriteIDs = Set(defaults.array(forKey: "favoriteSongIDs") as? [Int] ?? [])
        if let stored = defaults.string(forKey: Self.serverKey), let url = try? ServerAddress.parse(stored) {
            serverText = url.absoluteString
        } else { serverText = Self.defaultServer }
    }

    @discardableResult
    func connect(to candidate: String? = nil) async -> Bool {
        guard !loading else { return false }
        loading = true
        error = nil
        loadIssue = nil
        timedOut = false
        loadMessage = "Connecting to your music server…"
        let operation = Task { await self.loadCatalog(candidate: candidate) }
        loadTask = operation
        loadID += 1
        let id = loadID
        let deadline = Task {
            do { try await Task.sleep(nanoseconds: 45_000_000_000) } catch { return }
            self.timedOut = true
            operation.cancel()
        }
        defer { deadline.cancel(); if id == loadID { loadTask = nil; loading = false } }
        return await withTaskCancellationHandler(operation: { await operation.value }, onCancel: { operation.cancel() })
    }

    func cancelLoading() { loadTask?.cancel() }

    var favoriteSongs: [Song] { songs.filter { favoriteIDs.contains($0.id) } }

    func isFavorite(_ song: Song) -> Bool { favoriteIDs.contains(song.id) }

    func toggleFavorite(_ song: Song) {
        if !favoriteIDs.insert(song.id).inserted { favoriteIDs.remove(song.id) }
        defaults.set(favoriteIDs.sorted(), forKey: "favoriteSongIDs")
        guard account != nil else { return }
        queueFavorite(song.id, favoriteIDs.contains(song.id))
        Task { await flushFavorites() }
    }

    // MARK: Account sync

    func useAccount(_ value: Account) {
        let owner = defaults.string(forKey: "libraryOwner")
        if owner != value.userID {
            // Favorites made before signing in join the account; another account's never do.
            if owner == nil { for id in favoriteIDs { queueFavorite(id, true) } }
            else { favoriteIDs = []; defaults.removeObject(forKey: "pendingFavorites") }
            defaults.set(value.userID, forKey: "libraryOwner")
        }
        account = value
        playlists = []
    }

    func signedOut() {
        account = nil
        playlists = []
        serverHistory = []
        favoriteIDs = []
        for key in ["favoriteSongIDs", "pendingFavorites", "libraryOwner"] { defaults.removeObject(forKey: key) }
        // A private server's catalog must not outlive the session; an open one simply reloads.
        // A load in progress must not put the old catalog back.
        loadTask?.cancel(); loadTask = nil; loading = false; loadID += 1
        resumeBase = nil; resumeCatalog = nil; resumeOffset = 0
        artworkTask?.cancel()
        songs = []; albums = []; albumArtwork = [:]; hasLoaded = false
        Task { await connect(); await refreshPlaylists() }
    }

    /// Changes not yet accepted by the server, so an offline tap is not lost.
    private var pendingFavorites: [String: Bool] { defaults.dictionary(forKey: "pendingFavorites") as? [String: Bool] ?? [:] }

    private func queueFavorite(_ id: Int, _ saved: Bool) {
        var pending = pendingFavorites
        pending[String(id)] = saved
        defaults.set(pending, forKey: "pendingFavorites")
    }

    private func flushFavorites() async {
        for (id, saved) in pendingFavorites {
            do { _ = try await accountRequest("favorites/\(id)", method: saved ? "PUT" : "DELETE") }
            catch { return }
            var pending = pendingFavorites
            if pending[id] == saved { pending[id] = nil }
            defaults.set(pending, forKey: "pendingFavorites")
        }
    }

    func syncAccount() async {
        guard account != nil else { return }
        await flushFavorites()
        if pendingFavorites.isEmpty, let data = try? await accountRequest("favorites"),
           let page = try? JSONDecoder().decode(SongPage.self, from: data) {
            favoriteIDs = Set(page.songs.map(\.id))
            defaults.set(favoriteIDs.sorted(), forKey: "favoriteSongIDs")
        }
        if let data = try? await accountRequest("history"), let page = try? JSONDecoder().decode(SongPage.self, from: data) {
            serverHistory = page.songs
        }
        _ = await refreshPlaylists()
    }

    func recordPlay(_ id: Int) async { _ = try? await accountRequest("history/\(id)", method: "POST") }
    func clearServerHistory() async {
        serverHistory = []
        _ = try? await accountRequest("history", method: "DELETE")
    }

    private func accountRequest(_ path: String, method: String = "GET", body: Data? = nil) async throws -> Data {
        guard let account else { throw PlaylistError.response("Sign in first.") }
        var url = account.server
        for component in ("api/auth/library/" + path).split(separator: "/") { url.appendPathComponent(String(component)) }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = method
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer " + account.token, forHTTPHeaderField: "Authorization")
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        // The bearer token must not follow a redirect.
        let (data, response) = try await session.data(for: request, delegate: NoRedirect())
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw PlaylistError.response((try? JSONDecoder().decode(APIErrorResponse.self, from: data))?.error ?? "The request failed. Check your server connection.")
        }
        return data
    }

    /// Backend contract: GET /api/songs/:id/lyrics (see backend/madineni-lyrics.cjs).
    /// The response carries LRC text in data.syncedLyrics; see `LyricsPayload`.
    func loadLyrics(for song: Song) async throws -> [LyricLine] {
        guard let server else { throw LyricsError.unavailable }
        var url = server
        for component in ["api", "songs", String(song.id), "lyrics"] { url.appendPathComponent(component) }
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        request.setValue("application/json, text/plain", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw LyricsError.unavailable
        }
        // A null syncedLyrics (plain-only or instrumental track) means nothing to sync.
        guard let raw = LyricsPayload.lrc(from: data) else { throw LyricsError.unavailable }
        let lines = LyricLine.parseLRC(raw)
        guard !lines.isEmpty else { throw LyricsError.unavailable }
        return lines
    }

    private func publish(_ values: [Song], server base: URL) {
        if server != nil && server != base { writeToken = "" }
        if server != base || albumArtwork.isEmpty {
            albumArtwork = [:]
            artworkTask?.cancel()
            if fetchArtwork { artworkTask = Task { await self.fetchAlbumArtwork(base) } }
        }
        songs = values
        albums = Dictionary(grouping: values, by: \.albumKey).map { key, songs in
            AlbumGroup(id: key, title: songs.first?.albumName ?? "Unknown album", songs: songs.sorted {
                if $0.track_number != $1.track_number { return ($0.track_number ?? Int.max) < ($1.track_number ?? Int.max) }
                return $0.id < $1.id
            })
        }.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        server = base
    }

    private func fetchAlbumArtwork(_ base: URL) async {
        var request = URLRequest(url: base.appendingPathComponent("api/albums"))
        request.timeoutInterval = 12
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let records = try? JSONDecoder().decode([AlbumArtwork].self, from: data),
              !Task.isCancelled, server == base else { return }
        var covers: [Int: String] = [:]
        for record in records {
            if let path = record.cover_path ?? record.cover_art, !path.isEmpty { covers[record.id] = path }
        }
        albumArtwork = covers
    }

    func artworkURLs(song: Song?, album: AlbumGroup? = nil, source: URL? = nil) -> [URL] {
        guard let base = source ?? server else { return [] }
        let tracks = album?.songs ?? song.map { [$0] } ?? []
        var urls: [URL] = []
        func add(_ path: String?) {
            guard let path, let url = URL(string: path, relativeTo: base)?.absoluteURL,
                  ServerAddress.sameOrigin(url, base), !urls.contains(url) else { return }
            urls.append(url)
        }
        if base == server, let id = tracks.first?.album_id { add(albumArtwork[id]) }
        for track in tracks.prefix(12) { add(track.cover_art) }
        for track in tracks.prefix(3) { add("/covers/\(track.id).jpg") }
        return urls
    }

    @discardableResult
    func refreshPlaylists() async -> Bool {
        guard let server = account?.server ?? server else { return false }
        do {
            let data = account != nil ? try await accountRequest("playlists") : try await playlistRequest("api/playlists", server: server)
            let page = try JSONDecoder().decode(PlaylistPage.self, from: data)
            playlists = page.data.filter { $0.id > 0 }
            playlistError = nil
            return true
        } catch {
            playlistError = error.localizedDescription
            return false
        }
    }

    func createPlaylist(name: String) async -> Bool {
        guard let server else { playlistError = "Connect to your music server first."; return false }
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { playlistError = "Enter a playlist name."; return false }
        do {
            let body = try JSONSerialization.data(withJSONObject: ["name": clean, "description": ""])
            if account != nil { _ = try await accountRequest("playlists", method: "POST", body: body) }
            else { _ = try await playlistRequest("api/playlists", server: server, method: "POST", body: body) }
            return await refreshPlaylists()
        } catch { playlistError = error.localizedDescription; return false }
    }

    func loadPlaylistSongs(_ playlist: MusicPlaylist) async -> [Song]? {
        guard let server else { playlistError = "Connect to your music server first."; return nil }
        do {
            let data = account != nil ? try await accountRequest("playlists/\(playlist.id)/songs")
                : try await playlistRequest("api/playlists/\(playlist.id)/songs", server: server)
            let page = try JSONDecoder().decode(SongPage.self, from: data)
            playlistError = nil
            // Use the full catalog row when available, preserving album IDs and artwork metadata.
            let catalog = Dictionary(songs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            return page.songs.map { catalog[$0.id] ?? $0 }
        } catch { playlistError = error.localizedDescription; return nil }
    }

    func add(_ song: Song, to playlist: MusicPlaylist) async -> Bool {
        guard let server else { playlistError = "Connect to your music server first."; return false }
        do {
            let body = try JSONSerialization.data(withJSONObject: ["song_id": song.id])
            if account != nil { _ = try await accountRequest("playlists/\(playlist.id)/songs/\(song.id)", method: "PUT") }
            else { _ = try await playlistRequest("api/playlists/\(playlist.id)/songs", server: server, method: "POST", body: body) }
            return await refreshPlaylists()
        } catch { playlistError = error.localizedDescription; return false }
    }

    func remove(_ song: Song, from playlist: MusicPlaylist) async -> Bool {
        guard let server else { playlistError = "Connect to your music server first."; return false }
        do {
            if account != nil { _ = try await accountRequest("playlists/\(playlist.id)/songs/\(song.id)", method: "DELETE") }
            else { _ = try await playlistRequest("api/playlists/\(playlist.id)/songs/\(song.id)", server: server, method: "DELETE") }
            _ = await refreshPlaylists()
            return true
        } catch { playlistError = error.localizedDescription; return false }
    }

    func deletePlaylist(_ playlist: MusicPlaylist) async -> Bool {
        guard let server else { playlistError = "Connect to your music server first."; return false }
        do {
            if account != nil { _ = try await accountRequest("playlists/\(playlist.id)", method: "DELETE") }
            else { _ = try await playlistRequest("api/playlists/\(playlist.id)", server: server, method: "DELETE") }
            return await refreshPlaylists()
        } catch { playlistError = error.localizedDescription; return false }
    }

    private func playlistRequest(_ path: String, server: URL, method: String = "GET", body: Data? = nil) async throws -> Data {
        var url = server
        for component in path.split(separator: "/") { url.appendPathComponent(String(component)) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        request.timeoutInterval = 15
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if method != "GET", !writeToken.isEmpty {
            guard server.scheme == "https" else {
                throw PlaylistError.response("An access token is only sent over HTTPS. Use an https:// server address or clear the token.")
            }
            request.setValue("Bearer \(writeToken)", forHTTPHeaderField: "Authorization")
        }
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            if let http = response as? HTTPURLResponse, http.statusCode == 401 || http.statusCode == 403 {
                throw PlaylistError.response("The server needs an access token for playlist changes. Add it in Server settings.")
            }
            let message = (try? JSONDecoder().decode(APIErrorResponse.self, from: data))?.details
                ?? (try? JSONDecoder().decode(APIErrorResponse.self, from: data))?.error
            if let message, message.contains("column ps.id does not exist") {
                throw PlaylistError.serverNeedsPlaylistOrderFix
            }
            throw PlaylistError.response(message ?? "The playlist request failed. Check your server connection.")
        }
        return data
    }

    private func loadCatalog(candidate: String?) async -> Bool {
        do {
            let base = try ServerAddress.parse(candidate ?? serverText)
            let progressive = !hasLoaded && (server == nil || server == base)
            let continuing = progressive && resumeBase == base
            var catalog = continuing ? (resumeCatalog ?? SongCatalogAccumulator()) : SongCatalogAccumulator()
            var offset = continuing ? resumeOffset : 0
            var pages = 0
            repeat {
                try Task.checkCancellation()
                guard var c = URLComponents(url: base.appendingPathComponent("api/songs"), resolvingAgainstBaseURL: false) else { throw MusicError.invalidServer }
                let limit = offset == 0 ? min(pageSize, 100) : pageSize
                c.queryItems = [URLQueryItem(name: "limit", value: "\(limit)"),
                               URLQueryItem(name: "offset", value: "\(offset)")]
                guard let url = c.url else { throw MusicError.invalidServer }
                var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData)
                request.timeoutInterval = 15
                request.setValue("application/json", forHTTPHeaderField: "Accept")
                let (data, response) = try await session.data(for: request)
                guard let http = response as? HTTPURLResponse else { throw MusicError.notJSON }
                guard (200..<300).contains(http.statusCode) else {
                    let apiError = try? JSONDecoder().decode(MusicAPIErrorEnvelope.self, from: data)
                    let detail = apiError?.details ?? apiError?.error
                    if let detail, !detail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        throw MusicError.serverResponse(http.statusCode, String(detail.prefix(400)))
                    }
                    throw MusicError.response(http.statusCode)
                }
                let page: [Song]
                do { page = try JSONDecoder().decode(SongPage.self, from: data).songs }
                catch {
                    if (try? JSONSerialization.jsonObject(with: data)) == nil { throw MusicError.notJSON }
                    let field: String
                    switch error {
                    case DecodingError.keyNotFound(let key, _): field = key.stringValue
                    case DecodingError.typeMismatch(_, let context), DecodingError.valueNotFound(_, let context), DecodingError.dataCorrupted(let context):
                        field = context.codingPath.last?.stringValue ?? "songs"
                    default: field = "songs"
                    }
                    throw MusicError.invalidCatalog(field)
                }
                try Task.checkCancellation()
                try catalog.append(page, pageSize: limit)
                if progressive && !catalog.songs.isEmpty {
                    // Show the first page promptly, then publish the complete
                    // catalog once pagination finishes. Publishing every page
                    // repeatedly rebuilds albums and redraws the home screen.
                    if offset == 0 { publish(catalog.songs, server: base) }
                    resumeBase = base
                    resumeCatalog = catalog
                    resumeOffset = offset + page.count
                }
                loadMessage = "Loaded \(catalog.songs.count) songs…"
                pages += 1
                guard pages < 200 else { throw MusicError.repeatedPage }
                if page.count < limit { break }
                offset += page.count
                try Task.checkCancellation()
            } while true
            try Task.checkCancellation()
            publish(catalog.songs, server: base)
            serverText = base.absoluteString
            defaults.set(serverText, forKey: Self.serverKey)
            loadMessage = "Library is ready"
            hasLoaded = true
            loadIssue = nil
            resumeBase = nil
            resumeCatalog = nil
            resumeOffset = 0
            lastRefreshed = Date()
            return true
        } catch {
            if error is CancellationError || (error as? URLError)?.code == .cancelled {
                loadIssue = timedOut ? "Loading took too long. Check the server connection, then tap Retry." : "Loading stopped. Tap Retry to finish loading your library."
                return false
            }
            if (error as? URLError)?.code == .timedOut {
                loadIssue = "Your server didn't respond in time. Tap Retry, or check Server settings."
            } else { loadIssue = error.localizedDescription }
            self.error = loadIssue
            return false
        }
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private struct PlaylistPage: Decodable { let data: [MusicPlaylist] }
private struct APIErrorResponse: Decodable { let error: String?; let details: String? }
private enum PlaylistError: LocalizedError {
    case response(String), serverNeedsPlaylistOrderFix
    var errorDescription: String? {
        switch self {
        case .response(let message): return message
        case .serverNeedsPlaylistOrderFix:
            return "The music server needs a small playlist fix. In backend/server.js, change the playlist songs query from ORDER BY ps.id ASC to ORDER BY ps.song_id ASC, then restart the server."
        }
    }
}
