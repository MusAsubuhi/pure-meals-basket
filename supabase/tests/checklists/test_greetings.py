"""PMB greetings against a throwaway local Postgres. Run: python3 supabase/tests/checklists/test_greetings.py"""
import os, json
src = open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "test_rules.py")).read()
exec(src.split('db = DB(); db.now')[0])
db = DB(); sql = open(os.path.join(ROOT, "supabase/migrations/020_greetings.sql")).read(); db.con.execute(sql)
db.now("2027-03-01T06:00:00Z")
ok("nothing eight days ahead", db.one("select pmb.greet_draft('2027-02-28')") == 0)
ok("one draft, once", db.one("select pmb.greet_draft('2027-03-01')") == 1 and db.one("select pmb.greet_draft('2027-03-01')") == 0)
db.rpc("ann", "ck_set_start", "2027-03-01"); db.one("select pmb.greet_draft('2027-03-01')"); db.one("select pmb.greet_draft('2027-03-02')")
tasks = db.q("select l.user_id::text from pmb.ck_entries e join pmb.ck_lists l on l.id=e.list_id where e.once_ref like 'greet:%%'")
ok("one task, on the front desk's weekly list", tasks == [(db.people["desk"],)], tasks)
g = db.rpc("desk", "greet_list")["drafts"][0]
refused("a cook cannot see greetings", lambda: db.rpc("cook", "greet_list"), "not allowed")
refused("anon cannot either", lambda: db.as_(None, "select pmb.greet_list()"), "permission denied")
refused("no direct reads", lambda: db.as_("ann", "select * from pmb.greet_contacts"), "permission denied")
db.rpc("desk", "greet_save", g["id"], g["subject"], "Dear {name}", "Hello")
refused("only an owner approves", lambda: db.rpc("desk", "greet_approve", g["id"]), "only an owner")
db.rpc("ann", "greet_approve", g["id"])
db.rpc("desk", "greet_save", g["id"], "Changed", "Dear {name}", "Hello")
ok("changed words lose the approval", db.rpc("ann", "greet_list")["drafts"][0]["approved"] is False)
refused("agreement must be recorded", lambda: db.rpc("desk", "greet_add_contact", "Amina", "a@x.com", " "), "agreed")
refused("a real address", lambda: db.rpc("desk", "greet_add_contact", "Amina", "nope", "told us"), "email")
db.rpc("desk", "greet_add_contact", "Amina", " A@X.com ", "Asked at collection, 4 Jan")
tok = db.one("select token from pmb.greet_contacts")
ok("anyone with the link can stop", db.as_(None, "select pmb.greet_unsubscribe(%s)", (tok,))[0][0] is True)
ok("and is no longer listed", db.rpc("desk", "greet_list")["contacts"] == [])
refused("the office cannot put them back", lambda: db.rpc("desk", "greet_add_contact", "Amina", "a@x.com", "again"), "stop")
db.con.execute(sql); db.now("2027-03-01T06:00:00Z"); ok("safe to run twice", db.one("select count(*) from pmb.greet_days") == 16)
refused("never on election day", lambda: db.rpc("ann", "greet_set_day", "Easter", "2027-03-26", "2027-08-10"), "election")
ok("the service role can read what it needs", db.q("select has_table_privilege('service_role','pmb.greet_sends','insert'), has_table_privilege('service_role','pmb.greetings','update')")[0] == (True, True))
# ---- review fixes ----
db.now("2027-03-01T06:00:00Z")
def d(): return [x for x in db.rpc("ann", "greet_list")["drafts"] if x["id"] == g["id"]][0]
# I6: removing someone must not kill the unsubscribe link already in their inbox
db.rpc("desk", "greet_add_contact", "Ben", "b@x.com", "told us")
bid, btok = db.q("select id, token from pmb.greet_contacts where email='b@x.com'")[0]
db.rpc("desk", "greet_remove_contact", bid)
ok("removed people leave the list", db.rpc("desk", "greet_list")["contacts"] == [])
ok("but their link still works", db.as_(None, "select pmb.greet_unsubscribe(%s)", (btok,))[0][0] is True)
db.rpc("desk", "greet_add_contact", "Cara", "c@x.com", "told us")
cid, ctok = db.q("select id, token from pmb.greet_contacts where email='c@x.com'")[0]
db.rpc("desk", "greet_remove_contact", cid); db.rpc("desk", "greet_add_contact", "Cara", "c@x.com", "asked again")
ok("re-adding keeps the same link", db.one("select token from pmb.greet_contacts where email='c@x.com'") == ctok and len(db.rpc("desk", "greet_list")["contacts"]) == 1)
# lost edits
seen = {k: d()[k] for k in ("subject", "body", "whatsapp")}
db.rpc("desk", "greet_save", g["id"], "Newer", seen["body"], seen["whatsapp"])
refused("an old screen cannot overwrite newer words", lambda: db.as_("ann", "select pmb.greet_save(%s,%s,%s,%s,%s::jsonb)", (g["id"], "Old", "Old", "Old", json.dumps(seen))), "changed the wording")
db.as_("ann", "select pmb.greet_save(%s,%s,%s,%s,%s::jsonb)", (g["id"], "Newest", "Dear {name}", "Hello", json.dumps({"subject": "Newer", "body": seen["body"].replace(chr(10), chr(13)+chr(10)), "whatsapp": seen["whatsapp"]})))
ok("the words just read can be saved", d()["subject"] == "Newest")
# minor: a manager who is shown the menu may use it
ok("a manager can write greetings", db.rpc("mary", "greet_list")["owner"] is False)
# I8: too late in the day
db.now("2027-03-08T14:45:00Z")
refused("approval after the last run is refused", lambda: db.rpc("ann", "greet_approve", g["id"]), "too late")
db.now("2027-03-08T14:30:00Z"); db.rpc("ann", "greet_approve", g["id"])
# claim: only the approved words, sent in the request body
ok("changed words are not claimed", db.one("select pmb.greet_claim(%s,%s,%s)", g["id"], "Newest", "other") is False)
ok("a very long body is claimed", db.one("select pmb.greet_claim(%s,%s,%s)", g["id"], "Newest", "Dear {name}") is True)
ok("the service role may claim", db.one("select has_function_privilege('service_role','pmb.greet_claim(uuid,text,text)','execute')"))
refused("staff may not", lambda: db.as_("desk", "select pmb.greet_claim(%s,'a','b')", (g["id"],)), "permission denied")
# I5: a daily share of the email plan, and whoever is left over goes the next day
due = lambda day: [str(r[0]) for r in db.q("select id from pmb.greet_due(%s)", day)]
ok("due on the day", due("2027-03-08") == [g["id"]])
ok("a started greeting carries over", due("2027-03-10") == [g["id"]] and due("2027-03-11") == [])
ok("a full day's share", db.one("select pmb.greet_quota('2027-03-08')") == 150)
db.q("insert into pmb.greet_sends(greeting_id,email,status,at) select %s, n||'@y.com', 'sent', '2027-03-08T06:00:00Z' from generate_series(1,149) n", g["id"])
ok("counts what went today", db.one("select pmb.greet_quota('2027-03-08')") == 1 and db.one("select pmb.greet_quota('2027-03-09')") == 150)
for i in range(3): db.rpc("desk", "greet_add_contact", f"P{i}", f"p{i}@x.com", "told us")
wait = lambda n: [r[0] for r in db.q("select email from pmb.greet_waiting(%s,%s)", g["id"], n)]
ok("only those still waiting", wait(10) == ["c@x.com", "p0@x.com", "p1@x.com", "p2@x.com"] and wait(2) == ["c@x.com", "p0@x.com"], wait(10))
db.one("select pmb.greet_finish(%s)", g["id"])
ok("not finished while someone waits", db.one("select status from pmb.greetings where id=%s", g["id"]) == "sending")
db.q("insert into pmb.greet_sends(greeting_id,email,status) values (%s,'c@x.com','failed'),(%s,'p0@x.com','unsure'),(%s,'p1@x.com','sent'),(%s,'p2@x.com','sent')", *[g["id"]] * 4)
db.one("select pmb.greet_finish(%s)", g["id"])
ok("a bad address does not hold it open", db.one("select status from pmb.greetings where id=%s", g["id"]) == "sent")
ok("and the card says who was missed", d()["missed"] == ["c@x.com", "p0@x.com"], d().get("missed"))
db.close()
print("\nall passed" if not fails else f"\n{fails} FAILED"); raise SystemExit(1 if fails else 0)
