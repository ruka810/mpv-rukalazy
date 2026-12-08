local mp = require 'mp'

local M = {}

function M.init(ctx)
    local function path_key(path)
        return (path or ''):gsub('\\', '/'):lower()
    end
    ctx.path_key = path_key

    local function media_paths()
        return {
            mp.get_property('path') or '',
            mp.get_property('stream-open-filename') or '',
        }
    end

    local function playlist_item()
        local position = mp.get_property_number('playlist-pos', -1)
        local playlist = mp.get_property_native('playlist') or {}
        return position >= 0 and playlist[position + 1] or nil
    end
    ctx.playlist_item = playlist_item

    local function playlist_filename()
        local item = playlist_item()
        return item and (item.filename or item.path) or ''
    end

    local function source_candidates()
        local candidates, seen = {}, {}
        local function add(path)
            if type(path) == 'string' and path ~= '' and not seen[path] then
                seen[path] = true
                table.insert(candidates, path)
            end
        end
        add(playlist_filename())
        for _, path in ipairs(media_paths()) do add(path) end
        return candidates
    end

    local function bilibili_host(path)
        if type(path) ~= 'string' then return nil end
        local host = path:match('^https?://([^/%?#:]+)')
        host = host and host:lower() or nil
        if host == 'bilibili.com' or (host and host:match('%.bilibili%.com$')) then return host end
    end

    local function query_parameter(path, wanted_key)
        local query = type(path) == 'string' and path:match('%?([^#]*)') or nil
        for parameter in (query or ''):gmatch('[^&]+') do
            local key, value = parameter:match('^([^=]+)=?(.*)$')
            if key and key:lower() == wanted_key then return value end
        end
        return nil
    end

    local function parse_bilibili_video(path)
        if not bilibili_host(path) then return nil end
        local bvid = path:match('/video/([Bb][Vv][%w]+)') or query_parameter(path, 'bvid')
        if type(bvid) ~= 'string' or not bvid:match('^[Bb][Vv][%w]+$') then return nil end
        local page = tonumber(query_parameter(path, 'p')) or 1
        return bvid, page
    end

    local function parse_bilibili_live(path)
        if type(path) ~= 'string' then return nil end
        local room_id = path:match('live%.bilibili%.com/blanc/(%d+)')
            or path:match('live%.bilibili%.com/h5/(%d+)')
            or path:match('live%.bilibili%.com/(%d+)')
        return room_id and tonumber(room_id) or nil
    end

    local function shared_source_context()
        local shared = mp.get_property_native('user-data/web_source/context')
        if type(shared) ~= 'table' or type(shared.url) ~= 'string' then return nil end
        local item = playlist_item()
        if item and item.id ~= nil and shared.entry_id ~= nil
            and tostring(item.id) ~= tostring(shared.entry_id) then
            return nil
        end
        if shared.kind == 'bilibili-live' then
            local room_id = parse_bilibili_live(shared.url)
            if room_id then return {kind = 'live', room_id = room_id, path = shared.url, entry_id = shared.entry_id} end
        elseif shared.kind == 'bilibili-video' then
            local bvid, page = parse_bilibili_video(shared.url)
            if bvid then return {kind = 'video', bvid = bvid, page = page, path = shared.url, entry_id = shared.entry_id} end
        end
    end

    function ctx.remember_source_context()
        local previous = ctx.source_context
        ctx.source_generation = ctx.source_generation + 1
        local shared = shared_source_context()
        if shared then
            shared.generation = ctx.source_generation
            ctx.source_context = shared
            return
        end
        local item = playlist_item()
        local playlist_path = item and (item.filename or item.path) or ''
        local playlist_entry_id = item and item.id or nil
        local discovered = nil
        for _, path in ipairs(source_candidates()) do
            local room_id = parse_bilibili_live(path)
            if room_id then
                discovered = { generation = ctx.source_generation, kind = 'live', room_id = room_id, path = path, entry_id = playlist_entry_id }
                break
            end
            local bvid, page = parse_bilibili_video(path)
            if bvid then
                discovered = { generation = ctx.source_generation, kind = 'video', bvid = bvid, page = page, path = path, entry_id = playlist_entry_id }
                break
            end
        end
        if discovered then
            ctx.source_context = discovered
            return
        end

        local same_entry = previous and previous.entry_id ~= nil and playlist_entry_id ~= nil
            and tostring(previous.entry_id) == tostring(playlist_entry_id)
        if previous and (same_entry or (playlist_path ~= '' and playlist_path == previous.path)) then
            previous.generation = ctx.source_generation
            ctx.source_context = previous
        else
            ctx.source_context = { generation = ctx.source_generation, entry_id = playlist_entry_id }
        end
    end

    function ctx.current_bilibili_video()
        if ctx.source_context and ctx.source_context.kind == 'video' then
            return ctx.source_context.bvid, ctx.source_context.page, ctx.source_context.path
        end
        for _, path in ipairs(source_candidates()) do
            local bvid, page = parse_bilibili_video(path)
            if bvid then return bvid, page, path end
        end
    end

    function ctx.current_bilibili_live()
        local shared = shared_source_context()
        if shared and shared.kind == 'live' then
            return shared.room_id, shared.path
        end
        if ctx.source_context and ctx.source_context.kind == 'live' then
            return ctx.source_context.room_id, ctx.source_context.path
        end
        for _, path in ipairs(source_candidates()) do
            local room_id = parse_bilibili_live(path)
            if room_id then return room_id, path end
        end
    end

    function ctx.current_source_kind()
        local room_id, live_path = ctx.current_bilibili_live()
        if room_id then return 'live', room_id, live_path end
        local bvid, page, video_path = ctx.current_bilibili_video()
        if bvid then return 'video', bvid, page, video_path, (ctx.source_context and ctx.source_context.cid) end
        return nil
    end

    local function live_refresh_active()
        local context = ctx.live_refresh_context
        if not context then return false end
        if context.expires_at <= mp.get_time() then
            ctx.live_refresh_context = nil
            return false
        end
        return true
    end

    function ctx.capture_live_refresh_context()
        local kind, room_id, source_path = ctx.current_source_kind()
        if kind ~= 'live' or not room_id then return end
        local item = playlist_item()
        ctx.live_refresh_context = {
            room_id = room_id,
            path = source_path,
            entry_id = item and item.id or nil,
            expires_at = mp.get_time() + 30,
            keep_receiver = true,
        }
    end

    function ctx.refresh_matches_playlist_entry(entry_id)
        if not live_refresh_active() then return false end
        if entry_id == nil then
            local item = playlist_item()
            entry_id = item and item.id or nil
        end
        local refresh_entry_id = ctx.live_refresh_context.entry_id
        return refresh_entry_id == nil or entry_id == nil
            or tostring(refresh_entry_id) == tostring(entry_id)
    end

    function ctx.restore_live_refresh_context(entry_id)
        entry_id = entry_id or (playlist_item() and playlist_item().id or nil)
        if not ctx.refresh_matches_playlist_entry(entry_id) or ctx.current_source_kind() then return end
        local item = playlist_item()
        ctx.source_context = {
            generation = ctx.source_generation,
            kind = 'live',
            room_id = ctx.live_refresh_context.room_id,
            path = ctx.live_refresh_context.path,
            entry_id = item and item.id or nil,
        }
    end

    function ctx.preserve_live_receiver_for_refresh(entry_id)
        return ctx.refresh_matches_playlist_entry(entry_id)
    end

    function ctx.update_live_send_availability()
        if mp.get_property_bool('idle-active', false) then
            mp.set_property_bool('user-data/bilibili_danmaku/available', false)
            mp.set_property('user-data/bilibili_danmaku/source-kind', '')
            mp.set_property_bool('user-data/bilibili_danmaku/live-send-available', false)
            mp.set_property('user-data/bilibili_danmaku/live-send-source', '')
            return
        end

        local kind, a, b = ctx.current_source_kind()
        mp.set_property_bool('user-data/bilibili_danmaku/available', kind ~= nil)
        mp.set_property('user-data/bilibili_danmaku/source-kind', kind or '')
        local available = (kind == 'live' and a ~= nil) or (kind == 'video' and a ~= nil)
        local source_key = ''
        if kind == 'live' and a ~= nil then
            source_key = 'room:' .. tostring(a)
        elseif kind == 'video' and a ~= nil then
            source_key = 'video:' .. tostring(a) .. ':p' .. tostring(b or 1)
        end
        mp.set_property_bool('user-data/bilibili_danmaku/live-send-available', available)
        mp.set_property('user-data/bilibili_danmaku/live-send-source', source_key)
    end

    function ctx.is_current_source(path)
        if ctx.source_context and ctx.source_context.path == path then return true end
        if path == playlist_filename() then return true end
        for _, candidate in ipairs(media_paths()) do
            if candidate == path then return true end
        end
        return false
    end

    function ctx.apply_preload_cid()
        local preload_cid = tonumber(ctx.opts.preload_cid) or 0
        if preload_cid <= 0 then return end
        ctx.opts.preload_cid = 0
        if ctx.current_source_kind() then return end
        local item = playlist_item()
        local source_path = item and (item.filename or item.path) or ''
        ctx.source_context = {
            generation = ctx.source_generation,
            kind = 'video',
            bvid = 'C' .. preload_cid,
            page = 1,
            cid = preload_cid,
            path = source_path,
            entry_id = item and item.id or nil,
        }
    end
end

return M
