#!/bin/bash
# What the app and the machine are doing while a test's first launch settles: launch-samples.sh <folder>.
# Only the first minute or so: sampling pauses the app for moments at a time.
set -u
mkdir -p "$1"
for _ in $(seq 1 1200); do
  pid=$(pgrep -f 'CoreSimulator/Devices/.*/TaipeiBus\.app/TaipeiBus' | head -1)
  [ -n "$pid" ] && break
  sleep 1
done
[ -n "${pid:-}" ] || exit 0
for i in $(seq -w 1 16); do
  { date -u +%H:%M:%S; top -l 2 -s 1 -n 14 -o cpu -stats pid,command,cpu,th,mem | tail -26; } > "$1/$i-machine.txt" 2>&1
  sample "$pid" 1 -mayDie -file "$1/$i-app.txt" > /dev/null 2>&1 || break
  sleep 3
done
