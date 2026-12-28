//
//  TTSSettings.swift
//  leanring-buddy
//
//  Store for the user-supplied text-to-speech configuration. The voice
//  pipeline always builds its engine from this store, so whatever the user
//  picked in the panel's VOICE section is what actually speaks every reply.
//
//  Three engines:
//  - elevenLabs: the bundled worker proxy (default, keyless) or a direct
//    ElevenLabs call once the user saves their own API key + voice ID.
//  - localServer: any OpenAI-compatible speech server on this Mac or LAN
//    (Kokoro, openai-edge-tts, ...) via POST /audio/speech.
//  - automatic: macOS built-in AVSpeechSynthesizer, voice matched to the
//    Language setting.
//
//  Design rules (mirrors AIProviderSettings):
//  - Nothing is hardcoded: addresses, model/voice ids come from this store
//    (UserDefaults), keys live in the Keychain.
//  - The key never leaves this process except inside the auth header of the
//    request the user pointed us at.
//

import Combine
import Foundation
import Security

// MARK: - Talk back mode

/// How Clicky returns answers to the user.
/// - `textOnly`: show the reply as a bubble on the buddy cursor (no TTS).
/// - `voice`: speak the reply through the configured TTS engine (current UI).
enum TalkBackMode: String, CaseIterable, Codable, Identifiable {
    case textOnly
    case voice

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .textOnly: return "Text only"
        case .voice: return "Voice"
        }
    }
}

// MARK: - Engine kinds

/// The TTS engines the voice pipeline can speak through.
enum TTSEngineKind: String, CaseIterable, Codable, Identifiable {
    /// ElevenLabs — bundled worker proxy by default; direct API once a key
    /// and voice ID are saved.
    case elevenLabs
    /// Own server — OpenAI-compatible /audio/speech endpoint (e.g. Kokoro).
    case localServer
    /// Automatic — macOS built-in voices, matched to the Language setting.
    case automatic

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .elevenLabs: return "ElevenLabs"
        case .localServer: return "Own server"
        case .automatic: return "Automatic"
        }
    }

    var subtitle: String {
        switch self {
        case .elevenLabs: return "Your ElevenLabs voices, including cloned ones."
        case .localServer: return "A speech server on this Mac, such as Kokoro."
        case .automatic: return "Mac's built-in voices, following the Language below."
        }
    }
}

// MARK: - Speed

/// Playback speed preset shared by all three engines.
enum TTSSpeed: String, CaseIterable, Codable, Identifiable {
    case slower
    case normal
    case faster

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .slower: return "Slower"
        case .normal: return "Normal"
        case .faster: return "Faster"
        }
    }

    /// Multiplier applied to the engine's natural rate.
    var multiplier: Double {
        switch self {
        case .slower: return 0.85
        case .normal: return 1.0
        case .faster: return 1.18
        }
    }
}

// MARK: - Language

/// Languages the buddy can speak (and, for the OpenAI transcription path,
/// listen in). Drives Automatic TTS voice selection and is shown in the
/// panel as its own "Language" row.
enum TTSLanguage: String, CaseIterable, Codable, Identifiable {
    case english = "en-US"
    case vietnamese = "vi-VN"
    case japanese = "ja-JP"
    case korean = "ko-KR"
    case chineseSimplified = "zh-CN"
    case spanish = "es-ES"
    case french = "fr-FR"
    case german = "de-DE"
    case portuguese = "pt-BR"
    case italian = "it-IT"
    case russian = "ru-RU"
    case thai = "th-TH"
    case hindi = "hi-IN"
    case indonesian = "id-ID"

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .english: return "English"
        case .vietnamese: return "Tiếng Việt"
        case .japanese: return "日本語"
        case .korean: return "한국어"
        case .chineseSimplified: return "中文 (简体)"
        case .spanish: return "Español"
        case .french: return "Français"
        case .german: return "Deutsch"
        case .portuguese: return "Português"
        case .italian: return "Italiano"
        case .russian: return "Русский"
        case .thai: return "ไทย"
        case .hindi: return "हिन्दी"
        case .indonesian: return "Bahasa Indonesia"
        }
    }

    /// ISO 639-1 code for services that take a bare language ("vi").
    var iso639Code: String {
        String(rawValue.prefix(2))
    }

    /// The stored value's match, or English when unset/unparsed.
    static func from(raw: String?) -> TTSLanguage {
        guard let raw, let match = TTSLanguage(rawValue: raw) else { return .english }
        return match
    }

    /// Language matching the system's preferred localization, used as the
    /// first-run default.
    static var systemDefault: TTSLanguage {
        let preferred = Locale.preferredLanguages.first ?? "en"
        if let exact = TTSLanguage(rawValue: preferred) { return exact }
        let prefix = String(preferred.prefix(2))
        return TTSLanguage.allCases.first { $0.iso639Code == prefix } ?? .english
    }
}

