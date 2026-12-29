using System.Diagnostics;
using System.Drawing;
using System.Drawing.Imaging;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Runtime.CompilerServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace Tietu;

sealed class AiEndpoint
{
    public string BaseUrl { get; set; } = "";
    public string ApiKey { get; set; } = "";
    public string Model { get; set; } = "";

    public static string NormalizedBase(string raw)
    {
        var text = (raw ?? "").Trim();
        while (text.EndsWith('/')) text = text[..^1];
        foreach (var suffix in new[] { "/chat/completions", "/completions", "/models" })
        {
            if (text.EndsWith(suffix, StringComparison.OrdinalIgnoreCase))
            {
                text = text[..^suffix.Length];
            }
        }
        while (text.EndsWith('/')) text = text[..^1];
        if (!string.IsNullOrEmpty(text) && !text.Contains("://", StringComparison.Ordinal))
        {
            text = "https://" + text;
        }
        if (Uri.TryCreate(text, UriKind.Absolute, out var uri) && (string.IsNullOrEmpty(uri.AbsolutePath) || uri.AbsolutePath == "/"))
        {
            text += "/v1";
        }
        return text;
    }

    public string ChatUrl => NormalizedBase(BaseUrl) + "/chat/completions";
    public string ModelsUrl => NormalizedBase(BaseUrl) + "/models";

    public static readonly (string Name, string Url)[] Presets =
    [
        ("OpenAI", "https://api.openai.com/v1"),
        ("DeepSeek", "https://api.deepseek.com/v1"),
        ("通义千问（阿里云百炼）", "https://dashscope.aliyuncs.com/compatible-mode/v1"),
        ("智谱 GLM", "https://open.bigmodel.cn/api/paas/v4"),
        ("Kimi（月之暗面）", "https://api.moonshot.cn/v1"),
        ("豆包（火山方舟）", "https://ark.cn-beijing.volces.com/api/v3"),
        ("硅基流动", "https://api.siliconflow.cn/v1"),
        ("OpenRouter", "https://openrouter.ai/api/v1"),
        ("本机 Ollama", "http://localhost:11434/v1"),
        ("本机 LM Studio", "http://localhost:1234/v1"),
    ];
}

enum AiPartKind { Text, Image }

sealed record AiMessagePart(AiPartKind Kind, string Value)
{
    public static AiMessagePart FromText(string text) => new(AiPartKind.Text, text);
    public static AiMessagePart FromImageDataUrl(string url) => new(AiPartKind.Image, url);
}

sealed record AiMessage(string Role, List<AiMessagePart> Parts)
{
    public static AiMessage System(string text) => new("system", [AiMessagePart.FromText(text)]);
    public static AiMessage User(params AiMessagePart[] parts) => new("user", [.. parts]);
}

sealed class ThinkFilter
{
    string buffer = "";
    bool inside;
    const string Open = "<think>";
    const string Close = "</think>";

    public string Feed(string chunk)
    {
        buffer += chunk;
        var output = new StringBuilder();
        while (true)
        {
            if (inside)
            {
                int idx = buffer.IndexOf(Close, StringComparison.Ordinal);
                if (idx >= 0)
                {
                    buffer = buffer[(idx + Close.Length)..];
                    inside = false;
                    continue;
                }
                if (buffer.Length >= Close.Length - 1)
                {
                    buffer = buffer[^(Close.Length - 1)..];
                }
                return output.ToString();
            }
            int openIdx = buffer.IndexOf(Open, StringComparison.Ordinal);
            if (openIdx >= 0)
            {
                output.Append(buffer[..openIdx]);
                buffer = buffer[(openIdx + Open.Length)..];
                inside = true;
                continue;
            }
            int keep = PartialTagLength(buffer);
            if (keep > 0)
            {
                output.Append(buffer[..^keep]);
                buffer = buffer[^keep..];
            }
            else
            {
                output.Append(buffer);
                buffer = "";
            }
            return output.ToString();
        }
    }

    public string Finish()
    {
        var result = inside ? "" : buffer;
        buffer = "";
        return result;
    }

    static int PartialTagLength(string text)
    {
        int len = Math.Min(Open.Length - 1, text.Length);
        while (len > 0)
        {
            if (text.EndsWith(Open[..len], StringComparison.Ordinal)) return len;
            len--;
        }
        return 0;
    }
}

static class AiClient
{
    static readonly HttpClient Client = new() { Timeout = TimeSpan.FromMinutes(10) };

    public static bool IsConfigured()
    {
        return !string.IsNullOrWhiteSpace(Program.Settings.AiEndpoint)
            && !string.IsNullOrWhiteSpace(Program.Settings.AiModel);
    }

    public static AiEndpoint CurrentEndpoint() => new()
    {
        BaseUrl = Program.Settings.AiEndpoint.Trim(),
        ApiKey = Program.Settings.AiKey.Trim(),
        Model = Program.Settings.AiModel.Trim(),
    };

    static void ValidateUri(string urlText, out Uri uri, bool? allowHttpOverride = null)
    {
        if (!Uri.TryCreate(urlText, UriKind.Absolute, out uri!) ||
            (uri.Scheme != Uri.UriSchemeHttps && uri.Scheme != Uri.UriSchemeHttp))
        {
            throw new InvalidOperationException("接口地址看起来不对，一般形如 https://api.example.com/v1");
        }
        bool allowHttp = allowHttpOverride ?? Program.Settings.AiAllowHttp;
        if (uri.Scheme == Uri.UriSchemeHttp && !IsLocalHost(uri.Host) && !allowHttp)
        {
            throw new InvalidOperationException($"默认只允许 https 接口；{uri.Host} 用的是 HTTP。如果这是内网服务，请在设置里勾选「允许 HTTP 明文接口」");
        }
    }

    static bool IsLocalHost(string host)
    {
        var lower = host.ToLowerInvariant();
        if (lower == "localhost" || lower == "::1" || lower.EndsWith(".local") || lower.StartsWith("127."))
            return true;
        if (IPAddress.TryParse(lower, out var ip) && ip.AddressFamily == System.Net.Sockets.AddressFamily.InterNetwork)
        {
            var b = ip.GetAddressBytes();
            if (b[0] == 10) return true;
            if (b[0] == 192 && b[1] == 168) return true;
            if (b[0] == 172 && b[1] >= 16 && b[1] <= 31) return true;
            if (b[0] == 169 && b[1] == 254) return true;
        }
        return false;
    }

    static string BuildBody(string model, List<AiMessage> messages, bool stream)
    {
        var encoded = new List<object>();
        foreach (var m in messages)
        {
            bool onlyText = m.Parts.All(p => p.Kind == AiPartKind.Text);
            if (onlyText)
            {
                var content = string.Join("\n\n", m.Parts.Select(p => p.Value));
                encoded.Add(new { role = m.Role, content });
            }
            else
            {
                var parts = new List<object>();
                foreach (var p in m.Parts)
                {
                    if (p.Kind == AiPartKind.Text)
                        parts.Add(new { type = "text", text = p.Value });
                    else
                        parts.Add(new { type = "image_url", image_url = new { url = p.Value } });
                }
                encoded.Add(new { role = m.Role, content = parts });
            }
        }
        return JsonSerializer.Serialize(new { model, messages = encoded, stream });
    }

