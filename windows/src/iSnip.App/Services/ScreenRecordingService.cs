using System.Collections.Concurrent;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.IO;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.WindowsRuntime;
using iSnip.App.Interop;
using iSnip.Core.Imaging;
using iSnip.Core.L10n;
using iSnip.Core.Models;
using iSnip.Core.Recording;
using NAudio.CoreAudioApi;
using NAudio.Wave;
using Windows.Media.Core;
using Windows.Media.MediaProperties;
using Windows.Media.Transcoding;
using Windows.Storage;
using DrawingPixelFormat = System.Drawing.Imaging.PixelFormat;

namespace iSnip.App.Services;

public sealed record RecordingStartOptions(
    PixelRect ScreenRegion,
    nint TargetWindowHandle,
    RecordingFormat Format,
    RecordingQuality Quality,
    int Fps,
    bool CaptureSystemAudio,
    bool CaptureMicrophone,
    bool ShowCursor,
    bool ShowClickRipple,
    string OutputPath);

public sealed class ScreenRecordingService : IDisposable
{
    private sealed record ClickRipple(int X, int Y, long TimestampMs);

    private readonly StereoAudioRingMixer _audioMixer = new();
    private readonly DualAudioRoutingController _audioRouter = new();
    private readonly ConcurrentQueue<(byte[] Bgra, TimeSpan Timestamp)> _videoFrames = new();
    private readonly ConcurrentQueue<(byte[] Pcm16, TimeSpan CaptureEndElapsed)> _audioChunks = new();
    private readonly List<ClickRipple> _ripples = [];
    private readonly object _rippleLock = new();
    private readonly object _stateLock = new();

    private CancellationTokenSource? _stopCaptureCts;
    private CancellationTokenSource? _abortCts;
    private Task? _captureTask;
    private Task? _transcodeTask;
    private Task<string>? _activeStopTask;
    private WasapiLoopbackCapture? _loopback;
    private WasapiCapture? _mic;
    private nint _mouseHook;
    private NativeMethods.LowLevelMouseProc? _mouseProc;
    private Stopwatch _clock = new();
    private RecordingTimelineClock? _timeline;
    private RecordingStartOptions? _options;
    private string? _stagingPath;
    private PixelBufferRgba? _lastValidWindowFrame;
    private int _consecutiveWindowFailures;
    private long _encodedVideoFrames;
    private Exception? _fatalError;
    private volatile bool _isRecording;
    private volatile bool _isFinalizing;
    private volatile bool _isDisposed;

    public bool IsRecording => _isRecording;
    public bool IsFinalizing => _isFinalizing;
    public bool IsPaused => _timeline?.IsPaused ?? false;
    public TimeSpan Elapsed => (_isRecording || _isFinalizing) && _timeline != null ? _timeline.ActiveElapsed : TimeSpan.Zero;
    public string? AudioStatusNotice => _audioRouter.StatusNotice;

    public event Action<TimeSpan>? Tick;
    public event Action<string>? AudioNoticeChanged;
    public event Action<Exception>? RecordingFailed;

