-- 字幕翻译设置：右键菜单、原生输入框、配置持久化。
-- 菜单风格复用 uosc 动态菜单；输入框复用 uosc 常驻 WinForms 宿主。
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

local MENU_TYPE = 'translate-settings'
local TEST_TEXT = 'Hello, this is a subtitle translation test.'
local dialog_token = 0
local pending_field = nil
local pending_token = nil

local function trim(value)
    local text = tostring(value or '')
    text = text:gsub('^%s+', '')
    text = text:gsub('%s+$', '')
    return text
end

local function truncate(value, max_chars)
    local text = tostring(value or '')
    if not max_chars or max_chars <= 0 then return '' end
    local count = 0
    local i = 1
    local len = #text
    while i <= len do
        local b = text:byte(i)
        local char_len = 1
        if b >= 0xF0 then
            char_len = 4
        elseif b >= 0xE0 then
            char_len = 3
        elseif b >= 0xC0 then
            char_len = 2
        end
        count = count + 1
        if count >= max_chars then
            if i + char_len - 1 >= len then return text end
            return text:sub(1, i - 1) .. '…'
        end
        i = i + char_len
    end
    return text
end

local function error_text(code, detail)
    if code == 'missing-key' then return 'AI API Key 未配置' end
    if code == 'proxy-missing' then return '未配置代理' end
    if code == 'invalid-url' then return 'AI 接口地址无效' end
    if code == 'http' then
        local info = tostring(detail or '')
        local lower = info:lower()
        local status = info:match('error:%s*(%d%d%d)') or info:match('HTTP/[%d%.]+%s+(%d%d%d)')
        if status == '401' then return '鉴权失败 (HTTP 401，请检查 API Key)' end
        if status == '403' then return '拒绝访问 (HTTP 403，请检查权限或地区限制)' end
        if status == '404' then return '接口或模型不存在 (HTTP 404，请检查地址与模型名)' end
        if status == '429' then return '请求过多或额度不足 (HTTP 429)' end
        if status and status:match('^5%d%d$') then return '服务端错误 (HTTP ' .. status .. ')' end
        if status then return '接口请求失败 (HTTP ' .. status .. ')' end
        if lower:find('connect', 1, true) then return '无法连接服务器或代理' end
        if lower:find('timed out', 1, true) or lower:find('timeout', 1, true) then return '连接或响应超时' end
        if lower:find('resolve', 1, true) then return '域名解析失败' end
        return '接口请求失败'
    end
    if code == 'empty' or code == 'invalid-json' then return '接口返回无法解析' end
    if code == 'aborted' then return '请求已取消' end
    return tostring(code or '未知错误')
end

local function notify_config_changed()
    mp.commandv('script-message-to', 'whisper_realtime', 'translate-config-changed')
    mp.commandv('script-message-to', 'bilibili_ai_subtitle', 'translate-config-changed')
    mp.commandv('script-message-to', 'local_subtitle_translate', 'translate-config-changed')
end

local function notify_clear_cache()
    mp.commandv('script-message-to', 'whisper_realtime', 'translate-cache-clear')
    mp.commandv('script-message-to', 'bilibili_ai_subtitle', 'translate-cache-clear')
    mp.commandv('script-message-to', 'local_subtitle_translate', 'translate-cache-clear')
end

local function save_patch(patch)
    local cfg = engine.load_config()
    for key, value in pairs(patch) do cfg[key] = value end
    local ok, err = engine.save_config(cfg)
    if not ok then
        mp.osd_message('翻译配置保存失败：' .. tostring(err), 4)
        return nil
    end
    return cfg
end

