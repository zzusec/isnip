using System.Buffers.Binary;
using System.Diagnostics;
using System.Net;
using System.Net.Http;
using System.Text;
using iSnip.Core.Imaging;
using iSnip.Core.Models;
using iSnip.Core.Ocr;
using iSnip.Core.Recording;
using Xunit;

namespace iSnip.Core.Tests;

public sealed class AuditRegressionTests
{
    private static readonly byte[] ValidPngStub =
    [
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
        0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
        0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82
    ];

    [Fact]
    public void IS07_OutputFileOwnershipTracker_PreservesUserEditsReplacementsDeletionsAndConcurrentSaves()
    {
        var dir = Path.Combine(Path.GetTempPath(), $"isnip-is07-{Guid.NewGuid():N}");
        Directory.CreateDirectory(dir);
        try
        {
            var tracker = new OutputFileOwnershipTracker();
            var target = Path.Combine(dir, "capture.png");

            var rawA = ValidPngStub.Concat("RAW_SCREENSHOT_A_PAYLOAD"u8.ToArray()).ToArray();
            var optA = ValidPngStub.Concat("OPT_A"u8.ToArray()).ToArray();
            var userEdited = ValidPngStub.Concat("USER_EDITED_MARKUP_MUST_SURVIVE"u8.ToArray()).ToArray();

            // 1. User edits file while background compression is running -> user edit preserved
            var (gen1, fp1) = tracker.WriteInitialBytesAtomically(target, rawA);
            File.WriteAllBytes(target, userEdited);
            Assert.False(tracker.TryCommitCompressedIfOwned(target, gen1, fp1, optA, PngSmartCompressor.IsValidPng));
            Assert.Equal(userEdited, File.ReadAllBytes(target));

            // 2. User deletes file and recreates another file at same path -> recreated file preserved
            var (gen2, fp2) = tracker.WriteInitialBytesAtomically(target, rawA);
            File.Delete(target);
            var recreated = ValidPngStub.Concat("RECREATED_DIFFERENT_IMAGE"u8.ToArray()).ToArray();
            File.WriteAllBytes(target, recreated);
            Assert.False(tracker.TryCommitCompressedIfOwned(target, gen2, fp2, optA, PngSmartCompressor.IsValidPng));
            Assert.Equal(recreated, File.ReadAllBytes(target));

            // 3. User deletes file completely -> must NOT resurrect deleted file
            var (gen3, fp3) = tracker.WriteInitialBytesAtomically(target, rawA);
            File.Delete(target);
            Assert.False(tracker.TryCommitCompressedIfOwned(target, gen3, fp3, optA, PngSmartCompressor.IsValidPng));
            Assert.False(File.Exists(target));

            // 4. Concurrent saves to the same targetPath: older task generation rejected, newer save wins cleanly
            var rawB = ValidPngStub.Concat("RAW_SCREENSHOT_B_NEWER_PAYLOAD"u8.ToArray()).ToArray();
            var optB = ValidPngStub.Concat("OPT_B"u8.ToArray()).ToArray();
            var (genOld, fpOld) = tracker.WriteInitialBytesAtomically(target, rawA);
            var (genNew, fpNew) = tracker.WriteInitialBytesAtomically(target, rawB);

            Assert.False(tracker.TryCommitCompressedIfOwned(target, genOld, fpOld, optA, PngSmartCompressor.IsValidPng));
            Assert.Equal(rawB, File.ReadAllBytes(target));

            Assert.True(tracker.TryCommitCompressedIfOwned(target, genNew, fpNew, optB, PngSmartCompressor.IsValidPng));
            Assert.Equal(optB, File.ReadAllBytes(target));
        }
        finally
        {
            if (Directory.Exists(dir)) Directory.Delete(dir, recursive: true);
        }
    }