    public void Start(RecordingStartOptions options)
    {
        ObjectDisposedException.ThrowIf(_isDisposed, this);
        ArgumentNullException.ThrowIfNull(options);

        lock (_stateLock)
        {
            if (_isRecording || _isFinalizing)
                throw new InvalidOperationException("Screen recording session is already active.");

            if (options.ScreenRegion.Width < 16 || options.ScreenRegion.Height < 16)
                throw new InvalidOperationException(Strings.Tr("录制区域过小", "Recording region is too small"));

            // IS-05: Validate independent window capture BEFORE starting so we never silently record desktop
            _lastValidWindowFrame = null;
            _consecutiveWindowFailures = 0;
            if (options.TargetWindowHandle != 0)
            {
                var initialWin = ScreenCaptureService.CaptureWindowIndependent(options.TargetWindowHandle);
                if (initialWin == null)
                {
                    throw new InvalidOperationException(Strings.Tr(
                        "无法无遮挡独立捕获目标窗口（窗口可能已最小化、关闭或受系统保护）",
                        "Unable to capture target window independently without occlusion"));
                }
                _lastValidWindowFrame = initialWin;
            }

            var outDir = Path.GetDirectoryName(Path.GetFullPath(options.OutputPath))
                         ?? throw new InvalidOperationException("Invalid recording output directory.");
            Directory.CreateDirectory(outDir);

            var ext = options.Format == RecordingFormat.Gif ? ".gif" : ".mp4";
            _stagingPath = Path.Combine(
                outDir,
                $".{Path.GetFileNameWithoutExtension(options.OutputPath)}.{Guid.NewGuid():N}.part{ext}");

            _options = options;
            _fatalError = null;
            Interlocked.Exchange(ref _encodedVideoFrames, 0);
            _audioMixer.Reset();
            while (_videoFrames.TryDequeue(out _)) { }
            while (_audioChunks.TryDequeue(out _)) { }
            lock (_rippleLock) _ripples.Clear();

            _stopCaptureCts = new CancellationTokenSource();
            _abortCts = new CancellationTokenSource();
            _clock = Stopwatch.StartNew();
            _timeline = new RecordingTimelineClock(() => _clock.Elapsed);
            _isRecording = true;
            _isFinalizing = false;

            if (options.ShowClickRipple && options.TargetWindowHandle == 0)
                InstallMouseHook();

            if (options.Format == RecordingFormat.Mp4)
                StartAudioCaptures(options);
            else
                _audioRouter.Configure(false, false, false, false);

            var sourceW = _lastValidWindowFrame?.Width ?? options.ScreenRegion.Width;
            var sourceH = _lastValidWindowFrame?.Height ?? options.ScreenRegion.Height;
            var (evenW, evenH) = RecordingVideoSpec.EvenPixelDimensions(sourceW, sourceH);

            var stopToken = _stopCaptureCts.Token;
            var abortToken = _abortCts.Token;
            var stagingPath = _stagingPath;

            if (options.Format == RecordingFormat.Gif)
            {
                _captureTask = Task.Run(() => RunGuardedAsync(
                    () =>
                    {
                        RunGifCaptureLoop(options, evenW, evenH, stagingPath, stopToken, abortToken);
                        return Task.CompletedTask;
                    }));
                _transcodeTask = null;
            }
            else
            {
                _captureTask = Task.Run(() => RunGuardedAsync(
                    () =>
                    {
                        RunMp4FrameProducer(options, evenW, evenH, stopToken, abortToken);
                        return Task.CompletedTask;
                    }));
                _transcodeTask = Task.Run(() => RunGuardedAsync(
                    () => RunMp4WinRtEncoderAsync(options, evenW, evenH, stagingPath, stopToken, abortToken)));
            }
        }
    }

    private async Task RunGuardedAsync(Func<Task> body)
    {
        try
        {
            await body();
        }
        catch (OperationCanceledException) when (_abortCts?.IsCancellationRequested == true || _stopCaptureCts?.IsCancellationRequested == true)
        {
            // Expected cancellation during stop or explicit discard
        }
        catch (Exception ex)
        {
            RecordFatalError(ex);
        }
    }

    private void RecordFatalError(Exception ex)
    {
        if (Interlocked.CompareExchange(ref _fatalError, ex, null) != null)
            return;

        _isRecording = false;
        try { _stopCaptureCts?.Cancel(); } catch { }
        try { _abortCts?.Cancel(); } catch { }
        StopAudioCaptures();
        UninstallMouseHook();
        RecordingFailed?.Invoke(ex);
    }

    public void TogglePause()
    {
        if (!_isRecording || _timeline == null) return;
        var nextPaused = !_timeline.IsPaused;
        if (_timeline.SetPaused(nextPaused) && !nextPaused)
            _audioMixer.Reset();
    }

    public Task<string> StopAsync()
    {
        lock (_stateLock)
        {
            if (_activeStopTask != null)
                return _activeStopTask;
            if (!_isRecording)
            {
                if (_fatalError != null)
                    return Task.FromException<string>(_fatalError);
                return Task.FromException<string>(new InvalidOperationException(Strings.Tr("当前没有正在进行的录屏", "No active recording session")));
            }

            _isRecording = false;
            _isFinalizing = true;
            _activeStopTask = FinalizeCoreAsync();
            return _activeStopTask;
        }
    }

