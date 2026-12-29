using System.Net.Http;
using System.Text;
using System.Text.Json;

namespace Tietu;

sealed record PhoneticInfo(
    string Text,
    string? UsPhonetic,
    string? UkPhonetic,
    string? UsAudioUrl,
    string? UkAudioUrl,
    string PhoneticLine,
    string SourceLabel)
{
    public string DisplaySummary
    {
        get
        {
            var parts = new List<string>();
            if (!string.IsNullOrWhiteSpace(UsPhonetic)) parts.Add("美 " + WrapIpa(UsPhonetic));
            if (!string.IsNullOrWhiteSpace(UkPhonetic) && UkPhonetic != UsPhonetic) parts.Add("英 " + WrapIpa(UkPhonetic));
            if (parts.Count > 0) return string.Join("  ", parts);
            return PhoneticLine;
        }
    }

    static string WrapIpa(string raw)
    {
        var t = raw.Trim();
        if ((t.StartsWith('/') && t.EndsWith('/')) || (t.StartsWith('[') && t.EndsWith(']'))) return t;
        return $"/{t}/";
    }
}

sealed record BilingualPhonetics(PhoneticInfo? Source, PhoneticInfo? Target);

static class PhoneticService
{
    static readonly HttpClient Client = new() { Timeout = TimeSpan.FromSeconds(8) };
    static readonly Dictionary<string, PhoneticInfo> Cache = [];
    static readonly Dictionary<string, PhoneticInfo> YoudaoCache = [];
    static readonly object Gate = new();

    public static void CacheYoudaoEntry(
        string query,
        string? usPhonetic,
        string? ukPhonetic,
        string? fallbackPhonetic,
        string? usSpeech,
        string? ukSpeech,
        List<string> explains)
    {
        var key = (query ?? "").Trim().ToLowerInvariant();
        if (string.IsNullOrEmpty(key)) return;
        var us = NonEmpty(usPhonetic) ?? NonEmpty(fallbackPhonetic);
        var uk = NonEmpty(ukPhonetic) ?? NonEmpty(fallbackPhonetic);
        if (us == null && uk == null) return;
        var extra = string.Join("；", explains.Take(2));
        var baseLine = us ?? uk ?? "";
        var info = new PhoneticInfo(
            query!,
            us,
            uk,
            NonEmpty(usSpeech),
            NonEmpty(ukSpeech),
            string.IsNullOrEmpty(extra) ? baseLine : $"{baseLine} · {extra}",
            "有道词典");
        lock (Gate)
        {
            YoudaoCache[key] = info;
        }
    }

    public static PhoneticInfo? CachedYoudao(string text)
    {
        var key = (text ?? "").Trim().ToLowerInvariant();
        lock (Gate)
        {
            return YoudaoCache.TryGetValue(key, out var info) ? info : null;
        }
    }

    public static async Task<BilingualPhonetics> LookupPairAsync(
        string sourceText,
        string translatedText,
        TranslationLanguage? sourceHint,
        TranslationLanguage? targetHint,
        CancellationToken ct = default)
    {
        var src = (sourceText ?? "").Trim();
        var tgt = (translatedText ?? "").Trim();
        var srcTask = LookupAutomaticAsync(src, sourceHint, ct);
        var tgtTask = LookupAutomaticAsync(tgt, targetHint, ct);
        await Task.WhenAll(srcTask, tgtTask);
        var resolvedSrc = srcTask.Result;
        var resolvedTgt = tgtTask.Result;

        bool needSrcAi = resolvedSrc == null && src.Length > 0 && src.Length <= 300;
        bool needTgtAi = resolvedTgt == null && tgt.Length > 0 && tgt.Length <= 300;
        if (needSrcAi || needTgtAi)
        {
            var aiPair = await FetchAiPhoneticsPairAsync(
                needSrcAi ? src : null, sourceHint,
                needTgtAi ? tgt : null, targetHint,
                ct);
            resolvedSrc ??= aiPair.Source;
            resolvedTgt ??= aiPair.Target;
        }
        return new BilingualPhonetics(resolvedSrc, resolvedTgt);
    }

