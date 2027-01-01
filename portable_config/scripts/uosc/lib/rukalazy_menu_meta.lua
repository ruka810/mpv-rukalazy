-- RUKALAZY: 外置 VapourSynth 滤镜与 GLSL 着色器的元数据、实时生效检测、
-- 互斥/门槛智能切换与中文 OSD 反馈模块，避免频繁修改上游 uosc 核心代码。

local utils = require('mp.utils')

local M = {}

local function normalize_sep(path)
	if type(path) ~= 'string' then return '' end
	return path:gsub('\\', '/')
end

local function expand_normalized(path)
	if type(path) ~= 'string' or path == '' then return '' end
	local ok, expanded = pcall(mp.command_native, {'expand-path', path})
	if ok and type(expanded) == 'string' and expanded ~= '' then
		return normalize_sep(expanded):lower()
	end
	return normalize_sep(path):lower()
end

local function basename(path)
	local clean = normalize_sep(path)
	return clean:match('([^/]+)$') or clean
end

local function file_exists(path)
	local ok, expanded = pcall(mp.command_native, {'expand-path', path})
	if not ok or type(expanded) ~= 'string' or expanded == '' then return false end
	local info = utils.file_info(expanded)
	return info ~= nil and info.is_file == true
end

local function has_engine_in_dir(rel_dir)
	local base = '~~/../vs-plugins/models'
	local target = rel_dir ~= '' and (base .. '/' .. rel_dir) or base
	local ok, expanded = pcall(mp.command_native, {'expand-path', target})
	if not ok or type(expanded) ~= 'string' or expanded == '' then return false end
	local files = utils.readdir(expanded, 'files')
	if type(files) ~= 'table' then return false end
	for _, name in ipairs(files) do
		if name:lower():match('%.engine$') then return true end
	end
	return false
end

local cached_nv_dlc = nil
local function has_nv_dlc()
	if cached_nv_dlc ~= nil then return cached_nv_dlc end
	cached_nv_dlc = file_exists('~~/../vs-plugins/vsmlrt-cuda/nvinfer_10.dll')
	return cached_nv_dlc
end

