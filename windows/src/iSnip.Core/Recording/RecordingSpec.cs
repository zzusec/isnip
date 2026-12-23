using System.Buffers.Binary;
using iSnip.Core.Models;

namespace iSnip.Core.Recording;

public static class RecordingVideoSpec
{
    public static (int Width, int Height) EvenPixelDimensions(
        double width,
        double height,
        double scale = 1.0,
        int maxLongEdge = 3840)
    {
        var safeScale = double.IsFinite(scale) && scale > 0 ? scale : 1.0;
        var rawW = Math.Max(2.0, width * safeScale);
        var rawH = Math.Max(2.0, height * safeScale);
        var cap = Math.Max(64.0, maxLongEdge);
        var longest = Math.Max(rawW, rawH);
        if (longest > cap)
        {
            var ratio = cap / longest;
            rawW *= ratio;
            rawH *= ratio;
        }
        var evenW = Math.Max(2, (int)Math.Round(rawW));
        var evenH = Math.Max(2, (int)Math.Round(rawH));
        if ((evenW & 1) == 1) evenW++;
        if ((evenH & 1) == 1) evenH++;
        return (evenW, evenH);
    }

    public static (int Width, int Height) GifPixelDimensions(
        int sourceWidth,
        int sourceHeight,
        int maxLongEdge = 960)
    {
        var srcW = Math.Max(16, sourceWidth);
        var srcH = Math.Max(16, sourceHeight);
        var cap = Math.Max(64, maxLongEdge);
        var scale = Math.Min(1.0, (double)cap / Math.Max(srcW, srcH));
        var outW = Math.Max(16, (int)Math.Round(srcW * scale));
        var outH = Math.Max(16, (int)Math.Round(srcH * scale));
        return (outW, outH);
    }

    public static (float X, float Y, float ScaleX, float ScaleY, bool IsInside) ComputeScaledOverlayPoint(
        int screenX,
        int screenY,
        PixelRect sourceRegion,
        int outWidth,
        int outHeight)
    {
        var srcW = Math.Max(1, sourceRegion.Width);
        var srcH = Math.Max(1, sourceRegion.Height);
        var dstW = Math.Max(1, outWidth);
        var dstH = Math.Max(1, outHeight);
        var scaleX = (float)dstW / srcW;
        var scaleY = (float)dstH / srcH;
        var relX = screenX - sourceRegion.X;
        var relY = screenY - sourceRegion.Y;
        var inside = relX >= 0 && relY >= 0 && relX < srcW && relY < srcH;
        return (relX * scaleX, relY * scaleY, scaleX, scaleY, inside);
    }

    public static int TargetBitrate(int width, int height, int fps, RecordingQuality quality)
    {
        var pixels = (double)Math.Max(2, width) * Math.Max(2, height);
        var effectiveFps = Math.Clamp(fps, 10, 120);
        var fpsFactor = 30.0 + (effectiveFps - 30.0) * 0.55;
        var bpp = quality == RecordingQuality.High ? 0.145 : 0.085;
        var raw = (int)Math.Round(pixels * Math.Max(15.0, fpsFactor) * bpp);
        var floor = quality == RecordingQuality.High ? 2_200_000 : 1_200_000;
        var ceil = quality == RecordingQuality.High ? 28_000_000 : 16_000_000;
        return Math.Clamp(raw, floor, ceil);
    }

    public static string FormatDuration(TimeSpan duration)
    {
        var total = Math.Max(0, (int)Math.Floor(duration.TotalSeconds));
        var hrs = total / 3600;
        var mins = (total % 3600) / 60;
        var secs = total % 60;
        return hrs > 0 ? $"{hrs}:{mins:D2}:{secs:D2}" : $"{mins:D2}:{secs:D2}";
    }

    public static bool IsValidFinalizedContainerHeader(ReadOnlySpan<byte> fileBytes, RecordingFormat format)
    {
        if (format == RecordingFormat.Gif)
        {
            if (fileBytes.Length < 16) return false;
            var isGif89 = fileBytes[0] == (byte)'G' && fileBytes[1] == (byte)'I' && fileBytes[2] == (byte)'F'
                          && fileBytes[3] == (byte)'8' && (fileBytes[4] == (byte)'9' || fileBytes[4] == (byte)'7')
                          && fileBytes[5] == (byte)'a';
            return isGif89 && fileBytes[^1] == 0x3B;
        }

        // MP4 ISO BMFF starts with a box size (uint32 BE >= 8) + 'ftyp' at bytes [4..8]
        if (fileBytes.Length < 32) return false;
        return fileBytes[4] == (byte)'f'
               && fileBytes[5] == (byte)'t'
               && fileBytes[6] == (byte)'y'
               && fileBytes[7] == (byte)'p';
    }
}

