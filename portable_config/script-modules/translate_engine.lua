-- 字幕翻译引擎共享模块：微软 Edge / Google / OpenAI 兼容 AI。
-- 只负责配置、代理选择、HTTP 请求与响应解析，不管理字幕队列，也不弹 OSD。
local mp = require 'mp'
local utils = require 'mp.utils'

local M = {}

local CURL = 'curl.exe'
local CONFIG_PATH = mp.command_native({ 'expand-path', '~~/translate_config.json' })

M.DEFAULTS = {
    engine = 'edge',
    google_proxy = '',
    ai_api_url = 'https://api.deepseek.com/v1/chat/completions',
    ai_api_key = '',
    ai_model = 'deepseek-chat',
    ai_use_proxy = false,
}

-- Google 翻译保留原来的双端点顺序：dict-chrome-ex 更稳，gtx 作为回退。
local GOOGLE_ENDPOINTS = {
    {
        url = 'https://translate.googleapis.com/translate_a/t',
        params = { 'anno=3', 'client=dict-chrome-ex', 'sl=auto', 'tl=zh-CN', 'v=1.0' },
    },
    {
        url = 'https://translate.googleapis.com/translate_a/single',
        params = { 'client=gtx', 'sl=auto', 'tl=zh-CN', 'dt=t' },
    },
}

local jobs = {}
local slot_seq = {}

local function trim(value)
    local text = tostring(value or '')
    text = text:gsub('^%s+', '')
    text = text:gsub('%s+$', '')
    return text
end

local function valid_engine(value)
    return value == 'edge' or value == 'google' or value == 'ai'
end

local function write_file(path, content)
    if type(content) ~= 'string' or content == '' then return false, 'empty-content' end
    local tmp = path .. '.tmp'
    local file, err = io.open(tmp, 'wb')
    if not file then return false, err end
    local ok_write, write_err = file:write(content)
    local ok_close, close_err = file:close()
    if not ok_write or not ok_close then
        os.remove(tmp)
        return false, write_err or close_err or 'write-failed'
    end

    if utils.file_info(path) ~= nil then
        local bak = path .. '.bak'
        os.remove(bak)
        local ok_bak, bak_err = os.rename(path, bak)
        if not ok_bak then
            os.remove(tmp)
            return false, bak_err
        end
        local ok_ren, ren_err = os.rename(tmp, path)
        if not ok_ren then
            os.rename(bak, path)
            os.remove(tmp)
            return false, ren_err
        end
        os.remove(bak)
        return true
    end

    local ok_ren, ren_err = os.rename(tmp, path)
    if not ok_ren then
        os.remove(tmp)
        return false, ren_err
    end
    return true
end

function M.load_config()
    local cfg = {}
    for key, value in pairs(M.DEFAULTS) do cfg[key] = value end
    local file = io.open(CONFIG_PATH, 'rb')
    if not file then return cfg end
    local content = file:read('*a') or ''
    file:close()
    local data = utils.parse_json(content)
    if type(data) ~= 'table' then return cfg end
    if type(data.engine) == 'string' and valid_engine(data.engine) then cfg.engine = data.engine end
    if type(data.google_proxy) == 'string' then cfg.google_proxy = data.google_proxy end
    if type(data.ai_api_url) == 'string' and data.ai_api_url ~= '' then cfg.ai_api_url = data.ai_api_url end
    if type(data.ai_api_key) == 'string' then cfg.ai_api_key = data.ai_api_key end
    if type(data.ai_model) == 'string' and data.ai_model ~= '' then cfg.ai_model = data.ai_model end
    if type(data.ai_use_proxy) == 'boolean' then cfg.ai_use_proxy = data.ai_use_proxy end
    return cfg
end

function M.save_config(cfg)
    local data = {
        engine = valid_engine(cfg.engine) and cfg.engine or M.DEFAULTS.engine,
        google_proxy = type(cfg.google_proxy) == 'string' and cfg.google_proxy or '',
        ai_api_url = type(cfg.ai_api_url) == 'string' and cfg.ai_api_url ~= '' and cfg.ai_api_url or M.DEFAULTS.ai_api_url,
        ai_api_key = type(cfg.ai_api_key) == 'string' and cfg.ai_api_key or '',
        ai_model = type(cfg.ai_model) == 'string' and cfg.ai_model ~= '' and cfg.ai_model or M.DEFAULTS.ai_model,
        ai_use_proxy = cfg.ai_use_proxy == true,
    }
    local encoded = utils.format_json(data)
    if type(encoded) ~= 'string' or encoded == '' then
        return false, 'json-encode-failed'
    end
    return write_file(CONFIG_PATH, encoded)
end

function M.configured_proxy()
    local options = mp.get_property_native('options/ytdl-raw-options')
    if type(options) == 'table' then
        if type(options.proxy) == 'string' and options.proxy ~= '' then return options.proxy end
        for _, item in pairs(options) do
            if type(item) == 'string' then
                local proxy = item:match('^%s*proxy=(.+)$')
                if proxy and proxy ~= '' then return proxy end
            end
        end
    end
    if type(options) == 'string' then
        for item in options:gmatch('[^,;]+') do
            local proxy = item:match('^%s*proxy=(.+)$')
            if proxy and proxy ~= '' then return proxy end
        end
    end
    local proxy = mp.get_property('http-proxy')
    if proxy and proxy ~= '' then return proxy end
    local router_proxy = mp.get_property_native('user-data/proxy_router/proxy')
    return type(router_proxy) == 'string' and router_proxy ~= '' and router_proxy or nil
