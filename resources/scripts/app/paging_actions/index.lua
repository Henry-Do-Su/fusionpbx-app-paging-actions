--      Paging Actions - index.lua
--      Version: MPL 1.1
--
--      The contents of this file are subject to the Mozilla Public License Version
--      1.1 (the "License"); you may not use this file except in compliance with
--      the License. You may obtain a copy of the License at
--      http://www.mozilla.org/MPL/
--
--      Software distributed under the License is distributed on an "AS IS" basis,
--      WITHOUT WARRANTY OF ANY KIND, either express or implied. See the License
--      for the specific language governing rights and limitations under the
--      License.
--
--      The Original Code is Paging Actions for FusionPBX.
--
--      ENTRY POINTS
--        From the dialplan (a caller dialled a start or cancel code). The
--        dialplan written by the FusionPBX app sets pa_* channel variables:
--
--          <action application="lua" data="app/paging_actions/index.lua"/>
--
--        From the API (the FusionPBX GUI, or the dialplan entry point above
--        launching the detached controller):
--
--          luarun app/paging_actions/index.lua run    <payload>
--          luarun app/paging_actions/index.lua cancel <payload>
--
--      All of the real logic lives in resources/engine.lua.

--find the scripts directory (FusionPBX defines scripts_dir in its config)
        pcall(require, "resources.functions.config")
        local base = (scripts_dir or freeswitch.getGlobalVariable("script_dir") or "/usr/share/freeswitch/scripts")
                .. "/app/paging_actions"
        local engine = assert(loadfile(base .. "/resources/engine.lua"))()

--tones
        local TONE_ERROR     = "tone_stream://%(500,500,480,620);loops=3"
        local TONE_ACCEPTED  = "tone_stream://%(200,100,640);%(200,100,640)"
        local TONE_CANCELLED = "tone_stream://%(200,100,640);%(200,100,640);%(200,100,640)"
        local TONE_TAIL_MS   = 400 --pause after a final tone, before the hangup
        local PIN_ATTEMPTS   = 3

--build the environment the engine runs in
        local api = freeswitch.API()
        local function make_env(sleep)
                return {
                        api = function(cmd)
                                local r = api:executeString(cmd)
                                if r == nil then return "" end
                                return tostring(r)
                        end,
                        sleep = sleep,
                        now = function() return os.time() end,
                        log = function(level, msg)
                                freeswitch.consoleLog(level, "[paging_actions] " .. msg .. "\n")
                        end,
                        uuid = function()
                                return engine.trim(api:executeString("create_uuid"))
                        end,
                        file_exists = function(path)
                                local f = io.open(path, "rb")
                                if f then f:close() return true end
                                return false
                        end,
                }
        end

------------------------------------------------------------------------
-- API entry point: no caller, this is the detached controller or a
-- cancel requested by the GUI
------------------------------------------------------------------------
        if not session then
                local env = make_env(function(ms) freeswitch.msleep(ms) end)

                local args = {}
                for i = 1, #(argv or {}) do args[#args + 1] = argv[i] end
                if args[1] == "paging_actions" then table.remove(args, 1) end --launched through app.lua

                local command = args[1]
                local raw = engine.decode_payload(args[2])
                if command == "cancel" then raw.mode = "cancel" end
                local cfg, err = engine.normalize(function(k) return raw[k] end)
                if not cfg then
                        env.log("ERR", "cannot " .. tostring(command) .. ": " .. tostring(err))
                        return
                end

                if command == "run" then
                        local result = engine.run(env, cfg)
                        env.log("NOTICE", "[" .. cfg.uuid .. "] run result: " .. tostring(result))
                elseif command == "cancel" then
                        local result = engine.cancel(env, cfg)
                        env.log("NOTICE", "[" .. cfg.uuid .. "] cancel result: " .. tostring(result))
                else
                        env.log("ERR", "unknown command '" .. tostring(command) .. "' (expected run or cancel)")
                end
                return
        end

