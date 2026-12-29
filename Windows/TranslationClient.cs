using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace Tietu;

enum TranslationProviderKind
{
    OpenAI,
    DeepL,
    Azure,
    Google,
    Baidu,
    Youdao,
    CustomRest,
}

static class TranslationProviderExtensions
{
    public static readonly TranslationProviderKind[] All =
    [
        TranslationProviderKind.OpenAI,
        TranslationProviderKind.DeepL,
        TranslationProviderKind.Azure,
        TranslationProviderKind.Google,
        TranslationProviderKind.Baidu,
        TranslationProviderKind.Youdao,
        TranslationProviderKind.CustomRest,
    ];

    public static string StorageKey(this TranslationProviderKind kind) => kind switch
    {
        TranslationProviderKind.OpenAI => "openAI",
        TranslationProviderKind.DeepL => "deepl",
        TranslationProviderKind.Azure => "azure",
        TranslationProviderKind.Google => "google",
        TranslationProviderKind.Baidu => "baidu",
        TranslationProviderKind.Youdao => "youdao",
        TranslationProviderKind.CustomRest => "customRest",
        _ => "deepl",
    };

    public static TranslationProviderKind Parse(string? raw) => (raw ?? "").Trim() switch
    {
        "openAI" or "openai" => TranslationProviderKind.OpenAI,
        "azure" => TranslationProviderKind.Azure,
        "google" => TranslationProviderKind.Google,
        "baidu" => TranslationProviderKind.Baidu,
        "youdao" => TranslationProviderKind.Youdao,
        "customRest" or "custom" => TranslationProviderKind.CustomRest,
        _ => TranslationProviderKind.DeepL,
    };

    public static string Title(this TranslationProviderKind kind) => kind switch
    {
        TranslationProviderKind.OpenAI => "OpenAI 兼容接口（独立翻译模型）",
        TranslationProviderKind.DeepL => "DeepL（Free / Pro）",
        TranslationProviderKind.Azure => "微软 Azure 翻译",
        TranslationProviderKind.Google => "Google 翻译（v2）",
        TranslationProviderKind.Baidu => "百度翻译开放平台",
        TranslationProviderKind.Youdao => "有道智云翻译",
        TranslationProviderKind.CustomRest => "DeepLX / LibreTranslate（自建接口）",
        _ => "DeepL",
    };

    public static string ShortTitle(this TranslationProviderKind kind) => kind switch
    {
        TranslationProviderKind.OpenAI => "独立 AI",
        TranslationProviderKind.DeepL => "DeepL",
        TranslationProviderKind.Azure => "Azure",
        TranslationProviderKind.Google => "Google",
        TranslationProviderKind.Baidu => "百度",
        TranslationProviderKind.Youdao => "有道",
        TranslationProviderKind.CustomRest => "DeepLX",
        _ => "DeepL",
    };
}

sealed class TranslationConfig
{
    public TranslationProviderKind Provider { get; init; }
    public string BaseUrl { get; init; } = "";
    public string ApiKey { get; init; } = "";
    public string SecretOrRegion { get; init; } = "";
    public string Model { get; init; } = "";
    public bool AllowHttp { get; init; }

    public bool IsConfigured => Provider switch
    {
        TranslationProviderKind.OpenAI => !string.IsNullOrWhiteSpace(BaseUrl) && !string.IsNullOrWhiteSpace(Model),
        TranslationProviderKind.DeepL or TranslationProviderKind.Azure or TranslationProviderKind.Google => !string.IsNullOrWhiteSpace(ApiKey),
        TranslationProviderKind.Baidu or TranslationProviderKind.Youdao => !string.IsNullOrWhiteSpace(ApiKey) && !string.IsNullOrWhiteSpace(SecretOrRegion),
        TranslationProviderKind.CustomRest => !string.IsNullOrWhiteSpace(BaseUrl),
        _ => false,
    };

    public AiEndpoint ToAiEndpoint() => new()
    {
        BaseUrl = BaseUrl.Trim(),
        ApiKey = ApiKey.Trim(),
        Model = Model.Trim(),
    };
}

sealed class TranslationBackend
{
    public AiEndpoint? Endpoint { get; init; }
    public TranslationConfig? Config { get; init; }
    public bool AllowHttp { get; init; }
    public bool IsDedicated { get; init; }

