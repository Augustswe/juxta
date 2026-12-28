import Foundation

/// OpenAI 兼容接口的地址、Key 和模型。Key 可以为空（本机的 Ollama、LM Studio 不需要）。
struct AIEndpoint {
    var baseURL: String
    var apiKey: String
    var model: String

    /// 统一成以 /v1 这类版本路径结尾、不带斜杠的地址；粘贴了完整的 /chat/completions 也认。
    static func normalizedBase(_ raw: String) -> String {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while text.hasSuffix("/") { text.removeLast() }
        for suffix in ["/chat/completions", "/completions", "/models"] where text.lowercased().hasSuffix(suffix) {
            text.removeLast(suffix.count)
        }
        while text.hasSuffix("/") { text.removeLast() }
        if !text.isEmpty, !text.contains("://") { text = "https://" + text }
        if let url = URL(string: text), url.path.isEmpty || url.path == "/" {
            text += "/v1"
        }
        return text
    }

    var chatURL: URL? { URL(string: Self.normalizedBase(baseURL) + "/chat/completions") }
    var modelsURL: URL? { URL(string: Self.normalizedBase(baseURL) + "/models") }
}

enum AIMessagePart {
    case text(String)
    case image(dataURL: String)
}

struct AIMessage {
    var role: String
    var parts: [AIMessagePart]

    static func system(_ text: String) -> AIMessage { AIMessage(role: "system", parts: [.text(text)]) }
    static func user(_ parts: [AIMessagePart]) -> AIMessage { AIMessage(role: "user", parts: parts) }
}

enum AIError: LocalizedError {
    case notConfigured
    case badURL
    case http(Int, String)
    case server(String)
    case transport(String)
    case insecureHTTP(String)
    case timedOut
    case emptyReply

    var status: Int? {
        if case .http(let code, _) = self { return code }
        return nil
    }

    var errorDescription: String? {
        switch self {
        case .notConfigured:
            return "还没有设置接口地址和模型"
        case .badURL:
            return "接口地址看起来不对，一般形如 https://api.example.com/v1"
        case .http(let code, let message):
            let detail = message.isEmpty ? "" : "：\(message)"
            switch code {
            case 401, 403: return "API Key 无效或没有权限（HTTP \(code)）\(detail)"
            case 404: return "接口地址或模型名不对（HTTP 404）。地址一般以 /v1 结尾\(detail)"
            case 413: return "内容太多，超出了接口的限制（HTTP 413）。可以只选一部分内容来整理"
            case 429: return "请求太频繁、排队已满或额度用完（HTTP 429）\(detail)"
            case 400: return "接口拒绝了请求（HTTP 400）\(detail)。如果模型不支持图片，可以在设置里改成只发文字"
            default: return code >= 500 ? "服务端出错（HTTP \(code)）\(detail)" : "请求失败（HTTP \(code)）\(detail)"
            }
        case .server(let message):
            return "模型中途报错：\(message)"
        case .transport(let message):
            return "连不上接口：\(message)"
        case .insecureHTTP(let host):
            return "默认只允许 https 接口；\(host) 用的是 HTTP。如果这是内网服务，请在「AI 整理设置…」里勾选「允许 HTTP 明文接口」"
        case .timedOut:
            return "等了很久没有回应，稍后再试，或换一个更快的模型"
        case .emptyReply:
            return "模型没有返回内容"
        }
    }
}

/// 解析流式返回里的一行 `data: {...}`。
struct AIStreamParser {
    enum Event: Equatable {
        case content(String)
        case done
        case failure(String)
        case ignored
    }

    func parse(_ line: String) -> Event? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.hasPrefix("data:") else { return nil }
        let payload = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
        if payload == "[DONE]" { return .done }
        guard let data = payload.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return .ignored }
        if let error = object["error"] {
            return .failure(AIClient.message(from: error) ?? "接口返回了错误")
        }
        guard let choices = object["choices"] as? [[String: Any]], let first = choices.first else { return .ignored }
        if let delta = first["delta"] as? [String: Any], let content = delta["content"] as? String, !content.isEmpty {
            return .content(content)
        }
        if let message = first["message"] as? [String: Any], let content = message["content"] as? String, !content.isEmpty {
            return .content(content)
        }
        return .ignored
    }
}

/// 去掉部分模型写在正文里的 `<think>…</think>`，标签被拆在两段里也能认出来。
struct ThinkFilter {
    private var buffer = ""
    private var inside = false
    private static let open = "<think>"
    private static let close = "</think>"

