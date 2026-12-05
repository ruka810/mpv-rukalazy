local Element = require('elements/Element')

-- 字幕色号按钮：右下角 palette 图标，鼠标悬停到按钮上展开面板。
-- 面板自上而下：
--   1. 分段标签（文字 / 描边）+ 重置默认按钮
--   2. 实时字幕效果预览条（同时展示当前文字色与描边色）
--   3. 当前色块 + Hex 输入框（回车应用，支持 Ctrl+V / 右键原生剪贴板零延迟粘贴）
--   4. 10 格个人收藏色板（单击应用 / 双击保存当前色到此格 / 右键复制色号）
--   5. 底部状态提示（默认显示操作指引，悬停色块时实时显示色号）
--
-- 当前应用的 sub-color / sub-outline-color 通过 save_global_props 持久化到 saved-props.json
-- （不再直接改写 mpv.conf）；收藏色板持久化到 sub_color_presets.json / sub_outline_color_presets.json。

local ICON = 'palette'
local DEFAULT_FILL_COLOR = '#C8B6FF'
local DEFAULT_OUTLINE_COLOR = '#572172'
local DEFAULT_FILL_PRESETS = {
	'#FFB3B3', '#C7EECC', '#DCE2F1', '#FFFFFF', '#C8B6FF',
	'#FFFF00', '#FFE4A0', '#00FFFF', '#FF8800', '#888888',
}
local DEFAULT_OUTLINE_PRESETS = {
	'#3468C0', '#000000', '#FF0000', '#572172', '#0000FF',
	'#FFFF00', '#FF00FF', '#00FFFF', '#FF8800', '#888888',
}
local PRESETS_NUM = 10
local GRID_COLS, GRID_ROWS = 5, 2

-- ── 颜色工具 ──
-- 统一成 #RRGGBB；支持 #RRGGBB / RRGGBB / #AARRGGBB（mpv 原生格式）/ &HBBGGRR(/&) / &HAABBGGRR&。
local function normalize_hex(input)
	if not input then return nil end
	local s = tostring(input):gsub('%s+', ''):upper()
	if s:sub(1, 2) == '&H' then
		s = s:gsub('^&H', ''):gsub('&$', '')
		if #s == 8 then s = s:sub(3) end
		local bb, gg, rr = s:match('^(%x%x)(%x%x)(%x%x)$')
		return bb and ('#' .. rr .. gg .. bb) or nil
	end
	s = s:gsub('^#', '')
	if #s == 8 then s = s:sub(3) end
	local r, g, b = s:match('^(%x%x)(%x%x)(%x%x)$')
	return r and ('#' .. r .. g .. b) or nil
end

-- #RRGGBB -> BGR 六位（uosc ass:rect/ass:txt 的 \1c&H 需要 BGR）
local function to_ass_color(hex)
	local r, g, b = (hex or ''):match('#(%x%x)(%x%x)(%x%x)')
	return r and (b .. g .. r) or 'FFFFFF'
end

-- 按感知亮度自动选择高对比度前景（浅色块配深色标记，深色块配白色标记）
local function contrast_ass_color(hex)
	local r, g, b = (hex or ''):match('#(%x%x)(%x%x)(%x%x)')
	if not r then return '000000' end
	local lum = 0.299 * tonumber(r, 16) + 0.587 * tonumber(g, 16) + 0.114 * tonumber(b, 16)
	return lum > 155 and '111111' or 'FFFFFF'
end

-- ── 预设持久化 ──
local function presets_path(file)
	return mp.find_config_file(file)
		or mp.command_native({ 'expand-path', '~~/' .. file })
end

local function load_presets(filename, defaults, current)
	local path = presets_path(filename)
	if path then
		local f = io.open(path, 'r')
		if f then
			local ok, data = pcall(function() return utils.parse_json(f:read('*a')) end)
			f:close()
			if ok and type(data) == 'table' then
				local presets = {}
				for i = 1, PRESETS_NUM do
					local hex = normalize_hex(data[i])
					if not hex then
						hex = (i == 1 and normalize_hex(current)) or defaults[i]
					end
					presets[i] = hex
				end
				return presets
			end
		end
	end
	local presets = {}
	for i = 1, PRESETS_NUM do presets[i] = defaults[i] end
	return presets
