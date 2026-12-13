# Paging Actions for FusionPBX

Paging Actions adds dial codes that page a set of phones. An action is either a **live page** (a Tannoy: the caller speaks through every selected phone) or a **recorded announcement** (a Lockdown: a recording is played through every selected phone, on a loop if you want, and carries on after the caller hangs up until someone dials the cancel code).

Each action is created in the FusionPBX GUI: pick a start code, tick the extensions, choose a recording from the Recordings app, save. The app writes the dialplans for you and a small Lua engine does the work on FreeSWITCH.

It was written to replace hand-maintained per-tenant dialplans and scripts for an emergency lockdown message and paging groups, so the design goal throughout is that it works every time and can always be stopped.

## Status

Version 1.0.0.

- **GUI:** exercised in a browser on FusionPBX 5.6.8 and master with PostgreSQL (install, create, edit, validation, copy, toggle, delete, start, stop, tenant permissions, dialplan regeneration on upgrade).
- **Lua:** 318 automated checks against a simulated FreeSWITCH (see Tests below).
- **Live:** run on FreeSWITCH 1.11.4 with Yealink phones. Confirmed there: start code, auto-answer, playback, the caller hanging up without stopping the announcement, the caller's own phone being paged afterwards, the cancel code, cancelling a phone that was still ringing, the cancel code with nothing running, a second caller joining a running announcement, a live page ending when the caller hangs up, Call back, a fixed number of loops, the PIN on both codes, and the status shown in the list.
- **Not yet confirmed on a live switch:** dialling the start code twice, Call back, a fixed number of loops, Start/Stop from the GUI, live pages, and behaviour under load. Work through the checklist below on a test PBX before relying on those.

## Requirements

- FusionPBX 5.6 or newer (tested on 5.6.8 and master; older releases are untested).
- FreeSWITCH 1.10 or newer with mod_conference and mod_lua.
- mod_hash, which FusionPBX loads by default. Without it the engine falls back to global variables and the "one run at a time" lock is no longer atomic.
- Phones set to auto-answer a page. The app sends `Call-Info: <sip:domain>;answer-after=0` and `Alert-Info: Ring Answer`, the same headers FusionPBX's own paging uses. Softphones usually need auto-answer switched on in the client. Whether a phone already on a call lets a page through is decided by the phone (on Yealink, the intercom barge setting).

## Installing

Clone into the FusionPBX `app` directory. The folder **must** be called `paging_actions`.

```sh
cd /var/www/fusionpbx/app
git clone https://github.com/Henry-Do-Su/fusionpbx-app-paging-actions.git paging_actions
chown -R www-data:www-data paging_actions
```

If you install from a zip instead, make sure you do not end up with `app/paging_actions/paging_actions/`. FusionPBX only looks one level down, and a nested copy is silently ignored.

Run the upgrade steps, either in the GUI (Advanced > Upgrade, ticking Schema, App Defaults and Permission Defaults) or from the shell:

```sh
cd /var/www/fusionpbx
php core/upgrade/upgrade.php --schema
php core/upgrade/upgrade.php --defaults
php core/upgrade/upgrade.php --permissions
```

Schema creates the `v_paging_actions` table. App Defaults copies the Lua scripts into the switch scripts directory, adds a `paging_actions` conference profile and adds the default settings. Permission Defaults gives the `superadmin` and `admin` groups access.

Add the menu entry with `php core/upgrade/upgrade.php --menu`. If you have customised your menu and do not want it restored, add an item by hand in Advanced > Menu Manager pointing at `/app/paging_actions/paging_actions.php`. Log out and back in to pick up the new permissions.

### Check the install

```sh
ls /var/www/fusionpbx/app/paging_actions/app_config.php
ls /usr/share/freeswitch/scripts/app/paging_actions/        # expect: index.lua  resources
fs_cli -x "module_exists mod_hash"                          # expect: true
```

If the scripts are missing (the web user could not write to the scripts directory), copy them yourself:

```sh
cp -r /var/www/fusionpbx/app/paging_actions/resources/scripts/app/paging_actions /usr/share/freeswitch/scripts/app/
chown -R www-data:www-data /usr/share/freeswitch/scripts/app/paging_actions
```

