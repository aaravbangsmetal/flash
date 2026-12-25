import Design
import Foundation
import Shared

/// Lists the models a provider offers for Test connection. The core does not
/// speak a model-list message in this tree, so Settings asks the provider's
/// model endpoint directly, sending the key only to that provider.
@MainActor
public protocol BrainModelProbing {
    func models(for config: BrainConfigMessage) async throws -> [String]
}

/// Why Test connection failed. Messages never contain the key or headers.
public enum BrainProbeError: Error, Equatable, Sendable {
    case unsupportedProvider
    case missingKey
    case invalidBaseURL
    case insecureBaseURL
    case unauthorized(Int)
    case server(Int)
    case unreachable
    case badResponse

    public var message: String {
        switch self {
        case .unsupportedProvider:
            "Codex uses your installed CLI and its sign-in, so there is no key to test."
        case .missingKey:
            "Add an API key first."
        case .invalidBaseURL:
            "The base URL isn't a valid address."
        case .insecureBaseURL:
            "Use https, or localhost for a local server."
        case .unauthorized(let status):
            "The provider rejected the key (HTTP \(status))."
        case .server(let status):
            "The provider returned an error (HTTP \(status))."
        case .unreachable:
            "Couldn't reach the provider. Check your connection and the base URL."
        case .badResponse:
            "The provider's answer didn't look like a model list."
        }
    }
}

/// Builds the provider's model-list request and reads its answer. Pure, so the
/// request shape and recorded responses are tested without a network.
public enum BrainProbeEndpoint {
    public static let openAIBase = "https://api.openai.com/v1"
    public static let anthropicBase = "https://api.anthropic.com"
    public static let geminiBase = "https://generativelanguage.googleapis.com"

    public static func request(for config: BrainConfigMessage) throws -> URLRequest {
        let key = config.apiKey?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        switch config.kind {
        case .codex:
            throw BrainProbeError.unsupportedProvider
        case .openaiCompatible:
            let url = try endpoint(base: config.baseURL, fallback: openAIBase, suffix: "/models")
            if key.isEmpty && !isLocal(url) {
                throw BrainProbeError.missingKey
            }
            let headers = key.isEmpty ? [:] : ["Authorization": "Bearer \(key)"]
            return makeRequest(url: url, headers: headers)
        case .openaiRealtime:
            guard !key.isEmpty else { throw BrainProbeError.missingKey }
            let url = try endpoint(base: nil, fallback: openAIBase, suffix: "/models")
            return makeRequest(url: url, headers: ["Authorization": "Bearer \(key)"])
        case .anthropic:
            guard !key.isEmpty else { throw BrainProbeError.missingKey }
            let url = try endpoint(base: nil, fallback: anthropicBase, suffix: "/v1/models?limit=1000")
            return makeRequest(url: url, headers: [
                "x-api-key": key,
                "anthropic-version": "2023-06-01",
            ])
        case .gemini, .geminiLive:
            guard !key.isEmpty else { throw BrainProbeError.missingKey }
            let url = try endpoint(base: nil, fallback: geminiBase, suffix: "/v1beta/models?pageSize=1000")
            return makeRequest(url: url, headers: ["x-goog-api-key": key])
        }
    }

    /// Reads the provider's JSON into a sorted, unique list of model names.
    public static func models(from data: Data, kind: BrainKind) throws -> [String] {
        let found: [String]
        switch kind {
        case .codex:
            throw BrainProbeError.unsupportedProvider
        case .openaiCompatible, .openaiRealtime, .anthropic:
            let list: DataList
            do {
                list = try JSONDecoder().decode(DataList.self, from: data)
            } catch {
                throw BrainProbeError.badResponse
            }
            found = list.data.map(\.id)
        case .gemini, .geminiLive:
            let list: GeminiList
            do {
                list = try JSONDecoder().decode(GeminiList.self, from: data)
            } catch {
                throw BrainProbeError.badResponse
            }
            found = list.models.map { model in
                model.name.hasPrefix("models/")
                    ? String(model.name.dropFirst("models/".count))
                    : model.name
            }
        }
        var seen = Set<String>()
        let unique = found
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        return unique.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    private static func endpoint(base: String?, fallback: String, suffix: String) throws -> URL {
        let trimmed = (base ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let combined: String
        if trimmed.isEmpty {
            combined = fallback + suffix
        } else {
            var root = trimmed
            while root.hasSuffix("/") {
                root.removeLast()
            }
            combined = root + suffix
        }
        guard let components = URLComponents(string: combined),
              let scheme = components.scheme?.lowercased(),
              let host = components.host, !host.isEmpty,
              let url = components.url
        else {
            throw BrainProbeError.invalidBaseURL
        }
        if scheme == "https" || (scheme == "http" && isLocal(url)) {
            return url
        }
        throw BrainProbeError.insecureBaseURL
    }

    private static func isLocal(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased() else { return false }
        return host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]"
    }

    private static func makeRequest(url: URL, headers: [String: String]) -> URLRequest {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.timeoutInterval = Tokens.Brains.testTimeout
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        for (field, value) in headers {
            request.setValue(value, forHTTPHeaderField: field)
        }
        return request
    }

    private struct DataList: Decodable {
        let data: [Item]

        struct Item: Decodable {
            let id: String
        }
    }

    private struct GeminiList: Decodable {
        let models: [Model]

        struct Model: Decodable {
            let name: String
        }
    }
}

@MainActor
public struct URLSessionModelProbe: BrainModelProbing {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func models(for config: BrainConfigMessage) async throws -> [String] {
        let request = try BrainProbeEndpoint.request(for: config)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw BrainProbeError.unreachable
        }
        guard let http = response as? HTTPURLResponse else {
            throw BrainProbeError.badResponse
        }
        switch http.statusCode {
        case 200..<300:
            return try BrainProbeEndpoint.models(from: data, kind: config.kind)
        case 401, 403:
            throw BrainProbeError.unauthorized(http.statusCode)
        default:
            throw BrainProbeError.server(http.statusCode)
        }
    }
}
