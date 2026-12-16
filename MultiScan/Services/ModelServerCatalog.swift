//
//  ModelServerCatalog.swift
//  MultiScan
//
//  What a model server has, and — for LM Studio — what it has *loaded*, with which context window.
//
//  ## Why this exists
//  The OpenAI dialect (`/v1/models`, `/v1/chat/completions`) says nothing about loading. Ask LM Studio for a model that isn't in memory and it loads it on the spot **with LM Studio's default context length** (8,192 tokens out of the box), not with what the person last chose in its load dialog — and a model it loaded that way is unloaded again after an idle hour. So an import either ran in a small window or, started against a model loaded by hand, in a generous one, with nothing in MultiScan saying which.
//
//  LM Studio's own REST API (`/api/v1/…`, LM Studio 0.4+) closes the gap:
//  - `GET  /api/v1/models` — every downloaded model: whether it reads images, whether its reasoning can be turned off, its maximum context, and its **loaded instances with the context each was loaded with**.
//  - `POST /api/v1/models/load` — load a model with a `context_length`.
//  - `POST /api/v1/models/unload` — unload an instance.
//
//  The rules MultiScan follows (`ModelServerCatalog.plan(for:)`):
//  1. **A model that is already loaded is used as it is**, with the context it was loaded with. MultiScan never unloads or reloads a model on its own; only the Model options buttons (Settings, and the model sheet) do.
//  2. **A model that isn't loaded is loaded by MultiScan**, with the context length from Settings, *before* the first page — never left to the server's load-on-request.
//  3. Requests then name the loaded **instance**. (⚠️ Loading a model that is already loaded creates a second instance — "model:2" — and a second copy in memory. Always look before loading; `ModelServerAPI.load` is only called from a plan that found nothing loaded.)
//
//  Servers without that API (Ollama, llama.cpp, mlx-lm, …) answer `/v1/models` only: the catalog is then a plain list of names, `managesModels` is false, and the context window is whatever the server was started with.
//

import Foundation

// MARK: - Values

/// One model a server offers.
nonisolated struct ServerModel: Identifiable, Sendable, Equatable {
    /// One copy of the model in the server's memory.
    nonisolated struct Instance: Sendable, Equatable {
        /// What a request names to reach this copy. Usually the model's own identifier; "model:2" for a second copy.
        var id: String
        /// The context window it was loaded with, in tokens.
        var contextLength: Int?
    }

    /// The identifier the server knows the model by.
    var id: String
    /// `false` for embedding models and the like, which can't answer a chat request.
    var isLanguageModel = true
    /// Whether the model accepts images. `nil` when the server doesn't say.
    var supportsVision: Bool?
    /// The largest context window the model can be loaded with.
    var maxContextLength: Int?
    var loadedInstances: [Instance] = []
    /// Whether the model's reasoning ("thinking") can be switched off per request. `nil` when the server doesn't say; `false` also for a model that doesn't reason at all.
    var canTurnReasoningOff: Bool?
    /// Whether the model thinks before answering unless told not to.
    var reasonsByDefault = false

    var isLoaded: Bool { !loadedInstances.isEmpty }

    /// The copy requests should go to: the one carrying the model's own name when there is one, otherwise the one with the most room.
    var preferredInstance: Instance? {
        loadedInstances.first { $0.id == id } ?? loadedInstances.max { ($0.contextLength ?? 0) < ($1.contextLength ?? 0) }
    }

    /// Could this model read a page? An embedding model can't; a language model the server says is text-only can't.
    var canTranscribe: Bool { isLanguageModel && supportsVision != false }
}

/// What requests should name, and what is known about it.
nonisolated struct ModelServerTarget: Sendable, Equatable {
    /// The `model` field of a request (`nil` = leave it out and let the server pick).
    var requestModel: String?
    /// The model's identifier, for `Page.ocrEngine`.
    var modelName: String?
    /// The context window the model is loaded with, when the server says.
    var contextLength: Int?
    /// See `ServerModel.canTurnReasoningOff`.
    var canTurnReasoningOff: Bool?
}

/// What has to happen before the first page can be sent.
nonisolated enum ModelServerPlan: Sendable, Equatable {
    /// Send requests to this target as it stands.
    case use(ModelServerTarget)
    /// The model is on the server but not in memory: load it first.
    case load(ServerModel)
}