/// <summary>
/// Monotonic timeline coordinator shared by video and audio streams.
/// Eliminates frame-index timestamp compression under slow capture / queue-full drops
/// and keeps 48 kHz PCM audio aligned to pause-adjusted wall-clock recording time.
/// </summary>
public sealed class RecordingTimelineClock
{
    private static readonly TimeSpan MinVideoStep = TimeSpan.FromMilliseconds(1);

    private readonly object _lock = new();
    private readonly Func<TimeSpan> _monotonicNow;
    private bool _isPaused;
    private TimeSpan _pauseBeganAt;
    private TimeSpan _accumulatedPause = TimeSpan.Zero;
    private TimeSpan _lastVideoPts = TimeSpan.FromTicks(-1);
    private TimeSpan _audioCursorPts = TimeSpan.Zero;
    private bool _audioStarted;

    public RecordingTimelineClock(Func<TimeSpan> monotonicNow)
    {
        _monotonicNow = monotonicNow ?? throw new ArgumentNullException(nameof(monotonicNow));
    }

    public bool IsPaused
    {
        get { lock (_lock) return _isPaused; }
    }

    public TimeSpan ActiveElapsed
    {
        get
        {
            lock (_lock)
            {
                return ComputeActiveElapsedUnsafe(_monotonicNow());
            }
        }
    }

    public bool SetPaused(bool paused)
    {
        lock (_lock)
        {
            var now = _monotonicNow();
            if (paused)
            {
                if (_isPaused) return false;
                _isPaused = true;
                _pauseBeganAt = now;
                return true;
            }

            if (!_isPaused) return false;
            var delta = now - _pauseBeganAt;
            if (delta > TimeSpan.Zero)
                _accumulatedPause += delta;
            _isPaused = false;
            return true;
        }
    }

    public TimeSpan? TryStampVideoFrame()
    {
        lock (_lock)
        {
            if (_isPaused) return null;
            var pts = ComputeActiveElapsedUnsafe(_monotonicNow());
            if (_lastVideoPts.Ticks >= 0 && pts < _lastVideoPts + MinVideoStep)
                pts = _lastVideoPts + MinVideoStep;
            _lastVideoPts = pts;
            return pts;
        }
    }

    public static TimeSpan ComputeVideoSampleDuration(
        TimeSpan currentPts,
        TimeSpan? nextPts,
        TimeSpan stopElapsed,
        int nominalFps)
    {
        var minFrameDur = TimeSpan.FromSeconds(1.0 / Math.Clamp(nominalFps, 1, 120));
        if (nextPts.HasValue)
        {
            var delta = nextPts.Value - currentPts;
            return delta > MinVideoStep ? delta : MinVideoStep;
        }

        var tail = stopElapsed - currentPts;
        return tail > minFrameDur ? tail : minFrameDur;
    }

