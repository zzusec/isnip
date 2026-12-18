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
    private readonly ConcurrentQueue<(byte[] Bgra, TimeSpan Timestamp)> _videoFrames = new();
    private readonly ConcurrentQueue<(byte[] Pcm16, TimeSpan Timestamp)> _audioChunks = new();
    private readonly List<ClickRipple> _ripples = [];
    private readonly object _rippleLock = new();

    private CancellationTokenSource? _cts;
    private Task? _captureTask;
    private Task? _transcodeTask;
    private WasapiLoopbackCapture? _loopback;
    private WasapiCapture? _mic;
    private nint _mouseHook;
    private NativeMethods.LowLevelMouseProc? _mouseProc;
    private volatile bool _isPaused;
    private volatile bool _isRecording;
    private Stopwatch _clock = new();
    private TimeSpan _pausedDuration = TimeSpan.Zero;
    private DateTime _pauseStart;
    private RecordingStartOptions? _options;

    public bool IsRecording => _isRecording;
    public bool IsPaused => _isPaused;
    public TimeSpan Elapsed => _isRecording
        ? (_isPaused ? (_pauseStart - DateTime.UtcNow) : TimeSpan.Zero) + (_clock.Elapsed - _pausedDuration)
        : TimeSpan.Zero;

    public event Action<TimeSpan>? Tick;

    public void Start(RecordingStartOptions options)
    {
        if (_isRecording) return;
        _options = options;
        _isRecording = true;
        _isPaused = false;
        _pausedDuration = TimeSpan.Zero;
        _audioMixer.Reset();
        while (_videoFrames.TryDequeue(out _)) { }
        while (_audioChunks.TryDequeue(out _)) { }
        lock (_rippleLock) _ripples.Clear();

        if (options.ShowClickRipple)
            InstallMouseHook();

        if (options.Format == RecordingFormat.Mp4)
            StartAudioCaptures(options);

        _cts = new CancellationTokenSource();
        _clock = Stopwatch.StartNew();

        var (evenW, evenH) = RecordingVideoSpec.EvenPixelDimensions(options.ScreenRegion.Width, options.ScreenRegion.Height);

        if (options.Format == RecordingFormat.Gif)
        {
            _captureTask = Task.Run(() => RunGifCaptureLoop(options, evenW, evenH, _cts.Token));
        }
        else
        {
            _captureTask = Task.Run(() => RunMp4FrameProducer(options, evenW, evenH, _cts.Token));
            _transcodeTask = Task.Run(() => RunMp4WinRtEncoderAsync(options, evenW, evenH, _cts.Token));
        }
    }

    public void TogglePause()
    {
        if (!_isRecording) return;
        if (!_isPaused)
        {
            _isPaused = true;
            _pauseStart = DateTime.UtcNow;
        }
        else
        {
            _pausedDuration += DateTime.UtcNow - _pauseStart;
            _isPaused = false;
        }
    }

    public async Task<string?> StopAsync()
    {
        if (!_isRecording) return null;
        _isRecording = false;
        _cts?.Cancel();

        StopAudioCaptures();
        UninstallMouseHook();

        try
        {
            if (_captureTask != null) await _captureTask;
        }
        catch { }

        try
        {
            if (_transcodeTask != null) await _transcodeTask;
        }
        catch { }

        var output = _options?.OutputPath;
        return output != null && File.Exists(output) ? output : null;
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

    private void StartAudioCaptures(RecordingStartOptions opts)
    {
        if (opts.CaptureSystemAudio)
        {
            try
            {
                _loopback = new WasapiLoopbackCapture();
                _loopback.DataAvailable += (_, e) =>
                {
                    if (_isPaused || e.BytesRecorded <= 0) return;
                    var stereo48k = ConvertToStereo48kFloat(e.Buffer, e.BytesRecorded, _loopback.WaveFormat);
                    if (opts.CaptureMicrophone)
                    {
                        _audioMixer.PushInterleavedStereo(stereo48k);
                    }
                    else
                    {
                        for (var i = 0; i < stereo48k.Length; i++)
                            stereo48k[i] = StereoAudioRingMixer.SoftLimit(stereo48k[i] * 0.92f);
                        EnqueuePcm16(stereo48k);
                    }
                };
                _loopback.StartRecording();
            }
            catch
            {
                _loopback = null;
            }
        }

        if (opts.CaptureMicrophone)
        {
            try
            {
                _mic = new WasapiCapture();
                _mic.DataAvailable += (_, e) =>
                {
                    if (_isPaused || e.BytesRecorded <= 0) return;
                    var stereo48k = ConvertToStereo48kFloat(e.Buffer, e.BytesRecorded, _mic.WaveFormat);
                    if (opts.CaptureSystemAudio)
                        _audioMixer.MixIntoMicrophone(stereo48k, systemGain: 0.85f);
                    else
                        for (var i = 0; i < stereo48k.Length; i++)
                            stereo48k[i] = StereoAudioRingMixer.SoftLimit(stereo48k[i]);
                    EnqueuePcm16(stereo48k);
                };
                _mic.StartRecording();
            }
            catch
            {
                _mic = null;
            }
        }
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
        var pcm = new byte[stereo48k.Length * 2];
        for (var i = 0; i < stereo48k.Length; i++)
        {
            var s = (short)Math.Clamp((int)Math.Round(stereo48k[i] * 32767f), short.MinValue, short.MaxValue);
            pcm[i * 2] = (byte)(s & 0xFF);
            pcm[i * 2 + 1] = (byte)((s >> 8) & 0xFF);
        }
        _audioChunks.Enqueue((pcm, _clock.Elapsed - _pausedDuration));
    }

    private static float[] ConvertToStereo48kFloat(byte[] buffer, int bytes, WaveFormat fmt)
    {
        var channels = Math.Max(1, fmt.Channels);
        var isFloat = fmt.Encoding == WaveFormatEncoding.IeeeFloat;
        var bytesPerSample = fmt.BitsPerSample / 8;
        var inFrames = bytes / (channels * bytesPerSample);
        if (inFrames <= 0) return [];

        var srcStereo = new float[inFrames * 2];
        for (var f = 0; f < inFrames; f++)
        {
            float ReadSample(int ch)
            {
                var off = (f * channels + Math.Min(ch, channels - 1)) * bytesPerSample;
                if (isFloat && bytesPerSample == 4)
                    return BitConverter.ToSingle(buffer, off);
                if (bytesPerSample == 2)
                    return BitConverter.ToInt16(buffer, off) / 32768f;
                return 0f;
            }
            srcStereo[f * 2] = ReadSample(0);
            srcStereo[f * 2 + 1] = channels > 1 ? ReadSample(1) : srcStereo[f * 2];
        }

        if (fmt.SampleRate == StereoAudioRingMixer.TargetSampleRate)
            return srcStereo;

        var ratio = (double)StereoAudioRingMixer.TargetSampleRate / fmt.SampleRate;
        var outFrames = Math.Max(1, (int)Math.Round(inFrames * ratio));
        var dst = new float[outFrames * 2];
        for (var i = 0; i < outFrames; i++)
        {
            var pos = i / ratio;
            var i0 = Math.Min(inFrames - 1, (int)pos);
            var i1 = Math.Min(inFrames - 1, i0 + 1);
            var frac = (float)(pos - i0);
            dst[i * 2] = srcStereo[i0 * 2] * (1 - frac) + srcStereo[i1 * 2] * frac;
            dst[i * 2 + 1] = srcStereo[i0 * 2 + 1] * (1 - frac) + srcStereo[i1 * 2 + 1] * frac;
        }
        return dst;
    }

    private byte[] CaptureFrameBgra(RecordingStartOptions opts, int outW, int outH)
    {
        using var bmp = new Bitmap(outW, outH, DrawingPixelFormat.Format32bppArgb);
        using (var g = Graphics.FromImage(bmp))
        {
            g.SmoothingMode = SmoothingMode.AntiAlias;
            g.InterpolationMode = InterpolationMode.Bilinear;

            if (opts.TargetWindowHandle != 0)
            {
                var winBuf = ScreenCaptureService.CaptureWindowIndependent(opts.TargetWindowHandle);
                if (winBuf != null)
                {
                    var bgraSrc = winBuf.ToBgra32();
                    using var winBmp = new Bitmap(winBuf.Width, winBuf.Height, DrawingPixelFormat.Format32bppArgb);
                    var bd = winBmp.LockBits(new Rectangle(0, 0, winBuf.Width, winBuf.Height), ImageLockMode.WriteOnly, DrawingPixelFormat.Format32bppArgb);
                    Marshal.Copy(bgraSrc, 0, bd.Scan0, bgraSrc.Length);
                    winBmp.UnlockBits(bd);
                    g.DrawImage(winBmp, 0, 0, outW, outH);
                }
            }
            else
            {
                g.CopyFromScreen(opts.ScreenRegion.X, opts.ScreenRegion.Y, 0, 0, new Size(opts.ScreenRegion.Width, opts.ScreenRegion.Height), CopyPixelOperation.SourceCopy);
            }

            if (opts.ShowClickRipple)
                DrawClickRipples(g, opts.ScreenRegion.X, opts.ScreenRegion.Y);

            if (opts.ShowCursor && NativeMethods.GetCursorPos(out var pt))
            {
                var cx = pt.X - opts.ScreenRegion.X;
                var cy = pt.Y - opts.ScreenRegion.Y;
                if (cx >= 0 && cy >= 0 && cx < outW && cy < outH)
                {
                    using var fill = new SolidBrush(Color.FromArgb(230, 255, 255, 255));
                    using var pen = new Pen(Color.FromArgb(220, 24, 24, 27), 1.5f);
                    var arrow = new[]
                    {
                        new Point(cx, cy),
                        new Point(cx, cy + 16),
                        new Point(cx + 4, cy + 12),
                        new Point(cx + 8, cy + 18),
                        new Point(cx + 10, cy + 17),
                        new Point(cx + 6, cy + 11),
                        new Point(cx + 12, cy + 11)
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

    private void DrawClickRipples(Graphics g, int originX, int originY)
    {
        var now = _clock.ElapsedMilliseconds;
        lock (_rippleLock)
        {
            _ripples.RemoveAll(r => now - r.TimestampMs > 420);
            foreach (var r in _ripples)
            {
                var age = (now - r.TimestampMs) / 420.0;
                var radius = (float)(8 + age * 26);
                var alpha = (int)Math.Clamp((1.0 - age) * 210, 0, 255);
                var x = r.X - originX;
                var y = r.Y - originY;
                using var pen = new Pen(Color.FromArgb(alpha, 10, 132, 255), 3.0f);
                g.DrawEllipse(pen, x - radius, y - radius, radius * 2, radius * 2);
            }
        }
    }

    private void RunGifCaptureLoop(RecordingStartOptions opts, int outW, int outH, CancellationToken ct)
    {
        var gifFps = Math.Clamp(opts.Fps, 8, 15);
        var intervalMs = 1000 / gifFps;
        var scale = Math.Min(1.0, 960.0 / Math.Max(outW, outH));
        var gifW = Math.Max(16, (int)Math.Round(outW * scale));
        var gifH = Math.Max(16, (int)Math.Round(outH * scale));

        Directory.CreateDirectory(Path.GetDirectoryName(opts.OutputPath)!);
        using var fs = File.Create(opts.OutputPath);
        using var enc = new AnimatedGifEncoder(fs, gifW, gifH);

        while (!ct.IsCancellationRequested)
        {
            var sw = Stopwatch.StartNew();
            if (!_isPaused)
            {
                var bgra = CaptureFrameBgra(opts, gifW, gifH);
                var rgba = PixelBufferRgba.FromBgra32(gifW, gifH, bgra, gifW * 4);
                enc.AddFrame(rgba, intervalMs);
                Tick?.Invoke(_clock.Elapsed - _pausedDuration);
            }
            var wait = intervalMs - (int)sw.ElapsedMilliseconds;
            if (wait > 0) Thread.Sleep(wait);
        }
        enc.Finish();
    }

    private void RunMp4FrameProducer(RecordingStartOptions opts, int outW, int outH, CancellationToken ct)
    {
        var fps = Math.Clamp(opts.Fps, 15, 60);
        var intervalMs = 1000.0 / fps;
        var frameIdx = 0L;

        while (!ct.IsCancellationRequested)
        {
            var sw = Stopwatch.StartNew();
            if (!_isPaused)
            {
                if (_videoFrames.Count < 16)
                {
                    var bgra = CaptureFrameBgra(opts, outW, outH);
                    var ts = TimeSpan.FromSeconds(frameIdx / (double)fps);
                    _videoFrames.Enqueue((bgra, ts));
                    frameIdx++;
                }
                Tick?.Invoke(_clock.Elapsed - _pausedDuration);
            }
            var wait = (int)(intervalMs - sw.ElapsedMilliseconds);
            if (wait > 0) Thread.Sleep(wait);
        }
    }

    private async Task RunMp4WinRtEncoderAsync(RecordingStartOptions opts, int outW, int outH, CancellationToken ct)
    {
        var fps = Math.Clamp(opts.Fps, 15, 60);
        var videoProps = VideoEncodingProperties.CreateUncompressed(MediaEncodingSubtypes.Bgra8, (uint)outW, (uint)outH);
        videoProps.FrameRate.Numerator = (uint)fps;
        videoProps.FrameRate.Denominator = 1;
        var videoDesc = new VideoStreamDescriptor(videoProps);

        var hasAudio = _loopback != null || _mic != null;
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

        var audioSampleCursor = 0L;
        mss.SampleRequested += (_, args) =>
        {
            var req = args.Request;
            if (ReferenceEquals(req.StreamDescriptor, videoDesc))
            {
                while (_videoFrames.IsEmpty && !ct.IsCancellationRequested)
                    Thread.Sleep(5);

                if (_videoFrames.TryDequeue(out var frame))
                {
                    var sample = MediaStreamSample.CreateFromBuffer(frame.Bgra.AsBuffer(), frame.Timestamp);
                    sample.Duration = TimeSpan.FromSeconds(1.0 / fps);
                    req.Sample = sample;
                }
                else
                {
                    req.Sample = null;
                }
            }
            else if (audioDesc != null && ReferenceEquals(req.StreamDescriptor, audioDesc))
            {
                while (_audioChunks.IsEmpty && !ct.IsCancellationRequested)
                    Thread.Sleep(5);

                if (_audioChunks.TryDequeue(out var chunk))
                {
                    var frames = chunk.Pcm16.Length / 4;
                    var ts = TimeSpan.FromSeconds((double)audioSampleCursor / StereoAudioRingMixer.TargetSampleRate);
                    audioSampleCursor += frames;
                    var sample = MediaStreamSample.CreateFromBuffer(chunk.Pcm16.AsBuffer(), ts);
                    sample.Duration = TimeSpan.FromSeconds((double)frames / StereoAudioRingMixer.TargetSampleRate);
                    req.Sample = sample;
                }
                else
                {
                    req.Sample = null;
                }
            }
        };

        var dir = Path.GetDirectoryName(opts.OutputPath)!;
        var fileName = Path.GetFileName(opts.OutputPath);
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
        if (prep.CanTranscode)
        {
            await prep.TranscodeAsync();
        }
        await outStream.FlushAsync();
    }

    public void Dispose()
    {
        StopAudioCaptures();
        UninstallMouseHook();
        _cts?.Cancel();
        _cts?.Dispose();
    }
}
