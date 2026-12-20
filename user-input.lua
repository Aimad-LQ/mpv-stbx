-- ==============================================================================
-- mpv-user-input (Modified Version)
-- Originally created by CogentRedTester (https://github.com/CogentRedTester/mpv-user-input)
-- Modified by Aimad-LQ specifically for seamless integration with uosc UI
-- Licensed under the MIT License
-- ==============================================================================

local mp = require 'mp'
local msg = require 'mp.msg'
local utils = require 'mp.utils'
local options = require 'mp.options'
local assdraw = require 'mp.assdraw'

local opts = {
    scale = 1.0,
    font = mp.get_property("osd-font", "sans-serif"),
    font_size = 18,
}

options.read_options(opts, "user_input")

local API_VERSION = "0.1.0"
local API_MAJOR_MINOR = API_VERSION:match("%d+%.%d+")

local co = nil
local queue  = {}
local active_ids = {}
local histories = {}
local request = nil

local line = ''
local was_paused_by_us = false
local repl_active = false
local insert_mode = false
local cursor = 1
local key_bindings = {}
local global_margin_y = 0

local function ass_escape(str)
    str = str:gsub('\\', '\\\239\187\191')
    str = str:gsub('{', '\\{')
    str = str:gsub('}', '\\}')
    str = str:gsub('\n', '\239\187\191\\N')
    str = str:gsub('\\N ', '\\N\\h')
    str = str:gsub('^ ', '\\h')
    return str
end

local function update()
    local dpi_scale = mp.get_property_native("display-hidpi-scale", 1.0)
    dpi_scale = dpi_scale * opts.scale

    local screenx, screeny, aspect = mp.get_osd_size()
    screenx = screenx / dpi_scale
    screeny = screeny / dpi_scale

    if not repl_active then
        mp.set_osd_ass(screenx, screeny, '')
        return
    end

    local ass = assdraw.ass_new()
    
    ass:new_event()
    ass:pos(0, 0)
    ass:an(7)
    ass:append('{\\r\\1a&H88&\\1c&H000000&\\bord0\\shad0\\p1}m 0 0 l ' .. screenx .. ' 0 l ' .. screenx .. ' ' .. screeny .. ' l 0 ' .. screeny .. '{\\p0}')

    ass:new_event()
    ass:pos(25, 25)
    ass:an(7)
    ass:append('{\\r\\fn' .. opts.font .. '\\fs' .. (opts.font_size * 0.8) .. '\\b1\\1c&HAAAAAA&\\bord0\\shad0}Press ESC to cancel, ENTER to save')

    local prompt_str = request.text or ""
    prompt_str = prompt_str:gsub(":%s*$", "")

    local box_w = 600 
    local box_h = opts.font_size * 4.5 
    local r = 8 
    
    local cx, cy = screenx / 2, screeny / 2
    local x0, y0 = cx - box_w/2, cy - box_h/2
    local x1, y1 = cx + box_w/2, cy + box_h/2

    ass:new_event()
    ass:pos(0, 0)
    ass:an(7)
    local bg_color = "&H111111&"
    ass:append(string.format('{\\r\\1a&H00&\\1c%s\\3a&H00&\\3c%s\\bord%d\\shad0\\p1}m %d %d l %d %d l %d %d l %d %d{\\p0}', 
        bg_color, bg_color, r, x0+r, y0+r, x1-r, y0+r, x1-r, y1-r, x0+r, y1-r))

    ass:new_event()
    ass:pos(cx, y0 + opts.font_size * 0.8)
    ass:an(5) 
    ass:append('{\\r\\fn' .. opts.font .. '\\fs' .. (opts.font_size * 0.95) .. '\\b1\\1c&HFFFFFF&\\bord0\\shad0}' .. prompt_str)

    ass:new_event()
    ass:pos(0,0)
    ass:an(7)
    local line_y = y0 + opts.font_size * 1.8
    ass:append(string.format('{\\r\\1a&H00&\\1c&H333333&\\bord0\\shad0\\p1}m %d %d l %d %d l %d %d l %d %d{\\p0}', 
        x0 + 15, line_y, x1 - 15, line_y, x1 - 15, line_y + 1, x0 + 15, line_y + 1))

    local cglyph = '{\\1c&H00A8FF&}|{\\1c&HFFFFFF&}'

    local before_cur = ass_escape(line:sub(1, cursor - 1))
    local after_cur = ass_escape(line:sub(cursor))
    local style = '{\\r\\fn' .. opts.font .. '\\fs' .. opts.font_size .. '\\1c&HFFFFFF&\\bord0\\shad0}'
    
    ass:new_event()
    local input_y = line_y + (opts.font_size * 0.5)
    ass:pos(cx, input_y)
    ass:an(8) 
    
    ass:append(string.format('{\\clip(%d,%d,%d,%d)}', x0 + 10, line_y + 2, x1 - 10, y1 - 5))
    ass:append(style .. before_cur)
    ass:append(cglyph)
    ass:append(style .. after_cur)

    mp.set_osd_ass(screenx, screeny, ass.text)
end

local function next_utf8(str, pos)
    if pos > str:len() then return pos end
    repeat pos = pos + 1
    until pos > str:len() or str:byte(pos) < 0x80 or str:byte(pos) > 0xbf
    return pos
end

local function prev_utf8(str, pos)
    if pos <= 1 then return pos end
    repeat pos = pos - 1
    until pos <= 1 or str:byte(pos) < 0x80 or str:byte(pos) > 0xbf
    return pos
end

local function handle_char_input(c)
    if insert_mode then line = line:sub(1, cursor - 1) .. c .. line:sub(next_utf8(line, cursor))
    else line = line:sub(1, cursor - 1) .. c .. line:sub(cursor) end
    cursor = cursor + #c
    update()
end

local function handle_backspace()
    if cursor <= 1 then return end
    local prev = prev_utf8(line, cursor)
    line = line:sub(1, prev - 1) .. line:sub(cursor)
    cursor = prev
    update()
end

local function handle_del()
    if cursor > line:len() then return end
    line = line:sub(1, cursor - 1) .. line:sub(next_utf8(line, cursor))
    update()
end

local function handle_ins() insert_mode = not insert_mode end
local function next_char(amount) cursor = next_utf8(line, cursor); update() end
local function prev_char(amount) cursor = prev_utf8(line, cursor); update() end

local function clear()
    line = ''
    cursor = 1
    insert_mode = false
    request.history.pos = #request.history.list + 1
    update()
end

local function maybe_exit()
    if line ~= '' then handle_del() end
end

local function handle_esc()
    coroutine.resume(co, { line = nil, err = "exited" })
end

local function handle_enter()
    if request.history.list[#request.history.list] ~= line and line ~= "" then
        request.history.list[#request.history.list + 1] = line
    end
    coroutine.resume(co, { line = line })
end

local function go_history(new_pos)
    local old_pos = request.history.pos
    request.history.pos = new_pos
    if request.history.pos > #request.history.list + 1 then request.history.pos = #request.history.list + 1
    elseif request.history.pos < 1 then request.history.pos = 1 end
    if request.history.pos == old_pos then return end
    if old_pos == #request.history.list + 1 and line ~= '' and request.history.list[#request.history.list] ~= line then
        request.history.list[#request.history.list + 1] = line
    end
    if request.history.pos <= #request.history.list then line = request.history.list[request.history.pos]
    else line = '' end
    cursor = line:len() + 1
    insert_mode = false
    update()
end

local function move_history(amount) go_history(request.history.pos + amount) end
local function handle_pgup() go_history(1) end
local function handle_pgdown() go_history(#request.history.list + 1) end
local function prev_word() cursor = line:len() - select(2, line:reverse():find('%s*[^%s]*', line:len() - cursor + 2)) + 1; update() end
local function next_word() cursor = select(2, line:find('%s*[^%s]*', cursor)) + 1; update() end
local function go_home() cursor = 1; update() end
local function go_end() cursor = line:len() + 1; update() end

local function del_word()
    local before_cur = line:sub(1, cursor - 1)
    local after_cur = line:sub(cursor)
    before_cur = before_cur:gsub('[^%s]+%s*$', '', 1)
    line = before_cur .. after_cur
    cursor = before_cur:len() + 1
    update()
end

local function del_next_word()
    if cursor > line:len() then return end
    local before_cur = line:sub(1, cursor - 1)
    local after_cur = line:sub(cursor)
    after_cur = after_cur:gsub('^%s*[^%s]+', '', 1)
    line = before_cur .. after_cur
    update()
end

local function del_to_eol() line = line:sub(1, cursor - 1); update() end
local function del_to_start() line = line:sub(cursor); cursor = 1; update() end

local function get_clipboard(clip)
    local platform = mp.get_property_native('options/vo-mmcss-profile') and 'windows' or (os.getenv('WAYLAND_DISPLAY') and 'wayland' or (mp.get_property_native('options/macos-force-dedicated-gpu') and 'macos' or 'x11'))
    if platform == 'x11' then
        local res = utils.subprocess({ args = { 'xclip', '-selection', clip and 'clipboard' or 'primary', '-out' }, playback_only = false })
        if not res.error then return res.stdout end
    elseif platform == 'wayland' then
        local res = utils.subprocess({ args = { 'wl-paste', clip and '-n' or  '-np' }, playback_only = false })
        if not res.error then return res.stdout end
    elseif platform == 'windows' then
        local res = utils.subprocess({
            args = { 'powershell', '-NoProfile', '-Command', [[& { Trap { Write-Error -ErrorRecord $_; Exit 1 }; $clip = ""; if (Get-Command "Get-Clipboard" -errorAction SilentlyContinue) { $clip = Get-Clipboard -Raw -Format Text -TextFormatType UnicodeText } else { Add-Type -AssemblyName PresentationCore; $clip = [Windows.Clipboard]::GetText() }; $clip = $clip -Replace "`r",""; $u8clip = [System.Text.Encoding]::UTF8.GetBytes($clip); [Console]::OpenStandardOutput().Write($u8clip, 0, $u8clip.Length) }]] }, playback_only = false,
        })
        if not res.error then return res.stdout end
    elseif platform == 'macos' then
        local res = utils.subprocess({ args = { 'pbpaste' }, playback_only = false })
        if not res.error then return res.stdout end
    end
    return ''
end

local function paste(clip)
    local text = get_clipboard(clip)
    local before_cur = line:sub(1, cursor - 1)
    local after_cur = line:sub(cursor)
    line = before_cur .. text .. after_cur
    cursor = cursor + text:len()
    update()
end

local function get_bindings()
    local bindings = {
        { 'mbtn_left',   handle_esc                             },
        { 'mbtn_right',  handle_esc                             },
        { 'esc',         handle_esc                             },
        { 'enter',       handle_enter                           },
        { 'kp_enter',    handle_enter                           },
        { 'shift+enter', function() handle_char_input('\n') end },
        { 'ctrl+j',      handle_enter                           },
        { 'ctrl+m',      handle_enter                           },
        { 'bs',          handle_backspace                       },
        { 'shift+bs',    handle_backspace                       },
        { 'ctrl+h',      handle_backspace                       },
        { 'del',         handle_del                             },
        { 'shift+del',   handle_del                             },
        { 'ins',         handle_ins                             },
        { 'shift+ins',   function() paste(false) end            },
        { 'mbtn_mid',    function() paste(false) end            },
        { 'left',        function() prev_char() end             },
        { 'ctrl+b',      function() prev_char() end             },
        { 'right',       function() next_char() end             },
        { 'ctrl+f',      function() next_char() end             },
        { 'up',          function() move_history(-1) end        },
        { 'ctrl+p',      function() move_history(-1) end        },
        { 'wheel_up',    function() move_history(-1) end        },
        { 'down',        function() move_history(1) end         },
        { 'ctrl+n',      function() move_history(1) end         },
        { 'wheel_down',  function() move_history(1) end         },
        { 'wheel_left',  function() end                         },
        { 'wheel_right', function() end                         },
        { 'ctrl+left',   prev_word                              },
        { 'alt+b',       prev_word                              },
        { 'ctrl+right',  next_word                              },
        { 'alt+f',       next_word                              },
        { 'ctrl+a',      go_home                                },
        { 'home',        go_home                                },
        { 'ctrl+e',      go_end                                 },
        { 'end',         go_end                                 },
        { 'pgup',        handle_pgup                            },
        { 'pgdwn',       handle_pgdown                          },
        { 'ctrl+c',      clear                                  },
        { 'ctrl+d',      maybe_exit                             },
        { 'ctrl+k',      del_to_eol                             },
        { 'ctrl+u',      del_to_start                           },
        { 'ctrl+v',      function() paste(true) end             },
        { 'meta+v',      function() paste(true) end             },
        { 'ctrl+bs',     del_word                               },
        { 'ctrl+w',      del_word                               },
        { 'ctrl+del',    del_next_word                          },
        { 'alt+d',       del_next_word                          },
        { 'kp_dec',      function() handle_char_input('.') end  },
    }

    for i = 0, 9 do bindings[#bindings + 1] = {'kp' .. i, function() handle_char_input('' .. i) end} end
    return bindings
end

local function text_input(info)
    if info.key_text and (info.event == "press" or info.event == "down" or info.event == "repeat") then
        handle_char_input(info.key_text)
    end
end

local function define_key_bindings()
    if #key_bindings > 0 then return end
    for _, bind in ipairs(get_bindings()) do
        local name = "_userinput_" .. bind[1]
        key_bindings[#key_bindings + 1] = name
        mp.add_forced_key_binding(bind[1], name, bind[2], {repeatable = true})
    end
    mp.add_forced_key_binding("any_unicode", "_userinput_text", text_input, {repeatable = true, complex = true})
    key_bindings[#key_bindings + 1] = "_userinput_text"
end

local function undefine_key_bindings()
    for _, name in ipairs(key_bindings) do mp.remove_key_binding(name) end
    key_bindings = {}
end

local function set_active(active)
    if active == repl_active then return end
    if active then
        was_paused_by_us = mp.get_property_native("pause") == false
        if was_paused_by_us then mp.set_property_native("pause", true) end

        repl_active = true
        insert_mode = false
        define_key_bindings()
    else
        if was_paused_by_us then
            mp.set_property_native("pause", false)
            was_paused_by_us = false
        end

        clear()
        repl_active = false
        undefine_key_bindings()
        collectgarbage()
    end
    update()
end

mp.observe_property("user-data/osc/margins", "native", function(_, val)
    if val then global_margins = val else global_margins = { t = 0, b = 0 } end
    update()
end)

mp.observe_property('osd-width', 'native', update)
mp.observe_property('osd-height', 'native', update)
mp.observe_property('display-hidpi-scale', 'native', update)

local function send_response(res)
    if res.source then mp.commandv("script-message-to", res.source, res.response, (utils.format_json(res)))
    else mp.commandv("script-message", res.response, (utils.format_json(res))) end
end

function push_request(req)
    if active_ids[req.id] then
        if req.replace then
            for i, q_req in ipairs(queue) do
                if q_req.id == req.id then
                    send_response{ err = "replaced", response = q_req.response, source = q_req.source }
                    queue[i] = req
                    if i == 1 then request = req end
                end
            end
            update()
            return
        end

        if not req.queueable then
            send_response{ err = "already_queued", response = req.response, source = req.source }
            return
        end
    end

    table.insert(queue, req)
    active_ids[req.id] = (active_ids[req.id] or 0) + 1
    if #queue == 1 then coroutine.resume(co) end
    update()
end

function remove_request(index)
    local req = table.remove(queue, index)
    active_ids[req.id] = active_ids[req.id] - 1
    if active_ids[req.id] == 0 then active_ids[req.id] = nil end
    return req
end

local function driver()
    while (true) do
        while queue[1] do
            request = queue[1]
            line = request.default_input
            cursor = request.cursor_pos

            if repl_active then update() else set_active(true) end

            res = coroutine.yield()
            if res then
                res.source, res.response = request.source, request.response
                send_response(res)
                remove_request(1)
            end
        end

        set_active(false)
        coroutine.yield()
    end
end

co = coroutine.create(driver)

local function cancel_input_request(pred)
    for i = #queue, 1, -1 do
        if pred(i) then
            req = remove_request(i)
            send_response{ err = "cancelled", response = req.response, source = req.source }
            if i == 1 then
                local old_line = line
                if old_line ~= "" then table.insert(histories[req.id].list, old_line) end
                clear()
                coroutine.resume(co)
            end
        end
    end
end

mp.register_script_message("cancel-user-input/uid", function(uid) cancel_input_request(function(i) return queue[i].response == uid end) end)
mp.register_script_message("cancel-user-input/id", function(id) cancel_input_request(function(i) return queue[i].id == id end) end)

local function format_request_fields(req)
    assert(req.version, "input requests require an API version string")
    if not string.find(req.version, API_MAJOR_MINOR, 1, true) then error(("input request has invalid version: expected %s.x, got %s"):format(API_MAJOR_MINOR, req.version)) end
    assert(req.response, "input requests require a response string")
    assert(req.id, "input requests require an id string")

    req.text = ass_escape(req.request_text or "")
    req.default_input = req.default_input or ""
    req.cursor_pos = tonumber(req.cursor_pos) or 1
    req.id = req.id or "mpv"

    if req.cursor_pos ~= 1 then
        if req.cursor_pos  < 1 then req.cursor_pos  = 1
        elseif req.cursor_pos  > #req.default_input then req.cursor_pos  = #req.default_input + 1 end
    end

    if not histories[req.id] then histories[req.id] = {pos = 1, list = {}} end
    req.history = histories[req.id]
    return req
end

mp.register_script_message("update-user-input/uid", function(uid, req_opts)
    req_opts = utils.parse_json(req_opts)
    req_opts.response = uid
    for i, req in ipairs(queue) do
        if req.response == uid then
            local success, result = pcall(format_request_fields, req_opts)
            if not success then return msg.error(result) end

            queue[i] = result
            if i == 1 then request = queue[1] end
            update()
            return
        end
    end
end)

local function input_request(req)
    req = format_request_fields(req)
    push_request(req)
end

mp.register_script_message("request-user-input", function(req)
    msg.debug(req)
    req = utils.parse_json(req)
    local success, err = pcall(input_request, req)
    if not success then
        send_response{ err = err, response = req.response, source = req.source}
        msg.error(err)
    end
end)