<p align="center"><img src="docs/icon.png" width="128" alt="BookCam"></p>

<h1 align="center">BookCam</h1>

<p align="center">把书放到文档摄像头下面，BookCam 自动识别书页：英文书逐段翻译成中文并标出四级以上生词，中文书直接识别成文字。</p>

<p align="center">
  <a href="https://github.com/c4pt0r/BookCam/actions/workflows/ci.yml"><img src="https://github.com/c4pt0r/BookCam/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <a href="https://github.com/c4pt0r/BookCam/releases/latest"><img src="https://img.shields.io/github/v/release/c4pt0r/BookCam?label=下载" alt="Release"></a>
  <img src="https://img.shields.io/badge/macOS-14%2B-blue" alt="macOS 14+">
  <img src="https://img.shields.io/badge/license-MIT-green" alt="MIT">
</p>

---

## 功能

- **实时画面**：左侧显示摄像头画面，检测到的文字区域会实时框出来。
- **自动识别**：画面稳定后自动 OCR 并保存。同一页拍到多次只保存一份，拍得更清楚时会替换旧版本。
- **中英文自动识别**：自动判断书页是英文还是中文。英文书会翻译并标注生词；中文书只识别文字，不翻译，行与行之间也不会多出空格。
- **两种 OCR 引擎**：
  - **Apple Vision**：本地运行、免费，约 0.6 秒一页。会自动拆分跨页（左右两页）、去掉页眉和页码、重新拼接段落。
  - **AI OCR**：任何兼容 OpenAI 接口的视觉模型。跨页时左右两页并行识别。
- **逐段双语对照**：类似「沉浸式翻译」，英文段落下面紧跟中文译文。翻译分块并行，先翻完的段落先显示。
- **生词标注**：按六级、考研、托福、SAT 和超纲分色高亮，并在词旁上标简短释义，鼠标悬停可看完整释义。会自动排除人名、地名和简单派生词。
- **手动 / 自动模式**：识别和翻译都可以单独设为手动，点按钮才执行。
- **锁定本页**（⌘K）：想在某一页多停留时锁定它，识别会立刻切换为手动，新拍的页面照常保存，但不会顶替当前显示。
- **项目管理**：每本书是一个文件夹，可以新建，也可以打开已有文件夹继续读。书页以图片加文本的形式保存，同时自动生成 `book.md`（原文）、`book.zh.md`（译文）和 `book.bilingual.md`（双语）。
- **摄像头选择**：工具栏下拉选择，会记住你的选择，支持热插拔。
- **提示音**：保存新页 Glass，替换为更清晰的版本 Pop，手动识别但这页已存过 Tink，画面模糊或文字太少没有保存 Funk。可在「显示 → 提示音」关闭。
- **其他**：一键复制、字号调节、右侧面板宽度可拖动。

## 下载安装

