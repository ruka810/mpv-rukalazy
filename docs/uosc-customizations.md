# uosc 定制化与上游同步清单（mpv-rukalazy）

- **上游基线**：`tomasklaen/uosc` v5.12.1（commit `99510d50b89e3724b6115d9ef06731e97a50b7cf`）经 `hooke007/mpv_PlayKit` 汉化适配。
- **代码标记规范**：凡修改上游核心文件处，统一使用 `-- [RUKALAZY START: <feature>] ... -- [RUKALAZY END: <feature>]` 标注，合并上游更新时可直接全文检索 `RUKALAZY START` 迁移。

---

## 一、自研独立新增文件（升级上游时直接保留）

| 文件 | 职责 |
|---|---|
| `portable_config/scripts/uosc/elements/Time.lua` | 控制栏时间显示与点击直跳输入编辑器（已移除未使用的非 Windows 内联弹幕分支） |
| `portable_config/scripts/uosc/elements/SubColorButton.lua` | 悬停展开的字幕文字/描边色板面板与 10 槽收藏预设 |
| `portable_config/scripts/uosc/elements/PlayModeButton.lua` | 四态播放模式单按钮（顺序 / 单曲循环 / 随机 / 列表循环） |
| `portable_config/scripts/uosc/lib/ime.lua` | Windows `imm32`/`user32` FFI 定位中文输入法候选框 |
| `portable_config/scripts/uosc/lib/native_tooltip.lua` | Named Pipe FFI 客户端，驱动持久化 WinForms STA 宿主（悬浮提示 + 弹幕/备注秒开弹窗） |
| `portable_config/scripts/uosc/lib/windows_focus.lua` | Windows 前景窗口焦点守护（菜单打开不丢焦点） |
| `portable_config/scripts/uosc/lib/rukalazy_menu_meta.lua` | 外置 VapourSynth 滤镜与 GLSL 着色器的结构化中文提示、实时生效/待机状态检测、超分互斥替换与 VF 门槛拦截逻辑 |

*(注：旧版废弃的 `elements/LiveDanmaku.lua` 与 `lib/cursor.lua` 的 `pre_handlers`/`on_pre` 钩子已清理，`lib/cursor.lua` 已回归上游原貌。)*

---

## 二、已通过 `overwrite-binding` 解耦的外部路由

- `playlist` / `playlist-cursor`：由 `portable_config/scripts/live_playlist.lua` 通过 `script-message-to uosc overwrite-binding` 动态接管（未启用时回退到 `uosc` 内置列表）。
- `send-live-danmaku`：由 `portable_config/scripts/bilibili_danmaku/main.lua` 通过 `overwrite-binding` 动态接管。

---

## 三、上游核心文件改动索引（检索 `RUKALAZY START`）

| 核心文件 | 定制项 |
|---|---|
| `uosc/main.lua` | `focus-guard-and-native-dialog-host`（焦点守护与 `open-native-dialog` 宿主）、`custom-key-bindings`（`ontop-mode` / `menu-cursor` / `send-live-danmaku` 兜底）、`playlist-overwritable-fallback`、`favorites-nav-routing`、`native-dialog-host-message`、`vf-shader-smart-toggle-messages` |
| `uosc/lib/menus.lua` | `external-vf-shader-menu-meta`（引用外置 `rukalazy_menu_meta.lua` 与菜单实时状态刷新）、`refresh-user-menu-on-keep-open`、`web-quality-delegation`（B站/YouTube 条件委派给 `bilibili_live_quality`） |
| `uosc/elements/Controls.lua` | `custom-control-shorthands`（`danmaku` / `send-danmaku` / `play-mode` / `sub-color`）、`clean-mode-and-time-edit`、动态属性 `<...>` 条件与 `get_layout_ratios` |
| `uosc/elements/Menu.lua` | `native-tooltip-and-ime-imports` 及菜单扩展（`tabs`、`anchor_cursor`、`native_tooltip`、`menu-item-standby`、`menu-tooltip-kb-and-multiline`、`sync_ime_position`、`focus_guard`、`full_title`、`reorder_drag`、`action.tooltip`/`active`） |
| `uosc/elements/TopBar.lua` | `ontop_mode`（`never`/`always`/`playing`）、`clean-mode-toggle`（纯净模式）、发布 `user-data/uosc/top-bar-bottom` |
| `uosc/elements/Timeline.lua` | `clean-mode`、`live-timeline-seek`（直播拖动委派给 `live_refresh`）、`natural` 缩略图防抖 |
| `uosc/elements/Volume.lua` | `clean-mode`（纯净模式隐藏音量条） |
