const els = {
  form: document.getElementById("admin-form"),
  key: document.getElementById("admin-key"),
  refreshBtn: document.getElementById("refresh-btn"),
  status: document.getElementById("admin-status"),
  usersCount: document.getElementById("users-count"),
  attemptsCount: document.getElementById("attempts-count"),
  overallAccuracy: document.getElementById("overall-accuracy"),
  attemptsToday: document.getElementById("attempts-today"),
  accuracyToday: document.getElementById("accuracy-today"),
  activeSessionsCount: document.getElementById("active-sessions-count"),
  activeSessionsList: document.getElementById("active-sessions-list"),
  topUsersList: document.getElementById("top-users-list"),
  recentAttemptsList: document.getElementById("recent-attempts-list"),
};

let pollId = null;
const saved = localStorage.getItem("math-buddy-admin-key");
if (saved) {
  els.key.value = saved;
}

els.form.addEventListener("submit", async (event) => {
  event.preventDefault();
  const key = els.key.value.trim();
  if (!key) return;
  localStorage.setItem("math-buddy-admin-key", key);
  await refreshOverview();
  startPolling();
});

els.refreshBtn.addEventListener("click", async () => {
  await refreshOverview();
});

async function refreshOverview() {
  const key = els.key.value.trim();
  if (!key) return;
  setStatus("Loading...");
  try {
    const response = await fetch("/api/admin/overview", {
      headers: { "X-Admin-Key": key },
    });
    const data = await response.json();
    if (!response.ok) {
      setStatus(data.error || `HTTP ${response.status}`);
      return;
    }
    render(data);
    setStatus(`Updated: ${new Date().toLocaleTimeString()}`);
  } catch {
    setStatus("Network error");
  }
}

function render(data) {
  els.usersCount.textContent = String(data.users_count || 0);
  els.attemptsCount.textContent = String(data.attempts_count || 0);
  els.overallAccuracy.textContent = `${data.overall_accuracy || 0}%`;
  els.attemptsToday.textContent = String(data.attempts_today || 0);
  els.accuracyToday.textContent = `${data.accuracy_today || 0}%`;
  els.activeSessionsCount.textContent = String(data.active_sessions_count || 0);

  renderList(els.activeSessionsList, data.active_sessions || [], (s) => {
    return `${s.name} (${s.email}) | signed in: ${fmt(s.signed_in_at)} | expires: ${fmt(s.expires_at)}`;
  });

  renderList(els.topUsersList, data.top_users || [], (u) => {
    return `${u.name} (${u.email}) | attempts: ${u.attempts} | accuracy: ${u.accuracy}%`;
  });

  renderList(els.recentAttemptsList, data.recent_attempts || [], (a) => {
    const result = a.correct ? "correct" : "wrong";
    return `${fmt(a.created_at)} | ${a.name} | ${a.topic} | ${a.mode} | ${result}${a.timed_out ? " | timeout" : ""}`;
  });
}

function renderList(container, items, formatter) {
  container.innerHTML = "";
  if (!items.length) {
    container.innerHTML = "<p>No data.</p>";
    return;
  }
  items.forEach((item) => {
    const p = document.createElement("p");
    p.textContent = formatter(item);
    container.appendChild(p);
  });
}

function startPolling() {
  if (pollId) clearInterval(pollId);
  pollId = setInterval(() => {
    refreshOverview();
  }, 30000);
}

function setStatus(text) {
  els.status.textContent = text;
}

function fmt(value) {
  if (!value) return "-";
  const d = new Date(value);
  return Number.isNaN(d.getTime()) ? value : d.toLocaleString();
}
