const CFG = window.APP_CONFIG || {};
const API_BASE = (CFG.apiBaseUrl || "").replace(/\/+$/, "");
const AWS_REGION = CFG.region || "us-east-1";
const DST_TIMEZONE = CFG.dstTimezone || (AWS_REGION === "us-west-2" ? "America/Los_Angeles" : "America/New_York");
const VN_TIMEZONE = "Asia/Ho_Chi_Minh"; // UTC+7

const WEEKDAYS = ["SUN", "MON", "TUE", "WED", "THU", "FRI", "SAT"];
const MONTHS_LONG = [
  "January", "February", "March", "April", "May", "June",
  "July", "August", "September", "October", "November", "December",
];
const MONTHS_SHORT = [
  "Jan", "Feb", "Mar", "Apr", "May", "Jun",
  "Jul", "Aug", "Sep", "Oct", "Nov", "Dec",
];
const DAYS_LONG = [
  "Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday",
];

// DOM elements
const menuToggleBtn = document.getElementById("menuToggleBtn");
const historyDrawer = document.getElementById("historyDrawer");
const closeDrawerBtn = document.getElementById("closeDrawerBtn");
const historyCount = document.getElementById("historyCount");
const historyList = document.getElementById("historyList");

const brandDayNum = document.getElementById("brandDayNum");
const todayBtn = document.getElementById("todayBtn");
const prevMonthBtn = document.getElementById("prevMonthBtn");
const nextMonthBtn = document.getElementById("nextMonthBtn");
const monthLabel = document.getElementById("monthLabel");
const liveClock = document.getElementById("liveClock");
const viewTimezoneSelect = document.getElementById("viewTimezoneSelect");
const statusFilter = document.getElementById("statusFilter");
const refreshBtn = document.getElementById("refreshBtn");
const createFabBtn = document.getElementById("createFabBtn");
const calendarGrid = document.getElementById("calendarGrid");

const modalBackdrop = document.getElementById("modalBackdrop");
const reminderModal = document.getElementById("reminderModal");
const closeModalBtn = document.getElementById("closeModalBtn");
const modalStatusBadge = document.getElementById("modalStatusBadge");
const reminderForm = document.getElementById("reminderForm");
const editingIdInput = document.getElementById("editingId");
const subjectInput = document.getElementById("subject");
const humanDateLabel = document.getElementById("humanDateLabel");
const exactTimeControls = document.getElementById("exactTimeControls");
const delayControls = document.getElementById("delayControls");
const dateInput = document.getElementById("dateInput");
const timeInput = document.getElementById("timeInput");
const timezoneSelect = document.getElementById("timezoneSelect");
const delayMinutesInput = document.getElementById("delayMinutesInput");
const delayTimezoneMirror = document.getElementById("delayTimezoneMirror");
const timePreviewBox = document.getElementById("timePreviewBox");
const previewLocalLabel = document.getElementById("previewLocalLabel");
const previewLocalValue = document.getElementById("previewLocalValue");
const previewUtcValue = document.getElementById("previewUtcValue");
const tzClockHint = document.getElementById("tzClockHint");
const toggleModeBtn = document.getElementById("toggleModeBtn");
const messageInput = document.getElementById("message");
const detailMeta = document.getElementById("detailMeta");
const modalAlert = document.getElementById("modalAlert");
const sendNowBtn = document.getElementById("sendNowBtn");
const cancelReminderBtn = document.getElementById("cancelReminderBtn");
const saveBtn = document.getElementById("saveBtn");
const toastEl = document.getElementById("toast");

const subscriptionPanel = document.getElementById("subscriptionPanel");
const subscriptionStatus = document.getElementById("subscriptionStatus");
const subscriptionEmail = document.getElementById("subscriptionEmail");
const subscriptionHelp = document.getElementById("subscriptionHelp");
const resendSubscription = document.getElementById("resendSubscription");
let subscribed = false;
let authenticated = false;