    private async Task<string> FinalizeCoreAsync()
    {
        var staging = _stagingPath;
        var finalPath = _options?.OutputPath;
        var format = _options?.Format ?? RecordingFormat.Mp4;

        try
        {
            try { _stopCaptureCts?.Cancel(); } catch { }
            StopAudioCaptures();
            UninstallMouseHook();

            Exception? taskErr = null;
            if (_captureTask != null)
            {
                try { await _captureTask; }
                catch (OperationCanceledException) when (_abortCts?.IsCancellationRequested != true) { }
                catch (Exception ex) { taskErr ??= ex; }
            }

            if (_transcodeTask != null)
            {
                try { await _transcodeTask; }
                catch (OperationCanceledException) when (_abortCts?.IsCancellationRequested != true) { }
                catch (Exception ex) { taskErr ??= ex; }
            }

            var fatal = _fatalError ?? taskErr;
            if (fatal != null)
                throw fatal;

            if (_abortCts?.IsCancellationRequested == true)
                throw new OperationCanceledException("Recording was discarded.");

            var frames = Interlocked.Read(ref _encodedVideoFrames);
            if (frames <= 0)
                throw new InvalidOperationException(Strings.Tr("未捕获到有效视频帧，录制未生成有效文件", "No valid video frames were captured"));

            if (string.IsNullOrEmpty(staging) || string.IsNullOrEmpty(finalPath) || !File.Exists(staging))
                throw new InvalidOperationException(Strings.Tr("录像封装未生成有效输出文件", "Recording encoder did not produce an output file"));

            ValidateFinalizedContainerFile(staging, format);

            if (File.Exists(finalPath))
                File.Replace(staging, finalPath, destinationBackupFileName: null, ignoreMetadataErrors: true);
            else
                File.Move(staging, finalPath, overwrite: false);

            return finalPath;
        }
        catch
        {
            TryDeleteQuietly(staging);
            throw;
        }
        finally
        {
            lock (_stateLock)
            {
                _isFinalizing = false;
                _activeStopTask = null;
            }
        }
    }

    public async Task DiscardAsync()
    {
        Task? cap;
        Task? trans;
        string? staging;
        lock (_stateLock)
        {
            _isRecording = false;
            _isFinalizing = false;
            cap = _captureTask;
            trans = _transcodeTask;
            staging = _stagingPath;
            try { _stopCaptureCts?.Cancel(); } catch { }
            try { _abortCts?.Cancel(); } catch { }
        }

        StopAudioCaptures();
        UninstallMouseHook();

        if (cap != null)
        {
            try { await cap; } catch { }
        }
        if (trans != null)
        {
            try { await trans; } catch { }
        }

        TryDeleteQuietly(staging);
    }

    private static void ValidateFinalizedContainerFile(string path, RecordingFormat format)
    {
        var info = new FileInfo(path);
        if (!info.Exists || info.Length < 32)
            throw new InvalidOperationException(Strings.Tr("录像文件为空或未完成封装", "Recorded file is empty or incomplete"));

        using var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
        if (format == RecordingFormat.Gif)
        {
            Span<byte> head = stackalloc byte[6];
            if (fs.Read(head) != 6)
                throw new InvalidOperationException("Corrupted GIF header.");
            fs.Seek(-1, SeekOrigin.End);
            var trailer = fs.ReadByte();
            Span<byte> check = stackalloc byte[16];
            head.CopyTo(check);
            check[^1] = trailer >= 0 ? (byte)trailer : (byte)0;
            if (!RecordingVideoSpec.IsValidFinalizedContainerHeader(check, RecordingFormat.Gif))
                throw new InvalidOperationException(Strings.Tr("GIF 封装未完整写入尾部标记", "GIF file trailer is incomplete"));
        }
        else
        {
            Span<byte> head = stackalloc byte[32];
            var read = fs.Read(head);
            if (read < 32 || !RecordingVideoSpec.IsValidFinalizedContainerHeader(head[..read], RecordingFormat.Mp4))
                throw new InvalidOperationException(Strings.Tr("MP4 容器头校验未通过", "Invalid MP4 container header"));
        }
    }

    private void InstallMouseHook()
    {
        _mouseProc = (nCode, wParam, lParam) =>
        {
            if (nCode >= 0 && (wParam == NativeMethods.WM_LBUTTONDOWN || wParam == NativeMethods.WM_RBUTTONDOWN))
            {
                var info = Marshal.PtrToStructure<NativeMethods.MSLLHOOKSTRUCT>(lParam);
                lock (_rippleLock)
                {
                    _ripples.Add(new ClickRipple(info.pt.X, info.pt.Y, _clock.ElapsedMilliseconds));
                    if (_ripples.Count > 16) _ripples.RemoveAt(0);
                }
            }
            return NativeMethods.CallNextHookEx(_mouseHook, nCode, wParam, lParam);
        };
        _mouseHook = NativeMethods.SetWindowsHookEx(NativeMethods.WH_MOUSE_LL, _mouseProc, NativeMethods.GetModuleHandle(null), 0);
    }

    private void UninstallMouseHook()
    {
        if (_mouseHook != 0)
        {
            NativeMethods.UnhookWindowsHookEx(_mouseHook);
            _mouseHook = 0;
        }
    }

