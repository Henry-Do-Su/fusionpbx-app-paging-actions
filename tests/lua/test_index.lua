--      test_index.lua - runs the real index.lua (the dialplan and API entry point)
--      with mocked `freeswitch` and `session` objects on top of fake_switch.lua.
--
--      Run from the repository root:   lua tests/lua/test_index.lua   (Lua 5.2+)

local here = arg and arg[0] and arg[0]:match("^(.*)/[^/]+$") or "."
local root = here .. "/../.."
local scripts = root .. "/resources/scripts"
local Fake = assert(loadfile(here .. "/fake_switch.lua"))()

local passed, failed, current = 0, 0, ""
local function check(cond, what)
        if cond then passed = passed + 1 else
                failed = failed + 1
                print("  FAIL [" .. current .. "] " .. tostring(what))
        end
end
local function eq(got, want, what)
        check(got == want, (what or "") .. " (got " .. tostring(got) .. ", want " .. tostring(want) .. ")")
end
local function test(name, fn)
        current = name
        local ok, err = pcall(fn)
        if not ok then failed = failed + 1 print("  ERROR [" .. name .. "] " .. tostring(err)) end
end

local UUID   = "d1ae5f52-fffa-459d-a182-9d0649a96280"
local DOMAIN = "school.example.com"
local FILE   = "/var/lib/freeswitch/recordings/school.example.com/lockdown.wav"
local CONF   = "pa-" .. UUID .. "@" .. DOMAIN

