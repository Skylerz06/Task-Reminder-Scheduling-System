const CFG = window.APP_CONFIG || {};
const API_BASE = (CFG.apiBaseUrl || "").replace(/\/+$/, "");
const AWS_REGION = CFG.region || "us-east-1";
const DST_TIMEZONE = CFG.dstTimezone || (AWS_REGION === "us-west-2" ? "America/Los_Angeles" : "America/New_York");

const apiEndpointDisplay = document.getElementById("apiEndpointDisplay");
const formTitle = document.getElementById("formTitle");
const reminderForm = document.getElementById("reminderForm");
const editingIdInput = document.getElementById("editingId");
const subjectInput = document.getElementById("subject");
const messageInput = document.getElementById("message");
const timezoneSelect = document.getElementById("timezone");
const tzClockHint = document.getElementById("tzClockHint");
const scheduledAtInput = document.getElementById("scheduledAt");
const delayMinutesInput = document.getElementById("delayMinutes");
const exactTimeGroup = document.getElementById("exactTimeGroup");
const delayGroup = document.getElementById("delayGroup");
const submitBtn = document.getElementById("submitBtn");
const cancelEditBtn = document.getElementById("cancelEditBtn");
const formAlert = document.getElementById("formAlert");
const listAlert = document.getElementById("listAlert");
const statusFilter = document.getElementById("statusFilter");
const autoRefreshCheckbox = document.getElementById("autoRefresh");
const refreshBtn = document.getElementById("refreshBtn");
const reminderListEl = document.getElementById("reminderList");
const rawOutput = document.getElementById("rawOutput");

apiEndpointDisplay.textContent = API_BASE ? `${API_BASE} (${AWS_REGION})` : "Chưa cấu hình (thiếu config.js)";

// Chỉ cho phép đúng 2 timezone: UTC (mặc định AWS) và DST của region (us-east-1 / us-west-2)
timezoneSelect.innerHTML = `
  <option value="UTC" selected>UTC (Mặc định AWS)</option>
  <option value="${DST_TIMEZONE}">${DST_TIMEZONE} (DST — ${AWS_REGION})</option>
`;

let cachedItems = [];
let editingVersion = null;
let draftIdempotencyKey = generateKey();

function generateKey() {
  if (window.crypto && typeof window.crypto.randomUUID === "function") {
    return "web-" + window.crypto.randomUUID();
  }
  return "web-" + Date.now() + "-" + Math.random().toString(16).slice(2);
}

function showAlert(el, type, text) {
  el.className = "alert " + type;
  el.textContent = text;
}

function hideAlert(el) {
  el.className = "alert hidden";
}

function showRaw(label, status, data) {
  rawOutput.textContent = JSON.stringify({ request: label, httpStatus: status, response: data }, null, 2);
}

function escapeHtml(str) {
  return String(str ?? "").replace(/[&<>"']/g, (c) => ({
    "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;"
  }[c]));
}

function formatDateTimeInputInTz(date, timeZone) {
  const parts = new Intl.DateTimeFormat("en-US", {
    timeZone,
    year: "numeric",
    month: "2-digit",
    day: "2-digit",
    hour: "2-digit",
    minute: "2-digit",
    hourCycle: "h23",
  }).formatToParts(date);
  const m = Object.fromEntries(parts.map((p) => [p.type, p.value]));
  return `${m.year}-${m.month}-${m.day}T${m.hour}:${m.minute}`;
}

function updateClockHint() {
  const tz = timezoneSelect.value || "UTC";
  const nowStr = formatDateTimeInputInTz(new Date(), tz).replace("T", " ");
  tzClockHint.textContent = `— Hiện tại (${tz}): ${nowStr}`;
}

function getScheduleMode() {
  return document.querySelector('input[name="scheduleMode"]:checked').value;
}

function updateModeVisibility() {
  const mode = getScheduleMode();
  exactTimeGroup.classList.toggle("hidden", mode !== "exact");
  delayGroup.classList.toggle("hidden", mode !== "delay");
}

document.querySelectorAll('input[name="scheduleMode"]').forEach((r) => {
  r.addEventListener("change", () => {
    draftIdempotencyKey = generateKey();
    updateModeVisibility();
  });
});

timezoneSelect.addEventListener("change", () => {
  if (!editingIdInput.value) {
    draftIdempotencyKey = generateKey();
    scheduledAtInput.value = formatDateTimeInputInTz(new Date(Date.now() + 3 * 60000), timezoneSelect.value);
  }
  updateClockHint();
});

[subjectInput, messageInput, scheduledAtInput, delayMinutesInput].forEach((el) => {
  el.addEventListener("input", () => {
    if (!editingIdInput.value) draftIdempotencyKey = generateKey();
  });
});

function resetForm() {
  editingIdInput.value = "";
  editingVersion = null;
  draftIdempotencyKey = generateKey();
  formTitle.textContent = "Tạo lời nhắc mới";
  submitBtn.textContent = "Tạo lịch nhắc";
  cancelEditBtn.classList.add("hidden");
  reminderForm.reset();
  timezoneSelect.value = "UTC";
  scheduledAtInput.value = formatDateTimeInputInTz(new Date(Date.now() + 3 * 60000), "UTC");
  document.querySelector('input[name="scheduleMode"][value="exact"]').checked = true;
  updateModeVisibility();
  updateClockHint();
}

