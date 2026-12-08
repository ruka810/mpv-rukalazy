local mp = require 'mp'
local utils = require 'mp.utils'
local ass = require 'ass'

local M = {}

function M.init(ctx)
    local live_close_binding_active = false
    local live_close_target = nil
    local live_close_binding_name = 'bilibili_danmaku-live-superchat-close'
    local last_live_render_active = nil

    local function prune_pending_self_messages(state, now)
        local entries = state.pending_self_messages or {}
        for index = #entries, 1, -1 do
            if entries[index].expires_at <= now then table.remove(entries, index) end
        end
    end

    function ctx.track_pending_self_message(state, request_id, text)
        if not state then return nil end
        local now = mp.get_time()
        prune_pending_self_messages(state, now)
        local entry = {
            request_id = request_id,
            text = ass.normalized_live_text(text),
            expires_at = now + 15,
            received = false,
            echoed = false,
        }
        state.pending_self_messages = state.pending_self_messages or {}
        state.pending_self_messages[#state.pending_self_messages + 1] = entry
        return entry
    end

    function ctx.remove_pending_self_message(state, entry)
        if not state or not entry then return end
        for index = #(state.pending_self_messages or {}), 1, -1 do
            if state.pending_self_messages[index] == entry then
                table.remove(state.pending_self_messages, index)
                return
            end
        end
    end

    local function find_pending_self_message(state, text)
        if not state then return nil end
        prune_pending_self_messages(state, mp.get_time())
        text = ass.normalized_live_text(text)
        for _, entry in ipairs(state.pending_self_messages or {}) do
            if entry.text == text then return entry end
        end
    end

    local function clear_live_close_binding()
        if live_close_binding_active then mp.remove_key_binding(live_close_binding_name) end
        live_close_binding_active, live_close_target = false, nil
    end

    function ctx.update_live_status()
        local state = ctx.live_state
        if not state then
            mp.set_property_native('user-data/bilibili_danmaku/live-status', {
                active = false, connected = false, received_normal = 0, rendered_normal = 0,
            })
            return
        end
        mp.set_property_native('user-data/bilibili_danmaku/live-status', {
            active = true,
            connected = state.ready == true,
            room_id = state.room_id,
            received_normal = state.received_normal or 0,
            rendered_normal = state.rendered_normal or 0,
            received_superchat = state.received_superchat or 0,
            rendered_superchat = state.rendered_superchat or 0,
            last_error = state.last_error or '',
        })
    end

    local function prune_live_items(state, now)
        for index = #(state.normal or {}), 1, -1 do
            if state.normal[index].expires_at <= now then table.remove(state.normal, index) end
        end
        for index = #(state.cards or {}), 1, -1 do
            if state.cards[index].expires_at <= now then table.remove(state.cards, index) end
        end
    end

    function ctx.refresh_live_close_target()
        local state = ctx.live_state
        local mouse = mp.get_property_native('mouse-pos') or {}
        local hovered = nil
        if state and type(mouse.x) == 'number' and type(mouse.y) == 'number' then
            for _, card in ipairs(state.cards or {}) do
                local zone = card.close_zone
                if zone and mouse.x >= zone.ax and mouse.x <= zone.bx and mouse.y >= zone.ay and mouse.y <= zone.by then
                    hovered = card
                    break
                end
            end
        end
        if hovered then
            live_close_target = hovered.id
            if not live_close_binding_active then
                mp.add_forced_key_binding('MBTN_LEFT', live_close_binding_name, function()
                    local current = ctx.live_state
                    if not current or not live_close_target then return end
                    for index = #(current.cards or {}), 1, -1 do
                        if current.cards[index].id == live_close_target then
                            table.remove(current.cards, index)
                            break
                        end
                    end
                    clear_live_close_binding()
                end)
                live_close_binding_active = true
            end
        else
            clear_live_close_binding()
        end
    end

    function ctx.live_close_binding_is_active()
        return live_close_binding_active
    end

    function ctx.render_live_overlay()
        local state = ctx.live_state
        if not state then
            clear_live_close_binding()
            ctx.live_overlay:remove()
            return
        end

        local width, height = mp.get_osd_size()
        if not width or not height or width <= 0 or height <= 0 then return end
        local now = mp.get_time()
        prune_live_items(state, now)
        if #(state.normal or {}) == 0 and #(state.cards or {}) == 0 then
            clear_live_close_binding()
            ctx.live_overlay:remove()
            return
        end

        local events = {}
        local font_size = ass.live_font_size(height, ctx.font_scale)
        local line_height = math.max(font_size * 1.2, 1)
        local area_frac = math.max(ctx.area_min, math.min(ctx.area_max, ctx.render_area)) / 100
        local lane_count = math.max(1, math.floor((height * area_frac) / line_height))
        for _, message in ipairs(state.normal or {}) do
            local progress = math.max(0, math.min(1, (now - message.started_at) / message.duration))
            local message_width = math.max(1, ass.estimate_text_width(message.text, font_size))
            local x = width - (width + message_width) * progress
            local y = font_size * 0.75 + (message.lane - 1) * line_height
            if message.lane <= lane_count then
                local is_self = message.is_self == true
                local color = is_self and 'FFE500' or message.color
                local border_color = is_self and '4D3100' or '000000'
                local border = is_self and math.max(1.5, font_size * 0.05) or math.max(1.5, font_size * 0.04)
                local opacity_frac = math.max(0, math.min(1, ctx.render_opacity / 100))
                local alpha = string.format('%02X', math.max(0, math.min(255, math.floor((1 - opacity_frac) * 255 + 0.5))))
                events[#events + 1] = string.format(
                    '{\\an4\\pos(%.1f,%.1f)\\fn%s\\fs%d\\b1\\bord%.1f\\3c&H%s&\\1c&H%s&\\alpha&H%s&}%s',
                    x, y, ctx.DANMAKU_FONT, font_size, border, border_color, color, alpha, ass.ass_escape(message.text)
                )
            end
        end

        local scale = math.max(0.75, height / 1080)
        local margin = math.floor(12 * scale + 0.5)
        local card_width = math.min(math.floor(width * 0.42 + 0.5), math.max(math.floor(280 * scale + 0.5), math.floor(width * 0.22 + 0.5)))
        local card_min_height = math.floor(76 * scale + 0.5)
        local card_font = math.max(24, math.floor(26 * scale + 0.5))
        local user_font = math.max(14, math.floor(16 * scale + 0.5))
        local card_gap = math.floor(8 * scale + 0.5)
        local text_top = math.floor(40 * scale + 0.5)
        local text_line_height = math.ceil(card_font * 1.2)
        local text_bottom_padding = math.floor(10 * scale + 0.5)
        local top_bar_bottom = mp.get_property_number('user-data/uosc/top-bar-bottom', 0) or 0
        local y = math.max(margin, math.floor(top_bar_bottom + margin + 0.5))
        local max_y = height - margin
        for _, card in ipairs(state.cards or {}) do
            local text_lines = ass.wrap_text(card.text, card_width - math.floor(24 * scale + 0.5), card_font)
            local card_height = math.max(card_min_height, text_top + #text_lines * text_line_height + text_bottom_padding)
            if y + card_height > max_y then break end
            local ax, bx = margin, margin + card_width
            local by = y + card_height
            local background, red, green, blue = ass.color_to_ass(card.color)
            local brightness = red * 0.299 + green * 0.587 + blue * 0.114
            local foreground = brightness > 155 and '000000' or 'FFFFFF'
            events[#events + 1] = string.format(
                '{\\an7\\pos(%d,%d)\\1c&H%s&\\alpha&H14&\\p1}m 0 0 l %d 0 l %d %d l 0 %d{\\p0}',
                ax, y, background, card_width, card_width, card_height, card_height
            )
            local close_size = math.max(32, math.floor(40 * scale + 0.5))
            local close_ax, close_ay = bx - close_size - math.floor(8 * scale + 0.5), y + math.floor(7 * scale + 0.5)
            card.close_zone = {ax = close_ax, ay = close_ay, bx = close_ax + close_size, by = close_ay + close_size}
            events[#events + 1] = string.format('{\\an7\\pos(%d,%d)\\fnMicrosoft YaHei\\fs%d\\bord0\\1c&H%s&}×', close_ax, close_ay, close_size, foreground)
            local remaining_seconds = math.max(0, math.ceil(card.expires_at - now))
            local details = string.format('  %s￥  %ds', ass.format_superchat_price(card.price), remaining_seconds)
            local header_width = card_width - close_size - math.floor(34 * scale + 0.5)
            local user_width = math.max(user_font * 2, header_width - ass.estimate_text_width(details, user_font))
            events[#events + 1] = string.format(
                '{\\an7\\pos(%d,%d)\\fnMicrosoft YaHei\\fs%d\\b1\\bord0\\1c&H%s&}%s',
                ax + math.floor(12 * scale + 0.5), y + math.floor(10 * scale + 0.5), user_font, foreground,
                ass.truncate_text(card.user, user_width, user_font) .. ass.ass_escape(details)
            )
            for line_index, line in ipairs(text_lines) do
                events[#events + 1] = string.format(
                    '{\\an7\\pos(%d,%d)\\fnMicrosoft YaHei\\fs%d\\bord0\\1c&H%s&}%s',
                    ax + math.floor(12 * scale + 0.5), y + text_top + (line_index - 1) * text_line_height,
                    card_font, foreground, ass.ass_escape(line)
                )
            end
            y = by + card_gap
        end

        ctx.live_overlay.res_x, ctx.live_overlay.res_y = width, height
        ctx.live_overlay.data = table.concat(events, '\n')
        ctx.live_overlay:update()
        ctx.refresh_live_close_target()
    end

    local function clear_live_overlay()
        clear_live_close_binding()
        ctx.live_overlay:remove()
    end

    function ctx.live_has_visible_items()
        return ctx.live_state and (#(ctx.live_state.normal or {}) > 0 or #(ctx.live_state.cards or {}) > 0)
    end

    function ctx.update_live_render_status()
        local state = ctx.live_state
        local now = mp.get_time()
        if not state or not ctx.live_has_visible_items() then
            local connected = state and state.ready or false
            if state then state.live_status_reported = false end
            if last_live_render_active ~= false then
                last_live_render_active = false
                mp.set_property_native('user-data/bilibili_danmaku/live-render-status', {
                    active = false,
                    connected = connected,
                })
            end
            return
        end

        state.render_started_at = state.render_started_at or now
        state.render_frames = (state.render_frames or 0) + 1
        local elapsed = now - state.render_started_at
        if elapsed < 0.5 then
            if not state.live_status_reported then
                state.live_status_reported = true
                last_live_render_active = true
                mp.set_property_native('user-data/bilibili_danmaku/live-render-status', {
                    active = true,
                    connected = state.ready == true,
                    target_fps = ass.overlay_target_fps(),
                    actual_fps = 0,
                    clock = 'monotonic',
                })
            end
            return
        end
        state.live_status_reported = true
        last_live_render_active = true
        mp.set_property_native('user-data/bilibili_danmaku/live-render-status', {
            active = true,
            connected = state.ready == true,
            target_fps = ass.overlay_target_fps(),
            actual_fps = state.render_frames / elapsed,
            clock = 'monotonic',
        })
        state.render_started_at, state.render_frames = now, 0
    end

    function ctx.queue_live_normal(state, event)
        local width, height = mp.get_osd_size()
        if not width or not height or width <= 0 or height <= 0 then return false end
        local now = mp.get_time()
        prune_live_items(state, now)
        local font_size = ass.live_font_size(height, ctx.font_scale)
        local line_height = math.max(font_size * 1.2, 1)
        local area_frac = math.max(ctx.area_min, math.min(ctx.area_max, ctx.render_area)) / 100
        local lane_count = math.max(1, math.floor((height * area_frac) / line_height))
        local text = ass.normalized_live_text(event.text)
        if text == '' then return false end
        local duration = 8
        local message_width = math.max(1, ass.estimate_text_width(text, font_size))
        local lane = nil
        for index = 1, lane_count do
            local previous = state.lane_last[index]
            if not previous then
                lane = index
                break
            end
            local safe_delay = previous.width * previous.duration / (width + previous.width) + 0.12
            local arrival_left = now + width * duration / (width + message_width)
            if now - previous.started_at >= safe_delay and arrival_left >= (previous.expires_at + 0.12) then
                lane = index
                break
            end
        end
        if not lane then return false end
        local color = ass.color_to_ass(event.color)
        local message = {
            text = text,
            color = color,
            width = message_width,
            lane = lane,
            started_at = now,
            expires_at = now + duration,
            duration = duration,
            is_self = event.is_self == true,
        }
        state.normal[#state.normal + 1] = message
        state.lane_last[lane] = message
        local first_rendered = (state.rendered_normal or 0) == 0
        state.rendered_normal = (state.rendered_normal or 0) + 1
        ctx.update_live_status()
        if first_rendered and ctx.update_open_menu then ctx.update_open_menu() end
        ctx.render_live_overlay()
        if ctx.update_render_timer then ctx.update_render_timer() end
        return true
    end

    local function queue_live_superchat(state, event)
        local now = mp.get_time()
        prune_live_items(state, now)
        local duration = tonumber(event.duration) or 30
        state.cards[#state.cards + 1] = {
            id = tostring(event.id or (now .. '-' .. #state.cards)),
            user = tostring(event.user or '醒目留言'),
            text = tostring(event.text or ''),
            color = event.color,
            price = event.price,
            expires_at = now + math.max(1, math.min(duration, 3600)),
        }
        local first_rendered = (state.rendered_superchat or 0) == 0
        state.rendered_superchat = (state.rendered_superchat or 0) + 1
        ctx.update_live_status()
        if first_rendered and ctx.update_open_menu then ctx.update_open_menu() end
        ctx.render_live_overlay()
        if ctx.update_render_timer then ctx.update_render_timer() end
    end

    function ctx.clear_live_normal()
        if not ctx.live_state then return end
        ctx.live_state.normal, ctx.live_state.lane_last = {}, {}
        ctx.render_live_overlay()
        if ctx.update_render_timer then ctx.update_render_timer() end
    end

    function ctx.clear_live_superchat()
        if not ctx.live_state then return end
        ctx.live_state.cards = {}
        ctx.render_live_overlay()
        if ctx.update_render_timer then ctx.update_render_timer() end
    end

    local function process_live_event(state, event)
        if ctx.live_state ~= state or state.token ~= ctx.request_id then return end
        if event.type == 'ready' then
            if not state.ready then mp.osd_message('已连接 Bilibili 直播弹幕', 2) end
            state.ready = true
            state.real_room_id = tonumber(event.room_id) or state.room_id
            state.self_user_id = tonumber(event.user_id) or nil
            state.last_error, state.error_shown = nil, false
            ctx.update_live_status()
            if ctx.update_open_menu then ctx.update_open_menu() end
            mp.add_timeout(15, function()
                if ctx.live_state == state and state.ready and (state.received_normal or 0) == 0 and ctx.enabled.normal then
                    mp.osd_message('已连接直播弹幕，等待房间的新弹幕', 3)
                end
            end)
        elseif event.type == 'normal' then
            state.received_normal = (state.received_normal or 0) + 1
            local is_self = state.self_user_id and state.self_user_id > 0
                and tonumber(event.user_id) == state.self_user_id
            local suppress = false
            if is_self then
                event.is_self = true
                local pending_self_message = find_pending_self_message(state, event.text)
                if pending_self_message then
                    pending_self_message.received = true
                    if pending_self_message.echoed then
                        ctx.remove_pending_self_message(state, pending_self_message)
                        suppress = true
                    end
                end
            end
            if ctx.enabled.normal then
                if suppress then
                    ctx.update_live_status()
                else
                    ctx.queue_live_normal(state, event)
                end
            else
                ctx.update_live_status()
            end
        elseif event.type == 'superchat' then
            state.received_superchat = (state.received_superchat or 0) + 1
            if ctx.enabled.superchat then
                queue_live_superchat(state, event)
            else
                ctx.update_live_status()
            end
        elseif event.type == 'error' then
            state.last_error = tostring(event.message or 'unknown error')
            if event.fatal == true then
                state.error_shown = true
                ctx.update_live_status()
                if ctx.update_open_menu then ctx.update_open_menu() end
                mp.msg.warn('[bilibili_danmaku] Live receiver stopped: ' .. state.last_error)
                mp.osd_message(state.last_error, 4)
            elseif not state.error_shown then
                state.error_shown = true
                ctx.update_live_status()
                if ctx.update_open_menu then ctx.update_open_menu() end
                mp.msg.warn('[bilibili_danmaku] Live receiver: ' .. state.last_error)
                mp.osd_message('直播弹幕连接失败，正在重试', 3)
            end
        end
    end

    function ctx.poll_live_events()
        local state = ctx.live_state
        if not state then return end
        if state.token ~= ctx.request_id then return end
        local file = io.open(state.events_path, 'rb')
        if not file then return end
        file:seek('set', state.offset)
        local data = file:read('*all') or ''
        state.offset = file:seek() or state.offset
        file:close()
        if data == '' then return end
        state.buffer = state.buffer .. data
        while true do
            local end_at = state.buffer:find('\n', 1, true)
            if not end_at then break end
            local line = state.buffer:sub(1, end_at - 1)
            state.buffer = state.buffer:sub(end_at + 1)
            local event = utils.parse_json(line)
            if type(event) == 'table' then process_live_event(state, event) end
        end
    end

    local function write_stop_file(path)
        local file = io.open(path, 'wb')
        if file then file:close() end
    end

    function ctx.stop_live(is_shutdown)
        local state = ctx.live_state
        ctx.live_state = nil
        if ctx.live_poll_timer then ctx.live_poll_timer:kill() end
        clear_live_overlay()
        ctx.update_live_status()
        mp.set_property_native('user-data/bilibili_danmaku/live-render-status', {
            active = false,
            connected = false,
            target_fps = ass.overlay_target_fps(),
            actual_fps = 0,
            clock = 'monotonic',
        })
        if ctx.update_render_timer then ctx.update_render_timer() end
        if not state then return end
        write_stop_file(state.stop_path)
        -- 绝不在 2 秒后删除 state.stop_path（避免 Python 阻塞期间错过停止信号）；
        -- stop_path 由 bilibili_live_danmaku.py 的 finally 自清理，Lua 仅清理 events_path。
        if is_shutdown then
            pcall(os.remove, state.events_path)
        else
            mp.add_timeout(2, function() ctx.cleanup_files({state.events_path}) end)
        end
    end

    function ctx.fail_live_refresh()
        if not ctx.live_refresh_context then return end
        ctx.live_refresh_context = nil
        ctx.stop_live(false)
    end

    function ctx.start_live(room_id, source_path)
        if ctx.live_state and ctx.live_state.room_id == room_id then
            ctx.live_state.source_path = source_path
            ctx.live_state.token = ctx.request_id
            return
        end
        if not utils.file_info(ctx.paths.live_python) or not utils.file_info(ctx.paths.live_receiver) then
            mp.osd_message('直播弹幕组件不可用', 3)
            return
        end
        ctx.stop_live(false)
        ctx.request_id = ctx.request_id + 1
        local token = ctx.request_id
        local state = {
            token = token,
            room_id = room_id,
            real_room_id = nil,
            source_path = source_path,
            events_path = ctx.temporary_path('live-' .. tostring(room_id), token, '.jsonl'),
            stop_path = ctx.temporary_path('live-' .. tostring(room_id), token, '.stop'),
            offset = 0,
            buffer = '',
            ready = false,
            error_shown = false,
            normal = {},
            lane_last = {},
            cards = {},
            pending_self_messages = {},
            self_user_id = nil,
            received_normal = 0,
            rendered_normal = 0,
            received_superchat = 0,
            rendered_superchat = 0,
        }
        local initial = io.open(state.events_path, 'wb')
        if initial then initial:close() end
        ctx.live_state = state
        mp.set_property_native('user-data/bilibili_danmaku/live-render-status', {
            active = false,
            connected = false,
            target_fps = ass.overlay_target_fps(),
            actual_fps = 0,
            clock = 'monotonic',
        })
        local ppid = tostring(mp.get_property_number('pid', 0) or 0)
        local args = {
            ctx.paths.live_python, ctx.paths.live_receiver,
            '--room', tostring(room_id),
            '--output', state.events_path,
            '--stop', state.stop_path,
            '--bridge', ctx.paths.bridge,
            '--ppid', ppid,
        }
        local ok, err = pcall(utils.subprocess_detached, {args = args, cancellable = false, playback_only = false})
        if not ok then
            ctx.live_state = nil
            ctx.cleanup_files({state.events_path, state.stop_path})
            mp.osd_message('启动直播弹幕组件失败', 3)
            mp.msg.warn('[bilibili_danmaku] Could not start live receiver: ' .. tostring(err))
            ctx.update_live_status()
            if ctx.update_render_timer then ctx.update_render_timer() end
            return
        end
        if ctx.live_poll_timer then ctx.live_poll_timer:resume() end
        if ctx.update_render_timer then ctx.update_render_timer() end
        ctx.update_live_status()
        mp.osd_message('正在连接 Bilibili 直播弹幕', 2)
    end

    function ctx.restore_live_after_refresh()
        local context = ctx.live_refresh_context
        if not context then return end
        if mp.get_property_bool('idle-active', false) then
            ctx.fail_live_refresh()
            return
        end

        local item = ctx.playlist_item()
        if not ctx.refresh_matches_playlist_entry(item and item.id or nil) then return end
        ctx.source_context = {
            generation = ctx.source_generation,
            kind = 'live',
            room_id = context.room_id,
            path = context.path,
            entry_id = item and item.id or context.entry_id,
        }
        context.keep_receiver = false
        context.expires_at = mp.get_time() + 10

        if ctx.enabled.normal or ctx.enabled.superchat then
            ctx.start_live(context.room_id, context.path)
        else
            ctx.stop_live(false)
        end
        ctx.update_live_send_availability()
        if ctx.update_open_menu then ctx.update_open_menu() end
    end
end

return M
