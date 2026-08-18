#!/usr/bin/env bash
KUBECTL=/opt/homebrew/bin/kubectl
kz() { $KUBECTL --context kind-mysql-zero -n mysqlzero "$@"; }
now_ms() { perl -MTime::HiRes=time -e 'printf "%.0f\n", time()*1000'; }
rsql() { kz exec deploy/client -- mysql -h mysql -P3306 -uroot -prootpw --connect-timeout=10 -N -B -e "$1" 2>/dev/null; }
wait_up() { for i in $(seq 1 90); do rsql "select 1" >/dev/null 2>&1 && return 0; sleep 1; done; return 1; }

echo "=== tighten readiness probe: period 10s -> 1s ==="
kz patch deploy/mysql --type=json -p '[
  {"op":"replace","path":"/spec/template/spec/containers/0/readinessProbe/initialDelaySeconds","value":1},
  {"op":"replace","path":"/spec/template/spec/containers/0/readinessProbe/periodSeconds","value":1},
  {"op":"add","path":"/spec/template/spec/containers/0/readinessProbe/failureThreshold","value":60},
  {"op":"add","path":"/spec/template/spec/containers/0/readinessProbe/timeoutSeconds","value":2}
]' >/dev/null 2>&1
kz rollout status deploy/mysql --timeout=300s >/dev/null 2>&1
wait_up || { echo "no mysql"; exit 1; }
kz get deploy/mysql -o jsonpath='{.spec.template.spec.containers[0].readinessProbe}'; echo

echo
echo "cycle dirty_pages cold_start_ms rc"
for c in $(seq 1 5); do
  wait_up
  rsql "SET GLOBAL innodb_max_dirty_pages_pct=90;" >/dev/null 2>&1
  for j in 1 2 3 4 5 6; do
    OFF=$(( (RANDOM % 900) * 1000 + 1 ))
    rsql "UPDATE bench.t SET n = FLOOR(RAND()*1000) WHERE id BETWEEN $OFF AND $OFF+40000;" >/dev/null 2>&1
  done
  DP=$(rsql "select variable_value from performance_schema.global_status where variable_name='Innodb_buffer_pool_pages_dirty';")
  kz scale deploy/mysql --replicas=0 >/dev/null 2>&1
  kz wait --for=delete pod -l app=mysql --timeout=300s >/dev/null 2>&1
  OUT=$(mktemp)
  kz exec deploy/client -- bash -c 'S=$(date +%s%3N); mysql -h proxysql -P6033 -uapp -papp --connect-timeout=180 -N -B -e "select @@hostname" >/dev/null 2>&1; RC=$?; E=$(date +%s%3N); echo "$((E-S)) $RC"' > "$OUT" 2>/dev/null &
  CPID=$!
  sleep 1
  kz scale deploy/mysql --replicas=1 >/dev/null 2>&1
  wait $CPID
  MS=$(awk '{print $1}' "$OUT"); RC=$(awk '{print $2}' "$OUT"); rm -f "$OUT"
  echo "$c ${DP:-?} $((MS-1000)) ${RC:-?}"
done
echo "DONE"
