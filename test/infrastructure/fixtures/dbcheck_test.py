"""B-47: opscenter-dbcheck's routing and actions, run by dbcheck_test.exs.

Loads the script as a module and replaces its MySQL and Redis access with
fakes. Exit code 0 means every check passed.
"""
import io
import json
import sys
import threading
import types
import urllib.error
import urllib.request
from importlib.machinery import SourceFileLoader

dbc = SourceFileLoader("dbcheck", sys.argv[1]).load_module()
failures = []


def check(name, cond):
    if not cond:
        failures.append(name)


# --- routing: the mesh listener never acts --------------------------------
check("mesh GET primary", dbc.route("GET", "/mysql/primary", False) == ("primary", "mysql"))
check("mesh OPTIONS primary", dbc.route("OPTIONS", "/redis/primary", False) == ("primary", "redis"))
check("mesh health", dbc.route("GET", "/health", False) == ("health",))
for path in ("/mysql/promote", "/redis/failover"):
    check("mesh POST %s refused" % path, dbc.route("POST", path, False) == ("not_found",))
    check("loopback GET %s is not an action" % path, dbc.route("GET", path, True) == ("not_found",))
check("mesh sentinel refused", dbc.route("GET", "/redis/sentinel", False) == ("not_found",))
check("loopback sentinel", dbc.route("GET", "/redis/sentinel", True) == ("sentinel",))
check("loopback promote", dbc.route("POST", "/mysql/promote", True) == ("promote",))
check("loopback failover", dbc.route("POST", "/redis/failover", True) == ("failover",))

# --- RESP arrays (SENTINEL get-master-addr-by-name) -----------------------
reply = dbc.read_reply(io.BytesIO(b"*2\r\n$8\r\n10.0.0.2\r\n$4\r\n6380\r\n"))
check("array reply", reply == ["10.0.0.2", "6380"])
check("null array", dbc.read_reply(io.BytesIO(b"*-1\r\n")) is None)


# --- promote: only an ONLINE secondary with weight > 0 ----------------------
def fake_mysql(rows, calls):
    def q(cfg, sql, timeout=5):
        calls.append(sql)
        if sql == dbc.MYSQL_SQL:
            return types.SimpleNamespace(returncode=0, stdout="\t".join(rows) + "\n", stderr="")
        return types.SimpleNamespace(returncode=0, stdout="", stderr="")
    return q


cases = [
    (["ONLINE", "SECONDARY", "3", "3", "1", "0", "50", "10.0.0.1:33061,10.0.0.2:33061,10.0.0.3:33061"], 200, "promoted", True),
    (["ONLINE", "SECONDARY", "3", "3", "1", "0", "0", "a:1,b:1,c:1"], 409, "weight_zero", False),
    (["RECOVERING", "SECONDARY", "2", "3", "1", "0", "50", "10.0.0.1:33061,10.0.0.2:33061,10.0.0.3:33061"], 409, "not_online", False),
    (["ONLINE", "PRIMARY", "3", "3", "0", "0", "50", "10.0.0.1:33061,10.0.0.2:33061,10.0.0.3:33061"], 200, "unchanged", False),
]
for rows, code, word, acted in cases:
    calls = []
    dbc.mysql_query = fake_mysql(rows, calls)
    got_code, body = dbc.mysql_promote({})
    check("promote %s code" % rows[:2] + [rows[6]].__repr__(), got_code == code)
    check("promote %s says %s" % (rows[:2], word), word in json.dumps(body))
    did = any("group_replication_set_as_primary" in c for c in calls)
    check("promote %s acted=%s" % (rows[:2], acted), did == acted)

# --- configured members from the seeds -------------------------------------
dbc.mysql_query = fake_mysql(["ONLINE", "SECONDARY", "2", "2", "1", "0", "50", "a:1,b:1,c:1"], [])
check("configured members from seeds", dbc.mysql_facts({})["configured_members"] == 3)
dbc.mysql_query = fake_mysql(["ONLINE", "SECONDARY", "2", "2", "1", "0", "50"], [])
check("old 7-field output still parses", dbc.mysql_facts({})["configured_members"] == 0)