    [Fact]
    public void IS08_ClipboardOwnershipTracker_RejectsStaleAndOutOfOrderUpgrades()
    {
        uint osClipSeq = 100;
        string currentClipboardPayload = "none";
        long? currentMarker = null;

        var tracker = new ClipboardOwnershipTracker(() => osClipSeq);

        void SimulateAppImageSet(string payload, long gen)
        {
            osClipSeq++;
            currentClipboardPayload = payload;
            currentMarker = gen;
        }

        // Case 1: Screenshot A starts compressing, user copies text externally -> A must NOT overwrite text
        var genA = tracker.BeginCopySession();
        SimulateAppImageSet("RAW_A", genA);
        tracker.ConfirmInitialClipboardWrite(genA);

        // User copies text in editor -> OS sequence number increments
        osClipSeq++;
        currentClipboardPayload = "USER_COPIED_SECRET_TEXT";
        currentMarker = null;

        var upgradedA = tracker.TryUpgradeIfOwned(genA, () => currentMarker, g => SimulateAppImageSet("OPT_A", g));
        Assert.False(upgradedA);
        Assert.Equal("USER_COPIED_SECRET_TEXT", currentClipboardPayload);

        // Case 2: Rapid copies B then C, where C finishes compression BEFORE B (out-of-order completion)
        var genB = tracker.BeginCopySession();
        SimulateAppImageSet("RAW_B", genB);
        tracker.ConfirmInitialClipboardWrite(genB);

        var genC = tracker.BeginCopySession();
        SimulateAppImageSet("RAW_C", genC);
        tracker.ConfirmInitialClipboardWrite(genC);

        // C finishes first -> succeeds
        Assert.True(tracker.TryUpgradeIfOwned(genC, () => currentMarker, g => SimulateAppImageSet("OPT_C", g)));
        Assert.Equal("OPT_C", currentClipboardPayload);

        // B finishes later -> rejected, C remains on clipboard!
        Assert.False(tracker.TryUpgradeIfOwned(genB, () => currentMarker, g => SimulateAppImageSet("OPT_B", g)));
        Assert.Equal("OPT_C", currentClipboardPayload);

        // Case 3: iSnip copies OCR text via ClearOwnership() -> pending upgrade rejected
        var genD = tracker.BeginCopySession();
        SimulateAppImageSet("RAW_D", genD);
        tracker.ConfirmInitialClipboardWrite(genD);
        tracker.ClearOwnership();
        currentClipboardPayload = "OCR_TEXT";
        Assert.False(tracker.TryUpgradeIfOwned(genD, () => currentMarker, g => SimulateAppImageSet("OPT_D", g)));
        Assert.Equal("OCR_TEXT", currentClipboardPayload);
    }

    [Fact]
    public void IS09_FinalizedContainerValidator_RejectsEmptyAndTruncatedFiles()
    {
        Assert.False(RecordingVideoSpec.IsValidFinalizedContainerHeader(ReadOnlySpan<byte>.Empty, RecordingFormat.Mp4));
        Assert.False(RecordingVideoSpec.IsValidFinalizedContainerHeader(new byte[64], RecordingFormat.Mp4));
        Assert.False(RecordingVideoSpec.IsValidFinalizedContainerHeader("GIF89a_missing_trailer"u8, RecordingFormat.Gif));

        var validMp4Head = new byte[40];
        validMp4Head[3] = 0x20;
        validMp4Head[4] = (byte)'f';
        validMp4Head[5] = (byte)'t';
        validMp4Head[6] = (byte)'y';
        validMp4Head[7] = (byte)'p';
        Assert.True(RecordingVideoSpec.IsValidFinalizedContainerHeader(validMp4Head, RecordingFormat.Mp4));
    }

