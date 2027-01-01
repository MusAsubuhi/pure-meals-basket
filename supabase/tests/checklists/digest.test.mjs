import { test } from "node:test";
import assert from "node:assert/strict";
import { compose, deliver } from "../../functions/pmb-checklist-morning/digest.mjs";

const row = { name: "Naomi Maina", due: [{ cycle: "daily", due_on: "2027-01-04", left: 3 }, { cycle: "weekly", due_on: "2027-01-01", left: 0 }], to_sign: 2, missed: [{ name: "<b>X</b>", cycle: "half_yearly", due_on: "2027-01-01" }] };

test("an empty row sends nothing", () => assert.equal(compose({ name: "A", due: [], to_sign: 0, missed: [] }, "2027-01-04"), null));
test("subject, link and lines", () => {
  const m = compose(row, "2027-01-04");
  assert.equal(m.subject, "Your checklists for Monday 4 January");
  assert.ok(m.html.includes("https://team.puremealsbasket.co.ke/#/staff/lists"));
  assert.ok(m.text.includes("Hello Naomi,"));
  assert.ok(m.text.includes("Daily: 3 to mark, due today"));
  assert.ok(m.text.includes("Weekly: ready to send, was due Friday 1 January"));
  assert.ok(m.text.includes("2 lists are waiting for your signature"));
  assert.ok(m.text.includes("half-yearly"));
});
test("names are escaped", () => assert.ok(!compose(row, "2027-01-04").html.includes("<b>X</b>")));
test("a sent-back list says so, and the Friday review is named", () => {
  const m = compose({ name: "A", due: [{ cycle: "daily", due_on: "2027-01-04", left: 0, state: "sent_back", note: "Add the figure" }], to_sign: 0, review: 1, missed: [] }, "2027-01-05");
  assert.ok(m.text.includes("Daily: sent back, needs a correction: Add the figure"));
  assert.ok(m.text.includes("1 of your own lists is waiting for your Friday review"));
});
test("one send that throws does not stop the others, and its claim is released", async () => {
  const released = [], sentTo = [];
  const rows = ["a", "b"].map((id) => ({ ...row, user_id: id, email: id }));
  const out = await deliver(rows, "2027-01-04", { claim: async () => true, release: async (id) => released.push(id), send: async (r) => { if (r.user_id === "a") throw new Error("network"); sentTo.push(r.user_id); return true; } });
  assert.deepEqual(out, { sent: 1, failed: 1 });
  assert.deepEqual(released, ["a"]); assert.deepEqual(sentTo, ["b"]);
});
test("a long backlog is counted, not listed", () => {
  const m = compose({ name: "A", due: Array.from({ length: 20 }, () => ({ cycle: "daily", due_on: "2027-01-04", left: 1, state: "open" })), to_sign: 0, review: 0, missed: Array.from({ length: 30 }, () => ({ name: "B", cycle: "daily", due_on: "2027-01-02" })) }, "2027-01-05");
  assert.ok(m.text.includes("and 14 more") && m.text.includes("and 22 more"));
});
test("a claim that errors is counted as a failure, not as already sent", async () => {
  const rows = ["a", "b"].map((id) => ({ ...row, user_id: id }));
  const out = await deliver(rows, "2027-01-04", { claim: async (id) => { if (id === "a") throw new Error("db down"); return true; }, release: async () => {}, send: async () => true });
  assert.deepEqual(out, { sent: 1, failed: 1 });
});
