import Foundation
import OcPlayerCore

/// Converts the shared domain model to the native metadata/cache model.
struct RustTMDbClient: Sendable {
    let core: OcpCoreClient

    func call<Value: Decodable>(_ method: String, key: String, endpoint: URL, language: String,
              arguments: [String: any Sendable], as type: Value.Type) async throws -> Value {
        var args = arguments
        args["apiKey"] = key
        args["apiBase"] = endpoint.absoluteString
        args["language"] = language
        let response = try await core.callAsync(method, argumentsJSON: String(decoding: try JSONSerialization.data(withJSONObject: args.mapValues { $0 as Any }), as: UTF8.self))
        guard response.ok else {
            switch response.code {
            case 2001: throw TMDbError.unauthorized
            case 2004: throw TMDbError.notFound
            case 2029: throw TMDbError.rateLimited(retryAfter: nil)
            case 1800...2199: throw TMDbError.http(status: Int(response.code) - 1600)
            case 1514: throw TMDbError.decoding(response.message)
            default: throw TMDbError.transport(response.message)
            }
        }
        return try response.decodeData(type)
    }

    func entity(id: Int, type: TMDbMediaType, key: String, endpoint: URL, language: String) async throws -> TMDbEntity {
        let raw = try await call("tmdb.entity", key: key, endpoint: endpoint, language: language,
                                 arguments: ["id": id, "mediaType": type.rawValue], as: Entity.self)
        return TMDbEntity(id: raw.id, mediaType: type,
                          title: type == .movie ? raw.title : raw.name,
                          originalTitle: type == .movie ? raw.original_title : raw.original_name,
                          releaseDate: type == .movie ? raw.release_date : raw.first_air_date,
                          overview: raw.overview, posterPath: raw.poster_path,
                          textlessPosterPath: raw.textless_poster_path,
                          logoPaths: raw.logo_path.map { [$0] } ?? [],
                          backdropPath: raw.backdrop_path,
                          backdropPaths: raw.backdrops ?? [],
                          voteAverage: raw.vote_average, genres: raw.genres,
                          cast: raw.cast.map { CastMember(id: $0.id, name: $0.name, character: $0.character, profilePath: $0.profile_path) },
                          seasons: raw.seasons.map { SeasonSummary(seasonNumber: $0.season_number, name: $0.name, overview: $0.overview, posterPath: $0.poster_path, episodeCount: $0.episode_count) },
                          originalLanguage: raw.original_language, imdbID: raw.imdb_id,
                          contentRating: raw.content_rating, collectionID: raw.collection_id,
                          parts: (raw.parts ?? []).map { part in
                              TMDbCollectionPart(
                                  id: part.id, title: part.title,
                                  originalTitle: part.original_title,
                                  overview: part.overview, posterPath: part.poster_path,
                                  backdropPath: part.backdrop_path,
                                  releaseDate: part.release_date,
                                  voteAverage: part.vote_average)
                          })
    }

    func search(query: String, type: TMDbMediaType, year: Int?, key: String, endpoint: URL, language: String) async throws -> [TMDbSearchResult] {
        var args: [String: any Sendable] = ["query": query, "mediaType": type.searchResultKind]
        if let year, type == .movie || type == .tv { args["year"] = year }
        let results = try await call("tmdb.search", key: key, endpoint: endpoint, language: language, arguments: args, as: [SearchResult].self)
        return results.map { raw in
            let date = type == .movie ? raw.release_date : raw.first_air_date
            return TMDbSearchResult(id: raw.id, mediaType: type, title: type == .movie ? raw.title : raw.name,
                                    originalTitle: type == .movie ? raw.original_title : raw.original_name,
                                    overview: raw.overview, posterPath: raw.poster_path,
                                    year: date.flatMap { $0.count >= 4 ? Int($0.prefix(4)) : nil }, popularity: raw.popularity)
        }
    }

    func season(id: Int, number: Int, key: String, endpoint: URL, language: String) async throws -> TMDbSeason {
        let raw = try await call("tmdb.season", key: key, endpoint: endpoint, language: language,
                                 arguments: ["id": id, "seasonNumber": number], as: Season.self)
        return TMDbSeason(seasonNumber: raw.season_number, name: raw.name, overview: raw.overview, posterPath: raw.poster_path,
                          episodes: raw.episodes.map { EpisodeEntry(episodeNumber: $0.episode_number, name: $0.name, overview: $0.overview, stillPath: $0.still_path, airDate: $0.air_date, runtime: $0.runtime, voteAverage: $0.vote_average) })
    }

    private struct SearchResult: Decodable {
        let id: Int
        let title, original_title, name, original_name, overview, poster_path, release_date, first_air_date: String?
        let popularity: Double?
    }
    private struct Entity: Decodable {
        let id: Int
        let title, original_title, name, original_name, release_date, first_air_date, overview, poster_path, textless_poster_path, logo_path, backdrop_path, original_language, imdb_id, content_rating: String?
        let backdrops: [String]?
        let vote_average: Double?
        let collection_id: Int?
        let parts: [CollectionPart]?
        let genres: [String]
        let cast: [Cast]
        let seasons: [SeasonSummaryRaw]
    }
    private struct CollectionPart: Decodable {
        let id: Int
        let title, original_title, overview, poster_path, backdrop_path, release_date: String?
        let vote_average: Double?
    }
    private struct Cast: Decodable {
        let id: Int
        let name: String
        let character, profile_path: String?
    }
    private struct SeasonSummaryRaw: Decodable {
        let season_number: Int
        let name, overview, poster_path: String?
        let episode_count: Int?
    }
    private struct Season: Decodable {
        let season_number: Int
        let name, overview, poster_path: String?
        let episodes: [Episode]
    }
    private struct Episode: Decodable {
        let episode_number: Int
        let name, overview, still_path, air_date: String?
        let runtime: Int?
        let vote_average: Double?
    }
}
