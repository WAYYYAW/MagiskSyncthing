#!/system/bin/sh
MODDIR=${0%/*}
export PATH="/data/adb/ap/bin:/data/adb/ksu/bin:/data/adb/magisk:$PATH"

DATA_DIR="/data/media/0/.syncthing"
BIN="$DATA_DIR/syncthing"
LOGFILE="$DATA_DIR/syncthing.log"
STOPPED_FLAG="$DATA_DIR/.stopped"
SCREEN_PAUSED_FLAG="$DATA_DIR/.screen_paused"
BOOTLOG="$MODDIR/service.log"
WATCHDOG_PID_FILE="$MODDIR/watchdog.pid"
PROP_FILE="$MODDIR/module.prop"
BASE_DESC="Run Syncthing natively under media_rw user (UID 1023) to sync /data/media/0 seamlessly. WebUI: http://127.0.0.1:8384."

SCREEN_OFF_STOP_S=300
SCREEN_ON_RESUME_S=120
CHECK_INTERVAL_S=30

log_boot() {
    echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >> "$BOOTLOG" 2>/dev/null
}

update_description() {
    if [ -f "$PROP_FILE" ]; then
        sed -i "s#^description=.*#description=$1 $BASE_DESC#" "$PROP_FILE" 2>/dev/null
    fi
}

# 清理可能残留的旧守护进程
if [ -f "$WATCHDOG_PID_FILE" ]; then
    OLD_WD_PID=$(cat "$WATCHDOG_PID_FILE" 2>/dev/null)
    if [ -n "$OLD_WD_PID" ] && kill -0 "$OLD_WD_PID" 2>/dev/null; then
        kill "$OLD_WD_PID" 2>/dev/null
    fi
fi

echo "=== service.sh triggered at $(date '+%Y-%m-%d %H:%M:%S') ===" > "$BOOTLOG" 2>/dev/null
update_description "[⏳ 等待启动]"

(
    log_boot "daemon started (pid=$$)"

    # 1. 等待系统开机完成 (sys.boot_completed=1)
    while [ "$(getprop sys.boot_completed)" != "1" ]; do
        sleep 2
    done
    log_boot "sys.boot_completed=1"

    # 2. 等待 FBE 解密完成且 /data/media/0 可读写
    until [ -d "/data/media/0/Android" ] && mkdir -p "$DATA_DIR" 2>/dev/null; do
        sleep 3
    done
    log_boot "storage decrypted and $DATA_DIR ready"

    rm -f "$STOPPED_FLAG" "$SCREEN_PAUSED_FLAG"

    # 3. 检查并同步可执行文件
    if [ ! -f "$BIN" ] || [ -f "$MODDIR/syncthing" -a "$MODDIR/syncthing" -nt "$BIN" ]; then
        if [ -f "$MODDIR/syncthing" ]; then
            cp -af "$MODDIR/syncthing" "$BIN"
        fi
    fi

    if [ ! -f "$BIN" ]; then
        log_boot "[ERROR] syncthing binary not found at $BIN"
        update_description "[❌ 缺少二进制]"
        exit 1
    fi

    # 确保归属与执行权限
    chown -R 1023:1023 "$DATA_DIR"
    chmod 750 "$DATA_DIR"
    chmod 755 "$BIN"

    SU_OPTS=""
    if su --help 2>&1 | grep -q -- "--no-pty"; then
        SU_OPTS="--no-pty"
    fi

    rotate_log() {
        if [ -f "$LOGFILE" ]; then
            LOGSIZE=$(wc -c < "$LOGFILE" 2>/dev/null || echo 0)
            if [ "$LOGSIZE" -gt 2097152 ]; then
                mv -f "$LOGFILE" "${LOGFILE}.1"
            fi
        fi
        touch "$LOGFILE"
        chown 1023:1023 "$LOGFILE" "${LOGFILE}.1" 2>/dev/null
        chmod 644 "$LOGFILE" "${LOGFILE}.1" 2>/dev/null
    }

    start_syncthing() {
        rotate_log
        log_boot "starting syncthing..."
        su $SU_OPTS -g 1023 -G 3003 1023 -c "export HOME=\"$DATA_DIR\"; exec \"$BIN\" --home=\"$DATA_DIR\" --no-browser" </dev/null >>"$LOGFILE" 2>&1 &
        sleep 2
        PIDS=$(pgrep -f "^$BIN" | tr '\n' ' ' | sed 's/ *$//')
        if [ -n "$PIDS" ]; then
            update_description "[🟢 运行中 | PID: $PIDS]"
            log_boot "syncthing started (PID: $PIDS)"
        fi
    }

    stop_syncthing() {
        if ! pgrep -f "^$BIN" >/dev/null 2>&1; then
            return 0
        fi
        log_boot "stopping syncthing ($1)..."
        pkill -TERM -f "^$BIN" 2>/dev/null
        for i in 1 2 3 4 5; do
            pgrep -f "^$BIN" >/dev/null 2>&1 || break
            sleep 1
        done
        if pgrep -f "^$BIN" >/dev/null 2>&1; then
            log_boot "syncthing SIGTERM timeout, sending SIGKILL"
            pkill -KILL -f "^$BIN" 2>/dev/null
            sleep 1
        fi
    }

    is_screen_on() {
        case "$(dumpsys power 2>/dev/null | grep -m1 'mWakefulness=')" in
            *mWakefulness=Awake*) return 0 ;;
            *) return 1 ;;
        esac
    }

    NOW=$(date +%s)
    if is_screen_on; then
        ON_SINCE="$NOW"
        OFF_SINCE=""
        if ! pgrep -f "^$BIN" >/dev/null 2>&1; then
            start_syncthing
        fi
    else
        ON_SINCE=""
        OFF_SINCE="$NOW"
        if ! pgrep -f "^$BIN" >/dev/null 2>&1; then
            start_syncthing
        fi
        log_boot "screen off at startup, will auto-pause after ${SCREEN_OFF_STOP_S}s"
    fi

    log_boot "entering watchdog loop (off_stop=${SCREEN_OFF_STOP_S}s, on_resume=${SCREEN_ON_RESUME_S}s)"

    # 4. 持续守护进程（息屏 5 分钟自动暂停，亮屏 2 分钟自动恢复）
    while true; do
        sleep "$CHECK_INTERVAL_S"
        [ -f "$MODDIR/disable" ] && { update_description "[🔴 模块已禁用]"; exit 0; }

        if [ -f "$STOPPED_FLAG" ]; then
            ON_SINCE=""
            OFF_SINCE=""
            continue
        fi

        NOW=$(date +%s)
        if is_screen_on; then
            OFF_SINCE=""
            [ -z "$ON_SINCE" ] && ON_SINCE="$NOW"

            if [ -f "$SCREEN_PAUSED_FLAG" ]; then
                ON_ELAPSED=$((NOW - ON_SINCE))
                if [ "$ON_ELAPSED" -ge "$SCREEN_ON_RESUME_S" ]; then
                    rm -f "$SCREEN_PAUSED_FLAG"
                    log_boot "screen on for ${ON_ELAPSED}s, resuming syncthing"
                    if ! pgrep -f "^$BIN" >/dev/null 2>&1; then
                        start_syncthing
                    fi
                fi
            else
                if ! pgrep -f "^$BIN" >/dev/null 2>&1; then
                    update_description "[⏳ 正在重启...]"
                    log_boot "syncthing not running, restarting..."
                    start_syncthing
                fi
            fi
        else
            ON_SINCE=""
            [ -z "$OFF_SINCE" ] && OFF_SINCE="$NOW"

            if [ ! -f "$SCREEN_PAUSED_FLAG" ]; then
                OFF_ELAPSED=$((NOW - OFF_SINCE))
                if [ "$OFF_ELAPSED" -ge "$SCREEN_OFF_STOP_S" ]; then
                    touch "$SCREEN_PAUSED_FLAG"
                    chown 1023:1023 "$SCREEN_PAUSED_FLAG" 2>/dev/null
                    stop_syncthing "screen off for ${OFF_ELAPSED}s"
                    update_description "[⏸ 息屏暂停]"
                    log_boot "syncthing paused due to screen off (${OFF_ELAPSED}s)"
                fi
            fi
        fi
    done
) </dev/null >/dev/null 2>&1 &

echo $! > "$WATCHDOG_PID_FILE"
