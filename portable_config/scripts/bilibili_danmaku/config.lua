local mp = require 'mp'
local utils = require 'mp.utils'
local options = require 'mp.options'

local M = {}

function M.init(ctx)
    local temp_dir = os.getenv('TEMP') or os.getenv('TMP')
        or mp.command_native({ 'expand-path', '~~/_cache' })
    local python = mp.command_native({ 'expand-path', '~~/../python.exe' })
    local pythonw = mp.command_native({ 'expand-path', '~~/../pythonw.exe' })

    ctx.paths = {
        temp_dir = temp_dir,
        converter = mp.command_native({ 'expand-path', '~~/tools/danmaku2ass.py' }),
        vod_pipeline = mp.command_native({ 'expand-path', '~~/tools/bilibili_danmaku_pipeline.py' }),
        live_receiver = mp.command_native({ 'expand-path', '~~/tools/bilibili_live_danmaku.py' }),
        live_sender = mp.command_native({ 'expand-path', '~~/tools/bilibili_live_send.py' }),
        danmaku_input_script = mp.command_native({ 'expand-path', '~~/tools/uosc_danmaku_input.ps1' }),
        bridge = mp.command_native({ 'expand-path', '~~/tools/chrome_cookie_bridge/publish_v13/mpv-cookie-bridge.exe' }),
        bilibili_fetcher = mp.command_native({ 'expand-path', '~~/tools/chrome_cookie_bridge/bilibili_cookie_fetch.py' }),
        python = python,
        live_python = utils.file_info(pythonw) and pythonw or python,
    }

    ctx.BILIBILI_USER_AGENT = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 Chrome/138.0.0.0 Safari/537.36'
    ctx.DANMAKU_FONT = 'SimHei'
    ctx.AREA_STEPS = {10, 25, 50, 75, 100}
    ctx.area_min, ctx.area_max = 10, 100
    ctx.opacity_min, ctx.opacity_max = 20, 100
    ctx.opacity_step = 5
    ctx.font_scale_step = 0.1
    ctx.font_scale_min = 0.5
    ctx.font_scale_max = 2

    ctx.opts = { opacity = 100, area = 100, font_size = 100, preload_cid = 0 }
    options.read_options(ctx.opts, 'bilibili_danmaku')
    ctx.render_area = math.max(ctx.area_min, math.min(ctx.area_max, math.floor(ctx.opts.area + 0.5)))
    ctx.render_opacity = math.max(ctx.opacity_min, math.min(ctx.opacity_max, math.floor(ctx.opts.opacity + 0.5)))
    ctx.font_scale = math.floor(
        math.max(ctx.font_scale_min * 100, math.min(ctx.font_scale_max * 100, ctx.opts.font_size)) + 0.5) / 100

    local function home_dir()
        return os.getenv('APPDATA') or os.getenv('HOME') or os.getenv('USERPROFILE') or nil
    end

    local persist_path = mp.command_native({ 'expand-path', '~~/bilibili_danmaku_state.conf' })
    local legacy_persist_paths = (function()
        local list = { mp.command_native({ 'expand-path', '~~/scripts/bilibili_danmaku_state.conf' }) }
        local base = home_dir()
        if base then list[#list + 1] = base .. '/bilibili_danmaku_state.conf' end
        return list
    end)()

    function ctx.load_persisted()
        local path = persist_path
        local migrated_from = nil
        local f = path and io.open(path, 'r') or nil
        if not f then
            for _, legacy in ipairs(legacy_persist_paths) do
                if legacy and legacy ~= persist_path then
                    f = io.open(legacy, 'r')
                    if f then
                        migrated_from = legacy
                        break
                    end
                end
            end
        end
        if not f then return end
        for line in f:lines() do
            local k, v = line:match('^%s*([%w_]+)%s*=%s*([%d%.]+)')
            if k and v then
                local num = tonumber(v)
                if num then
                    if k == 'opacity' then
                        ctx.render_opacity = math.max(ctx.opacity_min, math.min(ctx.opacity_max, math.floor(num + 0.5)))
                    elseif k == 'area' then
                        ctx.render_area = math.max(ctx.area_min, math.min(ctx.area_max, math.floor(num + 0.5)))
                    elseif k == 'font' then
                        ctx.font_scale = math.max(ctx.font_scale_min, math.min(ctx.font_scale_max, num))
                    end
                end
            end
        end
        f:close()
        if migrated_from and persist_path then
            local out = io.open(persist_path, 'w')
            if out then
                out:write(string.format('opacity=%d\narea=%d\nfont=%.2f\n', ctx.render_opacity, ctx.render_area, ctx.font_scale))
                out:close()
                if migrated_from == legacy_persist_paths[1] then
                    os.remove(migrated_from)
                end
            end
        end
    end

    function ctx.save_persisted()
        if not persist_path then return end
        local f = io.open(persist_path, 'w')
        if not f then return end
        f:write('opacity=' .. tostring(math.floor(ctx.render_opacity + 0.5)) .. '\n')
        f:write('area=' .. tostring(math.floor(ctx.render_area + 0.5)) .. '\n')
        f:write('font=' .. tostring(ctx.font_scale) .. '\n')
        f:close()
    end

    ctx.load_persisted()

    ctx.renderer_instance = string.format('%d-%d', os.time(), math.random(1, 1000000000))
    function ctx.publish_renderer_heartbeat()
        mp.set_property_native('user-data/bilibili_danmaku/heartbeat', {
            instance = ctx.renderer_instance,
            name = mp.get_script_name(),
            updated_at = mp.get_time(),
        })
        mp.set_property_native('user-data/bilibili_danmaku/renderer-info', {
            instance = ctx.renderer_instance,
            name = mp.get_script_name(),
            version = 3,
        })
    end

    ctx.temporary_serial = 0
    function ctx.temporary_path(label, token, extension)
        ctx.temporary_serial = ctx.temporary_serial + 1
        local name = string.format('mpv-bilibili-%s-%d-%d-%d%s', label, os.time(), token, ctx.temporary_serial, extension)
        return utils.join_path(ctx.paths.temp_dir, name)
    end

    function ctx.cleanup_files(files, attempts)
        local remaining = {}
        for _, path in pairs(files or {}) do
            local removed, err = os.remove(path)
            if not removed and utils.file_info(path) then
                table.insert(remaining, path)
                mp.msg.verbose('[bilibili_danmaku] Cannot remove temporary file: ' .. (err or path))
            end
        end
        if #remaining > 0 and (attempts or 0) < 10 then
            mp.add_timeout(0.2, function() ctx.cleanup_files(remaining, (attempts or 0) + 1) end)
        elseif #remaining > 0 then
            mp.msg.warn('[bilibili_danmaku] Some temporary files could not be removed')
        end
    end

    function ctx.run_async(args, callback)
        return mp.command_native_async({
            name = 'subprocess',
            playback_only = false,
            capture_stdout = true,
            capture_stderr = true,
            args = args,
        }, function(success, result, err)
            if not success or not result or result.status ~= 0 then
                local detail = err
                    or (result and (result.error_string or result.stderr))
                    or 'unknown subprocess error'
                callback(nil, detail)
                return
            end
            callback(result, nil)
        end)
    end

    function ctx.notify_uosc(name, payload)
        mp.commandv('script-message-to', 'uosc', name, utils.format_json(payload or {}))
    end

    local B64_CHARS = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'
    function ctx.b64_encode(data)
        data = tostring(data or '')
        return ((data:gsub('.', function(x)
            local r, b = '', x:byte()
            for i = 8, 1, -1 do r = r .. (b % 2 ^ i - b % 2 ^ (i - 1) > 0 and '1' or '0') end
            return r
        end) .. '0000'):gsub('%d%d%d?%d?%d?%d?', function(x)
            if #x < 6 then return '' end
            local c = 0
            for i = 1, 6 do c = c + (x:sub(i, i) == '1' and 2 ^ (6 - i) or 0) end
            return B64_CHARS:sub(c + 1, c + 1)
        end) .. ({ '', '==', '=' })[#data % 3 + 1])
    end

    function ctx.b64_decode(data)
        data = tostring(data or ''):gsub('[^' .. B64_CHARS .. '=]', '')
        return (data:gsub('.', function(x)
            if x == '=' then return '' end
            local r, f = '', (B64_CHARS:find(x, 1, true) - 1)
            for i = 6, 1, -1 do r = r .. (f % 2 ^ i - f % 2 ^ (i - 1) > 0 and '1' or '0') end
            return r
        end):gsub('%d%d%d?%d?%d?%d?%d?%d?', function(x)
            if #x ~= 8 then return '' end
            local c = 0
            for i = 1, 8 do c = c + (x:sub(i, i) == '1' and 2 ^ (8 - i) or 0) end
            return string.char(c)
        end))
    end

    function ctx.format_mmss(seconds)
        seconds = math.max(0, math.floor(tonumber(seconds) or 0))
        local h = math.floor(seconds / 3600)
        local m = math.floor((seconds % 3600) / 60)
        local s = seconds % 60
        if h > 0 then return string.format('%d:%02d:%02d', h, m, s) end
        return string.format('%02d:%02d', m, s)
    end
end

return M
