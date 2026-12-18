#!/bin/bash
# boot-reason.sh — log once per boot how the previous boot ended.
#
# The Pi Zero occasionally stops dead and comes back a minute later, and the
# journal just ends mid-stream. This collects the clues that survive a reset,
# so the next one explains itself in `journalctl -u boot-reason`.
#
# Run by boot-reason.service: "start" once at boot, "stop" once at an orderly
# shutdown or reboot. Nothing runs in between.
#
# Clues:
#   - Shutdown marker. "stop" writes it, "start" consumes it. Missing at boot
#     means systemd never shut the last boot down: power loss or hard reset.
#   - get_rsts, the SoC's reset-status register. Bit 12 (0x1000) = power-on
#     reset. Bit 5 (0x20) = reset through the watchdog, which is how both a
#     normal reboot and a hardware-watchdog timeout reset the chip. How sticky
#     these bits are differs between Pi models: trust it after it has been
#     seen next to known events (an unplug, a reboot).
#   - DS3231 status register, bit 7 (OSF): the RTC oscillator stopped, i.e.
#     the supply and the coin cell both failed. Read only. It is never cleared
#     here: the kernel refuses to read a flagged RTC, and the logger's clock
#     check depends on that.
#   - get_throttled: undervoltage and throttling, but since *this* boot only.
#   - The previous boot's last journal entry. Rough: the journal and the DB are
#     not fsynced per line, so a hard stop can lose the last ~30 s of writes.
set -u

MARK=/var/lib/boot-reason/clean-shutdown   # holds the boot id that shut down in order
BOOT_ID=$(cat /proc/sys/kernel/random/boot_id)

case "${1:-}" in
stop)
    mkdir -p "${MARK%/*}"
    echo "$BOOT_ID" >"$MARK" && sync "$MARK"
    exit 0 ;;
start) ;;
*)  echo "usage: $0 start|stop" >&2; exit 2 ;;
esac

# Previous boot: orderly or not. The first run has no marker to go by.
if [[ ! -d ${MARK%/*} ]]; then
    prev=first-run
elif [[ ! -f $MARK ]]; then
    prev=unclean
elif [[ $(<"$MARK") == "$BOOT_ID" ]]; then
    prev=same-boot                         # unit restarted, no reboot in between
else
    prev=clean
fi
mkdir -p "${MARK%/*}"
rm -f "$MARK"

# The RTC registers ~50 s into boot and sets the clock then; wait for it so the
# I2C bus is up and this line's own timestamp is right. Give up after 2 min.
for _ in {1..60}; do [[ -e /sys/class/rtc/rtc0 ]] && break; sleep 2; done

rsts=$(vcgencmd get_rsts 2>/dev/null); rsts=${rsts#get_rsts=}
rsts_note=unreadable
if [[ $rsts =~ ^[0-9a-fA-F]+$ ]]; then
    rsts_note=""
    (( 16#$rsts & 0x1000 )) && rsts_note+=" power-on"
    (( 16#$rsts & 0x20 ))   && rsts_note+=" watchdog"
    rsts_note=${rsts_note# }; rsts_note=${rsts_note:-neither}
fi

rtc=$(/usr/sbin/i2cget -y -f 1 0x68 0x0f 2>/dev/null)
rtc_note=unreadable
if [[ $rtc =~ ^0x[0-9a-fA-F]+$ ]]; then
    (( rtc & 0x80 )) && rtc_note="OSF SET, oscillator stopped" || rtc_note="OSF clear"
fi

thr=$(vcgencmd get_throttled 2>/dev/null); thr=${thr#throttled=}

last=$(TZ=UTC journalctl --list-boots --no-pager -q 2>/dev/null \
       | awk '$1 == "-1" { print $8, $9, "UTC" }')

case $prev in
clean)     verdict="previous boot shut down in order" ;;
same-boot) verdict="unit restarted within this boot, no reboot" ;;
first-run) verdict="first run, no shutdown marker yet" ;;
unclean)
    case $rsts_note in
    power-on) verdict="previous boot ended abruptly: power loss (power-on reset)" ;;
    watchdog) verdict="previous boot ended abruptly: hardware watchdog reset (a freeze?)" ;;
    *)        verdict="previous boot ended abruptly, cause unclear" ;;
    esac ;;
esac

echo "boot-reason: $verdict | get_rsts=0x$rsts ($rsts_note)" \
     "| rtc status=$rtc ($rtc_note) | throttled=$thr" \
     "| previous boot's last log ${last:-unknown}"
