import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { readFileSync, writeFileSync, mkdirSync } from "node:fs";
import { dirname } from "node:path";

function parseArgs(argv) {
  const opts = {
    apiBase: process.env.API_ENDPOINT || "",
    region: process.env.AWS_REGION || process.env.AWS_DEFAULT_REGION || "us-east-1",
    count: 20,
    spreadMinutes: 120,
    startDelayMinutes: 2,
    slaSeconds: 300,
    pollSeconds: 15,
    graceSeconds: 360,
    stateFile: "",
    resumeFile: "",
    noWait: false,
  };

  const positional = [];
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === "--help" || a === "-h") {
      console.log(`Usage: node tests/test_scale_latency.mjs <API_ENDPOINT> [us-east-1|us-west-2] [options]
  --count N                 Number of reminders to schedule (default: 20)
  --spread-minutes M        Total window in minutes to spread reminders (default: 120)
  --start-delay-minutes D   Minutes from now for the 1st reminder (default: 2)
  --sla-seconds S           Max allowed delivery latency in seconds (default: 300)
  --poll-seconds P          Polling interval in seconds (default: 15)
  --grace-seconds G         Extra wait after last scheduled time in seconds (default: 360)
  --state-file PATH         Save created reminder batch to JSON file for resume
  --resume PATH             Resume verifying an existing batch from state JSON file
  --no-wait                 Only create reminders and save state, do not poll
Environment:
  ACCESS_TOKEN (required), optional REFRESH_TOKEN + CLIENT_ID for >1h auto-refresh.`);
      process.exit(0);
    } else if (a === "--count") opts.count = Number(argv[++i]);
    else if (a === "--spread-minutes") opts.spreadMinutes = Number(argv[++i]);
    else if (a === "--start-delay-minutes") opts.startDelayMinutes = Number(argv[++i]);
    else if (a === "--sla-seconds") opts.slaSeconds = Number(argv[++i]);
    else if (a === "--poll-seconds") opts.pollSeconds = Number(argv[++i]);
    else if (a === "--grace-seconds") opts.graceSeconds = Number(argv[++i]);
    else if (a === "--state-file") opts.stateFile = argv[++i];
    else if (a === "--resume") opts.resumeFile = argv[++i];
    else if (a === "--no-wait") opts.noWait = true;
    else if (a.startsWith("--")) {
      console.error("Unknown option:", a);
      process.exit(1);
    } else {
      positional.push(a);
    }
  }

  if (positional[0]) opts.apiBase = positional[0];
  if (positional[1]) opts.region = positional[1];
  opts.apiBase = opts.apiBase.replace(/\/+$/, "");

  if (!opts.apiBase) {
    console.error("ERROR: API_ENDPOINT is required (see --help).");
    process.exit(1);
  }
  if (!Number.isInteger(opts.count) || opts.count < 1) {
    console.error("ERROR: --count must be an integer >= 1.");
    process.exit(1);
  }
  if (!Number.isFinite(opts.spreadMinutes) || opts.spreadMinutes < 0) {
    console.error("ERROR: --spread-minutes must be >= 0.");
    process.exit(1);
  }
  if (!Number.isFinite(opts.startDelayMinutes) || opts.startDelayMinutes < 0.6) {
    console.error("ERROR: --start-delay-minutes must be >= 0.6.");
    process.exit(1);
  }
  return opts;
}

const OPTS = parseArgs(process.argv.slice(2));
const DST_TZ = OPTS.region === "us-west-2" ? "America/Los_Angeles" : "America/New_York";

let currentAccessToken = process.env.ACCESS_TOKEN || "";
const refreshToken = process.env.REFRESH_TOKEN || "";
const clientId = process.env.CLIENT_ID || "";
let lastTokenRefreshAt = Date.now();
const TOKEN_REFRESH_INTERVAL_MS = 45 * 60 * 1000; // Refresh proactively every 45m for multi-hour runs

if (!currentAccessToken) {
  console.error("ERROR: ACCESS_TOKEN environment variable is required.");
  process.exit(1);
}

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