async function apiFetch(url, options = {}) {
  let token;
  try { token = await window.ReminderAuth.accessToken(); } catch (error) {
    authenticated = false; reminders = []; document.querySelector(".app-shell").hidden = true;
    document.getElementById("welcome").hidden = false; document.getElementById("authError").textContent = error.message; throw error;
  }
  const headers = new Headers(options.headers || {});
  headers.set("Authorization", "Bearer " + token);
  return fetch(url, { ...options, headers });
}
async function updateSubscription(method = "GET") {
  subscriptionStatus.textContent = "Đang kiểm tra…";
  try {
    const response = await apiFetch(API_BASE + "/subscription", { method });
    const data = await response.json().catch(() => ({}));
    if (!response.ok) throw new Error(data.error || "HTTP " + response.status);
    subscribed = data.status === "SUBSCRIBED";
    subscriptionEmail.textContent = data.email || "";
    subscriptionStatus.textContent = subscribed ? "Đã đăng ký" : data.status === "PENDING_CONFIRMATION" ? "Đang chờ xác nhận" : "Chưa đăng ký";
    subscriptionHelp.hidden = subscribed;
    resendSubscription.hidden = subscribed;
    createFabBtn.disabled = !subscribed;
    if (!subscribed) subscriptionPanel.hidden = false;
  } catch (error) {
    subscribed = false;
    createFabBtn.disabled = true;
    subscriptionPanel.hidden = false;
    subscriptionStatus.textContent = "Không thể kiểm tra: " + error.message;
  }
}
document.getElementById("subscriptionBtn").addEventListener("click", () => { subscriptionPanel.hidden = false; updateSubscription(); });
document.getElementById("closeSubscription").addEventListener("click", () => { subscriptionPanel.hidden = true; });
document.getElementById("refreshSubscription").addEventListener("click", () => updateSubscription());
resendSubscription.addEventListener("click", () => updateSubscription("POST"));
document.getElementById("logoutBtn").addEventListener("click", () => window.ReminderAuth.logout());
for (const [id, signup] of [["loginBtn", false], ["signupBtn", true]]) {
  document.getElementById(id).addEventListener("click", () => window.ReminderAuth.start(signup).catch(error => {
    document.getElementById("authError").textContent = error.message;
  }));
}

// UI supports UTC+7 (normalized to UTC for AWS backend) and Regional DST
function populateTzOptions(selectEl) {
  selectEl.innerHTML = `
    <option value="${VN_TIMEZONE}">UTC+7 (Việt Nam)</option>
    <option value="${DST_TIMEZONE}">DST (${DST_TIMEZONE})</option>
  `;
}

populateTzOptions(viewTimezoneSelect);
populateTzOptions(timezoneSelect);
populateTzOptions(delayTimezoneMirror);

// State
let viewTz = VN_TIMEZONE; // Default display: UTC+7
let reminders = [];
let editingVersion = null;
let scheduleMode = "exact"; // "exact" | "delay"
let draftCellYmd = null;
let draftIdempotencyKey = generateKey();
let toastTimer = null;

function generateKey() {
  if (window.crypto && typeof window.crypto.randomUUID === "function") {
    return "web-" + window.crypto.randomUUID();
  }
  return "web-" + Date.now() + "-" + Math.random().toString(16).slice(2);
}

function escapeHtml(str) {
  return String(str ?? "").replace(/[&<>"']/g, (c) => ({
    "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;",
  }[c]));
}

function pad2(n) {
  return String(n).padStart(2, "0");
}

function tzDisplayName(tz) {
  return tz === DST_TIMEZONE ? `DST (${DST_TIMEZONE})` : "UTC+7";
}

function getDatePartsInTz(date, timeZone) {
  const parts = new Intl.DateTimeFormat("en-US", {
    timeZone,
    year: "numeric",
    month: "2-digit",
    day: "2-digit",
    hour: "2-digit",
    minute: "2-digit",
    second: "2-digit",
    hourCycle: "h23",
  }).formatToParts(date);
  const m = Object.fromEntries(parts.map((p) => [p.type, p.value]));
  return {
    year: Number(m.year),
    month: Number(m.month),
    day: Number(m.day),
    ymd: `${m.year}-${m.month}-${m.day}`,
    hm: `${m.hour}:${m.minute}`,
    hms: `${m.hour}:${m.minute}:${m.second}`,
    isoLocal: `${m.year}-${m.month}-${m.day}T${m.hour}:${m.minute}:${m.second}`,
  };
}

function getTimeZoneOffsetMs(utcDate, timeZone) {
  const parts = new Intl.DateTimeFormat("en-US", {
    timeZone,
    year: "numeric",
    month: "2-digit",
    day: "2-digit",
    hour: "2-digit",
    minute: "2-digit",
    second: "2-digit",
    hourCycle: "h23",
  }).formatToParts(utcDate);
  const map = Object.fromEntries(parts.map((p) => [p.type, Number(p.value)]));
  const asUtc = Date.UTC(map.year, map.month - 1, map.day, map.hour, map.minute, map.second);
  return asUtc - utcDate.getTime();
}

