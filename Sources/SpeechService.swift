import AVFoundation
import Foundation
import NaturalLanguage

enum SpeechRole: Equatable {
    case none
    case panelSource
    case panelTarget
    case panelSourcePhoneticUS
    case panelSourcePhoneticUK
    case panelPhoneticUS
    case panelPhoneticUK
    case panelSelection
    case editorBubble
}

enum EnglishAccent: String, CaseIterable {
    case us = "en-US"
    case uk = "en-GB"

    var title: String {
        switch self {
        case .us: return "美音 (en-US)"
        case .uk: return "英音 (en-GB)"
        }
    }
}

@MainActor
final class SpeechService: NSObject, AVSpeechSynthesizerDelegate, AVAudioPlayerDelegate {
    static let shared = SpeechService()

    private static let rateKey = "speechPlaybackRate"
    private static let accentKey = "speechEnglishAccent"

    static var savedRate: Float {
        get {
            let v = UserDefaults.standard.float(forKey: rateKey)
            return v > 0 ? min(max(v, 0.7), 1.4) : 1.0
        }
        set {
            UserDefaults.standard.set(min(max(newValue, 0.7), 1.4), forKey: rateKey)
        }
    }

    static var englishAccent: EnglishAccent {
        get {
            EnglishAccent(rawValue: UserDefaults.standard.string(forKey: accentKey) ?? "") ?? .us
        }
        set {
            UserDefaults.standard.set(newValue.rawValue, forKey: accentKey)
        }
    }

    private let synthesizer = AVSpeechSynthesizer()
    private var activeUtterance: AVSpeechUtterance?
    private var audioPlayer: AVAudioPlayer?
    private var audioTask: Task<Void, Never>?
    private var audioCache: [String: Data] = [:]
    private(set) var activeRole: SpeechRole = .none
    private(set) var activeText: String = ""
    private var playbackID = 0
    var onStateChange: (() -> Void)?

    private override init() {
        super.init()
        synthesizer.delegate = self
    }

    var isSpeaking: Bool {
        activeRole != .none
    }

    func toggle(
        text: String,
        language: TranslationLanguage?,
        role: SpeechRole,
        preferredAudioURL: String? = nil,
        accentOverride: EnglishAccent? = nil
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if activeRole == role && (role != .panelSelection || activeText == trimmed) {
            stop()
            return
        }
        speak(
            text: text,
            language: language,
            role: role,
            preferredAudioURL: preferredAudioURL,
            accentOverride: accentOverride
        )
    }

    func speak(
        text: String,
        language: TranslationLanguage?,
        role: SpeechRole,
        preferredAudioURL: String? = nil,
        accentOverride: EnglishAccent? = nil
    ) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        stopInternal(notify: false)
        playbackID += 1
        let currentID = playbackID
        activeRole = role
        activeText = trimmed
        onStateChange?()

