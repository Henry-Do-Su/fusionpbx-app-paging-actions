--      fake_switch.lua - a tiny in-memory stand-in for FreeSWITCH, for the engine tests.
--
--      It understands just the API commands the engine sends and keeps a virtual
--      clock, so a test that "runs for an hour" finishes in milliseconds. Several
--      engine calls can run side by side as coroutines (a controller and a cancel,
--      two competing controllers, ...): env.sleep() yields to the scheduler.

local Fake = {}
Fake.__index = Fake

local function trim(s) return (tostring(s):gsub("^%s+", ""):gsub("%s+$", "")) end

function Fake.new(opts)
        opts = opts or {}
        local self = setmetatable({}, Fake)
        self.time_ms = 1000000 * 1000       -- virtual clock
        self.hash = {}                      -- mod_hash contents
        self.globals = {}                   -- global variables
        self.has_hash = opts.has_hash ~= false
        self.has_play_status = opts.has_play_status ~= false
        self.channels = {}                  -- uuid -> { ext, tag, conference, answered, vars }
        self.conferences = {}               -- name -> { members = {uuid=true}, file = nil|{loops, ends_at} }
        self.registrations = opts.registrations or {}   -- { {user=, realm=}, ... }
        self.phones = opts.phones or {}     -- ext -> behaviour table
        self.default_phone = opts.default_phone or { answer_after = 1 }
        self.files = opts.files or {}       -- path -> duration in seconds
        self.extra_channels = opts.extra_channels or "" -- appended to `show channels`
        self.events = {}                    -- scheduled callbacks { at_ms, fn }
        self.threads = {}
        self.log = {}                       -- every API command, in order
        self.messages = {}                  -- engine log lines
        self.uuid_counter = 0
        self.play_fails = opts.play_fails or false
        return self
end

function Fake:now() return self.time_ms / 1000 end

