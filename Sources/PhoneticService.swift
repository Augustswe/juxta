import Foundation
import NaturalLanguage

struct PhoneticInfo: Equatable {
    let text: String
    let usPhonetic: String?
    let ukPhonetic: String?
    let usAudioURL: String?
    let ukAudioURL: String?
    let phoneticLine: String
    let sourceLabel: String

    var displaySummary: String {
        var parts: [String] = []
        if let us = usPhonetic, !us.isEmpty {
            parts.append("美 \(Self.wrapIPA(us))")
        }
        if let uk = ukPhonetic, !uk.isEmpty, uk != usPhonetic {
            parts.append("英 \(Self.wrapIPA(uk))")
        }
        if !parts.isEmpty {
            return parts.joined(separator: "  ")
        }
        return phoneticLine
    }

    static func wrapIPA(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("/") && trimmed.hasSuffix("/") {
            return trimmed
        }
        if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") {
            return trimmed
        }
        return "/\(trimmed)/"
    }
}

struct BilingualPhonetics: Equatable {
    let source: PhoneticInfo?
    let target: PhoneticInfo?
}

@MainActor
enum PhoneticService {
    private static var cache: [String: PhoneticInfo] = [:]
    private static var youdaoCache: [String: PhoneticInfo] = [:]

    static func cacheYoudaoEntry(
        query: String,
        usPhonetic: String?,
        ukPhonetic: String?,
        fallbackPhonetic: String?,
        usSpeech: String?,
        ukSpeech: String?,
        explains: [String]
    ) {
        let key = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !key.isEmpty else { return }
        let us = nonEmpty(usPhonetic) ?? nonEmpty(fallbackPhonetic)
        let uk = nonEmpty(ukPhonetic) ?? nonEmpty(fallbackPhonetic)
        guard us != nil || uk != nil else { return }
        let extra = explains.prefix(2).joined(separator: "；")
        let line = us ?? uk ?? ""
        youdaoCache[key] = PhoneticInfo(
            text: query,
            usPhonetic: us,
            ukPhonetic: uk,
            usAudioURL: nonEmpty(usSpeech),
            ukAudioURL: nonEmpty(ukSpeech),
            phoneticLine: extra.isEmpty ? line : "\(line) · \(extra)",
            sourceLabel: "有道词典"
        )
    }

    static func cachedYoudao(for text: String) -> PhoneticInfo? {
        let key = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return youdaoCache[key]
    }

    /// 自动为原文与译文同时生成音标/注音：先并行走免 Key 词典、有道缓存与本地转写，缺失的一侧自动用已配置的 AI 补全（<= 300 字）。
    static func lookupPair(
        sourceText: String,
        translatedText: String,
        sourceHint: TranslationLanguage?,
        targetHint: TranslationLanguage?
    ) async -> BilingualPhonetics {
        let src = sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
        let tgt = translatedText.trimmingCharacters(in: .whitespacesAndNewlines)
        async let srcFast = lookupAutomatic(text: src, languageHint: sourceHint)
        async let tgtFast = lookupAutomatic(text: tgt, languageHint: targetHint)
        var resolvedSrc = await srcFast
        var resolvedTgt = await tgtFast

        let needSrcAI = resolvedSrc == nil && !src.isEmpty && src.count <= 300
        let needTgtAI = resolvedTgt == nil && !tgt.isEmpty && tgt.count <= 300
        if needSrcAI || needTgtAI {
            let aiPair = await fetchAIPhoneticsPair(
                sourceText: needSrcAI ? src : nil,
                sourceLang: sourceHint,
                targetText: needTgtAI ? tgt : nil,
                targetLang: targetHint
            )
            if resolvedSrc == nil { resolvedSrc = aiPair.source }
            if resolvedTgt == nil { resolvedTgt = aiPair.target }
        }
        return BilingualPhonetics(source: resolvedSrc, target: resolvedTgt)
    }