end

local function save_presets(filename, presets)
	local path = presets_path(filename)
	if not path then return false end
	local f = io.open(path, 'w')
	if not f then return false end
	f:write(utils.format_json(presets))
	f:close()
	return true
end

---@class SubColorButton : Element
local SubColorButton = class(Element)

function SubColorButton:new(id, props) return Class.new(self, id, props) --[[@as SubColorButton]] end
function SubColorButton:init(id, props)
	self.foreground = props.foreground or fg
	self.background = props.background or bg

	-- mode = 'fill'（文字）| 'outline'（描边）
	self.mode = 'fill'
	self.current_color = normalize_hex(mp.get_property('sub-color')) or DEFAULT_FILL_COLOR
	self.outline_color = normalize_hex(mp.get_property('sub-outline-color')) or DEFAULT_OUTLINE_COLOR
	self.presets = load_presets('sub_color_presets.json', DEFAULT_FILL_PRESETS, self.current_color)
	self.outline_presets = load_presets('sub_outline_color_presets.json', DEFAULT_OUTLINE_PRESETS, self.outline_color)

	self.text_input = self.current_color
	self.cursor_index = #self.current_color
	self.text_input_active = false
	self.p_bounds = nil
	self.hover_index = nil
	self.hover_tab = nil
	self.hover_reset = false
	self.hover_input = false
	self.last_click_index = nil
	self.last_click_time = 0
	self:refresh_tooltip()

	Element.init(self, id, props)

	self:observe_mp_property('sub-color', function(_, value)
		local hex = normalize_hex(value)
		if not hex then return end
		self.current_color = hex
		self:refresh_tooltip()
		if self.mode == 'fill' and not self.text_input_active then
			self.text_input, self.cursor_index = hex, #hex
		end
		request_render()
	end)
	self:observe_mp_property('sub-outline-color', function(_, value)
		local hex = normalize_hex(value)
		if not hex then return end
		self.outline_color = hex
		self:refresh_tooltip()
		if self.mode == 'outline' and not self.text_input_active then
			self.text_input, self.cursor_index = hex, #hex
		end
		request_render()
	end)
end

-- 当前 mode 对应的属性名、预设集合、预设文件名、当前色与默认色。
function SubColorButton:color_state()
	if self.mode == 'outline' then
		return {
			prop = 'sub-outline-color',
			presets = self.outline_presets,
			current = self.outline_color,
			default = DEFAULT_OUTLINE_COLOR,
			file = 'sub_outline_color_presets.json',
		}
	end
	return {
		prop = 'sub-color',
		presets = self.presets,
		current = self.current_color,
		default = DEFAULT_FILL_COLOR,
		file = 'sub_color_presets.json',
	}
end

function SubColorButton:set_preset(index, hex)
	if self.mode == 'outline' then self.outline_presets[index] = hex else self.presets[index] = hex end
end

function SubColorButton:refresh_tooltip()
	self.tooltip = string.format('字幕颜色 %s / 描边 %s', self.current_color, self.outline_color)
end

function SubColorButton:switch_mode(mode)
	if self.mode == mode then return end
	self.mode = mode
	self:text_input_blur()
	local cur = (mode == 'outline') and self.outline_color or self.current_color
	self.text_input, self.cursor_index = cur, #cur
	self.hover_index, self.hover_tab = nil, nil
	self:refresh_tooltip()
	request_render()
end

function SubColorButton:reset_current_color()
	local st = self:color_state()
	mp.set_property(st.prop, st.default)
	self.text_input, self.cursor_index = st.default, #st.default
	self:text_input_blur()
	mp.osd_message((self.mode == 'outline' and '字幕描边' or '字幕文字') .. '已恢复默认 ' .. st.default, 1.5)
end

function SubColorButton:destroy()
	self:remove_key_bindings('subcolor')
	Element.destroy(self)
end

