local Button = require('elements/Button')

-- 播放模式按钮：将 单曲循环 / 乱序 / 列表循环 三键整合为一键。
-- 点击依次切换：无 -> 单曲 -> 乱序 -> 列表 -> 无 ...
---@class PlayModeButton : Button
local PlayModeButton = class(Button)

---@param id string
---@param props {icons: table, tooltip?: string, anchor_id?: string, active?: boolean}
function PlayModeButton:new(id, props) return Class.new(self, id, props) --[[@as PlayModeButton]] end
function PlayModeButton:init(id, props)
	self.icons = props.icons
	self.states = {
		{icon = self.icons.none, name = '顺序播放'},
		{icon = self.icons.loop_file, name = '单曲循环'},
		{icon = self.icons.shuffle, name = '乱序播放'},
		{icon = self.icons.loop_playlist, name = '列表循环'},
	}
	self.current_state_index = 1
	Button.init(self, id, {
		render_order = props.render_order,
		icon = self.states[1].icon,
		active = false,
		tooltip = props.tooltip,
		anchor_id = props.anchor_id,
	})

	self.on_click = function()
		self:apply_state(self.states[self.current_state_index + 1] or self.states[1])
	end

	local function refresh() self:refresh_from_props() end
	self.on_prop_shuffle = refresh
	self:observe_mp_property('loop-file', 'string', refresh)
	self:observe_mp_property('loop-playlist', 'string', refresh)
	self:refresh_from_props()
end

---根据目标状态应用对应属性组合
---@param target {icon: string, name: string}
function PlayModeButton:apply_state(target)
	if self.states[2] == target then -- 单曲
		mp.set_property('loop-file', 'inf')
		mp.set_property('loop-playlist', 'no')
		set_state('shuffle', false)
	elseif self.states[3] == target then -- 乱序（使用 uosc 运行时 state.shuffle）
		mp.set_property('loop-file', 'no')
		mp.set_property('loop-playlist', 'no')
		set_state('shuffle', true)
	elseif self.states[4] == target then -- 列表
		mp.set_property('loop-file', 'no')
		mp.set_property('loop-playlist', 'inf')
		set_state('shuffle', false)
	else -- 无
		mp.set_property('loop-file', 'no')
		mp.set_property('loop-playlist', 'no')
		set_state('shuffle', false)
	end
end

local function is_loop_enabled(value)
	return value == 'inf' or value == 'yes' or (tonumber(value) or 0) > 0
end

---根据当前属性反推出所处模式并刷新按钮显示
function PlayModeButton:refresh_from_props()
	local loop_file = tostring(mp.get_property('loop-file') or 'no')
	local loop_playlist = tostring(mp.get_property('loop-playlist') or 'no')

	local index = 1
	if state.shuffle then
		index = 3
	elseif is_loop_enabled(loop_file) then
		index = 2
	elseif is_loop_enabled(loop_playlist) then
		index = 4
	end

	self.current_state_index = index
	self.icon = self.states[index].icon
	-- 仅在非“无”模式下高亮
	self.active = index ~= 1
	self.tooltip = self.states[index].name
	request_render()
end

return PlayModeButton