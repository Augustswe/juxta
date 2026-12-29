using System.Diagnostics;
using System.Net.Http;
using System.Runtime.InteropServices;
using System.Security;
using System.Text;

namespace Tietu;

enum SpeechRole
{
    None,
    PanelSource,
    PanelTarget,
    PanelSourcePhoneticUs,
    PanelSourcePhoneticUk,
    PanelPhoneticUs,
    PanelPhoneticUk,
    PanelSelection,
    EditorBubble,
}

static class SpeechService
{
    [DllImport("winmm.dll", CharSet = CharSet.Unicode)]
    static extern uint mciSendString(string command, StringBuilder? buffer, int bufferSize, nint hwndCallback);

    const string Alias = "juxta_tts";
    static readonly HttpClient Http = new() { Timeout = TimeSpan.FromSeconds(10) };
    static readonly Dictionary<string, byte[]> AudioCache = [];
    static readonly object Gate = new();

    static CancellationTokenSource? activeCts;
    static string? currentTempFile;
    static int playbackId;

    public static SpeechRole ActiveRole { get; private set; } = SpeechRole.None;
    public static string ActiveText { get; private set; } = "";
    public static event Action? StateChanged;

    public static float SavedRate
    {
        get => Math.Clamp(Program.Settings.SpeechRate <= 0 ? 1.0f : Program.Settings.SpeechRate, 0.7f, 1.4f);
        set
        {
            Program.Settings.SpeechRate = Math.Clamp(value, 0.7f, 1.4f);
            Program.SaveSettings();
        }
    }

    public static string EnglishAccent
    {
        get => Program.Settings.SpeechEnglishAccent == "en-GB" ? "en-GB" : "en-US";
        set
        {
            Program.Settings.SpeechEnglishAccent = value == "en-GB" ? "en-GB" : "en-US";
            Program.SaveSettings();
        }
    }

    public static void Toggle(
        string text,
        TranslationLanguage? language,
        SpeechRole role,
        string? preferredAudioUrl = null,
        string? accentOverride = null)
    {
        var trimmed = (text ?? "").Trim();
        if (ActiveRole == role && (role != SpeechRole.PanelSelection || ActiveText == trimmed))
        {
            Stop();
            return;
        }
        Speak(trimmed, language, role, preferredAudioUrl, accentOverride);
    }

    public static void Speak(
        string text,
        TranslationLanguage? language,
        SpeechRole role,
        string? preferredAudioUrl = null,
        string? accentOverride = null)
    {
        var trimmed = (text ?? "").Trim();
        if (string.IsNullOrEmpty(trimmed)) return;

        int id;
        CancellationToken ct;
        StopInternal(notify: false);
        lock (Gate)
        {
            id = ++playbackId;
            activeCts = new CancellationTokenSource();
            ct = activeCts.Token;
            ActiveRole = role;
            ActiveText = trimmed;
        }
        NotifyStateChanged();

        var locale = ResolveLocale(trimmed, language, accentOverride);
        var rate = SavedRate;

        _ = Task.Run(async () =>
        {
            try
            {
                string? playPath = null;
                if (!string.IsNullOrWhiteSpace(preferredAudioUrl))
                {
                    playPath = await DownloadAudioAsync(preferredAudioUrl.Trim(), ct);
                }
                if (playPath == null)
                {
                    playPath = await SynthesizeToWavAsync(trimmed, locale, rate, ct);
                }
                if (ct.IsCancellationRequested || string.IsNullOrEmpty(playPath) || !File.Exists(playPath))
                {
                    FinishIfCurrent(id);
                    return;
                }
                await PlayFileUntilFinishedAsync(playPath, id, ct);
            }
            catch
            {
            }
            finally
            {
                FinishIfCurrent(id);
            }
        });
    }

    public static void Stop()
    {
        StopInternal(notify: true);
    }

    static void StopInternal(bool notify)
    {
        bool changed;
        lock (Gate)
        {
            playbackId++;
            activeCts?.Cancel();
            activeCts = null;
            changed = ActiveRole != SpeechRole.None;
            ActiveRole = SpeechRole.None;
            ActiveText = "";
            CloseMci();
            CleanupTempFile();
        }
        if (notify && changed) NotifyStateChanged();
    }

    static void FinishIfCurrent(int id)
    {
        bool shouldNotify = false;
        lock (Gate)
        {
            if (id != playbackId) return;
            CloseMci();
            CleanupTempFile();
            if (ActiveRole != SpeechRole.None)
            {
                ActiveRole = SpeechRole.None;
                ActiveText = "";
                shouldNotify = true;
            }
        }
        if (shouldNotify) NotifyStateChanged();
    }

    static void NotifyStateChanged()
    {
        Program.RunOnUi(() => StateChanged?.Invoke());
    }

    static void CloseMci()
    {
        try
        {
            mciSendString($"stop {Alias}", null, 0, IntPtr.Zero);
            mciSendString($"close {Alias}", null, 0, IntPtr.Zero);
        }
        catch { }
    }

