import { test } from "node:test";
import assert from "node:assert/strict";
import { compose, sendBatch } from "../../functions/pmb-greetings-morning/due.mjs";

const g = { subject: "Hi {name}", body: "Dear {name},\n\n<i>x</i>" };
test("names, escaping and the unsubscribe link", () => {
  const m = compose(g, { name: "Amina Said", token: "t1" });
  assert.equal(m.subject, "Hi Amina");
  assert.ok(m.html.includes("&lt;i&gt;") && m.text.includes("https://app.puremealsbasket.co.ke/#/unsubscribe/t1"));
});
const run = async (post, n = 4) => {
  const log = [];
  const people = "abcdefgh".slice(0, n).split("").map((email) => ({ email, name: "", token: "t" }));
  const out = await sendBatch(g, people, 10, { claim: async () => true, record: async (e, s) => log.push(`${e}:${s}`), release: async (e) => log.push(`free:${e}`), post });
  return { out, log };
};
const reply = (status, message) => ({ ok: status < 300, status, json: async () => ({ message }) });

test("a bad address is skipped, a plan limit stops and frees the claim", async () => {
  const { out, log } = await run(async (to) => (to.email === "b" ? reply(400, "email is not valid in to") : to.email === "c" ? reply(429, "rate") : reply(201)));
  assert.deepEqual(out, { sent: 1, failed: 2, stop: true });
  assert.deepEqual(log, ["a:sent", "b:failed", "free:c"]);
});
test("a 400 about our own setup marks nobody as bad", async () => {
  for (const message of ["Sending has been stopped: sender is not valid", "valid sender email required", "Unable to send email. Your account is not yet activated"]) {
    const { out, log } = await run(async () => reply(400, message));
    assert.deepEqual(log, ["free:a"], message);
    assert.equal(out.stop, true);
  }
});
test("no clear answer: never sent again, and three in a row stops", async () => {
  const { out, log } = await run(async (to) => { if (to.email === "a") throw new Error("timeout"); return reply(502, "bad gateway"); }, 6);
  assert.deepEqual(log, ["a:unsure", "b:unsure", "c:unsure"]);
  assert.deepEqual(out, { sent: 0, failed: 3, stop: true });
});
