"""PMB checklists against a throwaway local Postgres. Run: python3 supabase/tests/checklists/test_rules.py"""
import os, shutil, subprocess, tempfile, uuid, json
import psycopg
HERE = os.path.dirname(os.path.abspath(__file__)); ROOT = os.path.dirname(os.path.dirname(os.path.dirname(HERE))); BIN = "/usr/lib/postgresql/16/bin"

class DB:
    def __init__(self):
        self.dir = tempfile.mkdtemp(prefix="pmbpg"); shutil.chown(self.dir, "postgres")
        self.run = lambda *a: subprocess.run(["su", "postgres", "-c", " ".join(a)], check=True, capture_output=True)
        self.run(f"{BIN}/initdb -D {self.dir}/data -A trust")
        self.run(f"{BIN}/pg_ctl -D {self.dir}/data -o \"-k {self.dir} -c listen_addresses=''\" -l {self.dir}/log -w start")
        self.con = psycopg.connect(f"host={self.dir} user=postgres dbname=postgres", autocommit=True)
        self.con.execute(open(os.path.join(HERE, "stub.sql")).read())
        self.migration = open(os.path.join(ROOT, "supabase/migrations/018_checklists.sql")).read()
        self.con.execute(self.migration)
        self.people = {}
        for key, role in [("ann","owner"),("ben","owner"),("mary","manager"),("desk","staff"),("cash","cashier"),("cook","cook"),("drive","driver"),("stranger",None)]:
            uid = self.people[key] = str(uuid.uuid4())
            self.q("insert into auth.users values (%s,%s)", uid, key + "@x.test")
            if role: self.q("insert into pmb.staff(user_id,full_name,role) values (%s,%s,%s)", uid, key.title(), role)
    def q(self, sql, *p):
        c = self.con.execute(sql, p); return c.fetchall() if c.description else c.rowcount
    def one(self, sql, *p): return self.q(sql, *p)[0][0]
    def as_(self, who, sql, p=()):
        with self.con.transaction():
            self.con.execute("select set_config('test.uid', %s, true)", (self.people.get(who, ""),))
            self.con.execute("set local role " + ("authenticated" if who else "anon"))
            c = self.con.execute(sql, p); return c.fetchall() if c.description else c.rowcount
    def rpc(self, who, fn, *args):
        return self.as_(who, f"select pmb.{fn}({', '.join(['%s'] * len(args))})", args)[0][0]
    def now(self, iso): self.con.execute(f"create or replace function pmb.ck_now() returns timestamptz language sql stable as $$ select '{iso}'::timestamptz $$")
    def close(self):
        self.con.close(); self.run(f"{BIN}/pg_ctl -D {self.dir}/data -m immediate stop"); shutil.rmtree(self.dir)

fails = 0
def ok(name, cond, extra=""):
    global fails
    if not cond: fails += 1
    print("ok  " if cond else "FAIL", name, "" if cond else str(extra)[:200])
def refused(name, fn, words):
    try: fn(); ok(name, False, "was allowed")
    except Exception as e: ok(name, words.lower() in str(e).lower(), e)

db = DB(); db.now("2027-01-04T06:00:00Z")
P = lambda c, d: [str(x) for x in db.q("select * from pmb.ck_period(%s,%s)", c, d)[0]]
ok("Saturday is a working day", P("daily", "2027-01-09") == ["2027-01-09", "2027-01-09", "2027-01-11"])
ok("Sunday is not", db.q("select * from pmb.ck_period('daily','2027-01-10')") == [])
ok("weekly is due Friday, signed Saturday at the earliest", P("weekly", "2027-01-04")[1] == "2027-01-08", P("weekly", "2027-01-04"))
before = db.one("select count(*) from pmb.ck_items"); db.con.execute(db.migration); db.now("2027-01-04T06:00:00Z")
ok("safe to run again; starter lists load once", before == db.one("select count(*) from pmb.ck_items") == 57)
ok("nothing before a start date", db.one("select pmb.ck_open_all('2027-01-04')") == 0)
db.rpc("ann", "ck_set_start", "2027-01-04")

def lists(who): return db.rpc(who, "ck_today")["lists"]
def daily(who): return [l for l in lists(who) if l["cycle"] == "daily"][0]
ok("every role gets its own lists", all(daily(w)["entries"] for w in ["ann","mary","desk","cash","cook","drive"]))
ok("a cook sees only cook items", {e["role"] for l in lists("cook") for e in l["entries"]} == {"Cook"})
refused("strangers are refused", lambda: db.rpc("stranger", "ck_today"), "not allowed")
refused("anon is refused", lambda: db.as_(None, "select pmb.ck_today()"), "permission denied")
for t in ["ck_lists", "ck_entries", "ck_items"]:
    refused(f"no direct read of {t}", lambda: db.as_("ann", f"select * from pmb.{t}"), "permission denied")

