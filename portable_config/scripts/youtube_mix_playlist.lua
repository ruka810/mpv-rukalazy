local mp = require 'mp'

-- YouTube's RD playlists are generated radios.  yt-dlp follows their
-- continuations indefinitely, while the YouTube page exposes the first 25
-- recommendations as the current radio queue.
local RADIO_QUEUE_SIZE = '25'
local restore_state = nil

local function is_youtube_radio(url)
    if type(url) ~= 'string' then return false end
    local host = url:match('^https?://([^/%?]+)')
    if not host or not (host:find('youtube%.com', 1, false) or host:find('youtu%.be', 1, false)) then
        return false
    end
    local list_id = url:match('[?&]list=([^&]+)')
    return list_id ~= nil and list_id:match('^RD') ~= nil
end

local function source_url()
    return mp.get_property('stream-open-filename') or mp.get_property('path') or ''
end

local function restore_radio_options()
    if not restore_state then return end
    local options = mp.get_property_native('ytdl-raw-options') or {}
    options['playlist-end'] = restore_state.playlist_end
    mp.set_property_native('ytdl-raw-options', options)
    restore_state = nil
end

local function arm_radio_queue()
    if not is_youtube_radio(source_url()) then return end
    restore_radio_options()
    local options = mp.get_property_native('ytdl-raw-options') or {}
    restore_state = { playlist_end = options['playlist-end'] }
    options['playlist-end'] = RADIO_QUEUE_SIZE
    mp.msg.info('YouTube radio: importing the 25-item page queue')
    mp.set_property_native('ytdl-raw-options', options)
end

-- This runs immediately before ytdl_hook.  Only YouTube RD radio URLs modify
-- playlist-end, and the previous option value is restored immediately after.
mp.add_hook('on_load', 9, arm_radio_queue)
mp.add_hook('on_load', 11, restore_radio_options)
mp.add_hook('on_load_fail', 9, arm_radio_queue)
mp.add_hook('on_load_fail', 11, restore_radio_options)
mp.register_event('file-loaded', restore_radio_options)
mp.register_event('end-file', restore_radio_options)
mp.register_event('shutdown', restore_radio_options)