local VF_SPECS = {
	['MEMC_MVT_LQ.vpy'] = {
		label = '补帧 MVTools_快速',
		fps_max = 32,
		h_pre = 1440,
		tooltip = table.concat({
			'【入门补帧｜全平台】MVTools CPU 运动补偿 2 倍补帧（低 GPU 占用）',
			'适用：24/30fps 动漫或视频，核显/老显卡可用，偶有轻微果冻伪影',
			'条件：仅支持 ≤32fps（超限拦截）；>1440p 自动预降至 1440p 处理',
		}, '\n'),
	},
	['MEMC_RIFE_DML.vpy'] = {
		label = '补帧 RIFE_DX12',
		fps_max = 32,
		h_pre = 1440,
		tooltip = table.concat({
			'【通用 AI 补帧】RIFE v4.6 AI 2 倍补帧（DX12/DirectML，高负载）',
			'适用：A/I/N 全品牌 DX12 显卡，24/30fps 片源流畅度提升明显',
			'条件：仅支持 ≤32fps；N 卡装有 DLC-vsNV 时优先用 RIFE_RTX',
		}, '\n'),
	},
	['MEMC_DRBA_DML.vpy'] = {
		label = '补帧 DRBA_DX12',
		fps_max = 32,
		h_pre = 1440,
		tooltip = table.concat({
			'【推荐｜通用 AI 补帧】DRBA AI 2 倍补帧（DX12/DirectML，高负载）',
			'适用：A/I/N 全品牌 DX12 显卡，比 RIFE 运动过渡更稳、鬼影更少',
			'条件：仅支持 ≤32fps；N 卡装有 DLC-vsNV 时优先用 DRBA_RTX',
		}, '\n'),
	},
	['MEMC_RIFE_NV.vpy'] = {
		label = '补帧 RIFE_RTX',
		fps_max = 32,
		h_pre = 1080,
		requires_nv_dlc = true,
		engine_dir = 'rife',
		tooltip = table.concat({
			'【N 卡高效补帧】RIFE v4.6 TensorRT 2 倍补帧（RTX 专用）',
			'适用：NVIDIA RTX 显卡（需 DLC-vsNV），比 DX12 版更省资源更稳',
			'条件：仅支持 ≤32fps；>1080p 自动预降至 1080p；首次需编译引擎',
		}, '\n'),
	},
	['MEMC_DRBA_NV.vpy'] = {
		label = '补帧 DRBA_RTX',
		fps_max = 32,
		h_pre = 1440,
		requires_nv_dlc = true,
		engine_dir = 'drba',
		tooltip = table.concat({
			'【推荐｜RTX 补帧首选】DRBA TensorRT 2 倍补帧（RTX 专用）',
			'适用：NVIDIA RTX 显卡（需 DLC-vsNV），画质稳、鬼影少且效率最高',
			'条件：仅支持 ≤32fps；>1440p 自动预降至 1440p；首次需编译引擎',
		}, '\n'),
	},
	['MIX_UAI_DML.vpy'] = {
		label = '自定义 AI 超分 UAI_DX12',
		h_max = 1200,
		h_pre = 720,
		tooltip = table.concat({
			'【重型 AI 超分】AnimeJaNai V2 2 倍动漫超分（DX12，不补帧，极高负载）',
			'适用：≤720p 低清动漫大幅提质（720p~1200p 会先压到 720p 再放大）',
			'条件：>1200p（2K/4K）将自动拦截；1080p 片源建议优先用着色器超分',
		}, '\n'),
	},
	['MIX_UAI_NV_TRT.vpy'] = {
		label = '自定义 AI 超分 UAI_RTX',
		h_max = 1200,
		h_pre = 720,
		requires_nv_dlc = true,
		engine_dir = '',
		tooltip = table.concat({
			'【推荐｜低清动漫终极超分】AnimeJaNai V2 TensorRT 2 倍超分（RTX 专用）',
			'适用：RTX 显卡 + ≤720p 低清动漫（需 DLC-vsNV）；首次需编译引擎',
			'条件：>1200p 自动拦截；1080p 会先预降至 720p，建议改用着色器超分',
		}, '\n'),
	},
}

