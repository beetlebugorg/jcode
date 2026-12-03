# Faults

The faults of the live runs, from the coordinator. Each one has a test with the fake provider, unless the state says another test.

| # | Found | State | Commit |
|---|---|---|---|
| 1 | The model writes a tool call as text, or gives an empty reply, and the turn ends. | Fixed: a note to the model, and the agent goes on; after 4 such replies in a row the state is `stalled`. An empty reply is not kept. Tests agent-11, agent-12. | 126355b |
| 2 | One state `waiting` for each end. | Fixed: `done` (the tool `finish`, with the report), `asks`, `stalled`, `failed`, `capped`. `list` and `wait` show them. Tests agent-3, agent-12, daemon-2. | 126355b |
| 3 | A message cannot stop a hung command. | Fixed: `interrupt ID` kills the process group (found by a marker in /proc, also in a process thread); `--idle-timeout` (300 s) and `--exec-timeout` (1800 s) of `start`. Tests agent-13, agent-14, isolate-13 to isolate-15. | 126355b |
| 4 | `process` has no loopback interface. | In ztcl: PR beetlebugorg/ztcl#1334 (issue #1333, stacked on #1329) gives a process thread with no `socket` its own loopback, with no route out. It needs a new runner. | ztcl#1334 |
| 5 | A git worktree as the work folder: `git commit` is denied. | Fixed: `start` fails with the reason, unless `--write` gives the git folders. `--write`, `--env`, and `--mem` of `start`. Tests agent-19, agent-15, isolate-16. | 126355b |
| 6 | No cost of an agent. | Fixed: `prices` in `config.json`, `cost ID` (a Markdown table), and the USD in `list`. Test agent-20. | 126355b |
| 7 | A restart of `serve` leaves running agents waiting. | Fixed: each running agent goes on from its saved messages; an open tool call gets "interrupted by a restart of the daemon". Tests agent-9, agent-10. | 126355b |
| 8 | The CLI of the coordinator. | Fixed: `read --json`, `ask ID`, `tail ID`, and `list` with the state, the turns, the USD, and a cut at a word end. Test agent-20 (the cut). | 126355b |
| 9 | No clone and no diff. | Fixed: `start --clone URL\|PATH --branch NAME [--seed-cache DIR]`, and `diff ID` against the start commit. No test with the fake provider: it is in the CLI. | 126355b |
| 10 | No trusted checks. | Fixed: `start --check NAME=COMMAND` and the tool `check NAME`. Test agent-15. | 126355b |
| 11 | The speed of a model call. | Open: a kept connection and streaming need a TLS endpoint for the fake test; ztcl has no TLS server yet. | |
| 12 | The 9th process agent fails: "too many threads: the limit is 8". | Fixed: an agent that does not run holds no thread. `bin/run` gives `--threads-process 64` when the runner has the flag (beta.7 has none: the limit is 8). Test agent-18. | df19e04 |
| 13 | A reply that is not valid JSON ends the agent with a fault. | Fixed: the reply message must parse before it is kept, or the call fails and is retried. Bytes that are not UTF-8 caused the parse fault (see 14). Test agent-17. | df19e04 |
| 14 | A tool output with bytes that are not UTF-8 makes the transcript invalid. | Fixed: each output and each file read keep valid UTF-8 (U+FFFD and a note). Before, `encoding convertfrom` failed outside a catch. Test agent-17. | df19e04 |
| 15 | Many agents at one time: "the model call failed". | Fixed: up to 5 retries with a wait of 2 s, 4 s, ... for throttling, server, and network errors; the reason in `list` has the error. Test agent-16. | df19e04 |
