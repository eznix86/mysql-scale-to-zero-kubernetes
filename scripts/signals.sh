#!/usr/bin/env bash
# Show which ProxySQL counters move under which stimulus. Run with the MySQL
# Deployment scaled to zero. Used to choose the wake signal.
set -uo pipefail
KUBECTL="${KUBECTL:-kubectl}"
kz() { $KUBECTL -n mysqlzero "$@"; }
padmin() { kz exec deploy/client -- mysql -h proxysql -P6032 -uradmin -pradmin -N -B -e "$1" 2>/dev/null; }

show() {
  printf '%-18s sessions=%s client_created=%s server_created=%s server_aborted=%s\n' "$1" \
    "$(padmin "select count(*) from stats_mysql_processlist;")" \
    "$(padmin "select Variable_Value from stats_mysql_global where Variable_Name='Client_Connections_created';")" \
    "$(padmin "select Variable_Value from stats_mysql_global where Variable_Name='Server_Connections_created';")" \
    "$(padmin "select Variable_Value from stats_mysql_global where Variable_Name='Server_Connections_aborted';")"
}

show "baseline"
kz exec deploy/client -- bash -c 'exec 3<>/dev/tcp/proxysql/6033 && exec 3<&-' 2>/dev/null
show "after tcp knock"
kz exec deploy/client -- timeout 8 mysql -h proxysql -P6033 -uapp -papp -N -B -e "select 1" >/dev/null 2>&1 &
sleep 3
show "real client"
wait 2>/dev/null