function Fake:at(seconds_from_now, fn)
        self.events[#self.events + 1] = { at = self.time_ms + seconds_from_now * 1000, fn = fn }
end

function Fake:new_uuid()
        self.uuid_counter = self.uuid_counter + 1
        return string.format("00000000-0000-4000-8000-%012d", self.uuid_counter)
end

-- an ordinary call that is nothing to do with paging (to prove hupall leaves it alone)
function Fake:add_plain_channel(ext)
        local uuid = self:new_uuid()
        self.channels[uuid] = { ext = ext, vars = {} }
        return uuid
end

function Fake:kill(uuid)
        local ch = self.channels[uuid]
        if not ch then return end
        self.channels[uuid] = nil
        if ch.conference then
                local conf = self.conferences[ch.conference]
                if conf then
                        conf.members[uuid] = nil
                        if next(conf.members) == nil then self.conferences[ch.conference] = nil end
                end
        end
end

function Fake:join(uuid, conference)
        local ch = self.channels[uuid]
        if not ch then return end
        ch.conference = conference
        ch.answered = true
        local conf = self.conferences[conference]
        if not conf then
                conf = { members = {}, created_at = self.time_ms }
                self.conferences[conference] = conf
        end
        conf.members[uuid] = true
end

function Fake:member_count(conference)
        local conf = self.conferences[conference]
        if not conf then return nil end
        local n = 0
        for _ in pairs(conf.members) do n = n + 1 end
        return n
end

function Fake:count_tagged(tag)
        local n = 0
        for _, ch in pairs(self.channels) do
                if ch.vars and ch.vars.paging_action_tag == tag then n = n + 1 end
        end
        return n
end

function Fake:commands(pattern)
        local out = {}
        for _, c in ipairs(self.log) do
                if c:find(pattern) then out[#out + 1] = c end
        end
        return out
end

-- keep a looping/finite file node up to date with the clock
function Fake:refresh_file(conf)
        local f = conf.file
        if not f then return end
        if f.loops == -1 then return end
        if self.time_ms >= f.ends_at then conf.file = nil end
end

function Fake:api(cmd)
        self.log[#self.log + 1] = cmd
        local verb, rest = cmd:match("^(%S+)%s*(.*)$")

        if verb == "module_exists" then
                if rest == "mod_hash" then return self.has_hash and "true" or "false" end
                return "true"

        elseif verb == "create_uuid" then
                return self:new_uuid()

        elseif verb == "hash" then
                local op, realm, key, value = rest:match("^([^/]+)/([^/]+)/([^/]+)/?(.*)$")
                local k = realm .. "_" .. key
                if op == "insert" then self.hash[k] = value return "+OK\n"
                elseif op == "insert_ifempty" then
                        if self.hash[k] ~= nil then return "-ERR key already exists\n" end
                        self.hash[k] = value return "+OK\n"
                elseif op == "select" then return self.hash[k] or ""
                elseif op == "delete" then
                        if self.hash[k] == nil then return "-ERR Not found\n" end
                        self.hash[k] = nil return "+OK\n"
                end
                return "-ERR Usage\n"

        elseif verb == "global_getvar" then
                return self.globals[rest] or ""
        elseif verb == "global_setvar" then
                local k, v = rest:match("^([^=]+)=(.*)$")
                if v == "" then self.globals[k] = nil else self.globals[k] = v end
                return "+OK"

        elseif verb == "uuid_exists" then
                return self.channels[trim(rest)] and "true" or "false"

        elseif verb == "show" then
                if rest == "registrations as xml" then
                        local rows = {}
                        for i, r in ipairs(self.registrations) do
                                rows[#rows + 1] = string.format(
                                        '<row row_id="%d"><reg_user>%s</reg_user><realm>%s</realm><token>t</token></row>', i, r.user, r.realm)
                        end
                        return '<result row_count="' .. #rows .. '">' .. table.concat(rows) .. "</result>"
                elseif rest == "channels" then
                        return self.extra_channels
                end
                return ""

        elseif verb == "hupall" then
                local cause, var, value = rest:match("^(%S+)%s*(%S*)%s*(%S*)$")
                if var == "" or value == "" then
                        -- exactly what the real thing does: everything dies
                        for uuid in pairs(self.channels) do self:kill(uuid) end
                        self.hupall_everything = true
                        return "+OK hangup all channels with cause " .. tostring(cause)
                end
                for uuid, ch in pairs(self.channels) do
                        if ch.vars and ch.vars[var] == value then self:kill(uuid) end
                end
                return "+OK hangup all channels matching"

        elseif verb == "bgapi" then
                local vars_text, ext, domain, bridge =
                        rest:match("^originate {(.-)}user/([^@]+)@(%S+) conference:(%S+)%+flags{mute} inline$")
                if not vars_text then error("fake_switch: cannot parse originate: " .. cmd) end
                local vars = {}
                for pair in vars_text:gmatch("[^,]+") do
                        local k, v = pair:match("^([^=]+)=(.*)$")
                        if k then vars[k] = v end
                end
                local uuid = vars.origination_uuid
                local conference = bridge:match("^(.*)@[^@]+$")   -- strip the profile
                local behaviour = self.phones[ext] or self.default_phone
                if type(behaviour) == "function" then behaviour = behaviour(self, ext) end
                self.originated = self.originated or {}
                self.originated[#self.originated + 1] = { ext = ext, uuid = uuid, at = self:now(), vars = vars, bridge = bridge }
                if behaviour.reject then
                        -- e.g. USER_NOT_REGISTERED: the channel never exists
                        return "+OK Job-UUID: " .. self:new_uuid()
                end
                -- the channel appears a moment after bgapi returns
                self:at(behaviour.create_after or 0.1, function()
                        self.channels[uuid] = { ext = ext, vars = vars, tag = vars.paging_action_tag }
                        if behaviour.answer_after then
                                self:at(behaviour.answer_after, function()
                                        if self.channels[uuid] then self:join(uuid, conference) end
                                end)
                                if behaviour.hangup_after then
                                        self:at(behaviour.answer_after + behaviour.hangup_after, function() self:kill(uuid) end)
                                end
                        else
                                -- rings out
                                self:at(behaviour.ring_for or tonumber(vars.originate_timeout) or 20, function() self:kill(uuid) end)
                        end
                end)
                return "+OK Job-UUID: " .. self:new_uuid()

        elseif verb == "conference" then
                local name, sub, arg = rest:match("^(%S+)%s+(%S+)%s*(.*)$")
                local conf = self.conferences[name]
                if not conf then return "-ERR Conference " .. tostring(name) .. " not found\n" end
                if sub == "play_status" then
                        if not self.has_play_status then return "-ERR Conference command 'play_status' not found.\n" end
                        self:refresh_file(conf)
                        if conf.file then return "+OK 0/0 " .. conf.file.path .. "\n" end
                        return "-ERR Nothing is playing\n"
                elseif sub == "play" then
                        local loops, path = arg:match("^{loops=([%w]+)}(%S+)$")
                        local duration = self.files[path]
                        if self.play_fails or not duration then return "-ERR (play) File: " .. arg .. " not found.\n" end
                        local n = (loops == "inf") and -1 or tonumber(loops)
                        conf.plays = (conf.plays or 0) + 1
                        self.total_plays = (self.total_plays or 0) + 1
                        conf.file = { path = path, loops = n, ends_at = self.time_ms + duration * 1000 * math.max(n, 1) }
                        return "+OK (play) Playing file " .. arg .. "\n"
                elseif sub == "hup" then
                        for uuid in pairs(conf.members) do self:kill(uuid) end
                        return "+OK\n"
                elseif sub == "get" and arg == "count" then
                        return tostring(self:member_count(name)) .. "\n"
                end
                return "-ERR Conference command '" .. sub .. "' not found.\n"
        end

        error("fake_switch: unexpected API command: " .. cmd)
end

-- an env for one engine call; sleep yields to the scheduler
function Fake:env()
        local fake = self
        return {
                api = function(cmd) return fake:api(cmd) end,
                sleep = function(ms) coroutine.yield(ms) end,
                now = function() return fake:now() end,
                log = function(level, msg) fake.messages[#fake.messages + 1] = level .. " " .. msg end,
                uuid = function() return fake:new_uuid() end,
                file_exists = function(path) return fake.files[path] ~= nil end,
        }
end

-- start fn(env) as a "thread" after `delay` seconds; returns a handle with .result
function Fake:spawn(fn, delay)
        local handle = { done = false }
        local co = coroutine.create(function()
                handle.result = fn(self:env())
                handle.done = true
        end)
        self.threads[#self.threads + 1] = { co = co, wake = self.time_ms + (delay or 0) * 1000, handle = handle }
        return handle
end

-- advance the virtual clock until every thread has finished (or `limit` seconds pass)
function Fake:run(limit)
        local deadline = self.time_ms + (limit or 86400) * 1000
        while true do
                -- next thing to happen: an event or a thread wake-up
                local next_at = nil
                for _, e in ipairs(self.events) do
                        if not next_at or e.at < next_at then next_at = e.at end
                end
                local alive = false
                for _, t in ipairs(self.threads) do
                        if coroutine.status(t.co) ~= "dead" then
                                alive = true
                                if not next_at or t.wake < next_at then next_at = t.wake end
                        end
                end
                if not alive then return true end
                if next_at > deadline then return false end
                if next_at > self.time_ms then self.time_ms = next_at end

                -- fire due events (they may schedule more)
                local i = 1
                while i <= #self.events do
                        local e = self.events[i]
                        if e.at <= self.time_ms then
                                table.remove(self.events, i)
                                e.fn()
                        else
                                i = i + 1
                        end
                end
                -- resume due threads
                for _, t in ipairs(self.threads) do
                        if coroutine.status(t.co) ~= "dead" and t.wake <= self.time_ms then
                                local ok, ms = coroutine.resume(t.co)
                                if not ok then error("thread failed: " .. tostring(ms)) end
                                if coroutine.status(t.co) ~= "dead" then
                                        t.wake = self.time_ms + (tonumber(ms) or 0)
                                end
                        end
                end
        end
end

return Fake
