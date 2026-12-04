// SPDX-License-Identifier: MIT
//
// The logic of the web page. It signs in with a passkey (WebAuthn), then
// reads the agents through the API of the daemon with the session cookie
// and sends each POST with the header X-CSRF. Text of an agent goes into
// the page as text (textContent), never as HTML.

const $ = (id) => document.getElementById(id);
let csrf = "";
let current = "";
let since = 0;
let reading = 0;

const b64u = {
  enc(buf) {
    let s = "";
    for (const b of new Uint8Array(buf)) s += String.fromCharCode(b);
    return btoa(s).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/, "");
  },
  dec(text) {
    const s = atob(text.replace(/-/g, "+").replace(/_/g, "/"));
    return Uint8Array.from(s, (c) => c.charCodeAt(0));
  },
};

async function post(path, body) {
  const r = await fetch(path, {
    method: "POST",
    headers: { "Content-Type": "application/json", "X-CSRF": csrf },
    body: JSON.stringify(body || {}),
  });
  const j = await r.json().catch(() => ({}));
  if (!r.ok) throw new Error(j.error || r.status);
  return j;
}

async function state() {
  let s;
  try {
    s = await (await fetch("/auth/state")).json();
  } catch (e) {
    $("loading").textContent = "The daemon does not answer. Start it with jcode serve, then load this page again.";
    return;
  }
  $("loading").hidden = true;
  $("title").textContent = s.name;
  $("product").textContent = s.name;
  document.title = s.name;
  if (s.signedIn) {
    csrf = s.csrf;
    $("signin").hidden = true;
    $("app").hidden = false;
    $("logout").hidden = false;
    loadAgents();
    return;
  }
  $("app").hidden = true;
  $("logout").hidden = true;
  $("signin").hidden = false;
  $("missing").hidden = !s.missing;
  $("missing").textContent = s.missing ? "Sign-in is off: " + s.missing : "";
  // The steps in the order of use: add a passkey, then sign in. With no
  // passkey, the sign-in waits; with one, the sign-in is the only step.
  $("register").hidden = s.registered;
  $("login").hidden = false;
  $("doLogin").disabled = !s.registered;
  $("doLogin").className = s.registered ? "primary" : "";
  $("doRegister").className = s.registered ? "" : "primary";
  $("secretWay").hidden = !s.secret;
  // With no passkey, the secret is the way in: its button is the primary.
  $("doSecret").className = s.secret && !s.registered ? "primary" : "";
}

async function secretLogin(ev) {
  if (ev) ev.preventDefault();
  $("secretErr").textContent = "";
  $("secretIn").removeAttribute("aria-invalid");
  try {
    await post("/auth/secret", { secret: $("secretIn").value });
    $("secretIn").value = "";
    say("");
    state();
  } catch (e) {
    $("secretErr").textContent = /wrong secret/.test(e.message) ? "This is a wrong secret." : e.message;
    $("secretIn").setAttribute("aria-invalid", "true");
    $("secretIn").focus();
  }
}

// The text of a failure: the step and the reason. A browser error has a
// name (NotAllowedError: the person cancelled, or the time ran out).
function failText(step, e) {
  const why = e && e.name && e.name !== "Error" ? e.name + ": " + e.message : (e && e.message) || String(e);
  return "Failed at " + step + ": " + why;
}

// Runs the step STEP; a failure names the step.
async function step(name, f) {
  try {
    return await f();
  } catch (e) {
    const err = new Error(failText(name, e));
    err.step = name;
    throw err;
  }
}

function say(text, kind) {
  $("authMsg").textContent = text;
  $("authMsg").className = "msg" + (kind ? " " + kind : "");
}

// The spinner while the browser dialog is open: the QR code for the phone.
function busy(on, text) {
  $("busy").hidden = !on;
  if (text) $("busyText").textContent = text;
  $("doRegister").disabled = on;
  $("doLogin").disabled = on || $("register").hidden === false && $("doLogin").className !== "primary";
}

async function register() {
  $("codeErr").textContent = "";
  $("code").removeAttribute("aria-invalid");
  say("");
  try {
    const o = await step("the start (the server)", () => post("/auth/register/begin", { code: $("code").value }));
    o.challenge = b64u.dec(o.challenge);
    o.user.id = b64u.dec(o.user.id);
    o.excludeCredentials = o.excludeCredentials.map((c) => ({ ...c, id: b64u.dec(c.id) }));
    busy(true, "Scan the QR code with your phone, or use this computer.");
    const cred = await step("the passkey (the browser or the phone)", () => navigator.credentials.create({ publicKey: o }));
    if (!cred) throw new Error("Failed at the passkey (the browser or the phone): the browser gave no passkey");
    busy(true, "Checking the passkey…");
    await step("the check (the server)", () => post("/auth/register/finish", {
      clientDataJSON: b64u.enc(cred.response.clientDataJSON),
      attestationObject: b64u.enc(cred.response.attestationObject),
    }));
    busy(false);
    await state();
    say("The passkey is added. Sign in with it.", "ok");
  } catch (e) {
    busy(false);
    const text = e.message.startsWith("Failed") ? e.message : "Failed: " + e.message;
    if (/one-time code/.test(text)) {
      $("codeErr").textContent = /wrong/.test(text) ? "This is a wrong one-time code. Type the code of the terminal of the daemon." : text.replace(/^Failed at [^:]*: /, "");
      $("code").setAttribute("aria-invalid", "true");
      $("code").focus();
    } else {
      say(text, "bad");
    }
  }
}