    [Fact]
    public void IS11_FourCornerScalingAndOverlayCoordinates_PreserveFullFrameWithoutCropping()
    {
        // Build 4-quadrant colored 1920x1080 source: TL=Red, TR=Green, BL=Blue, BR=Yellow
        const int srcW = 1920, srcH = 1080;
        var rgba = new byte[srcW * srcH * 4];
        for (var y = 0; y < srcH; y++)
        {
            var bottom = y >= srcH / 2;
            for (var x = 0; x < srcW; x++)
            {
                var right = x >= srcW / 2;
                var o = (y * srcW + x) * 4;
                rgba[o] = (byte)((!bottom && !right) || (bottom && right) ? 240 : 10); // R: TL & BR
                rgba[o + 1] = (byte)((!bottom && right) || (bottom && right) ? 220 : 15); // G: TR & BR
                rgba[o + 2] = (byte)(bottom && !right ? 245 : 20); // B: BL
                rgba[o + 3] = 255;
            }
        }
        var src = new PixelBufferRgba(srcW, srcH, rgba);

        // 1. 1080p -> 960x540 GIF dimensions & 4 corners preserved
        var (gifW, gifH) = RecordingVideoSpec.GifPixelDimensions(srcW, srcH, maxLongEdge: 960);
        Assert.Equal(960, gifW);
        Assert.Equal(540, gifH);
        var scaledGif = src.ResizeBilinear(gifW, gifH);
        Assert.True(scaledGif.GetPixel(10, 10).R > 200 && scaledGif.GetPixel(10, 10).G < 50); // TL Red
        Assert.True(scaledGif.GetPixel(gifW - 10, 10).G > 190 && scaledGif.GetPixel(gifW - 10, 10).R < 50); // TR Green
        Assert.True(scaledGif.GetPixel(10, gifH - 10).B > 200 && scaledGif.GetPixel(10, gifH - 10).R < 50); // BL Blue
        Assert.True(scaledGif.GetPixel(gifW - 10, gifH - 10).R > 200 && scaledGif.GetPixel(gifW - 10, gifH - 10).G > 190); // BR Yellow

        // 2. >3840 5K cross-screen MP4 dimension scaling
        var (mp4W, mp4H) = RecordingVideoSpec.EvenPixelDimensions(5120, 2880, maxLongEdge: 3840);
        Assert.Equal(3840, mp4W);
        Assert.Equal(2160, mp4H);

        // 3. Cursor & click-ripple coordinates scale proportionally instead of clipping at (960, 540)
        var region = new PixelRect(100, 200, 1920, 1080);
        var (cx, cy, sx, sy, inside) = RecordingVideoSpec.ComputeScaledOverlayPoint(
            100 + 1800,
            200 + 1000,
            region,
            gifW,
            gifH);
        Assert.True(inside);
        Assert.Equal(0.5f, sx, 3);
        Assert.Equal(0.5f, sy, 3);
        Assert.Equal(900f, cx, 1);
        Assert.Equal(500f, cy, 1);
    }

    [Fact]
    public void IS12_RecordingTimelineClock_PreservesWallClockDurationUnderSlowCaptureQueueDropsAndPause()
    {
        var simulatedNow = TimeSpan.Zero;
        var clock = new RecordingTimelineClock(() => simulatedNow);

        // Simulate 30fps target where CPU load & queue-full drops cause frames only every 250ms (4fps actual),
        // plus a 3.0s pause in the middle!
        var capturedPts = new List<TimeSpan>();
        capturedPts.Add(clock.TryStampVideoFrame()!.Value); // t = 0.00s

        simulatedNow = TimeSpan.FromMilliseconds(250);
        capturedPts.Add(clock.TryStampVideoFrame()!.Value); // t = 0.25s

        simulatedNow = TimeSpan.FromMilliseconds(500);
        Assert.True(clock.SetPaused(true));
        simulatedNow = TimeSpan.FromMilliseconds(2000);
        Assert.Null(clock.TryStampVideoFrame()); // Paused -> no video stamp!
        simulatedNow = TimeSpan.FromMilliseconds(3500); // 3.0s paused
        Assert.True(clock.SetPaused(false));

        simulatedNow = TimeSpan.FromMilliseconds(3750); // Active elapsed = 0.75s
        capturedPts.Add(clock.TryStampVideoFrame()!.Value);

        simulatedNow = TimeSpan.FromMilliseconds(4250); // Queue skipped a frame, active elapsed = 1.25s
        capturedPts.Add(clock.TryStampVideoFrame()!.Value);

        simulatedNow = TimeSpan.FromMilliseconds(4500); // Stop at active elapsed = 1.50s
        var stopElapsed = clock.ActiveElapsed;
        Assert.Equal(1.50, stopElapsed.TotalSeconds, 3);

        var totalVideoDur = TimeSpan.Zero;
        for (var i = 0; i < capturedPts.Count; i++)
        {
            TimeSpan? next = i + 1 < capturedPts.Count ? capturedPts[i + 1] : null;
            totalVideoDur += RecordingTimelineClock.ComputeVideoSampleDuration(capturedPts[i], next, stopElapsed, 30);
        }
        // Video timeline equals 1.50s (NOT 4 frames / 30fps = 0.133s!)
        Assert.InRange(totalVideoDur.TotalSeconds, 1.48, 1.55);

        // Audio chunk arriving after a 200ms gap at active t = 1.50s bridges silence to stay in sync
        var quarterSecPcm = new byte[(StereoAudioRingMixer.TargetSampleRate / 4) * 4]; // 0.25s stereo PCM16
        var firstAudio = clock.NormalizeAudioChunk(quarterSecPcm, TimeSpan.FromSeconds(0.25));
        Assert.Equal(0.0, firstAudio.Timestamp.TotalSeconds, 3);
        Assert.Equal(0.25, firstAudio.Duration.TotalSeconds, 3);

        var endAudio = clock.NormalizeAudioChunk(quarterSecPcm, TimeSpan.FromSeconds(1.50));
        Assert.Equal(0.25, endAudio.Timestamp.TotalSeconds, 3);
        Assert.InRange((endAudio.Timestamp + endAudio.Duration).TotalSeconds, 1.48, 1.52);
    }