    static HttpRequestMessage MakeRequest(Uri uri, AiEndpoint endpoint, string? body)
    {
        var req = new HttpRequestMessage(body == null ? HttpMethod.Get : HttpMethod.Post, uri);
        req.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue(body == null ? "application/json" : "text/event-stream"));
        if (body != null) req.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        var key = endpoint.ApiKey.Trim();
        if (!string.IsNullOrEmpty(key))
        {
            req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", key);
        }
        if (body != null)
        {
            req.Content = new StringContent(body, Encoding.UTF8, "application/json");
        }
        return req;
    }

    public static async IAsyncEnumerable<string> StreamAsync(
        AiEndpoint endpoint,
        List<AiMessage> messages,
        [EnumeratorCancellation] CancellationToken ct = default,
        bool? allowHttpOverride = null)
    {
        if (string.IsNullOrWhiteSpace(endpoint.Model))
            throw new InvalidOperationException("还没有设置接口地址和模型");
        ValidateUri(endpoint.ChatUrl, out var uri, allowHttpOverride);
        using var req = MakeRequest(uri, endpoint, BuildBody(endpoint.Model.Trim(), messages, stream: true));
        using var resp = await Client.SendAsync(req, HttpCompletionOption.ResponseHeadersRead, ct);
        if (!resp.IsSuccessStatusCode)
        {
            var errBody = await resp.Content.ReadAsStringAsync(ct);
            throw new InvalidOperationException(FormatHttpError((int)resp.StatusCode, errBody));
        }

        await using var stream = await resp.Content.ReadAsStreamAsync(ct);
        using var reader = new StreamReader(stream, Encoding.UTF8);
        var filter = new ThinkFilter();
        var plain = new StringBuilder();
        bool sawEvent = false;
        bool produced = false;

        while (true)
        {
            ct.ThrowIfCancellationRequested();
            var line = await reader.ReadLineAsync(ct);
            if (line == null) break;
            var trimmed = line.Trim();
            if (!trimmed.StartsWith("data:", StringComparison.Ordinal))
            {
                if (!sawEvent) plain.AppendLine(line);
                continue;
            }
            sawEvent = true;
            var payload = trimmed[5..].Trim();
            if (payload == "[DONE]") break;
            if (string.IsNullOrEmpty(payload)) continue;

            string? delta = null;
            string? errMsg = null;
            try
            {
                using var doc = JsonDocument.Parse(payload);
                var root = doc.RootElement;
                if (root.TryGetProperty("error", out var err))
                {
                    errMsg = ExtractMessage(err) ?? "接口返回了错误";
                }
                else if (root.TryGetProperty("choices", out var choices) && choices.ValueKind == JsonValueKind.Array && choices.GetArrayLength() > 0)
                {
                    var first = choices[0];
                    if (first.TryGetProperty("delta", out var d) && d.TryGetProperty("content", out var dc) && dc.ValueKind == JsonValueKind.String)
                        delta = dc.GetString();
                    else if (first.TryGetProperty("message", out var m) && m.TryGetProperty("content", out var mc) && mc.ValueKind == JsonValueKind.String)
                        delta = mc.GetString();
                }
            }
            catch
            {
            }

            if (errMsg != null) throw new InvalidOperationException("模型中途报错：" + errMsg);
            if (!string.IsNullOrEmpty(delta))
            {
                var visible = filter.Feed(delta);
                if (!string.IsNullOrEmpty(visible))
                {
                    produced = true;
                    yield return visible;
                }
            }
        }

        var tail = filter.Finish();
        if (!string.IsNullOrEmpty(tail))
        {
            produced = true;
            yield return tail;
        }
        if (!sawEvent)
        {
            var text = ExtractCompletionText(plain.ToString());
            if (!string.IsNullOrEmpty(text))
            {
                var whole = new ThinkFilter();
                var visible = whole.Feed(text) + whole.Finish();
                if (!string.IsNullOrEmpty(visible))
                {
                    produced = true;
                    yield return visible;
                }
            }
        }
        if (!produced) throw new InvalidOperationException("模型没有返回内容");
    }

    public static async Task<string> CompleteAsync(AiEndpoint endpoint, List<AiMessage> messages, CancellationToken ct = default, bool? allowHttpOverride = null)
    {
        if (string.IsNullOrWhiteSpace(endpoint.Model))
            throw new InvalidOperationException("还没有设置接口地址和模型");
        ValidateUri(endpoint.ChatUrl, out var uri, allowHttpOverride);
        using var req = MakeRequest(uri, endpoint, BuildBody(endpoint.Model.Trim(), messages, stream: false));
        using var resp = await Client.SendAsync(req, ct);
        var json = await resp.Content.ReadAsStringAsync(ct);
        if (!resp.IsSuccessStatusCode)
            throw new InvalidOperationException(FormatHttpError((int)resp.StatusCode, json));

        var raw = ExtractCompletionText(json);
        if (string.IsNullOrEmpty(raw)) throw new InvalidOperationException("模型没有返回内容");
        var filter = new ThinkFilter();
        var visible = (filter.Feed(raw) + filter.Finish()).Trim();
        if (string.IsNullOrEmpty(visible)) throw new InvalidOperationException("模型没有返回内容");
        return visible;
    }

    public static async Task<List<string>> ListModelsAsync(AiEndpoint endpoint, CancellationToken ct = default, bool? allowHttpOverride = null)
    {
        ValidateUri(endpoint.ModelsUrl, out var uri, allowHttpOverride);
        using var req = MakeRequest(uri, endpoint, body: null);
        using var resp = await Client.SendAsync(req, ct);
        var json = await resp.Content.ReadAsStringAsync(ct);
        if (!resp.IsSuccessStatusCode)
            throw new InvalidOperationException(FormatHttpError((int)resp.StatusCode, json));

        var list = new List<string>();
        using var doc = JsonDocument.Parse(json);
        if (doc.RootElement.TryGetProperty("data", out var data) && data.ValueKind == JsonValueKind.Array)
        {
            foreach (var item in data.EnumerateArray())
            {
                if (item.TryGetProperty("id", out var id) && id.ValueKind == JsonValueKind.String)
                {
                    var s = id.GetString();
                    if (!string.IsNullOrWhiteSpace(s)) list.Add(s);
                }
            }
        }
        list.Sort(StringComparer.Ordinal);
        return list;
    }

    public static string BitmapToDataUrl(Bitmap bitmap)
    {
        using var ms = new MemoryStream();
        bitmap.Save(ms, ImageFormat.Png);
        return "data:image/png;base64," + Convert.ToBase64String(ms.ToArray());
    }

    static string? ExtractCompletionText(string json)
    {
        try
        {
            using var doc = JsonDocument.Parse(json);
            if (doc.RootElement.TryGetProperty("choices", out var choices) &&
                choices.ValueKind == JsonValueKind.Array &&
                choices.GetArrayLength() > 0 &&
                choices[0].TryGetProperty("message", out var msg) &&
                msg.TryGetProperty("content", out var content) &&
                content.ValueKind == JsonValueKind.String)
            {
                return content.GetString();
            }
        }
        catch
        {
        }
        return null;
    }

    static string? ExtractMessage(JsonElement err)
    {
        if (err.ValueKind == JsonValueKind.String) return err.GetString();
        if (err.ValueKind == JsonValueKind.Object)
        {
            if (err.TryGetProperty("message", out var m) && m.ValueKind == JsonValueKind.String) return m.GetString();
            if (err.TryGetProperty("error", out var nested)) return ExtractMessage(nested);
        }
        return null;
    }

    static string FormatHttpError(int code, string body)
    {
        string detail = "";
        try
        {
            using var doc = JsonDocument.Parse(body);
            if (doc.RootElement.TryGetProperty("error", out var err)) detail = ExtractMessage(err) ?? "";
            else if (doc.RootElement.TryGetProperty("message", out var m)) detail = m.GetString() ?? "";
        }
        catch
        {
            detail = body.Length > 160 ? body[..160] : body;
        }
        detail = detail.Trim();
        var suffix = string.IsNullOrEmpty(detail) ? "" : "：" + detail;
        return code switch
        {
            401 or 403 => $"API Key 无效或没有权限（HTTP {code}）{suffix}",
            404 => $"接口地址或模型名不对（HTTP 404）。地址一般以 /v1 结尾{suffix}",
            413 => $"内容太多，超出了接口限制（HTTP 413）{suffix}",
            429 => $"请求太频繁或额度用完（HTTP 429）{suffix}",
            400 => $"接口拒绝了请求（HTTP 400）{suffix}",
            _ => code >= 500 ? $"服务端出错（HTTP {code}）{suffix}" : $"请求失败（HTTP {code}）{suffix}",
        };
    }
}

sealed record TranslationLanguage(string Id, string Title, string Prompt)
{
    public const string AutoTitle = "自动检测";
    public const string AutoTargetTitle = "自动（中英互译）";
    public const string DefaultTargetId = "zh-Hans";