-- 面板显隐规则：
--  - 鼠标在按钮上 → 展开；
--  - 面板已展开时鼠标在面板内或「按钮—面板」过渡带内 → 保持；
--  - 其余 → 收起并失焦输入框。
function SubColorButton:update_proximity()
	if cursor.hidden then
		self.proximity = 0
		self:text_input_blur()
		return
	end

	local in_button = cursor:collides_with(self)
	local keep = in_button
	if not keep and self.proximity > 0 and self.p_bounds then
		local p = self.p_bounds
		local in_panel = cursor:collides_with(p)
		local in_connector =
			cursor.y <= self.ay and cursor.y >= p.by and cursor.x >= p.ax and cursor.x <= self.bx
		keep = in_panel or in_connector
	end

	if keep then
		self.proximity = 1
	else
		self.proximity = 0
		self:text_input_blur()
	end
end

-- 面板几何布局（始终计算，仅 proximity > 0 时渲染）。
function SubColorButton:get_panel_bounds()
	local scale = state.scale * 1.2
	local pad = round(8 * scale)
	local gap = round(6 * scale)
	local tab_h = round(20 * scale)
	local preview_h = round(24 * scale)
	local input_h = round(22 * scale)
	local cw = round(28 * scale)
	local sw = round(24 * scale)
	local sp = round(5 * scale)
	local footer_h = round(14 * scale)
	local grid_w = GRID_COLS * sw + (GRID_COLS - 1) * sp
	local grid_h = GRID_ROWS * sw + (GRID_ROWS - 1) * sp

	local width = pad * 2 + grid_w
	local height = pad + tab_h + gap + preview_h + gap + input_h + gap + grid_h + round(5 * scale) + footer_h + pad

	local bx = math.min(self.bx, display.width - round(8 * scale))
	local ax = bx - width
	if ax < round(8 * scale) then
		ax = round(8 * scale)
		bx = ax + width
	end
	local by = self.ay - round(6 * scale)
	local ay = math.max(round(8 * scale), by - height)
	by = ay + height

	local ix = ax + pad
	local right_x = bx - pad

	-- 顶部：分段标签（文字 / 描边）+ 右侧重置按钮
	local reset_w = round(34 * scale)
	local tabs_right = right_x - reset_w - round(4 * scale)
	local tabs_bg = { ax = ix, ay = ay + pad, bx = tabs_right, by = ay + pad + tab_h }
	local tab_w = (tabs_bg.bx - tabs_bg.ax) / 2
	local tab_fill = { ax = tabs_bg.ax, ay = tabs_bg.ay, bx = tabs_bg.ax + tab_w, by = tabs_bg.by }
	local tab_outline = { ax = tabs_bg.ax + tab_w, ay = tabs_bg.ay, bx = tabs_bg.bx, by = tabs_bg.by }
	local reset_btn = { ax = tabs_right + round(4 * scale), ay = tabs_bg.ay, bx = right_x, by = tabs_bg.by }

	-- 实时字幕样式预览条
	local prev_ay = tabs_bg.by + gap
	local preview = { ax = ix, ay = prev_ay, bx = right_x, by = prev_ay + preview_h }

	-- 色块 + Hex 输入框
	local row_ay = preview.by + gap
	local row_by = row_ay + input_h
	local swatch = { ax = ix, ay = row_ay, bx = ix + cw, by = row_by }
	local input = { ax = ix + cw + round(5 * scale), ay = row_ay, bx = right_x, by = row_by }

	-- 2x5 收藏预设网格
	local gy = row_by + gap
	local swatches = {}
	for row = 0, GRID_ROWS - 1 do
		for col = 0, GRID_COLS - 1 do
			local i = row * GRID_COLS + col + 1
			swatches[i] = {
				index = i,
				ax = ix + col * (sw + sp),
				ay = gy + row * (sw + sp),
				bx = ix + col * (sw + sp) + sw,
				by = gy + row * (sw + sp) + sw,
			}
		end
	end

	-- 底部操作指引 / 悬停色号状态行
	local footer_ay = gy + grid_h + round(5 * scale)
	local footer = { ax = ix, ay = footer_ay, bx = right_x, by = footer_ay + footer_h }

	return {
		ax = ax, ay = ay, bx = bx, by = by,
		tabs_bg = tabs_bg, tab_fill = tab_fill, tab_outline = tab_outline, reset_btn = reset_btn,
		preview = preview, swatch = swatch, input = input, swatches = swatches, footer = footer,
	}
