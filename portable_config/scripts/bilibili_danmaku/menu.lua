local mp = require 'mp'
local utils = require 'mp.utils'

local M = {}

function M.init(ctx)
    local function step_number(current, delta, lo, hi)
        return math.max(lo, math.min(hi, current + delta))
    end

    local function param_menu_item(value, icon, title, tooltip)
        return {
            title = title,
            icon = icon,
            value = value,
            active = false,
            selectable = true,
            keep_open = true,
            tooltip = tooltip,
            actions_place = 'inside',
            actions_always_visible = true,
            actions_text = true,
            actions = {
                { name = 'dec', label = '−', tooltip = '减少' },
                { name = 'inc', label = '+', tooltip = '增加' },
            },
        }
    end

    local function menu_data()
        local kind = not mp.get_property_bool('idle-active', false) and ctx.current_source_kind() or nil
        local is_video, is_live = kind == 'video', kind == 'live'
        local items = {}
        if is_live then
            local state = ctx.live_state
            local status
            if not state then
                status = '直播状态：未开启'
            elseif state.ready then
                status = string.format(
                    '直播已连接 · 弹幕 %d/%d · 醒目 %d/%d',
                    state.received_normal or 0, state.rendered_normal or 0,
                    state.received_superchat or 0, state.rendered_superchat or 0
                )
            else
                status = '直播弹幕：正在连接…'
                if state.last_error and state.last_error ~= '' then status = status .. ' · ' .. state.last_error end
            end
            table.insert(items, {title = status, selectable = false, muted = true, align = 'center', separator = true})
        elseif is_video then
            local status
            if ctx.active and ctx.active.events then
                status = string.format('视频弹幕：已加载 %d 条', #ctx.active.events)
            elseif ctx.loading then
                status = '视频弹幕：正在加载…'
            else
                status = '视频弹幕：未开启'
            end
            table.insert(items, {title = status, selectable = false, muted = true, align = 'center', separator = true})
        end
        table.insert(items, {
            title = '普通弹幕',
            icon = ctx.enabled.normal and 'toggle_on' or 'toggle_off',
            hint = ctx.enabled.normal and '已开启' or '已关闭',
            value = 'normal',
            active = ctx.enabled.normal,
            selectable = is_video or is_live,
            keep_open = true,
            tooltip = is_video and '开关 B 站点播弹幕（快捷键 d）' or (is_live and '开关 B 站直播滚动弹幕（快捷键 d）' or '当前不是 Bilibili 视频或直播'),
        })
        if is_live then
            table.insert(items, {
                title = '醒目留言',
                icon = ctx.enabled.superchat and 'toggle_on' or 'toggle_off',
                hint = ctx.enabled.superchat and '已开启' or '已关闭',
                value = 'superchat',
                active = ctx.enabled.superchat,
                selectable = true,
                keep_open = true,
                tooltip = '开关直播左侧醒目留言（Super Chat）卡片',
            })
        end
        if is_video or is_live then
            table.insert(items, {
                title = is_live and '发送直播弹幕' or '发送视频弹幕',
                icon = 'send',
                hint = '快捷键 b',
                value = 'send',
                selectable = true,
                separator = true,
                tooltip = '打开悬浮弹幕输入条（支持颜色与位置选择）',
            })
        end

        table.insert(items, {title = '显示参数', selectable = false, muted = true, align = 'center'})
        table.insert(items, param_menu_item('opacity', 'opacity', '不透明度 · ' .. ctx.render_opacity .. '%', '每次增减 5%，点击行可步进'))
        table.insert(items, param_menu_item('font', 'format_size', '弹幕字号 · ' .. math.floor(ctx.font_scale * 100 + 0.5) .. '%', '每次增减 10%，快捷键 Shift+↑/↓'))
        table.insert(items, param_menu_item('area', 'aspect_ratio', '显示区域 · ' .. ctx.render_area .. '%', '在 10% / 25% / 50% / 75% / 100% 间切换'))
        table.insert(items, {
            title = '恢复默认参数',
            icon = 'restart_alt',
            hint = '100%',
            value = 'reset-params',
            selectable = true,
            keep_open = true,
            tooltip = '将不透明度、字号与显示区域全部重置为 100%',
        })

        return {
            type = 'bilibili-danmaku',
            title = 'Bilibili 弹幕设置',
            search_style = 'disabled',
            keep_open = true,
            callback = {'bilibili_danmaku', 'menu-event'},
            items = items,
        }
    end

    function ctx.update_open_menu()
        mp.commandv('script-message-to', 'uosc', 'update-menu', utils.format_json(menu_data()))
    end

    function ctx.open_menu()
        mp.commandv('script-message-to', 'uosc', 'open-menu', utils.format_json(menu_data()))
    end

    local function adjust_area(delta)
        local index
        for i, step in ipairs(ctx.AREA_STEPS) do
            if step == ctx.render_area then index = i; break end
        end
        if not index then
            local best, best_delta = 1, math.huge
            for i, step in ipairs(ctx.AREA_STEPS) do
                local d = math.abs(step - ctx.render_area)
                if d < best_delta then best, best_delta = i, d end
            end
            index = best
        end
        index = index + (delta > 0 and 1 or -1)
        if index < 1 then index = #ctx.AREA_STEPS end
        if index > #ctx.AREA_STEPS then index = 1 end
        ctx.render_area = ctx.AREA_STEPS[index]
        mp.osd_message(string.format('弹幕显示区域：%d%%', ctx.render_area), 1.2)
    end

    function ctx.menu_event(json)
        local event = utils.parse_json(json or '')
        if type(event) ~= 'table' or event.type ~= 'activate' then return end
        if event.action == 'inc' or event.action == 'dec'
            or event.value == 'opacity' or event.value == 'area' or event.value == 'font' then
            local delta = (event.action == 'dec') and -1 or 1
            if event.value == 'opacity' then
                ctx.render_opacity = step_number(ctx.render_opacity, delta * ctx.opacity_step, ctx.opacity_min, ctx.opacity_max)
                mp.osd_message(string.format('弹幕不透明度：%d%%', ctx.render_opacity), 1.2)
            elseif event.value == 'area' then
                adjust_area(delta)
            elseif event.value == 'font' then
                ctx.font_scale = math.floor(step_number(ctx.font_scale, delta * ctx.font_scale_step, ctx.font_scale_min, ctx.font_scale_max) * 10 + 0.5) / 10
                mp.osd_message(string.format('弹幕字号：%d%%', math.floor(ctx.font_scale * 100 + 0.5)), 1.2)
            else
                return
            end
            ctx.save_persisted()
            ctx.render_live_overlay()
            ctx.render_vod_overlay()
            ctx.update_open_menu()
            return
        end
        if event.value == 'reset-params' then
            ctx.render_opacity = 100
            ctx.render_area = 100
            ctx.font_scale = 1.0
            ctx.save_persisted()
            ctx.render_live_overlay()
            ctx.render_vod_overlay()
            ctx.update_open_menu()
            mp.osd_message('已恢复弹幕默认参数（100%）', 1.5)
            return
        end
        if event.value == 'send' then
            mp.commandv('script-message-to', 'uosc', 'close-menu', 'bilibili-danmaku')
            ctx.open_send_dialog()
            return
        end
        if event.value == 'normal' then
            ctx.enabled.normal = not ctx.enabled.normal
        elseif event.value == 'superchat' and ctx.current_source_kind() == 'live' then
            ctx.enabled.superchat = not ctx.enabled.superchat
            if not ctx.enabled.superchat then
                ctx.clear_live_superchat()
                if not ctx.enabled.normal then ctx.stop_live(false) end
            elseif not ctx.live_state then
                ctx.apply_settings_to_current()
            end
            ctx.update_open_menu()
            return
        else
            return
        end
        ctx.apply_settings_to_current()
        ctx.update_open_menu()
    end

    function ctx.toggle()
        local kind = ctx.current_source_kind()
        if mp.get_property_bool('idle-active', false) or not kind then
            mp.osd_message('当前不是 Bilibili 视频或直播', 2)
            return
        end
        if kind == 'live' then
            local enable = not (ctx.enabled.normal and ctx.enabled.superchat)
            ctx.enabled.normal, ctx.enabled.superchat = enable, enable
        else
            ctx.enabled.normal = not ctx.enabled.normal
        end
        ctx.apply_settings_to_current()
        if kind == 'live' and ctx.enabled.normal and ctx.enabled.superchat then
            mp.osd_message('已开启 Bilibili 直播弹幕，正在连接', 2)
        elseif kind == 'live' then
            mp.osd_message('已关闭 Bilibili 直播弹幕', 2)
        elseif ctx.enabled.normal then
            mp.osd_message('正在加载 Bilibili 弹幕', 2)
        else
            mp.osd_message('已关闭 Bilibili 普通弹幕', 2)
        end
    end

    function ctx.adjust_font_scale(delta)
        local next_scale = math.max(ctx.font_scale_min, math.min(ctx.font_scale_max, ctx.font_scale + delta))
        ctx.font_scale = math.floor(next_scale * 10 + 0.5) / 10
        mp.osd_message(string.format('弹幕字号：%d%%', math.floor(ctx.font_scale * 100 + 0.5)), 1.5)
        ctx.render_live_overlay()
        ctx.render_vod_overlay()
        ctx.save_persisted()
    end
end

return M