    public static string SplitCamelCase(string text)
    {
        if (string.IsNullOrEmpty(text) || text.Length < 2) return text;
        var sb = new StringBuilder(text.Length + 8);
        for (int i = 0; i < text.Length; i++)
        {
            char cur = text[i];
            if (i > 0)
            {
                char prev = text[i - 1];
                bool prevLower = char.IsLower(prev);
                bool curUpper = char.IsUpper(cur);
                bool nextLower = i + 1 < text.Length && char.IsLower(text[i + 1]);
                bool prevUpper = char.IsUpper(prev);
                if ((prevLower && curUpper) || (prevUpper && curUpper && nextLower))
                    sb.Append(' ');
            }
            sb.Append(cur);
        }
        return sb.ToString();
    }

    public static async Task<PhoneticInfo?> LookupAutomaticAsync(string text, TranslationLanguage? languageHint, CancellationToken ct = default)
    {
        var trimmed = (text ?? "").Trim();
        if (string.IsNullOrEmpty(trimmed) || trimmed.Length > 160 || trimmed.Contains('\n')) return null;

        if (CachedYoudao(trimmed) is { } yd) return yd;

        var detected = DetectKind(trimmed, languageHint);
        var cacheKey = $"auto:{detected}:{trimmed.ToLowerInvariant()}";
        lock (Gate)
        {
            if (Cache.TryGetValue(cacheKey, out var hit)) return hit;
        }

        if (detected == "en" && IsShortEnglishLookup(trimmed))
        {
            var dict = await FetchFreeDictionaryAsync(trimmed, ct);
            if (dict != null)
            {
                lock (Gate) { Cache[cacheKey] = dict; }
                return dict;
            }
            var split = SplitCamelCase(trimmed);
            if (split != trimmed)
            {
                var parts = split.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries);
                if (parts.Length is >= 2 and <= 3)
                {
                    var usParts = new List<string>();
                    var ukParts = new List<string>();
                    foreach (var part in parts)
                    {
                        var p = await FetchFreeDictionaryAsync(part, ct);
                        if (p == null) { usParts.Clear(); break; }
                        var us = (p.UsPhonetic ?? p.PhoneticLine).Trim('/', '[', ']');
                        var uk = (p.UkPhonetic ?? us).Trim('/', '[', ']');
                        if (!string.IsNullOrEmpty(us)) usParts.Add(us);
                        if (!string.IsNullOrEmpty(uk)) ukParts.Add(uk);
                    }
                    if (usParts.Count == parts.Length)
                    {
                        var usJoined = $"/{string.Join(' ', usParts)}/";
                        var ukJoined = $"/{string.Join(' ', ukParts)}/";
                        var info = new PhoneticInfo(trimmed, usJoined, ukJoined, null, null, usJoined, "词典");
                        lock (Gate) { Cache[cacheKey] = info; }
                        return info;
                    }
                }
            }
            return null;
        }

