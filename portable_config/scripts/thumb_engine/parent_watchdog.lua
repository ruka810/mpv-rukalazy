local mp = require "mp"
local options = require "mp.options"

local opts = { ppid = 0 }
options.read_options(opts, "thumb_parent_watchdog")

local ppid = tonumber(opts.ppid) or 0
if ppid <= 0 or mp.get_property("platform") ~= "windows" then
	return
end

local ok, ffi = pcall(require, "ffi")
if not ok then
	return
end

local declared = pcall(ffi.cdef, [[
	typedef unsigned long DWORD;
	typedef int BOOL;
	typedef void* HANDLE;
	HANDLE __stdcall OpenProcess(DWORD dwDesiredAccess, BOOL bInheritHandle, DWORD dwProcessId);
	DWORD __stdcall WaitForSingleObject(HANDLE hHandle, DWORD dwMilliseconds);
	BOOL __stdcall CloseHandle(HANDLE hObject);
]])
if not declared then
	return
end

local kernel32 = ffi.load("kernel32")
local SYNCHRONIZE = 0x00100000
local WAIT_TIMEOUT = 0x00000102

local hParent = kernel32.OpenProcess(SYNCHRONIZE, 0, ppid)
if hParent == nil or hParent == ffi.NULL then
	mp.command("quit")
	return
end

local timer
timer = mp.add_periodic_timer(0.5, function()
	if hParent == nil or hParent == ffi.NULL then
		timer:kill()
		return
	end
	if kernel32.WaitForSingleObject(hParent, 0) ~= WAIT_TIMEOUT then
		timer:kill()
		kernel32.CloseHandle(hParent)
		hParent = nil
		mp.command("quit")
	end
end)

mp.register_event("shutdown", function()
	if timer then
		timer:kill()
	end
	if hParent ~= nil and hParent ~= ffi.NULL then
		kernel32.CloseHandle(hParent)
		hParent = nil
	end
end)
