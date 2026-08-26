#!/system/bin/sh
# CoreNap - park cores while the screen is off
BASE=/data/adb/corenap
CONF="$BASE/config.conf"
LOG="$BASE/log.txt"
PARKED="$BASE/parked.list"
PIDFILE="$BASE/watcher.pid"
WDPID="$BASE/watchdog.pid"
CPU=/sys/devices/system/cpu

C_G='\033[1;32m'; C_R='\033[1;31m'; C_Y='\033[1;33m'; C_C='\033[1;36m'; C_B='\033[1;34m'; C_0='\033[0m'

log(){
  echo "$(date '+%m-%d %H:%M:%S') $*" >> "$LOG" 2>/dev/null
  # rotate: keep the log under ~64KB
  sz=$(wc -c < "$LOG" 2>/dev/null)
  case "$sz" in ''|*[!0-9]*) return;; esac
  if [ "$sz" -gt 65536 ]; then
    tail -n 200 "$LOG" > "$LOG.t" 2>/dev/null && mv -f "$LOG.t" "$LOG"
  fi
}

write_default_conf(){
  mkdir -p "$BASE"
  cat > "$CONF" <<'EOF'
ENABLED=true
PARK_COUNT=4
WAKE_ALL_ON_UNLOCK=true
SCAN_INTERVAL=2
CAP_FREQ=0
SKIP_CHARGING=false
EOF
}

load_conf(){
  [ -f "$CONF" ] || write_default_conf
  ENABLED=true; PARK_COUNT=4; WAKE_ALL_ON_UNLOCK=true; SCAN_INTERVAL=2; CAP_FREQ=0; SKIP_CHARGING=false
  . "$CONF"
}

cpu_count(){
  n=0
  for d in "$CPU"/cpu[0-9]*; do
    [ -d "$d" ] && n=$((n+1))
  done
  echo "$n"
}

core_online(){
  f="$CPU/cpu$1/online"
  if [ -f "$f" ]; then
    v=$(cat "$f" 2>/dev/null); echo "${v:-1}"
  else
    echo 1
  fi
}

set_core(){
  f="$CPU/cpu$1/online"
  [ -f "$f" ] || return 1
  chmod 664 "$f" 2>/dev/null
  echo "$2" > "$f" 2>/dev/null
  cur=$(cat "$f" 2>/dev/null)
  [ "$cur" = "$2" ]
}

screen_state(){
  TMO=""
  command -v timeout >/dev/null 2>&1 && TMO="timeout 5"
  s=$($TMO dumpsys deviceidle get screen 2>/dev/null | tr -d '[:space:]')
  case "$s" in
    ON)  echo on;  return;;
    OFF) echo off; return;;
  esac
  p=$($TMO dumpsys power 2>/dev/null)
  if [ -z "$p" ]; then
    # dumpsys unusable: never park on a guess
    echo on
  elif echo "$p" | grep -q 'mWakefulness=Awake'; then
    echo on
  else
    echo off
  fi
}

is_charging(){
  TMO=""
  command -v timeout >/dev/null 2>&1 && TMO="timeout 5"
  b=$($TMO dumpsys battery 2>/dev/null)
  [ -z "$b" ] && return 1
  s=$(echo "$b" | grep -m1 'status:' | tr -dc '0-9')
  case "$s" in
    2|5) return 0 ;;
  esac
  echo "$b" | grep -qE '(AC|USB|Wireless) powered: true' && return 0
  return 1
}

bump_cycle(){
  c=$(cat "$BASE/cycles" 2>/dev/null)
  case "$c" in ''|*[!0-9]*) c=0;; esac
  echo $((c+1)) > "$BASE/cycles" 2>/dev/null
}

# serialize park/wake mutations (watcher tick vs WebUI manual action)
lock_get(){
  n=0
  while [ "$n" -lt 25 ]; do
    if mkdir "$BASE/.lock" 2>/dev/null; then return 0; fi
    sleep 0.3
    n=$((n+1))
  done
  rm -rf "$BASE/.lock"
  mkdir "$BASE/.lock" 2>/dev/null
}
lock_put(){ rmdir "$BASE/.lock" 2>/dev/null; }
run_locked(){
  lock_get || return 1
  "$@"
  rc=$?
  lock_put
  return $rc
}

