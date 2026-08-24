#!/system/bin/sh
MODDIR=${0%/*}

echo "CoreNap - toggling..."
if [ -f /data/adb/corenap/scripts/corenap.sh ]; then
  sh /data/adb/corenap/scripts/corenap.sh toggle
  sh /data/adb/corenap/scripts/corenap.sh status
else
  sh "$MODDIR/scripts/corenap.sh" toggle
fi