def mark(who, e, m, reason=None, proof=None): return db.rpc(who, "ck_mark", e, m, reason, proof)
def finish(who):
    l = daily(who)
    for e in l["entries"]: mark(who, e["id"], "done", proof="ref 1")
    db.rpc(who, "ck_submit", l["id"]); return l["id"]
C = daily("cook")["entries"][0]["id"]
refused("not someone else's item", lambda: mark("desk", C, "done"), "not yours")
refused("partly needs a reason", lambda: mark("cook", C, "partly", " "), "reason")
cash = [e for e in daily("cash")["entries"] if e["needs_proof"]][0]["id"]
refused("money needs proof", lambda: mark("cash", cash, "done"), "proof")
L = finish("cook")
refused("no change once sent", lambda: mark("cook", C, "done"), "already sent")
refused("not your own signature", lambda: db.rpc("cook", "ck_decide", L, True, None), "your own")
refused("front desk cannot sign the cook", lambda: db.rpc("desk", "ck_decide", L, True, None), "do not check")
ok("the manager sees it to sign", [x["id"] for x in db.rpc("mary", "ck_queue")["to_sign"]] == [L])
ok("an owner is not asked to sign the cook", L not in [x["id"] for x in db.rpc("ann", "ck_queue")["to_sign"]])
db.rpc("mary", "ck_decide", L, True, None)
ok("signed", db.one("select state from pmb.ck_lists where id=%s", L) == "signed")
M = finish("mary")
ok("owners sign the manager", M in [x["id"] for x in db.rpc("ben", "ck_queue")["to_sign"]])
db.rpc("ben", "ck_decide", M, True, None)
A = finish("ann")
refused("an owner cannot sign their own while there is another", lambda: db.rpc("ann", "ck_decide", A, True, None), "your own")
db.rpc("ben", "ck_decide", A, True, None)
K = finish("cash")
ok("owners see the cashier's list waiting, as the manager does", all(K in [x["id"] for x in db.rpc(w, "ck_queue")["to_sign"]] for w in ["mary","ann","ben"]))
db.rpc("ben", "ck_decide", K, True, None)
db.now("2027-01-06T06:00:00Z")
q = db.rpc("mary", "ck_queue"); ok("the manager sees what her team missed", "Drive" in [x["name"] for x in q["missed"]], q)
ok("front desk has nothing to check", db.rpc("desk", "ck_queue") == {"to_sign": [], "missed": [], "friday": [], "waiting_fix": []})
refused("only an owner removes items", lambda: db.rpc("mary", "ck_item_retire", db.one("select id from pmb.ck_items limit 1"), "x"), "owner")
s = db.rpc("cook", "ck_suggest", "cook", "weekly", "Sharpen knives", False); db.rpc("ann", "ck_item_decide", s, True)
ok("an approved suggestion joins the open list", any(e["label"] == "Sharpen knives" for l in lists("cook") for e in l["entries"]))
refused("browser cannot ask for the morning list", lambda: db.as_("ann", "select pmb.ck_digest('2027-01-06')"), "permission denied")
d = db.one("select pmb.ck_digest('2027-01-06')")
ok("each person with something due is in the morning list", {"Desk", "Drive", "Mary"} <= {r["name"] for r in d}, [r["name"] for r in d])
ok("owners hear what was missed", any(m["name"] == "Drive" for r in d if r["name"] == "Ann" for m in r["missed"]))
db.q("update pmb.staff set active=false where user_id=%s", db.people["drive"])
d = db.one("select pmb.ck_digest('2027-01-06')")
ok("someone who left is not emailed or chased", "Drive" not in {r["name"] for r in d} and not any(m["name"] == "Drive" for r in d for m in r["missed"]))
ok("someone who left is off the Not sent list", "Drive" not in [x["name"] for x in db.rpc("mary", "ck_queue")["missed"]])
ok("the manager takes over an empty role", any(e["role"] == "Driver" for e in daily("mary")["entries"]) or daily("mary")["state"] != "open")
db.close()
print("\nall passed" if not fails else f"\n{fails} FAILED"); raise SystemExit(1 if fails else 0)