    /// 识别驼峰词（例如 TranslationPanel -> Translation Panel），方便词典与注音识别。
    static func splitCamelCase(_ text: String) -> String {
        let scalars = Array(text.unicodeScalars)
        guard scalars.count >= 2 else { return text }
        var out = ""
        for i in scalars.indices {
            let cur = scalars[i]
            if i > 0 {
                let prev = scalars[i - 1]
                let prevLower = CharacterSet.lowercaseLetters.contains(prev)
                let curUpper = CharacterSet.uppercaseLetters.contains(cur)
                let nextLower = (i + 1 < scalars.count) && CharacterSet.lowercaseLetters.contains(scalars[i + 1])
                let prevUpper = CharacterSet.uppercaseLetters.contains(prev)
                if (prevLower && curUpper) || (prevUpper && curUpper && nextLower) {
                    out.append(" ")
                }
            }
            out.unicodeScalars.append(cur)
        }
        return out
    }

    /// 自动获取轻量音标/注音（只走免费/本地/已有缓存接口，不额外消耗 AI token）。
    static func lookupAutomatic(text: String, languageHint: TranslationLanguage?) async -> PhoneticInfo? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 160, !trimmed.contains("\n") else { return nil }

        if let youdao = cachedYoudao(for: trimmed) {
            return youdao
        }
        let detected = detectKind(text: trimmed, hint: languageHint)
        if let cached = cache["auto:\(detected):\(trimmed.lowercased())"] {
            return cached
        }

        if detected == "en", isShortEnglishLookup(trimmed) {
            if let dict = await fetchFreeDictionary(word: trimmed) {
                cache["auto:\(detected):\(trimmed.lowercased())"] = dict
                return dict
            }
            // 如果是驼峰拼接词（例如 TranslationPanel），拆词查词典组合 IPA
            let split = splitCamelCase(trimmed)
            if split != trimmed {
                let parts = split.split(whereSeparator: { $0.isWhitespace }).map(String.init)
                if parts.count >= 2 && parts.count <= 3 {
                    var usParts: [String] = []
                    var ukParts: [String] = []
                    for part in parts {
                        if let p = await fetchFreeDictionary(word: part) {
                            let us = p.usPhonetic ?? p.phoneticLine
                            let uk = p.ukPhonetic ?? us
                            if !us.isEmpty { usParts.append(us.trimmingCharacters(in: CharacterSet(charactersIn: "/[]"))) }
                            if !uk.isEmpty { ukParts.append(uk.trimmingCharacters(in: CharacterSet(charactersIn: "/[]"))) }
                        } else {
                            usParts.removeAll()
                            break
                        }
                    }
                    if usParts.count == parts.count {
                        let usJoined = "/\(usParts.joined(separator: " "))/"
                        let ukJoined = "/\(ukParts.joined(separator: " "))/"
                        let info = PhoneticInfo(
                            text: trimmed,
                            usPhonetic: usJoined,
                            ukPhonetic: ukJoined,
                            usAudioURL: nil,
                            ukAudioURL: nil,
                            phoneticLine: usJoined,
                            sourceLabel: "词典"
                        )
                        cache["auto:\(detected):\(trimmed.lowercased())"] = info
                        return info
                    }
                }
            }
            return nil
        }

        if let local = offlineTransliteration(text: trimmed, lang: detected) {
            cache["auto:\(detected):\(trimmed.lowercased())"] = local
            return local
        }

        if let azure = await fetchAzureTransliterateIfAvailable(text: trimmed, lang: detected) {
            cache["auto:\(detected):\(trimmed.lowercased())"] = azure
            return azure
        }