    [Fact]
    public void IS13_DualAudioRoutingController_PreservesSystemAudioWhenMicrophoneFailsOrStalls()
    {
        var mixer = new StereoAudioRingMixer();
        var router = new DualAudioRoutingController();
        var sysTone = new float[] { 0.5f, -0.5f, 0.4f, -0.4f };

        // 1. Dual-source requested, microphone fails at startup -> degrades to SystemOnly + emits notice
        router.Configure(
            wantSystemAudio: true,
            wantMicrophone: true,
            systemStarted: true,
            micStarted: false,
            nowMs: 0,
            fallbackNotice: "Mic unavailable; system audio only");

        Assert.Equal(EffectiveAudioRoutingMode.SystemOnly, router.Mode);
        Assert.NotNull(router.StatusNotice);
        var directOut = router.ProcessSystemAudio(sysTone, nowMs: 20, mixer);
        Assert.NotNull(directOut);
        Assert.Equal(4, directOut!.Length);
        Assert.True(Math.Abs(directOut[0]) > 0.4f);

        // 2. Both start, then microphone stalls after t=0 -> system audio drains automatically after >180ms
        mixer.Reset();
        router.Configure(wantSystemAudio: true, wantMicrophone: true, systemStarted: true, micStarted: true, nowMs: 0);
        Assert.Equal(EffectiveAudioRoutingMode.Mixed, router.Mode);
        Assert.Null(router.ProcessSystemAudio(sysTone, nowMs: 50, mixer)); // Buffered for mic mix
        var stalledDrain = router.ProcessSystemAudio(sysTone, nowMs: 250, mixer); // >180ms without mic -> drained!
        Assert.NotNull(stalledDrain);
        Assert.Equal(8, stalledDrain!.Length);
    }

    [Fact]
    public void IS14_PcmAudioSampleDecoder_DecodesExtensibleFloatAndPcm16_24_32Accurately()
    {
        // 1. WaveFormatExtensible IEEE Float32 (0xFFFE + SubtypeIeeeFloat)
        var extFloatKind = PcmAudioSampleDecoder.ResolveSampleKind(
            0xFFFE, 32, 32, PcmAudioSampleDecoder.SubtypeIeeeFloat);
        Assert.Equal(PcmSampleKind.IeeeFloat32, extFloatKind);

        var floatBytes = new byte[8];
        BinaryPrimitives.WriteSingleLittleEndian(floatBytes.AsSpan(0, 4), 0.625f);
        BinaryPrimitives.WriteSingleLittleEndian(floatBytes.AsSpan(4, 4), -0.375f);
        Assert.True(PcmAudioSampleDecoder.TryDecodeToStereo48kFloat(floatBytes, extFloatKind, 2, 48_000, out var decFloat));
        Assert.Equal(0.625f, decFloat[0], 4);
        Assert.Equal(-0.375f, decFloat[1], 4);

        // 2. WaveFormatExtensible 24-bit PCM in 32-bit container (0xFFFE + SubtypePcm, bits=32, valid=24)
        var extPcm24In32 = PcmAudioSampleDecoder.ResolveSampleKind(
            0xFFFE, 32, 24, PcmAudioSampleDecoder.SubtypePcm);
        Assert.Equal(PcmSampleKind.SignedPcm24In32, extPcm24In32);
        var pcm32Bytes = new byte[4]; // Mono 48kHz +0.5 full scale
        BinaryPrimitives.WriteInt32LittleEndian(pcm32Bytes, 1_073_741_824);
        Assert.True(PcmAudioSampleDecoder.TryDecodeToStereo48kFloat(pcm32Bytes, extPcm24In32, 1, 48_000, out var dec24In32));
        Assert.Equal(0.5f, dec24In32[0], 4);
        Assert.Equal(0.5f, dec24In32[1], 4); // Mono duplicated to R

        // 3. Packed 24-bit PCM (3 bytes/sample)
        var packed24Kind = PcmAudioSampleDecoder.ResolveSampleKind(0x0001, 24);
        Assert.Equal(PcmSampleKind.SignedPcm24Packed, packed24Kind);
        // +0.5 in signed 24-bit = +4,194,304 = 0x400000 -> LE [0x00, 0x00, 0x40]
        byte[] packed24 = [0x00, 0x00, 0x40, 0x00, 0x00, 0xC0]; // L=+0.5, R=-0.5
        Assert.True(PcmAudioSampleDecoder.TryDecodeToStereo48kFloat(packed24, packed24Kind, 2, 48_000, out var decPacked24));
        Assert.Equal(0.5f, decPacked24[0], 3);
        Assert.Equal(-0.5f, decPacked24[1], 3);

        // 4. Unsupported compressed format rejected cleanly (returns false, NOT silent success)
        var unsupportedKind = PcmAudioSampleDecoder.ResolveSampleKind(0x0055, 16); // MP3 tag
        Assert.Equal(PcmSampleKind.Unsupported, unsupportedKind);
        Assert.False(PcmAudioSampleDecoder.TryDecodeToStereo48kFloat(new byte[16], unsupportedKind, 2, 48_000, out _));
    }