end

-- 悬停高亮检测
function SubColorButton:update_hover(p)
	self.hover_index = nil
	self.hover_tab = nil
	self.hover_reset = false
	self.hover_input = false
	if cursor.hidden then return end
	if cursor:collides_with(p.tab_fill) then self.hover_tab = 'fill'
	elseif cursor:collides_with(p.tab_outline) then self.hover_tab = 'outline'
	elseif cursor:collides_with(p.reset_btn) then self.hover_reset = true
	elseif cursor:collides_with(p.input) or cursor:collides_with(p.swatch) then self.hover_input = true
	else
		for i = 1, PRESETS_NUM do
			if cursor:collides_with(p.swatches[i]) then self.hover_index = i; break end
		end
	end
end

function SubColorButton:render()
	local visibility = self:get_visibility()
	if visibility <= 0 then
		self:text_input_blur()
		return
	end
	if self.proximity <= 0 then self:text_input_blur() end

	local show_panel = self.proximity > 0
	local bg_opacity = config.opacity.controls
	if show_panel and bg_opacity < 0.3 then bg_opacity = 0.3 end

	local ass = assdraw.ass_new()

	-- 按钮背景
	ass:rect(self.ax, self.ay, self.bx, self.by, {
		color = self.background, radius = state.radius, opacity = visibility * bg_opacity,
	})

	-- 当前色小角标（右下角，带高对比描边）
	local dot = round((self.by - self.ay) * 0.32)
	local cur_hex = self:color_state().current
	ass:rect(self.bx - dot, self.by - dot, self.bx, self.by, {
		color = to_ass_color(cur_hex), opacity = visibility,
		border = 1, border_color = self.foreground, radius = math.max(1, round(dot * 0.35)),
	})

	-- 图标
	local cx_icon, cy_icon = round(self.ax + (self.bx - self.ax) / 2), round(self.ay + (self.by - self.ay) / 2)
	ass:icon(cx_icon, cy_icon, round((self.by - self.ay) * 0.7), ICON, {
		color = self.foreground, border = options.text_border * state.scale,
		border_color = self.background, opacity = visibility,
	})

	if show_panel then
		local p = self:get_panel_bounds()
		self.p_bounds = p
		self:update_hover(p)
		self:render_panel(ass, visibility, p)
	end

	-- 点击按钮：聚焦到输入框
	cursor:zone('primary_click', self, self:create_action(function() self:focus_text_input() end))

	return ass
end