------------------------------------------------------------------------
-- Dialplan entry point: a caller dialled a start or a cancel code
------------------------------------------------------------------------
        if not session:ready() then return end

        local env = make_env(function(ms)
                --session:sleep keeps the caller's media flowing; it returns at once after a hangup
                if session:ready() then session:sleep(ms) else freeswitch.msleep(ms) end
        end)

        --play a tone, then leave a moment before hanging up so the end of it is not cut off
        local function finish(tone)
                if session:ready() then
                        session:execute("playback", tone)
                        session:sleep(TONE_TAIL_MS)
                        session:hangup("NORMAL_CLEARING")
                end
        end

        local function fail(message)
                env.log("ERR", message)
                finish(TONE_ERROR)
        end

        --ask for the PIN the way voicemail does: a wrong or empty entry is announced and
        --the caller is asked again, up to PIN_ATTEMPTS times
        --accept(digits) returns something true when the digits are good; that value is returned
        local function ask_pin(accept)
                session:sleep(500)
                for attempt = 1, PIN_ATTEMPTS do
                        if not session:ready() then return nil end
                        local digits = session:playAndGetDigits(1, 20, 1, 3000, "#", "phrase:voicemail_enter_pass:#", "", "\\d+")
                        local ok = accept(digits)
                        if ok then return ok end
                        if not session:ready() then return nil end
                        env.log("WARNING", "PIN attempt " .. attempt .. " of " .. PIN_ATTEMPTS .. " failed")
                        session:streamFile("phrase:voicemail_fail_auth:#")
                end
                return nil
        end

        local function pin_ok(pins)
                if pins == "" then return true end
                return ask_pin(function(digits)
                        for pin in pins:gmatch("[^,]+") do
                                if digits == pin then return true end
                        end
                        return false
                end) == true
        end

        local function start_controller(cfg, store)
                env.api("luarun " .. base .. "/index.lua run " .. engine.payload_from(cfg))
                --wait for the controller to take the lock (a little longer if a previous
                --run of the same action is still sweeping up after itself)
                for _ = 1, 100 do
                        if not session:ready() then return false end
                        session:sleep(100)
                        if engine.status(env, store, cfg.uuid) == "active" then return true end
                end
                return false
        end

        local function main()
                session:answer()
                session:sleep(200)

                --read the variables the dialplan set
                local raw = {}
                for _, key in ipairs(engine.KEYS) do
                        raw[key] = session:getVariable("pa_" .. key)
                end
                --the PIN has been read: remove it from the channel straight away, so it is not
                --written into the call detail record of this call (an empty value deletes it)
                if raw.pin and raw.pin ~= "" then session:setVariable("pa_pin", "") end
                if raw.pins and raw.pins ~= "" then session:setVariable("pa_pins", "") end
                raw.domain_name = session:getVariable("domain_name") or raw.domain_name
                raw.domain_uuid = session:getVariable("domain_uuid") or raw.domain_uuid
                raw.initiator = session:getVariable("sip_from_user")
                raw.anchor_uuid = session:getVariable("uuid")
                raw.rtp_secure_media = session:getVariable("rtp_secure_media")
                raw.source = "dial"

                local cfg, err = engine.normalize(function(k) return raw[k] end)
                if not cfg then return fail(tostring(err)) end

                --cancel code. It can be shared by several actions, and each action keeps its own
                --PIN: what is running and has no PIN is stopped at once, and a PIN is only asked
                --for when something that is running needs one
                if cfg.mode == "cancel" then
                        --the log lines of a cancel code name the code and the actions it stopped,
                        --not one fixed action: several actions can be behind the same code
                        local code = (session:getVariable("destination_number") or ""):gsub("[^%d%*#]", "")
                        local who = "cancel code " .. code .. " dialled by " .. cfg.initiator .. ": "
                        local open, locked, named = engine.cancel_targets(env, cfg)
                        if #open == 0 and #locked == 0 then
                                env.log("NOTICE", who .. "nothing running (0 of " .. named .. " actions)")
                                finish(TONE_ERROR)
                                return
                        end
                        local stopped = {}
                        local function stop(uuids)
                                local _, _, done = engine.cancel_list(env, cfg.domain_name, uuids)
                                for _, uuid in ipairs(done or {}) do stopped[#stopped + 1] = uuid end
                        end
                        if #open > 0 then stop(open) end
                        local still_locked = {}
                        if #locked > 0 then
                                local unlocked = ask_pin(function(digits)
                                        local uuids = engine.unlocked_by(locked, digits)
                                        return #uuids > 0 and uuids or nil
                                end)
                                local opened = {}
                                for _, uuid in ipairs(unlocked or {}) do opened[uuid] = true end
                                for _, t in ipairs(locked) do
                                        if not opened[t.uuid] then still_locked[#still_locked + 1] = t.uuid end
                                end
                                if unlocked then stop(unlocked) end
                        end
                        local message = (#stopped > 0)
                                and ("stopped " .. #stopped .. " of " .. named .. " actions: " .. table.concat(stopped, ", "))
                                or "stopped nothing"
                        if #still_locked > 0 then
                                message = message .. "; no valid PIN for, so still running: " .. table.concat(still_locked, ", ")
                        end
                        env.log((#still_locked > 0) and "WARNING" or "NOTICE", who .. message)
                        if #stopped > 0 then
                                finish(TONE_CANCELLED)
                        elseif #still_locked > 0 then
                                if session:ready() then session:hangup("NORMAL_CLEARING") end
                        else
                                finish(TONE_ERROR)
                        end
                        return
                end

                --start code
                if not pin_ok(cfg.pin) then
                        if session:ready() then
                                env.log("WARNING", "[" .. cfg.uuid .. "] " .. cfg.mode .. " refused for " .. cfg.initiator
                                        .. ": no valid PIN after " .. PIN_ATTEMPTS .. " attempts")
                                session:hangup("NORMAL_CLEARING")
                        end
                        return
                end

                --start code
                if cfg.type == "broadcast" and not env.file_exists(cfg.file) then
                        return fail("[" .. cfg.uuid .. "] audio file not found or not readable: " .. cfg.file)
                end

                local store = engine.Store.new(env)
                local state = engine.status(env, store, cfg.uuid)
                env.log("NOTICE", "[" .. cfg.uuid .. "] " .. cfg.type .. " '" .. cfg.name .. "' requested by "
                        .. cfg.initiator .. " (currently " .. state .. ")")

                --no conference keypad controls for the caller either: a stray key press
                --must never mute the announcer or change the volume
                session:setVariable("conference_controls", "none")

                if cfg.type == "page" then
                        --one live page at a time: a second caller gets a busy signal
                        if state == "active" then
                                finish(TONE_ERROR)
                                return
                        end
                        --belt and braces: stop every paged phone the instant the caller hangs up
                        session:setVariable("api_hangup_hook", engine.hupall_command(cfg.uuid))
                        if not start_controller(cfg, store) then
                                return fail("[" .. cfg.uuid .. "] the controller did not start")
                        end
                        session:execute("playback", TONE_ACCEPTED)
                        session:execute("conference", engine.conference_bridge(cfg) .. "+flags{endconf}")
                        return
                end

                --recorded broadcast: dialling the code again while it is running is harmless
                if state ~= "active" then
                        if not start_controller(cfg, store) then
                                return fail("[" .. cfg.uuid .. "] the controller did not start")
                        end
                end
                --the caller listens in, muted, and can hang up whenever they like:
                --the broadcast does not depend on this call in any way
                session:execute("playback", TONE_ACCEPTED)
                session:execute("conference", engine.conference_bridge(cfg) .. "+flags{mute}")
        end

        local ok, problem = pcall(main)
        if not ok then fail("unexpected error: " .. tostring(problem)) end
