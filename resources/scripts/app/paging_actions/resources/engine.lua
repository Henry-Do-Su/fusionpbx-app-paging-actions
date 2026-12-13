--      Paging Actions - engine.lua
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
--      OVERVIEW
--        This file holds every piece of logic that does not need a caller's
--        session, so that it can be driven identically by a dial code, by the
--        FusionPBX GUI, and by the unit tests (which inject a fake FreeSWITCH).
--
--        Nothing in here touches the `freeswitch` or `session` globals directly.
--        All side effects go through an `env` table:
--
--          env.api(cmd)          -> string   run a FreeSWITCH API command
--          env.sleep(ms)                     sleep without blocking the switch
--          env.now()             -> number   wall clock, in seconds
--          env.log(level, msg)               write to the FreeSWITCH log
--          env.uuid()            -> string   a new UUID
--          env.file_exists(path) -> boolean
--
--      HOW A RUN WORKS
--        1. Take a lock in mod_hash (one run per action, with a heartbeat so a
--           crashed run can never block the next one).
--        2. Originate one leg per destination, paced, each with its own known
--           origination_uuid and tagged with the action uuid.
--        3. Every leg lands, muted, in one conference. For a recorded broadcast
--           the file is played by mod_conference itself with native looping
--           ({loops=N} / {loops=inf}); for a live page the caller is the speaker.
--        4. A light supervisor loop watches for: cancel, timeout, completion,
--           the live caller leaving, and (optionally) phones that need re-calling.
--        5. Teardown hangs up by conference AND by tag, so legs that are still
--           ringing are stopped as well as legs that already answered.

local M = {}

M.VERSION           = "1.0.0"
M.REALM             = "paging_actions"     -- mod_hash realm
M.TAG_VAR           = "paging_action_tag"  -- channel variable set on every paged leg
M.TICK_MS           = 500    -- supervisor loop period
M.HEARTBEAT_SECONDS = 5      -- how often the lock is refreshed
M.STALE_SECONDS     = 20     -- a lock this old belongs to a dead run
M.SWEEP_SECONDS     = 3      -- how often leg liveness is checked
M.LEG_GRACE_SECONDS = 2      -- bgapi is asynchronous; do not judge a leg before this
M.MAX_DESTINATIONS  = 2000
M.MAX_RANGE         = 1000
-- Sent as the caller ID number when an action does not set one. With no number
-- FreeSWITCH sends 0000000000, which a redial could route out through a carrier;
-- letters cannot be matched by a numeric outbound route.
M.DEFAULT_CID_NUMBER = "page"

------------------------------------------------------------------------
-- small pure helpers
------------------------------------------------------------------------

function M.trim(s)
        if s == nil then return "" end
        return (tostring(s):gsub("^%s+", ""):gsub("%s+$", ""))
end
local trim = M.trim

function M.to_bool(v)
        if v == true then return true end
        v = trim(v):lower()
        return v == "true" or v == "1" or v == "yes" or v == "on"
end

function M.to_int(v, default, min, max)
        local n = tonumber(trim(v))
        if n == nil then return default end
        n = math.floor(n)
        if min ~= nil and n < min then n = min end
        if max ~= nil and n > max then n = max end
        return n
end

function M.is_uuid(s)
        if type(s) ~= "string" then return false end
        return s:match("^%x%x%x%x%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%-%x%x%x%x%x%x%x%x%x%x%x%x$") ~= nil
end

function M.url_encode(s)
        return (tostring(s):gsub("[^%w%-%._]", function(c)
                return string.format("%%%02X", string.byte(c))
        end))
end

function M.url_decode(s)
        return (tostring(s):gsub("%%(%x%x)", function(h)
                return string.char(tonumber(h, 16))
        end))
end