-- A world: one fake switch plus the glue that lets index.lua run inside it.
local function world(opts)
        opts = opts or {}
        opts.files = opts.files or { [FILE] = 30 }
        local f = Fake.new(opts)
        local w = { fake = f, console = {}, luarun = {} }

        local run_index -- forward declaration

        local function api_call(cmd)
                -- luarun starts a new detached script, exactly like the real thing
                local script, rest = cmd:match("^luarun (%S+)%s*(.*)$")
                if script then
                        w.luarun[#w.luarun + 1] = cmd
                        local argv = { [0] = script }
                        for a in rest:gmatch("%S+") do argv[#argv + 1] = a end
                        run_index(nil, argv, 0)
                        return "+OK\n"
                end
                return f:api(cmd)
        end

        local freeswitch = {
                API = function() return { executeString = function(_, cmd) return api_call(cmd) end } end,
                consoleLog = function(level, msg) w.console[#w.console + 1] = level .. " " .. msg end,
                msleep = function(ms) coroutine.yield(ms) end,
                getGlobalVariable = function() return scripts end,
        }

        -- run index.lua as a "thread" with its own session and argv
        run_index = function(session, argv, delay)
                return f:spawn(function()
                        local env = setmetatable({
                                freeswitch = freeswitch, session = session, argv = argv or { [0] = "index.lua" },
                                scripts_dir = scripts,
                                -- the fake switch has its own clock and its own "disk"
                                os = setmetatable({ time = function() return math.floor(f:now()) end }, { __index = os }),
                                io = setmetatable({ open = function(path)
                                        if f.files[path] then return { close = function() end } end
                                        return nil
                                end }, { __index = io }),
                                -- FusionPBX's config module is not present in the tests
                                require = function(name)
                                        if name == "resources.functions.config" then return true end
                                        return require(name)
                                end,
                        }, { __index = _G })
                        local chunk = assert(loadfile(scripts .. "/app/paging_actions/index.lua", "t", env))
                        chunk()
                        return "done"
                end, delay)
        end
        w.run_index = run_index

        -- a caller dialling a code: returns the session mock and its thread handle
        function w.dial(ext, vars, delay, behaviour)
                behaviour = behaviour or {}
                local uuid = f:add_plain_channel(ext)
                local s = { uuid = uuid, executed = {}, vars = {}, hung_up = false }
                local channel_vars = { uuid = uuid, sip_from_user = ext, domain_name = DOMAIN }
                for k, v in pairs(vars) do channel_vars[k] = v end
                local function alive() return f.channels[uuid] ~= nil end
                local function end_call()
                        if s.hung_up then return end
                        s.hung_up = true
                        f:kill(uuid)
                        -- FreeSWITCH runs api_hangup_hook when the channel goes away
                        if s.vars.api_hangup_hook then f:api(s.vars.api_hangup_hook) end
                end
                s.end_call = end_call
                function s:ready() return alive() end
                function s:answer() end
                function s:sleep(ms) if alive() then coroutine.yield(ms) end end
                function s:getVariable(k) return channel_vars[k] end
                function s:setVariable(k, v)
                        self.vars[k] = v
                        -- FreeSWITCH deletes a channel variable that is set to an empty value
                        if v == "" then channel_vars[k] = nil else channel_vars[k] = v end
                end
                s.channel_vars = channel_vars
                -- behaviour.digits is one entry used every time, or a list with one entry per prompt
                s.prompts = 0
                function s:playAndGetDigits()
                        self.prompts = self.prompts + 1
                        if behaviour.hangup_at_prompt == self.prompts then end_call() return "" end
                        if type(behaviour.digits) == "table" then return behaviour.digits[self.prompts] or "" end
                        return behaviour.digits or ""
                end
                function s:streamFile(x) self.executed[#self.executed + 1] = "streamFile " .. x end
                function s:hangup() end_call() end
                function s:execute(app, data)
                        self.executed[#self.executed + 1] = app .. " " .. tostring(data)
                        if app == "conference" and alive() then
                                local name = data:match("^(.-)%+flags") or data
                                f:join(uuid, name:match("^(.*)@[^@]+$"))
                                -- the application blocks until the call ends
                                while alive() do coroutine.yield(100) end
                                end_call()
                        end
                end
                -- the caller may hang up by themselves after a while
                if behaviour.hangup_after then
                        f:at((delay or 0) + behaviour.hangup_after, end_call)
                end
                s.thread = run_index(s, nil, delay)
                return s
        end

        function w.said(pattern)
                for _, line in ipairs(w.console) do
                        if line:find(pattern) then return true end
                end
                return false
        end

        return w
end

local function start_vars(overrides)
        local v = {
                pa_uuid = UUID, pa_mode = "start", pa_type = "broadcast", pa_name = "Lockdown",
                pa_destination_mode = "selected", pa_destinations = "1001,1002,1003",
                pa_file = FILE, pa_loops = "0", pa_timeout = "3600", pa_profile = "paging_actions",
        }
        for k, val in pairs(overrides or {}) do v[k] = val end
        return v
end
local cancel_vars = { pa_uuid = UUID, pa_mode = "cancel", pa_type = "broadcast", pa_name = "Lockdown", destination_number = "*91" }

local function plain(text) return (text:gsub("%-", "%%-")) end

local function executed(session, pattern)
        for _, e in ipairs(session.executed) do
                if e:find(pattern) then return true end
        end
        return false
end

------------------------------------------------------------------------

test("dial start, hang up, announcement continues, cancel code stops it", function()
        local w = world()
        local f = w.fake
        local caller = w.dial("1002", start_vars(), 0, { hangup_after = 20 })
        local members_while_listening, members_after_hangup
        f:at(10, function() members_while_listening = f:member_count(CONF) end)
        f:at(40, function() members_after_hangup = f:member_count(CONF) end)
        local canceller = w.dial("1003", cancel_vars, 60)
        check(f:run(300), "finished")

        eq(#w.luarun, 1, "one controller launched")
        check(w.luarun[1]:find("/app/paging_actions/index.lua run %S+$"), "controller command is script, run, one token")
        check(w.luarun[1]:find("uuid=" .. UUID, 1, true) and w.luarun[1]:find("anchor_uuid=", 1, true)
                and w.luarun[1]:find("initiator=1002", 1, true), "payload carries the action, the caller's uuid and extension")
        check(not w.luarun[1]:find("pin"), "no PIN in the controller command")
        check(executed(caller, "tone_stream://%%%(200,100,640%);%%%(200,100,640%)$"), "caller heard the accepted tone")
        check(executed(caller, "^conference " .. CONF:gsub("%-", "%%-") .. "@paging_actions%+flags{mute}$"), "caller listens in muted")
        eq(members_while_listening, 3, "caller + 1001 + 1003 (the caller's own phone waits)")
        eq(members_after_hangup, 3, "1001 + 1003 + the caller's phone, paged after they hung up")
        check(executed(canceller, "640%);%%%(200,100,640%);%%%(200,100,640%)$"), "canceller heard three beeps")
        check(w.said("run result: cancelled"), "controller finished as cancelled")
        eq(f:count_tagged(UUID), 0); eq(f.conferences[CONF], nil)
        eq(f.hash["paging_actions_" .. UUID], nil, "lock released")
end)

test("dialling the start code twice does not start a second run", function()
        local w = world()
        local f = w.fake
        w.dial("1002", start_vars(), 0, { hangup_after = 100 })
        local second = w.dial("1003", start_vars(), 20, { hangup_after = 10 })
        w.dial("1001", cancel_vars, 60)
        check(f:run(300), "finished")
        eq(#w.luarun, 1, "only one controller")
        check(executed(second, "^conference "), "second caller simply listens in")
        local n = 0
        for _, o in ipairs(f.originated) do if o.ext == "1001" then n = n + 1 end end
        eq(n, 1, "1001 was only ever called once")
end)

test("cancel code with nothing running gives the error tone", function()
        local w = world()
        local s = w.dial("1003", cancel_vars, 0)
        check(w.fake:run(60), "finished")
        check(executed(s, "480,620"), "error tone")
        eq(#w.luarun, 0)
end)

test("wrong PIN starts nothing; right PIN works for start and cancel", function()
        local w = world()
        local f = w.fake
        local bad = w.dial("1002", start_vars({ pa_pin = "4321,9999" }), 0, { digits = "1111" })
        f:run(30)
        eq(#w.luarun, 0, "nothing launched"); eq(f.originated, nil)
        check(executed(bad, "voicemail_fail_auth"), "caller told the PIN failed")

        w.dial("1002", start_vars({ pa_pin = "4321,9999" }), 0, { digits = "9999", hangup_after = 5 })
        local bad_cancel = w.dial("1003", { pa_uuid = UUID, pa_mode = "cancel", pa_pin = "4321,9999" }, 20, { digits = "0000" })
        local still_running
        f:at(35, function() still_running = f:member_count(CONF) end)
        w.dial("1003", { pa_uuid = UUID, pa_mode = "cancel", pa_pin = "4321,9999" }, 40, { digits = "4321" })
        check(f:run(300), "finished")
        eq(#w.luarun, 1)
        check(still_running ~= nil and still_running >= 2, "a wrong PIN on the cancel code did not stop it")
        check(executed(bad_cancel, "voicemail_fail_auth"), "bad cancel rejected")
        check(w.said("run result: cancelled"), "right PIN cancelled it")
end)

test("PIN: three attempts, like voicemail", function()
        local function count(session, pattern)
                local n = 0
                for _, e in ipairs(session.executed) do if e:find(pattern, 1, true) then n = n + 1 end end
                return n
        end

        -- three wrong entries: asked three times, told three times, then hung up, nothing started
        local w = world()
        local f = w.fake
        local bad = w.dial("1002", start_vars({ pa_pin = "4321" }), 0, { digits = { "1111", "", "43210" } })
        check(f:run(60), "finished")
        eq(bad.prompts, 3, "asked three times"); eq(count(bad, "voicemail_fail_auth"), 3, "told three times")
        check(bad.hung_up, "hung up after the third wrong entry")
        eq(#w.luarun, 0, "nothing launched"); eq(f.originated, nil)
        check(w.said("no valid PIN after 3 attempts"), "refusal logged")

        -- right on the second attempt: starts
        w = world(); f = w.fake
        local second = w.dial("1002", start_vars({ pa_pin = "4321" }), 0, { digits = { "1234", "4321" }, hangup_after = 20 })
        f:run(25)
        eq(second.prompts, 2, "asked twice"); eq(count(second, "voicemail_fail_auth"), 1, "told once")
        eq(#w.luarun, 1, "started after the correct PIN")

        -- right on the third attempt: the cancel code works
        local third = w.dial("1003", { pa_uuid = UUID, pa_mode = "cancel", pa_pin = "4321" }, 30, { digits = { "1", "22", "4321" } })
        check(f:run(300), "finished")
        eq(third.prompts, 3); check(w.said("run result: cancelled"), "third attempt cancelled it")

        -- a one-digit PIN can be entered
        w = world(); f = w.fake
        w.dial("1002", start_vars({ pa_pin = "7" }), 0, { digits = "7", hangup_after = 5 })
        f:run(10)
        eq(#w.luarun, 1, "one-digit PIN accepted")

        -- hanging up during the prompt: no further prompts, nothing started
        w = world(); f = w.fake
        local gone = w.dial("1002", start_vars({ pa_pin = "4321" }), 0, { digits = "1111", hangup_at_prompt = 2 })
        check(f:run(60), "finished")
        eq(gone.prompts, 2, "stopped asking once the caller had gone"); eq(count(gone, "voicemail_fail_auth"), 1)
        eq(#w.luarun, 0)
end)

test("the PIN is removed from the call before anything else happens", function()
        -- right PIN, wrong PIN and a caller who hangs up at the prompt: in every case the
        -- channel variable is gone, so it cannot reach the call detail record
        local w = world()
        local f = w.fake
        local good = w.dial("1002", start_vars({ pa_pin = "4321" }), 0, { digits = "4321", hangup_after = 5 })
        f:run(10)
        eq(good.channel_vars.pa_pin, nil, "after a correct PIN"); eq(#w.luarun, 1, "and it still started")

        w = world(); f = w.fake
        local bad = w.dial("1002", start_vars({ pa_pin = "4321" }), 0, { digits = "1111" })
        check(f:run(60), "finished")
        eq(bad.channel_vars.pa_pin, nil, "after three wrong entries"); eq(#w.luarun, 0)

        w = world(); f = w.fake
        local gone = w.dial("1002", start_vars({ pa_pin = "4321" }), 0, { digits = "1111", hangup_at_prompt = 1 })
        check(f:run(60), "finished")
        eq(gone.channel_vars.pa_pin, nil, "after hanging up at the prompt")

        w = world(); f = w.fake
        local cancel = w.dial("1003", { pa_uuid = UUID, pa_mode = "cancel", pa_pin = "4321" }, 0, { digits = "4321" })
        check(f:run(60), "finished")
        eq(cancel.channel_vars.pa_pin, nil, "on the cancel code")

        -- no PIN configured: nothing is touched
        w = world(); f = w.fake
        local open = w.dial("1002", start_vars(), 0, { hangup_after = 5 })
        f:run(10)
        eq(open.vars.pa_pin, nil, "no PIN, no write")
end)

test("keypad controls are off for the caller and every paged phone", function()
        local w = world()
        local f = w.fake
        local s = w.dial("1002", start_vars(), 0, { hangup_after = 5 })
        f:at(10, function() w.dial("1003", cancel_vars, 0) end)
        check(f:run(300), "finished")
        eq(s.vars.conference_controls, "none", "caller")
        local seen = 0
        for _, cmd in ipairs(f:commands("^bgapi originate")) do
                seen = seen + 1
                check(cmd:find("conference_controls=none", 1, true), "paged leg: " .. cmd)
        end
        check(seen >= 3, "originates inspected (" .. seen .. ")")
end)

test("missing recording: error tone, nothing launched", function()
        local w = world({ files = {} })
        local s = w.dial("1002", start_vars(), 0)
        check(w.fake:run(30), "finished")
        check(executed(s, "480,620"), "error tone"); eq(#w.luarun, 0)
        check(w.said("audio file not found"), "logged why")
end)

test("live page: caller speaks, hanging up ends it at once", function()
        local w = world()
        local f = w.fake
        local vars = start_vars({ pa_type = "page", pa_profile = "page", pa_file = "" })
        local caller = w.dial("1001", vars, 0, { hangup_after = 30 })
        local during, just_after
        f:at(15, function() during = f:member_count(CONF) end)
        f:at(30.2, function() just_after = f:count_tagged(UUID) end)
        check(f:run(300), "finished")
        check(executed(caller, "@page%+flags{endconf}$"), "caller joins unmuted and ends the conference on leaving")
        eq(caller.vars.api_hangup_hook, "hupall NORMAL_CLEARING paging_action_tag " .. UUID, "hangup hook")
        eq(during, 3, "caller + 1002 + 1003"); eq(just_after, 0, "listeners dropped immediately by the hangup hook")
        check(w.said("run result: ended"), "controller noticed the caller had gone")
        eq(f.hash["paging_actions_" .. UUID], nil)
        eq(#f:commands(" play "), 0)
end)

test("live page: a second caller gets the error tone while one is in progress", function()
        local w = world()
        local f = w.fake
        local vars = start_vars({ pa_type = "page", pa_profile = "page", pa_file = "" })
        w.dial("1001", vars, 0, { hangup_after = 30 })
        local second = w.dial("1002", vars, 10)
        check(f:run(300), "finished")
        eq(#w.luarun, 1)
        check(executed(second, "480,620"), "busy signal"); check(not executed(second, "^conference "), "not joined")
end)

test("GUI start and stop (luarun with a payload, no session)", function()
        local w = world()
        local f = w.fake
        local payload = "uuid=" .. UUID .. "&type=broadcast&name=Lockdown&domain_name=" .. DOMAIN
                .. "&destinations=1001%2C1002&file=" .. FILE:gsub("/", "%%2F") .. "&loops=0&source=gui"
        w.run_index(nil, { [0] = "index.lua", "run", payload }, 0)
        local mid
        f:at(20, function() mid = f:member_count(CONF) end)
        w.run_index(nil, { [0] = "index.lua", "cancel", "uuid=" .. UUID .. "&domain_name=" .. DOMAIN .. "&source=gui" }, 30)
        check(f:run(200), "finished")
        eq(mid, 2); check(w.said("run result: cancelled")); check(w.said("cancel result: cancelled"))

        -- launched through FusionPBX's app.lua the app name comes first
        local w2 = world()
        w2.run_index(nil, { [0] = "app.lua", "paging_actions", "cancel", "uuid=" .. UUID .. "&domain_name=" .. DOMAIN }, 0)
        check(w2.fake:run(30), "finished")
        check(w2.said("cancel result: idle"), "app.lua style arguments understood")

        -- garbage is refused, loudly
        local w3 = world()
        w3.run_index(nil, { [0] = "index.lua", "run", "uuid=not-a-uuid" }, 0)
        check(w3.fake:run(30), "finished")
        check(w3.said("ERR.*cannot run"), "bad payload refused"); eq(w3.fake.originated, nil)
end)

------------------------------------------------------------------------
-- a cancel code shared by several actions
------------------------------------------------------------------------

local UUID2 = "0b6f4c1e-52a7-4f0e-9d3b-7a1c2e4f6a80"
local UUID3 = "7c2d9e10-3b4a-4c5d-8e6f-112233445566"
local CONF2 = "pa-" .. UUID2 .. "@" .. DOMAIN
local function shared_cancel(overrides)
        local v = { pa_uuid = UUID, pa_uuids = UUID .. "," .. UUID2 .. "," .. UUID3, pa_mode = "cancel", pa_type = "broadcast", pa_name = "Paging actions", destination_number = "*66" }
        for k, val in pairs(overrides or {}) do v[k] = val end
        return v
end

test("one cancel code stops two announcements that are both running", function()
        local w = world()
        local f = w.fake
        w.dial("1001", start_vars({ pa_destinations = "1002,1003" }), 0, { hangup_after = 5 })
        w.dial("1004", start_vars({ pa_uuid = UUID2, pa_name = "Partial lockdown", pa_destinations = "1005,1006" }), 2, { hangup_after = 5 })
        local both
        f:at(50, function() both = (f:member_count(CONF) or 0) > 0 and (f:member_count(CONF2) or 0) > 0 end)
        local canceller = w.dial("1007", shared_cancel(), 60)
        check(f:run(300), "finished")
        eq(#w.luarun, 2, "two controllers were running"); check(both, "both announcements were playing")
        check(executed(canceller, "640%);%%%(200,100,640%);%%%(200,100,640%)$"), "three beeps")
        check(w.said("cancel code %*66 dialled by 1007: stopped 2 of 3 actions: " .. plain(UUID) .. ", " .. plain(UUID2) .. "\n"), "the log names the code, the caller and both actions")
        eq(f:count_tagged(UUID), 0); eq(f:count_tagged(UUID2), 0)
        eq(f.conferences[CONF], nil); eq(f.conferences[CONF2], nil)
        eq(f.hash["paging_actions_" .. UUID], nil); eq(f.hash["paging_actions_" .. UUID2], nil)
end)

test("a shared cancel code works when only the second action is running", function()
        local w = world()
        local f = w.fake
        w.dial("1004", start_vars({ pa_uuid = UUID2, pa_destinations = "1005,1006" }), 0, { hangup_after = 5 })
        local canceller = w.dial("1007", shared_cancel(), 40)
        local again = w.dial("1007", shared_cancel(), 100)
        check(f:run(300), "finished")
        check(executed(canceller, "640%);%%%(200,100,640%);%%%(200,100,640%)$"), "three beeps")
        check(w.said("cancel code %*66 dialled by 1007: stopped 1 of 3 actions: " .. plain(UUID2) .. "\n"), "the log names the action that was stopped, not the first one behind the code")
        check(not w.said("%[" .. plain(UUID) .. "%] cancel"), "and no line files the cancel under the action that was idle")
        eq(f:count_tagged(UUID2), 0); eq(f.conferences[CONF2], nil)
        check(executed(again, "480,620"), "error tone once nothing is running")
        check(w.said("cancel code %*66 dialled by 1007: nothing running %(0 of 3 actions%)"))
end)

-- Lockdown (UUID) has PIN 1111, Partial lockdown (UUID2) has none, both cancelled by the same code
local BEEPS3 = "640%);%%%(200,100,640%);%%%(200,100,640%)$"
local function mixed_cancel(overrides)
        local v = { pa_uuid = UUID, pa_uuids = UUID .. "," .. UUID2, pa_pins = UUID .. ":1111", pa_mode = "cancel", pa_type = "broadcast", pa_name = "Paging actions", destination_number = "*66" }
        for k, val in pairs(overrides or {}) do v[k] = val end
        return v
end
local function start_locked(w, at)
        return w.dial("1001", start_vars({ pa_pin = "1111", pa_destinations = "1002,1003" }), at or 0, { digits = "1111", hangup_after = 5 })
end
local function start_open(w, at)
        return w.dial("1004", start_vars({ pa_uuid = UUID2, pa_name = "Partial lockdown", pa_destinations = "1005,1006" }), at or 0, { hangup_after = 5 })
end

test("shared cancel code: an action without a PIN is stopped without asking for one", function()
        local w = world()
        local f = w.fake
        start_open(w)
        local canceller = w.dial("1007", mixed_cancel(), 40)
        check(f:run(300), "finished")
        eq(canceller.prompts or 0, 0, "no PIN prompt")
        check(executed(canceller, BEEPS3), "three beeps")
        eq(f:count_tagged(UUID2), 0); eq(f.conferences[CONF2], nil)
        eq(canceller.channel_vars.pa_pins, nil, "PINs removed from the channel")
end)

test("shared cancel code: the action with a PIN still needs its PIN", function()
        local w = world()
        local f = w.fake
        start_locked(w)
        local bad = w.dial("1007", mixed_cancel(), 40, { digits = "9999" })
        local still
        f:at(80, function() still = f:member_count(CONF) end)
        local good = w.dial("1007", mixed_cancel(), 90, { digits = { "5", "1111" } })
        check(f:run(400), "finished")
        eq(bad.prompts, 3, "asked three times"); check(executed(bad, "voicemail_fail_auth"), "wrong PIN refused")
        check(not executed(bad, BEEPS3), "no beeps for a refused cancel")
        check(w.said("WARNING .*cancel code %*66 dialled by 1007: stopped nothing; no valid PIN for, so still running: " .. plain(UUID) .. "\n"), "the log says what is still running")
        check(still ~= nil and still >= 2, "still running after the wrong PIN")
        eq(good.prompts, 2); check(executed(good, BEEPS3), "right PIN on the second try stops it")
        eq(f:count_tagged(UUID), 0); eq(f.conferences[CONF], nil)
        eq(good.channel_vars.pa_pins, nil, "PINs removed from the channel")
end)

test("shared cancel code, both running: the open one stops at once, the PIN stops the other", function()
        local w = world()
        local f = w.fake
        start_locked(w); start_open(w, 2)
        local open_gone_during_prompt
        local canceller = w.dial("1007", mixed_cancel(), 40, { digits = "1111" })
        check(f:run(400), "finished")
        eq(canceller.prompts, 1); check(executed(canceller, BEEPS3), "three beeps")
        check(w.said("stopped 2 of 2 actions: " .. plain(UUID2) .. ", " .. plain(UUID) .. "\n"), "the open one first, then the one the PIN stopped")
        eq(f:count_tagged(UUID), 0); eq(f:count_tagged(UUID2), 0)
        eq(f.conferences[CONF], nil); eq(f.conferences[CONF2], nil)
end)

test("shared cancel code, both running, wrong PIN: only the open one stops", function()
        local w = world()
        local f = w.fake
        start_locked(w); start_open(w, 2)
        local canceller = w.dial("1007", mixed_cancel(), 40, { digits = "0000" })
        local locked_members, open_members
        f:at(120, function() locked_members = f:member_count(CONF); open_members = f:member_count(CONF2) end)
        w.dial("1007", mixed_cancel(), 130, { digits = "1111" })
        check(f:run(400), "finished")
        check(locked_members ~= nil and locked_members >= 2, "the PIN protected action carried on")
        eq(open_members or 0, 0, "the action without a PIN was stopped")
        check(executed(canceller, "voicemail_fail_auth"), "caller told the PIN failed")
        check(executed(canceller, BEEPS3), "and hears three beeps, because something was stopped")
        check(w.said("stopped 1 of 2 actions: " .. plain(UUID2) .. "; no valid PIN for, so still running: " .. plain(UUID) .. "\n"), "the log names both")
end)

test("shared cancel code: a PIN stops only the actions it belongs to", function()
        local w = world()
        local f = w.fake
        start_locked(w)
        w.dial("1004", start_vars({ pa_uuid = UUID2, pa_pin = "2222", pa_destinations = "1005,1006" }), 2, { digits = "2222", hangup_after = 5 })
        local vars = mixed_cancel({ pa_pins = UUID .. ":1111;" .. UUID2 .. ":2222,3333" })
        local first = w.dial("1007", vars, 40, { digits = "3333" })
        local a_members, b_members
        f:at(80, function() a_members = f:member_count(CONF); b_members = f:member_count(CONF2) end)
        local second = w.dial("1007", vars, 90, { digits = "1111" })
        check(f:run(400), "finished")
        check(executed(first, BEEPS3)); eq(b_members or 0, 0, "3333 stopped the second action")
        check(a_members ~= nil and a_members >= 2, "and left the first one playing")
        check(executed(second, BEEPS3)); eq(f:count_tagged(UUID), 0)
end)

test("a cancel code with a PIN and nothing running: error tone, no PIN prompt", function()
        local w = world()
        local one = w.dial("1003", { pa_uuid = UUID, pa_mode = "cancel", pa_pin = "4321" }, 0, { digits = "4321" })
        local shared = w.dial("1007", mixed_cancel(), 20, { digits = "1111" })
        check(w.fake:run(100), "finished")
        eq(one.prompts or 0, 0); check(executed(one, "480,620"), "error tone")
        eq(shared.prompts or 0, 0); check(executed(shared, "480,620"), "error tone on the shared code too")
        eq(one.channel_vars.pa_pin, nil); eq(shared.channel_vars.pa_pins, nil)
end)

test("a shared cancel dialplan in the previous format (one PIN list for all) still works", function()
        local w = world()
        local f = w.fake
        w.dial("1001", start_vars({ pa_destinations = "1002,1003" }), 0, { hangup_after = 5 })
        local bad = w.dial("1007", shared_cancel({ pa_pin = "1111,2222" }), 20, { digits = "9999" })
        local still
        f:at(60, function() still = f:member_count(CONF) end)
        local good = w.dial("1007", shared_cancel({ pa_pin = "1111,2222" }), 70, { digits = "2222" })
        check(f:run(300), "finished")
        check(executed(bad, "voicemail_fail_auth"), "wrong PIN refused")
        check(still ~= nil and still >= 2, "still running after the wrong PIN")
        check(executed(good, BEEPS3), "second PIN accepted")
        eq(good.channel_vars.pa_pin, nil, "PIN removed from the channel")
        eq(f:count_tagged(UUID), 0)
end)

------------------------------------------------------------------------
print(string.format("%d checks passed, %d failed", passed, failed))
os.exit(failed == 0 and 0 or 1)