// Convert wall-clock YYYY-MM-DD + HH:mm in given TZ (UTC+7 or DST) into UTC Date (handles DST gaps & fall-back)
function resolveWallClockToUtc(ymd, hm, timeZone) {
  if (!ymd || !hm || !/^\d{4}-\d{2}-\d{2}$/.test(ymd) || !/^\d{2}:\d{2}/.test(hm)) {
    return { error: "Chọn đầy đủ ngày và giờ" };
  }
  const [Y, M, D] = ymd.split("-").map(Number);
  const [h, min] = hm.slice(0, 5).split(":").map(Number);
  const localExpression = `${ymd}T${pad2(h)}:${pad2(min)}:00`;

  if (timeZone === VN_TIMEZONE) {
    const utcDate = new Date(`${localExpression}+07:00`);
    return { utcDate, localExpression, dstAmbiguous: false };
  }

  const wallMs = Date.UTC(Y, M - 1, D, h, min, 0);
  const offBefore = getTimeZoneOffsetMs(new Date(wallMs - 24 * 3600_000), timeZone);
  const offAfter = getTimeZoneOffsetMs(new Date(wallMs + 24 * 3600_000), timeZone);
  const candidates = [];
  for (const off of new Set([offBefore, offAfter])) {
    const cand = new Date(wallMs - off);
    if (getDatePartsInTz(cand, timeZone).isoLocal === localExpression) {
      candidates.push(cand);
    }
  }
  if (candidates.length === 0) {
    return { error: `Giờ ${ymd} ${pad2(h)}:${pad2(min)} không tồn tại do DST Spring Forward.` };
  }
  candidates.sort((a, b) => a.getTime() - b.getTime());
  return {
    utcDate: candidates[0],
    localExpression,
    dstAmbiguous: candidates.length > 1,
  };
}

function formatUtcDisplay(date) {
  const p = getDatePartsInTz(date, "UTC");
  return `${p.ymd} ${p.hms} UTC`;
}

function formatItemScheduleTimes(item) {
  const isDst = item.timezone === DST_TIMEZONE;
  const displayTz = isDst ? DST_TIMEZONE : VN_TIMEZONE;
  const label = isDst ? `DST (${DST_TIMEZONE})` : "UTC+7";

  if (item.scheduledAtUtc) {
    const dt = new Date(item.scheduledAtUtc);
    const localP = getDatePartsInTz(dt, displayTz);
    const utcP = getDatePartsInTz(dt, "UTC");
    return {
      label,
      localText: `${localP.ymd} ${localP.hm}${item.dstAmbiguous ? " (DST Fall Back)" : ""}`,
      utcText: `${utcP.ymd} ${utcP.hm} UTC`,
    };
  }
  return {
    label,
    localText: (item.scheduledAtLocal || "-").replace("T", " ").slice(0, 16),
    utcText: "-",
  };
}

function formatHumanDate(ymd) {
  if (!ymd || !/^\d{4}-\d{2}-\d{2}$/.test(ymd)) return "";
  const [y, m, d] = ymd.split("-").map(Number);
  const dt = new Date(Date.UTC(y, m - 1, d));
  return `${DAYS_LONG[dt.getUTCDay()]}, ${MONTHS_LONG[m - 1]} ${d}, ${y}`;
}

function showToast(text, isError = false) {
  toastEl.textContent = text;
  toastEl.className = "toast" + (isError ? " error" : "");
  clearTimeout(toastTimer);
  toastTimer = setTimeout(() => {
    toastEl.classList.add("hidden");
  }, 3600);
}

function showModalError(text) {
  modalAlert.textContent = text;
  modalAlert.classList.remove("hidden");
}

function hideModalError() {
  modalAlert.classList.add("hidden");
  modalAlert.textContent = "";
}

// Initialize current view year/month from "today" in viewTz
const initNow = getDatePartsInTz(new Date(), viewTz);
let viewYear = initNow.year;
let viewMonth = initNow.month - 1;

function updateLiveClock() {
  const nowView = getDatePartsInTz(new Date(), viewTz);
  liveClock.textContent = `${tzDisplayName(viewTz)} • ${nowView.ymd} ${nowView.hm}`;
  brandDayNum.textContent = String(nowView.day);

  if (!reminderModal.classList.contains("hidden")) {
    updateModalTimeHint();
  }
}

function updateModalTimeHint() {
  const tz = timezoneSelect.value || VN_TIMEZONE;
  const nowParts = getDatePartsInTz(new Date(), tz);
  tzClockHint.textContent = `Does not repeat • Hiện tại (${tzDisplayName(tz)}): ${nowParts.ymd} ${nowParts.hm}`;
  previewLocalLabel.textContent = `Giờ hẹn (${tzDisplayName(tz)}):`;

  if (scheduleMode === "exact") {
    humanDateLabel.textContent = formatHumanDate(dateInput.value) || "Chọn ngày gửi";
    const resolved = resolveWallClockToUtc(dateInput.value, timeInput.value, tz);
    if (resolved.error) {
      timePreviewBox.classList.add("invalid");
      previewLocalValue.textContent = resolved.error;
      previewUtcValue.textContent = "Không hợp lệ";
    } else {
      timePreviewBox.classList.remove("invalid");
      previewLocalValue.textContent =
        `${dateInput.value} ${timeInput.value.slice(0, 5)}` +
        (resolved.dstAmbiguous ? " (DST Fall Back — lần 1)" : "");
      previewUtcValue.textContent = formatUtcDisplay(resolved.utcDate);
    }
  } else {
    const mins = Math.min(60, Math.max(1, Number(delayMinutesInput.value) || 1));
    humanDateLabel.textContent = `Gửi sau ${mins} phút (${tzDisplayName(tz)})`;
    const due = new Date((Math.floor((Date.now() + mins * 60000) / 60000) + 1) * 60000);
    const localP = getDatePartsInTz(due, tz);
    timePreviewBox.classList.remove("invalid");
    previewLocalValue.textContent = `${localP.ymd} ${localP.hm}`;
    previewUtcValue.textContent = formatUtcDisplay(due);
  }
}

