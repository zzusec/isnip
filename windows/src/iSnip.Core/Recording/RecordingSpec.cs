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
}

/// <summary>
/// Thread-safe 48 kHz stereo Float32 ring buffer & soft-limiting mixer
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
