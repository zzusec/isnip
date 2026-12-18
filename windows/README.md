# iSnip for Windows 11

基于原生 **.NET 8 + WPF + Win32 / DWM + Windows.Media.Ocr + WASAPI** 构建的 Windows 11 版 iSnip，零 Electron/WebView 依赖，对标 macOS 版全功能特性：

- 零抖动跨多显示器冻结抓屏、`11×11` 光学放大镜与 `#HEX` / `RGB` 取色（`Alt+A`）
- 独立窗体无遮挡截图（`Alt+S` 或未框选按 `Space`，`Tab` 穿透叠放窗口），自动裁除 Windows 11 阴影并保留圆角
- 内置 `pngquant + oxipng` 双引擎智能无损压缩（复制/保存双链路 0ms 瞬时输出 + 后台原子精压）
- 10 种矢量标注 + 100 步撤销重做 + 静默直存 Downloads
- 自动平滑滚屏页面长截图（`Alt+D` / `S`，自动剥离固定页眉页脚、触底自动停止、三档速度、`Ctrl+Z` 分段回退）
- 原生 MP4 (H.264 硬件加速) 与循环 GIF 屏幕录像（`Alt+V` / `V`，支持 WASAPI Loopback 系统音 + 麦克风软限幅混音、鼠标点击高亮波纹、3 秒倒计时）
- 置顶贴图（`F3` / `Ctrl+F3`，滚轮缩放、`Ctrl+滚轮` 透明度、`Space` 原地补画、`T` 识字、鼠标穿透）
- 端侧离线 `Windows.Media.Ocr` 多语种识字 + `ZXing.Net` 离线二维码识别 + 无侵入 UIA 划词翻译与 OCR 双栏翻译

## Windows 11 本地构建与打包

需要 **Windows 11** 与 **.NET 8 SDK**（可通过 `winget install Microsoft.DotNet.SDK.8` 安装）：

```powershell
cd windows
powershell -ExecutionPolicy Bypass -File scripts\build-windows.ps1
```

产物输出在 `windows\dist\`：
- `windows\dist\iSnip-win-x64\iSnip.exe`（单文件自包含绿色版 + `Helpers\pngquant.exe`、`Helpers\oxipng.exe`）
- `windows\dist\isnip-windows-x64-v0.3.22.zip` 与 `.sha256`
