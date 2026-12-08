local mp = require 'mp'
local ass = require 'ass'
local config_mod = require 'config'
local source_mod = require 'source'
local vod_mod = require 'vod'
local live_mod = require 'live'
local sender_mod = require 'sender'
local menu_mod = require 'menu'

local ctx = {
    request_id = 0,
    loading = false,
    loading_source_path = nil,
    active = nil,
    pending = {},
    live_state = nil,
    live_poll_timer = nil,
    source_context = nil,
    source_generation = 0,
    live_refresh_context = nil,
    -- Intentionally session-only.
    enabled = { normal = false, superchat = false },
    live_overlay = mp.create_osd_overlay('ass-events'),
    vod_overlay = mp.create_osd_overlay('ass-events'),
    render_timer = nil,
    render_timer_fps = 0,
}
ctx.live_overlay.z = 1500
ctx.vod_overlay.z = 1500

config_mod.init(ctx)
source_mod.init(ctx)
vod_mod.init(ctx)
live_mod.init(ctx)
sender_mod.init(ctx)
menu_mod.init(ctx)

ctx.publish_renderer_heartbeat()
local heartbeat_timer = mp.add_periodic_timer(0.5, ctx.publish_renderer_heartbeat)

local function vod_clock_advancing()
    return mp.get_property_bool('pause', false) == false
        and mp.get_property_bool('paused-for-cache', false) == false
end

function ctx.update_render_timer()
    if not ctx.render_timer then return end
    local target = ass.overlay_target_fps()
    if target ~= ctx.render_timer_fps then
        ctx.render_timer:kill()
        ctx.render_timer.timeout = 1 / target
        ctx.render_timer_fps = target
    end
    local vod_is_playing = ctx.active and vod_clock_advancing()
    local has_moving_overlay = vod_is_playing or ctx.live_has_visible_items()
    if has_moving_overlay then
        if not ctx.render_timer:is_enabled() then ctx.render_timer:resume() end
    elseif ctx.render_timer:is_enabled() then
        ctx.render_timer:kill()
    end
end

local function render_danmaku_overlays()
    if ctx.live_state then
        ctx.render_live_overlay()
        ctx.update_live_render_status()
    end
    if ctx.active and vod_clock_advancing() then ctx.render_vod_overlay() end
    ctx.update_render_timer()
end

function ctx.apply_settings_to_current()
    local kind, a, b, c, d = ctx.current_source_kind()
    if kind == 'video' then
        ctx.stop_live(false)
        if ctx.enabled.normal then
            ctx.start_vod(a, b, c, d)
        else
            ctx.stop_vod()
        end
    elseif kind == 'live' then
        ctx.stop_vod()
        if not ctx.enabled.normal then ctx.clear_live_normal() end
        if not ctx.enabled.superchat then ctx.clear_live_superchat() end
        if ctx.enabled.normal or ctx.enabled.superchat then
            ctx.start_live(a, b)
        else
            ctx.stop_live(false)
        end
    else
        ctx.stop_vod()
        ctx.stop_live(false)
    end
end

ctx.live_poll_timer = mp.add_periodic_timer(0.1, ctx.poll_live_events)
ctx.live_poll_timer:kill()
ctx.render_timer = mp.add_periodic_timer(1 / 60, render_danmaku_overlays)
ctx.render_timer:kill()