/// The models on a server at one moment.
nonisolated struct ModelServerCatalog: Sendable, Equatable {
    var models: [ServerModel]
    /// The server answered LM Studio's own API: it says what is loaded and with which context, and loads a model on request.
    var managesModels: Bool

    /// The models an import could be read with, loaded ones first. Embedding models and models known to be text-only are left out.
    var transcriptionModels: [ServerModel] {
        let usable = models.filter(\.canTranscribe)
        return usable.filter(\.isLoaded) + usable.filter { !$0.isLoaded }
    }

    /// The model `identifier` names — by its own identifier or by one of its loaded instances'. An empty identifier means "whatever the server has": the first loaded model that can read a page.
    func model(for identifier: String) -> ServerModel? {
        if identifier.isEmpty { return transcriptionModels.first(where: \.isLoaded) }
        return models.first { $0.id == identifier } ?? models.first { $0.loadedInstances.contains { $0.id == identifier } }
    }

    /// How to reach the model `identifier` names. Pure; `ModelServerTranscriber` carries it out.
    func plan(for identifier: String) -> ModelServerPlan {
        let passthrough = ModelServerPlan.use(ModelServerTarget(requestModel: identifier.isEmpty ? nil : identifier, modelName: identifier.isEmpty ? nil : identifier))
        guard managesModels else { return passthrough }

        guard let model = model(for: identifier) else {
            // Nothing is loaded and no model was named: when the server has exactly one model that reads images, that is the one meant.
            if identifier.isEmpty {
                let candidates = models.filter { $0.isLanguageModel && $0.supportsVision == true }
                if candidates.count == 1 { return .load(candidates[0]) }
            }
            // A name the server doesn't list: send it and let the server answer for itself.
            return passthrough
        }

        // The identifier may name one particular copy ("model:2").
        let instance = model.loadedInstances.first { $0.id == identifier } ?? model.preferredInstance
        guard let instance else { return .load(model) }
        return .use(ModelServerTarget(
            requestModel: instance.id,
            modelName: model.id,
            contextLength: instance.contextLength,
            canTurnReasoningOff: model.canTurnReasoningOff
        ))
    }
}

// MARK: - API

