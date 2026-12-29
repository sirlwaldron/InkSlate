import Foundation
import SwiftUI
import Combine

// MARK: - TMDb API Models
struct TMDBResponse: Codable {
    let page: Int?
    let results: [TMDBItem]
    let totalPages: Int
    let totalResults: Int

    enum CodingKeys: String, CodingKey {
        case page
        case results
        case totalPages = "total_pages"
        case totalResults = "total_results"
    }
}

struct TMDBSearchPage {
    let items: [TMDBItem]
    let page: Int
    let totalPages: Int
}

// MARK: - Movie/TV Details
struct TMDBMovieDetails: Codable {
    let id: Int
    let title: String?
    let overview: String?
    let runtime: Int?
    let genres: [TMDBGenre]?
    let tagline: String?
    let budget: Int?
    let revenue: Int?
    let status: String?
    let releaseDate: String?
    let voteAverage: Double?
    let posterPath: String?
    let backdropPath: String?
    let originalLanguage: String?
    let originCountries: [String]?
    let credits: TMDBCredits?

    enum CodingKeys: String, CodingKey {
        case id, title, overview, runtime, genres, tagline, budget, revenue, status, credits
        case releaseDate = "release_date"
        case voteAverage = "vote_average"
        case posterPath = "poster_path"
        case backdropPath = "backdrop_path"
        case originalLanguage = "original_language"
        case originCountries = "origin_country"
    }
}

struct TMDBEpisodeSummary: Codable {
    let runtime: Int?
}

struct TMDBTVDetails: Codable {
    let id: Int
    let name: String?
    let overview: String?
    let episodeRunTime: [Int]?
    let lastEpisodeToAir: TMDBEpisodeSummary?
    let genres: [TMDBGenre]?
    let tagline: String?
    let status: String?
    let firstAirDate: String?
    let lastAirDate: String?
    let numberOfSeasons: Int?
    let numberOfEpisodes: Int?
    let voteAverage: Double?
    let posterPath: String?
    let backdropPath: String?
    let networks: [TMDBNetwork]?
    let createdBy: [TMDBCreator]?
    let originalLanguage: String?
    let originCountries: [String]?
    let credits: TMDBCredits?

    enum CodingKeys: String, CodingKey {
        case id, name, overview, genres, tagline, status, networks, credits
        case createdBy = "created_by"
        case episodeRunTime = "episode_run_time"
        case lastEpisodeToAir = "last_episode_to_air"
        case firstAirDate = "first_air_date"
        case lastAirDate = "last_air_date"
        case numberOfSeasons = "number_of_seasons"
        case numberOfEpisodes = "number_of_episodes"
        case voteAverage = "vote_average"
        case posterPath = "poster_path"
        case backdropPath = "backdrop_path"
        case originalLanguage = "original_language"
        case originCountries = "origin_country"
    }

    var averageRuntime: Int? {
        if let runtimes = episodeRunTime {
            let positive = runtimes.filter { $0 > 0 }
            if !positive.isEmpty {
                return positive.reduce(0, +) / positive.count
            }
        }
        if let lastRuntime = lastEpisodeToAir?.runtime, lastRuntime > 0 {
            return lastRuntime
        }
        return nil
    }
}

struct TMDBGenre: Codable, Identifiable {
    let id: Int
    let name: String
}

/// A series' creator, from the TV details `created_by` list (the credits `crew` rarely lists "Creator").
struct TMDBCreator: Codable, Identifiable {
    let id: Int
    let name: String
    let profilePath: String?

    enum CodingKeys: String, CodingKey {
        case id, name
        case profilePath = "profile_path"
    }
}

struct TMDBNetwork: Codable, Identifiable {
    let id: Int
    let name: String
    let logoPath: String?

    enum CodingKeys: String, CodingKey {
        case id, name
        case logoPath = "logo_path"
    }
}

// MARK: - Credits
struct TMDBCredits: Codable {
    /// Optional because `append_to_response=credits` omits `id` on the embedded credits object.
    let id: Int?
    let cast: [TMDBCastMember]
    let crew: [TMDBCrewMember]
}

struct TMDBCastMember: Codable, Identifiable {
    let id: Int
    let name: String
    let character: String?
    let profilePath: String?
    let order: Int?
    let creditId: String?

