local mp = require 'mp'
local msg = require 'mp.msg'
local utils = require 'mp.utils'
local options = require 'mp.options'

-- Session-only realtime subtitles. Audio, JSON, and subtitle text never use a
-- filesystem path; the Python bridge captures audio and uploads it in memory.

-- Whisper 目录查找顺序（任选其一即可，便于整个文件夹换盘/换机器）：
--   1. script-opts 里的 whisper_realtime-whisper_root
--   2. 懒人包根目录下的 whisper
--   3. 当前盘符根目录下的 whisper（例如 E:\whisper）
local whisper_opts = {
    whisper_root = '',
    model = '',
    device = 'auto',   -- auto | cuda | cpu
    threads = 4,
}
options.read_options(whisper_opts, 'whisper_realtime')

local function has_whisper_server(dir)
    if not dir or dir == '' then return false end
    local info = utils.file_info(dir .. '\\whisper-server.exe')
    return info ~= nil and info.is_file
end

local function resolve_whisper_root()
    if has_whisper_server(whisper_opts.whisper_root) then return whisper_opts.whisper_root end
    local packaged = mp.command_native({ 'expand-path', '~~/../whisper' })
    if has_whisper_server(packaged) then return packaged end
    local drive = packaged:match('^(%a:)[\\/]') or ''
    local drive_root = drive .. '\\whisper'
    if has_whisper_server(drive_root) then return drive_root end
    return packaged
end

local WHISPER_ROOT = resolve_whisper_root()
local WHISPER_SERVER = WHISPER_ROOT .. '\\whisper-server.exe'
local WHISPER_MODEL = (whisper_opts.model and whisper_opts.model ~= '')
    and whisper_opts.model
    or (WHISPER_ROOT .. '\\models\\ggml-large-v3-turbo-q5_0.bin')
local LIVE_MAX_EVENTS = 600
local CURL = 'curl.exe'
local PYTHON = mp.command_native({'expand-path', '~~/../python.exe'})
local REQUEST_BRIDGE = mp.command_native({'expand-path', '~~/tools/whisper_memory_bridge.py'})

local CHUNK_SECONDS = 6.0
local STEP_SECONDS = 4.0
local PRE_ROLL_SECONDS = 1.0
local KEEP_BEHIND_SECONDS = 30.0
local KEEP_AHEAD_SECONDS = 60.0
local JUMP_THRESHOLD_SECONDS = 2.0
-- 直播持久采集会话参数：桥接服务维护常驻 ffmpeg 读者跟随直播边缘，每轮从
-- 环形缓冲切出最新 LIVE_CHUNK_SECONDS 窗口，并与上一窗口重叠
-- LIVE_OVERLAP_SECONDS，保证句子不被窗口边界切断或整段漏掉。
local LIVE_CHUNK_SECONDS = 4.0
local LIVE_OVERLAP_SECONDS = 1.2
-- 点播(VOD)预取上限：窗口游标领先播放超过该值时本轮不再发请求，等播放
-- 推进后再继续。顺序解码会话本身整段缓冲在内存里，限制只是为了不把
-- 用户可能永远看不到的音频提前转写成字幕（seek 后即为无效功）。
local VOD_AHEAD_SECONDS = 12.0
-- 刚识别完但整体已过期的短句（识别耗时大于句长）：把显示窗口延长到当前
-- 时刻之后，保证短句不被 mpv 直接丢弃。
local LATE_CUE_GRACE_SECONDS = 0.8
local LATE_CUE_RESCUE_WINDOW = 10.0
local CAPTURE_SIZE = 2 * 1024 * 1024
local TRACK_PREFIX = 'Whisper realtime'
-- 字幕内容始终上传到同一个固定 token 的 URL，已建立的轨道用 sub-reload 原位更新，
-- 避免每次内容变化都重建轨道（旧方案 add/remove 导致字幕闪烁、出现晚、显示短）。
local SUBTITLE_TOKEN = 'realtime'
local MIN_TRANSLATE_INTERVAL = 0.8      -- 相邻翻译请求最小间隔（秒），限流
local TRANSLATE_FAIL_COOLDOWN = 30      -- 翻译失败后的冷却（秒），避免打爆接口
local TRANSLATE_FAIL_RETRY_SECONDS = 60 -- 某句失败后暂时退出泵选（秒），避免同一失败句反复被选、饿死其它待翻句
local TRANSLATE_TARGET = 'zh-CN'        -- 目标语言固定简体中文
-- 依次尝试的翻译端点。实测 `client=gtx` 端点常被节点 IP 反爬拦截（返回 HTML/空），
-- 每次都先撞它失败再回退会白白损失一次请求和约 0.6s 延迟。故将更稳的 Chrome 内置
-- 接口 `client=dict-chrome-ex` 放首位，`client=gtx` 作为回退。
local TRANSLATE_ENDPOINTS = {
    {
        url = 'https://translate.googleapis.com/translate_a/t',
        params = { 'anno=3', 'client=dict-chrome-ex', 'sl=auto', 'tl=zh-CN', 'v=1.0' },
    },
    {
        url = 'https://translate.googleapis.com/translate_a/single',
        params = { 'client=gtx', 'sl=auto', 'tl=zh-CN', 'dt=t' },
    },
}

local state = {
    enabled = false,
    server_state = 'stopped',
    server_job = nil,
    server_pid = nil,
    probe_job = nil,
    bridge_state = 'stopped',
    bridge_job = nil,
    bridge_pid = nil,
    bridge_probe_job = nil,
    bridge_port = nil,
    capture_job = nil,
    request_job = nil,
    subtitle_upload_job = nil,
    translate_job = nil,
    fallback_job = nil,
    active_upload_files = {},
    local_srt_path = nil,
    cpu_fallback_used = false,
    whisper_consecutive_failures = 0,
    server_mode = 'cuda',
    speed = 1.0,
    active_request_id = nil,
    request_serial = 0,
    generation = 0,
    file_generation = 0,
    busy = false,
    next_start = nil,
    last_time = nil,
    paused = false,
    buffering = false,
    buffering_since = nil,
    pause_since = nil,
    events = {},
    track_id = nil,
    refresh_serial = 0,
    refresh_token = 0,
    last_srt = nil,
    previous_secondary_sid = nil,
    previous_secondary_visibility = true,
    previous_secondary_pos = nil,
    previous_sid = nil,
    previous_sub_visibility = true,
    track_mode = nil,
    error_shown = false,
    retry_after = 0,
    port = nil,
    seek_hold_until = 0,
    web_refresh_needed = false,
    last_audio_fallback_key = nil,
    web_context_key = nil,
    translate_enabled = false,
    live_persist = false,          -- 当前是否走桥接服务的持久直播采集会话
    translation_cache = {},        -- [normalized原文] = 译文   （相同原文复用）
    translation_pending = {},      -- [原文]=true 待翻译/在飞/失败不再自动重试
    translation_failed = {},       -- [原文]=最近一次失败时刻，用于按句退避、避免饿死泵选
    translation_busy = false,      -- 是否有请求在飞（限流）
    translation_last_sent = 0,
    translation_retry_after = 0,
}

local function file_exists(path)
    return path and utils.file_info(path) ~= nil
end

local function trim(value)
    local text = tostring(value or '')
    text = text:gsub('^%s+', '')
    text = text:gsub('%s+$', '')
    return text
end

local function now_time()
    return mp.get_property_number('playback-time')
end

local function format_seconds(value)
    return string.format('%.3f', math.max(0, tonumber(value) or 0))
end

local function format_srt_time(value)
    local millis = math.max(0, math.floor((tonumber(value) or 0) * 1000 + 0.5))
    local hours = math.floor(millis / 3600000)
    millis = millis - hours * 3600000
    local minutes = math.floor(millis / 60000)
    millis = millis - minutes * 60000
    local seconds = math.floor(millis / 1000)
    millis = millis - seconds * 1000
    return string.format('%02d:%02d:%02d,%03d', hours, minutes, seconds, millis)
end