async function refreshAccessToken() {
  if (!refreshToken || !clientId) {
    throw new Error("Access token expired and REFRESH_TOKEN / CLIENT_ID are not set.");
  }
  const endpoint = `https://cognito-idp.${OPTS.region}.amazonaws.com/`;
  const res = await fetch(endpoint, {
    method: "POST",
    headers: {
      "Content-Type": "application/x-amz-json-1.1",
      "X-Amz-Target": "AWSCognitoIdentityProviderService.InitiateAuth",
    },
    body: JSON.stringify({
      AuthFlow: "REFRESH_TOKEN_AUTH",
      ClientId: clientId,
      AuthParameters: { REFRESH_TOKEN: refreshToken },
    }),
  });
  const data = await res.json().catch(() => ({}));
  const nextToken = data?.AuthenticationResult?.AccessToken;
  if (!res.ok || !nextToken) {
    throw new Error(`Cognito token refresh failed (HTTP ${res.status}): ${data.message || data.__type || "unknown"}`);
  }
  currentAccessToken = nextToken;
  lastTokenRefreshAt = Date.now();
  console.log(`[AUTH] Refreshed Cognito AccessToken at ${new Date().toISOString()}`);
}

async function apiReq(method, path, { body, headers = {} } = {}, retriedAuth = false) {
  if (refreshToken && clientId && Date.now() - lastTokenRefreshAt > TOKEN_REFRESH_INTERVAL_MS) {
    await refreshAccessToken();
  }
  const reqHeaders = { ...headers, Authorization: "Bearer " + currentAccessToken };
  let payload;
  if (body !== undefined) {
    payload = JSON.stringify(body);
    reqHeaders["Content-Type"] = "application/json";
  }
  const start = Date.now();
  const res = await fetch(`${OPTS.apiBase}${path}`, {
    method,
    headers: reqHeaders,
    body: payload,
  });
  const elapsedMs = Date.now() - start;

  if (res.status === 401 && !retriedAuth && refreshToken && clientId) {
    await refreshAccessToken();
    return apiReq(method, path, { body, headers }, true);
  }

  const text = await res.text();
  let json = null;
  try {
    json = JSON.parse(text);
  } catch {
    json = { raw: text };
  }
  return { status: res.status, json, elapsedMs };
}

function saveState(filePath, stateObj) {
  if (!filePath) return;
  mkdirSync(dirname(filePath), { recursive: true });
  writeFileSync(filePath, JSON.stringify(stateObj, null, 2));
}

function percentile(sortedNums, p) {
  if (!sortedNums.length) return 0;
  const idx = Math.ceil((p / 100) * sortedNums.length) - 1;
  return sortedNums[Math.max(0, Math.min(sortedNums.length - 1, idx))];
}

function fmtSec(ms) {
  return (ms / 1000).toFixed(2);
}

function padRight(str, width) {
  const s = String(str ?? "");
  return s.length >= width ? s.slice(0, width) : s + " ".repeat(width - s.length);
}

function padLeft(str, width) {
  const s = String(str ?? "");
  return s.length >= width ? s : " ".repeat(width - s.length) + s;
}

