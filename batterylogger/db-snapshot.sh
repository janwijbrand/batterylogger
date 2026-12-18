#!/bin/bash
# db-snapshot.sh — write a consistent copy of battery.db to stdout, gzipped.
#
# Meant for pulling a backup from another machine over SSH, as the forced
# command of a key that can do nothing else. Its line in ~/.ssh/authorized_keys:
#
#   restrict,from="<puller's address>",command="/home/<user>/batterylogger/db-snapshot.sh" ssh-ed25519 AAAA... <comment>
#
# and the puller runs:  ssh -i <key> <user>@<host> > battery-YYYY-MM-DD.db.gz
#
# Never copy battery.db as a file: it is in WAL mode and the logger writes every
# 15 s, so a file copy misses what is still in the WAL and can catch a torn
# page. SQLite's online backup API reads one consistent snapshot, WAL included,
# without stopping the logger. The copy is a standalone file (journal_mode
# DELETE), so it needs no -wal/-shm next to it.
#
# The snapshot is staged in tmpfs while it fits there easily, otherwise on the
# SD card, and is deleted afterwards. Everything runs at the lowest CPU and I/O
# priority. Exit 0 only on success. On failure: non-zero exit, one stderr line.
set -uo pipefail

DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
DB="$DIR/battery.db"

fail() { echo "db-snapshot: $*" >&2; exit 1; }

renice -n 19 -p $$ >/dev/null 2>&1
ionice -c 3 -p $$ >/dev/null 2>&1

[[ -r $DB ]] || fail "cannot read $DB"

# Stage in RAM (tmpfs) only while the DB is small next to the free memory.
# It grows ~17 MB a month, so this flips to the SD card by itself some day.
need_kb=$(( ($(stat -c %s "$DB") + $(stat -c %s "$DB-wal" 2>/dev/null || echo 0)) / 1024 ))
mem_kb=$(awk '/^MemAvailable:/ { print $2 }' /proc/meminfo)
shm_kb=$(df -Pk /dev/shm 2>/dev/null | awk 'NR == 2 { print $4 }')
if (( need_kb * 3 < ${mem_kb:-0} && need_kb * 2 < ${shm_kb:-0} )); then
    stage=/dev/shm
else
    stage=/var/tmp
fi

tmp=$(mktemp "$stage/battery-snapshot.XXXXXX") || fail "cannot create a temp file in $stage"
trap 'rm -f "$tmp" "$tmp-journal"' EXIT

python3 - "$DB" "$tmp" <<'EOF' || exit 1
import sqlite3, sys, urllib.parse
src_path, dst_path = sys.argv[1], sys.argv[2]
try:
    src = sqlite3.connect("file:" + urllib.parse.quote(src_path) + "?mode=ro", uri=True)
    dst = sqlite3.connect(dst_path)
    src.backup(dst)                          # one step = one read transaction = one snapshot
    dst.execute("PRAGMA journal_mode=DELETE")
    if dst.execute("SELECT count(*) FROM samples").fetchone()[0] == 0:
        raise RuntimeError("snapshot has no samples")
    dst.close()
    src.close()
except Exception as e:
    print(f"db-snapshot: backup failed: {e}", file=sys.stderr)
    sys.exit(1)
EOF

gzip -1 -c "$tmp" 2>/dev/null || fail "gzip failed (or the reader went away)"