    public static TranslationBackend FromOpenAi(AiEndpoint endpoint, bool allowHttp, bool isDedicated) => new()
    {
        Endpoint = endpoint,
        AllowHttp = allowHttp,
        IsDedicated = isDedicated,
    };

    public static TranslationBackend FromMachine(TranslationConfig config) => new()
    {
        Config = config,
        AllowHttp = config.AllowHttp,
        IsDedicated = true,
    };
}

static class TranslationRouter
{
    public static TranslationConfig CurrentConfig() => new()
    {
        Provider = TranslationProviderExtensions.Parse(Program.Settings.TranslationApiProvider),
        BaseUrl = Program.Settings.TranslationApiEndpoint.Trim(),
        ApiKey = Program.Settings.TranslationApiKey.Trim(),
        SecretOrRegion = Program.Settings.TranslationApiSecret.Trim(),
        Model = Program.Settings.TranslationApiModel.Trim(),
        AllowHttp = Program.Settings.TranslationApiAllowHttp,
    };

    public static bool IsDedicatedConfigured()
    {
        return Program.Settings.TranslationApiEnabled && CurrentConfig().IsConfigured;
    }

    public static TranslationBackend? ActiveBackend()
    {
        if (IsDedicatedConfigured())
        {
            var cfg = CurrentConfig();
            if (cfg.Provider == TranslationProviderKind.OpenAI)
                return TranslationBackend.FromOpenAi(cfg.ToAiEndpoint(), cfg.AllowHttp, isDedicated: true);
            return TranslationBackend.FromMachine(cfg);
        }
        if (AiClient.IsConfigured())
        {
            return TranslationBackend.FromOpenAi(AiClient.CurrentEndpoint(), Program.Settings.AiAllowHttp, isDedicated: false);
        }
        return null;
    }

    public static bool IsAnyConfigured() => ActiveBackend() != null;

    public static void ClearDedicated()
    {
        Program.Settings.TranslationApiEnabled = false;
        Program.Settings.TranslationApiEndpoint = "";
        Program.Settings.TranslationApiKey = "";
        Program.Settings.TranslationApiSecret = "";
        Program.Settings.TranslationApiModel = "";
        Program.Settings.TranslationApiAllowHttp = false;
        Program.SaveSettings();
    }
}

static class TranslationClient
{
    static readonly HttpClient Client = new() { Timeout = TimeSpan.FromSeconds(60) };

    public static async Task<string> TranslateAsync(
        string text,
        TranslationLanguage? source,
        TranslationLanguage target,
        TranslationConfig config,
        CancellationToken ct = default,
        bool isHtml = false)
    {
        var results = await TranslateBatchAsync([text], source, target, config, ct, isHtml);
        return results.Count > 0 ? results[0] : "";
    }

    public static async Task<List<string>> TranslateBatchAsync(
        List<string> texts,
        TranslationLanguage? source,
        TranslationLanguage target,
        TranslationConfig config,
        CancellationToken ct = default,
        bool isHtml = false)
    {
        if (texts.Count == 0) return [];
        switch (config.Provider)
        {
            case TranslationProviderKind.DeepL:
            {
                var outList = new List<string>(texts.Count);
                foreach (var batch in ChunkedBatches(texts, maxItems: 50, maxChars: 90_000))
                {
                    ct.ThrowIfCancellationRequested();
                    outList.AddRange(await TranslateDeepLAsync(batch, source, target, config, ct, isHtml));
                }
                return outList;
            }
            case TranslationProviderKind.Azure:
            {
                var outList = new List<string>(texts.Count);
                foreach (var batch in ChunkedBatches(texts, maxItems: 100, maxChars: 45_000))
                {
                    ct.ThrowIfCancellationRequested();
                    outList.AddRange(await TranslateAzureAsync(batch, source, target, config, ct, isHtml));
                }
                return outList;
            }
            case TranslationProviderKind.Google:
            {
                var outList = new List<string>(texts.Count);
                for (int i = 0; i < texts.Count; i++)
                {
                    if (i > 0) await Task.Delay(120, ct);
                    ct.ThrowIfCancellationRequested();
                    outList.Add(await TranslateGoogleAsync(texts[i], source, target, config, ct, isHtml));
                }
                return outList;
            }
            case TranslationProviderKind.Baidu:
            {
                var outList = new List<string>(texts.Count);
                for (int i = 0; i < texts.Count; i++)
                {
                    if (i > 0) await Task.Delay(1050, ct);
                    ct.ThrowIfCancellationRequested();
                    outList.Add(await TranslateBaiduAsync(texts[i], source, target, config, ct));
                }
                return outList;
            }
            case TranslationProviderKind.Youdao:
            {
                var outList = new List<string>(texts.Count);
                for (int i = 0; i < texts.Count; i++)
                {
                    if (i > 0) await Task.Delay(350, ct);
                    ct.ThrowIfCancellationRequested();
                    outList.Add(await TranslateYoudaoAsync(texts[i], source, target, config, ct));
                }
                return outList;
            }
            case TranslationProviderKind.CustomRest:
            {
                var outList = new List<string>(texts.Count);
                for (int i = 0; i < texts.Count; i++)
                {
                    if (i > 0) await Task.Delay(150, ct);
                    ct.ThrowIfCancellationRequested();
                    outList.Add(await TranslateCustomRestAsync(texts[i], source, target, config, ct));
                }
                return outList;
            }
            default:
                throw new InvalidOperationException("OpenAI 兼容接口请通过 AiClient 调用");
        }
    }

