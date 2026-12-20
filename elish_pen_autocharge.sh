#!/system/bin/sh
# Elish (Xiaomi Pad 5 Pro) automatic stylus wireless charging daemon.
# Installed as /data/adb/service.d/90_elish_pen_autocharge.sh
# Uses the same hardware sequence validated by the one-shot p9418_charge.sh.

PATH=/system/bin:/system/xbin:/vendor/bin:/debug_ramdisk:/sbin
export PATH

LOG=/data/local/tmp/elish_pen_autocharge.log
LOCK_DIR=/data/local/tmp/elish_pen_autocharge.lock.d
WD_CANCEL=/data/local/tmp/elish_pen_autocharge.wd.cancel
PRESENT=/sys/class/power_supply/pen-wpc-p9418/present
BATT_TEMP=/sys/class/power_supply/battery/temp
BATT_CAP=/sys/class/power_supply/battery/capacity
UI_PKG=com.miui.securitycore

TARGET_SOC=85
MAX_SESSION=1500
COOLDOWN=300
# Poll quickly while idle/armed so a freshly attached pen is detected within
# roughly 0.25 s.  Cooldown uses its own slow poll so failures do not spin.
IDLE_POLL=0.25
COOLDOWN_POLL=1
SAMPLE_INTERVAL=2
# After TX starts, first valid battery telemetry normally arrives in 2-3 s.
# Poll quickly during that window and switch to normal sampling as soon as a
# valid value arrives (cap fast polling at ~24 attempts / about 6-8 s).
FAST_SAMPLE_INTERVAL=0.25
FAST_POLL_MAX_SAMPLES=24
# A healthy active transmitter (TX_DATA bit 0x08) can briefly report 0xff in
# the pen fuel-gauge register, especially right after TX energises.  Treat
# that as transient telemetry loss for up to 30 s instead of pausing charging
# after only ~10 s.  Bad pen temperature, unhealthy TX or any other invalid
# value keep the strict 10 s limit.  These are wall-clock limits so faster
# polling does not make protection more sensitive.  All limits stay bounded.
INVALID_SOC_TX_OK_LIMIT_SEC=30
INVALID_READ_LIMIT_SEC=10

# Rotate the diagnostic log before redirecting output to it.
if [ -f "$LOG" ]; then
  sz=$(toybox stat -c%s "$LOG" 2>/dev/null || echo 0)
  case "$sz" in ''|*[!0-9]*) sz=0 ;; esac
  if [ "$sz" -gt 262144 ]; then
    mv -f "$LOG" "$LOG.1" 2>/dev/null || true
  fi
fi
exec >>"$LOG" 2>&1

uptime_sec() {
  u=$(cut -d' ' -f1 /proc/uptime 2>/dev/null)
  echo "${u%.*}"
}

log() {
  printf '[%s up=%s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$(uptime_sec)" "$*"
}

logk() {
  echo "elish-pen-autocharge: $*" > /dev/kmsg 2>/dev/null || true
}

# Drive the original HyperOS stylus battery window (SecurityCoreAdd "StylusBattery").
# state=4 is charging (lightning icon), state=2 is not charging; connect=2 is connected.
stylus_ui() {
  _bat=$1
  _state=$2
  case "$_bat" in ''|*[!0-9]*) return 0 ;; esac
  if [ "$_bat" -lt 0 ] || [ "$_bat" -gt 100 ]; then
    return 0
  fi
  log "original stylus window broadcast: battery=${_bat} state=${_state} connect=2"
  am broadcast -a com.android.settings.stylus.STYLUS_STATE_SOC \
    --ei battery "$_bat" --ei state "$_state" --ei connect 2 \
    -p "$UI_PKG" >/dev/null 2>&1 || true
}

# Protection pauses are recorded in the daemon log only (and original status UI
# where possible). Do NOT post self-made shell notifications: Android 17's
# `cmd notification` has no cancel command, so a transient pause alert would
# remain in the shade after the controller automatically resumes charging.

get_present() {
  p=$(cat "$PRESENT" 2>/dev/null | tr -d '\r\n ')
  echo "${p:-0}"
}