local SHADER_SPECS = {
	['Ani4Kv2_ArtCNN_C4F32_i2.glsl'] = {
		label = 'LUMA: Ani4Kv2',
		group = 'upscale',
		stage = 'LUMA',
		order = 20,
		scale_min = 1.2,
		scale_factor = 2.0,
		desc_match = 'Ani4Kv2_ArtCNN_C4F32_i2',
		tooltip = table.concat({
			'【推荐｜现代动漫首选】ArtCNN 亮度 2 倍超分（中负载）',
			'适用：720p/1080p 现代动漫放大观看，线条干净、保真度高',
			'条件：画面放大超 1.2 倍才触发｜与同类超分自动互斥替换',
		}, '\n'),
	},
	['AniSD_ArtCNN_C4F32_i4.glsl'] = {
		label = 'LUMA: AniSD',
		group = 'upscale',
		stage = 'LUMA',
		order = 20,
		scale_min = 1.2,
		scale_factor = 2.0,
		desc_match = 'AniSD_ArtCNN_C4F32_i4',
		tooltip = table.concat({
			'【老番/低清动漫】ArtCNN 亮度 2 倍低清修复超分（中高负载）',
			'适用：≤480p 老番、糊片或低码率动画，对低清退化还原更好',
			'条件：画面放大超 1.2 倍才触发｜与同类超分自动互斥替换',
		}, '\n'),
	},
	['FSRCNNX_x2_16_0_4_1.glsl'] = {
		label = 'LUMA: FSRCNNX',
		group = 'upscale',
		stage = 'LUMA',
		order = 20,
		scale_min = 1.2,
		scale_factor = 2.0,
		desc_match = 'FSRCNNX_x2_16_0_4_1',
		tooltip = table.concat({
			'【推荐｜三次元/通用】FSRCNNX 亮度 2 倍超分（16 通道，中高负载）',
			'适用：实拍影视、纪录片与泛用片源，边缘清晰自然不过度风格化',
			'条件：画面放大超 1.2 倍才触发｜与同类超分自动互斥替换',
		}, '\n'),
	},
	['nnedi3_nns64_win8x4.glsl'] = {
		label = 'LUMA: NNEDI3',
		group = 'upscale',
		stage = 'LUMA',
		order = 20,
		scale_min = 1.2,
		scale_factor = 2.0,
		desc_match = 'nnedi3_nns64_win8x4',
		tooltip = table.concat({
			'【抗锯齿/自然观感】神经网络边缘定向 2 倍插值（64 神经元，高负载）',
			'适用：锯齿明显或不喜欢 AI 涂抹感的动漫/实拍，极自然无过锐',
			'条件：画面放大超 1.2 倍才触发｜较吃显卡，与同类超分互斥',
		}, '\n'),
	},
	['Anime4K_Restore_CNN_L.glsl'] = {
		label = 'MAIN: A4K_重建',
		group = 'restore',
		stage = 'MAIN',
		order = 10,
		scale_min = 0,
		scale_factor = 1.0,
		desc_match = 'Anime4K_Restore_CNN_L',
		tooltip = table.concat({
			'【画质修复｜可叠加】Anime4K CNN 去糊重建（不放大，中负载）',
			'适用：模糊、涂抹、低码率动漫，1:1 原尺寸播放也会立刻生效',
			'搭配：可叠加任意超分着色器（自动排在超分之前以节省算力）',
		}, '\n'),
	},
	['Anime4K_Upscale_GAN_x2_M.glsl'] = {
		label = 'MAIN: A4K_放大',
		group = 'upscale',
		stage = 'MAIN',
		order = 25,
		scale_min = 1.2,
		scale_factor = 2.0,
		desc_match = 'Anime4K_Upscale_GAN_x2_M',
		tooltip = table.concat({
			'【轻负载动漫放大】Anime4K GAN 2 倍全彩超分（中低负载）',
			'适用：中低端显卡/核显看动漫，线条锐利、二次元风格化明显',
			'条件：画面放大超 1.2 倍才触发｜可叠加 A4K_重建，同类超分互斥',
		}, '\n'),
	},
	['Anime4K_AIO_optQ.glsl'] = {
		label = 'MAIN: A4K_配置Q',
		group = 'upscale',
		stage = 'MAIN',
		order = 25,
		scale_min = 1.2,
		scale_factor = 2.0,
		desc_match = 'Anime4K_AIO_optQ',
		tooltip = table.concat({
			'【一体化方案】Anime4K 修复 + 放大打包预设（中负载）',
			'适用：一键提升动漫清晰度；修复常驻，放大需超过 1.2 倍才触发',
			'条件：与同类超分自动互斥替换',
		}, '\n'),
	},
	['k7_modernAnime_FHD_x2.glsl'] = {
		label = 'MAIN: k7 Anime',
		group = 'upscale',
		stage = 'MAIN',
		order = 25,
		scale_min = 1.2,
		scale_factor = 2.0,
		requires_fp16 = true,
		desc_match = 'k7_modernAnime_FHD_x2',
		tooltip = table.concat({
			'【高质量现代番】k7 现代动漫 2 倍全彩超分（高负载，需 FP16 显卡）',
			'适用：1080p 高质现代动漫放大至 2K/4K 屏，细节与色彩还原佳',
			'条件：画面放大超 1.2 倍才触发｜与同类超分自动互斥替换',
		}, '\n'),
	},
	['k7_modernAnime_DT_FHD_x2.glsl'] = {
		label = 'MAIN: k7 Anime_DT',
		group = 'upscale',
		stage = 'MAIN',
		order = 25,
		scale_min = 1.2,
		scale_factor = 2.0,
		requires_fp16 = true,
		desc_match = 'k7_modernAnime_DT_FHD_x2',
		tooltip = table.concat({
			'【推荐｜流媒体现代番】k7 动漫 2 倍去糊增强版（高负载，需 FP16 显卡）',
			'适用：B 站/网盘等偏糊或有压制瑕疵的 1080p 动漫，观感更利落',
			'条件：画面放大超 1.2 倍才触发｜与同类超分自动互斥替换',
		}, '\n'),
	},
	['QCOM_SGEDS_ms_RT.glsl'] = {
		label = 'POSTKERNEL: QCOM_主缩放锐化 RT',
		group = 'sharpen',
		stage = 'POSTKERNEL',
		order = 40,
		scale_min = 1.0,
		strict_gt = true,
		scale_factor = 1.0,
		desc_match = 'QCOM_SGEDS_ms_RT',
		tooltip = table.concat({
			'【推荐｜默认日常】高通 SGEDS 缩放后边缘锐化（开销极低）',
			'适用：日常全片源轻度提锐，本配置默认开启，几乎不吃显卡',
			'条件：仅画面有放大（大于原尺寸）时生效；2 倍超分后转为缩小会自动跳过',
		}, '\n'),
	},
	['Adaptive_sharpen_lite_RT.glsl'] = {
		label = 'SCALED: 自适应锐化lite RT',
		group = 'sharpen',
		stage = 'SCALED',
		order = 50,
		scale_min = 0,
		scale_factor = 1.0,
		desc_match = 'Adaptive_sharpen_lite_RT',
		tooltip = table.concat({
			'【轻量全场景锐化】自适应锐化 Lite（低负载，原尺寸亦生效）',
			'适用：1:1 原尺寸观影也想提锐，或在超分后补充细节且抑制振铃',
			'搭配：不受放大倍率限制常驻生效；与 QCOM 同开可能偏锐',
		}, '\n'),
	},
}

