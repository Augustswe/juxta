import CryptoKit
import Foundation

enum TranslationProviderKind: String, CaseIterable {
    case openAI
    case deepl
    case azure
    case google
    case baidu
    case youdao
    case customRest

    var title: String {
        switch self {
        case .openAI: return "OpenAI 兼容接口（独立翻译模型）"
        case .deepl: return "DeepL（Free / Pro）"
        case .azure: return "微软 Azure 翻译"
        case .google: return "Google 翻译（v2）"
        case .baidu: return "百度翻译开放平台"
        case .youdao: return "有道智云翻译"
        case .customRest: return "DeepLX / LibreTranslate（自建接口）"
        }
    }

    var shortTitle: String {
        switch self {
        case .openAI: return "独立 AI"
        case .deepl: return "DeepL"
        case .azure: return "Azure"
        case .google: return "Google"
        case .baidu: return "百度"
        case .youdao: return "有道"
        case .customRest: return "DeepLX"
        }
    }

    var defaultBaseURL: String {
        switch self {
        case .openAI: return ""
        case .deepl: return "https://api-free.deepl.com/v2/translate"
        case .azure: return "https://api.cognitive.microsofttranslator.com"
        case .google: return "https://translation.googleapis.com/language/translate/v2"
        case .baidu: return "https://fanyi-api.baidu.com/api/trans/vip/translate"
        case .youdao: return "https://openapi.youdao.com/api"
        case .customRest: return "http://127.0.0.1:1188/translate"
        }
    }
}

struct TranslationConfig {
    var provider: TranslationProviderKind
    var baseURL: String
    var apiKey: String
    var secretOrRegion: String
    var model: String
    var allowHTTP: Bool

    var isConfigured: Bool {
        let url = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = secretOrRegion.trimmingCharacters(in: .whitespacesAndNewlines)
        let mod = model.trimmingCharacters(in: .whitespacesAndNewlines)
        switch provider {
        case .openAI:
            return !url.isEmpty && !mod.isEmpty
        case .deepl, .azure, .google:
            return !key.isEmpty
        case .baidu, .youdao:
            return !key.isEmpty && !secret.isEmpty
        case .customRest:
            return !url.isEmpty
        }
    }

    var aiEndpoint: AIEndpoint {
        AIEndpoint(
            baseURL: baseURL,
            apiKey: apiKey,
            model: model.trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }
}

enum TranslationBackend {
    case openAI(endpoint: AIEndpoint, allowHTTP: Bool, isDedicated: Bool)
    case machine(TranslationConfig)

    var isDedicated: Bool {
        switch self {
        case .openAI(_, _, let dedicated): return dedicated
        case .machine: return true
        }
    }
}

@MainActor
enum TranslationSettings {
    private static var cachedKey: String?
    private static var cachedSecret: String?

    static var enabled: Bool {
        get { UserDefaults.standard.bool(forKey: "translationApiEnabled") }
        set { UserDefaults.standard.set(newValue, forKey: "translationApiEnabled") }
    }

    static var provider: TranslationProviderKind {
        get {
            let raw = UserDefaults.standard.string(forKey: "translationProvider") ?? ""
            return TranslationProviderKind(rawValue: raw) ?? .deepl
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: "translationProvider")
        }
    }