clamp_count(){
  max=$(cpu_count)
  n="$1"
  case "$n" in ''|*[!0-9]*) n=1;; esac
  if [ "$n" -gt $((max-1)) ]; then n=$((max-1)); fi
  if [ "$n" -lt 1 ]; then n=1; fi
  echo "$n"
}

clamp_cap(){
  case "$CAP_FREQ" in ''|*[!0-9]*) CAP_FREQ=0;; esac
}

core_hw_max(){
  v=$(cat "$CPU/cpu$1/cpufreq/cpuinfo_max_freq" 2>/dev/null)
  echo "${v:-0}"
}

avail_freqs(){
  out=""
  for d in "$CPU"/cpu[0-9]*; do
    f="$d/cpufreq/scaling_available_frequencies"
    [ -f "$f" ] && out="$out $(cat "$f" 2>/dev/null)"
  done
  if [ -z "$(echo $out | tr -d ' ')" ]; then
    hw=$(core_hw_max 0)
    [ "$hw" != "0" ] && out="$hw"
  fi
  echo $out | tr ' ' '\n' | grep -E '^[0-9]+$' | sort -rn | uniq | paste -sd,
}

apply_cap(){
  clamp_cap
  [ "$CAP_FREQ" -gt 0 ] || return 0
  max=$(cpu_count)
  did=0
  i=0
  while [ "$i" -lt "$max" ]; do
    if [ "$(core_online "$i")" = "1" ]; then
      f="$CPU/cpu$i/cpufreq/scaling_max_freq"
      hw=$(core_hw_max "$i")
      if [ "$hw" != "0" ] && [ -f "$f" ]; then
        tgt="$hw"
        if [ "$CAP_FREQ" -lt "$tgt" ]; then tgt="$CAP_FREQ"; fi
        cur=$(cat "$f" 2>/dev/null)
        if [ "$cur" != "$tgt" ]; then
          chmod 664 "$f" 2>/dev/null
          echo "$tgt" > "$f" 2>/dev/null && { log "capped cpu$i at ${tgt}kHz"; did=1; }
        fi
      fi
    fi
    i=$((i+1))
  done
  [ "$did" = "1" ] && log "awake-core freq cap -> ${CAP_FREQ}kHz"
}

remove_cap(){
  max=$(cpu_count)
  i=0
  while [ "$i" -lt "$max" ]; do
    f="$CPU/cpu$i/cpufreq/scaling_max_freq"
    hw=$(core_hw_max "$i")
    case "$hw" in ''|*[!0-9]*) hw=0;; esac
    if [ "$hw" != "0" ] && [ -f "$f" ]; then
      cur=$(cat "$f" 2>/dev/null | tr -d '[:space:]')
      case "$cur" in ''|*[!0-9]*) cur=hw;; esac
      if [ "$cur" -lt "$hw" ] 2>/dev/null; then
        chmod 664 "$f" 2>/dev/null
        echo "$hw" > "$f" 2>/dev/null && log "cpu$i cap removed -> ${hw}kHz"
      fi
    fi
    i=$((i+1))
  done
}

do_park(){
  load_conf
  if [ "$ENABLED" != "true" ]; then log "park skipped (module off)"; return 0; fi
  n=$(clamp_count "$PARK_COUNT")
  : > "$PARKED.new"
  cnt=0
  i=$(( $(cpu_count) - 1 ))
  while [ "$i" -ge 1 ]; do
    if [ "$cnt" -lt "$n" ]; then
      if [ "$(core_online "$i")" = "1" ]; then
        if set_core "$i" 0; then
          echo "$i" >> "$PARKED.new"; cnt=$((cnt+1)); log "parked cpu$i"
        else
          log "FAILED to park cpu$i (kernel refused)"
        fi
      elif grep -qx "$i" "$PARKED" 2>/dev/null; then
        echo "$i" >> "$PARKED.new"; cnt=$((cnt+1))
      fi
    else
      break
    fi
    i=$((i-1))
  done
  if cmp -s "$PARKED.new" "$PARKED"; then
    changed=0
  else
    changed=1
  fi
  mv -f "$PARKED.new" "$PARKED"
  apply_cap
  [ "$changed" = "1" ] && log "park target $n, now parked: $cnt"
}