mp.observe_property('mouse-pos', 'native', function()
    if (not ctx.live_state or #(ctx.live_state.cards or {}) == 0) and not ctx.live_close_binding_is_active() then return end
    ctx.refresh_live_close_target()
end)
mp.observe_property('display-fps', 'number', function() ctx.update_render_timer() end)
mp.observe_property('estimated-display-fps', 'number', function() ctx.update_render_timer() end)
mp.observe_property('pause', 'bool', function()
    if ctx.active then
        ctx.rebase_vod_clock(ctx.active)
        ctx.render_vod_overlay()
    end
    ctx.update_render_timer()
end)
mp.observe_property('paused-for-cache', 'bool', function()
    if ctx.active then
        ctx.rebase_vod_clock(ctx.active)
        ctx.render_vod_overlay()
    end
    ctx.update_render_timer()
end)
mp.observe_property('speed', 'number', function()
    if ctx.active then ctx.rebase_vod_clock(ctx.active) end
end)
mp.observe_property('osd-dimensions', 'native', function()
    if ctx.active then ctx.render_vod_overlay() end
end)
mp.register_event('seek', function()
    if ctx.active then
        mp.add_timeout(0, function()
            if ctx.active then
                ctx.rebase_vod_clock(ctx.active)
                ctx.render_vod_overlay()
            end
        end)
    end
    ctx.update_render_timer()
end)

mp.register_event('start-file', function(event)
    ctx.stop_vod()
    local entry_id = event and event.playlist_entry_id or nil
    if not ctx.preserve_live_receiver_for_refresh(entry_id) then ctx.stop_live(false) end
    ctx.remember_source_context()
    ctx.restore_live_refresh_context(entry_id)
    ctx.update_live_send_availability()
end)

mp.register_event('file-loaded', function()
    mp.add_timeout(0, function()
        ctx.remember_source_context()
        ctx.restore_live_refresh_context()
        ctx.remove_automatic_bilibili_danmaku()
        ctx.apply_preload_cid()
        ctx.apply_settings_to_current()
        ctx.update_live_send_availability()
        if ctx.live_refresh_context then
            ctx.live_refresh_context.keep_receiver = false
            ctx.live_refresh_context.expires_at = mp.get_time() + 10
        end
    end)
end)

mp.register_event('end-file', function(event)
    ctx.stop_vod()
    local entry_id = event and event.playlist_entry_id or nil
    if not ctx.preserve_live_receiver_for_refresh(entry_id) then ctx.stop_live(false) end
    ctx.abort_send_jobs()
    mp.set_property_bool('user-data/bilibili_danmaku/available', false)
    mp.set_property('user-data/bilibili_danmaku/source-kind', '')
    mp.set_property_bool('user-data/bilibili_danmaku/live-send-available', false)
    mp.set_property('user-data/bilibili_danmaku/live-send-source', '')
end)

mp.register_event('shutdown', function()
    if heartbeat_timer then heartbeat_timer:kill() end
    ctx.abort_send_jobs()
    ctx.stop_vod()
    ctx.stop_live(true)
    ctx.source_context = nil
    ctx.live_refresh_context = nil
    mp.set_property_bool('user-data/bilibili_danmaku/available', false)
    mp.set_property('user-data/bilibili_danmaku/source-kind', '')
    mp.set_property_bool('user-data/bilibili_danmaku/live-send-available', false)
    mp.set_property('user-data/bilibili_danmaku/live-send-source', '')
    mp.set_property_native('user-data/bilibili_danmaku/heartbeat', {})
end)

mp.observe_property('user-data/web_source/context', 'native', function()
    if mp.get_property_bool('idle-active', false) then return end
    ctx.remember_source_context()
    ctx.restore_live_refresh_context()
    ctx.update_live_send_availability()
    mp.add_timeout(0, function()
        if not mp.get_property_bool('idle-active', false) then ctx.apply_settings_to_current() end
    end)
end)

mp.register_script_message('menu-event', ctx.menu_event)
mp.register_script_message('send-live-danmaku', ctx.send_live_danmaku)
mp.register_script_message('open-send-dialog', ctx.open_send_dialog)
mp.register_script_message('native-danmaku-dialog-reply', ctx.handle_native_danmaku_dialog_reply)
mp.register_script_message('live-refresh-start', ctx.capture_live_refresh_context)
mp.register_script_message('live-refresh-loaded', ctx.restore_live_after_refresh)
mp.register_script_message('live-refresh-failed', ctx.fail_live_refresh)
mp.add_key_binding(nil, 'toggle', ctx.toggle)
mp.add_key_binding(nil, 'menu', ctx.open_menu)
mp.add_key_binding(nil, 'send-prompt', ctx.open_send_dialog)
mp.add_key_binding(nil, 'font-scale-up', function() ctx.adjust_font_scale(ctx.font_scale_step) end)
mp.add_key_binding(nil, 'font-scale-down', function() ctx.adjust_font_scale(-ctx.font_scale_step) end)

-- 通过 uosc 原生 overwrite-binding 接管 send-live-danmaku，减少 uosc 核心耦合
local function register_uosc_binding()
    mp.commandv('script-message-to', 'uosc', 'overwrite-binding', 'send-live-danmaku', 'script-binding bilibili_danmaku/send-prompt')
end
register_uosc_binding()
mp.register_script_message('uosc-version', register_uosc_binding)
