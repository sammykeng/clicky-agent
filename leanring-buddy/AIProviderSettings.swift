//
//  AIProviderSettings.swift
//  leanring-buddy
//
//  Store for the user-supplied LLM provider configuration. The agent (Claude
//  voice path) always builds its client from this store, so a key + model the
//  user enters in Settings is what actually gets used for every request.
//
//  Design rules:
//  - Nothing is hardcoded: base URLs, model names and API keys all come from
//    this store (UserDefaults for URLs/models, Keychain for keys).
//  - The key never leaves this process except inside the Authorization /
//    x-api-key header of the request the user pointed us at.
//  - The default provider is the bundled Cloudflare Worker proxy (no key
//    needed), so the app works out of the box.
//

import Combine
import Foundation
import Security

// MARK: - Provider kinds

/// The kinds of LLM endpoints the agent can talk to.
enum LLMProviderKind: String, CaseIterable, Codable, Identifiable {
    /// Bundled Cloudflare Worker proxy (default; no user key required).
    case proxy
    /// Anthropic first-party API (x-api-key header).
    case anthropic
    /// OpenRouter: one key, hundreds of hosted models (OpenAI-style /v1).
    case openRouter
    /// OpenAI-compatible chat completions (Bearer header): OpenAI,
    /// Groq, LM Studio, Ollama's OpenAI endpoint, vLLM, ...
    case openAICompatible
    /// Local OpenAI-compatible server on this Mac.
    case local

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .proxy: return "Clicky (built-in)"
        case .anthropic: return "Anthropic"
        case .openRouter: return "OpenRouter"
        case .openAICompatible: return "OpenAI-compatible"
        case .local: return "Local server"
        }
    }

    var subtitle: String {
        switch self {
        case .proxy: return "Included with Clicky. No key needed."
        case .anthropic: return "Bring your own Anthropic API key."
        case .openRouter: return "One key, hundreds of hosted models."
        case .openAICompatible: return "OpenAI, Groq and friends."
        case .local: return "LM Studio, Ollama or vLLM on this Mac."
        }
    }

    /// Default base URL shown the first time the user opens this tab.
    var defaultBaseURL: String {
        switch self {
        case .proxy: return "http://127.0.0.1:8787"
        case .anthropic: return "https://api.anthropic.com"
        case .openRouter: return "https://openrouter.ai/api/v1"
        case .openAICompatible: return "https://api.openai.com/v1"
        case .local: return "http://127.0.0.1:11434/v1"
        }
    }

    /// Default model shown the first time the user opens this tab.
    var defaultModel: String {
        switch self {
        case .proxy: return "auto"
        case .anthropic: return "claude-sonnet-4-6"
        case .openRouter: return "openrouter/auto"
        case .openAICompatible: return "gpt-5.2"
        case .local: return ""
        }
    }

    var needsAPIKey: Bool {
        switch self {
        case .proxy, .local: return false
        case .anthropic, .openRouter, .openAICompatible: return true
        }
    }

    /// Models offered in the Model dropdown when the endpoint's list can't
    /// be fetched (server down, never tested). Only for kinds whose catalog
    /// is known — the rest rely purely on the live fetch.
    var fallbackModels: [String] {
        switch self {
        case .proxy:
            // Bundled FreeLLMAPI router's catalog (verified via /v1/models).
            return ["auto", "fusion", "claude-sonnet-4-5", "claude-opus-4-5", "claude-haiku-4-5"]
        case .anthropic:
            return ["claude-sonnet-4-6", "claude-opus-4-6", "claude-haiku-4-6"]
        case .openRouter, .openAICompatible, .local:
            return []
        }
    }

    /// Presets offered in the server Address dropdown.
    var presets: [(name: String, url: String)] {
        switch self {
        case .proxy:
            return []
        case .anthropic:
            return [("Anthropic API", "https://api.anthropic.com")]
        case .openRouter:
            return [("OpenRouter", "https://openrouter.ai/api/v1")]
        case .openAICompatible:
            return [
                ("OpenAI", "https://api.openai.com/v1"),
                ("Groq", "https://api.groq.com/openai/v1"),
            ]
        case .local:
            return [
                ("Ollama (OpenAI endpoint)", "http://127.0.0.1:11434/v1"),
                ("LM Studio", "http://127.0.0.1:1234/v1"),
                ("vLLM", "http://127.0.0.1:8000/v1"),
            ]
        }
    }

    /// URL that lists the models available at this base URL.
    func modelsListURL(baseURL: String) -> URL? {
        let base = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !base.isEmpty else { return nil }
        switch self {
        case .proxy, .anthropic:
            // Worker + Anthropic both expose the /v1/models shape.
            return URL(string: base.hasSuffix("/") ? base + "v1/models" : base + "/v1/models")
        case .openRouter, .openAICompatible, .local:
            // OpenAI-style convention: base ends with /v1 (the stored defaults
            // do). If the user typed a bare host, insert /v1 so a plain
            // "https://api.openai.com" still reaches the models endpoint.
            let versioned = base.contains("/v1")
                ? base
                : base.hasSuffix("/") ? base + "v1" : base + "/v1"
            return URL(string: versioned.hasSuffix("/") ? versioned + "models" : versioned + "/models")
        }
    }
}