    public (byte[] Pcm16, TimeSpan Timestamp, TimeSpan Duration) NormalizeAudioChunk(
        byte[] pcm16Stereo48k,
        TimeSpan captureEndActiveElapsed)
    {
        var inFrames = pcm16Stereo48k.Length / 4;
        if (inFrames <= 0)
            return ([], _audioCursorPts, TimeSpan.Zero);

        lock (_lock)
        {
            var chunkDuration = TimeSpan.FromSeconds((double)inFrames / StereoAudioRingMixer.TargetSampleRate);
            var idealStart = captureEndActiveElapsed > chunkDuration
                ? captureEndActiveElapsed - chunkDuration
                : TimeSpan.Zero;

            if (!_audioStarted)
            {
                _audioStarted = true;
                _audioCursorPts = TimeSpan.Zero;
            }

            var emitBytes = pcm16Stereo48k;
            var emitFrames = inFrames;
            var gap = idealStart - _audioCursorPts;

            if (gap > TimeSpan.FromMilliseconds(45))
            {
                // Bridge audio silence gap (up to 2.0s per step) so AAC stream stays locked to video clock
                var silenceFrames = Math.Min(
                    StereoAudioRingMixer.TargetSampleRate * 2,
                    Math.Max(0, (int)Math.Round(gap.TotalSeconds * StereoAudioRingMixer.TargetSampleRate)));
                if (silenceFrames > 0)
                {
                    var silenceBytes = silenceFrames * 4;
                    var combined = new byte[silenceBytes + pcm16Stereo48k.Length];
                    Buffer.BlockCopy(pcm16Stereo48k, 0, combined, silenceBytes, pcm16Stereo48k.Length);
                    emitBytes = combined;
                    emitFrames = silenceFrames + inFrames;
                }
            }
            else if (gap < TimeSpan.FromMilliseconds(-80) && inFrames > 8)
            {
                // Trim excess leading samples if audio clock ran faster than monotonic clock
                var lagFrames = (int)Math.Round((-gap.TotalSeconds) * StereoAudioRingMixer.TargetSampleRate);
                var trimFrames = Math.Min(lagFrames, inFrames / 2);
                if (trimFrames > 0)
                {
                    var remFrames = inFrames - trimFrames;
                    var trimmed = new byte[remFrames * 4];
                    Buffer.BlockCopy(pcm16Stereo48k, trimFrames * 4, trimmed, 0, trimmed.Length);
                    emitBytes = trimmed;
                    emitFrames = remFrames;
                }
            }

            var startPts = _audioCursorPts;
            var outDur = TimeSpan.FromSeconds((double)emitFrames / StereoAudioRingMixer.TargetSampleRate);
            _audioCursorPts += outDur;
            return (emitBytes, startPts, outDur);
        }
    }

    private TimeSpan ComputeActiveElapsedUnsafe(TimeSpan rawNow)
    {
        var effectiveNow = _isPaused ? _pauseBeganAt : rawNow;
        var active = effectiveNow - _accumulatedPause;
        return active > TimeSpan.Zero ? active : TimeSpan.Zero;
    }
}

public enum EffectiveAudioRoutingMode
{
    None,
    SystemOnly,
    MicrophoneOnly,
    Mixed
}

/// <summary>
/// Routes system loopback and microphone streams based on actual started/healthy sources,
/// degrading gracefully to system-only audio if microphone fails at startup or stalls mid-session.
/// </summary>
public sealed class DualAudioRoutingController
{
    private readonly object _lock = new();
    private EffectiveAudioRoutingMode _mode = EffectiveAudioRoutingMode.None;
    private long _sessionStartedMs;
    private long _lastMicSampleMs = -1;
    private string? _statusNotice;

    public EffectiveAudioRoutingMode Mode
    {
        get { lock (_lock) return _mode; }
    }

    public bool HasAnyActiveAudio
    {
        get { lock (_lock) return _mode != EffectiveAudioRoutingMode.None; }
    }

    public string? StatusNotice
    {
        get { lock (_lock) return _statusNotice; }
    }

    public void Configure(
        bool wantSystemAudio,
        bool wantMicrophone,
        bool systemStarted,
        bool micStarted,
        long nowMs = 0,
        string? fallbackNotice = null)
    {
        lock (_lock)
        {
            _sessionStartedMs = nowMs;
            _lastMicSampleMs = -1;
            _statusNotice = fallbackNotice;

            var sys = wantSystemAudio && systemStarted;
            var mic = wantMicrophone && micStarted;
            _mode = (sys, mic) switch
            {
                (true, true) => EffectiveAudioRoutingMode.Mixed,
                (true, false) => EffectiveAudioRoutingMode.SystemOnly,
                (false, true) => EffectiveAudioRoutingMode.MicrophoneOnly,
                _ => EffectiveAudioRoutingMode.None
            };
        }
    }

    public void NotifyMicrophoneDisconnected(string? notice = null)
    {
        lock (_lock)
        {
            if (notice != null) _statusNotice = notice;
            if (_mode == EffectiveAudioRoutingMode.Mixed)
                _mode = EffectiveAudioRoutingMode.SystemOnly;
            else if (_mode == EffectiveAudioRoutingMode.MicrophoneOnly)
                _mode = EffectiveAudioRoutingMode.None;
        }
    }

