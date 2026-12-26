-- ==============================================================================
-- mpv-stbx v1.0 (Statebox Core for mpv)
-- Massively expanded, optimized, and rewritten by Aimad-LQ
-- Property persistence logic based on mpv-persist-properties by d87
-- Licensed under the MIT License
-- ==============================================================================

-- ==============================================================================
-- Public API Reference
-- ------------------------------------------------------------------------------
-- Script Messages (input.conf / uosc / inter-script):
--   Mode / Profile : toggle-mode, statebox-toggle-mode, statebox-lock-mode,
--                    statebox-unlock-mode (legacy: saver-lock, saver-unlock)
--   Playlist/Sort  : statebox-sort, toggle-auto-sort, statebox-auto-sort <yes|no>,
--                    statebox-skip-sort, statebox-lock-playlist,
--                    statebox-unlock-playlist, statebox-pin-item <path>,
--                    statebox-clear-pins, statebox-opened-playlist <path>
--   Save Playlist  : save-playlist / statebox-save-playlist [dir] [name],
--                    save-playlist-custom / statebox-save-playlist-custom
--   Playback/State : statebox-stop, statebox-resume, toggle-auto-next,
--                    toggle-smart-pause, toggle-panscan, set <prop> <yes|no>
--   Bookmarks/BG   : add-bookmark, set_bg <color|name>
--   Color & Quality: color-quality, color-adjust <prop> <delta>,
--                    color-reset <prop>, color-reset-all
--   Undo / Redo    : undo, redo
--   Source API     : stbx-set-source <url>, stbx-clear-source
--
-- Key Bindings (script-binding mpv_stbx/<name>):
--   save-bookmark (alt+b), save-bookmark-merge (ctrl+alt+b),
--   remove-bookmark-menu (alt+r), toggle_bg (ctrl+shift+b), open_bg_menu,
--   color-quality, undo, redo,
--   perfect-forward-step (.), perfect-backward-step (,),
--   save-playlist (CTRL+p), save-playlist-custom (ctrl+alt+p)
--
-- User-Data Properties:
--   user-data/stbx/version (current mpv-stbx script version)
--   user-data/stbx/active-source (generic active source URL for local proxies/streams)
--   user-data/statebox/saved-playlist-active (yes|no)
--   user-data/statebox/playlist-locked (bool, external lock flag)
-- ==============================================================================

-- ==============================================================================
-- Options & Configuration
-- ==============================================================================
local mp = require("mp")
local utils = require("mp.utils")
local msg = require("mp.msg")
local opt = require("mp.options")

local SCRIPT_VERSION = "1.0"
mp.set_property("user-data/stbx/version", SCRIPT_VERSION)
mp.commandv("script-message", "stbx-version", SCRIPT_VERSION)

-- standard functions
local t_insert = table.insert
local t_remove = table.remove
local t_sort = table.sort
local t_concat = table.concat
local s_lower = string.lower
local s_match = string.match
local s_format = string.format
local m_floor = math.floor
local m_max = math.max
local m_abs = math.abs

local o = {
    properties = "",
    global_properties = "",
    save_history = "no",
    output_path = "~~/",
    playlists_dir = "~/Videos/mpv Playlist",
    prefer_video_dir = "no",
    excluded_folders = "",
    auto_next = "yes",
    auto_restart = "no",
    smart_pause = "no",
    quick_bookmarks = "no",
    custom_backgrounds = "",
    step_delay = 0.08,
    panscan_active = "no",

    -- Generic Profile / Mode Settings
    msg_mode_on = "Native/RAW Mode",
    msg_mode_off = "Standard Mode",
    show_mode_osd = "yes",
    mode_profile = "",

    -- Smart Watch-Later Options
    wl_min_length = 60,
    wl_thresh_end = 120,
    wl_thresh_start = 30,

    -- Performance & Safeguards
    sort_batch_size = 50,
    sort_step_interval = 10,
    smart_watch_later = "yes",

    -- Integrated Modules
    enable_color_menu = "yes",
    enable_undo_redo = "yes",
    keyboard_layout = "ar",
}

opt.read_options(o, "mpv-stbx")

-- [Optimization: Pre-parse excluded folders once at startup]
local excl_folders_parsed = {}
if o.excluded_folders and o.excluded_folders ~= "" then
    for folder in string.gmatch(o.excluded_folders, "([^,]+)") do
        t_insert(excl_folders_parsed, s_lower(s_match(folder, "^%s*(.-)%s*$")))
    end
end

-- ==============================================================================
-- Event Dispatcher
-- ==============================================================================
local file_loaded_callbacks = {}
local function register_on_file_loaded(fn)
    t_insert(file_loaded_callbacks, fn)
end

mp.register_event("file-loaded", function()
    for _, fn in ipairs(file_loaded_callbacks) do
        fn()
    end
end)

-- ==============================================================================
-- Master PID Lock
-- ==============================================================================
local my_pid = mp.get_property_native("pid") or math.random(1000, 9999)
local temp_dir = os.getenv("TEMP") or os.getenv("TMP") or os.getenv("TMPDIR") or "/tmp"
local lock_path = utils.join_path(temp_dir, "mpv_master.lock")
local is_master = false

local is_windows_os = os.getenv("windir") ~= nil or os.getenv("WINDIR") ~= nil