// MARK: - Settings store

/// Singleton store read by the voice pipeline when it builds its TTS engine.
@MainActor
final class TTSSettings: ObservableObject {

    static let shared = TTSSettings()

    // MARK: Persistence keys

    private enum Keys {
        static let enabled = "tts.enabled"
        static let talkBackMode = "tts.talkBackMode"
        static let activeEngine = "tts.activeEngine"
        static let speed = "tts.speed"
        static let language = "tts.language"
        static let elevenLabsVoiceID = "tts.elevenlabs.voiceID"
        static let elevenLabsModel = "tts.elevenlabs.model"
        static let localAddress = "tts.local.address"
        static let localModel = "tts.local.model"
        static let localVoice = "tts.local.voice"
    }

    private static let elevenLabsAPIBase = "https://api.elevenlabs.io/v1"

    // MARK: State

    /// Text only vs Voice. Voice keeps the existing TTS settings UI; Text only
    /// shows replies on the buddy cursor instead of speaking them.
    @Published private(set) var talkBackMode: TalkBackMode
    /// Back-compat for callers that still check the old Talk back switch.
    /// True only when talk-back is Voice (TTS will actually speak).
    var isEnabled: Bool { talkBackMode == .voice }
    @Published private(set) var activeEngine: TTSEngineKind
    @Published private(set) var speed: TTSSpeed
    @Published private(set) var language: TTSLanguage
    @Published private(set) var elevenLabsVoiceID: String
    @Published private(set) var elevenLabsModel: String
    @Published private(set) var localAddress: String
    @Published private(set) var localModel: String
    @Published private(set) var localVoice: String

    /// Cached defaults for the local server fields (Kokoro-style).
    static let defaultLocalAddress = "http://127.0.0.1:8880/v1"
    static let defaultLocalModel = "kokoro"
    static let defaultLocalVoice = "af_heart"
    /// Multilingual model — handles every Language the panel offers.
    static let defaultElevenLabsModel = "eleven_multilingual_v2"

    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults

        // Migrate the old boolean Talk back switch into Text only | Voice.
        if let rawMode = defaults.string(forKey: Keys.talkBackMode),
           let mode = TalkBackMode(rawValue: rawMode) {
            talkBackMode = mode
        } else if let legacyEnabled = defaults.object(forKey: Keys.enabled) as? Bool {
            // Local value only: `self.talkBackMode` is not yet usable while
            // other stored properties are still uninitialized in this init.
            let migrated: TalkBackMode = legacyEnabled ? .voice : .textOnly
            talkBackMode = migrated
            defaults.set(migrated.rawValue, forKey: Keys.talkBackMode)
        } else {
            talkBackMode = .voice
        }

        let rawEngine = defaults.string(forKey: Keys.activeEngine) ?? TTSEngineKind.elevenLabs.rawValue
        activeEngine = TTSEngineKind(rawValue: rawEngine) ?? .elevenLabs

        let rawSpeed = defaults.string(forKey: Keys.speed) ?? TTSSpeed.normal.rawValue
        speed = TTSSpeed(rawValue: rawSpeed) ?? .normal

        let storedLanguageRaw = defaults.string(forKey: Keys.language)
        language = TTSLanguage.from(raw: storedLanguageRaw)
        let isFirstLaunch = storedLanguageRaw == nil
        if isFirstLaunch {
            // First launch: adopt the system language so the default is sane.
            language = TTSLanguage.systemDefault
        }

        elevenLabsVoiceID = defaults.string(forKey: Keys.elevenLabsVoiceID) ?? ""
        elevenLabsModel = defaults.string(forKey: Keys.elevenLabsModel) ?? Self.defaultElevenLabsModel