    static void CleanupTempFile()
    {
        var path = currentTempFile;
        currentTempFile = null;
        if (!string.IsNullOrEmpty(path))
        {
            try { if (File.Exists(path)) File.Delete(path); } catch { }
        }
    }

    static async Task<string?> DownloadAudioAsync(string url, CancellationToken ct)
    {
        try
        {
            byte[]? bytes;
            lock (Gate)
            {
                AudioCache.TryGetValue(url, out bytes);
            }
            if (bytes == null)
            {
                using var req = new HttpRequestMessage(HttpMethod.Get, url);
                req.Headers.TryAddWithoutValidation("User-Agent", "Mozilla/5.0");
                using var resp = await Http.SendAsync(req, ct);
                if (!resp.IsSuccessStatusCode) return null;
                bytes = await resp.Content.ReadAsByteArrayAsync(ct);
                if (bytes.Length == 0) return null;
                lock (Gate)
                {
                    if (AudioCache.Count > 40) AudioCache.Clear();
                    AudioCache[url] = bytes;
                }
            }
            var ext = url.Contains(".wav", StringComparison.OrdinalIgnoreCase) ? "wav" : "mp3";
            var path = Path.Combine(Path.GetTempPath(), $"tietu-tts-{Guid.NewGuid():N}.{ext}");
            await File.WriteAllBytesAsync(path, bytes, ct);
            return path;
        }
        catch
        {
            return null;
        }
    }