# --- Sentinel ---------------------------------------------------------------
sent = []


def fake_redis(quorum_error=None, failover_error=None):
    def call(host, port, auth, *command):
        sent.append((host, port, auth, command))
        if command[:2] == ("SENTINEL", "get-master-addr-by-name"):
            return ["10.0.0.1", "6380"]
        if command[:2] == ("SENTINEL", "CKQUORUM"):
            if quorum_error:
                raise RuntimeError(quorum_error)
            return "OK 3 usable Sentinels. Quorum and failover authorization can be reached"
        if command[:2] == ("SENTINEL", "replicas"):
            return [["name", "10.0.0.2:6380"], ["name", "10.0.0.3:6380"]]
        if command[:2] == ("SENTINEL", "FAILOVER"):
            if failover_error:
                raise RuntimeError(failover_error)
            return "OK"
        raise AssertionError(command)
    return call


rcfg = {"sentinel_host": "10.0.0.1", "sentinel_port": 26379, "master_name": "opscenter",
        "password": "pw"}
dbc.redis_call = fake_redis()
facts = dbc.sentinel_facts(rcfg)
check("sentinel ok", facts["ok"] and facts["master"] == "10.0.0.1:6380" and facts["ckquorum_ok"])
check("sentinel knows two replicas", facts["known_replicas"] == 2)
check("sentinel auth is the password", sent[0][2] == ["pw"] and sent[0][0] == "10.0.0.1")

dbc.redis_call = fake_redis(quorum_error="NOQUORUM 1 usable Sentinels")
facts = dbc.sentinel_facts(rcfg)
check("no quorum is not ok", not facts["ok"] and "NOQUORUM" in facts["ckquorum"])

dbc.redis_call = fake_redis()
check("failover ok", dbc.redis_failover(rcfg) == (200, {"result": "failover_started"}))
check("failover names the master", sent[-1][3] == ("SENTINEL", "FAILOVER", "opscenter"))
dbc.redis_call = fake_redis(failover_error="INPROG Failover already in progress")
code, body = dbc.redis_failover(rcfg)
check("failover refused", code == 409 and "INPROG" in body["detail"])

# --- over HTTP: POST on the mesh listener is a 404, on loopback it acts -----
dbc.CONFIG.clear()
dbc.CONFIG.update({"redis": rcfg, "mysql": {}})
dbc.redis_call = fake_redis()
mesh = dbc.serve("127.0.0.1", 0, dbc.Handler)
local = dbc.serve("127.0.0.1", 0, dbc.LoopbackHandler)
for srv in (mesh, local):
    threading.Thread(target=srv.serve_forever, daemon=True).start()


def post(srv, path):
    req = urllib.request.Request("http://127.0.0.1:%d%s" % (srv.server_address[1], path), method="POST", data=b"")
    try:
        with urllib.request.urlopen(req, timeout=5) as r:
            return r.status
    except urllib.error.HTTPError as e:
        return e.code


before = len(sent)
check("mesh POST failover is 404", post(mesh, "/redis/failover") == 404)
check("mesh POST did nothing", len(sent) == before)
check("loopback POST failover is 200", post(local, "/redis/failover") == 200)

# --- listeners: a wildcard listen keeps only the read-only one --------------
l = dbc.listeners({"listen": "10.0.0.1", "port": 8011})
check("mesh + loopback", [(a, h.loopback) for a, h in l] == [("127.0.0.1", True), ("10.0.0.1", False)])
for wild in ("0.0.0.0", "::", ""):
    l = dbc.listeners({"listen": wild, "port": 8011})
    check("wildcard %r: one read-only listener" % wild, [(a, h.loopback) for a, h in l] == [(wild, False)])
l = dbc.listeners({"listen": "127.0.0.1", "port": 8011})
check("loopback only", [(a, h.loopback) for a, h in l] == [("127.0.0.1", True)])

if failures:
    print("FAILED: " + "; ".join(failures))
    sys.exit(1)
print("ok")