        return nil
    }

    private static func activeAIEndpoint() -> (endpoint: AIEndpoint, allowHTTP: Bool)? {
        if let backend = TranslationSettings.activeBackend {
            switch backend {
            case .openAI(let ep, let http, _):
                return (ep, http)
            case .machine:
                break
            }
        }
        if AISettings.isConfigured {
            return (AISettings.endpoint, AISettings.allowHTTP)
        }
        return nil
    }

    private static func fetchAIPhoneticsPair(
        sourceText: String?,
        sourceLang: TranslationLanguage?,
        targetText: String?,
        targetLang: TranslationLanguage?
    ) async -> BilingualPhonetics {
        guard let (endpoint, allowHTTP) = activeAIEndpoint() else {
            return BilingualPhonetics(source: nil, target: nil)
        }
        let srcKey = sourceText.map { "ai:\(detectKind(text: $0, hint: sourceLang)):\($0.lowercased())" }
        let tgtKey = targetText.map { "ai:\(detectKind(text: $0, hint: targetLang)):\($0.lowercased())" }
        let cachedSrc = srcKey.flatMap { cache[$0] }
        let cachedTgt = tgtKey.flatMap { cache[$0] }
        let querySrc = cachedSrc == nil ? sourceText : nil
        let queryTgt = cachedTgt == nil ? targetText : nil
        if querySrc == nil && queryTgt == nil {
            return BilingualPhonetics(source: cachedSrc, target: cachedTgt)
        }

        var lines: [String] = []
        if let querySrc {
            lines.append("SOURCE (\(sourceLang?.title ?? detectKind(text: querySrc, hint: nil))): \(querySrc)")
        }
        if let queryTgt {
            lines.append("TARGET (\(targetLang?.title ?? detectKind(text: queryTgt, hint: nil))): \(queryTgt)")
        }
        let prompt = """
你是语音学与词典助手。请严格只输出一行合法 JSON（不要 Markdown 代码块、不要额外文字），字段为 {"source":"...","target":"..."}（未提供的那一项设为空字符串 ""）。
规则：
- 英文（含单词、驼峰复合词如 TranslationPanel、短语或句子）：给出美式/英式 IPA 音标（例如 "/trænsˈleɪʃən ˈpænəl/"；单个英文词若有显著英美差异可写 "美 /.../  英 /.../"）。
- 中文：给出带声调汉语拼音（例如 "fān yì miàn bǎn"）。
- 日语：给出假名与罗马音（例如 "ほんやく · honyaku"）。
- 其他语言：给出标准罗马音或 IPA 音标。
"""
        do {
            let reply = try await AIClient.complete(
                endpoint: endpoint,
                messages: [
                    .system(prompt),
                    .user([.text(lines.joined(separator: "\n"))]),
                ],
                allowHTTP: allowHTTP
            )
            let parsed = parsePhoneticJSON(reply)
            var outSrc = cachedSrc
            var outTgt = cachedTgt
            if let querySrc, let s = nonEmpty(parsed.source) {
                let kind = detectKind(text: querySrc, hint: sourceLang)
                let label = (kind == "zh-Hans" || kind == "zh-Hant" || kind == "zh") ? "拼音" : "音标"
                let info = PhoneticInfo(
                    text: querySrc,
                    usPhonetic: nil,
                    ukPhonetic: nil,
                    usAudioURL: nil,
                    ukAudioURL: nil,
                    phoneticLine: s,
                    sourceLabel: label
                )
                if let srcKey { cache[srcKey] = info }
                outSrc = info
            }
            if let queryTgt, let t = nonEmpty(parsed.target) {
                let kind = detectKind(text: queryTgt, hint: targetLang)
                let label = (kind == "zh-Hans" || kind == "zh-Hant" || kind == "zh") ? "拼音" : "音标"
                let info = PhoneticInfo(
                    text: queryTgt,
                    usPhonetic: nil,
                    ukPhonetic: nil,
                    usAudioURL: nil,
                    ukAudioURL: nil,
                    phoneticLine: t,
                    sourceLabel: label
                )
                if let tgtKey { cache[tgtKey] = info }
                outTgt = info
            }
            return BilingualPhonetics(source: outSrc, target: outTgt)
        } catch {
            return BilingualPhonetics(source: cachedSrc, target: cachedTgt)
        }
    }

    private static func parsePhoneticJSON(_ raw: String) -> (source: String?, target: String?) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let start = trimmed.firstIndex(of: "{"),
              let end = trimmed.lastIndex(of: "}"),
              start <= end,
              let data = String(trimmed[start...end]).data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (nil, nil)
        }
        return (obj["source"] as? String, obj["target"] as? String)
    }

    /// 主动查音标/注音：先走免费/本地途径，不足时（如英文整句）用已配 AI 或 Azure 补全。
    static func lookupExplicit(text: String, languageHint: TranslationLanguage?) async throws -> PhoneticInfo? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        if let auto = await lookupAutomatic(text: trimmed, languageHint: languageHint) {
            return auto
        }

        let detected = detectKind(text: trimmed, hint: languageHint)
        let cacheKey = "explicit:\(detected):\(trimmed.lowercased())"
        if let cached = cache[cacheKey] {
            return cached
        }

        if let azure = await fetchAzureTransliterateIfAvailable(text: trimmed, lang: detected) {
            cache[cacheKey] = azure
            return azure
        }

        if let backend = TranslationSettings.activeBackend {
            let endpoint: AIEndpoint
            let allowHTTP: Bool
            switch backend {
            case .openAI(let ep, let http, _):
                endpoint = ep
                allowHTTP = http
            case .machine:
                if AISettings.isConfigured {
                    endpoint = AISettings.endpoint
                    allowHTTP = AISettings.allowHTTP
                } else {
                    return offlineTransliteration(text: trimmed, lang: detected)
                }
            }
            let limited = trimmed.count > 400 ? String(trimmed.prefix(400)) : trimmed
            let prompt = "你是语音学与词典助手。请只返回一段单行纯文本注音，不要解释、不要Markdown。如果是英文单词给出美式/英式IPA（例如 美 /.../ 英 /.../）；如果是英文句子给出简化IPA或重读音标；如果是中文给带声调拼音；如果是日语给平假名和罗马音；其他语言给出标准罗马音或IPA。"
            let reply = try await AIClient.complete(
                endpoint: endpoint,
                messages: [
                    .system(prompt),
                    .user([.text("语言提示：\(languageHint?.title ?? detected)\n文本：\(limited)")]),
                ],
                allowHTTP: allowHTTP
            )
            let cleaned = reply.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "\n", with: " ")
            if !cleaned.isEmpty {
                let info = PhoneticInfo(
                    text: trimmed,
                    usPhonetic: nil,
                    ukPhonetic: nil,
                    usAudioURL: nil,
                    ukAudioURL: nil,
                    phoneticLine: cleaned,
                    sourceLabel: "AI 音标"
                )
                cache[cacheKey] = info
                return info
            }
        }
        return nil
    }

    static func isShortEnglishLookup(_ text: String) -> Bool {
        let words = text.split(whereSeparator: { $0.isWhitespace })
        guard !words.isEmpty, words.count <= 3, text.count <= 48 else { return false }
        return text.unicodeScalars.allSatisfy { scalar in
            (scalar.value >= 65 && scalar.value <= 90)
                || (scalar.value >= 97 && scalar.value <= 122)
                || scalar == " " || scalar == "-" || scalar == "'" || scalar == "’"
        }
    }

    static func detectKind(text: String, hint: TranslationLanguage?) -> String {
        if let hint, !hint.id.hasPrefix("custom:") {
            return hint.id
        }
        let sample = splitCamelCase(text)
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(sample)
        if let lang = recognizer.dominantLanguage {
            switch lang {
            case .simplifiedChinese: return "zh-Hans"
            case .traditionalChinese: return "zh-Hant"
            case .english: return "en"
            case .japanese: return "ja"
            case .korean: return "ko"
            case .russian: return "ru"
            case .arabic: return "ar"
            case .thai: return "th"
            case .greek: return "el"
            default: break
            }
        }
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x3040...0x30FF, 0x31F0...0x31FF: return "ja"
            case 0xAC00...0xD7AF, 0x1100...0x11FF: return "ko"
            case 0x4E00...0x9FFF: return "zh-Hans"
            case 0x0400...0x04FF: return "ru"
            case 0x0600...0x06FF: return "ar"
            case 0x0E00...0x0E7F: return "th"
            default: break
            }
        }
        return "en"
    }

    // MARK: - Free Dictionary API (English IPA & real audio)

    private static func fetchFreeDictionary(word: String) async -> PhoneticInfo? {
        let cleaned = word.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)).lowercased()
        guard !cleaned.isEmpty else { return nil }
        guard let encoded = cleaned.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "https://api.dictionaryapi.dev/api/v2/entries/en/\(encoded)") else {
            return nil
        }
        var req = URLRequest(url: url, timeoutInterval: 6)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return nil }
            guard let arr = try JSONSerialization.jsonObject(with: data) as? [[String: Any]],
                  let first = arr.first else { return nil }

            var usIPA: String?
            var ukIPA: String?
            var fallbackIPA = nonEmpty(first["phonetic"] as? String)
            var usAudio: String?
            var ukAudio: String?

            if let phonetics = first["phonetics"] as? [[String: Any]] {
                for item in phonetics {
                    let text = nonEmpty(item["text"] as? String)
                    let rawAudio = nonEmpty(item["audio"] as? String)
                    let audio = rawAudio.map { $0.hasPrefix("//") ? "https:\($0)" : $0 }
                    let lowerAudio = audio?.lowercased() ?? ""
                    if lowerAudio.contains("-us") || lowerAudio.contains("_us") {
                        if usIPA == nil { usIPA = text }
                        if usAudio == nil { usAudio = audio }
                    } else if lowerAudio.contains("-uk") || lowerAudio.contains("-gb") || lowerAudio.contains("_uk") {
                        if ukIPA == nil { ukIPA = text }
                        if ukAudio == nil { ukAudio = audio }
                    } else {
                        if fallbackIPA == nil { fallbackIPA = text }
                        if usAudio == nil, audio != nil { usAudio = audio }
                    }
                }
            }

            if usIPA == nil { usIPA = fallbackIPA }
            if ukIPA == nil { ukIPA = fallbackIPA }
            guard usIPA != nil || ukIPA != nil || usAudio != nil || ukAudio != nil else { return nil }

            return PhoneticInfo(
                text: cleaned,
                usPhonetic: usIPA,
                ukPhonetic: ukIPA,
                usAudioURL: usAudio,
                ukAudioURL: ukAudio,
                phoneticLine: usIPA ?? ukIPA ?? "",
                sourceLabel: "词典"
            )
        } catch {
            return nil
        }
    }

    // MARK: - macOS Offline Transliteration (Pinyin / Romaji / Romanization)

    private static func offlineTransliteration(text: String, lang: String) -> PhoneticInfo? {
        guard !text.isEmpty, text.count <= 120 else { return nil }
        switch lang {
        case "zh-Hans", "zh-Hant", "zh":
            let mutable = NSMutableString(string: text)
            guard CFStringTransform(mutable, nil, kCFStringTransformMandarinLatin, false) else { return nil }
            let result = (mutable as String).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !result.isEmpty, result != text else { return nil }
            return PhoneticInfo(
                text: text,
                usPhonetic: nil,
                ukPhonetic: nil,
                usAudioURL: nil,
                ukAudioURL: nil,
                phoneticLine: result,
                sourceLabel: "拼音"
            )
        case "ja":
            let romaji = japaneseRomaji(text)
            guard !romaji.isEmpty, romaji != text else { return nil }
            let kana = NSMutableString(string: romaji)
            CFStringTransform(kana, nil, kCFStringTransformLatinHiragana, false)
            let kanaStr = (kana as String).trimmingCharacters(in: .whitespacesAndNewlines)
            let line = (!kanaStr.isEmpty && kanaStr != text && kanaStr != romaji) ? "\(kanaStr) · \(romaji)" : romaji
            return PhoneticInfo(
                text: text,
                usPhonetic: nil,
                ukPhonetic: nil,
                usAudioURL: nil,
                ukAudioURL: nil,
                phoneticLine: line,
                sourceLabel: "假名/罗马音"
            )
        case "ko", "ru", "uk", "bg", "sr", "ar", "he", "th", "el":
            let mutable = NSMutableString(string: text)
            guard CFStringTransform(mutable, nil, kCFStringTransformToLatin, false) else { return nil }
            let result = (mutable as String).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !result.isEmpty, result != text else { return nil }
            return PhoneticInfo(
                text: text,
                usPhonetic: nil,
                ukPhonetic: nil,
                usAudioURL: nil,
                ukAudioURL: nil,
                phoneticLine: result,
                sourceLabel: "注音"
            )
        default:
            return nil
        }
    }

    private static func japaneseRomaji(_ text: String) -> String {
        let cfText = text as CFString
        let range = CFRange(location: 0, length: CFStringGetLength(cfText))
        let locale = CFLocaleCreate(nil, CFLocaleIdentifier("ja" as CFString))
        guard let tokenizer = CFStringTokenizerCreate(nil, cfText, range, kCFStringTokenizerUnitWord, locale) else {
            return ""
        }
        var parts: [String] = []
        var tokenType = CFStringTokenizerAdvanceToNextToken(tokenizer)
        while tokenType != [] {
            let tokenRange = CFStringTokenizerGetCurrentTokenRange(tokenizer)
            let substring = CFStringCreateWithSubstring(nil, cfText, tokenRange) as String? ?? ""
            if let attr = CFStringTokenizerCopyCurrentTokenAttribute(tokenizer, kCFStringTokenizerAttributeLatinTranscription) as? String,
               !attr.isEmpty {
                parts.append(attr)
            } else {
                let trimmed = substring.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    let mutable = NSMutableString(string: trimmed)
                    CFStringTransform(mutable, nil, kCFStringTransformToLatin, false)
                    parts.append(mutable as String)
                }
            }
            tokenType = CFStringTokenizerAdvanceToNextToken(tokenizer)
        }
        return parts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Azure Transliterate

    private static func fetchAzureTransliterateIfAvailable(text: String, lang: String) async -> PhoneticInfo? {
        guard TranslationSettings.enabled, TranslationSettings.provider == .azure else { return nil }
        let cfg = TranslationSettings.config
        guard cfg.isConfigured else { return nil }
        let scriptPair: (language: String, fromScript: String)? = switch lang {
        case "zh-Hans": ("zh-Hans", "Hans")
        case "zh-Hant": ("zh-Hant", "Hant")
        case "ja": ("ja", "Jpan")
        case "ko": ("ko", "Kore")
        case "ru": ("ru", "Cyrl")
        case "uk": ("uk", "Cyrl")
        case "bg": ("bg", "Cyrl")
        case "th": ("th", "Thai")
        case "ar": ("ar", "Arab")
        case "el": ("el", "Grek")
        case "hi": ("hi", "Deva")
        default: nil
        }
        guard let pair = scriptPair else { return nil }
        let rawBase = cfg.baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = rawBase.isEmpty ? TranslationProviderKind.azure.defaultBaseURL : rawBase
        let normalized = base.contains("://") ? base : "https://\(base)"
        guard var urlComps = URLComponents(string: normalized) else { return nil }
        var path = urlComps.path
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        if path.lowercased().hasSuffix("/translate") {
            path = String(path.dropLast("/translate".count))
        }
        urlComps.path = (path == "/" ? "" : path) + "/transliterate"
        var query = urlComps.queryItems ?? []
        if !query.contains(where: { $0.name.lowercased() == "api-version" }) {
            query.append(URLQueryItem(name: "api-version", value: "3.0"))
        }
        query.append(contentsOf: [
            URLQueryItem(name: "language", value: pair.language),
            URLQueryItem(name: "fromScript", value: pair.fromScript),
            URLQueryItem(name: "toScript", value: "Latn"),
        ])
        urlComps.queryItems = query
        guard let url = urlComps.url else { return nil }

        var req = URLRequest(url: url, timeoutInterval: 8)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(cfg.apiKey, forHTTPHeaderField: "Ocp-Apim-Subscription-Key")
        if !cfg.secretOrRegion.isEmpty {
            req.setValue(cfg.secretOrRegion, forHTTPHeaderField: "Ocp-Apim-Subscription-Region")
        }
        req.httpBody = try? JSONSerialization.data(withJSONObject: [["Text": text]])
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode),
                  let arr = try JSONSerialization.jsonObject(with: data) as? [[String: Any]],
                  let translit = arr.first?["text"] as? String else { return nil }
            let clean = translit.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty, clean != text else { return nil }
            return PhoneticInfo(
                text: text,
                usPhonetic: nil,
                ukPhonetic: nil,
                usAudioURL: nil,
                ukAudioURL: nil,
                phoneticLine: clean,
                sourceLabel: "Azure 注音"
            )
        } catch {
            return nil
        }
    }

    private static func nonEmpty(_ s: String?) -> String? {
        guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
        return t
    }
}
