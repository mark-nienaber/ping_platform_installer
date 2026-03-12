#!/bin/bash
################################################################################
# Script Name: ig-sampleapp.sh
# Description: Start/stop the PingGateway sample application
################################################################################

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "${SCRIPT_DIR}/platformconfig.env"

SAMPLE_APP_JAR=$(find "${IG_SOFTWARE_DIR}" -name "PingGateway-sample-application*.jar" -type f | head -n 1)
PID_FILE="/tmp/ig-sampleapp.pid"

start() {
    if [[ -f "$PID_FILE" ]] && kill -0 "$(cat "$PID_FILE")" 2>/dev/null; then
        echo "Sample app is already running (PID $(cat "$PID_FILE"))"
        return 0
    fi

    if [[ -z "$SAMPLE_APP_JAR" || ! -f "$SAMPLE_APP_JAR" ]]; then
        echo "ERROR: No PingGateway-sample-application*.jar found in ${IG_SOFTWARE_DIR}"
        exit 1
    fi

    echo "Starting PingGateway sample app on HTTP port ${IG_SAMPLE_APP_HTTP_PORT}, HTTPS port ${IG_SAMPLE_APP_HTTPS_PORT}..."
    java -jar "$SAMPLE_APP_JAR" \
        --http "${IG_SAMPLE_APP_HTTP_PORT}" \
        --https "${IG_SAMPLE_APP_HTTPS_PORT}" \
        > /tmp/ig-sampleapp.log 2>&1 &
    echo $! > "$PID_FILE"
    sleep 2

    if kill -0 "$(cat "$PID_FILE")" 2>/dev/null; then
        echo "Sample app started (PID $(cat "$PID_FILE"))"
        echo "  HTTP:  http://${APP_HOSTNAME}:${IG_SAMPLE_APP_HTTP_PORT}/home"
        echo "  HTTPS: https://${APP_HOSTNAME}:${IG_SAMPLE_APP_HTTPS_PORT}/home"
    else
        echo "ERROR: Sample app failed to start. Check /tmp/ig-sampleapp.log"
        rm -f "$PID_FILE"
        exit 1
    fi
}

stop() {
    if [[ -f "$PID_FILE" ]]; then
        local pid
        pid=$(cat "$PID_FILE")
        if kill -0 "$pid" 2>/dev/null; then
            echo "Stopping sample app (PID $pid)..."
            kill "$pid"
            rm -f "$PID_FILE"
            echo "Sample app stopped."
        else
            echo "Sample app not running (stale PID file removed)."
            rm -f "$PID_FILE"
        fi
    else
        echo "Sample app is not running."
    fi
}

status() {
    if [[ -f "$PID_FILE" ]] && kill -0 "$(cat "$PID_FILE")" 2>/dev/null; then
        echo "Sample app is running (PID $(cat "$PID_FILE"))"
    else
        echo "Sample app is not running."
    fi
}

case "${1:-start}" in
    start)  start  ;;
    stop)   stop   ;;
    status) status ;;
    restart) stop; sleep 1; start ;;
    *)
        echo "Usage: $0 {start|stop|status|restart}"
        exit 1
        ;;
esac
