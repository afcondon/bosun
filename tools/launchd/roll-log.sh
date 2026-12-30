#!/bin/sh
# Roll a log that launchd holds open for a job (StandardOutPath).
#
#   roll-log.sh [FILE] [BOUND_MB]
#
# FILE defaults to the root supervisor's log,
# ~/Library/Logs/bosun-router/supervise.log; BOUND_MB to 20. When FILE is
# larger than the bound it is copied, compressed, to FILE.1.gz (replacing the
# previous one) and then truncated in place. Otherwise nothing happens.
#
# Why in place: launchd opens the file and never reopens it, so a rename (what
# newsyslog does) leaves the job writing into the renamed file until it is
# restarted. launchd opens it with O_APPEND, so after a truncate the next
# write lands at the new end. Lines written between the copy and the truncate
# are lost: a fraction of a second.
#
# NOT for the per-service logs (/tmp/bosun-apply-*.log): the shell opens those
# with `>`, without O_APPEND, and a service would go on writing at its old
# offset into a sparse file.
#
# Run hourly by the LaunchAgent net.hylograph.bosun-log-roll (the plist beside
# this file). Needs no root. Written 2026-12-30, after the Mini's log reached
# 421 MB unseen.
set -u
file="${1:-$HOME/Library/Logs/bosun-router/supervise.log}"
bound_mb="${2:-20}"

[ -f "$file" ] || exit 0
size=$(wc -c < "$file" | tr -d ' ')
[ "$size" -gt $((bound_mb * 1024 * 1024)) ] || exit 0

if ! gzip -c "$file" > "$file.1.gz.part"; then
  rm -f "$file.1.gz.part"
  echo "roll-log: could not copy $file; left as it is" >&2
  exit 1
fi
mv -f "$file.1.gz.part" "$file.1.gz"
: > "$file"
echo "roll-log: $(date '+%Y-%m-%d %H:%M:%S') rolled $size bytes to $file.1.gz" >> "$file"
