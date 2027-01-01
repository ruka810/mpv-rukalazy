local msg = require 'mp.msg'
local utils = require 'mp.utils'

math.randomseed(os.time() + math.floor(mp.get_time() * 1000000))

local save_dialog = mp.command_native({'expand-path', '~~/tools/select_save_path.ps1'})
local ffmpeg = 'ffmpeg'
local active_temp_files = {}
local active_async_jobs = {}

local function track_temp_file(path)
    if path and path ~= '' then active_temp_files[path] = true end
end

local function remove_temp_file(path)
    if path and path ~= '' then
        os.remove(path)
        active_temp_files[path] = nil
    end
end

local function run_tracked_async(cmd, callback)
    local handle
    handle = mp.command_native_async(cmd, function(success, result, error)
        if handle then active_async_jobs[handle] = nil end
        if callback then callback(success, result, error) end
    end)
    if handle then active_async_jobs[handle] = true end
    return handle
end

local function abort_all_async_jobs()
    for handle in pairs(active_async_jobs) do
        pcall(mp.abort_async_command, handle)
    end
    active_async_jobs = {}
end

-- 定位便携根目录下的 VSPipe.exe（脚本在 portable_config/scripts 内，向上找含 VSPipe.exe 的目录）
local function locate_vspipe()
    local src = debug.getinfo(1, 'S').source:match('^@(.+)') or ''
    local dir = src:match('^(.-)[/\\][^/\\]+$') or ''
    for _ = 1, 6 do
        local file = dir ~= '' and io.open(dir .. '/VSPipe.exe', 'rb')
        if file then
            file:close()
            return dir .. '/VSPipe.exe'
        end
        dir = dir:match('^(.-)[/\\][^/\\]+$') or ''
    end
    return nil
end
local vspipe = locate_vspipe()
local vs_worker = mp.command_native({'expand-path', '~~/tools/capture_vs.py'})
local python = mp.command_native({'expand-path', '~~/../python.exe'})
local EXIT_VS_BYPASSED = 42
local rendered_busy = false
local screenshot_busy = false
local vs_bypass_reason = nil
local export_clip

local clip_start = nil
local clip_source = nil
local shader_clip_start = nil
local shader_clip_source = nil

local image_extensions = {png = true, jpg = true, jpeg = true, webp = true}
local video_extensions = {mkv = true, mp4 = true, webm = true, mov = true}
local text_subtitle_codecs = {
    ass = true, ssa = true, subrip = true, srt = true, webvtt = true, vtt = true,
    mov_text = true, text = true, ttml = true, sami = true, microdvd = true,
    jacosub = true, mpl2 = true, pjs = true, realtext = true,
}

local function trim(value)
    return (value or ''):gsub('^%s+', ''):gsub('%s+$', '')
end

local function file_extension(path)
    return (path and path:match('%.([^%.]+)$') or ''):lower()
end

local function replace_extension(path, extension)
    return (path:gsub('%.([^%.]+)$', '') .. '.' .. extension)
end

local function basename(path)
    return (path or ''):match('([^\\/]+)$') or path or ''
end

local function is_local_path(path)
    if not path or path == '' then return false end
    return not path:match('^%a[%w+.-]*://') and not path:match('^ytdl://')
end

local function log_error(context, detail)
    local msg_text = tostring(detail or 'unknown')
    msg.error('[capture_tools] ' .. context .. ': ' .. msg_text)
    local log_path = mp.command_native({'expand-path', '~~/tools/capture_tools_error.log'})
    local f = io.open(log_path, 'a')
    if f then
        f:write(os.date('%Y-%m-%d %H:%M:%S') .. ' [' .. context .. ']\n' .. msg_text .. '\n\n')
        f:close()
    end
end

local function detect_upscale_shader()
    -- 精确识别超分着色器倍数（修正 NNEDI3 漏检与 AniSD i4 误判为 4x 的问题）
    local shaders = mp.get_property_native('options/glsl-shaders')
    if type(shaders) ~= 'table' then return nil end
    local best = nil
    for _, shader in ipairs(shaders) do
        if type(shader) == 'string' then
            local name = basename(shader):lower()
            local factor = nil
            if name:find('ani4kv2', 1, true)
                or name:find('anisd', 1, true)
                or name:find('nnedi3', 1, true)
                or name:find('anime4k_upscale', 1, true)
                or name:find('anime4k_aio', 1, true)
                or name:find('fsrcnnx', 1, true)
                or name:find('k7_modernanime', 1, true) then
                factor = 2
            else
                -- 仅匹配明确的 x2/x3/x4 放大倍率（不匹配 i2/i4 等训练代号或 win8x4）
                local m = name:match('[_%-]x([234])[_%.%-]')
                    or name:match('[_%-]x([234])%.glsl$')
                factor = tonumber(m)
            end
            if factor and factor > 1 then best = math.max(best or 0, factor) end
        end
    end
    return best
end

local function is_qcom_only_upscale_shader(shader_path)
    return basename(shader_path):lower():find('qcom_sgeds', 1, true) ~= nil
end

local function get_vapoursynth_script()
    -- 从当前 vf 滤镜中提取 vapoursynth 脚本路径（params.file），无则返回 nil
    local vf = mp.get_property_native('options/vf')
    if type(vf) ~= 'table' then return nil end
    for _, item in ipairs(vf) do
        if type(item) == 'table' and item.enabled ~= false and item.name == 'vapoursynth' and type(item.params) == 'table' then
            local file = item.params.file
            if type(file) == 'string' and file ~= '' then
                return mp.command_native({'normalize-path', mp.command_native({'expand-path', file})})
            end
        end
    end
    return nil
end

local function filter_escape(value)
    -- Two levels: filter option parsing, then filter graph parsing.
    return tostring(value):gsub("[\\':]", "\\%0"):gsub('[\\\\%[%],;]', '\\%0')
end