local function cancel_job(field)
    local id = state[field]
    state[field] = nil
    if id then pcall(mp.abort_async_command, id) end
end

local cancel_bridge_request
local show_error_once

local function cleanup_upload_files()
    for path in pairs(state.active_upload_files) do
        pcall(os.remove, path)
    end
    state.active_upload_files = {}
    if state.local_srt_path then
        pcall(os.remove, state.local_srt_path)
        state.local_srt_path = nil
    end
end

local function cancel_audio_jobs()
    if state.active_request_id and cancel_bridge_request then
        cancel_bridge_request(state.active_request_id)
    end
    state.active_request_id = nil
    cancel_job('capture_job')
    cancel_job('request_job')
    cancel_job('subtitle_upload_job')
    cancel_job('translate_job')
    state.translation_busy = false
    state.busy = false
end

local function kill_server_pid(pid)
    if not pid then return end
    pcall(mp.command_native, {
        name = 'subprocess',
        args = {'taskkill.exe', '/PID', tostring(pid), '/T', '/F'},
        capture_stdout = true,
        capture_stderr = true,
        capture_size = 64 * 1024,
        playback_only = false,
    })
end

local function current_track_list()
    local tracks = mp.get_property_native('track-list')
    return type(tracks) == 'table' and tracks or {}
end

