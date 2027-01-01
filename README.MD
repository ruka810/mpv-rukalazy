# mpv-rukalazy

> 基于 [hooke007/mpv_PlayKit](https://github.com/hooke007/mpv_PlayKit) 深度定制的 Windows mpv 懒人包。
> 开箱即用，重点增强了 **Bilibili / YouTube 网页播放、分域名代理、实时字幕、弹幕、直播与画面补帧**。

本项目是 [mpv](https://github.com/mpv-player/mpv) 的便携配置集合。把整个文件夹复制到任意盘符、任意目录即可运行，配置、字体、脚本、着色器都跟随目录，不写注册表（除非你主动运行注册脚本）。

**适用环境**：Windows 10 / 11 64 位；DX12 补帧/超分兼容主流显卡，RTX TensorRT 补帧与 Whisper 的 CUDA 加速需要 NVIDIA 显卡（无 N 卡可用 CPU 运行 Whisper，速度较慢）。

- **详细安装与配置教程：[docs/使用教程.md](docs/使用教程.md)**
- **下载**：[标准完整包（最新发布）](https://github.com/ruka810/mpv-rukalazy/releases/latest) · [NVIDIA DLC（可选）](#下载与安装)

> **仓库与 Release 分层说明**：Git 仓库只跟踪源码、配置、脚本、工具、着色器、字体与文档（不含 `mpv.exe`、`yt-dlp.exe`、`Lib/`、`vs-plugins/`、CUDA 运行库、显卡 `.engine` 缓存等二进制大文件）。**只克隆仓库不能直接运行**，首次使用请从 Releases 下载压缩包；已有完整包时可直接用仓库源码覆盖更新脚本与配置。

---

## 三步开始

1. **下载解压**：到 [最新发布页](https://github.com/ruka810/mpv-rukalazy/releases/latest)，在「Assets（资产）」中下载标准版 `mpv-rukalazy-vX.Y.Z.7z`（单文件，无需分卷），用 7-Zip 解压到可写目录。
2. **安装 ffmpeg**：加入系统 `PATH`（包内不含）。
3. **按需注册**：文件关联双击 `installer\mpv-register.bat`；要 Cookie 桥 / 浏览器投递再运行对应的 `.ps1`。

> **代理说明**：已升级为**分域名自动路由**——**B 站无需开启 Clash/代理即可直接播放与浏览器跳转**；仅 YouTube / Twitch / X 等海外站点自动走 `portable_config/script-opts.conf` 中配置的代理端口（默认 `127.0.0.1:10809`）。

---

## 界面预览

B 站视频：弹幕 + uosc 控制栏 + 字幕轨道。

![B 站弹幕与控制栏](docs/images/main.png)

| 右键菜单 | 弹幕设置（`Ctrl+d`） |
| --- | --- |
| ![右键菜单](docs/images/menu.png) | ![弹幕设置](docs/images/danmaku-settings.png) |

---

## 功能一览

### 播放与界面

| 功能 | 说明 |
| --- | --- |
| 便携配置 | 全部配置位于 `portable_config/`，换盘、换机器不影响 |
| uosc 深度定制 | 集成弹幕、字幕颜色、播放模式（顺序/单曲/乱序/列表循环）、纯净模式、窗口置顶、直播画质等入口 |
| 精确跳转与缩略图 | 进度条/快捷键精确按目标时间定位，打开本地视频自动预热缩略图引擎，拖动响应更流畅 |
| 字幕颜色面板 | 控制栏一键调色，支持实时预览条、常用颜色收藏夹、一键重置与剪贴板色号粘贴；通过 `saved-props.json` 持久保存（不改写 `mpv.conf`） |
| 右键菜单智能提示 | Win11 圆角深色悬浮提示（支持鼠标与键盘导航、就近弹性换行防遮挡），结构化展示每个 VF 滤镜与着色器的推荐标签、适用场景、开销与触发条件 |
| 输入法位置修复 | 收藏夹备注采用原生暗色输入框；uosc 搜索框与直播弹幕框同步 Windows 输入法候选框到光标位置 |
| 嵌入式歌词 | 自动读取内嵌 LRC/纯文本歌词，支持双语同时间戳合并与 `[Chorus]` 标记保留 |
| 窗口尺寸 OSD | `Ctrl+Shift+方向键` 微调窗口并显示像素尺寸；`Alt+1~4` 按屏幕面积缩放 |
| 文件关联与多模式 | `installer/mpv-register.bat` 一键注册；另有纯净/测试/跑分启动脚本与一键配置备份 |

### Bilibili

| 功能 | 快捷键 | 说明 |
| --- | --- | --- |
| 视频/直播弹幕 | `d` | 自动匹配 cid，支持 CDN 直链与网页地址，底部/顶部/滚动弹幕全区域显示；再按关闭 |
| 弹幕设置 | `Ctrl+d` | 透明度、显示区域、字号，调整即时生效并保存在 `portable_config/bilibili_danmaku_state.conf` |
| 弹幕字号 | `Shift+↑ / Shift+↓` | 每次 ±10% |
| 发送弹幕（视频/直播） | `b` | 需登录态（Chrome Cookie 桥），原生深色悬浮输入条（输入法跟手），视频弹幕支持选位置/颜色与即时上屏 |
| 实时字幕 | `q` | **B 站 AI 字幕优先**，没有 AI 字幕时回退到本地 Whisper；再按关闭并释放后台会话 |
| 实时翻译 | `w` | 三态切换：**关闭 → 双语（原文+译文）→ 仅译文**；默认微软翻译直连，右键「字幕翻译」可切换 Google / AI，仅翻译非中文字幕；也支持当前选中的本地外挂字幕 srt/ass/ssa/vtt |
| 播放列表与收藏 | `v` / `[` / `]` | 播放列表与收藏夹分页管理，支持备注编辑、上一个/下一个切换 |
| 剪贴板播放 | `Ctrl+v` / `Ctrl+Shift+v` | 仅播放当前分 P / 展开整个合集 |
| 直播画质与线路 | 右键菜单 | 支持 B 站/YouTube 直播与点播画质/编码/协议筛选与自动 DVR 探测 |
| 直播进度同步/刷新 | `F5` / `Ctrl+F5` | 对齐直播边缘 / 刷新断流媒体（自动还原原始网页地址与滤镜状态） |
| 浏览器「在 mpv 播放」 | [见教程](docs/使用教程.md#4-浏览器在-mpv-播放可选) | 油猴脚本 + 本地桥，**无需开代理即可直连投递**到新 mpv 窗口并自动带弹幕 |

### YouTube 与其他网页视频

- **分域名智能代理路由（[proxy_router.lua](portable_config/scripts/proxy_router.lua)）**：B 站与国内直连站点不走代理，YouTube / Twitch / X 等海外站点自动启用代理并在端口不通时 OSD 提醒。
- 内置 `yt-dlp.exe` 与 `deno.exe`；**网页跳转慢或打不开时，复制链接在 mpv 里按 `Ctrl+v` 粘贴播放更快**（合集用 `Ctrl+Shift+v`）。
- **Chrome Cookie 桥**：由 Chrome 扩展经本机命名管道读取登录态 cookies，供会员内容、B 站 AI 字幕、直播弹幕发送等使用；仅本机使用，不上传。
- YouTube Mix / Radio 播放列表自动按页队列展开（25 条），不影响普通播放列表。

### 画面增强（滤镜与着色器）

着色器与 VF 滤镜子菜单支持**点击后保持展开并即时刷新状态**，按当前片源与显示尺寸自动标注 **`生效中` / `待机` / `不可用（置灰）`**，同时给出中文 OSD 反馈：

- **GLSL 着色器**（`Ctrl+1` ~ `Ctrl+0`，`Ctrl+\`` 清空）：
  - **同类超分自动互斥替换**（`Ani4Kv2` / `AniSD` / `FSRCNNX` / `NNEDI3` / `A4K_放大` / `k7 Anime` / `k7 Anime_DT`），避免重复叠加失效或显存暴涨；`A4K_重建` 可自由叠加并自动排在超分之前以节省算力。
  - **触发条件**：2 倍超分着色器在**画面放大超过 1.2 倍**时自动触发（如 720p/480p 在 1080p 屏，或 1080p 在 2K/4K 屏）；当前未达倍率时允许提前勾选为「待机」，拉大窗口或全屏后自动生效。1:1 原尺寸播放时，`A4K_重建` 与 `自适应锐化lite RT` 会立刻生效。
- **VapourSynth 补帧与 AI 超分**（`!` ~ `&`，`~` 清空，再点已启用项可直接关闭）：
  - **标准版自带**：`MVTools_快速`（CPU）、`RIFE_DX12` / `DRBA_DX12` / `UAI_DX12`（DirectML/DX12，兼容 A/I/N 卡）。
  - **可选 N 卡扩展包（`DLC-vsNV`）**：额外解锁 `RIFE_RTX` / `DRBA_RTX` / `UAI_RTX`（CUDA + TensorRT 加速）。
  - **门槛自动拦截**：补帧仅支持 `≤32fps` 片源，UAI 仅支持 `≤1200p` 片源；超限或未安装 `DLC-vsNV` 时自动置灰并拦截无效挂载，避免卡顿或污染保存配置。

| 常见场景 | 推荐选择 | 说明 |
| --- | --- | --- |
| 日常全片源轻度提锐 | `POSTKERNEL: QCOM_主缩放锐化 RT`（默认） | 开销极低，画面放大（大于原尺寸）时自动生效 |
| 1080p 屏看 1080p 糊番 / 原尺寸提锐 | `MAIN: A4K_重建` / `SCALED: 自适应锐化lite RT` | 不依赖放大倍率，1:1 原尺寸立刻生效 |
| 现代动漫放大（720p→1080p 或 1080p→2K/4K） | `LUMA: Ani4Kv2` 或 `MAIN: k7 Anime_DT` | 前者中负载保真，后者对流媒体偏糊番更利落 |
| 老番 / ≤480p 低清动漫 | `LUMA: AniSD` 或 `UAI_DX12` / `UAI_RTX` | `AniSD` 实时轻量 2 倍超分；`UAI` 离线级提质但高负载 |
| 三次元实拍影视 / 泛用片源 | `LUMA: FSRCNNX` 或 `LUMA: NNEDI3` | 自然清晰不过度风格化，`NNEDI3` 抗锯齿极佳 |
| 24/30fps 动漫或电影补帧 | `DRBA_RTX`（有 DLC 的 N 卡） / `DRBA_DX12` / `MVTools_快速` | DRBA 过渡更稳鬼影更少；核显/老机选 MVTools |

### 截图与片段导出

| 快捷键 | 功能 | 说明 |
| --- | --- | --- |
| `Ctrl+s` | 原始画面截图 | mpv 秒存当前解码帧（源分辨率，不含字幕/着色器；支持本地、在线视频与补帧后画面） |
| `Ctrl+Shift+S` | 渲染截图（离线着色器） | 仅本地视频；后台调用 `ffmpeg + libplacebo` 离线渲染当前帧，**不受窗口大小/全屏限制**（开超分直接输出 2 倍分辨率图，不支持补帧 VF） |
| `I` / `O` | 快速片段截取 | 输入端精准寻址，MP4/MKV 内嵌与外挂字幕同步，导出期间右上角显示实时进度卡片 |
| `Ctrl+Shift+i` / `Ctrl+Shift+o` | 渲染导出片段（带 VF / 着色器） | 自动按超分着色器输出 2 倍分辨率、跳过原尺寸无效 QCOM；导出期间右上角常驻 **ASS 进度卡片**（阶段、进度条、百分比、帧数/倍速与预计剩余时间） |

---

## 下载与安装

### 1. 选择并下载 Release 压缩包

首次使用下载**标准完整包**即可。主包随版本更新，NVIDIA DLC 单独下载，可随主包升级继续使用。

| 下载项 | 下载链接 | 体积 | 说明 |
| --- | --- | --- | --- |
| **标准完整包（推荐）** | [最新发布页](https://github.com/ruka810/mpv-rukalazy/releases/latest) → `mpv-rukalazy-vX.Y.Z.7z` | 以发布页为准 | 单文件，包含 mpv、uosc、B 站 / YouTube 播放、分域名代理、弹幕收发、AI 字幕 / Whisper 桥、字幕翻译、着色器、Cookie 桥、一键更新，以及 MVTools 和 DX12 版 RIFE / DRBA / UAI（含 ONNX 模型，兼容 AMD / Intel / NVIDIA）。 |
| 轻量版（可选） | 发布页如有 `mpv-rukalazy-vX.Y.Z-lite.7z` 可按需下载 | 以发布页为准 | 单文件，不含补帧与超分的 ONNX 模型，适合以日常播放为主的用户。 |
| **NVIDIA 扩展包 `DLC-vsNV`（可选，固定资源）** | [第 1 卷 `.001`](https://github.com/ruka810/mpv-rukalazy/releases/download/v2.2.0/mpv-rukalazy-v2.2.0-DLC-vsNV.7z.001) + [第 2 卷 `.002`](https://github.com/ruka810/mpv-rukalazy/releases/download/v2.2.0/mpv-rukalazy-v2.2.0-DLC-vsNV.7z.002) | 1.86 GiB + 648.4 MiB | **需要使用 `RIFE_RTX` / `DRBA_RTX` / `UAI_RTX` 的 NVIDIA 用户才需下载。** 两卷都要下载，文件名中的 `v2.2.0` 是 DLC 自己的版本号。 |

- **标准包**：用 [7-Zip](https://www.7-zip.org/) 解压到普通可写目录，例如 `D:\mpv-rukalazy\`。避免放在 `C:\Program Files` 或 OneDrive 同步目录，以免影响缓存和日志写入。
- **DLC**：把 `.001` 和 `.002` 放在同一目录，用 7-Zip 从 `.001` 解压，把其中的 `vs-plugins` 合并到 `mpv.exe` 所在目录。使用标准包自带的 DX12 滤镜无需安装 DLC。

> **已安装的用户**：平时通过 mpv 右键菜单「关于 → 一键更新」升级；已有 DLC 无需重复下载。

### 2. 安装必需依赖：ffmpeg

ffmpeg **不在压缩包内**，请自行安装并加入 `PATH`：

1. 下载 Windows 版 ffmpeg：<https://www.gyan.dev/ffmpeg/builds/>（选 `release-essentials`）。
2. 解压后把 `bin` 目录加入系统环境变量 `PATH`。
3. 命令行执行 `ffmpeg -version` 能输出版本即成功。

用途：Whisper 音频采集、片段导出、VSPipe 渲染等。

### 3. 首次运行

双击 `mpv.exe` 就能播放（拖入视频文件也可以）。第一次启动会自动生成 `portable_config/_cache/` 等运行时目录，属正常现象。

### 4. 注册（建议至少做第 1 项）

mpv 本身是绿色的，不做注册也能播放本地文件。但下面三项会把**当前文件夹的绝对路径**写进注册表，换取系统集成；换目录或复制到别的电脑后必须重跑：

| 脚本 | 作用 | 是否需要管理员 |
| --- | --- | --- |
| `installer\mpv-register.bat` | 文件关联：双击视频/音频默认用 mpv 打开，右键「使用 mpv 播放」。取消用 `installer\mpv-unregister.bat` | 是（会弹 UAC） |
| `portable_config\tools\install_bridge_scheme.ps1` | 注册 `bilibili-mpv://` 协议，浏览器投递按钮才能唤醒 mpv | 否 |
| `portable_config\tools\chrome_cookie_bridge\install_native_host.ps1` | 注册 Chrome 原生消息桥，Cookie 桥扩展才能把 cookies 交给 mpv | 否 |

运行方式：`mpv-register.bat` 直接双击；两个 `.ps1` 在 PowerShell 里执行（路径换成你的解压位置）：

```powershell
powershell -ExecutionPolicy Bypass -File "D:\mpv-rukalazy\portable_config\tools\install_bridge_scheme.ps1"
powershell -ExecutionPolicy Bypass -File "D:\mpv-rukalazy\portable_config\tools\chrome_cookie_bridge\install_native_host.ps1"
```

### 5. 可选组件

按需安装，不装也能正常播放本地文件：

| 组件 | 用途 | 安装方式 |
| --- | --- | --- |
| Chrome + Cookie 桥扩展 | B 站 AI 字幕、会员内容、直播弹幕发送 | 见 [教程 · Cookie 桥](docs/使用教程.md#3-chrome-cookie-桥可选但推荐)（Edge 需额外注册） |
| Tampermonkey + 投递脚本 | 在浏览器里点按钮，用 mpv 播放网页视频 | 见 [教程 · 浏览器投递](docs/使用教程.md#4-浏览器在-mpv-播放可选) |
| Node.js 18+ | YouTube PO Token（不装可能影响部分 YouTube 视频） | <https://nodejs.org/>，装完在 `PATH` 中 |
| whisper.cpp CUDA + 模型 | B 站没有 AI 字幕、本地生肉视频的实时字幕（默认模型 `ggml-large-v3-turbo-q5_0.bin`，574 MB） | 见 [教程 · Whisper](docs/使用教程.md#5-whisper-实时字幕可选) |
| NVIDIA 显卡驱动 + `DLC-vsNV` | `RIFE_RTX` / `DRBA_RTX` / `UAI_RTX` | 见 [下载与安装](#下载与安装) 中的 DLC 两卷链接 |

---

## 首次配置要改的地方

### 代理设置（已升级为分域名自动路由）

代理默认配置位于 `portable_config/script-opts.conf`，**建议将个人修改写入 `portable_config/user.conf`**（可参考 `portable_config/user.conf.example`，首次运行一键更新脚本会自动创建并迁移旧配置；更新时绝不会覆盖 `user.conf`）：

```ini
script-opts-append = proxy_router-proxy=http://127.0.0.1:10809
```

- **B 站与国内站点**：自动直连，**不开 Clash Verge / 代理也能正常播放和浏览器跳转**。
- **YouTube / Twitch / X 等海外站点**：自动启用上述代理；若你的代理软件端口不是 `10809`（例如 Clash 默认 `7897` 或 `7890`），在 `portable_config/user.conf` 中写一行 `script-opts-append = proxy_router-proxy=http://127.0.0.1:7897` 即可覆盖。
- **完全不需要代理**：在 `portable_config/user.conf` 中写 `script-opts-append = proxy_router-proxy=`（留空）即可。

### 其他常用配置

| 文件 | 作用 |
| --- | --- |
| `portable_config/user.conf` | **个人覆盖配置（推荐修改此文件）**：放在 `mpv.conf` 最末尾加载，可覆盖任意 `mpv.conf` / `script-opts.conf` 参数，一键更新绝不覆盖 |
| `portable_config/mpv.conf` | 默认主配置（画质、硬件解码、字幕字体、OSD 样式等） |
| `portable_config/script-opts.conf` | 默认脚本参数（分域名代理、Cookie 桥路径、全局记忆属性、弹幕默认值等） |
| `portable_config/input_uosc.conf` | 快捷键（含本项目新增的 `d/q/w/b/[`/`]` 等） |
| `portable_config/profiles.conf` | 条件配置（按分辨率/帧率/HDR 自动套用） |
| `portable_config/menu.conf` | 右键菜单项 |
| `portable_config/sub_color_presets.json` | 字幕文字常用颜色预设（描边预设见 `sub_outline_color_presets.json`） |
| `portable_config/scripts/uosc/` | uosc 界面及其扩展 |

修改 `.conf` 文件后需重启 mpv 生效。

---

## 主要快捷键

| 按键 | 功能 |
| --- | --- |
| `q` | 开关实时字幕（B 站 AI 优先 / Whisper） |
| `w` | 切换翻译模式（AI 字幕 / Whisper / 本地外挂字幕） |
| `d` | 开关弹幕 |
| `Ctrl+d` | 弹幕设置 |
| `Shift+↑/↓` | 弹幕字号 ±10% |
| `b` | 发送 B 站弹幕（视频/直播） |
| `Ctrl+v` / `Ctrl+Shift+v` | 播放剪贴板链接（当前视频 / 合集全部） |
| `F5` / `Ctrl+F5` | 直播同步 / 刷新媒体 |
| `[` / `]` | 上一个 / 下一个文件或收藏 |
| `v` | 播放列表与收藏夹 |
| `Ctrl+Shift+←/→/↑/↓` | 微调窗口尺寸（`Alt+1~4` 按屏幕面积缩放） |
| `I` / `O`、`Ctrl+Shift+i/o` | 普通片段导出 / 带 VF 与着色器渲染导出 |
| `Ctrl+i` | 查看全部按键 |
| 右键 | uosc 菜单（画质、滤镜、着色器、轨道、弹幕等）；长按右键 = 2 倍速 |
| 小键盘 `4` / `6` / `8` / `2` | 后退 / 前进 2 秒、音量 ±1；长按小键盘 `6` = 2 倍速 |

完整按键见 `portable_config/input_uosc.conf`，或在 mpv 里按 `Ctrl+i`。

---

## 目录结构

```
mpv-rukalazy/
├─ mpv.exe / mpv.com / umpv.exe        # 主程序（仅 Release 包包含）
├─ yt-dlp.exe / deno.exe               # 在线视频解析（仅 Release 包包含）
├─ python.exe / Lib/                   # 便携 Python（仅 Release 包包含）
├─ vs-coreplugins/ vs-plugins/         # VapourSynth 插件与模型（仅 Release 包包含）
├─ portable_config/                    # ★ Git 仓库核心目录
│  ├─ mpv.conf / profiles.conf         # 主配置与条件配置
│  ├─ input_uosc.conf / menu.conf      # 按键与右键菜单
│  ├─ script-opts.conf                 # 脚本参数与分域名代理
│  ├─ sub_color_presets.json           # 字幕常用颜色预设
│  ├─ fonts/  shaders/  vs/            # 字体、着色器、VS 脚本
│  ├─ scripts/                         # Lua 脚本（代理路由、B 站、字幕、直播、截取、uosc 等）
│  ├─ tools/                           # Python/PS 辅助工具、浏览器桥、油猴脚本、测试套件
│  └─ _cache/                          # 运行时缓存（可随时删除，不入 Git/Release）
├─ installer/                          # 文件关联、备份脚本、Release 打包脚本、独立启动模式
├─ docs/                               # 使用教程与界面截图
└─ _backup/ / _release/                # 本机备份与打包产物（仅本机，不入 Git）
```

---

## 更新、备份与自行打 Release 包

### 一键更新、回滚与备份

项目内置了一键更新脚本 **`installer\update.bat`**（底层由 `installer\update.ps1` 驱动）：

- **自动保留全部个人数据**：`user.conf`、`saved-props.json`、`live-favorites.json`、`translate_config.json`、`sub_*color_presets.json`、`bilibili_danmaku_state.conf`、`_cache/watch_later/`、`com.mpv_lazy.cookie_bridge.json`、`whisper/`、`DLC-vsNV`（`vs-plugins/vsmlrt-cuda/`）与 `.engine` 缓存**绝不覆盖、绝不删除**。
- **旧版配置自动迁移**：老用户此前直接改在 `script-opts.conf` / `mpv.conf` 里的代理端口与常见个人设置，更新时会自动迁移到 `portable_config/user.conf`；若改过 `input_uosc.conf` / `menu.conf` / `profiles.conf` 也会在更新结束时高亮列出差异与备份路径。
- **自动清理废弃文件 + 一键回滚**：升级前自动生成 `_backup\update-<时间>\` 完整快照并自动清理官方已重构/移除的旧脚本（如 `v2.2.0` 废弃的 `bilibili_danmaku.lua`）；遇到任何异常在菜单里选 `[4]` 即可一键还原。

| 场景 | 做法 |
| --- | --- |
| **日常一键更新（推荐）** | 双击 **`installer\update.bat`** → 选 `[1]` 最新稳定版（或 `[2]` `main` 尝鲜版），自动探活系统代理与 `proxy_router-proxy`，几秒完成，可选顺带更新 `yt-dlp.exe` |
| **大版本底层整包升级 / 离线更新** | 若提示底层运行件升级（或本机不便直连 GitHub），下载新版 `mpv-rukalazy-vX.Y.Z.7z` 或仓库 `.zip` 后，**直接把压缩包拖到 `installer\update.bat` 图标上**即可原地升级，无需重新注册文件关联与浏览器桥 |
| **一键回滚** | 双击 `installer\update.bat` → 选 `[4]`（或执行 `.\installer\update.ps1 -Rollback`） |
| **仅手动备份配置** | 双击 `installer\backup-config.bat` 备份个人配置到 `_backup\config-<时间>\` |

> **v2.2.1 及更早老用户首次升级引导**（旧目录中尚无 `installer\update.bat`）：
> 在你的 `mpv-rukalazy` 根目录打开 PowerShell，粘贴下面一行命令即可原地拉取更新脚本并自动开始升级（开启系统代理时会自动走代理；如需手动指定端口可在 `iwr` 后加 `-Proxy http://127.0.0.1:7897`）：
>
> ```powershell
> [Net.ServicePointManager]::SecurityProtocol=[Net.SecurityProtocolType]::Tls12; iwr https://raw.githubusercontent.com/ruka810/mpv-rukalazy/main/installer/update.ps1 -OutFile installer\update.ps1 -UseBasicParsing; iwr https://raw.githubusercontent.com/ruka810/mpv-rukalazy/main/installer/update.bat -OutFile installer\update.bat -UseBasicParsing; .\installer\update.ps1
> ```

yt-dlp 单独更新：在 `update.bat` 菜单选 `[3]`，或命令行执行 `yt-dlp.exe -U`。

### 开发者：构建 Release 压缩包

项目内置了标准化打包脚本 [installer/pack-release.ps1](installer/pack-release.ps1)，自动剔除个人状态、日志、密钥、C# 编译中间产物、本机显卡 `.engine` 缓存与 3.5 GB 的 CUDA 运行库：

```powershell
# 预览标准版文件清单与体积（不实际压缩）
.\installer\pack-release.ps1 -Version v2.2.9 -DryRun

# 打出标准完整单卷包 → _release\mpv-rukalazy-v2.2.9.7z
.\installer\pack-release.ps1 -Version v2.2.9

# 打出轻量无模型包 → _release\mpv-rukalazy-v2.2.9-lite.7z
.\installer\pack-release.ps1 -Version v2.2.9 -Mode lite

# 单独打出可选 N 卡 CUDA/TensorRT 扩展包 → _release\mpv-rukalazy-v2.2.9-DLC-vsNV.7z.*
.\installer\pack-release.ps1 -Version v2.2.9 -Mode cuda-dlc
```

> 建议克隆仓库后执行一次 `git config core.hooksPath .githooks`，启用提交前防呆检查，防止误把运行缓存、个人配置、`.engine` 或二进制大文件提交到 Git。

---

## 常见问题

**Q：解压后双击 mpv.exe 没反应 / 一闪而过？**
用 `mpv.com` 打开命令行查看报错；并确认目录可写、没有被杀毒软件拦截。

**Q：B 站没开 Clash 能正常播放吗？YouTube 连不上怎么办？**
B 站已默认直连，不开代理也能正常播放和浏览器投递。如果 YouTube 连不上，请检查 `portable_config/script-opts.conf` 中的 `proxy_router-proxy` 是否与你代理软件的 HTTP 端口一致，或执行 `yt-dlp.exe -U` 更新解析器。

**Q：B 站 AI 字幕/直播弹幕用不了？**
需要登录态。安装 Chrome Cookie 桥扩展并保持 Chrome 已登录 B 站，详见教程。

**Q：弹幕不显示？**
确认是 B 站视频/直播，并且按过 `d` 开启；CDN 直链也会自动识别 cid。

**Q：YouTube 链接打不开 / 一直转圈跳不过去？**
**直接把链接复制下来，在 mpv 里按 `Ctrl+v` 粘贴播放，比等浏览器跳转更快**（合集用 `Ctrl+Shift+v`）。

**Q：为什么 1080p 显示器看 1080p 视频时，超分着色器在菜单里显示灰字或「待机」？**
超分着色器只在**画面放大超过 1.2 倍**时才需要工作（例如 1080p 屏看 720p/480p 视频，或 2K/4K 屏看 1080p 视频）。1080p 屏看 1080p 原片已是 1:1 像素显示，因此超分自动待机；此时想提升画质可直接开启 1:1 也生效的 `MAIN: A4K_重建`、`SCALED: 自适应锐化lite RT` 或补帧 VF。

**Q：为什么 `RIFE_RTX` / `DRBA_RTX` 没效果，但 `RIFE_DX12` 可用？**
标准版默认不含 3.5 GB 的 `vsmlrt-cuda` 运行库。如需 RTX TensorRT 加速，请额外下载并覆盖 `DLC-vsNV` 扩展包（仅 NVIDIA 显卡支持）；AMD/Intel 或不想下大扩展包可直接使用 `MVTools_快速` 或 `*_DX12`。

**Q：Whisper 模型去哪下载？怎么选？**
推荐 `ggml-large-v3-turbo-q5_0.bin`（574 MB，精度与速度平衡）：
[HuggingFace](https://huggingface.co/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin) /
[国内镜像](https://hf-mirror.com/ggerganov/whisper.cpp/resolve/main/ggml-large-v3-turbo-q5_0.bin)。
显存紧张或 CPU 运行可换 `ggml-small-q5_1.bin`（190 MB）。放到 `<解压目录>\whisper\models\`，文件名保持默认即可。完整步骤见 [教程 · Whisper](docs/使用教程.md#5-whisper-实时字幕可选)。

**Q：Whisper 没反应？**
确认 `whisper-server.exe` 与 `models\ggml-large-v3-turbo-q5_0.bin` 都在 `whisper\` 目录；`ffmpeg` 在 `PATH`；看 `mpv.com` 输出。模型下载见上一条。

**Q：W 键翻译怎么换引擎 / 填 AI Key？**
默认使用微软免费翻译，大陆网络直连。右键 →「字幕翻译」可切换微软 / Google / AI 大模型翻译：Google 需要本地代理；AI 默认 DeepSeek，填好 API Key 即可使用。配置保存在本机 `portable_config/translate_config.json`，已排除 Git 与发布包。

**Q：移动了文件夹之后浏览器投递/文件关联失效？**
重新运行 `installer/mpv-register.bat` 与 `portable_config/tools/install_bridge_scheme.ps1`（注册信息里记的是绝对路径）。

**Q：更新或覆盖配置后，弹幕/字幕/界面不正常？**
先删 `portable_config\_cache\` 和 `portable_config\cache\` 让脚本重建缓存；仍异常就从 `_backup\config-<时间>\portable_config\` 把备份的配置文件拷回原路径。

**Q：杀毒软件报毒 / 文件被隔离？**
`yt-dlp.exe`、`mpv-cookie-bridge.exe`、`deno.exe` 都是开源工具，可能被杀软启发式误报。加入信任目录后重新解压对应文件即可。

---

## 隐私说明

- 本项目不收集、不上传任何数据。
- Cookie 由浏览器扩展经本机命名管道交给桥；为兼容 yt-dlp，桥会在 `portable_config/_cache/cookies/` 写出 Netscape 格式的 cookie 文件。该文件只在本机、不会上传，删除 `_cache` 即可清除。
- 本地桥（B 站投递）只监听 `127.0.0.1:8322`，且只接受本机请求。

---

## 致谢与许可

- [mpv](https://github.com/mpv-player/mpv) 及其贡献者
- [mpv_PlayKit](https://github.com/hooke007/mpv_PlayKit)（本项目的基础配置与 uosc 定制）
- [uosc](https://github.com/tomasklaen/uosc)、[thumbfast](https://github.com/po5/thumbfast)、[yt-dlp](https://github.com/yt-dlp/yt-dlp)、[danmaku2ass](https://github.com/m13253/danmaku2ass)、[VapourSynth](https://github.com/vapoursynth/vapoursynth)、[vs-mlrt](https://github.com/AmusementClub/vs-mlrt)、[whisper.cpp](https://github.com/ggerganov/whisper.cpp) 等开源项目

各文件遵循其上游协议；未特别注明的部分见 [LICENSE.MD](LICENSE.MD)。本仓库的定制脚本可自由使用、修改，但请保留出处。
