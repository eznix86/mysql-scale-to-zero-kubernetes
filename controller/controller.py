import json, os, ssl, time, urllib.request
import pymysql

NS      = os.environ.get("NAMESPACE", "mysqlzero-raw")
TARGET  = os.environ.get("TARGET", "mysql")
# deployment: patch spec.replicas 0/1 on an apps/v1 Deployment
# cr:         patch spec.pause true/false on a Percona custom resource
SCALER  = os.environ.get("SCALER", "deployment")
CR_GROUP   = os.environ.get("CR_GROUP", "ps.percona.com")
CR_VERSION = os.environ.get("CR_VERSION", "v1")
CR_PLURAL  = os.environ.get("CR_PLURAL", "perconaservermysqls")
IDLE    = float(os.environ.get("IDLE_SECONDS", "30"))
POLL    = float(os.environ.get("POLL_MS", "250")) / 1000.0
SETTLE  = float(os.environ.get("SETTLE_SECONDS", "2"))
DRAIN   = float(os.environ.get("DRAIN_DEADLINE_SECONDS", "15"))
READY_DEADLINE = float(os.environ.get("READY_DEADLINE_SECONDS", "120"))
PHOST   = os.environ.get("PROXYSQL_HOST", "proxysql")
PPORT   = int(os.environ.get("PROXYSQL_ADMIN_PORT", "6032"))
PUSER   = os.environ.get("PROXYSQL_ADMIN_USER", "radmin")
PPASS   = os.environ.get("PROXYSQL_ADMIN_PASS", "radmin")
# Retry spacing buys hold duration at the cost of wake granularity.
# 100ms holds a client for about 8s, enough for a raw pod start.
# 5000ms holds for about 120s, which an operator resume needs.
RETRIES_DELAY_MS = os.environ.get("RETRIES_DELAY_MS", "100")
CONNECT_TIMEOUT_SERVER_MS = os.environ.get("CONNECT_TIMEOUT_SERVER_MS", "1000")

def log(m):
    print("[%s] %s" % (time.strftime("%H:%M:%S"), m), flush=True)

_SA = "/var/run/secrets/kubernetes.io/serviceaccount"
TOKEN = open(_SA + "/token").read().strip()
KCTX  = ssl.create_default_context(cafile=_SA + "/ca.crt")
KHOST = os.environ["KUBERNETES_SERVICE_HOST"]
KPORT = os.environ["KUBERNETES_SERVICE_PORT"]
DEP_PATH   = "/apis/apps/v1/namespaces/%s/deployments/%s" % (NS, TARGET)
SCALE_PATH = DEP_PATH + "/scale"
CR_PATH    = "/apis/%s/%s/namespaces/%s/%s/%s" % (CR_GROUP, CR_VERSION, NS, CR_PLURAL, TARGET)

def k8s(method, path, body=None):
    data = json.dumps(body).encode() if body is not None else None
    h = {"Authorization": "Bearer " + TOKEN, "Accept": "application/json"}
    if body is not None:
        h["Content-Type"] = "application/merge-patch+json"
    req = urllib.request.Request("https://%s:%s%s" % (KHOST, KPORT, path),
                                 data=data, headers=h, method=method)
    with urllib.request.urlopen(req, context=KCTX, timeout=10) as r:
        return json.load(r)

def is_awake():
    """Desired state of the backend, as recorded on the k8s object."""
    if SCALER == "cr":
        return not k8s("GET", CR_PATH).get("spec", {}).get("pause", False)
    return k8s("GET", SCALE_PATH)["spec"].get("replicas", 0) > 0

def is_ready():
    """Backend is actually serving, not merely desired."""
    if SCALER == "cr":
        st = k8s("GET", CR_PATH).get("status", {})
        if (st.get("mysql", {}).get("ready", 0) or 0) >= 1:
            return True
        return st.get("state") == "ready"
    return (k8s("GET", DEP_PATH).get("status", {}).get("readyReplicas", 0) or 0) >= 1

def set_awake(on):
    if SCALER == "cr":
        k8s("PATCH", CR_PATH, {"spec": {"pause": not on}})
    else:
        k8s("PATCH", SCALE_PATH, {"spec": {"replicas": 1 if on else 0}})

