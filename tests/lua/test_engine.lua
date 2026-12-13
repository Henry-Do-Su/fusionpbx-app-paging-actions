--      test_engine.lua - exercises resources/engine.lua against fake_switch.lua
--
--      Run from the repository root:   lua tests/lua/test_engine.lua
--      (any Lua 5.1 - 5.4; no FreeSWITCH needed)

local here = arg and arg[0] and arg[0]:match("^(.*)/[^/]+$") or "."
local root = here .. "/../.."
local engine = assert(loadfile(root .. "/resources/scripts/app/paging_actions/resources/engine.lua"))()
local Fake = assert(loadfile(here .. "/fake_switch.lua"))()

local passed, failed = 0, 0
local current = ""

local function check(cond, what)
        if cond then
                passed = passed + 1
        else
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
        if not ok then
                failed = failed + 1
                print("  ERROR [" .. name .. "] " .. tostring(err))
        end
end

local UUID   = "d1ae5f52-fffa-459d-a182-9d0649a96280"
local DOMAIN = "school.example.com"
local FILE   = "/var/lib/freeswitch/recordings/school.example.com/lockdown.wav"
local CONF   = "pa-" .. UUID .. "@" .. DOMAIN

local function config(overrides)
        local raw = {
                uuid = UUID, domain_name = DOMAIN, type = "broadcast", name = "Lockdown",
                destinations = "1001,1002,1003", file = FILE, loops = "0", timeout = "3600",
                cid_name = "Lockdown",
        }
        for k, v in pairs(overrides or {}) do raw[k] = v end
        local cfg, err = engine.normalize(function(k) return raw[k] end)
        assert(cfg, err)
        return cfg
end

local function fake(opts)
        opts = opts or {}
        opts.files = opts.files or { [FILE] = 30 }
        return Fake.new(opts)
end

------------------------------------------------------------------------
-- pure helpers
------------------------------------------------------------------------