-- _dx 变体与标准名共享同一份元数据
SHADER_SPECS['Ani4Kv2_ArtCNN_C4F32_i2_dx.glsl'] = SHADER_SPECS['Ani4Kv2_ArtCNN_C4F32_i2.glsl']
SHADER_SPECS['AniSD_ArtCNN_C4F32_i4_dx.glsl'] = SHADER_SPECS['AniSD_ArtCNN_C4F32_i4.glsl']
SHADER_SPECS['FSRCNNX_x2_16_0_4_1_dx.glsl'] = SHADER_SPECS['FSRCNNX_x2_16_0_4_1.glsl']
SHADER_SPECS['nnedi3_nns64_win8x4_dx.glsl'] = SHADER_SPECS['nnedi3_nns64_win8x4.glsl']

local function get_shader_spec(path_or_name)
	return SHADER_SPECS[basename(path_or_name)]
end

local function get_vf_spec(name)
	return VF_SPECS[basename(name)]
end

local function get_shader_paths()
	local raw = mp.get_property_native('glsl-shaders')
	if type(raw) == 'table' then return raw end
	if type(raw) == 'string' and raw ~= '' then return {raw} end
	return {}
end

local function shader_path_matches(a, b)
	if a == b then return true end
	if type(a) ~= 'string' or type(b) ~= 'string' then return false end
	return expand_normalized(a) == expand_normalized(b)
end

local function collect_vo_pass_descs()
	local vp = mp.get_property_native('vo-passes')
	if type(vp) ~= 'table' then return nil end
	local descs = {}
	local count = 0
	for _, bucket_name in ipairs({'fresh', 'redraw'}) do
		local bucket = vp[bucket_name]
		if type(bucket) == 'table' then
			for _, pass in ipairs(bucket) do
				if type(pass) == 'table' and type(pass.desc) == 'string' then
					count = count + 1
					descs[count] = pass.desc
				end
			end
		end
	end
	if count == 0 then return nil end
	return descs
end

local function vo_passes_has(descs, needle)
	if not descs or not needle or needle == '' then return nil end
	for _, d in ipairs(descs) do
		if d:find(needle, 1, true) then return true end
	end
	return false
end