        if let urlText = preferredAudioURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           !urlText.isEmpty,
           let url = URL(string: urlText) {
            if let cached = audioCache[url.absoluteString] {
                if playAudioData(cached, id: currentID) {
                    return
                }
            }
            audioTask = Task { @MainActor [weak self] in
                guard let self else { return }
                do {
                    var req = URLRequest(url: url, timeoutInterval: 8)
                    req.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
                    let (data, resp) = try await URLSession.shared.data(for: req)
                    guard !Task.isCancelled, currentID == self.playbackID else { return }
                    if let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode), !data.isEmpty {
                        if self.audioCache.count > 40 {
                            self.audioCache.removeAll()
                        }
                        self.audioCache[url.absoluteString] = data
                        if self.playAudioData(data, id: currentID) {
                            return
                        }
                    }
                } catch {
                    // 回退到系统原生 TTS
                }
                guard !Task.isCancelled, currentID == self.playbackID else { return }
                self.speakWithSystem(text: trimmed, language: language, accentOverride: accentOverride)
            }
            return
        }

        speakWithSystem(text: trimmed, language: language, accentOverride: accentOverride)
    }

    func stop() {
        stopInternal(notify: true)
    }

    private func stopInternal(notify: Bool) {
        playbackID += 1
        audioTask?.cancel()
        audioTask = nil
        activeUtterance = nil
        if let player = audioPlayer {
            player.delegate = nil
            player.stop()
            audioPlayer = nil
        }
        if synthesizer.isSpeaking || synthesizer.isPaused {
            synthesizer.stopSpeaking(at: .immediate)
        }
        let changed = activeRole != .none
        activeRole = .none
        activeText = ""
        if notify && changed {
            onStateChange?()
        }
    }

    private func playAudioData(_ data: Data, id: Int) -> Bool {
        guard id == playbackID else { return false }
        do {
            let player = try AVAudioPlayer(data: data)
            player.delegate = self
            player.enableRate = true
            player.rate = Self.savedRate
            player.prepareToPlay()
            guard player.play() else { return false }
            audioPlayer = player
            return true
        } catch {
            return false
        }
    }

    private func speakWithSystem(text: String, language: TranslationLanguage?, accentOverride: EnglishAccent?) {
        let locale = Self.resolveLocale(for: text, language: language, accentOverride: accentOverride)
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: locale)
            ?? AVSpeechSynthesisVoice(language: String(locale.prefix(2)))
        let multiplier = Self.savedRate
        utterance.rate = min(max(AVSpeechUtteranceDefaultSpeechRate * multiplier, AVSpeechUtteranceMinimumSpeechRate), AVSpeechUtteranceMaximumSpeechRate)
        activeUtterance = utterance
        synthesizer.speak(utterance)
    }

    static func resolveLocale(for text: String, language: TranslationLanguage?, accentOverride: EnglishAccent? = nil) -> String {
        if let accentOverride {
            return accentOverride.rawValue
        }
        if let language, !language.id.hasPrefix("custom:") {
            return localeCode(for: language.id)
        }
        if let detected = detectLocale(for: text) {
            return detected
        }
        return englishAccent.rawValue
    }

    static func detectLocale(for text: String) -> String? {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        if let lang = recognizer.dominantLanguage {
            switch lang {
            case .simplifiedChinese: return "zh-CN"
            case .traditionalChinese: return "zh-TW"
            case .english: return englishAccent.rawValue
            case .japanese: return "ja-JP"
            case .korean: return "ko-KR"
            case .french: return "fr-FR"
            case .german: return "de-DE"
            case .spanish: return "es-ES"
            case .portuguese: return "pt-PT"
            case .italian: return "it-IT"
            case .russian: return "ru-RU"
            case .arabic: return "ar-SA"
            case .thai: return "th-TH"
            case .vietnamese: return "vi-VN"
            case .dutch: return "nl-NL"
            case .polish: return "pl-PL"
            case .turkish: return "tr-TR"
            default:
                return localeCode(for: lang.rawValue)
            }
        }
        return heuristicLocale(for: text)
    }

    static func heuristicLocale(for text: String) -> String? {
        var hasHiraganaOrKatakana = false
        var hasHan = false
        var hasHangul = false
        var hasCyrillic = false
        var hasArabic = false
        var hasThai = false
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x3040...0x30FF, 0x31F0...0x31FF:
                hasHiraganaOrKatakana = true
            case 0x4E00...0x9FFF, 0x3400...0x4DBF:
                hasHan = true
            case 0xAC00...0xD7AF, 0x1100...0x11FF:
                hasHangul = true
            case 0x0400...0x04FF:
                hasCyrillic = true
            case 0x0600...0x06FF:
                hasArabic = true
            case 0x0E00...0x0E7F:
                hasThai = true
            default:
                break
            }
        }
        if hasHiraganaOrKatakana { return "ja-JP" }
        if hasHangul { return "ko-KR" }
        if hasHan { return "zh-CN" }
        if hasCyrillic { return "ru-RU" }
        if hasArabic { return "ar-SA" }
        if hasThai { return "th-TH" }
        return englishAccent.rawValue
    }

    static func localeCode(for id: String) -> String {
        switch id {
        case "zh-Hans", "zh": return "zh-CN"
        case "zh-Hant": return "zh-TW"
        case "en": return englishAccent.rawValue
        case "ja": return "ja-JP"
        case "ko": return "ko-KR"
        case "fr": return "fr-FR"
        case "de": return "de-DE"
        case "es": return "es-ES"
        case "pt": return "pt-PT"
        case "it": return "it-IT"
        case "ru": return "ru-RU"
        case "uk": return "uk-UA"
        case "ar": return "ar-SA"
        case "he": return "he-IL"
        case "fa": return "fa-IR"
        case "ur": return "ur-PK"
        case "tr": return "tr-TR"
        case "nl": return "nl-NL"
        case "pl": return "pl-PL"
        case "cs": return "cs-CZ"
        case "sk": return "sk-SK"
        case "sv": return "sv-SE"
        case "no": return "nb-NO"
        case "da": return "da-DK"
        case "fi": return "fi-FI"
        case "el": return "el-GR"
        case "hu": return "hu-HU"
        case "ro": return "ro-RO"
        case "bg": return "bg-BG"
        case "hr": return "hr-HR"
        case "sl": return "sl-SI"
        case "th": return "th-TH"
        case "vi": return "vi-VN"
        case "id": return "id-ID"
        case "ms": return "ms-MY"
        case "hi": return "hi-IN"
        case "bn": return "bn-IN"
        case "ta": return "ta-IN"
        case "ca": return "ca-ES"
        default: return id
        }
    }

    @objc nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            guard let self, self.activeUtterance === utterance else { return }
            self.activeUtterance = nil
            if self.activeRole != .none {
                self.activeRole = .none
                self.activeText = ""
                self.onStateChange?()
            }
        }
    }

    @objc nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        Task { @MainActor [weak self] in
            guard let self, self.activeUtterance === utterance else { return }
            self.activeUtterance = nil
            if self.activeRole != .none {
                self.activeRole = .none
                self.activeText = ""
                self.onStateChange?()
            }
        }
    }

    @objc nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            self.audioPlayer = nil
            if self.activeRole != .none {
                self.activeRole = .none
                self.activeText = ""
                self.onStateChange?()
            }
        }
    }
}
