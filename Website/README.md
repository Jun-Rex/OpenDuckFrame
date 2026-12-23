# OpenDuckFrame 旧版官网页面

> 留档用。页面里的下载链接和 MIT 说明只对应 0.8.2 及更早版本。现在的官网是 [openduckframe.cn](https://openduckframe.cn/)，当前许可见 [LICENSE](../LICENSE)。

OpenDuckFrame（开源小鸭）的静态产品页，介绍 Mac 实时补帧、超分和本地播放。

产品源码、构建说明、隐私政策和反馈入口：
[Jun-Rex/OpenDuckFrame](https://github.com/Jun-Rex/OpenDuckFrame)。

## 本地预览

直接用浏览器打开 `index.html`，无需安装依赖或构建。也可以运行：

```sh
python3 -m http.server 4178 --bind 127.0.0.1
```

然后访问 `http://127.0.0.1:4178`。

## 内容与资源

- `index.html`：页面结构与默认中文内容。
- `main.js`：品牌配置、中英文文案、主题切换和补帧原理示意动画。
- `styles.css`：桌面与移动端样式。
- `assets/openduckframe-icon.png`：成品应用图标。
- `assets/openduckframe-library-v2.webp`：v0.1.0 应用技术库实机截图。

首页按钮下载个人仓库最新 Release 的 DMG。社区版未经过 Apple 公证，页面明确标注首次打开可能被拦截。
补帧动画标明为原理示意，不代表实测帧率。系统要求和功能范围以产品源码与公开说明为准。
