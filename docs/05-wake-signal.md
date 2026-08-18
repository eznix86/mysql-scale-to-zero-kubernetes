# Choosing the wake signal

**In short.** The controller has to tell a real user apart from a health check.
If it gets this wrong, either the database never sleeps, or it sleeps and never
wakes up.

The answer is to count **logged in sessions**, not connections. Health checks
open a connection but never log in, so they do not count.

The controller has to answer one question: is a real client waiting? Get this
wrong and either the database never sleeps, or it sleeps and never wakes.

## Measured behaviour

MySQL Deployment at zero replicas. Counters read from the ProxySQL admin
interface on port 6032.

| Stimulus | `Client_Connections_created` | `Server_Connections_*` | `stats_mysql_processlist` |
| --- | --- | --- | --- |
| 30s idle, monitor running | no change | no change | 0 |
| bare TCP connect and close | +1 | no change | 0 |
| authenticated client with a query | +1 | +3 | 1 |

Reproduce with `scripts/signals.sh`.

## Why processlist

`stats_mysql_processlist` only contains sessions that completed MySQL
authentication. A TCP health check, a load balancer probe or a port scanner
opens a socket and closes it, which increments `Client_Connections_created` but
never produces a session row.

Using `Client_Connections_created` as the wake trigger means every health check
wakes the database, and if the same signal feeds idle detection, the database
never sleeps at all.

`Server_Connections_*` looks attractive because it only moves for clients that
genuinely need the backend. It is not usable: once ProxySQL shuns the backend it
stops attempting connections entirely and the counter freezes. Observed frozen
at 429 for 60 seconds while a client was actively waiting.

## Rule

Separate the health check signal from the idle detection signal. If a probe and
a real client are indistinguishable to the controller, the feature does not
work.