// Drawer toggle
function setDrawerOpen(open) {
  historyDrawer.classList.toggle("hidden", !open);
  menuToggleBtn.classList.toggle("active", open);
  menuToggleBtn.setAttribute("aria-expanded", String(open));
}

menuToggleBtn.addEventListener("click", () => {
  const isClosed = historyDrawer.classList.contains("hidden");
  setDrawerOpen(isClosed);
});

closeDrawerBtn.addEventListener("click", () => setDrawerOpen(false));

function renderHistoryList() {
  historyCount.textContent = String(reminders.length);
  if (!reminders.length) {
    historyList.innerHTML = '<div class="history-empty">Chưa có lời nhắc nào trong lịch sử.</div>';
    return;
  }

  historyList.innerHTML = reminders.map((item) => {
    const st = item.status || "UNKNOWN";
    const stKey = ["SCHEDULED", "PUBLISHED", "CANCELLED", "PUBLISH_FAILED", "SCHEDULE_FAILED", "SENDING", "SKIPPED_UNSUBSCRIBED"].includes(st)
      ? st
      : "OTHER";
    const times = formatItemScheduleTimes(item);

    return `
      <button type="button" class="history-card hc-${stKey}" data-history-id="${escapeHtml(item.reminderId)}">
        <div class="history-card-top">
          <span class="history-title">${escapeHtml(item.subject || "(No title)")}</span>
          <span class="status-pill st-${stKey === "SENDING" ? "OTHER" : stKey}">${escapeHtml(st)}</span>
        </div>
        <div class="history-time-block">
          <div class="history-time-row">
            <span>Giờ hẹn (${escapeHtml(times.label)}):</span>
            <strong>${escapeHtml(times.localText)}</strong>
          </div>
          <div class="history-time-row">
            <span>Chuẩn hóa UTC:</span>
            <code>${escapeHtml(times.utcText)}</code>
          </div>
        </div>
      </button>
    `;
  }).join("");
}

historyList.addEventListener("click", (e) => {
  const card = e.target.closest("[data-history-id]");
  if (!card) return;
  const id = card.getAttribute("data-history-id");
  const item = reminders.find((r) => r.reminderId === id);
  if (!item) return;

  if (item.scheduledAtUtc) {
    const p = getDatePartsInTz(new Date(item.scheduledAtUtc), viewTz);
    viewYear = p.year;
    viewMonth = p.month - 1;
    renderCalendar();
    const cell = calendarGrid.querySelector(`.day-cell[data-date="${p.ymd}"]`);
    openEditModal(item, cell);
  } else {
    openEditModal(item, null);
  }
});

function groupRemindersByDate() {
  const map = new Map();
  for (const item of reminders) {
    let ymd = null;
    let hm = "";
    if (item.scheduledAtUtc) {
      const p = getDatePartsInTz(new Date(item.scheduledAtUtc), viewTz);
      ymd = p.ymd;
      hm = p.hm;
    } else if (item.scheduledAtLocal) {
      ymd = item.scheduledAtLocal.slice(0, 10);
      hm = item.scheduledAtLocal.slice(11, 16);
    }
    if (!ymd) continue;
    if (!map.has(ymd)) map.set(ymd, []);
    map.get(ymd).push({ item, hm });
  }
  for (const list of map.values()) {
    list.sort((a, b) => (a.item.scheduledAtUtc || "").localeCompare(b.item.scheduledAtUtc || ""));
  }
  return map;
}

