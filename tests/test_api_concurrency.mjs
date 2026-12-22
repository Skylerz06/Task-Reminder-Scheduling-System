import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";

const API_BASE = (process.argv[2] || process.env.API_ENDPOINT || "").replace(/\/+$/, "");
const REGION = process.argv[3] || process.env.AWS_REGION || "us-east-1";
const DST_TZ = REGION === "us-west-2" ? "America/Los_Angeles" : "America/New_York";
const EXPECTED_FALLBACK_UTC = REGION === "us-west-2" ? "2027-11-07T08:30:00.000Z" : "2027-11-07T05:30:00.000Z";

if (!API_BASE) {
  console.error("Usage: node tests/test_api_concurrency.mjs <API_ENDPOINT> [us-east-1|us-west-2]");
  process.exit(1);
}

let passed = 0;
let failed = 0;

async function req(method, path, { body, headers = {}, rawBody } = {}) {
  const reqHeaders = { ...headers };
  let payload;
  if (rawBody !== undefined) {
    payload = rawBody;
    reqHeaders["Content-Type"] = reqHeaders["Content-Type"] || "application/json";
  } else if (body !== undefined) {
    payload = JSON.stringify(body);
    reqHeaders["Content-Type"] = "application/json";
  }
  if (!process.env.ACCESS_TOKEN) throw new Error("ACCESS_TOKEN is required");
  reqHeaders.Authorization = "Bearer " + process.env.ACCESS_TOKEN;
  const res = await fetch(`${API_BASE}${path}`, {
    method,
    headers: reqHeaders,
    body: payload,
  });
  const text = await res.text();
  let json = null;
  try { json = JSON.parse(text); } catch { json = { raw: text }; }
  return { status: res.status, headers: res.headers, json };
}

async function runTest(name, fn) {
  const start = Date.now();
  try {
    await fn();
    passed++;
    console.log(`PASS  ${name} (${Date.now() - start}ms)`);
  } catch (err) {
    failed++;
    console.error(`FAIL  ${name} (${Date.now() - start}ms)`);
    console.error("      ->", err.message);
  }
}

function futureIso(minutes = 15) {
  return new Date(Date.now() + minutes * 60_000).toISOString();
}

async function safeCancel(id) {
  if (!id) return;
  try { await req("DELETE", `/reminders/${id}`); } catch {}
}

console.log(`Running API, DST & Concurrency Test Suite`);
console.log(`Endpoint: ${API_BASE} | Region: ${REGION} | Allowed TZs: UTC, ${DST_TZ}\n`);

// TEST 1: Validation + Strict 2-Timezone + DST Edge Cases
await runTest("Test 1: Validation & DST edge cases (UTC + regional DST only)", async () => {
  const rBadJson = await req("POST", "/reminders", { rawBody: "{invalid-json" });
  assert.equal(rBadJson.status, 400);

  const rPast = await req("POST", "/reminders", {
    body: { subject: "Past", message: "Past", scheduledAt: "2020-01-01T00:00:00Z", timezone: "UTC" },
  });
  assert.equal(rPast.status, 400);

  // Reject non-allowed timezone (e.g. Asia/Ho_Chi_Minh)
  const rDisallowedTz = await req("POST", "/reminders", {
    body: { subject: "VN TZ", message: "Should reject", scheduledAt: futureIso(10), timezone: "Asia/Ho_Chi_Minh" },
  });
  assert.equal(rDisallowedTz.status, 400);
  assert.equal(rDisallowedTz.json.code, "UNSUPPORTED_TIMEZONE");

  // Reject DST Spring-Forward nonexistent gap time (2027-03-14 02:30 does not exist)
  const rSpringGap = await req("POST", "/reminders", {
    body: { subject: "DST Gap", message: "Spring forward", scheduledAt: "2027-03-14T02:30:00", timezone: DST_TZ },
  });
  assert.equal(rSpringGap.status, 400);
  assert.equal(rSpringGap.json.code, "DST_NONEXISTENT_TIME");

  // Accept DST Fall-Back ambiguous time (2027-11-07 01:30 occurs twice -> picks 1st occurrence)
  let fallBackId;
  try {
    const rFallBack = await req("POST", "/reminders", {
      body: { subject: "[Test 1] DST Fall Back", message: "Ambiguous hour", scheduledAt: "2027-11-07T01:30:00", timezone: DST_TZ },
    });
    assert.equal(rFallBack.status, 201, `Expected 201 for Fall Back, got ${rFallBack.status}: ${JSON.stringify(rFallBack.json)}`);
    fallBackId = rFallBack.json.reminderId;
    assert.equal(rFallBack.json.timezone, DST_TZ);
    assert.equal(rFallBack.json.dstAmbiguous, true);
    assert.equal(rFallBack.json.scheduledAtUtc, EXPECTED_FALLBACK_UTC);
    console.log(`      -> DST Spring-Forward rejected (400), Fall-Back resolved to ${rFallBack.json.scheduledAtUtc} (dstAmbiguous=true)`);
  } finally {
    await safeCancel(fallBackId);
  }

  const rBadDelay = await req("POST", "/reminders", { body: { subject: "Delay", message: "Delay", delayMinutes: 99 } });
  assert.equal(rBadDelay.status, 400);

  const rBoth = await req("POST", "/reminders", { body: { subject: "Both", message: "Both", delayMinutes: 5, scheduledAt: futureIso(10) } });
  assert.equal(rBoth.status, 400);

  const rBadUuid = await req("GET", "/reminders/not-a-valid-uuid");
  assert.equal(rBadUuid.status, 400);

  const rNotFound = await req("GET", `/reminders/${randomUUID()}`);
  assert.equal(rNotFound.status, 404);
});