do_wake_all(){
  max=$(cpu_count)
  i=1
  while [ "$i" -lt "$max" ]; do
    [ "$(core_online "$i")" = "0" ] && { set_core "$i" 1 && log "woke cpu$i"; }
    i=$((i+1))
  done
  : > "$PARKED"
  remove_cap
  log "wake-all done"
}

do_wake_parked(){
  [ -s "$PARKED" ] || return 0
  for i in $(cat "$PARKED"); do
    set_core "$i" 1 && log "woke cpu$i"
  done
  : > "$PARKED"
  log "parked cores woken"
}

on_unlock_action(){
  load_conf
  if [ "$WAKE_ALL_ON_UNLOCK" = "true" ]; then
    do_wake_all
  else
    do_wake_parked
  fi
  remove_cap
}

watcher_running(){
  [ -f "$PIDFILE" ] || return 1
  p=$(cat "$PIDFILE" 2>/dev/null)
  [ -n "$p" ] && kill -0 "$p" 2>/dev/null
}

is_ours(){
  # verify a pid actually belongs to corenap before killing it
  [ -n "$1" ] || return 1
  if [ -r "/proc/$1/cmdline" ]; then
    grep -q 'corenap' "/proc/$1/cmdline" 2>/dev/null
  else
    return 1
  fi
}

stop_watcher(){
  if watcher_running; then
    p=$(cat "$PIDFILE")
    if is_ours "$p"; then
      kill "$p" 2>/dev/null
      n=0
      while [ "$n" -lt 10 ] && kill -0 "$p" 2>/dev/null; do
        sleep 0.2; n=$((n+1))
      done
      kill -0 "$p" 2>/dev/null && kill -9 "$p" 2>/dev/null
      log "watcher stopped"
    else
      log "stale pidfile ($p not ours) - ignored"
    fi
  fi
  rm -f "$PIDFILE"
}

start_watcher(){
  stop_watcher
  SELF=$(readlink -f "$0" 2>/dev/null || echo "$0")
  nohup sh "$SELF" watch >/dev/null 2>&1 &
  sleep 1
  if watcher_running; then log "watcher started (pid $(cat "$PIDFILE"))"; return 0; fi
  # pidfile is written by the child; give it a moment
  sleep 2
  watcher_running && return 0
  log "watcher failed to start"
  return 1
}

do_watch(){
  echo $$ > "$PIDFILE"
  trap 'rm -f "$PIDFILE"; exit 0' INT TERM
  last=""
  seen_on=""
  wstart=$(date +%s)
  log "watcher loop running (pid $$)"
  while true; do
    load_conf
    case "$SCAN_INTERVAL" in ''|*[!0-9]*) SCAN_INTERVAL=2;; esac
    [ "$SCAN_INTERVAL" -ge 1 ] || SCAN_INTERVAL=1
    st=$(screen_state)
    [ "$st" = "on" ] && seen_on=1
    # boot grace: wait for first unlock (or 60s) so boot-time work is never slowed
    if [ -z "$seen_on" ]; then
      now=$(date +%s)
      if [ $((now - wstart)) -lt 60 ]; then
        sleep "$SCAN_INTERVAL"
        continue
      fi
    fi
    if [ "$st" = "on" ] && [ "$ENABLED" != "true" ] && [ ! -s "$PARKED" ]; then
      # module off and nothing of ours parked: leave cores alone
      last="$st"
      sleep "$SCAN_INTERVAL"
      continue
    fi
    chg=""
    if [ "$SKIP_CHARGING" = "true" ]; then
      is_charging && chg=1
    fi
    if [ "$st" != "$last" ]; then
      log "screen -> $st"
      if [ "$st" = "off" ] && [ "$ENABLED" = "true" ]; then
        if [ -n "$chg" ]; then
          log "skip park (charging)"
        else
          run_locked do_park
          bump_cycle
        fi
      elif [ "$st" = "on" ]; then
        run_locked on_unlock_action
      fi
      last="$st"
    elif [ "$st" = "off" ]; then
      if [ "$ENABLED" != "true" ]; then
        [ -s "$PARKED" ] && run_locked do_wake_all
      elif [ -n "$chg" ]; then
        # plugged in mid-nap: release cores while charging
        [ -s "$PARKED" ] && { run_locked do_wake_all; log "charging - cores released"; }
      else
        run_locked do_park
      fi
    fi
    sleep "$SCAN_INTERVAL"
  done
}