    static async Task<string?> SynthesizeToWavAsync(string text, string locale, float rate, CancellationToken ct)
    {
        var wavPath = Path.Combine(Path.GetTempPath(), $"tietu-tts-{Guid.NewGuid():N}.wav");
        var ratePercent = (int)Math.Round((rate - 1.0f) * 100f);
        var rateAttr = ratePercent >= 0 ? $"+{ratePercent}%" : $"{ratePercent}%";
        var ssml = $"<speak version='1.0' xmlns='http://www.w3.org/2001/10/synthesis' xml:lang='{SecurityElement.Escape(locale)}'><prosody rate='{rateAttr}'>{SecurityElement.Escape(text)}</prosody></speak>";
        int sapiRate = Math.Clamp((int)Math.Round((rate - 1.0f) * 10f), -10, 10);

        const string script = """
            $ErrorActionPreference = 'Stop'
            $outPath = $env:TIETU_TTS_OUT
            $locale = $env:TIETU_TTS_LANG
            $ssml = $env:TIETU_TTS_SSML
            $plain = $env:TIETU_TTS_TEXT
            $sapiRate = [int]$env:TIETU_TTS_RATE
            try {
              Add-Type -AssemblyName System.Runtime.WindowsRuntime
              $null = [Windows.Media.SpeechSynthesis.SpeechSynthesizer, Windows.Media.SpeechSynthesis, ContentType=WindowsRuntime]
              $null = [Windows.Storage.Streams.DataReader, Windows.Storage.Streams, ContentType=WindowsRuntime]
              $asTaskGeneric = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object { $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1' })[0]
              function Await($WinRtTask, $ResultType) {
                $asTask = $asTaskGeneric.MakeGenericMethod($ResultType)
                $netTask = $asTask.Invoke($null, @($WinRtTask))
                $netTask.Wait(-1) | Out-Null
                $netTask.Result
              }
              $synth = [Windows.Media.SpeechSynthesis.SpeechSynthesizer]::new()
              $voices = [Windows.Media.SpeechSynthesis.SpeechSynthesizer]::AllVoices
              $prefix = ($locale -split '-')[0]
              $voice = $voices | Where-Object { $_.Language -ieq $locale } | Select-Object -First 1
              if ($null -eq $voice) { $voice = $voices | Where-Object { $_.Language -like "$prefix*" } | Select-Object -First 1 }
              if ($null -ne $voice) { $synth.Voice = $voice }
              $stream = Await ($synth.SynthesizeSsmlToStreamAsync($ssml)) ([Windows.Media.SpeechSynthesis.SpeechSynthesisStream])
              $len = [uint32]$stream.Size
              $reader = [Windows.Storage.Streams.DataReader]::new($stream.GetInputStreamAt(0))
              $null = Await ($reader.LoadAsync($len)) ([uint32])
              $bytes = New-Object byte[] $len
              $reader.ReadBytes($bytes)
              [System.IO.File]::WriteAllBytes($outPath, $bytes)
              exit 0
            } catch {
              Add-Type -AssemblyName System.Speech
              $sp = New-Object System.Speech.Synthesis.SpeechSynthesizer
              $sp.Rate = $sapiRate
              $prefix = ($locale -split '-')[0]
              $v = $sp.GetInstalledVoices() | Where-Object { $_.Enabled -and ($_.VoiceInfo.Culture.Name -ieq $locale -or $_.VoiceInfo.Culture.TwoLetterISOLanguageName -ieq $prefix) } | Select-Object -First 1
              if ($null -ne $v) { $sp.SelectVoice($v.VoiceInfo.Name) }
              $sp.SetOutputToWaveFile($outPath)
              $sp.Speak($plain)
              $sp.Dispose()
            }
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
        };
        psi.Environment["TIETU_TTS_OUT"] = wavPath;
        psi.Environment["TIETU_TTS_LANG"] = locale;
        psi.Environment["TIETU_TTS_SSML"] = ssml;
        psi.Environment["TIETU_TTS_TEXT"] = text;
        psi.Environment["TIETU_TTS_RATE"] = sapiRate.ToString();

        try
        {
            using var proc = Process.Start(psi);
            if (proc == null) return null;
            await proc.WaitForExitAsync(ct);
            return File.Exists(wavPath) && new FileInfo(wavPath).Length > 44 ? wavPath : null;
        }
        catch
        {
            try { if (File.Exists(wavPath)) File.Delete(wavPath); } catch { }
            return null;
        }
    }

    static async Task PlayFileUntilFinishedAsync(string path, int id, CancellationToken ct)
    {
        lock (Gate)
        {
            if (id != playbackId || ct.IsCancellationRequested)
            {
                try { if (File.Exists(path)) File.Delete(path); } catch { }
                return;
            }
            CloseMci();
            CleanupTempFile();
            currentTempFile = path;
            var openErr = mciSendString($"open \"{path}\" alias {Alias}", null, 0, IntPtr.Zero);
            if (openErr != 0)
            {
                CleanupTempFile();
                return;
            }
            var playErr = mciSendString($"play {Alias}", null, 0, IntPtr.Zero);
            if (playErr != 0)
            {
                CloseMci();
                CleanupTempFile();
                return;
            }
        }

        var statusBuf = new StringBuilder(64);
        while (!ct.IsCancellationRequested)
        {
            await Task.Delay(200, ct);
            lock (Gate)
            {
                if (id != playbackId) return;
                statusBuf.Clear();
                if (mciSendString($"status {Alias} mode", statusBuf, statusBuf.Capacity, IntPtr.Zero) != 0)
                {
                    return;
                }
                var mode = statusBuf.ToString().Trim().ToLowerInvariant();
                if (mode != "playing" && mode != "seeking")
                {
                    return;
                }
            }
        }
    }

    public static string ResolveLocale(string text, TranslationLanguage? language, string? accentOverride = null)
    {
        if (!string.IsNullOrEmpty(accentOverride)) return accentOverride;
        if (language != null && !language.Id.StartsWith("custom:", StringComparison.Ordinal))
            return LocaleCode(language.Id);
        return DetectLocale(text);
    }

    public static string DetectLocale(string text)
    {
        bool hasKana = false, hasHan = false, hasHangul = false, hasCyrillic = false, hasArabic = false, hasThai = false;
        foreach (var ch in text)
        {
            if ((ch >= '\u3040' && ch <= '\u30FF') || (ch >= '\u31F0' && ch <= '\u31FF')) hasKana = true;
            else if (ch >= '\u4E00' && ch <= '\u9FFF') hasHan = true;
            else if (ch >= '\uAC00' && ch <= '\uD7AF') hasHangul = true;
            else if (ch >= '\u0400' && ch <= '\u04FF') hasCyrillic = true;
            else if (ch >= '\u0600' && ch <= '\u06FF') hasArabic = true;
            else if (ch >= '\u0E00' && ch <= '\u0E7F') hasThai = true;
        }
        if (hasKana) return "ja-JP";
        if (hasHangul) return "ko-KR";
        if (hasHan) return "zh-CN";
        if (hasCyrillic) return "ru-RU";
        if (hasArabic) return "ar-SA";
        if (hasThai) return "th-TH";
        return EnglishAccent;
    }

    static string LocaleCode(string id) => id switch
    {
        "zh-Hans" or "zh" => "zh-CN",
        "zh-Hant" => "zh-TW",
        "en" => EnglishAccent,
        "ja" => "ja-JP",
        "ko" => "ko-KR",
        "fr" => "fr-FR",
        "de" => "de-DE",
        "es" => "es-ES",
        "pt" => "pt-PT",
        "it" => "it-IT",
        "ru" => "ru-RU",
        "uk" => "uk-UA",
        "ar" => "ar-SA",
        "he" => "he-IL",
        "fa" => "fa-IR",
        "ur" => "ur-PK",
        "tr" => "tr-TR",
        "nl" => "nl-NL",
        "pl" => "pl-PL",
        "cs" => "cs-CZ",
        "sk" => "sk-SK",
        "sv" => "sv-SE",
        "no" => "nb-NO",
        "da" => "da-DK",
        "fi" => "fi-FI",
        "el" => "el-GR",
        "hu" => "hu-HU",
        "ro" => "ro-RO",
        "bg" => "bg-BG",
        "hr" => "hr-HR",
        "sl" => "sl-SI",
        "th" => "th-TH",
        "vi" => "vi-VN",
        "id" => "id-ID",
        "ms" => "ms-MY",
        "hi" => "hi-IN",
        "bn" => "bn-IN",
        "ta" => "ta-IN",
        "ca" => "ca-ES",
        _ => id,
    };
}
