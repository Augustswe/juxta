import Foundation

/// 翻译面板和截图内嵌翻译共用的语言目录。源语言和目标语言都可以直接输入自定义语言名。
struct TranslationLanguage: Equatable {
    let id: String
    let title: String
    let prompt: String

    static let autoTitle = "自动检测"
    static let autoTargetTitle = "自动（中英互译）"
    static let defaultTargetID = "zh-Hans"

    static let all: [TranslationLanguage] = [
        TranslationLanguage(id: "zh-Hans", title: "简体中文", prompt: "简体中文（Simplified Chinese）"),
        TranslationLanguage(id: "zh-Hant", title: "繁體中文", prompt: "繁體中文（Traditional Chinese）"),
        TranslationLanguage(id: "en", title: "英语（English）", prompt: "English"),
        TranslationLanguage(id: "ja", title: "日语（日本語）", prompt: "日本語（Japanese）"),
        TranslationLanguage(id: "ko", title: "韩语（한국어）", prompt: "한국어（Korean）"),
        TranslationLanguage(id: "fr", title: "法语（Français）", prompt: "Français（French）"),
        TranslationLanguage(id: "de", title: "德语（Deutsch）", prompt: "Deutsch（German）"),
        TranslationLanguage(id: "es", title: "西班牙语（Español）", prompt: "Español（Spanish）"),
        TranslationLanguage(id: "pt", title: "葡萄牙语（Português）", prompt: "Português（Portuguese）"),
        TranslationLanguage(id: "it", title: "意大利语（Italiano）", prompt: "Italiano（Italian）"),
        TranslationLanguage(id: "ru", title: "俄语（Русский）", prompt: "Русский（Russian）"),
        TranslationLanguage(id: "uk", title: "乌克兰语（Українська）", prompt: "Українська（Ukrainian）"),
        TranslationLanguage(id: "ar", title: "阿拉伯语（العربية）", prompt: "العربية（Arabic）"),
        TranslationLanguage(id: "he", title: "希伯来语（עברית）", prompt: "עברית（Hebrew）"),
        TranslationLanguage(id: "fa", title: "波斯语（فارسی）", prompt: "فارسی（Persian）"),
        TranslationLanguage(id: "ur", title: "乌尔都语（اردو）", prompt: "اردو（Urdu）"),
        TranslationLanguage(id: "tr", title: "土耳其语（Türkçe）", prompt: "Türkçe（Turkish）"),
        TranslationLanguage(id: "nl", title: "荷兰语（Nederlands）", prompt: "Nederlands（Dutch）"),
        TranslationLanguage(id: "pl", title: "波兰语（Polski）", prompt: "Polski（Polish）"),
        TranslationLanguage(id: "cs", title: "捷克语（Čeština）", prompt: "Čeština（Czech）"),
        TranslationLanguage(id: "sk", title: "斯洛伐克语（Slovenčina）", prompt: "Slovenčina（Slovak）"),
        TranslationLanguage(id: "sv", title: "瑞典语（Svenska）", prompt: "Svenska（Swedish）"),
        TranslationLanguage(id: "no", title: "挪威语（Norsk）", prompt: "Norsk（Norwegian）"),
        TranslationLanguage(id: "da", title: "丹麦语（Dansk）", prompt: "Dansk（Danish）"),
        TranslationLanguage(id: "fi", title: "芬兰语（Suomi）", prompt: "Suomi（Finnish）"),
        TranslationLanguage(id: "is", title: "冰岛语（Íslenska）", prompt: "Íslenska（Icelandic）"),
        TranslationLanguage(id: "el", title: "希腊语（Ελληνικά）", prompt: "Ελληνικά（Greek）"),
        TranslationLanguage(id: "hu", title: "匈牙利语（Magyar）", prompt: "Magyar（Hungarian）"),
        TranslationLanguage(id: "ro", title: "罗马尼亚语（Română）", prompt: "Română（Romanian）"),
        TranslationLanguage(id: "bg", title: "保加利亚语（Български）", prompt: "Български（Bulgarian）"),
        TranslationLanguage(id: "sr", title: "塞尔维亚语（Српски）", prompt: "Српски（Serbian）"),
        TranslationLanguage(id: "hr", title: "克罗地亚语（Hrvatski）", prompt: "Hrvatski（Croatian）"),
        TranslationLanguage(id: "sl", title: "斯洛文尼亚语（Slovenščina）", prompt: "Slovenščina（Slovenian）"),
        TranslationLanguage(id: "lt", title: "立陶宛语（Lietuvių）", prompt: "Lietuvių（Lithuanian）"),
        TranslationLanguage(id: "lv", title: "拉脱维亚语（Latviešu）", prompt: "Latviešu（Latvian）"),
        TranslationLanguage(id: "et", title: "爱沙尼亚语（Eesti）", prompt: "Eesti（Estonian）"),
        TranslationLanguage(id: "th", title: "泰语（ไทย）", prompt: "ไทย（Thai）"),
        TranslationLanguage(id: "vi", title: "越南语（Tiếng Việt）", prompt: "Tiếng Việt（Vietnamese）"),
        TranslationLanguage(id: "id", title: "印尼语（Bahasa Indonesia）", prompt: "Bahasa Indonesia（Indonesian）"),
        TranslationLanguage(id: "ms", title: "马来语（Bahasa Melayu）", prompt: "Bahasa Melayu（Malay）"),
        TranslationLanguage(id: "fil", title: "菲律宾语（Filipino）", prompt: "Filipino（Tagalog）"),
        TranslationLanguage(id: "hi", title: "印地语（हिन्दी）", prompt: "हिन्दी（Hindi）"),
        TranslationLanguage(id: "bn", title: "孟加拉语（বাংলা）", prompt: "বাংলা（Bengali）"),
        TranslationLanguage(id: "ta", title: "泰米尔语（தமிழ்）", prompt: "தமிழ்（Tamil）"),
        TranslationLanguage(id: "te", title: "泰卢固语（తెలుగు）", prompt: "తెలుగు（Telugu）"),
        TranslationLanguage(id: "kn", title: "卡纳达语（ಕನ್ನಡ）", prompt: "ಕನ್ನಡ（Kannada）"),
        TranslationLanguage(id: "ml", title: "马拉雅拉姆语（മലയാളം）", prompt: "മലയാളം（Malayalam）"),
        TranslationLanguage(id: "gu", title: "古吉拉特语（ગુજરાતી）", prompt: "ગુજરાતી（Gujarati）"),
        TranslationLanguage(id: "pa", title: "旁遮普语（ਪੰਜਾਬੀ）", prompt: "ਪੰਜਾਬੀ（Punjabi）"),
        TranslationLanguage(id: "mr", title: "马拉地语（मराठी）", prompt: "मराठी（Marathi）"),
        TranslationLanguage(id: "ne", title: "尼泊尔语（नेपाली）", prompt: "नेपाली（Nepali）"),
        TranslationLanguage(id: "si", title: "僧伽罗语（සිංහල）", prompt: "සිංහල（Sinhala）"),
        TranslationLanguage(id: "my", title: "缅甸语（မြန်မာ）", prompt: "မြန်မာ（Burmese）"),
        TranslationLanguage(id: "km", title: "高棉语（ខ្មែរ）", prompt: "ខ្មែរ（Khmer）"),
        TranslationLanguage(id: "lo", title: "老挝语（ລາວ）", prompt: "ລາວ（Lao）"),
        TranslationLanguage(id: "mn", title: "蒙古语（Монгол）", prompt: "Монгол（Mongolian）"),
        TranslationLanguage(id: "kk", title: "哈萨克语（Қазақша）", prompt: "Қазақша（Kazakh）"),
        TranslationLanguage(id: "ka", title: "格鲁吉亚语（ქართული）", prompt: "ქართული（Georgian）"),
        TranslationLanguage(id: "hy", title: "亚美尼亚语（Հայերեն）", prompt: "Հայերեն（Armenian）"),
        TranslationLanguage(id: "az", title: "阿塞拜疆语（Azərbaycan）", prompt: "Azərbaycan（Azerbaijani）"),
        TranslationLanguage(id: "uz", title: "乌兹别克语（Oʻzbek）", prompt: "Oʻzbek（Uzbek）"),
        TranslationLanguage(id: "sw", title: "斯瓦希里语（Kiswahili）", prompt: "Kiswahili（Swahili）"),
        TranslationLanguage(id: "af", title: "南非荷兰语（Afrikaans）", prompt: "Afrikaans"),
        TranslationLanguage(id: "ca", title: "加泰罗尼亚语（Català）", prompt: "Català（Catalan）"),
        TranslationLanguage(id: "gl", title: "加利西亚语（Galego）", prompt: "Galego（Galician）"),
        TranslationLanguage(id: "eu", title: "巴斯克语（Euskara）", prompt: "Euskara（Basque）"),
        TranslationLanguage(id: "ga", title: "爱尔兰语（Gaeilge）", prompt: "Gaeilge（Irish）"),
        TranslationLanguage(id: "cy", title: "威尔士语（Cymraeg）", prompt: "Cymraeg（Welsh）"),
        TranslationLanguage(id: "la", title: "拉丁语（Latina）", prompt: "Latina（Latin）"),
        TranslationLanguage(id: "eo", title: "世界语（Esperanto）", prompt: "Esperanto"),
    ]