    static List<List<string>> ChunkedBatches(List<string> texts, int maxItems, int maxChars)
    {
        var batches = new List<List<string>>();
        var current = new List<string>();
        int chars = 0;
        foreach (var text in texts)
        {
            if (current.Count > 0 && (current.Count >= maxItems || chars + text.Length > maxChars))
            {
                batches.Add(current);
                current = [];
                chars = 0;
            }
            current.Add(text);
            chars += text.Length;
        }
        if (current.Count > 0) batches.Add(current);
        return batches;
    }

    static Uri ValidateUri(string raw, bool allowHttp)
    {
        var text = (raw ?? "").Trim();
        if (!string.IsNullOrEmpty(text) && !text.Contains("://")) text = "https://" + text;
        if (!Uri.TryCreate(text, UriKind.Absolute, out var uri) ||
            (uri.Scheme != Uri.UriSchemeHttps && uri.Scheme != Uri.UriSchemeHttp))
        {
            throw new InvalidOperationException("翻译接口地址格式不正确");
        }
        if (uri.Scheme == Uri.UriSchemeHttp && !IsLocalHost(uri.Host) && !allowHttp)
        {
            throw new InvalidOperationException("默认只允许 HTTPS；若使用内网 HTTP 接口请勾选「允许 HTTP 明文接口」");
        }
        return uri;
    }

    static bool IsLocalHost(string host)
    {
        var lower = host.ToLowerInvariant();
        if (lower == "localhost" || lower == "::1" || lower.EndsWith(".local") || lower.StartsWith("127."))
            return true;
        if (IPAddress.TryParse(lower, out var ip) && ip.AddressFamily == System.Net.Sockets.AddressFamily.InterNetwork)
        {
            var b = ip.GetAddressBytes();
            return b[0] == 10 || (b[0] == 192 && b[1] == 168) || (b[0] == 172 && b[1] >= 16 && b[1] <= 31) || (b[0] == 169 && b[1] == 254);
        }
        return false;
    }

    static async Task<string> SendJsonAsync(Uri uri, Dictionary<string, string>? headers, object payload, CancellationToken ct)
    {
        using var req = new HttpRequestMessage(HttpMethod.Post, uri);
        req.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        if (headers != null)
        {
            foreach (var kv in headers) req.Headers.TryAddWithoutValidation(kv.Key, kv.Value);
        }
        req.Content = new StringContent(JsonSerializer.Serialize(payload), Encoding.UTF8, "application/json");
        using var resp = await Client.SendAsync(req, ct);
        var body = await resp.Content.ReadAsStringAsync(ct);
        if (!resp.IsSuccessStatusCode)
            throw new InvalidOperationException(FormatHttpError((int)resp.StatusCode, body));
        return body;
    }

    static async Task<string> SendFormAsync(Uri uri, Dictionary<string, string> form, CancellationToken ct)
    {
        using var req = new HttpRequestMessage(HttpMethod.Post, uri);
        req.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
        req.Content = new FormUrlEncodedContent(form);
        using var resp = await Client.SendAsync(req, ct);
        var body = await resp.Content.ReadAsStringAsync(ct);
        if (!resp.IsSuccessStatusCode)
            throw new InvalidOperationException(FormatHttpError((int)resp.StatusCode, body));
        return body;
    }