function SubColorButton:render_panel(ass, visibility, p)
	local scale = state.scale * 1.2
	local font = round(12 * scale)
	local fgcol = self.foreground
	local bgcol = self.background
	local radius = math.max(3, round(state.radius * 1.1))

	-- 面板底框（柔和半透明边框）
	ass:rect(p.ax, p.ay, p.bx, p.by, {
		color = bgcol, opacity = visibility * 0.94,
		radius = radius, border = 1, border_color = fgcol, border_opacity = visibility * 0.28,
	})

	local st = self:color_state()

	-- 1. 分段切换标签：文字 / 描边
	local tab_radius = math.max(2, round(state.radius * 0.7))
	ass:rect(p.tabs_bg.ax, p.tabs_bg.ay, p.tabs_bg.bx, p.tabs_bg.by, {
		color = fgcol, opacity = visibility * 0.08, radius = tab_radius,
	})
	local tab_font = round(11 * scale)
	local function draw_tab(tab, label, active, hover)
		if active then
			ass:rect(tab.ax + 1, tab.ay + 1, tab.bx - 1, tab.by - 1, {
				color = fgcol, opacity = visibility * 0.92, radius = tab_radius,
			})
		elseif hover then
			ass:rect(tab.ax + 1, tab.ay + 1, tab.bx - 1, tab.by - 1, {
				color = fgcol, opacity = visibility * 0.16, radius = tab_radius,
			})
		end
		ass:txt((tab.ax + tab.bx) / 2, (tab.ay + tab.by) / 2, 5, label, {
			size = tab_font, bold = active,
			color = active and bgcol or fgcol,
			opacity = visibility * (active and 1 or (hover and 0.95 or 0.72)),
		})
	end
	draw_tab(p.tab_fill, '文字', self.mode == 'fill', self.hover_tab == 'fill')
	draw_tab(p.tab_outline, '描边', self.mode == 'outline', self.hover_tab == 'outline')

	-- 重置按钮
	ass:rect(p.reset_btn.ax, p.reset_btn.ay, p.reset_btn.bx, p.reset_btn.by, {
		color = fgcol, opacity = visibility * (self.hover_reset and 0.22 or 0.08),
		radius = tab_radius,
	})
	ass:txt((p.reset_btn.ax + p.reset_btn.bx) / 2, (p.reset_btn.ay + p.reset_btn.by) / 2, 5, '重置', {
		size = round(10 * scale),
		color = fgcol,
		opacity = visibility * (self.hover_reset and 1 or 0.65),
	})

	-- 2. 实时字幕效果预览条（文字色 + 描边色联动预览）
	local typed_hex = normalize_hex(self.text_input)
	local preview_fill = (self.mode == 'fill' and typed_hex) or self.current_color
	local preview_outline = (self.mode == 'outline' and typed_hex) or self.outline_color
	ass:rect(p.preview.ax, p.preview.ay, p.preview.bx, p.preview.by, {
		color = '141414', opacity = visibility * 0.92,
		radius = tab_radius, border = 1, border_color = fgcol, border_opacity = visibility * 0.14,
	})
	ass:txt((p.preview.ax + p.preview.bx) / 2, (p.preview.ay + p.preview.by) / 2, 5, '字幕预览 Subtitle', {
		size = round(13 * scale),
		color = to_ass_color(preview_fill),
		border = math.max(1.5, 1.6 * scale),
		border_color = to_ass_color(preview_outline),
		opacity = visibility,
	})

	-- 3. 当前色块 + Hex 输入框
	local live = typed_hex or st.current
	ass:rect(p.swatch.ax, p.swatch.ay, p.swatch.bx, p.swatch.by, {
		color = to_ass_color(live), opacity = visibility,
		radius = tab_radius, border = 1, border_color = fgcol, border_opacity = visibility * 0.4,
	})

	local input = p.input
	local text = self.text_input
	local shown = text == '' and '#RRGGBB' or text
	local input_opts = {
		size = font, color = fgcol,
		opacity = visibility * (text == '' and 0.45 or 0.95),
	}
	local pad = round(font * 0.45)
	local icy = (input.ay + input.by) / 2
	local text_x = input.ax + pad
	local right_limit = input.bx - pad

	ass:rect(input.ax, input.ay, input.bx, input.by, {
		color = fgcol, opacity = visibility * (self.text_input_active and 0.14 or (self.hover_input and 0.10 or 0.06)),
		radius = tab_radius,
		border = 1, border_color = fgcol,
		border_opacity = visibility * (self.text_input_active and 0.85 or (self.hover_input and 0.35 or 0.18)),
	})
	ass:txt(text_x, icy, 4, ass_escape(shown), input_opts)

	if self.text_input_active then
		local caret_x = text_x + text_width(text:sub(1, self.cursor_index), input_opts)
		caret_x = clamp(text_x, caret_x, right_limit)
		ass:rect(caret_x, icy - font * 0.52, caret_x + math.max(1, round(scale)), icy + font * 0.52, {
			color = fgcol, opacity = 1,
		})
	end

	-- 4. 收藏预设色块（2x5）
	for i = 1, PRESETS_NUM do
		local s = p.swatches[i]
		local hex = st.presets[i]
		local is_hover = self.hover_index == i
		local is_current = normalize_hex(hex) == st.current
		local c_mark = contrast_ass_color(hex)
		ass:rect(s.ax, s.ay, s.bx, s.by, {
			color = to_ass_color(hex), opacity = visibility * 0.96,
			radius = tab_radius,
			border = is_hover and 2 or 1,
			border_color = is_hover and fgcol or c_mark,
			border_opacity = visibility * (is_hover and 1 or 0.35),
		})
		if is_current then
			-- 居中高对比度小圆点标记当前色，浅色/深色块都清晰可见
			local r_dot = round(3.2 * scale)
			local cx, cy = (s.ax + s.bx) / 2, (s.ay + s.by) / 2
			ass:rect(cx - r_dot, cy - r_dot, cx + r_dot, cy + r_dot, {
				color = c_mark, opacity = visibility * 0.95, radius = r_dot,
			})
		end
	end

	-- 5. 底部状态行（悬停时展示当前槽色号，无遮挡不裁切）
	local footer_text
	if self.hover_index then
		footer_text = string.format('%s  单击应用 · 双击覆盖收藏', st.presets[self.hover_index])
	elseif self.hover_reset then
		footer_text = '恢复默认 ' .. st.default
	elseif self.text_input_active then
		footer_text = 'Enter 应用 · Ctrl+V 粘贴 · Esc 取消'
	else
		footer_text = '单击应用 · 双击收藏 · 右键复制'
	end
	ass:txt((p.footer.ax + p.footer.bx) / 2, (p.footer.ay + p.footer.by) / 2, 5, footer_text, {
		size = round(9.5 * scale),
		color = fgcol,
		opacity = visibility * (self.hover_index and 0.92 or 0.55),
	})

	-- 命中检测
	cursor:zone('primary_click', p.tab_fill, self:create_action(function() self:switch_mode('fill') end))
	cursor:zone('primary_click', p.tab_outline, self:create_action(function() self:switch_mode('outline') end))
	cursor:zone('primary_click', p.reset_btn, self:create_action(function() self:reset_current_color() end))
	cursor:zone('primary_click', p.swatch, self:create_action(function() self:focus_text_input() end))
	cursor:zone('primary_click', input, self:create_action(function() self:focus_text_input() end))
	cursor:zone('secondary_click', input, self:create_action(function()
		if not self.text_input_active then self:paste_from_clipboard() end
	end))
	for i = 1, PRESETS_NUM do
		(function(idx)
			local hex = st.presets[idx]
			cursor:zone('primary_click', p.swatches[idx], self:create_action(function() self:handle_preset_click(idx) end))
			cursor:zone('secondary_click', p.swatches[idx], self:create_action(function() self:copy_hex_to_clipboard(hex) end))
		end)(i)
	end