    static var baseURL: String {
        get { UserDefaults.standard.string(forKey: "translationBaseURL") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "translationBaseURL") }
    }

    static var model: String {
        get { UserDefaults.standard.string(forKey: "translationModel") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "translationModel") }
    }

    static var allowHTTP: Bool {
        get { UserDefaults.standard.bool(forKey: "translationAllowHTTP") }
        set { UserDefaults.standard.set(newValue, forKey: "translationAllowHTTP") }
    }

    static var apiKey: String {
        get {
            if let cachedKey { return cachedKey }
            let value = KeychainStore.read("translationKey") ?? ""
            cachedKey = value
            return value
        }
        set {
            cachedKey = newValue
            if newValue.isEmpty {
                KeychainStore.delete("translationKey")
            } else {
                KeychainStore.write(newValue, account: "translationKey")
            }
        }
    }

    static var secretOrRegion: String {
        get {
            if let cachedSecret { return cachedSecret }
            let value = KeychainStore.read("translationSecret") ?? ""
            cachedSecret = value
            return value
        }
        set {
            cachedSecret = newValue
            if newValue.isEmpty {
                KeychainStore.delete("translationSecret")
            } else {
                KeychainStore.write(newValue, account: "translationSecret")
            }
        }
    }

    static var config: TranslationConfig {
        TranslationConfig(
            provider: provider,
            baseURL: baseURL.trimmingCharacters(in: .whitespacesAndNewlines),
            apiKey: apiKey.trimmingCharacters(in: .whitespacesAndNewlines),
            secretOrRegion: secretOrRegion.trimmingCharacters(in: .whitespacesAndNewlines),
            model: model.trimmingCharacters(in: .whitespacesAndNewlines),
            allowHTTP: allowHTTP
        )
    }

    static var isConfigured: Bool {
        enabled && config.isConfigured
    }

    /// 翻译优先使用单独配置的翻译 API；未启用或未配完整时降级使用 AI 接口；两者都未配置返回 nil。
    static var activeBackend: TranslationBackend? {
        if isConfigured {
            let current = config
            if current.provider == .openAI {
                return .openAI(endpoint: current.aiEndpoint, allowHTTP: current.allowHTTP, isDedicated: true)
            }
            return .machine(current)
        }
        if AISettings.isConfigured {
            return .openAI(endpoint: AISettings.endpoint, allowHTTP: AISettings.allowHTTP, isDedicated: false)
        }
        return nil
    }

    static var isAnyTranslationConfigured: Bool {
        activeBackend != nil
    }

    static func clear() {
        enabled = false
        baseURL = ""
        model = ""
        apiKey = ""
        secretOrRegion = ""
        allowHTTP = false
    }
}

enum TranslationClientError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        if case .message(let text) = self { return text }
        return nil
    }
}