    static string FormatHttpError(int status, string body)
    {
        var msg = "";
        try
        {
            using var doc = JsonDocument.Parse(body);
            var root = doc.RootElement;
            if (root.TryGetProperty("message", out var m) && m.ValueKind == JsonValueKind.String) msg = m.GetString() ?? "";
            else if (root.TryGetProperty("error_msg", out var em) && em.ValueKind == JsonValueKind.String) msg = em.GetString() ?? "";
            else if (root.TryGetProperty("error", out var err))
            {
                if (err.ValueKind == JsonValueKind.String) msg = err.GetString() ?? "";
                else if (err.ValueKind == JsonValueKind.Object && err.TryGetProperty("message", out var mm)) msg = mm.GetString() ?? "";
            }
        }
        catch { }
        return string.IsNullOrWhiteSpace(msg) ? $"翻译接口返回 HTTP {status}" : $"翻译接口返回 HTTP {status}：{msg}";
    }

    static Uri AppendEndpointPath(string raw, bool allowHttp, string ifNotSuffix, string append, Func<string, string?>? extraCheck = null)
    {
        var baseUri = ValidateUri(raw, allowHttp);
        var builder = new UriBuilder(baseUri);
        var path = builder.Path.TrimEnd('/');
        if (!path.EndsWith(ifNotSuffix, StringComparison.OrdinalIgnoreCase))
        {
            var custom = extraCheck?.Invoke(path);
            builder.Path = custom ?? (path + append);
        }
        return builder.Uri;
    }

    static async Task<List<string>> TranslateDeepLAsync(List<string> texts, TranslationLanguage? source, TranslationLanguage target, TranslationConfig config, CancellationToken ct, bool isHtml)
    {
        var key = config.ApiKey.Trim();
        if (string.IsNullOrEmpty(key)) throw new InvalidOperationException("请先填写 DeepL API Key");
        var rawBase = config.BaseUrl.Trim();
        Uri uri;
        if (!string.IsNullOrEmpty(rawBase))
        {
            uri = AppendEndpointPath(
                rawBase,
                config.AllowHttp,
                "/translate",
                "/v2/translate",
                path => path.EndsWith("/v2", StringComparison.OrdinalIgnoreCase) ? path + "/translate" : null);
        }
        else
        {
            string defaultUrl = key.EndsWith(":fx", StringComparison.OrdinalIgnoreCase)
                ? "https://api-free.deepl.com/v2/translate"
                : "https://api.deepl.com/v2/translate";
            uri = ValidateUri(defaultUrl, config.AllowHttp);
        }
        var payload = new Dictionary<string, object>
        {
            ["text"] = texts,
            ["target_lang"] = DeepLCode(target, isSource: false),
        };
        if (source != null) payload["source_lang"] = DeepLCode(source, isSource: true);
        if (isHtml) payload["tag_handling"] = "html";
        var json = await SendJsonAsync(uri, new Dictionary<string, string> { ["Authorization"] = $"DeepL-Auth-Key {key}" }, payload, ct);
        using var doc = JsonDocument.Parse(json);
        if (!doc.RootElement.TryGetProperty("translations", out var list) || list.ValueKind != JsonValueKind.Array)
            throw new InvalidOperationException("DeepL 返回格式无法解析");
        return list.EnumerateArray().Select(item => item.TryGetProperty("text", out var t) ? (t.GetString() ?? "").Trim() : "").ToList();
    }