到 [Releases](https://github.com/c4pt0r/BookCam/releases/latest) 下载 `BookCam-x.y.z.dmg`，打开后把 BookCam 拖进「应用程序」。安装包同时支持 Apple Silicon 和 Intel，需要 macOS 14 或更高版本。

> 应用没有经过 Apple 公证，第一次打开会被系统拦下，用下面任一方法放行（只需要做一次）：
>
> - **系统设置**：先双击打开一次 BookCam，在弹出的提示里点「完成」；然后打开「系统设置 → 隐私与安全性」，在页面底部点 **仍要打开**，输入密码确认。
> - **终端**：
>
>   ```sh
>   /usr/bin/xattr -dr com.apple.quarantine /Applications/BookCam.app
>   ```
>
> macOS 15 及以上版本在 Finder 里「右键 → 打开」已经不能放行，请用上面的方法。第一次使用摄像头时系统会请求权限，之后可以在「隐私与安全性 → 摄像头」里修改。

想试用最新开发版，可以下载 [Nightly](https://github.com/c4pt0r/BookCam/releases/tag/nightly)，它每天自动构建一次。

## 使用

1. 接上文档摄像头（或使用 Mac 自带摄像头、iPhone 连续互通相机），在工具栏选择摄像头。
2. 把书摊开放在镜头下面。画面稳定后会自动识别并保存，听到提示音就可以翻页。
3. 右侧会显示原文和译文。点击 ◀ ▶ 翻看已保存的页面，点「复制」可以复制当前页。

| 快捷键 | 功能 |
| --- | --- |
| 空格 / ⌘R | 识别本页 |
| ⌘T | 翻译本页 |
| ⌘K | 锁定 / 解锁本页 |
| ⌘[ ⌘] ⌘L | 上一页 / 下一页 / 最新一页 |
| ⌘2 / ⌘3 | 标注生词 / 显示译文 |
| ⇧⌘C | 复制全部 |
| ⌘N / ⌘O | 新建项目 / 打开项目 |
| ⌘, | 设置 |

## 设置模型

在「设置」（⌘,）里可以分别配置 **OCR** 和 **翻译** 两个接口，二者都兼容 OpenAI 的 `/v1/chat/completions` 格式：

| 预设 | Base URL | 说明 |
| --- | --- | --- |
| OpenAI | `https://api.openai.com/v1` | 填 API Key 即可，可以点按钮拉取模型列表 |
| 本地 AI | `http://localhost:8080/v1` | vLLM、llama.cpp、Ollama（`http://localhost:11434/v1`）、LM Studio 等 |
| 自定义 | 任意 | OpenRouter、DeepSeek、通义千问等兼容服务 |

- OCR 引擎选 Apple Vision 时完全在本地运行，不需要任何 Key。翻译需要配置一个模型。
- API Key 保存在 `~/Library/Application Support/BookCam/keys.json`，权限为 600。也可以通过环境变量 `OPENAI_API_KEY` 提供。
- 调用 OpenAI 时使用 `max_completion_tokens` 参数，其他服务使用 `max_tokens`。推理强度为「默认」时不发送这个参数。
- 用作 AI OCR 的本地模型需要支持图像输入，例如 llama.cpp 需要加载 mmproj。

## 从源码构建

整个应用是一个 Swift 文件，不依赖 Xcode 工程，只需要 Command Line Tools：

```sh
git clone https://github.com/c4pt0r/BookCam && cd BookCam

# 开发：直接编译运行
swiftc -O Sources/BookCam/main.swift -o build/BookCam && ./build/BookCam

# 打包：生成双架构的 BookCam.app，以及 dist/ 下的 .dmg 和 .zip
scripts/build-app.sh
scripts/smoke-test.sh          # 无界面测试：OCR、段落重排、生词标注
```

命令行测试入口：

```sh
BookCam --ocr-test page.jpg        # 用 Apple OCR 识别一张图片
BookCam --vocab-test page.txt      # 列出文本中的生词
BookCam --endpoint-test            # 测试设置中的接口
BookCam --translate-test page.txt  # 翻译一段文本
```

可选环境变量：`BOOKCAM_CAMERA=IPEVO` 表示在没有手动选择摄像头时，优先使用名称包含该字符串的设备。

### 目录结构

```
Sources/BookCam/main.swift   应用全部代码（AppKit、AVFoundation、Vision）
Resources/Info.plist         Bundle 信息模板（版本号由构建脚本填入）
Resources/vocab/             词表（由 scripts/build-vocab.py 生成）
scripts/build-app.sh         编译、打包、签名，生成 dmg 和 zip
scripts/smoke-test.sh        冒烟测试
scripts/make-icon.swift      生成应用图标
scripts/release.sh           发布新版本
```

## CI 与版本发布

- **CI**（`.github/workflows/ci.yml`）：每次 push 到 main 或提交 PR 时，构建并跑冒烟测试，产物作为 Artifact 保留 14 天。
- **Daily**：每天北京时间 02:00 自动构建，并更新 [`nightly`](https://github.com/c4pt0r/BookCam/releases/tag/nightly) 预发布，版本号形如 `0.1.0-nightly.20261207`。也可以在 Actions 页面手动触发。
- **Release**（`.github/workflows/release.yml`）：推送 `vX.Y.Z` 标签后，CI 会先检查标签与 `VERSION` 文件是否一致，然后构建、测试，并发布带 dmg、zip 和 SHA256 校验文件的 Release，更新说明从 git log 自动生成。

发布新版本：

```sh
scripts/release.sh 0.2.0   # 更新 VERSION、提交、打 v0.2.0 标签并推送
```

版本号遵循 [语义化版本](https://semver.org/lang/zh-CN/)。App 内显示的版本是 `CFBundleShortVersionString`，构建号 `CFBundleVersion` 取自 git 提交数。

## 数据存放位置

| 内容 | 路径 |
| --- | --- |
| 默认项目 | `~/Documents/BookCam/我的书` |
| API Key、性能日志 | `~/Library/Application Support/BookCam/` |
| 偏好设置 | `defaults read io.github.c4pt0r.BookCam` |

## 许可

[MIT](LICENSE)。词表来自 [KyleBing/english-vocabulary](https://github.com/KyleBing/english-vocabulary)（BSD-3-Clause），详见 [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md)。
