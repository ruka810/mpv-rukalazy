local mp = require 'mp'

-- 指向目录而非 main.lua，确保 load-script 重载后 mpv 保留脚本名 `bilibili_danmaku`
local target = mp.command_native({ 'expand-path', '~~/scripts/bilibili_danmaku' })
local reload_pending = false
local last_reload_at = -math.huge
local consecutive_misses = 0
local seen_heartbeat = false
local HEARTBEAT_STALE_SECONDS = 6
local RELOAD_COOLDOWN_SECONDS = 15
local REQUIRED_MISSES = 3

local function renderer_is_healthy()
    local heartbeat = mp.get_property_native('user-data/bilibili_danmaku/heartbeat')
    local updated_at = type(heartbeat) == 'table' and tonumber(heartbeat.updated_at) or nil
    if updated_at ~= nil then seen_heartbeat = true end
    return updated_at ~= nil and mp.get_time() - updated_at < HEARTBEAT_STALE_SECONDS
end

local function restore_renderer()
    if reload_pending then return end
    if renderer_is_healthy() then
        consecutive_misses = 0
        return
    end
    -- 启动初期等待脚本初始化完成；运行中连续失联多次才判定为异常退出，
    -- 避免休眠或系统对话框短暂停顿导致重复 load-script。
    consecutive_misses = consecutive_misses + 1
    local threshold = seen_heartbeat and REQUIRED_MISSES or (REQUIRED_MISSES + 2)
    if consecutive_misses < threshold then return end
    local now = mp.get_time()
    if now - last_reload_at < RELOAD_COOLDOWN_SECONDS then return end
    last_reload_at = now
    consecutive_misses = 0
    reload_pending = true
    mp.msg.warn('[bilibili_danmaku_watchdog] Reloading missing Bilibili danmaku renderer')
    local ok, err = pcall(mp.commandv, 'load-script', target)
    if not ok then mp.msg.warn('[bilibili_danmaku_watchdog] ' .. tostring(err)) end
    mp.add_timeout(1.0, function() reload_pending = false end)
end

mp.add_periodic_timer(2.0, restore_renderer)
mp.register_event('start-file', function()
    if renderer_is_healthy() then consecutive_misses = 0 end
end)
mp.register_event('file-loaded', function()
    mp.add_timeout(1.0, restore_renderer)
end)
