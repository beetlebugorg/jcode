// SPDX-License-Identifier: BSD-2-Clause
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
  const s = await (await fetch("/auth/state")).json();
  $("title").textContent = s.name;
  document.title = s.name;
  if (s.signedIn) {
    csrf = s.csrf;
    $("signin").hidden = true;
    $("app").hidden = false;
    $("logout").hidden = false;
    loadAgents();
    return;
  }
  $("signin").hidden = false;
  $("missing").hidden = !s.missing;
  $("missing").textContent = s.missing ? "Sign-in is off: " + s.missing : "";
  $("register").hidden = s.registered;
  $("login").hidden = !s.registered;
}

async function register() {
  try {
    const o = await post("/auth/register/begin", { code: $("code").value });
    o.challenge = b64u.dec(o.challenge);
    o.user.id = b64u.dec(o.user.id);
    o.excludeCredentials = o.excludeCredentials.map((c) => ({ ...c, id: b64u.dec(c.id) }));
    const cred = await navigator.credentials.create({ publicKey: o });
    await post("/auth/register/finish", {
      clientDataJSON: b64u.enc(cred.response.clientDataJSON),
      attestationObject: b64u.enc(cred.response.attestationObject),
    });
    $("authMsg").textContent = "The passkey is added. Sign in with it.";
    state();
  } catch (e) {
    $("authMsg").textContent = "Failed: " + e.message;
  }
}

async function login() {
  try {
    const o = await post("/auth/login/begin");
    o.challenge = b64u.dec(o.challenge);
    o.allowCredentials = o.allowCredentials.map((c) => ({ ...c, id: b64u.dec(c.id) }));
    const a = await navigator.credentials.get({ publicKey: o });
    await post("/auth/login/finish", {
      id: b64u.enc(a.rawId),
      clientDataJSON: b64u.enc(a.response.clientDataJSON),
      authenticatorData: b64u.enc(a.response.authenticatorData),
      signature: b64u.enc(a.response.signature),
    });
    state();
  } catch (e) {
    $("authMsg").textContent = "Failed: " + e.message;
  }
}

async function loadAgents() {
  const r = await fetch("/api/agents");
  if (r.status === 401) return state();
  const { agents } = await r.json();
  const ul = $("agents");
  ul.replaceChildren();
  for (const a of agents) {
    const li = document.createElement("li");
    li.className = a.id === current ? "sel" : "";
    const name = document.createElement("div");
    name.textContent = a.id + " " + a.dir.split("/").pop();
    const st = document.createElement("div");
    st.className = "state";
    st.textContent = a.state + " | isolation " + a.level + " | turns " + a.turns + " | tokens " + a.tokens + " (in " + a.in + " out " + a.out + " cr " + a.cache_read + " cw " + a.cache_write + ") | " + a.model;
    li.append(name, st);
    li.onclick = () => select(a.id);
    ul.append(li);
    if (a.id === current) {
      $("head").textContent = a.id + ": " + a.state + (a.question ? " | asks: " + a.question : a.reason ? " | " + a.reason : "");
    }
  }
}

function select(id) {
  current = id;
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
$("logout").onclick = async () => { await post("/auth/logout"); location.reload(); };
$("sendForm").onsubmit = async (ev) => {
  ev.preventDefault();
  if (!current || !$("text").value) return;
  try { await post(`/api/agents/${current}/send`, { text: $("text").value }); $("text").value = ""; }
  catch (e) { alert(e.message); }
  loadAgents();
};
$("stop").onclick = async () => { if (current) { await post(`/api/agents/${current}/stop`); loadAgents(); } };
setInterval(() => { if (!$("app").hidden) loadAgents(); }, 5000);
state();