    public float[]? ProcessSystemAudio(
        ReadOnlySpan<float> stereo48k,
        long nowMs,
        StereoAudioRingMixer mixer)
    {
        if (stereo48k.Length < 2) return null;

        EffectiveAudioRoutingMode currentMode;
        bool micStalled;
        lock (_lock)
        {
            currentMode = _mode;
            if (currentMode is EffectiveAudioRoutingMode.None or EffectiveAudioRoutingMode.MicrophoneOnly)
                return null;

            var refMs = _lastMicSampleMs >= 0 ? _lastMicSampleMs : _sessionStartedMs;
            micStalled = currentMode == EffectiveAudioRoutingMode.Mixed && (nowMs - refMs) > 180;
        }

        if (currentMode == EffectiveAudioRoutingMode.SystemOnly)
        {
            var direct = stereo48k.ToArray();
            for (var i = 0; i < direct.Length; i++)
                direct[i] = StereoAudioRingMixer.SoftLimit(direct[i] * 0.92f);
            return direct;
        }

        mixer.PushInterleavedStereo(stereo48k);
        if (micStalled)
        {
            var drained = mixer.DrainBufferedSystemAudio(systemGain: 0.92f);
            return drained.Length >= 2 ? drained : null;
        }
        return null;
    }

    public float[]? ProcessMicrophoneAudio(
        ReadOnlySpan<float> micStereo48k,
        long nowMs,
        StereoAudioRingMixer mixer)
    {
        if (micStereo48k.Length < 2) return null;

        EffectiveAudioRoutingMode currentMode;
        lock (_lock)
        {
            currentMode = _mode;
            if (currentMode is EffectiveAudioRoutingMode.None or EffectiveAudioRoutingMode.SystemOnly)
                return null;
            _lastMicSampleMs = nowMs;
        }

        var buf = micStereo48k.ToArray();
        if (currentMode == EffectiveAudioRoutingMode.Mixed)
        {
            mixer.MixIntoMicrophone(buf, systemGain: 0.85f);
        }
        else
        {
            for (var i = 0; i < buf.Length; i++)
                buf[i] = StereoAudioRingMixer.SoftLimit(buf[i]);
        }
        return buf;
    }
}

public enum PcmSampleKind
{
    Unsupported = 0,
    UnsignedPcm8,
    SignedPcm16,
    SignedPcm24Packed,
    SignedPcm24In32,
    SignedPcm32,
    IeeeFloat32,
    IeeeFloat64
}

/// <summary>
/// Decodes WASAPI WaveFormat &amp; WaveFormatExtensible buffers (IEEE Float32/64, PCM 8/16/24-packed/24-in-32/32,
/// mono or multi-channel, arbitrary sample rate) into 48 kHz interleaved stereo Float32.
/// </summary>
public static class PcmAudioSampleDecoder
{
    // KSDATAFORMAT_SUBTYPE_PCM: 00000001-0000-0010-8000-00aa00389b71
    public static readonly Guid SubtypePcm = new("00000001-0000-0010-8000-00aa00389b71");
    // KSDATAFORMAT_SUBTYPE_IEEE_FLOAT: 00000003-0000-0010-8000-00aa00389b71
    public static readonly Guid SubtypeIeeeFloat = new("00000003-0000-0010-8000-00aa00389b71");

    public static PcmSampleKind ResolveSampleKind(
        ushort waveFormatTag,
        int bitsPerSample,
        int validBitsPerSample = 0,
        Guid? extensibleSubFormat = null)
    {
        // WAVE_FORMAT_IEEE_FLOAT = 0x0003, WAVE_FORMAT_PCM = 0x0001, WAVE_FORMAT_EXTENSIBLE = 0xFFFE
        var isFloat = waveFormatTag == 0x0003
                      || (waveFormatTag == 0xFFFE && extensibleSubFormat == SubtypeIeeeFloat);
        var isPcm = waveFormatTag == 0x0001
                    || (waveFormatTag == 0xFFFE && extensibleSubFormat == SubtypePcm);

        if (isFloat)
        {
            return bitsPerSample switch
            {
                32 => PcmSampleKind.IeeeFloat32,
                64 => PcmSampleKind.IeeeFloat64,
                _ => PcmSampleKind.Unsupported
            };
        }

        if (isPcm)
        {
            var effectiveValid = validBitsPerSample > 0 ? validBitsPerSample : bitsPerSample;
            return bitsPerSample switch
            {
                8 => PcmSampleKind.UnsignedPcm8,
                16 => PcmSampleKind.SignedPcm16,
                24 => PcmSampleKind.SignedPcm24Packed,
                32 when effectiveValid <= 24 => PcmSampleKind.SignedPcm24In32,
                32 => PcmSampleKind.SignedPcm32,
                _ => PcmSampleKind.Unsupported
            };
        }

        return PcmSampleKind.Unsupported;
    }

