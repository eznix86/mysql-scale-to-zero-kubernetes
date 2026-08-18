# How it works

Read this first. No commands here, just the idea.

## The problem

You want your database off when nobody uses it, so you stop paying for it.

But if you just turn MySQL off, your app breaks. It tries to connect, there is
nothing there, and it gets an error straight away. There is no chance to start
the database first.

## The fix: a doorman

Put something in front of MySQL that never turns off. We use ProxySQL.

Your app connects to ProxySQL. It never connects to MySQL directly.

Here is the useful part. ProxySQL checks the username and password **by
itself**, from its own list. It does not need MySQL to be running to let your
app in. It only needs MySQL when your app sends an actual query.

So this happens:

```
app connects to ProxySQL          MySQL is off, nobody minds
app sends a query                 now ProxySQL needs MySQL
ProxySQL waits and keeps trying   <- these few seconds are the whole trick
controller starts MySQL
MySQL is ready
ProxySQL sends the query          app gets its answer
```

Your app never sees an error. It just waits a bit.

## The three pieces

| Piece | Job | Turns off? |
| --- | --- | --- |
| MySQL | stores your data | yes, this is the point |
| ProxySQL | the doorman, holds the app while MySQL starts | no |
| controller | watches, decides when to sleep and wake | no |

The controller is a small program, about 150 lines. It asks ProxySQL two
questions, four times a second:

- Is anybody using the database right now?
- Is anybody waiting for it?

## Going to sleep

1. Nobody has used the database for 30 seconds.
2. The controller tells ProxySQL to stop sending new work to MySQL.
3. It waits for any queries still running to finish.
4. It turns MySQL off.

The disk is not deleted. Your data is still there. Only the running program
stops.

## Waking up

1. Someone connects and sends a query.
2. ProxySQL starts trying to reach MySQL, and keeps the app waiting.
3. The controller sees somebody waiting, and turns MySQL on.
4. When MySQL is ready, the controller tells ProxySQL to use it again.
5. ProxySQL sends the waiting query through.

## The tricky part

Most systems have health checks. These are little programs that connect to your
database every few seconds just to see if it is alive.

If the controller counted those as real users, the database would **never**
sleep. This is a real bug we found in a hosted service. See
`docs/07-laravel-cloud.md`.

So the controller does not count connections. It counts **logged in sessions**.

A health check usually opens a connection and closes it, without logging in.
That never becomes a session, so the controller ignores it. A real app logs in
with a username and password, so it does become a session, and the controller
wakes the database.

You can test this yourself with `scripts/bench.sh`. It opens three empty
connections and checks the database stayed asleep.

## What this costs you

The first query after a sleep is slow. About 4 seconds with the simple setup,
about 40 seconds with the operator.

Every query after that is normal speed, around 20 milliseconds, until it goes to
sleep again.

So this is a good fit for a database that is quiet most of the day. It is a bad
fit for one that gets a request every minute, because you would pay the wake up
cost over and over.
