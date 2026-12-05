-- proxy_router.lua —— 按域名自动分流代理。
--
-- 设计目标：
--   1. 不在 mpv.conf 或 mpv-handler 中写死全局代理，避免 B 站等国内站点在未开启
--      Clash Verge 时被失效代理端口拦截。
--   2. 在 on_load (priority 2，早于 ytdl_hook 的 10 和播放列表钩子) 中按目标域名
--      动态开启/关闭 http-proxy 与 ytdl-raw-options 的 proxy：
--      - 命中代理域名（YouTube 等）：同时开启 http-proxy 与 ytdl-raw-options.proxy，
--        确保 yt-dlp 解析和 FFmpeg 视频流拉取（即使未开 TUN 模式）都走代理。
--      - 其他站点（B 站 / bilivideo / b23.tv / 国内站点 / 本地文件）：强制直连。
--   3. 对本地回环代理端口做非阻塞快速探测（最多 100ms），若打开 YouTube 等代理
--      站点时 Clash 未运行，则在 OSD 给出明确提示。

local mp = require 'mp'
local msg = require 'mp.msg'
local options = require 'mp.options'

local opts = {
    proxy = 'http://127.0.0.1:10809',
    domains = table.concat({
        'youtube.com',
        'youtu.be',
        'googlevideo.com',
        'ytimg.com',
        'ggpht.com',
        'twitch.tv',
        'ttvnw.net',
        'twitter.com',
        'x.com',
        'twimg.com',
        'nicovideo.jp',
        'vimeo.com',
        'dailymotion.com',
        'google.com',
        'googleapis.com',
    }, ','),
    warn_unreachable = true,
}

options.read_options(opts, 'proxy_router')

local function trim(value)
    return (tostring(value or ''):gsub('^%s+', ''):gsub('%s+$', ''))
end