    mutating func feed(_ chunk: String) -> String {
        buffer += chunk
        var output = ""
        while true {
            if inside {
                if let range = buffer.range(of: Self.close) {
                    buffer = String(buffer[range.upperBound...])
                    inside = false
                    continue
                }
                buffer = String(buffer.suffix(Self.close.count - 1))
                return output
            }
            if let range = buffer.range(of: Self.open) {
                output += buffer[..<range.lowerBound]
                buffer = String(buffer[range.upperBound...])
                inside = true
                continue
            }
            let keep = Self.partialTagLength(buffer)
            output += buffer.dropLast(keep)
            buffer = String(buffer.suffix(keep))
            return output
        }
    }

    mutating func finish() -> String {
        defer { buffer = "" }
        return inside ? "" : buffer
    }

    private static func partialTagLength(_ text: String) -> Int {
        var length = min(open.count - 1, text.count)
        while length > 0 {
            if text.hasSuffix(String(open.prefix(length))) { return length }
            length -= 1
        }
        return 0
    }
}

enum AIClient {
    static func requestBody(model: String, messages: [AIMessage], stream: Bool) -> Data {
        let encoded: [[String: Any]] = messages.map { message in
            let onlyText = message.parts.allSatisfy {
                if case .text = $0 { return true }
                return false
            }
            if onlyText {
                let text = message.parts.compactMap { part -> String? in
                    if case .text(let value) = part { return value }
                    return nil
                }.joined(separator: "\n\n")
                return ["role": message.role, "content": text]
            }
            let parts: [[String: Any]] = message.parts.map { part in
                switch part {
                case .text(let value): return ["type": "text", "text": value]
                case .image(let url): return ["type": "image_url", "image_url": ["url": url]]
                }
            }
            return ["role": message.role, "content": parts]
        }
        let body: [String: Any] = ["model": model, "messages": encoded, "stream": stream]
        return (try? JSONSerialization.data(withJSONObject: body, options: [.withoutEscapingSlashes])) ?? Data()
    }

    private static func request(_ url: URL, endpoint: AIEndpoint, body: Data?, timeout: TimeInterval) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = body == nil ? "GET" : "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(body == nil ? "application/json" : "text/event-stream, application/json", forHTTPHeaderField: "Accept")
        let key = endpoint.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if !key.isEmpty {
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        request.httpBody = body
        return request
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 180
        configuration.timeoutIntervalForResource = 900
        return URLSession(configuration: configuration)
    }()