function startEdit(item) {
  editingIdInput.value = item.reminderId;
  editingVersion = item.version || 1;
  formTitle.textContent = `Chỉnh sửa lời nhắc: ${item.reminderId} (v${editingVersion})`;
  submitBtn.textContent = "Lưu thay đổi";
  cancelEditBtn.classList.remove("hidden");
  subjectInput.value = item.subject || "";
  messageInput.value = item.message || "";
  const tz = item.timezone === DST_TIMEZONE ? DST_TIMEZONE : "UTC";
  timezoneSelect.value = tz;
  document.querySelector('input[name="scheduleMode"][value="exact"]').checked = true;
  updateModeVisibility();
  if (item.scheduledAtUtc) {
    scheduledAtInput.value = formatDateTimeInputInTz(new Date(item.scheduledAtUtc), tz);
  } else {
    scheduledAtInput.value = formatDateTimeInputInTz(new Date(Date.now() + 3 * 60000), tz);
  }
  updateClockHint();
  hideAlert(formAlert);
  window.scrollTo({ top: 0, behavior: "smooth" });
}

function renderList(items) {
  cachedItems = items;
  if (!items.length) {
    reminderListEl.innerHTML = '<div class="item-meta">Chưa có reminder nào phù hợp bộ lọc.</div>';
    return;
  }
  reminderListEl.innerHTML = items.map((item) => {
    const badgeClass = ["SCHEDULED", "PUBLISHED", "CANCELLED", "PUBLISH_FAILED", "SCHEDULE_FAILED"].includes(item.status)
      ? "badge-" + item.status
      : "badge-OTHER";
    const canEdit = item.status === "SCHEDULED";
    const canSend = ["SCHEDULED", "PUBLISH_FAILED", "SCHEDULE_UNKNOWN"].includes(item.status);
    const canCancel = item.status === "SCHEDULED";

    return `
      <div class="reminder-item">
        <div class="item-head">
          <div class="item-title">${escapeHtml(item.subject || "(Tiêu đề mặc định)")}</div>
          <span class="badge ${badgeClass}">${escapeHtml(item.status)} • v${escapeHtml(item.version || 1)}</span>
        </div>
        ${item.message ? `<div class="item-msg">${escapeHtml(item.message)}</div>` : ""}
        <div class="item-meta">
          <div><strong>ID:</strong> <code>${escapeHtml(item.reminderId)}</code></div>
          <div><strong>Giờ hẹn (${escapeHtml(item.timezone || "UTC")}):</strong> ${escapeHtml(item.scheduledAtLocal || "-")} | <strong>UTC:</strong> ${escapeHtml(item.scheduledAtUtc || "-")}${item.dstAmbiguous ? " <em>(DST Fall Back - lần 1)</em>" : ""}</div>
          ${item.publishedAt ? `<div><strong>Đã gửi (UTC):</strong> ${escapeHtml(item.publishedAt)} | <strong>SNS ID:</strong> <code>${escapeHtml(item.snsMessageId || "-")}</code></div>` : ""}
          ${item.cancelledAt ? `<div><strong>Đã hủy (UTC):</strong> ${escapeHtml(item.cancelledAt)}</div>` : ""}
          ${item.lastError ? `<div style="color:#991b1b;"><strong>Lỗi gần nhất:</strong> ${escapeHtml(item.lastError)}</div>` : ""}
        </div>
        <div class="item-actions">
          <button type="button" class="btn-small gray-bg" data-action="view" data-id="${escapeHtml(item.reminderId)}">Xem chi tiết</button>
          <button type="button" class="btn-small amber-bg" data-action="edit" data-id="${escapeHtml(item.reminderId)}" ${canEdit ? "" : "disabled"}>Chỉnh sửa</button>
          <button type="button" class="btn-small teal-bg" data-action="send" data-id="${escapeHtml(item.reminderId)}" ${canSend ? "" : "disabled"}>Gửi ngay</button>
          <button type="button" class="btn-small red-bg" data-action="cancel" data-id="${escapeHtml(item.reminderId)}" ${canCancel ? "" : "disabled"}>Hủy lịch</button>
        </div>
      </div>
    `;
  }).join("");
}

async function fetchReminders(silent = false) {
  if (!silent) hideAlert(listAlert);
  const status = statusFilter.value;
  const query = status ? `?status=${encodeURIComponent(status)}` : "";
  try {
    const res = await fetch(`${API_BASE}/reminders${query}`);
    const data = await res.json().catch(() => ({}));
    if (!silent) showRaw(`GET /reminders${query}`, res.status, data);
    if (!res.ok) {
      showAlert(listAlert, "error", data.error || `Lỗi HTTP ${res.status}`);
      return;
    }
    renderList(data.items || []);
  } catch (err) {
    showAlert(listAlert, "error", "Không tải được danh sách: " + err.message);
  }
}

