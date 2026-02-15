const API_BASE = "";
const TOKEN_KEY = "math-buddy-token-v1";
const MODE_KEY = "math-buddy-auth-mode-v1";
const TOPIC_RULES = {
  Algebra: { minYear: 9, tiers: ["foundation"] },
  Percentages: { minYear: 9, tiers: ["foundation"] },
  Ratio: { minYear: 9, tiers: ["foundation"] },
  Area: { minYear: 9, tiers: ["foundation"] },
  Probability: { minYear: 9, tiers: ["foundation"] },
  Fractions: { minYear: 9, tiers: ["foundation"] },
  Sequences: { minYear: 9, tiers: ["foundation"] },
  Pythagoras: { minYear: 9, tiers: ["foundation"] },
  Inequalities: { minYear: 9, tiers: ["foundation"] },
  "Linear Graphs": { minYear: 9, tiers: ["foundation"] },
  "Simultaneous Equations": { minYear: 9, tiers: ["higher"] },
  Quadratics: { minYear: 10, tiers: ["higher"] },
  Trigonometry: { minYear: 10, tiers: ["higher"] },
  "Circle Theorems": { minYear: 10, tiers: ["higher"] },
};

const state = {
  token: localStorage.getItem(TOKEN_KEY) || "",
  user: null,
  settings: {
    explain_level: "simple",
    question_api_url: "",
  },
  profile: null,
  currentQuestion: null,
  currentServedId: "",
  currentQuestionStartedAt: 0,
  session: {
    mode: "practice",
    examTotal: 10,
    examIndex: 0,
    timerMode: "recommended",
    customSeconds: 120,
    timerLeft: 0,
    timerId: null,
  },
  history: [],
};

const els = {
  signinForm: document.getElementById("signin-form"),
  studentName: document.getElementById("student-name"),
  studentEmail: document.getElementById("student-email"),
  studentPassword: document.getElementById("student-password"),
  guestBtn: document.getElementById("guest-btn"),
  signupBtn: document.getElementById("signup-btn"),
  logoutBtn: document.getElementById("logout-btn"),
  activeStudent: document.getElementById("active-student"),

  setupForm: document.getElementById("setup-form"),
  year: document.getElementById("year"),
  subject: document.getElementById("subject"),
  focus: document.getElementById("focus"),
  topic: document.getElementById("topic"),
  mode: document.getElementById("mode"),
  tier: document.getElementById("tier"),
  difficulty: document.getElementById("difficulty"),
  timerMode: document.getElementById("timer-mode"),
  customSeconds: document.getElementById("custom-seconds"),
  explainLevel: document.getElementById("explain-level"),
  apiUrl: document.getElementById("api-url"),
  networkStatus: document.getElementById("network-status"),
  adaptiveNote: document.getElementById("adaptive-note"),

  questionCard: document.getElementById("question-card"),
  questionText: document.getElementById("question-text"),
  questionTopic: document.getElementById("question-topic"),
  questionDifficulty: document.getElementById("question-difficulty"),
  examStatus: document.getElementById("exam-status"),
  timerDisplay: document.getElementById("timer-display"),
  answerInput: document.getElementById("answer-input"),
  checkAnswer: document.getElementById("check-answer"),
  nextQuestion: document.getElementById("next-question"),
  feedback: document.getElementById("feedback"),

  solutionCard: document.getElementById("solution-card"),
  showAnswer: document.getElementById("show-answer"),
  showSolution: document.getElementById("show-solution"),
  showExplanation: document.getElementById("show-explanation"),
  answerOnly: document.getElementById("answer-only"),
  solutionSteps: document.getElementById("solution-steps"),
  tutorExplanation: document.getElementById("tutor-explanation"),
  visualAid: document.getElementById("visual-aid"),
  voiceSelect: document.getElementById("voice-select"),
  speakSolution: document.getElementById("speak-solution"),
  stopSolution: document.getElementById("stop-solution"),

  attempted: document.getElementById("attempted-count"),
  correct: document.getElementById("correct-count"),
  accuracy: document.getElementById("accuracy-rate"),
  topicBars: document.getElementById("topic-bars"),
  historyList: document.getElementById("history-list"),
};