// TEST 2: Sequential Idempotency on POST /reminders
await runTest("Test 2: Goi lap tuan tu POST /reminders (Idempotency-Key)", async () => {
  const key = "test-seq-" + randomUUID();
  const payload = {
    subject: "[Test 2] Idempotency Sequential",
    message: "Kiem thu goi lap tuan tu",
    scheduledAt: futureIso(20),
    timezone: "UTC",
  };
  let id;
  try {
    const r1 = await req("POST", "/reminders", { headers: { "Idempotency-Key": key }, body: payload });
    assert.equal(r1.status, 201);
    id = r1.json.reminderId;

    const r2 = await req("POST", "/reminders", { headers: { "Idempotency-Key": key }, body: payload });
    assert.equal(r2.status, 200);
    assert.equal(r2.json.reminderId, id);
    assert.equal(r2.json.idempotentReplay, true);

    const r3 = await req("POST", "/reminders", {
      headers: { "Idempotency-Key": key },
      body: { ...payload, subject: "Khac noi dung" },
    });
    assert.equal(r3.status, 409);
    assert.equal(r3.json.code, "IDEMPOTENCY_PAYLOAD_MISMATCH");
  } finally {
    await safeCancel(id);
  }
});

// TEST 3: Concurrent POST /reminders with same Idempotency-Key
await runTest("Test 3: Goi dong thoi 5 request POST /reminders cung Idempotency-Key", async () => {
  const key = "test-conc-create-" + randomUUID();
  const payload = {
    subject: "[Test 3] Concurrent Create (DST)",
    message: "5 request song song",
    scheduledAt: futureIso(25),
    timezone: DST_TZ,
  };
  let createdId;
  try {
    const results = await Promise.all(
      Array.from({ length: 5 }, () =>
        req("POST", "/reminders", { headers: { "Idempotency-Key": key }, body: payload })
      )
    );
    const created = results.filter((r) => r.status === 201);
    const replayed = results.filter((r) => r.status === 200 && r.json.idempotentReplay === true);
    const inProgress = results.filter((r) => r.status === 409 && r.json.code === "IDEMPOTENCY_IN_PROGRESS");

    assert.equal(created.length, 1);
    assert.equal(created.length + replayed.length + inProgress.length, 5);
    createdId = created[0].json.reminderId;
    for (const r of replayed) assert.equal(r.json.reminderId, createdId);
    console.log(`      -> Summary: 201=${created.length}, 200_replay=${replayed.length}, 409_in_progress=${inProgress.length}`);
  } finally {
    await safeCancel(createdId);
  }
});

// TEST 4: Concurrent PUT with Optimistic Locking
await runTest("Test 4: Chinh sua dong thoi 5 request PUT (Optimistic Locking version)", async () => {
  const createRes = await req("POST", "/reminders", {
    body: { subject: "[Test 4] Optimistic Lock", message: "v1", scheduledAt: futureIso(30), timezone: "UTC" },
  });
  assert.equal(createRes.status, 201);
  const id = createRes.json.reminderId;

  try {
    const puts = await Promise.all(
      Array.from({ length: 5 }, (_, i) =>
        req("PUT", `/reminders/${id}`, { body: { subject: `[Test 4] Winner #${i + 1}`, expectedVersion: 1 } })
      )
    );
    const winners = puts.filter((r) => r.status === 200);
    const conflicts = puts.filter((r) => r.status === 409);
    assert.equal(winners.length, 1);
    assert.equal(conflicts.length, 4);
    assert.equal(winners[0].json.version, 2);

    const nextPut = await req("PUT", `/reminders/${id}`, {
      body: { timezone: DST_TZ, expectedVersion: 2 },
    });
    assert.equal(nextPut.status, 200);
    assert.equal(nextPut.json.version, 3);
    assert.equal(nextPut.json.timezone, DST_TZ);
    console.log(`      -> Summary: 200_winner=1 (v2), 409_conflict=4, switched_to_${DST_TZ}=v3`);
  } finally {
    await safeCancel(id);
  }
});

