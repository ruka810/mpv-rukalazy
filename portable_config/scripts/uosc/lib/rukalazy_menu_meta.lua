-- RUKALAZY: 外置 VapourSynth 滤镜与 GLSL 着色器的中文提示与启用状态匹配表，
-- 避免增删 .vpy / .glsl 时修改上游 uosc/lib/menus.lua 核心代码。

local M = {}

local VF_TOOLTIPS = {
	["MEMC_MVT_LQ.vpy"] = "MVTools CPU 运动补偿倍帧（2x），开销低、兼容所有显卡，偶有轻微果冻伪影",
	["MEMC_RIFE_DML.vpy"] = "RIFE v4.6 AI 倍帧（2x），走 DX12/DirectML，兼容 A/I/N 显卡，GPU 负载较高",
	["MEMC_DRBA_DML.vpy"] = "DRBA AI 倍帧（2x），走 DX12/DirectML，运动过渡更稳、鬼影更少，GPU 负载较高",
	["MEMC_RIFE_NV.vpy"] = "RIFE v4.6 TensorRT 倍帧（2x，上限 1080p），N 卡专用（需 DLC-vsNV），首次构建引擎较慢",
	["MEMC_DRBA_NV.vpy"] = "DRBA TensorRT 倍帧（2x），N 卡专用（需 DLC-vsNV），比 DX12 版更高效，首次需编译引擎",
	["MIX_UAI_DML.vpy"] = "AnimeJaNai V2 AI 2x 动漫超分（走 DX12/DirectML），≤720p 源适用，不改变帧率",
	["MIX_UAI_NV_TRT.vpy"] = "AnimeJaNai V2 TensorRT 2x 动漫超分（需 DLC-vsNV），RTX N 卡加速，首次需编译引擎",
}

local SHADER_TOOLTIPS = {
	["Ani4Kv2_ArtCNN_C4F32_i2.glsl"] = "ArtCNN 亮度 2x 动漫超分，适合 720p/1080p 现代动漫放大，线条干净、负载中等",
	["Ani4Kv2_ArtCNN_C4F32_i2_dx.glsl"] = "ArtCNN 亮度 2x 动漫超分，适合 720p/1080p 现代动漫放大，线条干净、负载中等",
	["AniSD_ArtCNN_C4F32_i4.glsl"] = "ArtCNN 亮度 4x 低清动漫超分，适合 ≤480p 老番/糊片，还原度高但负载较高",
	["AniSD_ArtCNN_C4F32_i4_dx.glsl"] = "ArtCNN 亮度 4x 低清动漫超分，适合 ≤480p 老番/糊片，还原度高但负载较高",
	["FSRCNNX_x2_16_0_4_1.glsl"] = "通用型亮度 2x 超分（16 通道），兼顾三次元实拍与动漫，边缘清晰、负载中高",
	["FSRCNNX_x2_16_0_4_1_dx.glsl"] = "通用型亮度 2x 超分（16 通道），兼顾三次元实拍与动漫，边缘清晰、负载中高",
	["nnedi3_nns64_win8x4.glsl"] = "神经网络边缘定向 2x 插值（64 神经元），抗锯齿极佳、无过度锐化，较吃显卡",
	["nnedi3_nns64_win8x4_dx.glsl"] = "神经网络边缘定向 2x 插值（64 神经元），抗锯齿极佳、无过度锐化，较吃显卡",
	["Anime4K_Restore_CNN_L.glsl"] = "Anime4K CNN 画质修复（不放大），减轻动漫模糊与压缩瑕疵，可叠加放大着色器",
	["Anime4K_Upscale_GAN_x2_M.glsl"] = "Anime4K GAN 2x 动漫放大，线条锐利、风格化明显，中低端显卡也可流畅运行",
	["Anime4K_AIO_optQ.glsl"] = "Anime4K 一体化画质方案，集成修复与放大，适合一键提升动漫清晰度",
	["k7_modernAnime_FHD_x2.glsl"] = "k7 现代动漫 2x 放大模型（全彩 MAIN），针对 1080p 放大至 2K/4K 优化，保真度高",
	["k7_modernAnime_DT_FHD_x2.glsl"] = "k7 现代动漫 2x 放大去糊版（DT），放大同时抑制模糊与压制瑕疵，观感更利落",
	["QCOM_SGEDS_ms_RT.glsl"] = "高通 SGEDS 缩放后边缘增强锐化，开销极低；本配置默认启用，适合日常轻微提锐",
	["Adaptive_sharpen_lite_RT.glsl"] = "轻量级自适应锐化（缩放后阶段），强化细节同时抑制过锐振铃，GPU 开销低",
}

function M.menu_command_info(command)
	if command:match("^vf%s+clr") then
		return {kind = "vf-clear", tooltip = "清空当前已启用的全部视频滤镜（VF）"}
	end

	local vf_path = command:match('^vf%s+set%s+vapoursynth="~~/vs/([^"]+)"')
	if vf_path then
		return {kind = "vf", key = vf_path, tooltip = VF_TOOLTIPS[vf_path] or ("启用 VapourSynth 预设：" .. vf_path)}
	end

	if command:match("^change%-list%s+glsl%-shaders%s+clr") then
		return {kind = "shader-clear", tooltip = "清空当前已启用的全部 GLSL 着色器"}
	end

	local shader_path = command:match('^change%-list%s+glsl%-shaders%s+toggle%s+"([^"]+)"')
	if shader_path then
		local filename = shader_path:match("([^/]+)$")
		return {kind = "shader", key = shader_path, tooltip = SHADER_TOOLTIPS[filename] or ("切换 GLSL 着色器：" .. filename)}
	end
end

local function shader_path_matches(path, target)
	if path == target then return true end
	if type(path) ~= "string" or type(target) ~= "string" then return false end
	local expanded_path = mp.command_native({"expand-path", path})
	local expanded_target = mp.command_native({"expand-path", target})
	return expanded_path == expanded_target
end

local function update_menu_item_states(items, vf_value, shader_paths)
	for _, item in ipairs(items or {}) do
		local st = item._menu_state
		if st then
			if st.kind == "vf-clear" then
				item.active = vf_value == "" or vf_value == "(empty)"
			elseif st.kind == "vf" then
				item.active = vf_value:find(st.key, 1, true) ~= nil
			elseif st.kind == "shader-clear" then
				item.active = #shader_paths == 0
			elseif st.kind == "shader" then
				item.active = false
				for _, path in ipairs(shader_paths) do
					if shader_path_matches(path, st.key) then
						item.active = true
						break
					end
				end
			end
		end
		if item.items then update_menu_item_states(item.items, vf_value, shader_paths) end
	end
end

function M.refresh_user_menu_states(items)
	local vf_value = mp.get_property("vf") or ""
	local shader_paths = mp.get_property_native("glsl-shaders") or {}
	if type(shader_paths) == "string" then shader_paths = shader_paths == "" and {} or {shader_paths} end
	update_menu_item_states(items, vf_value, shader_paths)
end

return M