async function main() {
  const startedAt = new Date().toISOString();
  console.log("========================================================================");
  console.log("HIGH-VOLUME SCALE & DELIVERY LATENCY VERIFICATION");
  console.log("========================================================================");
  console.log(`Started (UTC)       : ${startedAt}`);
  console.log(`API Endpoint        : ${OPTS.apiBase}`);
  console.log(`AWS Region / DST TZ : ${OPTS.region} / ${DST_TZ}`);
  console.log(`Target Count        : ${OPTS.count} reminders`);
  console.log(`Spread Window       : ${OPTS.spreadMinutes} minutes (start delay: ${OPTS.startDelayMinutes}m)`);
  console.log(`SLA Latency Limit   : <= ${OPTS.slaSeconds} seconds`);
  console.log(`Auto Token Refresh  : ${refreshToken && clientId ? "ENABLED" : "DISABLED"}`);
  console.log("");

  // 1. Verify SNS subscription is active before scheduling
  const subRes = await apiReq("GET", "/subscription");
  assert.equal(subRes.status, 200, `GET /subscription failed (${subRes.status}): ${JSON.stringify(subRes.json)}`);
  assert.equal(subRes.json.status, "SUBSCRIBED", `Email subscription must be SUBSCRIBED, got ${subRes.json.status}`);
  console.log(`[PREFLIGHT] SNS Subscription verified: ${subRes.json.status}`);

  // 2. Create or resume batch
  let batch;
  if (OPTS.resumeFile) {
    batch = JSON.parse(readFileSync(OPTS.resumeFile, "utf8"));
    console.log(`[RESUME] Loaded batch ${batch.runId} with ${batch.items.length} reminders from ${OPTS.resumeFile}`);
  } else {
    const runId = randomUUID().slice(0, 8);
    const baseMs = Math.ceil((Date.now() + OPTS.startDelayMinutes * 60_000) / 1000) * 1000;
    const stepMs = OPTS.count > 1 ? Math.floor((OPTS.spreadMinutes * 60_000) / (OPTS.count - 1)) : 0;
    const items = [];

    console.log(`\n[PHASE 1] Creating ${OPTS.count} reminders (runId=${runId})...`);
    for (let i = 0; i < OPTS.count; i++) {
      // Round each scheduled timestamp to whole seconds to match EventBridge at(yyyy-mm-ddThh:mm:ss)
      const dueMs = Math.ceil((baseMs + i * stepMs) / 1000) * 1000;
      const scheduledAt = new Date(dueMs).toISOString();
      const tz = i % 2 === 0 ? "UTC" : DST_TZ;
      const num = String(i + 1).padStart(2, "0");
      const idempotencyKey = `scale-${runId}-${num}`;
      const subject = `[Scale ${runId} #${num}/${OPTS.count}] Scheduled Delivery Test`;
      const message = [
        `Scale verification run: ${runId}`,
        `Item: ${num}/${OPTS.count}`,
        `Scheduled (UTC): ${scheduledAt}`,
        `Timezone: ${tz}`,
      ].join("\n");

      const res = await apiReq("POST", "/reminders", {
        headers: { "Idempotency-Key": idempotencyKey },
        body: { subject, message, scheduledAt, timezone: tz },
      });
      assert.equal(
        res.status,
        201,
        `Failed to create reminder #${num} (HTTP ${res.status}): ${JSON.stringify(res.json)}`
      );

      const created = res.json;
      items.push({
        index: i + 1,
        reminderId: created.reminderId,
        subject: created.subject,
        timezone: created.timezone,
        scheduledAtUtc: created.scheduledAtUtc,
        createElapsedMs: res.elapsedMs,
      });
      console.log(
        `  Created #${num}/${OPTS.count}: id=${created.reminderId} | scheduled=${created.scheduledAtUtc} | tz=${created.timezone} | api=${res.elapsedMs}ms`
      );
    }

    batch = {
      runId,
      createdAt: new Date().toISOString(),
      apiBase: OPTS.apiBase,
      region: OPTS.region,
      count: items.length,
      spreadMinutes: OPTS.spreadMinutes,
      items,
    };
    if (OPTS.stateFile) {
      saveState(OPTS.stateFile, batch);
      console.log(`[STATE] Saved batch metadata to ${OPTS.stateFile}`);
    }
  }

  if (OPTS.noWait) {
    console.log("\n[--no-wait] Creation complete. Re-run with --resume <state-file> to verify deliveries.");
    return;
  }

  // 3. Poll until all reminders reach terminal state or deadline expires
  const lastScheduledMs = Math.max(...batch.items.map((x) => Date.parse(x.scheduledAtUtc)));
  const deadlineMs = lastScheduledMs + OPTS.graceSeconds * 1000;
  const terminalStatuses = new Set(["PUBLISHED", "CANCELLED", "SKIPPED_UNSUBSCRIBED", "SCHEDULE_FAILED"]);
  const latestById = new Map();

  console.log(`\n[PHASE 2] Monitoring delivery of ${batch.items.length} reminders...`);
  console.log(`  Last scheduled (UTC) : ${new Date(lastScheduledMs).toISOString()}`);
  console.log(`  Verification deadline: ${new Date(deadlineMs).toISOString()}`);

  let lastPublishedLogged = -1;
  let lastProgressLogMs = 0;

  while (true) {
    let pendingCount = 0;
    let publishedCount = 0;
    let failedCount = 0;

    for (const meta of batch.items) {
      const prev = latestById.get(meta.reminderId);
      if (prev && terminalStatuses.has(prev.status)) {
        if (prev.status === "PUBLISHED") publishedCount++;
        else failedCount++;
        continue;
      }
      const res = await apiReq("GET", `/reminders/${meta.reminderId}`);
      if (res.status === 200 && res.json) {
        latestById.set(meta.reminderId, res.json);
        const st = res.json.status;
        if (st === "PUBLISHED") publishedCount++;
        else if (terminalStatuses.has(st)) failedCount++;
        else pendingCount++;
      } else {
        pendingCount++;
        console.warn(`  [WARN] GET /reminders/${meta.reminderId} returned HTTP ${res.status}`);
      }
    }

    const nowMs = Date.now();
    if (publishedCount !== lastPublishedLogged || nowMs - lastProgressLogMs >= 60_000 || pendingCount === 0) {
      const remainingMin = Math.max(0, (lastScheduledMs - nowMs) / 60_000).toFixed(1);
      console.log(
        `  [POLL ${new Date(nowMs).toISOString()}] published=${publishedCount}/${batch.items.length} | pending=${pendingCount} | failed=${failedCount} | window_left=${remainingMin}m`
      );
      lastPublishedLogged = publishedCount;
      lastProgressLogMs = nowMs;
    }

    if (pendingCount === 0) break;
    if (nowMs >= deadlineMs) {
      console.warn(`  [TIMEOUT] Reached verification deadline with ${pendingCount} reminders still pending.`);
      break;
    }
    await sleep(OPTS.pollSeconds * 1000);
  }

  // 4. Final authoritative read & duplicate-delivery spot check (idempotency guard)
  console.log(`\n[PHASE 3] Final verification & exactly-once audit...`);
  const records = [];
  for (const meta of batch.items) {
    const res = await apiReq("GET", `/reminders/${meta.reminderId}`);
    assert.equal(res.status, 200, `Final GET failed for ${meta.reminderId}: HTTP ${res.status}`);
    records.push({ meta, item: res.json });
  }

  // Spot-check duplicate invocation protection on first & last published reminders
  const spotChecks = [records[0], records[records.length - 1]].filter((r) => r && r.item.status === "PUBLISHED");
  let idempotencyGuardPassed = true;
  for (const { item } of spotChecks) {
    const dupRes = await apiReq("POST", `/reminders/${item.reminderId}/send`);
    if (dupRes.status !== 200 || dupRes.json?.skipped !== true || dupRes.json?.reason !== "ALREADY_PUBLISHED") {
      idempotencyGuardPassed = false;
      console.error(`  [FAIL] Duplicate send guard failed for ${item.reminderId}: ${JSON.stringify(dupRes.json)}`);
    }
    const recheck = await apiReq("GET", `/reminders/${item.reminderId}`);
    if (recheck.json?.attemptCount !== 1) {
      idempotencyGuardPassed = false;
      console.error(`  [FAIL] attemptCount changed after duplicate send on ${item.reminderId}: ${recheck.json?.attemptCount}`);
    }
  }

  // 5. Evaluate assertions & compute latency metrics
  const snsIds = new Set();
  const latenciesMs = [];
  const failures = [];
  let deliveredCount = 0;
  let exactlyOnceCount = 0;
  let onTimeCount = 0;

  console.log("\n----------------------------------------------------------------------------------------------------------------------------------");
  console.log(
    `${padRight("#", 3)} | ${padRight("Reminder ID", 36)} | ${padRight("TZ", 16)} | ${padRight("Scheduled (UTC)", 20)} | ${padRight("Published (UTC)", 24)} | ${padLeft("Lat(s)", 7)} | ${padLeft("Att", 3)} | ${padRight("Status", 10)} | OnTime`
  );
  console.log("----------------------------------------------------------------------------------------------------------------------------------");

  for (const { meta, item } of records) {
    const isPublished = item.status === "PUBLISHED";
    const hasSnsId = typeof item.snsMessageId === "string" && item.snsMessageId.length > 0;
    const uniqueSns = hasSnsId && !snsIds.has(item.snsMessageId);
    if (hasSnsId) snsIds.add(item.snsMessageId);

    const isExactlyOnce = isPublished && item.attemptCount === 1 && uniqueSns;
    let latencyMs = null;
    let isOnTime = false;

    if (isPublished && item.publishedAt && item.scheduledAtUtc) {
      latencyMs = Date.parse(item.publishedAt) - Date.parse(item.scheduledAtUtc);
      latenciesMs.push(latencyMs);
      isOnTime = latencyMs >= -2000 && latencyMs <= OPTS.slaSeconds * 1000;
    }

    if (isPublished) deliveredCount++;
    if (isExactlyOnce) exactlyOnceCount++;
    if (isOnTime) onTimeCount++;

    if (!isPublished) failures.push(`#${meta.index} (${meta.reminderId}): status=${item.status}, lastError=${item.lastError || "none"}`);
    else if (!isExactlyOnce) failures.push(`#${meta.index} (${meta.reminderId}): attemptCount=${item.attemptCount}, uniqueSns=${uniqueSns}`);
    else if (!isOnTime) failures.push(`#${meta.index} (${meta.reminderId}): latency=${fmtSec(latencyMs)}s exceeded SLA <= ${OPTS.slaSeconds}s`);

    const schedShort = (item.scheduledAtUtc || meta.scheduledAtUtc || "-").slice(0, 19) + "Z";
    const pubShort = item.publishedAt || "-";
    const latStr = latencyMs === null ? "N/A" : fmtSec(latencyMs);
    console.log(
      `${padLeft(meta.index, 3)} | ${padRight(meta.reminderId, 36)} | ${padRight(item.timezone || meta.timezone, 16)} | ${padRight(schedShort, 20)} | ${padRight(pubShort, 24)} | ${padLeft(latStr, 7)} | ${padLeft(item.attemptCount ?? 0, 3)} | ${padRight(item.status, 10)} | ${isOnTime ? "YES" : "NO"}`
    );
  }
  console.log("----------------------------------------------------------------------------------------------------------------------------------");

  const sortedLat = [...latenciesMs].sort((a, b) => a - b);
  const avgMs = sortedLat.length ? sortedLat.reduce((acc, v) => acc + v, 0) / sortedLat.length : 0;
  const minMs = sortedLat.length ? sortedLat[0] : 0;
  const maxMs = sortedLat.length ? sortedLat[sortedLat.length - 1] : 0;
  const p50Ms = percentile(sortedLat, 50);
  const p95Ms = percentile(sortedLat, 95);

  console.log("\nDELIVERY LATENCY STATISTICS (Scheduled UTC -> SNS Published UTC)");
  console.log(`  Total Scheduled       : ${records.length}`);
  console.log(`  Delivered (PUBLISHED) : ${deliveredCount}/${records.length}`);
  console.log(`  Exactly-Once Verified : ${exactlyOnceCount}/${records.length} (unique snsMessageIds=${snsIds.size}, duplicateGuard=${idempotencyGuardPassed ? "PASS" : "FAIL"})`);
  console.log(`  On-Time (<= ${OPTS.slaSeconds}s SLA)  : ${onTimeCount}/${records.length}`);
  console.log(`  Min Latency           : ${fmtSec(minMs)} s (${Math.round(minMs)} ms)`);
  console.log(`  P50 (Median) Latency  : ${fmtSec(p50Ms)} s (${Math.round(p50Ms)} ms)`);
  console.log(`  Average Latency       : ${fmtSec(avgMs)} s (${Math.round(avgMs)} ms)`);
  console.log(`  P95 Latency           : ${fmtSec(p95Ms)} s (${Math.round(p95Ms)} ms)`);
  console.log(`  Max Latency           : ${fmtSec(maxMs)} s (${Math.round(maxMs)} ms)`);
  console.log("  Note                  : Measured latency covers EventBridge Scheduler trigger -> Lambda sender -> Amazon SNS publish.");
  console.log("                          End-to-end inbox receipt adds SNS -> SMTP/Gmail transit (typically +2s to +15s; cross-check email headers).");

  if (!idempotencyGuardPassed) failures.push("Duplicate send guard check failed.");

  console.log("\n========================================================================");
  if (failures.length === 0) {
    console.log(`SCALE VERIFICATION RESULT: PASS (${records.length}/${records.length} delivered exactly once on time)`);
    console.log("========================================================================");
    process.exit(0);
  } else {
    console.log(`SCALE VERIFICATION RESULT: FAIL (${failures.length} issue(s))`);
    for (const f of failures) console.log("  - " + f);
    console.log("========================================================================");
    process.exit(1);
  }
}

main().catch((err) => {
  console.error("FATAL:", err);
  process.exit(1);
});
