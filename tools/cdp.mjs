// SPDX-License-Identifier: MIT
//
// A small client of the Chrome DevTools Protocol for headless Chromium,
// over --remote-debugging-pipe (fd 3 and 4, messages that end with a NUL
// byte). It uses only the built-in modules of Node. tools/shots.mjs uses
// it to take the pictures of the docs.

import { spawn } from "node:child_process";
import { join } from "node:path";

export const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

// Starts Chromium with a profile in DIR. Gives {cdp, page, go, js, until, close}.
export function launch(chromium, dir) {
  const waiting = new Map();
  const events = [];
  let seq = 0;
  let err = "";
  const browser = spawn(chromium, ["--headless=new", "--remote-debugging-pipe", `--user-data-dir=${join(dir, "profile")}`,
    "--no-first-run", "--no-default-browser-check", "--disable-gpu", "--hide-scrollbars", "--font-render-hinting=none", "about:blank"], {
    // Chromium puts a socket in TMPDIR, and a long path is refused.
    env: { ...process.env, TMPDIR: "/tmp" },
    stdio: ["ignore", "ignore", "pipe", "pipe", "pipe"] });
  browser.stderr.on("data", (d) => (err += d));
  browser.on("exit", (c, sig) => {
    for (const { bad } of waiting.values()) bad(new Error(`chromium ended (${c ?? sig}): ${err.slice(-800)}`));
    waiting.clear();
  });
  let buf = Buffer.alloc(0);
  browser.stdio[4].on("data", (d) => {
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
    browser.stdio[3].write(JSON.stringify({ id, method, params, sessionId }) + "\0");
    return new Promise((ok, bad) => waiting.set(id, { ok, bad }));
  }
  async function page() {
    const { targetId } = await cdp("Target.createTarget", { url: "about:blank" });
    const { sessionId } = await cdp("Target.attachToTarget", { targetId, flatten: true });
    await cdp("Page.enable", {}, sessionId);
    await cdp("Runtime.enable", {}, sessionId);
    return sessionId;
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
  return { cdp, page, go, js, until, close: () => browser.kill() };
}