    public static readonly TranslationLanguage[] All =
    [
        new("zh-Hans", "简体中文", "简体中文（Simplified Chinese）"),
        new("zh-Hant", "繁體中文", "繁體中文（Traditional Chinese）"),
        new("en", "英语（English）", "English"),
        new("ja", "日语（日本語）", "日本語（Japanese）"),
        new("ko", "韩语（한국어）", "한국어（Korean）"),
        new("fr", "法语（Français）", "Français（French）"),
        new("de", "德语（Deutsch）", "Deutsch（German）"),
        new("es", "西班牙语（Español）", "Español（Spanish）"),
        new("pt", "葡萄牙语（Português）", "Português（Portuguese）"),
        new("it", "意大利语（Italiano）", "Italiano（Italian）"),
        new("ru", "俄语（Русский）", "Русский（Russian）"),
        new("uk", "乌克兰语（Українська）", "Українська（Ukrainian）"),
        new("ar", "阿拉伯语（العربية）", "العربية（Arabic）"),
        new("he", "希伯来语（עברית）", "עברית（Hebrew）"),
        new("fa", "波斯语（فارسی）", "فارسی（Persian）"),
        new("ur", "乌尔都语（اردو）", "اردو（Urdu）"),
        new("tr", "土耳其语（Türkçe）", "Türkçe（Turkish）"),
        new("nl", "荷兰语（Nederlands）", "Nederlands（Dutch）"),
        new("pl", "波兰语（Polski）", "Polski（Polish）"),
        new("cs", "捷克语（Čeština）", "Čeština（Czech）"),
        new("sk", "斯洛伐克语（Slovenčina）", "Slovenčina（Slovak）"),
        new("sv", "瑞典语（Svenska）", "Svenska（Swedish）"),
        new("no", "挪威语（Norsk）", "Norsk（Norwegian）"),
        new("da", "丹麦语（Dansk）", "Dansk（Danish）"),
        new("fi", "芬兰语（Suomi）", "Suomi（Finnish）"),
        new("is", "冰岛语（Íslenska）", "Íslenska（Icelandic）"),
        new("el", "希腊语（Ελληνικά）", "Ελληνικά（Greek）"),
        new("hu", "匈牙利语（Magyar）", "Magyar（Hungarian）"),
        new("ro", "罗马尼亚语（Română）", "Română（Romanian）"),
        new("bg", "保加利亚语（Български）", "Български（Bulgarian）"),
        new("sr", "塞尔维亚语（Српски）", "Српски（Serbian）"),
        new("hr", "克罗地亚语（Hrvatski）", "Hrvatski（Croatian）"),
        new("sl", "斯洛文尼亚语（Slovenščina）", "Slovenščina（Slovenian）"),
        new("lt", "立陶宛语（Lietuvių）", "Lietuvių（Lithuanian）"),
        new("lv", "拉脱维亚语（Latviešu）", "Latviešu（Latvian）"),
        new("et", "爱沙尼亚语（Eesti）", "Eesti（Estonian）"),
        new("th", "泰语（ไทย）", "ไทย（Thai）"),
        new("vi", "越南语（Tiếng Việt）", "Tiếng Việt（Vietnamese）"),
        new("id", "印尼语（Bahasa Indonesia）", "Bahasa Indonesia（Indonesian）"),
        new("ms", "马来语（Bahasa Melayu）", "Bahasa Melayu（Malay）"),
        new("fil", "菲律宾语（Filipino）", "Filipino（Tagalog）"),
        new("hi", "印地语（हिन्दी）", "हिन्दी（Hindi）"),
        new("bn", "孟加拉语（বাংলা）", "বাংলা（Bengali）"),
        new("ta", "泰米尔语（தமிழ்）", "தமிழ்（Tamil）"),
        new("te", "泰卢固语（తెలుగు）", "తెలుగు（Telugu）"),
        new("kn", "卡纳达语（ಕನ್ನಡ）", "ಕನ್ನಡ（Kannada）"),
        new("ml", "马拉雅拉姆语（മലയാളം）", "മലയാളം（Malayalam）"),
        new("gu", "古吉拉特语（ગુજરાતી）", "ગુજરાતી（Gujarati）"),
        new("pa", "旁遮普语（ਪੰਜਾਬੀ）", "ਪੰਜਾਬੀ（Punjabi）"),
        new("mr", "马拉地语（मराठी）", "मराठी（Marathi）"),
        new("ne", "尼泊尔语（नेपाली）", "नेपाली（Nepali）"),
        new("si", "僧伽罗语（සිංහල）", "සිංහල（Sinhala）"),
        new("my", "缅甸语（မြန်မာ）", "မြန်မာ（Burmese）"),
        new("km", "高棉语（ខ្មែរ）", "ខ្មែរ（Khmer）"),
        new("lo", "老挝语（ລາວ）", "ລາວ（Lao）"),
        new("mn", "蒙古语（Монгол）", "Монгол（Mongolian）"),
        new("kk", "哈萨克语（Қазақша）", "Қазақша（Kazakh）"),
        new("ka", "格鲁吉亚语（ქართული）", "ქართული（Georgian）"),
        new("hy", "亚美尼亚语（Հայերեն）", "Հայերեն（Armenian）"),
        new("az", "阿塞拜疆语（Azərbaycan）", "Azərbaycan（Azerbaijani）"),
        new("uz", "乌兹别克语（Oʻzbek）", "Oʻzbek（Uzbek）"),
        new("sw", "斯瓦希里语（Kiswahili）", "Kiswahili（Swahili）"),
        new("af", "南非荷兰语（Afrikaans）", "Afrikaans"),
        new("ca", "加泰罗尼亚语（Català）", "Català（Catalan）"),
        new("gl", "加利西亚语（Galego）", "Galego（Galician）"),
        new("eu", "巴斯克语（Euskara）", "Euskara（Basque）"),
        new("ga", "爱尔兰语（Gaeilge）", "Gaeilge（Irish）"),
        new("cy", "威尔士语（Cymraeg）", "Cymraeg（Welsh）"),
        new("la", "拉丁语（Latina）", "Latina（Latin）"),
        new("eo", "世界语（Esperanto）", "Esperanto"),
    ];

    public static string[] SourceTitles => [AutoTitle, .. All.Select(l => l.Title)];
    public static string[] TargetTitles => [AutoTargetTitle, .. All.Select(l => l.Title)];

    public static TranslationLanguage? Resolve(string? title)
    {
        var trimmed = (title ?? "").Trim();
        if (string.IsNullOrEmpty(trimmed) || trimmed == AutoTitle || trimmed == AutoTargetTitle) return null;
        var found = All.FirstOrDefault(l => l.Title == trimmed || l.Id == trimmed || l.Prompt == trimmed);
        return found ?? new TranslationLanguage($"custom:{trimmed}", trimmed, trimmed);
    }

    public static string SavedSourceTitle
    {
        get => string.IsNullOrWhiteSpace(Program.Settings.TranslationSourceTitle) ? AutoTitle : Program.Settings.TranslationSourceTitle;
        set
        {
            Program.Settings.TranslationSourceTitle = string.IsNullOrWhiteSpace(value) ? AutoTitle : value.Trim();
            Program.SaveSettings();
        }
    }

    public static TranslationLanguage? SavedSource => Resolve(SavedSourceTitle);

    public static string SavedTargetTitle
    {
        get => string.IsNullOrWhiteSpace(Program.Settings.TranslationTargetTitle) ? AutoTargetTitle : Program.Settings.TranslationTargetTitle;
        set
        {
            Program.Settings.TranslationTargetTitle = string.IsNullOrWhiteSpace(value) ? AutoTargetTitle : value.Trim();
            Program.SaveSettings();
        }
    }

    public static bool IsAutoTarget => SavedTargetTitle == AutoTargetTitle;

    public static TranslationLanguage SavedTarget
    {
        get => Resolve(SavedTargetTitle) ?? All[0];
        set => SavedTargetTitle = value.Title;
    }

    public static TranslationLanguage EffectiveTarget(string inputText)
    {
        if (!IsAutoTarget && Resolve(SavedTargetTitle) is { } explicitTarget)
            return explicitTarget;
        if (ContainsChineseWithoutKana(inputText))
            return All.First(l => l.Id == "en");
        return All[0];
    }

    public static bool ContainsChineseWithoutKana(string text)
    {
        bool hasHan = false;
        foreach (var ch in text)
        {
            if ((ch >= '\u3040' && ch <= '\u30FF') || (ch >= '\u31F0' && ch <= '\u31FF')) return false;
            if ((ch >= '\u4E00' && ch <= '\u9FFF') || (ch >= '\u3400' && ch <= '\u4DBF')) hasHan = true;
        }
        return hasHan;
    }

    public static string ShortCode(string title) => title switch
    {
        AutoTitle => "自动",
        AutoTargetTitle => "自动",
        "简体中文" => "中",
        "繁體中文" => "繁",
        "英语（English）" => "EN",
        "日语（日本語）" => "日",
        "韩语（한국어）" => "韩",
        "法语（Français）" => "法",
        "德语（Deutsch）" => "德",
        "西班牙语（Español）" => "西",
        "葡萄牙语（Português）" => "葡",
        "俄语（Русский）" => "俄",
        _ => title.IndexOf('（') is int i && i > 0 ? title[..i] : title,
    };

    public static string DisplayName(string title)
    {
        if (title == AutoTitle) return "自动检测";
        if (title == AutoTargetTitle) return "自动（中英互译）";
        int idx = title.IndexOf('（');
        return idx > 0 ? title[..idx] : title;
    }
}

enum TranslationFormat
{
    Auto,
    Plain,
    Markdown,
    Html,
}

static class TranslationFormatHelper
{
    public static string Title(this TranslationFormat format) => format switch
    {
        TranslationFormat.Auto => "自动检测",
        TranslationFormat.Plain => "纯文本",
        TranslationFormat.Markdown => "Markdown",
        TranslationFormat.Html => "HTML",
        _ => "自动检测",
    };

    public static string InlineTitle(this TranslationFormat format) => format switch
    {
        TranslationFormat.Auto => "格式:自动",
        TranslationFormat.Plain => "格式:纯文本",
        TranslationFormat.Markdown => "格式:Markdown",
        TranslationFormat.Html => "格式:HTML",
        _ => "格式:自动",
    };

    public static string FileExtension(this TranslationFormat format) => format switch
    {
        TranslationFormat.Markdown => "md",
        TranslationFormat.Html => "html",
        _ => "txt",
    };

    public static TranslationFormat ParseSaved(string? raw) => raw switch
    {
        "plain" => TranslationFormat.Plain,
        "markdown" => TranslationFormat.Markdown,
        "html" => TranslationFormat.Html,
        _ => TranslationFormat.Auto,
    };

    public static string ToStorageString(this TranslationFormat format) => format switch
    {
        TranslationFormat.Plain => "plain",
        TranslationFormat.Markdown => "markdown",
        TranslationFormat.Html => "html",
        _ => "auto",
    };

    static readonly Regex HtmlTagRegex = new(
        @"</?(p|div|span|br|h[1-6]|ul|ol|li|table|thead|tbody|tr|td|th|a|img|strong|em|b|i|section|article|blockquote|pre|code|html|head|body|title|style|script)(\s[^>]*)?/?>",
        RegexOptions.IgnoreCase | RegexOptions.Compiled);

