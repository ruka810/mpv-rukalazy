local mp = require 'mp'
local utils = require 'mp.utils'
local ass = require 'ass'

local M = {}

function M.init(ctx)
    local function finish_loading()
        ctx.loading = false
        ctx.loading_source_path = nil
    end
    ctx.finish_loading = finish_loading

    local function cleanup_pending(token)
        local state = ctx.pending[token]
        ctx.pending[token] = nil
        if state then
            if state.job_handle ~= nil then
                pcall(mp.abort_async_command, state.job_handle)
                state.job_handle = nil
            end
            ctx.cleanup_files(state.files)
        end
    end

    local function clear_all_pending()
        for token in pairs(ctx.pending) do cleanup_pending(token) end
    end

    local function cancel_vod_request(token)
        cleanup_pending(token)
        if token == ctx.request_id then finish_loading() end
    end

    local function fail(message, detail)
        finish_loading()
        if detail and detail ~= '' then mp.msg.warn('[bilibili_danmaku] ' .. detail) end
        mp.osd_message(message, 3)
    end

    local function clear_active_vod()
        local state = ctx.active
        ctx.active = nil
        ctx.vod_overlay:remove()
        mp.set_property_native('user-data/bilibili_danmaku/vod-render-status', {active = false})
        if state then ctx.cleanup_files(state.files) end
    end

    function ctx.rebase_vod_clock(state, playback_time)
        local current = playback_time
        if current == nil then current = mp.get_property_number('playback-time', nil) end
        if current == nil then return end
        state.clock_time = current
        state.clock_updated_at = mp.get_time()
        state.clock_speed = mp.get_property_number('speed', 1) or 1
    end

    function ctx.current_vod_time(state)
        local playback_time = mp.get_property_number('playback-time', nil)
        if state.clock_time == nil or state.clock_updated_at == nil then
            ctx.rebase_vod_clock(state, playback_time)
        end
        if state.clock_time == nil or state.clock_updated_at == nil then return playback_time end
        local stalled = mp.get_property_bool('pause', false)
            or mp.get_property_bool('paused-for-cache', false)
        if stalled then return playback_time or state.clock_time end

        local now = mp.get_time()
        local speed = mp.get_property_number('speed', 1) or 1
        local elapsed = now - state.clock_updated_at
        local predicted = state.clock_time + elapsed * (state.clock_speed or speed)
        if speed ~= state.clock_speed then
            state.clock_time, state.clock_updated_at, state.clock_speed = predicted, now, speed
            predicted = state.clock_time
        end
        if playback_time and math.abs(playback_time - predicted) > 0.15 then
            ctx.rebase_vod_clock(state, playback_time)
            return playback_time
        end
        return predicted
    end

    local function update_vod_render_status(state)
        local now = mp.get_time()
        state.render_started_at = state.render_started_at or now
        state.render_frames = (state.render_frames or 0) + 1
        local elapsed = now - state.render_started_at
        if elapsed < 0.5 then return end
        mp.set_property_native('user-data/bilibili_danmaku/vod-render-status', {
            active = true,
            target_fps = ass.overlay_target_fps(),
            actual_fps = state.render_frames / elapsed,
            clock = 'monotonic',
            paused = false,
        })
        state.render_started_at, state.render_frames = now, 0
    end

    function ctx.render_vod_overlay()
        local state = ctx.active
        if not state then
            ctx.vod_overlay:remove()
            return
        end

        local now = ctx.current_vod_time(state)
        local width, height = mp.get_osd_size()
        if not now or not width or not height or width <= 0 or height <= 0 then return end
        update_vod_render_status(state)

        local stage = state.stage
        local scale_x = width / stage.width
        local scale_y = height / stage.height
        local area_frac = math.max(ctx.area_min, math.min(ctx.area_max, ctx.render_area)) / 100
        local area_stage_limit = stage.height * area_frac
        local start_index = ass.lower_bound(state.events, now - state.max_duration)
        local end_index = ass.upper_bound(state.events, now) - 1
        local events = {}
        local opacity_frac = math.max(0, math.min(1, ctx.render_opacity / 100))
        local alpha = math.max(0, math.min(255, 255 - math.floor((state.opacity or 1) * opacity_frac * 255 + 0.5)))

        for index = start_index, end_index do
            local event = state.events[index]
            local start_time = tonumber(event.start)
            local end_time = tonumber(event['end'])
            if start_time and end_time and start_time <= now and now < end_time then
                local mode = event.mode
                local x, y, alignment
                if mode == 'rtl' or mode == 'ltr' then
                    local progress = (now - start_time) / math.max(end_time - start_time, 0.001)
                    local x_start = tonumber(event.x_start) or 0
                    local x_end = tonumber(event.x_end) or 0
                    x = x_start + (x_end - x_start) * progress
                    y = tonumber(event.y) or 0
                    alignment = 7
                elseif mode == 'top' then
                    x, y, alignment = tonumber(event.x) or 0, tonumber(event.y) or 0, 8
                elseif mode == 'bottom' then
                    x, y, alignment = tonumber(event.x) or 0, tonumber(event.y) or 0, 2
                end

                local in_area = (mode == 'bottom') and (y <= area_stage_limit) or (y < area_stage_limit)
                if alignment and in_area then
                    local color = ass.color_to_ass(event.color)
                    local font_size = math.max(1, tonumber(event.font_size) or state.font_size) * ctx.font_scale
                    local bord = math.max(1.5, font_size * scale_y * 0.04)
                    events[#events + 1] = string.format(
                        '{\\an%d\\pos(%.1f,%.1f)\\fn%s\\fs%.1f\\b1\\bord%.1f\\shad0\\3c&H000000&\\1c&H%s&\\alpha&H%02X&}%s',
                        alignment, x * scale_x, y * scale_y, ctx.DANMAKU_FONT,
                        font_size * scale_y, bord, color, alpha,
                        ass.ass_escape_event(event.text)
                    )
                end
            end
        end

        if #events == 0 then
            ctx.vod_overlay:remove()
            return
        end
        ctx.vod_overlay.res_x, ctx.vod_overlay.res_y = width, height
        ctx.vod_overlay.data = table.concat(events, '\n')
        ctx.vod_overlay:update()
    end

    function ctx.inject_local_vod_danmaku(message, progress_sec, color, mode_num)
        local active = ctx.active
        if not active or not active.events or not active.stage then return end
        local stage = active.stage
        local font_size = active.font_size or stage.font_size or 38
        local now_sec = ctx.current_vod_time(active) or progress_sec or 0
        local start_t = math.max(0, now_sec)
        local ev
        if mode_num == 5 then
            ev = {
                mode = 'top', start = start_t, ['end'] = start_t + 4.5,
                x = stage.width * 0.5, y = font_size * 0.8,
                color = color or 0xFFFFFF, font_size = font_size, text = message,
            }
        elseif mode_num == 4 then
            ev = {
                mode = 'bottom', start = start_t, ['end'] = start_t + 4.5,
                x = stage.width * 0.5, y = stage.height - font_size * 0.4,
                color = color or 0xFFFFFF, font_size = font_size, text = message,
            }
        else
            local text_w = ass.estimate_text_width(message, font_size)
            ev = {
                mode = 'rtl', start = start_t, ['end'] = start_t + 8.0,
                x_start = stage.width + 20, x_end = -text_w - 20, y = font_size * 1.4,
                color = color or 0xFFFFFF, font_size = font_size, text = message,
            }
        end
        local idx = ass.upper_bound(active.events, start_t)
        table.insert(active.events, idx, ev)
        active.max_duration = math.max(active.max_duration or 8.0, ev['end'] - ev.start)
        ctx.render_vod_overlay()
    end

    function ctx.stop_vod(message)
        ctx.request_id = ctx.request_id + 1
        finish_loading()
        clear_all_pending()
        clear_active_vod()
        mp.set_property_native('user-data/bilibili_danmaku/vod-load-status', {phase = 'idle'})
        if ctx.update_render_timer then ctx.update_render_timer() end
        if message then mp.osd_message(message, 2) end
    end

    local function mount_danmaku(path, source_path, token)
        if not ctx.loading or not ctx.enabled.normal or not ctx.is_current_source(source_path) then
            cancel_vod_request(token)
            return
        end
        local file = io.open(path, 'rb')
        local contents = file and file:read('*all') or nil
        if file then file:close() end
        local manifest = contents and utils.parse_json(contents) or nil
        local stage = manifest and manifest.stage or nil
        if type(manifest) ~= 'table' or manifest.version ~= 1 or type(stage) ~= 'table'
            or type(manifest.events) ~= 'table' or tonumber(stage.width) == nil or tonumber(stage.height) == nil then
            cleanup_pending(token)
            fail('弹幕渲染数据加载失败', 'Invalid Bilibili danmaku overlay manifest')
            return
        end
        if tonumber(stage.width) <= 0 or tonumber(stage.height) <= 0 then
            cleanup_pending(token)
            fail('弹幕渲染数据加载失败', 'Invalid Bilibili danmaku overlay stage')
            return
        end

        table.sort(manifest.events, function(a, b)
            return (tonumber(a.start) or 0) < (tonumber(b.start) or 0)
        end)
        local max_duration = 0
        for _, event in ipairs(manifest.events) do
            local start_time, end_time = tonumber(event.start), tonumber(event['end'])
            local duration = start_time and end_time and end_time - start_time or nil
            if type(duration) == 'number' and duration >= 0 then
                max_duration = math.max(max_duration, duration)
            end
        end

        local state = ctx.pending[token]
        if not state then
            if token == ctx.request_id then finish_loading() end
            return
        end
        state.job_handle = nil
        ctx.pending[token] = nil
        ctx.active = {
            source_path = source_path,
            files = state.files,
            events = manifest.events,
            stage = {width = tonumber(stage.width), height = tonumber(stage.height)},
            font = tostring(stage.font or 'Microsoft YaHei'),
            font_size = tonumber(stage.font_size) or 45,
            outline = tonumber(stage.outline) or 1,
            opacity = tonumber(stage.opacity) or 1,
            max_duration = math.max(max_duration, 0.001),
        }
        ctx.rebase_vod_clock(ctx.active)
        finish_loading()
        mp.set_property_native('user-data/bilibili_danmaku/vod-render-status', {
            active = true,
            target_fps = ass.overlay_target_fps(),
            actual_fps = 0,
            clock = 'monotonic',
            paused = mp.get_property_bool('pause', false),
        })
        ctx.render_vod_overlay()
        if ctx.update_render_timer then ctx.update_render_timer() end
        local skipped = tonumber(manifest.skipped_advanced) or 0
        if skipped > 0 then
            mp.osd_message(string.format('已开启 Bilibili 弹幕（已跳过 %d 条高级弹幕）', skipped), 3)
        else
            mp.osd_message('已开启 Bilibili 弹幕', 2)
        end
    end

    function ctx.remove_automatic_bilibili_danmaku()
        if not ctx.current_bilibili_video() then return end
        local ids = {}
        for _, track in ipairs(mp.get_property_native('track-list') or {}) do
            local filename = ctx.path_key(track['external-filename'] or track.external_filename)
            if track.type == 'sub' and (track.lang == 'danmaku' or filename:find('comment.bilibili.com', 1, true)) then
                table.insert(ids, track.id)
            end
        end
        for _, id in ipairs(ids) do
            if mp.get_property_number('sid', 0) == id then mp.set_property_number('sid', 0) end
            if mp.get_property_number('secondary-sid', 0) == id then mp.set_property_number('secondary-sid', 0) end
            pcall(mp.commandv, 'sub-remove', tostring(id))
        end
    end

    local function read_file(path)
        local file = io.open(path, 'rb')
        if not file then return nil end
        local contents = file:read('*all')
        file:close()
        return contents
    end

    local function vod_request_is_current(token, source_path)
        return ctx.loading and token == ctx.request_id and ctx.enabled.normal and ctx.is_current_source(source_path)
    end

    local function start_vod_output_job(token, source_path, phase, args, output_path, decode, on_ready, error_message, error_path)
        local finished = false
        local deadline = mp.get_time() + 20
        mp.set_property_native('user-data/bilibili_danmaku/vod-load-status', {
            phase = phase,
            token = token,
            source = source_path,
        })

        local function abort_job()
            local st = ctx.pending[token]
            if st and st.job_handle ~= nil then
                pcall(mp.abort_async_command, st.job_handle)
                st.job_handle = nil
            end
        end

        local function fail_job(detail)
            if finished then return end
            finished = true
            abort_job()
            if token == ctx.request_id then
                mp.set_property_native('user-data/bilibili_danmaku/vod-load-status', {
                    phase = 'failed',
                    token = token,
                    source = source_path,
                    detail = detail,
                })
                cleanup_pending(token)
                fail(error_message, detail)
            end
        end

        local function watch_output()
            if finished then return end
            if not vod_request_is_current(token, source_path) then
                finished = true
                abort_job()
                cancel_vod_request(token)
                return
            end

            local contents = read_file(output_path)
            local decoded = contents and decode(contents) or nil
            if decoded ~= nil then
                finished = true
                if ctx.pending[token] then ctx.pending[token].job_handle = nil end
                on_ready(decoded)
                return
            end

            local job_error = error_path and read_file(error_path) or nil
            if job_error and job_error ~= '' then
                fail_job(job_error)
                return
            end

            if mp.get_time() >= deadline then
                fail_job('Timed out waiting for ' .. phase .. ' output')
                return
            end
            mp.add_timeout(0.05, watch_output)
        end

        local handle = ctx.run_async(args, function()
            if ctx.pending[token] then ctx.pending[token].job_handle = nil end
        end)
        if ctx.pending[token] then ctx.pending[token].job_handle = handle end
        watch_output()
    end

    local function get_cid_and_download(token, bvid, page, source_path, cid)
        local api_file = ctx.temporary_path(bvid, token, '.api.json')
        local xml_file = ctx.temporary_path(bvid, token, '.xml')
        local overlay_file = ctx.temporary_path(bvid, token, '.overlay.json')
        local error_file = ctx.temporary_path(bvid, token, '.error.txt')
        ctx.pending[token] = {
            files = { api = api_file, xml = xml_file, overlay = overlay_file, error = error_file },
            job_handle = nil,
        }

        local width = math.max(1, mp.get_property_number('video-params/w', 1920))
        local height = math.max(1, mp.get_property_number('video-params/h', 1080))
        local args = {
            ctx.paths.python, ctx.paths.vod_pipeline,
            '--bvid', bvid, '--page', tostring(page), '--width', tostring(width), '--height', tostring(height),
            '--bridge', ctx.paths.bridge, '--fetcher', ctx.paths.bilibili_fetcher, '--converter', ctx.paths.converter,
            '--api-output', api_file, '--xml-output', xml_file, '--overlay-output', overlay_file,
            '--error-output', error_file, '--user-agent', ctx.BILIBILI_USER_AGENT,
        }
        if cid and cid > 0 then
            table.insert(args, '--cid')
            table.insert(args, tostring(cid))
        end
        start_vod_output_job(token, source_path, 'vod-pipeline', args, overlay_file,
            function(contents)
                local manifest = utils.parse_json(contents)
                if type(manifest) == 'table' and manifest.version == 1
                    and type(manifest.stage) == 'table' and type(manifest.events) == 'table' then
                    return manifest
                end
                return nil
            end,
            function()
                mount_danmaku(overlay_file, source_path, token)
            end,
            '加载 Bilibili 弹幕失败', error_file)
    end

    function ctx.start_vod(bvid, page, source_path, cid)
        if ctx.active and ctx.active.source_path == source_path then return end
        if ctx.loading then
            if ctx.loading_source_path == source_path then return end
            ctx.stop_vod()
        end
        if not utils.file_info(ctx.paths.python) or not utils.file_info(ctx.paths.converter)
            or not utils.file_info(ctx.paths.bilibili_fetcher) or not utils.file_info(ctx.paths.vod_pipeline) then
            mp.osd_message('弹幕转换组件不可用', 3)
            return
        end
        ctx.request_id = ctx.request_id + 1
        ctx.loading = true
        ctx.loading_source_path = source_path
        mp.osd_message('正在加载 Bilibili 弹幕', 2)
        get_cid_and_download(ctx.request_id, bvid, page, source_path, cid)
    end
end

return M