local function menu_data()
    local cfg = engine.load_config()
    local google_proxy = engine.effective_google_proxy(cfg)
    local ai_proxy = engine.configured_proxy()
    local items = {
        {
            title = '当前引擎：' .. engine.engine_label(cfg.engine) .. ' · W 切换翻译模式',
            selectable = false,
            muted = true,
            align = 'center',
            separator = true,
        },
        {
            title = '微软翻译（免费 · 直连）',
            icon = cfg.engine == 'edge' and 'radio_button_checked' or 'radio_button_unchecked',
            hint = '默认 · 免代理',
            value = 'engine-edge',
            active = cfg.engine == 'edge',
            selectable = true,
            keep_open = true,
            tooltip = '微软 Edge 翻译接口，大陆网络直连，无需账号；非官方 SLA，失败时可切换 Google 或 AI',
        },
        {
            title = 'Google 翻译（需代理）',
            icon = cfg.engine == 'google' and 'radio_button_checked' or 'radio_button_unchecked',
            hint = (google_proxy and google_proxy ~= '') and google_proxy or '未配置代理',
            value = 'engine-google',
            active = cfg.engine == 'google',
            selectable = true,
            keep_open = true,
            tooltip = '使用 Google 公开翻译接口，大陆网络需要本地代理；代理地址可在下面单独配置',
        },
        {
            title = 'AI 大模型翻译（OpenAI 兼容）',
            icon = cfg.engine == 'ai' and 'radio_button_checked' or 'radio_button_unchecked',
            hint = cfg.ai_model .. ' · ' .. (cfg.ai_api_key ~= '' and 'Key 已配置' or 'Key 未配置'),
            value = 'engine-ai',
            active = cfg.engine == 'ai',
            selectable = true,
            keep_open = true,
            tooltip = '支持 DeepSeek、硅基流动、Kimi、OpenAI、本地 Ollama；逐句翻译，不带跨句上下文',
        },
        {
            title = '配置 Google 代理地址',
            hint = cfg.google_proxy ~= '' and cfg.google_proxy or '留空使用 proxy_router-proxy',
            value = 'google-proxy',
            selectable = true,
            keep_open = true,
            separator = true,
            tooltip = '例 http://127.0.0.1:10809 或 socks5://127.0.0.1:10808；留空则回退到 proxy_router-proxy',
        },
        {
            title = '配置 AI 接口地址',
            hint = truncate(cfg.ai_api_url, 46),
            value = 'ai-url',
            selectable = true,
            keep_open = true,
            tooltip = '例 https://api.deepseek.com/v1/chat/completions 或 http://127.0.0.1:11434/v1/chat/completions',
        },
        {
            title = '配置 AI API Key',
            hint = engine.mask_key(cfg.ai_api_key),
            value = 'ai-key',
            selectable = true,
            keep_open = true,
            tooltip = '仅保存在本机 translate_config.json，已排除 Git 和发布包；输入框内容会掩码',
        },
        {
            title = '配置 AI 模型名称',
            hint = cfg.ai_model,
            value = 'ai-model',
            selectable = true,
            keep_open = true,
            tooltip = '例 deepseek-chat、qwen2.5:7b',
        },
        {
            title = 'AI 翻译使用代理',
            icon = cfg.ai_use_proxy and 'toggle_on' or 'toggle_off',
            hint = cfg.ai_use_proxy and ('已开启 · ' .. (ai_proxy or '未配置代理')) or '已关闭',
            value = 'ai-proxy',
            active = cfg.ai_use_proxy,
            selectable = true,
            keep_open = true,
            tooltip = 'DeepSeek/本地 Ollama 建议关闭；OpenAI 等境外接口建议开启（使用 proxy_router-proxy）',
        },
        {
            title = '清除 AI API Key',
            hint = cfg.ai_api_key ~= '' and '立即删除' or '未配置',
            value = 'clear-ai-key',
            selectable = cfg.ai_api_key ~= '',
            muted = cfg.ai_api_key == '',
            keep_open = true,
            tooltip = '从本机配置中删除已保存的 Key，不影响其他配置',
        },
        {
            title = '测试当前引擎',
            hint = '发一句英文',
            value = 'test',
            selectable = true,
            keep_open = true,
            tooltip = '用 Hello, this is a subtitle translation test. 测试当前引擎并显示 OSD',
        },
        {
            title = '清除翻译缓存',
            hint = '切换引擎后自动执行',
            value = 'clear-cache',
            selectable = true,
            keep_open = true,
            separator = true,
            tooltip = '清空本次会话译文缓存，重新翻译当前字幕',
        },
        {
            title = '翻译会把当前字幕文本发送到所选引擎',
            selectable = false,
            muted = true,
            align = 'center',
        },
        {
            title = '配置保存在 portable_config\\translate_config.json',
            selectable = false,
            muted = true,
            align = 'center',
            tooltip = '该文件已被 .gitignore 与打包脚本排除',
        },
    }
    return {
        type = MENU_TYPE,
        title = '字幕翻译设置',
        search_style = 'disabled',
        keep_open = true,
        callback = { 'translate_menu', 'menu-event' },
        items = items,
    }
