-- Windows IME 候选框定位助手：当 uosc 菜单搜索框/弹幕输入框聚焦时，
-- 把系统输入法组合窗与候选窗同步到光标下方，解决候选框固定在左上角 (0, 0) 的问题。

local sync_ime_position = (function()
	if state.platform ~= 'windows' then return function() end end
	local ok, ffi = pcall(require, 'ffi')
	if not ok then return function() end end
	local declared = pcall(ffi.cdef, [[
		typedef void* MPV_IME_HWND;
		typedef void* MPV_IME_HIMC;
		typedef unsigned long MPV_IME_DWORD;
		typedef int MPV_IME_BOOL;
		typedef long MPV_IME_LONG;
		typedef struct { MPV_IME_LONG x; MPV_IME_LONG y; } MPV_IME_POINT;
		typedef struct { MPV_IME_LONG left; MPV_IME_LONG top; MPV_IME_LONG right; MPV_IME_LONG bottom; } MPV_IME_RECT;
		typedef struct {
			MPV_IME_DWORD dwStyle;
			MPV_IME_POINT ptCurrentPos;
			MPV_IME_RECT rcArea;
		} MPV_IME_COMPOSITIONFORM;
		typedef struct {
			MPV_IME_DWORD dwIndex;
			MPV_IME_DWORD dwStyle;
			MPV_IME_POINT ptCurrentPos;
			MPV_IME_RECT rcArea;
		} MPV_IME_CANDIDATEFORM;
		MPV_IME_BOOL __stdcall GetClientRect(MPV_IME_HWND hWnd, MPV_IME_RECT* lpRect);
		MPV_IME_HIMC __stdcall ImmGetContext(MPV_IME_HWND hWnd);
		MPV_IME_BOOL __stdcall ImmSetCompositionWindow(MPV_IME_HIMC hIMC, MPV_IME_COMPOSITIONFORM* lpCompForm);
		MPV_IME_BOOL __stdcall ImmSetCandidateWindow(MPV_IME_HIMC hIMC, MPV_IME_CANDIDATEFORM* lpCandidate);
		MPV_IME_BOOL __stdcall ImmReleaseContext(MPV_IME_HWND hWnd, MPV_IME_HIMC hIMC);
	]])
	if not declared then return function() end end
	local ok_u32, user32 = pcall(ffi.load, 'user32')
	local ok_imm, imm32 = pcall(ffi.load, 'imm32')
	if not ok_u32 or not ok_imm then return function() end end

	local CFS_POINT = 0x0002
	local CFS_EXCLUDE = 0x0080
	local last_x, last_y = nil, nil

	return function(osd_x, osd_y_top, osd_y_bottom)
		local wid = mp.get_property_native('window-id')
		if not wid or wid == 0 or not display.width or display.width <= 0 or not display.height or display.height <= 0 then
			return
		end
		local hwnd = ffi.cast('MPV_IME_HWND', wid)
		local rect = ffi.new('MPV_IME_RECT')
		if user32.GetClientRect(hwnd, rect) == 0 then return end
		local sx = (rect.right - rect.left) / display.width
		local sy = (rect.bottom - rect.top) / display.height
		local px = math.max(0, math.floor(osd_x * sx + 0.5))
		local py_top = math.max(0, math.floor(osd_y_top * sy + 0.5))
		local py_bot = math.max(py_top + 4, math.floor(osd_y_bottom * sy + 0.5))
		if last_x and math.abs(px - last_x) < 2 and math.abs(py_bot - last_y) < 2 then return end
		last_x, last_y = px, py_bot

		local himc = imm32.ImmGetContext(hwnd)
		if himc == nil or himc == ffi.NULL then return end
		local comp = ffi.new('MPV_IME_COMPOSITIONFORM')
		comp.dwStyle = CFS_POINT
		comp.ptCurrentPos.x = px
		comp.ptCurrentPos.y = py_bot
		imm32.ImmSetCompositionWindow(himc, comp)

		local cand = ffi.new('MPV_IME_CANDIDATEFORM')
		cand.dwIndex = 0
		cand.dwStyle = CFS_EXCLUDE
		cand.ptCurrentPos.x = px
		cand.ptCurrentPos.y = py_bot
		cand.rcArea.left = px
		cand.rcArea.top = py_top
		cand.rcArea.right = px + 2
		cand.rcArea.bottom = py_bot
		imm32.ImmSetCandidateWindow(himc, cand)
		imm32.ImmReleaseContext(hwnd, himc)
	end
end)()

return {
	sync_position = sync_ime_position,
}