local function is_generated_track(track)
    if not track or track.type ~= 'sub' then return false end
    -- 本脚本设置标题为 TRACK_PREFIX；但 mpv 用 URL/文件名覆盖显示标题，
    -- 因此必须同时按桥接服务路径或本地代理回退文件路径识别。
    local title = tostring(track.title or '')
    if title:sub(1, #TRACK_PREFIX) == TRACK_PREFIX then return true end
    local url = tostring(track['external-filename'] or '')
    if url:find('/subtitle/', 1, true) then return true end
    if url:find('whisper_realtime_', 1, true) then return true end
    return false
end

local function remove_generated_tracks()
    for _, track in ipairs(current_track_list()) do
        if is_generated_track(track) and track.id then
            pcall(mp.commandv, 'sub-remove', tostring(track.id))
        end
    end
    state.track_id = nil
end

local function clear_events()
    state.events = {}
    state.last_srt = nil
end

local function normalize_text(value)
    return trim(value):gsub('[\r\n]+', ' '):gsub('%s+', ' ')
end

-- 文本比较用归一化：小写、去 ASCII 与常见中日文全角标点、去空白。
local function comparable_text(value)
    local text = tostring(value or ''):lower()
    text = text:gsub('[%p%s]+', '')
    for _, punct in ipairs({'，', '。', '！', '？', '、', '：', '；', '“', '”', '‘', '’', '（', '）', '【', '】', '《', '》', '…', '—', '・', '「', '」', '『', '』', '～', '〜'}) do
        text = text:gsub(punct, '')
    end
    return text
end

-- 近似文本匹配：一方归一化后是另一方的子串即视为同一句（带最小长度保护，避免单字误吞整句）。
local function text_similar(one, other)
    if one == other then return true end
    if #one == 0 or #other == 0 then return false end
    local short, long = one, other
    if #short > #long then short, long = long, short end
    if #short < 4 then return false end
    return long:find(short, 1, true) ~= nil
end

local function add_segment(segment, absolute_start, zh_origin)
    local text = normalize_text(segment.text)
    local relative_start = tonumber(segment.start)
    local relative_end = tonumber(segment['end'])
    if text == '' or not relative_start or not relative_end then return end

    local start_time = absolute_start + relative_start
    local end_time = absolute_start + relative_end
    if end_time <= start_time + 0.03 then return end

    local comparable = comparable_text(text)
    if comparable == '' then return end

    for index, old in ipairs(state.events) do
        local overlap = math.min(end_time, old.finish) - math.max(start_time, old.start)
        local same_text = comparable == old.comparable
        if same_text and (overlap > 0.05 or (start_time <= old.finish + 0.8 and end_time >= old.start - 0.8)) then
            if end_time > old.finish + 0.15 or start_time < old.start - 0.15 or #text > #old.text then
                local merged_text = #text > #old.text and text or old.text
                local merged_norm = merged_text
                local merged_comp = merged_text == old.text and old.comparable or comparable_text(merged_text)
                state.events[index] = {
                    start = old.start,
                    finish = math.max(end_time, old.finish),
                    text = merged_text, normalized = merged_norm, comparable = merged_comp,
                    serial = old.serial, rescued = old.rescued,
                    zh = old.zh,
                }
            end
            return
        end
        -- 近似文本（一方是另一方的片段/前后缀）：显著重叠时合并为一条，同时更新 normalized 以避免译文截断。
        if overlap > 0.15 and text_similar(comparable, old.comparable) then
            local merged_text = #text > #old.text and text or old.text
            local merged_norm = merged_text
            local merged_comp = merged_text == old.text and old.comparable or comparable_text(merged_text)
            state.events[index] = {
                start = old.start,
                finish = math.max(end_time, old.finish),
                text = merged_text, normalized = merged_norm, comparable = merged_comp,
                serial = old.serial, rescued = old.rescued,
                zh = old.zh,
            }
            return
        end
    end

    state.events[#state.events + 1] = {
        start = start_time, finish = end_time, text = text, normalized = text,
        comparable = comparable, serial = state.request_serial,
        -- 该句来自 Whisper 判定为中文的窗口：目标语言就是 zh-CN，无需翻译。
        zh = zh_origin or nil,
    }
end

local function prune_events(reference_time)
    -- 直播模式保留最近 LIVE_MAX_EVENTS 条历史，避免长时间直播导致 O(N²) 序列化与大包重传。
    if state.live_persist then
        table.sort(state.events, function(a, b) return a.start < b.start end)
        local excess = #state.events - LIVE_MAX_EVENTS
        if excess > 0 then
            local trimmed = {}
            for i = excess + 1, #state.events do
                trimmed[#trimmed + 1] = state.events[i]
            end
            state.events = trimmed
        end
        return
    end
    local kept = {}
    local lower = reference_time - KEEP_BEHIND_SECONDS
    local upper = reference_time + KEEP_AHEAD_SECONDS
    for _, event in ipairs(state.events) do
        if event.finish >= lower and event.start <= upper then kept[#kept + 1] = event end
    end
    table.sort(kept, function(a, b) return a.start < b.start end)
    state.events = kept
end

-- 双语字幕：开启翻译且命中缓存时显示「原文\n译文」，否则仅原文。
local function subtitle_text(event)
    if state.translate_enabled then
        local tr = state.translation_cache[event.normalized]
        if tr and tr ~= '' then return event.text .. '\n' .. tr end
    end
    return event.text
end

local function build_srt(reference_time)
    local rows = {}
    local number = 0
    -- 直播模式不裁剪过期字幕：整场历史都保留在轨道里，直到关闭直播
    -- （切换文件 / 关闭 Q / 退出）才清空；回拖进度条时旧字幕仍能显示。
    local lower = state.live_persist and -math.huge or reference_time - KEEP_BEHIND_SECONDS
    local upper = reference_time + KEEP_AHEAD_SECONDS
    for _, event in ipairs(state.events) do
        local start_time, finish_time = event.start, event.finish
        -- 迟到保底：直播模式或倍速播放(>1.25x)下刚识别完却已整体过期的短句，平移延长显示窗口。
        if (state.live_persist or (state.speed or 1.0) > 1.25) and not event.rescued
            and event.serial == state.request_serial
            and finish_time < reference_time
            and finish_time > reference_time - LATE_CUE_RESCUE_WINDOW then
            event.rescued = true
            start_time = math.min(start_time, math.max(0, reference_time - 0.05))
            finish_time = math.max(finish_time, reference_time + LATE_CUE_GRACE_SECONDS)
            event.start = start_time
            event.finish = finish_time
        end
        if finish_time >= lower and start_time <= upper then
            number = number + 1
            rows[#rows + 1] = tostring(number)
            rows[#rows + 1] = format_srt_time(start_time) .. ' --> ' .. format_srt_time(finish_time)
            rows[#rows + 1] = subtitle_text(event)
            rows[#rows + 1] = ''
        end
    end
    return table.concat(rows, '\r\n')
end

-- 找到刚 sub-add 注入的那条生成轨（按注入路径识别，标题可能被 mpv 改写为 URL 文件名）。
local function find_new_track(old_id)
    for _, track in ipairs(current_track_list()) do
        if track.type == 'sub' and track.id ~= old_id and is_generated_track(track) then
            return track.id
        end
    end
end

-- 是否存在"真正"的主字幕轨（非本脚本生成的轨道）。
-- mpv 的 secondary 字幕只有在主字幕轨激活时才会渲染，因此当用户没有主字幕时，
-- 必须把生成的 Whisper 轨道当作主字幕轨（sid）来用，否则画面上一行都不会显示。
local function primary_sub_active()
    for _, track in ipairs(current_track_list()) do
        if track.type == 'sub' and track.selected and not is_generated_track(track) then
            return true
        end
    end
    return false
end

local function track_present(track_id)
    if not track_id then return false end
    for _, track in ipairs(current_track_list()) do
        if track.type == 'sub' and track.id == track_id then return true end
    end
    return false
end

local function bridge_url(path)
    if not state.bridge_port then return nil end
    return 'http://127.0.0.1:' .. tostring(state.bridge_port) .. path
end

local function close_remote_sessions()
    local endpoint = bridge_url('/sessions')
    if not endpoint then return end
    pcall(mp.command_native_async, {
        name = 'subprocess',
        args = {CURL, '--noproxy', '*', '--silent', '--show-error', '--max-time', '2', '--request', 'DELETE', endpoint},
        capture_stdout = true,
        capture_stderr = true,
        capture_size = 64 * 1024,
        playback_only = false,
    }, function() end)
end

local function clear_remote_subtitles()
    local endpoint = bridge_url('/subtitle')
    if not endpoint then return end
    pcall(mp.command_native_async, {
        name = 'subprocess',
        args = {CURL, '--noproxy', '*', '--silent', '--show-error', '--max-time', '2', '--request', 'DELETE', endpoint},
        capture_stdout = true,
        capture_stderr = true,
        capture_size = 64 * 1024,
        playback_only = false,
    }, function() end)
end

-- 轨道不存在时（首次启动 / seek / 重置后）才重建：清理旧轨道、sub-add、再选中。
local function ensure_subtitle_track(subtitle_url, refresh_token)
    remove_generated_tracks()
    state.track_id = nil
    -- 不带 flags 注入，避免 mpv 自动选中这条生成轨作为主字幕（那会导致 sid 与
    -- secondary-sid 同时指向它，造成重复渲染）。选中动作由下方 select_track 显式决定。
    local ok, add_error = pcall(mp.commandv, 'sub-add', subtitle_url, '', TRACK_PREFIX)
    if not ok then
        state.last_srt = nil
        msg.error('[whisper_realtime] sub-add failed: ' .. tostring(add_error))
        show_error_once('实时字幕轨道注入失败')
        return
    end
    local function select_track(attempt)
        if not state.enabled or refresh_token ~= state.refresh_token then return end
        local new_id = find_new_track(nil)
        if not new_id then
            if attempt < 40 then
                mp.add_timeout(0.05, function() select_track(attempt + 1) end)
            end
            return
        end
        state.track_id = new_id
        -- 无论哪种模式都要渲染：secondary 依赖 sub-visibility 打开 + 存在主字幕轨。
        if primary_sub_active() then
            -- 用户已有主字幕：Whisper 作为 secondary 叠在其上方，主字幕原本选择保持不变。
            state.track_mode = 'secondary'
            pcall(mp.set_property, 'secondary-sid', tostring(new_id))
            pcall(mp.set_property_bool, 'secondary-sub-visibility', true)
            pcall(mp.set_property_bool, 'sub-visibility', true)
        else
            -- 没有主字幕：secondary 不会被渲染，改为直接作为主字幕轨，且清掉任何次级选择。
            state.track_mode = 'primary'
            pcall(mp.set_property, 'secondary-sid', 'no')
            pcall(mp.set_property_bool, 'secondary-sub-visibility', false)
            pcall(mp.set_property, 'sid', tostring(new_id))
            pcall(mp.set_property_bool, 'sub-visibility', true)
        end
    end
    select_track(0)
end

local function refresh_track(reference_time)
    if not state.enabled then return end
    prune_events(reference_time)
    local srt = build_srt(reference_time)
    if srt == state.last_srt then return end
    state.last_srt = srt

    if srt == '' then
        remove_generated_tracks()
        clear_remote_subtitles()
        return
    end

    state.refresh_token = state.refresh_token + 1
    local refresh_token = state.refresh_token

    -- 当 mpv 挂载了全局 http-proxy（如 YouTube 经 proxy_router 走 Clash）时，
    -- FFmpeg 通过 sub-add 读取 http://127.0.0.1 容易被代理拦截返回 502。
    -- 此场景改用本地会话缓存文件原位 sub-reload（关闭/退出自动删除），无代理场景仍走纯内存 HTTP。
    local active_http_proxy = trim(mp.get_property('http-proxy') or '')
    if active_http_proxy ~= '' then
        local cache_dir = mp.command_native({'expand-path', '~~/_cache'})
        local srt_path = utils.join_path(cache_dir, string.format('whisper_realtime_%s.srt',
            tostring(mp.get_property_number('pid') or os.time())))
        local tmp_path = srt_path .. '.tmp'
        local fh = io.open(tmp_path, 'wb')
        if fh then
            fh:write(srt)
            fh:close()
            os.remove(srt_path)
            if os.rename(tmp_path, srt_path) then
                state.local_srt_path = srt_path
                local track_id = state.track_id
                if not track_id or not track_present(track_id) then
                    ensure_subtitle_track(srt_path, refresh_token)
                elseif not pcall(mp.commandv, 'sub-reload', tostring(track_id)) then
                    ensure_subtitle_track(srt_path, refresh_token)
                end
                return
            end
            pcall(os.remove, tmp_path)
        end
    end

    local endpoint = bridge_url('/subtitle')
    if not endpoint then
        state.last_srt = nil
        msg.error('[whisper_realtime] subtitle bridge is not ready')
        return
    end

    -- 固定 token：内容总是落在同一个 URL 上，已有轨道可原位 sub-reload 更新。
    -- 小载荷（<=24KB）直接内存传参；超长字幕自动走临时文件 @file，避开 Windows 32KB 命令行上限
    -- 且不依赖 mpv Windows subprocess 的 stdin_data。
    local upload_payload = utils.format_json({content = srt, token = SUBTITLE_TOKEN})
    local payload_file = nil
    local data_arg = upload_payload
    if #upload_payload > 24000 then
        local tmp_dir = os.getenv('TEMP') or os.getenv('TMP') or mp.command_native({'expand-path', '~~/_cache'})
        local candidate = utils.join_path(tmp_dir, string.format('mpv-whisper-sub-%s-%d.json',
            tostring(mp.get_property_number('pid') or os.time()), refresh_token))
        local f = io.open(candidate, 'wb')
        if f then
            f:write(upload_payload)
            f:close()
            payload_file = candidate
            state.active_upload_files[candidate] = true
            data_arg = '@' .. candidate
        else
            state.last_srt = nil
            msg.error('[whisper_realtime] failed to write large subtitle payload temp file')
            return
        end
    end
    cancel_job('subtitle_upload_job')
    local job_id
    job_id = mp.command_native_async({
        name = 'subprocess',
        args = {CURL, '--noproxy', '*', '--silent', '--show-error', '--fail', '--connect-timeout', '2', '--max-time', '8',
            '--request', 'POST', '--header', 'Content-Type: application/json',
            '--data-binary', data_arg, endpoint},
        capture_stdout = true,
        capture_stderr = true,
        capture_size = CAPTURE_SIZE,
        playback_only = false,
    }, function(success, result, error_message)
        if payload_file then
            pcall(os.remove, payload_file)
            state.active_upload_files[payload_file] = nil
        end
        if state.subtitle_upload_job == job_id then state.subtitle_upload_job = nil end
        if not state.enabled or refresh_token ~= state.refresh_token then return end
        if not success or not result or result.status ~= 0 then
            state.last_srt = nil
            msg.error(string.format('[whisper_realtime] subtitle upload failed: success=%s status=%s error=%s stderr=%s',
                tostring(success), tostring(result and result.status), tostring(error_message),
                trim(result and result.stderr or '')))
            show_error_once('实时字幕轨道注入失败')
            return
        end
        local response = utils.parse_json(result.stdout or '')
        local subtitle_url = type(response) == 'table' and trim(response.url) or ''
        if subtitle_url == '' then
            state.last_srt = nil
            msg.error('[whisper_realtime] subtitle bridge returned no URL: '
                .. trim(result.stdout or ''):sub(1, 512))
            show_error_once('实时字幕轨道注入失败')
            return
        end

        -- 已有轨道：原位 reload，避免重建轨道造成的闪烁 / 延迟 / 显示被截断。
        local track_id = state.track_id
        if not track_id or not track_present(track_id) then
            ensure_subtitle_track(subtitle_url, refresh_token)
            return
        end
        local ok_reload = pcall(mp.commandv, 'sub-reload', tostring(track_id))
        if not ok_reload then
            ensure_subtitle_track(subtitle_url, refresh_token)
        end
    end)
    state.subtitle_upload_job = job_id
end

local function configured_proxy()
    local options = mp.get_property_native('options/ytdl-raw-options')
    if type(options) == 'table' then
        if type(options.proxy) == 'string' and options.proxy ~= '' then return options.proxy end
        for _, item in pairs(options) do
            if type(item) == 'string' then
                local proxy = item:match('^%s*proxy=(.+)$')
                if proxy and proxy ~= '' then return proxy end
            end
        end
    end
    if type(options) == 'string' then
        for item in options:gmatch('[^,;]+') do
            local proxy = item:match('^%s*proxy=(.+)$')
            if proxy and proxy ~= '' then return proxy end
        end
    end
    local proxy = mp.get_property('http-proxy')
    if proxy and proxy ~= '' then return proxy end
    local router_proxy = mp.get_property_native('user-data/proxy_router/proxy')
    return type(router_proxy) == 'string' and router_proxy ~= '' and router_proxy or nil
end

-- 解析翻译接口响应，返回拼接后的译文；非法返回空串。
-- gtx 格式：data[1] 是多个 [译文,原文,...] 行的数组。
-- dict-chrome-ex 格式：data[1] = [译文, 语言] 平铺数组。
local function parse_translation(data)
    if type(data) ~= 'table' or type(data[1]) ~= 'table' then return '' end
    if type(data[1][1]) == 'table' then
        local parts = {}
        for _, row in ipairs(data[1]) do
            if type(row) == 'table' and type(row[1]) == 'string' and row[1] ~= '' then
                parts[#parts + 1] = row[1]
            end
        end
        return table.concat(parts)
    end
    local trans = data[1][1]
    if type(trans) == 'string' and trans ~= '' then return trans end
    return ''
end

-- 按顺序尝试端点翻译 key；endpoint_index 为其下标（从 1 起）。
-- 单个端点返回无法解析的响应（如被反爬返回 HTML）时，自动切换下一个端点。
local function do_translate(key, endpoint_index, file_gen)
    file_gen = file_gen or state.file_generation
    state.translation_busy = true
    state.translation_last_sent = mp.get_time()
    local endpoint = TRANSLATE_ENDPOINTS[endpoint_index]
    local proxy = configured_proxy()
    local args = { CURL, '--silent', '--show-error', '--fail', '--connect-timeout', '5', '--max-time', '15', '-G' }
    for _, param in ipairs(endpoint.params) do
        args[#args + 1] = '--data-urlencode'
        args[#args + 1] = param
    end
    args[#args + 1] = '--data-urlencode'
    args[#args + 1] = 'q=' .. key
    if proxy then
        args[#args + 1] = '--proxy'
        args[#args + 1] = proxy
    end
    args[#args + 1] = endpoint.url
    cancel_job('translate_job')
    local job_id
    job_id = mp.command_native_async({
        name = 'subprocess',
        args = args,
        capture_stdout = true,
        capture_stderr = true,
        capture_size = 64 * 1024,
        playback_only = false,
    }, function(success, result, error_message)
        if state.translate_job == job_id then state.translate_job = nil end
        if file_gen ~= state.file_generation or not state.enabled then
            state.translation_busy = false
            return
        end
        local stdout = result and result.stdout or ''
        if success and result and result.status == 0 then
            local data = utils.parse_json(stdout)
            local translated = parse_translation(data)
            if translated ~= '' then
                state.translation_cache[key] = translated
                state.translation_pending[key] = nil
                state.translation_failed[key] = nil
                state.translation_busy = false
                if state.enabled and state.translate_enabled then
                    refresh_track(now_time() or 0)
                end
                return
            end
        end
        -- 当前端点失败（进程错误 / 非零退出 / 返回不可解析响应）。若还有端点则回退。
        if endpoint_index < #TRANSLATE_ENDPOINTS then
            do_translate(key, endpoint_index + 1, file_gen)
            return
        end
        state.translation_failed[key] = mp.get_time()
        state.translation_busy = false
        msg.error(string.format('[whisper_realtime] translate all endpoints failed: key=%q success=%s status=%s error=%s stdout=%s',
            key, tostring(success), tostring(result and result.status), tostring(error_message),
            trim(stdout):sub(1, 512)))
        state.translation_retry_after = mp.get_time() + TRANSLATE_FAIL_COOLDOWN
    end)
    state.translate_job = job_id
end

local function translate_text(key)
    if not key or key == '' or state.translation_cache[key] then return end
    state.translation_pending[key] = true
    do_translate(key, 1, state.file_generation)
end

-- 标记当前 events 中尚未翻译（不在缓存、未标记 pending）的原文。
-- 中文源（Whisper 上报窗口语言为中文）直接跳过：目标语言就是简体中文，
-- zh→zh 请求没有意义，还会占用限流通道拖慢真正的外语翻译。
local function queue_missing_translations()
    if not state.translate_enabled then return end
    for _, event in ipairs(state.events) do
        if not event.zh then
            local key = event.normalized
            if key and key ~= '' and not state.translation_cache[key]
                and not state.translation_pending[key] then
                state.translation_pending[key] = true
            end
        end
    end
end

-- 驱动翻译：单飞行 + 最小间隔 + 失败冷却。每轮从待翻译句中挑「离当前
-- 播放位置最近」的一条——正在显示/即将显示的行最先出译文；历史积压
-- 由近到远在后台逐步补齐（回拖进度条时旧句也会被陆续翻译）。
local function pump_translation()
    if not state.translate_enabled or state.translation_busy then return end
    if mp.get_time() < state.translation_retry_after then return end
    if mp.get_time() - state.translation_last_sent < MIN_TRANSLATE_INTERVAL then return end
    local current = now_time()
    local now = mp.get_time()
    local best_key, best_distance
    for _, event in ipairs(state.events) do
        local key = event.normalized
        if key and key ~= '' and state.translation_pending[key]
            and not state.translation_cache[key]
            -- 最近失败过的句子先跳过，让泵去翻其它待翻句（限流退潮后可重试）。
            and not (state.translation_failed[key] and now - state.translation_failed[key] < TRANSLATE_FAIL_RETRY_SECONDS) then
            local distance = current and math.abs(event.start - current) or math.huge
            if not best_key or distance < best_distance then
                best_key, best_distance = key, distance
            end
        end
    end
    if best_key then translate_text(best_key) end
end

local function toggle_translate()
    if not state.enabled then
        -- Q 关闭时可切换开关但无实际效果（W 不能代替 Q 启动 Whisper）。
        state.translate_enabled = not state.translate_enabled
        mp.osd_message(state.translate_enabled and '实时翻译已开启（待 Whisper 启动）' or '实时翻译已关闭', 2)
        return
    end
    state.translate_enabled = not state.translate_enabled
    if state.translate_enabled then
        queue_missing_translations()
        mp.osd_message('实时翻译已开启', 2)
    else
        -- 关闭时清掉待翻译标记（缓存保留，重新开启时复用）；
        -- 在飞请求不受影响，返回后照常写入缓存。
        state.translation_pending = {}
        mp.osd_message('实时翻译已关闭', 2)
    end
    refresh_track(now_time() or 0)
end

local function web_context()
    local context = mp.get_property_native('user-data/web_source/context')
    if type(context) ~= 'table' then return nil end
    if type(context.url) ~= 'string' or context.url == '' then return nil end
    if type(context.kind) ~= 'string' or context.kind == '' then return nil end
    return context
end

local function web_context_key(context)
    if type(context) ~= 'table' then return '' end
    return tostring(context.url or '') .. '|' .. tostring(context.kind or '')
        .. '|' .. tostring(context.generation or '')
end

local function cache_duration()
    local cache_state = mp.get_property_native('demuxer-cache-state')
    local duration = type(cache_state) == 'table' and tonumber(cache_state['cache-duration']) or nil
    -- Cache duration is the distance from playback-time to the demuxer's live
    -- edge.  Clamp malformed/huge values so a broken stream never schedules
    -- subtitles minutes ahead of playback.
    return math.min(60, math.max(0, duration or 0))
end

local function source_info()
    local source = mp.get_property('stream-open-filename')
    if not source or source == '' then source = mp.get_property('path') end
    if not source or source == '' then return nil end

    -- 用户显式关闭音轨（aid=no）时不强行抓取 0:a:0，静默暂停等待
    if mp.get_property('aid') == 'no' then return nil, 'no-audio' end

    local aid = mp.get_property_number('aid', 0)
    local ff_index = nil
    local external_audio_path = nil
    local audio = {id = aid, lang = '', title = '', channels = ''}
    for _, track in ipairs(current_track_list()) do
        if track.type == 'audio' and track.id == aid then
            ff_index = track['ff-index'] or track.ff_index
            audio.lang = track.lang or track.language or ''
            audio.title = track.title or ''
            audio.channels = track['audio-channels'] or track.audio_channels or ''
            if track.external == true and type(track['external-filename']) == 'string' and track['external-filename'] ~= '' then
                external_audio_path = track['external-filename']
            end
            break
        end
    end
    local context = web_context()
    local resolved_path = external_audio_path or (context and context.url or source)
    local resolved_map = external_audio_path and '0:a:0' or (ff_index and ('0:' .. tostring(ff_index)) or '0:a:0')
    return {
        -- A web request is always re-resolved from its page URL (unless an external local audio file is selected).
        path = resolved_path,
        map = resolved_map,
        seekable = mp.get_property_bool('seekable', true),
        audio = audio,
        page_url = (not external_audio_path) and context and context.url or nil,
        web_kind = (not external_audio_path) and context and context.kind or nil,
        context_key = web_context_key(context),
        proxy = (not external_audio_path) and context and configured_proxy() or nil,
    }
end

cancel_bridge_request = function(request_id)
    if not request_id or not state.bridge_port then return end
    local payload = utils.format_json({request_id = request_id})
    pcall(mp.command_native_async, {
        name = 'subprocess',
        args = {CURL, '--noproxy', '*', '--silent', '--show-error', '--max-time', '2', '--request', 'POST',
            '--header', 'Content-Type: application/json', '--data-binary', payload,
            'http://127.0.0.1:' .. tostring(state.bridge_port) .. '/cancel'},
        capture_stdout = true,
        capture_stderr = true,
        capture_size = 64 * 1024,
        playback_only = false,
    }, function() end)
end

local function request_args(info, start_time, request_id)
    local payload = {
        endpoint = 'http://127.0.0.1:' .. tostring(state.port) .. '/inference',
        request_id = request_id,
        source = info.path,
        map = info.map,
        start = tonumber(format_seconds(start_time)),
        duration = CHUNK_SECONDS,
        seekable = info.seekable,
        page_url = info.page_url,
        web_kind = info.web_kind,
        audio = info.audio,
        proxy = info.proxy,
        file_generation = state.file_generation,
        context_key = info.context_key,
        refresh_web = state.web_refresh_needed and info.page_url ~= nil and info.web_kind ~= nil or false,
        -- 持久直播采集会话的窗口参数（桥接服务仅在直播路径使用）
        live_chunk = LIVE_CHUNK_SECONDS,
        live_overlap = LIVE_OVERLAP_SECONDS,
    }
    return {
        CURL, '--noproxy', '*', '--silent', '--show-error', '--connect-timeout', '5', '--max-time', '180',
        '--request', 'POST', '--header', 'Content-Type: application/json',
        '--data-binary', utils.format_json(payload),
        'http://127.0.0.1:' .. tostring(state.bridge_port) .. '/transcribe',
    }
end

show_error_once = function(text)
    if state.error_shown then return end
    state.error_shown = true
    mp.osd_message(text, 4)
end

local function bridge_error_message(info, stage)
    if stage == 'resolve' then
        return info.page_url and '网页音频解析失败，不影响播放' or '音频源解析失败'
    end
    if stage == 'capture' then
        return info.page_url and '网页音频采集失败，不影响播放' or 'Whisper 音频采集失败'
    end
    if stage == 'whisper' then return 'Whisper CUDA 识别失败' end
    if stage == 'subtitle' then return '实时字幕轨道注入失败' end
    return info.page_url and '网页音频识别失败，不影响播放' or 'Whisper 识别请求失败'
end

local function request_is_current(info, file_generation)
    if state.file_generation ~= file_generation then return false end
    if info.context_key ~= '' and web_context_key(web_context()) ~= info.context_key then return false end
    return mp.get_property_number('aid', 0) == tonumber(info.audio and info.audio.id or 0)
end

local trigger_cpu_fallback
local tick

local function send_audio(token, subtitle_start, live_anchor, info, actual_start)
    if token ~= state.generation or not state.enabled then return end
    state.request_serial = state.request_serial + 1
    local request_id = tostring(token) .. '-' .. tostring(state.request_serial)
    local request_file_generation = state.file_generation
    local sent_at = mp.get_time()
    state.active_request_id = request_id
    local job_id
    job_id = mp.command_native_async({
        name = 'subprocess',
        args = request_args(info, actual_start, request_id),
        capture_stdout = true,
        capture_stderr = true,
        capture_size = CAPTURE_SIZE,
        playback_only = false,
    }, function(success, result, error_message)
        if state.request_job == job_id then state.request_job = nil end
        if state.active_request_id == request_id then state.active_request_id = nil end
        if token ~= state.generation or not state.enabled or not request_is_current(info, request_file_generation) then return end
        if not success or not result or result.status ~= 0 then
            msg.error(string.format('[whisper_realtime] request failed: success=%s status=%s error=%s stderr=%s',
                tostring(success), tostring(result and result.status), tostring(error_message),
                trim(result and result.stderr or '')))
            show_error_once('Whisper 识别请求失败')
            state.busy = false
            state.retry_after = mp.get_time() + 1.5
            return
        end
        local response = utils.parse_json(result.stdout or '')
        if type(response) == 'table' and response.ok == false then
            local detail = trim(response.error or '桥接服务返回错误')
            local stage = trim(response.stage or 'bridge')
            if stage == 'cancelled' then
                state.busy = false
                return
            end
            msg.error('[whisper_realtime] bridge ' .. stage .. ' error: ' .. detail)
            if stage == 'whisper' then
                state.whisper_consecutive_failures = state.whisper_consecutive_failures + 1
                if state.whisper_consecutive_failures >= 2
                    and (whisper_opts.device or 'auto'):lower() == 'auto'
                    and not state.cpu_fallback_used
                    and trigger_cpu_fallback then
                    state.busy = false
                    trigger_cpu_fallback('Whisper CUDA 推理异常/显存不足')
                    return
                end
            else
                state.whisper_consecutive_failures = 0
            end
            show_error_once(bridge_error_message(info, stage))
            state.busy = false
            state.retry_after = mp.get_time() + 1.5
            return
        end
        if type(response) ~= 'table' or type(response.segments) ~= 'table' then
            msg.error('[whisper_realtime] invalid whisper response: '
                .. trim(result.stdout or ''):sub(1, 512))
            show_error_once('Whisper 返回中没有时间戳片段')
            state.busy = false
            state.retry_after = mp.get_time() + 1.5
            return
        end
        state.error_shown = false
        state.whisper_consecutive_failures = 0
        state.retry_after = 0
        local is_live = response.is_live == true
        local live_persist = response.live_persist == true
        local vod_persist = response.vod_persist == true
        state.live_persist = live_persist
        local event_origin = subtitle_start
        if live_persist then
            -- 优先使用桥接端响应时刻测算的 edge_age，彻底免疫首次 yt-dlp / ffmpeg 启动耗时导致的早出偏移
            local current_now = now_time()
            local edge_age = tonumber(response.edge_age)
            local window_duration = tonumber(response.window_duration) or 0
            if current_now and edge_age and window_duration > 0 then
                local window_end_mpv = current_now + cache_duration() - edge_age
                event_origin = window_end_mpv - window_duration
            else
                local t_sent = tonumber(sent_at)
                local edge_wall = tonumber(response.edge_wall)
                local t_recv = tonumber(response.t_recv)
                if current_now and t_sent and edge_wall and t_recv and window_duration > 0 then
                    local edge_lua = t_sent + (edge_wall - t_recv)
                    local window_end_mpv = current_now + cache_duration() - (mp.get_time() - edge_lua)
                    event_origin = window_end_mpv - window_duration
                else
                    event_origin = live_anchor + math.max(0, tonumber(response.capture_started_after) or 0)
                end
            end
        elseif vod_persist then
            event_origin = subtitle_start
        elseif is_live then
            event_origin = live_anchor + math.max(0, tonumber(response.capture_started_after)
                or tonumber(response.capture_offset) or 0)
        elseif not info.seekable then
            event_origin = event_origin + math.max(0, tonumber(response.capture_offset) or 0)
        end
        if response.audio_selection == 'fallback' then
            local fallback_key = tostring(info.page_url or '') .. '|' .. tostring(info.audio and info.audio.lang or '')
            if state.last_audio_fallback_key ~= fallback_key then
                state.last_audio_fallback_key = fallback_key
                mp.osd_message('网页音轨未匹配，Whisper 使用最佳可用音频', 4)
            end
        end
        local source_language = tostring(response.language or ''):lower()
        local zh_origin = source_language:sub(1, 2) == 'zh'
            or source_language:find('chin', 1, true) ~= nil
            or source_language:find('mandarin', 1, true) ~= nil
            or source_language:find('canton', 1, true) ~= nil
            or source_language == 'yue'
        for _, segment in ipairs(response.segments) do add_segment(segment, event_origin, zh_origin) end
        local current = now_time() or event_origin
        refresh_track(current)
        if state.translate_enabled then
            queue_missing_translations()
            pump_translation()
        end
        if live_persist then
            state.next_start = current
        elseif is_live then
            state.next_start = (now_time() or actual_start) + STEP_SECONDS
        else
            state.next_start = event_origin + STEP_SECONDS
        end
        if info.page_url and info.web_kind then state.web_refresh_needed = false end
        state.busy = false
        -- 倍速或高吞吐场景下不等下一个 0.25s tick，立刻尝试衔接下一窗
        if state.enabled and tick then mp.add_timeout(0.01, tick) end
    end)
    state.request_job = job_id
end

local function capture_chunk(token, chunk_start)
    local info, info_err = source_info()
    if not info then
        state.busy = false
        if info_err ~= 'no-audio' then
            show_error_once('当前媒体没有可用音频源')
        end
        return
    end

    local current = now_time() or chunk_start
    local actual_start = info.seekable and chunk_start or current
    local subtitle_start = info.seekable and chunk_start or actual_start
    local live_anchor = current + cache_duration()
    send_audio(token, subtitle_start, live_anchor, info, actual_start)
end

local function probe_server()
    if state.server_state ~= 'starting' or state.probe_job then return end
    state.probe_job = mp.command_native_async({
        name = 'subprocess',
        args = {CURL, '--noproxy', '*', '--silent', '--show-error', '--fail', '--max-time', '1',
            'http://127.0.0.1:' .. tostring(state.port) .. '/'},
        capture_stdout = true,
        capture_stderr = true,
        capture_size = 64 * 1024,
        playback_only = false,
    }, function(success, result)
        state.probe_job = nil
        if not state.enabled or state.server_state ~= 'starting' then return end
        if success and result and result.status == 0 then
            state.server_state = 'ready'
            state.error_shown = false
            state.whisper_consecutive_failures = 0
            local current = now_time()
            if current then
                state.next_start = math.max(0, current - PRE_ROLL_SECONDS)
                state.last_time = current
            end
            local label = state.server_mode == 'cpu' and '实时字幕已开启（CPU 模式）' or '实时字幕已开启'
            mp.osd_message(label, 2)
        end
    end)
end

local tick_timer
local STARTUP_TIMEOUT_SECONDS = 30

trigger_cpu_fallback = function(reason)
    if not state.enabled or state.cpu_fallback_used or not state.bridge_port then return end
    state.cpu_fallback_used = true
    state.server_mode = 'cpu'
    state.server_state = 'starting'
    state.server_started_at = mp.get_time()
    state.whisper_consecutive_failures = 0
    cancel_job('probe_job')
    cancel_job('fallback_job')
    msg.warn('[whisper_realtime] triggering CPU fallback: ' .. tostring(reason))
    mp.osd_message('Whisper CUDA 受限，已自动降级为 CPU 模式…', 4)
    state.fallback_job = mp.command_native_async({
        name = 'subprocess',
        args = {CURL, '--noproxy', '*', '--silent', '--show-error', '--fail', '--max-time', '5',
            '--request', 'POST', 'http://127.0.0.1:' .. tostring(state.bridge_port) .. '/server/fallback-cpu'},
        capture_stdout = true,
        capture_stderr = true,
        capture_size = 64 * 1024,
        playback_only = false,
    }, function(success, result)
        state.fallback_job = nil
        if not state.enabled then return end
        if not success or not result or result.status ~= 0 then
            state.server_state = 'stopped'
            show_error_once('Whisper CPU 降级启动失败')
        end
    end)
end

local function probe_bridge()
    if state.bridge_state ~= 'starting' or state.bridge_probe_job then return end
    if state.bridge_started_at and (mp.get_time() - state.bridge_started_at) > STARTUP_TIMEOUT_SECONDS then
        state.bridge_state = 'stopped'
        cancel_job('bridge_job')
        show_error_once('Whisper 内存桥接服务启动超时（端口可能被占用）')
        return
    end
    state.bridge_probe_job = mp.command_native_async({
        name = 'subprocess',
        args = {CURL, '--noproxy', '*', '--silent', '--show-error', '--fail', '--max-time', '1',
            'http://127.0.0.1:' .. tostring(state.bridge_port) .. '/health'},
        capture_stdout = true,
        capture_stderr = true,
        capture_size = 64 * 1024,
        playback_only = false,
    }, function(success, result)
        state.bridge_probe_job = nil
        if not state.enabled or state.bridge_state ~= 'starting' then return end
        if success and result and result.status == 0 then
            state.bridge_state = 'ready'
            local health = utils.parse_json(result.stdout or '')
            local srv = type(health) == 'table' and type(health.server) == 'table' and health.server or nil
            if srv then
                state.server_mode = tostring(srv.mode or state.server_mode)
                if srv.managed and srv.alive == false and (whisper_opts.device or 'auto'):lower() == 'auto' and not state.cpu_fallback_used then
                    trigger_cpu_fallback('whisper-server CUDA exited during boot')
                end
            end
        end
    end)
end

local function detect_heavy_gpu_pipeline()
    local hits = {}
    local vf = mp.get_property_native('vf')
    if type(vf) == 'table' then
        for _, item in ipairs(vf) do
            if type(item) == 'table' and item.enabled ~= false then
                local raw = tostring(item.name or '') .. ' ' .. utils.format_json(item.params or {})
                local low = raw:lower()
                if (low:find('vapoursynth', 1, true) or low:find('.vpy', 1, true))
                    and not low:find('mvt', 1, true) then
                    for _, pat in ipairs({'rife', 'drba', 'uai', 'artcnn', '_nv', '_dml', '_trt'}) do
                        if low:find(pat, 1, true) then
                            hits[#hits + 1] = 'VapourSynth GPU 滤镜'
                            break
                        end
                    end
                end
            end
        end
    end
    local shaders = mp.get_property_native('glsl-shaders')
    if type(shaders) == 'table' then
        for _, shader in ipairs(shaders) do
            local low = tostring(shader or ''):lower()
            if not low:find('qcom_sgeds', 1, true) and not low:find('adaptive_sharpen', 1, true) then
                for _, pat in ipairs({'artcnn', 'fsrcnnx', 'nnedi3', 'anime4k', 'k7_modernanime', 'esrgan', 'ravui', 'cunny'}) do
                    if low:find(pat, 1, true) then
                        hits[#hits + 1] = '重型超分着色器'
                        break
                    end
                end
            end
        end
    end
    if #hits == 0 then return nil end
    local unique, out = {}, {}
    for _, h in ipairs(hits) do
        if not unique[h] then unique[h] = true; out[#out + 1] = h end
    end
    return table.concat(out, ' + ')
end

local function start_bridge_and_server()
    -- 直接启动 whisper_memory_bridge.py，并由其在 Win32 Job Object + 父进程看门狗内统一托管 whisper-server.exe；
    -- 彻底消除 2 次 PowerShell Start-Process 冷启动、PID 启动窗口竞态与 mpv 强杀时的显存泄漏。
    state.bridge_port = 20800 + math.random(0, 999)
    state.port = 20000 + math.random(0, 799)
    state.bridge_state = 'starting'
    state.server_state = 'starting'
    state.bridge_started_at = mp.get_time()
    state.server_started_at = mp.get_time()
    state.cpu_fallback_used = ((whisper_opts.device or 'auto'):lower() == 'cpu')
    state.server_mode = state.cpu_fallback_used and 'cpu' or 'cuda'
    state.whisper_consecutive_failures = 0

    local token = state.generation
    local mpv_pid = tostring(mp.get_property_number('pid', 0) or 0)
    local device_opt = (whisper_opts.device or 'auto'):lower()
    local threads_opt = tostring(math.max(1, tonumber(whisper_opts.threads) or 4))

    state.bridge_job = mp.command_native_async({
        name = 'subprocess',
        args = {
            PYTHON, REQUEST_BRIDGE,
            '--serve',
            '--port', tostring(state.bridge_port),
            '--parent-pid', mpv_pid,
            '--whisper-exe', WHISPER_SERVER,
            '--whisper-model', WHISPER_MODEL,
            '--whisper-port', tostring(state.port),
            '--whisper-device', device_opt,
            '--whisper-threads', threads_opt,
        },
        capture_stdout = false,
        capture_stderr = true,
        capture_size = 64 * 1024,
        playback_only = false,
    }, function(success, result)
        state.bridge_job = nil
        if token ~= state.generation or not state.enabled then return end
        state.bridge_state = 'stopped'
        state.server_state = 'stopped'
        local detail = trim(result and result.stderr or '')
        if detail ~= '' then
            msg.error('[whisper_realtime] bridge exited unexpectedly: ' .. detail:sub(1, 512))
        end
        show_error_once('Whisper 服务意外退出，请按 Q 重新开启')
    end)
end

local function events_cover_time(target)
    if type(target) ~= 'number' or #state.events == 0 then return false end
    local min_s, max_f = math.huge, -math.huge
    for _, ev in ipairs(state.events) do
        if ev.start < min_s then min_s = ev.start end
        if ev.finish > max_f then max_f = ev.finish end
    end
    return target >= (min_s - 2.0) and target <= (max_f + 2.0)
end

local function reset_timeline(reason, clear_track, refresh_web)
    state.generation = state.generation + 1
    cancel_audio_jobs()
    state.translation_pending = {}
    state.translation_failed = {}
    if clear_track then
        clear_events()
        state.refresh_token = state.refresh_token + 1
        remove_generated_tracks()
    end
    local current = now_time()
    state.last_time = current
    state.next_start = current and math.max(0, current - PRE_ROLL_SECONDS) or nil
    state.retry_after = 0
    state.last_audio_fallback_key = nil
    if refresh_web and web_context() then state.web_refresh_needed = true end
    if reason then msg.debug('[whisper_realtime] timeline reset: ' .. reason) end
end

local function restore_secondary_track_state()
    if state.previous_secondary_sid then
        pcall(mp.set_property, 'secondary-sid', state.previous_secondary_sid)
    end
    pcall(mp.set_property_bool, 'secondary-sub-visibility', state.previous_secondary_visibility)
    if state.previous_secondary_pos ~= nil then
        pcall(mp.set_property, 'secondary-sub-pos', tostring(state.previous_secondary_pos))
    end
    if state.track_mode == 'primary' then
        if state.previous_sid then
            pcall(mp.set_property, 'sid', state.previous_sid)
        end
    end
    pcall(mp.set_property_bool, 'sub-visibility', state.previous_sub_visibility)
    state.track_mode = nil
end

local function stop_bridge_and_server()
    cancel_job('probe_job')
    cancel_job('fallback_job')
    cancel_job('bridge_probe_job')
    cancel_job('bridge_job')
    state.server_pid = nil
    state.bridge_pid = nil
    state.server_state = 'stopped'
    state.bridge_state = 'stopped'
    state.port = nil
    state.bridge_port = nil
end

local function disable()
    if not state.enabled then return end
    state.enabled = false
    mp.set_property_bool('user-data/whisper_realtime/enabled', false)
    if tick_timer then tick_timer:kill() end
    state.generation = state.generation + 1
    cancel_audio_jobs()
    close_remote_sessions()
    clear_remote_subtitles()
    stop_bridge_and_server()
    cleanup_upload_files()
    state.refresh_token = state.refresh_token + 1
    remove_generated_tracks()
    clear_events()
    restore_secondary_track_state()
    state.previous_secondary_sid = nil
    state.previous_secondary_pos = nil
    state.last_time = nil
    state.next_start = nil
    state.seek_hold_until = 0
    state.live_persist = false
    state.translation_cache = {}
    state.translation_pending = {}
    state.translation_failed = {}
    state.translation_busy = false
    state.web_refresh_needed = false
    state.web_context_key = nil
    mp.osd_message('实时字幕已关闭', 2)
end

local function enable()
    if state.enabled then return end
    if not file_exists(WHISPER_SERVER) or not file_exists(WHISPER_MODEL)
        or not file_exists(PYTHON) or not file_exists(REQUEST_BRIDGE) then
        mp.osd_message('找不到 Whisper 文件：' .. WHISPER_ROOT .. '（详见 docs/使用教程.md）', 5)
        return
    end
    if not file_exists('C:\\Program Files\\ffmpeg\\bin\\ffmpeg.exe') and not file_exists('C:\\Windows\\System32\\ffmpeg.exe') then
        msg.warn('[whisper_realtime] ffmpeg was not found at the common Windows paths')
    end

    state.enabled = true
    mp.set_property_bool('user-data/whisper_realtime/enabled', true)
    state.error_shown = false
    state.speed = mp.get_property_number('speed', 1.0) or 1.0
    state.previous_secondary_sid = mp.get_property('secondary-sid')
    state.previous_secondary_visibility = mp.get_property_bool('secondary-sub-visibility', true)
    state.previous_secondary_pos = mp.get_property_number('secondary-sub-pos', 0)
    state.previous_sid = mp.get_property('sid')
    state.previous_sub_visibility = mp.get_property_bool('sub-visibility', true)
    pcall(mp.set_property, 'secondary-sub-pos', '100')
    reset_timeline('enable', true, true)
    start_bridge_and_server()
    if tick_timer then tick_timer:resume() end

    local heavy_gpu = (whisper_opts.device or 'auto'):lower() ~= 'cpu' and detect_heavy_gpu_pipeline() or nil
    if heavy_gpu then
        mp.osd_message('正在启动 Whisper 实时字幕…（检测到 ' .. heavy_gpu .. '，显存不足时将自动降级 CPU）', 5)
    elseif state.server_mode == 'cpu' then
        mp.osd_message('正在启动 Whisper CPU 实时字幕...', 3)
    else
        mp.osd_message('正在启动 Whisper CUDA 实时字幕...', 3)
    end
end

local function toggle()
    local ok, error_message = xpcall(function()
        if state.enabled then disable() else enable() end
    end, debug.traceback)
    if not ok then
        msg.error('[whisper_realtime] toggle failed: ' .. tostring(error_message))
        pcall(mp.set_property, 'user-data/whisper_realtime/last-error', tostring(error_message))
        mp.osd_message('实时字幕切换失败，详见控制台', 4)
    end
end

local function on_playback_time(_, value)
    if not state.enabled or type(value) ~= 'number' then return end
    local threshold = JUMP_THRESHOLD_SECONDS * math.max(1.0, state.speed or 1.0)
    if state.last_time and math.abs(value - state.last_time) > threshold then
        if state.live_persist then
            state.last_time = value
            state.seek_hold_until = mp.get_time() + 0.3
        else
            -- 普通跳转绝不强制刷新 Web VodSession（refresh_web=false），保留已解码内存缓冲；
            -- 若落点仍在已覆盖字幕区间内（如短回退重读），连现有字幕轨也一并保留。
            local keep_cached = events_cover_time(value)
            reset_timeline('playback jump', not keep_cached, false)
            state.last_time = value
            state.seek_hold_until = mp.get_time() + 0.25
        end
    else
        state.last_time = value
    end
end

local function on_pause(_, value)
    local paused = value == true
    if not state.enabled then
        state.paused = paused
        state.pause_since = nil
        return
    end
    local now = mp.get_time()
    if paused and not state.paused then state.pause_since = now end
    if not paused and state.paused and state.pause_since and (now - state.pause_since) > JUMP_THRESHOLD_SECONDS then
        if not state.live_persist then
            local current = now_time()
            local keep_cached = events_cover_time(current)
            -- 暂停恢复绝不销毁 Web VodSession（refresh_web=false）
            reset_timeline('long pause resume', not keep_cached, false)
        end
    end
    state.paused = paused
    if not paused then state.pause_since = nil end
end

local function on_buffering(_, value)
    local buffering = value == true
    if not state.enabled then
        state.buffering = buffering
        state.buffering_since = nil
        return
    end
    local now = mp.get_time()
    if buffering and not state.buffering then state.buffering_since = now end
    if not buffering and state.buffering and state.buffering_since
        and (now - state.buffering_since) > 0.75 then
        if not state.live_persist then
            local current = now_time()
            local keep_cached = events_cover_time(current)
            reset_timeline('cache resume', not keep_cached, false)
        end
    end
    state.buffering = buffering
    if not buffering then state.buffering_since = nil end
end

local function on_cache_buffering(_, value)
    if type(value) == 'number' and value < 100 then
        on_buffering(nil, true)
    elseif type(value) == 'number' then
        on_buffering(nil, false)
    end
end

local function on_speed(_, value)
    if type(value) == 'number' and value > 0 then
        state.speed = value
    end
end

local function on_seek()
    if not state.enabled then return end
    if state.live_persist then
        state.seek_hold_until = mp.get_time() + 0.3
        return
    end
    -- 仅中止在途抓取并等待 playback-time 稳定到目标帧，不销毁 Web VodSession。
    state.generation = state.generation + 1
    cancel_audio_jobs()
    state.next_start = nil
    state.seek_hold_until = mp.get_time() + 0.25
end

local function on_file_loaded()
    if state.enabled then reset_timeline('new file', true, true) end
end

local function on_start_file()
    state.file_generation = state.file_generation + 1
    state.live_persist = false
    state.translation_cache = {}
    state.translation_pending = {}
    state.translation_failed = {}
    if state.enabled then
        close_remote_sessions()
        reset_timeline('start file', true, true)
    end
end

local function on_end_file()
    state.live_persist = false
    if state.enabled then
        close_remote_sessions()
        reset_timeline('end file', true, true)
    end
end

local function on_audio_track_change()
    if state.enabled then
        close_remote_sessions()
        reset_timeline('audio track changed', true, true)
    end
end

local function on_web_context(_, context)
    local key = web_context_key(context)
    if key == state.web_context_key then return end
    state.web_context_key = key
    if state.enabled then reset_timeline('web source context changed', true, true) end
end

tick = function()
    if not state.enabled then return end
    if state.translate_enabled then
        queue_missing_translations()
        pump_translation()
    end
    if state.bridge_state == 'starting' then probe_bridge() end
    if state.server_state == 'starting' then
        if state.server_started_at and (mp.get_time() - state.server_started_at) > STARTUP_TIMEOUT_SECONDS then
            if (whisper_opts.device or 'auto'):lower() == 'auto' and not state.cpu_fallback_used and state.bridge_state == 'ready' then
                trigger_cpu_fallback('Whisper CUDA 启动超时')
                return
            end
            state.server_state = 'stopped'
            show_error_once('Whisper 服务启动超时（请检查端口或显存）')
            return
        end
        if state.bridge_state == 'ready' then probe_server() end
    end
    if state.bridge_state ~= 'ready' or state.server_state ~= 'ready' then return end
    if state.busy or state.paused or state.buffering then return end
    if mp.get_time() < state.retry_after then return end
    if mp.get_time() < state.seek_hold_until then return end

    local current = now_time()
    if not current then return end
    if not state.next_start then state.next_start = math.max(0, current - PRE_ROLL_SECONDS) end
    local catchup_gap = STEP_SECONDS * 1.5 * math.max(1.0, state.speed or 1.0)
    if current - state.next_start > catchup_gap then
        state.next_start = math.max(0, current - PRE_ROLL_SECONDS)
    end
    local ahead_limit = VOD_AHEAD_SECONDS * math.max(1.0, state.speed or 1.0)
    if not state.live_persist and state.next_start - current > ahead_limit then
        return
    end

    local chunk_start = state.next_start
    state.busy = true
    local token = state.generation
    capture_chunk(token, chunk_start)
end

math.randomseed(os.time() + math.floor((mp.get_time() or 0) * 1000))
mp.set_property_bool('user-data/whisper_realtime/enabled', false)
mp.add_key_binding(nil, 'toggle', toggle)
mp.add_key_binding(nil, 'translate', toggle_translate)
mp.observe_property('playback-time', 'number', on_playback_time)
mp.observe_property('pause', 'bool', on_pause)
mp.observe_property('paused-for-cache', 'bool', on_buffering)
mp.observe_property('cache-buffering-state', 'number', on_cache_buffering)
mp.observe_property('speed', 'number', on_speed)
mp.observe_property('aid', 'string', on_audio_track_change)
mp.observe_property('user-data/web_source/context', 'native', on_web_context)
mp.register_event('seek', on_seek)
mp.register_event('start-file', on_start_file)
mp.register_event('file-loaded', on_file_loaded)
mp.register_event('end-file', on_end_file)
mp.register_event('shutdown', disable)
tick_timer = mp.add_periodic_timer(0.25, tick)
tick_timer:kill()
