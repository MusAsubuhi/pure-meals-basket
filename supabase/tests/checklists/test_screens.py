"""Click through the team screens at phone width against the real migration (local only).
Run: python3 supabase/tests/checklists/test_screens.py [screenshot-folder]"""
import os, sys, json, re, socket, threading, functools, http.server
from playwright.sync_api import sync_playwright, expect
from psycopg.types.json import Jsonb
src = open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "test_rules.py")).read()
exec(src.split("fails = 0")[0])
OUT = sys.argv[1] if len(sys.argv) > 1 else "/tmp/pmbshots"; os.makedirs(OUT, exist_ok=True)
db = DB(); db.now("2027-01-04T06:00:00Z")
lock = threading.Lock()

def call(source, req):
    who = source["context"].who
    with lock:
        try:
            fn, args = req["fn"], req["args"] or {}
            if fn == "my_role": return {"data": db.one("select role from pmb.staff where user_id=%s", db.people[who])}
            if not fn.startswith(("ck_", "greet_")): return {"data": [] if fn != "staff_dashboard" else {}}
            names = ", ".join(f"{k} => %s" for k in args)
            return {"data": json.loads(json.dumps(db.as_(who, f"select pmb.{fn}({names})", [Jsonb(v) if isinstance(v, dict) else v for v in args.values()])[0][0], default=str))}
        except Exception as e:
            return {"error": {"message": str(e).split("\n")[0]}}

FAKE = """var supabase={createClient:function(){
 function q(){var o={then:function(r,j){return Promise.resolve({data:[],error:null}).then(r,j)}};['select','in','eq','order','limit','is','not','or','gte','lte','neq'].forEach(function(n){o[n]=function(){return o}});return o}
 return{from:q,rpc:async function(fn,args){var r=await window.__db({fn:fn,args:args});return{data:r.data===undefined?null:r.data,error:r.error||null}},
 functions:{invoke:async function(){return{data:null,error:null}}},
 auth:{getSession:async function(){var u=await window.__me();return{data:{session:u?{user:u}:null}}},onAuthStateChange:function(){return{data:{subscription:{unsubscribe:function(){}}}}},getUser:async function(){var u=await window.__me();return{data:{user:u}}},signOut:async function(){}}}}};"""

class Site(http.server.SimpleHTTPRequestHandler):
    def log_message(self, *a): pass
s = socket.socket(); s.bind(("127.0.0.1", 0)); port = s.getsockname()[1]; s.close()
srv = http.server.ThreadingHTTPServer(("127.0.0.1", port), functools.partial(Site, directory=ROOT))
threading.Thread(target=srv.serve_forever, daemon=True).start()
BASE = f"http://127.0.0.1:{port}/app.html"; errors = []

