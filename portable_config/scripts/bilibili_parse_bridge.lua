-- bilibili_parse_bridge.lua —— 确保本地桥在运行。
--
-- 浏览器侧的「在 mpv 播放」油猴按钮会把解析直链 POST 到 127.0.0.1:8322，
-- 由 bilibili_parse_bridge 新开一个 mpv 窗口播放。桥必须常驻：
-- 用户在浏览器点击按钮时 mpv 可能还没启动，所以这里只在 mpv 启动时
-- detached 拉起一次，不随 mpv 退出而停止（双击 tools/bilibili_parse_bridge.bat
-- 也可以手动启动）。桥自带单实例保护，重复启动无害。

local utils = require 'mp.utils'

local bridge_py = mp.command_native({ 'expand-path', '~~/tools/bilibili_parse_bridge.py' })
local pythonw = mp.command_native({ 'expand-path', '~~/../pythonw.exe' })
local safe_cwd = mp.command_native({ 'normalize-path', mp.command_native({ 'expand-path', '~~/..' }) })

local function quote_win_arg(arg)
    local value = tostring(arg or '')
    if value == '' then return '""' end
    if not value:find('[ \t\n\v"]') then return value end
    local out = { '"' }
    local backslashes = 0
    for i = 1, #value do
        local ch = value:sub(i, i)
        if ch == '\\' then
            backslashes = backslashes + 1
        elseif ch == '"' then
            out[#out + 1] = string.rep('\\', backslashes * 2 + 1)
            out[#out + 1] = '"'
            backslashes = 0
        else
            if backslashes > 0 then
                out[#out + 1] = string.rep('\\', backslashes)
                backslashes = 0
            end
            out[#out + 1] = ch
        end
    end
    if backslashes > 0 then
        out[#out + 1] = string.rep('\\', backslashes * 2)
    end
    out[#out + 1] = '"'
    return table.concat(out)
end

local function spawn_detached_in_cwd(args, cwd)
    if mp.get_property_native('platform') ~= 'windows' then return false end
    local ok, ffi = pcall(require, 'ffi')
    if not ok then return false end
    local declared = pcall(ffi.cdef, [[
        typedef unsigned short WORD;
        typedef unsigned long DWORD;
        typedef int BOOL;
        typedef void* HANDLE;
        typedef wchar_t* LPWSTR;
        typedef const wchar_t* LPCWSTR;
        typedef unsigned char* LPBYTE;
        typedef struct {
            DWORD cb;
            LPWSTR lpReserved;
            LPWSTR lpDesktop;
            LPWSTR lpTitle;
            DWORD dwX;
            DWORD dwY;
            DWORD dwXSize;
            DWORD dwYSize;
            DWORD dwXCountChars;
            DWORD dwYCountChars;
            DWORD dwFillAttribute;
            DWORD dwFlags;
            WORD wShowWindow;
            WORD cbReserved2;
            LPBYTE lpReserved2;
            HANDLE hStdInput;
            HANDLE hStdOutput;
            HANDLE hStdError;
        } MPV_BPB_STARTUPINFOW;
        typedef struct {
            HANDLE hProcess;
            HANDLE hThread;
            DWORD dwProcessId;
            DWORD dwThreadId;
        } MPV_BPB_PROCESS_INFORMATION;
        int __stdcall MultiByteToWideChar(unsigned int CodePage, DWORD dwFlags, const char* lpMultiByteStr, int cbMultiByte, wchar_t* lpWideCharStr, int cchWideChar);
        BOOL __stdcall CreateProcessW(LPCWSTR lpApplicationName, LPWSTR lpCommandLine, void* lpProcessAttributes, void* lpThreadAttributes, BOOL bInheritHandles, DWORD dwCreationFlags, void* lpEnvironment, LPCWSTR lpCurrentDirectory, MPV_BPB_STARTUPINFOW* lpStartupInfo, MPV_BPB_PROCESS_INFORMATION* lpProcessInformation);
        BOOL __stdcall CloseHandle(HANDLE hObject);
    ]])
    if not declared then return false end
    local kernel32 = ffi.load('kernel32')
    local function to_wide(text)
        local len = kernel32.MultiByteToWideChar(65001, 0, text, -1, nil, 0)
        if len <= 0 then return nil end
        local buf = ffi.new('wchar_t[?]', len)
        if kernel32.MultiByteToWideChar(65001, 0, text, -1, buf, len) <= 0 then return nil end
        return buf
    end
    local parts = {}
    for i = 1, #args do parts[i] = quote_win_arg(args[i]) end
    local cmd_wide = to_wide(table.concat(parts, ' '))
    local cwd_wide = cwd and to_wide(cwd) or nil
    if not cmd_wide then return false end
    local si = ffi.new('MPV_BPB_STARTUPINFOW')
    si.cb = ffi.sizeof(si)
    local pi = ffi.new('MPV_BPB_PROCESS_INFORMATION')
    local created = kernel32.CreateProcessW(nil, cmd_wide, nil, nil, 0, 0x08000200, nil, cwd_wide, si, pi)
    if created == 0 then return false end
    if pi.hThread ~= nil then kernel32.CloseHandle(pi.hThread) end
    if pi.hProcess ~= nil then kernel32.CloseHandle(pi.hProcess) end
    return true
end

local function ensure_bridge()
    if not utils.file_info(bridge_py) or not utils.file_info(pythonw) then
        mp.msg.verbose('[bilibili_parse_bridge] 组件不可用，跳过自动拉起')
        return
    end
    if spawn_detached_in_cwd({ pythonw, bridge_py }, safe_cwd) then
        return
    end
    local ok, err = pcall(utils.subprocess_detached, {
        args = { pythonw, bridge_py },
        playback_only = false,
        cancellable = false,
    })
    if not ok then
        mp.msg.warn('[bilibili_parse_bridge] 启动失败: ' .. tostring(err))
    end
end

mp.add_timeout(0, ensure_bridge)