    static readonly Regex[] MarkdownPatterns =
    [
        new(@"^#{1,6}\s", RegexOptions.Multiline | RegexOptions.Compiled),
        new(@"^\s*[-*+]\s+", RegexOptions.Multiline | RegexOptions.Compiled),
        new(@"^\s*\d+\.\s+", RegexOptions.Multiline | RegexOptions.Compiled),
        new(@"^>\s", RegexOptions.Multiline | RegexOptions.Compiled),
        new(@"```|~~~", RegexOptions.Compiled),
        new(@"^\s*\|?\s*:?-{3,}", RegexOptions.Multiline | RegexOptions.Compiled),
        new(@"\[[^\]]+\]\([^)]+\)", RegexOptions.Compiled),
        new(@"\*\*[^*]+\*\*", RegexOptions.Compiled),
    ];

    public static TranslationFormat Detect(string text)
    {
        var trimmed = (text ?? "").Trim();
        if (trimmed.Length == 0) return TranslationFormat.Plain;
        var lower = trimmed.ToLowerInvariant();
        if (lower.StartsWith("<!doctype html") || lower.StartsWith("<html") || lower.Contains("<body"))
            return TranslationFormat.Html;
        if (HtmlTagRegex.Matches(trimmed).Count >= 2)
            return TranslationFormat.Html;
        if (MarkdownPatterns.Any(p => p.IsMatch(trimmed)))
            return TranslationFormat.Markdown;
        return TranslationFormat.Plain;
    }
}

static class DocumentTranslator
{
    const int MaxChunkCharacters = 4000;

    sealed record Unit(string Text, string SeparatorAfter, bool Skip);
    sealed record Chunk(string Text, string SeparatorAfter, bool Translatable);
    sealed record PreparedDocument(string Leading, List<Chunk> Chunks);
    sealed record Piece(string Text, string Separator);

    public static Task<string> TranslateAsync(
        string text,
        TranslationLanguage? source,
        TranslationLanguage target,
        TranslationFormat format,
        AiEndpoint endpoint,
        Action<int, int> onProgress,
        Action<string>? onPartial,
        CancellationToken ct)
    {
        return TranslateAsync(
            text, source, target, format,
            TranslationBackend.FromOpenAi(endpoint, Program.Settings.AiAllowHttp, isDedicated: false),
            onProgress, onPartial, ct);
    }

    static int MaxCharacters(TranslationBackend backend) => backend.Config?.Provider switch
    {
        TranslationProviderKind.Baidu => 1800,
        TranslationProviderKind.Youdao => 3000,
        _ => MaxChunkCharacters,
    };

    public static async Task<string> TranslateAsync(
        string text,
        TranslationLanguage? source,
        TranslationLanguage target,
        TranslationFormat format,
        TranslationBackend backend,
        Action<int, int> onProgress,
        Action<string>? onPartial,
        CancellationToken ct)
    {
        if (string.IsNullOrEmpty(text)) return text;
        int chunkLimit = MaxCharacters(backend);
        var prepared = Prepare(text, format, chunkLimit);
        int total = prepared.Chunks.Count(c => c.Translatable);
        if (total == 0) return text;

        var translated = new Dictionary<int, string>();
        int current = 0;

        for (int index = 0; index < prepared.Chunks.Count; index++)
        {
            ct.ThrowIfCancellationRequested();
            var chunk = prepared.Chunks[index];
            if (!chunk.Translatable)
            {
                translated[index] = chunk.Text;
                onPartial?.Invoke(RenderPrefix(prepared, translated, index, null));
                continue;
            }
            current++;
            onProgress(current, total);
            string leading = new([.. chunk.Text.TakeWhile(c => char.IsWhiteSpace(c) && c != '\n' && c != '\r')]);
            string trailing = new([.. chunk.Text.Reverse().TakeWhile(c => char.IsWhiteSpace(c) && c != '\n' && c != '\r').Reverse()]);

            string core;
            if (backend.Config != null)
            {
                if (current > 1 && backend.Config.Provider == TranslationProviderKind.Baidu) await Task.Delay(1050, ct);
                else if (current > 1 && backend.Config.Provider == TranslationProviderKind.Youdao) await Task.Delay(350, ct);
                var inner = chunk.Text.Trim();
                var result = await TranslationClient.TranslateAsync(inner, source, target, backend.Config, ct, isHtml: format == TranslationFormat.Html);
                var trimmed = result.Trim();
                core = format == TranslationFormat.Markdown ? RestoreMarkdownPrefixes(inner, trimmed) : trimmed;
            }
            else
            {
                var endpoint = backend.Endpoint!;
                var prompt = MakePrompt(source, target, format, current, total);
                var messages = new List<AiMessage>
                {
                    AiMessage.System(prompt),
                    AiMessage.User(AiMessagePart.FromText(chunk.Text)),
                };
                var streamed = new StringBuilder();
                bool gotChunk = false;
                try
                {
                    await foreach (var delta in AiClient.StreamAsync(endpoint, messages, ct, backend.AllowHttp))
                    {
                        ct.ThrowIfCancellationRequested();
                        streamed.Append(delta);
                        gotChunk = true;
                        onPartial?.Invoke(RenderPrefix(prepared, translated, index, leading + streamed.ToString().Trim('\r', '\n')));
                    }
                }
                catch (OperationCanceledException)
                {
                    throw;
                }
                catch
                {
                    if (gotChunk) throw;
                    var fallback = await AiClient.CompleteAsync(endpoint, messages, ct, backend.AllowHttp);
                    streamed.Clear();
                    streamed.Append(fallback);
                }
                core = streamed.ToString().Trim();
            }

            ct.ThrowIfCancellationRequested();
            if (core.Length == 0) throw new InvalidOperationException("翻译接口没有返回内容");
            translated[index] = leading + core + trailing;
            onPartial?.Invoke(RenderPrefix(prepared, translated, index, null));
        }

        var output = new StringBuilder(prepared.Leading);
        for (int i = 0; i < prepared.Chunks.Count; i++)
        {
            output.Append(translated.TryGetValue(i, out var t) ? t : prepared.Chunks[i].Text);
            output.Append(prepared.Chunks[i].SeparatorAfter);
        }
        return output.ToString();
    }

    static string RenderPrefix(PreparedDocument prepared, Dictionary<int, string> translated, int limitIndex, string? currentText)
    {
        var sb = new StringBuilder(prepared.Leading);
        for (int i = 0; i <= limitIndex; i++)
        {
            var chunk = prepared.Chunks[i];
            if (i == limitIndex && currentText != null)
            {
                sb.Append(currentText);
                continue;
            }
            sb.Append(translated.TryGetValue(i, out var t) ? t : chunk.Text);
            if (i < limitIndex) sb.Append(chunk.SeparatorAfter);
        }
        return sb.ToString();
    }

    static string MakePrompt(TranslationLanguage? source, TranslationLanguage target, TranslationFormat format, int chunkIndex, int chunkCount)
    {
        var parts = new List<string>
        {
            $"你是专业翻译助手。请把用户提供的文本翻译成{target.Prompt}。",
            source != null
                ? $"源语言是{source.Prompt}，请确保准确理解后再翻译。"
                : "请先自动识别源语言，再准确翻译。",
        };
        parts.Add(format switch
        {
            TranslationFormat.Markdown => "输入是 Markdown 文档。请严格保留原有 Markdown 格式和结构：标题的 #、列表符号和编号、缩进、粗体/斜体标记、链接和图片地址、引用 >、分隔线、表格的竖线和分隔行、代码块围栏及其中的代码、行内代码、HTML 标签等都保持原样；只翻译自然语言正文。表格必须保持相同的行数和列数，段落之间空行数量不变。",
            TranslationFormat.Html => "输入是 HTML 文档。请严格保留所有 HTML 标签、属性、类名、ID、链接地址、图片地址、脚本、样式和注释不变，只翻译标签之间的自然语言文本；保持原有的标签嵌套、换行和空白结构，不要新增或删除标签，不要改变属性值。",
            _ => "输入是纯文本。请严格保留原有段落分段、换行、空行、缩进、列表符号、编号、制表符或空格对齐的表格列，以及 {name}、%s、{{var}} 这类占位符不变；只翻译自然语言内容。",
        });
        parts.Add("无论输入是什么格式，都只输出翻译后的正文本身：不要解释、不要总结、不要添加“译文：”等前缀，也不要给整个输出额外加上代码块围栏。");
        if (chunkCount > 1)
        {
            parts.Add($"这是一篇长文档的第 {chunkIndex}/{chunkCount} 段，请只翻译本段并保持本段的原有格式、换行和空行，不要补充上下文或合并段落。");
        }
        return string.Join("\n", parts);
    }