bindEvents();
initVoiceOptions();
hydrate();
syncTopicOptions();

function bindEvents() {
  els.signinForm.addEventListener("submit", (event) => {
    event.preventDefault();
    signIn();
  });

  els.signupBtn.addEventListener("click", () => signUp());
  els.guestBtn.addEventListener("click", () => useGuestMode());
  els.logoutBtn.addEventListener("click", () => logout());

  els.setupForm.addEventListener("submit", async (event) => {
    event.preventDefault();
    setNetworkStatus("Starting session...");
    try {
      if (!state.token) {
        await ensureGuestSession();
        if (!state.token) {
          setNetworkStatus("Could not start session.");
          return;
        }
      }

      const year = Number(els.year.value || 9);
      if (![9, 10, 11].includes(year)) {
        setNetworkStatus("Please select year 9, 10, or 11.");
        return;
      }

      state.profile = {
        year,
        subject: els.subject.value || "maths",
        focus: els.focus.value || "mixed",
        topic: els.topic.value || "mixed",
        mode: els.mode.value || "practice",
        tier: els.tier.value || "mixed",
        difficulty: els.difficulty.value || "adaptive",
      };

      state.session.mode = els.mode.value || "practice";
      state.session.examIndex = 0;
      state.session.timerMode = els.timerMode.value || "recommended";
      state.session.customSeconds = Number(els.customSeconds.value || 120);

      state.settings.explain_level = els.explainLevel.value || "simple";
      state.settings.question_api_url = els.apiUrl.value.trim();

      await saveSettings();
      await loadNextQuestion();
    } catch {
      setNetworkStatus("Could not start session. Refresh and try again.");
    }
  });

  els.year.addEventListener("change", () => syncTopicOptions());
  els.tier.addEventListener("change", () => syncTopicOptions());

  els.checkAnswer.addEventListener("click", () => submitAttempt(false));
  els.nextQuestion.addEventListener("click", () => loadNextQuestion());

  els.showAnswer.addEventListener("click", () => showAnswerOnly());
  els.showSolution.addEventListener("click", () => showWorkedSolution());
  els.showExplanation.addEventListener("click", () => showTutorExplanation());

  els.speakSolution.addEventListener("click", () => speakCurrentSolution());
  els.stopSolution.addEventListener("click", () => window.speechSynthesis.cancel());

  window.speechSynthesis.onvoiceschanged = () => initVoiceOptions();

  document.addEventListener("click", (event) => {
    const target = event.target;
    if (!(target instanceof HTMLElement)) return;
    if (target.id === "show-explanation") {
      event.preventDefault();
      showTutorExplanation();
    }
  });
}

async function hydrate() {
  if (!state.token) {
    await ensureGuestSession();
    return;
  }

  const me = await apiGet("/api/me");
  if (!me.ok) {
    localStorage.removeItem(TOKEN_KEY);
    state.token = "";
    await ensureGuestSession();
    return;
  }

  state.user = me.data.user;
  state.settings = {
    explain_level: me.data.settings?.explain_level || "simple",
    question_api_url: me.data.settings?.question_api_url || "",
  };
  applySettingsToUI();
  renderSignedIn();
  await refreshProgress();
  await refreshHistory();
}

async function signUp() {
  const name = els.studentName.value.trim();
  const email = els.studentEmail.value.trim();
  const password = els.studentPassword.value;

  if (!name || !email || password.length < 8) {
    setNetworkStatus("Create account needs name, email, and password (8+ chars).");
    return;
  }

  const result = await apiPost("/api/auth/signup", { name, email, password }, false);
  if (!result.ok) {
    setNetworkStatus(result.error || "Sign-up failed");
    return;
  }

  state.token = result.data.token;
  localStorage.setItem(TOKEN_KEY, state.token);
  localStorage.setItem(MODE_KEY, "account");
  state.user = result.data.user;
  state.settings = { explain_level: "simple", question_api_url: "" };
  applySettingsToUI();
  renderSignedIn();
  await refreshProgress();
  await refreshHistory();
  setNetworkStatus("Account created and signed in.");
}

