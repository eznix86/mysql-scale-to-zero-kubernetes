#!/usr/bin/env bash
# Cold start benchmark. Same harness for both arms.
#   scripts/bench.sh raw [cycles]
#   scripts/bench.sh operator [cycles]
set -uo pipefail
KUBECTL="${KUBECTL:-kubectl}"
ARM="${1:-raw}"
CYCLES="${2:-3}"
case "$ARM" in
  raw)      NS=mysqlzero-raw; DOOR=proxysql; PORT=6033 ;;
  operator) NS=mysqlzero-operator; DOOR=proxysql; PORT=6033 ;;
  envoy)    NS=mysqlzero-envoy; DOOR=envoy; PORT=3306 ;;
  *) echo "usage: $0 raw|operator|envoy [cycles]" >&2; exit 2 ;;
esac
kz() { $KUBECTL -n "$NS" "$@"; }
now_ms() { perl -MTime::HiRes=time -e 'printf "%.0f\n", time()*1000'; }

# Asleep means the pod is actually gone, not merely that we asked for it.
asleep() {
  if [ "$ARM" = "operator" ]; then
    [ "$(kz get pods -l app.kubernetes.io/component=database --no-headers 2>/dev/null | grep -c .)" = "0" ]
  else
    [ "$(kz get pods -l app=mysql --no-headers 2>/dev/null | grep -c .)" = "0" ]
  fi
}

hit() {
  kz exec deploy/client -- bash -c \
    "S=\$(date +%s%3N); R=\$(mysql -h $DOOR -P$PORT -uapp -papp --connect-timeout=300 -N -B -e 'select @@hostname' 2>/dev/null); E=\$(date +%s%3N); echo \"\$((E-S)) \${R:-FAILED}\"" 2>/dev/null
}

echo "arm=$ARM namespace=$NS cycles=$CYCLES"
echo "cycle  cold_start_ms  backend"
for c in $(seq 1 "$CYCLES"); do
  for i in $(seq 1 240); do asleep && break; sleep 2; done
  if ! asleep; then echo "  $c  NEVER_SLEPT"; continue; fi
  R=$(hit)
  printf "  %d      %9s  %s\n" "$c" "$(echo "$R" | awk '{print $1}')" "$(echo "$R" | awk '{print $2}')"
done

echo "probe immunity (3 TCP knocks while asleep):"
for i in $(seq 1 240); do asleep && break; sleep 2; done
for i in 1 2 3; do
  kz exec deploy/client -- bash -c "timeout 3 bash -c 'exec 3<>/dev/tcp/$DOOR/$PORT' && exec 3<&-" >/dev/null 2>&1 || echo "    knock failed"
  sleep 2
done
asleep && echo "  still asleep after 3 knocks: PASS" || echo "  woke on a knock: FAIL"