local function get_playback_context(shader_paths)
	local vparams_out = mp.get_property_native('video-out-params')
	local vparams_raw = mp.get_property_native('video-params')
	local vparams = vparams_out or vparams_raw
	local has_video = type(vparams) == 'table' and (tonumber(vparams.w) or 0) > 0 and (tonumber(vparams.h) or 0) > 0

	local src_w = has_video and tonumber(vparams.w) or nil
	local src_h = has_video and tonumber(vparams.h) or nil
	local raw_h = (type(vparams_raw) == 'table' and tonumber(vparams_raw.h)) or src_h

	local osd = mp.get_property_native('osd-dimensions')
	local out_w, out_h = nil, nil
	if type(osd) == 'table' then
		local w = (tonumber(osd.w) or 0) - (tonumber(osd.ml) or 0) - (tonumber(osd.mr) or 0)
		local h = (tonumber(osd.h) or 0) - (tonumber(osd.mt) or 0) - (tonumber(osd.mb) or 0)
		if w > 0 and h > 0 then out_w, out_h = w, h end
	end

	local scale_w = (has_video and out_w and src_w and src_w > 0) and (out_w / src_w) or nil
	local scale_h = (has_video and out_h and src_h and src_h > 0) and (out_h / src_h) or nil
	local scale = (scale_w and scale_h) and math.min(scale_w, scale_h) or nil

	local fps = mp.get_property_number('container-fps') or mp.get_property_number('estimated-vf-fps')

	-- 估算已启用超分对 PREKERNEL 尺寸的放大倍数（用于预测 QCOM 是否会被主缩放缩小跳过）
	local upscaler_factor = 1.0
	local active_upscaler_label = nil
	if has_video and scale and scale > 1.2001 then
		for _, p in ipairs(shader_paths or {}) do
			local sp = get_shader_spec(p)
			if sp and sp.group == 'upscale' then
				upscaler_factor = upscaler_factor * (sp.scale_factor or 2.0)
				active_upscaler_label = sp.label
				break
			end
		end
	end

	return {
		has_video = has_video,
		src_w = src_w,
		src_h = src_h,
		raw_h = raw_h,
		out_w = out_w,
		out_h = out_h,
		scale = scale,
		fps = fps,
		upscaler_factor = upscaler_factor,
		active_upscaler_label = active_upscaler_label,
		pass_descs = collect_vo_pass_descs(),
		has_nv_dlc = has_nv_dlc(),
	}
end

local function format_scale_text(ctx)
	if not ctx.scale then return nil end
	if ctx.src_h and ctx.out_h then
		return string.format('%dp → %dp，%.2f 倍', math.floor(ctx.src_h + 0.5), math.floor(ctx.out_h + 0.5), ctx.scale)
	end
	return string.format('%.2f 倍', ctx.scale)
end

---@return 'running' | 'standby', string
local function evaluate_shader(spec, is_checked, ctx, trust_vo_passes)
	if not ctx.has_video then
		return 'standby', '当前未播放视频，播放且满足条件时自动生效'
	end

	if not spec then
		return is_checked and 'running' or 'standby', ''
	end

	local scale_text = format_scale_text(ctx)

	-- 几何条件先判
	local geo_ok = true
	local geo_reason = ''
	if spec.scale_min and spec.scale_min > 0 then
		if not ctx.scale then
			geo_ok = false
			geo_reason = '等待画面尺寸初始化'
		elseif spec.stage == 'POSTKERNEL' then
			local pre_w = ctx.src_w * ctx.upscaler_factor
			local pre_h = ctx.src_h * ctx.upscaler_factor
			if not (ctx.out_w and ctx.out_h and ctx.out_w > pre_w + 0.5 and ctx.out_h > pre_h + 0.5) then
				geo_ok = false
				if ctx.upscaler_factor > 1.01 then
					geo_reason = string.format('前置 2 倍超分（%s）已超出显示尺寸，主缩放转为缩小，自动跳过',
						ctx.active_upscaler_label or '超分')
				else
					geo_reason = string.format('当前 %s（原尺寸或缩小），仅画面放大时生效', scale_text)
				end
			end
		else
			if ctx.scale <= spec.scale_min + 0.0005 then
				geo_ok = false
				geo_reason = string.format('当前 %s（需放大超 %.1f 倍才生效；播低清片源或更高分屏/拉大窗口时触发）',
					scale_text, spec.scale_min)
			end
		end
	end

	if is_checked and trust_vo_passes and ctx.pass_descs then
		local in_passes = vo_passes_has(ctx.pass_descs, spec.desc_match)
		if in_passes == true then
			local detail = scale_text and ('当前 ' .. scale_text) or '已生效'
			return 'running', detail
		elseif in_passes == false then
			if not geo_ok then
				return 'standby', geo_reason
			elseif spec.requires_fp16 then
				return 'standby', '未在渲染管线中执行（可能显卡/驱动不支持 FP16 计算着色器）'
			else
				return 'standby', '当前渲染帧未触发（可能被前置着色器顶替或参数为 0）'
			end
		end
	end

	if geo_ok then
		local detail = scale_text and ('当前 ' .. scale_text) or '已生效'
		return 'running', detail
	end
	return 'standby', geo_reason