    static var sourceTitles: [String] { [autoTitle] + all.map(\.title) }
    static var targetTitles: [String] { [autoTargetTitle] + all.map(\.title) }

    static func resolve(title: String) -> TranslationLanguage? {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != autoTitle, trimmed != autoTargetTitle else { return nil }
        if let found = all.first(where: { $0.title == trimmed || $0.id == trimmed || $0.prompt == trimmed }) {
            return found
        }
        return TranslationLanguage(id: "custom:\(trimmed)", title: trimmed, prompt: trimmed)
    }

    static var savedSourceTitle: String {
        get { UserDefaults.standard.string(forKey: "translationSourceTitle") ?? autoTitle }
        set { UserDefaults.standard.set(newValue, forKey: "translationSourceTitle") }
    }

    static var savedSource: TranslationLanguage? {
        resolve(title: savedSourceTitle)
    }

    static var savedTargetTitle: String {
        get { UserDefaults.standard.string(forKey: "translationTargetTitle") ?? autoTargetTitle }
        set { UserDefaults.standard.set(newValue, forKey: "translationTargetTitle") }
    }

    static var isAutoTarget: Bool {
        savedTargetTitle == autoTargetTitle
    }

    static var savedTarget: TranslationLanguage {
        get {
            if let resolved = resolve(title: savedTargetTitle) {
                return resolved
            }
            return all.first { $0.id == defaultTargetID } ?? all[0]
        }
        set {
            savedTargetTitle = newValue.title
        }
    }