end

-- ── 交互 ──
function SubColorButton:focus_text_input()
	self.text_input_active = true
	self.text_input = ''
	self.cursor_index = 0
	-- Hex 输入仅接受 ASCII 字符 #0-9A-F，刻意不启用中文输入法，避免输入法候选框乱飘
	self:register_input_bindings()
	request_render()
end

function SubColorButton:text_input_blur()
	if self.text_input_active then
		self.text_input_active = false
		local cur = self:color_state().current
		if not normalize_hex(self.text_input) then
			self.text_input, self.cursor_index = cur, #cur
		end
		self:remove_key_bindings('subcolor')
		request_render()
	end
end

function SubColorButton:register_input_bindings()
	if self:has_keybindings('subcolor') then return end
	local flags = { repeatable = true, complex = true }
	local function bind(key, handler)
		self:add_key_binding(key, { self:create_action(handler), flags }, 'subcolor')
	end
	bind('any_unicode', function(info) self:handle_text_input(info) end)
	for i = 0, 9 do bind('kp' .. i, function(info) self:handle_text_input(info) end) end
	bind('bs', function(info) self:handle_backspace(info) end)
	bind('del', function(info) self:handle_delete(info) end)
	bind('left', function(info) self:handle_cursor_move(-1, info) end)
	bind('right', function(info) self:handle_cursor_move(1, info) end)
	bind('home', function(info) self:handle_cursor_home_end(false, info) end)
	bind('end', function(info) self:handle_cursor_home_end(true, info) end)
	bind('enter', function(info) self:handle_submit(info) end)
	bind('kp_enter', function(info) self:handle_submit(info) end)
	bind('ctrl+v', function(info) self:handle_paste(info) end)
	self:add_key_binding('MBTN_RIGHT', {
		self:create_action(function(info) if info and info.event ~= 'up' then self:paste_from_clipboard() end end),
	}, 'subcolor')
	bind('esc', function(info) if info.event ~= 'up' then self:text_input_blur() end end)
end