end

---@return boolean blocked, string|nil reason, string|nil note
local function evaluate_vf(spec, ctx)
	if not spec then return false, nil, nil end
	if spec.requires_nv_dlc and not ctx.has_nv_dlc then
		return true, '未检测到 DLC-vsNV（NVIDIA TensorRT 扩展包），无法启用', nil
	end
	if ctx.has_video then
		if spec.fps_max and ctx.fps and ctx.fps > spec.fps_max + 0.05 then
			return true, string.format('当前片源 %.1ffps，超过补帧上限 %dfps', ctx.fps, spec.fps_max), nil
		end
		if spec.h_max and ctx.raw_h and ctx.raw_h > spec.h_max then
			return true, string.format('当前片源高度 %dp，超过上限 %dp', ctx.raw_h, spec.h_max), nil
		end
		if spec.h_pre and ctx.raw_h and ctx.raw_h > spec.h_pre then
			if spec.h_max then
				return false, nil, string.format('当前 %dp 将先预降至 %dp 再 2 倍超分（1080p 建议优先用着色器）',
					ctx.raw_h, spec.h_pre)
			else
				return false, nil, string.format('当前 %dp 将自动预降至 %dp 处理', ctx.raw_h, spec.h_pre)
			end
		end
	end
	return false, nil, nil
end

local function format_hint(tag, base_hint)
	if tag and base_hint and base_hint ~= '' then
		return tag .. ' · ' .. base_hint
	elseif tag then
		return tag
	end
	return base_hint
end

function M.menu_command_info(command)
	if type(command) ~= 'string' then return nil end

	if command:match('^vf%s+clr') or command:match('^script%-message%-to%s+uosc%s+rukalazy%-vf%-clear') then
		return {
			kind = 'vf-clear',
			keep_open = true,
			tooltip = '清空当前已启用的全部视频滤镜（VF）',
		}
	end

	local vf_path = command:match('^script%-message%-to%s+uosc%s+rukalazy%-vf%-set%s+"?([^"%s]+)"?')
		or command:match('^vf%s+set%s+vapoursynth="~~/vs/([^"]+)"')
	if vf_path then
		vf_path = basename(vf_path)
		local spec = get_vf_spec(vf_path)
		return {
			kind = 'vf',
			key = vf_path,
			keep_open = true,
			tooltip = spec and spec.tooltip or ('启用 VapourSynth 预设：' .. vf_path),
		}
	end

	if command:match('^change%-list%s+glsl%-shaders%s+clr') or command:match('^script%-message%-to%s+uosc%s+rukalazy%-shader%-clear') then
		return {
			kind = 'shader-clear',
			keep_open = true,
			tooltip = '清空当前已启用的全部 GLSL 着色器',
		}
	end

	local shader_path = command:match('^script%-message%-to%s+uosc%s+rukalazy%-shader%-toggle%s+"([^"]+)"')
		or command:match('^script%-message%-to%s+uosc%s+rukalazy%-shader%-toggle%s+(%S+)')
		or command:match('^change%-list%s+glsl%-shaders%s+toggle%s+"([^"]+)"')
	if shader_path then
		local spec = get_shader_spec(shader_path)
		return {
			kind = 'shader',
			key = shader_path,
			keep_open = true,
			tooltip = spec and spec.tooltip or ('切换 GLSL 着色器：' .. basename(shader_path)),
		}
	end

	return nil
