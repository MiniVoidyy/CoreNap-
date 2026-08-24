#!/system/bin/sh
BASE=/data/adb/corenap

sh "$BASE/scripts/corenap.sh" watchdog-stop >/dev/null 2>&1
sh "$BASE/scripts/corenap.sh" watcher-stop >/dev/null 2>&1
sh "$BASE/scripts/corenap.sh" wakeall >/dev/null 2>&1

rm -rf "$BASE"
