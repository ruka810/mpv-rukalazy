local mp = require 'mp'
local utils = require 'mp.utils'

local M = {}

function M.init(ctx)
    local live_send_in_progress = false
    local send_job_handle = nil
    local send_dialog_open = false
    local send_dialog_job_handle = nil
    local send_dialog_token = 0
    local send_dialog_ctx = nil
    local send_draft_text = ''
    local send_draft_source = ''
    local send_last_color = 0xFFFFFF
    local send_last_mode = 1

    function ctx.abort_send_jobs()
        if send_job_handle ~= nil then
            pcall(mp.abort_async_command, send_job_handle)
            send_job_handle = nil
        end
        if send_dialog_job_handle ~= nil then
            pcall(mp.abort_async_command, send_dialog_job_handle)
            send_dialog_job_handle = nil
        end
        live_send_in_progress = false
        send_dialog_open = false
        send_dialog_ctx = nil
    end

    local function dispatch_danmaku_send(opts, on_done)
        local message = tostring(opts.message or ''):gsub('[\r\n]+', ' ')
        local color = tonumber(opts.color) or 0xFFFFFF
        local mode_num = tonumber(opts.mode) or 1
        if live_send_in_progress then
            on_done(false, '正在发送弹幕，请稍候')
            return
        end
        if not message:match('%S') then
            on_done(false, '请输入弹幕')
            return
        end
        if not utils.file_info(ctx.paths.python) or not utils.file_info(ctx.paths.live_sender)
            or not utils.file_info(ctx.paths.bridge) then
            on_done(false, '弹幕发送组件不可用')
            return
        end

        local kind, a, b, _, cid = ctx.current_source_kind()
        if kind == 'live' and a then
            local send_state = ctx.live_state
            if send_state and tostring(send_state.room_id) ~= tostring(a) then send_state = nil end
            local pending_self_message = ctx.track_pending_self_message(send_state, opts.request_id or 0, message)
            local args = {
                ctx.paths.python, ctx.paths.live_sender, '--kind', 'live', '--room', tostring(a),
                '--color', tostring(color), '--mode', tostring(mode_num),
                '--message', message, '--bridge', ctx.paths.bridge,
            }
            if send_state and send_state.real_room_id and send_state.real_room_id > 0 then
                table.insert(args, '--real-room')
                table.insert(args, tostring(math.floor(send_state.real_room_id)))
            end
            live_send_in_progress = true
            send_job_handle = ctx.run_async(args, function(result, process_error)
                send_job_handle = nil
                live_send_in_progress = false
                local payload = result and utils.parse_json(result.stdout or '') or nil
                if type(payload) == 'table' then
                    local ok = payload.ok == true
                    if ok and pending_self_message and ctx.live_state == send_state then
                        if pending_self_message.received then
                            ctx.remove_pending_self_message(send_state, pending_self_message)
                        elseif ctx.enabled.normal and ctx.queue_live_normal then
                            pending_self_message.echoed = ctx.queue_live_normal(send_state, {
                                text = message,
                                color = color,
                                is_self = true,
                            })
                        end
                    elseif pending_self_message then
                        ctx.remove_pending_self_message(send_state, pending_self_message)
                    end
                    on_done(ok, ok and nil or tostring(payload.error or '直播弹幕发送失败'))
                else
                    ctx.remove_pending_self_message(send_state, pending_self_message)
                    on_done(false, process_error or '直播弹幕发送失败')
                end
            end)
            return
        end

        if kind == 'video' and a then
            local progress_sec = tonumber(opts.progress_sec) or mp.get_property_number('time-pos', 0) or 0
            local progress_ms = math.max(0, math.floor(progress_sec * 1000 + 0.5))
            local args = {
                ctx.paths.python, ctx.paths.live_sender, '--kind', 'video',
                '--bvid', tostring(a), '--page', tostring(b or 1),
                '--progress', tostring(progress_ms),
                '--color', tostring(color), '--mode', tostring(mode_num),
                '--message', message, '--bridge', ctx.paths.bridge,
            }
            if cid and tonumber(cid) and tonumber(cid) > 0 then
                table.insert(args, '--cid')
                table.insert(args, tostring(math.floor(tonumber(cid))))
            end
            live_send_in_progress = true
            send_job_handle = ctx.run_async(args, function(result, process_error)
                send_job_handle = nil
                live_send_in_progress = false
                local payload = result and utils.parse_json(result.stdout or '') or nil
                if type(payload) == 'table' then
                    local ok = payload.ok == true
                    if ok then
                        if ctx.source_context and payload.cid and tonumber(payload.cid) then
                            ctx.source_context.cid = tonumber(payload.cid)
                        end
                        ctx.inject_local_vod_danmaku(message, progress_sec, color, mode_num)
                    end
                    on_done(ok, ok and nil or tostring(payload.error or '视频弹幕发送失败'))
                else
                    on_done(false, process_error or '视频弹幕发送失败')
                end
            end)
            return
        end

        ctx.update_live_send_availability()
        on_done(false, '当前不是 Bilibili 视频或直播')
    end

    function ctx.send_live_danmaku(json)
        local event = utils.parse_json(json or '')
        local req_id = type(event) == 'table' and event.id or nil
        local message = type(event) == 'table' and event.message or nil
        local function reply(ok, err)
            ctx.notify_uosc('live-danmaku-send-result', {id = req_id, ok = ok, error = err})
        end
        if type(req_id) ~= 'number' or type(message) ~= 'string' then return end
        dispatch_danmaku_send({
            request_id = req_id,
            message = message,
            color = type(event) == 'table' and event.color or 0xFFFFFF,
            mode = type(event) == 'table' and event.mode or 1,
        }, reply)
    end

    local function handle_dialog_result(decoded, dctx)
        if type(decoded) ~= 'table' or not dctx then return end
        local text = tostring(decoded.text or '')
        if tonumber(decoded.color) then send_last_color = tonumber(decoded.color) end
        if tonumber(decoded.mode) then send_last_mode = tonumber(decoded.mode) end

        if decoded.submitted ~= true then
            send_draft_text = text
            send_draft_source = dctx.source_key
            return
        end
        send_draft_text = ''
        mp.osd_message('正在发送弹幕…', 2)
        dispatch_danmaku_send({
            message = text,
            color = send_last_color,
            mode = send_last_mode,
            progress_sec = dctx.progress_sec,
        }, function(ok, err)
            if ok then
                mp.osd_message(dctx.kind == 'video' and '视频弹幕已发送' or '直播弹幕已发送', 2)
            else
                send_draft_text = text
                send_draft_source = dctx.source_key
                mp.osd_message(tostring(err or '弹幕发送失败'), 3)
            end
        end)
    end

    local function open_send_dialog_standalone(dctx)
        if not utils.file_info(ctx.paths.danmaku_input_script) then
            send_dialog_open = false
            send_dialog_ctx = nil
            mp.osd_message('弹幕输入组件不可用', 3)
            return
        end
        local args = {
            'powershell.exe', '-NoProfile', '-NonInteractive', '-STA', '-WindowStyle', 'Hidden',
            '-ExecutionPolicy', 'Bypass', '-File', ctx.paths.danmaku_input_script,
            '-Mode', dctx.kind,
            '-HeaderB64', ctx.b64_encode(dctx.header),
            '-DraftB64', ctx.b64_encode(send_draft_text),
            '-Color', tostring(send_last_color),
            '-DanmakuMode', tostring(send_last_mode),
            '-OwnerHwnd', tostring(dctx.wid),
        }
        send_dialog_job_handle = mp.command_native_async({
            name = 'subprocess',
            args = args,
            capture_stdout = true,
            capture_stderr = true,
            playback_only = false,
        }, function(success, result)
            send_dialog_job_handle = nil
            send_dialog_open = false
            send_dialog_ctx = nil
            if not success or not result or result.status ~= 0 then return end
            local raw = tostring(result.stdout or ''):gsub('%s+', '')
            if raw == '' then return end
            local decoded = utils.parse_json(ctx.b64_decode(raw))
            handle_dialog_result(decoded, dctx)
        end)
    end

    function ctx.handle_native_danmaku_dialog_reply(json)
        local data = utils.parse_json(json or '')
        if type(data) ~= 'table' or data.token ~= send_dialog_token or not send_dialog_open then return end
        local dctx = send_dialog_ctx
        if data.ok ~= true then
            if data.error == 'busy' then
                send_dialog_open = false
                send_dialog_ctx = nil
                return
            end
            open_send_dialog_standalone(dctx)
            return
        end
        send_dialog_open = false
        send_dialog_ctx = nil
        handle_dialog_result(data, dctx)
    end

    function ctx.open_send_dialog()
        if send_dialog_open then return end
        local kind, a, b = ctx.current_source_kind()
        if not kind or not a then
            mp.osd_message('当前不是 Bilibili 视频或直播', 2)
            return
        end

        local source_key = kind == 'live'
            and ('room:' .. tostring(a))
            or ('video:' .. tostring(a) .. ':p' .. tostring(b or 1))
        if send_draft_source ~= source_key then
            send_draft_text = ''
            send_draft_source = source_key
        end

        local progress_sec = mp.get_property_number('time-pos', 0) or 0
        local header = kind == 'live'
            and ('直播弹幕 · 房间 ' .. tostring(a))
            or ('视频弹幕 · ' .. ctx.format_mmss(progress_sec))
        local wid = mp.get_property_number('window-id', 0) or 0
        local dctx = {
            kind = kind,
            source_key = source_key,
            progress_sec = progress_sec,
            header = header,
            wid = wid,
        }

        send_dialog_open = true
        send_dialog_ctx = dctx
        -- 优先复用 uosc 常驻 WinForms STA 宿主（<20ms 秒开，避免每次按键编译 csc.exe），不可用则自动回退独立脚本
        if mp.get_property_bool('user-data/uosc/native-dialog-available', false) then
            send_dialog_token = send_dialog_token + 1
            mp.commandv('script-message-to', 'uosc', 'open-native-dialog', utils.format_json({
                command = 'danmaku_input',
                reply_script = 'bilibili_danmaku',
                reply_message = 'native-danmaku-dialog-reply',
                token = send_dialog_token,
                opts = {
                    mode = kind,
                    header = header,
                    draft = send_draft_text,
                    color = send_last_color,
                    danmaku_mode = send_last_mode,
                    window_id = tostring(wid),
                },
            }))
            return
        end
        open_send_dialog_standalone(dctx)
    end
end

return M