-- Zero-subprocess FFI PID checker for LuaJIT (Windows, Linux, macOS), with fallback for non-JIT Lua 5.1/5.2 builds
local ffi_check_pid_alive = nil
do
    local ok, ffi_mod = pcall(require, "ffi")
    if ok and ffi_mod then
        if is_windows_os then
            local def_ok, kernel32 = pcall(function()
                ffi_mod.cdef([[
                    void* OpenProcess(unsigned long dwDesiredAccess, int bInheritHandle, unsigned long dwProcessId);
                    int GetExitCodeProcess(void* hProcess, unsigned long* lpExitCode);
                    int QueryFullProcessImageNameW(void* hProcess, unsigned long dwFlags, uint16_t* lpExeName, unsigned long* lpdwSize);
                    int CloseHandle(void* hObject);
                ]])
                return ffi_mod.load("kernel32")
            end)
            if def_ok and kernel32 then
                local exit_code_buf = ffi_mod.new("unsigned long[1]")
                local path_len_buf = ffi_mod.new("unsigned long[1]")
                local path_wbuf = ffi_mod.new("uint16_t[512]")
                local s_char = string.char
                ffi_check_pid_alive = function(pid)
                    local h = kernel32.OpenProcess(0x1000, 0, pid)
                    if h == nil then
                        return false
                    end
                    local alive = false
                    if kernel32.GetExitCodeProcess(h, exit_code_buf) ~= 0 and exit_code_buf[0] == 259 then
                        path_len_buf[0] = 512
                        if kernel32.QueryFullProcessImageNameW(h, 0, path_wbuf, path_len_buf) ~= 0 then
                            local n = tonumber(path_len_buf[0]) or 0
                            local start_idx = 0
                            for i = n - 1, 0, -1 do
                                local c = path_wbuf[i]
                                if c == 92 or c == 47 then
                                    start_idx = i + 1
                                    break
                                end
                            end
                            local chars = {}
                            for i = start_idx, n - 1 do
                                local c = path_wbuf[i]
                                chars[#chars + 1] = (c > 0 and c < 128) and s_char(c) or "_"
                            end
                            alive = s_lower(t_concat(chars)):find("mpv", 1, true) ~= nil
                        else
                            alive = true
                        end
                    end
                    kernel32.CloseHandle(h)
                    return alive
                end
            end
        else
            local def_ok = pcall(function()
                ffi_mod.cdef([[
                    int kill(int pid, int sig);
                ]])
            end)
            if def_ok then
                ffi_check_pid_alive = function(pid)
                    return ffi_mod.C.kill(pid, 0) == 0
                end
            end
        end
    end
end

local function force_take_lock()
    local wf = io.open(lock_path, "w+")
    if wf then
        wf:write(tostring(my_pid))
        wf:close()
        is_master = true
    else
        is_master = false
    end
end

local function init_independent_lock()
    local rf = io.open(lock_path, "r")
    if rf then
        local locked_pid = tonumber(rf:read("*all"))
        rf:close()

        if not locked_pid then
            force_take_lock()
        elseif locked_pid == my_pid then
            is_master = true
        elseif ffi_check_pid_alive then
            if ffi_check_pid_alive(locked_pid) then
                is_master = false
            else
                force_take_lock()
            end
        else
            local args = is_windows_os and { "tasklist", "/FI", "PID eq " .. locked_pid }
                or { "kill", "-0", tostring(locked_pid) }

            mp.command_native_async(
                { name = "subprocess", capture_stdout = true, playback_only = false, args = args },
                function(success, res)
                    local is_running = false
                    if success and res and res.status == 0 then
                        if is_windows_os then
                            local out_low = (res.stdout or ""):lower()
                            is_running = out_low:find("mpv", 1, true) ~= nil
                                and res.stdout:match("%f[%d]" .. tostring(locked_pid) .. "%f[%D]") ~= nil
                        else
                            is_running = true
                        end
                    end

                    if not is_running then
                        force_take_lock()
                    else
                        is_master = false
                    end
                end
            )
        end
        return
    end
    force_take_lock()
end

init_independent_lock()

mp.observe_property("focused", "bool", function(_, is_focused)
    if is_focused and not is_master then
        init_independent_lock()
    end
end)

-- ==============================================================================
-- File Paths & Storage
-- ==============================================================================
local function get_full_path(filename)
    local path = mp.command_native({ "expand-path", o.output_path })
    return utils.join_path(path, filename)
end

local function get_state_path(filename)
    local state_dir = mp.command_native({ "expand-path", "~~state/" })
        or mp.command_native({ "expand-path", o.output_path })
    local new_path = utils.join_path(state_dir, filename)
    local old_path = get_full_path(filename)
    if old_path ~= new_path and utils.file_info(old_path) then
        if not utils.file_info(new_path) then
            os.rename(old_path, new_path)
        else
            os.remove(old_path)
        end
    end
    return new_path
end

local settings_file = get_full_path("stbx_properties.json")
local history_file = get_state_path("stbx_history.json")
get_state_path("memo-history.log")

local function load_json(file)
    local f = io.open(file, "r")
    if not f then
        return nil
    end
    local content = f:read("*all")
    f:close()
    if not content or content == "" then
        return nil
    end
    local success, result = pcall(utils.parse_json, content)
    return success and result or nil
end

local function save_ordered_json(file, properties_list, data)
    if not is_master then
        return
    end
    local tmp_file = file .. ".tmp"
    local f = io.open(tmp_file, "w+")
    if f then
        local lines = { "{" }
        local first = true

        for _, name in ipairs(properties_list) do
            if data[name] ~= nil then
                if not first then
                    lines[#lines] = lines[#lines] .. ","
                end
                t_insert(lines, s_format('  "%s": %s', name, utils.format_json(data[name])))
                first = false
            end
        end

        local prop_set = {}
        for _, name in ipairs(properties_list) do
            prop_set[name] = true
        end

        for k, v in pairs(data) do
            if not prop_set[k] then
                if not first then
                    lines[#lines] = lines[#lines] .. ","
                end
                t_insert(lines, s_format('  "%s": %s', k, utils.format_json(v)))
                first = false
            end
        end

        t_insert(lines, "}")
        f:write(table.concat(lines, "\n"))
        f:close()
        os.remove(file)
        os.rename(tmp_file, file)
    else
        msg.error("Could not write to: " .. tmp_file)
    end
end

-- ==============================================================================
-- History & Resume
-- ==============================================================================
local global_settings = load_json(settings_file) or {}
local cached_history = nil

local function get_cached_history()
    if not cached_history then
        cached_history = load_json(history_file) or {}
    end
    return cached_history
end

local function save_history_json(file, data)
    cached_history = data
    local tmp_file = file .. "." .. tostring(my_pid) .. ".tmp"
    local f = io.open(tmp_file, "w+")
    if f then
        f:write(utils.format_json(data))
        f:close()
        os.remove(file)
        os.rename(tmp_file, file)
    end
end

local tracked_properties = {}
local is_stopped_manually = false
local is_playlist_busy = nil
local active_saved_playlist_file = nil

local function set_saved_playlist_active(pl_path)
    active_saved_playlist_file = (pl_path and pl_path ~= "") and pl_path or nil
    mp.set_property("user-data/statebox/saved-playlist-active", active_saved_playlist_file and "yes" or "no")
end

local valid_exts = {}
local valid_exts_initialized = false

local function init_valid_exts()
    if valid_exts_initialized then
        return
    end
    local types = { "video-exts", "audio-exts", "image-exts" }
    for _, t in ipairs(types) do
        local ext_list = mp.get_property_native("options/" .. t)
        if type(ext_list) == "table" then
            for _, ext in ipairs(ext_list) do
                valid_exts[s_lower(ext)] = true
            end
        elseif type(ext_list) == "string" then
            for ext in string.gmatch(ext_list, "([^,]+)") do
                valid_exts[s_lower(s_match(ext, "^%s*(.-)%s*$"))] = true
            end
        end
    end
    valid_exts["m3u"] = true
    valid_exts["m3u8"] = true
    valid_exts_initialized = true
end

local function is_valid_playlist_entry(filename)
    if not filename or filename == "" then
        return false
    end
    local lower = s_lower(filename)
    if
        filename:find("://")
        or filename:find("magnet:%?")
        or lower:find("%.torrent$")
        or lower:find("%.torrent%?")
        or lower:find("%.url$")
        or lower:find("%.website$")
        or lower:find("%.webloc$")
        or lower:find("%.desktop$")
        or filename:find("^archive://")
    then
        return true
    end
    init_valid_exts()
    local ext = s_match(filename, "^.+%.([^%.]+)$")
    return ext ~= nil and valid_exts[s_lower(ext)] == true
end

local function extract_magnet_dn(str)
    if not str or not str:find("magnet:%?") then
        return nil
    end
    local dn = str:match("[?&]dn=([^&]+)")
    if not dn then
        return nil
    end
    dn = dn:gsub("+", " "):gsub("%%(%x%x)", function(h)
        return string.char(tonumber(h, 16))
    end)
    return dn
end

local function get_clean_magnet_or_filename(str, item_title)
    if item_title and item_title ~= "" then
        local clean_t = item_title:gsub("^%[Playlist%]%s*", ""):gsub("^🧲%s*", "")
        if clean_t ~= "" and not clean_t:find("^https?://") and not clean_t:match("^%d+$") then
            return clean_t
        end
    end
    if not str then
        return "Playlist"
    end
    local dn = extract_magnet_dn(str)
    if dn then
        return dn
    end
    local _, fname = utils.split_path(str)
    return (fname and fname ~= "") and fname or str
end

local function update_playing_media_title()
    local pl = mp.get_property_native("playlist") or {}
    local pos = mp.get_property_number("playlist-pos", 0) or 0
    local cur_item = pl[pos + 1]
    local cur_path = mp.get_property("path", "")
    local cur_mt = mp.get_property("media-title", "")

    -- 1. If it's a web link (YouTube / HTTP) and not a local torrent stream, immediately reset forced title
    if (cur_path:find("^https?://") or cur_path:find("^ytdl://")) and not cur_path:find("127%.0%.0%.1") then
        mp.set_property("force-media-title", "")
        return
    end

    local base_title = nil
    if cur_item and cur_item.title and cur_item.title ~= "" then
        base_title = cur_item.title:gsub("^%[Playlist%]%s*", ""):gsub("^🧲%s*", "")
    elseif cur_mt and cur_mt ~= "" and not cur_mt:match("^%d+$") then
        base_title = cur_mt:gsub("^%[Playlist%]%s*", ""):gsub("^🧲%s*", "")
    elseif cur_path and cur_path ~= "" and not cur_path:find("127%.0%.0%.1") then
        base_title = get_clean_magnet_or_filename(cur_path, nil)
    end

    -- Only force title for raw numeric torrent streams (e.g. '0'); otherwise let mpv show natural titles
    if cur_mt:match("^%d+$") and base_title and base_title ~= "" then
        mp.set_property("force-media-title", base_title)
    else
        mp.set_property("force-media-title", "")
    end
end

local function refresh_playlist_magnet_titles()
    mp.add_timeout(0.15, function()
        local pl = mp.get_property_native("playlist") or {}
        for i, item in ipairs(pl) do
            if item.filename and item.filename:find("magnet:%?") and (not item.title or item.title == "") then
                local clean_name = get_clean_magnet_or_filename(item.filename, nil)
                pcall(function()
                    mp.set_property("playlist/" .. (i - 1) .. "/title", "🧲 " .. clean_name)
                end)
            end
        end
    end)
end

local function normalize_media_url(str)
    if not str or str == "" then
        return str
    end
    local clean = str:gsub("^[\"']+", ""):gsub("[\"']+$", "")
    return clean:match("(magnet:%?.*)") or clean
end

local function is_local_stream_url(url)
    if not url or url == "" then
        return false
    end
    return url:find("127%.0%.0%.1") ~= nil or url:find("://localhost[:/]") ~= nil
end

local registered_active_source = nil

-- Public generic API: any external script can announce or clear its active source URL
mp.register_script_message("stbx-set-source", function(src)
    registered_active_source = (src and src ~= "") and src or nil
    mp.set_property("user-data/stbx/active-source", registered_active_source or "")
end)

mp.register_script_message("stbx-clear-source", function()
    registered_active_source = nil
    mp.set_property("user-data/stbx/active-source", "")
end)

-- Generic source resolver: works with any proxy/torrent script or plain local HTTP/playlist URL
local function get_active_external_source()
    if registered_active_source and registered_active_source ~= "" then
        return registered_active_source
    end

    local stbx_src = mp.get_property_native("user-data/stbx/active-source")
    if type(stbx_src) == "string" and stbx_src ~= "" then
        return stbx_src
    end

    local udata = mp.get_property_native("user-data")
    if type(udata) == "table" then
        for _, ns in pairs(udata) do
            if type(ns) == "table" and type(ns["active-source"]) == "string" and ns["active-source"] ~= "" then
                return ns["active-source"]
            end
        end
    end

    return nil
end

local function resolve_stream_source(raw_url)
    if not raw_url or raw_url == "" then
        return nil
    end
    if is_local_stream_url(raw_url) then
        local ext_src = get_active_external_source()
        if ext_src and ext_src ~= "" then
            return normalize_media_url(ext_src)
        end
    end
    return normalize_media_url(raw_url)
end

local function collect_resolvable_playlist_items()
    local pl = mp.get_property_native("playlist") or {}
    if #pl == 0 then
        return {}
    end

    local proxy_source_counts = {}
    for _, item in ipairs(pl) do
        local fn = item.filename or ""
        if fn ~= "" and is_local_stream_url(fn) then
            local real_url = resolve_stream_source(fn)
            if real_url and real_url ~= "" then
                proxy_source_counts[real_url] = (proxy_source_counts[real_url] or 0) + 1
            end
        end
    end

    local resolved = {}
    local seen_proxy_sources = {}
    local cur_media_title = mp.get_property("media-title")
    for _, item in ipairs(pl) do
        local fn = item.filename or ""
        if fn ~= "" and is_valid_playlist_entry(fn) then
            local is_proxy = is_local_stream_url(fn)
            local eff_title = item.title
            if (not eff_title or eff_title == "") and item.current and cur_media_title and cur_media_title ~= "" then
                eff_title = cur_media_title
            end
            local real_url = resolve_stream_source(fn)
            if real_url and real_url ~= "" then
                if is_proxy and (proxy_source_counts[real_url] or 0) > 1 then
                    if not seen_proxy_sources[real_url] then
                        seen_proxy_sources[real_url] = true
                        local title = get_clean_magnet_or_filename(real_url, nil)
                        t_insert(resolved, { url = real_url, title = title })
                    end
                else
                    local title = get_clean_magnet_or_filename(real_url, eff_title)
                    t_insert(resolved, { url = real_url, title = title })
                end
            end
        end
    end
    return resolved
end

local last_tracked_time_pos = 0
local last_tracked_duration = 0
local session_last_saved_path = nil
local pending_history_save = false

local function save_history(is_idle)
    if o.save_history ~= "yes" then
        return
    end
    if is_playlist_busy and is_playlist_busy() then
        pending_history_save = true
        return
    end
    pending_history_save = false
    local path = mp.get_property("path")

    local history = get_cached_history()

    if path then
        local save_path = resolve_stream_source(path)

        if save_path then
            session_last_saved_path = save_path
            history.last_file = save_path
            history.is_url = save_path:find("://") ~= nil or save_path:find("magnet:%?") ~= nil
            local cur_pos = mp.get_property_number("time-pos") or last_tracked_time_pos or 0
            local cur_dur = mp.get_property_number("duration") or last_tracked_duration or 0
            local t_start = tonumber(o.wl_thresh_start) or 30
            local t_end = tonumber(o.wl_thresh_end) or 120
            if cur_pos > t_start and (cur_dur <= 0 or (cur_dur - cur_pos) > t_end) then
                history.time_pos = cur_pos
            else
                history.time_pos = 0
            end
        end
    end
    history.was_idle = is_idle or false

    -- Clean single-link history: only store active playing file or active playlist file link (.m3u8), never ad-hoc multi-item queue
    history.queue = nil
    if
        active_saved_playlist_file
        and (active_saved_playlist_file:find("://") or utils.file_info(active_saved_playlist_file))
    then
        history.saved_playlist_file = active_saved_playlist_file
        history.playlist_pos = mp.get_property_number("playlist-pos", 0)
    else
        history.saved_playlist_file = nil
        history.playlist_pos = nil
    end

    save_history_json(history_file, history)
end

local is_resuming = false
local pending_resume_time_pos = nil

local function load_saved_playlist_at_pos(pl_file, target_pos)
    set_saved_playlist_active(pl_file)
    local target_pl_pos = tonumber(target_pos) or 0
    if target_pl_pos > 0 then
        local resume_pl_obs = nil
        local cleanup_timer = nil
        resume_pl_obs = function(_, count)
            if count and count > target_pl_pos then
                if cleanup_timer then
                    cleanup_timer:kill()
                end
                mp.unobserve_property(resume_pl_obs)
                mp.set_property_number("playlist-pos", target_pl_pos)
            end
        end
        cleanup_timer = mp.add_timeout(2.5, function()
            mp.unobserve_property(resume_pl_obs)
        end)
        mp.observe_property("playlist-count", "number", resume_pl_obs)
    end
    mp.commandv("loadfile", pl_file)
end

local function resolve_resume_last_file(last_file)
    if not last_file or last_file == "" then
        return nil
    end
    return resolve_stream_source(last_file)
end

local function resume_history()
    if o.save_history ~= "yes" then
        return
    end
    if mp.get_property_number("playlist-count", 0) == 0 then
        local history = load_json(history_file)
        if not history or history.was_idle then
            return
        end

        pending_resume_time_pos = (history.time_pos and tonumber(history.time_pos) and tonumber(history.time_pos) > 5)
                and tonumber(history.time_pos)
            or nil

        -- 1. If an explicit playlist file (.m3u8/.m3u) link was active, reload that playlist file directly
        if
            history.saved_playlist_file
            and (history.saved_playlist_file:find("://") or utils.file_info(history.saved_playlist_file))
        then
            is_resuming = true
            load_saved_playlist_at_pos(history.saved_playlist_file, history.playlist_pos)
            return
        else
            set_saved_playlist_active(nil)
        end

        -- 2. Otherwise load the last single media file / URL
        local target_file = resolve_resume_last_file(history.last_file)
        if target_file then
            if history.is_url or target_file:find("://") or target_file:find("magnet:%?") then
                is_resuming = true
                mp.commandv("loadfile", target_file)
                return
            end

            local info = utils.file_info(target_file)
            if info and info.is_file then
                is_resuming = true
                mp.commandv("loadfile", target_file)
            end
        end
    end
end

-- If mpv started with a file or playlist, permanently lock out history resume for this launch
local started_empty = (mp.get_property_number("playlist-count", 0) == 0 and not mp.get_property("path"))
local history_resumed = not started_empty

mp.observe_property("idle-active", "bool", function(_, idle)
    if idle and not history_resumed and started_empty then
        history_resumed = true
        mp.add_timeout(0.2, function()
            if
                mp.get_property_bool("idle-active", false)
                and mp.get_property_number("playlist-count", 0) == 0
                and not mp.get_property("path")
            then
                resume_history()
            end
        end)
    end
end)

register_on_file_loaded(function()
    if is_resuming then
        mp.set_property_bool("pause", true)
        is_resuming = false
        if pending_resume_time_pos then
            local target_t = pending_resume_time_pos
            pending_resume_time_pos = nil
            local path = mp.get_property("path", "")
            if not path:find("127%.0%.0%.1") and not path:find("magnet:%?") then
                mp.add_timeout(0.05, function()
                    local cur_t = mp.get_property_number("time-pos", 0) or 0
                    if cur_t < 5 and target_t > 5 then
                        mp.commandv("seek", tostring(target_t), "absolute", "exact")
                    end
                end)
            end
        end
    end
end)

-- ==============================================================================
-- Property Persistence
-- ==============================================================================
local folder_locked = false
local design_locked = (global_settings["design_locked"] == true)
local settings_applied = false

local is_global_prop = {}
local prop_added = {}

if o.properties and o.properties ~= "" then
    for param in string.gmatch(o.properties, "([^,]+)") do
        local p = s_match(param, "^%s*(.-)%s*$")
        if p ~= "" and not prop_added[p] then
            t_insert(tracked_properties, p)
            prop_added[p] = true
        end
    end
end

if o.global_properties and o.global_properties ~= "" then
    for param in string.gmatch(o.global_properties, "([^,]+)") do
        local p = s_match(param, "^%s*(.-)%s*$")
        if p ~= "" then
            if not prop_added[p] then
                t_insert(tracked_properties, p)
                prop_added[p] = true
            end
            is_global_prop[p] = true
        end
    end
end

local settings_save_timer = nil
local settings_dirty = false

local function flush_settings_save()
    if settings_save_timer then
        settings_save_timer:kill()
        settings_save_timer = nil
    end
    if settings_dirty then
        settings_dirty = false
        save_ordered_json(settings_file, tracked_properties, global_settings)
    end
end

local function schedule_settings_save()
    settings_dirty = true
    if settings_save_timer then
        settings_save_timer:kill()
    end
    settings_save_timer = mp.add_timeout(2.0, function()
        settings_save_timer = nil
        if settings_dirty then
            settings_dirty = false
            save_ordered_json(settings_file, tracked_properties, global_settings)
        end
    end)
end

local function update_and_save_settings()
    if not settings_applied then
        flush_settings_save()
        return
    end

    local changed = false
    local restricted_mode = folder_locked or design_locked

    for _, name in ipairs(tracked_properties) do
        if not restricted_mode or is_global_prop[name] then
            local val = mp.get_property_native(name)
            if val ~= nil then
                local old_val = global_settings[name]
                local is_diff = false
                if type(val) == "table" and type(old_val) == "table" then
                    is_diff = (utils.format_json(val) ~= utils.format_json(old_val))
                else
                    is_diff = (old_val ~= val)
                end
                if is_diff then
                    global_settings[name] = val
                    changed = true
                end
            end
        end
    end
    if changed or settings_dirty then
        if settings_save_timer then
            settings_save_timer:kill()
            settings_save_timer = nil
        end
        settings_dirty = false
        save_ordered_json(settings_file, tracked_properties, global_settings)
    end
end

local is_loading_new_file = false
mp.register_event("start-file", function()
    settings_applied = false
    is_loading_new_file = true
end)

register_on_file_loaded(function()
    is_loading_new_file = false
end)

local was_in_design_folder = false

local function show_mode_osd_msg(is_on)
    if o.show_mode_osd == "no" then
        return
    end
    local txt = is_on and o.msg_mode_on or o.msg_mode_off
    if txt and txt ~= "" then
        mp.osd_message(txt, 2)
    end
end

register_on_file_loaded(function()
    local current_path = mp.get_property("path", "") or ""
    local dir, _ = utils.split_path(current_path)
    local current_dir = s_lower(dir or current_path)
    folder_locked = false

    for _, folder in ipairs(excl_folders_parsed) do
        if current_dir:find(folder, 1, true) then
            folder_locked = true
            break
        end
    end

    if folder_locked and not was_in_design_folder then
        show_mode_osd_msg(true)
        was_in_design_folder = true
    elseif not folder_locked and was_in_design_folder then
        show_mode_osd_msg(false)
        was_in_design_folder = false
    end

    local restricted_mode = folder_locked or design_locked

    for _, name in ipairs(tracked_properties) do
        if global_settings[name] ~= nil then
            if not restricted_mode or is_global_prop[name] then
                mp.set_property_native(name, global_settings[name])
            end
        end
    end

    settings_applied = true
    save_history()
end)

mp.register_event("end-file", function(e)
    if e.reason ~= "error" and e.reason ~= "quit" then
        update_and_save_settings()
    end
end)

local seek_history_timer = nil

mp.register_event("seek", function()
    if seek_history_timer then
        seek_history_timer:kill()
    end
    seek_history_timer = mp.add_timeout(0.8, function()
        seek_history_timer = nil
        save_history(false)
    end)
end)

mp.register_event("shutdown", function()
    if seek_history_timer then
        seek_history_timer:kill()
        seek_history_timer = nil
    end
    if o.save_history == "yes" then
        local cur_path = mp.get_property("path")
        local resolved_cur = cur_path and resolve_stream_source(cur_path) or session_last_saved_path
        local history = load_json(history_file)
        if
            history
            and not history.was_idle
            and last_tracked_time_pos > 0
            and resolved_cur
            and history.last_file == resolved_cur
        then
            local t_start = tonumber(o.wl_thresh_start) or 30
            local t_end = tonumber(o.wl_thresh_end) or 120
            if
                last_tracked_time_pos > t_start
                and (last_tracked_duration <= 0 or (last_tracked_duration - last_tracked_time_pos) > t_end)
            then
                history.time_pos = last_tracked_time_pos
            else
                history.time_pos = 0
            end
            save_history_json(history_file, history)
        end
    end
    update_and_save_settings()
    if is_master then
        local rf = io.open(lock_path, "r")
        if rf then
            local locked_pid = tonumber(rf:read("*all"))
            rf:close()
            if locked_pid == my_pid then
                os.remove(lock_path)
            end
        end
    end
end)

local function set_restricted_mode(enable)
    design_locked = enable
    global_settings["design_locked"] = enable
    schedule_settings_save()
    if enable then
        msg.info("Statebox Mode Profile LOCKED (Only Global Properties active)")
        show_mode_osd_msg(true)
        if o.mode_profile and o.mode_profile ~= "" then
            mp.commandv("apply-profile", o.mode_profile)
        end
    else
        folder_locked = false
        if o.mode_profile and o.mode_profile ~= "" then
            mp.commandv("apply-profile", o.mode_profile, "restore")
        end
        for _, name in ipairs(tracked_properties) do
            if not is_global_prop[name] and global_settings[name] ~= nil then
                mp.set_property_native(name, global_settings[name])
            end
        end
        settings_applied = true
        msg.info("Statebox Mode Profile UNLOCKED & Restored")
        show_mode_osd_msg(false)
    end
end

if design_locked then
    msg.info("Statebox Mode Profile restored as LOCKED from saved state")
    if o.mode_profile and o.mode_profile ~= "" then
        mp.commandv("apply-profile", o.mode_profile)
    end
end

-- Generic Modern Mode / Profile APIs
mp.register_script_message("toggle-mode", function()
    set_restricted_mode(not (folder_locked or design_locked))
end)
mp.register_script_message("statebox-toggle-mode", function()
    set_restricted_mode(not (folder_locked or design_locked))
end)
mp.register_script_message("statebox-lock-mode", function()
    set_restricted_mode(true)
end)
mp.register_script_message("statebox-unlock-mode", function()
    set_restricted_mode(false)
end)

-- Legacy Compatibility
mp.register_script_message("saver-lock", function()
    set_restricted_mode(true)
end)
mp.register_script_message("saver-unlock", function()
    set_restricted_mode(false)
end)

-- ==============================================================================
-- Autoload & Auto Restart
-- ==============================================================================
local auto_next_active = (o.auto_next == "yes")
if global_settings["auto_next_active"] ~= nil then
    auto_next_active = global_settings["auto_next_active"]
end

local function apply_auto_next()
    local target = auto_next_active and "yes" or "always"
    if mp.get_property("keep-open") ~= target then
        mp.set_property("keep-open", target)
    end
    mp.commandv("script-message-to", "uosc", "set", "auto_next", auto_next_active and "yes" or "no")
end

apply_auto_next()

mp.register_script_message("toggle-auto-next", function()
    auto_next_active = not auto_next_active
    mp.osd_message("Auto Next: " .. (auto_next_active and "Enabled" or "Disabled"), 2)

    global_settings["auto_next_active"] = auto_next_active
    schedule_settings_save()

    apply_auto_next()
end)

-- ==============================================================================
-- Playlist Sorter
-- ==============================================================================
local is_sorting = false
local sort_timer = nil
local skip_next_sort = false
local auto_sort_active = true
if global_settings["auto_sort_active"] ~= nil then
    auto_sort_active = global_settings["auto_sort_active"]
end
mp.commandv("script-message-to", "uosc", "set", "auto_sort", auto_sort_active and "yes" or "no")

local pinned_items = {}
local manually_removed = {}
local last_scanned_dir = nil
local prev_playlist_set = {}

mp.register_script_message("toggle-auto-sort", function()
    auto_sort_active = not auto_sort_active
    mp.osd_message("Auto Sort: " .. (auto_sort_active and "Enabled" or "Disabled"), 2)
    global_settings["auto_sort_active"] = auto_sort_active
    schedule_settings_save()
    mp.commandv("script-message-to", "uosc", "set", "auto_sort", auto_sort_active and "yes" or "no")
end)

mp.register_script_message("statebox-auto-sort", function(mode)
    if mode == "yes" or mode == "true" or mode == "on" then
        auto_sort_active = true
    elseif mode == "no" or mode == "false" or mode == "off" then
        auto_sort_active = false
    else
        auto_sort_active = not auto_sort_active
    end
    mp.commandv("script-message-to", "uosc", "set", "auto_sort", auto_sort_active and "yes" or "no")
end)

mp.register_script_message("statebox-skip-sort", function()
    skip_next_sort = true
    if sort_timer then
        sort_timer:kill()
        sort_timer = nil
    end
    mp.add_timeout(0.6, function()
        skip_next_sort = false
    end)
end)

local is_playlist_locked = false

mp.register_script_message("statebox-lock-playlist", function()
    is_playlist_locked = true
end)

mp.register_script_message("statebox-unlock-playlist", function()
    is_playlist_locked = false
    if pending_history_save then
        pending_history_save = false
        save_history(false)
    end
end)

function is_playlist_busy()
    return is_playlist_locked
        or is_sorting
        or is_loading_new_file
        or mp.get_property_bool("user-data/statebox/playlist-locked", false)
end

mp.register_script_message("statebox-pin-item", function(item_path)
    if item_path and item_path ~= "" then
        pinned_items[item_path] = true
        local fname = item_path:match("([^/\\]+)$")
        if fname then
            pinned_items[fname] = true
        end
    end
end)

mp.register_script_message("statebox-clear-pins", function()
    pinned_items = {}
    set_saved_playlist_active(nil)
end)

local function is_item_pinned(filename)
    if not filename then
        return false
    end
    if pinned_items[filename] then
        return true
    end
    local fname = filename:match("([^/\\]+)$")
    return fname ~= nil and pinned_items[fname] == true
end

local function format_magnet_titles_in_playlist(pl)
    if not pl then
        pl = mp.get_property_native("playlist") or {}
    end
    for i, item in ipairs(pl) do
        local dn = extract_magnet_dn(item.filename)
        if dn then
            pcall(function()
                mp.set_property("playlist/" .. (i - 1) .. "/title", "🧲 " .. dn)
            end)
        end
    end
end

local last_sorted_batch_pos = -1

local function perform_sort(force_full)
    local pl = mp.get_property_native("playlist")
    if not pl then
        is_sorting = false
        return
    end

    local removed_count = 0
    for i = #pl, 1, -1 do
        local filename = pl[i].filename
        if filename and not is_valid_playlist_entry(filename) then
            local fname = filename:match("([^/\\]+)$") or filename
            manually_removed[fname] = true
            mp.commandv("playlist-remove", i - 1)
            removed_count = removed_count + 1
        end
    end

    if removed_count > 0 then
        pl = mp.get_property_native("playlist")
        if not pl or #pl <= 1 then
            if pl then
                format_magnet_titles_in_playlist(pl)
            end
            is_sorting = false
            return
        end
    end

    -- Never re-sort curated .m3u / .m3u8 playlists
    if skip_next_sort or not auto_sort_active or active_saved_playlist_file then
        format_magnet_titles_in_playlist(pl)
        is_sorting = false
        return
    end

    local function natural_sort_key(str, item_title)
        local is_remote = str:find("://") ~= nil or str:find("magnet:%?") ~= nil
        if is_remote and item_title and item_title ~= "" then
            local clean_t = item_title:gsub("^%[Playlist%]%s*", ""):gsub("^🧲%s*", "")
            if clean_t ~= "" and not clean_t:find("^https?://") then
                str = clean_t
            end
        elseif str:find("magnet:%?") then
            str = extract_magnet_dn(str) or str
        else
            local _, fname = utils.split_path(str)
            if fname and fname ~= "" then
                str = fname
            end
        end

        local lower = s_lower(str)
        local raw_key = lower
            :gsub("%d+", function(n)
                return s_format("%09d", tonumber(n))
            end)
            :gsub("[%p%s]", "")

        local clean = lower:gsub("%.%a%w?%w?%w?%w?$", ""):gsub("%b[]", " "):gsub("%b()", " ")
        local pre, s_num, e_num = clean:match("^(.-)[%s%.%-_]*s(%d+)[%s%.%-_]*e(%d+)")
        if not s_num then
            local ep_pre, ep_num = clean:match("^(.-)[%s%.%-_]*episode%s*(%d+)")
            if not ep_num then
                ep_pre, ep_num = clean:match("^(.-)[%s%.%-_]*ep%.?%s*(%d+)")
            end
            if not ep_num then
                ep_pre, ep_num = clean:match("^(.-)%s+%-%s*(%d+)")
            end
            if ep_num then
                pre, s_num, e_num = ep_pre, "1", ep_num
            end
        end

        if s_num and e_num then
            local series = (pre or ""):gsub("[%s%.%-_]+19%d%d$", ""):gsub("[%s%.%-_]+20%d%d$", ""):gsub("[%p%s]", "")
            if series ~= "" then
                return s_format("%s_s%05de%05d_%s", series, tonumber(s_num), tonumber(e_num), raw_key)
            end
        end

        return raw_key
    end

    local unpinned_filenames = {}
    local sort_keys = {}
    local pinned_at_index = {}

    for idx, item in ipairs(pl) do
        if item.filename then
            if is_item_pinned(item.filename) then
                pinned_at_index[idx] = item.filename
            else
                t_insert(unpinned_filenames, item.filename)
                sort_keys[item.filename] = natural_sort_key(item.filename, item.title)
            end
        end
    end

    t_sort(unpinned_filenames, function(a, b)
        return sort_keys[a] < sort_keys[b]
    end)

    local sorted_filenames = {}
    local unpinned_cursor = 1
    for idx = 1, #pl do
        if pinned_at_index[idx] then
            sorted_filenames[idx] = pinned_at_index[idx]
        else
            sorted_filenames[idx] = unpinned_filenames[unpinned_cursor]
            unpinned_cursor = unpinned_cursor + 1
        end
    end

    local cur_pos = mp.get_property_number("playlist-pos", 0) or 0
    local cur_idx = cur_pos + 1
    local batch_size = tonumber(o.sort_batch_size) or 50
    local window_start = (force_full or #sorted_filenames <= batch_size) and 1 or math.max(1, cur_idx)
    local window_end = (force_full or #sorted_filenames <= batch_size) and #sorted_filenames
        or math.min(#sorted_filenames, window_start + batch_size - 1)

    local current_pl = pl

    for i = window_start, window_end do
        local target = sorted_filenames[i]
        local current_idx = -1

        for j = i, #current_pl do
            if current_pl[j] and current_pl[j].filename == target then
                current_idx = j - 1
                break
            end
        end

        if current_idx ~= -1 and current_idx ~= (i - 1) then
            mp.commandv("playlist-move", current_idx, i - 1)
            local moved_item = t_remove(current_pl, current_idx + 1)
            t_insert(current_pl, i, moved_item)
        end

        local dn = extract_magnet_dn(target)
        if dn then
            pcall(function()
                mp.set_property("playlist/" .. (i - 1) .. "/title", "🧲 " .. dn)
            end)
        end
    end

    last_sorted_batch_pos = cur_pos
    is_sorting = false
end

mp.register_script_message("statebox-sort", function()
    init_valid_exts()
    local prev_skip = skip_next_sort
    local prev_auto = auto_sort_active
    skip_next_sort = false
    auto_sort_active = true
    is_sorting = true
    perform_sort(true)
    skip_next_sort = prev_skip
    auto_sort_active = prev_auto
    save_history(false)
end)

mp.observe_property("playlist-count", "number", function(_, count)
    if not count or count <= 1 or is_sorting then
        return
    end

    init_valid_exts()
    last_sorted_batch_pos = -1

    if sort_timer then
        sort_timer:kill()
    end

    sort_timer = mp.add_timeout(0.2, function()
        is_sorting = true
        perform_sort(false)
        save_history(false)
    end)
end)

mp.observe_property("playlist-pos", "number", function(_, pos)
    if not pos or not auto_sort_active or skip_next_sort or is_sorting then
        return
    end
    local pcount = mp.get_property_number("playlist-count", 0) or 0
    local batch_size = tonumber(o.sort_batch_size) or 50
    if pcount <= batch_size then
        return
    end
    local step = tonumber(o.sort_step_interval) or 10
    if last_sorted_batch_pos == -1 or math.abs(pos - last_sorted_batch_pos) >= step then
        if sort_timer then
            sort_timer:kill()
        end
        sort_timer = mp.add_timeout(0.3, function()
            is_sorting = true
            perform_sort(false)
            save_history(false)
        end)
    end
end)

local cur_playlist_set = {}

mp.observe_property("playlist", "native", function(_, pl)
    if not pl or is_playlist_busy() then
        return
    end

    for k in pairs(cur_playlist_set) do
        cur_playlist_set[k] = nil
    end
    local new_prev = {}
    for _, item in ipairs(pl) do
        if item.filename then
            local fname = item.filename:match("([^/\\]+)$") or item.filename
            cur_playlist_set[fname] = true
            t_insert(new_prev, fname)
        end
    end

    -- If switching files or mpv reloaded the playlist, clear manually_removed
    if #new_prev <= 1 then
        manually_removed = {}
    elseif #prev_playlist_set > #new_prev and (#prev_playlist_set - #new_prev) <= 3 then
        for _, old_file in ipairs(prev_playlist_set) do
            if not cur_playlist_set[old_file] then
                manually_removed[old_file] = true
            end
        end
    end

    prev_playlist_set = new_prev
end)

-- ==============================================================================
-- Directory Scanner
-- ==============================================================================
local function scan_and_append_new_files(force_rescan)
    local current_path = mp.get_property("path")
    if
        not current_path
        or current_path:find("://")
        or current_path:find("^\\\\")
        or is_item_pinned(current_path)
        or active_saved_playlist_file
    then
        return false
    end

    local dir, _ = utils.split_path(current_path)
    if not dir then
        return false
    end

    local is_same_dir = (last_scanned_dir == dir)
    local pl_count = mp.get_property_number("playlist-count", 0) or 0

    -- Skip disk readdir if we already scanned this directory and playlist is already populated
    if is_same_dir and pl_count > 1 and not force_rescan then
        return false
    end

    if not is_same_dir then
        manually_removed = {}
        last_scanned_dir = dir
    end

    local folder_files = utils.readdir(dir, "files")
    if not folder_files or #folder_files == 0 then
        return false
    end

    local playlist = mp.get_property_native("playlist")
    local existing_files = {}

    for i = 1, #playlist do
        local item = playlist[i]
        if item.filename then
            local fname = item.filename:match("([^/\\]+)$") or item.filename
            existing_files[fname] = true
            manually_removed[fname] = nil
        end
    end

    local added_new = false
    init_valid_exts()

    for i = 1, #folder_files do
        local file = folder_files[i]
        if not existing_files[file] and not manually_removed[file] then
            local ext = file:match("%.([^%.]+)$")
            if ext and valid_exts[s_lower(ext)] then
                local full_path = utils.join_path(dir, file)
                mp.commandv("loadfile", full_path, "append")
                added_new = true
            end
        end
    end

    return added_new
end

register_on_file_loaded(function()
    -- Delegate directory playlist creation to mpv's native autocreate-playlist
    if mp.get_property_number("playlist-count", 0) <= 1 then
        scan_and_append_new_files(false)
    end
end)

-- Combined eof-reached handler (prioritizes loading next episodes before auto_restart)
mp.observe_property("eof-reached", "bool", function(_, eof)
    if not eof or is_stopped_manually then
        return
    end
    if mp.get_property_bool("current-tracks/video/image") then
        return
    end

    local lf = mp.get_property("loop-file")
    local lp = mp.get_property("loop-playlist")
    local sh = mp.get_property("shuffle")
    if lf == "inf" or lf == "yes" or lp == "inf" or lp == "yes" or lp == "force" or sh == "yes" then
        return
    end

    local pl_pos = mp.get_property_number("playlist-pos-1", 1)
    local pl_count = mp.get_property_number("playlist-count", 1)

    local added_new = false
    if pl_pos and pl_count and pl_pos == pl_count then
        added_new = scan_and_append_new_files(true)
    end

    -- Only apply auto_restart if auto_next is disabled or no new files were appended at playlist end
    if o.auto_restart == "yes" then
        if not auto_next_active or (not added_new and pl_pos == pl_count) then
            mp.set_property("pause", "yes")
            mp.commandv("no-osd", "seek", "0", "absolute")
        end
    end
end)

-- ==============================================================================
-- Smart Pause
-- ==============================================================================
local smart_pause_active = (o.smart_pause == "yes")
if global_settings["smart_pause_active"] ~= nil then
    smart_pause_active = global_settings["smart_pause_active"]
end
local paused_by_script = false
mp.commandv("script-message-to", "uosc", "set", "smart_pause", smart_pause_active and "yes" or "no")

mp.register_script_message("toggle-smart-pause", function()
    smart_pause_active = not smart_pause_active
    mp.osd_message("Smart Pause: " .. (smart_pause_active and "Enabled" or "Disabled"), 2)

    global_settings["smart_pause_active"] = smart_pause_active
    schedule_settings_save()

    mp.commandv("script-message-to", "uosc", "set", "smart_pause", smart_pause_active and "yes" or "no")
end)

local function apply_smart_pause(minimized)
    if not smart_pause_active then
        return
    end

    local path = mp.get_property("path")
    if not path then
        return
    end

    local is_paused = mp.get_property_bool("pause", false)

    if minimized then
        if not is_paused then
            mp.set_property_bool("pause", true)
            paused_by_script = true
        else
            paused_by_script = false
        end
    else
        if paused_by_script then
            mp.set_property_bool("pause", false)
            paused_by_script = false
        end
    end
end

mp.observe_property("window-minimized", "bool", function(_, minimized)
    if minimized ~= nil then
        apply_smart_pause(minimized)
    end
end)

local is_new_file = false

register_on_file_loaded(function()
    is_new_file = true
end)

mp.register_event("playback-restart", function()
    if not smart_pause_active then
        return
    end

    if is_new_file then
        is_new_file = false
        local minimized = mp.get_property_bool("window-minimized", false)
        if minimized then
            apply_smart_pause(true)
        end
    end
end)

mp.observe_property("pause", "bool", function(_, is_paused)
    if is_paused == true then
        update_and_save_settings()
    elseif is_paused == false then
        paused_by_script = false
    end
end)

-- ==============================================================================
-- Panscan
-- ==============================================================================
local panscan_active = (o.panscan_active == "yes")
if global_settings["panscan_active"] ~= nil then
    panscan_active = global_settings["panscan_active"]
end

mp.commandv("script-message-to", "uosc", "set", "panscan", panscan_active and "yes" or "no")

local function apply_panscan()
    mp.set_property_number("panscan", panscan_active and 1.0 or 0.0)
    mp.commandv("script-message-to", "uosc", "set", "panscan", panscan_active and "yes" or "no")
end

mp.register_script_message("toggle-panscan", function()
    panscan_active = not panscan_active

    global_settings["panscan_active"] = panscan_active
    schedule_settings_save()

    apply_panscan()
end)

register_on_file_loaded(apply_panscan)

-- ==============================================================================
-- Bookmarks
-- ==============================================================================
if o.quick_bookmarks == "yes" then
    local function get_bkm_path()
        local path = mp.get_property("path")
        if not path or path:find("://") then
            return nil
        end
        local base_path = s_match(path, "(.*)%.[^%.]+$") or path
        return base_path .. ".bookmarks"
    end

    local function format_time(seconds)
        local h = m_floor(seconds / 3600)
        local m = m_floor((seconds / 60) % 60)
        local s = m_floor(seconds % 60)
        return (h > 0) and s_format("%02d:%02d:%02d", h, m, s) or s_format("%02d:%02d", m, s)
    end

    local function save_as_ffmetadata(bms, path)
        local f = io.open(path, "w+")
        if not f then
            return false
        end
        f:write(";FFMETADATA1\n")
        local duration = mp.get_property_number("duration", 0)
        for i, bm in ipairs(bms) do
            local start_ms = m_floor(bm.time * 1000)
            local end_ms = bms[i + 1] and m_floor(bms[i + 1].time * 1000) or (m_floor(duration * 1000))
            f:write(
                "[CHAPTER]\nTIMEBASE=1/1000\nSTART="
                    .. start_ms
                    .. "\nEND="
                    .. end_ms
                    .. "\ntitle="
                    .. bm.comment
                    .. "\n\n"
            )
        end
        f:close()
        return true
    end

    local function load_vid_bookmarks()
        local path = get_bkm_path()
        if not path then
            return {}
        end
        local f = io.open(path, "r")
        if not f then
            return {}
        end
        local bms = {}
        local cur_mark = nil
        local timebase = 1000
        for raw_line in f:lines() do
            local line = raw_line:gsub("[\r\n]+$", "")
            local tb_num, tb_den = line:match("^TIMEBASE=(%d+)/(%d+)")
            if tb_num and tb_den and tonumber(tb_num) > 0 then
                timebase = tonumber(tb_den) / tonumber(tb_num)
            else
                local tb = line:match("^TIMEBASE=(%d+)")
                if tb and tonumber(tb) then
                    timebase = tonumber(tb)
                end
            end

            if line:match("^%[CHAPTER%]") then
                if cur_mark and cur_mark.time ~= nil then
                    t_insert(bms, {
                        time = cur_mark.time,
                        time_str = format_time(cur_mark.time),
                        comment = cur_mark.comment or "Bookmark",
                    })
                end
                cur_mark = {}
            elseif cur_mark then
                local start_t = line:match("^START=(%d+)")
                if start_t then
                    cur_mark.time = tonumber(start_t) / timebase
                else
                    local title = line:match("^title=(.*)")
                    if title then
                        cur_mark.comment = title
                    end
                end
            end
        end
        if cur_mark and cur_mark.time ~= nil then
            t_insert(bms, {
                time = cur_mark.time,
                time_str = format_time(cur_mark.time),
                comment = cur_mark.comment or "Bookmark",
            })
        end
        f:close()
        return bms
    end

    local function update_chapters(bms)
        local new_chapters = {}
        for _, bm in ipairs(bms) do
            t_insert(new_chapters, { title = bm.comment, time = bm.time })
        end
        mp.set_property_native("chapter-list", new_chapters)
        mp.set_property_bool("user-data/stbx/external-bookmarks-active", #new_chapters > 0)
    end

    local pending_bm = nil

    local function add_and_save_bookmark(target_time, comment, merge_mode)
        if not comment or comment == "" then
            comment = "Bookmark"
        else
            comment = comment:gsub("\n", " ")
        end

        local bms = load_vid_bookmarks()

        if merge_mode then
            local current_chapters = mp.get_property_native("chapter-list") or {}
            for _, ch in ipairs(current_chapters) do
                local exists = false
                for _, bm in ipairs(bms) do
                    if math.abs(bm.time - ch.time) < 0.5 then
                        exists = true
                        break
                    end
                end
                if not exists then
                    t_insert(bms, { time = ch.time, comment = ch.title or "Chapter" })
                end
            end
        end

        t_insert(bms, { time = target_time, comment = comment })
        t_sort(bms, function(a, b)
            return a.time < b.time
        end)

        if save_as_ffmetadata(bms, get_bkm_path()) then
            update_chapters(bms)
            mp.osd_message("Saved: " .. comment, 3)
            return true
        else
            mp.osd_message("Error saving bookmark", 3)
            return false
        end
    end

    mp.register_script_message("statebox_bookmark_input", function(res_json)
        local res = utils.parse_json(res_json)
        if res.err then
            if res.err == "exited" then
                mp.osd_message("Cancelled", 2)
            end
            pending_bm = nil
            return
        end

        if not pending_bm then
            return
        end

        add_and_save_bookmark(pending_bm.time, res.line, pending_bm.merge)
        pending_bm = nil
    end)

    local function trigger_bookmark_input(merge_mode)
        if pending_bm then
            mp.commandv("script-message", "cancel-user-input/id", "bookmark_req")
            pending_bm = nil
            return
        end

        local time = mp.get_property_number("time-pos")
        local path = mp.get_property("path")
        if not time or not path or path:find("://") then
            return
        end

        pending_bm = { time = time, merge = merge_mode }

        local request = {
            version = "0.1.0",
            source = mp.get_script_name(),
            response = "statebox_bookmark_input",
            id = "bookmark_req",
            request_text = merge_mode and "Add Note (Merge Mode)" or "Add Note",
            default_input = "",
            queueable = false,
        }
        mp.commandv("script-message", "request-user-input", utils.format_json(request))
    end

    mp.add_key_binding("alt+b", "save-bookmark", function()
        trigger_bookmark_input(false)
    end)

    mp.add_key_binding("ctrl+alt+b", "save-bookmark-merge", function()
        trigger_bookmark_input(true)
    end)

    mp.register_script_message("add-bookmark", function()
        trigger_bookmark_input(false)
    end)

    mp.register_script_message("statebox_remove_bookmark", function(index_str)
        local index = tonumber(index_str)
        if not index then
            return
        end

        local bms = load_vid_bookmarks()
        if not bms[index] then
            return
        end

        local removed_title = bms[index].comment
        t_remove(bms, index)

        if save_as_ffmetadata(bms, get_bkm_path()) then
            update_chapters(bms)
            mp.osd_message("Removed: " .. removed_title, 3)
        else
            mp.osd_message("Error removing bookmark", 3)
        end
    end)

    local function open_remove_bookmark_menu()
        local bms = load_vid_bookmarks()
        if #bms == 0 then
            mp.osd_message("No bookmarks found", 2)
            return
        end

        local menu_items = {}
        for i, bm in ipairs(bms) do
            t_insert(menu_items, {
                title = bm.comment,
                hint = bm.time_str,
                value = "script-message statebox_remove_bookmark " .. tostring(i),
            })
        end

        mp.commandv(
            "script-message-to",
            "uosc",
            "open-menu",
            utils.format_json({
                title = "Remove Bookmark",
                items = menu_items,
            })
        )
    end

    mp.add_key_binding("alt+r", "remove-bookmark-menu", open_remove_bookmark_menu)

    register_on_file_loaded(function()
        local bms = load_vid_bookmarks()
        if #bms > 0 then
            update_chapters(bms)
        else
            mp.set_property_bool("user-data/stbx/external-bookmarks-active", false)
        end
    end)
end

-- ==============================================================================
-- Background
-- ==============================================================================
local backgrounds = { { color = "disable", name = "Transparent" } }

if o.custom_backgrounds and o.custom_backgrounds ~= "" then
    for pair in string.gmatch(o.custom_backgrounds, "([^,]+)") do
        local color_code, display_name = pair:match("([^=]+)=(.+)")
        if color_code and display_name then
            t_insert(backgrounds, {
                color = s_match(color_code, "^%s*(.-)%s*$"),
                name = s_match(display_name, "^%s*(.-)%s*$"),
            })
        end
    end
end

local current_bg_index = 1

local function apply_background(index, is_startup)
    local bg = backgrounds[index]
    if not bg then
        return
    end

    if bg.color == "disable" then
        mp.set_property("background", "tiles")
    else
        mp.set_property("background", "color")
        local hex = bg.color:match("^%x%x%x%x%x%x$") and ("#" .. bg.color) or bg.color
        mp.set_property("background-color", hex)
    end

    if not is_startup then
        mp.osd_message("Background: " .. bg.name, 2)
        global_settings["alpha_background"] = bg.color
        schedule_settings_save()
    end
end

local saved_bg = global_settings["alpha_background"]

if saved_bg then
    for i, bg in ipairs(backgrounds) do
        if s_lower(bg.color) == s_lower(saved_bg) then
            current_bg_index = i
            break
        end
    end
end
apply_background(current_bg_index, true)

local function toggle_bg()
    current_bg_index = (current_bg_index % #backgrounds) + 1
    apply_background(current_bg_index, false)
end

local function set_bg(target_color)
    target_color = s_lower(target_color)
    for i, bg in ipairs(backgrounds) do
        if s_lower(bg.color) == target_color or s_lower(bg.name):find(target_color, 1, true) then
            current_bg_index = i
            apply_background(current_bg_index, false)
            return
        end
    end
    msg.warn("Color not found: " .. target_color)
end

local function open_bg_menu()
    local menu_items = {}
    for _, bg in ipairs(backgrounds) do
        t_insert(menu_items, {
            title = bg.name,
            value = "script-message set_bg " .. bg.color,
            hint = (bg.color == "disable") and "Reset" or string.upper(bg.color),
        })
    end
    mp.commandv(
        "script-message-to",
        "uosc",
        "open-menu",
        utils.format_json({ title = "Alpha Backgrounds", items = menu_items })
    )
end

mp.add_key_binding("ctrl+shift+b", "toggle_bg", toggle_bg)
mp.register_script_message("set_bg", set_bg)
mp.add_key_binding(nil, "open_bg_menu", open_bg_menu)

-- ==============================================================================
-- UOSC Integration
-- ==============================================================================
local function sync_uosc_properties()
    mp.commandv("script-message-to", "uosc", "set", "auto_next", auto_next_active and "yes" or "no")
    mp.commandv("script-message-to", "uosc", "set", "auto_sort", auto_sort_active and "yes" or "no")
    mp.commandv("script-message-to", "uosc", "set", "smart_pause", smart_pause_active and "yes" or "no")
    mp.commandv("script-message-to", "uosc", "set", "panscan", panscan_active and "yes" or "no")
end

mp.register_script_message("uosc-version", sync_uosc_properties)

mp.register_script_message("set", function(prop, value)
    if prop == "auto_next" then
        if (value == "yes") ~= auto_next_active then
            mp.command("script-message toggle-auto-next")
        end
    elseif prop == "smart_pause" then
        if (value == "yes") ~= smart_pause_active then
            mp.command("script-message toggle-smart-pause")
        end
    elseif prop == "panscan" then
        if (value == "yes") ~= panscan_active then
            mp.command("script-message toggle-panscan")
        end
    elseif prop == "auto_sort" then
        if (value == "yes") ~= auto_sort_active then
            mp.command("script-message toggle-auto-sort")
        end
    end
end)

register_on_file_loaded(function()
    local is_image = mp.get_property_bool("current-tracks/video/image")
    local saved_state = global_settings["auto_next_active"]
    if saved_state == nil then
        saved_state = (o.auto_next == "yes")
    end

    if is_image then
        auto_next_active = true
    else
        auto_next_active = saved_state
    end
    apply_auto_next()
end)

register_on_file_loaded(function()
    is_stopped_manually = false
end)

mp.register_script_message("statebox-stop", function()
    is_stopped_manually = true
    save_history(true)
    mp.set_property("idle", "yes")
    mp.command("stop")
end)

mp.register_script_message("statebox-resume", function()
    local history = load_json(history_file)
    if not history then
        return
    end
    if
        history.saved_playlist_file
        and (history.saved_playlist_file:find("://") or utils.file_info(history.saved_playlist_file))
    then
        load_saved_playlist_at_pos(history.saved_playlist_file, history.playlist_pos)
        return
    end
    local target_file = resolve_resume_last_file(history.last_file)
    if target_file then
        mp.commandv("loadfile", target_file)
    end
end)

-- ==============================================================================
-- Frame Step
-- ==============================================================================
local last_step_time = 0
local step_delay_num = tonumber(o.step_delay) or 0.08

local function perfect_forward_step()
    local current_time = mp.get_time()

    if current_time - last_step_time < step_delay_num then
        return
    end

    mp.set_property_bool("pause", true)

    local fps = mp.get_property_number("container-fps", 0)
    if not fps or fps <= 0 then
        fps = 24
    end
    local frame_time = 1 / fps

    mp.commandv("seek", tostring(frame_time), "exact")

    last_step_time = current_time
end

local function perfect_backward_step()
    mp.set_property_bool("pause", true)
    mp.commandv("frame-back-step")
end

mp.add_key_binding(".", "perfect-forward-step", perfect_forward_step, { repeatable = true })
mp.add_key_binding(",", "perfect-backward-step", perfect_backward_step, { repeatable = true })

-- ==============================================================================
-- Smart Watch-Later
-- ==============================================================================
local wl_min_len_num = tonumber(o.wl_min_length) or 60
local wl_thresh_start_num = tonumber(o.wl_thresh_start) or 30
local wl_thresh_end_num = tonumber(o.wl_thresh_end) or 120

local cached_duration = 0
local current_wl_state = nil
local skip_eval = false
local last_wl_eval_sec = -1

local function set_wl_state(state)
    if o.smart_watch_later ~= "yes" then
        return
    end
    if current_wl_state ~= state then
        mp.set_property_bool("options/save-position-on-quit", state)
        current_wl_state = state
    end
end

local function on_time_pos(_, pos)
    if not pos then
        return
    end
    last_tracked_time_pos = pos
    if o.smart_watch_later ~= "yes" or skip_eval then
        return
    end
    local sec = m_floor(pos)
    if sec == last_wl_eval_sec then
        return
    end
    last_wl_eval_sec = sec
    if cached_duration <= 0 then
        cached_duration = mp.get_property_number("duration", 0) or 0
        last_tracked_duration = cached_duration
    end
    local remaining = cached_duration - pos
    set_wl_state(pos > wl_thresh_start_num and remaining > wl_thresh_end_num)
end

register_on_file_loaded(function()
    last_tracked_time_pos = mp.get_property_number("time-pos", 0) or 0
    cached_duration = mp.get_property_number("duration", 0) or 0
    last_tracked_duration = cached_duration
    last_wl_eval_sec = -1

    if o.smart_watch_later ~= "yes" then
        return
    end

    if is_local_stream_url(mp.get_property("path", "")) then
        skip_eval = true
        set_wl_state(false)
        return
    end

    if cached_duration > 0 and cached_duration < wl_min_len_num then
        skip_eval = true
        set_wl_state(false)
        return
    end

    skip_eval = false
    set_wl_state(false)
end)

mp.observe_property("time-pos", "number", on_time_pos)

-- ==============================================================================
-- Playlist Saver & Loader
-- ==============================================================================
local is_win_os = os.getenv("windir") ~= nil or os.getenv("WINDIR") ~= nil

local function ensure_dir_exists(dir_path)
    if not dir_path or dir_path == "" or utils.file_info(dir_path) then
        return
    end
    local args
    if is_win_os then
        local win_dir = dir_path:gsub("/", "\\")
        args = { "cmd", "/c", "mkdir", win_dir }
    else
        args = { "mkdir", "-p", dir_path }
    end
    mp.command_native({ name = "subprocess", playback_only = false, args = args })
end

local function extract_clean_series_name(raw_name)
    if not raw_name or raw_name == "" then
        return "Saved Playlist"
    end
    local s = raw_name
        :gsub("^🧲%s*", "")
        :gsub("%.%a%w?%w?%w?%w?$", "")
        :gsub("%b[]", " ")
        :gsub("%b()", " ")
        :gsub("[Ss]%d+[%s%.%-_]*[Ee]%d+.*", "")
        :gsub("[Ee]pisode%s*%d+.*", "")
        :gsub("[Ee]p%.?%s*%d+.*", "")
        :gsub("%s+%-%s*0*%d+.*", "")
        :gsub("[ ._]%d%d%d+[pP].*", "")
        :gsub("([%w])%.([%w])", "%1 %2")
        :gsub("[%_%-]", " ")
        :gsub("%s+", " ")
        :gsub("^%s+", "")
        :gsub("%s+$", "")
    s = s:gsub('[<>:"/\\|?*]', "")
    if s == "" then
        return "Saved Playlist"
    end
    return s
end

local function is_cache_or_temp_path(p)
    if not p then
        return true
    end
    local l = p:lower():gsub("\\", "/")
    return l:find("/temp/") ~= nil or l:find("/tmp/") ~= nil or l:find("mpv_cache") ~= nil or l:find("/cache/") ~= nil
end

local function append_to_memo_history(filepath, display_title)
    local memo_file = get_state_path("memo-history.log")
    if not memo_file then
        return
    end
    local norm_path = filepath:gsub("\\", "/")
    local clean_t = (display_title or "Playlist"):gsub("[\r\n]", " ")
    local entry = s_format("%d,%d,%s,%s", os.time(), #clean_t, clean_t, norm_path)
    local entry_line = s_format("%s,%d\n", entry, #entry)
    local f = io.open(memo_file, "a")
    if f then
        f:write(entry_line)
        f:close()
    end
end

local function format_short_location(dir_path)
    if not dir_path or dir_path == "" then
        return ""
    end
    local p = dir_path:gsub("\\", "/"):gsub("/+$", "")
    local home = (os.getenv("USERPROFILE") or os.getenv("HOME") or ""):gsub("\\", "/"):gsub("/+$", "")
    if home ~= "" and p:lower():sub(1, #home) == home:lower() then
        p = "~" .. p:sub(#home + 1)
    end
    local parts = {}
    for seg in p:gmatch("[^/]+") do
        t_insert(parts, seg)
    end
    if #parts <= 3 then
        return p
    end
    return s_format("%s/.../%s/%s", parts[1], parts[#parts - 1], parts[#parts])
end

local function save_current_playlist(custom_dir, custom_name)
    local resolved = collect_resolvable_playlist_items()
    if #resolved == 0 then
        mp.osd_message("Playlist is empty!", 2.5)
        return
    end

    local series_title = extract_clean_series_name(resolved[1].title)
    local playlist_filename = nil
    if custom_name and custom_name ~= "" then
        local clean_name = custom_name:gsub('[\\/:*?"<>|]', "_"):gsub("^%s*(.-)%s*$", "%1")
        if not clean_name:lower():find("%.m3u8?$") then
            clean_name = clean_name .. ".m3u8"
        end
        playlist_filename = clean_name
        series_title = clean_name:gsub("%.m3u8?$", "")
    else
        playlist_filename = s_format("%s (%d items).m3u8", series_title, #resolved)
    end

    local target_dir = nil

    -- Priority 0: Explicit custom directory passed via script-message
    if custom_dir and custom_dir ~= "" then
        target_dir = mp.command_native({ "expand-path", custom_dir }) or custom_dir
        ensure_dir_exists(target_dir)
    end

    -- Priority 1 (Optional): If prefer_video_dir is enabled, save in the local video's folder
    if not target_dir and o.prefer_video_dir == "yes" then
        local cur_path = mp.get_property("path", "")
        if cur_path ~= "" and not cur_path:find("://") and not cur_path:find("magnet:%?") then
            local dir, _ = utils.split_path(cur_path)
            if dir and dir ~= "" and not is_cache_or_temp_path(dir) then
                target_dir = dir
            end
        end
    end

    -- Default: Save in configured playlists_dir (default: ~/Videos/mpv Playlist)
    if not target_dir then
        target_dir = mp.command_native({ "expand-path", o.playlists_dir or "~/Videos/mpv Playlist" })
        ensure_dir_exists(target_dir)
    end

    local out_path = utils.join_path(target_dir, playlist_filename)
    local f = io.open(out_path, "w+")
    if not f then
        -- Fallback to default Videos/mpv Playlist if target_dir was not writable
        target_dir = mp.command_native({ "expand-path", "~/Videos/mpv Playlist" })
        ensure_dir_exists(target_dir)
        out_path = utils.join_path(target_dir, playlist_filename)
        f = io.open(out_path, "w+")
    end

    if not f then
        mp.osd_message("Failed to save playlist file!", 3)
        return
    end

    local lines = { "#EXTM3U", "#EXT-X-STATEBOX-M3U:1" }
    for _, item in ipairs(resolved) do
        t_insert(lines, "#EXTINF:-1," .. (item.title or "Episode"))
        t_insert(lines, item.url)
    end
    f:write(t_concat(lines, "\n") .. "\n")
    f:close()

    set_saved_playlist_active(out_path)
    update_playing_media_title()
    save_history(false)
    append_to_memo_history(out_path, s_format("[Playlist] %s (%d eps)", series_title, #resolved))

    local short_dir = format_short_location(target_dir)
    mp.osd_message(s_format("Saved Playlist: %s\nLocation: %s", playlist_filename, short_dir), 4)
end

mp.add_key_binding("CTRL+p", "save-playlist", function()
    save_current_playlist(nil)
end)
mp.register_script_message("save-playlist", save_current_playlist)
mp.register_script_message("statebox-save-playlist", save_current_playlist)

-- ==============================================================================
-- Custom Playlist Name Input (Event-Driven via user-input.lua)
-- ==============================================================================
local pending_custom_pl = false

mp.register_script_message("statebox_playlist_name_input", function(res_json)
    local res = utils.parse_json(res_json)
    if res.err then
        if res.err == "exited" then
            mp.osd_message("Save cancelled", 2)
        end
        pending_custom_pl = false
        return
    end

    if not pending_custom_pl then
        return
    end
    pending_custom_pl = false

    local input_name = res.line and res.line:match("^%s*(.-)%s*$")
    save_current_playlist(nil, input_name)
end)

local function trigger_save_playlist_input()
    local resolved = collect_resolvable_playlist_items()
    if #resolved == 0 then
        mp.osd_message("Playlist is empty!", 2.5)
        return
    end

    if pending_custom_pl then
        mp.commandv("script-message", "cancel-user-input/id", "playlist_name_req")
        pending_custom_pl = false
        return
    end

    pending_custom_pl = true

    local request = {
        version = "0.1.0",
        source = mp.get_script_name(),
        response = "statebox_playlist_name_input",
        id = "playlist_name_req",
        request_text = "Save Playlist As:",
        default_input = "",
        queueable = false,
    }
    mp.commandv("script-message", "request-user-input", utils.format_json(request))
end

mp.add_key_binding("ctrl+alt+p", "save-playlist-custom", trigger_save_playlist_input)
mp.register_script_message("save-playlist-custom", trigger_save_playlist_input)
mp.register_script_message("statebox-save-playlist-custom", trigger_save_playlist_input)

mp.register_script_message("statebox-opened-playlist", function(pl_path)
    if pl_path and pl_path ~= "" then
        set_saved_playlist_active(pl_path)
        update_playing_media_title()
    end
end)

register_on_file_loaded(function()
    local pl_count = mp.get_property_number("playlist-count", 0) or 0
    local raw_path = mp.get_property("path", "") or ""
    local cur_path = s_lower(raw_path)

    -- Clear saved playlist state when a standalone single file is loaded
    if pl_count <= 1 and not (cur_path:find("%.m3u8?$") or cur_path:find("%.m3u8?%?")) then
        set_saved_playlist_active(nil)
    end

    -- Keep local playlist entry title pinned to disk filename instead of MKV internal title
    if
        not active_saved_playlist_file
        and raw_path ~= ""
        and not raw_path:find("://")
        and not raw_path:find("magnet:%?")
    then
        local _, fname = utils.split_path(raw_path)
        local pos = mp.get_property_number("playlist-pos", -1)
        if pos and pos >= 0 and fname and fname ~= "" then
            pcall(function()
                mp.set_property("playlist/" .. pos .. "/title", fname)
            end)
        end
    end
end)

-- Parse and register saved .m3u / .m3u8 playlists without tampering with media titles
mp.add_hook("on_load", 5, function()
    local path = mp.get_property("path", "")
    if not path or path == "" or path:find("torrent%-playlist%.m3u") then
        return
    end
    local lower = s_lower(path)
    if lower:find("%.url$") or lower:find("%.website$") or lower:find("%.webloc$") or lower:find("%.desktop$") then
        local norm_path = mp.command_native({ "normalize-path", path }) or path
        local f = io.open(norm_path, "r")
        if f then
            local content = f:read("*all") or ""
            f:close()
            local target = content:match("[Uu][Rr][Ll]=([^\r\n]+)")
                or content:match("<string>(https?://[^<]+)</string>")
            if target and target ~= "" then
                target = target:gsub("^[\"']+", ""):gsub("[\"']+$", ""):gsub("^%s+", ""):gsub("%s+$", "")
                if target:find("^%a[%w.+-]-://") or target:find("^magnet:%?") then
                    mp.set_property("stream-open-filename", target)
                    return
                end
            end
        end
    end
    if lower:find("%.m3u8?$") or lower:find("%.m3u8?%?") then
        local norm_path = path:find("://") and path or (mp.command_native({ "normalize-path", path }) or path)
        set_saved_playlist_active(norm_path)
        skip_next_sort = true
        refresh_playlist_magnet_titles()
        mp.add_timeout(0.3, function()
            skip_next_sort = false
            save_history(false)
        end)
    end
end)

-- ==============================================================================
-- Color & Quality (Event-Driven uosc Menu)
-- ==============================================================================
if o.enable_color_menu == "yes" then
    do
        local SCRIPT_NAME = mp.get_script_name()
        local MENU_TYPE = "statebox_color_quality"
        local CALLBACK_MSG = "statebox_color_menu_event"

        -- Runtime state
        local menu_open = false
        local curtain_hidden = false
        local base_opacity = ""

        local PARAMS = {
            {
                prop = "contrast",
                title = "Contrast",
                icon = "contrast",
                step = 1,
                big_step = 5,
                fine_step = 0.1,
                default = 0,
                min = -100,
                max = 100,
                decimals = 0,
                max_decimals = 1,
            },
            {
                prop = "brightness",
                title = "Brightness",
                icon = "brightness_6",
                step = 1,
                big_step = 5,
                fine_step = 0.1,
                default = 0,
                min = -100,
                max = 100,
                decimals = 0,
                max_decimals = 1,
            },
            {
                prop = "gamma",
                title = "Gamma",
                icon = "tonality",
                step = 1,
                big_step = 5,
                fine_step = 0.1,
                default = 0,
                min = -100,
                max = 100,
                decimals = 0,
                max_decimals = 1,
            },
            {
                prop = "saturation",
                title = "Saturation",
                icon = "palette",
                step = 1,
                big_step = 5,
                fine_step = 0.1,
                default = 0,
                min = -100,
                max = 100,
                decimals = 0,
                max_decimals = 1,
            },
            {
                prop = "sharpen",
                title = "Sharpness",
                icon = "deblur",
                step = 0.1,
                big_step = 0.5,
                fine_step = 0.05,
                default = 0,
                min = -5,
                max = 5,
                decimals = 1,
                max_decimals = 2,
            },
            {
                prop = "deband-grain",
                title = "Deband Grain",
                icon = "grain",
                step = 5,
                big_step = 15,
                fine_step = 0.1,
                default = 32,
                min = 0,
                max = 4096,
                decimals = 0,
                max_decimals = 1,
            },
        }

        local PARAM_BY_PROP = {}
        for _, p in ipairs(PARAMS) do
            PARAM_BY_PROP[p.prop] = p
        end

        local ITEM_ACTIONS = {
            { name = "dec", icon = "remove", label = "Decrease (Left / Ctrl fine / Shift fast)" },
            { name = "inc", icon = "add", label = "Increase (Right / Ctrl fine / Shift fast)" },
            { name = "reset", icon = "restart_alt", label = "Reset (Del / R)" },
        }

        local function round_to(val, decimals)
            local mult = 10 ^ decimals
            local rounded = m_floor(val * mult + 0.5) / mult
            if rounded == 0 then
                return 0
            end
            return rounded
        end

        local function clamp_val(val, min_v, max_v)
            if val < min_v then
                return min_v
            end
            if val > max_v then
                return max_v
            end
            return val
        end

        local function format_value(p, val)
            local v = round_to(val, p.max_decimals)
            if p.max_decimals == 0 then
                return tostring(m_floor(v + 0.5))
            end
            if p.decimals == 0 and m_abs(v - m_floor(v + 0.5)) < 1e-6 then
                return tostring(m_floor(v + 0.5))
            end
            local s = s_format("%." .. p.max_decimals .. "f", v)
            if p.max_decimals > p.decimals then
                local trim_limit = p.max_decimals - p.decimals
                for _ = 1, trim_limit do
                    if s:sub(-1) == "0" then
                        s = s:sub(1, -2)
                    else
                        break
                    end
                end
                if s:sub(-1) == "." then
                    s = s:sub(1, -2)
                end
            end
            return s
        end

        local conf_uosc_loaded = false
        local conf_opacity = ""
        local conf_anim_duration = 100
        local curtain_restore_timer = nil

        local function cancel_curtain_restore()
            if curtain_restore_timer then
                curtain_restore_timer:kill()
                curtain_restore_timer = nil
            end
        end

        local function ensure_uosc_conf_loaded()
            if conf_uosc_loaded then
                return
            end
            conf_uosc_loaded = true
            local conf_path = mp.command_native({ "expand-path", "~~/script-opts/uosc.conf" })
            local f = conf_path and io.open(conf_path, "r")
            if f then
                for line in f:lines() do
                    local op_val = line:match("^%s*opacity%s*=%s*(.-)%s*$")
                    if op_val then
                        conf_opacity = op_val
                    else
                        local anim_val = line:match("^%s*animation_duration%s*=%s*(%d+)%s*$")
                        if anim_val then
                            conf_anim_duration = tonumber(anim_val) or 100
                        end
                    end
                end
                f:close()
            end
        end

        local function load_base_opacity()
            ensure_uosc_conf_loaded()
            if not curtain_hidden then
                local s_opts = mp.get_property_native("script-opts") or {}
                if s_opts["uosc-opacity"] ~= nil then
                    base_opacity = s_opts["uosc-opacity"]
                    return
                end
                base_opacity = conf_opacity
            end
        end

        local function get_uosc_anim_sec()
            ensure_uosc_conf_loaded()
            local s_opts = mp.get_property_native("script-opts") or {}
            local anim_ms = tonumber(s_opts["uosc-animation_duration"]) or conf_anim_duration or 100
            if anim_ms <= 0 then
                return 0
            end
            return anim_ms / 1000
        end

        local function set_curtain_hidden(hide)
            cancel_curtain_restore()
            if hide == curtain_hidden then
                return
            end

            if hide then
                load_base_opacity()
                local parts = {}
                for entry in base_opacity:gmatch("[^,]+") do
                    if not entry:match("^%s*curtain%s*=") and not entry:match("^%s*menu%s*=") then
                        t_insert(parts, entry)
                    end
                end
                t_insert(parts, "curtain=0")
                t_insert(parts, "menu=0.85")
                mp.commandv("change-list", "script-opts", "append", "uosc-opacity=" .. t_concat(parts, ","))
                curtain_hidden = true
            else
                mp.commandv("change-list", "script-opts", "append", "uosc-opacity=" .. base_opacity)
                curtain_hidden = false
            end
        end

        local function schedule_curtain_restore(extra_sec)
            cancel_curtain_restore()
            if not curtain_hidden then
                return
            end
            local active_menu = mp.get_property_native("user-data/uosc/menu/type")
            if type(active_menu) == "string" and active_menu ~= "" and active_menu ~= MENU_TYPE then
                set_curtain_hidden(false)
                return
            end
            local anim_sec = get_uosc_anim_sec()
            if anim_sec <= 0 then
                set_curtain_hidden(false)
                return
            end
            local delay = anim_sec + (extra_sec or 0.02)
            curtain_restore_timer = mp.add_timeout(delay, function()
                curtain_restore_timer = nil
                if not menu_open then
                    set_curtain_hidden(false)
                end
            end)
        end

        mp.observe_property("user-data/uosc/menu/type", "native", function(_, active_menu)
            if curtain_hidden and type(active_menu) == "string" and active_menu ~= "" and active_menu ~= MENU_TYPE then
                menu_open = false
                set_curtain_hidden(false)
            end
        end)

        local function build_menu_data()
            local items = {}

            for _, p in ipairs(PARAMS) do
                local val = mp.get_property_number(p.prop, p.default)
                t_insert(items, {
                    title = p.title,
                    hint = format_value(p, val),
                    icon = p.icon,
                    value = p.prop,
                    keep_open = true,
                    actions = ITEM_ACTIONS,
                })
            end

            local deband = mp.get_property_bool("deband", false)
            t_insert(items, {
                title = "Deband",
                hint = deband and "ON" or "OFF",
                icon = "gradient",
                value = "deband",
                keep_open = true,
            })

            t_insert(items, {
                title = "Reset All",
                icon = "restart_alt",
                value = "reset-all",
                keep_open = true,
            })

            return {
                type = MENU_TYPE,
                title = "Color & Quality",
                footnote = "←/→ adjust  •  Ctrl fine  •  Shift fast  •  Del/R reset",
                search_style = "disabled",
                item_actions_place = "outside",
                keep_open = true,
                items = items,
                callback = { SCRIPT_NAME, CALLBACK_MSG },
                bind_keys = { "r" },
            }
        end

        local function refresh_menu()
            if not menu_open then
                return
            end
            mp.commandv("script-message-to", "uosc", "update-menu", utils.format_json(build_menu_data()))
        end

        local function open_menu()
            cancel_curtain_restore()
            menu_open = true
            set_curtain_hidden(true)
            mp.commandv("script-message-to", "uosc", "open-menu", utils.format_json(build_menu_data()))
        end

        local function close_menu()
            if not menu_open then
                return
            end
            menu_open = false
            mp.commandv("script-message-to", "uosc", "close-menu", MENU_TYPE)
            schedule_curtain_restore(get_uosc_anim_sec() + 0.05)
        end

        local function toggle_menu()
            if menu_open then
                close_menu()
            else
                open_menu()
            end
        end

        local function resolve_step(p, is_ctrl, is_shift)
            if is_ctrl then
                return p.fine_step
            end
            if is_shift then
                return p.big_step
            end
            return p.step
        end

        local function adjust_prop(prop, delta, show_osd)
            local p = PARAM_BY_PROP[prop]
            if not p then
                return
            end
            local current = mp.get_property_number(prop, p.default)
            local next_val = round_to(clamp_val(current + delta, p.min, p.max), p.max_decimals)
            mp.set_property_number(prop, next_val)
            if show_osd then
                mp.osd_message(p.title .. ": " .. format_value(p, next_val))
            end
            refresh_menu()
        end

        local function reset_prop(prop, show_osd)
            local p = PARAM_BY_PROP[prop]
            if not p then
                return
            end
            mp.set_property_number(prop, p.default)
            if show_osd then
                mp.osd_message(p.title .. " Reset")
            end
            refresh_menu()
        end

        local function toggle_deband(show_osd)
            local next_val = not mp.get_property_bool("deband", false)
            mp.set_property_bool("deband", next_val)
            if show_osd then
                mp.osd_message("Deband: " .. (next_val and "ON" or "OFF"))
            end
            refresh_menu()
        end

        local function reset_all(show_osd)
            for _, p in ipairs(PARAMS) do
                mp.set_property_number(p.prop, p.default)
            end
            if show_osd then
                mp.osd_message("All Color & Quality Settings Reset")
            end
            refresh_menu()
        end

        mp.register_script_message(CALLBACK_MSG, function(json)
            local event = utils.parse_json(json)
            if type(event) ~= "table" then
                return
            end

            if event.type == "close" then
                menu_open = false
                schedule_curtain_restore()
                return
            end

            if event.type == "activate" then
                local val = event.value
                if val == "reset-all" then
                    reset_all(false)
                elseif val == "deband" then
                    toggle_deband(false)
                elseif PARAM_BY_PROP[val] then
                    local p = PARAM_BY_PROP[val]
                    local step = resolve_step(p, event.ctrl, event.shift)
                    if event.action == "dec" then
                        adjust_prop(val, -step, false)
                    elseif event.action == "inc" then
                        adjust_prop(val, step, false)
                    elseif event.action == "reset" then
                        reset_prop(val, false)
                    end
                end
                return
            end

            if event.type == "key" and event.selected_item then
                local val = event.selected_item.value
                if val == "deband" and (event.key == "left" or event.key == "right") then
                    toggle_deband(false)
                    return
                end
                local p = PARAM_BY_PROP[val]
                if not p then
                    return
                end

                if event.key == "left" then
                    adjust_prop(val, -resolve_step(p, event.ctrl, event.shift), false)
                elseif event.key == "right" then
                    adjust_prop(val, resolve_step(p, event.ctrl, event.shift), false)
                elseif event.key == "del" or event.key == "r" then
                    reset_prop(val, false)
                end
            end
        end)

        mp.register_event("shutdown", function()
            cancel_curtain_restore()
            if curtain_hidden then
                set_curtain_hidden(false)
            end
        end)

        -- Public inter-script API & keybinding
        mp.add_key_binding(nil, "color-quality", toggle_menu)
        mp.register_script_message("color-quality", toggle_menu)
        mp.register_script_message("color-adjust", function(prop, delta_str)
            local delta = tonumber(delta_str)
            if prop and delta then
                adjust_prop(prop, delta, true)
            end
        end)
        mp.register_script_message("color-reset", function(prop)
            if prop then
                reset_prop(prop, true)
            end
        end)
        mp.register_script_message("color-reset-all", function()
            reset_all(true)
        end)
    end
end

-- ==============================================================================
-- Keyboard Layout Remapper (Config-Driven, Loaded Once at Startup)
-- ==============================================================================
if o.keyboard_layout and o.keyboard_layout ~= "" and s_lower(o.keyboard_layout) ~= "off" then
    do
        local active = {}
        for name in o.keyboard_layout:gmatch("[^,]+") do
            local clean = s_lower(s_match(name, "^%s*(.-)%s*$") or "")
            if clean ~= "" then
                active[clean] = true
            end
        end

        local layout_path = mp.command_native({ "expand-path", "~~/script-opts/stbx_layouts.conf" })
        local f = layout_path and io.open(layout_path, "r")
        if f then
            local prefixes = { "" }
            local bind_id = 0
            local mode = nil -- "modifiers" | "base" | "shift" | "direct" | "override" | "vk"
            local current_lang_id = nil
            local bypass_override = {}
            local vk_rules = {} -- src_char -> list of { vk, dst, need_shift, last }
            local pending_base = {}
            local pending_shift = {}
            local pending_direct = {}

            -- Optional Win32 keyboard helpers (only initialized on Windows when needed)
            local win_user32 = nil
            local win_ffi = nil
            local win_init_done = false
            local function ensure_win_user32()
                if not win_init_done then
                    win_init_done = true
                    if is_win_os then
                        local ok, ffi_mod = pcall(require, "ffi")
                        if ok and ffi_mod then
                            local def_ok = pcall(function()
                                ffi_mod.cdef([[
                                    void* GetForegroundWindow(void);
                                    unsigned long GetWindowThreadProcessId(void* hWnd, unsigned long* lpdwProcessId);
                                    void* GetKeyboardLayout(unsigned long idThread);
                                    short GetAsyncKeyState(int vKey);
                                ]])
                                win_user32 = ffi_mod.load("user32")
                                win_ffi = ffi_mod
                            end)
                            if not def_ok then
                                win_user32 = nil
                                win_ffi = nil
                            end
                        end
                    end
                end
                return win_user32 ~= nil and win_ffi ~= nil
            end

            local function is_win_primary_lang(target_lang)
                if not target_lang or not ensure_win_user32() then
                    return false
                end
                local hwnd = win_user32.GetForegroundWindow()
                local tid = hwnd ~= nil and win_user32.GetWindowThreadProcessId(hwnd, nil) or 0
                local hkl = win_user32.GetKeyboardLayout(tid)
                local lang = tonumber(win_ffi.cast("uintptr_t", hkl)) % 65536
                return (lang % 1024) == target_lang
            end

            local function is_vk_down(vk)
                return ensure_win_user32() and win_user32.GetAsyncKeyState(vk) < 0
            end

            local US_VK_MAP = {
                ["`"] = 0xC0,
                ["-"] = 0xBD,
                ["="] = 0xBB,
                ["["] = 0xDB,
                ["]"] = 0xDD,
                ["\\"] = 0xDC,
                [";"] = 0xBA,
                ["'"] = 0xDE,
                [","] = 0xBC,
                ["."] = 0xBE,
                ["/"] = 0xBF,
            }

            local function parse_dst_vk(dst_key)
                local need_shift, need_ctrl, need_alt = false, false, false
                local base = dst_key
                while true do
                    local mod, rest = base:match("^([%a]+)%+(.+)$")
                    if not mod then
                        break
                    end
                    local m = s_lower(mod)
                    if m == "shift" then
                        need_shift = true
                    elseif m == "ctrl" then
                        need_ctrl = true
                    elseif m == "alt" then
                        need_alt = true
                    end
                    base = rest
                end
                local vk = nil
                if #base == 1 then
                    local b = string.byte(base)
                    if b >= 65 and b <= 90 then
                        need_shift = true
                        vk = b
                    elseif b >= 97 and b <= 122 then
                        vk = b - 32
                    elseif b >= 48 and b <= 57 then
                        vk = b
                    else
                        vk = US_VK_MAP[base]
                    end
                end
                return vk, need_shift, need_ctrl, need_alt
            end

            local function dispatch_underlying_binding(src_key, self_name)
                local bindings = mp.get_property_native("input-bindings") or {}
                local best_cmd = nil
                local best_prio = -1
                local self_tag = "/" .. self_name
                for _, b in ipairs(bindings) do
                    local prio = tonumber(b.priority) or -1
                    local cmd = b.cmd
                    if b.key == src_key and prio >= 0 and type(cmd) == "string" and not cmd:find(self_tag, 1, true) then
                        if prio >= best_prio then
                            best_prio = prio
                            best_cmd = cmd
                        end
                    end
                end
                if best_cmd then
                    local clean_cmd = best_cmd:gsub("^nonscalable%s+", "")
                    if clean_cmd ~= "" and clean_cmd ~= "ignore" then
                        mp.command(clean_cmd)
                    end
                end
            end

            local function bind_override(src_key, dst_key, lang_id)
                bind_id = bind_id + 1
                local name = "_sb_kl_ov_" .. bind_id
                local target_vk, need_shift, need_ctrl, need_alt = parse_dst_vk(dst_key)
                local function handler()
                    if bypass_override[src_key] then
                        bypass_override[src_key] = nil
                        dispatch_underlying_binding(src_key, name)
                        return
                    end
                    if not mp.get_property_bool("input-ime", false) and is_win_primary_lang(lang_id) then
                        local vk_matched = true
                        if target_vk then
                            vk_matched = is_vk_down(target_vk)
                                and (is_vk_down(0x10) == need_shift)
                                and (is_vk_down(0x11) == need_ctrl)
                                and (is_vk_down(0x12) == need_alt)
                        end
                        if vk_matched then
                            mp.commandv("keypress", dst_key)
                            return
                        end
                    end
                    dispatch_underlying_binding(src_key, name)
                end
                mp.add_forced_key_binding(src_key, name, handler, { repeatable = true })
            end

            for line in f:lines() do
                local trimmed = s_match(line, "^%s*(.-)%s*$")
                if trimmed ~= "" and trimmed:sub(1, 1) ~= "#" then
                    local sec = trimmed:match("^%[(.+)%]$")
                    if sec then
                        local sec_low = s_lower(s_match(sec, "^%s*(.-)%s*$"))
                        current_lang_id = nil
                        if sec_low == "modifiers" then
                            mode = "modifiers"
                        else
                            local ov_name = sec_low:match("^([^:]+):override$")
                            local vk_name = sec_low:match("^([^:]+):vk$")
                            local sh_name = sec_low:match("^([^:]+):shift$")
                            local dir_name = sec_low:match("^([^:]+):direct$")
                            if ov_name then
                                mode = active[ov_name] and "override" or nil
                            elseif vk_name then
                                mode = active[vk_name] and "vk" or nil
                            elseif sh_name then
                                mode = active[sh_name] and "shift" or nil
                            elseif dir_name then
                                mode = active[dir_name] and "direct" or nil
                            else
                                mode = active[sec_low] and "base" or nil
                            end
                        end
                    elseif mode == "modifiers" then
                        local raw = trimmed:match("^prefixes%s*=%s*(.*)$")
                        if raw ~= nil then
                            prefixes = {}
                            for p in (raw .. ","):gmatch("([^,]*),") do
                                t_insert(prefixes, s_match(p, "^%s*(.-)%s*$"))
                            end
                            if #prefixes == 0 then
                                prefixes = { "" }
                            end
                        end
                    elseif mode == "override" then
                        local lid = trimmed:match("^lang_id%s*=%s*(.+)$")
                        if lid then
                            current_lang_id = tonumber(lid)
                        elseif current_lang_id then
                            local src_key, dst_key = trimmed:match("^(.-)=(.+)$")
                            if src_key and src_key ~= "" and dst_key and dst_key ~= "" then
                                bind_override(src_key, dst_key, current_lang_id)
                            end
                        end
                    elseif mode == "vk" then
                        local chars_str, vk_hex, dst_key = trimmed:match("^(.-)=([^:]+):(.+)$")
                        local vk_code = vk_hex and tonumber(vk_hex)
                        if chars_str and vk_code and dst_key and dst_key ~= "" then
                            local rule = {
                                vk = vk_code,
                                dst = dst_key,
                                need_shift = s_lower(dst_key):sub(1, 6) == "shift+",
                                last = 0,
                            }
                            for ch in chars_str:gmatch("[^,]+") do
                                local clean_ch = s_match(ch, "^%s*(.-)%s*$")
                                if clean_ch ~= "" then
                                    if not vk_rules[clean_ch] then
                                        vk_rules[clean_ch] = {}
                                    end
                                    t_insert(vk_rules[clean_ch], rule)
                                end
                            end
                        end
                    elseif mode == "shift" then
                        local src_key, dst_key = trimmed:match("^(.-)=(.+)$")
                        if src_key and src_key ~= "" and dst_key and dst_key ~= "" then
                            t_insert(pending_shift, { src = src_key, dst = dst_key })
                        end
                    elseif mode == "direct" then
                        local src_key, dst_key = trimmed:match("^(.-)=(.+)$")
                        if src_key and src_key ~= "" and dst_key and dst_key ~= "" then
                            t_insert(pending_direct, { src = src_key, dst = dst_key })
                        end
                    elseif mode == "base" then
                        local src_key, dst_key = trimmed:match("^(.-)=(.+)$")
                        if src_key and src_key ~= "" and dst_key and dst_key ~= "" then
                            t_insert(pending_base, { src = src_key, dst = dst_key })
                        end
                    end
                end
            end
            f:close()

            local function try_vk_rules(rules, pref, force_shift)
                if not rules then
                    return false
                end
                local shift_down = force_shift or is_vk_down(0x10)
                for _, rule in ipairs(rules) do
                    if rule.need_shift == shift_down and is_vk_down(rule.vk) then
                        local now = mp.get_time()
                        if now - rule.last > 0.05 then
                            rule.last = now
                            local vk_target = pref .. rule.dst
                            bypass_override[vk_target] = true
                            mp.commandv("keypress", vk_target)
                        end
                        return true
                    end
                end
                return false
            end

            for _, entry in ipairs(pending_direct) do
                local rules = vk_rules[entry.src]
                local target = entry.dst
                bind_id = bind_id + 1
                mp.add_key_binding(entry.src, "_sb_kl_" .. bind_id, function()
                    if try_vk_rules(rules, "", false) then
                        return
                    end
                    bypass_override[target] = true
                    mp.commandv("keypress", target)
                end, { repeatable = true })
            end

            for _, entry in ipairs(pending_shift) do
                local rules = vk_rules[entry.src]
                for _, prefix in ipairs(prefixes) do
                    if not s_lower(prefix):find("shift", 1, true) then
                        bind_id = bind_id + 1
                        local target = prefix .. entry.dst
                        local pref = prefix
                        mp.add_key_binding(prefix .. entry.src, "_sb_kl_" .. bind_id, function()
                            if try_vk_rules(rules, pref, true) then
                                return
                            end
                            bypass_override[target] = true
                            mp.commandv("keypress", target)
                        end, { repeatable = true })
                    end
                end
            end

            for _, entry in ipairs(pending_base) do
                local rules = vk_rules[entry.src]
                for _, prefix in ipairs(prefixes) do
                    bind_id = bind_id + 1
                    local target = prefix .. entry.dst
                    local pref = prefix
                    mp.add_key_binding(prefix .. entry.src, "_sb_kl_" .. bind_id, function()
                        if try_vk_rules(rules, pref, false) then
                            return
                        end
                        bypass_override[target] = true
                        mp.commandv("keypress", target)
                    end, { repeatable = true })
                end
            end
        end
    end
end

-- ==============================================================================
-- Seek Undo / Redo (Event-Driven, Zero Periodic Timers)
-- ==============================================================================
if o.enable_undo_redo == "yes" then
    do
        local seek_stack = {}
        local stack_idx = 0
        local max_entries = 50
        local ignore_seek = false
        local burst_origin = nil
        local debounce_timer = nil

        local function fmt_pos(sec)
            sec = m_max(0, m_floor(sec or 0))
            local h = m_floor(sec / 3600)
            local m = m_floor((sec % 3600) / 60)
            local s = sec % 60
            return h > 0 and s_format("%02d:%02d:%02d", h, m, s) or s_format("%02d:%02d", m, s)
        end

        local function reset_stack()
            if debounce_timer then
                debounce_timer:kill()
                debounce_timer = nil
            end
            seek_stack = {}
            stack_idx = 0
            burst_origin = nil
            ignore_seek = false
        end

        local function push_pos(pos)
            if not pos then
                return
            end
            if stack_idx > 0 and m_abs(seek_stack[stack_idx] - pos) < 0.5 then
                return
            end
            for i = #seek_stack, stack_idx + 1, -1 do
                seek_stack[i] = nil
            end
            t_insert(seek_stack, pos)
            if #seek_stack > max_entries then
                t_remove(seek_stack, 1)
            end
            stack_idx = #seek_stack
        end

        local function commit_burst()
            debounce_timer = nil
            local settled = mp.get_property_number("time-pos")
            if burst_origin ~= nil then
                push_pos(burst_origin)
                burst_origin = nil
            end
            if settled ~= nil then
                push_pos(settled)
            end
        end

        register_on_file_loaded(function()
            reset_stack()
            local start_pos = mp.get_property_number("time-pos", 0) or 0
            push_pos(start_pos)
        end)

        mp.register_event("end-file", reset_stack)

        mp.register_event("seek", function()
            if ignore_seek then
                ignore_seek = false
                return
            end
            if not mp.get_property("path") then
                return
            end
            if burst_origin == nil then
                burst_origin = last_tracked_time_pos or 0
            end
            if debounce_timer then
                debounce_timer:kill()
            end
            debounce_timer = mp.add_timeout(0.45, commit_burst)
        end)

        local function do_undo()
            if debounce_timer then
                debounce_timer:kill()
                commit_burst()
            end
            if stack_idx <= 1 then
                mp.osd_message("No Undo Available", 1.5)
                return
            end
            stack_idx = stack_idx - 1
            local target = seek_stack[stack_idx]
            ignore_seek = true
            mp.commandv("seek", tostring(target), "absolute", "exact")
            mp.osd_message("Undo → " .. fmt_pos(target), 1.5)
        end

        local function do_redo()
            if debounce_timer then
                debounce_timer:kill()
                commit_burst()
            end
            if stack_idx >= #seek_stack then
                mp.osd_message("No Redo Available", 1.5)
                return
            end
            stack_idx = stack_idx + 1
            local target = seek_stack[stack_idx]
            ignore_seek = true
            mp.commandv("seek", tostring(target), "absolute", "exact")
            mp.osd_message("Redo → " .. fmt_pos(target), 1.5)
        end

        mp.add_key_binding(nil, "undo", do_undo)
        mp.add_key_binding(nil, "redo", do_redo)
        mp.register_script_message("undo", do_undo)
        mp.register_script_message("redo", do_redo)
    end
end
