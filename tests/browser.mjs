// SPDX-License-Identifier: MIT
//
// The test of the web page in a real browser: headless Chromium, driven
// over the DevTools protocol on --remote-debugging-pipe (fd 3 and 4,
// messages that end with a NUL byte), with the virtual authenticator of
// the WebAuthn domain (CTAP2, ES256, a resident key, the user verified).
// It uses only the built-in modules of Node.
//
//   node tests/browser.mjs CHROMIUM ZTCL
//
// The steps: start a daemon and an agent of the fake provider; add the
// first passkey with the one-time code; sign out; sign in with the
// passkey; read the transcript (with HTML in the agent text, which must
// stay text); send a message; then the refusals: a page of another
// origin, a POST with another Origin, a replayed assertion, and a second
// registration with no code. Each check prints one line; the exit code
// is 1 on a failure.

import { spawn, execFileSync } from "node:child_process";
import { mkdtempSync, writeFileSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";
import http from "node:http";

const [chromium, ztcl] = process.argv.slice(2);
if (!chromium || !ztcl) {
  console.error("usage: node tests/browser.mjs CHROMIUM ZTCL");
  process.exit(2);
}
const root = dirname(dirname(fileURLToPath(import.meta.url)));
const tmp = mkdtempSync(join(tmpdir(), "jcode-browser-"));
let failed = 0;
const check = (name, ok, detail = "") => {
  console.log(`${ok ? "ok  " : "FAIL"} ${name}${ok ? "" : ": " + detail}`);
  if (!ok) failed++;
};
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// The daemon and an agent.
const state = join(tmp, "state");
const work = join(tmp, "work");
execFileSync("mkdir", ["-p", work]);
writeFileSync(join(work, "f.json"), JSON.stringify([
  { text: "<script>window.__xss=1</script><img src=x onerror=\"window.__xss=2\">", tools: [{ name: "ask_coordinator", input: { question: "Which <b>color</b>?" } }] },
  { text: "noted" },
]));
writeFileSync(join(work, "brief.txt"), "go");
let browser = null;
const waiting = new Map();
const watchdog = setTimeout(() => {
  console.log("FAIL the run: no end after 90 s");
  try { browser?.kill(); daemon.kill(); } catch {}
  process.exit(1);
}, 90000);
const daemon = spawn(ztcl, ["--allow", "file,channels,exec,socket,clock,event,thread,meter", "--exec-env", "PATH=/usr/bin:/bin",
  "--tclsh", join(root, "main.tcl"), "serve", "--state", state, "--port", "0", "--secret-login"], { stdio: ["ignore", "pipe", "inherit"] });
let out = "";
daemon.stdout.on("data", (d) => (out += d));
for (let i = 0; i < 100 && !/code for the first passkey: (\S+)/.test(out); i++) await sleep(100);
const port = Number(/localhost:(\d+)/.exec(out)[1]);
const code = /code for the first passkey: (\S+)/.exec(out)[1];
const origin = `http://localhost:${port}`;
const token = readFileSync(join(state, "token"), "utf8").trim();

function request(method, path, headers = {}, body = "") {
  return new Promise((ok, bad) => {
    const r = http.request({ host: "127.0.0.1", port, method, path, headers: { Host: `localhost:${port}`, "Content-Length": Buffer.byteLength(body), ...headers } }, (res) => {
      let b = "";
      res.on("data", (d) => (b += d));
      res.on("end", () => ok({ status: res.statusCode, body: b }));
    });
    r.on("error", bad);
    r.end(body);
  });
}
const api = (method, path, body = "") => request(method, path, { Authorization: `Bearer ${token}`, "Content-Type": "application/json" }, body);
await api("POST", "/api/agents", JSON.stringify({ dir: work, model: `fake:${join(work, "f.json")}`, brief: "go", level: "none" }));
await api("GET", "/api/agents/a1/wait?timeout=20");

// Another origin: a page on 127.0.0.1 of another port that posts to the API.
const evil = http.createServer((req, res) => {
  res.writeHead(200, { "Content-Type": "text/html" });
  res.end(`<script>
    fetch("${origin}/api/agents/a1/stop", {method: "POST", credentials: "include", headers: {"Content-Type": "text/plain"}, body: "{}"})
      .then(r => document.title = "status " + r.status, e => document.title = "blocked");
  </script>`);
}).listen(0, "127.0.0.1");
await new Promise((r) => evil.on("listening", r));
const evilUrl = `http://127.0.0.1:${evil.address().port}/`;

// The browser.
browser = spawn(chromium, ["--headless=new", "--remote-debugging-pipe", `--user-data-dir=${join(tmp, "profile")}`,
  "--no-first-run", "--no-default-browser-check", "--disable-gpu", "about:blank"], {
  // Chromium puts a socket in TMPDIR, and a long path is refused.
  env: { ...process.env, TMPDIR: "/tmp" },
  stdio: ["ignore", "ignore", "pipe", "pipe", "pipe"] });
let chromeErr = "";
browser.stderr.on("data", (d) => (chromeErr += d));
browser.on("exit", (c, sig) => {
  for (const { bad } of waiting.values()) bad(new Error(`chromium ended (${c ?? sig}): ${chromeErr.slice(-800)}`));
  waiting.clear();
});
browser.stdio[3].on("error", (e) => console.log("pipe 3:", e.message));
browser.stdio[4].on("error", (e) => console.log("pipe 4:", e.message));
const toChrome = browser.stdio[3];
const fromChrome = browser.stdio[4];
let seq = 0;
const events = [];
let buf = Buffer.alloc(0);
fromChrome.on("data", (d) => {
  buf = Buffer.concat([buf, d]);
  let i;
  while ((i = buf.indexOf(0)) >= 0) {
    const msg = JSON.parse(buf.subarray(0, i).toString());
    buf = buf.subarray(i + 1);
    if (msg.id && waiting.has(msg.id)) {
      const { ok, bad } = waiting.get(msg.id);
      waiting.delete(msg.id);
      msg.error ? bad(new Error(JSON.stringify(msg.error))) : ok(msg.result);
    } else events.push(msg);
  }
});
function cdp(method, params = {}, sessionId) {
  const id = ++seq;
  toChrome.write(JSON.stringify({ id, method, params, sessionId }) + "\0");
  return new Promise((ok, bad) => waiting.set(id, { ok, bad }));
}
async function page(url) {
  const { targetId } = await cdp("Target.createTarget", { url: "about:blank" });
  const { sessionId } = await cdp("Target.attachToTarget", { targetId, flatten: true });
  await cdp("Page.enable", {}, sessionId);
  await cdp("Runtime.enable", {}, sessionId);
  return { sessionId, targetId };
}
async function go(s, url) {
  const n = events.length;
  await cdp("Page.navigate", { url }, s);
  for (let i = 0; i < 100; i++) {
    if (events.slice(n).some((e) => e.sessionId === s && e.method === "Page.loadEventFired")) return;
    await sleep(100);
  }
  throw new Error("no load of " + url);
}
async function js(s, expr) {
  const r = await cdp("Runtime.evaluate", { expression: `(async () => { ${expr} })()`, awaitPromise: true, returnByValue: true }, s);
  if (r.exceptionDetails) throw new Error(r.exceptionDetails.exception?.description || r.exceptionDetails.text);
  return r.result.value;
}
async function until(s, expr, ms = 10000) {
  for (let t = 0; t < ms; t += 100) {
    if (await js(s, `return Boolean(${expr})`)) return true;
    await sleep(100);
  }
  return false;
}

try {
  const { sessionId: s } = await page();
  await cdp("WebAuthn.enable", {}, s);
  const { authenticatorId } = await cdp("WebAuthn.addVirtualAuthenticator", {
    options: { protocol: "ctap2", transport: process.env.JCODE_AUTH_TRANSPORT || "internal", hasResidentKey: true, hasUserVerification: true, isUserVerified: true, automaticPresenceSimulation: true },
  }, s);
  await go(s, origin + "/");
  check("the page loads and shows the first registration", await until(s, `!document.getElementById("register").hidden`));

  // A wrong code first, then the right one.
  const wrong = await js(s, `document.getElementById("code").value = "nope"; await register(); return document.getElementById("codeErr").textContent`);
  check("a wrong one-time code is refused", /wrong one-time code/.test(wrong), wrong);
  const reg = await js(s, `document.getElementById("code").value = ${JSON.stringify(code)}; await register(); return document.getElementById("authMsg").textContent`);
  check("the first passkey is added with the code", /passkey is added/.test(reg), reg);
  const opts = await js(s, `const o = await post("/auth/login/begin"); return [o.hints, o.timeout]`).catch((e) => String(e));
  check("the sign-in asks for the phone first and waits 5 min", JSON.stringify(opts) === '[["hybrid"],300000]', JSON.stringify(opts));
  const fail = await js(s, `const g = navigator.credentials.get; navigator.credentials.get = async () => { throw new DOMException("The operation either timed out or was not allowed.", "NotAllowedError") }; await login(); navigator.credentials.get = g; return document.getElementById("authMsg").textContent`);
  check("a failed sign-in names the step and the reason", /^Failed at the passkey .*NotAllowedError/.test(fail), fail);
  const creds = await cdp("WebAuthn.getCredentials", { authenticatorId }, s);
  check("the authenticator holds one resident ES256 key", creds.credentials.length === 1 && creds.credentials[0].isResidentCredential, JSON.stringify(creds));

  await js(s, `await login()`);
  check("sign-in with the passkey shows the agents", await until(s, `!document.getElementById("app").hidden && document.querySelectorAll("#agents li").length === 1`));
  await js(s, `await post("/auth/logout"); location.reload()`).catch(() => {});
  await sleep(500);
  check("sign-out shows the sign-in again", await until(s, `!document.getElementById("login").hidden && document.getElementById("app").hidden`));
  const secretText = readFileSync(join(state, "web-secret"), "utf8").trim();
  check("the sign-in page shows the way of the secret, with a password field", await js(s, `return !document.getElementById("secretWay").hidden && document.getElementById("secretIn").type === "password" && document.getElementById("secretIn").autocomplete === "current-password"`));
  const badSecret = await js(s, `document.getElementById("secretIn").value = "AAAA-BBBB"; await secretLogin(); return document.getElementById("secretErr").textContent`);
  check("a wrong secret is refused under the field", /wrong secret/.test(badSecret), badSecret);
  await js(s, `document.getElementById("secretIn").value = ${JSON.stringify(secretText)}; await secretLogin()`);
  check("the secret signs in", await until(s, `!document.getElementById("app").hidden && document.getElementById("secretIn").value === ""`));
  await js(s, `await post("/auth/logout"); location.reload()`).catch(() => {});
  await sleep(500);
  await until(s, `!document.getElementById("login").hidden`);
  const second = await js(s, `try { await post("/auth/register/begin", {code: ""}); return "allowed" } catch (e) { return e.message }`);
  check("a second registration with no code is refused", /one-time code/.test(second), second);

  await js(s, `await login()`);
  check("sign-in again", await until(s, `!document.getElementById("app").hidden`));
  check("the list shows the isolation level", await until(s, `document.querySelector("#agents li .state")?.textContent.includes("isolation none")`));
  await js(s, `select("a1")`);
  check("the transcript shows the question", await until(s, `document.getElementById("log").textContent.includes("Which <b>color</b>?")`));
  const xss = await js(s, `await new Promise(r => setTimeout(r, 300)); return [window.__xss ?? 0, document.querySelectorAll("#log script, #log img, #log b").length, document.getElementById("log").textContent.includes("<script>window.__xss=1</script>")]`);
  check("agent text with <script> and onerror stays text", xss[0] === 0 && xss[1] === 0 && xss[2], JSON.stringify(xss));
  await js(s, `document.getElementById("text").value = "blue please"; document.getElementById("sendForm").requestSubmit()`);
  check("a sent message shows in the transcript", await until(s, `document.getElementById("log").textContent.includes("owner: blue please")`));
  check("the agent answers", await until(s, `document.getElementById("log").textContent.includes("noted")`));

  // A replayed assertion: the second use of one signed body.
  const replay = await js(s, `
    const o = await post("/auth/login/begin");
    o.challenge = b64u.dec(o.challenge);
    o.allowCredentials = o.allowCredentials.map(c => ({...c, id: b64u.dec(c.id)}));
    const a = await navigator.credentials.get({publicKey: o});
    const body = {id: b64u.enc(a.rawId), clientDataJSON: b64u.enc(a.response.clientDataJSON), authenticatorData: b64u.enc(a.response.authenticatorData), signature: b64u.enc(a.response.signature)};
    await post("/auth/login/finish", body);
    const r1 = await post("/auth/login/finish", body).then(() => "allowed", e => e.message);
    await post("/auth/login/begin");
    const r2 = await post("/auth/login/finish", body).then(() => "allowed", e => e.message);
    return [r1, r2]`);
  check("a replayed assertion is refused", /no challenge/.test(replay[0]) && /challenge does not match/.test(replay[1]), JSON.stringify(replay));

  // Another origin.
  const { sessionId: e } = await page();
  await go(e, evilUrl);
  await sleep(1000);
  const st = JSON.parse((await api("GET", "/api/agents/a1")).body).state;
  check("a page of another origin cannot stop an agent", st !== "stopped", st);
  const bad = await request("POST", "/auth/login/begin", { Origin: evilUrl.slice(0, -1) });
  check("a sign-in POST with another Origin is refused", bad.status === 403, String(bad.status));
  const rebind = await request("GET", "/api/agents", { Host: `evil.example:${port}`, Authorization: `Bearer ${token}` });
  check("a request with another Host is refused", rebind.status === 421, String(rebind.status));
} catch (err) {
  check("the run", false, err.stack + "\n" + chromeErr.slice(-2000));
} finally {
  browser.kill();
  daemon.kill();
  evil.close();
  await sleep(300);
  rmSync(tmp, { recursive: true, force: true });
}
clearTimeout(watchdog);
console.log(failed ? `${failed} failed` : "all passed");
process.exit(failed ? 1 : 0);