    static PreparedDocument Prepare(string text, TranslationFormat format, int maxCharacters)
    {
        var normalized = text.Replace("\r\n", "\n");
        var lines = normalized.Split('\n');
        var lineStarts = new int[lines.Length];
        int offset = 0;
        for (int i = 0; i < lines.Length; i++)
        {
            lineStarts[i] = offset;
            offset += lines[i].Length + 1;
        }

        var isContent = new bool[lines.Length];
        bool inFence = false;
        string fenceMarker = "";
        bool tracksFence = format is TranslationFormat.Markdown or TranslationFormat.Auto;
        for (int i = 0; i < lines.Length; i++)
        {
            var trimmed = lines[i].Trim();
            if (tracksFence)
            {
                if (inFence)
                {
                    isContent[i] = true;
                    if (trimmed.StartsWith(fenceMarker, StringComparison.Ordinal)) inFence = false;
                    continue;
                }
                if (trimmed.StartsWith("```", StringComparison.Ordinal) || trimmed.StartsWith("~~~", StringComparison.Ordinal))
                {
                    isContent[i] = true;
                    inFence = true;
                    fenceMarker = trimmed[..3];
                    continue;
                }
            }
            isContent[i] = trimmed.Length > 0;
        }

        var units = new List<Unit>();
        int idx = 0;
        int? firstUnitLocation = null;
        while (idx < lines.Length)
        {
            if (!isContent[idx]) { idx++; continue; }
            int startLine = idx;
            while (idx < lines.Length && isContent[idx]) idx++;
            int endLine = idx - 1;
            int start = lineStarts[startLine];
            int end = lineStarts[endLine] + lines[endLine].Length;
            var unitText = normalized[start..end];
            firstUnitLocation ??= start;
            int nextStart = normalized.Length;
            for (int scan = endLine + 1; scan < lines.Length; scan++)
            {
                if (isContent[scan]) { nextStart = lineStarts[scan]; break; }
            }
            var separator = normalized[end..Math.Max(end, nextStart)];
            units.Add(new Unit(unitText, separator, IsSkippableBlock(unitText, format)));
        }

        var leading = firstUnitLocation.HasValue ? normalized[..firstUnitLocation.Value] : normalized;
        if (units.Count == 0) return new PreparedDocument(normalized, []);

        var chunks = new List<Chunk>();
        idx = 0;
        while (idx < units.Count)
        {
            var unit = units[idx];
            if (unit.Skip)
            {
                chunks.Add(new Chunk(unit.Text, unit.SeparatorAfter, false));
                idx++;
                continue;
            }
            if (unit.Text.Length > maxCharacters)
            {
                var pieces = SplitOversized(unit.Text, format, maxCharacters);
                for (int p = 0; p < pieces.Count; p++)
                {
                    var sep = p == pieces.Count - 1 ? unit.SeparatorAfter : pieces[p].Separator;
                    chunks.Add(new Chunk(pieces[p].Text, sep, true));
                }
                idx++;
                continue;
            }
            var combined = unit.Text;
            var sepAfter = unit.SeparatorAfter;
            int next = idx + 1;
            while (next < units.Count && !units[next].Skip)
            {
                var cand = units[next];
                if (combined.Length + sepAfter.Length + cand.Text.Length > maxCharacters) break;
                combined += sepAfter + cand.Text;
                sepAfter = cand.SeparatorAfter;
                next++;
            }
            chunks.Add(new Chunk(combined, sepAfter, true));
            idx = next;
        }
        return new PreparedDocument(leading, chunks);
    }

    static readonly Regex MarkdownLinePrefixRegex = new(@"^(\s*(?:#{1,6}|>|[-*+]|\d+\.)\s+)", RegexOptions.Compiled);

    static bool IsSkippableBlock(string text, TranslationFormat format)
    {
        var trimmed = text.Trim();
        if (trimmed.Length == 0) return false;
        if (!trimmed.Contains('\n'))
        {
            var lower = trimmed.ToLowerInvariant();
            if ((lower.StartsWith("http://", StringComparison.Ordinal) || lower.StartsWith("https://", StringComparison.Ordinal))
                && !trimmed.Contains(' '))
            {
                return true;
            }
            if (format is TranslationFormat.Markdown or TranslationFormat.Auto)
            {
                var compact = trimmed.Replace(" ", "");
                if (compact.Length >= 3 && (compact.All(c => c == '-') || compact.All(c => c == '*') || compact.All(c => c == '_')))
                    return true;
            }
        }
        if (format is TranslationFormat.Markdown or TranslationFormat.Auto)
        {
            var lines = trimmed.Split('\n');
            if (lines.Length >= 2)
            {
                var first = lines[0].Trim();
                if (first.StartsWith("```", StringComparison.Ordinal) || first.StartsWith("~~~", StringComparison.Ordinal))
                {
                    var marker = first[..3];
                    if (lines[^1].Trim().StartsWith(marker, StringComparison.Ordinal)) return true;
                }
            }
        }
        if (format == TranslationFormat.Html)
        {
            var lower = trimmed.ToLowerInvariant();
            foreach (var tag in new[] { "pre", "script", "style" })
            {
                if (lower.StartsWith($"<{tag}", StringComparison.Ordinal) && lower.EndsWith($"</{tag}>", StringComparison.Ordinal))
                    return true;
            }
        }
        return false;
    }

    static string RestoreMarkdownPrefixes(string source, string translated)
    {
        var srcLines = source.Split('\n');
        var tgtLines = translated.Split('\n');
        if (srcLines.Length != tgtLines.Length) return translated;
        var output = new string[srcLines.Length];
        for (int i = 0; i < srcLines.Length; i++)
        {
            var m = MarkdownLinePrefixRegex.Match(srcLines[i]);
            if (m.Success)
            {
                var prefix = m.Groups[1].Value;
                var marker = prefix.Trim();
                var body = tgtLines[i].TrimStart();
                if (body.StartsWith(marker, StringComparison.Ordinal))
                {
                    body = body[marker.Length..].TrimStart();
                    output[i] = prefix + body;
                    continue;
                }
            }
            output[i] = tgtLines[i];
        }
        return string.Join("\n", output);
    }

    static List<Piece> SplitOversized(string text, TranslationFormat format, int maxCharacters)
    {
        if (text.Contains('\n'))
        {
            var lines = text.Split('\n');
            var pieces = new List<Piece>();
            var currentLines = new List<string>();
            int currentLen = 0;
            foreach (var line in lines)
            {
                if (line.Length > maxCharacters)
                {
                    if (currentLines.Count > 0)
                    {
                        pieces.Add(new Piece(string.Join("\n", currentLines), "\n"));
                        currentLines.Clear();
                        currentLen = 0;
                    }
                    var split = SplitLongLine(line, format, maxCharacters);
                    for (int i = 0; i < split.Count; i++)
                        pieces.Add(new Piece(split[i], i == split.Count - 1 ? "\n" : ""));
                    continue;
                }
                int added = currentLines.Count == 0 ? line.Length : line.Length + 1;
                if (currentLen + added > maxCharacters && currentLines.Count > 0)
                {
                    pieces.Add(new Piece(string.Join("\n", currentLines), "\n"));
                    currentLines = [line];
                    currentLen = line.Length;
                }
                else
                {
                    currentLines.Add(line);
                    currentLen += added;
                }
            }
            if (currentLines.Count > 0) pieces.Add(new Piece(string.Join("\n", currentLines), "\n"));
            return pieces;
        }
        return SplitLongLine(text, format, maxCharacters).Select(p => new Piece(p, "")).ToList();
    }

    static List<string> SplitLongLine(string line, TranslationFormat format, int maxCharacters)
    {
        if (line.Length <= maxCharacters) return [line];
        var breaks = new HashSet<char> { '.', '!', '?', '。', '！', '？', ';', '；' };
        var pieces = new List<string>();
        int start = 0;
        int count = 0;
        int? lastBreak = null;
        for (int i = 0; i < line.Length; i++)
        {
            char c = line[i];
            count++;
            if (format == TranslationFormat.Html && c == '>') lastBreak = i + 1;
            else if (format != TranslationFormat.Html && breaks.Contains(c)) lastBreak = i + 1;
            if (count >= maxCharacters)
            {
                int cut = lastBreak ?? (i + 1);
                if (cut > start)
                {
                    pieces.Add(line[start..cut]);
                    start = cut;
                    i = cut - 1;
                    count = 0;
                    lastBreak = null;
                }
            }
        }
        if (start < line.Length) pieces.Add(line[start..]);
        return pieces;
    }
}

sealed record OcrLine(string Text, RectangleF Box);
sealed record OcrTextBlock(RectangleF Box, string Text);
sealed record OcrFormattedText(string Text, string? Html);
sealed record OcrFormattedParagraph(string Text, int Start, int Length, List<int> LineIndices, RectangleF Box, bool IsTable);
sealed record OcrFormattedLineSpan(int LineIndex, int Start, int Length);
sealed record OcrFormattedDocument(string Text, string? Html, List<OcrFormattedParagraph> Paragraphs, List<OcrFormattedLineSpan> LineSpans);

