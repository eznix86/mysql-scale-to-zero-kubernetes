"""Sleep controller driven entirely by Envoy's stats.

Both signals come from the proxy, which turns out to be the point. The
Kubernetes readiness probe and this controller both talk to MySQL directly,
so neither of them passes through Envoy, so neither shows up in these numbers.
Reading activity from MySQL instead means fighting roughly one transaction
per second of probe noise.
"""
import json, os, re, ssl, time, urllib.request

NS      = os.environ.get("NAMESPACE", "mysqlzero-envoy")
TARGET  = os.environ.get("TARGET", "mysql")
IDLE    = float(os.environ.get("IDLE_SECONDS", "30"))
POLL    = float(os.environ.get("POLL_MS", "250")) / 1000.0
SETTLE  = float(os.environ.get("SETTLE_SECONDS", "2"))
READY_DEADLINE = float(os.environ.get("READY_DEADLINE_SECONDS", "120"))
ENVOY_ADMIN = os.environ.get("ENVOY_ADMIN_URL", "http://envoy:9901")

def log(m):
    print("[%s] %s" % (time.strftime("%H:%M:%S"), m), flush=True)

_SA = "/var/run/secrets/kubernetes.io/serviceaccount"
TOKEN = open(_SA + "/token").read().strip()
KCTX  = ssl.create_default_context(cafile=_SA + "/ca.crt")
KHOST = os.environ["KUBERNETES_SERVICE_HOST"]
KPORT = os.environ["KUBERNETES_SERVICE_PORT"]
DEP   = "/apis/apps/v1/namespaces/%s/deployments/%s" % (NS, TARGET)

def k8s(method, path, body=None):
    data = json.dumps(body).encode() if body is not None else None
    h = {"Authorization": "Bearer " + TOKEN, "Accept": "application/json"}
    if body is not None:
        h["Content-Type"] = "application/merge-patch+json"
    req = urllib.request.Request("https://%s:%s%s" % (KHOST, KPORT, path),
                                 data=data, headers=h, method=method)
    with urllib.request.urlopen(req, context=KCTX, timeout=15) as r:
        return json.load(r)

def is_awake():
    return k8s("GET", DEP + "/scale")["spec"].get("replicas", 0) > 0

def is_ready():
    return (k8s("GET", DEP).get("status", {}).get("readyReplicas", 0) or 0) >= 1

def set_awake(on):
    k8s("PATCH", DEP + "/scale", {"spec": {"replicas": 1 if on else 0}})

def envoy_stats():
    """(clients_seen_total, clients_connected_now, upstream_connect_failures)"""
    try:
        with urllib.request.urlopen(ENVOY_ADMIN + "/stats", timeout=3) as r:
            body = r.read().decode()
    except Exception:
        return None
    def grab(pattern):
        return sum(int(m) for m in re.findall(pattern, body))
    return (
        grab(r"tcp\.mysql_tcp\.downstream_cx_total:\s*(\d+)"),
        grab(r"listener\.0\.0\.0\.0_5432\.downstream_cx_active:\s*(\d+)"),
        grab(r"cluster\.mysql_cluster\.upstream_cx_connect_fail:\s*(\d+)"),
    )

def main():
    state = "AWAKE" if is_awake() else "ASLEEP"
    log("start target=%s/%s state=%s idle=%.0fs poll=%.0fms signals=envoy"
        % (NS, TARGET, state, IDLE, POLL * 1000))
    last = envoy_stats()
    last_activity = time.time()
    while True:
        try:
            actual = "AWAKE" if is_awake() else "ASLEEP"
            if actual != state:
                log("state drift: controller=%s cluster=%s, adopting cluster" % (state, actual))
                state = actual
                last_activity = time.time()

            cur = envoy_stats()
            if cur is None:
                time.sleep(POLL)
                continue
            seen, active, fails = cur
            p_seen, p_active, p_fails = last if last else cur

            if state == "AWAKE":
                if seen != p_seen or active > 0:
                    last_activity = time.time()
                if time.time() - last_activity >= IDLE:
                    set_awake(False)
                    log("ASLEEP")
                    state = "ASLEEP"
                    time.sleep(SETTLE)
                    cur = envoy_stats() or cur
            else:
                # While the backend is down, any client arriving makes Envoy
                # retry and fail, so either counter moving means demand.
                if seen > p_seen or fails > p_fails:
                    t0 = time.time()
                    set_awake(True)
                    deadline = time.time() + READY_DEADLINE
                    while time.time() < deadline:
                        if is_ready():
                            break
                        time.sleep(0.05)
                    log("AWAKE (ready in %dms)" % int((time.time() - t0) * 1000))
                    state = "AWAKE"
                    last_activity = time.time()
                    time.sleep(SETTLE)
                    cur = envoy_stats() or cur
            last = cur
        except Exception as e:
            log("error: %r" % (e,))
            time.sleep(1)
        time.sleep(POLL)

main()