# watchdog: revives the watcher if it ever dies while armed
wd_running(){
  [ -f "$WDPID" ] || return 1
  p=$(cat "$WDPID" 2>/dev/null)
  [ -n "$p" ] && kill -0 "$p" 2>/dev/null
}
start_watchdog(){
  stop_watchdog
  SELF=$(readlink -f "$0" 2>/dev/null || echo "$0")
  nohup sh "$SELF" watchdogd >/dev/null 2>&1 &
  log "watchdog started"
}
stop_watchdog(){
  if wd_running; then kill "$(cat "$WDPID")" 2>/dev/null; fi
  rm -f "$WDPID"
}
do_watchdogd(){
  echo $$ > "$WDPID"
  trap 'rm -f "$WDPID"; exit 0' INT TERM
  log "watchdog running (pid $$)"
  while true; do
    load_conf
    if [ "$ENABLED" = "true" ] && ! watcher_running; then
      log "watcher dead - reviving"
      start_watcher >/dev/null 2>&1
    fi
    sleep 30
  done
}

do_toggle(){
  load_conf
  if [ "$ENABLED" = "true" ]; then
    sed -i 's/^ENABLED=.*/ENABLED=false/' "$CONF"
    stop_watchdog
    stop_watcher
    run_locked do_wake_all
    echo "${C_Y}CoreNap disabled - all cores awake.${C_0}"
  else
    sed -i 's/^ENABLED=.*/ENABLED=true/' "$CONF"
    start_watcher || true
    start_watchdog
    echo "${C_G}CoreNap enabled - watcher running.${C_0}"
  fi
}

set_count(){
  load_conf
  n=$(clamp_count "${1:-}")
  sed -i "s/^PARK_COUNT=.*/PARK_COUNT=$n/" "$CONF"
  echo "${C_C}Park count set to $n of $(( $(cpu_count) - 1 )) available.${C_0}"
}

set_wakeall(){
  case "$1" in
    true|on|1|yes)
      sed -i 's/^WAKE_ALL_ON_UNLOCK=.*/WAKE_ALL_ON_UNLOCK=true/' "$CONF"
      echo "${C_C}Wake EVERY core on unlock: ON${C_0}" ;;
    false|off|0|no)
      sed -i 's/^WAKE_ALL_ON_UNLOCK=.*/WAKE_ALL_ON_UNLOCK=false/' "$CONF"
      echo "${C_C}Wake only parked cores on unlock: OFF->only-parked mode${C_0}" ;;
    *) echo "${C_R}usage: wakeall <true|false>${C_0}"; return 1 ;;
  esac
}

set_interval(){
  case "$1" in
    ''|*[!0-9]*) echo "${C_R}usage: interval <seconds>${C_0}"; return 1 ;;
  esac
  v="$1"
  [ "$v" -lt 1 ] && v=1
  [ "$v" -gt 3600 ] && v=3600
  sed -i "s/^SCAN_INTERVAL=.*/SCAN_INTERVAL=$v/" "$CONF"
  echo "${C_C}Scan interval set to ${v}s (applies on next watcher tick).${C_0}"
}

set_freq(){
  load_conf
  case "$1" in
    ''|max|MAX|Max|0|auto)
      sed -i 's/^CAP_FREQ=.*/CAP_FREQ=0/' "$CONF"
      echo "${C_C}Awake-core frequency: MAX (no cap).${C_0}"
      return 0 ;;
    *[!0-9]*)
      echo "${C_R}usage: freq <kHz|max>  e.g. freq 1400000${C_0}"
      return 1 ;;
  esac
  sed -i "s/^CAP_FREQ=.*/CAP_FREQ=$1/" "$CONF"
  echo "${C_C}Awake-core cap set to $(( $1 / 1000 )) MHz.${C_0}"
}

set_skipchg(){
  case "$1" in
    true|on|1|yes)
      sed -i 's/^SKIP_CHARGING=.*/SKIP_CHARGING=true/' "$CONF"
      echo "${C_C}Skip parking while charging: ON${C_0}" ;;
    false|off|0|no)
      sed -i 's/^SKIP_CHARGING=.*/SKIP_CHARGING=false/' "$CONF"
      echo "${C_C}Skip parking while charging: OFF${C_0}" ;;
    *) echo "${C_R}usage: skipchg <true|false>${C_0}"; return 1 ;;
  esac
}

