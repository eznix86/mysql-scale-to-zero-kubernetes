# Laravel Cloud MySQL suspend, as observed

**In short.** These are notes from testing a hosted MySQL that advertises scale
to zero. It never actually went to sleep in 15 minutes of doing nothing, even
though it was configured to sleep after 60 seconds. This is kept as a reference
for what to check, and as a warning about health checks keeping a database
awake.

Notes from probing a free tier Laravel Cloud MySQL cluster in August 2026. This
is what motivated the rest of the repo.

## Cluster

From `cloud db-cluster:get`:

```
type              laravel_mysql_84       (Percona Server 8.4.7-7)
size              mysql-flex-512mb
storage           5 GB
region            ap-southeast-1
is_public         false
suspend_seconds   60
```

Single Deployment pod. No Galera, the wsrep variables are empty. ProxySQL sits
in front, in a `mysql-operator-system` namespace.

## Running queries non interactively

The REPL is not needed. `--code` works and is scriptable:

```bash
cloud tinker <env-id> --code='echo json_encode(DB::selectOne("select @@hostname"));' \
  --json --no-interaction
```

The last JSON line carries `output` and `exitCode`. Note that `exitCode` can
still be `null` while `status` is `command.running` even though `output` is
already complete.

## The pod is genuinely recreated

Hostnames observed across sessions: `db-66133-h-fc4vn`, then
`db-66133-h-w8vmh`. Same ReplicaSet prefix, different pod suffix. That is a
Deployment scaled from 0 to 1, not a container restart, since a restart keeps
the pod name.

Separately, `@@hostname` resolves the client host as `localhost:55201`, which
means a proxy sits inside the database pod network namespace. A sidecar cannot
be the wake path because it dies with the pod, so the wake must be handled
upstream by the operator's ProxySQL.

## It did not suspend during testing

Three idle windows with no application requests and no database connections:

| Idle | Uptime before | Uptime after | Pod changed |
| --- | --- | --- | --- |
| 180s | 618 | 798 | no |
| 180s | 838 | 1026 | no |
| 900s | 1366 | 2274 | no |

Uptime climbed by exactly the wall clock every time, at three to fifteen times
the configured 60s threshold.

## Something connects during idle

Over the clean 908 second window, with zero traffic from the test:

```
Connections       85 -> 98    13 connections, roughly one per 70s
Aborted_connects  48 -> 57    9 of those 13 never completed a handshake
```

An aborted connect is a socket that opened and closed without finishing the
MySQL handshake, which is the signature of a TCP health probe.

## What this does not prove

Two explanations fit and the data does not separate them.

1. Probes reset the idle timer. Weakened by the numbers: at roughly one probe
   per 70s there are gaps wider than the 60s threshold, so the timer had
   opportunities to fire.
2. Suspension is not active on this cluster at all, and `suspend_seconds` is
   reported from configuration without being enforced. The environment used for
   testing had `deploymentIds: []`, `currentDeploymentId: null` and
   `databaseSchemaId: null`, so the application had never been deployed and the
   database was not linked to the environment. A controller keyed on environment
   state would have nothing to act on.

Cold start was never measured, because suspension was never observed. The
260ms to 337ms connect times seen after an idle window are a fresh ProxySQL
backend connection, not a pod cold start.

## Corrections to earlier assumptions

`Threads_created` stayed at 2 throughout. It is not evidence that nothing polls
the database, because the thread cache reuses threads. `Connections` is the
counter that shows arrivals.
