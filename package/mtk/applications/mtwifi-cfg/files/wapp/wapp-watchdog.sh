#!/bin/sh
# Retry failed initialization and recover lost FT sockets even when wapp lives.
INTERVAL="${WAPP_WATCHDOG_INTERVAL:-20}"
case "$INTERVAL" in ''|0*|*[!0-9]*) INTERVAL=20 ;; esac

while true; do
    /sbin/startwapp.sh
    sleep "$INTERVAL"
done
