-- 小键盘方向导航 + 长按 2 倍速
-- 小键盘 4/6/8/2 分别等价于 左/右/上/下（KP4/KP8/KP2 与 KP6 短按绑定在 input_uosc.conf）
-- 短按：小键盘 6 = 前进 2 秒；鼠标右键 = uosc 菜单（保持原行为）
-- 长按：鼠标右键 或 小键盘 6 按住超过 HOLD_DELAY → 临时 2 倍速，松开恢复原速度
-- 本脚本额外接管 NumLock 关闭时的小键盘键名（KP_LEFT/KP_RIGHT/KP_UP/KP_DOWN）

local mp = require 'mp'

local HOLD_DELAY = 0.25  -- 按住超过该秒数才进入加速，避免短按误触发
local BOOST_SPEED = 2    -- 加速倍率
local SEEK_STEP = 2      -- 与方向键一致的 seek 步进（秒）
local VOL_STEP = 1       -- 与方向键一致的单次音量步进
local MAX_HOLD = 30      -- 加速上限，防止松开事件丢失时一直卡在 2 倍速

local st = {
	boosting = false,      -- 当前是否已应用加速
	saved_speed = 1,       -- 加速前的速度
	press_boosted = false, -- 本次按住是否进入过加速（决定松开时是否算短按）
	delay = nil,           -- 按住判定计时器
	cap = nil,             -- 加速上限计时器
}

local function flash(element)
	mp.commandv('script-message-to', 'uosc', 'flash-elements', element)
end

local function seek_by(sec)
	mp.commandv('script-message-to', 'uosc', 'timeline-seek-step', tostring(sec))
end

local function seek_back()
	seek_by(-SEEK_STEP)
end

local function seek_forward()
	seek_by(SEEK_STEP)
end

local function volume_up()
	mp.command('no-osd add volume ' .. VOL_STEP)
	flash('volume')
end

local function volume_down()
	mp.command('no-osd add volume -' .. VOL_STEP)
	flash('volume')
end

local function cancel_timers()
	if st.delay then
		st.delay:kill()
		st.delay = nil
	end
	if st.cap then
		st.cap:kill()
		st.cap = nil
	end
end

local function end_boost()
	cancel_timers()
	if not st.boosting then
		return
	end
	st.boosting = false
	mp.set_property_number('speed', st.saved_speed)
	flash('speed')
end

local function begin_boost()
	st.delay = nil
	if st.boosting then
		return
	end
	st.boosting = true
	st.press_boosted = true
	st.saved_speed = mp.get_property_number('speed', 1)
	mp.set_property_number('speed', BOOST_SPEED)
	mp.osd_message('2× 加速播放', 1)
	flash('speed')
	st.cap = mp.add_timeout(MAX_HOLD, end_boost)
end

-- 复杂绑定能拿到 up 事件，才能实现"短按 = 原功能，长按 = 加速"
local function hold_handler(on_tap)
	return function(state)
		local evt = state.event
		if evt == 'down' then
			end_boost()
			st.press_boosted = false
			st.delay = mp.add_timeout(HOLD_DELAY, begin_boost)
		elseif evt == 'up' then
			if st.press_boosted then
				end_boost()
			else
				cancel_timers()
				on_tap()
			end
		end
	end
end

-- NumLock 开启：小键盘 6 短按才前进，长按加速
mp.add_key_binding('KP6', 'kp6_nav', hold_handler(seek_forward), { complex = true })
-- NumLock 关闭：KP_LEFT/KP_UP/KP_DOWN 与小键盘 4/8/2 同效，KP_RIGHT 与 6 同效
mp.add_key_binding('KP_RIGHT', 'kp_right_nav', hold_handler(seek_forward), { complex = true })
mp.add_key_binding('KP_LEFT', 'kp_left_nav', seek_back, { repeatable = true })
mp.add_key_binding('KP_UP', 'kp_up_nav', volume_up, { repeatable = true })
mp.add_key_binding('KP_DOWN', 'kp_down_nav', volume_down, { repeatable = true })
-- 短按右键 = uosc 菜单，长按右键 = 2 倍速
mp.add_key_binding('MBTN_RIGHT', 'mouse_hold_speed', hold_handler(function()
	mp.commandv('script-binding', 'uosc/menu-cursor')
end), { complex = true })

-- 换文件/退出时复位，避免卡在 2 倍速
mp.register_event('end-file', end_boost)
mp.register_event('file-loaded', end_boost)
mp.register_event('shutdown', end_boost)