    private static func validateScheme(_ url: URL, allowHTTP: Bool? = nil) throws {
        guard let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" else {
            throw AIError.badURL
        }
        guard scheme == "http" else { return }
        let host = (url.host ?? "").lowercased()
        let allowed = allowHTTP ?? UserDefaults.standard.bool(forKey: "aiAllowHTTP")
        if isLocalHost(host) || allowed {
            return
        }
        throw AIError.insecureHTTP(host.isEmpty ? "这个地址" : host)
    }

    private static func isLocalHost(_ host: String) -> Bool {
        if host == "localhost" || host == "::1" || host.hasSuffix(".local") || host.hasPrefix("127.") {
            return true
        }
        let parts = host.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4 else { return false }
        if parts[0] == 10 { return true }
        if parts[0] == 192 && parts[1] == 168 { return true }
        if parts[0] == 172 && (16...31).contains(parts[1]) { return true }
        if parts[0] == 169 && parts[1] == 254 { return true }
        return false
    }

    /// 流式请求，逐段返回正文（已去掉思考内容）。
    static func stream(endpoint: AIEndpoint, messages: [AIMessage], allowHTTP: Bool? = nil) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    guard !endpoint.model.isEmpty else { throw AIError.notConfigured }
                    guard let url = endpoint.chatURL else { throw AIError.badURL }
                    try validateScheme(url, allowHTTP: allowHTTP)
                    let body = requestBody(model: endpoint.model, messages: messages, stream: true)
                    let (bytes, response) = try await session.bytes(for: request(url, endpoint: endpoint, body: body, timeout: 180))
                    try await check(response, bytes: bytes)
                    let parser = AIStreamParser()
                    var filter = ThinkFilter()
                    var plain = ""
                    var sawEvent = false
                    var produced = false
                    for try await line in bytes.lines {
                        guard let event = parser.parse(line) else {
                            if !sawEvent { plain += line + "\n" }
                            continue
                        }
                        sawEvent = true
                        switch event {
                        case .content(let text):
                            let visible = filter.feed(text)
                            if !visible.isEmpty {
                                produced = true
                                continuation.yield(visible)
                            }
                        case .failure(let message):
                            throw AIError.server(message)
                        case .done, .ignored:
                            break
                        }
                    }
                    let tail = filter.finish()
                    if !tail.isEmpty {
                        produced = true
                        continuation.yield(tail)
                    }
                    if !sawEvent, let text = completionText(Data(plain.utf8)) {
                        var whole = ThinkFilter()
                        let visible = whole.feed(text) + whole.finish()
                        if !visible.isEmpty {
                            produced = true
                            continuation.yield(visible)
                        }
                    }
                    if !produced { throw AIError.emptyReply }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: mapped(error))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// 普通（非流式）请求。流式失败时用它重试一次。
    static func complete(endpoint: AIEndpoint, messages: [AIMessage], allowHTTP: Bool? = nil) async throws -> String {
        do {
            guard !endpoint.model.isEmpty else { throw AIError.notConfigured }
            guard let url = endpoint.chatURL else { throw AIError.badURL }
            try validateScheme(url, allowHTTP: allowHTTP)
            let body = requestBody(model: endpoint.model, messages: messages, stream: false)
            let (data, response) = try await session.data(for: request(url, endpoint: endpoint, body: body, timeout: 300))
            try checkStatus(response, body: data)
            guard let text = completionText(data) else { throw AIError.emptyReply }
            var filter = ThinkFilter()
            let visible = (filter.feed(text) + filter.finish()).trimmingCharacters(in: .whitespacesAndNewlines)
            if visible.isEmpty { throw AIError.emptyReply }
            return visible
        } catch {
            throw mapped(error)
        }
    }

    static func listModels(endpoint: AIEndpoint, allowHTTP: Bool? = nil) async throws -> [String] {
        do {
            guard let url = endpoint.modelsURL else { throw AIError.badURL }
            try validateScheme(url, allowHTTP: allowHTTP)
            let (data, response) = try await session.data(for: request(url, endpoint: endpoint, body: nil, timeout: 30))
            try checkStatus(response, body: data)
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let list = object["data"] as? [[String: Any]] else { return [] }
            return list.compactMap { $0["id"] as? String }.sorted()
        } catch {
            throw mapped(error)
        }
    }

    static func completionText(_ data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = object["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let content = message["content"] as? String else { return nil }
        return content
    }

    static func message(from error: Any) -> String? {
        if let text = error as? String { return text }
        if let object = error as? [String: Any] {
            if let message = object["message"] as? String { return message }
            if let nested = object["error"] { return message(from: nested) }
        }
        return nil
    }

    private static func check(_ response: URLResponse, bytes: URLSession.AsyncBytes) async throws {
        guard let http = response as? HTTPURLResponse else { throw AIError.transport("没有收到 HTTP 响应") }
        guard !(200..<300).contains(http.statusCode) else { return }
        var body = Data()
        for try await byte in bytes {
            body.append(byte)
            if body.count > 16_384 { break }
        }
        try checkStatus(response, body: body)
    }

    private static func checkStatus(_ response: URLResponse, body: Data) throws {
        guard let http = response as? HTTPURLResponse else { throw AIError.transport("没有收到 HTTP 响应") }
        guard !(200..<300).contains(http.statusCode) else { return }
        var message = ""
        if let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
            message = Self.message(from: object["error"] ?? object) ?? ""
        }
        if message.isEmpty {
            message = String(decoding: body.prefix(300), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        throw AIError.http(http.statusCode, String(message.prefix(300)))
    }

    private static func mapped(_ error: Error) -> Error {
        if error is AIError || error is CancellationError { return error }
        guard let urlError = error as? URLError else { return AIError.transport(error.localizedDescription) }
        switch urlError.code {
        case .cancelled: return CancellationError()
        case .timedOut: return AIError.timedOut
        case .appTransportSecurityRequiresSecureConnection:
            return AIError.insecureHTTP(urlError.failingURL?.host ?? "这个地址")
        case .cannotFindHost, .dnsLookupFailed:
            return AIError.transport("找不到 \(urlError.failingURL?.host ?? "主机")，检查地址或网络")
        case .cannotConnectToHost, .networkConnectionLost, .notConnectedToInternet:
            return AIError.transport("网络连不上 \(urlError.failingURL?.host ?? "接口")")
        case .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateNotYetValid,
             .serverCertificateHasUnknownRoot, .secureConnectionFailed:
            return AIError.transport("HTTPS 证书校验没通过")
        default:
            return AIError.transport(urlError.localizedDescription)
        }
    }
}