async function signIn() {
  const email = els.studentEmail.value.trim();
  const password = els.studentPassword.value;

  if (!email || !password) {
    setNetworkStatus("Sign in needs email and password.");
    return;
  }

  const result = await apiPost("/api/auth/login", { email, password }, false);
  if (!result.ok) {
    setNetworkStatus(result.error || "Sign-in failed");
    return;
  }

  state.token = result.data.token;
  localStorage.setItem(TOKEN_KEY, state.token);
  localStorage.setItem(MODE_KEY, "account");
  state.user = result.data.user;

  const me = await apiGet("/api/me");
  if (me.ok) {
    state.settings = {
      explain_level: me.data.settings?.explain_level || "simple",
      question_api_url: me.data.settings?.question_api_url || "",
    };
    applySettingsToUI();
  }

  renderSignedIn();
  await refreshProgress();
  await refreshHistory();
  setNetworkStatus("Signed in.");
}

async function logout(callApi = true) {
  clearTimer();
  if (callApi && state.token) {
    await apiPost("/api/auth/logout", {});
  }
  state.token = "";
  state.user = null;
  state.currentQuestion = null;
  state.currentServedId = "";
  localStorage.removeItem(TOKEN_KEY);
  localStorage.removeItem(MODE_KEY);
  renderSignedOut();
  resetProgressUI();
  renderHistory([]);
  setNetworkStatus("Logged out.");
}

function renderSignedIn() {
  const label = state.user.guest ? "Guest student" : "Active student";
  els.activeStudent.textContent = `${label}: ${state.user.name}`;
}

function renderSignedOut() {
  els.activeStudent.textContent = "No active student yet.";
}

async function useGuestMode() {
  await ensureGuestSession(true);
}

async function ensureGuestSession(force = false) {
  if (state.token && !force) return;
  const name = (els.studentName.value || "Guest Student").trim();
  const result = await apiPost("/api/auth/guest", { name }, false);
  if (!result.ok) {
    renderSignedOut();
    setNetworkStatus(result.error || "Could not create guest session.");
    return;
  }
  state.token = result.data.token;
  localStorage.setItem(TOKEN_KEY, state.token);
  localStorage.setItem(MODE_KEY, "guest");
  state.user = result.data.user;
  renderSignedIn();
  await refreshProgress();
  await refreshHistory();
  setNetworkStatus("Ready.");
}

function applySettingsToUI() {
  els.explainLevel.value = state.settings.explain_level || "simple";
  els.apiUrl.value = state.settings.question_api_url || "";
  syncTopicOptions();
}

async function saveSettings() {
  const payload = {
    explain_level: state.settings.explain_level,
    add_mode: false,
    question_api_url: state.settings.question_api_url,
  };
  const result = await apiPost("/api/settings", payload);
  if (!result.ok) {
    setNetworkStatus(result.error || "Could not save settings.");
  }
}

async function loadNextQuestion() {
  if (!state.profile || !state.token) return;

  if (state.session.mode === "exam" && state.session.examIndex >= state.session.examTotal) {
    endExamMessage();
    return;
  }

  const qs = new URLSearchParams({
    year: String(state.profile.year),
    subject: state.profile.subject,
    focus: state.profile.focus,
    topic: state.profile.topic,
    mode: state.profile.mode,
    tier: state.profile.tier,
    difficulty: state.profile.difficulty,
  });

  const result = await apiGet(`/api/questions/next?${qs.toString()}`);
  if (!result.ok) {
    setNetworkStatus(result.error || "Could not fetch question.");
    return;
  }

  const q = result.data;
  state.currentQuestion = q;
  state.currentServedId = q.served_question_id;
  state.currentQuestionStartedAt = Date.now();

  els.questionCard.classList.remove("hidden");
  els.solutionCard.classList.remove("hidden");
  els.answerOnly.textContent = "";
  els.tutorExplanation.textContent = "";
  els.visualAid.innerHTML = "";
  els.solutionSteps.innerHTML = "";
  els.feedback.textContent = "";
  els.feedback.className = "";

  els.questionText.textContent = q.prompt;
  els.questionTopic.textContent = `Topic: ${q.topic}`;
  els.questionDifficulty.textContent = `Difficulty: ${q.difficulty}`;
  els.answerInput.value = "";

  if (state.session.mode === "exam") {
    state.session.examIndex += 1;
    els.examStatus.textContent = `Exam question ${state.session.examIndex} of ${state.session.examTotal}`;
  } else {
    els.examStatus.textContent = "Practice mode";
  }

  startTimer(q.recommended_seconds || 120);
  els.answerInput.focus();
  els.adaptiveNote.textContent = q.focus_reason || "";
}