    public static bool TryDecodeToStereo48kFloat(
        ReadOnlySpan<byte> buffer,
        PcmSampleKind kind,
        int channels,
        int sampleRate,
        out float[] stereo48k)
    {
        stereo48k = [];
        if (kind == PcmSampleKind.Unsupported || channels <= 0 || sampleRate <= 0)
            return false;

        var bytesPerSample = kind switch
        {
            PcmSampleKind.UnsignedPcm8 => 1,
            PcmSampleKind.SignedPcm16 => 2,
            PcmSampleKind.SignedPcm24Packed => 3,
            PcmSampleKind.SignedPcm24In32 or PcmSampleKind.SignedPcm32 or PcmSampleKind.IeeeFloat32 => 4,
            PcmSampleKind.IeeeFloat64 => 8,
            _ => 0
        };
        if (bytesPerSample <= 0) return false;

        var frameStride = channels * bytesPerSample;
        var inFrames = buffer.Length / frameStride;
        if (inFrames <= 0) return true;

        var srcStereo = new float[inFrames * 2];
        for (var f = 0; f < inFrames; f++)
        {
            var frameBase = f * frameStride;
            var left = ReadSingleChannelSample(buffer.Slice(frameBase, bytesPerSample), kind);
            var right = channels > 1
                ? ReadSingleChannelSample(buffer.Slice(frameBase + bytesPerSample, bytesPerSample), kind)
                : left;
            srcStereo[f * 2] = left;
            srcStereo[f * 2 + 1] = right;
        }

        if (sampleRate == StereoAudioRingMixer.TargetSampleRate)
        {
            stereo48k = srcStereo;
            return true;
        }

        var ratio = (double)StereoAudioRingMixer.TargetSampleRate / sampleRate;
        var outFrames = Math.Max(1, (int)Math.Round(inFrames * ratio));
        var dst = new float[outFrames * 2];
        for (var i = 0; i < outFrames; i++)
        {
            var pos = i / ratio;
            var i0 = Math.Min(inFrames - 1, (int)pos);
            var i1 = Math.Min(inFrames - 1, i0 + 1);
            var frac = (float)(pos - i0);
            dst[i * 2] = srcStereo[i0 * 2] * (1f - frac) + srcStereo[i1 * 2] * frac;
            dst[i * 2 + 1] = srcStereo[i0 * 2 + 1] * (1f - frac) + srcStereo[i1 * 2 + 1] * frac;
        }

        stereo48k = dst;
        return true;
    }

    private static float ReadSingleChannelSample(ReadOnlySpan<byte> s, PcmSampleKind kind)
    {
        switch (kind)
        {
            case PcmSampleKind.UnsignedPcm8:
                return (s[0] - 128) / 128f;
            case PcmSampleKind.SignedPcm16:
                return BinaryPrimitives.ReadInt16LittleEndian(s) / 32768f;
            case PcmSampleKind.SignedPcm24Packed:
            {
                var u24 = s[0] | (s[1] << 8) | (s[2] << 16);
                var signed24 = (u24 << 8) >> 8;
                return signed24 / 8388608f;
            }
            case PcmSampleKind.SignedPcm24In32:
            case PcmSampleKind.SignedPcm32:
                return (float)(BinaryPrimitives.ReadInt32LittleEndian(s) / 2147483648.0);
            case PcmSampleKind.IeeeFloat32:
            {
                var v = BinaryPrimitives.ReadSingleLittleEndian(s);
                return float.IsFinite(v) ? Math.Clamp(v, -1.5f, 1.5f) : 0f;
            }
            case PcmSampleKind.IeeeFloat64:
            {
                var v = BinaryPrimitives.ReadDoubleLittleEndian(s);
                return double.IsFinite(v) ? Math.Clamp((float)v, -1.5f, 1.5f) : 0f;
            }
            default:
                return 0f;
        }
    }
}

/// <summary>
/// Thread-safe 48 kHz stereo Float32 ring buffer &amp; soft-limiting mixer
/// for mixing WASAPI Loopback system audio with microphone audio into a single stereo track.
/// </summary>
public sealed class StereoAudioRingMixer
{
    public const int TargetSampleRate = 48_000;
    public const int Channels = 2;

