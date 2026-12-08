local mp = require 'mp'

local M = {}

function M.ass_escape(value)
    return tostring(value or ''):gsub('\\', '\\\\'):gsub('{', '\\{'):gsub('}', '\\}')
        :gsub('[\r\n]+', ' ')
end

function M.ass_escape_event(value)
    return tostring(value or ''):gsub('\\', '\\\\'):gsub('{', '\\{'):gsub('}', '\\}')
        :gsub('[\r\n]+', '\\N')
end

function M.color_to_ass(color)
    if type(color) == 'number' then
        local red = math.floor(color / 65536) % 256
        local green = math.floor(color / 256) % 256
        local blue = color % 256
        return string.format('%02X%02X%02X', blue, green, red), red, green, blue
    end
    local hex = tostring(color or ''):gsub('#', '')
    if #hex == 6 and hex:match('^[%x]+$') then
        local red = tonumber(hex:sub(1, 2), 16) or 42
        local green = tonumber(hex:sub(3, 4), 16) or 96
        local blue = tonumber(hex:sub(5, 6), 16) or 178
        return string.format('%02X%02X%02X', blue, green, red), red, green, blue
    end
    return 'FFFFFF', 255, 255, 255
end

function M.utf8_length_at(value, index)
    local byte = value:byte(index) or 0
    if byte < 0x80 then return 1 end
    if byte < 0xE0 then return 2 end
    if byte < 0xF0 then return 3 end
    return 4
end

function M.estimate_text_width(value, font_size)
    local width, index = 0, 1
    value = tostring(value or '')
    while index <= #value do
        local byte = value:byte(index) or 0
        width = width + (byte < 0x80 and font_size * 0.55 or font_size)
        index = index + M.utf8_length_at(value, index)
    end
    return width
end

function M.truncate_text(value, max_width, font_size)
    value = tostring(value or ''):gsub('[\r\n]+', ' ')
    if M.estimate_text_width(value, font_size) <= max_width then return M.ass_escape(value) end
    local output, index = {}, 1
    local suffix_width = M.estimate_text_width('…', font_size)
    local used = 0
    while index <= #value do
        local length = M.utf8_length_at(value, index)
        local byte = value:byte(index) or 0
        local next_width = byte < 0x80 and font_size * 0.55 or font_size
        if used + next_width + suffix_width > max_width then break end
        output[#output + 1] = value:sub(index, index + length - 1)
        used = used + next_width
        index = index + length
    end
    return M.ass_escape(table.concat(output) .. '…')
end

function M.wrap_text(value, max_width, font_size)
    value = tostring(value or ''):gsub('[\r\n]+', ' ')
    local lines, line, used, index = {}, {}, 0, 1
    while index <= #value do
        local length = M.utf8_length_at(value, index)
        local byte = value:byte(index) or 0
        local char = value:sub(index, index + length - 1)
        local char_width = byte < 0x80 and font_size * 0.55 or font_size
        if #line > 0 and used + char_width > max_width then
            lines[#lines + 1] = table.concat(line)
            line, used = {}, 0
        end
        line[#line + 1] = char
        used = used + char_width
        index = index + length
    end
    if #line > 0 then lines[#lines + 1] = table.concat(line) end
    if #lines == 0 then lines[1] = '' end
    return lines
end

function M.format_superchat_price(value)
    local price = tonumber(value)
    if not price then return '?' end
    if price == math.floor(price) then return tostring(math.floor(price)) end
    return string.format('%.1f', price):gsub('%.0$', '')
end

function M.live_font_size(height, font_scale)
    local size = math.max(19, math.floor(50 * height / 1080 + 0.5) - 1)
    if mp.get_property_bool('fullscreen', false) then
        size = math.max(19, math.floor(size * 0.80 + 0.5))
    end
    return math.max(1, math.floor(size * (font_scale or 1) + 0.5))
end

function M.normalized_live_text(value)
    return tostring(value or ''):gsub('[\r\n]+', ' ')
end

function M.lower_bound(events, value)
    local first, last = 1, #events + 1
    while first < last do
        local middle = math.floor((first + last) / 2)
        if (tonumber(events[middle].start) or 0) < value then
            first = middle + 1
        else
            last = middle
        end
    end
    return first
end

function M.upper_bound(events, value)
    local first, last = 1, #events + 1
    while first < last do
        local middle = math.floor((first + last) / 2)
        if (tonumber(events[middle].start) or 0) <= value then
            first = middle + 1
        else
            last = middle
        end
    end
    return first
end

function M.overlay_target_fps()
    local fps = mp.get_property_number('display-fps', 0) or 0
    if fps <= 0 then fps = mp.get_property_number('estimated-display-fps', 0) or 0 end
    if fps <= 0 then fps = 60 end
    return math.min(240, math.max(1, math.floor(fps + 0.5)))
end

return M