with sync_playwright() as p:
    br = p.chromium.launch()
    def open_(who, path):
        ctx = br.new_context(viewport={"width": 390, "height": 844}); ctx.who = who
        ctx.expose_binding("__db", call)
        ctx.expose_function("__me", lambda: {"id": db.people[who], "email": f"{who}@x.test", "user_metadata": {}})
        ctx.route("**/js/supabase.js*", lambda r: r.fulfill(body=FAKE, content_type="text/javascript"))
        ctx.route(re.compile(r"https://(fonts|challenges)\..*"), lambda r: r.abort())
        pg = ctx.new_page(); pg.on("pageerror", lambda e: errors.append(str(e))); pg.on("dialog", lambda d: d.accept("Not needed"))
        pg.goto(BASE + "#" + path); return pg
    def shot(pg, name):
        over = pg.evaluate("document.documentElement.scrollWidth - window.innerWidth")
        assert over <= 1, f"{name}: {over}px wider than the screen"
        pg.screenshot(path=f"{OUT}/{name}.png", full_page=True)

    boss = open_("ann", "/staff/list-setup")
    boss.locator("input[name=day]").first.fill("2027-01-04"); boss.get_by_role("button", name="Save start date").click()
    expect(boss.get_by_text("Checklists run from")).to_be_visible(); shot(boss, "1-setup")

    cook = open_("cook", "/staff/kitchen")
    expect(cook.get_by_text("Your checklists")).to_be_visible(); shot(cook, "2-kitchen")
    cook.get_by_role("link", name="Open").click()
    items = cook.locator("details[open] [data-entry]")
    expect(items.first).to_be_visible()
    items.nth(0).get_by_text("Done", exact=True).click()
    items.nth(1).get_by_text("Partly", exact=True).click()
    items.nth(2).locator("input[name^=note]").fill("half typed")
    cook.get_by_role("button", name="Send for checking").first.click()
    expect(cook.get_by_role("status")).to_contain_text("reason")
    assert items.nth(1).get_by_role("radio", name="Partly").is_checked(), "the choice was lost"
    assert items.nth(2).locator("input[name^=note]").input_value() == "half typed", "typing was lost"
    items.nth(1).locator("input[name^=note]").fill("Sink still blocked")
    items.nth(2).get_by_text("Done", exact=True).click()
    shot(cook, "3-cook-marking")
    # saving one list keeps ticks and typing in the others
    weekly = cook.locator("details[open]").nth(1)
    weekly.locator("[data-entry]").first.get_by_text("Not done", exact=True).click()
    weekly.locator("[data-entry]").first.locator("input[name^=note]").fill("Gas ran out")
    cook.locator("details[open]").first.get_by_role("button", name="Save").click()
    expect(cook.get_by_role("status")).to_contain_text("Saved")
    cook.wait_for_timeout(400)
    assert weekly.locator("[data-entry]").first.get_by_role("radio", name="Not done").is_checked(), "the weekly tick was wiped"
    assert weekly.locator("[data-entry]").first.locator("input[name^=note]").input_value() == "Gas ran out"
    # a list marked but never sent is not "nothing left"
    cook.goto(BASE + "#/staff/kitchen"); expect(cook.locator("#ck-home")).to_contain_text("ready to send")
    cook.goto(BASE + "#/staff/lists"); expect(cook.locator("details[open] [data-entry]").first).to_be_visible()
    items = cook.locator("details[open] [data-entry]")
    # switching a reason to Done does not turn the reason into proof
    items.nth(1).get_by_text("Done", exact=True).click()
    boss.goto(BASE + "#/staff/"); expect(boss.locator("#ck-home")).to_be_visible()
    cook.get_by_role("button", name="Send for checking").first.click()
    expect(cook.get_by_text("Waiting to be signed").first).to_be_visible(); shot(cook, "4-cook-sent")
    assert db.one("select proof from pmb.ck_entries where label='Clean kitchen' and mark='done'") is None, "a reason was stored as proof"

    mgr = open_("mary", "/staff/check")
    expect(mgr.get_by_text("Cook, daily")).to_be_visible(); shot(mgr, "5-check")
    mgr.locator("input[name=note]").first.fill("Unblock it first"); mgr.get_by_role("button", name="Send back").first.click()
    expect(mgr.get_by_text("Sent back, waiting for a correction")).to_be_visible()
    cook.reload(); expect(cook.get_by_text("Unblock it first")).to_be_visible()
    db.con.execute(open(os.path.join(ROOT, "supabase/migrations/020_greetings.sql")).read()); db.now("2027-03-01T06:00:00Z")
    desk = open_("desk", "/staff/greetings")
    expect(desk.get_by_text("International Women's Day").first).to_be_visible()
    desk.get_by_text("Who receives").click(); desk.locator("input[name=name]").fill("Amina"); desk.locator("input[name=email]").fill("a@x.com"); desk.locator("input[name=how]").fill("Asked at collection")
    desk.get_by_role("button", name="Add", exact=True).click(); expect(desk.get_by_text("It goes to the 1 who agreed")).to_be_visible()
    # adding a contact or moving a date must not throw away words still being typed
    subject = desk.locator("[data-greeting] input[name=subject]").first
    subject.fill("Half written subject")
    desk.get_by_text("Who receives").click() if not desk.locator("input[name=name]").is_visible() else None
    desk.locator("input[name=name]").fill("Bo"); desk.locator("input[name=email]").fill("bo@x.com"); desk.locator("input[name=how]").fill("Told us")
    desk.get_by_role("button", name="Add", exact=True).click(); expect(desk.get_by_text("It goes to the 2 who agreed")).to_be_visible()
    assert subject.input_value() == "Half written subject", "the typing was lost"
    # an owner whose screen is older than the words cannot approve over them
    stale = open_("ben", "/staff/greetings"); expect(stale.get_by_role("button", name="Approve")).to_be_visible()
    desk.get_by_role("button", name="Save", exact=True).first.click(); expect(desk.get_by_role("status")).to_contain_text("Saved")
    stale.get_by_role("button", name="Approve").click()
    expect(stale.get_by_role("status")).to_contain_text("changed the wording")
    expect(stale.locator("input[name=subject]").first).to_have_value("Half written subject")
    assert db.one("select approved_at from pmb.greetings limit 1") is None, "approved words nobody had read"
    owner = open_("ben", "/staff/greetings"); owner.get_by_role("button", name="Approve").click()
    expect(owner.get_by_text("Approved. Will send on")).to_be_visible(); shot(owner, "6-greetings")
    db.q("insert into pmb.greet_sends(greeting_id,email,status) select id, 'bo@x.com', 'failed' from pmb.greetings limit 1")
    owner.reload(); expect(owner.get_by_text("Could not send to: bo@x.com")).to_be_visible()
    tok = db.one("select token from pmb.greet_contacts where email='a@x.com'")
    anyone = open_("stranger", "/unsubscribe/" + str(tok)); anyone.get_by_role("button", name="Yes, stop them").click()
    expect(anyone.get_by_text("You will not receive any more")).to_be_visible()
    br.close()

assert not errors, errors
print("screens passed; screenshots in", OUT)
srv.shutdown(); db.close()
