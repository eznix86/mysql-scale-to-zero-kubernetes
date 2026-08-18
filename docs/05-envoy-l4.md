# A third arm: Envoy instead of ProxySQL

**In short.** For MySQL, this does **not** pay off. Envoy as a plain TCP proxy
works, but it is no faster than ProxySQL, it has a worse worst case, and it
loses the ability to ignore health check probes. Use `raw/` unless you have a
specific reason not to.

This arm exists because the same swap **is** worth it for PostgreSQL. The
comparison is the interesting part.

## Measured

Same cluster, same MySQL image, same idle timeout, same benchmark.

| Arm | Samples (ms) | Median | Worst | Success |
| --- | --- | --- | --- | --- |
| raw, ProxySQL | 4031, 4033, 4244, 14046, 14159 | **4244** | 14159 | 5/5 |
| envoy, L4 | 4341, 5295, 5686, 5795, 6244, 6375, 6656, 10708, 12831, 30958 | 6310 | **30958** | 10/10 |

Both always worked. Envoy is slower in the middle and much worse at the tail.

## Why this differs from PostgreSQL

In the PostgreSQL repo the same swap cut the median from 4589ms to 3251ms and
tightened the spread from 4.2s to 15.1s down to 2.2s to 4.4s.

The difference is where the time goes. MySQL takes longer and more variably to
start than Postgres, so backend startup dominates the total and the proxy layer
barely matters. Making the proxy better cannot fix a slow, variable backend.

The practical rule: the faster your database starts, the more the proxy choice
matters.

## What it costs

A bare TCP connection wakes the database. Measured, with the database asleep,
three bare TCP connects to the Envoy listener:

```
probe immunity (3 TCP knocks while asleep): woke on a knock: FAIL
```

ProxySQL authenticates the client itself, so a probe never becomes a session and
never wakes anything. Envoy at L4 sees only bytes and cannot tell the
difference.

So this arm is slower **and** less selective. That is the whole finding.

## What it is good for

Two things.

**Simplicity.** The whole hold behaviour is one field:

```yaml
max_connect_attempts: 60
```

Envoy's default is 1. There is no `connect_retries_delay` to guess at, no value
silently capped at 10, and no shunning to work around. If you found
`docs/03-proxysql-hold.md` frustrating, this arm has none of it.

**A cleaner idle signal.** The controller reads everything from Envoy's admin
endpoint and needs no MySQL driver at all. Because health probes and the
controller talk to MySQL directly, they never pass through Envoy, so Envoy's
counters see only real application traffic.

| Signal | Meaning |
| --- | --- |
| `tcp.mysql_tcp.downstream_cx_total` | a client arrived |
| `listener.0.0.0.0_3306.downstream_cx_active` | clients connected now |
| `cluster.mysql_cluster.upstream_cx_connect_fail` | something wants a backend that is not there |

## Install

```bash
kubectl apply -f envoy/
kubectl -n mysqlzero-envoy rollout status deploy/mysql
kubectl -n mysqlzero-envoy rollout status deploy/envoy

kubectl -n mysqlzero-envoy create configmap sleep-controller-src \
  --from-file=controller.py=controller/controller-envoy.py
kubectl apply -f controller/manifest-envoy.yaml
```

```bash
scripts/bench.sh envoy 5
```
