import AppKit
import AVFoundation
import Carbon
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import ImageIO
import SwiftUI
import Translation
import AirSnipCore

public enum SmokeTestRunner {
    @MainActor
    static func runCaptureStabilityChecks() -> Bool {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        guard let screen = NSScreen.main,
              let context = CGContext(data: nil, width: 240, height: 60, bitsPerComponent: 8,
                                      bytesPerRow: 960, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        for i in 0..<10_000 {
            autoreleasepool {
                (String(format: "#%06X", i) as NSString).draw(
                    at: .zero, withAttributes: [.font: OverlayCanvasView.magnifierFont, .foregroundColor: NSColor.white]
                )
                ("C" as NSString).draw(
                    at: NSPoint(x: 120, y: 0),
                    withAttributes: [.font: OverlayCanvasView.magnifierKeycapFont, .foregroundColor: NSColor.white]
                )
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        print("[stability] PASS: 放大镜字体重复绘制 20,000 次")

        func waitUntil(_ ready: () -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(4)
            while !ready() && Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.01))
            }
            return ready()
        }
        let width = 64, height = 60
        func frame(_ offset: Int) -> PixelBufferRGBA {
            var bytes = [UInt8](repeating: 255, count: width * height * 4)
            for y in 0..<height {
                for x in 0..<width {
                    let index = (y * width + x) * 4
                    bytes[index] = UInt8(((y + offset) * 3) & 255)
                    bytes[index + 1] = UInt8((x * 7 + y + offset) & 255)
                    bytes[index + 2] = UInt8(((y + offset) * 13) & 255)
                }
            }
            return PixelBufferRGBA(width: width, height: height, rgba: bytes)
        }
        let initial = frame(0), shifted = frame(12)
        let viewport = ASRect(x: 100, y: 100, width: 200, height: 150)
        let session = LongshotSessionController(screen: screen, viewportTopDown: viewport,
                                               initialCrop: initial, config: AirSnipConfig())
        session.handleAutoScrollFrame(nil, wasSettleRetry: false)
        session.handleAutoScrollFrame(nil, wasSettleRetry: true)
        guard session.pendingSettleRecapture else {
            fputs("FAIL: Failed frame allows another scroll before overlap is restored\n", stderr)
            return false
        }
        session.handleAutoScrollFrame(shifted, wasSettleRetry: true)
        guard session.pixelHeight == 72, !session.pendingSettleRecapture else { return false }
        for i in 0..<6 {
            session.handleAutoScrollFrame(shifted, wasSettleRetry: i % 2 == 1)
        }
        guard !session.reachedBottom else {
            fputs("FAIL: Brief unchanged frames were mistaken for the page bottom\n", stderr)
            return false
        }
        session.cancel()

        // Hold a live capture across Save/Cancel, then return it after cleanup.
        // The fake capture never accesses the screen or emits synthetic input.
        for action in ["save", "timeout", "cancel"] {
            var pendingFrames: [CheckedContinuation<PixelBufferRGBA?, Never>] = []
            var requestCount = 0, outputCount = 0, cancelCount = 0
            var exportedHeight = 0
            let existingWindows = Set(app.windows.map(\.windowNumber))
            let live = LongshotSessionController(
                screen: screen, viewportTopDown: viewport, initialCrop: initial, config: AirSnipConfig(),
                captureFrame: { _ in
                    requestCount += 1
                    return await withCheckedContinuation { pendingFrames.append($0) }
                }
            )
            defer {
                live.stopAndCleanup()
                for continuation in pendingFrames { continuation.resume(returning: nil) }
            }
            live.onFinishSave = { image, _, _ in
                outputCount += 1
                exportedHeight = image.height
            }
            live.onCancel = { cancelCount += 1 }
            live.start()
            guard waitUntil({ requestCount == 1 }) else { return false }
            let sessionWindows = app.windows.filter { !existingWindows.contains($0.windowNumber) && $0.isVisible }
            guard !sessionWindows.isEmpty else { return false }
            if action == "cancel" {
                live.cancel()
            } else {
                live.finishAndSave()
                live.finishAndSave() // Duplicate clicks must export exactly once.
            }
            guard live.isStopped, sessionWindows.allSatisfy({ !$0.isVisible && $0.ignoresMouseEvents }) else {
                fputs("FAIL: Finishing longshot left an input-capturing window behind\n", stderr)
                return false
            }
            pendingFrames.removeFirst().resume(returning: shifted)
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            guard live.pixelHeight == height else {
                fputs("FAIL: A cancelled live capture mutated the finished canvas\n", stderr)
                return false
            }
            if action != "cancel" {
                guard waitUntil({ requestCount == 2 }) else { return false }
                if action == "save" {
                    pendingFrames.removeFirst().resume(returning: shifted)
                    guard waitUntil({ outputCount == 1 }), exportedHeight == 72 else { return false }
                } else {
                    guard waitUntil({ outputCount == 1 }), exportedHeight == height else {
                        fputs("FAIL: An unresponsive final capture blocked Save\n", stderr)
                        return false
                    }
                    pendingFrames.removeFirst().resume(returning: shifted)
                }
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            live.toggleAutoScroll()
            guard !live.isAutoScrolling, requestCount == (action == "cancel" ? 1 : 2),
                  outputCount == (action == "cancel" ? 0 : 1),
                  cancelCount == (action == "cancel" ? 1 : 0) else { return false }
        }
        print("[stability] PASS: 慢加载重试、触底延迟确认、保存/取消清理、迟到抓帧与保存超时")
        return true
    }

    @MainActor
    public static func runWindowCaptureChecks() -> Bool {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        guard CGPreflightScreenCaptureAccess(), let screen = NSScreen.main else {
            fputs("FAIL: Window capture self-test requires screen recording permission\n", stderr)
            return false
        }
        let sourceWindow = NSWindow(
            contentRect: NSRect(x: screen.visibleFrame.minX + 100, y: screen.visibleFrame.minY + 100, width: 260, height: 180),
            styleMask: [.titled, .closable], backing: .buffered, defer: false
        )
        sourceWindow.isReleasedWhenClosed = false
        sourceWindow.title = "iSnip window capture test"
        sourceWindow.backgroundColor = .systemBlue
        sourceWindow.orderFrontRegardless()
        defer { sourceWindow.close() }
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))

