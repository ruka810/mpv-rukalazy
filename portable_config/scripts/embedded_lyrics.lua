local mp = require 'mp'
local utils = require 'mp.utils'

local pid = mp.get_property_number('pid') or os.time()
local lyric_file = string.format('~~/_cache/embedded-lyrics-%s.srt', tostring(pid))
local last_lyrics = nil
local schedule_id = 0
local written_path = nil

local function trim(value)
    return (tostring(value):gsub('^%s+', ''):gsub('%s+$', ''))
end

local function normalize_key(key)
    return tostring(key):lower():gsub('[^%w]', '')
end

local function find_lyrics()
    local metadata = mp.get_property_native('metadata')
    if type(metadata) ~= 'table' then return nil end

    local synced, plain
    for key, value in pairs(metadata) do
        local actual_key, actual_value = key, value
        if type(value) == 'table' then
            actual_key = value.key or value.name or key
            actual_value = value.value or value.text or value.data
        end

        if type(actual_value) == 'string' and trim(actual_value) ~= '' then
            local normalized = normalize_key(actual_key)
            if normalized == 'lrc' or normalized == 'lyr' or normalized == 'syncedlyrics' or normalized == 'timedlyrics' then
                synced = actual_value
            elseif normalized == 'lyrics' or normalized == 'unsyncedlyrics' or normalized == 'unsyncedtext' then
                plain = actual_value
            elseif normalized:find('lyrics', 1, true) then
                plain = plain or actual_value
            end
        end
    end
    return synced or plain
end

local function srt_time(seconds)
    seconds = math.max(0, seconds)
    local millis = math.floor(seconds * 1000 + 0.5)
    local hours = math.floor(millis / 3600000)
    millis = millis % 3600000
    local minutes = math.floor(millis / 60000)
    millis = millis % 60000
    local secs = math.floor(millis / 1000)
    millis = millis % 1000
    return string.format('%02d:%02d:%02d,%03d', hours, minutes, secs, millis)
end

local function make_srt(lyrics)
    local entries = {}
    for line in lyrics:gmatch('[^\r\n]+') do
        local times = {}
        for minute, second in line:gmatch('%[(%d+):(%d%d%.?%d*)%]') do
            times[#times + 1] = tonumber(minute) * 60 + tonumber(second)
        end
        if #times > 0 then
            -- 仅剥离 [mm:ss(.xx)] 时间戳标签，保留 [Chorus]/[Verse] 与不成对方括号文本。
            local text = trim((line:gsub('%[%d+:%d%d%.?%d*%]', '')))
            if text ~= '' then
                for _, timestamp in ipairs(times) do
                    entries[#entries + 1] = {time = timestamp, text = text, order = #entries + 1}
                end
            end
        end
    end

    if #entries == 0 then
        local duration = mp.get_property_number('duration', 0)
        if duration <= 0 then duration = 86400 end
        -- 纯文本歌词中的空行会被 SRT 解析器视作字幕块分隔符而截断，替换为不换行空格保留段落间距。
        local safe_plain = lyrics:gsub('\r\n', '\n'):gsub('\r', '\n')
        safe_plain = safe_plain:gsub('\n[ \t]*\n', '\n\194\160\n'):gsub('\n[ \t]*\n', '\n\194\160\n')
        return '1\n' .. srt_time(0) .. ' --> ' .. srt_time(duration) .. '\n' .. trim(safe_plain) .. '\n\n'
    end

    table.sort(entries, function(a, b)
        if math.abs(a.time - b.time) < 0.0005 then return a.order < b.order end
        return a.time < b.time
    end)

    -- 合并同一时间戳的多行（双语/翻译 LRC），避免前一行只闪现 0.1 秒就被覆盖。
    local merged = {}
    for _, entry in ipairs(entries) do
        local prev = merged[#merged]
        if prev and math.abs(entry.time - prev.time) < 0.005 then
            prev.text = prev.text .. '\n' .. entry.text
        else
            merged[#merged + 1] = {time = entry.time, text = entry.text}
        end
    end

    local duration = mp.get_property_number('duration', 0)
    local result = {}
    for index, entry in ipairs(merged) do
        local next_entry = merged[index + 1]
        local finish = next_entry and (next_entry.time - 0.01) or duration
        if not finish or finish <= entry.time then finish = entry.time + 3.0 end
        result[#result + 1] = tostring(index)
        result[#result + 1] = srt_time(entry.time) .. ' --> ' .. srt_time(finish)
        result[#result + 1] = entry.text
        result[#result + 1] = ''
    end
    return table.concat(result, '\n')
end

local function remove_existing_embedded_lyrics_tracks()
    for _, track in ipairs(mp.get_property_native('track-list') or {}) do
        if track.type == 'sub' and track.title == 'Embedded lyrics' and track.id then
            pcall(mp.commandv, 'sub-remove', tostring(track.id))
        end
    end
end

local function load_lyrics()
    local lyrics = find_lyrics()
    if not lyrics or lyrics == last_lyrics then return end
    last_lyrics = lyrics

    local path = mp.command_native({'expand-path', lyric_file})
    local file, error_message = io.open(path, 'w')
    if not file then
        mp.msg.warn('无法写入内嵌歌词字幕: ' .. tostring(error_message))
        return
    end
    file:write(make_srt(lyrics))
    file:close()
    written_path = path
    remove_existing_embedded_lyrics_tracks()
    mp.commandv('sub-add', path, 'select', 'Embedded lyrics')
end

local function schedule_load()
    schedule_id = schedule_id + 1
    local current_id = schedule_id
    mp.add_timeout(0.2, function()
        if current_id == schedule_id then load_lyrics() end
    end)
end

mp.register_event('file-loaded', function()
    last_lyrics = nil
    schedule_load()
end)
mp.observe_property('metadata', 'native', schedule_load)
mp.register_event('shutdown', function()
    if written_path then
        os.remove(written_path)
        written_path = nil
    end
end)
