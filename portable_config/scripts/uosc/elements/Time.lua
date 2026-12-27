local Element = require('elements/Element')

---@class Time : Element
local Time = class(Element)

function Time:new(props) return Class.new(self, props) --[[@as Time]] end

function Time:init(props)
	Element.init(self, 'time', props)
	self.font_size = 1
	self.editing = false
	self.input = ''
	self.cursor_index = 0
	self.select_all = false
	self.cancel_click_listener = nil
	self.previous_input_ime = false
	self.layout_key = nil
	self.layout_refresh_pending = false
end

function Time:destroy()
	self:end_edit()
	Element.destroy(self)
end

function Time:on_coordinates()
	self.font_size = round((self.by - self.ay) * 0.78 * options.font_scale)
	self:queue_layout_refresh()
end

function Time:on_options()
	self:on_coordinates()
	self.layout_key = nil
end

function Time:on_prop_is_idle()
	if state.is_idle then self:end_edit() end
	self:queue_layout_refresh()
end

function Time:on_prop_duration()
	if (not state.duration or state.duration <= 0) and self.editing then self:end_edit() end
	self:queue_layout_refresh()
end

function Time:on_prop_time() self:queue_layout_refresh() end

function Time:get_visibility()
	return self.editing and 1 or Element.get_visibility(self)
end

function Time:can_seek()
	return state.time ~= nil and state.duration ~= nil and state.duration > 0 and not state.is_idle
end

function Time:get_display_text()
	if self:can_seek() then
		return format_time(state.time, state.duration) .. ' / ' .. format_time(state.duration, state.duration)
	elseif state.time ~= nil and not state.is_idle then
		return format_time(state.time, state.time) .. ' / 直播'
	end
	return '--:-- / --:--'
end

function Time:get_layout_ratios(size)
	local font_size = round(size * 0.78 * options.font_scale)
	local opts = {size = font_size, border = options.text_border * state.scale}
	local text = timestamp_zero_rep(self:get_display_text())
	local padding = round(font_size * 0.45)
	local width = text_width(text, opts) + padding * 2 + state.scale * 2
	local ratio = math.max(3.5, width / math.max(1, size))
	return ratio, ratio
end

function Time:queue_layout_refresh()
	if self.layout_refresh_pending or self.destroyed then return end
	self.layout_refresh_pending = true
	mp.add_timeout(0, self:create_action(function()
		self.layout_refresh_pending = false
		local size = math.max(1, self.by - self.ay)
		local ratio, ratio_min = self:get_layout_ratios(size)
		local key = string.format('%.2f/%.2f', ratio, ratio_min)
		if key ~= self.layout_key then
			self.layout_key = key
			Elements:maybe('controls', 'reflow')
		end
	end))
end