        let canvasWindow = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 480), styleMask: [.borderless], backing: .buffered, defer: false)
        canvasWindow.isReleasedWhenClosed = false
        defer { canvasWindow.close() }
        let background = PixelBufferRGBA(width: 640, height: 480, rgba: [UInt8](repeating: 255, count: 640 * 480 * 4))
        guard let backgroundImage = background.makeCGImage() else { return false }
        let candidateRect = ASRect(x: 80, y: 80, width: sourceWindow.frame.width, height: sourceWindow.frame.height)

        func capture(mode: CaptureSessionCoordinator.SessionMode, windowID: UInt32, shadow: Bool = false,
                     option: Bool = false, drag: Bool = false, snapEnabled: Bool = true) -> (image: CGImage?, completed: Bool) {
            var config = AirSnipConfig()
            config.windowCaptureShadow = shadow
            config.windowSnap = snapEnabled
            let coordinator = CaptureSessionCoordinator(config: config, mode: mode)
            coordinator.persistConfigChanges = false
            var output: CGImage?
            coordinator.onCompleteCopy = { image, _ in output = image }
            coordinator.onStartOCR = { image, _ in output = image }
            coordinator.onStartLongshot = { _, _, buffer, _ in output = buffer.makeCGImage() }
            let snapshot = CapturedScreenSnapshot(
                screen: screen, frameInGlobalAppKit: canvasWindow.frame,
                frameTopDown: ASRect(x: 0, y: 0, width: 640, height: 480),
                cgImage: backgroundImage, rawBuffer: background, backingScale: 1,
                windowsLocalTopDown: [WindowSnapCandidate(windowID: windowID, rect: candidateRect, isMaximizedLike: false)]
            )
            let canvas = OverlayCanvasView(frame: NSRect(x: 0, y: 0, width: 640, height: 480), snapshot: snapshot, coordinator: coordinator, lockedInitialSelection: nil)
            canvasWindow.contentView = canvas
            let startPoint = NSPoint(x: candidateRect.midX, y: candidateRect.midY)
            func mouseEvent(_ type: NSEvent.EventType, point: NSPoint) -> NSEvent {
                NSEvent.mouseEvent(with: type, location: canvas.convert(point, to: nil), modifierFlags: option ? [.option] : [], timestamp: 0,
                                   windowNumber: canvasWindow.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            }
            canvas.mouseDown(with: mouseEvent(.leftMouseDown, point: startPoint))
            let endPoint = drag ? NSPoint(x: startPoint.x + 60, y: startPoint.y + 40) : startPoint
            if drag { canvas.mouseDragged(with: mouseEvent(.leftMouseDragged, point: endPoint)) }
            canvas.mouseUp(with: mouseEvent(.leftMouseUp, point: endPoint))
            let deadline = Date().addingTimeInterval(15)
            while canvas.isCapturingIsolatedWindow && Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            }
            canvas.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                                 windowNumber: canvasWindow.windowNumber, context: nil, characters: "\r",
                                                 charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!)
            return (output, !canvas.isCapturingIsolatedWindow)
        }
        func hasTransparentCorners(_ image: CGImage) -> Bool {
            guard let buffer = PixelBufferRGBA(cgImage: image) else { return false }
            return [(0, 0), (image.width - 1, 0), (0, image.height - 1), (image.width - 1, image.height - 1)].allSatisfy {
                buffer.pixel(x: $0.0, y: $0.1).a == 0
            } && buffer.pixel(x: image.width / 2, y: image.height / 2).a == 255
        }
        let windowID = UInt32(sourceWindow.windowNumber)
        for mode: CaptureSessionCoordinator.SessionMode in [.normalCapture, .directWindowCapture] {
            let result = capture(mode: mode, windowID: windowID)
            guard result.completed, let image = result.image, hasTransparentCorners(image),
                  image.width == Int((sourceWindow.frame.width * screen.backingScaleFactor).rounded()),
                  image.height == Int((sourceWindow.frame.height * screen.backingScaleFactor).rounded()),
                  let png = try? ImageEncoder.encode(image, format: .png, smartPngCompression: true),
                  let source = CGImageSourceCreateWithData(png as CFData, nil),
                  let decoded = CGImageSourceCreateImageAtIndex(source, 0, nil), hasTransparentCorners(decoded) else {
                fputs("FAIL: Window click or compressed PNG lost native transparent corners\n", stderr)
                return false
            }
            for option in [false, true] {
                let legacy = capture(mode: mode, windowID: windowID, shadow: true, option: option)
                guard let legacyImage = legacy.image, hasTransparentCorners(legacyImage),
                      legacyImage.width == image.width, legacyImage.height == image.height else {
                    fputs("FAIL: Legacy shadow setting or Option expanded the window capture\n", stderr)
                    return false
                }
            }
            let failed = capture(mode: mode, windowID: 0)
            guard failed.completed, failed.image == nil else {
                fputs("FAIL: Failed window capture silently exported the desktop crop\n", stderr)
                return false
            }
            let dragged = capture(mode: mode, windowID: 0, drag: true)
            guard let region = dragged.image, region.width == 60, region.height == 40,
                  PixelBufferRGBA(cgImage: region)?.pixel(x: 0, y: 0).a == 255 else {
                fputs("FAIL: Manual region capture changed\n", stderr)
                return false
            }
        }
        for mode: CaptureSessionCoordinator.SessionMode in [.directOCRCapture, .directLongshotCapture] {
            guard let image = capture(mode: mode, windowID: 0).image,
                  image.width == Int(candidateRect.width), PixelBufferRGBA(cgImage: image)?.pixel(x: 0, y: 0).a == 255 else {
                fputs("FAIL: Direct OCR or longshot no longer uses its original screen region\n", stderr)
                return false
            }
        }
        guard capture(mode: .normalCapture, windowID: windowID, snapEnabled: false).image == nil else {
            fputs("FAIL: Disabled window snap still captured a window\n", stderr)
            return false
        }
        print("[window-capture] PASS: 窗体精确尺寸、透明圆角、PNG 压缩、旧配置兼容、失败不回退及手动框选/OCR/长截图边界")
        return true
    }

    @MainActor
    public static func runTranslationChecks() -> Bool {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        guard #available(macOS 15.0, *) else {
            print("[translation] SKIP: 系统翻译需要 macOS 15+")
            return true
        }
        let mixedText = """
        M2、M5 均已安装并启动 OCR 修复版，旧版已保留；两机签名、SHA-256 和安装后 --smoke-test 均通过。
        GitHub 已同步至 main：提交 3c9244f (https://github.com/zzusec/isnip/commit/3c9244fc73b5dbf409ad56a315c4ee53c1c57640)，远端已核实，工作区干净；34 项测试通过。本次未发布新 Release。
        记录已写入：交付记录 (.config/records/isnip-delivery.md:1)，并更新了 M2 设备信息 (.config/projects/-Users-example-iSnip/records/m2-deployment-target.md:1) 和安装同步约定 (.config/projects/-Users-example-iSnip/records/install-and-push-workflow.md:1)。
        """
        for (input, expectedLanguage) in [
            (mixedText, "zh-Hans"),
            ("已完成https://example.com/download，安装验证通过，请重新启动应用。", "zh-Hans"),
            ("已安装到 C:\\Applications\\Example\\app.exe，请重新启动应用。", "zh-Hans"),
            ("Hello world", "en"),
            ("The installation is complete. See https://example.com/release for details.", "en"),
            ("", "auto"),
            ("https://example.com/project/release", "auto"),
            ("/Users/example/project/README.md", "auto"),
        ] {
            let request = TextTranslationRequest(text: input, sourceLanguage: "auto", targetLanguage: "en")
            guard request.sourceLanguage == expectedLanguage, request.text == input else {
                fputs("FAIL: Translation language detection: expected=\(expectedLanguage), actual=\(request.sourceLanguage)\n", stderr)
                return false
            }
        }
        let manualRequest = TextTranslationRequest(text: mixedText, sourceLanguage: "ja", targetLanguage: "en")
        guard manualRequest.sourceLanguage == "ja", manualRequest.text == mixedText else {
            fputs("FAIL: Translation must preserve explicit source language and original text\n", stderr)
            return false
        }
        guard !TextTranslationRequest.isSameTranslationLanguage("zh-Hant", "zh-Hans"),
              TextTranslationRequest.isSameTranslationLanguage("zh-Hans", "zh-Hans"),
              TextTranslationRequest(text: "繁體中文翻譯系統測試", sourceLanguage: "auto", targetLanguage: "zh-Hans").sourceLanguage == "zh-Hant" else {
            fputs("FAIL: Traditional vs Simplified Chinese language distinction failed\n", stderr)
            return false
        }
        print("[translation] PASS: 中英混排、网址、路径、空文本和手选源语言")
        let clipboardCount = NSPasteboard.general.changeCount
        let previousWindows = Set(app.windows.map(\.windowNumber))
        let manager = OCRBubbleManager()
        defer { manager.dismiss() }
        var config = AirSnipConfig()
        config.translation.targetLanguage = "en"
        manager.presentSelectedText("Hello world", anchorScreenPoint: nil, config: config)
        let deadline = Date().addingTimeInterval(20)
        while manager.isTranslating && Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        guard manager.translatedText == "Hello world", !manager.isTranslating,
              NSPasteboard.general.changeCount == clipboardCount else {
            fputs("FAIL: Same-language translation or clipboard preservation failed\n", stderr)
            return false
        }
        guard let panel = app.windows.first(where: { !previousWindows.contains($0.windowNumber) }),
              panel.frame.height < 420,
              !(panel.firstResponder is NSTextView) else {
            fputs("FAIL: Short selection should open compactly without focusing the source editor\n", stderr)
            return false
        }
        for screen in [
            NSRect(x: 0, y: 0, width: 1440, height: 900),
            NSRect(x: -1920, y: 180, width: 1920, height: 1080),
            NSRect(x: 1440, y: -900, width: 1280, height: 800),
        ] {
            for anchor in [
                NSPoint(x: screen.minX, y: screen.minY),
                NSPoint(x: screen.maxX, y: screen.maxY),
                NSPoint(x: screen.midX, y: screen.midY),
            ] {
                let frame = OCRBubbleManager.panelFrame(size: NSSize(width: 440, height: 560), near: anchor, visibleFrame: screen)
                guard screen.insetBy(dx: 12, dy: 12).contains(frame), !frame.contains(anchor) else {
                    fputs("FAIL: Translation panel obscures anchor or escapes visible screen\n", stderr)
                    return false
                }
            }
        }
        func findSplitView(in view: NSView) -> NSSplitView? {
            if let split = view as? NSSplitView {
                if !split.isVertical, split.arrangedSubviews.count == 2 { return split }
            }
            return view.subviews.lazy.compactMap { findSplitView(in: $0) }.first
        }
        panel.setContentSize(NSSize(width: 800, height: 650))
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        panel.contentView?.layoutSubtreeIfNeeded()
        guard let contentView = panel.contentView, let split = findSplitView(in: contentView),
              !split.isVertical, split.arrangedSubviews.count == 2 else {
            fputs("FAIL: Translation requires a native horizontal split view\n", stderr)
            return false
        }
        let panes = split.arrangedSubviews
        let sourceHeight = panes[0].frame.height
        split.setPosition(300, ofDividerAt: 0)
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        guard abs(panes[0].frame.height - 300) < 2,
              abs(panes[0].frame.height - sourceHeight) > 10 else {
            fputs("FAIL: Translation divider did not resize source pane\n", stderr)
            return false
        }
        manager.requestTranslation()
        let splitDeadline = Date().addingTimeInterval(10)
        while manager.isTranslating && Date() < splitDeadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        guard abs(panes[0].frame.height - 300) < 2 else {
            fputs("FAIL: Retranslating reset the divider position\n", stderr)
            return false
        }
        for position in [CGFloat(0), split.bounds.height] {
            split.setPosition(position, ofDividerAt: 0)
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
            guard panes[0].frame.height >= 88, panes[1].frame.height >= 96 else {
                fputs("FAIL: Translation split panes collapsed below minimum height\n", stderr)
                return false
            }
        }
        panel.setContentSize(NSSize(width: 400, height: 350))
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        guard panes[0].frame.height >= 88, panes[1].frame.height >= 96,
              panes[1].frame.maxY <= split.bounds.height + 1 else {
            fputs("FAIL: Translation split panes escaped the compact window\n", stderr)
            return false
        }
        print("[translation] PASS: 原文/译文分隔线可调整、重译保留位置、最小高度和紧凑窗口")
        let resizedFrame = panel.frame
        manager.text = "A new selection"
        guard manager.translatedText.isEmpty, manager.translationRequest == nil else {
            fputs("FAIL: Editing source text retained a stale translation\n", stderr)
            return false
        }
        RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        guard let translateKey = NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
            context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
            isARepeat: false, keyCode: 36
        ), panel.performKeyEquivalent(with: translateKey), manager.translationRequest != nil else {
            fputs("FAIL: Command-Return did not request translation\n", stderr)
            return false
        }
        let previousRequestID = manager.translationRequest?.id
        manager.translationTargetLanguage = "zh-Hans"
        guard let newRequestID = manager.translationRequest?.id, newRequestID != previousRequestID,
              panel.frame == resizedFrame else {
            fputs("FAIL: Retranslating must replace the request and preserve the resized window\n", stderr)
            return false
        }
        panel.cancelOperation(nil)
        guard manager.translationRequest == nil, !manager.isTranslating else {
            fputs("FAIL: Dismissing the panel retained an active translation\n", stderr)
            return false
        }
        print("[translation] PASS: 紧凑窗口、焦点、屏幕边界、重译保留尺寸、⌘Enter、原文编辑、目标切换、Esc 关闭和剪贴板保护")

        let fixture = NSImage(size: NSSize(width: 640, height: 140), flipped: false) { rect in
            NSColor.white.setFill()
            rect.fill()
            ("Hello world" as NSString).draw(at: NSPoint(x: 24, y: 50), withAttributes: [
                .font: NSFont.systemFont(ofSize: 36),
                .foregroundColor: NSColor.black,
            ])
            return true
        }
        guard let image = fixture.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return false }
        config.ocr.language = "en-US"
        manager.recognizeAndPresent(rawSelectionImage: image, anchorScreenPoint: nil, config: config, translateOnCompletion: true)
        let ocrDeadline = Date().addingTimeInterval(30)
        while (manager.isRecognizing || manager.isTranslating) && Date() < ocrDeadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        guard !manager.isRecognizing, !manager.isTranslating,
              manager.errorMessage == nil, manager.translationError == nil,
              manager.text.contains("Hello world"),
              manager.translatedText == manager.text.trimmingCharacters(in: .whitespacesAndNewlines),
              NSPasteboard.general.changeCount == clipboardCount else {
            fputs("FAIL: OCR translation: recognizing=\(manager.isRecognizing), translating=\(manager.isTranslating), text=\(manager.text.debugDescription), result=\(manager.translatedText.debugDescription), error=\(manager.errorMessage ?? manager.translationError ?? "none")\n", stderr)
            return false
        }
        print("[translation] PASS: 截图 OCR 后自动进入翻译流程（同语言）")
        manager.dismiss()

        var languageStatus: LanguageAvailability.Status?
        let availabilityTask = Task { @MainActor in
            languageStatus = await LanguageAvailability().status(from: Locale.Language(identifier: "en"), to: Locale.Language(identifier: "zh-Hans"))
        }
        let languageDeadline = Date().addingTimeInterval(15)
        while languageStatus == nil && Date() < languageDeadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.02))
        }
        availabilityTask.cancel()
        guard let languageStatus else {
            fputs("FAIL: Language availability check timed out\n", stderr)
            return false
        }
        // ponytail: 自检仅使用已安装语言包，下载由用户首次翻译时通过系统弹窗确认。
        if languageStatus == .installed {
            config.translation.targetLanguage = "zh-Hans"
            manager.presentSelectedText("Hello world", anchorScreenPoint: nil, config: config)
            // 极短原文可能触发系统语言选择弹窗；无人值守自检明确指定英语。
            manager.translationSourceLanguage = "en"
            let translationDeadline = Date().addingTimeInterval(30)
            while manager.isTranslating && Date() < translationDeadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            }
            guard !manager.isTranslating, manager.translationError == nil,
                  !manager.translatedText.isEmpty, manager.translatedText != manager.text else {
                fputs("FAIL: Apple Translation: \(manager.translationError ?? "no result")\n", stderr)
                return false
            }
            print("[translation] PASS: 系统英译中：\(manager.translatedText)")
            config.translation.targetLanguage = "en"
            manager.presentSelectedText(mixedText, anchorScreenPoint: nil, config: config)
            let mixedDeadline = Date().addingTimeInterval(60)
            while manager.isTranslating && Date() < mixedDeadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            }
            guard !manager.isTranslating, manager.translationError == nil,
                  manager.translationRequest?.sourceLanguage == "zh-Hans",
                  manager.text == mixedText, !manager.translatedText.isEmpty,
                  manager.translatedText != mixedText,
                  !manager.translatedText.contains("均已安装并启动"),
                  manager.translatedText.localizedCaseInsensitiveContains("installed"),
                  manager.translatedText.contains("https://github.com/zzusec/isnip/commit/3c9244fc73b5dbf409ad56a315c4ee53c1c57640"),
                  NSPasteboard.general.changeCount == clipboardCount else {
                fputs("FAIL: Mixed Chinese translation: \(manager.translationError ?? manager.translatedText)\n", stderr)
                return false
            }
            print("[translation] PASS: 含网址和文件路径的中文实际译为英文，原文和剪贴板保持不变")
        } else {
            config.translation.targetLanguage = "en"
            manager.presentSelectedText("Hello world", anchorScreenPoint: nil, config: config)
            let sameLanguageDeadline = Date().addingTimeInterval(10)
            while manager.isTranslating && Date() < sameLanguageDeadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            }
            print("[translation] SKIP: 英译中语言包未安装，首次翻译需按系统提示下载")
        }
        if let preview = ProcessInfo.processInfo.environment["ISNIP_TRANSLATION_PREVIEW_PNG"] {
            guard let view = panel.contentView else { return false }
            func capture(_ name: String, size: NSSize, appearance: NSAppearance.Name) -> Bool {
                panel.appearance = NSAppearance(named: appearance)
                panel.setContentSize(size)
                RunLoop.current.run(until: Date().addingTimeInterval(0.15))
                view.layoutSubtreeIfNeeded()
                guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return false }
                view.cacheDisplay(in: view.bounds, to: rep)
                guard let png = rep.representation(using: .png, properties: [:]) else { return false }
                let url = URL(fileURLWithPath: preview).deletingPathExtension()
                do { try png.write(to: URL(fileURLWithPath: url.path + name + ".png")) }
                catch { fputs("FAIL: Translation preview: \(error)\n", stderr); return false }
                return true
            }
            guard capture("", size: NSSize(width: 440, height: 370), appearance: .aqua),
                  capture("-compact-dark", size: NSSize(width: 400, height: 350), appearance: .darkAqua) else { return false }
            config.translation.targetLanguage = "en"
            let longText = Array(repeating: "Select text in any supported app, then press Option-D to translate it. You can edit the source and press Command-Return to translate again.", count: 12).joined(separator: "\n\n")
            manager.presentSelectedText(longText, anchorScreenPoint: nil, config: config)
            let longDeadline = Date().addingTimeInterval(10)
            while manager.isTranslating && Date() < longDeadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            }
            guard manager.translatedText == longText,
                  capture("-long", size: NSSize(width: 440, height: 560), appearance: .aqua),
                  capture("-long-compact-dark", size: NSSize(width: 400, height: 350), appearance: .darkAqua) else { return false }
            manager.text = "Edited source text. Press Command-Return to update the translation."
            guard capture("-edited", size: NSSize(width: 440, height: 370), appearance: .aqua) else { return false }
            manager.text = ""
            guard capture("-empty", size: NSSize(width: 400, height: 350), appearance: .darkAqua) else { return false }
            manager.recognizeAndPresent(rawSelectionImage: image, anchorScreenPoint: nil, config: config, translateOnCompletion: true)
            let previewDeadline = Date().addingTimeInterval(30)
            while (manager.isRecognizing || manager.isTranslating) && Date() < previewDeadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            }
            guard capture("-ocr", size: NSSize(width: 440, height: 420), appearance: .aqua) else { return false }
            // 固定的识别等待状态仅用于检查布局，不伪造翻译输出。
            manager.text = ""
            manager.isRecognizing = true
            guard capture("-recognizing", size: NSSize(width: 400, height: 350), appearance: .darkAqua) else { return false }
            manager.isRecognizing = false
            manager.errorMessage = "未识别到文字"
            guard capture("-ocr-error", size: NSSize(width: 440, height: 420), appearance: .aqua) else { return false }
        }
        print("[translation] PASS")
        return true
    }

    private static func makeSyntheticBGRAFrame(width: Int, height: Int, r: UInt8, g: UInt8, b: UInt8, a: UInt8 = 255) -> CVPixelBuffer? {
        var pb: CVPixelBuffer?
        let attrs: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true
        ]
        guard CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            attrs as CFDictionary,
            &pb
        ) == kCVReturnSuccess, let pb else {
            return nil
        }
        CVPixelBufferLockBaseAddress(pb, [])
        defer { CVPixelBufferUnlockBaseAddress(pb, []) }
        guard let base = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) else {
            return nil
        }
        let bpr = CVPixelBufferGetBytesPerRow(pb)
        for y in 0..<height {
            let row = base.advanced(by: y * bpr)
            for x in 0..<width {
                let o = x * 4
                let cornerTransparent = (a < 255) && ((x < 8 && y < 8) || (x >= width - 8 && y >= height - 8))
                let effA: UInt8 = cornerTransparent ? 0 : a
                row[o] = cornerTransparent ? 0 : b
                row[o + 1] = cornerTransparent ? 0 : g
                row[o + 2] = cornerTransparent ? 0 : r
                row[o + 3] = effA
            }
        }
        return pb
    }

    /// Isolated child-process probe verifying `OutputService.writeCompressedPngIfUnmodified`
    /// preserves the original file 100% byte-for-byte under `RLIMIT_FSIZE = 4096` partial-write faults.
    public nonisolated static func runIsolatedWriteFaultProbe(targetFilePath: String) -> Bool {
        let targetURL = URL(fileURLWithPath: targetFilePath)
        let original = Data((0..<16_384).map { UInt8(65 + ($0 % 23)) })
        let replacement = Data(repeating: 0x42, count: 8_192)
        do {
            try original.write(to: targetURL, options: .atomic)
            guard let expected = OutputService.fileFingerprint(at: targetURL) else {
                return false
            }

            signal(SIGXFSZ, SIG_IGN)
            var oldLimit = rlimit()
            guard getrlimit(RLIMIT_FSIZE, &oldLimit) == 0 else { return false }
            var limited = oldLimit
            limited.rlim_cur = 4096
            guard setrlimit(RLIMIT_FSIZE, &limited) == 0 else { return false }

            let writeOutcome = OutputService.writeCompressedPngIfUnmodified(
                replacement,
                to: targetURL,
                expected: expected
            )
            _ = setrlimit(RLIMIT_FSIZE, &oldLimit)

            let after = try Data(contentsOf: targetURL)
            let dirItems = (try? FileManager.default.contentsOfDirectory(
                at: targetURL.deletingLastPathComponent(),
                includingPropertiesForKeys: nil,
                options: []
            )) ?? []
            let leftoverStaging = dirItems.filter { $0.lastPathComponent.contains(".isnip-opt-") }
            return writeOutcome == nil && after == original && leftoverStaging.isEmpty
        } catch {
            return false
        }
    }

    static func countRedCenterFrames(in videoURL: URL) async throws -> (totalFrames: Int, redFrames: Int) {
        let asset = AVURLAsset(url: videoURL)
        let vTracks = try await asset.loadTracks(withMediaType: .video)
        guard let track = vTracks.first else {
            return (0, 0)
        }
        let reader = try AVAssetReader(asset: asset)
        let out = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        )
        guard reader.canAdd(out) else { return (0, 0) }
        reader.add(out)
        guard reader.startReading() else { return (0, 0) }

        var total = 0
        var redCount = 0
        while let sample = out.copyNextSampleBuffer(), let pb = CMSampleBufferGetImageBuffer(sample) {
            total += 1
            CVPixelBufferLockBaseAddress(pb, .readOnly)
            if let base = CVPixelBufferGetBaseAddress(pb)?.assumingMemoryBound(to: UInt8.self) {
                let w = CVPixelBufferGetWidth(pb)
                let h = CVPixelBufferGetHeight(pb)
                let bpr = CVPixelBufferGetBytesPerRow(pb)
                let center = (h / 2) * bpr + (w / 2) * 4
                let blue = base[center]
                let red = base[center + 2]
                if red > 180 && blue < 60 {
                    redCount += 1
                }
            }
            CVPixelBufferUnlockBaseAddress(pb, .readOnly)
        }
        return (total, redCount)
    }

    static func runAtomicOutputAndRecoveryChecks(in tempDir: URL) -> Bool {
        let fm = FileManager.default
        let subDir = tempDir.appendingPathComponent("atomic-recovery-checks", isDirectory: true)
        try? fm.createDirectory(at: subDir, withIntermediateDirectories: true)

        // 1. IS-02: Partial write failure via child process with RLIMIT_FSIZE=4096 MUST preserve original bytes
        if let execPath = Bundle.main.executablePath, fm.isExecutableFile(atPath: execPath) {
            let faultTarget = subDir.appendingPathComponent("write-fault-probe.bin")
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: execPath)
            proc.arguments = ["--write-fault-self-test", faultTarget.path]
            do {
                try proc.run()
                proc.waitUntilExit()
                guard proc.terminationStatus == 0 else {
                    fputs("FAIL: IS-02 RLIMIT_FSIZE partial-write probe corrupted or failed (\(proc.terminationStatus))\n", stderr)
                    return false
                }
            } catch {
                fputs("FAIL: IS-02 RLIMIT_FSIZE child probe failed to launch: \(error)\n", stderr)
                return false
            }
        }

        // 2. IS-02: User-modified or user-deleted target must NEVER be overwritten or resurrected
        let conflictTarget = subDir.appendingPathComponent("user-edited.png")
        let initialBytes = Data("INITIAL_RAW_PNG_CONTENT_1234567890".utf8)
        let userEditedBytes = Data("USER_EDITED_IMPORTANT_CONTENT_ABCDEF".utf8)
        let compressedCandidate = Data("SMALL_OPT".utf8)
        do {
            try initialBytes.write(to: conflictTarget, options: .atomic)
            guard let initialFP = OutputService.fileFingerprint(at: conflictTarget) else { return false }

            // User edits target before background task finishes
            try userEditedBytes.write(to: conflictTarget, options: .atomic)
            let conflictRes = OutputService.writeCompressedPngIfUnmodified(
                compressedCandidate,
                to: conflictTarget,
                expected: initialFP
            )
            guard conflictRes == nil, (try Data(contentsOf: conflictTarget)) == userEditedBytes else {
                fputs("FAIL: IS-02 writeCompressedPngIfUnmodified overwrote user-edited file\n", stderr)
                return false
            }

            // User deletes target before background task finishes -> must NOT resurrect
            try fm.removeItem(at: conflictTarget)
            let deletedRes = OutputService.writeCompressedPngIfUnmodified(
                compressedCandidate,
                to: conflictTarget,
                expected: initialFP
            )
            guard deletedRes == nil, !fm.fileExists(atPath: conflictTarget.path) else {
                fputs("FAIL: IS-02 writeCompressedPngIfUnmodified resurrected deleted file\n", stderr)
                return false
            }

            // Unmodified target -> atomic swap succeeds cleanly
            try initialBytes.write(to: conflictTarget, options: .atomic)
            guard let cleanFP = OutputService.fileFingerprint(at: conflictTarget),
                  let updatedFP = OutputService.writeCompressedPngIfUnmodified(
                      compressedCandidate,
                      to: conflictTarget,
                      expected: cleanFP
                  ),
                  updatedFP.size == UInt64(compressedCandidate.count),
                  (try Data(contentsOf: conflictTarget)) == compressedCandidate else {
                fputs("FAIL: IS-02 writeCompressedPngIfUnmodified failed valid atomic swap\n", stderr)
                return false
            }
        } catch {
            fputs("FAIL: IS-02 conflict verification threw: \(error)\n", stderr)
            return false
        }

        // 3. IS-03: Saving recording to read-only directory or failing stage copy MUST preserve source AND existing destination
        let sourceMP4 = subDir.appendingPathComponent("precious-source.mp4")
        let sourceData = Data("VALID_RECORDED_MP4_STREAM_PAYLOAD_987654321".utf8)
        let existingDest = subDir.appendingPathComponent("existing-target.mp4")
        let existingData = Data("PREVIOUS_USER_VIDEO_MUST_SURVIVE".utf8)
        do {
            try sourceData.write(to: sourceMP4, options: .atomic)
            try existingData.write(to: existingDest, options: .atomic)

            // 3a) Read-only directory save failure preserves sourceMP4
            let roDir = subDir.appendingPathComponent("readonly-dest", isDirectory: true)
            try fm.createDirectory(at: roDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o555])
            defer { try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: roDir.path) }
            let roTarget = roDir.appendingPathComponent("out.mp4")
            var roThrew = false
            do {
                try OutputService.persistRecordingAtomically(from: sourceMP4, to: roTarget)
            } catch {
                roThrew = true
            }
            if geteuid() != 0 {
                guard roThrew else {
                    fputs("FAIL: IS-03 expected read-only directory write to throw\n", stderr)
                    return false
                }
            }
            guard fm.fileExists(atPath: sourceMP4.path), (try Data(contentsOf: sourceMP4)) == sourceData else {
                fputs("FAIL: IS-03 source recording lost after read-only directory error\n", stderr)
                return false
            }

            // 3b) Copy/move failure when replacing existing target preserves BOTH existing target and new source!
            var stageThrew = false
            do {
                try OutputService.persistRecordingAtomically(from: sourceMP4, to: existingDest) { _, _ in
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC), userInfo: nil)
                }
            } catch {
                stageThrew = true
            }
            guard stageThrew,
                  fm.fileExists(atPath: sourceMP4.path),
                  (try Data(contentsOf: sourceMP4)) == sourceData,
                  fm.fileExists(atPath: existingDest.path),
                  (try Data(contentsOf: existingDest)) == existingData else {
                fputs("FAIL: IS-03 failed target replacement did not preserve both source and existing target\n", stderr)
                return false
            }
        } catch {
            fputs("FAIL: IS-03 recording persistence recovery check threw: \(error)\n", stderr)
            return false
        }

        // 4. IS-22: OTA state machine recovery when quit is cancelled during recording or swap script exits non-zero
        let otaStateOK = MainActor.assumeIsolated { () -> Bool in
            guard let dummyZip = URL(string: "https://github.com/zzusec/isnip/releases/download/v9.9.9/isnip-macos-arm64-v9.9.9.zip"),
                  let dummySha = URL(string: "https://github.com/zzusec/isnip/releases/download/v9.9.9/isnip-macos-arm64-v9.9.9.zip.sha256"),
                  let dummyHtml = URL(string: "https://github.com/zzusec/isnip/releases/tag/v9.9.9") else {
                return false
            }
            let rel = UpdateReleaseInfo(
                version: "9.9.9",
                htmlURL: dummyHtml,
                downloadURL: dummyZip,
                zipURL: dummyZip,
                zipSHA256URL: dummySha,
                body: "Test release"
            )
            let mgr = OTAUpdateManager()
            mgr.confirmReadyToInstallHandler = { false } // Simulate user cancelling quit to protect active recording
            mgr.startOTAInstall(for: rel)
            if mgr.phase.isInstalling || mgr.phase.isBusy {
                fputs("FAIL: IS-22 OTA entered busy/installing despite cancelled recording confirmation\n", stderr)
                return false
            }
            return true
        }
        return otaStateOK
    }

    static func runHeadlessRecordingPipelineChecks(in tempDir: URL) -> Bool {
        func runAsync<T>(_ block: @escaping () async throws -> T) -> Result<T, Error> {
            var outcome: Result<T, Error>?
            Task {
                do {
                    outcome = .success(try await block())
                } catch {
                    outcome = .failure(error)
                }
            }
            let deadline = Date().addingTimeInterval(20)
            while outcome == nil && Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.015))
            }
            return outcome ?? .failure(ScreenRecordingError.writerInitializationFailed("Timed out"))
        }

        // 1. MP4 H.264 + Mixed System/Mic Stereo Audio + Pause/Resume PTS Normalization
        let mp4Temp = tempDir.appendingPathComponent("smoke-rec.mp4")
        let resMP4 = runAsync { () -> (outcome: ScreenRecordingOutcome, videoTracks: Int, audioTracks: Int, assetDur: Double) in
            let pipeline = try RecordingAssetWriterPipeline(
                tempVideoURL: mp4Temp,
                outputFormat: .mp4,
                pixelWidth: 321, // odd -> auto-clamped to 320
                pixelHeight: 181, // odd -> auto-clamped to 180
                fps: 30,
                quality: .high,
                backingScale: 2.0,
                audioMode: .mixedSystemAndMicrophone
            )
            guard let f0 = makeSyntheticBGRAFrame(width: 320, height: 180, r: 22, g: 120, b: 240),
                  let f1 = makeSyntheticBGRAFrame(width: 320, height: 180, r: 240, g: 90, b: 40) else {
                throw ScreenRecordingError.noFramesCaptured
            }
            let baseSec: Double = 100.0
            for i in 0..<6 {
                let pts = CMTime(seconds: baseSec + Double(i) * 0.05, preferredTimescale: 60000)
                pipeline.appendVideoFrame(pixelBuffer: f0, hostPTS: pts)
                let sysTone = [Float](repeating: 0.3, count: 2400 * 2)
                let micTone = [Float](repeating: 0.25, count: 2400 * 2)
                pipeline.appendRawInterleavedAudioForTesting(systemStereo: sysTone, micStereo: micTone, hostPTS: pts)
            }
            // Pause for 4.0 full seconds -> must NOT create a 4-second gap in output duration!
            pipeline.setPaused(true, atHostPTS: CMTime(seconds: baseSec + 0.30, preferredTimescale: 60000))
            pipeline.appendVideoFrame(pixelBuffer: f1, hostPTS: CMTime(seconds: baseSec + 2.00, preferredTimescale: 60000))
            pipeline.setPaused(false, atHostPTS: CMTime(seconds: baseSec + 4.30, preferredTimescale: 60000))

            for i in 0..<6 {
                let pts = CMTime(seconds: baseSec + 4.35 + Double(i) * 0.05, preferredTimescale: 60000)
                pipeline.appendVideoFrame(pixelBuffer: f1, hostPTS: pts)
                let micTone = [Float](repeating: 0.2, count: 2400 * 2)
                pipeline.appendRawInterleavedAudioForTesting(systemStereo: nil, micStereo: micTone, hostPTS: pts)
            }

            let out = try await pipeline.finalize(stopHostPTS: CMTime(seconds: baseSec + 4.65, preferredTimescale: 60000))
            let asset = AVURLAsset(url: out.temporaryFileURL)
            let vTracks = try await asset.loadTracks(withMediaType: .video)
            let aTracks = try await asset.loadTracks(withMediaType: .audio)
            let dur = CMTimeGetSeconds(try await asset.load(.duration))
            return (out, vTracks.count, aTracks.count, dur)
        }

        guard case .success(let mp4Info) = resMP4,
              mp4Info.outcome.pixelWidth == 320,
              mp4Info.outcome.pixelHeight == 180,
              mp4Info.videoTracks == 1,
              mp4Info.audioTracks == 1,
              mp4Info.assetDur >= 0.45 && mp4Info.assetDur <= 1.2 else {
            fputs("FAIL: MP4 recording pipeline / mixed audio / pause normalization failed: \(resMP4)\n", stderr)
            return false
        }

        var cfg = AirSnipConfig()
        cfg.lastSaveDirectory = tempDir.path
        cfg.askBeforeSave = false
        cfg.recording.copyFileToClipboard = true
        let cfgURL = tempDir.appendingPathComponent("rec-save-cfg.json")
        guard let savedMP4 = MainActor.assumeIsolated({
            OutputService.saveRecording(outcome: mp4Info.outcome, config: &cfg, forceDialog: false, configSaveURL: cfgURL)
        }), FileManager.default.fileExists(atPath: savedMP4.path),
              !FileManager.default.fileExists(atPath: mp4Info.outcome.temporaryFileURL.path) else {
            fputs("FAIL: OutputService.saveRecording failed to move finalized MP4\n", stderr)
            return false
        }

        // 2. MOV (HEVC with Alpha transparent corners) pipeline check
        let movTemp = tempDir.appendingPathComponent("smoke-hevc-alpha.mov")
        let resMOV = runAsync { () -> (outcome: ScreenRecordingOutcome, videoTracks: Int) in
            let pipeline = try RecordingAssetWriterPipeline(
                tempVideoURL: movTemp,
                outputFormat: .mov,
                pixelWidth: 240,
                pixelHeight: 160,
                fps: 30,
                quality: .high,
                backingScale: 2.0,
                audioMode: .none,
                preserveAlpha: true
            )
            for i in 0..<5 {
                guard let pb = makeSyntheticBGRAFrame(width: 240, height: 160, r: 30, g: 136, b: 229, a: 254) else { continue }
                pipeline.appendVideoFrame(
                    pixelBuffer: pb,
                    hostPTS: CMTime(seconds: 20.0 + Double(i) * 0.05, preferredTimescale: 60000)
                )
            }
            let out = try await pipeline.finalize(stopHostPTS: CMTime(seconds: 20.30, preferredTimescale: 60000))
            let asset = AVURLAsset(url: out.temporaryFileURL)
            let vTracks = try await asset.loadTracks(withMediaType: .video)
            return (out, vTracks.count)
        }
        guard case .success(let movInfo) = resMOV,
              movInfo.outcome.format == .mov,
              movInfo.videoTracks == 1 else {
            fputs("FAIL: HEVC MOV recording pipeline failed: \(resMOV)\n", stderr)
            return false
        }
        try? FileManager.default.removeItem(at: movInfo.outcome.temporaryFileURL)

        // 3. Animated GIF pipeline check
        let gifTempMP4 = tempDir.appendingPathComponent("smoke-gif-src.mp4")
        let resGIF = runAsync { () -> (outcome: ScreenRecordingOutcome, frameCount: Int) in
            let pipeline = try RecordingAssetWriterPipeline(
                tempVideoURL: gifTempMP4,
                outputFormat: .gif,
                pixelWidth: 280,
                pixelHeight: 160,
                fps: 15,
                quality: .standard,
                backingScale: 2.0,
                audioMode: .none
            )
            for i in 0..<8 {
                guard let pb = makeSyntheticBGRAFrame(
                    width: 280,
                    height: 160,
                    r: UInt8((40 + i * 25) & 0xFF),
                    g: UInt8((180 - i * 15) & 0xFF),
                    b: 120
                ) else { continue }
                pipeline.appendVideoFrame(
                    pixelBuffer: pb,
                    hostPTS: CMTime(seconds: 10.0 + Double(i) * 0.08, preferredTimescale: 60000)
                )
            }
            let out = try await pipeline.finalize(stopHostPTS: CMTime(seconds: 10.70, preferredTimescale: 60000))
            let count: Int
            if let src = CGImageSourceCreateWithURL(out.temporaryFileURL as CFURL, nil) {
                count = CGImageSourceGetCount(src)
            } else {
                count = 0
            }
            return (out, count)
        }

        guard case .success(let gifInfo) = resGIF,
              gifInfo.outcome.format == .gif,
              gifInfo.frameCount >= 4 else {
            fputs("FAIL: Animated GIF recording pipeline failed: \(resGIF)\n", stderr)
            return false
        }
        try? FileManager.default.removeItem(at: gifInfo.outcome.temporaryFileURL)

        // 4. IS-01: Frame-by-frame paused-frame exclusion check (stop-while-paused, pause+resume, multi-pause)
        for mode in ["stop-while-paused", "pause-resume", "multi-pause"] {
            let pauseMP4 = tempDir.appendingPathComponent("smoke-is01-\(mode).mp4")
            let pauseCheck = runAsync { () -> (totalFrames: Int, redFrames: Int) in
                let pipeline = try RecordingAssetWriterPipeline(
                    tempVideoURL: pauseMP4,
                    outputFormat: .mp4,
                    pixelWidth: 128,
                    pixelHeight: 96,
                    fps: 30,
                    quality: .high,
                    backingScale: 1.0,
                    audioMode: .none
                )
                guard let blue = makeSyntheticBGRAFrame(width: 128, height: 96, r: 0, g: 0, b: 255),
                      let red = makeSyntheticBGRAFrame(width: 128, height: 96, r: 255, g: 0, b: 0) else {
                    throw ScreenRecordingError.noFramesCaptured
                }
                func pts(_ s: Double) -> CMTime { CMTime(seconds: s, preferredTimescale: 60000) }

                for i in 0..<6 {
                    pipeline.appendVideoFrame(pixelBuffer: blue, hostPTS: pts(100.0 + Double(i) * 0.05))
                }
                try await Task.sleep(nanoseconds: 50_000_000)

                pipeline.setPaused(true, atHostPTS: pts(100.30))
                pipeline.appendVideoFrame(pixelBuffer: red, hostPTS: pts(101.20))
                pipeline.appendVideoFrame(pixelBuffer: red, hostPTS: pts(102.50))
                try await Task.sleep(nanoseconds: 50_000_000)

                let stopSec: Double
                if mode == "stop-while-paused" {
                    stopSec = 104.30
                } else if mode == "pause-resume" {
                    pipeline.setPaused(false, atHostPTS: pts(104.30))
                    // Late pre-resume red frame must also be rejected!
                    pipeline.appendVideoFrame(pixelBuffer: red, hostPTS: pts(104.28))
                    for i in 0..<6 {
                        pipeline.appendVideoFrame(pixelBuffer: blue, hostPTS: pts(104.35 + Double(i) * 0.05))
                    }
                    stopSec = 104.65
                } else {
                    pipeline.setPaused(false, atHostPTS: pts(102.80))
                    for i in 0..<4 {
                        pipeline.appendVideoFrame(pixelBuffer: blue, hostPTS: pts(102.85 + Double(i) * 0.05))
                    }
                    try await Task.sleep(nanoseconds: 40_000_000)
                    pipeline.setPaused(true, atHostPTS: pts(103.10))
                    pipeline.appendVideoFrame(pixelBuffer: red, hostPTS: pts(104.00))
                    try await Task.sleep(nanoseconds: 40_000_000)
                    pipeline.setPaused(false, atHostPTS: pts(105.10))
                    for i in 0..<4 {
                        pipeline.appendVideoFrame(pixelBuffer: blue, hostPTS: pts(105.15 + Double(i) * 0.05))
                    }
                    stopSec = 105.40
                }

                let out = try await pipeline.finalize(stopHostPTS: pts(stopSec))
                defer { try? FileManager.default.removeItem(at: out.temporaryFileURL) }
                return try await countRedCenterFrames(in: out.temporaryFileURL)
            }

            guard case .success(let stats) = pauseCheck, stats.totalFrames > 0, stats.redFrames == 0 else {
                fputs("FAIL: IS-01 paused frame leaked in mode \(mode): \(pauseCheck)\n", stderr)
                return false
            }
        }

        // 5. IS-03: GIF conversion failure MUST preserve the already-recorded MP4 source file!
        let gifFailMP4 = tempDir.appendingPathComponent("smoke-gif-fail-preserve.mp4")
        let gifFailRes = runAsync { () -> Bool in
            let pipeline = try RecordingAssetWriterPipeline(
                tempVideoURL: gifFailMP4,
                outputFormat: .gif,
                pixelWidth: 160,
                pixelHeight: 120,
                fps: 15,
                quality: .standard,
                backingScale: 1.0,
                audioMode: .none
            )
            for i in 0..<5 {
                guard let pb = makeSyntheticBGRAFrame(width: 160, height: 120, r: 40, g: 160, b: 220) else { continue }
                pipeline.appendVideoFrame(pixelBuffer: pb, hostPTS: CMTime(seconds: 50.0 + Double(i) * 0.08, preferredTimescale: 60000))
            }
            do {
                _ = try await pipeline.finalize(
                    stopHostPTS: CMTime(seconds: 50.50, preferredTimescale: 60000),
                    gifConverter: { _, _, _, _, _ in
                        throw ScreenRecordingError.gifConversionFailed("Injected GIF failure")
                    }
                )
                return false
            } catch let ScreenRecordingError.gifConversionFailedPreservingSource(_, preservedURL) {
                let exists = FileManager.default.fileExists(atPath: preservedURL.path)
                let asset = AVURLAsset(url: preservedURL)
                let vTracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
                try? FileManager.default.removeItem(at: preservedURL)
                return exists && vTracks.count == 1
            }
        }
        guard case .success(true) = gifFailRes else {
            fputs("FAIL: IS-03 GIF conversion failure deleted or corrupted original MP4: \(gifFailRes)\n", stderr)
            return false
        }

        return runAtomicOutputAndRecoveryChecks(in: tempDir)
    }

    @MainActor
    public static func runScreenRecordingChecks() -> Bool {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        guard CGPreflightScreenCaptureAccess(), let screen = NSScreen.main else {
            fputs("FAIL: Live screen recording self-test requires screen recording permission\n", stderr)
            return false
        }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("isnip-live-rec-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let targetWinRect = NSRect(
            x: screen.visibleFrame.minX + 120,
            y: screen.visibleFrame.minY + 120,
            width: 320,
            height: 200
        )
        let targetWin = NSWindow(
            contentRect: targetWinRect,
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        targetWin.isReleasedWhenClosed = false
        targetWin.title = "iSnip Live Screen Recording Target"
        targetWin.backgroundColor = NSColor(srgbRed: 0.10, green: 0.48, blue: 0.92, alpha: 1.0)
        targetWin.orderFrontRegardless()
        defer { targetWin.close() }
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))

        let sFrame = screen.frame
        let regionTopDown = ASRect(
            x: Double(targetWin.frame.minX - sFrame.minX),
            y: Double(sFrame.maxY - targetWin.frame.maxY),
            width: Double(targetWin.frame.width),
            height: Double(targetWin.frame.height)
        )

        func waitUntil(_ timeout: TimeInterval, _ predicate: () -> Bool) -> Bool {
            let deadline = Date().addingTimeInterval(timeout)
            while !predicate() && Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.02))
            }
            return predicate()
        }

        let targetWindowID = UInt32(targetWin.windowNumber)

        for (fmt, useIsolatedWindow) in [(RecordingFormat.mp4, false), (RecordingFormat.mov, true), (RecordingFormat.gif, false)] {
            var cfg = AirSnipConfig()
            cfg.lastSaveDirectory = tempDir.path
            cfg.askBeforeSave = false
            cfg.recording.format = fmt
            cfg.recording.frameRate = .fps30
            cfg.recording.captureSystemAudio = fmt.supportsAudio
            cfg.recording.captureMicrophone = false
            cfg.recording.highlightClicks = (fmt == .mp4)
            cfg.recording.copyFileToClipboard = true

            let existingWins = Set(app.windows.map(\.windowNumber))
            let session = ScreenRecordingSessionController(config: cfg)
            var savedFileURL: URL?
            var completed = false

            session.onFinishRecording = { outcome, _ in
                var localCfg = cfg
                savedFileURL = OutputService.saveRecording(
                    outcome: outcome,
                    config: &localCfg,
                    forceDialog: false,
                    configSaveURL: tempDir.appendingPathComponent("cfg.json")
                )
                completed = true
            }
            session.onCancel = {
                completed = true
            }

            session.startImmediateRecording(
                screen: screen,
                regionTopDown: regionTopDown,
                windowID: useIsolatedWindow ? targetWindowID : nil
            )
            guard waitUntil(8.0, { session.phase == .recording }) else {
                fputs("FAIL: Live recording (\(fmt.rawValue)) did not enter .recording phase\n", stderr)
                session.cancel()
                return false
            }

            let liveOverlayWins = app.windows.filter { !existingWins.contains($0.windowNumber) && $0.isVisible }
            guard !liveOverlayWins.isEmpty else {
                fputs("FAIL: Live recording (\(fmt.rawValue)) missing visible HUD/border windows\n", stderr)
                session.cancel()
                return false
            }

            // Animate target window color while recording, exercise Pause -> Resume, then finish!
            RunLoop.current.run(until: Date().addingTimeInterval(0.28))
            targetWin.backgroundColor = NSColor(srgbRed: 0.16, green: 0.72, blue: 0.42, alpha: 1.0)
            RunLoop.current.run(until: Date().addingTimeInterval(0.22))

            session.togglePause()
            guard session.phase == .paused else {
                fputs("FAIL: Live recording (\(fmt.rawValue)) failed to pause\n", stderr)
                session.cancel()
                return false
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.20))

            session.togglePause()
            guard session.phase == .recording else {
                fputs("FAIL: Live recording (\(fmt.rawValue)) failed to resume\n", stderr)
                session.cancel()
                return false
            }
            targetWin.backgroundColor = NSColor(srgbRed: 0.92, green: 0.42, blue: 0.18, alpha: 1.0)
            RunLoop.current.run(until: Date().addingTimeInterval(0.28))

            session.finishAndSave(forceDialog: false)
            guard waitUntil(15.0, { completed }) else {
                fputs("FAIL: Live recording (\(fmt.rawValue)) timed out on finishAndSave\n", stderr)
                return false
            }

            guard liveOverlayWins.allSatisfy({ !$0.isVisible && $0.ignoresMouseEvents }) else {
                fputs("FAIL: Finished recording (\(fmt.rawValue)) left visible/input-blocking windows\n", stderr)
                return false
            }

            guard let fileURL = savedFileURL,
                  FileManager.default.fileExists(atPath: fileURL.path),
                  let attrs = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
                  let byteSize = attrs[.size] as? Int,
                  byteSize > 512 else {
                fputs("FAIL: Live recording (\(fmt.rawValue)) produced missing or empty file\n", stderr)
                return false
            }

            if fmt == .gif {
                guard let src = CGImageSourceCreateWithURL(fileURL as CFURL, nil),
                      CGImageSourceGetCount(src) >= 2 else {
                    fputs("FAIL: Live GIF recording did not contain multiple animated frames\n", stderr)
                    return false
                }
            } else {
                var tracksOK = false
                Task {
                    let asset = AVURLAsset(url: fileURL)
                    let v = (try? await asset.loadTracks(withMediaType: .video)) ?? []
                    let dur = (try? await asset.load(.duration)).map(CMTimeGetSeconds) ?? 0
                    tracksOK = (v.count == 1 && dur >= 0.3)
                }
                guard waitUntil(5.0, { tracksOK }) else {
                    fputs("FAIL: Live MP4 recording missing valid video track or duration\n", stderr)
                    return false
                }
            }
            print("[recording] PASS: 实机 \(fmt.displayName) 屏幕录像（开始 → 动画画面采集 → 暂停 → 继续 → 保存与剪贴板写入 → 覆盖层零残留）: \(fileURL.lastPathComponent) (\(byteSize) B)")
        }

        // Verify interactive pre-record selection mode (Area / Window / Full Screen switcher) opens & cancels cleanly with zero residual windows
        let beforeInteractive = Set(app.windows.map(\.windowNumber))
        let interactive = ScreenRecordingSessionController(config: AirSnipConfig())
        var interactiveCancelled = false
        interactive.onCancel = { interactiveCancelled = true }
        interactive.startInteractiveSelection(initialTargetMode: .window)
        guard interactive.phase == .selecting, interactive.targetMode == .window else {
            fputs("FAIL: Interactive window recording selection failed to start in .window mode\n", stderr)
            return false
        }
        interactive.setTargetMode(.area)
        guard interactive.targetMode == .area else {
            interactive.cancel()
            return false
        }
        interactive.setTargetMode(.fullScreen)
        guard interactive.targetMode == .fullScreen, interactive.isFullScreenSelection, interactive.outputPixelWidth >= 640 else {
            fputs("FAIL: Full-screen selection dimension check failed\n", stderr)
            interactive.cancel()
            return false
        }
        let selWins = app.windows.filter { !beforeInteractive.contains($0.windowNumber) && $0.isVisible }
        guard !selWins.isEmpty else {
            interactive.cancel()
            return false
        }
        interactive.cancel()
        guard interactiveCancelled, interactive.phase == .stopped,
              selWins.allSatisfy({ !$0.isVisible && $0.ignoresMouseEvents }) else {
            fputs("FAIL: Cancelling interactive recording selection leaked windows\n", stderr)
            return false
        }
        print("[recording] PASS: 交互式录屏选区、全屏切换与 Esc 取消零残留")
        return true
    }

    public static func run() -> Bool {
        do {
            let reopen = NSAppleEventDescriptor(
                eventClass: kCoreEventClass, eventID: kAEReopenApplication, targetDescriptor: nil,
                returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID)
            )
            guard !AirSnipAppDelegate.isLoginOrRestore(reopen) else { return false }
            reopen.setParam(.init(enumCode: keyAELaunchedAsLogInItem), forKeyword: keyAEPropData)
            guard AirSnipAppDelegate.isLoginOrRestore(reopen) else { return false }
            reopen.removeParamDescriptor(withKeyword: keyAEPropData)
            reopen.setParam(.init(enumCode: kAEYes), forKeyword: keyAERestoreAppState)
            guard AirSnipAppDelegate.isLoginOrRestore(reopen) else { return false }
            print("[smoke] PASS: 区分手动打开、登录启动和会话恢复")

            print("[smoke] 1/8 验证配置往返、无损压缩默认开启与 25 项工具栏可见性...")
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("isnip-smoke-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tempDir) }

            let cfgURL = tempDir.appendingPathComponent("config.json")
            var cfg = AirSnipConfig()
            guard cfg.smartPngCompression == true,
                  cfg.compressClipboardPng == true,
                  cfg.askBeforeSave == false,
                  cfg.longshotAutoScroll == true,
                  cfg.longshotScrollSpeed == .normal,
                  cfg.swatchColors[1] == RGBAColor(r: 255, g: 0, b: 0),
                  cfg.defaultLineWidth == 2.0,
                  cfg.pngCompressionQuality == .visuallyLossless,
                  cfg.nameStyle.formatBaseName().hasPrefix("isnip-") else {
                fputs("FAIL: Default iSnip config or smartPngCompression default mismatch\n", stderr)
                return false
            }
            cfg.toolbar.setVisible(.tool(.ellipse), false)
            cfg.toolbar.setVisible(.ocr, false)
            try cfg.save(to: cfgURL)
            let loaded = AirSnipConfig.load(from: cfgURL)
            guard !loaded.toolbar.isVisible(.tool(.ellipse)),
                  !loaded.toolbar.isVisible(.ocr),
                  loaded.toolbar.isVisible(.tool(.rect)),
                  loaded.smartPngCompression == true else {
                fputs("FAIL: Config roundtrip mismatch\n", stderr)
                return false
            }

            print("[smoke] 2/8 验证 10 大矢量标注烘焙与三次盒式高斯模糊...")
            let baseW = 560
            let baseH = 360
            var rawBytes = [UInt8](repeating: 255, count: baseW * baseH * 4)
            for y in 0..<baseH {
                for x in 0..<baseW {
                    let i = (y * baseW + x) * 4
                    // Rich UI-like multi-band wallpaper + card backdrop so Liquid Glass blur & pngquant both shine
                    if x > 60 && x < 500 && y > 48 && y < 300 {
                        rawBytes[i] = UInt8(242 - (y / 12))
                        rawBytes[i + 1] = UInt8(246 - (x / 40))
                        rawBytes[i + 2] = 252
                    } else {
                        rawBytes[i] = UInt8(24 + (x * 90) / baseW)
                        rawBytes[i + 1] = UInt8(72 + (y * 110) / baseH)
                        rawBytes[i + 2] = UInt8(168 + ((x + y) * 60) / (baseW + baseH))
                    }
                    rawBytes[i + 3] = 255
                }
            }
            guard let baseCG = PixelBufferRGBA(width: baseW, height: baseH, rgba: rawBytes).makeCGImage() else {
                fputs("FAIL: Failed to create synthetic base CGImage\n", stderr)
                return false
            }

            let doc = AnnotationDocument()
            let red = AnnotationStyle(color: RGBAColor(r: 229, g: 57, b: 53), lineWidth: 4)
            doc.add(AnnotationObject(style: red, kind: .rect(a: ASPoint(10, 10), b: ASPoint(90, 60), cornerRadius: 8, filled: true)))
            doc.add(AnnotationObject(style: red, kind: .straightArrow(from: ASPoint(20, 80), to: ASPoint(140, 110))))
            doc.add(AnnotationObject(style: red, kind: .highlight(a: ASPoint(30, 30), b: ASPoint(120, 55), cornerRadius: 4)))
            doc.add(AnnotationObject(style: red, kind: .blur(a: ASPoint(40, 40), b: ASPoint(130, 100), blurRadius: 12, cornerRadius: 6)))
            doc.add(AnnotationObject(style: red, kind: .glow(a: ASPoint(15, 15), b: ASPoint(160, 115), cornerRadius: 8)))
            doc.add(AnnotationObject(style: red, kind: .number(center: ASPoint(50, 95), tip: ASPoint(95, 95), number: 1, fontSize: 20)))
            doc.add(AnnotationObject(style: red, kind: .line(from: ASPoint(10, 110), to: ASPoint(180, 110))))
            doc.add(AnnotationObject(style: red, kind: .ellipse(a: ASPoint(100, 20), b: ASPoint(180, 70), filled: false)))
            doc.add(AnnotationObject(style: red, kind: .freehand(points: [ASPoint(20, 20), ASPoint(40, 35), ASPoint(75, 25)])))
            let m = AnnotationRenderer.measureText("iSnip 极速截图", fontFamily: "PingFang SC", fontSize: 20, bold: true, italic: false)
            doc.add(AnnotationObject(style: red, kind: .text(pos: ASPoint(20, 50), text: "iSnip 极速截图", fontSize: 20, fontFamily: "PingFang SC", bold: true, italic: false, measuredWidth: m.width, measuredHeight: m.height)))

            guard let baked = AnnotationRenderer.bakeOutput(
                rawSelection: baseCG,
                objects: doc.objects,
                selectionOrigin: ASPoint(0, 0),
                pixelScale: 2.0
            ), baked.width == baseW && baked.height == baseH else {
                fputs("FAIL: AnnotationRenderer.bakeOutput failed\n", stderr)
                return false
            }

            print("[smoke] 3/8 验证 PNG / JPEG / 纯 Swift 无损 WebP 编码、144 DPI Retina 1:1 物理比例与逐像素无损校验...")
            let pngData = try ImageEncoder.encode(baked, format: .png, scale: 2.0)
            let jpgData = try ImageEncoder.encode(baked, format: .jpeg, scale: 2.0)
            let webpData = try ImageEncoder.encode(baked, format: .webp, scale: 2.0)
            guard !pngData.isEmpty, !jpgData.isEmpty, !webpData.isEmpty else {
                fputs("FAIL: Image encoding produced empty output\n", stderr)
                return false
            }
            for (label, encodedData) in [("PNG", pngData), ("JPEG", jpgData), ("WebP", webpData)] {
                guard let src = CGImageSourceCreateWithData(encodedData as CFData, nil),
                      let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
                      let dpiW = props[kCGImagePropertyDPIWidth] as? Double,
                      let dpiH = props[kCGImagePropertyDPIHeight] as? Double,
                      abs(dpiW - 144.0) < 0.5,
                      abs(dpiH - 144.0) < 0.5,
                      let nsImg = NSImage(data: encodedData),
                      abs(Double(nsImg.size.width) - Double(baseW) / 2.0) < 0.5,
                      abs(Double(nsImg.size.height) - Double(baseH) / 2.0) < 0.5 else {
                    fputs("FAIL: \(label) 2x Retina DPI / 1:1 NSImage.size check failed\n", stderr)
                    return false
                }
            }
            guard let webpSrc = CGImageSourceCreateWithData(webpData as CFData, nil),
                  let webpDecoded = CGImageSourceCreateImageAtIndex(webpSrc, 0, nil),
                  let origBuf = PixelBufferRGBA(cgImage: baked),
                  let decBuf = PixelBufferRGBA(cgImage: webpDecoded),
                  origBuf == decBuf else {
                fputs("FAIL: Lossless WebP roundtrip pixel mismatch\n", stderr)
                return false
            }

            print("[smoke] 4/8 验证内置 pngquant + oxipng 智能无损 PNG 压缩管线（保留 144 DPI）...")
            let compRes = try ImageEncoder.encodePNGWithReport(
                baked,
                scale: 2.0,
                smartCompression: true,
                quality: .visuallyLossless,
                mode: .fullPipeline(oxipngMax: true)
            )
            guard compRes.usedPngquant,
                  compRes.usedOxipng,
                  compRes.compressedBytes < compRes.originalBytes,
                  let compSrc = CGImageSourceCreateWithData(compRes.data as CFData, nil),
                  let compProps = CGImageSourceCopyPropertiesAtIndex(compSrc, 0, nil) as? [CFString: Any],
                  let compDpiW = compProps[kCGImagePropertyDPIWidth] as? Double,
                  abs(compDpiW - 144.0) < 0.5,
                  let compDecoded = CGImageSourceCreateImageAtIndex(compSrc, 0, nil),
                  compDecoded.width == baseW && compDecoded.height == baseH else {
                fputs("FAIL: PngSmartCompressor pipeline failed (usedPngquant=\(compRes.usedPngquant), usedOxipng=\(compRes.usedOxipng), \(compRes.originalBytes) -> \(compRes.compressedBytes))\n", stderr)
                return false
            }
            print("[smoke]   ↳ PNG 智能压缩实测：\(compRes.originalBytes) B → \(compRes.compressedBytes) B (-\(compRes.savedRatioPercent)%)")

            print("[smoke] 5/8 验证长截图固定页眉页脚检测与滚动拼接引擎...")
            let w = 80
            let pageRows = 160
            var page = [UInt8](repeating: 255, count: w * pageRows * 4)
            for y in 0..<pageRows {
                for x in 0..<w {
                    let o = (y * w + x) * 4
                    page[o] = UInt8(y & 0xFF)
                    page[o + 1] = UInt8((x * 5 + y * 3) & 0xFF)
                    page[o + 2] = UInt8((y * 11) & 0xFF)
                    page[o + 3] = 255
                }
            }
            func makeFrame(scrollY: Int) -> PixelBufferRGBA {
                let fh = 60
                var buf = [UInt8](repeating: 255, count: w * fh * 4)
                for y in 0..<fh {
                    for x in 0..<w {
                        let dst = (y * w + x) * 4
                        if y < 10 {
                            buf[dst] = 20; buf[dst+1] = 80; buf[dst+2] = UInt8(x * 2); buf[dst+3] = 255
                        } else if y >= 50 {
                            buf[dst] = 90; buf[dst+1] = 30; buf[dst+2] = UInt8(x * 2); buf[dst+3] = 255
                        } else {
                            let srcY = scrollY + (y - 10)
                            let src = (srcY * w + x) * 4
                            buf[dst] = page[src]; buf[dst+1] = page[src+1]; buf[dst+2] = page[src+2]; buf[dst+3] = 255
                        }
                    }
                }
                return PixelBufferRGBA(width: w, height: fh, rgba: buf)
            }

            let lsCanvas = LongshotCanvas(width: w, frameHeight: 60)
            lsCanvas.seed(makeFrame(scrollY: 0))
            let s1 = lsCanvas.push(makeFrame(scrollY: 15))
            let s2 = lsCanvas.push(makeFrame(scrollY: 30))
            guard case .appended(15, 15) = s1,
                  case .appended(15, 15) = s2,
                  lsCanvas.headerHeight == 10,
                  lsCanvas.footerHeight == 10,
                  lsCanvas.totalHeight == 90 else {
                fputs("FAIL: LongshotCanvas stitching height mismatch (got \(lsCanvas.totalHeight))\n", stderr)
                return false
            }

            print("[smoke] 6/8 验证本地离线 Vision OCR 中英文识别与二维码解析...")
            let ocrW = 680
            let ocrH = 180
            guard let ocrCtx = CGContext(
                data: nil,
                width: ocrW,
                height: ocrH,
                bitsPerComponent: 8,
                bytesPerRow: ocrW * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                return false
            }
            ocrCtx.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
            ocrCtx.fill(CGRect(x: 0, y: 0, width: ocrW, height: ocrH))
            let nsGfx = NSGraphicsContext(cgContext: ocrCtx, flipped: false)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = nsGfx
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 34, weight: .bold),
                .foregroundColor: NSColor.black
            ]
            ("极速截图 iSnip 2026" as NSString).draw(at: NSPoint(x: 28, y: 65), withAttributes: attrs)
            NSGraphicsContext.restoreGraphicsState()

            if let qrFilter = CIFilter(name: "CIQRCodeGenerator") {
                qrFilter.setValue(Data("https://github.com/zzusec/isnip".utf8), forKey: "inputMessage")
                qrFilter.setValue("M", forKey: "inputCorrectionLevel")
                if let ciOut = qrFilter.outputImage {
                    let scaled = ciOut.transformed(by: CGAffineTransform(scaleX: 4, y: 4))
                    let ciCtx = CIContext(options: nil)
                    if let qrCG = ciCtx.createCGImage(scaled, from: scaled.extent) {
                        ocrCtx.interpolationQuality = .none
                        ocrCtx.draw(qrCG, in: CGRect(x: 510, y: 20, width: 140, height: 140))
                    }
                }
            }

            guard let ocrImg = ocrCtx.makeImage() else {
                fputs("FAIL: Failed to create OCR fixture\n", stderr)
                return false
            }
            for language in ["auto", "zh-Hans"] {
                let detailed = try LocalVisionOCR.recognizeDetailed(
                    cgImage: ocrImg,
                    languagePreference: language,
                    detectBarcodes: true
                )
                let textMatched = detailed.rawText.contains("极速截图") && detailed.rawText.contains("iSnip")
                guard textMatched else {
                    fputs("FAIL: LocalVisionOCR output missing expected text: \(detailed.rawText)\n", stderr)
                    return false
                }
                guard detailed.barcodes.contains("https://github.com/zzusec/isnip") else {
                    fputs("FAIL: LocalVisionOCR barcode missing expected payload: \(detailed.barcodes)\n", stderr)
                    return false
                }
            }

            print("[smoke] 7/8 验证菜单栏常驻 (.accessory) 模式下零抖动覆盖层 NSPanel 与 Studio 设置视图...")
            let overlayOK: Bool = MainActor.assumeIsolated {
                let app = NSApplication.shared
                app.setActivationPolicy(.accessory)
                guard let screen = NSScreen.main ?? NSScreen.screens.first,
                      let rawBuf = PixelBufferRGBA(cgImage: baseCG) else {
                    return false
                }
                let sFrame = screen.frame
                let snap = CapturedScreenSnapshot(
                    screen: screen,
                    frameInGlobalAppKit: sFrame,
                    frameTopDown: ASRect(x: 0, y: 0, width: Double(sFrame.width), height: Double(sFrame.height)),
                    cgImage: baseCG,
                    rawBuffer: rawBuf,
                    backingScale: max(1.0, Double(screen.backingScaleFactor)),
                    windowsLocalTopDown: []
                )
                var ended = false
                var defaultCfg = AirSnipConfig()
                defaultCfg.theme = .light
                defaultCfg.lastSaveDirectory = tempDir.path
                var saveCfg = defaultCfg
                saveCfg.smartPngCompression = false
                guard let quickSaved1 = OutputService.saveImage(for: baked, backingScale: snap.backingScale, config: &saveCfg, configSaveURL: cfgURL),
                      FileManager.default.fileExists(atPath: quickSaved1.path),
                      let saved1Img = NSImage(contentsOf: quickSaved1),
                      abs(Double(saved1Img.size.width) - Double(baseW) / snap.backingScale) < 0.5,
                      let quickSaved2 = OutputService.saveImage(for: baked, backingScale: snap.backingScale, config: &saveCfg, configSaveURL: cfgURL),
                      FileManager.default.fileExists(atPath: quickSaved2.path),
                      quickSaved1 != quickSaved2 else {
                    return false
                }

                // Exercise the same asynchronous recognition and result panel used by F2 / clipboard OCR,
                // not just the synchronous Vision engine. This test uses only the synthetic fixture above.
                let existingWindows = Set(NSApp.windows.map(\.windowNumber))
                let clipboardCount = NSPasteboard.general.changeCount
                let ocrManager = OCRBubbleManager()
                ocrManager.text = "previous result must be replaced"
                ocrManager.recognizeAndPresent(rawSelectionImage: ocrImg, anchorScreenPoint: nil, config: defaultCfg)
                let ocrDeadline = Date().addingTimeInterval(60)
                while ocrManager.isRecognizing && Date() < ocrDeadline {
                    RunLoop.current.run(until: Date().addingTimeInterval(0.02))
                }
                let panelTextOK = ocrManager.text.contains("极速截图") && ocrManager.text.contains("iSnip")
                    && !ocrManager.text.contains("previous result")
                let ocrPanelOK = !ocrManager.isRecognizing && ocrManager.errorMessage == nil
                    && panelTextOK
                    && ocrManager.barcodes.contains("https://github.com/zzusec/isnip")
                    && NSPasteboard.general.changeCount == clipboardCount
                defer { ocrManager.dismiss() }
                if let previewPath = ProcessInfo.processInfo.environment["AIRSNIP_SMOKE_OCR_PREVIEW_PNG"] {
                    guard let view = NSApp.windows.first(where: { !existingWindows.contains($0.windowNumber) })?.contentView else {
                        fputs("FAIL: OCR result panel missing for preview\n", stderr)
                        return false
                    }
                    view.layoutSubtreeIfNeeded()
                    guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return false }
                    view.cacheDisplay(in: view.bounds, to: rep)
                    guard let png = rep.representation(using: .png, properties: [:]) else { return false }
                    do {
                        try png.write(to: URL(fileURLWithPath: previewPath))
                    } catch {
                        fputs("FAIL: Could not save OCR panel preview: \(error)\n", stderr)
                        return false
                    }
                }
                ocrManager.dismiss()
                guard ocrPanelOK else {
                    fputs("FAIL: OCR result panel did not finish recognition successfully\n", stderr)
                    return false
                }

                let coordinator = CaptureSessionCoordinator(config: defaultCfg, mode: .normalCapture)
                coordinator.persistConfigChanges = false
                coordinator.onSessionEnded = { ended = true }
                coordinator.startWithSnapshots([snap])
                let visibleAndPersistent = coordinator.hasVisibleWindows
                    && coordinator.allPanelsPersistOnDeactivate
                    && coordinator.allPanelsZeroAnimationAndExactFrame

                let sampleSel = ASRect(
                    x: max(20, Double(sFrame.width) * 0.15),
                    y: max(20, Double(sFrame.height) * 0.20),
                    width: min(640, Double(sFrame.width) * 0.65),
                    height: min(320, Double(sFrame.height) * 0.45)
                )
                let expectedIDs = [
                    "tool.rect", "tool.ellipse", "tool.line", "tool.arrow", "tool.freehand", "tool.highlight",
                    "tool.blur", "tool.text", "tool.number", "tool.glow",
                    "output.pin", "edit.undo", "edit.redo", "output.ocr", "file.cancel",
                    "output.longshot", "output.record", "file.save", "file.copy"
                ]
                var toolbarExactMatch = false
                if let sample = coordinator.renderToolbarVerificationSample(selection: sampleSel) {
                    toolbarExactMatch = (sample.toolbarIDs == expectedIDs) && !sample.hasSecondaryBar
                    if let previewPath = ProcessInfo.processInfo.environment["AIRSNIP_SMOKE_PREVIEW_PNG"],
                       let cg = sample.croppedImage {
                        let rep = NSBitmapImageRep(cgImage: cg)
                        if let png = rep.representation(using: .png, properties: [:]) {
                            try? png.write(to: URL(fileURLWithPath: previewPath))
                        }
                    }
                }

                // Window annotations preserve the exact dimensions and native transparent corners.
                var isolatedWindowOK = false
                let winPxW = 320
                let winPxH = 200
                if let winCtx = CGContext(
                    data: nil,
                    width: winPxW,
                    height: winPxH,
                    bitsPerComponent: 8,
                    bytesPerRow: winPxW * 4,
                    space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ) {
                    let rr = CGPath(roundedRect: CGRect(x: 0, y: 0, width: winPxW, height: winPxH), cornerWidth: 24, cornerHeight: 24, transform: nil)
                    winCtx.addPath(rr)
                    winCtx.setFillColor(CGColor(srgbRed: 0.96, green: 0.97, blue: 0.99, alpha: 1.0))
                    winCtx.fillPath()
                    if let mockWinCG = winCtx.makeImage(),
                       let windowCG = coordinator.renderIsolatedWindowVerificationSample(
                           windowImage: mockWinCG,
                           rect: ASRect(x: 80, y: 80, width: 160, height: 100)
                       ),
                       let windowBuf = PixelBufferRGBA(cgImage: windowCG) {
                        let cornerAlpha = windowBuf.pixel(x: 0, y: 0).a
                        let centerPixel = windowBuf.pixel(x: windowCG.width / 2, y: windowCG.height / 2)
                        isolatedWindowOK = windowCG.width == winPxW
                            && windowCG.height == winPxH
                            && cornerAlpha == 0
                            && centerPixel.a == 255
                    }
                }

                coordinator.cancelSession()

                // Verify Longshot first-mouse click acceptance, immediate smart-PNG disk write, and full-res tall Longshot annotation export
                let firstMouseOK = FirstMouseHostingView(rootView: EmptyView()).acceptsFirstMouse(for: nil)
                var smartSaveImmediateCfg = defaultCfg
                smartSaveImmediateCfg.smartPngCompression = true
                var smartSaveImmediateOK = false
                if let immURL = OutputService.saveImage(for: baked, config: &smartSaveImmediateCfg, configSaveURL: cfgURL),
                   let immData = try? Data(contentsOf: immURL),
                   immData.count > 64 {
                    smartSaveImmediateOK = true
                }

                var longshotSaveAndEditOK = false
                let tallW = 800
                let tallH = 2800
                let tallBytes = [UInt8](repeating: 248, count: tallW * tallH * 4)
                let tallBuf = PixelBufferRGBA(width: tallW, height: tallH, rgba: tallBytes)
                if let tallCG = tallBuf.makeCGImage() {
                    var lsSavedDims: (Int, Int)?
                    let lsSession = LongshotSessionController(
                        screen: screen,
                        viewportTopDown: ASRect(x: 40, y: 40, width: 400, height: 300),
                        initialCrop: tallBuf,
                        config: defaultCfg,
                        autoStartScroll: false
                    )
                    lsSession.onFinishSave = { cg, _, _ in
                        lsSavedDims = (cg.width, cg.height)
                    }
                    lsSession.finishAndSave()

                    let tallEditCoord = CaptureSessionCoordinator(
                        config: defaultCfg,
                        mode: .standaloneImageEdit(tallCG, max(1.0, Double(screen.backingScaleFactor)), screen)
                    )
                    tallEditCoord.persistConfigChanges = false
                    tallEditCoord.startStandaloneImageEdit(
                        cgImage: tallCG,
                        backingScale: max(1.0, Double(screen.backingScaleFactor)),
                        screen: screen
                    )
                    if let tallBaked = tallEditCoord.renderStandaloneAnnotatedOutputSample() {
                        longshotSaveAndEditOK = (lsSavedDims?.0 == tallW)
                            && (lsSavedDims?.1 == tallH)
                            && (tallBaked.width == tallW)
                            && (tallBaked.height == tallH)
                    }
                    tallEditCoord.cancelSession()
                }

                AirSnipAppController.installStandardEditMainMenuIfNeeded()
                guard let mainMenu = NSApp.mainMenu,
                      mainMenu.items.contains(where: { $0.submenu?.title == "Edit" && ($0.submenu?.items.count ?? 0) >= 6 }) else {
                    fputs("FAIL: Standard Edit mainMenu was not installed\n", stderr)
                    return false
                }

                weak var weakPinPanel: NSWindow?
                let leakCheckPins = PinManager()
                autoreleasepool {
                    let preCount = Set(NSApp.windows.map { ObjectIdentifier($0) })
                    leakCheckPins.createPin(cgImage: baked, backingScale: 2.0, preferredScreenOriginAppKit: nil, config: defaultCfg)
                    weakPinPanel = NSApp.windows.first { !preCount.contains(ObjectIdentifier($0)) && String(describing: type(of: $0)).contains("PinPanel") }
                    leakCheckPins.closeAll()
                }
                RunLoop.current.run(until: Date().addingTimeInterval(0.05))
                guard leakCheckPins.count == 0, (weakPinPanel == nil || weakPinPanel?.isVisible == false && weakPinPanel?.contentView == nil) else {
                    fputs("FAIL: PinManager did not cleanly tear down PinPanel after closeAll\n", stderr)
                    return false
                }

                let menuCheckApp = AirSnipAppController(configURL: tempDir.appendingPathComponent("menu-icon-check.json"))
                let statusMenu = NSMenu(title: "iSnip")
                menuCheckApp.menuNeedsUpdate(statusMenu)
                let nonSeparatorItems = statusMenu.items.filter { !$0.isSeparatorItem }
                let missingMenuIcons = nonSeparatorItems.filter { $0.image == nil }.map(\.title)
                guard !nonSeparatorItems.isEmpty, missingMenuIcons.isEmpty else {
                    fputs("FAIL: Status menu items missing icon: \(missingMenuIcons)\n", stderr)
                    return false
                }

                // Optional Settings window snapshot dump when AIRSNIP_SMOKE_PREVIEW_DIR is active
                if let dirPath = ProcessInfo.processInfo.environment["AIRSNIP_SMOKE_PREVIEW_DIR"] {
                    let dirURL = URL(fileURLWithPath: dirPath)
                    try? FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
                    let dummyApp = AirSnipAppController(configURL: tempDir.appendingPathComponent("preview-config.json"))
                    func renderSettingsWindowSnapshot(
                        rootView: SettingsRootView,
                        appearance: NSAppearance.Name,
                        to outURL: URL
                    ) {
                        let win = NSWindow(
                            contentRect: NSRect(x: -5000, y: -5000, width: 880, height: 640),
                            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                            backing: .buffered,
                            defer: false
                        )
                        win.titleVisibility = .hidden
                        win.titlebarAppearsTransparent = true
                        let tb = NSToolbar(identifier: "preview.tb.\(UUID().uuidString)")
                        tb.showsBaselineSeparator = false
                        win.toolbar = tb
                        win.toolbarStyle = .unified
                        win.appearance = NSAppearance(named: appearance)
                        let host = NSHostingView(rootView: rootView)
                        host.frame = NSRect(x: 0, y: 0, width: 880, height: 640)
                        host.appearance = NSAppearance(named: appearance)
                        win.contentView = host
                        win.layoutIfNeeded()
                        host.layoutSubtreeIfNeeded()
                        let targetView = win.contentView?.superview ?? host
                        targetView.layoutSubtreeIfNeeded()
                        if let rep = targetView.bitmapImageRepForCachingDisplay(in: targetView.bounds) {
                            targetView.cacheDisplay(in: targetView.bounds, to: rep)
                            if let png = rep.representation(using: .png, properties: [:]) {
                                try? png.write(to: outURL)
                            }
                        }
                        win.orderOut(nil)
                    }

                    dummyApp.updateConfig { $0.language = .zhHans }
                    let tabsToDump: [(SettingsTab, String)] = [
                        (.general, "01_general.png"),
                        (.captureAndPin, "02_capture.png"),
                        (.toolbar, "03_toolbar.png"),
                        (.hotkeys, "04_hotkeys.png"),
                        (.editor, "05_editor.png"),
                        (.ocr, "06_ocr.png"),
                        (.about, "07_about.png"),
                    ]
                    for (tab, fileName) in tabsToDump {
                        renderSettingsWindowSnapshot(
                            rootView: SettingsRootView(app: dummyApp, initialTab: tab),
                            appearance: .aqua,
                            to: dirURL.appendingPathComponent(fileName)
                        )
                    }

                    // Dark appearance checks + Search filter + White (#FFFFFF) swatch preview contrast check
                    renderSettingsWindowSnapshot(
                        rootView: SettingsRootView(app: dummyApp, initialTab: .general),
                        appearance: .darkAqua,
                        to: dirURL.appendingPathComponent("01_general_dark.png")
                    )
                    renderSettingsWindowSnapshot(
                        rootView: SettingsRootView(app: dummyApp, initialTab: .about),
                        appearance: .darkAqua,
                        to: dirURL.appendingPathComponent("07_about_dark.png")
                    )
                    renderSettingsWindowSnapshot(
                        rootView: SettingsRootView(app: dummyApp, initialTab: .general, initialSearchQuery: "压缩"),
                        appearance: .aqua,
                        to: dirURL.appendingPathComponent("09_search.png")
                    )

                    dummyApp.updateConfig { $0.activeColorIndex = 0 } // #FFFFFF pure white swatch
                    renderSettingsWindowSnapshot(
                        rootView: SettingsRootView(app: dummyApp, initialTab: .editor),
                        appearance: .aqua,
                        to: dirURL.appendingPathComponent("05_editor_white_swatch.png")
                    )

                    // English UI verification snapshots
                    dummyApp.updateConfig {
                        $0.activeColorIndex = 1
                        $0.language = .en
                    }
                    renderSettingsWindowSnapshot(
                        rootView: SettingsRootView(app: dummyApp, initialTab: .general),
                        appearance: .aqua,
                        to: dirURL.appendingPathComponent("01_general_en.png")
                    )
                    renderSettingsWindowSnapshot(
                        rootView: SettingsRootView(app: dummyApp, initialTab: .hotkeys),
                        appearance: .aqua,
                        to: dirURL.appendingPathComponent("04_hotkeys_en.png")
                    )
                    renderSettingsWindowSnapshot(
                        rootView: SettingsRootView(app: dummyApp, initialTab: .about),
                        appearance: .darkAqua,
                        to: dirURL.appendingPathComponent("07_about_en_dark.png")
                    )
                    dummyApp.updateConfig { $0.language = .zhHans }
                    renderSettingsWindowSnapshot(
                        rootView: SettingsRootView(app: dummyApp, initialTab: .about, initialShowDingDingQR: true),
                        appearance: .aqua,
                        to: dirURL.appendingPathComponent("13_dingding_qr_modal.png")
                    )
                    renderSettingsWindowSnapshot(
                        rootView: SettingsRootView(app: dummyApp, initialTab: .general, initialShowDingDingQR: true),
                        appearance: .darkAqua,
                        to: dirURL.appendingPathComponent("13_dingding_qr_modal_dark.png")
                    )

                    let lsCtrl = LongshotSessionController(
                        screen: screen,
                        viewportTopDown: ASRect(x: 100, y: 100, width: 480, height: 320),
                        initialCrop: rawBuf,
                        config: defaultCfg,
                        autoStartScroll: false
                    )
                    let lsPreviewRoot = ZStack {
                        Color(white: 0.94)
                        LongshotControlBarView(controller: lsCtrl)
                            .padding(8)
                    }
                    let lsHost = NSHostingView(rootView: lsPreviewRoot)
                    lsHost.frame = NSRect(x: 0, y: 0, width: 548, height: 58)
                    lsHost.appearance = NSAppearance(named: .aqua)
                    let offWin = NSWindow(
                        contentRect: NSRect(x: -4000, y: -4000, width: 548, height: 58),
                        styleMask: [.borderless],
                        backing: .buffered,
                        defer: false
                    )
                    offWin.appearance = NSAppearance(named: .aqua)
                    offWin.contentView = lsHost
                    lsHost.layoutSubtreeIfNeeded()
                    if let rep = lsHost.bitmapImageRepForCachingDisplay(in: lsHost.bounds) {
                        lsHost.cacheDisplay(in: lsHost.bounds, to: rep)
                        if let png = rep.representation(using: .png, properties: [:]) {
                            try? png.write(to: dirURL.appendingPathComponent("08_longshot_bar.png"))
                        }
                    }
                    offWin.orderOut(nil)
                }

                return visibleAndPersistent && toolbarExactMatch && isolatedWindowOK && firstMouseOK && smartSaveImmediateOK && longshotSaveAndEditOK && !coordinator.hasVisibleWindows && ended
            }
            guard overlayOK else {
                fputs("FAIL: Overlay panel hidesOnDeactivate / accessory visibility check failed\n", stderr)
                return false
            }

            guard MainActor.assumeIsolated({ runCaptureStabilityChecks() }) else {
                fputs("FAIL: Capture stability regression checks failed\n", stderr)
                return false
            }

            print("[smoke] 8/8 验证屏幕录像 H.264 MP4 + HEVC MOV Alpha + 双声道实时混音 + 暂停时间轴归一化 + 动态 GIF 编码管线...")
            guard runHeadlessRecordingPipelineChecks(in: tempDir) else {
                fputs("FAIL: Screen recording pipeline smoke check failed\n", stderr)
                return false
            }
            print("smoke-test: ok (iSnip v\(UpdateChecker.currentVersion))")
            return true
        } catch {
            fputs("FAIL: Smoke test threw error: \(error)\n", stderr)
            return false
        }
    }
}