static class WinOcr
{
    public static async Task<List<OcrLine>> RecognizeAsync(Bitmap bitmap, CancellationToken ct = default)
    {
        var tempPath = Path.Combine(Path.GetTempPath(), $"tietu-ocr-{Guid.NewGuid():N}.png");
        try
        {
            using (var clone = CaptureItem.CloneBitmap(bitmap))
            {
                clone.Save(tempPath, ImageFormat.Png);
            }
            var lines = await RunWindowsRuntimeOcrAsync(tempPath, ct);
            if (lines.Count > 0) return Arrange(lines);

            // 若系统未安装对应 OCR 语言包但配置了可识图 AI，则回退到整图识别文本
            if (AiClient.IsConfigured() && Program.Settings.AiSendImages)
            {
                var dataUrl = AiClient.BitmapToDataUrl(bitmap);
                var reply = await AiClient.CompleteAsync(AiClient.CurrentEndpoint(),
                [
                    AiMessage.System("请原样识别图片中的所有可见文字，按从上到下的行顺序输出，不要解释或翻译。"),
                    AiMessage.User(AiMessagePart.FromText("请提取图中的全部文字："), AiMessagePart.FromImageDataUrl(dataUrl)),
                ], ct);
                var aiLines = reply.Replace("\r\n", "\n")
                    .Split('\n', StringSplitOptions.RemoveEmptyEntries)
                    .Select(s => s.Trim())
                    .Where(s => s.Length > 0)
                    .ToList();
                float step = aiLines.Count > 0 ? 1f / Math.Max(1, aiLines.Count) : 1f;
                for (int i = 0; i < aiLines.Count; i++)
                {
                    lines.Add(new OcrLine(aiLines[i], new RectangleF(0.02f, i * step, 0.96f, Math.Max(0.02f, step * 0.8f))));
                }
                return lines;
            }
            return [];
        }
        finally
        {
            try { if (File.Exists(tempPath)) File.Delete(tempPath); } catch { }
        }
    }

    static async Task<List<OcrLine>> RunWindowsRuntimeOcrAsync(string pngPath, CancellationToken ct)
    {
        const string script = """
            $ErrorActionPreference = 'Stop'
            Add-Type -AssemblyName System.Runtime.WindowsRuntime
            $null = [Windows.Storage.StorageFile, Windows.Storage, ContentType=WindowsRuntime]
            $null = [Windows.Graphics.Imaging.BitmapDecoder, Windows.Graphics.Imaging, ContentType=WindowsRuntime]
            $null = [Windows.Media.Ocr.OcrEngine, Windows.Foundation, ContentType=WindowsRuntime]
            $asTaskGeneric = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object { $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1' })[0]
            function Await($WinRtTask, $ResultType) {
              $asTask = $asTaskGeneric.MakeGenericMethod($ResultType)
              $netTask = $asTask.Invoke($null, @($WinRtTask))
              $netTask.Wait(-1) | Out-Null
              $netTask.Result
            }
            $file = Await ([Windows.Storage.StorageFile]::GetFileFromPathAsync($env:TIETU_OCR_PATH)) ([Windows.Storage.StorageFile])
            $stream = Await ($file.OpenAsync([Windows.Storage.FileAccessMode]::Read)) ([Windows.Storage.Streams.IRandomAccessStream])
            $decoder = Await ([Windows.Graphics.Imaging.BitmapDecoder]::CreateAsync($stream)) ([Windows.Graphics.Imaging.BitmapDecoder])
            $bitmap = Await ($decoder.GetSoftwareBitmapAsync()) ([Windows.Graphics.Imaging.SoftwareBitmap])
            $engine = [Windows.Media.Ocr.OcrEngine]::TryCreateFromUserProfileLanguages()
            if ($null -eq $engine) { $engine = [Windows.Media.Ocr.OcrEngine]::TryCreateFromLanguage([Windows.Globalization.Language]::new('en-US')) }
            if ($null -eq $engine) { exit 0 }
            $result = Await ($engine.RecognizeAsync($bitmap)) ([Windows.Media.Ocr.OcrResult])
            $w = [double]$bitmap.PixelWidth; $h = [double]$bitmap.PixelHeight
            if ($w -le 0 -or $h -le 0) { exit 0 }
            $items = @(foreach ($line in $result.Lines) {
              $words = $line.Words
              if ($words.Count -eq 0) { continue }
              $minX = ($words | ForEach-Object { $_.BoundingRect.X } | Measure-Object -Minimum).Minimum
              $minY = ($words | ForEach-Object { $_.BoundingRect.Y } | Measure-Object -Minimum).Minimum
              $maxX = ($words | ForEach-Object { $_.BoundingRect.X + $_.BoundingRect.Width } | Measure-Object -Maximum).Maximum
              $maxY = ($words | ForEach-Object { $_.BoundingRect.Y + $_.BoundingRect.Height } | Measure-Object -Maximum).Maximum
              [PSCustomObject]@{
                t = $line.Text
                x = $minX / $w
                y = $minY / $h
                w = ($maxX - $minX) / $w
                h = ($maxY - $minY) / $h
              }
            })
            if ($items.Count -gt 0) { $items | ConvertTo-Json -Compress }
            """;

        var encoded = Convert.ToBase64String(Encoding.Unicode.GetBytes(script));
        var psi = new ProcessStartInfo
        {
            FileName = "powershell.exe",
            Arguments = $"-NoProfile -NonInteractive -STA -EncodedCommand {encoded}",
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            StandardOutputEncoding = Encoding.UTF8,
        };
        psi.Environment["TIETU_OCR_PATH"] = pngPath;

        var result = new List<OcrLine>();
        try
        {
            using var proc = Process.Start(psi);
            if (proc == null) return result;
            var stdoutTask = proc.StandardOutput.ReadToEndAsync(ct);
            await proc.WaitForExitAsync(ct);
            var stdout = (await stdoutTask).Trim();
            if (string.IsNullOrEmpty(stdout)) return result;

            using var doc = JsonDocument.Parse(stdout);
            if (doc.RootElement.ValueKind == JsonValueKind.Array)
            {
                foreach (var el in doc.RootElement.EnumerateArray()) ParseLine(el, result);
            }
            else if (doc.RootElement.ValueKind == JsonValueKind.Object)
            {
                ParseLine(doc.RootElement, result);
            }
        }
        catch
        {
        }
        return result;
    }

    static void ParseLine(JsonElement el, List<OcrLine> output)
    {
        var text = el.TryGetProperty("t", out var t) ? t.GetString()?.Trim() ?? "" : "";
        if (text.Length == 0) return;
        float x = el.TryGetProperty("x", out var px) ? (float)px.GetDouble() : 0;
        float y = el.TryGetProperty("y", out var py) ? (float)py.GetDouble() : 0;
        float w = el.TryGetProperty("w", out var pw) ? (float)pw.GetDouble() : 0;
        float h = el.TryGetProperty("h", out var ph) ? (float)ph.GetDouble() : 0;
        output.Add(new OcrLine(text, new RectangleF(x, y, Math.Max(0.005f, w), Math.Max(0.005f, h))));
    }

    static List<OcrLine> Arrange(List<OcrLine> lines)
    {
        return lines.OrderBy(l => l.Box.Top + l.Box.Height / 2f).ThenBy(l => l.Box.Left).ToList();
    }

    public static List<OcrTextBlock> TextBlocks(List<OcrLine> lines)
    {
        if (lines.Count == 0) return [];
        var sorted = Arrange(lines);
        var rows = new List<(List<OcrLine> Lines, float MidY, float Height)>();
        foreach (var line in sorted)
        {
            float midY = line.Box.Top + line.Box.Height / 2f;
            float threshold = Math.Max(0.012f, Math.Min(line.Box.Height, rows.Count > 0 ? rows[^1].Height : line.Box.Height) * 0.55f);
            if (rows.Count > 0 && Math.Abs(midY - rows[^1].MidY) <= threshold)
            {
                var last = rows[^1];
                last.Lines.Add(line);
                float avgY = last.Lines.Average(l => l.Box.Top + l.Box.Height / 2f);
                float avgH = last.Lines.Average(l => l.Box.Height);
                rows[^1] = (last.Lines, avgY, avgH);
            }
            else
            {
                rows.Add(([line], midY, line.Box.Height));
            }
        }

        var blocks = new List<OcrTextBlock>();
        RectangleF? paraBox = null;
        var paraLines = new List<string>();
        RectangleF? paraLast = null;

        void Flush()
        {
            if (paraBox.HasValue && paraLines.Count > 0)
            {
                blocks.Add(new OcrTextBlock(paraBox.Value, string.Join("\n", paraLines)));
            }
            paraBox = null;
            paraLines.Clear();
            paraLast = null;
        }

        foreach (var row in rows)
        {
            var cells = row.Lines.OrderBy(l => l.Box.Left).ToList();
            if (cells.Count > 1)
            {
                Flush();
                foreach (var cell in cells) blocks.Add(new OcrTextBlock(cell.Box, cell.Text));
                continue;
            }
            var c = cells[0];
            if (paraLast.HasValue)
            {
                var last = paraLast.Value;
                float gap = c.Box.Top - last.Bottom;
                float avgH = (last.Height + c.Box.Height) / 2f;
                bool alignedLeft = Math.Abs(last.Left - c.Box.Left) <= Math.Max(0.03f, avgH * 1.2f);
                bool alignedCenter = Math.Abs((last.Left + last.Width / 2f) - (c.Box.Left + c.Box.Width / 2f)) <= Math.Max(0.04f, avgH * 1.5f);
                if (gap >= -0.02f && gap <= Math.Max(0.02f, avgH * 1.0f) && (alignedLeft || alignedCenter))
                {
                    paraBox = RectangleF.Union(paraBox!.Value, c.Box);
                    paraLines.Add(c.Text);
                    paraLast = c.Box;
                    continue;
                }
            }
            Flush();
            paraBox = c.Box;
            paraLines.Add(c.Text);
            paraLast = c.Box;
        }
        Flush();
        return blocks;
    }