A harmless smoke test that the Lua loads on your switch. It asks the engine to cancel an action that does not exist:

```sh
fs_cli -x "luarun app/paging_actions/index.lua cancel uuid=00000000-0000-4000-8000-000000000001&domain_name=test.invalid"
sleep 1
grep "paging_actions" /var/log/freeswitch/freeswitch.log | tail -3     # expect: cancel result: idle
```

### Updating

```sh
cd /var/www/fusionpbx/app/paging_actions && git pull
cd /var/www/fusionpbx && php core/upgrade/upgrade.php --defaults
```

App Defaults re-copies the scripts and regenerates every action's dialplan, so nothing has to be re-saved by hand.

## Using it

Open Applications > Paging Actions and add an action.

| Field | What it does |
| --- | --- |
| Type | Live page: the caller speaks, and it ends when they hang up. Recorded announcement: a recording plays and carries on without the caller. |
| Start code / Cancel code | Digits, `*` and `#`. The cancel code applies to recorded announcements only. Several recorded announcements in a domain may use the same cancel code (see below). |
| Phones | A ticked list of extensions, plus a box for ranges such as `2000-2049`. Or "Every registered extension", resolved at the moment the code is dialled. |
| Recording | From the tenant's Recordings. Superadmins can give a file path instead, so one file can serve many tenants. Paths cannot contain spaces. |
| Loops | Times the recording plays. 0 means until cancelled. |
| Time limit | Hard stop in seconds. Defaults to an hour; 0 for no limit. |
| Call back | Keep re-calling phones that hang up, were busy or were unreachable, every 15 seconds. |
| Skip busy phones | Leave phones that are on a call alone. |
| PIN | If set, asked for on both the start and the cancel code. A wrong entry is announced and the caller is asked again, three attempts in all, then the call is ended. On the cancel code the PIN is only asked for while the action is running. On a shared cancel code each action keeps its own PIN (see below). |

What the person dialling hears: two short beeps mean the action was accepted, then the announcement itself (they are listening in, muted, and can hang up without affecting it). Three short beeps after the cancel code mean it was stopped. A slow two-tone signal means it could not start, there was nothing to cancel, or (for a live page) someone else is already paging. A wrong PIN is answered with the voicemail "login incorrect" prompt and another try.

Keypad controls are switched off for everyone in the page, so a paged phone cannot unmute itself or change anything by pressing keys.

The list page shows what each action is doing right now, for example "Active 14 / 20 phones 10:02:31". Users with the `paging_action_control` permission get a Start or Stop button on each row (Start for an idle recorded announcement, Stop for anything that is running), and the same two buttons at the top of the page for several ticked rows at once. A live page can only be started from a phone.

### Sharing a cancel code

Several recorded announcements in one domain can have the same cancel code, for example a full lockdown on `*90`, a partial lockdown on `*92` and an all-clear message on `*93`, all stopped by `*66`. Dialling the code stops whichever of them are running: three beeps if at least one was, the error signal if none were. The Stop button in the list still stops one action at a time.

- There is one dialplan per cancel code, named `Paging actions cancel` when it is shared. It is rewritten whenever an action behind it is saved, enabled, disabled or deleted, and removed with the last one.
- A start code can never be shared, and a cancel code can never be the start code of another action. These checks apply between enabled actions and run whenever an action is enabled, from the edit page or the Toggle button. A copy keeps the codes of the original and is created disabled: give it its own start code before enabling it.
- Each action keeps its own PIN on a shared cancel code. A running action without a PIN is stopped as soon as the code is dialled, with no prompt. A PIN is asked for only when something that is running has one, and it stops only the actions it belongs to. If two running actions have different PINs, dial the code once for each. Three beeps mean at least one action was stopped.

**Do not copy the generated dialplans into another domain by hand.** Each dialplan carries its action's ID, so two domains would share one lock and one hang-up tag, and a cancel in one would drop the other's phones. Create the action in each domain through the GUI.

If a tenant already has dialplans on the same codes, disable them first. Saving an action warns you if it finds another enabled dialplan on the same number.

## How it works

Every paged phone is called with `bgapi originate` and lands, muted, in one conference per action. The conference keeps the audio identical and in step on every phone, and makes live paging possible.