end

function M.effective_google_proxy(cfg)
    if type(cfg.google_proxy) == 'string' and cfg.google_proxy ~= '' then return cfg.google_proxy end
    return M.configured_proxy()
end

function M.mask_key(key)
    key = tostring(key or '')
    if key == '' then return '未配置' end
    if #key <= 8 then return '已配置' end
    return key:sub(1, 4) .. '****' .. key:sub(-4)
end

function M.engine_label(engine)
    if engine == 'edge' then return '微软翻译' end
    if engine == 'google' then return 'Google 翻译' end
    if engine == 'ai' then return 'AI 大模型翻译' end
    return '微软翻译'
end

local function parse_google(data)
    if type(data) ~= 'table' or type(data[1]) ~= 'table' then return '' end
    if type(data[1][1]) == 'table' then
        local parts = {}
        for _, row in ipairs(data[1]) do
            if type(row) == 'table' and type(row[1]) == 'string' and row[1] ~= '' then
                parts[#parts + 1] = row[1]
            end
        end
        return trim(table.concat(parts))
    end
    local translated = data[1][1]
    if type(translated) == 'string' and translated ~= '' then return trim(translated) end
    return ''
end

local function strip_outer_quotes(text)
    local pairs_list = {
        { '"', '"' },
        { "'", "'" },
        { '“', '”' },
        { '‘', '’' },
    }
    for _, pair in ipairs(pairs_list) do
        local open_q, close_q = pair[1], pair[2]
        if #text > #open_q + #close_q
            and text:sub(1, #open_q) == open_q
            and text:sub(-#close_q) == close_q then
            local inner = text:sub(#open_q + 1, #text - #close_q)
            if not inner:find(open_q, 1, true) and not inner:find(close_q, 1, true) then
                return trim(inner)
            end
        end
    end
    return text
end

local function parse_ai(data)
    if type(data) ~= 'table' or type(data.choices) ~= 'table' then return '' end
    local choice = data.choices[1]
    if type(choice) ~= 'table' or type(choice.message) ~= 'table' then return '' end
    local content = choice.message.content
    if type(content) ~= 'string' then return '' end
    content = content:gsub('<[Tt][Hh][Ii][Nn][Kk]>.-</[Tt][Hh][Ii][Nn][Kk]>', '')
    content = content:gsub('[\r\n]+', ' ')
    content = trim(content)
    content = strip_outer_quotes(content)
    return trim(content)
end

local function abort_slot(slot)
    slot_seq[slot] = (slot_seq[slot] or 0) + 1
    local job = jobs[slot]
    jobs[slot] = nil
    if job then pcall(mp.abort_async_command, job) end
end

local function run_curl(slot, args, callback)
    abort_slot(slot)
    local seq = slot_seq[slot]
    local job_id
    job_id = mp.command_native_async({
        name = 'subprocess',
        args = args,
        capture_stdout = true,
        capture_stderr = true,
        capture_size = 256 * 1024,
        playback_only = false,
    }, function(success, result, error_message)
        if slot_seq[slot] == seq and jobs[slot] == job_id then jobs[slot] = nil end
        local stdout = result and result.stdout or ''
        local stderr = result and result.stderr or ''
        local err_string = result and result.error_string or ''
        if slot_seq[slot] ~= seq or (result and result.killed_by_us) or err_string == 'killed' then
            callback(false, nil, 'aborted', stderr)
            return
        end
        if success and result and result.status == 0 then
            callback(true, stdout, nil, stderr)
            return
        end
        local detail = ''
        if type(error_message) == 'string' and error_message ~= '' then
            detail = error_message
        elseif stderr ~= '' then
            detail = stderr
        elseif err_string ~= '' then
            detail = err_string
        end
        if detail:lower():find('kill', 1, true) then
            callback(false, nil, 'aborted', stderr)
            return
        end
        callback(false, nil, 'http', detail ~= '' and detail or ('curl status ' .. tostring(result and result.status)))
    end)
    jobs[slot] = job_id
end

local function translate_google(text, cfg, slot, callback)
    local proxy = M.effective_google_proxy(cfg)
    if not proxy then
        callback(false, nil, 'proxy-missing')
        return
    end

    local function attempt(index)
        local endpoint = GOOGLE_ENDPOINTS[index]
        local args = {
            CURL, '--silent', '--show-error', '--fail',
            '--connect-timeout', '5', '--max-time', '15', '-G',
        }
        for _, param in ipairs(endpoint.params) do
            args[#args + 1] = '--data-urlencode'
            args[#args + 1] = param
        end
        args[#args + 1] = '--data-urlencode'
        args[#args + 1] = 'q=' .. text
        args[#args + 1] = '--proxy'
        args[#args + 1] = proxy
        args[#args + 1] = endpoint.url
        run_curl(slot, args, function(ok, stdout, err, stderr)
            if not ok then
                if err == 'aborted' then
                    callback(false, nil, 'aborted', stderr)
                elseif index < #GOOGLE_ENDPOINTS then
                    attempt(index + 1)
                else
                    callback(false, nil, err, stderr)
                end
                return
            end
            local translated = parse_google(utils.parse_json(stdout))
            if translated ~= '' then
                callback(true, translated)
            elseif index < #GOOGLE_ENDPOINTS then
                attempt(index + 1)
            else
                callback(false, nil, 'invalid-json')
            end
        end)
    end

    attempt(1)
end

local function translate_edge(text, slot, callback)
    local body = utils.format_json({ text })
    if type(body) ~= 'string' or body == '' then
        callback(false, nil, 'invalid-json')
        return
    end
    local args = {
        CURL, '--noproxy', '*', '--silent', '--show-error', '--fail',
        '--connect-timeout', '5', '--max-time', '15',
        '-X', 'POST',
        '-H', 'Content-Type: application/json',
        '--data-binary', body,
        'https://edge.microsoft.com/translate/translatetext?from=&to=zh-Hans&isEnterpriseClient=false',
    }
    run_curl(slot, args, function(ok, stdout, err, stderr)
        if not ok then
            callback(false, nil, err, stderr)
            return
        end
        local data = utils.parse_json(stdout)
        local translated = type(data) == 'table'
            and type(data[1]) == 'table'
            and type(data[1].translations) == 'table'
            and type(data[1].translations[1]) == 'table'
            and data[1].translations[1].text
            or nil
        if type(translated) == 'string' then
            translated = trim(translated)
        end
        if type(translated) == 'string' and translated ~= '' then
            callback(true, translated)
        else
            callback(false, nil, 'invalid-json')
        end
    end)
end

local function is_local_url(url)
    local host = tostring(url or ''):lower():match('^https?://([^/?#]+)')
    if not host then return false end
    return host == '127.0.0.1' or host:match('^127%.0%.0%.1:%d+$') ~= nil
        or host == 'localhost' or host:match('^localhost:%d+$') ~= nil
        or host == '[::1]' or host:match('^%[::1%]:%d+$') ~= nil
end

local function translate_ai(text, cfg, slot, callback)
    local url = tostring(cfg.ai_api_url or '')
    if not url:lower():match('^https?://') then
        callback(false, nil, 'invalid-url')
        return
    end
    local key = tostring(cfg.ai_api_key or '')
    if key == '' and not is_local_url(url) then
        callback(false, nil, 'missing-key')
        return
    end

    local body = utils.format_json({
        model = cfg.ai_model,
        temperature = 0.2,
        messages = {
            {
                role = 'system',
                content = '你是影视字幕翻译助手。原文来自实时语音识别，可能有同音字或断句错误。请把当前台词翻译成自然、简洁的简体中文。只输出译文，不要解释、不要引号、不要加前后缀。',
            },
            {
                role = 'user',
                content = '当前台词：' .. text,
            },
        },
    })
    if type(body) ~= 'string' or body == '' then
        callback(false, nil, 'invalid-json')
        return
    end

    local args = {
        CURL, '--silent', '--show-error', '--fail',
        '--connect-timeout', '5', '--max-time', '25',
        '-X', 'POST',
        '-H', 'Content-Type: application/json',
    }
    if key ~= '' then
        args[#args + 1] = '-H'
        args[#args + 1] = 'Authorization: Bearer ' .. key
    end
    if cfg.ai_use_proxy then
        local proxy = M.configured_proxy()
        if not proxy then
            callback(false, nil, 'proxy-missing')
            return
        end
        args[#args + 1] = '--proxy'
        args[#args + 1] = proxy
    else
        args[#args + 1] = '--noproxy'
        args[#args + 1] = '*'
    end
    args[#args + 1] = '--data-binary'
    args[#args + 1] = body
    args[#args + 1] = url

    run_curl(slot, args, function(ok, stdout, err, stderr)
        if not ok then
            callback(false, nil, err, stderr)
            return
        end
        local translated = parse_ai(utils.parse_json(stdout))
        if translated ~= '' then
            callback(true, translated)
        else
            callback(false, nil, 'invalid-json')
        end
    end)
end

function M.translate(text, slot, callback)
    slot = slot or 'default'
    callback = callback or function() end
    text = trim(text)
    if text == '' then
        callback(false, nil, 'empty')
        return
    end
    local cfg = M.load_config()
    if cfg.engine == 'google' then
        translate_google(text, cfg, slot, callback)
    elseif cfg.engine == 'ai' then
        translate_ai(text, cfg, slot, callback)
    else
        translate_edge(text, slot, callback)
    end
end

function M.abort(slot)
    if slot then
        abort_slot(slot)
    else
        for key in pairs(jobs) do abort_slot(key) end
    end
end

function M.test(text, callback)
    M.translate(text or 'Hello, this is a subtitle translation test.', 'menu_test', callback)
end

return M