// MARK: - Settings store

/// Singleton store read by the agent when it builds its LLM client.
@MainActor
final class AIProviderSettings: ObservableObject {

    static let shared = AIProviderSettings()

    // MARK: Persistence keys

    private enum Keys {
        static let activeKind = "llm.activeKind"
        static func baseURL(_ kind: LLMProviderKind) -> String { "llm.\(kind.rawValue).baseURL" }
        static func model(_ kind: LLMProviderKind) -> String { "llm.\(kind.rawValue).model" }
        static func hardModel(_ kind: LLMProviderKind) -> String { "llm.\(kind.rawValue).hardModel" }
    }

    // MARK: State

    @Published private(set) var activeKind: LLMProviderKind
    @Published private(set) var baseURLs: [LLMProviderKind: String] = [:]
    @Published private(set) var models: [LLMProviderKind: String] = [:]
    @Published private(set) var hardModels: [LLMProviderKind: String] = [:]

    /// Outcome of the last "Save & Test" for a provider kind.
    enum KeyTestState: Equatable {
        case idle
        case testing
        case ok(modelCount: Int)
        case failed(String)
    }

    /// Model ids fetched from each provider's models endpoint, keyed by
    /// provider. nil = never fetched, [] = fetched but empty.
    @Published private(set) var availableModels: [LLMProviderKind: [String]] = [:]
    @Published private(set) var keyTestStates: [LLMProviderKind: KeyTestState] = [:]

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults

        let rawKind = defaults.string(forKey: Keys.activeKind) ?? LLMProviderKind.proxy.rawValue
        activeKind = LLMProviderKind(rawValue: rawKind) ?? .proxy