end

local function open_menu()
    mp.commandv('script-message-to', 'uosc', 'open-menu', utils.format_json(menu_data()))
end

local function refresh_menu()
    mp.commandv('script-message-to', 'uosc', 'update-menu', utils.format_json(menu_data()))
end

local function prompt_field(field)
    local cfg = engine.load_config()
    local title, subtitle, initial, hint, password
    if field == 'ai-key' then
        title = '配置 AI API Key'
        subtitle = '当前：' .. engine.mask_key(cfg.ai_api_key)
        initial = ''
        hint = '留空保持不变，Enter 保存，Esc 取消'
        password = true
    elseif field == 'ai-url' then
        title = '配置 AI 接口地址'
        subtitle = 'OpenAI 兼容 Chat Completions 地址'
        initial = cfg.ai_api_url
        hint = '必须 http:// 或 https:// 开头'
    elseif field == 'ai-model' then
        title = '配置 AI 模型名称'
        subtitle = '当前：' .. tostring(cfg.ai_model)
        initial = cfg.ai_model
        hint = '例 deepseek-chat、qwen2.5:7b'
    elseif field == 'google-proxy' then
        title = '配置 Google 代理地址'
        subtitle = '当前有效代理：' .. (engine.effective_google_proxy(cfg) or '未配置')
        initial = cfg.google_proxy
        hint = '留空用默认代理 · Enter 保存 · Esc 取消'
    else
        return
    end

    if not mp.get_property_bool('user-data/uosc/native-dialog-available', false) then
        mp.osd_message('原生输入框不可用，请检查 uosc 原生对话框', 4)
        return
    end

    pending_field = field
    dialog_token = dialog_token + 1
    pending_token = dialog_token
    mp.commandv('script-message-to', 'uosc', 'close-menu', MENU_TYPE)

    mp.commandv('script-message-to', 'uosc', 'open-native-dialog', utils.format_json({
        command = 'text_input',
        reply_script = 'translate_menu',
        reply_message = 'native-config-reply',
        token = dialog_token,
        opts = {
            title = title,
            subtitle = subtitle,
            initial = initial,
            hint = hint,
            password = password == true,
            window_id = tostring(mp.get_property_native('window-id') or 0),
        },
    }))
end