print_map(){
  load_conf
  max=$(cpu_count)
  line=""
  i=0
  while [ "$i" -lt "$max" ]; do
    o=$(core_online "$i")
    mark="ON "
    col="${C_G}"
    if [ "$o" = "0" ]; then
      if grep -qx "$i" "$PARKED" 2>/dev/null; then mark="Zzz"; col="${C_Y}"; else mark="OFF"; col="${C_R}"; fi
    fi
    line="$line${col}[$i:$mark]${C_0} "
    i=$((i+1))
  done
  printf '%b\n' "$line"
}

print_status(){
  load_conf
  banner
  echo " ${C_B}[ CoreNap status ]${C_0}"
  echo " screen     : $(screen_state)"
  echo " park count : $PARK_COUNT / $(( $(cpu_count) - 1 )) pinnable cores"
  echo " wake all   : $WAKE_ALL_ON_UNLOCK"
  echo " interval   : ${SCAN_INTERVAL}s"
  if [ "$CAP_FREQ" = "0" ]; then
    echo " freq cap   : max (no cap)"
  else
    echo " freq cap   : $((CAP_FREQ/1000)) MHz (${CAP_FREQ} kHz)"
  fi
  pl=""
  [ -f "$PARKED" ] && pl=$(paste -sd, "$PARKED" 2>/dev/null)
  echo " parked     : ${pl:--}"
  cy=$(cat "$BASE/cycles" 2>/dev/null); case "$cy" in ''|*[!0-9]*) cy=0;; esac
  echo " nap cycles : $cy"
  if [ "$SKIP_CHARGING" = "true" ]; then
    is_charging && chg="${C_Y}charging (park skipped)${C_0}" || chg="not charging"
    echo " charging   : $chg"
  fi
  if watcher_running; then w="${C_G}running (pid $(cat "$PIDFILE"))${C_0}"; else w="${C_R}stopped${C_0}"; fi
  echo " watcher    : $w"
  if [ "$ENABLED" = "true" ]; then st="${C_G}ARMED${C_0}"; else st="${C_R}OFF${C_0}"; fi
  echo " state      : $st"
  echo " cores      :"
  print_map
  echo " config     : $CONF"
}

print_json(){
  load_conf
  max=$(cpu_count)
  cores=""
  freqs=""
  curs=""
  i=0
  while [ "$i" -lt "$max" ]; do
    cores="${cores}$(core_online "$i"),"
    fq=$(cat "$CPU/cpu$i/cpufreq/cpuinfo_max_freq" 2>/dev/null || echo 0)
    freqs="${freqs}${fq},"
    cf=$(cat "$CPU/cpu$i/cpufreq/scaling_cur_freq" 2>/dev/null || echo 0)
    curs="${curs}${cf:-0},"
    i=$((i+1))
  done
  pl=""
  [ -f "$PARKED" ] && pl=$(tr '\n' ',' < "$PARKED" | sed 's/,$//')
  if watcher_running; then w=running; wp=$(cat "$PIDFILE"); else w=stopped; wp=0; fi
  sc=$(screen_state)
  clamp_cap
  cy=$(cat "$BASE/cycles" 2>/dev/null); case "$cy" in ''|*[!0-9]*) cy=0;; esac
  if [ "$SKIP_CHARGING" = "true" ]; then
    is_charging && chg=true || chg=false
  else
    chg=n/a
  fi
  echo "CN_ENABLED=$ENABLED"
  echo "CN_PARK_COUNT=$PARK_COUNT"
  echo "CN_WAKEALL=$WAKE_ALL_ON_UNLOCK"
  echo "CN_INTERVAL=$SCAN_INTERVAL"
  echo "CN_CAPFREQ=$CAP_FREQ"
  echo "CN_SKIPCHG=$SKIP_CHARGING"
  echo "CN_CHARGING=$chg"
  echo "CN_CYCLES=$cy"
  echo "CN_AVAILFREQS=$(avail_freqs)"
  echo "CN_SCREEN=$sc"
  echo "CN_WATCHER=$w"
  echo "CN_WATCHER_PID=$wp"
  echo "CN_MAX=$max"
  echo "CN_PARKED=$pl"
  echo "CN_CORES=${cores%,}"
  echo "CN_FREQS=${freqs%,}"
  echo "CN_CURFREQS=${curs%,}"
  echo "CN_CONF=$CONF"
  echo "CN_LOG=$LOG"
}