async function submitAttempt(timedOut) {
  if (!state.currentQuestion || !state.currentServedId) return;

  const studentAnswer = timedOut ? "" : els.answerInput.value.trim();
  if (!timedOut && !studentAnswer) return;

  clearTimer();

  const durationSec = Math.max(0, Math.round((Date.now() - state.currentQuestionStartedAt) / 1000));
  const payload = {
    served_question_id: state.currentServedId,
    student_answer: studentAnswer,
    timed_out: Boolean(timedOut),
    mode: state.session.mode,
    duration_seconds: durationSec,
  };

  const result = await apiPost("/api/attempts", payload);
  if (!result.ok) {
    setNetworkStatus(result.error || "Could not submit answer.");
    return;
  }

  const data = result.data;
  if (timedOut) {
    els.feedback.textContent = `Time up. Correct answer: ${data.correct_answer}`;
    els.feedback.className = "bad";
  } else if (data.correct) {
    els.feedback.textContent = "Correct. Nice work.";
    els.feedback.className = "ok";
  } else {
    els.feedback.textContent = `Not quite. Correct answer: ${data.correct_answer}`;
    els.feedback.className = "bad";
  }

  state.currentQuestion.steps = Array.isArray(data.steps) ? data.steps : [];
  state.currentQuestion.explanation = data.explanation || "";
  state.currentQuestion.correct_answer = data.correct_answer;

  showAnswerOnly();
  showWorkedSolution();
  showTutorExplanation();

  if (data.progress) {
    renderProgress(data.progress);
  } else {
    await refreshProgress();
  }
  if (data.learning_note) {
    els.adaptiveNote.textContent = data.learning_note;
  }
  await refreshHistory();

  if (state.session.mode === "exam" && state.session.examIndex >= state.session.examTotal) {
    endExamMessage();
  }
}

function startTimer(recommendedSeconds) {
  clearTimer();

  if (state.session.timerMode === "off") {
    els.timerDisplay.textContent = "Timer: off";
    return;
  }

  let seconds = recommendedSeconds;
  if (state.session.timerMode === "custom") {
    seconds = Math.max(30, Number(state.session.customSeconds) || 120);
  }

  state.session.timerLeft = seconds;
  paintTimer();

  state.session.timerId = window.setInterval(() => {
    state.session.timerLeft -= 1;
    paintTimer();
    if (state.session.timerLeft <= 0) {
      clearTimer();
      submitAttempt(true);
    }
  }, 1000);
}

function clearTimer() {
  if (state.session.timerId) {
    clearInterval(state.session.timerId);
    state.session.timerId = null;
  }
}

function paintTimer() {
  const s = Math.max(0, state.session.timerLeft);
  const m = String(Math.floor(s / 60)).padStart(2, "0");
  const sec = String(s % 60).padStart(2, "0");
  els.timerDisplay.textContent = `Timer: ${m}:${sec}`;
}

function showAnswerOnly() {
  if (!state.currentQuestion) return;
  const answer = state.currentQuestion.correct_answer || "(check answer first)";
  els.answerOnly.textContent = `Final answer: ${answer}`;
}

function showWorkedSolution() {
  if (!state.currentQuestion) {
    els.tutorExplanation.textContent = "Start a question first, then view the worked solution.";
    return;
  }
  const steps = Array.isArray(state.currentQuestion.steps) ? state.currentQuestion.steps : [];

  if (!steps.length) {
    els.solutionSteps.innerHTML = "<li>Solve or submit once to unlock worked steps.</li>";
    return;
  }

  renderSteps(steps);
  renderVisualAid();
}

function renderSteps(steps) {
  els.solutionSteps.innerHTML = "";
  steps.forEach((step) => {
    const li = document.createElement("li");
    li.textContent = step;
    els.solutionSteps.appendChild(li);
  });
}