function renderCalendar() {
  monthLabel.textContent = `${MONTHS_LONG[viewMonth]} ${viewYear}`;
  const todayYmd = getDatePartsInTz(new Date(), viewTz).ymd;
  const byDate = groupRemindersByDate();

  const firstOfMonth = new Date(Date.UTC(viewYear, viewMonth, 1));
  const startDow = firstOfMonth.getUTCDay();
  const daysInMonth = new Date(Date.UTC(viewYear, viewMonth + 1, 0)).getUTCDate();
  const totalCells = startDow + daysInMonth > 35 ? 42 : 35;

  const startDate = new Date(Date.UTC(viewYear, viewMonth, 1 - startDow));
  const cellsHtml = [];

  for (let i = 0; i < totalCells; i++) {
    const d = new Date(startDate.getTime() + i * 86400000);
    const y = d.getUTCFullYear();
    const m = d.getUTCMonth();
    const day = d.getUTCDate();
    const ymd = `${y}-${pad2(m + 1)}-${pad2(day)}`;
    const isCurrentMonth = m === viewMonth && y === viewYear;
    const isToday = ymd === todayYmd;
    const dayText = day === 1 ? `${MONTHS_SHORT[m]} 1` : String(day);

    const dayItems = byDate.get(ymd) || [];
    const pillsHtml = dayItems.map(({ item, hm }) => {
      const statusClass = ["SCHEDULED", "PUBLISHED", "CANCELLED", "PUBLISH_FAILED", "SCHEDULE_FAILED", "SENDING", "SKIPPED_UNSUBSCRIBED"].includes(item.status)
        ? `status-${item.status}`
        : "status-OTHER";
      const titleText = item.subject || "(No title)";
      const times = formatItemScheduleTimes(item);
      const tooltip = `${titleText} [${item.status}]\n${times.label}: ${times.localText}\nUTC: ${times.utcText}`;
      return `
        <button type="button" class="event-pill ${statusClass}" data-reminder-id="${escapeHtml(item.reminderId)}" title="${escapeHtml(tooltip)}">
          <span class="pill-time">${escapeHtml(hm)}</span>
          <span class="pill-title">${escapeHtml(titleText)}</span>
        </button>
      `;
    });

    if (draftCellYmd === ymd && !editingIdInput.value) {
      const previewTitle = subjectInput.value.trim() || "(No title)";
      pillsHtml.unshift(`
        <div class="event-pill draft-pill" id="draftPreviewPill">
          <span class="pill-title">${escapeHtml(previewTitle)}</span>
        </div>
      `);
    }

    const classes = ["day-cell"];
    if (!isCurrentMonth) classes.push("other-month");
    if (isToday) classes.push("is-today");

    cellsHtml.push(`
      <div class="${classes.join(" ")}" data-date="${ymd}" data-col="${i % 7}" role="gridcell">
        <div class="day-header">
          ${i < 7 ? `<div class="weekday-label">${WEEKDAYS[i]}</div>` : ""}
          <span class="day-number">${dayText}</span>
        </div>
        <div class="day-events">
          ${pillsHtml.join("")}
        </div>
      </div>
    `);
  }

  calendarGrid.innerHTML = cellsHtml.join("");
}

function positionModal(anchorEl) {
  const modalWidth = Math.min(475, window.innerWidth - 24);
  const modalHeight = Math.min(reminderModal.offsetHeight || 480, window.innerHeight - 24);

  if (!anchorEl || window.innerWidth < 840) {
    reminderModal.style.left = `${Math.max(12, Math.round((window.innerWidth - modalWidth) / 2))}px`;
    reminderModal.style.top = `${Math.max(12, Math.round((window.innerHeight - modalHeight) / 2))}px`;
    return;
  }

  const rect = anchorEl.getBoundingClientRect();
  const gap = 12;
  let left;
  if (rect.left >= modalWidth + gap + 12) {
    left = rect.left - modalWidth - gap;
  } else if (window.innerWidth - rect.right >= modalWidth + gap + 12) {
    left = rect.right + gap;
  } else {
    left = Math.round((window.innerWidth - modalWidth) / 2);
  }
  const top = Math.min(
    Math.max(16, rect.top - 40),
    window.innerHeight - modalHeight - 16
  );

  reminderModal.style.left = `${Math.max(12, Math.round(left))}px`;
  reminderModal.style.top = `${Math.max(12, Math.round(top))}px`;
}

function setScheduleMode(mode) {
  scheduleMode = mode;
  exactTimeControls.classList.toggle("hidden", mode !== "exact");
  delayControls.classList.toggle("hidden", mode !== "delay");
  toggleModeBtn.textContent = mode === "exact" ? "Hoặc gửi sau X phút" : "Chọn ngày & giờ cụ thể";
  updateModalTimeHint();
}

function setFormReadOnly(readOnly) {
  subjectInput.disabled = readOnly;
  dateInput.disabled = readOnly;
  timeInput.disabled = readOnly;
  timezoneSelect.disabled = readOnly;
  delayMinutesInput.disabled = readOnly;
  delayTimezoneMirror.disabled = readOnly;
  messageInput.disabled = readOnly;
  toggleModeBtn.classList.toggle("hidden", readOnly);
}