test("expand_destinations", function()
        local list, problems = engine.expand_destinations("1001, 1005-1008 ,2000;1001\n*55")
        eq(table.concat(list, ","), "1001,1005,1006,1007,1008,2000,*55", "list")
        eq(#problems, 0, "no problems")

        list, problems = engine.expand_destinations("0098-0101")
        eq(table.concat(list, ","), "0098,0099,0100,0101", "zero padded range")

        list, problems = engine.expand_destinations("2000-1000, 1-999999, ext'x, 10$0, {1001}")
        eq(#list, 0, "nothing usable")
        eq(#problems, 5, "five problems reported")

        list = engine.expand_destinations("reception, 1001")
        eq(table.concat(list, ","), "reception,1001", "alphanumeric extensions are fine")

        list = engine.expand_destinations("")
        eq(#list, 0, "empty string")
end)

test("payload round trip", function()
        local src = { a = "plain", b = "has space & = / {x}", c = "*90", d = "" }
        local encoded = engine.encode_payload(src)
        check(not encoded:find("%s"), "no whitespace in payload")
        local back = engine.decode_payload(encoded)
        eq(back.a, "plain"); eq(back.b, "has space & = / {x}"); eq(back.c, "*90")
        eq(back.d, nil, "empty values are dropped")
end)

test("is_busy matches whole extensions only", function()
        local text = "uuid,inbound,sofia/internal/1100@school.example.com,CS_EXECUTE\n"
        check(engine.is_busy(text, "1100", DOMAIN), "1100 is busy")
        check(not engine.is_busy(text, "100", DOMAIN), "100 must not match inside 1100")
        check(not engine.is_busy(text, "1100", "example.com"), "other domain")
        check(not engine.is_busy("sofia/internal/1100@school.example.com.au", "1100", DOMAIN), "longer domain")
end)

test("hupall can never be built without a uuid", function()
        eq(engine.hupall_command(""), nil)
        eq(engine.hupall_command(nil), nil)
        eq(engine.hupall_command("abc def"), nil)
        eq(engine.hupall_command(UUID .. " x"), nil)
        eq(engine.hupall_command(UUID), "hupall NORMAL_CLEARING paging_action_tag " .. UUID)

        local f = fake()
        local keep = f:add_plain_channel("2000")
        check(not engine.safe_hupall(f:env(), ""), "refused")
        check(f.channels[keep] ~= nil, "unrelated call untouched")
        eq(#f:commands("^hupall"), 0, "no hupall was sent")
end)

test("normalize validates and applies defaults", function()
        local cfg, err = engine.normalize(function() return nil end)
        eq(cfg, nil); check(err:find("uuid"), "uuid error")

        cfg, err = engine.normalize(function(k)
                return ({ uuid = UUID, domain_name = DOMAIN, file = "/tmp/my file.wav" })[k]
        end)
        eq(cfg, nil); check(err and err:find("spaces"), "file with a space is refused")

        cfg, err = engine.normalize(function(k)
                return ({ uuid = UUID, domain_name = "bad domain;x", file = FILE })[k]
        end)
        eq(cfg, nil, "bad domain refused")

        cfg = config({ cid_name = "Lock'down, {x}", persistent = "true", type = "page" })
        eq(cfg.cid_name, "Lockdown x", "caller id name sanitised")
        eq(cfg.persistent, false, "a live page is never persistent")
        eq(cfg.profile, "page", "live page uses the page profile")

        cfg = config()
        eq(cfg.profile, "paging_actions"); eq(cfg.loops, 0); eq(cfg.start_delay, 2)
        eq(cfg.retry_interval, 15); eq(cfg.auto_answer, "call_info")
        -- no caller ID number set: never let FreeSWITCH fall back to 0000000000
        eq(cfg.cid_number, "page", "default caller id number")
        check(engine.originate_command(cfg, "1001", "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")
                :find("origination_caller_id_number=page,", 1, true), "originate carries the default number")
        eq(config({ cid_number = "5000" }).cid_number, "5000", "a number that was set is kept")
        eq(config({ cid_number = "50 00;x" }).cid_number, "page", "an unsafe number falls back to the default")

        -- a cancel does not need a file
        cfg, err = engine.normalize(function(k)
                return ({ uuid = UUID, domain_name = DOMAIN, mode = "cancel" })[k]
        end)
        check(cfg ~= nil and cfg.mode == "cancel", "cancel config")
end)

test("originate and play commands", function()
        local cfg = config({ domain_uuid = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa" })
        local cmd = engine.originate_command(cfg, "1001", "bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb")
        check(cmd:find("^bgapi originate {"), "bgapi originate")
        check(cmd:find("origination_uuid=bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb", 1, true), "known leg uuid")
        check(cmd:find("paging_action_tag=" .. UUID, 1, true), "tagged")
        check(cmd:find("}user/1001@" .. DOMAIN .. " conference:" .. CONF .. "@paging_actions+flags{mute} inline", 1, true), "target and conference")
        check(cmd:find("sip_h_Call-Info=<sip:" .. DOMAIN .. ">;answer-after=0", 1, true), "auto answer")

        eq(engine.play_command(cfg), "conference " .. CONF .. " play {loops=inf}" .. FILE)
        eq(engine.play_command(config({ loops = "3" })), "conference " .. CONF .. " play {loops=3}" .. FILE)
end)

test("play_state", function()
        eq(engine.play_state("+OK 0/0 /x.wav\n"), "playing")
        eq(engine.play_state("-ERR Nothing is playing\n"), "idle")
        eq(engine.play_state("-ERR Conference pa-x@d not found\n"), "missing")
        eq(engine.play_state("-ERR Conference command 'play_status' not found.\n"), "unsupported")
        eq(engine.play_state(""), "missing")
end)

------------------------------------------------------------------------
-- the controller
------------------------------------------------------------------------

test("lockdown: loops natively until cancelled, caller-independent", function()
        local f = fake()
        local keep = f:add_plain_channel("2000")
        local cfg = config()
        local run = f:spawn(function(env) return engine.run(env, cfg) end)
        local cancel = f:spawn(function(env) return engine.cancel(env, cfg) end, 600)

        local members_mid, lock_mid, lock_early
        f:at(1, function() lock_early = engine.parse_lock(f.hash["paging_actions_" .. UUID]) end)
        f:at(300, function()
                members_mid = f:member_count(CONF)
                lock_mid = engine.parse_lock(f.hash["paging_actions_" .. UUID])
        end)
        check(f:run(700), "finished")

        eq(run.result, "cancelled"); eq(cancel.result, "cancelled")
        eq(members_mid, 3, "all three phones were in the conference")
        check(lock_mid and lock_mid.members == 3 and lock_mid.targets == 3, "heartbeat reports members")
        check(lock_early and lock_early.targets == 3 and lock_early.state == "running",
                "the phone count is published at the start, before the first heartbeat")
        eq(#f.originated, 3, "three legs, no retries")
        eq(f.total_plays, 1, "one play command for ten minutes of looping")
        eq(#f:commands("{loops=inf}"), 1, "native infinite loop")
        eq(#f:commands("^sched_api"), 0, "no scheduler involved")
        eq(f:count_tagged(UUID), 0, "no paged legs left")
        eq(f.conferences[CONF], nil, "conference gone")
        eq(f.hash["paging_actions_" .. UUID], nil, "lock released")
        eq(f.hash["paging_actions_" .. UUID .. ".cancel"], nil, "cancel flag cleared")
        check(f.channels[keep] ~= nil, "an unrelated call survived")
        check(not f.hupall_everything, "hupall never ran without a tag")
end)

test("second start while active does nothing", function()
        local f = fake()
        local cfg = config()
        local first = f:spawn(function(env) return engine.run(env, cfg) end)
        local second = f:spawn(function(env) return engine.run(env, cfg) end, 30)
        f:spawn(function(env) return engine.cancel(env, cfg) end, 60)
        check(f:run(200), "finished")
        eq(second.result, "active"); eq(first.result, "cancelled")
        eq(#f.originated, 3, "the second run originated nothing")
        eq(f.total_plays, 1)
end)

test("two simultaneous starts: exactly one wins", function()
        local f = fake()
        local cfg = config()
        local a = f:spawn(function(env) return engine.run(env, cfg) end)
        local b = f:spawn(function(env) return engine.run(env, cfg) end)
        f:spawn(function(env) return engine.cancel(env, cfg) end, 20)
        check(f:run(100), "finished")
        local results = { a.result, b.result }
        table.sort(results)
        eq(table.concat(results, ","), "active,cancelled")
        eq(#f.originated, 3)
end)

test("stale lock from a dead run is taken over", function()
        local f = fake()
        local cfg = config()
        -- a lock whose heartbeat stopped a minute ago, and an orphaned leg
        f.hash["paging_actions_" .. UUID] = engine.format_lock({
                run_id = "dead-run", started = f:now() - 300, heartbeat = f:now() - 60, members = 1, targets = 1, state = "running",
        })
        local orphan = f:new_uuid()
        f.channels[orphan] = { ext = "1009", vars = { paging_action_tag = UUID } }
        f:join(orphan, CONF)

        local run = f:spawn(function(env) return engine.run(env, cfg) end)
        local orphan_alive_after_start
        f:at(1, function() orphan_alive_after_start = f.channels[orphan] ~= nil end)
        f:spawn(function(env) return engine.cancel(env, cfg) end, 30)
        check(f:run(100), "finished")
        eq(run.result, "cancelled")
        eq(orphan_alive_after_start, false, "orphaned leg swept before the new run")
        eq(#f.originated, 3)
end)

test("cancel with a stale lock clears it; cancel when idle says idle", function()
        local f = fake()
        local cfg = config()
        local idle = f:spawn(function(env) return engine.cancel(env, cfg) end)
        f:run(10)
        eq(idle.result, "idle")

        f.hash["paging_actions_" .. UUID] = engine.format_lock({
                run_id = "dead-run", started = f:now() - 300, heartbeat = f:now() - 60, members = 0, targets = 0, state = "running",
        })
        local stale = f:spawn(function(env) return engine.cancel(env, cfg) end)
        f:run(10)
        eq(stale.result, "cancelled")
        eq(f.hash["paging_actions_" .. UUID], nil)
end)

test("a start during the previous run's clean-up waits, then runs normally", function()
        local f = fake()
        local cfg = config()
        local first = f:spawn(function(env) return engine.run(env, cfg) end)
        f:spawn(function(env) return engine.cancel(env, cfg) end, 30)
        -- 0.7s after the cancel the first run is still in its "stopping" window
        local state_then
        f:at(30.7, function()
                state_then = engine.status(f:env(), engine.Store.new(f:env()), UUID)
        end)
        local second = f:spawn(function(env) return engine.run(env, cfg) end, 30.7)
        local members_later
        f:at(50, function() members_later = f:member_count(CONF) end)
        f:spawn(function(env) return engine.cancel(env, cfg) end, 60)
        check(f:run(200), "finished")
        eq(state_then, "stopping")
        eq(first.result, "cancelled"); eq(second.result, "cancelled")
        eq(members_later, 3, "the second run's phones were not swept by the first run's clean-up")
        eq(#f.originated, 6); eq(f.total_plays, 2)
end)

test("cancel stops phones that are still ringing", function()
        local f = fake({ default_phone = { ring_for = 20 } })   -- nobody answers
        local cfg = config()
        local run = f:spawn(function(env) return engine.run(env, cfg) end)
        local ringing
        f:at(1.9, function() ringing = f:count_tagged(UUID) end)
        local cancel = f:spawn(function(env) return engine.cancel(env, cfg) end, 2)
        local after
        f:at(2.2, function() after = f:count_tagged(UUID) end)
        check(f:run(60), "finished")
        eq(ringing, 3, "three phones ringing"); eq(after, 0, "all stopped at once")
        eq(run.result, "cancelled"); eq(cancel.result, "cancelled")
end)

test("a leg created just after the hangup is still swept", function()
        -- the channel for 1003 only appears 0.8s after bgapi returns
        local f = fake({ phones = { ["1003"] = { create_after = 0.8, answer_after = 1 } } })
        local cfg = config()
        local run = f:spawn(function(env) return engine.run(env, cfg) end)
        f:spawn(function(env) return engine.cancel(env, cfg) end, 0.3)
        check(f:run(60), "finished")
        eq(run.result, "cancelled")
        eq(f:count_tagged(UUID), 0, "late leg did not survive")
        eq(f.conferences[CONF], nil)
end)

test("finite loops complete on their own", function()
        local f = fake({ files = { [FILE] = 10 } })
        local cfg = config({ loops = "3" })
        local run = f:spawn(function(env) return engine.run(env, cfg) end)
        check(f:run(200), "finished")
        eq(run.result, "completed")
        eq(f.total_plays, 1, "one play command")
        eq(#f:commands("{loops=3}"), 1)
        local elapsed = f:now() - 1000000
        check(elapsed >= 30 and elapsed < 40, "ran for three plays of a 10s file (took " .. elapsed .. "s)")
        eq(f:count_tagged(UUID), 0); eq(f.hash["paging_actions_" .. UUID], nil)
end)

test("a very short file still completes", function()
        local f = fake({ files = { [FILE] = 0.2 } })
        local run = f:spawn(function(env) return engine.run(env, config({ loops = "1" })) end)
        check(f:run(60), "finished")
        eq(run.result, "completed"); eq(f.total_plays, 1, "not replayed")
end)

test("timeout is a hard stop", function()
        local f = fake()
        local run = f:spawn(function(env) return engine.run(env, config({ timeout = "120" })) end)
        check(f:run(400), "finished")
        eq(run.result, "timeout")
        local elapsed = f:now() - 1000000
        check(elapsed >= 120 and elapsed < 125, "stopped at the timeout (took " .. elapsed .. "s)")
        eq(f:count_tagged(UUID), 0)
end)

test("not persistent: ends when every phone has hung up", function()
        local f = fake({ default_phone = { answer_after = 1, hangup_after = 20 } })
        local run = f:spawn(function(env) return engine.run(env, config()) end)
        check(f:run(200), "finished")
        eq(run.result, "no_destinations"); eq(#f.originated, 3, "no re-calls")
        eq(f.hash["paging_actions_" .. UUID], nil)
end)

test("persistent: phones that hang up or were unreachable are called again", function()
        local attempts = {}
        local f = fake({
                phones = {
                        -- hangs up 10s into every call
                        ["1001"] = { answer_after = 1, hangup_after = 10 },
                        -- not registered for the first minute
                        ["1002"] = function(fk)
                                attempts["1002"] = (attempts["1002"] or 0) + 1
                                if fk:now() - 1000000 < 60 then return { reject = true } end
                                return { answer_after = 1 }
                        end,
                        ["1003"] = { answer_after = 1 },
                },
        })
        local cfg = config({ persistent = "true" })
        local run = f:spawn(function(env) return engine.run(env, cfg) end)
        local members_late
        f:at(115, function() members_late = f:member_count(CONF) end)
        f:spawn(function(env) return engine.cancel(env, cfg) end, 120)
        check(f:run(300), "finished")
        eq(run.result, "cancelled")

        local per_ext = {}
        for _, o in ipairs(f.originated) do per_ext[o.ext] = (per_ext[o.ext] or 0) + 1 end
        eq(per_ext["1003"], 1, "a phone that stays connected is left alone")
        check(per_ext["1001"] >= 4, "1001 re-called after each hangup (" .. tostring(per_ext["1001"]) .. " calls)")
        check(per_ext["1002"] >= 4, "1002 retried until it registered (" .. tostring(per_ext["1002"]) .. " calls)")
        check(members_late >= 2, "1002 joined once it registered")
        eq(f.total_plays, 1, "playback was never interrupted for the phones that stayed")
        eq(f:count_tagged(UUID), 0)
end)

test("persistent: playback restarts if the conference empties and refills", function()
        -- a single phone that hangs up after 10s; the conference is destroyed each time
        local f = fake({ phones = { ["1001"] = { answer_after = 1, hangup_after = 10 } } })
        local cfg = config({ destinations = "1001", persistent = "true" })
        local run = f:spawn(function(env) return engine.run(env, cfg) end)
        f:spawn(function(env) return engine.cancel(env, cfg) end, 100)
        check(f:run(300), "finished")
        eq(run.result, "cancelled")
        check(f.total_plays >= 3, "a new play for each new conference (" .. tostring(f.total_plays) .. ")")
end)

test("all registered: only this domain's phones, deduplicated; late registrations picked up", function()
        local f = fake({
                registrations = {
                        { user = "1001", realm = DOMAIN }, { user = "1001", realm = DOMAIN },
                        { user = "1002", realm = DOMAIN }, { user = "1001", realm = "other.example.com" },
                        { user = "7000", realm = "other.example.com" },
                },
        })
        local cfg = config({ destination_mode = "all", destinations = "", persistent = "true" })
        local run = f:spawn(function(env) return engine.run(env, cfg) end)
        f:at(30, function() f.registrations[#f.registrations + 1] = { user = "1050", realm = DOMAIN } end)
        f:spawn(function(env) return engine.cancel(env, cfg) end, 90)
        check(f:run(300), "finished")
        eq(run.result, "cancelled")
        local exts = {}
        for _, o in ipairs(f.originated) do
                exts[#exts + 1] = o.ext
                check(o.bridge:find("@" .. DOMAIN .. "@", 1, true), "leg stays in its own domain")
        end
        table.sort(exts)
        eq(table.concat(exts, ","), "1001,1002,1050")
end)

test("skip busy leaves phones on a call alone", function()
        local f = fake({ extra_channels = "x,sofia/internal/1002@" .. DOMAIN .. ",CS_EXCHANGE_MEDIA\n" })
        local cfg = config({ skip_busy = "true" })
        local run = f:spawn(function(env) return engine.run(env, cfg) end)
        f:spawn(function(env) return engine.cancel(env, cfg) end, 30)
        check(f:run(100), "finished")
        local exts = {}
        for _, o in ipairs(f.originated) do exts[#exts + 1] = o.ext end
        table.sort(exts)
        eq(table.concat(exts, ","), "1001,1003")
end)

test("the phone that dialled the code joins after it hangs up", function()
        local f = fake()
        local caller = f:add_plain_channel("1002")
        local cfg = config({ initiator = "1002", anchor_uuid = caller })
        local run = f:spawn(function(env) return engine.run(env, cfg) end)
        local early
        f:at(15, function() early = #f.originated end)
        f:at(20, function() f:kill(caller) end)
        f:spawn(function(env) return engine.cancel(env, cfg) end, 60)
        check(f:run(200), "finished")
        eq(early, 2, "caller's own phone not rung while they are on it")
        eq(#f.originated, 3, "and paged once they hung up")
        eq(f.originated[3].ext, "1002")
        eq(run.result, "cancelled")
end)

test("originate is paced", function()
        local f = fake()
        local cfg = config({ destinations = "1000-1099", originate_rate = "20" })
        local run = f:spawn(function(env) return engine.run(env, cfg) end)
        local at_1s, at_6s
        f:at(0.9, function() at_1s = #f.originated end)
        f:at(6, function() at_6s = #f.originated end)
        f:spawn(function(env) return engine.cancel(env, cfg) end, 30)
        check(f:run(100), "finished")
        eq(at_1s, 20, "20 legs in the first second"); eq(at_6s, 100, "all 100 within a few seconds")
        eq(run.result, "cancelled")
end)

test("missing file: nothing is originated", function()
        local f = fake({ files = {} })
        local run = f:spawn(function(env) return engine.run(env, config()) end)
        f:run(10)
        eq(run.result, "error:file"); eq(f.originated, nil); eq(f.hash["paging_actions_" .. UUID], nil)
end)

test("playback that cannot start ends the run instead of leaving phones silent", function()
        local f = fake({ play_fails = true })
        local run = f:spawn(function(env) return engine.run(env, config()) end)
        check(f:run(120), "finished")
        eq(run.result, "error:playback"); eq(f:count_tagged(UUID), 0)
        eq(f.hash["paging_actions_" .. UUID], nil)
end)

test("no destinations", function()
        local f = fake()
        local run = f:spawn(function(env) return engine.run(env, config({ destinations = "" })) end)
        f:run(10)
        eq(run.result, "no_destinations"); eq(f.hash["paging_actions_" .. UUID], nil)
end)

test("live page: lasts exactly as long as the caller", function()
        local f = fake()
        local caller = f:add_plain_channel("1001")
        local cfg = config({ type = "page", initiator = "1001", anchor_uuid = caller, file = "" })
        f:join(caller, CONF)
        local run = f:spawn(function(env) return engine.run(env, cfg) end)
        local mid
        f:at(10, function() mid = f:member_count(CONF) end)
        f:at(25, function() f:kill(caller) end)
        check(f:run(100), "finished")
        eq(run.result, "ended")
        eq(mid, 3, "caller plus the two other phones")
        eq(#f.originated, 2, "the caller's own phone is not paged")
        eq(#f:commands(" play "), 0, "no file is played into a live page")
        local elapsed = f:now() - 1000000
        check(elapsed < 29, "torn down promptly (took " .. elapsed .. "s)")
        eq(f:count_tagged(UUID), 0)
end)

test("live page cannot start without a caller", function()
        local f = fake()
        local run = f:spawn(function(env) return engine.run(env, config({ type = "page", file = "" })) end)
        f:run(10)
        eq(run.result, "error:anchor"); eq(f.originated, nil)
end)

test("a run that lost its lock to another run leaves the new run's calls alone", function()
        local f = fake()
        local cfg = config()
        local run = f:spawn(function(env) return engine.run(env, cfg) end)
        f:at(20, function()
                f.hash["paging_actions_" .. UUID] = engine.format_lock({
                        run_id = "newer-run", started = f:now(), heartbeat = f:now() + 1000, members = 0, targets = 0, state = "running",
                })
        end)
        check(f:run(100), "finished")
        eq(run.result, "preempted")
        eq(f:count_tagged(UUID), 3, "calls now belonging to the newer run were not hung up")
        check(f.hash["paging_actions_" .. UUID] ~= nil, "and its lock was not deleted")
end)

test("lock cleared underneath a run stops it", function()
        local f = fake()
        local cfg = config()
        local run = f:spawn(function(env) return engine.run(env, cfg) end)
        f:at(20, function() f.hash["paging_actions_" .. UUID] = nil end)
        check(f:run(100), "finished")
        eq(run.result, "cancelled"); eq(f:count_tagged(UUID), 0)
end)

test("works without mod_hash (global variable fallback)", function()
        local f = fake({ has_hash = false })
        local cfg = config()
        local run = f:spawn(function(env) return engine.run(env, cfg) end)
        local second = f:spawn(function(env) return engine.run(env, cfg) end, 10)
        f:spawn(function(env) return engine.cancel(env, cfg) end, 30)
        check(f:run(100), "finished")
        eq(run.result, "cancelled"); eq(second.result, "active")
        eq(next(f.globals), nil, "no global variables left behind")
end)

test("old FreeSWITCH without play_status still plays", function()
        local f = fake({ has_play_status = false })
        local cfg = config()
        local run = f:spawn(function(env) return engine.run(env, cfg) end)
        f:spawn(function(env) return engine.cancel(env, cfg) end, 60)
        check(f:run(100), "finished")
        eq(run.result, "cancelled"); eq(f.total_plays, 1)
end)

test("a crash inside the controller still tears everything down", function()
        local f = fake()
        local cfg = config()
        local env_holder
        local run = f:spawn(function(env)
                local real_api = env.api
                env.api = function(cmd)
                        if cmd:find("play_status") and f:now() - 1000000 > 10 then error("boom") end
                        return real_api(cmd)
                end
                return engine.run(env, cfg)
        end)
        check(f:run(100), "finished")
        check(tostring(run.result):find("^error:"), "reported as an error")
        eq(f:count_tagged(UUID), 0, "legs hung up"); eq(f.hash["paging_actions_" .. UUID], nil, "lock released")
end)

------------------------------------------------------------------------
-- the contract with the PHP side: fixtures captured from a real FusionPBX
-- (the dialplan XML the edit page saved, and the payload the Start button sent)
------------------------------------------------------------------------

local function read(path)
        local f = assert(io.open(root .. "/tests/fixtures/" .. path, "r"))
        local text = f:read("*a")
        f:close()
        return text
end

-- what the dialplan does: one channel variable per <action application="set">
local function channel_variables(xml)
        local vars = {}
        for data in xml:gmatch('application="set" data="([^"]*)"') do
                local k, v = data:match("^([^=]+)=(.*)$")
                vars[k] = v
        end
        return vars
end

test("dialplan written by the GUI is understood by the engine", function()
        local xml = read("dialplan_start.xml")
        check(xml:find('expression="^\\*90$"', 1, true), "start code is anchored and escaped")
        check(xml:find('application="lua" data="app/paging_actions/index.lua"', 1, true), "runs the entry point")
        local vars = channel_variables(xml)
        local cfg, err = engine.normalize(function(k) return vars["pa_" .. k] end)
        check(cfg ~= nil, err)
        eq(cfg.mode, "start"); eq(cfg.type, "broadcast"); eq(cfg.name, "Lockdown")
        eq(cfg.loops, 0); eq(cfg.timeout, 3600); eq(cfg.persistent, true); eq(cfg.skip_busy, false)
        eq(cfg.profile, "paging_actions"); eq(cfg.alert_info, "Ring Answer")
        local list = engine.expand_destinations(cfg.destinations)
        eq(table.concat(list, ","), "1000,1001,1002,1003,2000,2001,2002,2003,2004,3000")
        -- every variable the dialplan sets is one the engine knows
        local known = {}
        for _, k in ipairs(engine.KEYS) do known["pa_" .. k] = true end
        for k in pairs(vars) do check(known[k], "unknown dialplan variable " .. k) end

        vars = channel_variables(read("dialplan_cancel.xml"))
        local cancel = engine.normalize(function(k) return vars["pa_" .. k] end)
        check(cancel ~= nil and cancel.mode == "cancel" and cancel.uuid == cfg.uuid, "cancel dialplan targets the same action")
end)

test("a PIN is set last in the dialplan, with the application log off around it", function()
        local xml = read("dialplan_start_pin.xml")
        local lines = {}
        for line in xml:gmatch("[^\n]+") do
                local app, data = line:match('application="([^"]*)" data="([^"]*)"')
                if app then lines[#lines + 1] = app .. " " .. data end
        end
        local n = #lines
        eq(lines[n], "lua app/paging_actions/index.lua", "the script runs last")
        eq(lines[n - 1], "set disable_app_log=false", "application log back on before the script")
        check(lines[n - 2]:find("^set pa_pin="), "the PIN is the last variable set")
        eq(lines[n - 3], "set disable_app_log=true", "application log off just before the PIN")
        local pins = 0
        for _, l in ipairs(lines) do if l:find("pa_pin=", 1, true) then pins = pins + 1 end end
        eq(pins, 1, "the PIN appears once")
        local vars = channel_variables(xml)
        local cfg = engine.normalize(function(k) return vars["pa_" .. k] end)
        check(cfg ~= nil and cfg.pin == "4321,9999", "the engine still reads the PIN")
end)

test("payload sent by the GUI Start button runs end to end", function()
        local payload = read("gui_start_payload.txt"):gsub("%s+$", "")
        check(not payload:find("[%s']"), "payload is a single safe token")
        local raw = engine.decode_payload(payload)
        local cfg, err = engine.normalize(function(k) return raw[k] end)
        check(cfg ~= nil, err)
        eq(cfg.source, "gui"); eq(cfg.anchor_uuid, ""); eq(cfg.pin, "", "the PIN is never sent to the controller")
        local f = Fake.new({ files = { [cfg.file] = 30 } })
        local run = f:spawn(function(env) return engine.run(env, cfg) end)
        local members
        f:at(20, function() members = f:member_count(engine.conference_name(cfg)) end)
        f:spawn(function(env) return engine.cancel(env, cfg) end, 40)
        check(f:run(200), "finished")
        eq(run.result, "cancelled"); eq(members, 10, "all ten phones connected")
end)

------------------------------------------------------------------------
-- a cancel code shared by several actions
------------------------------------------------------------------------

local UUID2 = "0b6f4c1e-52a7-4f0e-9d3b-7a1c2e4f6a80"
local UUID3 = "7c2d9e10-3b4a-4c5d-8e6f-112233445566"

test("normalize: the list of actions behind a shared cancel code", function()
        local function cancel_cfg(raw)
                raw.mode = "cancel"; raw.domain_name = DOMAIN
                return engine.normalize(function(k) return raw[k] end)
        end
        local cfg = cancel_cfg({ uuid = UUID, uuids = UUID .. ", " .. UUID2:upper() .. ",not-a-uuid,," .. UUID2 .. "," .. UUID3 })
        eq(#cfg.uuids, 3, "duplicates and rubbish dropped"); eq(cfg.uuids[1], UUID); eq(cfg.uuids[2], UUID2); eq(cfg.uuids[3], UUID3)

        cfg = cancel_cfg({ uuid = UUID })
        eq(#cfg.uuids, 1, "a cancel code for one action"); eq(cfg.uuids[1], UUID)

        cfg = cancel_cfg({ uuids = UUID2 .. "," .. UUID3 })
        eq(cfg.uuid, UUID2, "the first listed action stands in when no single uuid is given")

        local none, err = cancel_cfg({ uuids = "x,y" })
        eq(none, nil, "nothing valid is refused"); check(err ~= nil)

        local many = {}
        for i = 1, engine.MAX_CANCEL_UUIDS + 20 do many[#many + 1] = string.format("00000000-0000-4000-8000-%012d", i) end
        cfg = cancel_cfg({ uuids = table.concat(many, ",") })
        eq(#cfg.uuids, engine.MAX_CANCEL_UUIDS, "capped")

        -- a start never carries a list: it cannot be made to act on other actions
        local start = config({ uuids = UUID2 .. "," .. UUID3 })
        eq(#start.uuids, 1); eq(start.uuids[1], UUID)
        check(not engine.payload_from(start):find("uuids"), "the list is not passed to the controller")
end)

test("normalize: each action keeps its own PIN on a cancel code", function()
        local function cancel_cfg(raw)
                raw.mode = "cancel"; raw.domain_name = DOMAIN
                return engine.normalize(function(k) return raw[k] end)
        end
        -- one action behind the code: its PIN list
        local cfg = cancel_cfg({ uuid = UUID, pin = "4321, 9999" })
        eq(cfg.pin_for[UUID], "4321,9999")
        cfg = cancel_cfg({ uuid = UUID })
        eq(cfg.pin_for[UUID], "", "no PIN")

        -- shared: only the actions named in pins have one
        cfg = cancel_cfg({ uuid = UUID, uuids = UUID .. "," .. UUID2 .. "," .. UUID3,
                pins = UUID:upper() .. ":1111;" .. UUID3 .. ":2222,3333;not-a-uuid:9;00000000-0000-4000-8000-000000000009:7" })
        eq(cfg.pin_for[UUID], "1111"); eq(cfg.pin_for[UUID2], "", "an action left out of pins has none"); eq(cfg.pin_for[UUID3], "2222,3333")
        eq(cfg.pin_for["00000000-0000-4000-8000-000000000009"], nil, "a PIN for an action that is not behind the code is ignored")
        check(not engine.payload_from(cfg):find("pin"), "no PIN in a payload")

        -- the previous shared format: one list that applies to every action
        cfg = cancel_cfg({ uuid = UUID, uuids = UUID .. "," .. UUID2, pin = "1111,2222" })
        eq(cfg.pin_for[UUID], "1111,2222"); eq(cfg.pin_for[UUID2], "1111,2222")

        -- unlocked_by
        local locked = { { uuid = UUID, pins = "1111" }, { uuid = UUID3, pins = "2222,1111" }, { uuid = UUID2, pins = "5" } }
        eq(table.concat(engine.unlocked_by(locked, "1111"), ","), UUID .. "," .. UUID3)
        eq(#engine.unlocked_by(locked, "11"), 0, "whole PINs only"); eq(#engine.unlocked_by(locked, ""), 0); eq(#engine.unlocked_by(locked, nil), 0)
end)

test("cancel_targets: only what is running, split by whether it needs a PIN", function()
        local f = fake()
        local a = config()
        local b = config({ uuid = UUID2, destinations = "1004,1005" })
        f:spawn(function(env) return engine.run(env, a) end)
        f:spawn(function(env) return engine.run(env, b) end)
        local shared = engine.normalize(function(k)
                return ({ uuid = UUID, uuids = UUID .. "," .. UUID2 .. "," .. UUID3, pins = UUID .. ":1111;" .. UUID3 .. ":2222", mode = "cancel", domain_name = DOMAIN })[k]
        end)
        local open, locked, named
        f:spawn(function(env) open, locked, named = engine.cancel_targets(env, shared) end, 30)
        f:spawn(function(env) return engine.cancel_list(env, DOMAIN, { UUID, UUID2 }) end, 40)
        check(f:run(200), "finished")
        eq(named, 3); eq(#open, 1); eq(open[1], UUID2, "running, no PIN")
        eq(#locked, 1); eq(locked[1].uuid, UUID); eq(locked[1].pins, "1111")
end)

test("shared cancel dialplan written by the GUI is understood by the engine", function()
        local xml = read("dialplan_cancel_shared.xml")
        check(xml:find('expression="^\\*66$"', 1, true), "cancel code is anchored and escaped")
        local vars = channel_variables(xml)
        local known = {}
        for _, k in ipairs(engine.KEYS) do known["pa_" .. k] = true end
        for k in pairs(vars) do check(known[k] or k == "disable_app_log", "unknown dialplan variable " .. k) end
        local cfg, err = engine.normalize(function(k) return vars["pa_" .. k] end)
        check(cfg ~= nil, err)
        eq(cfg.mode, "cancel"); eq(#cfg.uuids, 2, "both actions named"); eq(cfg.uuids[1], cfg.uuid)
        eq(cfg.pin_for[cfg.uuids[1]], "", "the first action has no PIN"); eq(cfg.pin_for[cfg.uuids[2]], "2468", "the second keeps its own")
        check(not xml:find('pa_pin=', 1, true), "no single PIN list on a shared code")
        local lua_at, pin_at = xml:find('application="lua"', 1, true), xml:find('pa_pins=', 1, true)
        check(pin_at and lua_at and pin_at < lua_at and xml:find('disable_app_log=true', 1, true) < pin_at, "PIN set last, application log off around it")
end)

test("shared cancel code: stops every running action it names, and only those", function()
        local f = fake()
        local a = config()
        local b = config({ uuid = UUID2, destinations = "1004,1005" })
        local other = config({ uuid = UUID3, destinations = "1006" }) --not behind this cancel code
        local run_a = f:spawn(function(env) return engine.run(env, a) end)
        local run_b = f:spawn(function(env) return engine.run(env, b) end)
        local run_other = f:spawn(function(env) return engine.run(env, other) end)

        local shared = engine.normalize(function(k)
                return ({ uuid = UUID, uuids = UUID .. "," .. UUID2, mode = "cancel", domain_name = DOMAIN })[k]
        end)
        local result, running, named
        f:spawn(function(env) result, running, named = engine.cancel_all(env, shared) end, 60)
        local other_members
        f:at(90, function() other_members = f:member_count("pa-" .. UUID3 .. "@" .. DOMAIN) end)
        f:spawn(function(env) return engine.cancel(env, other) end, 120)
        check(f:run(300), "finished")

        eq(result, "cancelled"); eq(running, 2); eq(named, 2)
        eq(run_a.result, "cancelled"); eq(run_b.result, "cancelled")
        eq(f:count_tagged(UUID), 0); eq(f:count_tagged(UUID2), 0)
        eq(f.hash["paging_actions_" .. UUID], nil); eq(f.hash["paging_actions_" .. UUID2], nil)
        eq(other_members, 1, "an action with a different cancel code carried on")
        eq(run_other.result, "cancelled")
        check(not f.hupall_everything, "hupall never ran without a tag")
end)

test("shared cancel code: one of two running, then none", function()
        local f = fake()
        local b = config({ uuid = UUID2, destinations = "1004,1005" })
        local run_b = f:spawn(function(env) return engine.run(env, b) end)
        local shared = engine.normalize(function(k)
                return ({ uuid = UUID, uuids = UUID .. "," .. UUID2, mode = "cancel", domain_name = DOMAIN })[k]
        end)
        local first, second = {}, {}
        f:spawn(function(env) first.result, first.running, first.named = engine.cancel_all(env, shared) end, 40)
        f:spawn(function(env) second.result, second.running, second.named = engine.cancel_all(env, shared) end, 100)
        check(f:run(200), "finished")
        eq(first.result, "cancelled"); eq(first.running, 1); eq(first.named, 2)
        eq(run_b.result, "cancelled")
        eq(second.result, "idle", "nothing left to stop"); eq(second.running, 0)
end)

------------------------------------------------------------------------
print(string.format("%d checks passed, %d failed", passed, failed))
os.exit(failed == 0 and 0 or 1)