    private static PcmSampleKind ResolveWaveFormatKind(WaveFormat fmt)
    {
        if (fmt is WaveFormatExtensible ext)
        {
            return PcmAudioSampleDecoder.ResolveSampleKind(
                0xFFFE,
                ext.BitsPerSample,
                ext.BitsPerSample,
                ext.SubFormat);
        }

        var rawTag = (ushort)fmt.Encoding;
        return PcmAudioSampleDecoder.ResolveSampleKind(rawTag, fmt.BitsPerSample);
    }

    private void StartAudioCaptures(RecordingStartOptions opts)
    {
        var micStarted = false;
        var sysStarted = false;
        string? notice = null;

        // IS-13 & IS-14: Initialize microphone FIRST and inspect supported WaveFormat before committing routing
        if (opts.CaptureMicrophone)
        {
            try
            {
                var mic = new WasapiCapture();
                var micKind = ResolveWaveFormatKind(mic.WaveFormat);
                if (micKind == PcmSampleKind.Unsupported)
                {
                    mic.Dispose();
                    notice = Strings.Tr(
                        $"麦克风采样格式不受支持 ({mic.WaveFormat.Encoding}/{mic.WaveFormat.BitsPerSample}bit)，已自动跳过麦克风",
                        $"Unsupported microphone format ({mic.WaveFormat.Encoding}/{mic.WaveFormat.BitsPerSample}bit); recording without mic");
                }
                else
                {
                    mic.DataAvailable += (_, e) =>
                    {
                        if (IsPaused || !_isRecording || e.BytesRecorded <= 0) return;
                        if (!PcmAudioSampleDecoder.TryDecodeToStereo48kFloat(
                                e.Buffer.AsSpan(0, e.BytesRecorded),
                                micKind,
                                mic.WaveFormat.Channels,
                                mic.WaveFormat.SampleRate,
                                out var micStereo) || micStereo.Length == 0)
                        {
                            return;
                        }

                        var outSamples = _audioRouter.ProcessMicrophoneAudio(micStereo, _clock.ElapsedMilliseconds, _audioMixer);
                        if (outSamples != null)
                            EnqueuePcm16(outSamples);
                    };
                    mic.RecordingStopped += (_, stopArgs) =>
                    {
                        if (_isRecording && stopArgs.Exception != null)
                        {
                            var msg = Strings.Tr("麦克风连接中断，已切换为仅系统声音", "Microphone disconnected; switched to system audio");
                            _audioRouter.NotifyMicrophoneDisconnected(msg);
                            AudioNoticeChanged?.Invoke(msg);
                        }
                    };
                    mic.StartRecording();
                    _mic = mic;
                    micStarted = true;
                }
            }
            catch
            {
                _mic = null;
                notice = opts.CaptureSystemAudio
                    ? Strings.Tr("麦克风不可用或未授权，已降级为仅录制系统声音", "Microphone unavailable; recording system audio only")
                    : Strings.Tr("麦克风不可用或未授权，本次录制不含声音", "Microphone unavailable; recording without audio");
            }
        }

        if (opts.CaptureSystemAudio)
        {
            try
            {
                var loopback = new WasapiLoopbackCapture();
                var sysKind = ResolveWaveFormatKind(loopback.WaveFormat);
                if (sysKind == PcmSampleKind.Unsupported)
                {
                    loopback.Dispose();
                    notice ??= Strings.Tr(
                        $"系统音频格式不受支持 ({loopback.WaveFormat.Encoding}/{loopback.WaveFormat.BitsPerSample}bit)",
                        $"Unsupported system audio format ({loopback.WaveFormat.Encoding}/{loopback.WaveFormat.BitsPerSample}bit)");
                }
                else
                {
                    loopback.DataAvailable += (_, e) =>
                    {
                        if (IsPaused || !_isRecording || e.BytesRecorded <= 0) return;
                        if (!PcmAudioSampleDecoder.TryDecodeToStereo48kFloat(
                                e.Buffer.AsSpan(0, e.BytesRecorded),
                                sysKind,
                                loopback.WaveFormat.Channels,
                                loopback.WaveFormat.SampleRate,
                                out var sysStereo) || sysStereo.Length == 0)
                        {
                            return;
                        }

                        var outSamples = _audioRouter.ProcessSystemAudio(sysStereo, _clock.ElapsedMilliseconds, _audioMixer);
                        if (outSamples != null)
                            EnqueuePcm16(outSamples);
                    };
                    loopback.StartRecording();
                    _loopback = loopback;
                    sysStarted = true;
                }
            }
            catch
            {
                _loopback = null;
                notice ??= Strings.Tr("系统声音捕获不可用", "System audio loopback unavailable");
            }
        }

        _audioRouter.Configure(opts.CaptureSystemAudio, opts.CaptureMicrophone, sysStarted, micStarted, _clock.ElapsedMilliseconds, notice);
        if (!string.IsNullOrEmpty(notice))
            AudioNoticeChanged?.Invoke(notice);
    }