end

local function update_menu_item_states(items, vf_value, shader_paths, ctx)
	for _, item in ipairs(items or {}) do
		local st = item._menu_state
		if st then
			if item._base_hint == nil then
				item._base_hint = item.hint or false
			end
			local base_hint = item._base_hint ~= false and item._base_hint or nil
			local base_tooltip = st.tooltip or ''

			item.active = false
			item.standby = false
			item.muted = false
			item.icon = nil
			item.hint = base_hint
			item.ass_safe_hint = nil
			item.tooltip = base_tooltip

			if st.kind == 'vf-clear' then
				local is_empty = vf_value == '' or vf_value == '(empty)'
				item.active = is_empty
				item.hint = format_hint(is_empty and '当前为空' or nil, base_hint)
			elseif st.kind == 'vf' then
				local is_checked = vf_value:find(st.key, 1, true) ~= nil
				local spec = get_vf_spec(st.key)
				local blocked, block_reason, note = evaluate_vf(spec, ctx)
				if is_checked then
					if blocked then
						item.standby = true
						item.icon = 'schedule'
						item.hint = format_hint('未生效', base_hint)
						item.tooltip = '⚠ 状态：已挂载但当前未生效（' .. block_reason .. '）\n' .. base_tooltip
					else
						item.active = true
						item.icon = 'check'
						item.hint = format_hint('生效中', base_hint)
						local prefix = note and ('✓ 状态：当前生效中（' .. note .. '）\n') or '✓ 状态：当前生效中（再点一次可关闭）\n'
						item.tooltip = prefix .. base_tooltip
					end
				elseif blocked then
					item.muted = true
					item.icon = 'block'
					item.hint = format_hint('不可用', base_hint)
					item.tooltip = '✕ 不可启用：' .. block_reason .. '\n' .. base_tooltip
				elseif note then
					item.tooltip = '提示：' .. note .. '\n' .. base_tooltip
				end
			elseif st.kind == 'shader-clear' then
				local is_empty = #shader_paths == 0
				item.active = is_empty
				item.hint = format_hint(is_empty and '当前为空' or nil, base_hint)
			elseif st.kind == 'shader' then
				local is_checked = false
				for _, path in ipairs(shader_paths) do
					if shader_path_matches(path, st.key) then
						is_checked = true
						break
					end
				end
				local spec = get_shader_spec(st.key)
				local status, reason = evaluate_shader(spec, is_checked, ctx, true)
				if is_checked then
					if status == 'running' then
						item.active = true
						item.icon = 'check'
						item.hint = format_hint('生效中', base_hint)
						item.tooltip = '✓ 状态：当前生效中（' .. reason .. '）\n' .. base_tooltip
					else
						item.standby = true
						item.icon = 'schedule'
						item.hint = format_hint('待机', base_hint)
						item.tooltip = '⚠ 状态：已勾选但当前待机（' .. reason .. '）\n' .. base_tooltip
					end
				else
					if status == 'standby' and ctx.has_video and reason ~= '' then
						item.muted = true
						item.tooltip = '⚠ 提示：' .. reason .. '；此时勾选将进入待机\n' .. base_tooltip
					end
				end
			end
		end
		if item.items then update_menu_item_states(item.items, vf_value, shader_paths, ctx) end
	end
end

function M.refresh_user_menu_states(items)
	local vf_value = mp.get_property('vf') or ''
	local shader_paths = get_shader_paths()
	local ctx = get_playback_context(shader_paths)
	update_menu_item_states(items, vf_value, shader_paths, ctx)
end

local function shader_sort_order(path)
	local spec = get_shader_spec(path)
	return spec and spec.order or 30
end

local function sort_shader_chain(list)
	local indexed = {}
	for i, p in ipairs(list) do
		indexed[i] = {path = p, idx = i, order = shader_sort_order(p)}
	end
	table.sort(indexed, function(a, b)
		if a.order ~= b.order then return a.order < b.order end
		return a.idx < b.idx
	end)
	local out = {}
	for i, entry in ipairs(indexed) do out[i] = entry.path end
	return out
