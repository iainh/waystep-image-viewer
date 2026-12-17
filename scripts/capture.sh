#!/bin/sh
# Runs the image viewer in a headless WayStep on a folder of test
# pictures and captures it: best fit, zoomed, the properties, the menu,
# the editing view, the next picture, and the empty window.
#
# Usage: [OUTPUTS=1024x768@2] [FONT="Sans 16"] [ICONS=~/.icons/WayStep] scripts/capture.sh
#
# ICONS copies an icon theme into the fresh HOME and uses it, as a
# user's theme would be.
#
# Needs a built WayStep beside this tree (../waystep/zig-out), a built
# viewer (zig build), and python3 with Pillow for the test pictures.
# Runs WayStep with a fresh HOME. Captures go to .amp/in/artifacts/iv-*.png.
set -eu

ROOT=$(cd "$(dirname "$0")/.." && pwd)
WS=$(cd "$ROOT/../waystep" && pwd)
ART=$ROOT/.amp/in/artifacts
CTL=$WS/zig-out/bin/waystepctl
IV=$ROOT/zig-out/bin/waystep-image-viewer

if [ "${1:-}" != --inner ]; then
	for f in "$WS/zig-out/bin/waystep" "$CTL" "$IV"; do
		[ -x "$f" ] || { echo "missing $f; run zig build" >&2; exit 2; }
	done
	mkdir -p "$ART"
	TMP=$(mktemp -d "$ROOT/.amp/in/capture.XXXXXX")
	trap 'rm -rf "${TMP:?}"' EXIT
	mkdir "$TMP/home" "$TMP/pics"
	python3 -I "$ROOT/scripts/testpics.py" "$TMP/pics"
	mkdir -p "$TMP/home/.config/gtk-3.0"
	printf '[Settings]\n' >"$TMP/home/.config/gtk-3.0/settings.ini"
	if [ -n "${ICONS:-}" ]; then
		mkdir -p "$TMP/home/.icons"
		cp -r "$ICONS" "$TMP/home/.icons/"
		printf 'gtk-icon-theme-name=%s\n' "$(basename "$ICONS")" >>"$TMP/home/.config/gtk-3.0/settings.ini"
	fi
	[ -z "${FONT:-}" ] || printf 'gtk-font-name=%s\n' "$FONT" >>"$TMP/home/.config/gtk-3.0/settings.ini"
	unset XDG_CONFIG_HOME XDG_STATE_HOME XDG_CACHE_HOME XDG_DATA_HOME
	export XDG_CONFIG_DIRS=/nonexistent
	export WAYSTEP_PKGDATADIR="$WS/zig-out/share/waystep" WAYSTEP_PKGCONFDIR="$WS/zig-out/etc/waystep"
	env -u DISPLAY HOME="$TMP/home" IV_TMP="$TMP" timeout 120 "$WS/zig-out/bin/waystep" \
		--headless "${OUTPUTS:-1024x768}" --system-fontconfig --no-xwayland \
		-s "exec sh '$0' --inner" >"$TMP/waystep.log" 2>&1 || true
	if [ ! -f "$TMP/result" ]; then
		tail -n 30 "$TMP/waystep.log" >&2
		echo "waystep stopped before the captures finished" >&2
		exit 2
	fi
	cat "$TMP/result"
	grep -q '^FAIL' "$TMP/result" && exit 1
	exit 0
fi

# ---- inside waystep ----
TMP=${IV_TMP:?}
OUT=$TMP/out
: >"$OUT"
PID=
trap '[ -n "$PID" ] && kill $PID 2>/dev/null; cp "$TMP/iv.log" "$ART/iv.log" 2>/dev/null || true; "$CTL" quit >/dev/null 2>&1 || true; mv "$OUT" "$TMP/result"' EXIT

cap() { sleep "${2:-0.6}"; "$CTL" capture "$ART/iv-$1.png" >/dev/null; }

sleep 0.5
"$IV" "$TMP/pics/a-photo.jpg" >"$TMP/iv.log" 2>&1 &
PID=$!
sleep 2
cap fit
set -- $("$CTL" wm geometry)
WX=$1 WY=$2 WW=$3 WH=$4
"$CTL" motion $((WX + WW / 3)) $((WY + WH / 2)) >/dev/null
"$CTL" key 2 >/dev/null
cap zoom200
"$CTL" key 0 >/dev/null
"$CTL" key F9 >/dev/null
cap properties
"$CTL" key F9 >/dev/null
"$CTL" button 3 click >/dev/null
cap menu 0.4
"$CTL" key Escape >/dev/null
"$CTL" button 3 click >/dev/null
sleep 0.4
"$CTL" key Up >/dev/null
"$CTL" key Return >/dev/null
cap about 0.4
"$CTL" key Escape >/dev/null
"$CTL" key e >/dev/null
cap edit
"$CTL" key Escape >/dev/null
"$CTL" key Right >/dev/null
cap next 1.2
"$CTL" mods ctrl >/dev/null
"$CTL" key r >/dev/null
"$CTL" mods none >/dev/null
cap rotated
"$CTL" key Right >/dev/null
cap transparent 1.2
if kill -0 "$PID" 2>/dev/null; then echo "ok   viewer runs" >>"$OUT"; else echo "FAIL viewer exited early" >>"$OUT"; cat "$TMP/iv.log" >>"$OUT"; fi
kill "$PID" 2>/dev/null || true
wait "$PID" 2>/dev/null || true
PID=

check() { # check NAME EXPECTED ACTUAL
	if [ "$2" = "$3" ]; then echo "ok   $1" >>"$OUT"; else printf 'FAIL %s\n  expected: %s\n  actual:   %s\n' "$1" "$2" "$3" >>"$OUT"; fi
}
size() { python3 -I -c 'import sys; from PIL import Image; print("%dx%d" % Image.open(sys.argv[1]).size)' "$1" 2>/dev/null || echo none; }

# Edit: turn the 640 x 480 bars clockwise and save over them.
sleep 0.3
"$IV" "$TMP/pics/b-bars.png" >>"$TMP/iv.log" 2>&1 &
PID=$!
sleep 1.5
"$CTL" key e >/dev/null
sleep 0.3
"$CTL" mods ctrl >/dev/null
"$CTL" key r >/dev/null
"$CTL" key s >/dev/null
"$CTL" mods none >/dev/null
sleep 1
check "edit, turn and save" 480x640 "$(size "$TMP/pics/b-bars.png")"
# Move to Trash, then the next picture shows.
"$CTL" key Delete >/dev/null
sleep 1
check "moved to the Trash" "480x640 gone" "$(size "$HOME/.local/share/Trash/files/b-bars.png") $([ -e "$TMP/pics/b-bars.png" ] && echo kept || echo gone)"
cap trashed 0.3
kill "$PID" 2>/dev/null || true
wait "$PID" 2>/dev/null || true
PID=
sleep 0.3
"$IV" >"$TMP/iv-empty.log" 2>&1 &
PID=$!
cap empty 1.5
if kill -0 "$PID" 2>/dev/null; then echo "ok   empty window runs" >>"$OUT"; else echo "FAIL empty window exited early" >>"$OUT"; cat "$TMP/iv-empty.log" >>"$OUT"; fi
