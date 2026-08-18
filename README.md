# Scale MySQL to Zero

Your MySQL shuts down when nobody is using it. It starts again by itself when
someone connects. You pay nothing while it sleeps.

Your app does not break. The first query after a sleep just takes a few seconds
longer.

# Requirements

- Percona
- ProxySQL

You also need a Kubernetes cluster and `kubectl`. If you do not have a cluster,
`kind.yaml` here makes one on your laptop.

## Pick one

There are two setups in this repo. Both do the same thing. Pick by how long you
can wait for the first query.

| | `raw/` | `operator/` |
| --- | --- | --- |
| Wake up time | about 4 seconds | about 40 seconds |
| Backups | you handle them | built in |
| Copies of the database | one | can grow later |
| Setup | 3 commands | 5 commands |

**Not sure? Use `raw/`.** It is simpler and much faster to wake up. Move to
`operator/` later if you need real backups.

Use `operator/` if the data really matters, and if 40 seconds is acceptable. It
is fine for a background job. It is too slow for someone waiting on a web page.

Full numbers are in `docs/02-comparison.md`.

## How it works, in short

Three pieces:

1. **MySQL** is the database. This is the part that shuts down.
2. **ProxySQL** sits in front of MySQL, like a doorman. It never shuts down.
3. **The controller** is a small program that watches and decides.

Your app talks to ProxySQL, never to MySQL directly. ProxySQL can accept a
connection even while MySQL is off. That gives the controller a few seconds to
start MySQL before the app notices.

`docs/01-how-it-works.md` explains it properly, in plain words.

## Try it, raw

```bash
kind create cluster --config kind.yaml

kubectl apply -f raw/
kubectl -n mysqlzero-raw rollout status deploy/mysql
kubectl -n mysqlzero-raw rollout status deploy/proxysql

kubectl -n mysqlzero-raw create configmap sleep-controller-src \
  --from-file=controller.py=controller/controller.py
kubectl apply -f controller/manifest-raw.yaml
```

Wait 30 seconds. Then check that MySQL went away:

```bash
kubectl -n mysqlzero-raw get pods
```

No `mysql` pod means it is asleep. Now wake it by connecting:

```bash
kubectl -n mysqlzero-raw exec deploy/client -- \
  mysql -h proxysql -P6033 -uapp -papp -e "select @@hostname"
```

It takes a few seconds and then prints a pod name. The database woke up for you.

## Try it, operator

```bash
helm repo add percona https://percona.github.io/percona-helm-charts/
helm install ps-operator percona/ps-operator \
  --namespace mysqlzero-operator --create-namespace --wait

kubectl apply -f operator/
kubectl -n mysqlzero-operator wait --for=jsonpath='{.status.state}'=ready \
  ps/mysql --timeout=10m
```

The operator does not make a user for your app, so make one now. The password
below comes from a secret the operator created for you:

```bash
ROOT=$(kubectl -n mysqlzero-operator get secret mysql-secrets \
  -o jsonpath='{.data.root}' | base64 -d)

kubectl -n mysqlzero-operator exec mysql-mysql-0 -c mysql -- \
  mysql -uroot -p"$ROOT" -e "
    CREATE DATABASE IF NOT EXISTS appdb;
    CREATE USER IF NOT EXISTS 'app'@'%' IDENTIFIED WITH mysql_native_password BY 'app';
    GRANT ALL ON appdb.* TO 'app'@'%';
    GRANT PROCESS ON *.* TO 'app'@'%';"
```

Then start the controller:

```bash
kubectl -n mysqlzero-operator create configmap sleep-controller-src \
  --from-file=controller.py=controller/controller.py
kubectl apply -f controller/manifest-operator.yaml
```

## Check it really works

```bash
scripts/bench.sh raw 5
scripts/bench.sh operator 3
```

This waits for the database to sleep, times a real connection, and then opens
three empty connections to prove that health checks do not wake it up.

## Before you use this for real

The files here contain **example passwords**. They are fine for trying this out
on your laptop. Change them before you put this anywhere that matters.

| File | What to change |
| --- | --- |
| `raw/mysql.yaml` | `MYSQL_ROOT_PASSWORD`, `MYSQL_PASSWORD`, and the same password in the `01-users.sql` block |
| `raw/proxysql.yaml` | `admin_credentials`, `monitor_password`, and the `app` user password |
| `operator/proxysql.yaml` | `admin_credentials` and the `app` user password |

The `app` password has to match in two places, the database and ProxySQL. If
they do not match, your app cannot log in.

For a real setup, do not keep passwords in files at all. Put them in a
Kubernetes Secret, or use a tool like Sealed Secrets or External Secrets.

Two more things this repo does not do, because it is a research repo and not a
product:

- No TLS. Traffic between your app and ProxySQL is not encrypted.
- No backups in the `raw/` arm. If you need backups, use `operator/`.

## Settings you may want to change

All of these live in `controller/manifest-raw.yaml` or
`controller/manifest-operator.yaml`.

| Setting | Default | What it does |
| --- | --- | --- |
| `IDLE_SECONDS` | `30` | How long with no users before it sleeps |
| `RETRIES_DELAY_MS` | `2000` raw, `5000` operator | How long ProxySQL waits between tries. **Read the warning below.** |
| `READY_DEADLINE_SECONDS` | `120` raw, `300` operator | How long to wait for the database to start |

**Warning about `RETRIES_DELAY_MS`.** This one setting decides whether waking up
works at all. It must be **bigger than the time your database needs to start**.
If it is too small, waking up fails at random, which is much harder to notice
than failing every time. If you change your database or your machine, test it
again with `scripts/bench.sh`. The measurements are in `docs/03-proxysql-hold.md`.

## If something goes wrong

`docs/04-troubleshooting.md` lists the errors you are likely to hit and what each
one means.

## Docs

Read them in order. The numbers are the reading order, not importance.

| File | What is inside |
| --- | --- |
| `docs/01-how-it-works.md` | The idea, in plain words. Start here. |
| `docs/02-comparison.md` | raw versus operator, with numbers, so you can choose |
| `docs/03-proxysql-hold.md` | The one setting that decides if waking up works |
| `docs/04-troubleshooting.md` | Errors you may hit, and what each one means |
| `docs/05-envoy-l4.md` | The Envoy arm, and why it does not pay off here |
| `docs/05-wake-signal.md` | How we avoid waking up for health checks |
| `docs/06-cold-start.md` | What makes starting fast or slow |
| `docs/07-laravel-cloud.md` | Notes from a hosted setup, for reference |

## References

- Percona Server for MySQL, https://github.com/percona/percona-server
- Percona operator for MySQL, https://github.com/percona/percona-server-mysql-operator
- Percona Helm charts, https://github.com/percona/percona-helm-charts
- ProxySQL, https://github.com/sysown/proxysql
- Envoy TCP proxy, https://www.envoyproxy.io/docs/envoy/latest/configuration/listeners/network_filters/tcp_proxy_filter
- ProxySQL admin tables, https://proxysql.com/documentation/stats-statistics/
- kind, https://github.com/kubernetes-sigs/kind