function showTutorExplanation() {
  if (!state.currentQuestion) {
    els.tutorExplanation.textContent = "Start a question first, then tap Explain like a tutor.";
    return;
  }
  const brief = state.currentQuestion.explanation || "No explanation available yet.";
  const detailed = `${brief}\n\nTutor mode:\n1) Identify what is asked.\n2) Choose method/formula.\n3) Solve in small steps.\n4) Check if answer makes sense.`;
  const wantsDetail = state.settings.explain_level === "detailed";
  els.tutorExplanation.textContent = wantsDetail ? detailed : brief;
  renderVisualAid();
}

function renderVisualAid() {
  if (!state.currentQuestion) {
    els.visualAid.innerHTML = "";
    return;
  }

  const topic = (state.currentQuestion.topic || "").toLowerCase();
  if (topic.includes("ratio")) {
    els.visualAid.innerHTML = `
      <svg class="visual-svg" viewBox="0 0 420 160" xmlns="http://www.w3.org/2000/svg">
        <rect x="10" y="30" width="150" height="24" fill="#7ac7b6"/>
        <rect x="165" y="30" width="245" height="24" fill="#f0b16a"/>
        <text x="12" y="24" font-size="14" fill="#1b2533">Part A</text>
        <text x="167" y="24" font-size="14" fill="#1b2533">Part B</text>
        <text x="10" y="90" font-size="14" fill="#1b2533">1) Add parts</text>
        <text x="10" y="112" font-size="14" fill="#1b2533">2) Find one part</text>
        <text x="10" y="134" font-size="14" fill="#1b2533">3) Scale to target</text>
      </svg>
    `;
    return;
  }

  if (topic.includes("area") || topic.includes("pythagoras") || topic.includes("trigonometry")) {
    els.visualAid.innerHTML = `
      <svg class="visual-svg" viewBox="0 0 420 160" xmlns="http://www.w3.org/2000/svg">
        <polygon points="70,120 320,120 170,30" fill="#d8ebff" stroke="#4d6c91" stroke-width="2"/>
        <line x1="170" y1="30" x2="170" y2="120" stroke="#e36b6b" stroke-dasharray="4,4" />
        <text x="140" y="20" font-size="14" fill="#1b2533">height</text>
        <text x="170" y="140" font-size="14" fill="#1b2533">base</text>
        <text x="10" y="150" font-size="14" fill="#1b2533">Use the right formula, then substitute values.</text>
      </svg>
    `;
    return;
  }

  if (topic.includes("probability")) {
    els.visualAid.innerHTML = `
      <svg class="visual-svg" viewBox="0 0 420 160" xmlns="http://www.w3.org/2000/svg">
        <circle cx="120" cy="70" r="48" fill="#f7f9fc" stroke="#4d6c91" stroke-width="2"/>
        <circle cx="300" cy="70" r="48" fill="#f7f9fc" stroke="#4d6c91" stroke-width="2"/>
        <text x="85" y="75" font-size="14" fill="#1b2533">Favourable</text>
        <text x="270" y="75" font-size="14" fill="#1b2533">Total</text>
        <text x="75" y="145" font-size="14" fill="#1b2533">Probability = favourable / total</text>
      </svg>
    `;
    return;
  }

  if (topic.includes("linear graphs") || topic.includes("sequences")) {
    els.visualAid.innerHTML = `
      <svg class="visual-svg" viewBox="0 0 420 160" xmlns="http://www.w3.org/2000/svg">
        <line x1="30" y1="130" x2="390" y2="130" stroke="#546b8a" />
        <line x1="30" y1="20" x2="30" y2="130" stroke="#546b8a" />
        <line x1="40" y1="120" x2="360" y2="40" stroke="#e37b6d" stroke-width="2"/>
        <text x="365" y="42" font-size="12" fill="#1b2533">trend</text>
        <text x="10" y="16" font-size="12" fill="#1b2533">y</text>
        <text x="395" y="146" font-size="12" fill="#1b2533">x</text>
      </svg>
    `;
    return;
  }

  els.visualAid.innerHTML = "<p>Visual hint: list known values, choose the formula, then solve step by step.</p>";
}

