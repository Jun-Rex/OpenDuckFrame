# 小黄鸭 · 增强这个视频

Chrome 和 Edge 的本地测试扩展，独立于 Mac 客户端。只处理用户选中的网页视频，不会开启整窗采集、补帧或改变网站的清晰度档位。

1. 在独立测试配置中打开 `chrome://extensions` 或 `edge://extensions`。如允许加载本地扩展，在开发人员模式中选择「加载已解压的扩展程序」，选中包含本文件和 `manifest.json` 的目录。
2. 播放一段公开、未加密的视频。让页面中只有一个可见的视频在播放，点按工具栏的小黄鸭。
3. 再点一次恢复原画。切换标签或离开播放页会停止，返回后要重新选择。网站换用新的播放器时也要重新选择。

| 标记 | 含义 |
| --- | --- |
| HD | 正在用 Lanczos 放大，最多为原视频宽高的两倍。 |
| ON | 正在轻度锐化。原尺寸、原生控件、内嵌字幕或视频元素全屏时可使用此模式。 |
| … | 等待所选视频恢复播放或重新可见。点按可以停止等待。 |
| ? | 先播放可见的视频，或在播放器更换后重新选择。 |
| 2+ | 暂停其他正在播放的视频后重试。 |
| ! | 此视频或页面无法增强。保留原画。 |

## How it works

Load this directory as an unpacked extension in a separate Chrome or Edge test profile. Start one visible video, then click **Enhance this video** in the toolbar. Click again to stop. The extension chooses between two-pass Lanczos 3 upscaling (HD) and mild sharpening (ON) based on the player size and controls. It does not change playback, sound, stream quality or frame rate. It does not require the Mac app.

The extension uses only `activeTab` and `scripting`. It injects on a toolbar action in the top document, reads the selected video locally and sends only status to its worker. It stores no browsing history or video and makes no network requests. Use secure pages with origin-clean HTML video. Embedded frames, DRM, camera/media streams and picture-in-picture are outside this preview. A site filter, overlay or unusual layout may prevent enhancement. No browser tab or window capture is used.

Resizing, fullscreen and source changes on the same video keep the selection. On the same document, URL changes between YouTube watch pages or Bilibili video pages can also retain the same video. A different player, a different document, an unrelated route, competing visible playback or switching tabs ends the selection. Click again to choose the next player.

## Local regression

From the repository root with Node.js, Playwright, pngjs and FFmpeg with libx264 available, run `node Scripts/test_browser_video.cjs`. It uses a temporary profile, loopback fixtures and the browser's extension action. Use a recent Chrome for Testing with the DevTools extension action API, or set `ODF_TEST_BROWSER` to an Edge executable. Set `ODF_HEADED=1` for a visible test window or `ODF_EXTENSION` to test an extracted package. Tests cover browser rendering and selection, without measuring physical display FPS.
