# NReader

一款基于 Flutter 构建的现代化跨平台阅读器，支持**小说、漫画、有声书**与本地电子书，兼容 [Legado](https://github.com/gedoor/legado) 书源生态，并内置 **AI 智能找书、自动生成书源与 Cloudflare Workers 云同步**。免费、开源、无广告。

> 基于上游 [bennytsai1234/night-reader](https://github.com/bennytsai1234/night-reader) 持续演进，面向简体中文体验、AI 辅助阅读、全平台构建与现代化视觉交互深度定制。

<p align="center">
  <a href="https://github.com/kiseding/Night-Reader/actions/workflows/android-release.yml"><b>Android APK</b></a>
  &nbsp;·&nbsp;
  <a href="https://github.com/kiseding/Night-Reader/actions/workflows/ios-ipa.yml"><b>iOS IPA</b></a>
  &nbsp;·&nbsp;
  <a href="https://github.com/kiseding/Night-Reader/actions/workflows/build-harmonyos-online.yml"><b>HarmonyOS HAP</b></a>
  &nbsp;·&nbsp;
  <a href="CHANGELOG.md">更新日志</a>
  &nbsp;·&nbsp;
  <a href="PRIVACY.md">隐私说明</a>
</p>

---

## 核心特性

### 1. 全品类阅读体验
- **小说阅读**：支持仿真/平移/上下滚动等多种翻页模式、舒适排版预设、多套日/夜间与纯黑配色、插图显示、正序/倒序章节目录记忆、书签与划线批注、TTS 语音朗读与定时停止。
- **漫画阅读**：流畅条漫纵向滚动、双指缩放、自动预加载，支持本地 `CBZ` / `ZIP` / 图片文件夹导入；内置按需 WebView 动态渲染引擎，兼容前端 JS 解密类漫画站。
- **有声书播放**：支持后台播放、系统媒体通知控制、断点续听与分集缓存下载。
- **本地书籍**：支持导入 `TXT`、`EPUB`、`CBZ`、`ZIP`，自动分章解析，离线可用。

### 2. AI 找书与自动生成书源
- **多会话 AI 助手**：支持独立会话列表、新建/切换/删除会话、上下文长度设置（默认 `128K`）与超出上限自动压缩、思考等级（自动/低/中/高）与工具调用过程折叠展示。
- **可控的找书流程**：支持按小说 / 漫画 / 有声书切换检索，核对可阅读章节后呈现结果卡片，由用户手动选择 **加入源 / 加入书架 / 直接阅读**。
- **一键加入书源**：复用检索阶段已获取的站点页面，并发分析站点结构与交叉验证，自动生成兼容 Legado 规则的书源（支持静态页面与按需 WebView 渲染）并启用；遇到 Cloudflare 等人机校验时可弹窗在应用内 WebView 手动通过。
- **灵活的模型与搜索配置**：支持任意 OpenAI 兼容接口（自定义 Base URL / API Key / 模型名），跨站搜索初始关闭。选「默认」可在自定义 HTTPS 服务或聚合网关使用 API 自带搜索，自动匹配搜索协议；服务须支持联网搜索并返回结构化来源。选 Bing、SearXNG 或 Tavily 时，支持的官方 DeepSeek 和 OpenAI 端点优先用 API 搜索，失败或无结果时回退到所选引擎。聚合网关直接使用所选独立引擎。密钥仅保存在本机安全存储区。

### 3. 书源生态与个人云同步
- **Legado 兼容**：完整兼容 Legado 书源导入（链接 / 文件 / 剪贴板 / 二维码）、书源分组管理、批量校验与备份还原。
- **多端云同步**：支持自建 **Cloudflare Workers + D1** 同步服务（详见 [workers/](workers/)），同步书架、阅读进度、书源、书签、批注与阅读统计；同时也支持 WebDAV 与本地备份导入导出。

### 4. 现代化视觉与顺滑交互
- **毛玻璃视觉体系**：顶部标题栏、底部悬浮导航岛与 AI 悬浮输入区统一采用磨砂玻璃质感，支持在设置中自由调节界面质感与色彩主题。
- **极速响应**：移除冗余首帧阻塞与逐帧排队延迟，页面切换与打开书籍即刻加载，保留干脆利落的原生转场。

---

## 平台与获取方式

本项目通过 GitHub Actions 自动构建三端产物：

| 平台 | 产物格式 | 构建工作流 | 说明 |
| :--- | :--- | :--- | :--- |
| **Android** | `arm64-v8a` `.apk` | [Android APK](.github/workflows/android-release.yml) | 直接下载安装 |
| **iOS** | 未签名 `.ipa` | [iOS IPA](.github/workflows/ios-ipa.yml) | 使用 AltStore / Sideloadly / 自签证书安装 |
| **HarmonyOS** | 未签名 `.hap` | [HarmonyOS HAP](.github/workflows/build-harmonyos-online.yml) | 基于 Flutter OHOS 构建，签名后安装 |

---

## 快速开始（开发者）

### 环境要求
- Flutter `3.47+`（Dart `3.13+`）
- JDK 17 & Android SDK（构建 Android）
- Xcode（构建 iOS）

### 本地运行
```bash
git clone https://github.com/kiseding/Night-Reader.git
cd Night-Reader
flutter pub get
flutter run
```

> 调试版包名为 `com.inkpage.reader.debug`，可与正式版 `com.inkpage.reader` 共存。

### 常用命令
```bash
# 静态分析
flutter analyze

# 运行单元测试
flutter test

# 数据库代码生成（修改 Drift 表结构或 DAO 后执行）
dart run build_runner build --delete-conflicting-outputs

# 本地构建 Android 调试包
flutter build apk --debug
```

---

## 自建 Cloudflare Workers 同步服务

项目内置轻量化同步服务端（位于 `workers/`），可部署到 Cloudflare Workers 免费额度：
- 支持账号口令鉴权与多设备增量同步
- 仅在 `workers/` 目录发生变更时触发自动部署工作流（[deploy-workers.yml](.github/workflows/deploy-workers.yml)）

---

## 致谢与许可

- 感谢上游项目 [Night-Reader](https://github.com/bennytsai1234/night-reader) 奠定的优秀架构基础。
- 书源规则体系兼容 [Legado](https://github.com/gedoor/legado)。
- 请遵守当地法律法规，仅用于合法来源的个人阅读与学习研究。