    public static OcrFormattedDocument FormattedDocument(List<OcrLine> lines)
    {
        if (lines.Count == 0) return new OcrFormattedDocument("", null, [], []);
        var sorted = Arrange(lines);
        var indexed = new List<(int OrigIndex, OcrLine Line)>(lines.Count);
        for (int i = 0; i < lines.Count; i++) indexed.Add((i, lines[i]));
        indexed.Sort((a, b) =>
        {
            float ay = a.Line.Box.Top + a.Line.Box.Height / 2f;
            float by = b.Line.Box.Top + b.Line.Box.Height / 2f;
            int cmp = ay.CompareTo(by);
            return cmp != 0 ? cmp : a.Line.Box.Left.CompareTo(b.Line.Box.Left);
        });

        var rows = new List<List<(int OrigIndex, OcrLine Line)>>();
        foreach (var item in indexed)
        {
            float midY = item.Line.Box.Top + item.Line.Box.Height / 2f;
            if (rows.Count > 0)
            {
                float prevY = rows[^1].Average(x => x.Line.Box.Top + x.Line.Box.Height / 2f);
                float prevH = rows[^1].Average(x => x.Line.Box.Height);
                float threshold = Math.Max(0.012f, Math.Min(item.Line.Box.Height, prevH) * 0.55f);
                if (Math.Abs(midY - prevY) <= threshold)
                {
                    rows[^1].Add(item);
                    continue;
                }
            }
            rows.Add([item]);
        }

        var builtRows = new List<(
            string Text,
            List<(int OrigIndex, int Offset, int Len)> Offsets,
            RectangleF Box,
            float Top,
            float Bottom,
            float Height,
            float MinX,
            float MaxX,
            bool IsTable,
            List<string> CellTexts)>();

        foreach (var row in rows)
        {
            var cells = row.OrderBy(x => x.Line.Box.Left).ToList();
            float rowTop = cells.Min(c => c.Line.Box.Top);
            float rowBottom = cells.Max(c => c.Line.Box.Bottom);
            float rowHeight = cells.Average(c => c.Line.Box.Height);
            float minX = cells.Min(c => c.Line.Box.Left);
            float maxX = cells.Max(c => c.Line.Box.Right);
            var rowBox = cells[0].Line.Box;

            var sb = new StringBuilder();
            var offsets = new List<(int OrigIndex, int Offset, int Len)>();
            var cellTexts = new List<string>(cells.Count);
            for (int i = 0; i < cells.Count; i++)
            {
                rowBox = RectangleF.Union(rowBox, cells[i].Line.Box);
                if (i > 0)
                {
                    float gap = cells[i].Line.Box.Left - cells[i - 1].Line.Box.Right;
                    sb.Append(gap > Math.Max(rowHeight * 0.8f, 0.012f) ? "\t" : " ");
                }
                int start = sb.Length;
                sb.Append(cells[i].Line.Text);
                offsets.Add((cells[i].OrigIndex, start, cells[i].Line.Text.Length));
                cellTexts.Add(cells[i].Line.Text);
            }
            builtRows.Add((sb.ToString(), offsets, rowBox, rowTop, rowBottom, rowHeight, minX, maxX, cells.Count > 1, cellTexts));
        }

        var groups = new List<List<int>>();
        for (int i = 0; i < builtRows.Count; i++)
        {
            var row = builtRows[i];
            if (groups.Count > 0)
            {
                var cur = groups[^1];
                var prev = builtRows[cur[^1]];
                float gap = row.Top - prev.Bottom;
                float avgH = Math.Max(0.01f, (prev.Height + row.Height) / 2f);
                float groupMaxX = cur.Max(idx => builtRows[idx].MaxX);
                bool sameKind = prev.IsTable == row.IsTable;
                bool smallGap = gap <= avgH * 1.15f;
                bool aligned = prev.IsTable || Math.Abs(row.MinX - prev.MinX) <= Math.Max(0.06f, avgH * 3.0f);
                bool prevWrapped = prev.IsTable || prev.MaxX >= groupMaxX - Math.Max(0.09f, avgH * 3.5f);
                if (sameKind && smallGap && aligned && prevWrapped)
                {
                    cur.Add(i);
                    continue;
                }
            }
            groups.Add([i]);
        }

        var full = new StringBuilder();
        var paragraphs = new List<OcrFormattedParagraph>();
        var lineSpans = new List<OcrFormattedLineSpan>();

        foreach (var group in groups)
        {
            if (full.Length > 0) full.Append("\r\n\r\n");
            int paraStart = full.Length;
            var paraSb = new StringBuilder();
            var paraLines = new List<int>();
            var paraBox = builtRows[group[0]].Box;
            bool isTable = false;

            for (int r = 0; r < group.Count; r++)
            {
                var row = builtRows[group[r]];
                if (r > 0)
                {
                    full.Append("\r\n");
                    paraSb.Append("\r\n");
                }
                int rowBase = full.Length;
                full.Append(row.Text);
                paraSb.Append(row.Text);
                paraBox = RectangleF.Union(paraBox, row.Box);
                if (row.IsTable) isTable = true;
                foreach (var (origIdx, offset, len) in row.Offsets)
                {
                    paraLines.Add(origIdx);
                    lineSpans.Add(new OcrFormattedLineSpan(origIdx, rowBase + offset, len));
                }
            }
            paragraphs.Add(new OcrFormattedParagraph(paraSb.ToString(), paraStart, paraSb.Length, paraLines, paraBox, isTable));
        }

        int multiColRows = builtRows.Count(r => r.IsTable);
        string? html = null;
        if (multiColRows >= 1)
        {
            var h = new StringBuilder("<table><tbody>");
            foreach (var r in builtRows)
            {
                h.Append("<tr>");
                foreach (var c in r.CellTexts)
                {
                    h.Append("<td>").Append(WebUtility.HtmlEncode(c)).Append("</td>");
                }
                h.Append("</tr>");
            }
            h.Append("</tbody></table>");
            html = h.ToString();
        }
        return new OcrFormattedDocument(full.ToString(), html, paragraphs, lineSpans);
    }

    public static OcrFormattedText FormattedText(List<OcrLine> lines)
    {
        var doc = FormattedDocument(lines);
        return new OcrFormattedText(doc.Text, doc.Html);
    }
}

static class UpdateChecker
{
    const string DefaultDownloadUrl = "https://github.com/Augustswe/juxta/releases/latest";
    const string ManifestUrl = "https://raw.githubusercontent.com/Augustswe/juxta/main/version.json";
    public static string? AvailableVersion { get; private set; }
    static string availableNotes = "";
    static string availableDownload = DefaultDownloadUrl;
    static string availablePackageUrl = "";
    static bool checking;
    static bool updating;

    public static void CheckOnLaunch()
    {
        if (checking) return;
        _ = CheckAsync(userInitiated: false);
    }

    public static void CheckManually()
    {
        if (AvailableVersion != null)
        {
            Present(AvailableVersion, availableNotes, availableDownload, availablePackageUrl);
            return;
        }
        if (checking) return;
        _ = CheckAsync(userInitiated: true);
    }

    static async Task CheckAsync(bool userInitiated)
    {
        checking = true;
        try
        {
            using var client = new HttpClient { Timeout = TimeSpan.FromSeconds(10) };
            var url = $"{ManifestUrl}?t={DateTimeOffset.UtcNow.ToUnixTimeSeconds()}";
            var json = await client.GetStringAsync(url);
            using var doc = JsonDocument.Parse(json);
            var root = doc.RootElement;
            var latest = root.TryGetProperty("version", out var v) ? (v.GetString() ?? "").Trim() : "";
            if (!IsNewer(latest, Program.AppVersion))
            {
                AvailableVersion = null;
                Program.RunOnUi(() => Program.RefreshTrayUpdateState());
                if (userInitiated)
                {
                    Program.RunOnUi(() => Windows.Win32.PInvoke.MessageBox(
                        Program.MessageWindow,
                        $"当前版本 v{Program.AppVersion}，没有发现新版本。",
                        "已是最新版本",
                        Windows.Win32.UI.WindowsAndMessaging.MESSAGEBOX_STYLE.MB_OK | Windows.Win32.UI.WindowsAndMessaging.MESSAGEBOX_STYLE.MB_ICONINFORMATION));
                }
                return;
            }
            string notes = root.TryGetProperty("notes", out var n) ? (n.GetString() ?? "").Trim() : "";
            string dl = root.TryGetProperty("download_url", out var d) ? (d.GetString() ?? "") : "";
            if (string.IsNullOrWhiteSpace(dl) && root.TryGetProperty("release_url", out var r)) dl = r.GetString() ?? "";
            if (string.IsNullOrWhiteSpace(dl)) dl = DefaultDownloadUrl;
            string winUrl = root.TryGetProperty("windows_url", out var w) ? (w.GetString() ?? "").Trim() : "";
            if (string.IsNullOrWhiteSpace(winUrl) && dl.EndsWith(".zip", StringComparison.OrdinalIgnoreCase)) winUrl = dl;

            AvailableVersion = latest;
            availableNotes = notes;
            availableDownload = dl;
            availablePackageUrl = winUrl;
            Program.RunOnUi(() => Program.RefreshTrayUpdateState());

            if (userInitiated || Program.Settings.LastUpdateNotifiedVersion != latest)
            {
                Program.Settings.LastUpdateNotifiedVersion = latest;
                Program.SaveSettings();
                Program.RunOnUi(() =>
                {
                    Program.RefreshTrayUpdateState();
                    Program.ShowUpdateBalloon(latest, notes);
                    Present(latest, notes, dl, winUrl);
                });
            }
        }
        catch (Exception ex)
        {
            if (userInitiated)
            {
                Program.RunOnUi(() => Windows.Win32.PInvoke.MessageBox(
                    Program.MessageWindow,
                    "检查更新失败：" + ex.Message,
                    "检查更新",
                    Windows.Win32.UI.WindowsAndMessaging.MESSAGEBOX_STYLE.MB_OK | Windows.Win32.UI.WindowsAndMessaging.MESSAGEBOX_STYLE.MB_ICONERROR));
            }
        }
        finally
        {
            checking = false;
        }
    }

