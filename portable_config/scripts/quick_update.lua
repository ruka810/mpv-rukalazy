-- 右键菜单「关于 > 一键更新」：在新控制台窗口打开 installer\update.bat
-- 更新程序是交互式的（选择轻量更新 / 离线整包 / 回滚），所以交给独立控制台窗口运行，
-- 不阻塞 mpv 播放；若更新脚本检测到 mpv 正在运行并锁定文件，在窗口里输入 K 可自动关闭 mpv 继续。

local mp = require 'mp'
local utils = require 'mp.utils'

local function open_updater()
	local root = mp.command_native({ 'expand-path', '~~/..' })
	local bat = mp.command_native({ 'normalize-path', utils.join_path(root, 'installer/update.bat') })

	local handle = io.open(bat, 'r')
	if not handle then
		mp.osd_message('未找到 installer\\update.bat，无法启动更新程序', 4)
		return
	end
	handle:close()

	mp.commandv('run', 'cmd', '/c', 'start', '', bat)
	mp.osd_message('已打开更新程序；若提示 mpv 正在运行，在窗口中输入 K 可自动关闭 mpv 继续更新', 6)
end

mp.add_key_binding(nil, 'open', open_updater)