        var azure = await FetchAzureTransliterateIfAvailableAsync(trimmed, detected, ct);
        if (azure != null)
        {
            lock (Gate) { Cache[cacheKey] = azure; }
            return azure;
        }
        return null;
    }

    static (AiEndpoint Endpoint, bool AllowHttp)? ActiveAiEndpoint()
    {
        var backend = TranslationRouter.ActiveBackend();
        if (backend?.Endpoint != null) return (backend.Endpoint, backend.AllowHttp);
        if (AiClient.IsConfigured()) return (AiClient.CurrentEndpoint(), Program.Settings.AiAllowHttp);
        return null;
    }

    static async Task<BilingualPhonetics> FetchAiPhoneticsPairAsync(
        string? sourceText,
        TranslationLanguage? sourceLang,
        string? targetText,
        TranslationLanguage? targetLang,
        CancellationToken ct)
    {
        var active = ActiveAiEndpoint();
        if (active == null) return new BilingualPhonetics(null, null);

        string? srcKey = sourceText != null ? $"ai:{DetectKind(sourceText, sourceLang)}:{sourceText.ToLowerInvariant()}" : null;
        string? tgtKey = targetText != null ? $"ai:{DetectKind(targetText, targetLang)}:{targetText.ToLowerInvariant()}" : null;
        PhoneticInfo? cachedSrc = null, cachedTgt = null;
        lock (Gate)
        {
            if (srcKey != null) Cache.TryGetValue(srcKey, out cachedSrc);
            if (tgtKey != null) Cache.TryGetValue(tgtKey, out cachedTgt);
        }
        var querySrc = cachedSrc == null ? sourceText : null;
        var queryTgt = cachedTgt == null ? targetText : null;
        if (querySrc == null && queryTgt == null) return new BilingualPhonetics(cachedSrc, cachedTgt);

        var lines = new List<string>();
        if (querySrc != null) lines.Add($"SOURCE ({sourceLang?.Title ?? DetectKind(querySrc, null)}): {querySrc}");
        if (queryTgt != null) lines.Add($"TARGET ({targetLang?.Title ?? DetectKind(queryTgt, null)}): {queryTgt}");

        const string prompt = """
你是语音学与词典助手。请严格只输出一行合法 JSON（不要 Markdown 代码块、不要额外文字），字段为 {"source":"...","target":"..."}（未提供的那一项设为空字符串 ""）。
规则：
- 英文（含单词、驼峰复合词如 TranslationPanel、短语或句子）：给出美式/英式 IPA 音标（例如 "/trænsˈleɪʃən ˈpænəl/"；单个英文词若有显著英美差异可写 "美 /.../  英 /.../"）。
- 中文：给出带声调汉语拼音（例如 "fān yì miàn bǎn"）。
- 日语：给出假名与罗马音（例如 "ほんやく · honyaku"）。
- 其他语言：给出标准罗马音或 IPA 音标。
""";
        try
        {
            var reply = await AiClient.CompleteAsync(
                active.Value.Endpoint,
                [
                    AiMessage.System(prompt),
                    AiMessage.User(AiMessagePart.FromText(string.Join("\n", lines))),
                ],
                ct,
                active.Value.AllowHttp);
            var (srcRes, tgtRes) = ParsePhoneticJson(reply);
            var outSrc = cachedSrc;
            var outTgt = cachedTgt;
            if (querySrc != null && NonEmpty(srcRes) is { } s)
            {
                var k = DetectKind(querySrc, sourceLang);
                var label = k is "zh-Hans" or "zh-Hant" or "zh" ? "拼音" : "音标";
                outSrc = new PhoneticInfo(querySrc, null, null, null, null, s, label);
                if (srcKey != null) lock (Gate) { Cache[srcKey] = outSrc; }
            }
            if (queryTgt != null && NonEmpty(tgtRes) is { } t)
            {
                var k = DetectKind(queryTgt, targetLang);
                var label = k is "zh-Hans" or "zh-Hant" or "zh" ? "拼音" : "音标";
                outTgt = new PhoneticInfo(queryTgt, null, null, null, null, t, label);
                if (tgtKey != null) lock (Gate) { Cache[tgtKey] = outTgt; }
            }
            return new BilingualPhonetics(outSrc, outTgt);
        }
        catch
        {
            return new BilingualPhonetics(cachedSrc, cachedTgt);
        }
    }

    static (string? Source, string? Target) ParsePhoneticJson(string raw)
    {
        var t = (raw ?? "").Trim();
        int s = t.IndexOf('{');
        int e = t.LastIndexOf('}');
        if (s < 0 || e < s) return (null, null);
        try
        {
            using var doc = JsonDocument.Parse(t[s..(e + 1)]);
            string? src = doc.RootElement.TryGetProperty("source", out var se) && se.ValueKind == JsonValueKind.String ? se.GetString() : null;
            string? tgt = doc.RootElement.TryGetProperty("target", out var te) && te.ValueKind == JsonValueKind.String ? te.GetString() : null;
            return (src, tgt);
        }
        catch
        {
            return (null, null);
        }
    }

    public static async Task<PhoneticInfo?> LookupExplicitAsync(string text, TranslationLanguage? languageHint, CancellationToken ct = default)
    {
        var trimmed = (text ?? "").Trim();
        if (string.IsNullOrEmpty(trimmed)) return null;

        var auto = await LookupAutomaticAsync(trimmed, languageHint, ct);
        if (auto != null) return auto;

        var detected = DetectKind(trimmed, languageHint);
        var cacheKey = $"explicit:{detected}:{trimmed.ToLowerInvariant()}";
        lock (Gate)
        {
            if (Cache.TryGetValue(cacheKey, out var hit)) return hit;
        }

        var azure = await FetchAzureTransliterateIfAvailableAsync(trimmed, detected, ct);
        if (azure != null)
        {
            lock (Gate) { Cache[cacheKey] = azure; }
            return azure;
        }

        var backend = TranslationRouter.ActiveBackend();
        AiEndpoint? ep = backend?.Endpoint;
        bool allowHttp = backend?.AllowHttp ?? false;
        if (ep == null && AiClient.IsConfigured())
        {
            ep = AiClient.CurrentEndpoint();
            allowHttp = Program.Settings.AiAllowHttp;
        }
        if (ep == null) return null;

        var limited = trimmed.Length > 400 ? trimmed[..400] : trimmed;
        const string prompt = "你是语音学与词典助手。请只返回一段单行纯文本注音，不要解释、不要Markdown。如果是英文单词给出美式/英式IPA（例如 美 /.../ 英 /.../）；如果是英文句子给出简化IPA或重读音标；如果是中文给带声调拼音；如果是日语给平假名和罗马音；其他语言给出标准罗马音或IPA。";
        var reply = await AiClient.CompleteAsync(
            ep,
            [
                AiMessage.System(prompt),
                AiMessage.User(AiMessagePart.FromText($"语言提示：{languageHint?.Title ?? detected}\n文本：{limited}")),
            ],
            ct,
            allowHttp);
        var cleaned = reply.Trim().Replace("\r", "").Replace("\n", " ");
        if (string.IsNullOrEmpty(cleaned)) return null;

        var info = new PhoneticInfo(trimmed, null, null, null, null, cleaned, "AI 音标");
        lock (Gate) { Cache[cacheKey] = info; }
        return info;
    }

    public static bool IsShortEnglishLookup(string text)
    {
        var trimmed = (text ?? "").Trim();
        if (trimmed.Length == 0 || trimmed.Length > 48) return false;
        var words = trimmed.Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries);
        if (words.Length == 0 || words.Length > 3) return false;
        foreach (var ch in trimmed)
        {
            bool ok = (ch >= 'A' && ch <= 'Z') || (ch >= 'a' && ch <= 'z') || ch == ' ' || ch == '-' || ch == '\'' || ch == '’';
            if (!ok) return false;
        }
        return true;
    }

    public static string DetectKind(string text, TranslationLanguage? hint)
    {
        if (hint != null && !hint.Id.StartsWith("custom:", StringComparison.Ordinal))
            return hint.Id;
        foreach (var ch in text)
        {
            if ((ch >= '\u3040' && ch <= '\u30FF') || (ch >= '\u31F0' && ch <= '\u31FF')) return "ja";
            if (ch >= '\uAC00' && ch <= '\uD7AF') return "ko";
            if (ch >= '\u4E00' && ch <= '\u9FFF') return "zh-Hans";
            if (ch >= '\u0400' && ch <= '\u04FF') return "ru";
            if (ch >= '\u0600' && ch <= '\u06FF') return "ar";
            if (ch >= '\u0E00' && ch <= '\u0E7F') return "th";
        }
        return "en";
    }

    static async Task<PhoneticInfo?> FetchFreeDictionaryAsync(string word, CancellationToken ct)
    {
        try
        {
            var cleaned = word.Trim().Trim('.', ',', '!', '?', ';', ':', '"', '\'', '(', ')').ToLowerInvariant();
            if (string.IsNullOrEmpty(cleaned)) return null;
            var url = $"https://api.dictionaryapi.dev/api/v2/entries/en/{Uri.EscapeDataString(cleaned)}";
            using var req = new HttpRequestMessage(HttpMethod.Get, url);
            req.Headers.TryAddWithoutValidation("Accept", "application/json");
            using var resp = await Client.SendAsync(req, ct);
            if (!resp.IsSuccessStatusCode) return null;
            var json = await resp.Content.ReadAsStringAsync(ct);
            using var doc = JsonDocument.Parse(json);
            if (doc.RootElement.ValueKind != JsonValueKind.Array || doc.RootElement.GetArrayLength() == 0) return null;
            var first = doc.RootElement[0];

            string? usIpa = null, ukIpa = null, usAudio = null, ukAudio = null;
            string? fallbackIpa = first.TryGetProperty("phonetic", out var ph) ? NonEmpty(ph.GetString()) : null;

            if (first.TryGetProperty("phonetics", out var list) && list.ValueKind == JsonValueKind.Array)
            {
                foreach (var item in list.EnumerateArray())
                {
                    var text = item.TryGetProperty("text", out var tx) ? NonEmpty(tx.GetString()) : null;
                    var rawAudio = item.TryGetProperty("audio", out var au) ? NonEmpty(au.GetString()) : null;
                    var audio = rawAudio != null && rawAudio.StartsWith("//", StringComparison.Ordinal) ? "https:" + rawAudio : rawAudio;
                    var lower = (audio ?? "").ToLowerInvariant();
                    if (lower.Contains("-us") || lower.Contains("_us"))
                    {
                        usIpa ??= text;
                        usAudio ??= audio;
                    }
                    else if (lower.Contains("-uk") || lower.Contains("-gb") || lower.Contains("_uk"))
                    {
                        ukIpa ??= text;
                        ukAudio ??= audio;
                    }
                    else
                    {
                        fallbackIpa ??= text;
                        if (usAudio == null && audio != null) usAudio = audio;
                    }
                }
            }

            usIpa ??= fallbackIpa;
            ukIpa ??= fallbackIpa;
            if (usIpa == null && ukIpa == null && usAudio == null && ukAudio == null) return null;

            return new PhoneticInfo(cleaned, usIpa, ukIpa, usAudio, ukAudio, usIpa ?? ukIpa ?? "", "词典");
        }
        catch
        {
            return null;
        }
    }

    static async Task<PhoneticInfo?> FetchAzureTransliterateIfAvailableAsync(string text, string lang, CancellationToken ct)
    {
        var cfg = TranslationRouter.CurrentConfig();
        if (!Program.Settings.TranslationApiEnabled || cfg.Provider != TranslationProviderKind.Azure || !cfg.IsConfigured)
            return null;
        (string language, string fromScript)? pair = lang switch
        {
            "zh-Hans" => ("zh-Hans", "Hans"),
            "zh-Hant" => ("zh-Hant", "Hant"),
            "ja" => ("ja", "Jpan"),
            "ko" => ("ko", "Kore"),
            "ru" or "uk" or "bg" => (lang, "Cyrl"),
            "th" => ("th", "Thai"),
            "ar" => ("ar", "Arab"),
            "el" => ("el", "Grek"),
            "hi" => ("hi", "Deva"),
            _ => null,
        };
        if (pair == null) return null;

        try
        {
            var rawBase = string.IsNullOrEmpty(cfg.BaseUrl) ? "https://api.cognitive.microsofttranslator.com" : cfg.BaseUrl;
            var textBase = rawBase.Contains("://", StringComparison.Ordinal) ? rawBase : "https://" + rawBase;
            var builder = new UriBuilder(textBase);
            var path = builder.Path.TrimEnd('/');
            if (path.EndsWith("/translate", StringComparison.OrdinalIgnoreCase))
                path = path[..^"/translate".Length];
            builder.Path = path + "/transliterate";
            var q = builder.Query.TrimStart('?');
            if (!q.Contains("api-version=", StringComparison.OrdinalIgnoreCase))
                q = string.IsNullOrEmpty(q) ? "api-version=3.0" : $"{q}&api-version=3.0";
            q += $"&language={Uri.EscapeDataString(pair.Value.language)}&fromScript={Uri.EscapeDataString(pair.Value.fromScript)}&toScript=Latn";
            builder.Query = q;

            using var req = new HttpRequestMessage(HttpMethod.Post, builder.Uri);
            req.Headers.TryAddWithoutValidation("Ocp-Apim-Subscription-Key", cfg.ApiKey);
            if (!string.IsNullOrWhiteSpace(cfg.SecretOrRegion))
                req.Headers.TryAddWithoutValidation("Ocp-Apim-Subscription-Region", cfg.SecretOrRegion);
            req.Content = new StringContent(JsonSerializer.Serialize(new[] { new { Text = text } }), Encoding.UTF8, "application/json");
            using var resp = await Client.SendAsync(req, ct);
            if (!resp.IsSuccessStatusCode) return null;
            var json = await resp.Content.ReadAsStringAsync(ct);
            using var doc = JsonDocument.Parse(json);
            if (doc.RootElement.ValueKind != JsonValueKind.Array || doc.RootElement.GetArrayLength() == 0) return null;
            var res = doc.RootElement[0].TryGetProperty("text", out var tx) ? (tx.GetString() ?? "").Trim() : "";
            if (string.IsNullOrEmpty(res) || res == text) return null;
            return new PhoneticInfo(text, null, null, null, null, res, "Azure 注音");
        }
        catch
        {
            return null;
        }
    }

    static string? NonEmpty(string? s)
    {
        var t = (s ?? "").Trim();
        return string.IsNullOrEmpty(t) ? null : t;
    }
}