    private void StopAudioCaptures()
    {
        try { _loopback?.StopRecording(); _loopback?.Dispose(); } catch { }
        try { _mic?.StopRecording(); _mic?.Dispose(); } catch { }
        _loopback = null;
        _mic = null;
    }

    private void EnqueuePcm16(float[] stereo48k)
    {
        if (_timeline == null || stereo48k.Length < 2) return;
        var activeElapsed = _timeline.ActiveElapsed;
        var pcm = new byte[stereo48k.Length * 2];
        for (var i = 0; i < stereo48k.Length; i++)
        {
            var s = (short)Math.Clamp((int)Math.Round(stereo48k[i] * 32767f), short.MinValue, short.MaxValue);
            pcm[i * 2] = (byte)(s & 0xFF);
            pcm[i * 2 + 1] = (byte)((s >> 8) & 0xFF);
        }
        _audioChunks.Enqueue((pcm, activeElapsed));
    }

    private byte[] CaptureFrameBgra(RecordingStartOptions opts, int outW, int outH, ref Bitmap? scratchSourceBmp)
    {
        using var bmp = new Bitmap(outW, outH, DrawingPixelFormat.Format32bppArgb);
        using (var g = Graphics.FromImage(bmp))
        {
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.InterpolationMode = InterpolationMode.Bilinear;
            g.PixelOffsetMode = PixelOffsetMode.Half;

            var activeSourceRect = opts.ScreenRegion;

            if (opts.TargetWindowHandle != 0)
            {
                if (!NativeMethods.IsWindowVisible(opts.TargetWindowHandle) || NativeMethods.IsIconic(opts.TargetWindowHandle))
                {
                    throw new InvalidOperationException(Strings.Tr(
                        "目标录制窗口已最小化或关闭，已停止独立窗口录制",
                        "Target window was minimized or closed during independent recording"));
                }

                var winBuf = ScreenCaptureService.CaptureWindowIndependent(opts.TargetWindowHandle);
                if (winBuf != null)
                {
                    _lastValidWindowFrame = winBuf;
                    _consecutiveWindowFailures = 0;
                }
                else
                {
                    _consecutiveWindowFailures++;
                    if (_consecutiveWindowFailures > 8 || _lastValidWindowFrame == null)
                    {
                        throw new InvalidOperationException(Strings.Tr(
                            "无法继续独立捕获目标窗口（拒绝回退为桌面抓屏以防泄露遮挡内容）",
                            "Independent window capture failed; refusing to fall back to desktop capture"));
                    }
                    winBuf = _lastValidWindowFrame;
                }

                if (NativeMethods.GetWindowRect(opts.TargetWindowHandle, out var wr))
                    activeSourceRect = new PixelRect(wr.Left, wr.Top, Math.Max(1, wr.Width), Math.Max(1, wr.Height));

                var bgraSrc = winBuf.ToBgra32();
                using var winBmp = new Bitmap(winBuf.Width, winBuf.Height, DrawingPixelFormat.Format32bppArgb);
                var bd = winBmp.LockBits(new Rectangle(0, 0, winBuf.Width, winBuf.Height), ImageLockMode.WriteOnly, DrawingPixelFormat.Format32bppArgb);
                Marshal.Copy(bgraSrc, 0, bd.Scan0, bgraSrc.Length);
                winBmp.UnlockBits(bd);
                g.DrawImage(
                    winBmp,
                    new Rectangle(0, 0, outW, outH),
                    new Rectangle(0, 0, winBuf.Width, winBuf.Height),
                    GraphicsUnit.Pixel);
            }
            else
            {
                // IS-11: Capture full ScreenRegion first, then scale proportionally to (outW, outH) instead of cropping top-left!
                var srcW = Math.Max(1, opts.ScreenRegion.Width);
                var srcH = Math.Max(1, opts.ScreenRegion.Height);
                if (srcW == outW && srcH == outH)
                {
                    g.CopyFromScreen(opts.ScreenRegion.X, opts.ScreenRegion.Y, 0, 0, new Size(srcW, srcH), CopyPixelOperation.SourceCopy);
                }
                else
                {
                    if (scratchSourceBmp == null || scratchSourceBmp.Width != srcW || scratchSourceBmp.Height != srcH)
                    {
                        scratchSourceBmp?.Dispose();
                        scratchSourceBmp = new Bitmap(srcW, srcH, DrawingPixelFormat.Format32bppArgb);
                    }
                    using (var sg = Graphics.FromImage(scratchSourceBmp))
                    {
                        sg.CopyFromScreen(opts.ScreenRegion.X, opts.ScreenRegion.Y, 0, 0, new Size(srcW, srcH), CopyPixelOperation.SourceCopy);
                    }
                    g.DrawImage(
                        scratchSourceBmp,
                        new Rectangle(0, 0, outW, outH),
                        new Rectangle(0, 0, srcW, srcH),
                        GraphicsUnit.Pixel);
                }
            }

            if (opts.ShowClickRipple && opts.TargetWindowHandle == 0)
                DrawClickRipples(g, activeSourceRect, outW, outH);

            if (opts.ShowCursor && NativeMethods.GetCursorPos(out var pt))
            {
                var (cx, cy, sx, sy, inside) = RecordingVideoSpec.ComputeScaledOverlayPoint(
                    pt.X, pt.Y, activeSourceRect, outW, outH);
                if (inside)
                {
                    var uiScale = Math.Clamp(Math.Min(sx, sy), 0.55f, 2.0f);
                    using var fill = new SolidBrush(Color.FromArgb(230, 255, 255, 255));
                    using var pen = new Pen(Color.FromArgb(220, 24, 24, 27), Math.Max(1.0f, 1.5f * uiScale));
                    var arrow = new[]
                    {
                        new PointF(cx, cy),
                        new PointF(cx, cy + 16f * uiScale),
                        new PointF(cx + 4f * uiScale, cy + 12f * uiScale),
                        new PointF(cx + 8f * uiScale, cy + 18f * uiScale),
                        new PointF(cx + 10f * uiScale, cy + 17f * uiScale),
                        new PointF(cx + 6f * uiScale, cy + 11f * uiScale),
                        new PointF(cx + 12f * uiScale, cy + 11f * uiScale)
                    };
                    g.FillPolygon(fill, arrow);
                    g.DrawPolygon(pen, arrow);
                }
            }
        }

        var data = bmp.LockBits(new Rectangle(0, 0, outW, outH), ImageLockMode.ReadOnly, DrawingPixelFormat.Format32bppArgb);
        try
        {
            var outBytes = new byte[outW * outH * 4];
            Marshal.Copy(data.Scan0, outBytes, 0, outBytes.Length);
            return outBytes;
        }
        finally
        {
            bmp.UnlockBits(data);
        }
    }