enum TranslationClient {
    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 60
        cfg.timeoutIntervalForResource = 120
        return URLSession(configuration: cfg)
    }()

    static func translate(
        text: String,
        source: TranslationLanguage?,
        target: TranslationLanguage,
        config: TranslationConfig,
        isHTML: Bool = false
    ) async throws -> String {
        let results = try await translateBatch(texts: [text], source: source, target: target, config: config, isHTML: isHTML)
        return results.first ?? ""
    }

    static func translateBatch(
        texts: [String],
        source: TranslationLanguage?,
        target: TranslationLanguage,
        config: TranslationConfig,
        isHTML: Bool = false
    ) async throws -> [String] {
        guard !texts.isEmpty else { return [] }
        switch config.provider {
        case .openAI:
            throw TranslationClientError.message("OpenAI 兼容接口请通过 AIClient 调用")
        case .deepl:
            var out: [String] = []
            for batch in chunkedBatches(texts, maxItems: 50, maxChars: 90_000) {
                try Task.checkCancellation()
                out.append(contentsOf: try await translateDeepL(texts: batch, source: source, target: target, config: config, isHTML: isHTML))
            }
            return out
        case .azure:
            var out: [String] = []
            for batch in chunkedBatches(texts, maxItems: 100, maxChars: 45_000) {
                try Task.checkCancellation()
                out.append(contentsOf: try await translateAzure(texts: batch, source: source, target: target, config: config, isHTML: isHTML))
            }
            return out
        case .google:
            var out: [String] = []
            for (idx, text) in texts.enumerated() {
                if idx > 0 { try await Task.sleep(nanoseconds: 120_000_000) }
                try Task.checkCancellation()
                out.append(try await translateGoogle(text: text, source: source, target: target, config: config, isHTML: isHTML))
            }
            return out
        case .baidu:
            var out: [String] = []
            for (idx, text) in texts.enumerated() {
                if idx > 0 { try await Task.sleep(nanoseconds: 1_050_000_000) }
                try Task.checkCancellation()
                out.append(try await translateBaidu(text: text, source: source, target: target, config: config))
            }
            return out
        case .youdao:
            var out: [String] = []
            for (idx, text) in texts.enumerated() {
                if idx > 0 { try await Task.sleep(nanoseconds: 350_000_000) }
                try Task.checkCancellation()
                out.append(try await translateYoudao(text: text, source: source, target: target, config: config))
            }
            return out
        case .customRest:
            var out: [String] = []
            for (idx, text) in texts.enumerated() {
                if idx > 0 { try await Task.sleep(nanoseconds: 150_000_000) }
                try Task.checkCancellation()
                out.append(try await translateCustomRest(text: text, source: source, target: target, config: config))
            }
            return out
        }
    }

    private static func chunkedBatches(_ texts: [String], maxItems: Int, maxChars: Int) -> [[String]] {
        var batches: [[String]] = []
        var current: [String] = []
        var chars = 0
        for text in texts {
            if !current.isEmpty && (current.count >= maxItems || chars + text.count > maxChars) {
                batches.append(current)
                current = []
                chars = 0
            }
            current.append(text)
            chars += text.count
        }
        if !current.isEmpty { batches.append(current) }
        return batches
    }

    private static func validateURL(_ raw: String, allowHTTP: Bool) throws -> URL {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty, !text.contains("://") { text = "https://" + text }
        guard let url = URL(string: text),
              let scheme = url.scheme?.lowercased(),
              scheme == "https" || scheme == "http" else {
            throw TranslationClientError.message("翻译接口地址格式不正确")
        }
        if scheme == "http" {
            let host = (url.host ?? "").lowercased()
            if !isLocalHost(host) && !allowHTTP {
                throw TranslationClientError.message("默认只允许 HTTPS；若使用内网 HTTP 接口请勾选「允许 HTTP 明文接口」")
            }
        }
        return url
    }

    private static func isLocalHost(_ host: String) -> Bool {
        if host == "localhost" || host == "::1" || host.hasSuffix(".local") || host.hasPrefix("127.") {
            return true
        }
        let parts = host.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        return parts[0] == 10
            || (parts[0] == 192 && parts[1] == 168)
            || (parts[0] == 172 && (16...31).contains(parts[1]))
            || (parts[0] == 169 && parts[1] == 254)
    }

    private static func sendJSON(url: URL, headers: [String: String], body: Any) async throws -> Data {
        var req = URLRequest(url: url, timeoutInterval: 60)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.withoutEscapingSlashes])
        let (data, response) = try await session.data(for: req)
        try ensureHTTP2xx(response: response, data: data)
        return data
    }

    private static func sendForm(url: URL, params: [(String, String)]) async throws -> Data {
        var req = URLRequest(url: url, timeoutInterval: 60)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded; charset=utf-8", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let encoded = params.map { pair in
            "\(formEscape(pair.0))=\(formEscape(pair.1))"
        }.joined(separator: "&")
        req.httpBody = encoded.data(using: .utf8)
        let (data, response) = try await session.data(for: req)
        try ensureHTTP2xx(response: response, data: data)
        return data
    }

    private static func formEscape(_ value: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }

    private static func ensureHTTP2xx(response: URLResponse, data: Data) throws {
        guard let http = response as? HTTPURLResponse else {
            throw TranslationClientError.message("网络返回异常")
        }
        guard (200..<300).contains(http.statusCode) else {
            let preview = extractErrorMessage(from: data) ?? String(data: data.prefix(200), encoding: .utf8) ?? ""
            let suffix = preview.isEmpty ? "" : "：\(preview)"
            throw TranslationClientError.message("翻译接口返回 HTTP \(http.statusCode)\(suffix)")
        }
    }

    private static func extractErrorMessage(from data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if let msg = obj["message"] as? String { return msg }
        if let msg = obj["error_msg"] as? String { return msg }
        if let err = obj["error"] as? [String: Any], let msg = err["message"] as? String { return msg }
        if let err = obj["error"] as? String { return err }
        return nil
    }

    // MARK: - Providers

    private static func appendEndpointPath(_ raw: String, allowHTTP: Bool, ifNotSuffix suffix: String, append: String, extraCheck: ((String, String) -> String?)? = nil) throws -> URL {
        let baseURL = try validateURL(raw, allowHTTP: allowHTTP)
        guard var comps = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            return baseURL
        }
        var path = comps.path
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        let lower = path.lowercased()
        if !lower.hasSuffix(suffix.lowercased()) {
            if let custom = extraCheck?(path, lower) {
                path = custom
            } else {
                path = (path == "/" ? "" : path) + append
            }
        }
        comps.path = path
        return comps.url ?? baseURL
    }

    private static func translateDeepL(
        texts: [String],
        source: TranslationLanguage?,
        target: TranslationLanguage,
        config: TranslationConfig,
        isHTML: Bool
    ) async throws -> [String] {
        let key = config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw TranslationClientError.message("请先填写 DeepL API Key") }
        let rawBase = config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let url: URL
        if !rawBase.isEmpty {
            url = try appendEndpointPath(
                rawBase,
                allowHTTP: config.allowHTTP,
                ifNotSuffix: "/translate",
                append: "/v2/translate",
                extraCheck: { path, lower in
                    lower.hasSuffix("/v2") ? path + "/translate" : nil
                }
            )
        } else {
            let defaultURL = key.hasSuffix(":fx")
                ? "https://api-free.deepl.com/v2/translate"
                : "https://api.deepl.com/v2/translate"
            url = try validateURL(defaultURL, allowHTTP: config.allowHTTP)
        }
        var body: [String: Any] = [
            "text": texts,
            "target_lang": deepLCode(target, isSource: false),
        ]
        if let source {
            body["source_lang"] = deepLCode(source, isSource: true)
        }
        if isHTML {
            body["tag_handling"] = "html"
        }
        let data = try await sendJSON(url: url, headers: ["Authorization": "DeepL-Auth-Key \(key)"], body: body)
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let list = obj["translations"] as? [[String: Any]] else {
            throw TranslationClientError.message("DeepL 返回格式无法解析")
        }
        return list.map { ($0["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines) }
    }

    private static func translateAzure(
        texts: [String],
        source: TranslationLanguage?,
        target: TranslationLanguage,
        config: TranslationConfig,
        isHTML: Bool
    ) async throws -> [String] {
        let key = config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw TranslationClientError.message("请先填写 Azure 翻译 Key") }
        let rawBase = config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = rawBase.isEmpty ? TranslationProviderKind.azure.defaultBaseURL : rawBase
        let urlObj = try appendEndpointPath(base, allowHTTP: config.allowHTTP, ifNotSuffix: "/translate", append: "/translate")
        var comps = URLComponents(url: urlObj, resolvingAgainstBaseURL: false)
        var query = comps?.queryItems ?? []
        if !query.contains(where: { $0.name.lowercased() == "api-version" }) {
            query.append(URLQueryItem(name: "api-version", value: "3.0"))
        }
        query.append(URLQueryItem(name: "to", value: isoCode(target)))
        if let source {
            query.append(URLQueryItem(name: "from", value: isoCode(source)))
        }
        if isHTML && !query.contains(where: { $0.name.lowercased() == "texttype" }) {
            query.append(URLQueryItem(name: "textType", value: "html"))
        }
        comps?.queryItems = query
        guard let finalURL = comps?.url else { throw TranslationClientError.message("Azure 接口地址无效") }

        var headers = ["Ocp-Apim-Subscription-Key": key]
        let region = config.secretOrRegion.trimmingCharacters(in: .whitespacesAndNewlines)
        if !region.isEmpty {
            headers["Ocp-Apim-Subscription-Region"] = region
        }
        let payload = texts.map { ["Text": $0] }
        let data = try await sendJSON(url: finalURL, headers: headers, body: payload)
        guard let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            throw TranslationClientError.message("Azure 返回格式无法解析")
        }
        return arr.map { item in
            let trans = item["translations"] as? [[String: Any]]
            return (trans?.first?["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private static func translateGoogle(
        text: String,
        source: TranslationLanguage?,
        target: TranslationLanguage,
        config: TranslationConfig,
        isHTML: Bool
    ) async throws -> String {
        let key = config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw TranslationClientError.message("请先填写 Google 翻译 API Key") }
        let rawBase = config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = rawBase.isEmpty ? TranslationProviderKind.google.defaultBaseURL : rawBase
        let urlObj = try validateURL(base, allowHTTP: config.allowHTTP)
        var comps = URLComponents(url: urlObj, resolvingAgainstBaseURL: false)
        var query = comps?.queryItems ?? []
        if !query.contains(where: { $0.name == "key" }) {
            query.append(URLQueryItem(name: "key", value: key))
        }
        comps?.queryItems = query
        guard let finalURL = comps?.url else { throw TranslationClientError.message("Google 接口地址无效") }

        var body: [String: Any] = [
            "q": text,
            "target": googleCode(target),
            "format": isHTML ? "html" : "text",
        ]
        if let source {
            body["source"] = googleCode(source)
        }
        let data = try await sendJSON(url: finalURL, headers: [:], body: body)
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let dataObj = obj["data"] as? [String: Any],
              let list = dataObj["translations"] as? [[String: Any]],
              let result = list.first?["translatedText"] as? String else {
            throw TranslationClientError.message("Google 翻译返回格式无法解析")
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func translateBaidu(
        text: String,
        source: TranslationLanguage?,
        target: TranslationLanguage,
        config: TranslationConfig,
        attempt: Int = 0
    ) async throws -> String {
        let appID = config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let secret = config.secretOrRegion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !appID.isEmpty, !secret.isEmpty else {
            throw TranslationClientError.message("请填写百度翻译的 App ID 和密钥")
        }
        let rawBase = config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = try validateURL(rawBase.isEmpty ? TranslationProviderKind.baidu.defaultBaseURL : rawBase, allowHTTP: config.allowHTTP)
        let salt = String(Int.random(in: 100_000...999_999))
        let signSource = appID + text + salt + secret
        let digest = Insecure.MD5.hash(data: Data(signSource.utf8))
        let sign = digest.map { String(format: "%02x", $0) }.joined()
        let params: [(String, String)] = [
            ("q", text),
            ("from", source.map(baiduCode) ?? "auto"),
            ("to", baiduCode(target)),
            ("appid", appID),
            ("salt", salt),
            ("sign", sign),
        ]
        let data = try await sendForm(url: url, params: params)
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw TranslationClientError.message("百度翻译返回格式无法解析")
        }
        if let errCode = obj["error_code"] as? String, errCode != "52000" {
            if errCode == "54003", attempt == 0 {
                try await Task.sleep(nanoseconds: 1_250_000_000)
                return try await translateBaidu(text: text, source: source, target: target, config: config, attempt: 1)
            }
            let msg = obj["error_msg"] as? String ?? "错误码 \(errCode)"
            throw TranslationClientError.message("百度翻译出错（\(errCode)）：\(msg)")
        }
        guard let list = obj["trans_result"] as? [[String: Any]] else {
            throw TranslationClientError.message("百度翻译返回缺少译文")
        }
        return list.compactMap { $0["dst"] as? String }.joined(separator: "\n")
    }

    private static func translateYoudao(
        text: String,
        source: TranslationLanguage?,
        target: TranslationLanguage,
        config: TranslationConfig,
        attempt: Int = 0
    ) async throws -> String {
        let appKey = config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let appSecret = config.secretOrRegion.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !appKey.isEmpty, !appSecret.isEmpty else {
            throw TranslationClientError.message("请填写有道翻译的应用 ID 和应用密钥")
        }
        let rawBase = config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = try validateURL(rawBase.isEmpty ? TranslationProviderKind.youdao.defaultBaseURL : rawBase, allowHTTP: config.allowHTTP)
        let salt = UUID().uuidString
        let curtime = String(Int(Date().timeIntervalSince1970))
        let count = text.count
        let input = count <= 20 ? text : "\(text.prefix(10))\(count)\(text.suffix(10))"
        let signSource = appKey + input + salt + curtime + appSecret
        let digest = SHA256.hash(data: Data(signSource.utf8))
        let sign = digest.map { String(format: "%02x", $0) }.joined()
        let params: [(String, String)] = [
            ("q", text),
            ("from", source.map(youdaoCode) ?? "auto"),
            ("to", youdaoCode(target)),
            ("appKey", appKey),
            ("salt", salt),
            ("sign", sign),
            ("signType", "v3"),
            ("curtime", curtime),
        ]
        let data = try await sendForm(url: url, params: params)
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw TranslationClientError.message("有道翻译返回格式无法解析")
        }
        if let errCode = obj["errorCode"] as? String, errCode != "0" {
            if errCode == "411", attempt == 0 {
                try await Task.sleep(nanoseconds: 1_250_000_000)
                return try await translateYoudao(text: text, source: source, target: target, config: config, attempt: 1)
            }
            throw TranslationClientError.message("有道翻译出错（错误码 \(errCode)）")
        }
        guard let list = obj["translation"] as? [String] else {
            throw TranslationClientError.message("有道翻译返回缺少译文")
        }
        if let basic = obj["basic"] as? [String: Any] {
            let usPhonetic = basic["us-phonetic"] as? String
            let ukPhonetic = basic["uk-phonetic"] as? String
            let fallbackPhonetic = basic["phonetic"] as? String
            let usSpeech = basic["us-speech"] as? String
            let ukSpeech = basic["uk-speech"] as? String
            let explains = basic["explains"] as? [String] ?? []
            let queryText = text
            Task { @MainActor in
                PhoneticService.cacheYoudaoEntry(
                    query: queryText,
                    usPhonetic: usPhonetic,
                    ukPhonetic: ukPhonetic,
                    fallbackPhonetic: fallbackPhonetic,
                    usSpeech: usSpeech,
                    ukSpeech: ukSpeech,
                    explains: explains
                )
            }
        }
        return list.joined(separator: "\n")
    }

    private static func translateCustomRest(
        text: String,
        source: TranslationLanguage?,
        target: TranslationLanguage,
        config: TranslationConfig
    ) async throws -> String {
        let rawBase = config.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawBase.isEmpty else { throw TranslationClientError.message("请先填写自建翻译接口地址") }
        let url = try appendEndpointPath(rawBase, allowHTTP: config.allowHTTP, ifNotSuffix: "/translate", append: "/translate")

        var headers: [String: String] = [:]
        let key = config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty {
            headers["Authorization"] = "Bearer \(key)"
        }
        var body: [String: Any] = [
            "text": text,
            "q": text,
            "source_lang": source.map { deepLCode($0, isSource: true) } ?? "auto",
            "target_lang": deepLCode(target, isSource: false),
            "source": source.map(isoCode) ?? "auto",
            "target": isoCode(target),
        ]
        if !key.isEmpty {
            body["api_key"] = key
        }
        let data = try await sendJSON(url: url, headers: headers, body: body)
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw TranslationClientError.message("自建翻译接口返回格式无法解析")
        }
        if let result = obj["data"] as? String, !result.isEmpty {
            return result
        }
        if let result = obj["translatedText"] as? String, !result.isEmpty {
            return result
        }
        if let result = obj["text"] as? String, !result.isEmpty {
            return result
        }
        if let alts = obj["alternatives"] as? [String], let first = alts.first, !first.isEmpty {
            return first
        }
        throw TranslationClientError.message("自建翻译接口返回缺少译文字段")
    }

    // MARK: - Language Code Maps

    private static func isoCode(_ lang: TranslationLanguage) -> String {
        switch lang.id {
        case "zh-Hans": return "zh-Hans"
        case "zh-Hant": return "zh-Hant"
        case "fil": return "fil"
        default:
            if lang.id.hasPrefix("custom:") { return lang.title }
            return lang.id
        }
    }

    private static func googleCode(_ lang: TranslationLanguage) -> String {
        switch lang.id {
        case "zh-Hans": return "zh-CN"
        case "zh-Hant": return "zh-TW"
        case "fil": return "tl"
        default:
            if lang.id.hasPrefix("custom:") { return lang.title }
            return lang.id
        }
    }

    private static func deepLCode(_ lang: TranslationLanguage, isSource: Bool) -> String {
        switch lang.id {
        case "zh-Hans": return isSource ? "ZH" : "ZH-HANS"
        case "zh-Hant": return isSource ? "ZH" : "ZH-HANT"
        case "en": return isSource ? "EN" : "EN-US"
        case "pt": return isSource ? "PT" : "PT-PT"
        case "no": return "NB"
        default:
            if lang.id.hasPrefix("custom:") { return lang.title.uppercased() }
            return lang.id.uppercased()
        }
    }

    private static func baiduCode(_ lang: TranslationLanguage) -> String {
        switch lang.id {
        case "zh-Hans": return "zh"
        case "zh-Hant": return "cht"
        case "ja": return "jp"
        case "ko": return "kor"
        case "fr": return "fra"
        case "es": return "spa"
        case "ar": return "ara"
        case "vi": return "vie"
        case "da": return "dan"
        case "sv": return "swe"
        case "fi": return "fin"
        case "ro": return "rom"
        case "sl": return "slo"
        case "et": return "est"
        case "bg": return "bul"
        default:
            if lang.id.hasPrefix("custom:") { return lang.title }
            return lang.id
        }
    }

    private static func youdaoCode(_ lang: TranslationLanguage) -> String {
        switch lang.id {
        case "zh-Hans": return "zh-CHS"
        case "zh-Hant": return "zh-CHT"
        default:
            if lang.id.hasPrefix("custom:") { return lang.title }
            return lang.id
        }
    }
}