---@param value string
---@return number|nil
local function parse_target_time(value)
	if value:match('^%d+$') then return tonumber(value) end

	local parts = {}
	for part in value:gmatch('[^:]+') do
		if not part:match('^%d+$') then return nil end
		parts[#parts + 1] = tonumber(part)
	end
	if #parts == 2 then
		if parts[2] >= 60 then return nil end
		return parts[1] * 60 + parts[2]
	elseif #parts == 3 then
		if parts[2] >= 60 or parts[3] >= 60 then return nil end
		return parts[1] * 3600 + parts[2] * 60 + parts[3]
	end
end

function Time:begin_edit()
	if self.editing or not self:can_seek() then return end
	self.editing = true
	self.input = format_time(state.time, state.duration)
	self.cursor_index = #self.input
	self.select_all = true
	-- 时间输入只接受数字与冒号，编辑期间关闭输入法，避免候选窗抢焦点或出现在屏幕左上角。
	self.previous_input_ime = mp.get_property_bool('input-ime', false)
	if self.previous_input_ime then mp.set_property_bool('input-ime', false) end

	local flags = {repeatable = true, complex = true}
	local function bind(key, handler)
		self:add_key_binding(key, {self:create_action(handler), flags}, 'time_input')
	end

	bind('any_unicode', function(info) self:handle_text_input(info) end)
	for index = 0, 9 do bind('kp' .. index, function(info) self:handle_text_input(info) end) end
	bind('bs', function(info) self:handle_backspace(info) end)
	bind('del', function(info) self:handle_delete(info) end)
	bind('left', function(info) self:handle_cursor_move(-1, info) end)
	bind('right', function(info) self:handle_cursor_move(1, info) end)
	bind('home', function(info) self:handle_cursor_home_end(false, info) end)
	bind('end', function(info) self:handle_cursor_home_end(true, info) end)
	bind('enter', function(info) self:handle_submit(info) end)
	bind('kp_enter', function(info) self:handle_submit(info) end)
	bind('esc', function(info) if info.event ~= 'up' then self:end_edit() end end)
	bind('ctrl+v', function(info) self:handle_paste(info) end)

	self.cancel_click_listener = cursor:once('primary_down', self:create_action(function()
		self:end_edit()
	end))
	request_render()
end

function Time:end_edit()
	if self.cancel_click_listener then
		self.cancel_click_listener()
		self.cancel_click_listener = nil
	end
	if not self.editing then return end
	if self.previous_input_ime then mp.set_property_bool('input-ime', true) end
	self.previous_input_ime = false
	self.editing = false
	self.input = ''
	self.cursor_index = 0
	self.select_all = false
	self:remove_key_bindings('time_input')
	request_render()
end

function Time:prepare_insert()
	if self.select_all then
		self.input, self.cursor_index, self.select_all = '', 0, false
	end
end

function Time:insert_text(value)
	if not value:match('^[0-9:]+$') then return end
	self:prepare_insert()
	if #self.input + #value > 16 then return end
	self.input = self.input:sub(1, self.cursor_index) .. value .. self.input:sub(self.cursor_index + 1)
	self.cursor_index = self.cursor_index + #value
	request_render()
end

function Time:handle_text_input(info)
	if info.event == 'up' then return end
	local text = info.key_text
	if not text and info.key_name then text = info.key_name:match('KP_?(%d)') end
	if text then self:insert_text(text) end
end

function Time:handle_backspace(info)
	if info.event == 'up' then return end
	if self.select_all then
		self.input, self.cursor_index, self.select_all = '', 0, false
	elseif self.cursor_index > 0 then
		self.input = self.input:sub(1, self.cursor_index - 1) .. self.input:sub(self.cursor_index + 1)
		self.cursor_index = self.cursor_index - 1
	end
	request_render()
end

function Time:handle_delete(info)
	if info.event == 'up' then return end
	if self.select_all then
		self.input, self.cursor_index, self.select_all = '', 0, false
	else
		self.input = self.input:sub(1, self.cursor_index) .. self.input:sub(self.cursor_index + 2)
	end
	request_render()
end

function Time:handle_cursor_move(amount, info)
	if info.event == 'up' then return end
	if self.select_all then self.select_all = false end
	self.cursor_index = clamp(0, self.cursor_index + amount, #self.input)
	request_render()
end

function Time:handle_cursor_home_end(to_end, info)
	if info.event == 'up' then return end
	self.select_all = false
	self.cursor_index = to_end and #self.input or 0
	request_render()
end

function Time:handle_paste(info)
	if info.event == 'up' then return end
	local value = get_clipboard()
	if value then self:insert_text(value:gsub('%s+', '')) end
end

function Time:handle_submit(info)
	if info.event == 'up' then return end
	local target = parse_target_time(self.input)
	if not target then
		mp.osd_message('请输入 90、01:30 或 1:02:03', 2)
		return
	end
	if not self:can_seek() then
		self:end_edit()
		return
	end
	if target > state.duration then
		mp.osd_message('输入时间超出视频时长', 2)
		return
	end
	mp.commandv('script-message-to', 'uosc', 'timeline-seek-absolute', tostring(target))
	self:end_edit()
end

function Time:render()
	local visibility = self:get_visibility()
	if visibility <= 0 then return end

	if self.editing then
		cursor:zone('primary_click', self, function() end)
	elseif self:can_seek() then
		cursor:zone('primary_click', self, function() self:begin_edit() end)
	end

	local ass = assdraw.ass_new()
	local center_x, center_y = (self.ax + self.bx) / 2, (self.ay + self.by) / 2
	local text = self.editing and self.input or self:get_display_text()
	local opts = {size = self.font_size, color = bgt, border = options.text_border * state.scale, border_color = bg}

	if self.editing then
		local is_empty = text == ''
		local display_text = is_empty and '00:00' or text
		local text_width_value = math.max(text_width(display_text, opts), self.font_size * 3)
		local padding = round(self.font_size * 0.5)
		local ax, bx = center_x - text_width_value / 2 - padding, center_x + text_width_value / 2 + padding
		ass:rect(ax, self.ay, bx, self.by, {color = bg, opacity = 0.86, radius = state.radius, border = 1, border_color = fg})

		local text_left = center_x - text_width_value / 2
		local caret_x = text_left
		if self.select_all and not is_empty then
			ass:rect(text_left, center_y - self.font_size * 0.55,
				center_x + text_width_value / 2, center_y + self.font_size * 0.55, {color = fg, opacity = 0.8})
			opts.color, opts.border_color = bg, fg
			ass:txt(center_x, center_y, 5, ass_escape(text), opts)
			caret_x = center_x + text_width_value / 2
		elseif is_empty then
			ass:txt(center_x, center_y, 5, display_text, opts)
		else
			-- 以光标为锚点分两段绘制，避免 libass 实际字宽与 text_width 估算差异导致光标偏移。
			local head = text:sub(1, self.cursor_index)
			local tail = text:sub(self.cursor_index + 1)
			caret_x = text_left + text_width(head, opts)
			if head ~= '' then ass:txt(caret_x, center_y, 6, ass_escape(head), opts) end
			if tail ~= '' then ass:txt(caret_x, center_y, 4, ass_escape(tail), opts) end
		end

		if not self.select_all then
			ass:rect(caret_x, center_y - self.font_size * 0.58, caret_x + math.max(1, state.scale),
				center_y + self.font_size * 0.58, {color = fg, opacity = 1})
		end
	else
		local padding_x = round(self.font_size * 0.45)
		local padding_y = round(self.font_size * 0.12)
		local text_width_value = text_width(text, opts)
		local box_height = math.min(self.by - self.ay - state.scale * 4, self.font_size + padding_y * 2)
		local ax = center_x - text_width_value / 2 - padding_x
		local bx = center_x + text_width_value / 2 + padding_x
		local ay, by = center_y - box_height / 2, center_y + box_height / 2
		ass:rect(ax, ay, bx, by, {color = bg, opacity = visibility * 0.55, radius = state.radius})
		ass:txt(center_x, center_y, 5, text, opts)
	end

	return ass
end

return Time
