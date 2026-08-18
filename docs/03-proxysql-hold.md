# How long ProxySQL holds a client

**In short.** When MySQL is off, ProxySQL keeps your app waiting instead of
failing. But it only waits for a limited time. One setting controls this:
`connect_retries_delay`. It must be **bigger than the time your database needs
to start**. If it is too small, waking up fails at random, not every time, which
makes it hard to spot.

The setting names are misleading. `connect_timeout_server_max` sounds like the
one to change. It is not.

This is the setting that decides whether scale to zero works at all, and it does
not behave the way the variable names suggest.

## The claim that is wrong

`mysql-connect_timeout_server_max` reads like a hold budget. It is not, at least
not on its own. With it set to 120000 the client still failed after 3.2s.

## Measured

Backend at zero replicas, confirmed, controller stopped. Time until the client
gives up.

| shun_on_failures | connect_retries_delay | connect_timeout_server | client waited | error |
| --- | --- | --- | --- | --- |
| 5 | 100ms | 1000ms | 3219ms | 2002 |
| 10000000 | 100ms | 1000ms | 8215ms | 2002 |
| 5 | 1000ms | 1000ms | 6147ms | 9002 |
| 10000000 | 1000ms | 1000ms | 3186ms | 2002 |
| 10000000 | 5000ms | 1000ms | 120391ms | 9001 |
| 10000000 | 1000ms | 10000ms | 120377ms | 9001 |
| 10000000 | 10000ms | 10000ms | 5347ms | 2002 |

The interaction is not monotonic and was not fully characterised.

## What works in practice

Make `connect_retries_delay` larger than the time the backend needs to start.

| Arm | Backend start | retries_delay | Result |
| --- | --- | --- | --- |
| raw | about 2s | 100ms | 1 of 3 succeeded |
| raw | about 2s | 200ms | 2 of 4 succeeded |
| raw | about 2s | 2000ms | 5 of 5 succeeded |
| operator | about 36s | 5000ms | 3 of 3 succeeded |

Too short a delay does not fail cleanly, it fails randomly, which is worse.

## The tradeoff

`connect_retries_delay` is both the hold lengthener and the wake granularity.
ProxySQL only notices the backend is back on its next retry, so a client that
arrives just after a retry waits a full extra cycle.

That is visible in the raw numbers at 2000ms: three cycles at about 4s and two
at about 14s. Same configuration, different arrival phase.

Pick the smallest delay that still reliably exceeds your backend start time.

## Error codes

| Code | Meaning |
| --- | --- |
| 2002 | ProxySQL stopped retrying the backend |
| 9001 | `connect_timeout_server_max` reached |
| 9002 | Max connect failure reaching the hostgroup |