function openCreateModal(ymd, anchorEl) {
  if (!subscribed) { subscriptionPanel.hidden = false; updateSubscription(); return; }
  editingIdInput.value = "";
  editingVersion = null;
  draftIdempotencyKey = generateKey();
  draftCellYmd = ymd;

  modalStatusBadge.classList.add("hidden");
  detailMeta.classList.add("hidden");
  sendNowBtn.classList.add("hidden");
  cancelReminderBtn.classList.add("hidden");
  saveBtn.classList.remove("hidden");
  saveBtn.disabled = false;
  saveBtn.textContent = "Save";

  setFormReadOnly(false);
  setScheduleMode("exact");
  hideModalError();

  subjectInput.value = "";
  messageInput.value = "";
  timezoneSelect.value = viewTz;
  delayTimezoneMirror.value = viewTz;

  const nowParts = getDatePartsInTz(new Date(), viewTz);
  if (ymd === nowParts.ymd) {
    const plus5 = getDatePartsInTz(new Date(Date.now() + 5 * 60000), viewTz);
    dateInput.value = plus5.ymd;
    timeInput.value = plus5.hm;
    draftCellYmd = plus5.ymd;
  } else {
    dateInput.value = ymd;
    timeInput.value = "09:00";
  }

  renderCalendar();
  const refreshedAnchor = anchorEl
    ? calendarGrid.querySelector(`.day-cell[data-date="${draftCellYmd}"]`)
    : null;

  modalBackdrop.classList.remove("hidden");
  reminderModal.classList.remove("hidden");
  updateModalTimeHint();
  positionModal(refreshedAnchor);
  subjectInput.focus();
}

function openEditModal(item, anchorEl) {
  editingIdInput.value = item.reminderId;
  editingVersion = item.version || 1;
  draftCellYmd = null;
  hideModalError();

  const uiTz = item.timezone === DST_TIMEZONE ? DST_TIMEZONE : VN_TIMEZONE;
  timezoneSelect.value = uiTz;
  delayTimezoneMirror.value = uiTz;

  subjectInput.value = item.subject || "";
  messageInput.value = item.message || "";

  if (item.scheduledAtUtc) {
    const parts = getDatePartsInTz(new Date(item.scheduledAtUtc), uiTz);
    dateInput.value = parts.ymd;
    timeInput.value = parts.hm;
  } else if (item.scheduledAtLocal) {
    dateInput.value = item.scheduledAtLocal.slice(0, 10);
    timeInput.value = item.scheduledAtLocal.slice(11, 16);
  }

  setScheduleMode("exact");

  const st = item.status || "UNKNOWN";
  const stClass = ["SCHEDULED", "PUBLISHED", "CANCELLED", "PUBLISH_FAILED", "SCHEDULE_FAILED", "SKIPPED_UNSUBSCRIBED"].includes(st)
    ? `st-${st}`
    : "st-OTHER";
  modalStatusBadge.className = `status-pill ${stClass}`;
  modalStatusBadge.textContent = `${st} • v${editingVersion}`;

  const canEdit = st === "SCHEDULED";
  const canSend = ["SCHEDULED", "PUBLISH_FAILED", "SCHEDULE_UNKNOWN"].includes(st);
  const canCancel = st === "SCHEDULED";

  setFormReadOnly(!canEdit);
  saveBtn.classList.toggle("hidden", !canEdit);
  saveBtn.disabled = false;
  saveBtn.textContent = "Save";

  sendNowBtn.classList.toggle("hidden", !canSend);
  sendNowBtn.disabled = false;
  cancelReminderBtn.classList.toggle("hidden", !canCancel);
  cancelReminderBtn.disabled = false;

  const times = formatItemScheduleTimes(item);
  const metaLines = [
    `<div><strong>ID:</strong> <code>${escapeHtml(item.reminderId)}</code></div>`,
    `<div><strong>Giờ hẹn (${escapeHtml(times.label)}):</strong> ${escapeHtml(times.localText)}</div>`,
    `<div><strong>Chuẩn hóa UTC:</strong> <code>${escapeHtml(item.scheduledAtUtc || times.utcText)}</code></div>`,
  ];
  if (item.publishedAt) {
    metaLines.push(`<div><strong>Published (UTC):</strong> ${escapeHtml(item.publishedAt)}</div>`);
  }
  if (item.snsMessageId) {
    metaLines.push(`<div><strong>SNS MessageId:</strong> <code>${escapeHtml(item.snsMessageId)}</code></div>`);
  }
  if (item.cancelledAt) {
    metaLines.push(`<div><strong>Cancelled (UTC):</strong> ${escapeHtml(item.cancelledAt)}</div>`);
  }
  if (item.lastError) {
    metaLines.push(`<div style="color:#a50e0e;"><strong>Last Error:</strong> ${escapeHtml(item.lastError)}</div>`);
  }
  detailMeta.innerHTML = metaLines.join("");
  detailMeta.classList.remove("hidden");

  modalBackdrop.classList.remove("hidden");
  reminderModal.classList.remove("hidden");
  updateModalTimeHint();
  positionModal(anchorEl);
}

function closeModal() {
  const hadDraft = Boolean(draftCellYmd);
  draftCellYmd = null;
  editingIdInput.value = "";
  editingVersion = null;
  modalBackdrop.classList.add("hidden");
  reminderModal.classList.add("hidden");
  hideModalError();
  if (hadDraft) renderCalendar();
}