get_batt_temp() {
  t=$(cat "$BATT_TEMP" 2>/dev/null | tr -d '\r\n ')
  case "$t" in ''|*[!0-9-]*) t=0 ;; esac
  echo "$t"
}

get_batt_cap() {
  c=$(cat "$BATT_CAP" 2>/dev/null | tr -d '\r\n ')
  echo "${c:-?}"
}

# Single-instance lock; recover if the previous owner is gone.
if ! mkdir "$LOCK_DIR" 2>/dev/null; then
  old=$(cat "$LOCK_DIR/pid" 2>/dev/null | tr -d '\r\n ')
  if [ -n "$old" ] && kill -0 "$old" 2>/dev/null; then
    log "already running pid=$old; exiting new instance"
    exit 0
  fi
  rm -rf "$LOCK_DIR"
  if ! mkdir "$LOCK_DIR" 2>/dev/null; then
    log "unable to take lock $LOCK_DIR; exiting"
    exit 1
  fi
fi
echo $$ > "$LOCK_DIR/pid"
log "daemon starting pid=$$ target=${TARGET_SOC}% max_session=${MAX_SESSION}s cooldown=${COOLDOWN}s"

readreg() {
  rr=$(toybox i2ctransfer -f -y 8 w2@0x3b $(printf '0x%02x 0x%02x' $(( ($1 >> 8) & 0xff )) $(( $1 & 0xff ))) r1 2>&1 | tail -n 1 | tr -d '\r\n ')
  case "$rr" in
    0x[0-9a-fA-F]|0x[0-9a-fA-F][0-9a-fA-F]) echo "$rr" ;;
    *) echo "ERR" ;;
  esac
}

writereg() {
  toybox i2ctransfer -f -y 8 w3@0x3b $(printf '0x%02x 0x%02x 0x%02x' $(( ($1 >> 8) & 0xff )) $(( $1 & 0xff )) "$2") >/dev/null 2>&1
}

regint() {
  case "$1" in
    0x[0-9a-fA-F]|0x[0-9a-fA-F][0-9a-fA-F]) echo $(( $1 )) ;;
    *) echo -1 ;;
  esac
}

pins_off() {
  toybox gpioset gpiochip3 47=0 >/dev/null 2>&1 || true
  toybox gpioset gpiochip3 22=0 >/dev/null 2>&1 || true
}

tx_off() {
  toybox i2ctransfer -f -y 8 w3@0x3b 0x00 0x76 0x00 >/dev/null 2>&1 || true
  sleep 0.1
  pins_off
}

WATCHDOG_PID=""
CLEANED=0

start_watchdog() {
  rm -f "$WD_CANCEL"
  (
    wd_elapsed=0
    wd_limit=$((MAX_SESSION + 30))
    while [ "$wd_elapsed" -lt "$wd_limit" ]; do
      sleep 5
      wd_elapsed=$((wd_elapsed + 5))
      if [ -f "$WD_CANCEL" ]; then
        exit 0
      fi
    done
    printf '[%s up=%s] WATCHDOG timeout -> forcing TX off and GPIO low\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$(uptime_sec)"
    echo "elish-pen-autocharge: watchdog forced TX off" > /dev/kmsg 2>/dev/null || true
    toybox i2ctransfer -f -y 8 w3@0x3b 0x00 0x76 0x00 >/dev/null 2>&1 || true
    sleep 0.1
    toybox gpioset gpiochip3 47=0 >/dev/null 2>&1 || true
    toybox gpioset gpiochip3 22=0 >/dev/null 2>&1 || true
  ) &
  WATCHDOG_PID=$!
}

stop_watchdog() {
  : > "$WD_CANCEL"
  if [ -n "$WATCHDOG_PID" ]; then
    kill "$WATCHDOG_PID" 2>/dev/null || true
    wait "$WATCHDOG_PID" 2>/dev/null || true
    WATCHDOG_PID=""
  fi
  rm -f "$WD_CANCEL"
}

cleanup() {
  if [ "$CLEANED" = "1" ]; then
    return
  fi
  CLEANED=1
  log "daemon cleanup: stopping TX/pins and releasing lock"
  : > "$WD_CANCEL"
  if [ -n "$WATCHDOG_PID" ]; then
    kill "$WATCHDOG_PID" 2>/dev/null || true
    wait "$WATCHDOG_PID" 2>/dev/null || true
    WATCHDOG_PID=""
  fi
  tx_off
  rm -rf "$LOCK_DIR"
  rm -f "$WD_CANCEL"
}