end

function M.toggle_shader(target_path)
	if type(target_path) ~= 'string' or target_path == '' then return end
	local spec = get_shader_spec(target_path)
	local label = spec and spec.label or basename(target_path)
	local current = get_shader_paths()

	local exists_idx = nil
	for i, p in ipairs(current) do
		if shader_path_matches(p, target_path) then
			exists_idx = i
			break
		end
	end

	if exists_idx then
		table.remove(current, exists_idx)
		mp.set_property_native('glsl-shaders', current)
		mp.osd_message('已关闭着色器：' .. label, 2.2)
		return
	end

	local replaced_labels = {}
	local next_list = {}
	for _, p in ipairs(current) do
		local p_spec = get_shader_spec(p)
		if spec and spec.group == 'upscale' and p_spec and p_spec.group == 'upscale' then
			replaced_labels[#replaced_labels + 1] = p_spec.label
		else
			next_list[#next_list + 1] = p
		end
	end
	next_list[#next_list + 1] = target_path
	next_list = sort_shader_chain(next_list)

	mp.set_property_native('glsl-shaders', next_list)

	local ctx = get_playback_context(next_list)
	local status, reason = evaluate_shader(spec, true, ctx, false)

	local header
	if #replaced_labels > 0 then
		header = '已切换超分：' .. table.concat(replaced_labels, ' / ') .. ' → ' .. label
	else
		header = '已开启着色器：' .. label
	end

	local lines = {header}
	if not ctx.has_video then
		lines[#lines + 1] = '已加入着色器列表，播放视频且满足条件时自动生效'
	elseif status == 'running' then
		lines[1] = header .. '（' .. reason .. '，已生效）'
	else
		lines[#lines + 1] = '当前待机：' .. reason
	end

	-- 检查是否同时开启了两个锐化着色器
	if spec and spec.group == 'sharpen' then
		local sharpen_count = 0
		for _, p in ipairs(next_list) do
			local ps = get_shader_spec(p)
			if ps and ps.group == 'sharpen' then sharpen_count = sharpen_count + 1 end
		end
		if sharpen_count >= 2 then
			lines[#lines + 1] = '提示：已同时启用两个锐化着色器，画面可能偏锐'
		end
	end

	mp.osd_message(table.concat(lines, '\n'), #lines > 1 and 3.5 or 2.4)
end

function M.clear_shaders()
	mp.set_property_native('glsl-shaders', {})
	mp.osd_message('已清空全部着色器', 2)
end

function M.set_vf(vf_name)
	if type(vf_name) ~= 'string' or vf_name == '' then return end
	local key = basename(vf_name)
	local spec = get_vf_spec(key)
	local label = spec and spec.label or key
	local current_vf = mp.get_property('vf') or ''

	-- 再次点击当前已启用的 VF 滤镜直接关闭
	if current_vf:find(key, 1, true) then
		mp.command('no-osd vf clr ""')
		mp.osd_message('已关闭 VF 滤镜：' .. label, 2.2)
		return
	end

	local ctx = get_playback_context(get_shader_paths())
	local blocked, block_reason, note = evaluate_vf(spec, ctx)
	if blocked then
		mp.osd_message('未启用 ' .. label .. '：' .. block_reason, 3.5)
		return
	end

	mp.command('no-osd vf set vapoursynth="~~/vs/' .. key .. '"')

	local lines = {'已启用 VF 滤镜：' .. label}
	if note then
		lines[#lines + 1] = '提示：' .. note
	end
	if spec and spec.requires_nv_dlc and not has_engine_in_dir(spec.engine_dir or '') then
		lines[#lines + 1] = '首次使用需编译 TensorRT 引擎（约 1~3 分钟，画面暂停属正常）'
		mp.osd_message(table.concat(lines, '\n'), 5.0)
		return
	end
	mp.osd_message(table.concat(lines, '\n'), #lines > 1 and 3.5 or 2.5)
end

function M.clear_vf()
	mp.command('no-osd vf clr ""')
	mp.osd_message('已清空全部 VF 滤镜', 2)
end

return M