local function handle_native_reply(json)
    local data = utils.parse_json(json or '')
    if type(data) ~= 'table' or data.token ~= pending_token then return end
    local field = pending_field
    pending_field = nil
    pending_token = nil
    if data.ok == false then
        mp.osd_message('原生输入框打开失败：' .. tostring(data.error or '未知错误'), 4)
        return
    end
    if not data.accepted then
        mp.add_timeout(0.1, open_menu)
        return
    end

    local text = trim(data.text)
    if field == 'ai-key' then
        if text ~= '' then
            local updated = save_patch({ ai_api_key = text })
            if updated then
                mp.osd_message('AI API Key 已保存（' .. engine.mask_key(text) .. '）', 3)
                if updated.engine == 'ai' then notify_config_changed() end
            end
        else
            mp.osd_message('AI API Key 未修改', 2)
        end
    elseif field == 'ai-url' then
        if not text:lower():match('^https?://') then
            mp.osd_message('AI 接口地址必须以 http:// 或 https:// 开头', 4)
        else
            local updated = save_patch({ ai_api_url = text })
            if updated then
                mp.osd_message('AI 接口地址已更新', 2.5)
                if updated.engine == 'ai' then notify_config_changed() end
            end
        end
    elseif field == 'ai-model' then
        if text == '' then
            mp.osd_message('AI 模型名称不能为空', 3)
        else
            local updated = save_patch({ ai_model = text })
            if updated then
                mp.osd_message('AI 模型已更新为：' .. text, 2.5)
                if updated.engine == 'ai' then notify_config_changed() end
            end
        end
    elseif field == 'google-proxy' then
        if text ~= '' and not text:lower():match('^(https?|socks4a?|socks5h?)://') then
            mp.osd_message('代理地址必须以 http(s):// 或 socks5(h):// 开头', 4)
        else
            local updated = save_patch({ google_proxy = text })
            if updated then
                mp.osd_message(text ~= '' and ('Google 代理已更新为：' .. text) or 'Google 代理已恢复为 proxy_router-proxy', 3)
                if updated.engine == 'google' then notify_config_changed() end
            end
        end
    end
    mp.add_timeout(0.1, open_menu)
end

local function handle_menu_event(json)
    local event = utils.parse_json(json or '')
    if type(event) ~= 'table' or event.type ~= 'activate' then return end
    local value = event.value
    local cfg = engine.load_config()

    if value == 'engine-edge' or value == 'engine-google' or value == 'engine-ai' then
        local selected = value:match('^engine%-(.+)$')
        if save_patch({ engine = selected }) then
            mp.osd_message('字幕翻译引擎：' .. engine.engine_label(selected), 2.5)
            notify_config_changed()
            refresh_menu()
        end
        return
    end

    if value == 'ai-proxy' then
        local enabled = not cfg.ai_use_proxy
        local updated = save_patch({ ai_use_proxy = enabled })
        if updated then
            mp.osd_message(enabled and 'AI 翻译代理：已开启' or 'AI 翻译代理：已关闭', 2.5)
            if updated.engine == 'ai' then notify_config_changed() end
            refresh_menu()
        end
        return
    end

    if value == 'clear-ai-key' then
        local updated = save_patch({ ai_api_key = '' })
        if updated then
            mp.osd_message('已清除 AI API Key', 2.5)
            if updated.engine == 'ai' then notify_config_changed() end
            refresh_menu()
        end
        return
    end

    if value == 'google-proxy' or value == 'ai-url' or value == 'ai-key' or value == 'ai-model' then
        prompt_field(value)
        return
    end

    if value == 'test' then
        local label = engine.engine_label(cfg.engine)
        mp.osd_message('正在测试' .. label .. '…', 2)
        engine.test(TEST_TEXT, function(ok, translated, err, detail)
            if err == 'aborted' then return end
            if ok then
                mp.osd_message(label .. '测试：' .. truncate(translated, 40), 5)
            else
                msg.error(string.format('[translate_menu] test failed: engine=%s err=%s detail=%s',
                    tostring(cfg.engine), tostring(err), trim(detail or ''):sub(1, 512)))
                mp.osd_message(label .. '测试失败：' .. error_text(err, detail), 5)
            end
        end)
        return
    end

    if value == 'clear-cache' then
        notify_clear_cache()
        mp.osd_message('翻译缓存已清除，当前字幕将重新翻译', 2.5)
        return
    end
end

mp.register_script_message('open-translate-menu', open_menu)
mp.register_script_message('menu-event', handle_menu_event)
mp.register_script_message('native-config-reply', handle_native_reply)
mp.register_event('shutdown', function() engine.abort('menu_test') end)
mp.add_key_binding(nil, 'open-translate-menu', open_menu)