trap cleanup EXIT
trap 'exit 0' INT TERM HUP

# Keep TX disabled while waiting for Android boot to finish.
pins_off
boot_wait=0
while [ "$(getprop sys.boot_completed 2>/dev/null | tr -d '\r\n ')" != "1" ]; do
  sleep 2
  boot_wait=$((boot_wait + 2))
  if [ "$boot_wait" -ge 300 ]; then
    log "boot_completed wait exceeded 300s; continuing anyway"
    break
  fi
done
log "boot ready; monitoring pen attachment"

state="idle"
# Optional manual-restart hint: preserve the "charged until detach" state when
# restarting the daemon immediately after a completed charge. Not used on boot.
if [ "${ELISH_START_CHARGED:-0}" = "1" ]; then
  state="charged"
  log "manual restart with ELISH_START_CHARGED=1: starting in charged-until-detach state"
fi
cooldown_until=0

while :; do
  pres=$(get_present)

  if [ "$state" = "charged" ]; then
    if [ "$pres" != "1" ]; then
      state="idle"
      log "pen detached after completed charge; re-armed for next attach"
    fi
    sleep "$IDLE_POLL"
    continue
  fi

  if [ "$pres" != "1" ]; then
    if [ "$state" != "idle" ]; then
      log "pen not attached; returning to idle"
      state="idle"
    fi
    sleep "$IDLE_POLL"
    continue
  fi

  now=$(uptime_sec)
  if [ "$state" = "cooldown" ] && [ "$now" -lt "$cooldown_until" ]; then
    sleep "$COOLDOWN_POLL"
    continue
  fi

  # ---- Begin one controlled charging session ----
  state="charging"
  tcap=$(get_batt_cap)
  ttemp=$(get_batt_temp)
  log "pen attached: starting session (tablet cap=${tcap}% temp=${ttemp})"
  start_watchdog

  pins_off
  sleep 0.2
  toybox gpioset gpiochip3 22=1 >/dev/null 2>&1 || true
  sleep 0.6
  toybox gpioset gpiochip3 47=1 >/dev/null 2>&1 || true

  # Instead of a fixed blind 3 s wait, poll the charger chip ID until it is
  # ready.  Proven IDs on this board are 0x15,0x94.  Keep a bounded timeout.
  sleep 0.3
  ready_started=$(uptime_sec)
  ready=0
  ready_polls=0
  chip0=""
  chip1=""
  while [ "$ready_polls" -lt 30 ]; do
    ready_polls=$((ready_polls + 1))
    chip0=$(readreg 0x0000)
    chip1=$(readreg 0x0001)
    if [ "$chip0" = "0x15" ] && [ "$chip1" = "0x94" ]; then
      ready=1
      break
    fi
    sleep 0.15
  done
  ready_elapsed=$(( $(uptime_sec) - ready_started ))
  log "power-up: chip ready=${ready} chip=${chip0},${chip1} polls=${ready_polls} elapsed~${ready_elapsed}s"

  if [ "$ready" != "1" ]; then
    soc_raw="ERR"
    soc=-1
    rtemp_raw="ERR"
    rtemp=-1
    ttemp=$(get_batt_temp)
    pres=$(get_present)
    log "pre-start abort: charger chip not ready; present=${pres} ttemp=${ttemp}"
  else
    soc_raw=$(readreg 0x003a)
    soc=$(regint "$soc_raw")
    rtemp_raw=$(readreg 0x007a)
    rtemp=$(regint "$rtemp_raw")
    ttemp=$(get_batt_temp)
    pres=$(get_present)
    log "pre-start chip=${chip0},${chip1} soc=${soc_raw}(${soc}%) pen_temp=${rtemp_raw}(${rtemp}) tablet_temp=${ttemp} present=${pres}"

    txcmd=$(readreg 0x0076)
    txd=$(readreg 0x0078)
    log "pre-start txcmd=${txcmd} txdata=${txd} wpc=$(readreg 0x004d) status=$(readreg 0x0034)"
  fi

  result=""
  if [ "$ready" != "1" ]; then
    result="not_ready"
  elif [ "$pres" != "1" ]; then
    result="detached"
  elif [ "$rtemp" -gt 60 ]; then
    result="hot_pen"
  elif [ "$ttemp" -gt 450 ]; then
    result="hot_tablet"
  elif [ "$soc" -ge "$TARGET_SOC" ] && [ "$soc" -le 100 ]; then
    result="already"
  else
    writereg 0x0092 0xf4
    writereg 0x0093 0x01
    started=0
    attempt=1
    while [ "$attempt" -le 3 ]; do
      writereg 0x0076 0x21
      sleep 0.05
      tx_raw=$(readreg 0x0078)
      txv=$(regint "$tx_raw")
      log "TX start attempt ${attempt}: TX_CMD=0x21 TX_DATA=${tx_raw}(${txv})"
      if [ "$txv" -ge 0 ] && [ $((txv & 1)) -ne 0 ]; then
        started=1
        break
      fi
      attempt=$((attempt + 1))
    done

    if [ "$started" != "1" ]; then
      result="start_failed"
    else
      session_start=$(uptime_sec)
      notif_soc=-1
      if [ "$soc" -ge 0 ] && [ "$soc" -le 100 ]; then
        notif_soc=$soc
        stylus_ui "$notif_soc" 4
        log "original stylus battery window notified (charging soc=${notif_soc}%)"
      else
        log "initial SOC not ready (${soc_raw}); deferring original window until first valid sample"
      fi
      log "TX started successfully; entering charging loop (session_start=${session_start})"

      last_soc=-1
      last_notified=$notif_soc
      bad_since=0
      bad_age=0
      fail_limit=$INVALID_READ_LIMIT_SEC
      fast_poll=1
      sample=0

      while :; do
        if [ "$fast_poll" = "1" ] && [ "$sample" -ge "$FAST_POLL_MAX_SAMPLES" ]; then
          fast_poll=0
          log "fast first-sample polling cap reached; switching to ${SAMPLE_INTERVAL}s cadence"
        fi
        if [ "$fast_poll" = "1" ]; then
          sleep "$FAST_SAMPLE_INTERVAL"
        else
          sleep "$SAMPLE_INTERVAL"
        fi
        sample=$((sample + 1))
        pres=$(get_present)
        if [ "$pres" != "1" ]; then
          result="detached"
          break
        fi

        soc_raw=$(readreg 0x003a)
        soc=$(regint "$soc_raw")
        rtemp_raw=$(readreg 0x007a)
        rtemp=$(regint "$rtemp_raw")
        ttemp=$(get_batt_temp)
        txcmd=$(readreg 0x0076)
        txd=$(readreg 0x0078)
        txv=$(regint "$txd")
        now=$(uptime_sec)
        elapsed=$((now - session_start))

        if [ "$soc" -lt 0 ] || [ "$soc" -gt 100 ] || [ "$rtemp" -lt 0 ]; then
          if [ "$bad_since" -eq 0 ]; then
            bad_since=$now
          fi
          bad_age=$((now - bad_since))
          fail_limit=$INVALID_READ_LIMIT_SEC
          # Only a valid temperature plus a healthy active TX (0x08) permits the
          # 30 s telemetry grace, and only for the known 0xff "not ready" value.
          # Bad temp, unhealthy TX or any other invalid value keep the 10 s guard.
          if [ "$rtemp" -ge 0 ] && [ "$soc_raw" = "0xff" ] && [ "$txv" -ge 0 ] && [ $((txv & 8)) -ne 0 ]; then
            fail_limit=$INVALID_SOC_TX_OK_LIMIT_SEC
          fi
        else
          bad_since=0
          bad_age=0
          fail_limit=$INVALID_READ_LIMIT_SEC
        fi

        if [ "$sample" -le 3 ] || [ $((sample % 5)) -eq 0 ] || [ "$soc" != "$last_soc" ]; then
          log "t+${elapsed}s txcmd=${txcmd} tx=${txd} soc=${soc_raw}(${soc}%) rtemp=${rtemp_raw}(${rtemp}) ttemp=${ttemp} present=${pres} bad=${bad_age}s/${fail_limit}s"
        fi

        if [ "$soc" -ge 0 ] && [ "$soc" -le 100 ] && [ "$soc" != "$last_soc" ]; then
          if [ "$last_soc" -lt 0 ]; then
            fast_poll=0
            log "first valid telemetry at t+${elapsed}s (soc=${soc}%); switching to ${SAMPLE_INTERVAL}s cadence"
          fi
          notify_now=0
          if [ "$soc" -ge "$TARGET_SOC" ]; then
            notify_now=1
          elif [ $((soc - last_notified)) -ge 5 ]; then
            notify_now=1
          elif [ "$last_notified" -le 0 ] && [ "$soc" -gt 0 ]; then
            notify_now=1
          fi
          if [ "$notify_now" = "1" ]; then
            # Near target the final non-charging state is sent after TX shutdown.
            if [ "$soc" -lt "$TARGET_SOC" ]; then
              stylus_ui "$soc" 4
            fi
            last_notified=$soc
          fi
          last_soc=$soc
        fi

        if [ "$rtemp" -gt 60 ]; then
          result="hot_pen"
          break
        fi
        if [ "$ttemp" -gt 450 ]; then
          result="hot_tablet"
          break
        fi
        if [ "$soc" -ge "$TARGET_SOC" ] && [ "$soc" -le 100 ]; then
          result="charged"
          break
        fi
        if [ "$bad_since" -ne 0 ] && [ "$bad_age" -ge "$fail_limit" ]; then
          result="i2c_error"
          break
        fi
        if [ "$elapsed" -ge "$MAX_SESSION" ]; then
          result="timeout"
          break
        fi
      done
    fi
  fi

  # ---- Shut down TX and pins for this session ----
  stop_watchdog
  tx_off
  now=$(uptime_sec)
  pins_state=$(toybox gpioget gpiochip3 22 47 2>&1 | tr '\r\n' '  ')
  disp_soc="$soc"
  if [ "$disp_soc" -lt 0 ] || [ "$disp_soc" -gt 100 ]; then
    disp_soc="?"
  fi

  case "$result" in
    charged)
      state="charged"
      log "STOP: charged soc=${soc_raw}(${disp_soc}%) pins=${pins_state}; state=charged until detach"
      stylus_ui "$disp_soc" 2
      logk "charge complete soc=${disp_soc}%"
      ;;
    already)
      state="charged"
      log "STOP: already at target soc=${soc_raw}(${disp_soc}%) pins=${pins_state}; state=charged until detach"
      stylus_ui "$disp_soc" 2
      ;;
    detached)
      state="idle"
      log "STOP: pen detached pins=${pins_state}; state=idle"
      ;;
    hot_pen|hot_tablet)
      state="cooldown"
      cooldown_until=$((now + COOLDOWN))
      log "STOP: thermal protection result=${result} rtemp=${rtemp} ttemp=${ttemp} pins=${pins_state}; cooldown ${COOLDOWN}s"
      stylus_ui "$disp_soc" 2
      log "ALERT: thermal protection pause; original UI updated; retry in ${COOLDOWN}s"
      ;;
    i2c_error)
      state="cooldown"
      cooldown_until=$((now + 60))
      log "STOP: invalid telemetry for ${bad_age}s (limit ${fail_limit}s) pins=${pins_state}; cooldown 60s"
      if [ "$disp_soc" = "?" ] && [ -n "${last_soc:-}" ] && [ "$last_soc" -ge 0 ] && [ "$last_soc" -le 100 ]; then
        stylus_ui "$last_soc" 2
      fi
      log "ALERT: invalid telemetry protection pause, retry in 60s (no self-made notification)"
      ;;
    timeout)
      state="cooldown"
      cooldown_until=$((now + COOLDOWN))
      log "STOP: session timeout elapsed=${elapsed}s pins=${pins_state}; cooldown ${COOLDOWN}s"
      log "ALERT: session timeout protection pause, retry in ${COOLDOWN}s (no self-made notification)"
      ;;
    *)
      state="cooldown"
      cooldown_until=$((now + 30))
      log "STOP: start failed result=${result} pins=${pins_state}; retry cooldown 30s"
      ;;
  esac
done
