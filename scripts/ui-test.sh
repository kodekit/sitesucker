#!/bin/bash
# Drives the real app through its menus and checks what it saved. Needs Accessibility and
# Screen Recording permission for the terminal (GitHub's runners have both).
# Screenshots go to dist/screenshots.
set -euo pipefail
cd "$(dirname "$0")/.."
SHOTS="$PWD/dist/screenshots"
WORK="$(mktemp -d)"
mkdir -p "$SHOTS"
fail() {
    echo "FAIL: $1"
    shot failure || true
    ui 'get {name, role description} of windows' || true
    log show --last 2m --style compact --predicate 'process == "SiteSpool" AND messageType IN {"error", "fault", "default"}' 2>/dev/null | cut -c1-260 | tail -80 || true
    sample SiteSpool 1 2>/dev/null | sed -n '/Call graph/,/Total number/p' | head -90 | tail -62 || true
    exit 1
}
shot() { screencapture -x "$SHOTS/$1.png"; }
ui() { osascript -e "tell application \"System Events\" to tell process \"SiteSpool\"" -e "$1" -e "end tell"; }
wait_for() { for _ in $(seq 80); do if eval "$2"; then return; fi; sleep 0.5; done; fail "$1"; }

mkfifo "$WORK/in"
python3 Tests/SiteSpoolCoreTests/fixture_server.py < "$WORK/in" > "$WORK/port" &
SERVER=$!
exec 9> "$WORK/in"
trap 'kill $SERVER 2>/dev/null || true; pkill -x SiteSpool || true; rm -rf "$WORK"' EXIT
wait_for "server" '[ -s "$WORK/port" ]'
PORT="$(cat "$WORK/port")"
OUT="$WORK/out/127.0.0.1_$PORT"

document() { # name, path, extra settings
    cat > "$WORK/$1.sitespool" <<J
{"url": "http://127.0.0.1:$PORT$2", "destination": "$WORK/out", "queue": [], "settings": {$3}}
J
}

echo "1. A blank window opens"
open dist/SiteSpool.app
wait_for "app window" 'ui "count windows" 2>/dev/null | grep -q "^[1-9]"'
sleep 2; shot 1-empty

echo "2. The app opens a document, downloads the site, and localizes it"
document demo / ''
open -a "$PWD/dist/SiteSpool.app" "$WORK/demo.sitespool"
wait_for "document window" 'ui "name of windows" | grep -q demo'
sleep 1
ui 'keystroke return using command down'
wait_for "download" 'grep -q "href=\"about.html\"" "$OUT/index.html" 2>/dev/null'
sleep 2; shot 2-finished
[ -f "$OUT/css/extra.css" ] || fail "style sheet import"

echo "3. Settings"
ui 'keystroke "," using command down'
sleep 2; shot 3-settings-1
ui 'keystroke tab' # focus the list of sections
for n in 2 3 4 5 6 7; do ui 'key code 125'; sleep 0.7; shot 3-settings-$n; done
ui 'key code 53'
sleep 1

echo "4. Pages can be loaded in WebKit and combined into a PDF"
document web /js '"renderPages": true, "renderDelay": 0.2, "createPDF": true, "limitLevels": true, "maxLevels": 2'
open -a "$PWD/dist/SiteSpool.app" "$WORK/web.sitespool"
wait_for "second document" 'ui "name of front window" | grep -q web'
sleep 1
ui 'keystroke return using command down'
wait_for "content made by JavaScript" 'grep -q "made by script" "$OUT/js.html" 2>/dev/null'
wait_for "PDF" '[ -s "$OUT/127.0.0.1.pdf" ]'
[ -f "$OUT/from-script.html" ] || fail "link made by JavaScript"
sleep 1; shot 4-webkit-pdf

echo "5. HTTP login"
document login /auth ''
open -a "$PWD/dist/SiteSpool.app" "$WORK/login.sitespool"
wait_for "third document" 'ui "name of front window" | grep -q login'
sleep 1
ui 'keystroke return using command down'
wait_for "login sheet" 'ui "exists sheet 1 of front window" 2>/dev/null | grep -q true'
sleep 1; shot 5-login
ui 'keystroke "me"'; ui 'keystroke tab'; ui 'keystroke "pw"'; sleep 1; ui 'keystroke return'
wait_for "login" 'grep -q welcome "$OUT/auth.html" 2>/dev/null'
sleep 1; shot 5-logged-in

echo "6. Links from other apps fill in the address without starting"
open "sitespool://example.com/"
sleep 3; shot 6-link
[ ! -d "$HOME/Sites/example.com" ] || fail "a link started a download"

echo "7. A real HTTPS site downloads to the default folder"
ui 'keystroke return using command down'
wait_for "example.com" 'grep -q "Example Domain" "$HOME/Sites/example.com/index.html" 2>/dev/null'
sleep 2; shot 7-https

pgrep -x SiteSpool > /dev/null || fail "the app is no longer running"
ui 'keystroke "q" using command down'
sleep 2
echo "PASS"