// API interactions
async function fetchReminders(silent = false) {
  if (!API_BASE) {
    renderCalendar();
    renderHistoryList();
    if (!silent) showToast("Chưa có web/config.js (API endpoint). Chạy setup_web_s3.sh để tạo.", true);
    return;
  }
  const status = statusFilter.value;
  const query = status ? `?status=${encodeURIComponent(status)}` : "";
  try {
    const res = await apiFetch(`${API_BASE}/reminders${query}`);
    const data = await res.json().catch(() => ({}));
    if (!res.ok) {
      if (!silent) showToast(data.error || `Không tải được dữ liệu (HTTP ${res.status})`, true);
      return;
    }
    reminders = data.items || [];
    renderCalendar();
    renderHistoryList();
  } catch (err) {
    if (!silent) showToast("Lỗi kết nối API: " + err.message, true);
  }
}

reminderForm.addEventListener("submit", async (e) => {
  e.preventDefault();
  hideModalError();

  const subject = subjectInput.value.trim();
  const message = messageInput.value.trim();
  if (!subject) {
    showModalError("Vui lòng nhập tiêu đề (title).");
    subjectInput.focus();
    return;
  }
  if (!message) {
    showModalError("Vui lòng nhập nội dung mô tả (description).");
    messageInput.focus();
    return;
  }
  if (!API_BASE) {
    showModalError("Chưa cấu hình API endpoint (thiếu web/config.js).");
    return;
  }

  const editingId = editingIdInput.value.trim();
  if (!editingId && !subscribed) { subscriptionPanel.hidden = false; showModalError("Vui lòng xác nhận đăng ký email trước khi tạo lời nhắc."); return; }
  const selectedUiTz = timezoneSelect.value || VN_TIMEZONE;
  const isDst = selectedUiTz === DST_TIMEZONE;

  // Backend strictly accepts UTC (for normalized UTC+7) or regional DST timezone
  const payload = {
    subject,
    message,
    timezone: isDst ? DST_TIMEZONE : "UTC",
  };

  if (scheduleMode === "exact") {
    if (!dateInput.value || !timeInput.value) {
      showModalError("Vui lòng chọn đầy đủ ngày và giờ gửi.");
      return;
    }
    const baseLocal = `${dateInput.value}T${timeInput.value.slice(0, 5)}:00`;
    // For UTC+7: pass explicit +07:00 offset so backend normalizes cleanly to UTC
    // For DST: pass wall-clock time with regional DST IANA timezone
    payload.scheduledAt = isDst ? baseLocal : `${baseLocal}+07:00`;
  } else {
    const delay = Number(delayMinutesInput.value);
    if (!Number.isInteger(delay) || delay < 1 || delay > 60) {
      showModalError("Số phút phải là số nguyên từ 1 đến 60.");
      return;
    }
    payload.delayMinutes = delay;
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

  saveBtn.disabled = true;
  saveBtn.textContent = "Saving...";
  try {
    const res = await apiFetch(url, { method, headers, body: JSON.stringify(payload) });
    const data = await res.json().catch(() => ({}));
    if (!res.ok) {
      showModalError(data.error || `Lỗi HTTP ${res.status}`);
      if (res.status === 409) await fetchReminders(true);
      return;
    }
    const times = formatItemScheduleTimes(data);
    closeModal();
    showToast(
      editingId
        ? `Đã cập nhật "${data.subject}" (${times.localText} • ${times.utcText})`
        : `Đã lưu "${data.subject}" (${times.localText} • ${times.utcText})`
    );
    await fetchReminders(true);
  } catch (err) {
    showModalError("Không gọi được API: " + err.message);
  } finally {
    saveBtn.disabled = false;
    saveBtn.textContent = "Save";
  }
});

sendNowBtn.addEventListener("click", async () => {
  if (!subscribed) { subscriptionPanel.hidden = false; showModalError("Vui lòng xác nhận đăng ký email."); return; }
  const id = editingIdInput.value.trim();
  if (!id) return;
  hideModalError();
  sendNowBtn.disabled = true;
  try {
    const res = await apiFetch(`${API_BASE}/reminders/${encodeURIComponent(id)}/send`, { method: "POST" });
    const data = await res.json().catch(() => ({}));
    if (!res.ok) {
      showModalError(data.error || `Lỗi HTTP ${res.status}`);
      if (res.status === 409) await fetchReminders(true);
      return;
    }
    closeModal();
    showToast(data.skipped ? "Reminder này đã gửi trước đó." : "Đã gửi email thành công!");
    await fetchReminders(true);
  } catch (err) {
    showModalError("Lỗi gửi email: " + err.message);
  } finally {
    sendNowBtn.disabled = false;
  }
});

cancelReminderBtn.addEventListener("click", async () => {
  const id = editingIdInput.value.trim();
  if (!id) return;
  if (!confirm("Hủy lịch nhắc này?")) return;
  hideModalError();
  cancelReminderBtn.disabled = true;
  try {
    const res = await apiFetch(`${API_BASE}/reminders/${encodeURIComponent(id)}`, { method: "DELETE" });
    const data = await res.json().catch(() => ({}));
    if (!res.ok) {
      showModalError(data.error || `Lỗi HTTP ${res.status}`);
      if (res.status === 409) await fetchReminders(true);
      return;
    }
    closeModal();
    showToast("Đã hủy lịch nhắc.");
    await fetchReminders(true);
  } catch (err) {
    showModalError("Lỗi hủy lịch: " + err.message);
  } finally {
    cancelReminderBtn.disabled = false;
  }
});

// Calendar & Toolbar Events
calendarGrid.addEventListener("click", (e) => {
  const pill = e.target.closest(".event-pill[data-reminder-id]");
  if (pill) {
    e.stopPropagation();
    const id = pill.getAttribute("data-reminder-id");
    const found = reminders.find((r) => r.reminderId === id);
    if (found) openEditModal(found, pill.closest(".day-cell"));
    return;
  }

  const cell = e.target.closest(".day-cell[data-date]");
  if (!cell) return;
  const ymd = cell.getAttribute("data-date");
  openCreateModal(ymd, cell);
});

todayBtn.addEventListener("click", () => {
  const now = getDatePartsInTz(new Date(), viewTz);
  viewYear = now.year;
  viewMonth = now.month - 1;
  renderCalendar();
});

prevMonthBtn.addEventListener("click", () => {
  viewMonth -= 1;
  if (viewMonth < 0) {
    viewMonth = 11;
    viewYear -= 1;
  }
  renderCalendar();
});

nextMonthBtn.addEventListener("click", () => {
  viewMonth += 1;
  if (viewMonth > 11) {
    viewMonth = 0;
    viewYear += 1;
  }
  renderCalendar();
});

viewTimezoneSelect.addEventListener("change", () => {
  viewTz = viewTimezoneSelect.value;
  updateLiveClock();
  renderCalendar();
});

statusFilter.addEventListener("change", () => fetchReminders(false));
refreshBtn.addEventListener("click", () => {
  fetchReminders(false);
  showToast("Đã làm mới dữ liệu.");
});

createFabBtn.addEventListener("click", () => {
  const todayYmd = getDatePartsInTz(new Date(), viewTz).ymd;
  const cell = calendarGrid.querySelector(`.day-cell[data-date="${todayYmd}"]`);
  openCreateModal(todayYmd, cell);
});

// Modal input sync & live preview
subjectInput.addEventListener("input", () => {
  if (!editingIdInput.value) {
    draftIdempotencyKey = generateKey();
    const draftPill = document.getElementById("draftPreviewPill");
    if (draftPill) {
      draftPill.querySelector(".pill-title").textContent = subjectInput.value.trim() || "(No title)";
    }
  }
});

[messageInput, timeInput, delayMinutesInput].forEach((el) => {
  el.addEventListener("input", () => {
    if (!editingIdInput.value) draftIdempotencyKey = generateKey();
    updateModalTimeHint();
  });
});

dateInput.addEventListener("change", () => {
  if (!editingIdInput.value) {
    draftIdempotencyKey = generateKey();
    if (dateInput.value) {
      draftCellYmd = dateInput.value;
      renderCalendar();
    }
  }
  updateModalTimeHint();
});

timezoneSelect.addEventListener("change", () => {
  delayTimezoneMirror.value = timezoneSelect.value;
  if (!editingIdInput.value) draftIdempotencyKey = generateKey();
  updateModalTimeHint();
});

delayTimezoneMirror.addEventListener("change", () => {
  timezoneSelect.value = delayTimezoneMirror.value;
  if (!editingIdInput.value) draftIdempotencyKey = generateKey();
  updateModalTimeHint();
});

toggleModeBtn.addEventListener("click", () => {
  if (!editingIdInput.value) draftIdempotencyKey = generateKey();
  setScheduleMode(scheduleMode === "exact" ? "delay" : "exact");
});

closeModalBtn.addEventListener("click", closeModal);
modalBackdrop.addEventListener("click", closeModal);

document.addEventListener("keydown", (e) => {
  if (e.key === "Escape") {
    if (!reminderModal.classList.contains("hidden")) {
      closeModal();
    } else if (!historyDrawer.classList.contains("hidden")) {
      setDrawerOpen(false);
    }
  }
});

// Boot
updateLiveClock();
renderCalendar();
renderHistoryList();
window.ReminderAuth.init().then(async loggedIn => {
  if (!loggedIn) return;
  await window.ReminderAuth.accessToken();
  authenticated = true;
  document.getElementById("welcome").hidden = true;
  document.querySelector(".app-shell").hidden = false;
  await updateSubscription();
  await fetchReminders(true);
}).catch(error => {
  document.getElementById("authError").textContent = error.message;
});

setInterval(() => {
  updateLiveClock();
  if (authenticated) fetchReminders(true);
}, 15000);