function speakCurrentSolution() {
  if (!state.currentQuestion) return;
  window.speechSynthesis.cancel();

  const text = buildTutorNarration();
  const utter = new SpeechSynthesisUtterance(text);
  const selected = pickVoice();
  if (selected) {
    utter.voice = selected;
    utter.lang = selected.lang;
  } else {
    utter.lang = "en-GB";
  }
  utter.rate = 0.92;
  utter.pitch = 1.05;
  window.speechSynthesis.speak(utter);
}

function buildTutorNarration() {
  const q = state.currentQuestion || {};
  const steps = Array.isArray(q.steps) && q.steps.length
    ? q.steps
    : [
        "Read the question and identify what is given.",
        "Choose the method that matches this topic.",
        "Solve line by line and check the final answer.",
      ];
  const intro = `Let's solve this together. ${q.prompt || ""}`;
  const strategy = q.explanation
    ? `Strategy: ${q.explanation}`
    : "Strategy: identify known values, choose the correct method, then solve step by step.";
  const spokenSteps = steps.map((step, idx) => `Step ${idx + 1}. ${step}`).join(". ");
  const wrap = q.correct_answer
    ? `Final check. The answer is ${q.correct_answer}. Ask yourself if it fits the question.`
    : "Final check. Compare your result with the question requirements and units.";
  return `${intro}. ${strategy}. ${spokenSteps}. ${wrap}`;
}

function initVoiceOptions() {
  const all = window.speechSynthesis.getVoices();
  const english = all.filter((v) => /^en(-|_)/i.test(v.lang));
  const options = english.length ? english : all;

  els.voiceSelect.innerHTML = "";
  options.forEach((voice, index) => {
    const opt = document.createElement("option");
    opt.value = voice.voiceURI;
    opt.textContent = `${voice.name} (${voice.lang})`;
    if (index === 0) opt.selected = true;
    els.voiceSelect.appendChild(opt);
  });

  const preferredNames = [
    "Samantha",
    "Moira",
    "Serena",
    "Karen",
    "Tessa",
    "Fiona",
    "Google UK English Female",
    "Microsoft Sonia",
    "Microsoft Libby",
  ];
  const preferred = options.find((v) =>
    preferredNames.some((name) => v.name.toLowerCase().includes(name.toLowerCase()))
  );
  if (preferred) els.voiceSelect.value = preferred.voiceURI;
}

function pickVoice() {
  const all = window.speechSynthesis.getVoices();
  return (
    all.find((v) => v.voiceURI === els.voiceSelect.value) ||
    all.find((v) => /en-GB/i.test(v.lang)) ||
    all.find((v) => /^en(-|_)/i.test(v.lang)) ||
    null
  );
}

async function refreshProgress() {
  const result = await apiGet("/api/progress");
  if (!result.ok) return;
  renderProgress(result.data);
}

function renderProgress(progress) {
  els.attempted.textContent = String(progress.attempted || 0);
  els.correct.textContent = String(progress.correct || 0);
  els.accuracy.textContent = `${progress.accuracy || 0}%`;

  const topics = progress.topics || {};
  els.topicBars.innerHTML = "";

  const names = Object.keys(topics);
  if (!names.length) {
    els.topicBars.innerHTML = "<p>No data yet. Start with a question.</p>";
    return;
  }

  names.forEach((topic) => {
    const stats = topics[topic];
    const rate = Number(stats.accuracy || 0);
    const row = document.createElement("div");
    row.className = "topic-row";
    row.innerHTML = `
      <span>${topic}</span>
      <div class="bar"><div class="fill" style="width:${rate}%"></div></div>
      <strong>${rate}%</strong>
    `;
    els.topicBars.appendChild(row);
  });
}

function resetProgressUI() {
  els.attempted.textContent = "0";
  els.correct.textContent = "0";
  els.accuracy.textContent = "0%";
  els.topicBars.innerHTML = "<p>No data yet. Start with a question.</p>";
}

async function refreshHistory() {
  const result = await apiGet("/api/history?limit=5");
  if (!result.ok) return;
  state.history = result.data.items || [];
  renderHistory(state.history);
}

