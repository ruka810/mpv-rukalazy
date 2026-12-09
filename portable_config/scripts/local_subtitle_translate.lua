-- 本地外挂字幕翻译：未启用 AI/Whisper 字幕时，W 键翻译当前选中的本地
-- 字幕文件（.srt/.ass/.ssa/.vtt），支持「双语」与「仅译文」两种显示模式。
-- 本脚本不修改 Whisper：Whisper 启用时 W 仍由 whisper_realtime 处理。
local mp = require 'mp'
local msg = require 'mp.msg'
local utils = require 'mp.utils'

local function load_translate_engine()
    local ok, mod = pcall(require, 'translate_engine')
    if ok and type(mod) == 'table' then return mod end
    local module_path = mp.find_config_file('script-modules/translate_engine.lua')
    if module_path then return dofile(module_path) end
    local source = debug.getinfo(1, 'S').source
    local script_path = source:match('^@(.+)$')
    local dir = script_path and script_path:match('^(.*)[/\\][^/\\]+$') or '.'
    return dofile(dir .. '/../script-modules/translate_engine.lua')
end

local engine = load_translate_engine()

local TRACK_TITLE = '本地字幕翻译'
local FILE_MARKER = 'local_subtitle_translate_'
local MIN_TRANSLATE_INTERVAL = 0.8
local TRANSLATE_FAIL_COOLDOWN = 30
local TRANSLATE_FAIL_RETRY_SECONDS = 60
local TRANSLATE_WINDOW_BEHIND = 15
local TRANSLATE_WINDOW_AHEAD = 120
local SUPPORTED_EXTENSIONS = { srt = true, ass = true, ssa = true, vtt = true }

local PYTHON = mp.command_native({ 'expand-path', '~~/../python.exe' })
local READER = mp.command_native({ 'expand-path', '~~/tools/local_subtitle_reader.py' })
local CACHE_DIR = mp.command_native({ 'expand-path', '~~/cache' })

local state = {
    mode = 'off',               -- 'off' | 'bilingual' | 'translated_only'
    generation = 0,
    source_path = nil,
    source_track_id = nil,
    generated_track_id = nil,
    output_path = nil,
    entries = {},
    cache = {},                 -- [归一化原文] = 译文（同一文件内复用）
    cache_path = nil,
    pending = {},
    failed = {},
    busy = false,
    last_sent = 0,
    retry_after = 0,
    translate_config_warn_at = 0,
    previous_sid = nil,
    previous_secondary_sid = nil,
    previous_sub_visibility = true,
    previous_secondary_visibility = false,
    previous_sub_pos = nil,
    previous_secondary_sub_pos = nil,
    sid_guard_until = 0,
}

local timer

local function trim(value)
    local text = tostring(value or '')
    text = text:gsub('^%s+', '')
    text = text:gsub('%s+$', '')
    return text
end

local function now_time()
    return mp.get_property_number('playback-time')
end

local function message(text, duration)
    mp.osd_message(text, duration or 2.5)
end

local function track_list()
    local tracks = mp.get_property_native('track-list')
    return type(tracks) == 'table' and tracks or {}
end