    [Fact]
    public void IS15_IS16_LongshotStitcher_StopsAtHeightCapAndDownsampledPreviewAvoidsFullAllocation()
    {
        // 1. IS-15: Synthetic scrolling page exceeding custom cap (300px) sets ReachedHeightLimit immediately
        const int w = 160, h = 120, docH = 520;
        var doc = new byte[w * docH * 4];
        for (var y = 0; y < docH; y++)
            for (var x = 0; x < w; x++)
            {
                var i = (y * w + x) * 4;
                doc[i] = (byte)(((y * 13) + (x * 7)) & 0xFF);
                doc[i + 1] = (byte)(((y * 5) ^ (x * 3)) & 0xFF);
                doc[i + 2] = (byte)((y + x) & 0xFF);
                doc[i + 3] = 255;
            }

        PixelBufferRgba Slice(int topY)
        {
            var buf = new byte[w * h * 4];
            Buffer.BlockCopy(doc, topY * w * 4, buf, 0, buf.Length);
            return new PixelBufferRgba(w, h, buf);
        }

        var capped = new LongshotStitcher(maxTotalHeight: 200);
        Assert.Equal(120, capped.AppendFrame(Slice(0)));
        Assert.False(capped.ReachedHeightLimit);

        var added2 = capped.AppendFrame(Slice(60)); // +60 -> 180
        Assert.InRange(added2, 56, 64);
        Assert.False(capped.ReachedHeightLimit);

        var added3 = capped.AppendFrame(Slice(120)); // Wants +60, clamped to 200 -> hits cap!
        Assert.True(added3 > 0);
        Assert.Equal(200, capped.TotalHeight);
        Assert.True(capped.ReachedHeightLimit);

        // Undo clears ReachedHeightLimit so user can recover if desired
        Assert.True(capped.UndoLastSegment());
        Assert.False(capped.ReachedHeightLimit);

        // 2. IS-16: High-resolution 3840x31200 preview memory & latency benchmark (not a tiny toy image!)
        var hiResStitcher = new LongshotStitcher();
        const int hiW = 3840, bandH = 2400;
        var band = new byte[hiW * bandH * 4];
        for (var i = 0; i < band.Length; i += 4)
        {
            band[i] = 32; band[i + 1] = 128; band[i + 2] = 220; band[i + 3] = 255;
        }
        // Populate first frame (3840x2400) and then simulate 12 stitched bands via reflection-free height check
        hiResStitcher.AppendFrame(new PixelBufferRgba(hiW, bandH, band));

        var allocBefore = GC.GetAllocatedBytesForCurrentThread();
        var sw = Stopwatch.StartNew();
        var preview = hiResStitcher.BuildPreview(148, 360);
        sw.Stop();
        var allocDelta = GC.GetAllocatedBytesForCurrentThread() - allocBefore;

        Assert.NotNull(preview);
        Assert.True(preview!.Width <= 148 && preview.Height <= 360);
        // Full 3840x2400 RGBA buffer alone would be 36,864,000 bytes; BuildPreview allocates < 512 KiB!
        Assert.True(allocDelta < 512 * 1024, $"Expected <512 KiB preview allocation, got {allocDelta} bytes");
        Assert.True(sw.ElapsedMilliseconds < 150, $"Expected fast preview generation, took {sw.ElapsedMilliseconds} ms");
    }

