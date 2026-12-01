#!/bin/sh
# Lint everything and run the engine tests. No FreeSWITCH or FusionPBX needed.
# Needs: php, luac and lua (5.2 or newer; 5.1 cannot run the test harness).
set -e
cd "$(dirname "$0")/.."

echo "== php -l"
for f in *.php resources/classes/*.php; do php -l "$f" >/dev/null && echo "ok  $f"; done

echo "== luac -p"
for f in resources/scripts/app/paging_actions/index.lua resources/scripts/app/paging_actions/resources/engine.lua tests/lua/*.lua; do
        luac -p "$f" && echo "ok  $f"
done

echo "== engine tests"
lua tests/lua/test_engine.lua

echo "== entry point tests"
lua tests/lua/test_index.lua
