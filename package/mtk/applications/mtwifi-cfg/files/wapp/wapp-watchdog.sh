#!/bin/sh
# Retry failed initialization and recover lost FT sockets even when wapp lives.
INTERVAL="${WAPP_WATCHDOG_INTERVAL:-20}"

while true; do
    sleep "$INTERVAL"
    /sbin/startwapp.sh
done