        for kind in LLMProviderKind.allCases {
            let storedURL = defaults.string(forKey: Keys.baseURL(kind))
            baseURLs[kind] = (storedURL?.isEmpty == false) ? storedURL! : kind.defaultBaseURL

            let storedModel = defaults.string(forKey: Keys.model(kind))
            models[kind] = (storedModel?.isEmpty == false) ? storedModel! : kind.defaultModel

            let storedHard = defaults.string(forKey: Keys.hardModel(kind))
            hardModels[kind] = (storedHard?.isEmpty == false) ? storedHard! : nil
        }
    }

    // MARK: Active provider

    func setActiveKind(_ kind: LLMProviderKind) {
        activeKind = kind
        defaults.set(kind.rawValue, forKey: Keys.activeKind)
    }

    // MARK: Per-provider getters used by the agent

    func baseURL(for kind: LLMProviderKind) -> String {
        baseURLs[kind] ?? kind.defaultBaseURL
    }

    func model(for kind: LLMProviderKind) -> String {
        let value = models[kind] ?? kind.defaultModel
        return value.isEmpty ? kind.defaultModel : value
    }

    /// Optional stronger model used for hard requests. Falls back to the main
    /// model when unset.
    func hardModel(for kind: LLMProviderKind) -> String {
        if let value = hardModels[kind], !value.isEmpty { return value }
        return model(for: kind)
    }

    // MARK: Per-provider setters

    func setBaseURL(_ url: String, for kind: LLMProviderKind) {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        baseURLs[kind] = trimmed.isEmpty ? kind.defaultBaseURL : trimmed
        defaults.set(baseURLs[kind], forKey: Keys.baseURL(kind))
    }

    func setModel(_ model: String, for kind: LLMProviderKind) {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines)
        models[kind] = trimmed
        defaults.set(trimmed, forKey: Keys.model(kind))
    }

    func setHardModel(_ model: String?, for kind: LLMProviderKind) {
        let trimmed = model?.trimmingCharacters(in: .whitespacesAndNewlines)
        hardModels[kind] = (trimmed?.isEmpty == false) ? trimmed : nil
        defaults.set(trimmed, forKey: Keys.hardModel(kind))
    }

    // MARK: API key (Keychain)

    /// Reads the user's key for a provider from the Keychain.
    /// - Returns: the raw key, or "" when none is stored.
    static func apiKey(for kind: LLMProviderKind) -> String {
        guard kind.needsAPIKey else { return "" }
        return readKeychain(account: keychainAccount(for: kind)) ?? ""
    }

    /// Stores (or clears with nil/empty) the user's key for a provider.
    static func setAPIKey(_ key: String?, for kind: LLMProviderKind) {
        guard kind.needsAPIKey else { return }
        let trimmed = key?.trimmingCharacters(in: .whitespacesAndNewlines)
        writeKeychain(account: keychainAccount(for: kind), value: (trimmed?.isEmpty == false) ? trimmed : nil)
    }

    private static func keychainAccount(for kind: LLMProviderKind) -> String {
        "com.clicky.llm.\(kind.rawValue)"
    }

    private static func readKeychain(account: String) -> String? {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "leanring-buddy",
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func writeKeychain(account: String, value: String?) {
        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "leanring-buddy",
            kSecAttrAccount as String: account,
        ]
        if let value {
            guard let data = value.data(using: .utf8) else { return }
            let update: [String: Any] = [kSecValueData as String: data]
            let status = SecItemUpdate(baseQuery as CFDictionary, update as CFDictionary)
            if status == errSecItemNotFound {
                var add = baseQuery
                add[kSecValueData as String] = data
                add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
                SecItemAdd(add as CFDictionary, nil)
            }
        } else {
            SecItemDelete(baseQuery as CFDictionary)
        }
    }

    /// "sk-••••abcd" style mask for display. Never logs the raw key.
    static func maskedKey(_ key: String) -> String {
        guard !key.isEmpty else { return "not set" }
        let suffix = key.count > 4 ? String(key.suffix(4)) : key
        return "••••\(suffix)"
    }

    /// Placeholder/summary text for the panel's API key field. Shows the
    /// masked state of the stored key without ever revealing it.
    static func apiKeyStatusText(for kind: LLMProviderKind) -> String {
        let key = apiKey(for: kind)
        return key.isEmpty ? "Enter key…" : "Saved • \(maskedKey(key))"
    }

    // MARK: Model listing

    /// Fetches the model ids available at a provider endpoint.
    /// - Parameters:
    ///   - baseURL: server address (defaults to the stored one for `kind`).
    ///   - apiKey: user's key (defaults to the stored one for `kind`).
    /// - Returns: sorted list of model id strings.
    static func fetchModels(
        kind: LLMProviderKind,
        baseURL: String? = nil,
        apiKey: String? = nil
    ) async throws -> [String] {
        let settings = await AIProviderSettings.shared
        let url = kind.modelsListURL(baseURL: baseURL ?? settings.baseURL(for: kind))
        guard let url else {
            throw URLError(.badURL)
        }

        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "GET"
        let key = apiKey ?? Self.apiKey(for: kind)
        switch kind {
        case .proxy, .anthropic:
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if !key.isEmpty {
                request.setValue(key, forHTTPHeaderField: "x-api-key")
                request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
            }
        case .openRouter, .openAICompatible, .local:
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            if !key.isEmpty {
                request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            }
        }

        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let body = String(data: data.prefix(300), encoding: .utf8) ?? ""
            throw NSError(
                domain: "AIProviderSettings",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode): \(body)"]
            )
        }

        // OpenAI shape: {"data":[{"id":...},...]}; Anthropic shape: {"data":[{"id":...}]}
        struct ModelsResponse: Decodable {
            struct Entry: Decodable { let id: String }
            let data: [Entry]
        }
        do {
            let decoded = try JSONDecoder().decode(ModelsResponse.self, from: data)
            return decoded.data.map(\.id).sorted()
        } catch {
            throw NSError(
                domain: "AIProviderSettings",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Could not parse the model list from this server."]
            )
        }
    }

    // MARK: Save & Test flow

    /// Saves `newKey` (when non-empty) and validates it by listing the
    /// provider's models. One request does both: a 200 response proves the
    /// key works AND fills the Model dropdown. Pass an empty string to just
    /// re-test the stored key.
    func saveAndTestKey(_ newKey: String?, kind: LLMProviderKind) async {
        if let newKey {
            let trimmed = newKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { Self.setAPIKey(trimmed, for: kind) }
        }
        keyTestStates[kind] = .testing
        do {
            let list = try await Self.fetchModels(kind: kind)
            availableModels[kind] = list
            keyTestStates[kind] = .ok(modelCount: list.count)
        } catch {
            availableModels[kind] = []
            keyTestStates[kind] = .failed(Self.shortErrorMessage(from: error))
        }
    }

    /// Re-fetches the model list with the stored key (dropdown "Refresh").
    func refreshModels(for kind: LLMProviderKind) async {
        await saveAndTestKey(nil, kind: kind)
    }

    /// Silently populates the Model dropdown when the panel opens or the
    /// provider changes — only for providers that need no user action: Local
    /// (keyless) or a kind that already has a stored key.
    func autoLoadModelsIfMissing(for kind: LLMProviderKind) async {
        guard availableModels[kind] == nil else { return }
        if kind.needsAPIKey && Self.apiKey(for: kind).isEmpty { return }
        do {
            availableModels[kind] = try await Self.fetchModels(kind: kind)
        } catch {
            if error is CancellationError
                || (error as NSError).code == NSURLErrorCancelled { return }
            // Leave availableModels[kind] nil: the next autoLoad retries and
            // the dropdown meanwhile shows kind.fallbackModels. Writing []
            // here would block retries for the rest of the session.
            keyTestStates[kind] = .failed(Self.shortErrorMessage(from: error))
        }
    }

    private static func shortErrorMessage(from error: Error) -> String {
        let message = (error as NSError).userInfo[NSLocalizedDescriptionKey] as? String
            ?? error.localizedDescription
        return message.count > 90 ? String(message.prefix(90)) + "…" : message
    }

    // MARK: - Client construction

    /// Identity of the current provider configuration. Long-lived clients
    /// compare this to know when to rebuild (kind, endpoint, model or key
    /// changed). The key is hashed — never stored in the string itself.
    var llmClientConfigKey: String {
        let kind = activeKind
        var hasher = Hasher()
        hasher.combine(Self.apiKey(for: kind))
        return "\(kind.rawValue)|\(baseURL(for: kind))|\(model(for: kind))|\(hasher.finalize())"
    }

    /// Builds the LLM client the agent talks through, from the active
    /// provider. Nothing is baked in: the model and key the user configured
    /// in Settings ride along on every request, and the key is only sent to
    /// the endpoint they chose.
    @MainActor
    func makeLLMClient() -> ClaudeAPI {
        let kind = activeKind
        let base = baseURL(for: kind)
        let model = model(for: kind)
        let key = Self.apiKey(for: kind)
        let isSlashTerminated = base.hasSuffix("/")

        switch kind {
        case .proxy:
            // Bundled local worker proxy: POST {base}/chat, Anthropic
            // messages shape, no auth header (keyless by design).
            let url = isSlashTerminated ? base + "chat" : base + "/chat"
            return ClaudeAPI(proxyURL: url, model: model, apiStyle: .anthropic, apiKey: "")
        case .anthropic:
            let url = isSlashTerminated ? base + "v1/messages" : base + "/v1/messages"
            return ClaudeAPI(proxyURL: url, model: model, apiStyle: .anthropic, apiKey: key)
        case .openRouter, .openAICompatible, .local:
            // Mirror modelsListURL: insert /v1 when the user typed a bare host.
            let versioned = base.contains("/v1")
                ? base
                : isSlashTerminated ? base + "v1" : base + "/v1"
            let slashTerminated = versioned.hasSuffix("/")
            let url = slashTerminated
                ? versioned + "chat/completions"
                : versioned + "/chat/completions"
            return ClaudeAPI(proxyURL: url, model: model, apiStyle: .openAICompatible, apiKey: key)
        }
    }
}
