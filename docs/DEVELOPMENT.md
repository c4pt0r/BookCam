# 开发说明

整个应用是一个 Swift 文件，不依赖 Xcode 工程，只需要 Command Line Tools（`xcode-select --install`）。

```sh
git clone https://github.com/c4pt0r/BookCam && cd BookCam

# 编译运行（开发时用；不打包，图标不显示）
swiftc -O Sources/BookCam/main.swift -o build/BookCam && ./build/BookCam

# 打包：双架构 BookCam.app，以及 dist/ 下的 .dmg、.zip 和 SHA256SUMS.txt
scripts/build-app.sh

# 无界面测试：英文 OCR、段落重排、中英文切换、生词标注
scripts/smoke-test.sh
```

## 目录结构

```
Sources/BookCam/main.swift   应用全部代码（AppKit、AVFoundation、Vision）
Resources/Info.plist         Bundle 信息模板（版本号由构建脚本填入）
Resources/vocab/             词表（由 scripts/build-vocab.py 从 KyleBing/english-vocabulary 生成）
scripts/build-app.sh         编译、生成图标、打包、临时签名（ad-hoc）
scripts/smoke-test.sh        冒烟测试
scripts/make-icon.swift      绘制应用图标（每个尺寸单独绘制）
scripts/release.sh           发布新版本
docs/                        README 用的图标和截图
```

## 命令行入口

```sh
BookCam --ocr-test a.jpg [b.jpg …]  # Apple OCR，多张图按顺序识别（模拟翻页，测试中英文切换）
BookCam --vocab-test page.txt       # 列出文本中的生词
BookCam --endpoint-test             # 测试设置里配置的接口
BookCam --translate-test page.txt   # 翻译一段文本
BookCam --select-test "word" [段落]  # 划词翻译：单词/短语给出语境释义，长句直接翻译
```

## 环境变量

| 变量 | 作用 |
| --- | --- |
| `BOOKCAM_CAMERA=IPEVO` | 用户没有手动选择摄像头时，优先使用名称包含该字符串的设备 |
| `BOOKCAM_DEMO=page.jpg` | 演示模式：用一张静态图片代替摄像头画面（README 截图就是这样拍的） |
| `BOOKCAM_DEBUG=1` | 输出 OCR 版面分析的调试信息 |
| `OPENAI_API_KEY` | 设置里没有填 Key 时使用 |

UserDefaults 可以通过命令行参数临时覆盖（不会保存），例如在临时项目里跑演示：

```sh
BOOKCAM_DEMO=page.jpg ./build/BookCam -project /tmp/demo -manualMode NO -bilingual YES
```

调试界面：`kill -USR1 <pid>` 会把窗口渲染到 `~/Library/Application Support/BookCam/.ui-snapshot.png`（工具栏控件渲染不出来，会显示成空白）。性能日志在同一目录的 `perf.log`。

## 实现要点

- **书页检测**：每 0.5 秒取一帧，用快速文字检测和图像分类判断画面里是否有书页，画面稳定后才做完整 OCR。
- **去重**：英文按单词三元组、中文按汉字三元组比较，和已保存的所有页面对比；拍得更清楚（识别出更多内容）时替换旧版本。
- **中英文判断**：先用上一页的语言识别。英文识别器遇到中文页会输出低置信度的乱码，以真实英文单词的比例判断，必要时改用中文识别。
- **版面重建**：拆分跨页、去掉页眉页码、按缩进和行长重新分段；倾斜页面先校正；目录页的页码按顺序和标题配对（单调动态规划），弯曲的书页上也能对齐。
- **模糊保护**：长行平均置信度低于 0.5 的画面不自动保存，2 秒后重试。
- **翻译**：按段编号 `[[n]]` 发送，每 2 段一块并行请求，先返回的先显示。调用 OpenAI 时用 `max_completion_tokens`，其他服务用 `max_tokens`；推理强度为「默认」时不发送该参数；会去掉 `<think>` 内容。

- **划词翻译**：右侧文本里用鼠标选中文字后弹出气泡（`PageTextView` 在 `mouseDown` 返回后检查选区）。只取正文颜色的文字，去掉生词释义和译文；所在段落一起发送作为语境。≤ 3 个词按「原形、音标、词性 / 本段意思 / 补充」格式解释，更长的直接翻译；单词另外显示本地词表的释义。结果按「选区 + 段落」缓存；翻页时关闭气泡。

## 版本发布

- 每次 push 到 main 或提交 PR，CI 会构建并跑冒烟测试，产物作为 Artifact 保留 14 天。
- 每天北京时间 02:00 自动构建，更新 `nightly` 预发布。
- 推送 `vX.Y.Z` 标签后构建、测试并发布 Release；标签必须和 `VERSION` 文件一致。

```sh
scripts/release.sh 0.2.0   # 更新 VERSION、提交、打标签并推送
```
