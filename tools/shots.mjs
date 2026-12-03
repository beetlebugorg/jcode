// SPDX-License-Identifier: MIT
//
// Makes the pictures of the docs from a scripted run, so that each
// picture shows the current code. The repository has no picture: the
// docs build runs this script first.
//
//   node tools/shots.mjs CHROMIUM ZTCL OUT
//
// The steps: start a daemon in a new state folder; start one agent with
// the fake provider in a new git repository, with the steps of
// tools/shots-run.json; answer its question; then take
//
//   OUT/web.png        the web page at 1280 x 800
//   OUT/web-phone.png  the web page at 390 x 844 (2x, mobile)
//   OUT/tui.svg        the terminal client, as text in an SVG
//
// The page needs a passkey session, and a scripted run has no
// authenticator. So the page loads through a small proxy of this script:
// it answers /auth/state with a session, and gives each /api/ request
// the token of the state folder. The page and its code are the ones of
// the daemon.

import { spawn, execFileSync } from "node:child_process";
import { mkdtempSync, mkdirSync, writeFileSync, readFileSync, rmSync, copyFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, dirname } from "node:path";
import { fileURLToPath } from "node:url";
import http from "node:http";
import { launch, sleep } from "./cdp.mjs";

const [chromium, ztcl, out] = process.argv.slice(2);
if (!chromium || !ztcl || !out) {
  console.error("usage: node tools/shots.mjs CHROMIUM ZTCL OUT");
  process.exit(2);
}
const root = dirname(dirname(fileURLToPath(import.meta.url)));
const tmp = mkdtempSync(join(tmpdir(), "jcode-shots-"));
mkdirSync(out, { recursive: true });
const caps = ["--allow", "file,channels,exec,socket,clock,event,thread,meter", "--exec-env", "PATH=/usr/bin:/bin"];
const main = join(root, "main.tcl");

// The work folder: a git repository with one script.
const work = join(tmp, "hello");
mkdirSync(work);
const git = (...a) => execFileSync("git", ["-C", work, "-c", "user.name=jcode", "-c", "user.email=jcode@example.com", ...a]);
git("init", "-q", "-b", "main");
writeFileSync(join(work, "hello.sh"), '#!/bin/sh\n# Prints a greeting.\necho "hello"\n', { mode: 0o755 });
git("add", ".");
git("commit", "-qm", "init");
copyFileSync(join(root, "tools", "shots-run.json"), join(tmp, "run.json"));

const state = join(tmp, "state");
const daemon = spawn(ztcl, [...caps, "--tclsh", main, "serve", "--state", state, "--port", "0"], { stdio: ["ignore", "pipe", "inherit"] });
let log = "";
daemon.stdout.on("data", (d) => (log += d));
for (let i = 0; i < 100 && !/localhost:(\d+)/.test(log); i++) await sleep(100);
const dport = Number(/localhost:(\d+)/.exec(log)[1]);
const token = readFileSync(join(state, "token"), "utf8").trim();

function api(method, path, body = "") {
  return new Promise((ok, bad) => {
    const r = http.request({ host: "127.0.0.1", port: dport, method, path,
      headers: { Host: `localhost:${dport}`, Authorization: `Bearer ${token}`, "Content-Type": "application/json", "Content-Length": Buffer.byteLength(body) } }, (res) => {
      let b = "";
      res.on("data", (d) => (b += d));
      res.on("end", () => ok(b));
    });
    r.on("error", bad);
    r.end(body);
  });
}