    private readonly object _lock = new();
    private readonly int _capacityFrames;
    private readonly float[] _ring;
    private int _readFrameIndex;
    private int _availableFrames;

    public StereoAudioRingMixer(double maxBufferedSeconds = 0.45)
    {
        _capacityFrames = Math.Max(2048, (int)Math.Round(TargetSampleRate * maxBufferedSeconds));
        _ring = new float[_capacityFrames * Channels];
    }

    public int BufferedFrameCount
    {
        get
        {
            lock (_lock) return _availableFrames;
        }
    }

    public void Reset()
    {
        lock (_lock)
        {
            _readFrameIndex = 0;
            _availableFrames = 0;
        }
    }

    public void PushInterleavedStereo(ReadOnlySpan<float> samples)
    {
        var frameCount = samples.Length / 2;
        if (frameCount <= 0) return;
        lock (_lock)
        {
            var incoming = Math.Min(frameCount, _capacityFrames);
            var startOffset = (frameCount - incoming) * 2;
            var overflow = (_availableFrames + incoming) - _capacityFrames;
            if (overflow > 0)
            {
                _readFrameIndex = (_readFrameIndex + overflow) % _capacityFrames;
                _availableFrames -= overflow;
            }

            var writeIdx = (_readFrameIndex + _availableFrames) % _capacityFrames;
            for (var i = 0; i < incoming; i++)
            {
                var src = startOffset + i * 2;
                var dst = writeIdx * 2;
                _ring[dst] = samples[src];
                _ring[dst + 1] = samples[src + 1];
                writeIdx++;
                if (writeIdx == _capacityFrames) writeIdx = 0;
            }
            _availableFrames += incoming;
        }
    }

    public void MixIntoMicrophone(Span<float> micInterleavedStereo, float systemGain = 0.85f)
    {
        var frameCount = micInterleavedStereo.Length / 2;
        if (frameCount <= 0) return;

        int toRead;
        lock (_lock)
        {
            toRead = Math.Min(frameCount, _availableFrames);
            var rIdx = _readFrameIndex;
            for (var i = 0; i < toRead; i++)
            {
                var src = rIdx * 2;
                var dst = i * 2;
                micInterleavedStereo[dst] = SoftLimit(micInterleavedStereo[dst] + _ring[src] * systemGain);
                micInterleavedStereo[dst + 1] = SoftLimit(micInterleavedStereo[dst + 1] + _ring[src + 1] * systemGain);
                rIdx++;
                if (rIdx == _capacityFrames) rIdx = 0;
            }
            _readFrameIndex = rIdx;
            _availableFrames -= toRead;
        }

        for (var i = toRead; i < frameCount; i++)
        {
            var dst = i * 2;
            micInterleavedStereo[dst] = SoftLimit(micInterleavedStereo[dst]);
            micInterleavedStereo[dst + 1] = SoftLimit(micInterleavedStereo[dst + 1]);
        }
    }

    public float[] DrainBufferedSystemAudio(int? maxFrames = null, float systemGain = 0.92f)
    {
        lock (_lock)
        {
            var count = maxFrames.HasValue ? Math.Min(Math.Max(0, maxFrames.Value), _availableFrames) : _availableFrames;
            if (count <= 0) return [];
            var outBuf = new float[count * 2];
            var rIdx = _readFrameIndex;
            for (var i = 0; i < count; i++)
            {
                var src = rIdx * 2;
                var dst = i * 2;
                outBuf[dst] = SoftLimit(_ring[src] * systemGain);
                outBuf[dst + 1] = SoftLimit(_ring[src + 1] * systemGain);
                rIdx++;
                if (rIdx == _capacityFrames) rIdx = 0;
            }
            _readFrameIndex = rIdx;
            _availableFrames -= count;
            return outBuf;
        }
    }

    public static float SoftLimit(float x)
    {
        if (!float.IsFinite(x)) return 0f;
        const float threshold = 0.85f;
        const float headroom = 0.15f;
        var ax = MathF.Abs(x);
        if (ax <= threshold) return x;
        var compressed = threshold + headroom * (float)Math.Tanh((ax - threshold) / headroom);
        return x >= 0 ? MathF.Min(1.0f, compressed) : MathF.Max(-1.0f, -compressed);
    }
}