    enum CodingKeys: String, CodingKey {
        case id, name, character, order
        case profilePath = "profile_path"
        case creditId = "credit_id"
    }

    var uniqueKey: String {
        creditId ?? "\(id)-\(character ?? "")"
    }

    var profileURL: URL? {
        TMDBService.imageURL(path: profilePath, size: .profile)
    }
}

struct TMDBCrewMember: Codable, Identifiable {
    let id: Int
    let name: String
    let job: String
    let department: String?
    let profilePath: String?
    let creditId: String?

    enum CodingKeys: String, CodingKey {
        case id, name, job, department
        case profilePath = "profile_path"
        case creditId = "credit_id"
    }

    var uniqueKey: String {
        creditId ?? "\(id)-\(job)"
    }

    var profileURL: URL? {
        TMDBService.imageURL(path: profilePath, size: .profile)
    }
}

// MARK: - Combined Details Response
struct TMDBFullDetails {
    let title: String
    let overview: String?
    let tagline: String?
    let runtime: Int?
    let genres: [TMDBGenre]
    let status: String?
    let cast: [TMDBCastMember]
    let directors: [TMDBCrewMember]
    let writers: [TMDBCrewMember]
    let numberOfSeasons: Int?
    let numberOfEpisodes: Int?
    let originalLanguage: String?
    let originCountries: [String]
    let networkNames: [String]
}

// MARK: - Want to Watch category (movie/TV details + genres only; no extra APIs)
enum WantToWatchMediaCategory {
    static func fromTMDBGenres(
        isMovie: Bool,
        genres: [TMDBGenre],
        overview: String? = nil,
        originalLanguage: String? = nil,
        originCountries: [String]? = nil,
        networkNames: [String]? = nil
    ) -> String {
        let lang = originalLanguage?.lowercased() ?? ""
        let countryUpper = Set((originCountries ?? []).map { $0.uppercased() })
        let networksLower = (networkNames ?? []).map { $0.lowercased() }

        func hasAnimationGenre() -> Bool {
            genres.contains { genre in
                genre.id == 16
                    || genre.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "animation"
            }
        }

        if genres.contains(where: { $0.name.lowercased().contains("anime") }) {
            return "anime"
        }

        let animeNetworkHints = [
            "crunchyroll", "funimation", "hidive", "aniplex", "viz media",
            "shonen jump", "mappa", "toei animation", "muse asia", "muse communication"
        ]
        if !isMovie,
           hasAnimationGenre(),
           networksLower.contains(where: { net in
               animeNetworkHints.contains { hint in net.contains(hint) }
           }) {
            return "anime"
        }

        let jpAnimation = (lang == "ja" || countryUpper.contains("JP")) && hasAnimationGenre()
        if jpAnimation { return "anime" }

        return isMovie ? "movie" : "tv"
    }
}

struct TMDBItem: Codable, Identifiable {
    let id: Int
    let title: String?
    let name: String?
    let overview: String?
    let posterPath: String?
    let backdropPath: String?
    let voteAverage: Double?
    let voteCount: Int?
    let releaseDate: String?
    let firstAirDate: String?
    let mediaType: String?

    enum CodingKeys: String, CodingKey {
        case id
        case title
        case name
        case overview
        case posterPath = "poster_path"
        case backdropPath = "backdrop_path"
        case voteAverage = "vote_average"
        case voteCount = "vote_count"
        case releaseDate = "release_date"
        case firstAirDate = "first_air_date"
        case mediaType = "media_type"
    }

    var uniqueKey: String {
        "\(mediaType ?? "unknown")-\(id)"
    }

    var displayTitle: String {
        return title ?? name ?? "Unknown"
    }

    var displayDate: String? {
        return releaseDate ?? firstAirDate
    }

    var isMovie: Bool {
        return mediaType == "movie" || (mediaType == nil && title != nil)
    }

    var isTVShow: Bool {
        return mediaType == "tv" || (mediaType == nil && name != nil)
    }

    var mediaTypeDisplay: String {
        if isMovie { return "Movie" }
        if isTVShow { return "TV Show" }
        return "Unknown"
    }