// TEST 5: Concurrent DELETE
await runTest("Test 5: Huy dong thoi 5 request DELETE & chan thao tac sau CANCELLED", async () => {
  const createRes = await req("POST", "/reminders", {
    body: { subject: "[Test 5] Concurrent Cancel", message: "Cancel", scheduledAt: futureIso(35), timezone: "UTC" },
  });
  assert.equal(createRes.status, 201);
  const id = createRes.json.reminderId;

  const deletes = await Promise.all(Array.from({ length: 5 }, () => req("DELETE", `/reminders/${id}`)));
  for (const r of deletes) {
    assert.equal(r.status, 200);
    assert.equal(r.json.status, "CANCELLED");
  }
  assert.equal(deletes.filter((r) => !r.json.alreadyCancelled).length, 1);
  assert.equal(deletes.filter((r) => r.json.alreadyCancelled === true).length, 4);
  assert.equal((await req("PUT", `/reminders/${id}`, { body: { subject: "Fail" } })).status, 409);
  assert.equal((await req("POST", `/reminders/${id}/send`)).status, 409);
});

// TEST 6: Concurrent POST /send
await runTest("Test 6: Goi dong thoi 5 request POST /send (Chi gui 1 email duy nhat)", async () => {
  const createRes = await req("POST", "/reminders", {
    body: {
      subject: "[Test 6] Concurrent Send - Chi 1 Email",
      message: "Kiem thu 5 request gui dong thoi (UTC).",
      scheduledAt: futureIso(40),
      timezone: "UTC",
    },
  });
  assert.equal(createRes.status, 201);
  const id = createRes.json.reminderId;

  const sends = await Promise.all(Array.from({ length: 5 }, () => req("POST", `/reminders/${id}/send`)));
  const published = sends.filter((r) => r.status === 200 && !r.json.skipped);
  const skipped = sends.filter((r) => r.status === 200 && r.json.skipped === true);
  const busy = sends.filter((r) => r.status === 409 && r.json.code === "ALREADY_SENDING");

  assert.equal(published.length, 1);
  assert.equal(published.length + skipped.length + busy.length, 5);
  const detail = await req("GET", `/reminders/${id}`);
  assert.equal(detail.json.status, "PUBLISHED");
  assert.equal(detail.json.attemptCount, 1);
  assert.equal((await req("DELETE", `/reminders/${id}`)).status, 409);
  assert.equal((await req("PUT", `/reminders/${id}`, { body: { subject: "Late" } })).status, 409);
  console.log(`      -> Summary: sns_published=1, 409_sending=${busy.length}, 200_skipped=${skipped.length}, attemptCount=1`);
});

// TEST 7: Race condition DELETE vs POST /send
await runTest("Test 7: Race condition DELETE (Huy) vs POST /send (Gui) cung luc", async () => {
  const createRes = await req("POST", "/reminders", {
    body: {
      subject: "[Test 7] Race Cancel vs Send",
      message: "Race test.",
      scheduledAt: futureIso(45),
      timezone: DST_TZ,
    },
  });
  assert.equal(createRes.status, 201);
  const id = createRes.json.reminderId;

  const [delRes, sendRes] = await Promise.all([
    req("DELETE", `/reminders/${id}`),
    req("POST", `/reminders/${id}/send`),
  ]);
  assert.deepEqual([delRes.status, sendRes.status].sort(), [200, 409]);

  const detail = await req("GET", `/reminders/${id}`);
  if (delRes.status === 200) {
    assert.equal(detail.json.status, "CANCELLED");
    assert.equal(detail.json.attemptCount, 0);
    console.log(`      -> Winner: DELETE (CANCELLED, attemptCount=0), SEND got 409`);
  } else {
    assert.equal(detail.json.status, "PUBLISHED");
    assert.equal(detail.json.attemptCount, 1);
    console.log(`      -> Winner: SEND (PUBLISHED, attemptCount=1), DELETE got 409`);
  }
});

console.log(`\n========================================`);
console.log(`RESULT: ${passed} PASSED, ${failed} FAILED`);
console.log(`========================================`);
process.exit(failed > 0 ? 1 : 0);
