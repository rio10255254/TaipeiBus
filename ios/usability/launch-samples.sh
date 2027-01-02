#!/bin/bash
# What the app and the machine are doing whenever a test stands still: launch-samples.sh <folder> <test log>.
# A test writes a line or more a second. Once its log has not grown for eight seconds the app's own
# threads are sampled: sampling pauses the app for moments at a time, so it is left alone otherwise.
set -u
mkdir -p "$1"
taken=0
while [ "$taken" -lt 24 ]; do
  sleep 4
  grep -q "^\*\* TEST" "$2" 2>/dev/null && exit 0
  [ -f "$2" ] && grep -q "Test Case .* started" "$2" 2>/dev/null || continue
  quiet=$(( $(date +%s) - $(stat -f %m "$2") ))
  [ "$quiet" -ge 8 ] || continue
  taken=$((taken + 1)); name="$1/$(date -u +%H%M%S)"
  { echo "The test log has stood still for $quiet s:"; tail -2 "$2"; top -l 2 -s 1 -n 14 -o cpu -stats pid,command,cpu,th,mem | tail -26; } > "$name-machine.txt" 2>&1
  pid=$(pgrep -f 'CoreSimulator/Devices/.*/TaipeiBus\.app/TaipeiBus' | head -1)
  [ -n "$pid" ] && sample "$pid" 1 -mayDie -file "$name-app.txt" > /dev/null 2>&1
done