    /// Small poster size (`w185`) for compact thumbnails.
    var smallPosterURL: URL? {
        TMDBService.imageURL(path: posterPath, size: .posterSmall)
    }

    /// Lightweight poster size (`w342`) for 96–128pt grid and shelf cards.
    var thumbnailPosterURL: URL? {
        TMDBService.imageURL(path: posterPath, size: .posterThumbnail)
    }

    /// Full hero poster size (`w500`) for detail views.
    var posterURL: URL? {
        TMDBService.imageURL(path: posterPath, size: .posterDetail)
    }

    var backdropURL: URL? {
        TMDBService.imageURL(path: backdropPath, size: .backdrop)
    }

    var rating: Double {
        return voteAverage ?? 0.0
    }

    var ratingCount: Int {
        return voteCount ?? 0
    }
}

// MARK: - TMDb Image Sizing
enum TMDBImageSize {
    case profile
    case posterSmall
    case posterThumbnail
    case posterDetail
    case backdrop

    var pathSegment: String {
        switch self {
        case .profile, .posterSmall:
            return "w185"
        case .posterThumbnail:
            return "w342"
        case .posterDetail:
            return "w500"
        case .backdrop:
            return "w1280"
        }
    }
}

// MARK: - TMDb Service
class TMDBService: ObservableObject {
    static let shared = TMDBService()

    static func imageURL(path: String?, size: TMDBImageSize) -> URL? {
        guard let raw = path?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let normalizedPath = raw.hasPrefix("/") ? raw : "/\(raw)"
        var components = URLComponents()
        components.scheme = "https"
        components.host = "image.tmdb.org"
        components.path = "/t/p/\(size.pathSegment)\(normalizedPath)"
        return components.url
    }

    private let cacheLock = NSLock()
    private var detailsCache: [String: TMDBFullDetails] = [:]
    private var detailsCacheOrder: [String] = []
    private let maxCachedDetails = 120

    private init() {}

    // MARK: - URL Construction & Resilient Networking

    private func makeURL(path: String, queryItems: [URLQueryItem] = []) throws -> URL {
        guard let key = TMDBConfig.apiKey, !key.isEmpty else {
            throw TMDBError.missingAPIKey
        }
        var components = URLComponents()
        components.scheme = "https"
        components.host = "api.themoviedb.org"
        components.path = "/3" + path
        var items = [URLQueryItem(name: "api_key", value: key)]
        items.append(contentsOf: queryItems)
        components.queryItems = items
        guard let url = components.url else {
            throw TMDBError.invalidURL
        }
        return url
    }

    private func dataWithRetry(from url: URL, maxRetries: Int = 2) async throws -> Data {
        for attempt in 0...maxRetries {
            try Task.checkCancellation()
            let (data, response) = try await URLSession.shared.data(from: url)

            guard let http = response as? HTTPURLResponse else {
                throw TMDBError.invalidResponse
            }

            if http.statusCode == 200 {
                guard !data.isEmpty else {
                    throw TMDBError.noData
                }
                return data
            }

            if (http.statusCode == 429 || http.statusCode == 503), attempt < maxRetries {
                let retryAfterRaw = http.value(forHTTPHeaderField: "Retry-After")?
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let parsedDelay = retryAfterRaw.flatMap(Double.init)
                let fallbackDelay = Double(1 << attempt) // 1s, 2s
                let delaySeconds = min(max(parsedDelay ?? fallbackDelay, 0.25), 5.0)
                try await Task.sleep(nanoseconds: UInt64(delaySeconds * 1_000_000_000))
                continue
            }

            throw TMDBError.httpStatus(http.statusCode)
        }
        throw TMDBError.invalidResponse
    }

    // MARK: - Details Cache

    private func cacheKey(id: Int, isMovie: Bool) -> String {
        "\(isMovie ? "movie" : "tv")-\(id)"
    }

    func cachedFullDetails(id: Int, isMovie: Bool) -> TMDBFullDetails? {
        let key = cacheKey(id: id, isMovie: isMovie)
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return detailsCache[key]
    }