        let storedAddress = defaults.string(forKey: Keys.localAddress)
        localAddress = (storedAddress?.isEmpty == false) ? storedAddress! : Self.defaultLocalAddress

        let storedLocalModel = defaults.string(forKey: Keys.localModel)
        localModel = (storedLocalModel?.isEmpty == false) ? storedLocalModel! : Self.defaultLocalModel

        let storedLocalVoice = defaults.string(forKey: Keys.localVoice)
        localVoice = (storedLocalVoice?.isEmpty == false) ? storedLocalVoice! : Self.defaultLocalVoice

        if isFirstLaunch {
            // Persist now that every stored property is initialized.
            defaults.set(language.rawValue, forKey: Keys.language)
        }
    }

    // MARK: Setters

    func setTalkBackMode(_ mode: TalkBackMode) {
        talkBackMode = mode
        defaults.set(mode.rawValue, forKey: Keys.talkBackMode)
        // Keep the legacy key in sync so older builds / debug dumps stay coherent.
        defaults.set(mode == .voice, forKey: Keys.enabled)
    }

    /// Back-compat setter used by older call sites.
    func setIsEnabled(_ value: Bool) {
        setTalkBackMode(value ? .voice : .textOnly)
    }

    func setActiveEngine(_ kind: TTSEngineKind) {
        activeEngine = kind
        defaults.set(kind.rawValue, forKey: Keys.activeEngine)
    }

    func setSpeed(_ newSpeed: TTSSpeed) {
        speed = newSpeed
        defaults.set(newSpeed.rawValue, forKey: Keys.speed)
    }

    func setLanguage(_ newLanguage: TTSLanguage) {
        language = newLanguage
        defaults.set(newLanguage.rawValue, forKey: Keys.language)
    }

    func setElevenLabsVoiceID(_ value: String) {
        elevenLabsVoiceID = value.trimmingCharacters(in: .whitespacesAndNewlines)
        defaults.set(elevenLabsVoiceID, forKey: Keys.elevenLabsVoiceID)
    }

    func setElevenLabsModel(_ value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        elevenLabsModel = trimmed.isEmpty ? Self.defaultElevenLabsModel : trimmed
        defaults.set(elevenLabsModel, forKey: Keys.elevenLabsModel)
    }

    func setLocalAddress(_ value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        localAddress = trimmed.isEmpty ? Self.defaultLocalAddress : trimmed
        defaults.set(localAddress, forKey: Keys.localAddress)
    }

    func setLocalModel(_ value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        localModel = trimmed.isEmpty ? Self.defaultLocalModel : trimmed
        defaults.set(localModel, forKey: Keys.localModel)
    }

    func setLocalVoice(_ value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        localVoice = trimmed.isEmpty ? Self.defaultLocalVoice : trimmed
        defaults.set(localVoice, forKey: Keys.localVoice)
    }

    // MARK: API keys (Keychain — same service as the LLM keys)

    /// Reads the ElevenLabs key from the Keychain, or "" when none is stored.
    static func elevenLabsAPIKey() -> String {
        readKeychain(account: "com.clicky.tts.elevenlabs") ?? ""
    }

    /// Stores (or clears with nil/empty) the ElevenLabs key.
    static func setElevenLabsAPIKey(_ key: String?) {
        let trimmed = key?.trimmingCharacters(in: .whitespacesAndNewlines)
        writeKeychain(
            account: "com.clicky.tts.elevenlabs",
            value: (trimmed?.isEmpty == false) ? trimmed : nil
        )
    }

    /// Reads the optional own-server Bearer token, or "" when unset.
    static func localAPIKey() -> String {
        readKeychain(account: "com.clicky.tts.local") ?? ""
    }

    /// Stores (or clears with nil/empty) the own-server token.
    static func setLocalAPIKey(_ key: String?) {
        let trimmed = key?.trimmingCharacters(in: .whitespacesAndNewlines)
        writeKeychain(
            account: "com.clicky.tts.local",
            value: (trimmed?.isEmpty == false) ? trimmed : nil
        )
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

    /// Placeholder/summary text for a TTS key field without revealing it.
    static func ttsKeyStatusText(stored: String, optional: Bool = false) -> String {
        if stored.isEmpty {
            return optional ? "Optional" : "Enter key…"
        }
        return "Saved • \(maskedKey(stored))"
    }

    // MARK: - Voice listing

    struct VoiceOption: Identifiable, Equatable {
        let id: String
        let name: String
    }

    /// Fetches the user's ElevenLabs voices (GET /v1/voices). Requires a key.
    static func fetchElevenLabsVoices(apiKey: String? = nil) async throws -> [VoiceOption] {
        let key = apiKey?.isEmpty == false ? apiKey! : elevenLabsAPIKey()
        guard !key.isEmpty else {
            throw NSError(
                domain: "TTSSettings",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Save your ElevenLabs API key first."]
            )
        }

        var request = URLRequest(url: URL(string: "\(elevenLabsAPIBase)/voices")!, timeoutInterval: 20)
        request.httpMethod = "GET"
        request.setValue(key, forHTTPHeaderField: "xi-api-key")

        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            let body = String(data: data.prefix(300), encoding: .utf8) ?? ""
            throw NSError(
                domain: "TTSSettings",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode): \(body)"]
            )
        }

        struct VoicesResponse: Decodable {
            struct Entry: Decodable {
                let voiceId: String
                let name: String
            }
            let voices: [Entry]
        }
        do {
            let decoded = try JSONDecoder().decode(VoicesResponse.self, from: data)
            return decoded.voices.map { VoiceOption(id: $0.voiceId, name: $0.name) }
        } catch {
            throw NSError(
                domain: "TTSSettings",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Could not parse the voice list from ElevenLabs."]
            )
        }
    }

    /// Fetches the voice ids an own-server exposes. Tries the Kokoro-shaped
    /// /audio/voices, then a bare /voices, then the OpenAI /models list.
    static func fetchLocalVoices(address: String, apiKey: String? = nil) async throws -> [VoiceOption] {
        let base = normalizedLocalBase(address)
        let key = apiKey?.isEmpty == false ? apiKey! : localAPIKey()

        let candidatePaths = ["/audio/voices", "/voices", "/models"]
        var lastError: Error = NSError(
            domain: "TTSSettings",
            code: -1,
            userInfo: [NSLocalizedDescriptionKey: "No voices endpoint answered."]
        )

        for path in candidatePaths {
            guard let url = URL(string: base + path) else { continue }
            var request = URLRequest(url: url, timeoutInterval: 10)
            request.httpMethod = "GET"
            if !key.isEmpty {
                request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            }
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    lastError = NSError(
                        domain: "TTSSettings",
                        code: http.statusCode,
                        userInfo: [NSLocalizedDescriptionKey: "HTTP \(http.statusCode) from \(path)"]
                    )
                    continue
                }
                let options = try Self.parseVoiceList(data)
                if !options.isEmpty { return options }
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    /// Accepts {"voices":["af_heart",...]} (strings or {id/name} objects)
    /// and the OpenAI {"data":[{"id":...}]} shape.
    static func parseVoiceList(_ data: Data) throws -> [VoiceOption] {
        struct LooseList: Decodable {
            struct Entry: Decodable {
                let id: String?
                let voiceId: String?
                let voice_id: String?
                let name: String?
            }
            let voices: [Entry]?
            let data: [Entry]?
        }

        guard let decoded = try? JSONDecoder().decode(LooseList.self, from: data) else {
            throw NSError(
                domain: "TTSSettings",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "Could not parse a voice list from this server."]
            )
        }

        func options(from entries: [LooseList.Entry]) -> [VoiceOption] {
            entries.compactMap { entry in
                let id = entry.id ?? entry.voiceId ?? entry.voice_id
                guard let id, !id.isEmpty else { return nil }
                return VoiceOption(id: id, name: entry.name ?? id)
            }
        }

        if let voices = decoded.voices { return options(from: voices) }
        if let models = decoded.data { return options(from: models) }
        return []
    }

    /// Mirrors the LLM store's /v1 normalization: a bare host gains /v1 so
    /// the dropdown and the speech call always hit the same server shape.
    static func normalizedLocalBase(_ address: String) -> String {
        var base = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if base.hasSuffix("/") { base.removeLast() }
        if !base.contains("/v1") { base += "/v1" }
        return base
    }
}