    static void Present(string version, string notes, string downloadUrl, string packageUrl)
    {
        if (updating)
        {
            Windows.Win32.PInvoke.MessageBox(
                Program.MessageWindow,
                $"正在后台下载并安装 v{version}，完成后会自动重启。",
                "正在更新",
                Windows.Win32.UI.WindowsAndMessaging.MESSAGEBOX_STYLE.MB_OK | Windows.Win32.UI.WindowsAndMessaging.MESSAGEBOX_STYLE.MB_ICONINFORMATION);
            return;
        }

        var body = $"当前版本 v{Program.AppVersion}。";
        if (!string.IsNullOrEmpty(notes)) body += $"\n\n{notes}";

        if (!string.IsNullOrWhiteSpace(packageUrl))
        {
            body += "\n\n是否立即更新并重启？";
            var res = Windows.Win32.PInvoke.MessageBox(
                Program.MessageWindow,
                body,
                $"发现新版本 v{version}",
                Windows.Win32.UI.WindowsAndMessaging.MESSAGEBOX_STYLE.MB_YESNO | Windows.Win32.UI.WindowsAndMessaging.MESSAGEBOX_STYLE.MB_ICONINFORMATION);
            if (res == Windows.Win32.UI.WindowsAndMessaging.MESSAGEBOX_RESULT.IDYES)
            {
                _ = InstallAsync(version, packageUrl, downloadUrl);
            }
        }
        else
        {
            body += "\n\n是否打开下载页面？";
            var res = Windows.Win32.PInvoke.MessageBox(
                Program.MessageWindow,
                body,
                $"发现新版本 v{version}",
                Windows.Win32.UI.WindowsAndMessaging.MESSAGEBOX_STYLE.MB_YESNO | Windows.Win32.UI.WindowsAndMessaging.MESSAGEBOX_STYLE.MB_ICONINFORMATION);
            if (res == Windows.Win32.UI.WindowsAndMessaging.MESSAGEBOX_RESULT.IDYES)
            {
                OpenBrowser(downloadUrl);
            }
        }
    }

    static void OpenBrowser(string url)
    {
        try { Process.Start(new ProcessStartInfo(url) { UseShellExecute = true }); } catch { }
    }

    static async Task InstallAsync(string version, string packageUrl, string fallbackUrl)
    {
        if (updating) return;
        updating = true;
        string? staging = null;
        try
        {
            var currentExe = Environment.ProcessPath;
            if (string.IsNullOrWhiteSpace(currentExe) || !currentExe.EndsWith(".exe", StringComparison.OrdinalIgnoreCase))
            {
                throw new InvalidOperationException("无法识别当前程序路径。");
            }
            staging = Path.Combine(Path.GetTempPath(), $"juxta-update-{Guid.NewGuid():N}");
            var extractDir = Path.Combine(staging, "extracted");
            Directory.CreateDirectory(extractDir);
            var zipPath = Path.Combine(staging, "update.zip");

            using (var client = new HttpClient { Timeout = TimeSpan.FromMinutes(3) })
            using (var resp = await client.GetAsync(packageUrl, HttpCompletionOption.ResponseHeadersRead))
            {
                resp.EnsureSuccessStatusCode();
                await using var fs = new FileStream(zipPath, FileMode.Create, FileAccess.Write, FileShare.None);
                await resp.Content.CopyToAsync(fs);
            }

            System.IO.Compression.ZipFile.ExtractToDirectory(zipPath, extractDir, overwriteFiles: true);
            var exes = Directory.GetFiles(extractDir, "*.exe", SearchOption.AllDirectories);
            var newExe = exes.FirstOrDefault(p => string.Equals(Path.GetFileName(p), Path.GetFileName(currentExe), StringComparison.OrdinalIgnoreCase))
                ?? exes.FirstOrDefault();
            if (string.IsNullOrWhiteSpace(newExe) || new FileInfo(newExe).Length < 100_000)
            {
                throw new InvalidOperationException("更新包里没有找到完整的程序文件。");
            }

            var scriptPath = Path.Combine(staging, "apply-update.ps1");
            int pid = Environment.ProcessId;
            static string PsQuote(string s) => "'" + s.Replace("'", "''") + "'";
            var script =
                $"$pidToWait = {pid}\r\n" +
                $"$newExe = {PsQuote(newExe)}\r\n" +
                $"$targetExe = {PsQuote(currentExe)}\r\n" +
                $"$staging = {PsQuote(staging)}\r\n" +
                "$deadline = (Get-Date).AddSeconds(20)\r\n" +
                "while ((Get-Process -Id $pidToWait -ErrorAction SilentlyContinue) -and ((Get-Date) -lt $deadline)) { Start-Sleep -Milliseconds 150 }\r\n" +
                "$backup = \"$targetExe.old\"\r\n" +
                "Remove-Item -LiteralPath $backup -Force -ErrorAction SilentlyContinue\r\n" +
                "try {\r\n" +
                "  if (Test-Path -LiteralPath $targetExe) { Move-Item -LiteralPath $targetExe -Destination $backup -Force }\r\n" +
                "  Move-Item -LiteralPath $newExe -Destination $targetExe -Force\r\n" +
                "  Remove-Item -LiteralPath $backup -Force -ErrorAction SilentlyContinue\r\n" +
                "  Start-Process -FilePath $targetExe -ArgumentList '--relaunch'\r\n" +
                "} catch {\r\n" +
                "  if ((Test-Path -LiteralPath $backup) -and -not (Test-Path -LiteralPath $targetExe)) {\r\n" +
                "    Move-Item -LiteralPath $backup -Destination $targetExe -Force -ErrorAction SilentlyContinue\r\n" +
                "  }\r\n" +
                "  exit 1\r\n" +
                "} finally {\r\n" +
                "  Remove-Item -LiteralPath $staging -Recurse -Force -ErrorAction SilentlyContinue\r\n" +
                "}\r\n";
            await File.WriteAllTextAsync(scriptPath, script, Encoding.UTF8);

            Process.Start(new ProcessStartInfo("powershell.exe", $"-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \"{scriptPath}\"")
            {
                UseShellExecute = false,
                CreateNoWindow = true,
            });
            Program.RunOnUi(() => Windows.Win32.PInvoke.PostQuitMessage(0));
        }
        catch (Exception ex)
        {
            updating = false;
            if (!string.IsNullOrEmpty(staging))
            {
                try { Directory.Delete(staging, recursive: true); } catch { }
            }
            Program.RunOnUi(() =>
            {
                var r = Windows.Win32.PInvoke.MessageBox(
                    Program.MessageWindow,
                    $"自动更新失败：{ex.Message}\n\n是否打开下载页手动更新？",
                    $"更新 v{version}",
                    Windows.Win32.UI.WindowsAndMessaging.MESSAGEBOX_STYLE.MB_YESNO | Windows.Win32.UI.WindowsAndMessaging.MESSAGEBOX_STYLE.MB_ICONERROR);
                if (r == Windows.Win32.UI.WindowsAndMessaging.MESSAGEBOX_RESULT.IDYES) OpenBrowser(fallbackUrl);
            });
        }
    }

    static bool IsNewer(string remote, string current)
    {
        static int[] Parse(string s) => s.Trim('v', 'V', ' ').Split('.').Select(p =>
        {
            var digits = new string([.. p.TakeWhile(char.IsDigit)]);
            return int.TryParse(digits, out var n) ? n : 0;
        }).ToArray();

        var a = Parse(remote);
        var b = Parse(current);
        int len = Math.Max(a.Length, b.Length);
        for (int i = 0; i < len; i++)
        {
            int x = i < a.Length ? a[i] : 0;
            int y = i < b.Length ? b[i] : 0;
            if (x != y) return x > y;
        }
        return false;
    }
}