banner(){
  printf "${C_B}"
  cat <<'ART'
  ____                   _   _
 / ___|___  __ _ _ __   | \ | | _____      _____
| |   / _ \/ _` | '_ \  |  \| |/ _ \ \ /\ / / __|
| |__|  __/ (_| | | | |_| |\  | (_) \ V  V /\__ \
 \____\___|\__,_|_| |_(_)_| \_|\___/ \_/\_/ |___/
ART
  printf "${C_0}\n"
}

menu(){
  while true; do
    clear 2>/dev/null
    banner
    print_map
    echo " ${C_B}1)${C_0} toggle CoreNap on/off"
    echo " ${C_B}2)${C_0} set how many cores to park"
    echo " ${C_B}3)${C_0} toggle wake-every-core on unlock"
    echo " ${C_B}4)${C_0} set awake-core frequency cap"
    echo " ${C_B}5)${C_0} park now"
    echo " ${C_B}6)${C_0} wake all cores now"
    echo " ${C_B}7)${C_0} restart watcher"
    echo " ${C_B}8)${C_0} status"
    echo " ${C_B}9)${C_0} toggle skip-parking-while-charging"
    echo " ${C_B}0)${C_0} exit"
    printf "${C_B}>${C_0} "
    read -r c
    case "$c" in
      1) do_toggle; sleep 1;;
      2) printf "cores to park: "; read -r v; set_count "$v"; sleep 1;;
      3) load_conf
         if [ "$WAKE_ALL_ON_UNLOCK" = "true" ]; then set_wakeall false; else set_wakeall true; fi
         sleep 1;;
      4) load_conf
         echo " available: $(avail_freqs)"
         printf "cap kHz (or 'max'): "; read -r v; set_freq "$v"; sleep 1;;
      5) do_park; print_map; printf "enter..."; read -r x;;
      6) do_wake_all; print_map; printf "enter..."; read -r x;;
      7) start_watcher; sleep 1;;
      8) print_status; printf "enter..."; read -r x;;
      9) load_conf
         if [ "$SKIP_CHARGING" = "true" ]; then set_skipchg false; else set_skipchg true; fi
         sleep 1;;
      0) exit 0;;
    esac
  done
}

boot_apply(){
  load_conf
  if [ "$ENABLED" = "true" ]; then
    start_watcher
    start_watchdog
  else
    stop_watchdog
    stop_watcher
    run_locked do_wake_all >/dev/null 2>&1
  fi
}

case "$1" in
  on)            load_conf; sed -i 's/^ENABLED=.*/ENABLED=true/' "$CONF"; start_watcher; start_watchdog;;
  off)           load_conf; sed -i 's/^ENABLED=.*/ENABLED=false/' "$CONF"; stop_watchdog; stop_watcher; run_locked do_wake_all;;
  toggle)        do_toggle;;
  park)          run_locked do_park;;
  wake)          run_locked on_unlock_action;;
  wakeall|wake-all) run_locked do_wake_all;;
  status)        print_status;;
  json)          print_json;;
  map)           print_map;;
  menu)          menu;;
  set)           set_count "$2";;
  wakeall-mode)  set_wakeall "$2";;
  interval)      set_interval "$2";;
  freq|setfreq)  set_freq "$2";;
  skipchg)       set_skipchg "$2";;
  freqs)         avail_freqs;;
  watcher-start) start_watcher;;
  watcher-stop)  stop_watcher;;
  watcher-restart) stop_watcher; start_watcher;;
  watchdog-stop) stop_watchdog;;
  screen)        screen_state;;
  boot)          boot_apply;;
  watch)         do_watch;;
  watchdogd)     do_watchdogd;;
  *)             echo "usage: corenap.sh {on|off|toggle|park|wake|wakeall|status|json|map|menu|set N|wakeall-mode true/false|interval S|freq kHz|max|skipchg true/false|watcher-start|watcher-stop|watcher-restart|watchdog-stop|screen|boot|watch}";;
esac