- **Looping is done by mod_conference**: one `conference <name> play {loops=inf}/path/file.wav`. No scheduler, no duration arithmetic.
- **The work happens in a detached controller** started with `luarun`. The dial code and the GUI Start button launch the same command, and nothing depends on the caller's call.
- **One run per action**, enforced by a lock in mod_hash with a heartbeat. A lock not refreshed for 20 seconds belongs to a dead run, and the next start takes over.
- **Every leg is tagged** with the action's ID. Stopping hangs up the conference and every tagged channel, which also catches phones that are still ringing, then repeats 1.5 seconds later.
- **Each leg has a call ID the controller chose**, so it can tell which phones have dropped and re-call them when Call back is on.
- **Playback state is read from the switch** (`conference <name> play_status`) twice a second, not tracked by guesswork.
- **Originates are paced** (20 a second by default) to stay under the sessions-per-second limit.
- **Configuration is baked into the dialplan** as `pa_*` channel variables when an action is saved.

An action can only reach its own domain: the dialplan is in that tenant's context, phones are called as `ext@domain`, the registered-extension list is filtered by domain, and only the action's own conference and tagged channels are hung up.

## Repository layout

| File | Why it exists |
| --- | --- |
| `app_config.php` | Tells FusionPBX about the app: name, the `v_paging_actions` table, permissions and default settings. Read by Schema and Permission Defaults. |
| `app_defaults.php` | The install and upgrade hook, run by App Defaults. Copies the Lua scripts to FreeSWITCH, creates the conference profile if missing, and regenerates every action's dialplans. The name must be exactly this. |
| `app_menu.php` | The menu entry. |
| `app_languages.php` | Every label and message (English only). |
| `paging_actions.php` | The list page: status, start, stop, copy, toggle, delete. |
| `paging_action_edit.php` | The add and edit form, with validation. |
| `resources/classes/paging_actions.php` | The only place a database row becomes dialplan XML or a start/cancel command. Both pages and `app_defaults.php` go through it, so they cannot disagree. |
| `resources/scripts/app/paging_actions/index.lua` | The entry point FreeSWITCH runs: handles a caller dialling a code (PIN, tones, joining the conference) and the `run` / `cancel` commands. |
| `resources/scripts/app/paging_actions/resources/engine.lua` | All the logic: lock, originate, playback, re-calling, teardown. It never touches FreeSWITCH directly; everything goes through an `env` table, which is what makes it testable. |
| `tests/` | See below. Never loaded by FusionPBX or FreeSWITCH. |

## Tests

The tests exist so the engine can be changed without a PBX and real phones. They cover the cases that are hard to reproduce by hand: two people dialling at the same instant, a controller that crashed mid-run, a phone answering just after a cancel. They are not needed to run the app.

| File | What it is for |
| --- | --- |
| `tests/run.sh` | One command to run before committing: lints every PHP and Lua file, then runs both test suites. |
| `tests/lua/fake_switch.lua` | A small in-memory stand-in for FreeSWITCH. It implements only the API commands the engine sends (hash, originate, conference play / play_status / hup, hupall, uuid_exists, show registrations / channels) on a virtual clock, with several engine calls running side by side. An hour-long announcement with a cancel arriving from a second "thread" runs in milliseconds. |
| `tests/lua/test_engine.lua` | 300 checks on `engine.lua`: input cleaning, the hang-up command refusing anything but a valid ID, lock contention, stale-lock takeover, cancel while ringing, late legs, loops, time limit, Call back, domain filtering, crash recovery, a cancel code shared by several actions. |
| `tests/lua/test_index.lua` | 157 checks that run the real `index.lua` with a mocked caller: PIN handling, shared cancel codes, tones, joining the conference, the hang-up hook, and the GUI's `run` / `cancel` commands. |
| `tests/fixtures/dialplan_start.xml`, `dialplan_cancel.xml`, `dialplan_cancel_shared.xml` | Dialplan XML captured from a real FusionPBX after saving an action. A test feeds them to the engine. |
| `tests/fixtures/dialplan_start_pin.xml` | The same, for an action with a PIN. A test checks the PIN is set last, with the application log off around it. |
| `tests/fixtures/gui_start_payload.txt` | The command payload the GUI Start button sent on a real FusionPBX. A test decodes it and runs it. |