reminderForm.addEventListener("submit", async (e) => {
  e.preventDefault();
  submitBtn.disabled = true;
  hideAlert(formAlert);

  const editingId = editingIdInput.value.trim();
  const payload = {
    subject: subjectInput.value.trim(),
    message: messageInput.value.trim(),
    timezone: timezoneSelect.value,
  };
  if (getScheduleMode() === "exact") {
    if (!scheduledAtInput.value) {
      showAlert(formAlert, "error", "Vui lòng chọn ngày giờ gửi.");
      submitBtn.disabled = false;
      return;
    }
    payload.scheduledAt = scheduledAtInput.value.length === 16
      ? scheduledAtInput.value + ":00"
      : scheduledAtInput.value;
  } else {
    payload.delayMinutes = Number(delayMinutesInput.value);
  }

  const headers = { "Content-Type": "application/json" };
  if (editingId) {
    payload.expectedVersion = editingVersion || 1;
  } else {
    headers["Idempotency-Key"] = draftIdempotencyKey;
  }

  const method = editingId ? "PUT" : "POST";
  const url = editingId
    ? `${API_BASE}/reminders/${encodeURIComponent(editingId)}`
    : `${API_BASE}/reminders`;

  try {
    const res = await fetch(url, { method, headers, body: JSON.stringify(payload) });
    const data = await res.json().catch(() => ({}));
    showRaw(`${method} ${editingId ? "/reminders/" + editingId : "/reminders"}`, res.status, data);
    if (!res.ok) {
      showAlert(formAlert, "error", data.error || `Lỗi HTTP ${res.status}`);
      if (res.status === 409) await fetchReminders(true);
      return;
    }
    showAlert(
      formAlert,
      "success",
      editingId
        ? `Đã cập nhật reminder ${data.reminderId} (v${data.version}, ${data.scheduledAtLocal} ${data.timezone}).`
        : `Đã tạo reminder ${data.reminderId} ${data.idempotentReplay ? "(idempotent replay)" : ""} — ${data.scheduledAtLocal} ${data.timezone}.`
    );
    resetForm();
    await fetchReminders(true);
  } catch (err) {
    showAlert(formAlert, "error", "Không gọi được API: " + err.message);
  } finally {
    submitBtn.disabled = false;
  }
});

cancelEditBtn.addEventListener("click", () => {
  resetForm();
  hideAlert(formAlert);
});

reminderListEl.addEventListener("click", async (e) => {
  const btn = e.target.closest("[data-action]");
  if (!btn || btn.disabled) return;
  const action = btn.getAttribute("data-action");
  const id = btn.getAttribute("data-id");

  if (action === "edit") {
    const found = cachedItems.find((x) => x.reminderId === id);
    if (found) startEdit(found);
    return;
  }

  btn.disabled = true;
  hideAlert(listAlert);
  try {
    if (action === "view") {
      const res = await fetch(`${API_BASE}/reminders/${encodeURIComponent(id)}`);
      const data = await res.json().catch(() => ({}));
      showRaw(`GET /reminders/${id}`, res.status, data);
      if (!res.ok) showAlert(listAlert, "error", data.error || `Lỗi HTTP ${res.status}`);
    } else if (action === "send") {
      const res = await fetch(`${API_BASE}/reminders/${encodeURIComponent(id)}/send`, { method: "POST" });
      const data = await res.json().catch(() => ({}));
      showRaw(`POST /reminders/${id}/send`, res.status, data);
      if (!res.ok) {
        showAlert(listAlert, "error", data.error || `Lỗi HTTP ${res.status}`);
        if (res.status === 409) await fetchReminders(true);
      } else {
        showAlert(listAlert, "success", data.skipped ? "Reminder này đã gửi trước đó (skipped)." : "Đã gửi email thành công!");
        await fetchReminders(true);
      }
    } else if (action === "cancel") {
      if (!confirm(`Hủy lịch nhắc ${id}?`)) {
        btn.disabled = false;
        return;
      }
      const res = await fetch(`${API_BASE}/reminders/${encodeURIComponent(id)}`, { method: "DELETE" });
      const data = await res.json().catch(() => ({}));
      showRaw(`DELETE /reminders/${id}`, res.status, data);
      if (!res.ok) {
        showAlert(listAlert, "error", data.error || `Lỗi HTTP ${res.status}`);
        if (res.status === 409) await fetchReminders(true);
      } else {
        showAlert(listAlert, "success", data.alreadyCancelled ? `Reminder ${id} đã được hủy trước đó.` : `Đã hủy lịch reminder ${id}.`);
        await fetchReminders(true);
      }
    }
  } catch (err) {
    showAlert(listAlert, "error", "Lỗi kết nối API: " + err.message);
  } finally {
    btn.disabled = false;
  }
});

statusFilter.addEventListener("change", () => fetchReminders(false));
refreshBtn.addEventListener("click", () => fetchReminders(false));

setInterval(() => {
  updateClockHint();
  if (autoRefreshCheckbox.checked) {
    fetchReminders(true);
  }
}, 15000);

resetForm();
fetchReminders(false);