function renderHistory(items = []) {
  els.historyList.innerHTML = "";
  if (!items.length) {
    els.historyList.innerHTML = "<p>No questions yet.</p>";
    return;
  }

  items.forEach((item, i) => {
    const box = document.createElement("div");
    box.className = "history-item";
    box.innerHTML = `
      <p><strong>Q${i + 1}:</strong> ${item.prompt}</p>
      <p>Your answer: ${item.student_answer || "(none)"}</p>
      <p>Result: ${item.correct ? "Correct" : "Not correct"}</p>
    `;

    const btn = document.createElement("button");
    btn.type = "button";
    btn.className = "secondary";
    btn.textContent = "Reopen this question";
    btn.addEventListener("click", () => reopenQuestion(item));
    box.appendChild(btn);
    els.historyList.appendChild(box);
  });
}

function reopenQuestion(item) {
  clearTimer();
  state.currentQuestion = {
    prompt: item.prompt,
    topic: item.topic,
    difficulty: item.difficulty,
    steps: item.steps || [],
    explanation: item.explanation || "",
    correct_answer: item.answer,
  };
  state.currentServedId = "";

  els.questionCard.classList.remove("hidden");
  els.solutionCard.classList.remove("hidden");
  els.questionText.textContent = item.prompt;
  els.questionTopic.textContent = `Topic: ${item.topic}`;
  els.questionDifficulty.textContent = `Difficulty: ${item.difficulty}`;
  els.answerInput.value = "";
  els.feedback.textContent = "Reopened from history.";
  els.feedback.className = "";
  els.timerDisplay.textContent = "Timer paused for reopened question";

  showAnswerOnly();
  showWorkedSolution();
  showTutorExplanation();
}

function endExamMessage() {
  clearTimer();
  els.examStatus.textContent = "Exam finished. Review your recent questions below.";
}

function setNetworkStatus(text) {
  els.networkStatus.textContent = text;
}

function syncTopicOptions() {
  const year = Number(els.year.value || 9);
  const tier = els.tier.value || "mixed";
  const selected = els.topic.value || "mixed";

  const allowed = Object.entries(TOPIC_RULES)
    .filter(([, rule]) => {
      if (year < rule.minYear) return false;
      if (tier === "mixed") return true;
      return rule.tiers.includes(tier);
    })
    .map(([name]) => name)
    .sort();

  els.topic.innerHTML = "";
  const mixedOpt = document.createElement("option");
  mixedOpt.value = "mixed";
  mixedOpt.textContent = "Mixed topics";
  els.topic.appendChild(mixedOpt);

  allowed.forEach((name) => {
    const opt = document.createElement("option");
    opt.value = name;
    opt.textContent = name;
    els.topic.appendChild(opt);
  });

  if (["mixed", ...allowed].includes(selected)) {
    els.topic.value = selected;
  } else {
    els.topic.value = "mixed";
  }
}

async function apiGet(path) {
  return apiRequest("GET", path, null, { withAuth: true, retryOn401: true });
}

async function apiPost(path, payload, withAuth = true) {
  const retryOn401 = !path.startsWith("/api/auth/");
  return apiRequest("POST", path, payload, { withAuth, retryOn401 });
}

function authHeaders() {
  if (!state.token) return {};
  return { Authorization: `Bearer ${state.token}` };
}

async function handleResponse(response) {
  let payload = null;
  try {
    payload = await response.json();
  } catch {
    payload = {};
  }

  if (!response.ok) {
    return { ok: false, status: response.status, error: payload.error || `HTTP ${response.status}` };
  }

  return { ok: true, status: response.status, data: payload };
}

async function apiRequest(method, path, payload = null, options = {}) {
  const { withAuth = true, retryOn401 = false } = options;

  const doFetch = async () => {
    const headers = {
      ...(payload !== null ? { "Content-Type": "application/json" } : {}),
      ...(withAuth ? authHeaders() : {}),
    };
    const response = await fetch(`${API_BASE}${path}`, {
      method,
      headers,
      ...(payload !== null ? { body: JSON.stringify(payload) } : {}),
    });
    return handleResponse(response);
  };

  try {
    let result = await doFetch();
    if (!result.ok && result.status === 401 && retryOn401) {
      state.token = "";
      localStorage.removeItem(TOKEN_KEY);
      await ensureGuestSession(true);
      if (!state.token) return result;
      result = await doFetch();
    }
    return result;
  } catch {
    return { ok: false, error: "Network error" };
  }
}