The fixtures are the contract between the PHP and the Lua. If someone renames a variable on one side and not the other, the fixture tests fail. If you change `variables()` in the PHP class or `KEYS` in `engine.lua` on purpose, save an action on a test PBX and replace the fixtures with the new output.

To run them you need `php`, `luac` and `lua` 5.2 or newer:

```sh
sh tests/run.sh
```

Or the Lua suites alone:

```sh
lua5.3 tests/lua/test_engine.lua      # 230 checks passed, 0 failed
lua5.3 tests/lua/test_index.lua       # 88 checks passed, 0 failed
```

## Default settings

Under Advanced > Default Settings, category `paging_actions`. They are copied into the dialplans when an action is saved, so after changing one, run App Defaults or re-save the actions.

| Setting | Default | Meaning |
| --- | --- | --- |
| `auto_answer` | `call_info` | `call_info`, `sip_auto_answer`, or `none`. |
| `alert_info` | `Ring Answer` | Value of the `Alert-Info` header. Empty sends none. |
| `start_delay` | `2` | Seconds between the first phone answering and the recording starting. |
| `retry_interval` | `15` | Seconds before a phone is called again when Call back is on. |
| `originate_timeout` | `20` | Seconds a phone is given to answer. |
| `originate_rate` | `20` | Phones called per second. Keep it under the switch's sessions-per-second limit. |
| `dialplan_order` | `200` | Order of the generated dialplans. |
| `conference_profile` | `paging_actions` | Profile for recorded announcements. Live pages use the stock `page` profile. |

## Permissions

| Permission | Default groups | Allows |
| --- | --- | --- |
| `paging_action_view`, `_add`, `_edit`, `_delete` | superadmin, admin | List and edit, within the user's domain. |
| `paging_action_control` | superadmin, admin | Start and Stop from the list page. |
| `paging_action_caller_id` | superadmin, admin | Setting the caller ID shown on paged phones. |
| `paging_action_file` | superadmin | Playing an arbitrary file path. |
| `paging_action_all` | superadmin | Seeing and controlling actions in every domain. |

## Looking at a running action

The engine logs under `[paging_actions]` with the action's ID on every line. The ID is in the address bar of the edit page. When a cancel code is dialled, one line names the code, the extension that dialled it and the IDs of the actions it stopped, for example `cancel code *66 dialled by 1003: stopped 1 of 2 actions: <action id>`. If a PIN was needed and not given, the same line lists what is still running.

```sh
# the lock: run id | started | heartbeat | phones in conference | phones targeted | state
fs_cli -x "hash select/paging_actions/<action id>"

# who is in the conference, and whether the recording is playing
fs_cli -x "conference pa-<action id>@<domain> list"
fs_cli -x "conference pa-<action id>@<domain> play_status"

# stop it, exactly as the cancel code and the Stop button do
fs_cli -x "luarun app/paging_actions/index.lua cancel uuid=<action id>&domain_name=<domain>"
```

## Known limits

- With Caller ID Number left empty, the word `page` is sent as the number, so a missed page cannot be called back. If you set a number, pick one your dialplan cannot route.
- A PIN is kept out of call detail records: the dialplan switches the application log off while it sets the PIN, and the script deletes the variable as soon as it has read it. The PIN is still readable in the dialplan itself (Dialplan Manager) and in FreeSWITCH debug logging.
- Each paged phone gets its own call detail record. A phone that is not registered is never called, so it has no record.
- The lock lives in the memory of one FreeSWITCH. Two switches serving the same domain would not coordinate.
- An announcement does not survive a FreeSWITCH restart.
- Recordings stored only in the database (base64 storage) are not supported; the file must exist on disk.
- The status column is read when the list page loads and does not refresh on its own.
- There is no audit table; who started and cancelled what is in the FreeSWITCH log only.
- "Every registered extension" has no exclusion list.
- Every paged leg produces a CDR, and with Call back on, so does every re-call.
- Text is English only.

## Licence

Mozilla Public License 1.1, the same licence as FusionPBX. See `LICENSE`.