    static func effectiveTarget(for inputText: String) -> TranslationLanguage {
        if !isAutoTarget, let explicit = resolve(title: savedTargetTitle) {
            return explicit
        }
        if containsChineseWithoutKana(inputText) {
            return all.first { $0.id == "en" } ?? savedTarget
        }
        return all.first { $0.id == defaultTargetID } ?? savedTarget
    }

    static func containsChineseWithoutKana(_ text: String) -> Bool {
        var hasHan = false
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x3040...0x30FF, 0x31F0...0x31FF:
                return false
            case 0x4E00...0x9FFF, 0x3400...0x4DBF:
                hasHan = true
            default:
                break
            }
        }
        return hasHan
    }
}

enum TranslationFormat: String, CaseIterable {
    case auto
    case plain
    case markdown
    case html

    var title: String {
        switch self {
        case .auto: return "自动检测格式"
        case .plain: return "纯文本"
        case .markdown: return "Markdown"
        case .html: return "HTML"
        }
    }

    var fileExtension: String {
        switch self {
        case .markdown: return "md"
        case .html: return "html"
        default: return "txt"
        }
    }

    static func detect(_ text: String) -> TranslationFormat {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .plain }
        let lower = trimmed.lowercased()
        if lower.hasPrefix("<!doctype html") || lower.hasPrefix("<html") || lower.contains("<body") {
            return .html
        }
        let htmlPattern = #"</?(p|div|span|br|h[1-6]|ul|ol|li|table|thead|tbody|tr|td|th|a|img|strong|em|b|i|section|article|blockquote|pre|code|html|head|body|title|style|script)(\s[^>]*)?/?>"#
        if matches(htmlPattern, in: trimmed, options: [.caseInsensitive]).count >= 2 {
            return .html
        }
        let markdownPatterns = [
            #"(?m)^#{1,6}\s"#,
            #"(?m)^\s*[-*+]\s+"#,
            #"(?m)^\s*\d+\.\s+"#,
            #"(?m)^>\s"#,
            #"```|~~~"#,
            #"(?m)^\s*\|?\s*:?-{3,}"#,
            #"\[[^\]]+\]\([^)]+\)"#,
            #"\*\*[^*]+\*\*"#,
        ]
        if markdownPatterns.contains(where: { !matches($0, in: trimmed).isEmpty }) {
            return .markdown
        }
        return .plain
    }

    private static func matches(_ pattern: String, in text: String, options: NSRegularExpression.Options = []) -> [NSTextCheckingResult] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return [] }
        return regex.matches(in: text, range: NSRange(location: 0, length: (text as NSString).length))
    }
}