/// The management calls: what is there, load, unload. Stateless; the page requests themselves are `ModelServerTranscriber`'s.
nonisolated enum ModelServerAPI {
    /// `{base}/api/v1/<path>` — LM Studio's own API, beside the OpenAI-compatible one.
    static func nativeEndpoint(_ path: String, base: URL) -> URL {
        var root = base
        if root.lastPathComponent == "v1" { root = root.deletingLastPathComponent() }
        return root.appending(path: "api/v1").appending(path: path)
    }

    /// Whether anything answers at `baseURL` at all — asked once before an import sends its first page (`ProjectImportPipeline.respondingEngine`).
    ///
    /// `false` only when nothing is there to answer: the connection is refused (the server isn't running — LM Studio quit, or its server switched off) or the host can't be found. **Any** answer, an error status included, is a server that is there, and so is a request that times out: a slow server is the per-page deadline's business, not a reason to ask for another model.
    static func isResponding(baseURL: URL, apiKey: String? = nil, timeout: TimeInterval = 10) async -> Bool {
        var request = URLRequest(url: ModelServerTranscriber.endpoint("models", base: baseURL))
        request.timeoutInterval = timeout
        authorize(&request, apiKey: apiKey)
        do {
            // The response's head is the answer; the body isn't needed.
            _ = try await ModelServerTranscriber.session.bytes(for: request)
            return true
        } catch let error as URLError {
            return !isNotResponding(error)
        } catch {
            return true
        }
    }

    /// The connection failures that mean no server is there — not a timeout, not a cancelled request.
    static func isNotResponding(_ error: URLError) -> Bool {
        switch error.code {
        case .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .notConnectedToInternet:
            true
        default:
            false
        }
    }

    /// The server's models. LM Studio's API is asked first; a server that doesn't have it is asked for the plain OpenAI list.
    static func catalog(baseURL: URL, apiKey: String? = nil, timeout: TimeInterval = 10) async throws -> ModelServerCatalog {
        var request = URLRequest(url: nativeEndpoint("models", base: baseURL))
        request.timeoutInterval = timeout
        authorize(&request, apiKey: apiKey)
        do {
            let (data, response) = try await ModelServerTranscriber.boundedData(for: request)
            if let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode), let catalog = decodeCatalog(data) {
                return catalog
            }
        } catch let error as URLError {
            throw ModelServerTranscriber.transcriptionError(for: error, address: ModelServerCredentialStore.displayAddress(of: baseURL))
        }
        let identifiers = try await ModelServerTranscriber.listModels(baseURL: baseURL, apiKey: apiKey, timeout: timeout)
        return ModelServerCatalog(models: identifiers.map { ServerModel(id: $0) }, managesModels: false)
    }

    /// LM Studio's `GET /api/v1/models` body as a catalog, or `nil` when `data` isn't one.
    static func decodeCatalog(_ data: Data) -> ModelServerCatalog? {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let list = try? decoder.decode(NativeModelList.self, from: data) else { return nil }
        let models = list.models.map { model in
            let options = model.capabilities?.reasoning?.allowedOptions
            return ServerModel(
                id: model.key,
                isLanguageModel: model.type == nil || model.type == "llm",
                supportsVision: model.capabilities?.vision,
                maxContextLength: model.maxContextLength,
                loadedInstances: (model.loadedInstances ?? []).map { ServerModel.Instance(id: $0.id, contextLength: $0.config?.contextLength) },
                canTurnReasoningOff: options?.contains("off") ?? false,
                reasonsByDefault: (model.capabilities?.reasoning?.default).map { $0 != "off" } ?? false
            )
        }
        return ModelServerCatalog(models: models, managesModels: true)
    }

    /// Loads `model` (LM Studio only) and returns the new instance. `contextLength` nil leaves the context to the server's default.
    ///
    /// ⚠️ Loads another copy when the model is already loaded — call it only after a catalog showed none.
    static func load(model: String, contextLength: Int?, baseURL: URL, apiKey: String? = nil, timeout: TimeInterval = 600) async throws -> ServerModel.Instance {
        struct Body: Encodable {
            let model: String
            let contextLength: Int?
            let echoLoadConfig = true

            enum CodingKeys: String, CodingKey {
                case model
                case contextLength = "context_length"
                case echoLoadConfig = "echo_load_config"
            }
        }
        struct Loaded: Decodable {
            struct Config: Decodable { let contextLength: Int? }
            let instanceId: String
            let loadConfig: Config?
        }
        let data = try await post("models/load", body: Body(model: model, contextLength: contextLength), baseURL: baseURL, apiKey: apiKey, timeout: timeout)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let loaded = try? decoder.decode(Loaded.self, from: data) else { throw ModelTranscriptionError.malformedResponse }
        return ServerModel.Instance(id: loaded.instanceId, contextLength: loaded.loadConfig?.contextLength ?? contextLength)
    }

    /// Unloads one instance (LM Studio only).
    static func unload(instanceID: String, baseURL: URL, apiKey: String? = nil, timeout: TimeInterval = 60) async throws {
        struct Body: Encodable {
            let instanceID: String
            enum CodingKeys: String, CodingKey { case instanceID = "instance_id" }
        }
        _ = try await post("models/unload", body: Body(instanceID: instanceID), baseURL: baseURL, apiKey: apiKey, timeout: timeout)
    }

    private static func post(_ path: String, body: some Encodable, baseURL: URL, apiKey: String?, timeout: TimeInterval) async throws -> Data {
        var request = URLRequest(url: nativeEndpoint(path, base: baseURL))
        request.httpMethod = "POST"
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(body)
        authorize(&request, apiKey: apiKey)
        do {
            let (data, response) = try await ModelServerTranscriber.boundedData(for: request)
            guard let http = response as? HTTPURLResponse else { throw ModelTranscriptionError.malformedResponse }
            guard (200..<300).contains(http.statusCode) else {
                throw ModelTranscriptionError.server(status: http.statusCode, message: ModelServerTranscriber.errorMessage(from: data))
            }
            return data
        } catch let error as URLError {
            throw ModelServerTranscriber.transcriptionError(for: error, address: ModelServerCredentialStore.displayAddress(of: baseURL))
        }
    }

    private static func authorize(_ request: inout URLRequest, apiKey: String?) {
        if let apiKey, !apiKey.isEmpty { request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization") }
    }

    // MARK: Wire types (LM Studio `/api/v1/models`, decoded with `.convertFromSnakeCase`)

    private struct NativeModelList: Decodable {
        struct Model: Decodable {
            struct Instance: Decodable {
                struct Config: Decodable { let contextLength: Int? }
                let id: String
                let config: Config?
            }
            struct Capabilities: Decodable {
                struct Reasoning: Decodable {
                    let allowedOptions: [String]?
                    let `default`: String?
                }
                let vision: Bool?
                let reasoning: Reasoning?
            }
            let type: String?
            let key: String
            let loadedInstances: [Instance]?
            let maxContextLength: Int?
            let capabilities: Capabilities?
        }
        let models: [Model]
    }
}
