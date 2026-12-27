local Element = require('elements/Element')

---@class BufferingIndicator : Element
local BufferingIndicator = class(Element)

function BufferingIndicator:new() return Class.new(self) --[[@as BufferingIndicator]] end
function BufferingIndicator:init()
	Element.init(self, 'buffering_indicator', {ignores_curtain = true, render_order = 2})
	self.enabled = false
	self.local_grace = mp.add_timeout(0.35, request_render)
	self.local_grace:kill()
	self:register_disposer(function() self.local_grace:kill() end)
	self:decide_enabled()
end

function BufferingIndicator:decide_enabled()
	local cache = state.cache_underrun or state.cache_buffering and state.cache_buffering < 100
	local player = state.core_idle and not state.eof_reached
	local local_file = state.path and not state.is_stream and not is_protocol(state.path)
	if local_file then
		local waiting = not not (player and cache and state.uncached_ranges)
		if waiting and (not self.enabled or not self.was_local) then self.local_grace:resume() end
		if not waiting then self.local_grace:kill() end
		self.enabled = waiting
	elseif self.enabled then
		if not player or (state.pause and not cache) then self.enabled = false end
	elseif player and cache and state.uncached_ranges then
		self.enabled = true
	end
	if not local_file then self.local_grace:kill() end
	self.was_local = local_file
end

function BufferingIndicator:on_prop_pause() self:decide_enabled() end
function BufferingIndicator:on_prop_core_idle() self:decide_enabled() end
function BufferingIndicator:on_prop_eof_reached() self:decide_enabled() end
function BufferingIndicator:on_prop_uncached_ranges() self:decide_enabled() end
function BufferingIndicator:on_prop_cache_buffering() self:decide_enabled() end
function BufferingIndicator:on_prop_cache_underrun() self:decide_enabled() end
function BufferingIndicator:on_prop_path() self:decide_enabled() end
function BufferingIndicator:on_prop_is_stream() self:decide_enabled() end

function BufferingIndicator:render()
	local timeline = Elements.timeline
	if self.was_local and (
		self.local_grace:is_enabled()
		or (timeline and timeline.is_seek_preview_active and timeline:is_seek_preview_active())
	) then
		return
	end
	local ass = assdraw.ass_new()
	ass:rect(0, 0, display.width, display.height, {color = bg, opacity = config.opacity.buffering_indicator})
	local size = round(30 + math.min(display.width, display.height) / 10)
	local opacity = (Elements.menu and Elements.menu:is_alive()) and 0.3 or 0.8
	ass:spinner(display.width / 2, display.height / 2, size, {color = fg, opacity = opacity})
	return ass
end

return BufferingIndicator