    private void DrawClickRipples(Graphics g, PixelRect sourceRect, int outW, int outH)
    {
        var now = _clock.ElapsedMilliseconds;
        lock (_rippleLock)
        {
            _ripples.RemoveAll(r => now - r.TimestampMs > 420);
            foreach (var r in _ripples)
            {
                var (x, y, sx, sy, inside) = RecordingVideoSpec.ComputeScaledOverlayPoint(
                    r.X, r.Y, sourceRect, outW, outH);
                if (!inside) continue;
                var scale = Math.Clamp(Math.Min(sx, sy), 0.5f, 2.0f);
                var age = (now - r.TimestampMs) / 420.0;
                var radius = (float)((8 + age * 26) * scale);
                var alpha = (int)Math.Clamp((1.0 - age) * 210, 0, 255);
                using var pen = new Pen(Color.FromArgb(alpha, 10, 132, 255), Math.Max(1.2f, 3.0f * scale));
                g.DrawEllipse(pen, x - radius, y - radius, radius * 2, radius * 2);
            }
        }
    }

    private void RunGifCaptureLoop(
        RecordingStartOptions opts,
        int outW,
        int outH,
        string stagingPath,
        CancellationToken stopCt,
        CancellationToken abortCt)
    {
        var gifFps = Math.Clamp(opts.Fps, 8, 15);
        var intervalMs = 1000 / gifFps;
        var (gifW, gifH) = RecordingVideoSpec.GifPixelDimensions(outW, outH, maxLongEdge: 960);

        Bitmap? scratchBmp = null;
        try
        {
            using var fs = new FileStream(stagingPath, FileMode.Create, FileAccess.Write, FileShare.None);
            using var enc = new AnimatedGifEncoder(fs, gifW, gifH);

            PixelBufferRgba? pendingFrame = null;
            TimeSpan pendingPts = TimeSpan.Zero;

            while (!stopCt.IsCancellationRequested && !abortCt.IsCancellationRequested)
            {
                var sw = Stopwatch.StartNew();
                var pts = _timeline?.TryStampVideoFrame();
                if (pts.HasValue)
                {
                    var bgra = CaptureFrameBgra(opts, gifW, gifH, ref scratchBmp);
                    var rgba = PixelBufferRgba.FromBgra32(gifW, gifH, bgra, gifW * 4);
                    if (pendingFrame != null)
                    {
                        var delayMs = Math.Max(20, (int)Math.Round((pts.Value - pendingPts).TotalMilliseconds));
                        enc.AddFrame(pendingFrame, delayMs);
                        Interlocked.Increment(ref _encodedVideoFrames);
                    }
                    pendingFrame = rgba;
                    pendingPts = pts.Value;
                    Tick?.Invoke(pts.Value);
                }

                var wait = intervalMs - (int)sw.ElapsedMilliseconds;
                if (wait > 0)
                    stopCt.WaitHandle.WaitOne(wait);
            }

            abortCt.ThrowIfCancellationRequested();

            if (pendingFrame != null)
            {
                var stopElapsed = _timeline?.ActiveElapsed ?? (pendingPts + TimeSpan.FromMilliseconds(intervalMs));
                var tailDelayMs = Math.Max(intervalMs, (int)Math.Round((stopElapsed - pendingPts).TotalMilliseconds));
                enc.AddFrame(pendingFrame, tailDelayMs);
                Interlocked.Increment(ref _encodedVideoFrames);
            }

            enc.Finish();
            fs.Flush(flushToDisk: true);
        }
        finally
        {
            scratchBmp?.Dispose();
        }
    }

