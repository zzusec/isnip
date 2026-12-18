using iSnip.Core.Imaging;
using iSnip.Core.Models;
using iSnip.Core.Ocr;
using iSnip.Core.Recording;
using iSnip.Core.Updates;
using Xunit;

namespace iSnip.Core.Tests;

public sealed class CoreEngineTests
{
    [Fact]
    public void AnnotationDocument_UndoRedoAndCounter_Works()
    {
        var doc = new AnnotationDocument();
        Assert.Equal(1, doc.NextNumberValue);

        var num1 = new AnnotationItem { Tool = AnnotationTool.Number, Start = new ASPoint(50, 50), NumberValue = doc.NextNumberValue };
        doc.AddItem(num1);
        Assert.Equal(2, doc.NextNumberValue);

        var rect = new AnnotationItem { Tool = AnnotationTool.Rect, Start = new ASPoint(10, 10), End = new ASPoint(110, 80) };
        doc.AddItem(rect);
        Assert.Equal(2, doc.Items.Count);
        Assert.NotNull(doc.HitTestTopmost(new ASPoint(10, 40)));

        Assert.True(doc.Undo());
        Assert.Single(doc.Items);
        Assert.True(doc.Redo());
        Assert.Equal(2, doc.Items.Count);

        doc.SelectedId = rect.Id;
        Assert.True(doc.DeleteSelected());
        Assert.Single(doc.Items);
    }

    [Fact]
    public void BoxBlurEngine_PreservesTransparencyWithoutDarkFringe()
    {
        const int w = 32, h = 32;
        var rgba = new byte[w * h * 4];
        for (var y = 0; y < h; y++)
            for (var x = 0; x < w; x++)
            {
                var i = (y * w + x) * 4;
                if (x >= 16)
                {
                    rgba[i] = 255; rgba[i + 1] = 255; rgba[i + 2] = 255; rgba[i + 3] = 255;
                }
            }

        var blurred = BoxBlurEngine.Blur(new PixelBufferRgba(w, h, rgba), radius: 3);
        var edgePixel = blurred.GetPixel(15, 16);
        Assert.True(edgePixel.A > 0 && edgePixel.A < 255);
        Assert.True(edgePixel.R >= 240 && edgePixel.G >= 240 && edgePixel.B >= 240);
    }

    [Fact]
    public void LongshotStitcher_StitchesScrolledFramesWithFixedHeaderAndDetectsBottom()
    {
        const int w = 160, h = 120, totalDocH = 260, headerH = 20;
        var doc = new byte[w * totalDocH * 4];
        for (var y = 0; y < totalDocH; y++)
        {
            for (var x = 0; x < w; x++)
            {
                var i = (y * w + x) * 4;
                var stripe = ((y / 7) * 53 + (x / 11) * 29) & 0xFF;
                var accent = ((y % 13 == 0 || y % 17 == 0) && x > 20 && x < w - 20) ? 180 : 0;
                doc[i] = (byte)((stripe + accent) & 0xFF);
                doc[i + 1] = (byte)(((y * 3) + (x / 5)) & 0xFF);
                doc[i + 2] = (byte)(((y * 7) ^ x) & 0xFF);
                doc[i + 3] = 255;
            }
        }

        PixelBufferRgba RenderViewport(int scrollY)
        {
            var buf = new byte[w * h * 4];
            for (var y = 0; y < h; y++)
            {
                var srcY = y < headerH ? 0 : Math.Min(totalDocH - 1, headerH + scrollY + (y - headerH));
                Buffer.BlockCopy(doc, srcY * w * 4, buf, y * w * 4, w * 4);
            }
            return new PixelBufferRgba(w, h, buf);
        }

        var stitcher = new LongshotStitcher();
        Assert.Equal(h, stitcher.AppendFrame(RenderViewport(0)));
        var added1 = stitcher.AppendFrame(RenderViewport(50));
        Assert.InRange(added1, 46, 54);
        var added2 = stitcher.AppendFrame(RenderViewport(100));
        Assert.InRange(added2, 46, 54);

        // Static frames trigger auto-stop bottom detection
        for (var k = 0; k < 3; k++)
            Assert.Equal(0, stitcher.AppendFrame(RenderViewport(100)));
        Assert.True(stitcher.ReachedBottom);

        // Undo segment
        var beforeUndo = stitcher.TotalHeight;
        Assert.True(stitcher.UndoLastSegment());
        Assert.True(stitcher.TotalHeight < beforeUndo);

        var finalImg = stitcher.BuildResult();
        Assert.NotNull(finalImg);
        Assert.Equal(w, finalImg!.Width);
    }

