# Cold start

**In short.** Starting MySQL was not the slow part. The slow part was
Kubernetes noticing that MySQL had started. Checking once per second instead of
once every ten seconds took the wake up time from 12 seconds down to 2.

Two things people usually suggest, a clean shutdown and saving the memory cache,
made no measurable difference here.

All numbers from a kind cluster on local-path storage, Percona 8.4.10-10,
128MB buffer pool, 1,048,576 row table at 134MB.

## Result

| Configuration | Cold start, median |
| --- | --- |
| readiness probe `periodSeconds: 10` | 12.3s |
| readiness probe `periodSeconds: 1` | 2.0s |
| end to end through the controller | 3.4s |
| warm connection | 20ms |

Samples at `periodSeconds: 1`: 2012, 1951, 1949, 15874, 1970 ms. One run in five
was a 15.9s outlier that is not explained.

End to end samples through the controller: 3015, 3477, 3755, 3236 ms.

## The readiness probe dominates

Service endpoints only include ready pods. ProxySQL reaches mysqld through a
ClusterIP Service, so `periodSeconds` gates when any traffic can flow no matter
how quickly mysqld booted. mysqld was ready in roughly 2s and then waited to be
noticed.

```yaml
readinessProbe:
  initialDelaySeconds: 1
  periodSeconds: 1
  timeoutSeconds: 2
  failureThreshold: 60
```

## What did not help

An A/B over 5 cycles per arm, `scripts/ab-coldstart.sh`:

```
arm A (fast_shutdown=1, no buffer pool dump):  12344 28462 11959 26985 11873
arm B (clean shutdown + buffer pool dump):     28677 12065 25988 14001 11895
```

No difference. Both arms are bimodal at roughly 12s and 27s, which is the 10s
probe period quantising the result.

`innodb_fast_shutdown=0` had no effect because there was nothing to fix.
`kubectl scale` sends SIGTERM and the entrypoint shuts mysqld down cleanly, and
`innodb_fast_shutdown=1` is also a clean shutdown. Not one of the 10 runs logged
`Starting crash recovery`. Crash recovery needs SIGKILL or
`innodb_fast_shutdown=2`.

Buffer pool dump and load was not tested fairly. The dataset at 134MB barely
exceeded the 128MB pool, so there was almost nothing to re-warm. Retest with a
dataset three to four times the pool size before drawing a conclusion.

## Order of impact

1. Readiness probe period. 12.3s to 2.0s.
2. `mysql-connect_retries_delay`. Decides whether wake works at all.
3. Buffer pool dump and load. Untested fairly.
4. `innodb_fast_shutdown`. No effect.
