#!/system/bin/sh
SKIPUNZIP=0

GREEN='\033[1;32m'
CYAN='\033[1;36m'
RST='\033[0m'

ui_print " "
ui_print "${GREEN}================================${RST}"
ui_print "${GREEN}    CORENAP  -  sleepy cores    ${RST}"
ui_print "${GREEN}   park cores when screen off   ${RST}"
ui_print "${GREEN}================================${RST}"
ui_print " "

BASE=/data/adb/corenap
mkdir -p $BASE/scripts $BASE/webroot

cp -f "$MODDIR/scripts/corenap.sh" $BASE/scripts/corenap.sh
chmod 755 $BASE/scripts/corenap.sh
chmod 755 "$MODDIR/service.sh" "$MODDIR/action.sh" 2>/dev/null
cp -f "$MODDIR"/webroot/* $BASE/webroot/ 2>/dev/null

MAXCORES=$(ls -d /sys/devices/system/cpu/cpu[0-9]* 2>/dev/null | wc -l)

if [ ! -f $BASE/config.conf ]; then
cat > $BASE/config.conf <<'EOF'
ENABLED=true
PARK_COUNT=4
WAKE_ALL_ON_UNLOCK=true
SCAN_INTERVAL=2
CAP_FREQ=0
SKIP_CHARGING=false
EOF
fi

chmod 644 $BASE/config.conf

ui_print "- Found $MAXCORES cores (cpu0 is never parked)"
ui_print "- Default: park 4 cores while screen is off,"
ui_print "  wake EVERY core back on unlock"
ui_print "- Awake-core frequency: MAX (set a cap via WebUI,"
ui_print "  menu option 4, or CAP_FREQ in kHz)"
ui_print "- Change all of it from the WebUI or:"
ui_print "${CYAN}  su -c sh /data/adb/corenap/scripts/corenap.sh menu${RST}"
ui_print " "
ui_print "${GREEN}- Config lives at:${RST}"
ui_print "${GREEN}  $BASE/config.conf${RST}"
ui_print "- Live core map: open the module WebUI"
ui_print " "
ui_print "${GREEN}- Done! Reboot to activate.${RST}"