    [Fact]
    public void StereoAudioRingMixer_MixesAndSoftLimitsWithoutClipping()
    {
        var mixer = new StereoAudioRingMixer();
        var sys = new float[] { 0.9f, -0.9f, 0.8f, -0.8f };
        mixer.PushInterleavedStereo(sys);
        Assert.Equal(2, mixer.BufferedFrameCount);

        var mic = new float[] { 0.9f, -0.9f, 0.2f, -0.2f };
        mixer.MixIntoMicrophone(mic);
        Assert.All(mic, sample => Assert.InRange(sample, -1.0f, 1.0f));
        Assert.True(mic[0] > 0.85f && mic[0] <= 1.0f);
    }

    [Fact]
    public void AnimatedGifEncoder_ProducesValidGif89a()
    {
        var rgba = new byte[32 * 32 * 4];
        for (var i = 0; i < rgba.Length; i += 4)
        {
            rgba[i] = 40; rgba[i + 1] = 140; rgba[i + 2] = 240; rgba[i + 3] = 255;
        }
        using var ms = new MemoryStream();
        using (var enc = new AnimatedGifEncoder(ms, 32, 32))
        {
            enc.AddFrame(new PixelBufferRgba(32, 32, rgba), 100);
            enc.AddFrame(new PixelBufferRgba(32, 32, rgba), 100);
        }
        var bytes = ms.ToArray();
        Assert.True(bytes.Length > 800);
        Assert.Equal("GIF89a", System.Text.Encoding.ASCII.GetString(bytes, 0, 6));
        Assert.Equal(0x3B, bytes[^1]);
    }

    [Fact]
    public void OcrTextFormatter_MergesSoftBreaksAndExtractsUrl()
    {
        var lines = new List<OcrLineBox>
        {
            new("这是第一行没有句号", 10, 10, 200, 20),
            new("紧接着第二行。", 10, 34, 150, 20),
            new("这是新段落", 10, 80, 120, 20)
        };
        var text = OcrTextFormatter.FormatLines(lines, mergeParagraphLines: true);
        Assert.Contains("这是第一行没有句号紧接着第二行。", text);
        Assert.Contains(Environment.NewLine + "这是新段落", text);
        Assert.True(OcrTextFormatter.TryExtractOpenableUrl("访问 https://github.com/zzusec/isnip 查看", out var url));
        Assert.Equal("https://github.com/zzusec/isnip", url);
    }

    [Fact]
    public void OtaUpdateChecker_ComparesVersionsAndParsesWindowsAsset()
    {
        Assert.True(OtaUpdateChecker.IsNewerVersion("v0.4.0", "0.3.22"));
        Assert.False(OtaUpdateChecker.IsNewerVersion("0.3.22", "0.3.22"));

        const string json = """
        {
          "tag_name": "v0.3.23",
          "body": "Windows release",
          "html_url": "https://github.com/zzusec/isnip/releases/tag/v0.3.23",
          "assets": [
            {
              "name": "isnip-windows-x64-v0.3.23.zip",
              "browser_download_url": "https://github.com/zzusec/isnip/releases/download/v0.3.23/isnip-windows-x64-v0.3.23.zip"
            },
            {
              "name": "isnip-windows-x64-v0.3.23.zip.sha256",
              "browser_download_url": "https://github.com/zzusec/isnip/releases/download/v0.3.23/isnip-windows-x64-v0.3.23.zip.sha256"
            }
          ]
        }
        """;
        var info = OtaUpdateChecker.ParseGitHubReleaseJson(json, "x64");
        Assert.NotNull(info);
        Assert.Equal("0.3.23", info!.Version);
        Assert.EndsWith(".zip", info.DownloadUrl);
        Assert.EndsWith(".sha256", info.Sha256Url);
    }

    [Fact]
    public void AppConfig_RoundTripsJson()
    {
        var tmp = Path.Combine(Path.GetTempPath(), $"isnip-cfg-{Guid.NewGuid():N}.json");
        try
        {
            var cfg = new AppConfig
            {
                Language = iSnip.Core.L10n.AppLanguage.En,
                PngCompressionPreset = PngCompressionQualityPreset.HighCompression,
                RecordingFps = 60
            };
            cfg.Save(tmp);
            var loaded = AppConfig.Load(tmp);
            Assert.Equal(iSnip.Core.L10n.AppLanguage.En, loaded.Language);
            Assert.Equal(PngCompressionQualityPreset.HighCompression, loaded.PngCompressionPreset);
            Assert.Equal(60, loaded.RecordingFps);
        }
        finally
        {
            if (File.Exists(tmp)) File.Delete(tmp);
        }
    }
}