function SubColorButton:handle_text_input(info)
	if info.event == 'up' then return end
	local text = info.key_text
	if not text and info.key_name then
		text = info.key_name:match('KP_?(.+)')
	end
	if not text then return end
	local filtered = ''
	for i = 1, #text do
		local ch = text:sub(i, i):upper()
		if ch == '#' then
			if self.cursor_index == 0 and not self.text_input:find('#', 1, true) then
				filtered = filtered .. ch
			end
		elseif ch:match('[0-9A-F]') then
			filtered = filtered .. ch
		end
	end
	if filtered ~= '' then self:insert_text(filtered) end
end

-- 原生剪贴板读取（零进程、零卡顿）
function SubColorButton:paste_from_clipboard()
	self:focus_text_input()
	pcall(mp.commandv, 'update-clipboard', 'text')
	local raw = mp.get_property('clipboard/text')
	local hex = normalize_hex(raw)
	if not hex and type(raw) == 'string' then
		local match = raw:match('#?%x%x%x%x%x%x%x?%x?')
		hex = normalize_hex(match)
	end
	if hex then
		self.text_input = hex
		self.cursor_index = #hex
		request_render()
	else
		mp.osd_message('剪贴板中未找到有效色号', 1.5)
	end
end

function SubColorButton:handle_paste(info)
	if info.event == 'up' then return end
	self:paste_from_clipboard()
end

-- 原生剪贴板写入（零进程、零卡顿）
function SubColorButton:copy_hex_to_clipboard(hex)
	local clean = normalize_hex(hex)
	if not clean then return end
	local ok = pcall(mp.set_property, 'clipboard/text', clean)
	if ok then
		mp.osd_message('已复制 ' .. clean, 1.2)
	else
		mp.osd_message('复制失败', 1.2)
	end
end

function SubColorButton:insert_text(value)
	if #self.text_input + #value > 7 then return end
	self.text_input = self.text_input:sub(1, self.cursor_index) .. value .. self.text_input:sub(self.cursor_index + 1)
	self.cursor_index = self.cursor_index + #value
	request_render()
end

function SubColorButton:handle_backspace(info)
	if info.event == 'up' then return end
	if self.cursor_index > 0 then
		self.text_input = self.text_input:sub(1, self.cursor_index - 1) .. self.text_input:sub(self.cursor_index + 1)
		self.cursor_index = self.cursor_index - 1
	end
	request_render()
end

function SubColorButton:handle_delete(info)
	if info.event == 'up' then return end
	if self.cursor_index < #self.text_input then
		self.text_input = self.text_input:sub(1, self.cursor_index) .. self.text_input:sub(self.cursor_index + 2)
	end
	request_render()
end

function SubColorButton:handle_cursor_move(amount, info)
	if info.event == 'up' then return end
	self.cursor_index = clamp(0, self.cursor_index + amount, #self.text_input)
	request_render()
end

function SubColorButton:handle_cursor_home_end(to_end, info)
	if info.event == 'up' then return end
	self.cursor_index = to_end and #self.text_input or 0
	request_render()
end

function SubColorButton:handle_submit(info)
	if info.event == 'up' then return end
	local hex = normalize_hex(self.text_input)
	if hex then
		local st = self:color_state()
		mp.set_property(st.prop, hex)
		self.text_input, self.cursor_index = hex, #hex
		self:text_input_blur()
	else
		mp.osd_message('无效色号，请输入 6 位十六进制如 #C8B6FF', 1.5)
	end
end

function SubColorButton:handle_preset_click(index)
	local st = self:color_state()
	local now = mp.get_time()
	if self.last_click_index == index and now - self.last_click_time < 0.35 then
		-- 双击：将当前输入框（或当前字幕色）收藏保存到该预设槽
		local hex = normalize_hex(self.text_input) or st.current
		self:set_preset(index, hex)
		save_presets(st.file, st.presets)
		mp.set_property(st.prop, hex)
		self.last_click_index = nil
		mp.osd_message(string.format('已收藏 %s 到预设 %d', hex, index), 1.2)
	else
		self.last_click_index = index
		self.last_click_time = now
		local hex = st.presets[index]
		mp.set_property(st.prop, hex)
		self.text_input, self.cursor_index = hex, #hex
	end
end

return SubColorButton
