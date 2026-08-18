#!/usr/bin/env bash
KUBECTL=/opt/homebrew/bin/kubectl
kz() { $KUBECTL --context kind-mysql-zero -n mysqlzero "$@"; }
now_ms() { perl -MTime::HiRes=time -e 'printf "%.0f\n", time()*1000'; }
CYCLES="${1:-5}"

# root SQL against the mysql service directly
rsql() { kz exec deploy/client -- mysql -h mysql -P3306 -uroot -prootpw --connect-timeout=10 -N -B -e "$1" 2>/dev/null; }
psql_() { kz exec deploy/client -- mysql -h proxysql -P6032 -uradmin -pradmin -N -B -e "$1" 2>/dev/null; }

wait_up() { kz rollout status deploy/mysql --timeout=300s >/dev/null 2>&1; for i in $(seq 1 60); do rsql "select 1" >/dev/null 2>&1 && return 0; sleep 1; done; return 1; }

echo "=== finer wake resolution: 100ms retry spacing ==="
psql_ "SET mysql-connect_retries_delay=100; SET mysql-connect_retries_on_failure=600; LOAD MYSQL VARIABLES TO RUNTIME;" >/dev/null

echo "=== ensure mysql up ==="
kz scale deploy/mysql --replicas=1 >/dev/null 2>&1
wait_up || { echo "mysql never came up"; exit 1; }

echo "=== build dataset (~1M rows, ~220MB vs 128M buffer pool) ==="
rsql "CREATE DATABASE IF NOT EXISTS bench;"
EXISTING=$(rsql "select count(*) from bench.t" 2>/dev/null || echo 0)
if [ "${EXISTING:-0}" -lt 900000 ]; then
  rsql "DROP TABLE IF EXISTS bench.t;
        CREATE TABLE bench.t (id BIGINT AUTO_INCREMENT PRIMARY KEY, pad CHAR(200) NOT NULL, n INT NOT NULL, KEY idx_n (n)) ENGINE=InnoDB;
        INSERT INTO bench.t (pad,n) VALUES (REPEAT('x',200), 1);"
  for i in $(seq 1 20); do
    rsql "INSERT INTO bench.t (pad,n) SELECT pad, FLOOR(RAND()*1000) FROM bench.t;" >/dev/null 2>&1
  done
fi
ROWS=$(rsql "select count(*) from bench.t")
SIZE=$(rsql "select round((data_length+index_length)/1024/1024) from information_schema.tables where table_schema='bench' and table_name='t'")
echo "rows=$ROWS size=${SIZE}MB buffer_pool=$(rsql "select @@innodb_buffer_pool_size/1024/1024")MB"

dirty_it() {
  rsql "SET GLOBAL innodb_max_dirty_pages_pct=90;" >/dev/null 2>&1
  for j in 1 2 3 4 5 6; do
    OFF=$(( (RANDOM % 900) * 1000 + 1 ))
    rsql "UPDATE bench.t SET n = FLOOR(RAND()*1000) WHERE id BETWEEN $OFF AND $OFF+40000;" >/dev/null 2>&1
  done
  rsql "select variable_value from performance_schema.global_status where variable_name='Innodb_buffer_pool_pages_dirty';"
}

sleep_arm_A() {
  rsql "SET GLOBAL innodb_buffer_pool_dump_at_shutdown=OFF; SET GLOBAL innodb_fast_shutdown=1;" >/dev/null 2>&1
  kz exec deploy/mysql -- rm -f /var/lib/mysql/ib_buffer_pool >/dev/null 2>&1
  kz scale deploy/mysql --replicas=0 >/dev/null 2>&1
  kz wait --for=delete pod -l app=mysql --timeout=300s >/dev/null 2>&1
}

sleep_arm_B() {
  local t0 t1
  t0=$(now_ms)
  rsql "SET GLOBAL innodb_max_dirty_pages_pct=0;" >/dev/null 2>&1
  for i in $(seq 1 60); do
    D=$(rsql "select variable_value from performance_schema.global_status where variable_name='Innodb_buffer_pool_pages_dirty';")
    [ "${D:-9999}" -lt 50 ] && break
    sleep 1
  done
  rsql "SET GLOBAL innodb_buffer_pool_dump_at_shutdown=ON; SET GLOBAL innodb_fast_shutdown=0;" >/dev/null 2>&1
  t1=$(now_ms)
  PREFLUSH_MS=$((t1-t0))
  kz scale deploy/mysql --replicas=0 >/dev/null 2>&1
  kz wait --for=delete pod -l app=mysql --timeout=300s >/dev/null 2>&1
}

measure_wake() {
  local out
  out=$(mktemp)
  kz exec deploy/client -- bash -c 'S=$(date +%s%3N); mysql -h proxysql -P6033 -uapp -papp --connect-timeout=180 -N -B -e "select @@hostname" >/dev/null 2>&1; RC=$?; E=$(date +%s%3N); echo "$((E-S)) $RC"' > "$out" 2>/dev/null &
  local cpid=$!
  sleep 1
  kz scale deploy/mysql --replicas=1 >/dev/null 2>&1
  wait $cpid
  cat "$out"; rm -f "$out"
}

log_markers() {
  kz logs deploy/mysql --tail=400 2>/dev/null | grep -oE "(Starting crash recovery|Applying a batch|Buffer pool\(s\) load completed|ready for connections)" | sort -u | tr '\n' ';'
}

echo
echo "arm cycle dirty_pages preflush_ms cold_start_ms rc markers"
for ARM in A B; do
  for c in $(seq 1 "$CYCLES"); do
    wait_up || { echo "$ARM $c FAILED-UP"; continue; }
    DP=$(dirty_it)
    PREFLUSH_MS=0
    if [ "$ARM" = "A" ]; then sleep_arm_A; else sleep_arm_B; fi
    R=$(measure_wake)
    MS=$(echo "$R" | awk '{print $1}')
    RC=$(echo "$R" | awk '{print $2}')
    COLD=$((MS - 1000))
    wait_up
    M=$(log_markers)
    echo "$ARM $c ${DP:-?} $PREFLUSH_MS $COLD ${RC:-?} $M"
  done
done
echo "DONE"