    private func storeCachedFullDetails(_ details: TMDBFullDetails, id: Int, isMovie: Bool) {
        let key = cacheKey(id: id, isMovie: isMovie)
        cacheLock.lock()
        if detailsCache[key] == nil {
            detailsCacheOrder.append(key)
        }
        detailsCache[key] = details
        while detailsCacheOrder.count > maxCachedDetails {
            let evicted = detailsCacheOrder.removeFirst()
            detailsCache.removeValue(forKey: evicted)
        }
        cacheLock.unlock()
    }

    // MARK: - Search Methods

    func searchMulti(query: String, page: Int = 1) async throws -> TMDBSearchPage {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return TMDBSearchPage(items: [], page: 1, totalPages: 1)
        }

        let safePage = max(1, page)
        let url = try makeURL(
            path: "/search/multi",
            queryItems: [
                URLQueryItem(name: "query", value: trimmed),
                URLQueryItem(name: "page", value: String(safePage))
            ]
        )

        let data = try await dataWithRetry(from: url)
        let tmdbResponse = try JSONDecoder().decode(TMDBResponse.self, from: data)

        let filtered = tmdbResponse.results.filter { item in
            item.mediaType == "movie" || item.mediaType == "tv"
        }
        return TMDBSearchPage(
            items: filtered,
            page: tmdbResponse.page ?? safePage,
            totalPages: max(1, tmdbResponse.totalPages)
        )
    }

    // MARK: - Fetch Details

    func fetchMovieDetails(id: Int, includeCredits: Bool = false) async throws -> TMDBMovieDetails {
        var queryItems: [URLQueryItem] = []
        if includeCredits {
            queryItems.append(URLQueryItem(name: "append_to_response", value: "credits"))
        }
        let url = try makeURL(path: "/movie/\(id)", queryItems: queryItems)
        let data = try await dataWithRetry(from: url)
        return try JSONDecoder().decode(TMDBMovieDetails.self, from: data)
    }

    func fetchTVDetails(id: Int, includeCredits: Bool = false) async throws -> TMDBTVDetails {
        var queryItems: [URLQueryItem] = []
        if includeCredits {
            queryItems.append(URLQueryItem(name: "append_to_response", value: "credits"))
        }
        let url = try makeURL(path: "/tv/\(id)", queryItems: queryItems)
        let data = try await dataWithRetry(from: url)
        return try JSONDecoder().decode(TMDBTVDetails.self, from: data)
    }

    func fetchCredits(id: Int, isMovie: Bool) async throws -> TMDBCredits {
        let mediaType = isMovie ? "movie" : "tv"
        let url = try makeURL(path: "/\(mediaType)/\(id)/credits")
        let data = try await dataWithRetry(from: url)
        return try JSONDecoder().decode(TMDBCredits.self, from: data)
    }

    /// Fetches full details + credits in a single HTTP request (`append_to_response=credits`)
    /// and caches the result in memory so reopens and library adds avoid redundant calls.
    func fetchFullDetails(id: Int, isMovie: Bool) async throws -> TMDBFullDetails {
        guard id > 0 else {
            throw TMDBError.invalidURL
        }
        if let cached = cachedFullDetails(id: id, isMovie: isMovie) {
            return cached
        }

        let fullDetails: TMDBFullDetails
        if isMovie {
            let details = try await fetchMovieDetails(id: id, includeCredits: true)
            let credits = details.credits ?? TMDBCredits(id: id, cast: [], crew: [])

            let directors = credits.crew.filter { $0.job == "Director" }
            let writers = credits.crew.filter { $0.job == "Screenplay" || $0.job == "Writer" }

            fullDetails = TMDBFullDetails(
                title: details.title ?? "Unknown",
                overview: details.overview,
                tagline: details.tagline,
                runtime: details.runtime,
                genres: details.genres ?? [],
                status: details.status,
                cast: Array(credits.cast.prefix(15)),
                directors: directors,
                writers: Array(writers.prefix(3)),
                numberOfSeasons: nil,
                numberOfEpisodes: nil,
                originalLanguage: details.originalLanguage,
                originCountries: details.originCountries ?? [],
                networkNames: []
            )
        } else {
            let details = try await fetchTVDetails(id: id, includeCredits: true)
            let credits = details.credits ?? TMDBCredits(id: id, cast: [], crew: [])

            // "Created By" must list the series' creators, not executive producers.
            var creators: [TMDBCrewMember] = (details.createdBy ?? []).map {
                TMDBCrewMember(id: $0.id, name: $0.name, job: "Creator", department: "Writing", profilePath: $0.profilePath, creditId: nil)
            }
            if creators.isEmpty {
                creators = credits.crew.filter { $0.job == "Creator" }
            }

            let netNames = (details.networks ?? []).map(\.name)
            fullDetails = TMDBFullDetails(
                title: details.name ?? "Unknown",
                overview: details.overview,
                tagline: details.tagline,
                runtime: details.averageRuntime,
                genres: details.genres ?? [],
                status: details.status,
                cast: Array(credits.cast.prefix(15)),
                directors: Array(creators.prefix(3)),
                writers: [],
                numberOfSeasons: details.numberOfSeasons,
                numberOfEpisodes: details.numberOfEpisodes,
                originalLanguage: details.originalLanguage,
                originCountries: details.originCountries ?? [],
                networkNames: netNames
            )
        }

        storeCachedFullDetails(fullDetails, id: id, isMovie: isMovie)
        return fullDetails
    }

    /// Classifies an item's category using cached full details when available, or a lightweight
    /// metadata-only request (without fetching credits) when uncached.
    func classifyMediaCategory(id: Int, isMovie: Bool, fallbackOverview: String?) async throws -> String {
        guard id > 0 else {
            return isMovie ? "movie" : "tv"
        }
        if let cached = cachedFullDetails(id: id, isMovie: isMovie) {
            return WantToWatchMediaCategory.fromTMDBGenres(
                isMovie: isMovie,
                genres: cached.genres,
                overview: cached.overview ?? fallbackOverview,
                originalLanguage: cached.originalLanguage,
                originCountries: cached.originCountries,
                networkNames: cached.networkNames
            )
        }

        if isMovie {
            let details = try await fetchMovieDetails(id: id, includeCredits: false)
            return WantToWatchMediaCategory.fromTMDBGenres(
                isMovie: true,
                genres: details.genres ?? [],
                overview: details.overview ?? fallbackOverview,
                originalLanguage: details.originalLanguage,
                originCountries: details.originCountries,
                networkNames: []
            )
        } else {
            let details = try await fetchTVDetails(id: id, includeCredits: false)
            return WantToWatchMediaCategory.fromTMDBGenres(
                isMovie: false,
                genres: details.genres ?? [],
                overview: details.overview ?? fallbackOverview,
                originalLanguage: details.originalLanguage,
                originCountries: details.originCountries,
                networkNames: (details.networks ?? []).map(\.name)
            )
        }
    }

    // MARK: - Thread-Safe Date Parsing

    func parseDate(_ dateString: String?) -> Date? {
        guard let raw = dateString?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty else { return nil }
        let parts = raw.split(separator: "-")
        guard parts.count == 3,
              let year = Int(parts[0]),
              let month = Int(parts[1]),
              let day = Int(parts[2]),
              (1...12).contains(month),
              (1...31).contains(day) else {
            return nil
        }
        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.timeZone = TimeZone.current
        components.year = year
        components.month = month
        components.day = day
        components.hour = 12
        return components.date
    }

    func formatDisplayDate(_ dateString: String?) -> String? {
        guard let date = parseDate(dateString) else { return nil }
        return date.formatted(date: .abbreviated, time: .omitted)
    }
}

// MARK: - TMDb Errors
enum TMDBError: Error, LocalizedError {
    case invalidURL
    case invalidResponse
    case httpStatus(Int)
    case noData
    case decodingError
    case missingAPIKey

    var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "Invalid URL"
        case .invalidResponse:
            return "Invalid response from server"
        case .httpStatus(let code):
            if code == 401 { return "TMDB authorization failed (check TMDB_API_KEY)" }
            if code == 429 { return "TMDB rate limit exceeded. Try again in a moment." }
            return "TMDB returned HTTP \(code)"
        case .noData:
            return "No data received"
        case .decodingError:
            return "Failed to decode response"
        case .missingAPIKey:
            return "TMDB API key is missing. Provide TMDB_API_KEY in Info.plist/build settings."
        }
    }
}
