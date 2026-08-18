# Raw Deployment vs Percona operator

**In short.** The simple setup (`raw/`) wakes up in about 4 seconds. The
operator setup wakes up in about 40 seconds, but gives you backups and room to
grow. Both refuse to wake up for health checks. Pick `raw/` unless you need the
extra features.

Same cluster, same controller, same wake signal, same ProxySQL version, same
MySQL image (`percona/percona-server:8.4.10-10.1`). The only difference is who
owns the pod lifecycle.

Reproduce with `scripts/bench.sh raw` and `scripts/bench.sh operator`.

## Cold start, client visible

| Arm | Samples (ms) | Median | Success |
| --- | --- | --- | --- |
| raw | 4031, 4033, 4244, 14046, 14159 | 4244 | 5/5 |
| operator | 40039, 40048 (79065 on first run) | 40044 | 3/3 |

Roughly a 10x difference. Both arms passed probe immunity, staying asleep
through three bare TCP connections.

## Where the operator time goes

| Phase | Raw | Operator |
| --- | --- | --- |
| sleep to pod gone | under 1s | 2416, 2964, 2966 ms |
| resume to backend ready | about 2s | 36368, 36472, 37680 ms |

The resume figure is strikingly consistent, which suggests a fixed sequence
rather than variable work. The operator reconciles the custom resource, rebuilds
the StatefulSet, runs its init container and bootstrap, and only then reports
ready.

## What each arm gives you

| | Raw Deployment | Operator |
| --- | --- | --- |
| Cold start | about 4s | about 40s |
| Pod identity | new name each wake | stable, `mysql-mysql-0` |
| Volume | PVC, survives | PVC, survives |
| Backups and PITR | none | built in |
| Failover, replication | none | built in |
| Lines you maintain | one Deployment | one custom resource |

## Recommendation

Use the raw arm when wake latency is the point, for example per tenant
databases that idle most of the day. Use the operator when the data matters
more than the wake, and treat 40s as the cost of the features. A 40s wait is
survivable behind a queue or a background job, and is not survivable on a web
request.

## Operator specific friction

Things that cost time getting the operator arm working, all of them silent or
unclear at first.

- `clusterType: async` with Orchestrator disabled leaves the single node in
  `super_read_only`, so you cannot even create a user. Use
  `clusterType: group-replication`, which is self managing and what Percona's
  own chart defaults to.
- `updateStrategy: SmartUpdate` is the default and is rejected when Orchestrator
  is disabled. Set `RollingUpdate`.
- `spec.mysql.image` is required, there is no default.
- `spec.toolkit` has no `enabled` field, unlike `backup`, `pmm` and
  `orchestrator`. Passing one fails strict decoding.
- The operator only creates headless Services. ProxySQL needs a stable ClusterIP
  so a paused backend refuses the connection instead of failing DNS resolution.
  `operator/proxysql.yaml` adds one.
- `spec.pause` keeps the PVC, which is the whole point.