local function cleanup_render(plan)
    if type(plan) == 'table' and plan.shader_file then
        remove_temp_file(plan.shader_file)
        plan.shader_file = nil
    end
end

local function filter_chain(plan)
    if type(plan) == 'table' then return plan.chain end
    return plan
end

local function build_render_chain(scale)
    local filters, shader_sources = {}, {}
    local has_vs = false
    for _, item in ipairs(mp.get_property_native('options/vf') or {}) do
        if item.enabled ~= false and item.name and item.name ~= '' then
            local name = item.name:lower()
            if name == 'vapoursynth' then
                -- Offline VideoSource must see the same input as video_in.
                if has_vs or #filters > 0 then
                    return nil, 'Offline export requires a single VapourSynth filter first in the vf chain'
                end
                has_vs = true
            elseif name == 'lavfi' then
                local params = item.params or {}
                local graph = params.graph or params['@0']
                if not graph then return nil, 'Cannot read lavfi graph' end
                filters[#filters + 1] = graph
            elseif name == 'gpu' or name == 'hwupload' or name == 'sub' then
                return nil, 'Unsupported offline vf filter: ' .. item.name
            else
                local parts = {}
                for key, value in pairs(item.params or {}) do
                    if value ~= nil then
                        parts[#parts + 1] = key .. '=' .. filter_escape(value)
                    end
                end
                table.sort(parts)
                filters[#filters + 1] = item.name .. (#parts > 0 and '=' .. table.concat(parts, ':') or '')
            end
        end
    end

    local factor = scale or 1
    local skipped_qcom = false
    for _, shader in ipairs(mp.get_property_native('options/glsl-shaders') or {}) do
        -- QCOM_SGEDS 仅在输出严格大于输入时触发；1 倍原尺寸导出时必定跳过，直接剔除省去无效 libplacebo 编解码开销
        if factor <= 1 and is_qcom_only_upscale_shader(shader) then
            skipped_qcom = true
        else
            local path = mp.command_native({'expand-path', shader})
            local file, err = io.open(path, 'rb')
            if not file then return nil, 'Cannot read shader: ' .. tostring(err) end
            shader_sources[#shader_sources + 1] = file:read('*a')
            file:close()
        end
    end

    local plan = {
        has_vs = has_vs,
        vs_script = has_vs and get_vapoursynth_script() or nil,
        scale = factor,
        has_shaders = #shader_sources > 0,
        skipped_qcom = skipped_qcom,
    }
    if #shader_sources > 0 then
        local dir = mp.command_native({'expand-path', '~~/tools'})
        plan.shader_file = dir .. '/capture_shader_' .. os.time() .. '_' .. math.random(10000, 99999) .. '.tmp'
        local file, err = io.open(plan.shader_file, 'wb')
        if not file then return nil, 'Cannot create shader bundle: ' .. tostring(err) end
        track_temp_file(plan.shader_file)
        -- One renderer preserves hook ordering and shared intermediate sizes.
        file:write(table.concat(shader_sources, '\n\n'))
        file:close()
        filters[#filters + 1] = 'libplacebo=w=iw*' .. factor .. ':h=ih*' .. factor
            .. ':custom_shader_path=' .. filter_escape(plan.shader_file:gsub('\\', '/'))
    end
    if #filters == 0 and not has_vs then
        if skipped_qcom then
            return nil, '当前仅启用了 QCOM_主缩放锐化（需放大才生效），原尺寸导出无效果；请先开启超分/修复着色器或补帧，或用 I/O 普通截取'
        end
        return nil
    end
    local parts = {}
    if has_vs then parts[#parts + 1] = 'VapourSynth' end
    if #shader_sources > 0 then
        parts[#parts + 1] = factor > 1 and (tostring(factor) .. ' 倍超分着色器') or '着色器'
    end
    plan.summary = #parts > 0 and table.concat(parts, ' + ') or '滤镜'
    plan.chain = #filters > 0 and table.concat(filters, ',') or nil
    return plan
end

local function show(message, duration)
    mp.osd_message(message, duration or 2)
end

-- 独立右上角 ASS 浮动进度卡片（不被常规 OSD 顶掉，导出结束/异常自动移除）
local progress_overlay = mp.create_osd_overlay('ass-events')
local progress_state = nil

local function ass_escape(text)
    return tostring(text or ''):gsub('\\', '\\\239\187\191'):gsub('{', '\\{'):gsub('}', '\\}')
end

local function format_mmss(sec)
    sec = math.max(0, math.floor((tonumber(sec) or 0) + 0.5))
    local h = math.floor(sec / 3600)
    local m = math.floor((sec % 3600) / 60)
    local s = sec % 60
    if h > 0 then
        return string.format('%d:%02d:%02d', h, m, s)
    end
    return string.format('%02d:%02d', m, s)
end

local function make_temp_path(prefix, ext)
    local dir = mp.command_native({'expand-path', '~~/tools'})
    local path = dir .. '/' .. prefix .. '_' .. os.time() .. '_' .. math.random(10000, 99999) .. '.' .. ext
    track_temp_file(path)
    return path
end

local function read_tail(path, max_bytes)
    local f = io.open(path, 'rb')
    if not f then return nil end
    local size = f:seek('end') or 0
    if size > max_bytes then f:seek('set', size - max_bytes) else f:seek('set', 0) end
    local content = f:read('*a')
    f:close()
    return content
end

local function parse_ffmpeg_progress(path)
    local raw = read_tail(path, 4096)
    if not raw or raw == '' then return nil end
    local info = {}
    for line in raw:gmatch('[^\r\n]+') do
        local k, v = line:match('^([%w_]+)=(.*)$')
        if k and v then info[k] = trim(v) end
    end
    local frame = tonumber(info.frame)
    local fps = tonumber(info.fps)
    local out_us = tonumber(info.out_time_us) or tonumber(info.out_time_ms)
    local speed = info.speed and info.speed:match('^([%d%.]+)x')
    return {
        frame = frame,
        fps = fps,
        out_sec = (out_us and out_us > 0) and (out_us / 1000000) or nil,
        speed = tonumber(speed),
        done = info.progress == 'end',
    }
end

local function read_vs_status(path)
    if not path then return nil end
    local f = io.open(path, 'rb')
    if not f then return nil end
    local raw = f:read('*a')
    f:close()
    if not raw or raw == '' then return nil end
    local parsed = utils.parse_json(raw)
    return type(parsed) == 'table' and parsed or nil
end

local function ass_rect_draw(x, y, w, h, r)
    local x2, y2 = x + w, y + h
    if not r or r <= 0 then
        return string.format('m %d %d l %d %d %d %d %d %d', x, y, x2, y, x2, y2, x, y2)
    end
    r = math.min(r, math.floor(w / 2), math.floor(h / 2))
    local c = math.floor(r * 0.55 + 0.5)
    return string.format(
        'm %d %d l %d %d b %d %d %d %d %d %d l %d %d b %d %d %d %d %d %d l %d %d b %d %d %d %d %d %d l %d %d b %d %d %d %d %d %d',
        x + r, y, x2 - r, y, x2 - r + c, y, x2, y + r - c, x2, y + r,
        x2, y2 - r, x2, y2 - r + c, x2 - r + c, y2, x2 - r, y2,
        x + r, y2, x + r - c, y2, x, y2 - r + c, x, y2 - r,
        x, y + r, x, y + r - c, x + r - c, y, x + r, y
    )
end

local function render_progress_card()
    local st = progress_state
    if not st then return end

    local now = mp.get_time()
    local elapsed = math.max(0, now - st.start_wall)

    local vs_status = read_vs_status(st.status_file)
    if vs_status then
        if tonumber(vs_status.total_frames) and tonumber(vs_status.total_frames) > 0 then
            st.total_frames = tonumber(vs_status.total_frames)
        end
        if type(vs_status.detail) == 'string' and vs_status.detail ~= '' then
            st.vs_detail = vs_status.detail
        end
    end

    local fp = st.progress_file and parse_ffmpeg_progress(st.progress_file) or nil
    local pct = nil
    if fp then
        if fp.done then
            pct = 1.0
        elseif st.total_frames and st.total_frames > 0 and fp.frame and fp.frame > 0 then
            pct = math.min(0.999, fp.frame / st.total_frames)
        elseif fp.out_sec and st.duration > 0 then
            pct = math.min(0.999, fp.out_sec / st.duration)
        end
        if (fp.frame and fp.frame > 0) or (fp.out_sec and fp.out_sec > 0) then
            if not st.render_start_wall then st.render_start_wall = now end
        end
    end

    local eta_str = nil
    if pct and pct >= 0.02 and pct < 0.999 then
        local base_elapsed = st.render_start_wall and math.max(0.2, now - st.render_start_wall) or elapsed
        local eta = base_elapsed * (1 - pct) / pct
        eta_str = '预计剩余 ' .. format_mmss(eta)
    end

    local pct_label = pct and string.format('%.0f%%', math.floor(pct * 100 + 0.5)) or '初始化…'
    local detail_line
    if pct and fp then
        local segs = {}
        if st.total_frames and fp.frame then
            segs[#segs + 1] = string.format('%d / %d 帧', math.min(fp.frame, st.total_frames), st.total_frames)
        elseif fp.out_sec then
            segs[#segs + 1] = string.format('%s / %s', format_mmss(math.min(fp.out_sec, st.duration)), format_mmss(st.duration))
        end
        if fp.fps and fp.fps > 0.1 and st.total_frames then
            segs[#segs + 1] = string.format('%.1f fps', fp.fps)
        elseif fp.speed and fp.speed > 0 then
            segs[#segs + 1] = string.format('%.2f 倍速', fp.speed)
        end
        segs[#segs + 1] = eta_str or ('已用 ' .. format_mmss(elapsed))
        detail_line = table.concat(segs, '  ·  ')
    else
        local init_text = st.vs_detail or '正在准备编码与渲染…'
        detail_line = init_text .. '  ·  已用 ' .. format_mmss(elapsed)
    end

    local osd_dims = mp.get_property_native('osd-dimensions')
    local res_x = (type(osd_dims) == 'table' and tonumber(osd_dims.w) and osd_dims.w >= 320) and osd_dims.w or 1280
    local res_y = (type(osd_dims) == 'table' and tonumber(osd_dims.h) and osd_dims.h >= 240) and osd_dims.h or 720
    local scale_ui = math.max(0.85, math.min(1.4, res_y / 720))

    local top_bar_bottom = mp.get_property_number('user-data/uosc/top-bar-bottom', 0) or 0
    local margin = math.floor(18 * scale_ui + 0.5)
    local card_w = math.min(math.floor(410 * scale_ui + 0.5), res_x - margin * 2)
    local pad_x = math.floor(14 * scale_ui + 0.5)
    local pad_y = math.floor(11 * scale_ui + 0.5)
    local title_fs = math.floor(17 * scale_ui + 0.5)
    local sub_fs = math.floor(14 * scale_ui + 0.5)
    local bar_h = math.max(6, math.floor(7 * scale_ui + 0.5))
    local bar_w = card_w - pad_x * 2
    local has_note = type(st.note) == 'string' and st.note ~= ''
    local card_h = pad_y * 2 + title_fs + math.floor(10 * scale_ui) + bar_h + math.floor(10 * scale_ui) + sub_fs
        + (has_note and (math.floor(6 * scale_ui) + sub_fs) or 0)

    local x = res_x - margin - card_w
    local y = math.max(margin, math.floor(top_bar_bottom + 12 * scale_ui + 0.5))

    local bar_x = x + pad_x
    local bar_y = y + pad_y + title_fs + math.floor(9 * scale_ui)
    local detail_y = bar_y + bar_h + math.floor(8 * scale_ui)

    local events = {}
    -- 卡片底板 + 细边框
    events[#events + 1] = string.format(
        '{\\an7\\pos(0,0)\\bord1\\shad0\\1c&H1C1818&\\1a&H18&\\3c&H524848&\\3a&H40&\\p1}%s{\\p0}',
        ass_rect_draw(x, y, card_w, card_h, math.floor(8 * scale_ui + 0.5))
    )
    -- 标题与右上角百分比
    events[#events + 1] = string.format(
        '{\\an7\\pos(%d,%d)\\fnMicrosoft YaHei UI\\fs%d\\b1\\bord0\\shad0\\1c&HF4F2F0&}%s',
        x + pad_x, y + pad_y, title_fs, ass_escape(st.title)
    )
    events[#events + 1] = string.format(
        '{\\an9\\pos(%d,%d)\\fnMicrosoft YaHei UI\\fs%d\\b1\\bord0\\shad0\\1c&HF0B87C&}%s',
        x + card_w - pad_x, y + pad_y, title_fs, ass_escape(pct_label)
    )
    -- 进度条轨道
    events[#events + 1] = string.format(
        '{\\an7\\pos(0,0)\\bord0\\shad0\\1c&H3C3636&\\1a&H10&\\p1}%s{\\p0}',
        ass_rect_draw(bar_x, bar_y, bar_w, bar_h, math.floor(bar_h / 2))
    )
    -- 进度条填充（初始化阶段用滑动高亮条，渲染阶段按百分比填充）
    if pct then
        local fill_w = math.max(bar_h, math.floor(bar_w * pct + 0.5))
        events[#events + 1] = string.format(
            '{\\an7\\pos(0,0)\\bord0\\shad0\\1c&HE6A85C&\\1a&H00&\\p1}%s{\\p0}',
            ass_rect_draw(bar_x, bar_y, math.min(bar_w, fill_w), bar_h, math.floor(bar_h / 2))
        )
    else
        local seg_w = math.max(bar_h * 2, math.floor(bar_w * 0.28 + 0.5))
        local phase = (elapsed * 0.75) % 1.0
        local seg_x = bar_x + math.floor((bar_w - seg_w) * phase + 0.5)
        events[#events + 1] = string.format(
            '{\\an7\\pos(0,0)\\bord0\\shad0\\1c&HBE8C6E&\\1a&H10&\\p1}%s{\\p0}',
            ass_rect_draw(seg_x, bar_y, seg_w, bar_h, math.floor(bar_h / 2))
        )
    end
    -- 详情行
    events[#events + 1] = string.format(
        '{\\an7\\pos(%d,%d)\\fnMicrosoft YaHei UI\\fs%d\\b0\\bord0\\shad0\\1c&HCAC4C0&}%s',
        x + pad_x, detail_y, sub_fs, ass_escape(detail_line)
    )
    if has_note then
        events[#events + 1] = string.format(
            '{\\an7\\pos(%d,%d)\\fnMicrosoft YaHei UI\\fs%d\\b0\\bord0\\shad0\\1c&H8CB8E0&}%s',
            x + pad_x, detail_y + sub_fs + math.floor(5 * scale_ui), sub_fs, ass_escape(st.note)
        )
    end

    progress_overlay.res_x = res_x
    progress_overlay.res_y = res_y
    progress_overlay.data = table.concat(events, '\n')
    progress_overlay:update()
end

local function stop_progress()
    local st = progress_state
    progress_state = nil
    if st then
        if st.timer then st.timer:kill() end
        if st.progress_file then remove_temp_file(st.progress_file) end
        if st.status_file then remove_temp_file(st.status_file) end
    end
    progress_overlay:remove()
end

local function start_progress(opts)
    stop_progress()
    local progress_file = make_temp_path('capture_progress', 'tmp')
    local status_file = opts.use_vs_status and make_temp_path('capture_vs_status', 'tmp') or nil
    progress_state = {
        title = opts.title or '正在导出视频片段',
        note = opts.note,
        duration = math.max(0.01, tonumber(opts.duration) or 1),
        start_wall = mp.get_time(),
        render_start_wall = nil,
        progress_file = progress_file,
        status_file = status_file,
        total_frames = nil,
        vs_detail = opts.init_detail,
        timer = nil,
    }
    progress_state.timer = mp.add_periodic_timer(0.25, render_progress_card)
    render_progress_card()
    return progress_file, status_file
end

local function reset_progress_for_retry(note)
    if not progress_state then return nil end
    if progress_state.progress_file then
        local f = io.open(progress_state.progress_file, 'wb')
        if f then f:close() end
    end
    progress_state.render_start_wall = nil
    progress_state.note = note
    render_progress_card()
    return progress_state.progress_file
end

local function run_powershell(mode, extra, callback)
    local args = {
        'powershell', '-NoProfile', '-NonInteractive', '-WindowStyle', 'Hidden',
        '-STA', '-ExecutionPolicy', 'Bypass', '-File', save_dialog, '-Mode', mode,
    }
    for _, value in ipairs(extra or {}) do table.insert(args, value) end
    run_tracked_async({
        name = 'subprocess', args = args, capture_stdout = true, capture_stderr = true,
        playback_only = false,
    }, function(success, result)
        if not success or not result or result.status ~= 0 then
            callback(nil)
            return
        end
        local output = trim(result.stdout)
        callback(output ~= '' and output or nil)
    end)
end

local function choose_path(mode, suggested_path, callback)
    local extra = {}
    if suggested_path and suggested_path ~= '' then
        extra = {'-SuggestedPath', suggested_path}
    end
    run_powershell(mode, extra, callback)
end

local function choose_subtitle_action(message, callback)
    run_powershell('subtitle-warning', {'-Warning', message}, callback)
end

local function with_paused_video(callback)
    local was_paused = mp.get_property_bool('pause', false)
    mp.set_property_bool('pause', true)
    callback(function() mp.set_property_bool('pause', was_paused) end)
end

local function screenshot_original()
    if screenshot_busy then show('正在保存截图，请稍候', 2); return end
    screenshot_busy = true
    with_paused_video(function(resume)
        local function done()
            screenshot_busy = false
            resume()
        end
        choose_path('image', nil, function(path)
            if not path then
                done()
                return
            end
            if not image_extensions[file_extension(path)] then
                done()
                show('截图格式仅支持 PNG、JPEG 或 WebP', 3)
                return
            end
            mp.command_native_async({
                name = 'screenshot-to-file', filename = path, flags = 'video',
            }, function(success, _, error)
                done()
                if success then
                    show('已保存原始截图：' .. path, 3)
                else
                    msg.error('[capture_tools] screenshot failed: ' .. tostring(error))
                    show('原始截图失败', 3)
                end
            end)
        end)
    end)
end

local function screenshot_window()
    if screenshot_busy then show('正在保存截图，请稍候', 2); return end
    screenshot_busy = true
    with_paused_video(function(resume)
        local function done()
            screenshot_busy = false
            resume()
        end
        choose_path('image', nil, function(path)
            if not path then
                done()
                return
            end
            if not image_extensions[file_extension(path)] then
                done()
                show('截图格式仅支持 PNG、JPEG 或 WebP', 3)
                return
            end
            mp.command_native_async({
                name = 'screenshot-to-file', filename = path, flags = 'scaled+subtitles',
            }, function(success, _, error)
                done()
                if success then
                    show('已保存窗口截图：' .. path, 3)
                else
                    msg.error('[capture_tools] screenshot failed: ' .. tostring(error))
                    show('窗口截图失败', 3)
                end
            end)
        end)
    end)
end

local function screenshot_rendered()
    if rendered_busy then show('正在执行导出或渲染任务，请稍候', 3); return end
    local path = mp.get_property('path')
    local time = mp.get_property_number('time-pos')
    if not is_local_path(path) or not time then
        show('渲染截图仅支持本地视频', 3)
        return
    end
    local chain, render_error = build_render_chain(detect_upscale_shader())
    if not chain then
        show(render_error or '当前未启用 vf 滤镜或着色器，无法渲染截图', 3)
        return
    end
    if chain.has_vs then
        cleanup_render(chain)
        show('补帧画面请使用原始截图或窗口截图；离线渲染请使用 Ctrl+Shift+I/O', 4)
        return
    end
    rendered_busy = true
    with_paused_video(function(resume)
        local function done()
            cleanup_render(chain)
            rendered_busy = false
            resume()
        end
        choose_path('image', nil, function(output)
            if not output then
                done()
                return
            end
            if not image_extensions[file_extension(output)] then
                done()
                show('截图格式仅支持 PNG、JPEG 或 WebP', 3)
                return
            end
            local args = {
                ffmpeg, '-hide_banner', '-loglevel', 'error', '-y',
                '-ss', string.format('%.6f', time), '-i', path,
                '-frames:v', '1', '-vf', filter_chain(chain) or 'null', '-map', '0:v:0', output,
            }
            run_tracked_async({
                name = 'subprocess', args = args, capture_stderr = true, playback_only = false,
            }, function(success, result)
                done()
                if success and result and result.status == 0 then
                    show('已保存渲染截图：' .. output, 3)
                else
                    log_error('rendered screenshot failed', result and result.stderr or 'unknown')
                    show('渲染截图失败，详情见 portable_config/tools/capture_tools_error.log', 3)
                end
            end)
        end)
    end)
end

local function is_external_subtitle(track)
    return track.external == true or (track['external-filename'] or '') ~= ''
end

local function subtitle_codec(track)
    local codec = (track.codec or ''):lower()
    if codec ~= '' then return codec end
    return file_extension(track['external-filename'])
end

local function is_text_subtitle(track)
    return text_subtitle_codecs[subtitle_codec(track)] == true
end

local function subtitle_label(record)
    local track = record.track
    if track.title and track.title ~= '' then return track.title end
    if track.lang and track.lang ~= '' then return track.lang end
    local filename = basename(track['external-filename'])
    if filename ~= '' then return filename end
    return '字幕轨 ' .. tostring(record.index + 1)
end

local function collect_subtitle_tracks()
    local embedded, external = {}, {}
    local embedded_index = 0
    local seen_external_paths = {}
    for _, track in ipairs(mp.get_property_native('track-list') or {}) do
        if track.type == 'sub' then
            if is_external_subtitle(track) then
                local filename = track['external-filename']
                if filename and filename ~= '' and not seen_external_paths[filename] then
                    table.insert(external, {track = track, path = filename, index = #external})
                    seen_external_paths[filename] = true
                end
            else
                table.insert(embedded, {track = track, index = embedded_index})
                embedded_index = embedded_index + 1
            end
        end
    end
    return embedded, external
end

local function incompatible_subtitles(container, embedded, external)
    if container == 'mkv' then return {} end
    local incompatible = {}
    for _, record in ipairs(embedded) do
        if not is_text_subtitle(record.track) then table.insert(incompatible, record) end
    end
    for _, record in ipairs(external) do
        if not is_text_subtitle(record.track) then table.insert(incompatible, record) end
    end
    return incompatible
end

local function append(args, values)
    for _, value in ipairs(values) do table.insert(args, value) end
end

local function is_incompatible(record, incompatible)
    for _, item in ipairs(incompatible) do
        if item == record then return true end
    end
    return false
end

local function append_subtitle_metadata(args, output_index, record)
    local track = record.track
    if track.title and track.title ~= '' then
        append(args, {'-metadata:s:s:' .. output_index, 'title=' .. track.title})
    end
    if track.lang and track.lang ~= '' and track.lang ~= 'und' then
        append(args, {'-metadata:s:s:' .. output_index, 'language=' .. track.lang})
    end
end

local function build_vs_export_args(source, start_time, duration, output, container, embedded, external, incompatible, copy_audio, vf_chain, pipe_name, progress_file)
    -- 输入 0 = stdin（二进制 y4m），输入 1 = 源文件（音频/内嵌字幕）
    local args = {
        ffmpeg, '-hide_banner', '-loglevel', 'error', '-y',
    }
    if progress_file and progress_file ~= '' then
        append(args, {'-progress', progress_file, '-stats_period', '0.3'})
    end
    append(args, {
        '-i', pipe_name,
        '-ss', string.format('%.6f', start_time), '-t', string.format('%.6f', duration),
        '-i', source,
    })

    local external_inputs = {}
    for _, record in ipairs(external) do
        if not is_incompatible(record, incompatible) then
            append(args, {'-ss', string.format('%.6f', start_time), '-i', record.path})
            record.input_index = #external_inputs + 2
            table.insert(external_inputs, record)
        end
    end

    if filter_chain(vf_chain) and filter_chain(vf_chain) ~= '' then
        append(args, {'-vf', filter_chain(vf_chain)})
    end

    append(args, {'-map', '0:v:0', '-map', '1:a?'})
    local output_subtitle_index = 0
    for _, record in ipairs(embedded) do
        if not is_incompatible(record, incompatible) then
            append(args, {'-map', '1:s:' .. record.index .. '?'})
            append_subtitle_metadata(args, output_subtitle_index, record)
            output_subtitle_index = output_subtitle_index + 1
        end
    end
    for _, record in ipairs(external_inputs) do
        append(args, {'-map', record.input_index .. ':s:0?'})
        append_subtitle_metadata(args, output_subtitle_index, record)
        output_subtitle_index = output_subtitle_index + 1
    end

    if container == 'webm' then
        append(args, {
            '-c:v', 'libvpx-vp9', '-crf', '32', '-b:v', '0',
            '-c:a', 'libopus', '-b:a', '128k', '-c:s', 'webvtt',
        })
    else
        append(args, {'-c:v', 'libx264', '-preset', 'veryfast', '-crf', '18'})
        if copy_audio then
            append(args, {'-c:a', 'copy'})
        else
            append(args, {'-c:a', 'aac', '-b:a', '192k'})
        end
        append(args, {'-c:s', container == 'mkv' and 'copy' or 'mov_text'})
    end

    -- Drop negative audio/subtitle preroll retained by input seeking + stream copy.
    append(args, {'-ss', '0', '-t', string.format('%.6f', duration), '-pix_fmt', 'yuv420p', '-map_metadata', '1', '-map_chapters', '-1', output})
    return args
end

local function export_clip_vs(source, start_time, duration, output, container, embedded, external, incompatible, resume, vf_chain, clear_state)
    local job_path = mp.command_native({'expand-path', '~~/tools'})
        .. '/capture_vs_' .. os.time() .. '_' .. math.random(10000, 99999) .. '.tmp'
    local function fallback_to_ffmpeg(reason)
        stop_progress()
        remove_temp_file(job_path)
        local clean = trim(reason)
        local detail = clean ~= '' and ('（' .. clean .. '）') or ''
        local start_msg = filter_chain(vf_chain)
            and ('当前视频超出 VS 滤镜范围' .. detail .. '，已跳过补帧并继续导出其余滤镜/着色器…')
            or ('当前视频超出 VS 滤镜范围' .. detail .. '，已跳过补帧并按原画面导出…')
        export_clip(source, start_time, duration, output, container, embedded, external, incompatible, resume, vf_chain, clear_state, {
            start_msg = start_msg,
            done_tag = '已跳过不支持的 VS 滤镜',
        })
    end
    local function complete(success, result, audio_reencoded)
        stop_progress()
        remove_temp_file(job_path)
        resume()
        if success and result and result.status == 0 then
            if clear_state then clear_state() end
            local notes = {}
            if vf_chain and vf_chain.skipped_qcom then notes[#notes + 1] = '已跳过原尺寸无效的 QCOM' end
            if audio_reencoded then notes[#notes + 1] = '音频已转换为 AAC' end
            local suffix = #notes > 0 and ('（' .. table.concat(notes, '，') .. '）') or ''
            show('视频片段已导出' .. suffix .. '：' .. output, 4)
        else
            log_error('vspipe/ffmpeg export failed', result and (result.stderr or result.error_string) or 'unknown error')
            show('视频导出失败，详情见 portable_config/tools/capture_tools_error.log', 4)
        end
    end
    if vs_bypass_reason then
        fallback_to_ffmpeg(vs_bypass_reason)
        return
    end
    if not vspipe then
        complete(false, {stderr = 'VSPipe.exe not found'})
        return
    end
    local title = '离线渲染：' .. ((vf_chain and vf_chain.summary) or 'VapourSynth')
    local note = (vf_chain and vf_chain.skipped_qcom) and '原尺寸导出已跳过无效 QCOM，仅渲染有效滤镜' or nil
    local progress_file, status_file = start_progress({
        title = title,
        note = note,
        duration = duration,
        use_vs_status = true,
        init_detail = '正在启动 VapourSynth…',
    })
    local function run(copy_audio)
        local job = {
            source = mp.command_native({'normalize-path', source}),
            script = vf_chain.vs_script, vspipe = vspipe,
            start = start_time, duration = duration,
            container_fps = mp.get_property_number('container-fps'),
            status_file = status_file,
            ffmpeg_args = build_vs_export_args(source, start_time, duration, output, container,
                embedded, external, incompatible, copy_audio, vf_chain, 'pipe:0', progress_file),
        }
        local file, err = io.open(job_path, 'wb')
        if not file then complete(false, {stderr = err}); return end
        track_temp_file(job_path)
        file:write(utils.format_json(job))
        file:close()
        local ppid = tostring(mp.get_property_number('pid', 0) or 0)
        run_tracked_async({
            name = 'subprocess', args = {python, vs_worker, job_path, '--ppid', ppid},
            capture_stderr = true, playback_only = false,
        }, function(success, result)
            if success and result and result.status == 0 then
                complete(true, result, not copy_audio)
            elseif success and result and result.status == EXIT_VS_BYPASSED then
                fallback_to_ffmpeg(result.stderr)
            elseif copy_audio and (container == 'mp4' or container == 'mov')
                and result and (result.stderr or ''):match('not currently supported in container') then
                reset_progress_for_retry('音频格式不兼容当前容器，正在转码 AAC 重试…')
                run(false)
            else
                complete(false, result, not copy_audio)
            end
        end)
    end
    run(true)
end

local function build_export_args(source, start_time, duration, output, container, embedded, external, incompatible, copy_audio, vf_chain, progress_file)
    -- 使用输入端精确寻址（-ss 位于每个 -i 之前），避免长视频从 00:00:00 全程软解；
    -- 输出端配合 -ss 0 丢弃 -c:a copy 带来的负时间戳预卷，保证 MP4/MKV 的内嵌与外挂字幕毫秒级同步。
    local ss_str = string.format('%.6f', start_time)
    local args = {
        ffmpeg, '-hide_banner', '-loglevel', 'error', '-y',
    }
    if progress_file and progress_file ~= '' then
        append(args, {'-progress', progress_file, '-stats_period', '0.3'})
    end
    append(args, {'-ss', ss_str, '-i', source})

    local external_inputs = {}
    for _, record in ipairs(external) do
        if not is_incompatible(record, incompatible) then
            append(args, {'-ss', ss_str, '-i', record.path})
            record.input_index = #external_inputs + 1
            table.insert(external_inputs, record)
        end
    end

    if filter_chain(vf_chain) and filter_chain(vf_chain) ~= '' then
        append(args, {'-vf', filter_chain(vf_chain)})
    end

    append(args, {'-ss', '0', '-t', string.format('%.6f', duration), '-map', '0:v:0', '-map', '0:a?'})
    local output_subtitle_index = 0
    for _, record in ipairs(embedded) do
        if not is_incompatible(record, incompatible) then
            append(args, {'-map', '0:s:' .. record.index .. '?'})
            append_subtitle_metadata(args, output_subtitle_index, record)
            output_subtitle_index = output_subtitle_index + 1
        end
    end
    for _, record in ipairs(external_inputs) do
        append(args, {'-map', record.input_index .. ':s:0?'})
        append_subtitle_metadata(args, output_subtitle_index, record)
        output_subtitle_index = output_subtitle_index + 1
    end

    if container == 'webm' then
        append(args, {
            '-c:v', 'libvpx-vp9', '-crf', '32', '-b:v', '0',
            '-c:a', 'libopus', '-b:a', '128k', '-c:s', 'webvtt',
        })
    else
        append(args, {'-c:v', 'libx264', '-preset', 'veryfast', '-crf', '18', '-pix_fmt', 'yuv420p'})
        if copy_audio then
            append(args, {'-c:a', 'copy'})
        else
            append(args, {'-c:a', 'aac', '-b:a', '192k'})
        end
        append(args, {'-c:s', container == 'mkv' and 'copy' or 'mov_text'})
    end

    append(args, {'-map_metadata', '0', '-map_chapters', '-1', output})
    return args
end

local function is_container_audio_incompat(stderr)
    local text = tostring(stderr or ''):lower()
    return text:find('not currently supported in container', 1, true) ~= nil
        or text:find('could not find tag for codec', 1, true) ~= nil
        or text:find('track 1: codec frame size is not set', 1, true) ~= nil
end

export_clip = function(source, start_time, duration, output, container, embedded, external, incompatible, resume, vf_chain, clear_state, notice)
    local function complete(success, result, audio_reencoded)
        stop_progress()
        resume()
        if success and result and result.status == 0 then
            if clear_state then clear_state() end
            local notes = {}
            if notice and notice.done_tag then notes[#notes + 1] = notice.done_tag end
            if type(vf_chain) == 'table' and vf_chain.skipped_qcom then notes[#notes + 1] = '已跳过原尺寸无效的 QCOM' end
            if audio_reencoded then notes[#notes + 1] = '音频已转换为 AAC' end
            local suffix = #notes > 0 and ('（' .. table.concat(notes, '，') .. '）') or ''
            show('视频片段已导出' .. suffix .. '：' .. output, 4)
        else
            log_error('ffmpeg export failed', result and (result.stderr or result.error_string) or 'unknown error')
            show('视频导出失败，详情见 portable_config/tools/capture_tools_error.log', 4)
        end
    end

    local title = (type(vf_chain) == 'table' and vf_chain.summary)
        and ('离线渲染：' .. vf_chain.summary)
        or '正在导出视频片段'
    local note = (notice and notice.start_msg)
        or (type(vf_chain) == 'table' and vf_chain.skipped_qcom and '原尺寸导出已跳过无效 QCOM' or nil)
    local progress_file = start_progress({
        title = title,
        note = note,
        duration = duration,
        use_vs_status = false,
        init_detail = '正在启动 FFmpeg 编码…',
    })

    local function run(copy_audio)
        local args = build_export_args(source, start_time, duration, output, container, embedded, external, incompatible, copy_audio, vf_chain, progress_file)
        run_tracked_async({
            name = 'subprocess', args = args, capture_stderr = true, playback_only = false,
        }, function(success, result)
            if success and result and result.status == 0 then
                complete(true, result, not copy_audio)
            elseif copy_audio and (container == 'mp4' or container == 'mov')
                and result and is_container_audio_incompat(result.stderr) then
                reset_progress_for_retry('音频格式不兼容当前容器，正在转码 AAC 重试…')
                run(false)
            else
                complete(false, result, not copy_audio)
            end
        end)
    end

    run(true)
end

local function start_clip()
    local path = mp.get_property('path')
    local time = mp.get_property_number('time-pos')
    if not is_local_path(path) or not time then
        show('I 仅支持本地视频设置截取起点', 3)
        return
    end
    clip_start = math.max(0, time)
    clip_source = path
    show(string.format('已设置截取起点：%s', mp.get_property_osd('time-pos')), 3)
end

local function finish_clip_core(start_time, path, vf_chain, clear_state, exporter)
    local time = mp.get_property_number('time-pos')
    if not time or time <= start_time then
        cleanup_render(vf_chain)
        show('终点必须晚于起点', 3)
        return
    end
    if not is_local_path(path) then
        cleanup_render(vf_chain)
        show('仅支持本地视频导出', 3)
        return
    end

    local duration = time - start_time
    with_paused_video(function(restore_pause)
        rendered_busy = true
        local function resume()
            cleanup_render(vf_chain)
            rendered_busy = false
            restore_pause()
        end
        choose_path('video', nil, function(output)
            if not output then
                resume()
                return
            end
            local full_output = mp.command_native({'normalize-path', output}):gsub('\\', '/'):lower()
            local full_source = mp.command_native({'normalize-path', path}):gsub('\\', '/'):lower()
            if full_output == full_source then
                resume()
                show('导出路径不能覆盖源视频', 3)
                return
            end
            local container = file_extension(output)
            if not video_extensions[container] then
                resume()
                show('视频格式仅支持 MKV、MP4、WebM 或 MOV', 3)
                return
            end

            local embedded, external = collect_subtitle_tracks()
            local incompatible = incompatible_subtitles(container, embedded, external)
            local exporter_fn = exporter or export_clip
            if #incompatible == 0 then
                exporter_fn(path, start_time, duration, output, container, embedded, external, incompatible, resume, vf_chain, clear_state)
                return
            end

            local labels = {}
            for _, record in ipairs(incompatible) do table.insert(labels, ' - ' .. subtitle_label(record)) end
            local warning = table.concat(labels, '\n')
            choose_subtitle_action(warning, function(action)
                if action == 'omit' then
                    exporter_fn(path, start_time, duration, output, container, embedded, external, incompatible, resume, vf_chain, clear_state)
                elseif action == 'mkv' then
                    choose_path('video-mkv', replace_extension(output, 'mkv'), function(mkv_output)
                        if mkv_output then
                            exporter_fn(path, start_time, duration, mkv_output, 'mkv', embedded, external, {}, resume, vf_chain, clear_state)
                        else
                            resume()
                        end
                    end)
                else
                    resume()
                end
            end)
        end)
    end)
end

local function finish_clip()
    if rendered_busy then show('正在导出，请等待当前任务完成', 3); return end
    local path = mp.get_property('path')
    if not clip_start or clip_source ~= path then
        show('请先按 I 设置截取起点', 3)
        return
    end
    finish_clip_core(clip_start, path, nil, function()
        clip_start, clip_source = nil, nil
    end)
end

local function start_clip_rendered()
    local path = mp.get_property('path')
    local time = mp.get_property_number('time-pos')
    if not is_local_path(path) or not time then
        show('Ctrl+Shift+I 仅支持本地视频设置起点', 3)
        return
    end
    shader_clip_start = math.max(0, time)
    shader_clip_source = path
    show(string.format('已设置渲染导出起点：%s', mp.get_property_osd('time-pos')), 3)
end

local function finish_clip_rendered()
    if rendered_busy then show('正在导出，请等待当前任务完成', 3); return end
    local path = mp.get_property('path')
    if not shader_clip_start or shader_clip_source ~= path then
        show('请先按 Ctrl+Shift+I 设置起点', 3)
        return
    end
    -- 自动按当前超分着色器检测倍数（无超分则原分辨率 1x），不再手动选择
    local scale = detect_upscale_shader()
    local chain, render_error = build_render_chain(scale)
    if render_error then show(render_error, 5); return end
    -- 检测到 vapoursynth 滤镜（如 RIFE 补帧）时改用 VSPipe 离线渲染，确保补帧效果生效；
    -- 此时着色器链可为空（仅补帧、无着色器的情况也能导出）
    if chain and chain.has_vs then
        finish_clip_core(shader_clip_start, path, chain, function()
            shader_clip_start, shader_clip_source = nil, nil
        end, export_clip_vs)
        return
    end
    if not chain then
        show('当前未启用 vf 滤镜或着色器，无法渲染导出', 3)
        return
    end
    finish_clip_core(shader_clip_start, path, chain, function()
        shader_clip_start, shader_clip_source = nil, nil
    end)
end

mp.enable_messages('error')

mp.register_event('log-message', function(event)
    if event and event.prefix == 'vapoursynth' and type(event.text) == 'string' then
        local reason = event.text:match('([^\r\n]*已临时中止[^\r\n]*)')
        if reason then
            reason = reason:gsub('^%s*Python%s+exception:%s*', ''):gsub('^%s*Exception:%s*', ''):gsub('%s+$', '')
            vs_bypass_reason = reason
        end
    end
end)

mp.observe_property('options/vf', 'native', function()
    vs_bypass_reason = nil
end)

mp.register_event('start-file', function()
    vs_bypass_reason = nil
end)

mp.register_event('file-loaded', function()
    if clip_source and clip_source ~= mp.get_property('path') then
        clip_start, clip_source = nil, nil
    end
    if shader_clip_source and shader_clip_source ~= mp.get_property('path') then
        shader_clip_start, shader_clip_source = nil, nil
    end
end)

mp.register_event('shutdown', function()
    abort_all_async_jobs()
    stop_progress()
    for path in pairs(active_temp_files) do
        os.remove(path)
    end
    active_temp_files = {}
end)

mp.add_key_binding(nil, 'capture-screenshot-original', screenshot_original)
mp.add_key_binding(nil, 'capture-screenshot-rendered', screenshot_rendered)
mp.add_key_binding(nil, 'capture-start-clip', start_clip)
mp.add_key_binding(nil, 'capture-finish-clip', finish_clip)
mp.add_key_binding(nil, 'capture-start-clip-rendered', start_clip_rendered)
mp.add_key_binding(nil, 'capture-finish-clip-rendered', finish_clip_rendered)