local function parse_domains(csv)
    local list = {}
    for entry in tostring(csv or ''):gmatch('[^,;]+') do
        local host = trim(entry):lower():gsub('^%.+', '')
        if host ~= '' then
            list[#list + 1] = host
        end
    end
    return list
end

local proxy_domains = parse_domains(opts.domains)

local function host_matches(host)
    if not host or host == '' then return false end
    host = host:lower()
    for _, domain in ipairs(proxy_domains) do
        if host == domain or host:sub(-(#domain + 1)) == ('.' .. domain) then
            return true
        end
    end
    return false
end

local function extract_hosts(url)
    local hosts = {}
    if type(url) ~= 'string' or url == '' then return hosts end
    local value = trim(url)
    if value:match('^ytdl://') then
        value = value:sub(8)
    end
    if value:match('^edl://') then
        for embedded in value:gmatch('https?://[^,;%%%s]+') do
            local host = embedded:match('^https?://([^/:?#]+)')
            if host then hosts[#hosts + 1] = host:lower() end
        end
        return hosts
    end
    local host = value:match('^%a[%w+.-]*://([^/:?#]+)')
    if host then
        -- Strip optional userinfo@ prefix.
        host = host:gsub('^.-@', '')
        hosts[#hosts + 1] = host:lower()
    end
    return hosts
end

local function url_needs_proxy(url)
    for _, host in ipairs(extract_hosts(url)) do
        if host_matches(host) then
            return true, host
        end
    end
    return false, nil
end

local function parse_proxy_host_port(proxy_url)
    local authority = tostring(proxy_url or ''):match('^%a[%w+.-]*://([^/?#]+)')
    if not authority then return nil, nil end
    authority = authority:gsub('^.-@', '')
    local host, port = authority:match('^([^:]+):(%d+)$')
    if not host or not port then return nil, nil end
    return host:lower(), tonumber(port)
end

-- Non-blocking loopback TCP probe on Windows (~1ms when open, <=100ms when closed).
local check_tcp_open = (function()
    if mp.get_property_native('platform') ~= 'windows' then return nil end
    local ok, ffi = pcall(require, 'ffi')
    if not ok then return nil end
    local declared = pcall(ffi.cdef, [[
        typedef uintptr_t MPV_PR_SOCKET;
        typedef unsigned short MPV_PR_u_short;
        typedef unsigned long MPV_PR_u_long;
        typedef struct {
            unsigned short wVersion;
            unsigned short wHighVersion;
            unsigned short iMaxSockets;
            unsigned short iMaxUdpDg;
            char* lpVendorInfo;
            char szDescription[257];
            char szSystemStatus[129];
        } MPV_PR_WSADATA;
        typedef struct {
            short sin_family;
            MPV_PR_u_short sin_port;
            unsigned int sin_addr;
            char sin_zero[8];
        } MPV_PR_SOCKADDR_IN;
        typedef struct {
            unsigned int fd_count;
            MPV_PR_SOCKET fd_array[64];
        } MPV_PR_FD_SET;
        typedef struct {
            long tv_sec;
            long tv_usec;
        } MPV_PR_TIMEVAL;
        int __stdcall WSAStartup(unsigned short wVersionRequested, MPV_PR_WSADATA* lpWSAData);
        MPV_PR_SOCKET __stdcall socket(int af, int type, int protocol);
        int __stdcall ioctlsocket(MPV_PR_SOCKET s, long cmd, MPV_PR_u_long* argp);
        int __stdcall connect(MPV_PR_SOCKET s, const void* name, int namelen);
        int __stdcall select(int nfds, MPV_PR_FD_SET* readfds, MPV_PR_FD_SET* writefds, MPV_PR_FD_SET* exceptfds, const MPV_PR_TIMEVAL* timeout);
        int __stdcall getsockopt(MPV_PR_SOCKET s, int level, int optname, char* optval, int* optlen);
        int __stdcall closesocket(MPV_PR_SOCKET s);
        MPV_PR_u_short __stdcall htons(MPV_PR_u_short hostshort);
        unsigned int __stdcall inet_addr(const char* cp);
        int __stdcall WSAGetLastError(void);
    ]])
    if not declared then return nil end
    local loaded, ws2 = pcall(ffi.load, 'ws2_32')
    if not loaded then return nil end
    local wsa = ffi.new('MPV_PR_WSADATA')
    ws2.WSAStartup(0x0202, wsa)

    local INVALID_SOCKET = ffi.cast('MPV_PR_SOCKET', -1)
    local AF_INET, SOCK_STREAM, IPPROTO_TCP = 2, 1, 6
    local FIONBIO = -2147195266 -- 0x8004667E
    local WSAEWOULDBLOCK = 10035
    local SOL_SOCKET, SO_ERROR = 0xFFFF, 0x1007

    return function(host, port)
        local ip = (host == 'localhost') and '127.0.0.1' or host
        if not ip:match('^%d+%.%d+%.%d+%.%d+$') then return true end
        local sock = ws2.socket(AF_INET, SOCK_STREAM, IPPROTO_TCP)
        if sock == INVALID_SOCKET then return true end

        local nonblock = ffi.new('MPV_PR_u_long[1]', 1)
        ws2.ioctlsocket(sock, FIONBIO, nonblock)

        local addr = ffi.new('MPV_PR_SOCKADDR_IN')
        addr.sin_family = AF_INET
        addr.sin_port = ws2.htons(port)
        addr.sin_addr = ws2.inet_addr(ip)

        local rc = ws2.connect(sock, addr, ffi.sizeof(addr))
        local open = false
        if rc == 0 then
            open = true
        elseif ws2.WSAGetLastError() == WSAEWOULDBLOCK then
            local wfds = ffi.new('MPV_PR_FD_SET')
            wfds.fd_count = 1
            wfds.fd_array[0] = sock
            local tv = ffi.new('MPV_PR_TIMEVAL')
            tv.tv_sec = 0
            tv.tv_usec = 100000 -- 100ms
            if ws2.select(0, nil, wfds, nil, tv) > 0 then
                local so_err = ffi.new('int[1]', -1)
                local optlen = ffi.new('int[1]', ffi.sizeof(so_err))
                if ws2.getsockopt(sock, SOL_SOCKET, SO_ERROR, ffi.cast('char*', so_err), optlen) == 0 and so_err[0] == 0 then
                    open = true
                end
            end
        end
        ws2.closesocket(sock)
        return open
    end
end)()

local function set_ytdl_proxy(proxy_value)
    local raw = mp.get_property_native('ytdl-raw-options')
    local updated = {}
    if type(raw) == 'table' then
        for k, v in pairs(raw) do
            if k ~= 'proxy' then
                updated[k] = v
            end
        end
    end
    if proxy_value and proxy_value ~= '' then
        updated['proxy'] = proxy_value
    end
    mp.set_property_native('ytdl-raw-options', updated)
end

local last_warn_at = -100

local function apply_route(url, source_tag)
    local proxy = trim(opts.proxy)
    local matched, host = url_needs_proxy(url)
    if matched and proxy ~= '' then
        mp.set_property('http-proxy', proxy)
        set_ytdl_proxy(proxy)
        msg.verbose(string.format('[proxy_router] (%s) %s -> proxy %s', source_tag, tostring(host), proxy))
        local now = mp.get_time()
        if opts.warn_unreachable and check_tcp_open and (now - last_warn_at) >= 2.0 then
            local phost, pport = parse_proxy_host_port(proxy)
            if phost and pport and (phost == '127.0.0.1' or phost == 'localhost') then
                if not check_tcp_open(phost, pport) then
                    last_warn_at = now
                    mp.osd_message(string.format('该站点需要代理，但未检测到代理端口 %s:%d（请先启动 Clash）', phost, pport), 5)
                    msg.warn(string.format('[proxy_router] proxy %s:%d unreachable for %s', phost, pport, tostring(host)))
                end
            end
        end
    else
        mp.set_property('http-proxy', '')
        set_ytdl_proxy(nil)
        msg.verbose(string.format('[proxy_router] (%s) direct: %s', source_tag, tostring(url or '')))
    end
end

-- Expose configured proxy/domains for helper scripts (e.g. Google Translate, YouTube title refresh).
local function publish_config()
    mp.set_property_native('user-data/proxy_router/proxy', trim(opts.proxy))
    mp.set_property_native('user-data/proxy_router/domains', trim(opts.domains))
end

publish_config()

local function route_current(tag)
    local target = mp.get_property('stream-open-filename')
    if not target or target == '' then
        target = mp.get_property('path')
    end
    apply_route(target, tag)
end

-- Priority 2: after web_source_context (1), before bilibili_playlist (5/9) and ytdl_hook (10).
mp.add_hook('on_load', 2, function() route_current('on_load') end)
mp.add_hook('on_load_fail', 2, function() route_current('on_load_fail') end)
mp.register_event('start-file', function() route_current('start-file') end)