async function login() {
  say("");
  try {
    const o = await step("the start (the server)", () => post("/auth/login/begin"));
    o.challenge = b64u.dec(o.challenge);
    o.allowCredentials = o.allowCredentials.map((c) => ({ ...c, id: b64u.dec(c.id) }));
    busy(true, "Scan the QR code with your phone, or use this computer.");
    const a = await step("the passkey (the browser or the phone)", () => navigator.credentials.get({ publicKey: o }));
    if (!a) throw new Error("Failed at the passkey (the browser or the phone): the browser gave no passkey");
    busy(true, "Checking the passkey…");
    await step("the check (the server)", () => post("/auth/login/finish", {
      id: b64u.enc(a.rawId),
      clientDataJSON: b64u.enc(a.response.clientDataJSON),
      authenticatorData: b64u.enc(a.response.authenticatorData),
      signature: b64u.enc(a.response.signature),
    }));
    busy(false);
    say("");
    state();
  } catch (e) {
    busy(false);
    say(e.message.startsWith("Failed") ? e.message : "Failed: " + e.message, "bad");
  }
}

// "12 min", "3 h", or "2 d" since the time T (ms).
function age(t) {
  const m = Math.max(0, Math.round((Date.now() - t) / 60000));
  if (m < 60) return m + " min";
  if (m < 2880) return Math.round(m / 60) + " h";
  return Math.round(m / 1440) + " d";
}

function el(tag, cls, text) {
  const e = document.createElement(tag);
  if (cls) e.className = cls;
  if (text !== undefined) e.textContent = text;
  return e;
}

function shortModel(m) {
  if ((m || "").startsWith("fake:")) return "fake";
  return (m || "").replace(/^(us|eu|apac|global)\./, "").replace(/^[a-z]+\./, "").replace(/-v\d+(:\d+)?$/, "");
}

async function loadAgents() {
  let r;
  try {
    r = await fetch("/api/agents");
  } catch (e) {
    $("head").replaceChildren(el("p", "err", "The daemon does not answer. The list comes back when it runs again."));
    return;
  }
  if (r.status === 401) return state();
  const { agents, usd } = await r.json();
  const ul = $("agents");
  ul.replaceChildren();
  $("noAgents").hidden = agents.length > 0;
  for (const a of agents) {
    const li = el("li", a.id === current ? "sel" : "");
    li.tabIndex = 0;
    li.setAttribute("role", "button");
    const row1 = el("div", "row1");
    const who = el("span", "who", a.callsign || a.id);
    const right = el("span");
    if (a.state === "asks") right.append(el("span", "badge", "asks"));
    else right.append(el("span", "pill " + a.state, a.state));
    row1.append(who, right);
    const row2 = el("div", "ticket", a.ticket || a.dir.split("/").pop());
    const meta = el("div", "meta");
    const cost = usd && usd[a.id] !== undefined ? "$" + Number(usd[a.id]).toFixed(2) : "";
    meta.append(el("span", "", shortModel(a.model)), el("span", "", age(a.created)), el("span", "", cost),
      el("span", "", a.id), el("span", "state", "isolation " + a.level));
    li.append(row1, row2, meta);
    li.onclick = () => select(a.id);
    li.onkeydown = (ev) => { if (ev.key === "Enter" || ev.key === " ") { ev.preventDefault(); select(a.id); } };
    ul.append(li);
    if (a.id === current) {
      const h = el("div");
      h.append(el("strong", "", (a.callsign ? a.callsign + " " : "") + (a.ticket || a.id)),
        document.createTextNode(" · " + a.state + " · turn " + a.turns + " of " + a.max_turns + " · " + shortModel(a.model) + (cost ? " · " + cost : "")));
      const parts = [h];
      if (a.question) parts.push(el("div", "q", "Asks: " + a.question));
      else if (a.reason) parts.push(el("div", "help", a.reason));
      $("head").replaceChildren(...parts);
      $("head").dataset.state = a.state;
    }
  }
}

function select(id) {
  current = id;
  $("detail").classList.remove("none");
  since = 0;
  $("log").replaceChildren();
  reading++;
  readLoop(reading);
  loadAgents();
}

async function readLoop(n) {
  while (n === reading) {
    try {
      const r = await fetch(`/api/agents/${current}/read?since=${since}&wait=20`);
      if (!r.ok) return;
      const j = await r.json();
      if (n !== reading) return;
      for (const e of j.entries) {
        const li = document.createElement("li");
        li.className = e.kind;
        const k = document.createElement("span");
        k.className = "k";
        k.textContent = e.n + " " + e.kind;
        li.append(k, document.createTextNode(e.text));
        $("log").append(li);
        since = e.n;
      }
      if (j.entries.length) {
        $("log").scrollTop = $("log").scrollHeight;
        loadAgents();
      }
    } catch (e) {
      await new Promise((ok) => setTimeout(ok, 2000));
    }
  }
}

$("doRegister").onclick = register;
$("doLogin").onclick = login;
$("secretWay").onsubmit = secretLogin;
$("logout").onclick = async () => { await post("/auth/logout"); location.reload(); };
$("sendForm").onsubmit = async (ev) => {
  ev.preventDefault();
  if (!current || !$("text").value) return;
  $("sendErr").textContent = "";
  try { await post(`/api/agents/${current}/send`, { text: $("text").value }); $("text").value = ""; }
  catch (e) { $("sendErr").textContent = "The message was not sent: " + e.message; }
  loadAgents();
};
$("stop").onclick = async () => {
  if (!current) return;
  $("sendErr").textContent = "";
  try { await post(`/api/agents/${current}/stop`); } catch (e) { $("sendErr").textContent = "The agent did not stop: " + e.message; }
  loadAgents();
};
setInterval(() => { if (!$("app").hidden) loadAgents(); }, 5000);
state();