-- A payload is a single token with no spaces (key=value&key=value, values
-- percent-encoded) so it survives luarun's space-separated argument parsing.
function M.encode_payload(tbl)
        local keys = {}
        for k, v in pairs(tbl) do
                if v ~= nil and tostring(v) ~= "" then keys[#keys + 1] = k end
        end
        table.sort(keys)
        local parts = {}
        for _, k in ipairs(keys) do
                parts[#parts + 1] = M.url_encode(k) .. "=" .. M.url_encode(tostring(tbl[k]))
        end
        return table.concat(parts, "&")
end

function M.decode_payload(str)
        local out = {}
        for pair in tostring(str or ""):gmatch("[^&]+") do
                local k, v = pair:match("^([^=]*)=(.*)$")
                if k and k ~= "" then out[M.url_decode(k)] = M.url_decode(v) end
        end
        return out
end

-- Characters that could break out of an originate {var=value} block or an
-- inline dialplan are removed rather than escaped.
function M.sanitize_text(s, max)
        s = trim(s):gsub("[%c'\"`,{}|\\$%[%]<>;=]", "")
        s = trim(s)
        if max and #s > max then s = s:sub(1, max) end
        return s
end

function M.is_safe_number(s)
        return type(s) == "string" and s ~= "" and s:match("^[%w%*#%+%._]+$") ~= nil
end

function M.is_safe_domain(s)
        return type(s) == "string" and s ~= "" and s:match("^[%w%._%-]+$") ~= nil
end

-- The conference API splits its arguments on spaces, so a path containing a
-- space (or anything that looks like a file-parameter block) cannot be played.
function M.is_safe_file(s)
        if type(s) ~= "string" or s == "" then return false end
        if s:sub(1, 1) ~= "/" then return false end
        if s:find("%.%.", 1) then return false end
        return s:match("^[%w%._%-/@%+]+$") ~= nil
end

-- "1001, 1005-1008 ,2000" -> { "1001","1005","1006","1007","1008","2000" }
-- Returns the list and a table of human readable problems (never raises).
function M.expand_destinations(str)
        local list, seen, problems = {}, {}, {}
        local function add(ext)
                if #list >= M.MAX_DESTINATIONS then return end
                if not seen[ext] then
                        seen[ext] = true
                        list[#list + 1] = ext
                end
        end
        for token in tostring(str or ""):gmatch("[^,;%s]+") do
                local a, b = token:match("^(%d+)%-(%d+)$")
                if a then
                        local na, nb = tonumber(a), tonumber(b)
                        if nb < na then
                                problems[#problems + 1] = "range " .. token .. " is reversed"
                        elseif (nb - na) >= M.MAX_RANGE then
                                problems[#problems + 1] = "range " .. token .. " is larger than " .. M.MAX_RANGE
                        elseif a:sub(1, 1) == "0" and #a ~= #b then
                                problems[#problems + 1] = "range " .. token .. " has a leading zero and uneven lengths"
                        else
                                local fmt = "%0" .. #a .. "d"
                                for n = na, nb do add(string.format(fmt, n)) end
                        end
                elseif M.is_safe_number(token) then
                        add(token)
                else
                        problems[#problems + 1] = "destination '" .. token .. "' has unsupported characters"
                end
        end
        return list, problems
end

------------------------------------------------------------------------
-- configuration
------------------------------------------------------------------------

-- Every key the engine understands. The dialplan sets them as channel
-- variables named pa_<key>; the GUI sends them in a payload.
M.KEYS = {
        "uuid", "mode", "type", "name", "domain_name", "domain_uuid",
        "destinations", "destination_mode", "file", "loops", "timeout",
        "persistent", "skip_busy", "cid_name", "cid_number", "pin", "profile",
        "start_delay", "retry_interval", "originate_timeout", "originate_rate",
        "auto_answer", "alert_info", "initiator", "anchor_uuid",
        "rtp_secure_media", "source", "uuids", "pins",
}

-- how many actions one cancel code can stop (several recorded announcements
-- in a domain may share a cancel code)
M.MAX_CANCEL_UUIDS = 50

-- Build a validated config from a getter (getter(key) -> string or nil).
-- Returns cfg, nil on success or nil, "reason" on failure.
function M.normalize(getter)
        local raw = {}
        for _, k in ipairs(M.KEYS) do
                local v = getter(k)
                if v ~= nil then raw[k] = trim(v) end
        end

        local cfg = {}
        cfg.uuid = (raw.uuid or ""):lower()

        -- a shared cancel code names every action it stops in "uuids"; anything
        -- that is not a uuid is dropped, so each entry is safe to act on
        cfg.uuids = {}
        local seen = {}
        local function add_uuid(u)
                u = trim(u):lower()
                if M.is_uuid(u) and not seen[u] and #cfg.uuids < M.MAX_CANCEL_UUIDS then
                        seen[u] = true
                        cfg.uuids[#cfg.uuids + 1] = u
                end
        end
        add_uuid(cfg.uuid)
        if raw.mode == "cancel" then
                for u in (raw.uuids or ""):gmatch("[^,]+") do add_uuid(u) end
                if not M.is_uuid(cfg.uuid) and cfg.uuids[1] then cfg.uuid = cfg.uuids[1] end
        end
        if not M.is_uuid(cfg.uuid) then return nil, "missing or invalid action uuid" end

        -- On a cancel code each action keeps its own PIN: pin_for[uuid] is the
        -- comma separated list of PINs that may stop that action, "" for none.
        -- A shared cancel code carries them as "uuid:pin,pin;uuid:pin"; a cancel
        -- code for one action carries just "pin".
        cfg.pin_for = {}
        if raw.mode == "cancel" then
                local single = (raw.pin or ""):gsub("[^%d,]", "")
                local listed = raw.pins ~= nil and raw.pins ~= ""
                for _, u in ipairs(cfg.uuids) do cfg.pin_for[u] = listed and "" or single end
                for entry in (raw.pins or ""):gmatch("[^;]+") do
                        local u, pins = entry:match("^%s*([%x%-]+)%s*:(.*)$")
                        u = u and u:lower()
                        if u and cfg.pin_for[u] ~= nil then cfg.pin_for[u] = (pins:gsub("[^%d,]", "")) end
                end
        end

        cfg.domain_name = raw.domain_name or ""
        if not M.is_safe_domain(cfg.domain_name) then return nil, "missing or invalid domain_name" end
        cfg.domain_uuid = M.is_uuid(raw.domain_uuid or "") and raw.domain_uuid or ""

        cfg.mode = (raw.mode == "cancel") and "cancel" or "start"
        cfg.type = (raw.type == "page") and "page" or "broadcast"
        cfg.name = M.sanitize_text(raw.name or "", 64)
        cfg.source = M.sanitize_text(raw.source or "dial", 16)
        cfg.pin = (raw.pin or ""):gsub("[^%d,]", "")

        cfg.destination_mode = (raw.destination_mode == "all") and "all" or "selected"
        cfg.destinations = raw.destinations or ""

        cfg.file = raw.file or ""
        cfg.loops = M.to_int(raw.loops, 0, 0, 100000)
        cfg.timeout = M.to_int(raw.timeout, 0, 0, 604800)
        cfg.skip_busy = M.to_bool(raw.skip_busy)
        -- re-ringing phones during a live page makes no sense
        cfg.persistent = (cfg.type == "broadcast") and M.to_bool(raw.persistent)

        cfg.cid_name = M.sanitize_text(raw.cid_name or "", 64)
        if cfg.cid_name == "" then cfg.cid_name = (cfg.name ~= "" and cfg.name) or "Page" end
        cfg.cid_number = raw.cid_number or ""
        if cfg.cid_number ~= "" and not M.is_safe_number(cfg.cid_number) then cfg.cid_number = "" end
        if cfg.cid_number == "" then cfg.cid_number = M.DEFAULT_CID_NUMBER end

        cfg.profile = raw.profile or ""
        if not cfg.profile:match("^[%w_%-]+$") then
                cfg.profile = (cfg.type == "page") and "page" or "paging_actions"
        end

        cfg.start_delay       = M.to_int(raw.start_delay, 2, 0, 30)
        cfg.retry_interval    = M.to_int(raw.retry_interval, 15, 5, 600)
        cfg.originate_timeout = M.to_int(raw.originate_timeout, 20, 5, 120)
        cfg.originate_rate    = M.to_int(raw.originate_rate, 20, 1, 200)

        cfg.auto_answer = raw.auto_answer or "call_info"
        if cfg.auto_answer ~= "sip_auto_answer" and cfg.auto_answer ~= "none" then
                cfg.auto_answer = "call_info"
        end
        cfg.alert_info = M.sanitize_text(raw.alert_info or "Ring Answer", 64)

        cfg.initiator = M.is_safe_number(raw.initiator or "") and raw.initiator or ""
        cfg.anchor_uuid = M.is_uuid(raw.anchor_uuid or "") and raw.anchor_uuid or ""
        cfg.rtp_secure_media = (raw.rtp_secure_media or ""):match("^[%w_:%-]+$") or ""

        if cfg.mode == "start" then
                if cfg.type == "broadcast" and not M.is_safe_file(cfg.file) then
                        return nil, "audio file path is missing or contains unsupported characters (spaces are not allowed): '" .. cfg.file .. "'"
                end
        end

        return cfg, nil
end

function M.conference_name(cfg)
        return "pa-" .. cfg.uuid .. "@" .. cfg.domain_name
end

function M.conference_bridge(cfg)
        return M.conference_name(cfg) .. "@" .. cfg.profile
end

-- The payload handed to the detached controller.
function M.payload_from(cfg, extra)
        local t = {}
        for _, k in ipairs(M.KEYS) do
                local v = cfg[k]
                if type(v) == "boolean" then v = v and "true" or "false" end
                if k ~= "pin" and k ~= "pins" and k ~= "mode" and k ~= "uuids" then t[k] = v end
        end
        for k, v in pairs(extra or {}) do t[k] = v end
        return M.encode_payload(t)
end

------------------------------------------------------------------------
-- state store (mod_hash, with a global-variable fallback)
------------------------------------------------------------------------

local Store = {}
Store.__index = Store
M.Store = Store

function Store.new(env)
        local self = setmetatable({ env = env }, Store)
        local r = env.api("module_exists mod_hash")
        self.use_hash = (r:find("true", 1, true) ~= nil)
        if not self.use_hash then
                env.log("WARNING", "mod_hash is not loaded; falling back to global variables (the start lock is no longer atomic)")
        end
        return self
end

function Store:get(key)
        local v
        if self.use_hash then
                v = self.env.api("hash select/" .. M.REALM .. "/" .. key)
        else
                v = self.env.api("global_getvar " .. M.REALM .. "_" .. key)
        end
        v = trim(v)
        if v:sub(1, 4) == "-ERR" then return "" end
        return v
end

function Store:set(key, value)
        if self.use_hash then
                self.env.api("hash insert/" .. M.REALM .. "/" .. key .. "/" .. value)
        else
                self.env.api("global_setvar " .. M.REALM .. "_" .. key .. "=" .. value)
        end
end

-- true when the key was empty and is now ours
function Store:set_if_empty(key, value)
        if self.use_hash then
                local r = self.env.api("hash insert_ifempty/" .. M.REALM .. "/" .. key .. "/" .. value)
                return r:sub(1, 3) == "+OK"
        end
        if self:get(key) ~= "" then return false end
        self:set(key, value)
        return self:get(key) == value
end

function Store:del(key)
        if self.use_hash then
                self.env.api("hash delete/" .. M.REALM .. "/" .. key)
        else
                self.env.api("global_setvar " .. M.REALM .. "_" .. key .. "=")
        end
end

------------------------------------------------------------------------
-- lock: "<run_id>|<started>|<heartbeat>|<members>|<targets>|<state>"
--   state is "running", or "stopping" while a finished run is still sweeping
--   up its calls (a new run waits for that to finish rather than overlapping)
------------------------------------------------------------------------

function M.format_lock(l)
        return table.concat({
                l.run_id, tostring(math.floor(l.started)), tostring(math.floor(l.heartbeat)),
                tostring(l.members or 0), tostring(l.targets or 0), l.state or "running",
        }, "|")
end

function M.parse_lock(v)
        v = trim(v)
        if v == "" then return nil end
        local run_id, started, heartbeat, members, targets, state =
                v:match("^([^|]+)|(%d+)|(%d+)|(%d+)|(%d+)|([%a_]+)$")
        if not run_id then return nil end
        return {
                run_id = run_id, started = tonumber(started), heartbeat = tonumber(heartbeat),
                members = tonumber(members), targets = tonumber(targets), state = state,
        }
end

-- "idle" | "active" | "stopping" | "stale", plus the parsed lock when there is one
function M.status(env, store, uuid)
        local lock = M.parse_lock(store:get(uuid))
        if not lock then return "idle", nil end
        if (env.now() - lock.heartbeat) > M.STALE_SECONDS then return "stale", lock end
        if lock.state == "stopping" then return "stopping", lock end
        return "active", lock
end

------------------------------------------------------------------------
-- hanging up
------------------------------------------------------------------------

-- `hupall <cause> <var> <value>` hangs up EVERY CALL ON THE SWITCH if the
-- variable or the value is empty. The value is therefore only ever a
-- validated uuid, and this is the single place the command is built.
function M.hupall_command(uuid)
        if not M.is_uuid(uuid) then return nil end
        return "hupall NORMAL_CLEARING " .. M.TAG_VAR .. " " .. uuid
end

function M.safe_hupall(env, uuid)
        local cmd = M.hupall_command(uuid)
        if not cmd then
                env.log("ERR", "refusing to run hupall without a valid action uuid")
                return false
        end
        env.api(cmd)
        return true
end

function M.hangup_everything(env, cfg)
        env.api("conference " .. M.conference_name(cfg) .. " hup all")
        M.safe_hupall(env, cfg.uuid)
end

------------------------------------------------------------------------
-- destinations
------------------------------------------------------------------------

-- extensions currently registered in this domain (core registrations table)
function M.registered_extensions(env, domain_name)
        local list, seen = {}, {}
        local xml = env.api("show registrations as xml")
        for row in xml:gmatch("<row[^>]*>(.-)</row>") do
                local user = row:match("<reg_user>([^<]*)</reg_user>")
                local realm = row:match("<realm>([^<]*)</realm>")
                if user and realm and realm == domain_name and M.is_safe_number(user) and not seen[user] then
                        seen[user] = true
                        list[#list + 1] = user
                end
        end
        table.sort(list)
        return list
end

function M.resolve_destinations(env, cfg)
        if cfg.destination_mode == "all" then
                return M.registered_extensions(env, cfg.domain_name), {}
        end
        return M.expand_destinations(cfg.destinations)
end

-- true when `ext@domain` appears as a whole token in `show channels` output
function M.is_busy(channels_text, ext, domain_name)
        local needle = ext .. "@" .. domain_name
        local from = 1
        while true do
                local s, e = channels_text:find(needle, from, true)
                if not s then return false end
                local before = (s > 1) and channels_text:sub(s - 1, s - 1) or ""
                local after = channels_text:sub(e + 1, e + 1)
                if not before:match("[%w%._%-%*#%+]") and not after:match("[%w%._%-]") then
                        return true
                end
                from = e + 1
        end
end

function M.originate_command(cfg, ext, leg_uuid)
        local vars = {
                "origination_uuid=" .. leg_uuid,
                M.TAG_VAR .. "=" .. cfg.uuid,
                "ignore_early_media=true",
                "hangup_after_bridge=false",
                "conference_controls=none", --no keypad controls: a paged phone can never unmute itself
                "originate_timeout=" .. cfg.originate_timeout,
                "origination_caller_id_name='" .. cfg.cid_name .. "'",
                "origination_caller_id_number=" .. cfg.cid_number,
                "domain_name=" .. cfg.domain_name,
        }
        if cfg.domain_uuid ~= "" then vars[#vars + 1] = "domain_uuid=" .. cfg.domain_uuid end
        if cfg.auto_answer == "call_info" then
                vars[#vars + 1] = "sip_h_Call-Info=<sip:" .. cfg.domain_name .. ">;answer-after=0"
        elseif cfg.auto_answer == "sip_auto_answer" then
                vars[#vars + 1] = "sip_auto_answer=true"
        end
        if cfg.alert_info ~= "" then
                vars[#vars + 1] = "sip_h_Alert-Info='" .. cfg.alert_info .. "'"
        end
        if cfg.rtp_secure_media ~= "" then
                vars[#vars + 1] = "rtp_secure_media=" .. cfg.rtp_secure_media
        end
        return "bgapi originate {" .. table.concat(vars, ",") .. "}user/" .. ext .. "@" .. cfg.domain_name
                .. " conference:" .. M.conference_bridge(cfg) .. "+flags{mute} inline"
end

function M.play_command(cfg)
        local loops = (cfg.loops == 0) and "inf" or tostring(cfg.loops)
        return "conference " .. M.conference_name(cfg) .. " play {loops=" .. loops .. "}" .. cfg.file
end

-- "playing" | "idle" | "missing" | "unsupported"
function M.play_state(reply)
        reply = trim(reply)
        if reply:sub(1, 3) == "+OK" then return "playing" end
        if reply:find("Nothing is playing", 1, true) then return "idle" end
        if reply:find("^%-ERR Conference command") then return "unsupported" end
        return "missing"
end

------------------------------------------------------------------------
-- cancel
------------------------------------------------------------------------

-- First half of a cancel: tell the running controller to stop (when there is
-- one) and hang up every phone at once. Returns the state the action was in.
local function request_cancel(env, store, cfg)
        local state, lock = M.status(env, store, cfg.uuid)

        if state == "active" then
                -- addressed to one specific run, so a stale flag can never cancel a later one
                store:set(cfg.uuid .. ".cancel", lock.run_id)
        end

        -- silence first, bookkeeping second
        M.hangup_everything(env, cfg)
        return state
end

-- Second half: wait for the controller to let go of its lock, and clear the
-- state by hand when it does not.
local function finish_cancel(env, store, cfg, state)
        if state == "idle" then
                return "idle"
        end

        if state == "active" or state == "stopping" then
                -- give the controller a moment to acknowledge and release the lock itself
                for _ = 1, 16 do
                        if M.status(env, store, cfg.uuid) == "idle" then
                                env.log("NOTICE", "[" .. cfg.uuid .. "] cancelled")
                                return "cancelled"
                        end
                        env.sleep(250)
                end
                if M.status(env, store, cfg.uuid) == "idle" then
                        env.log("NOTICE", "[" .. cfg.uuid .. "] cancelled")
                        return "cancelled"
                end
                env.log("WARNING", "[" .. cfg.uuid .. "] controller did not acknowledge the cancel; forcing")
                M.hangup_everything(env, cfg)
        end

        -- stale lock, or a controller that did not answer: clear the state by hand
        store:del(cfg.uuid)
        if state == "stale" then store:del(cfg.uuid .. ".cancel") end
        env.log("NOTICE", "[" .. cfg.uuid .. "] cancelled (lock cleared)")
        return "cancelled"
end

-- Returns "cancelled" when something was running, "idle" when nothing was.
-- Safe to call at any time and from anywhere (dial code, GUI, hangup hook).
function M.cancel(env, cfg)
        local store = Store.new(env)
        return finish_cancel(env, store, cfg, request_cancel(env, store, cfg))
end

-- Stop several actions of one domain. All of them are silenced before any of
-- them is waited for. Returns how many were running, how many were named,
-- and the uuids of the ones that were running.
function M.cancel_list(env, domain_name, uuids)
        local store = Store.new(env)

        local targets = {}
        for _, uuid in ipairs(uuids or {}) do
                if M.is_uuid(uuid) then
                        local one = { uuid = uuid, domain_name = domain_name }
                        targets[#targets + 1] = { cfg = one, state = request_cancel(env, store, one) }
                end
        end

        local stopped = {}
        for _, t in ipairs(targets) do
                if finish_cancel(env, store, t.cfg, t.state) == "cancelled" then stopped[#stopped + 1] = t.cfg.uuid end
        end
        return #stopped, #targets, stopped
end

-- A cancel code shared by several actions: stop every one of them that is
-- running, whatever their PINs (the caller has already been checked).
-- Returns "cancelled" (at least one was running) or "idle", then how many
-- were running and how many were named.
function M.cancel_all(env, cfg)
        local uuids = (cfg.uuids and #cfg.uuids > 0) and cfg.uuids or { cfg.uuid }
        local running, named = M.cancel_list(env, cfg.domain_name, uuids)
        return (running > 0) and "cancelled" or "idle", running, named
end

-- What a cancel code would stop right now: the actions behind it that are
-- running, split into those anyone may stop and those that need a PIN.
-- Returns open (list of uuids), locked (list of { uuid = , pins = }), named.
function M.cancel_targets(env, cfg)
        local store = Store.new(env)
        local uuids = (cfg.uuids and #cfg.uuids > 0) and cfg.uuids or { cfg.uuid }
        local open, locked = {}, {}
        for _, uuid in ipairs(uuids) do
                if M.status(env, store, uuid) ~= "idle" then
                        local pins = (cfg.pin_for and cfg.pin_for[uuid]) or ""
                        if pins == "" then
                                open[#open + 1] = uuid
                        else
                                locked[#locked + 1] = { uuid = uuid, pins = pins }
                        end
                end
        end
        return open, locked, #uuids
end

-- The running, PIN protected actions that the digits entered may stop.
function M.unlocked_by(locked, digits)
        local uuids = {}
        if digits == nil or digits == "" then return uuids end
        for _, t in ipairs(locked or {}) do
                for pin in t.pins:gmatch("[^,]+") do
                        if pin == digits then uuids[#uuids + 1] = t.uuid break end
                end
        end
        return uuids
end

------------------------------------------------------------------------
-- the controller
------------------------------------------------------------------------

local function acquire(env, store, cfg, lock)
        for _ = 1, 32 do
                lock.heartbeat = env.now()
                if store:set_if_empty(cfg.uuid, M.format_lock(lock)) then return true end

                local state = M.status(env, store, cfg.uuid)
                if state == "active" then
                        return false
                elseif state == "stale" then
                        -- a previous run died without cleaning up: sweep its leftovers and take over
                        env.log("WARNING", "[" .. cfg.uuid .. "] clearing a stale lock left by a previous run")
                        M.hangup_everything(env, cfg)
                        store:del(cfg.uuid)
                elseif state == "stopping" then
                        -- the previous run is still sweeping up; starting now would get
                        -- our own legs swept with it, so wait for it to let go
                        env.sleep(250)
                end
                -- (idle: the lock was released between the two calls; just try again)
        end
        return false
end

-- Run one action to completion. Returns a short result string:
--   "active"          another run already holds the lock (nothing was done)
--   "error:<why>"     could not start
--   "cancelled" | "timeout" | "completed" | "ended" | "no_destinations" | "preempted"
function M.run(env, cfg)
        local log = function(level, msg) env.log(level, "[" .. cfg.uuid .. "] " .. msg) end

        if cfg.type == "broadcast" and not env.file_exists(cfg.file) then
                log("ERR", "audio file not found or not readable: " .. cfg.file)
                return "error:file"
        end
        if cfg.type == "page" and cfg.anchor_uuid == "" then
                -- a live page needs a caller to do the talking
                log("ERR", "a live page can only be started by dialling its code")
                return "error:anchor"
        end

        local store = Store.new(env)
        local name = M.conference_name(cfg)
        local started = env.now()
        local lock = {
                run_id = env.uuid(), started = started, heartbeat = started,
                members = 0, targets = 0, state = "running",
        }

        if not acquire(env, store, cfg, lock) then
                log("NOTICE", "already active; not starting a second run")
                return "active"
        end
        -- a cancel flag can only be left over from an earlier run
        store:del(cfg.uuid .. ".cancel")

        local legs = {}        -- ext -> leg
        local order = {}       -- stable iteration order
        local queue = {}       -- legs waiting to be originated
        local result = nil
        local owns_lock = true

        local function add_target(ext, deferred)
                if legs[ext] then return end
                local leg = { ext = ext, state = deferred and "deferred" or "queued", attempts = 0, at = 0 }
                legs[ext] = leg
                order[#order + 1] = leg
                if not deferred then queue[#queue + 1] = leg end
        end

        local function load_targets()
                local list, problems = M.resolve_destinations(env, cfg)
                for _, p in ipairs(problems) do log("WARNING", p) end
                for _, ext in ipairs(list) do
                        if ext == cfg.initiator then
                                -- the person who dialled the code is on that phone right now.
                                -- For a broadcast their phone joins once they hang up.
                                if cfg.type == "broadcast" and cfg.anchor_uuid ~= "" then add_target(ext, true) end
                        else
                                add_target(ext, false)
                        end
                end
        end

        local channels_text, channels_at = "", -1
        local function busy(ext)
                local now = env.now()
                if channels_at < 0 or (now - channels_at) >= 2 then
                        channels_text = env.api("show channels")
                        channels_at = now
                end
                return M.is_busy(channels_text, ext, cfg.domain_name)
        end

        local function originate(leg, now)
                if cfg.skip_busy and busy(leg.ext) then
                        leg.state = "skipped"
                        leg.at = now
                        return
                end
                leg.uuid = env.uuid()
                leg.attempts = leg.attempts + 1
                leg.at = now
                leg.state = "dialing"
                env.api(M.originate_command(cfg, leg.ext, leg.uuid))
        end

        local function teardown(why)
                if owns_lock then
                        local held = M.parse_lock(store:get(cfg.uuid))
                        if held and held.run_id == lock.run_id then
                                lock.state, lock.heartbeat, lock.members = "stopping", env.now(), 0
                                store:set(cfg.uuid, M.format_lock(lock))
                        end
                        M.hangup_everything(env, cfg)
                        -- a bgapi originate issued just before the hangup can still create
                        -- its channel afterwards, so sweep again once it has had time to
                        -- appear. The lock is held (as "stopping") until then so that a new
                        -- run cannot start in the gap and have its legs swept away.
                        env.sleep(1500)
                        M.hangup_everything(env, cfg)
                        local current = M.parse_lock(store:get(cfg.uuid))
                        if current and current.run_id == lock.run_id then store:del(cfg.uuid) end
                end
                -- (when another run has taken the lock, the conference and the tagged
                -- legs are now its property: leave them alone)
                local flag = store:get(cfg.uuid .. ".cancel")
                if flag == lock.run_id then store:del(cfg.uuid .. ".cancel") end
                log("NOTICE", "finished: " .. tostring(why) .. " after " .. math.floor(env.now() - started) .. "s")
        end

        local function main()
                load_targets()
                lock.targets = #order
                if #order == 0 then
                        log("WARNING", "no destinations to page")
                        return "no_destinations"
                end
                log("NOTICE", string.format("starting %s '%s' for %d destination(s), conference %s",
                        cfg.type, cfg.name, #order, name))
                -- publish the number of phones straight away, so the list page does not
                -- show "0 / 0 phones" until the first heartbeat
                do
                        local held = M.parse_lock(store:get(cfg.uuid))
                        if held and held.run_id == lock.run_id then store:set(cfg.uuid, M.format_lock(lock)) end
                end

                local per_tick = math.max(1, math.floor(cfg.originate_rate * M.TICK_MS / 1000))
                local play = { conf_seen_at = nil, issued_at = nil, seen_playing = false, warned = false, failures = 0 }
                local last_heartbeat, last_sweep, last_refresh = started, started, started
                local live = 0

                while true do
                        local now = env.now()

                        -- 1. cancel request addressed to this run
                        if store:get(cfg.uuid .. ".cancel") == lock.run_id then return "cancelled" end

                        -- 2. hard stop
                        if cfg.timeout > 0 and (now - started) >= cfg.timeout then return "timeout" end

                        -- 3. heartbeat, and make sure the lock is still ours
                        if (now - last_heartbeat) >= M.HEARTBEAT_SECONDS then
                                last_heartbeat = now
                                local current = M.parse_lock(store:get(cfg.uuid))
                                if not current then
                                        -- the lock was cleared underneath us (a forced cancel)
                                        return "cancelled"
                                end
                                if current.run_id ~= lock.run_id then
                                        owns_lock = false
                                        return "preempted"
                                end
                                local count = tonumber((env.api("conference " .. name .. " get count"):match("^%s*(%d+)")))
                                lock.members = count or 0
                                lock.heartbeat = now
                                store:set(cfg.uuid, M.format_lock(lock))
                        end

                        -- 4. originate the next batch
                        local n = 0
                        while n < per_tick and #queue > 0 do
                                originate(table.remove(queue, 1), now)
                                n = n + 1
                        end

                        -- 5. a live page lasts exactly as long as the person talking
                        if cfg.type == "page" and cfg.anchor_uuid ~= "" and (now - started) >= M.LEG_GRACE_SECONDS then
                                if trim(env.api("uuid_exists " .. cfg.anchor_uuid)) ~= "true" then return "ended" end
                        end

                        -- 6. playback, driven by what mod_conference itself reports
                        if cfg.type == "broadcast" then
                                local st = M.play_state(env.api("conference " .. name .. " play_status"))
                                if st == "unsupported" then
                                        if not play.warned then
                                                play.warned = true
                                                log("WARNING", "this FreeSWITCH has no 'conference play_status'; falling back to blind playback")
                                        end
                                        local exists = env.api("conference " .. name .. " get count"):match("^%s*%d+") ~= nil
                                        st = (not exists) and "missing" or (play.issued_at and "playing" or "idle")
                                end
                                if st == "playing" then
                                        play.conf_seen_at = play.conf_seen_at or now
                                        play.seen_playing = true
                                elseif st == "idle" then
                                        play.conf_seen_at = play.conf_seen_at or now
                                        if play.seen_playing and cfg.loops > 0 then
                                                return "completed"
                                        end
                                        if (now - play.conf_seen_at) >= cfg.start_delay
                                                and (play.issued_at == nil or (now - play.issued_at) >= 2) then
                                                play.issued_at = now
                                                local r = env.api(M.play_command(cfg))
                                                if r:sub(1, 3) == "+OK" then
                                                        play.failures = 0
                                                        -- trust the +OK: a very short file can finish between two ticks
                                                        play.seen_playing = true
                                                else
                                                        play.failures = play.failures + 1
                                                        log("ERR", "could not start playback: " .. trim(r))
                                                        -- phones sitting off-hook in silence help nobody
                                                        if play.failures >= 5 then return "error:playback" end
                                                end
                                        end
                                else
                                        -- no conference (yet, or any more): the next one starts from scratch
                                        play.conf_seen_at, play.issued_at, play.seen_playing = nil, nil, false
                                end
                        end

                        -- 7. leg liveness, re-calls and the deferred initiator
                        if (now - last_sweep) >= M.SWEEP_SECONDS then
                                last_sweep = now

                                if cfg.persistent and cfg.destination_mode == "all"
                                        and (now - last_refresh) >= cfg.retry_interval then
                                        -- pick up phones that registered after the broadcast began
                                        last_refresh = now
                                        load_targets()
                                        lock.targets = #order
                                end

                                live = 0
                                local pending = #queue
                                for _, leg in ipairs(order) do
                                        if leg.state == "dialing" then
                                                if (now - leg.at) < M.LEG_GRACE_SECONDS
                                                        or trim(env.api("uuid_exists " .. leg.uuid)) == "true" then
                                                        live = live + 1
                                                else
                                                        leg.state = "dead"
                                                        leg.at = now
                                                end
                                        elseif leg.state == "deferred" then
                                                if trim(env.api("uuid_exists " .. cfg.anchor_uuid)) ~= "true" then
                                                        leg.state = "queued"
                                                        queue[#queue + 1] = leg
                                                end
                                                pending = pending + 1
                                        end
                                        if cfg.persistent and (leg.state == "dead" or leg.state == "skipped")
                                                and (now - leg.at) >= cfg.retry_interval then
                                                leg.state = "queued"
                                                queue[#queue + 1] = leg
                                                pending = pending + 1
                                        end
                                end

                                -- 8. nobody left to play to, and nobody will be re-called
                                if not cfg.persistent and live == 0 and pending == 0 then
                                        return "no_destinations"
                                end
                        end

                        env.sleep(M.TICK_MS)
                end
        end

        local ok, outcome = pcall(main)
        if ok then
                result = outcome
        else
                result = "error:" .. tostring(outcome)
                log("ERR", "controller failed: " .. tostring(outcome))
        end
        -- whatever happened above, never leave calls or a lock behind
        local ok2, err2 = pcall(teardown, result)
        if not ok2 then log("ERR", "teardown failed: " .. tostring(err2)) end
        return result
end

return M