    private void RunMp4FrameProducer(
        RecordingStartOptions opts,
        int outW,
        int outH,
        CancellationToken stopCt,
        CancellationToken abortCt)
    {
        var fps = Math.Clamp(opts.Fps, 15, 60);
        var intervalMs = 1000.0 / fps;
        Bitmap? scratchBmp = null;

        try
        {
            while (!stopCt.IsCancellationRequested && !abortCt.IsCancellationRequested)
            {
                var sw = Stopwatch.StartNew();
                if (!IsPaused)
                {
                    // Bounded 16-frame queue; timestamps come from monotonic RecordingTimelineClock so skipped frames preserve real time!
                    if (_videoFrames.Count < 16)
                    {
                        var pts = _timeline?.TryStampVideoFrame();
                        if (pts.HasValue)
                        {
                            var bgra = CaptureFrameBgra(opts, outW, outH, ref scratchBmp);
                            _videoFrames.Enqueue((bgra, pts.Value));
                        }
                    }
                    if (_timeline != null)
                        Tick?.Invoke(_timeline.ActiveElapsed);
                }

                var wait = (int)(intervalMs - sw.ElapsedMilliseconds);
                if (wait > 0)
                    stopCt.WaitHandle.WaitOne(wait);
            }
        }
        finally
        {
            scratchBmp?.Dispose();
        }
    }