local function is_generated_track(track)
    if not track or track.type ~= 'sub' then return false end
    local title = tostring(track.title or '')
    if title:sub(1, #TRACK_TITLE) == TRACK_TITLE then return true end
    local path = tostring(track['external-filename'] or '')
    return path:find(FILE_MARKER, 1, true) ~= nil
end

local function track_present(track_id)
    if not track_id then return false end
    for _, track in ipairs(track_list()) do
        if track.type == 'sub' and track.id == track_id then return true end
    end
    return false
end

local function remove_generated_tracks()
    for _, track in ipairs(track_list()) do
        if is_generated_track(track) and track.id then
            pcall(mp.commandv, 'sub-remove', tostring(track.id))
        end
    end
    state.generated_track_id = nil
end

local function find_generated_track_id()
    for _, track in ipairs(track_list()) do
        if is_generated_track(track) then return track.id end
    end
    return nil
end

local function local_path_of(track)
    local path = track and track['external-filename']
    if type(path) ~= 'string' or path == '' then return nil end
    if path:match('^%a[%w+.-]*://') then return nil end
    return path
end

local function file_extension(path)
    local extension = tostring(path or ''):match('%.([%w]+)$')
    return extension and extension:lower() or ''
end

local function is_supported_track(track)
    if not track or track.type ~= 'sub' or track.image then return false end
    local path = local_path_of(track)
    if not path then return false end
    return SUPPORTED_EXTENSIONS[file_extension(path)] == true
end

local function selected_sub_track()
    local sid = mp.get_property_native('sid')
    if sid == nil or sid == 'no' or sid == 'auto' then return nil end
    for _, track in ipairs(track_list()) do
        if track.type == 'sub' and tostring(track.id) == tostring(sid) then return track end
    end
    return nil
end

-- 返回当前可翻译的字幕轨；第二个返回值为无法翻译的原因（nil 表示没有字幕轨）。
local function resolve_source_track()
    local selected = selected_sub_track()
    if selected and not is_generated_track(selected) then
        if is_supported_track(selected) then return selected, nil end
        return nil, '当前选中的字幕不是本地外挂字幕（仅支持 srt/ass/ssa/vtt）'
    end
    for _, track in ipairs(track_list()) do
        if track.type == 'sub' and not is_generated_track(track) and is_supported_track(track) then
            return track, nil
        end
    end
    return nil, nil
end

local function format_srt_time(value)
    local millis = math.max(0, math.floor((tonumber(value) or 0) * 1000 + 0.5))
    local hours = math.floor(millis / 3600000)
    millis = millis - hours * 3600000
    local minutes = math.floor(millis / 60000)
    millis = millis - minutes * 60000
    local seconds = math.floor(millis / 1000)
    millis = millis - seconds * 1000
    return string.format('%02d:%02d:%02d,%03d', hours, minutes, seconds, millis)
end

local function parse_timestamp(value)
    local text = trim(value)
    local hours, minutes, seconds, fraction = text:match('^(%d+):(%d+):(%d+)[,%.](%d+)$')
    if hours then
        return tonumber(hours) * 3600 + tonumber(minutes) * 60 + tonumber(seconds)
            + tonumber(fraction) / (10 ^ #fraction)
    end
    local short_minutes, short_seconds, short_fraction = text:match('^(%d+):(%d+)[,%.](%d+)$')
    if short_minutes then
        return tonumber(short_minutes) * 60 + tonumber(short_seconds)
            + tonumber(short_fraction) / (10 ^ #short_fraction)
    end
    return nil
end

local function clean_text(value)
    local text = tostring(value or '')
    text = text:gsub('{.-}', '')              -- ASS 覆盖标签 {\pos(...)}
    text = text:gsub('<[^>]->', '')            -- SRT/VTT 内联标签 <i> <c.foo>
    text = text:gsub('\\N', ' '):gsub('\\n', ' '):gsub('\\h', ' ')
    text = text:gsub('&nbsp;', ' '):gsub('&amp;', '&'):gsub('&lt;', '<')
        :gsub('&gt;', '>'):gsub('&quot;', '"'):gsub('&#39;', "'")
    text = text:gsub('%s+', ' ')
    return trim(text)
end

-- 归一化：小写、去 ASCII 与常见中日文全角标点、去空白。
local function comparable_text(value)
    local text = tostring(value or ''):lower()
    text = text:gsub('%p', ''):gsub('%s+', '')
    for _, punct in ipairs({'，', '。', '！', '？', '、', '：', '；', '“', '”', '‘', '’',
        '（', '）', '【', '】', '《', '》', '…', '—', '・', '「', '」', '『', '』', '～', '〜'}) do
        text = text:gsub(punct, '')
    end
    return text
end

local function add_entry(entries, from, to, text)
    if not from or not to or to <= from then return end
    local content = clean_text(text)
    if content == '' then return end
    local key = comparable_text(content)
    if key == '' then return end
    entries[#entries + 1] = { from = from, to = to, text = content, key = key }
end

-- SRT / VTT：按行扫描时间轴，兼容无空行分隔与 VTT 的 MM:SS.mmm 简写。
local function parse_srt_or_vtt(text)
    local normalized = tostring(text or ''):gsub('\r\n', '\n'):gsub('\r', '\n')
    local lines = {}
    for line in (normalized .. '\n'):gmatch('([^\n]*)\n') do lines[#lines + 1] = line end
    local entries = {}
    local index = 1
    while index <= #lines do
        local line = lines[index]
        if line:find('-->', 1, true) then
            local from_text, to_text = line:match('(%d[%d:.,]*%s*)%-%->%s*(%d[%d:.,]*)')
            local from = from_text and parse_timestamp(from_text)
            local to = to_text and parse_timestamp(to_text)
            if from and to then
                local texts = {}
                index = index + 1
                -- 容忍时间轴后多出的一行空行（部分工具会写出 CRCRLF）。
                if index <= #lines and trim(lines[index]) == '' then index = index + 1 end
                while index <= #lines do
                    local candidate = lines[index]
                    local trimmed = trim(candidate)
                    if trimmed == '' then break end
                    if trimmed:find('-->', 1, true) then break end
                    if trimmed:match('^%d+$') and lines[index + 1]
                        and lines[index + 1]:find('-->', 1, true) then break end
                    texts[#texts + 1] = trimmed
                    index = index + 1
                end
                add_entry(entries, from, to, table.concat(texts, ' '))
            else
                index = index + 1
            end
        else
            index = index + 1
        end
    end
    return entries
end

local function split_limited(line, count)
    local fields = {}
    local start = 1
    for index = 1, count - 1 do
        local comma = line:find(',', start, true)
        if not comma then return nil end
        fields[index] = line:sub(start, comma - 1)
        start = comma + 1
    end
    fields[count] = line:sub(start)
    return fields
end

-- ASS / SSA：按 [Events] 的 Format 行解析 Dialogue，Text 为最后一个字段。
local function parse_ass(text)
    local normalized = tostring(text or ''):gsub('\r\n', '\n'):gsub('\r', '\n')
    local entries = {}
    local in_events = false
    local fields = nil
    for line in normalized:gmatch('[^\n]+') do
        local trimmed = trim(line)
        if trimmed:match('^%[') then
            in_events = trimmed:lower() == '[events]'
            fields = nil
        elseif in_events then
            local format_line = trimmed:match('^[Ff]ormat:%s*(.+)$')
            if format_line then
                fields = {}
                for field in (format_line .. ','):gmatch('([^,]*),') do
                    fields[#fields + 1] = trim(field):lower()
                end
            elseif fields then
                local dialogue = trimmed:match('^[Dd]ialogue:%s*(.+)$')
                if dialogue then
                    local values = split_limited(dialogue, #fields)
                    if values then
                        local row = {}
                        for index, name in ipairs(fields) do row[name] = values[index] end
                        add_entry(entries,
                            parse_timestamp(trim(row.start or '')),
                            parse_timestamp(trim(row['end'] or '')),
                            row.text or '')
                    end
                end
            end
        end
    end
    return entries
end

local function parse_subtitle(path, text)
    local extension = file_extension(path)
    local entries
    if extension == 'ass' or extension == 'ssa' then
        entries = parse_ass(text)
    else
        entries = parse_srt_or_vtt(text)
    end
    table.sort(entries, function(a, b) return a.from < b.from end)
    return entries
end

-- UTF-8 解码一个码点；用于源语言判断（不依赖 Lua 5.3 的 utf8 库）。
local function next_codepoint(text, index)
    local first = text:byte(index)
    if not first then return nil, index end
    if first < 0x80 then return first, index + 1 end
    if first >= 0xF0 then
        local b2, b3, b4 = text:byte(index + 1, index + 3)
        if not (b2 and b3 and b4) then return nil, index + 1 end
        return (first % 0x08) * 0x40000 + (b2 % 0x40) * 0x1000 + (b3 % 0x40) * 0x40 + (b4 % 0x40),
            index + 4
    elseif first >= 0xE0 then
        local b2, b3 = text:byte(index + 1, index + 2)
        if not (b2 and b3) then return nil, index + 1 end
        return (first % 0x10) * 0x1000 + (b2 % 0x40) * 0x40 + (b3 % 0x40), index + 3
    elseif first >= 0xC0 then
        local b2 = text:byte(index + 1)
        if not b2 then return nil, index + 1 end
        return (first % 0x20) * 0x40 + (b2 % 0x40), index + 2
    end
    return nil, index + 1
end

local function mostly_chinese(entries)
    local chinese, latin, other_script = 0, 0, 0
    for _, entry in ipairs(entries) do
        local text = entry.text
        local index = 1
        while index <= #text do
            local code
            code, index = next_codepoint(text, index)
            if code then
                if (code >= 0x4E00 and code <= 0x9FFF)
                    or (code >= 0x3400 and code <= 0x4DBF)
                    or (code >= 0xF900 and code <= 0xFAFF) then
                    chinese = chinese + 1
                elseif (code >= 0x3040 and code <= 0x30FF)
                    or (code >= 0xAC00 and code <= 0xD7A3) then
                    other_script = other_script + 2
                elseif (code >= 65 and code <= 90) or (code >= 97 and code <= 122) then
                    latin = latin + 1
                end
            end
        end
    end
    return chinese >= 8 and chinese >= latin * 2 and other_script == 0
end

local function utf8_encode(code)
    if code < 0x80 then
        return string.char(code)
    elseif code < 0x800 then
        return string.char(0xC0 + math.floor(code / 0x40), 0x80 + code % 0x40)
    elseif code < 0x10000 then
        return string.char(0xE0 + math.floor(code / 0x1000),
            0x80 + math.floor(code / 0x40) % 0x40, 0x80 + code % 0x40)
    end
    return string.char(0xF0 + math.floor(code / 0x40000),
        0x80 + math.floor(code / 0x1000) % 0x40,
        0x80 + math.floor(code / 0x40) % 0x40, 0x80 + code % 0x40)
end

local function decode_utf16(bytes, little_endian)
    local parts = {}
    local index = 1
    local length = #bytes
    while index + 1 <= length do
        local first, second = bytes:byte(index), bytes:byte(index + 1)
        local unit = little_endian and (first + second * 256) or (first * 256 + second)
        index = index + 2
        if unit >= 0xD800 and unit <= 0xDBFF and index + 1 <= length then
            local third, fourth = bytes:byte(index), bytes:byte(index + 1)
            local low = little_endian and (third + fourth * 256) or (third * 256 + fourth)
            if low >= 0xDC00 and low <= 0xDFFF then
                index = index + 2
                unit = 0x10000 + (unit - 0xD800) * 0x400 + (low - 0xDC00)
            end
        end
        parts[#parts + 1] = utf8_encode(unit)
    end
    return table.concat(parts)
end

local function is_valid_utf8(text)
    local index = 1
    local length = #text
    while index <= length do
        local first = text:byte(index)
        if first < 0x80 then
            index = index + 1
        elseif first >= 0xC2 and first <= 0xDF then
            local second = text:byte(index + 1)
            if not second or second < 0x80 or second > 0xBF then return false end
            index = index + 2
        elseif first >= 0xE0 and first <= 0xEF then
            local second, third = text:byte(index + 1, index + 2)
            if not second or not third then return false end
            if first == 0xE0 and second < 0xA0 then return false end
            if second < 0x80 or second > 0xBF or third < 0x80 or third > 0xBF then return false end
            index = index + 3
        elseif first >= 0xF0 and first <= 0xF4 then
            local second, third, fourth = text:byte(index + 1, index + 3)
            if not second or not third or not fourth then return false end
            if first == 0xF0 and second < 0x90 then return false end
            if first == 0xF4 and second > 0x8F then return false end
            if second < 0x80 or second > 0xBF or third < 0x80 or third > 0xBF
                or fourth < 0x80 or fourth > 0xBF then return false end
            index = index + 4
        else
            return false
        end
    end
    return true
end

local function read_raw_file(path)
    local data
    if type(utils.read_file) == 'function' then data = utils.read_file(path) end
    if type(data) ~= 'string' then
        local file = io.open(path, 'rb')
        if file then
            data = file:read('*a')
            file:close()
        end
    end
    return data
end

-- 非 UTF-8（GBK/BIG5/UTF-16 无 BOM 等）交给 Python 统一转成 UTF-8。
local function decode_with_python(path)
    local result = mp.command_native({
        name = 'subprocess',
        args = { PYTHON, READER, path },
        capture_stdout = true,
        capture_stderr = true,
        capture_size = 16 * 1024 * 1024,
        playback_only = false,
    })
    if result and result.status == 0 and type(result.stdout) == 'string' and result.stdout ~= '' then
        return result.stdout
    end
    local detail = trim(result and result.stderr or '')
    return nil, detail ~= '' and detail or '编码转换失败'
end

local function load_subtitle_text(path)
    local data = read_raw_file(path)
    if type(data) ~= 'string' or data == '' then return nil, '无法读取字幕文件' end
    if data:sub(1, 3) == '\239\187\191' then
        data = data:sub(4)
    elseif data:sub(1, 2) == '\255\254' then
        return decode_utf16(data:sub(3), true)
    elseif data:sub(1, 2) == '\254\255' then
        return decode_utf16(data:sub(3), false)
    end
    if is_valid_utf8(data) then return data end
    return decode_with_python(path)
end

local function write_text_file(path, content)
    if type(utils.write_file) == 'function' then
        local ok, err = utils.write_file(path, content)
        if ok == true then return true end
        return false, err
    end
    local file, open_error = io.open(path, 'wb')
    if not file then return false, open_error end
    local ok, write_error = file:write(content)
    file:close()
    return ok and true or false, write_error
end

local function hash_path(path)
    local hash = 5381
    for index = 1, #path do
        hash = (hash * 33 + path:byte(index)) % 4294967296
    end
    return string.format('%08x', hash)
end

local function build_output_path()
    local name = tostring(state.source_path or ''):match('([^/\\]+)$') or 'subtitle'
    name = name:gsub('%.[^.]+$', ''):gsub('[^%w_%-]', '_'):sub(1, 32)
    return CACHE_DIR .. '/' .. FILE_MARKER .. name .. '_'
        .. hash_path(tostring(state.source_path)) .. '_' .. tostring(state.source_track_id) .. '.srt'
end

local apply_track_roles
local cleanup_translation

local function rebuild_and_reload()
    if not state.output_path then return end
    local rows = {}
    local number = 0
    for _, entry in ipairs(state.entries) do
        number = number + 1
        rows[#rows + 1] = tostring(number)
        rows[#rows + 1] = format_srt_time(entry.from) .. ' --> ' .. format_srt_time(entry.to)
        local line = entry.text
        if state.mode ~= 'off' then
            local translated = state.cache[entry.key]
            if translated and translated ~= '' then
                if state.mode == 'translated_only' then
                    line = translated
                else
                    line = line .. '\n' .. translated
                end
            end
        end
        rows[#rows + 1] = line
        rows[#rows + 1] = ''
    end
    local ok, write_error = write_text_file(state.output_path, table.concat(rows, '\r\n'))
    if not ok then
        msg.error('[local_subtitle_translate] write failed: ' .. tostring(write_error))
        return false
    end
    if state.generated_track_id and track_present(state.generated_track_id) then
        -- sub-reload 期间 mpv 会短暂重选轨道，屏蔽这一瞬间的 sid 观察。
        state.sid_guard_until = mp.get_time() + 0.5
        pcall(mp.commandv, 'sub-reload', tostring(state.generated_track_id))
        -- mpv 重新加载字幕文件后可能恢复该轨的"选中"状态，需再次校正主/次轨角色。
        local generation = state.generation
        mp.add_timeout(0.05, function()
            if generation == state.generation and state.mode ~= 'off' then
                apply_track_roles()
            end
        end)
    end
    return true
end

local function set_sid(value)
    state.sid_guard_until = mp.get_time() + 1.0
    pcall(mp.set_property, 'sid', tostring(value))
end

-- 译文轨始终作为主字幕轨显示：双语模式下文件本身已含「原文+译文」两行，
-- 不再依赖 mpv 的 secondary 轨（secondary 轨在 sub-reload 后会被重新选中，
-- 导致主次角色错乱）。
apply_track_roles = function()
    local generated = state.generated_track_id
    if not generated or not track_present(generated) then return end
    pcall(mp.set_property, 'secondary-sid', 'no')
    pcall(mp.set_property_bool, 'secondary-sub-visibility', false)
    set_sid(generated)
    pcall(mp.set_property_bool, 'sub-visibility', true)
end

local function ensure_generated_track(generation)
    local existing = find_generated_track_id()
    if existing then
        state.generated_track_id = existing
        apply_track_roles()
        return
    end
    local ok, err = pcall(mp.commandv, 'sub-add', state.output_path, '', TRACK_TITLE)
    if not ok then
        msg.error('[local_subtitle_translate] sub-add failed: ' .. tostring(err))
        cleanup_translation({ restore_selection = true, osd = '本地字幕翻译轨道注入失败' })
        return
    end
    local function select(attempt)
        if generation ~= state.generation or state.mode == 'off' then return end
        local track_id = find_generated_track_id()
        if not track_id then
            if attempt < 40 then
                mp.add_timeout(0.05, function() select(attempt + 1) end)
            else
                cleanup_translation({ restore_selection = true, osd = '本地字幕翻译轨道注入超时' })
            end
            return
        end
        state.generated_track_id = track_id
        apply_track_roles()
    end
    select(0)
end

local function warn_translate_config(code)
    local now = mp.get_time()
    if now - (state.translate_config_warn_at or 0) < 10 then return end
    state.translate_config_warn_at = now
    if code == 'missing-key' then
        message('AI 翻译未配置 API Key：右键 → 字幕翻译', 4)
    elseif code == 'proxy-missing' then
        message('当前翻译引擎未配置代理：右键 → 字幕翻译', 4)
    elseif code == 'invalid-url' then
        message('AI 翻译接口地址无效：右键 → 字幕翻译', 4)
    end
end

local function do_translate(entry)
    local generation = state.generation
    state.busy = true
    state.last_sent = mp.get_time()
    engine.translate(entry.text, 'local_sub', function(ok, translated, err_code, detail)
        if generation ~= state.generation then return end
        if err_code == 'aborted' then
            state.busy = false
            return
        end
        if ok and translated and translated ~= '' then
            state.cache[entry.key] = trim(translated):gsub('[\r\n]+', ' ')
            state.pending[entry.key] = nil
            state.failed[entry.key] = nil
            state.busy = false
            if state.mode ~= 'off' then rebuild_and_reload() end
            return
        end
        state.failed[entry.key] = mp.get_time()
        state.busy = false
        warn_translate_config(err_code)
        msg.error(string.format('[local_subtitle_translate] translate failed: key=%q err=%s detail=%s',
            entry.key, tostring(err_code), trim(detail or ''):sub(1, 512)))
        state.retry_after = mp.get_time() + TRANSLATE_FAIL_COOLDOWN
    end)
end

-- 翻译泵：单飞行 + 最小间隔 + 失败冷却 + 时间窗口，按离当前播放位置最近优先。
local function pump_translation()
    if state.mode == 'off' or state.busy then return end
    if mp.get_time() < state.retry_after then return end
    if mp.get_time() - state.last_sent < MIN_TRANSLATE_INTERVAL then return end
    local current = now_time()
    local now = mp.get_time()
    local has_pending = false
    local best_entry, best_distance
    for _, entry in ipairs(state.entries) do
        local key = entry.key
        if key and key ~= '' and state.pending[key] and not state.cache[key] then
            has_pending = true
            local in_window = (not current)
                or (entry.to >= current - TRANSLATE_WINDOW_BEHIND
                    and entry.from <= current + TRANSLATE_WINDOW_AHEAD)
            if in_window
                and not (state.failed[key] and now - state.failed[key] < TRANSLATE_FAIL_RETRY_SECONDS) then
                local distance = current and math.abs(entry.from - current) or math.huge
                if not best_entry or distance < best_distance then
                    best_entry, best_distance = entry, distance
                end
            end
        end
    end
    if best_entry then
        do_translate(best_entry)
    elseif not has_pending and timer then
        timer:kill()
    end
end

local function queue_all_pending()
    for _, entry in ipairs(state.entries) do
        local key = entry.key
        if key and key ~= '' and not state.cache[key] then
            state.pending[key] = true
        end
    end
end

cleanup_translation = function(options)
    options = options or {}
    state.generation = state.generation + 1
    engine.abort('local_sub')
    state.mode = 'off'
    state.busy = false
    state.pending = {}
    if timer then timer:kill() end
    remove_generated_tracks()
    if options.restore_selection ~= false then
        if state.previous_sid ~= nil then set_sid(state.previous_sid) end
        if state.previous_secondary_sid ~= nil then
            pcall(mp.set_property, 'secondary-sid', tostring(state.previous_secondary_sid))
        end
        pcall(mp.set_property_bool, 'secondary-sub-visibility', state.previous_secondary_visibility)
        pcall(mp.set_property_bool, 'sub-visibility', state.previous_sub_visibility)
    end
    if state.previous_sub_pos ~= nil then
        pcall(mp.set_property, 'sub-pos', tostring(state.previous_sub_pos))
    end
    if state.previous_secondary_sub_pos ~= nil then
        pcall(mp.set_property, 'secondary-sub-pos', tostring(state.previous_secondary_sub_pos))
    end
    if state.output_path then
        pcall(os.remove, state.output_path)
        state.output_path = nil
    end
    state.entries = {}
    state.source_path = nil
    state.source_track_id = nil
    state.previous_sid = nil
    state.previous_secondary_sid = nil
    state.previous_sub_pos = nil
    state.previous_secondary_sub_pos = nil
    if options.osd then message(options.osd, 2.5) end
end

local function selection_value(value)
    if value == false or value == nil then return 'no' end
    return tostring(value)
end

local function start_translation()
    local track, unsupported_reason = resolve_source_track()
    if not track then
        if unsupported_reason then
            message(unsupported_reason, 4)
            return true
        end
        return false
    end
    local path = local_path_of(track)
    local text, read_error = load_subtitle_text(path)
    if not text then
        message('读取本地字幕失败：' .. tostring(read_error), 4)
        return true
    end
    local entries = parse_subtitle(path, text)
    if #entries == 0 then
        message('未解析到字幕文本（支持 srt/ass/ssa/vtt）', 3)
        return true
    end
    if mostly_chinese(entries) then
        message('本地字幕已是中文，无需翻译', 2.5)
        return true
    end

    state.generation = state.generation + 1
    local generation = state.generation
    state.source_path = path
    state.source_track_id = track.id
    state.entries = entries
    if state.cache_path ~= path then
        state.cache_path = path
        state.cache = {}
    end
    state.pending = {}
    state.failed = {}
    state.busy = false
    state.last_sent = 0
    state.retry_after = 0
    state.previous_sid = selection_value(mp.get_property_native('sid'))
    state.previous_secondary_sid = selection_value(mp.get_property_native('secondary-sid'))
    state.previous_sub_visibility = mp.get_property_bool('sub-visibility', true)
    state.previous_secondary_visibility = mp.get_property_bool('secondary-sub-visibility', false)
    state.previous_sub_pos = mp.get_property_number('sub-pos', 100)
    state.previous_secondary_sub_pos = mp.get_property_number('secondary-sub-pos', 0)
    state.mode = 'bilingual'
    state.output_path = build_output_path()
    pcall(mp.set_property, 'sub-pos', '100')
    pcall(mp.set_property, 'secondary-sub-pos', '100')
    -- 先确保源字幕是主字幕轨，避免 sub-add 在无选中轨道时自动接管主字幕。
    set_sid(track.id)
    pcall(mp.set_property_bool, 'sub-visibility', true)
    if not rebuild_and_reload() then
        cleanup_translation({ restore_selection = true, osd = '无法写入翻译缓存文件' })
        return true
    end
    ensure_generated_track(generation)
    if state.mode == 'off' then return true end
    queue_all_pending()
    if timer then timer:resume() end
    message('本地字幕翻译：双语（原文+译文）', 2.5)
    return true
end

local function translate_toggle()
    if mp.get_property_bool('user-data/whisper_realtime/enabled', false) then
        mp.commandv('script-binding', 'whisper_realtime/translate')
        return
    end
    if state.mode == 'off' then
        if not start_translation() then
            -- 无本地字幕：保留 Whisper 原有的待启动提示行为。
            mp.commandv('script-binding', 'whisper_realtime/translate')
        end
        return
    end
    if state.mode == 'bilingual' then
        state.mode = 'translated_only'
        apply_track_roles()
        rebuild_and_reload()
        message('本地字幕翻译：仅译文', 2.5)
        return
    end
    cleanup_translation({ restore_selection = true, osd = '本地字幕翻译：已关闭' })
end

local function on_translate_config_changed()
    engine.abort('local_sub')
    state.cache = {}
    state.pending = {}
    state.failed = {}
    state.busy = false
    state.last_sent = 0
    state.retry_after = 0
    if state.mode == 'off' then return end
    queue_all_pending()
    rebuild_and_reload()
    if timer then timer:resume() end
end

local function translation_tick()
    if state.mode ~= 'off' then pump_translation() end
end

mp.add_key_binding(nil, 'translate', translate_toggle)
mp.register_script_message('translate-config-changed', on_translate_config_changed)
mp.register_script_message('translate-cache-clear', on_translate_config_changed)
mp.register_script_message('disable', function()
    if state.mode ~= 'off' then cleanup_translation({ restore_selection = true }) end
end)

mp.observe_property('user-data/whisper_realtime/enabled', 'bool', function(_, enabled)
    if enabled and state.mode ~= 'off' then
        cleanup_translation({ restore_selection = false })
    end
end)

-- 用户自行切换字幕轨时关闭翻译，避免译文与原文错位。
mp.observe_property('sid', 'native', function(_, value)
    if state.mode == 'off' then return end
    if mp.get_time() < state.sid_guard_until then return end
    local actual = tostring(value or 'no')
    -- sub-reload / 关闭字幕时的短暂空值不视为用户切换轨道。
    if actual == 'no' or actual == 'false' or actual == 'nil' then return end
    if actual == tostring(state.source_track_id) or actual == tostring(state.generated_track_id) then
        return
    end
    cleanup_translation({ restore_selection = false, osd = '字幕轨已切换，本地字幕翻译已关闭' })
end)

mp.register_event('start-file', function()
    if state.mode ~= 'off' then cleanup_translation({ restore_selection = false }) end
end)

mp.register_event('end-file', function()
    if state.mode ~= 'off' then cleanup_translation({ restore_selection = false }) end
end)

mp.register_event('shutdown', function()
    if state.mode ~= 'off' then cleanup_translation({ restore_selection = false }) end
end)

timer = mp.add_periodic_timer(0.5, translation_tick)
timer:kill()