let browser = null;
try {
  await api("POST", "/api/agents", JSON.stringify({ dir: work, model: `fake:${join(tmp, "run.json")}`, level: "none", run: "all",
    brief: "Change hello.sh so that it takes a name as its first argument and prints \"hello, NAME\". With no argument it prints \"hello, world\". Run it to check both cases, then finish with a short report." }));
  await api("GET", "/api/agents/a1/wait?timeout=20");
  await api("POST", "/api/agents/a1/send", JSON.stringify({ text: "No. Keep it to the name." }));
  await api("GET", "/api/agents/a1/wait?timeout=20");

  // The proxy: the page of the daemon, with a session for the shots.
  const proxy = http.createServer((req, res) => {
    if (req.url === "/auth/state") {
      res.writeHead(200, { "Content-Type": "application/json" });
      res.end(JSON.stringify({ registered: true, signedIn: true, missing: "", name: "jcode", csrf: "shots" }));
      return;
    }
    const headers = { Host: `localhost:${dport}` };
    if (req.url.startsWith("/api/")) headers.Authorization = `Bearer ${token}`;
    if (req.headers["content-type"]) headers["Content-Type"] = req.headers["content-type"];
    const p = http.request({ host: "127.0.0.1", port: dport, method: req.method, path: req.url, headers }, (r) => {
      res.writeHead(r.statusCode, r.headers);
      r.pipe(res);
    });
    // A long poll of the page can still wait when the daemon ends.
    p.on("error", () => res.destroy());
    req.pipe(p);
  }).listen(0, "127.0.0.1");
  await new Promise((r) => proxy.on("listening", r));
  const url = `http://127.0.0.1:${proxy.address().port}/`;

  browser = launch(chromium, tmp);
  for (const [name, width, height, mobile] of [["web.png", 1280, 800, false], ["web-phone.png", 390, 844, true]]) {
    const s = await browser.page();
    await browser.cdp("Emulation.setDeviceMetricsOverride", { width, height, deviceScaleFactor: mobile ? 2 : 1, mobile }, s);
    await browser.go(s, url);
    if (!(await browser.until(s, `!document.getElementById("app").hidden && document.querySelectorAll("#agents li").length === 1`))) {
      throw new Error("the page shows no agent");
    }
    await browser.js(s, `select("a1")`);
    await browser.until(s, `document.getElementById("log").textContent.includes("report")`);
    await sleep(300);
    const shot = await browser.cdp("Page.captureScreenshot", { format: "png" }, s);
    writeFileSync(join(out, name), Buffer.from(shot.data, "base64"));
    console.log("wrote", join(out, name));
  }
  proxy.close();

  // The terminal client.
  const tui = spawn(ztcl, [...caps, "--tclsh", main, "tui", "--state", state], { stdio: ["pipe", "pipe", "inherit"] });
  let text = "";
  tui.stdout.on("data", (d) => (text += d));
  tui.stdin.write("/list\n/open a1\n");
  await sleep(1500);
  tui.stdin.write("/quit\n");
  await new Promise((r) => tui.on("exit", r));
  writeFileSync(join(out, "tui.svg"), terminalSvg(text));
  console.log("wrote", join(out, "tui.svg"));
} finally {
  browser?.close();
  daemon.kill();
  await sleep(300);
  rmSync(tmp, { recursive: true, force: true });
}

// Draws terminal text with the SGR colors of 30 to 37 and 90 as an SVG.
function terminalSvg(text) {
  const colors = { 30: "#26231c", 31: "#f5a698", 32: "#9fd6a9", 33: "#ecc877", 34: "#abc4f2", 35: "#cfb5ee", 36: "#93dcd6", 37: "#ece7da", 90: "#a39c8a" };
  const esc = (s) => s.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
  const lines = text.replace(/\r/g, "").split("\n").filter((l) => l !== "").map((l) => l.length > 160 ? l.slice(0, 159) + "…" : l);
  const lh = 18, cw = 7.8, pad = 14;
  const width = Math.ceil(Math.min(160, Math.max(...lines.map((l) => l.replace(/\x1b\[[0-9;]*m/g, "").length))) * cw + 2 * pad);
  const height = lines.length * lh + 2 * pad;
  let body = "";
  lines.forEach((l, i) => {
    let fill = "#ece7da", spans = "";
    for (const part of l.split(/(\x1b\[[0-9;]*m)/)) {
      const m = /^\x1b\[([0-9;]*)m$/.exec(part);
      if (m) { const c = Number(m[1].split(";").pop() || 0); fill = colors[c] || "#ece7da"; continue; }
      if (part) spans += `<tspan fill="${fill}">${esc(part)}</tspan>`;
    }
    body += `<text x="${pad}" y="${pad + (i + 1) * lh - 5}" xml:space="preserve">${spans}</text>\n`;
  });
  return `<svg xmlns="http://www.w3.org/2000/svg" width="${width}" height="${height}" viewBox="0 0 ${width} ${height}" role="img" aria-label="The terminal client of jcode">
<rect width="100%" height="100%" rx="8" fill="#171612"/>
<g font-family="ui-monospace, SFMono-Regular, Menlo, Consolas, monospace" font-size="13">
${body}</g>
</svg>
`;
}