    private async Task RunMp4WinRtEncoderAsync(
        RecordingStartOptions opts,
        int outW,
        int outH,
        string stagingPath,
        CancellationToken stopCt,
        CancellationToken abortCt)
    {
        var fps = Math.Clamp(opts.Fps, 15, 60);
        var videoProps = VideoEncodingProperties.CreateUncompressed(MediaEncodingSubtypes.Bgra8, (uint)outW, (uint)outH);
        videoProps.FrameRate.Numerator = (uint)fps;
        videoProps.FrameRate.Denominator = 1;
        var videoDesc = new VideoStreamDescriptor(videoProps);

        var hasAudio = _audioRouter.HasAnyActiveAudio;
        AudioStreamDescriptor? audioDesc = null;
        if (hasAudio)
        {
            var audioProps = AudioEncodingProperties.CreatePcm(StereoAudioRingMixer.TargetSampleRate, StereoAudioRingMixer.Channels, 16);
            audioDesc = new AudioStreamDescriptor(audioProps);
        }

        var mss = audioDesc != null
            ? new MediaStreamSource(videoDesc, audioDesc)
            : new MediaStreamSource(videoDesc);
        mss.BufferTime = TimeSpan.Zero;

        (byte[] Bgra, TimeSpan Timestamp)? lookaheadVideo = null;

        mss.SampleRequested += (_, args) =>
        {
            var req = args.Request;
            if (abortCt.IsCancellationRequested)
            {
                req.Sample = null;
                return;
            }

            if (ReferenceEquals(req.StreamDescriptor, videoDesc))
            {
                // Prime 1-frame lookahead so each emitted sample gets exact elapsed duration up to the next captured frame!
                while (lookaheadVideo == null && !abortCt.IsCancellationRequested)
                {
                    if (_videoFrames.TryDequeue(out var first))
                    {
                        lookaheadVideo = first;
                        break;
                    }
                    if (stopCt.IsCancellationRequested && (_captureTask?.IsCompleted ?? true) && _videoFrames.IsEmpty)
                        break;
                    Thread.Sleep(4);
                }

                if (lookaheadVideo == null)
                {
                    req.Sample = null;
                    return;
                }

                (byte[] Bgra, TimeSpan Timestamp)? nextVideo = null;
                while (!abortCt.IsCancellationRequested)
                {
                    if (_videoFrames.TryDequeue(out var nextCandidate))
                    {
                        nextVideo = nextCandidate;
                        break;
                    }
                    if (stopCt.IsCancellationRequested && (_captureTask?.IsCompleted ?? true) && _videoFrames.IsEmpty)
                        break;
                    Thread.Sleep(4);
                }

                var current = lookaheadVideo.Value;
                lookaheadVideo = nextVideo;

                var stopElapsed = _timeline?.ActiveElapsed ?? current.Timestamp;
                var dur = RecordingTimelineClock.ComputeVideoSampleDuration(
                    current.Timestamp,
                    nextVideo?.Timestamp,
                    stopElapsed,
                    fps);

                var sample = MediaStreamSample.CreateFromBuffer(current.Bgra.AsBuffer(), current.Timestamp);
                sample.Duration = dur;
                req.Sample = sample;
                Interlocked.Increment(ref _encodedVideoFrames);
            }
            else if (audioDesc != null && ReferenceEquals(req.StreamDescriptor, audioDesc))
            {
                while (_audioChunks.IsEmpty && !abortCt.IsCancellationRequested)
                {
                    if (stopCt.IsCancellationRequested && _audioChunks.IsEmpty)
                        break;
                    Thread.Sleep(4);
                }

                if (_audioChunks.TryDequeue(out var chunk) && _timeline != null)
                {
                    var (pcmBytes, ts, dur) = _timeline.NormalizeAudioChunk(chunk.Pcm16, chunk.CaptureEndElapsed);
                    if (pcmBytes.Length > 0 && dur > TimeSpan.Zero)
                    {
                        var sample = MediaStreamSample.CreateFromBuffer(pcmBytes.AsBuffer(), ts);
                        sample.Duration = dur;
                        req.Sample = sample;
                        return;
                    }
                }

                req.Sample = null;
            }
        };

        var dir = Path.GetDirectoryName(stagingPath)!;
        var fileName = Path.GetFileName(stagingPath);
        Directory.CreateDirectory(dir);
        var folder = await StorageFolder.GetFolderFromPathAsync(dir);
        var file = await folder.CreateFileAsync(fileName, CreationCollisionOption.ReplaceExisting);

        var profile = MediaEncodingProfile.CreateMp4(VideoEncodingQuality.HD1080p);
        profile.Video.Width = (uint)outW;
        profile.Video.Height = (uint)outH;
        profile.Video.FrameRate.Numerator = (uint)fps;
        profile.Video.FrameRate.Denominator = 1;
        profile.Video.Bitrate = (uint)RecordingVideoSpec.TargetBitrate(outW, outH, fps, opts.Quality);
        if (!hasAudio) profile.Audio = null;

        var transcoder = new MediaTranscoder { HardwareAccelerationEnabled = true };
        using var outStream = await file.OpenAsync(FileAccessMode.ReadWrite);
        var prep = await transcoder.PrepareMediaStreamSourceTranscodeAsync(mss, outStream, profile);
        if (!prep.CanTranscode)
        {
            throw new InvalidOperationException(Strings.Tr(
                $"视频编码器无法启动 ({prep.FailureReason})",
                $"Video transcoder cannot start ({prep.FailureReason})"));
        }

        await prep.TranscodeAsync().AsTask(abortCt);
        await outStream.FlushAsync();
    }

    private static void TryDeleteQuietly(string? path)
    {
        if (string.IsNullOrWhiteSpace(path)) return;
        try
        {
            if (File.Exists(path)) File.Delete(path);
        }
        catch { }
    }

    public void Dispose()
    {
        if (_isDisposed) return;
        _isDisposed = true;
        _isRecording = false;
        _isFinalizing = false;
        StopAudioCaptures();
        UninstallMouseHook();
        try { _stopCaptureCts?.Cancel(); } catch { }
        try { _abortCts?.Cancel(); } catch { }
        _stopCaptureCts?.Dispose();
        _abortCts?.Dispose();
        TryDeleteQuietly(_stagingPath);
    }
}
