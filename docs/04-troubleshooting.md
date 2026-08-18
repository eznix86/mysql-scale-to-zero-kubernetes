# Troubleshooting

## ERROR 2002, 9001 or 9002 from the client

ProxySQL gave up before the backend was ready. The fix is `connect_retries_delay`,
which must exceed your backend start time. See `docs/03-proxysql-hold.md` for the
measurements, including why `connect_timeout_server_max` is not the hold budget
it appears to be.

Two values are capped and silently rejected if you exceed them. Always read them
back after setting.

| Variable | Maximum |
| --- | --- |
| `mysql-connect_retries_on_failure` | 10 |
| `mysql-shun_on_failures` | 10000000 |

```sql
select variable_name, variable_value from global_variables
where variable_name like 'mysql-connect_retr%'
   or variable_name like 'mysql-shun%';
```

## The client hangs for the full timeout and the controller never fires

Check the backend status:

```sql
select hostgroup, srv_host, status, ConnOK, ConnERR from stats_mysql_connection_pool;
```

`SHUNNED` means ProxySQL has stopped attempting the backend. Every backend
derived counter freezes, and the waiting client sits until
`connect_timeout_server_max` expires. Keep `mysql-shun_on_failures` effectively
disabled, and have the controller force the backend back online after wake:

```sql
UPDATE mysql_servers SET status='ONLINE';
LOAD MYSQL SERVERS TO RUNTIME;
```

Do this only once `readyReplicas >= 1`. Clearing the shun while mysqld is still
booting just shuns it again.

## Authentication fails through ProxySQL

MySQL 8.4 ships `mysql_native_password` disabled. Enable it in `my.cnf` with
`mysql_native_password=ON` and create users with
`IDENTIFIED WITH mysql_native_password`.

## performance_schema.accounts is empty

`performance_schema_accounts_size` defaults to 0 on some builds. Without it you
cannot attribute connections to a user, which makes it impossible to tell what
is connecting during an idle window. Set `performance_schema_accounts_size=100`.

## Is anything actually connecting

Do not use `Threads_created`. The thread cache reuses threads, so it stays flat
even under steady connection traffic. Use `Connections`, which is cumulative,
and `Aborted_connects`, which counts connections that never completed the
handshake. A high aborted ratio is the signature of TCP probes.

```sql
select variable_name, variable_value from performance_schema.global_status
where variable_name in ('Connections','Aborted_connects','Threads_connected','Uptime');
```