    static async Task<List<string>> TranslateAzureAsync(List<string> texts, TranslationLanguage? source, TranslationLanguage target, TranslationConfig config, CancellationToken ct, bool isHtml)
    {
        var key = config.ApiKey.Trim();
        if (string.IsNullOrEmpty(key)) throw new InvalidOperationException("请先填写 Azure 翻译 Key");
        var rawBase = config.BaseUrl.Trim();
        var baseUri = AppendEndpointPath(
            string.IsNullOrEmpty(rawBase) ? "https://api.cognitive.microsofttranslator.com" : rawBase,
            config.AllowHttp,
            "/translate",
            "/translate");
        var builder = new UriBuilder(baseUri);
        var query = builder.Query.TrimStart('?');
        void AppendQuery(string name, string value)
        {
            var part = $"{Uri.EscapeDataString(name)}={Uri.EscapeDataString(value)}";
            query = string.IsNullOrEmpty(query) ? part : $"{query}&{part}";
        }
        if (!query.Contains("api-version=", StringComparison.OrdinalIgnoreCase)) AppendQuery("api-version", "3.0");
        AppendQuery("to", IsoCode(target));
        if (source != null) AppendQuery("from", IsoCode(source));
        if (isHtml && !query.Contains("textType=", StringComparison.OrdinalIgnoreCase)) AppendQuery("textType", "html");
        builder.Query = query;
        var uri = builder.Uri;

        var headers = new Dictionary<string, string> { ["Ocp-Apim-Subscription-Key"] = key };
        if (!string.IsNullOrWhiteSpace(config.SecretOrRegion))
            headers["Ocp-Apim-Subscription-Region"] = config.SecretOrRegion.Trim();

        var payload = texts.Select(t => new { Text = t }).ToList();
        var json = await SendJsonAsync(uri, headers, payload, ct);
        using var doc = JsonDocument.Parse(json);
        if (doc.RootElement.ValueKind != JsonValueKind.Array)
            throw new InvalidOperationException("Azure 返回格式无法解析");
        var results = new List<string>();
        foreach (var item in doc.RootElement.EnumerateArray())
        {
            string val = "";
            if (item.TryGetProperty("translations", out var arr) && arr.ValueKind == JsonValueKind.Array && arr.GetArrayLength() > 0)
            {
                if (arr[0].TryGetProperty("text", out var t)) val = (t.GetString() ?? "").Trim();
            }
            results.Add(val);
        }
        return results;
    }

    static async Task<string> TranslateGoogleAsync(string text, TranslationLanguage? source, TranslationLanguage target, TranslationConfig config, CancellationToken ct, bool isHtml)
    {
        var key = config.ApiKey.Trim();
        if (string.IsNullOrEmpty(key)) throw new InvalidOperationException("请先填写 Google 翻译 API Key");
        var rawBase = config.BaseUrl.Trim();
        var baseUrl = string.IsNullOrEmpty(rawBase) ? "https://translation.googleapis.com/language/translate/v2" : rawBase;
        var sep = baseUrl.Contains('?') ? "&" : "?";
        var urlText = baseUrl.Contains("key=", StringComparison.OrdinalIgnoreCase) ? baseUrl : $"{baseUrl}{sep}key={Uri.EscapeDataString(key)}";
        var uri = ValidateUri(urlText, config.AllowHttp);

        var payload = new Dictionary<string, object>
        {
            ["q"] = text,
            ["target"] = GoogleCode(target),
            ["format"] = isHtml ? "html" : "text",
        };
        if (source != null) payload["source"] = GoogleCode(source);
        var json = await SendJsonAsync(uri, null, payload, ct);
        using var doc = JsonDocument.Parse(json);
        if (doc.RootElement.TryGetProperty("data", out var data) &&
            data.TryGetProperty("translations", out var arr) &&
            arr.ValueKind == JsonValueKind.Array &&
            arr.GetArrayLength() > 0 &&
            arr[0].TryGetProperty("translatedText", out var t))
        {
            return (t.GetString() ?? "").Trim();
        }
        throw new InvalidOperationException("Google 翻译返回格式无法解析");
    }

    static async Task<string> TranslateBaiduAsync(string text, TranslationLanguage? source, TranslationLanguage target, TranslationConfig config, CancellationToken ct, int attempt = 0)
    {
        var appId = config.ApiKey.Trim();
        var secret = config.SecretOrRegion.Trim();
        if (string.IsNullOrEmpty(appId) || string.IsNullOrEmpty(secret))
            throw new InvalidOperationException("请填写百度翻译的 App ID 和密钥");
        var rawBase = config.BaseUrl.Trim();
        var uri = ValidateUri(string.IsNullOrEmpty(rawBase) ? "https://fanyi-api.baidu.com/api/trans/vip/translate" : rawBase, config.AllowHttp);

        var salt = Random.Shared.Next(100_000, 999_999).ToString();
        var signRaw = appId + text + salt + secret;
        var sign = Convert.ToHexString(MD5.HashData(Encoding.UTF8.GetBytes(signRaw))).ToLowerInvariant();
        var form = new Dictionary<string, string>
        {
            ["q"] = text,
            ["from"] = source != null ? BaiduCode(source) : "auto",
            ["to"] = BaiduCode(target),
            ["appid"] = appId,
            ["salt"] = salt,
            ["sign"] = sign,
        };
        var json = await SendFormAsync(uri, form, ct);
        using var doc = JsonDocument.Parse(json);
        var root = doc.RootElement;
        if (root.TryGetProperty("error_code", out var ec))
        {
            var codeStr = ec.ToString();
            if (codeStr != "52000")
            {
                if (codeStr == "54003" && attempt == 0)
                {
                    await Task.Delay(1250, ct);
                    return await TranslateBaiduAsync(text, source, target, config, ct, attempt: 1);
                }
                var msg = root.TryGetProperty("error_msg", out var em) ? (em.GetString() ?? codeStr) : codeStr;
                throw new InvalidOperationException($"百度翻译出错（{codeStr}）：{msg}");
            }
        }
        if (root.TryGetProperty("trans_result", out var arr) && arr.ValueKind == JsonValueKind.Array)
        {
            var lines = arr.EnumerateArray().Select(item => item.TryGetProperty("dst", out var d) ? d.GetString() ?? "" : "");
            return string.Join("\n", lines);
        }
        throw new InvalidOperationException("百度翻译返回缺少译文");
    }