def admin():
    return pymysql.connect(host=PHOST, port=PPORT, user=PUSER, password=PPASS,
                           autocommit=True, connect_timeout=5,
                           read_timeout=10, write_timeout=10)

def q(c, sql):
    with c.cursor() as cur:
        cur.execute(sql)
        try:
            return cur.fetchall()
        except Exception:
            return []

def sessions(c):
    """Authenticated frontend sessions. TCP probes never appear here."""
    return int(q(c, "select count(*) from stats_mysql_processlist")[0][0])

def pool(c):
    r = q(c, "select IFNULL(sum(Queries),0), IFNULL(sum(ConnUsed),0) from stats_mysql_connection_pool")
    return (int(r[0][0]), int(r[0][1])) if r else (0, 0)

def set_backend(c, status):
    q(c, "UPDATE mysql_servers SET status='%s'" % status)
    q(c, "LOAD MYSQL SERVERS TO RUNTIME")

def set_monitor(c, on):
    q(c, "SET mysql-monitor_enabled=%s" % ("true" if on else "false"))
    q(c, "LOAD MYSQL VARIABLES TO RUNTIME")

def tune(c):
    # connect_retries_on_failure caps at 10 and shun_on_failures at
    # 10000000. Larger values are silently rejected.
    for v in ("mysql-connect_retries_delay=" + RETRIES_DELAY_MS,
              "mysql-connect_retries_on_failure=10",
              "mysql-connect_timeout_server=" + CONNECT_TIMEOUT_SERVER_MS,
              "mysql-connect_timeout_server_max=300000",
              "mysql-shun_on_failures=10000000",
              "mysql-shun_recovery_time_sec=1"):
        q(c, "SET " + v)
    q(c, "LOAD MYSQL VARIABLES TO RUNTIME")
    log("proxysql tuned: retries_delay=%sms connect_timeout_server=%sms" % (RETRIES_DELAY_MS, CONNECT_TIMEOUT_SERVER_MS))

def do_sleep(c):
    t0 = time.time()
    set_backend(c, "OFFLINE_SOFT")
    while time.time() - t0 < DRAIN:
        if pool(c)[1] == 0:
            break
        time.sleep(0.25)
    set_monitor(c, False)
    set_backend(c, "ONLINE")
    set_awake(False)
    log("ASLEEP (drained in %dms)" % int((time.time() - t0) * 1000))

def do_wake(c):
    t0 = time.time()
    set_awake(True)
    deadline = time.time() + READY_DEADLINE
    while time.time() < deadline:
        if is_ready():
            break
        time.sleep(0.1)
    t_ready = time.time()
    set_backend(c, "ONLINE")      # clears SHUNNED, only once backend can actually accept
    set_monitor(c, True)
    log("AWAKE (pod ready %dms, total %dms)" % (
        int((t_ready - t0) * 1000), int((time.time() - t0) * 1000)))

def main():
    state = "AWAKE" if is_awake() else "ASLEEP"
    log("start scaler=%s target=%s/%s state=%s idle=%.0fs poll=%.0fms wake_signal=stats_mysql_processlist"
        % (SCALER, NS, TARGET, state, IDLE, POLL * 1000))
    c = None
    last_q = None
    last_activity = time.time()
    while True:
        try:
            if c is None:
                c = admin()
                tune(c)
                last_q = pool(c)[0]
                last_activity = time.time()
            n = sessions(c)
            queries, connused = pool(c)
            if state == "AWAKE":
                if n > 0 or connused > 0 or queries != last_q:
                    last_activity = time.time()
                if time.time() - last_activity >= IDLE:
                    do_sleep(c)
                    state = "ASLEEP"
                    time.sleep(SETTLE)
                    queries = pool(c)[0]
            else:
                if n > 0:
                    log("session detected (%d) -> waking" % n)
                    do_wake(c)
                    state = "AWAKE"
                    last_activity = time.time()
                    queries = pool(c)[0]
            last_q = queries
        except Exception as e:
            log("error: %r" % (e,))
            try:
                c.close()
            except Exception:
                pass
            c = None
            time.sleep(1)
        time.sleep(POLL)

main()
