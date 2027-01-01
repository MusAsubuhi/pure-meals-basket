import { test } from "node:test";
import assert from "node:assert/strict";
import { compose, sendBatch } from "../../functions/pmb-greetings-morning/due.mjs";

const g = { subject: "Hi {name}", body: "Dear {name},\n\n<i>x</i>" };
test("names, escaping and the unsubscribe link", () => {
  const m = compose(g, { name: "Amina Said", token: "t1" });
  assert.equal(m.subject, "Hi Amina");
  assert.ok(m.html.includes("&lt;i&gt;") && m.text.includes("https://app.puremealsbasket.co.ke/#/unsubscribe/t1"));
});
test("a bad address is skipped, a plan limit stops and frees the claim", async () => {
  const log = [];
  const people = ["a", "b", "c", "d"].map((email) => ({ email, name: "", token: "t" }));
  const out = await sendBatch(g, people, 10, {
    claim: async () => true, record: async (e, s) => log.push(`${e}:${s}`), release: async (e) => log.push(`free:${e}`),
    post: async (to) => (to.email === "b" ? { ok: false, status: 400 } : to.email === "c" ? { ok: false, status: 429 } : { ok: true, status: 201 }),
  });
  assert.deepEqual(out, { sent: 1, failed: 2 });
  assert.deepEqual(log, ["a:sent", "b:failed", "free:c"]);
});