    static async Task<string> TranslateYoudaoAsync(string text, TranslationLanguage? source, TranslationLanguage target, TranslationConfig config, CancellationToken ct, int attempt = 0)
    {
        var appKey = config.ApiKey.Trim();
        var secret = config.SecretOrRegion.Trim();
        if (string.IsNullOrEmpty(appKey) || string.IsNullOrEmpty(secret))
            throw new InvalidOperationException("请填写有道翻译的应用 ID 和应用密钥");
        var rawBase = config.BaseUrl.Trim();
        var uri = ValidateUri(string.IsNullOrEmpty(rawBase) ? "https://openapi.youdao.com/api" : rawBase, config.AllowHttp);

        var salt = Guid.NewGuid().ToString("N");
        var curtime = DateTimeOffset.UtcNow.ToUnixTimeSeconds().ToString();
        var input = text.Length <= 20 ? text : $"{text[..10]}{text.Length}{text[^10..]}";
        var signRaw = appKey + input + salt + curtime + secret;
        var sign = Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(signRaw))).ToLowerInvariant();
        var form = new Dictionary<string, string>
        {
            ["q"] = text,
            ["from"] = source != null ? YoudaoCode(source) : "auto",
            ["to"] = YoudaoCode(target),
            ["appKey"] = appKey,
            ["salt"] = salt,
            ["sign"] = sign,
            ["signType"] = "v3",
            ["curtime"] = curtime,
        };
        var json = await SendFormAsync(uri, form, ct);
        using var doc = JsonDocument.Parse(json);
        var root = doc.RootElement;
        if (root.TryGetProperty("errorCode", out var ec))
        {
            var codeStr = ec.GetString() ?? ec.ToString();
            if (codeStr != "0")
            {
                if (codeStr == "411" && attempt == 0)
                {
                    await Task.Delay(1250, ct);
                    return await TranslateYoudaoAsync(text, source, target, config, ct, attempt: 1);
                }
                throw new InvalidOperationException($"有道翻译出错（错误码 {codeStr}）");
            }
        }
        if (root.TryGetProperty("basic", out var basic) && basic.ValueKind == JsonValueKind.Object)
        {
            string? usPh = basic.TryGetProperty("us-phonetic", out var up) ? up.GetString() : null;
            string? ukPh = basic.TryGetProperty("uk-phonetic", out var kp) ? kp.GetString() : null;
            string? fbPh = basic.TryGetProperty("phonetic", out var fp) ? fp.GetString() : null;
            string? usSp = basic.TryGetProperty("us-speech", out var us) ? us.GetString() : null;
            string? ukSp = basic.TryGetProperty("uk-speech", out var ks) ? ks.GetString() : null;
            var explains = new List<string>();
            if (basic.TryGetProperty("explains", out var ex) && ex.ValueKind == JsonValueKind.Array)
            {
                foreach (var item in ex.EnumerateArray())
                {
                    var s = item.GetString();
                    if (!string.IsNullOrWhiteSpace(s)) explains.Add(s);
                }
            }
            PhoneticService.CacheYoudaoEntry(text, usPh, ukPh, fbPh, usSp, ukSp, explains);
        }
        if (root.TryGetProperty("translation", out var arr) && arr.ValueKind == JsonValueKind.Array)
        {
            return string.Join("\n", arr.EnumerateArray().Select(x => x.GetString() ?? ""));
        }
        throw new InvalidOperationException("有道翻译返回缺少译文");
    }

    static async Task<string> TranslateCustomRestAsync(string text, TranslationLanguage? source, TranslationLanguage target, TranslationConfig config, CancellationToken ct)
    {
        var rawBase = config.BaseUrl.Trim();
        if (string.IsNullOrEmpty(rawBase)) throw new InvalidOperationException("请先填写自建翻译接口地址");
        var uri = AppendEndpointPath(rawBase, config.AllowHttp, "/translate", "/translate");

        var headers = new Dictionary<string, string>();
        var key = config.ApiKey.Trim();
        if (!string.IsNullOrEmpty(key)) headers["Authorization"] = $"Bearer {key}";

        var payload = new Dictionary<string, object>
        {
            ["text"] = text,
            ["q"] = text,
            ["source_lang"] = source != null ? DeepLCode(source, isSource: true) : "auto",
            ["target_lang"] = DeepLCode(target, isSource: false),
            ["source"] = source != null ? IsoCode(source) : "auto",
            ["target"] = IsoCode(target),
        };
        if (!string.IsNullOrEmpty(key)) payload["api_key"] = key;

        var json = await SendJsonAsync(uri, headers.Count > 0 ? headers : null, payload, ct);
        using var doc = JsonDocument.Parse(json);
        var root = doc.RootElement;
        if (root.TryGetProperty("data", out var d) && d.ValueKind == JsonValueKind.String && !string.IsNullOrEmpty(d.GetString()))
            return d.GetString()!;
        if (root.TryGetProperty("translatedText", out var tt) && tt.ValueKind == JsonValueKind.String && !string.IsNullOrEmpty(tt.GetString()))
            return tt.GetString()!;
        if (root.TryGetProperty("text", out var tx) && tx.ValueKind == JsonValueKind.String && !string.IsNullOrEmpty(tx.GetString()))
            return tx.GetString()!;
        if (root.TryGetProperty("alternatives", out var alts) && alts.ValueKind == JsonValueKind.Array && alts.GetArrayLength() > 0)
        {
            var first = alts[0].GetString();
            if (!string.IsNullOrEmpty(first)) return first;
        }
        throw new InvalidOperationException("自建翻译接口返回缺少译文字段");
    }

    static string IsoCode(TranslationLanguage lang) => lang.Id switch
    {
        "zh-Hans" => "zh-Hans",
        "zh-Hant" => "zh-Hant",
        "fil" => "fil",
        _ => lang.Id.StartsWith("custom:", StringComparison.Ordinal) ? lang.Title : lang.Id,
    };

    static string GoogleCode(TranslationLanguage lang) => lang.Id switch
    {
        "zh-Hans" => "zh-CN",
        "zh-Hant" => "zh-TW",
        "fil" => "tl",
        _ => lang.Id.StartsWith("custom:", StringComparison.Ordinal) ? lang.Title : lang.Id,
    };

    static string DeepLCode(TranslationLanguage lang, bool isSource) => lang.Id switch
    {
        "zh-Hans" => isSource ? "ZH" : "ZH-HANS",
        "zh-Hant" => isSource ? "ZH" : "ZH-HANT",
        "en" => isSource ? "EN" : "EN-US",
        "pt" => isSource ? "PT" : "PT-PT",
        "no" => "NB",
        _ => (lang.Id.StartsWith("custom:", StringComparison.Ordinal) ? lang.Title : lang.Id).ToUpperInvariant(),
    };

    static string BaiduCode(TranslationLanguage lang) => lang.Id switch
    {
        "zh-Hans" => "zh",
        "zh-Hant" => "cht",
        "ja" => "jp",
        "ko" => "kor",
        "fr" => "fra",
        "es" => "spa",
        "ar" => "ara",
        "vi" => "vie",
        "da" => "dan",
        "sv" => "swe",
        "fi" => "fin",
        "ro" => "rom",
        "sl" => "slo",
        "et" => "est",
        "bg" => "bul",
        _ => lang.Id.StartsWith("custom:", StringComparison.Ordinal) ? lang.Title : lang.Id,
    };

    static string YoudaoCode(TranslationLanguage lang) => lang.Id switch
    {
        "zh-Hans" => "zh-CHS",
        "zh-Hant" => "zh-CHT",
        _ => lang.Id.StartsWith("custom:", StringComparison.Ordinal) ? lang.Title : lang.Id,
    };
}