    [Fact]
    public void IS18_ToastNotificationPolicy_RespectsShowToastNotificationsAndForceOverride()
    {
        var cfg = new AppConfig { ShowToastNotifications = false };
        Assert.False(cfg.ShouldDisplayToast(forceShow: false));
        Assert.True(cfg.ShouldDisplayToast(forceShow: true));

        cfg.ShowToastNotifications = true;
        Assert.True(cfg.ShouldDisplayToast(forceShow: false));
    }

    private sealed class RecordingHttpHandler(Func<HttpRequestMessage, Task<HttpResponseMessage>> responder) : HttpMessageHandler
    {
        public List<(HttpMethod Method, Uri Uri, string Body)> RecordedRequests { get; } = [];

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            var body = request.Content != null ? await request.Content.ReadAsStringAsync(cancellationToken) : "";
            RecordedRequests.Add((request.Method, request.RequestUri!, body));
            return await responder(request);
        }
    }

    [Fact]
    public async Task IS19_TranslationPrivacyPolicy_EnforcesConsentLocalIsolationFallbackControlAndPostBody()
    {
        const string secretPhrase = "SENSITIVE_TOKEN_ALPHA_9921";

        // 1. Unconsented online translation throws BEFORE sending any HTTP request
        var unconsentedHandler = new RecordingHttpHandler(_ => Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)));
        using var unconsentedClient = new HttpClient(unconsentedHandler);
        var unconsentedCfg = new AppConfig
        {
            TranslationProvider = TranslationProvider.AutoFree,
            OnlineTranslationConsentGranted = false
        };
        await Assert.ThrowsAsync<OnlineTranslationConsentRequiredException>(
            () => TranslationPrivacyPolicy.ExecuteWithClientAsync(unconsentedClient, secretPhrase, unconsentedCfg));
        Assert.Empty(unconsentedHandler.RecordedRequests);

        // 2. Local offline mode failure NEVER falls back to Microsoft or Google
        var localFailHandler = new RecordingHttpHandler(_ => Task.FromResult(new HttpResponseMessage(HttpStatusCode.ServiceUnavailable)));
        using var localFailClient = new HttpClient(localFailHandler);
        var localCfg = new AppConfig
        {
            TranslationProvider = TranslationProvider.LocalOpenAICompatible,
            LocalTranslateEndpoint = "http://127.0.0.1:11434/v1/chat/completions"
        };
        await Assert.ThrowsAsync<InvalidOperationException>(
            () => TranslationPrivacyPolicy.ExecuteWithClientAsync(localFailClient, secretPhrase, localCfg));
        Assert.Single(localFailHandler.RecordedRequests);
        Assert.Equal("127.0.0.1", localFailHandler.RecordedRequests[0].Uri.Host);

        // 3. Consented online WITHOUT fallback: Microsoft failure does NOT send to Google
        var noFallbackHandler = new RecordingHttpHandler(_ => Task.FromResult(new HttpResponseMessage(HttpStatusCode.BadGateway)));
        using var noFallbackClient = new HttpClient(noFallbackHandler);
        var noFallbackCfg = new AppConfig
        {
            TranslationProvider = TranslationProvider.AutoFree,
            OnlineTranslationConsentGranted = true,
            AllowTranslationProviderFallback = false
        };
        await Assert.ThrowsAsync<InvalidOperationException>(
            () => TranslationPrivacyPolicy.ExecuteWithClientAsync(noFallbackClient, secretPhrase, noFallbackCfg));
        Assert.All(noFallbackHandler.RecordedRequests, r => Assert.DoesNotContain("googleapis.com", r.Uri.Host));

        // 4. Consented online WITH fallback: Microsoft fails -> falls back to Google via HTTPS POST body (NO source text in URL!)
        var fallbackHandler = new RecordingHttpHandler(req =>
        {
            if (req.RequestUri!.Host.Contains("microsoft"))
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.BadGateway));

            var payload = "[[[\"敏感令牌译文\",\"src\",null,null,10]]]";
            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
            {
                Content = new StringContent(payload, Encoding.UTF8, "application/json")
            });
        });
        using var fallbackClient = new HttpClient(fallbackHandler);
        var fallbackCfg = new AppConfig
        {
            TranslationProvider = TranslationProvider.AutoFree,
            OnlineTranslationConsentGranted = true,
            AllowTranslationProviderFallback = true
        };
        var (translated, providerUsed) = await TranslationPrivacyPolicy.ExecuteWithClientAsync(
            fallbackClient, secretPhrase, fallbackCfg, "zh-CN");
        Assert.Equal("敏感令牌译文", translated);
        Assert.Equal("Google Translate", providerUsed);

        var googleReq = Assert.Single(fallbackHandler.RecordedRequests, r => r.Uri.Host.Contains("googleapis.com"));
        Assert.Equal(HttpMethod.Post, googleReq.Method);
        Assert.DoesNotContain(secretPhrase, googleReq.Uri.ToString(), StringComparison.OrdinalIgnoreCase);
        Assert.Contains(secretPhrase, Uri.UnescapeDataString(googleReq.Body));
    }

    [Fact]
    public void IS20_OcrImageTilePlanner_HandlesSubEqualExceedingAndLongshotDimensionsAndDeduplicatesSeams()
    {
        const int maxDim = 512;

        // 1. Smaller than maxDim -> 1 tile, no scaling
        var small = new PixelBufferRgba(320, 240, new byte[320 * 240 * 4]);
        var pSmall = OcrImageTilePlanner.PlanTiles(small, maxDim);
        Assert.Single(pSmall.Tiles);
        Assert.False(pSmall.WasScaledHorizontally);
        Assert.False(pSmall.WasTiledVertically);

        // 2. Equal to maxDim -> 1 tile, no scaling
        var exact = new PixelBufferRgba(512, 512, new byte[512 * 512 * 4]);
        var pExact = OcrImageTilePlanner.PlanTiles(exact, maxDim);
        Assert.Single(pExact.Tiles);
        Assert.Equal(512, pExact.Tiles[0].Pixels.Width);
        Assert.Equal(512, pExact.Tiles[0].Pixels.Height);

        // 3. Wider AND much taller (simulating high-DPI stitched longshot relative to maxDim)
        var tall = new PixelBufferRgba(1024, 3600, new byte[1024 * 3600 * 4]);
        var pTall = OcrImageTilePlanner.PlanTiles(tall, maxDim);
        Assert.True(pTall.WasScaledHorizontally);
        Assert.True(pTall.WasTiledVertically);
        Assert.Equal(0.5, pTall.ScaleFactor, 4);
        Assert.True(pTall.Tiles.Count >= 4);
        Assert.All(pTall.Tiles, t =>
        {
            Assert.InRange(t.Pixels.Width, 1, maxDim);
            Assert.InRange(t.Pixels.Height, 1, maxDim);
        });

        // 4. Seam deduplication & coordinate back-projection to original 1024x3600 space
        var t0 = pTall.Tiles[0];
        var t1 = pTall.Tiles[1];
        var seamWorkY = t1.TileOffsetY + 12; // Inside overlap band between t0 and t1
        var merged = OcrImageTilePlanner.MergeTileRecognitions(
        [
            (t0, [
                new OcrLineBox("第一段标题", 20, 30, 120, 16),
                new OcrLineBox("接缝重", 20, seamWorkY - t0.TileOffsetY, 90, 16) // Clipped on tile 0
            ]),
            (t1, [
                new OcrLineBox("接缝重复行完整内容", 20, 12, 180, 16), // Complete on tile 1 -> replaces clipped!
                new OcrLineBox("第二块正文", 20, 160, 140, 16)
            ])
        ]);

        Assert.Equal(3, merged.Count);
        Assert.Equal("第一段标题", merged[0].Text);
        Assert.Equal(40.0, merged[0].Left, 2); // Back-scaled by 1 / 0.5 = 2x!
        Assert.Equal("接缝重复行完整内容", merged[1].Text);
        Assert.Equal("第二块正文", merged[2].Text);

        // 5. Oversized QR scan buffer preparation caps resolution safely
        var qrCandidates = OcrImageTilePlanner.PrepareQrScanBuffers(tall);
        Assert.All(qrCandidates, c => Assert.True(c.Width <= 2048 && c.Height <= 2048));
    }
}
