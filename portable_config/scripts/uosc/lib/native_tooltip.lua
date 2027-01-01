local utils = require('mp.utils')

local NativeTooltip = {}
NativeTooltip.__index = NativeTooltip

local MAX_RETRY_ATTEMPTS = 80 -- 80 * 0.05s = 4.0s 上限，防止宿主异常时无限轮询
local base64_chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'

local function base64_encode(value)
	return ((value:gsub('.', function(char)
		local byte, bits = char:byte(), ''
		for bit = 8, 1, -1 do
			bits = bits .. (byte % 2 ^ bit - byte % 2 ^ (bit - 1) > 0 and '1' or '0')
		end
		return bits
	end) .. '0000'):gsub('%d%d%d?%d?%d?%d?', function(bits)
		if #bits < 6 then return '' end
		local encoded = 0
		for index = 1, 6 do
			if bits:sub(index, index) == '1' then encoded = encoded + 2 ^ (6 - index) end
		end
		return base64_chars:sub(encoded + 1, encoded + 1)
	end) .. ({'', '==', '='})[#value % 3 + 1])
end

local function create_pipe_writer(pipe_name)
	local loaded, ffi = pcall(require, 'ffi')
	if not loaded then return nil end

	local declared = pcall(ffi.cdef, [[
		typedef void* HANDLE;
		typedef unsigned long DWORD;
		typedef int BOOL;
		HANDLE __stdcall CreateFileW(const wchar_t* fileName, DWORD desiredAccess, DWORD shareMode,
			void* securityAttributes, DWORD creationDisposition, DWORD flagsAndAttributes, HANDLE templateFile);
		BOOL __stdcall WriteFile(HANDLE file, const void* buffer, DWORD bytesToWrite, DWORD* bytesWritten, void* overlapped);
		BOOL __stdcall CloseHandle(HANDLE object);
	]])
	if not declared then return nil end

	local kernel32 = ffi.load('kernel32')
	local generic_write, file_share_read, file_share_write, open_existing = 0x40000000, 0x1, 0x2, 3
	local invalid_handle = ffi.cast('HANDLE', -1)

	local function wide_ascii(value)
		local wide = ffi.new('wchar_t[?]', #value + 1)
		for index = 1, #value do wide[index - 1] = value:byte(index) end
		return wide
	end

	local path = wide_ascii('\\\\.\\pipe\\' .. pipe_name)
	return function(payload)
		local handle = kernel32.CreateFileW(path, generic_write, file_share_read + file_share_write, nil, open_existing, 0, nil)
		if handle == nil or handle == ffi.NULL or handle == invalid_handle then return false end

		local data = payload .. '\n'
		local written = ffi.new('DWORD[1]')
		local success = kernel32.WriteFile(handle, data, #data, written, nil)
		kernel32.CloseHandle(handle)
		return success ~= 0 and tonumber(written[0]) == #data
	end
end

local function temp_reply_path(owner_pid, seq)
	local base = os.getenv('TEMP') or os.getenv('TMP') or mp.command_native({'expand-path', '~~/cache'})
	return base:gsub('[/\\]+$', '') .. '\\mpv-uosc-dialog-' .. tostring(owner_pid or 0) .. '-' .. tostring(seq) .. '.json'
end

function NativeTooltip:new()
	local platform = mp.get_property_native('platform')
	local script = mp.command_native({'expand-path', '~~/tools/uosc_native_tooltip.ps1'})
	local pid = mp.get_property_native('pid')
	local pipe_name = 'uosc-native-tooltip-' .. tostring(pid or mp.get_time())
	local writer = platform == 'windows' and create_pipe_writer(pipe_name) or nil
	local instance = setmetatable({
		available = type(script) == 'string' and script ~= '' and writer ~= nil,
		script = script,
		owner_pid = pid,
		pipe_name = pipe_name,
		write_pipe = writer,
		started = false,
		last_payload = nil,
		pending_payload = nil,
		retry_timer = nil,
		retry_count = 0,
		dialog_seq = 0,
		active_dialog = nil,
	}, NativeTooltip)

	if instance.available then
		mp.register_event('shutdown', function() instance:shutdown() end)
		mp.observe_property('window-minimized', 'bool', function(_, minimized)
			if minimized then instance:hide() end
		end)
		mp.observe_property('focused', 'bool', function(_, focused)
			if focused == false then instance:hide() end
		end)
	end

	return instance
end

function NativeTooltip:run_server()
	-- 直接以 detached 启动 -Mode server，省去中间一层 -Mode launch PowerShell 跳转
	local args = {
		'powershell.exe', '-NoProfile', '-NonInteractive', '-WindowStyle', 'Hidden',
		'-STA', '-ExecutionPolicy', 'Bypass', '-File', self.script,
		'-Mode', 'server', '-PipeName', self.pipe_name, '-OwnerPid', tostring(self.owner_pid or 0),
	}
	local ok = pcall(utils.subprocess_detached, {
		args = args,
		cancellable = false,
		playback_only = false,
	})
	if not ok then
		local launch_args = {
			'powershell', '-NoProfile', '-NonInteractive', '-WindowStyle', 'Hidden',
			'-ExecutionPolicy', 'Bypass', '-File', self.script,
			'-Mode', 'launch', '-PipeName', self.pipe_name, '-OwnerPid', tostring(self.owner_pid or 0),
		}
		mp.command_native_async({name = 'subprocess', args = launch_args, playback_only = false}, function() end)
	end
end

function NativeTooltip:ensure_started()
	if self.started or not self.available then return end
	self.started = true
	self:run_server()
end

function NativeTooltip:send(payload)
	return self.write_pipe and self.write_pipe(payload) or false
end

function NativeTooltip:retry_pending()
	self.retry_timer = nil
	if not self.pending_payload then
		self.retry_count = 0
		return
	end
	if self:send(self.pending_payload) then
		self.last_payload = self.pending_payload
		self.pending_payload = nil
		self.retry_count = 0
		if request_render then request_render() end
		return
	end
	self.retry_count = self.retry_count + 1
	if self.retry_count >= MAX_RETRY_ATTEMPTS then
		self.pending_payload = nil
		self.retry_count = 0
		self.started = false
		return
	end
	self.retry_timer = mp.add_timeout(0.05, function() self:retry_pending() end)
end

function NativeTooltip:queue_retry(payload)
	self.pending_payload = payload
	if not self.retry_timer then
		self.retry_count = 0
		self.retry_timer = mp.add_timeout(0.05, function() self:retry_pending() end)
	end
end

---@param data {text: string; left: number; right: number; top: number; height: number; osd_width: number; osd_height: number; font_size: number}
---@return boolean shown
---@return boolean pending
function NativeTooltip:show(data)
	if not self.available then return false, false end
	local window_id = mp.get_property_native('window-id')
	if not window_id or window_id == 0 then return false, false end

	data.command = 'show'
	data.window_id = tostring(window_id)
	local payload = base64_encode(utils.format_json(data))
	if self.last_payload == payload and not self.pending_payload then return true, false end

	self:ensure_started()
	if self:send(payload) then
		self.pending_payload = nil
		self.retry_count = 0
		if self.retry_timer then self.retry_timer:kill(); self.retry_timer = nil end
		self.last_payload = payload
		return true, false
	end

	self:queue_retry(payload)
	return false, true
end

function NativeTooltip:hide()
	self.pending_payload = nil
	self.retry_count = 0
	if self.retry_timer then self.retry_timer:kill(); self.retry_timer = nil end
	if not self.last_payload then
		return
	end
	self.last_payload = nil
	self:send(base64_encode('{"command":"hide"}'))
end

function NativeTooltip:cancel_active_dialog(notify_failed)
	local dlg = self.active_dialog
	if not dlg then return end
	self.active_dialog = nil
	if dlg.send_timer then dlg.send_timer:kill(); dlg.send_timer = nil end
	if dlg.poll_timer then dlg.poll_timer:kill(); dlg.poll_timer = nil end
	if dlg.reply_file then pcall(os.remove, dlg.reply_file) end
	if notify_failed and dlg.callback then
		dlg.callback({ok = false, error = 'host-unavailable'})
	end
end

---Open a hosted WinForms input dialog (`danmaku_input` | `text_input`) over the persistent STA server.
---@param command string
---@param opts table
---@param callback fun(result: table)
function NativeTooltip:open_dialog(command, opts, callback)
	if not self.available then
		if callback then callback({ok = false, error = 'unavailable'}) end
		return false
	end
	if self.active_dialog then
		-- 已有托管弹窗打开，直接忽略重复请求（防并发重入）
		if callback then callback({ok = false, error = 'busy'}) end
		return false
	end

	self:hide()
	self:ensure_started()

	self.dialog_seq = self.dialog_seq + 1
	local reply_file = temp_reply_path(self.owner_pid, self.dialog_seq)
	pcall(os.remove, reply_file)

	local req = {}
	for k, v in pairs(opts or {}) do req[k] = v end
	req.command = command
	req.window_id = tostring(req.window_id or mp.get_property_native('window-id') or 0)
	req.reply_file = reply_file

	local payload = base64_encode(utils.format_json(req))
	local dlg = {
		reply_file = reply_file,
		callback = callback,
		send_attempts = 0,
		send_timer = nil,
		poll_timer = nil,
	}
	self.active_dialog = dlg

	local function start_polling()
		local function poll_reply()
			if self.active_dialog ~= dlg then return end
			local fh = io.open(dlg.reply_file, 'rb')
			if not fh then
				dlg.poll_timer = mp.add_timeout(0.03, poll_reply)
				return
			end
			local raw = fh:read('*a') or ''
			fh:close()
			pcall(os.remove, dlg.reply_file)
			self.active_dialog = nil
			local parsed = utils.parse_json(raw)
			if type(parsed) == 'table' then
				parsed.ok = true
				if dlg.callback then dlg.callback(parsed) end
			elseif dlg.callback then
				dlg.callback({ok = false, error = 'invalid-reply'})
			end
		end
		dlg.poll_timer = mp.add_timeout(0.03, poll_reply)
	end

	local function try_send()
		if self.active_dialog ~= dlg then return end
		if self:send(payload) then
			start_polling()
			return
		end
		dlg.send_attempts = dlg.send_attempts + 1
		if dlg.send_attempts >= MAX_RETRY_ATTEMPTS then
			self.started = false
			self:cancel_active_dialog(true)
			return
		end
		dlg.send_timer = mp.add_timeout(0.05, try_send)
	end

	try_send()
	return true
end

function NativeTooltip:shutdown()
	self:cancel_active_dialog(false)
	if not self.started then return end
	self.pending_payload = nil
	self.retry_count = 0
	if self.retry_timer then self.retry_timer:kill(); self.retry_timer = nil end
	self:send(base64_encode('{"command":"shutdown"}'))
	self.last_payload = nil
	self.started = false
end

return NativeTooltip:new()
