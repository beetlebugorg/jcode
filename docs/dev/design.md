# Design

This page has the design of version 0, the facts that it rests on, and what is not done.

## The parts

- One daemon process (`serve`) with one event loop. Each agent is a coroutine of the loop, so many agents run at one time. A model call and a command of the `run` tool are pipelines or thread messages with events: each wait yields.
- One HTTP port on 127.0.0.1 for the API, the web page, and the sign-in.
- The clients: the command line, the TUI, the window client, and the web page. The first three use the API with the token. The page uses it with a session cookie.

## The state folder

| File | What it has |
|---|---|
| `token` | The key of the command line, 32 random bytes as hex, mode 0600. |
| `port` | The port of the running daemon. |
| `config.json` | Optional: `isolation`, `region`, `max_turns`, `max_tokens`, `max_out`. |
| `passkeys.json` | The passkeys: the credential id, the COSE algorithm, the public key, and the counter. |
| `next-id` | The number of the next agent. |
| `agents/ID/meta.json` | The state of the agent. |
| `agents/ID/messages.jsonl` | The messages of the Converse API, one for each line. A restart goes on from them. |
| `agents/ID/transcript.jsonl` | The transcript: `n`, `t` (ms), `kind`, `text`. |
| `agents/ID/req-*.json` | The files of the last request to Bedrock. |

The folder has the mode 0700. Each file of an agent has the mode 0600.

## The API

Each route needs the token (`Authorization: Bearer`) or a session.

| Route | What it does |
|---|---|
| `GET /api/agents` | The list. |
| `POST /api/agents` | Starts an agent: `model`, `dir`, `brief`, `level`, `net`, `run`, `max_turns`, `max_tokens`, `max_out`. |
| `GET /api/agents/ID` | The state of one agent. |
| `GET /api/agents/ID/read?since=N&wait=S` | The entries after N. With `wait`, the reply waits up to S seconds (30 at most) for a new entry. |
| `GET /api/agents/ID/wait?timeout=S` | Waits until the state is not `running`, up to S seconds (60 at most). |
| `POST /api/agents/ID/send` | `{text}`. It answers a question, starts a new turn, or joins the next tool results. |
| `POST /api/agents/ID/stop` | Stops the agent. |

## The agent loop

1. Add the user message: the held tool results, an answer for an open `ask_coordinator`, a note for each other open tool use, the texts that came while the agent ran, and the input. Two user messages in a row become one.
2. Check the caps: the turns and the tokens (input plus output of each reply).
3. Call the model. On a failure, the agent waits; the next `send` tries again.
4. Run each tool use. `ask_coordinator` ends the turn with the question; the next `send` is its answer.
5. With no tool use, the agent waits.

A restart marks each running agent `waiting`. The next `send` starts a new loop from `messages.jsonl`.

## Facts of the runtime

Measured with ztcl 1.0.0-beta.7 (Debug, x86-64 Linux) and ztk 1.0.0-beta.8 on 2026-12-03.

- A script has no environment (`env` is empty), and a program of `exec` gets only the variables of `--exec-env`. `bin/run` gives `HOME`, `PATH`, and the AWS variables.
- ztcl has no HTTP package, no SQLite package in this build, and no HMAC or SHA-256 command for a script. The only SHA-256 is the field `script_sha256` of `ztcl::meter record -script TEXT`, over the UTF-8 of TEXT. `lib/sig.tcl` uses it for the client data and the RP id of WebAuthn.
- `ztcl::meter verify` checks only a meter record. ztcl has no command that checks an Ed25519 or ECDSA signature of other bytes. Pull request beetlebugorg/ztcl#1319 (issue #1318) adds `ztcl::crypto verify`, `sign`, and `pubkey`. With a ztcl that has it, the sign-in works; with no such ztcl, each sign-in fails.
- `file normalize` does not follow a symbolic link in the middle of a path. `lib/paths.tcl` walks each path itself.
- A `catch` that spans a `yield` crashes the Debug runner (an assertion in `runCaughtBody`) when the coroutine resumes from the event loop. The code has no catch around a yield. The agent loop has no catch; `bgerror` ends an agent whose loop failed.
- `expr rand()` has a fixed seed. Secrets come from `/dev/urandom`.
- `thread::create -isolation process -files host -caps {exec channels file} -write [list DIR]` works on this host (Landlock, user namespaces, cgroup v2 with cpu, memory, pids). A write outside DIR fails with "Permission denied". A TCP connection fails with no `socket` capability. A DNS lookup over UDP works. A program that allocates 700 MB under `--thread-mem 268435456` ends with the code 137.
- `/dev/kvm` exists, but the store of `ztcl::vm` has no image `ztcl-guest`. The level `vm` fails at `start` with the reason. It was not tested with a guest.
- ztcl has a TLS client and no TLS server, so the daemon serves HTTP on 127.0.0.1 only. A passkey needs a secure context: `http://localhost` is one, and another host needs HTTPS.

## Isolation

`lib/isolate.tcl` has one interface (`check`, `open`, `run`, `close`, `kill`) and a backend for each level. `start` calls `open`, and `open` fails when `check` gives a reason. The level applies to the `run` tool. The file tools run in the daemon with the path check at each level.

The memory limit of `process` is the limit of one thread of the daemon (`--thread-mem`), the same for each agent. ztcl has no option for the memory of one thread.

## WebAuthn

The RP id is `localhost` and the origin is `http://localhost:PORT`. The checks are in `lib/webauthn.tcl`. The attestation statement is not checked: the one-time code of the terminal is the trust of the first passkey. A session can add more passkeys with no code.

## Not done in version 0

- The `vm` level was not run: no guest image is installed. The file tools of an agent at the level `vm` act on the host folder, with the path check, and not in the guest.
- The `aws` program is the transport of Bedrock: no SigV4 in Tcl, as ztcl has no HMAC-SHA256 command. The model call has the full power of the user, as each `exec` has.
- The check of a path and the open of the file are two steps. A program of the agent can change a folder into a link between them.
- No streaming of model output. The transcript gets each reply when it is complete.
- No cap of the total spend of all agents, and no per-agent memory limit.
- No TLS, so no access from another host.
- The web page has no test in a browser. The routes have tests with signatures from `ztcl::crypto sign` and from openssl.
- The TUI is a line interface. `ztcl::vt` keeps the state of a terminal and does not draw on the terminal of the user.
- No `ztcl.project`: its `name` key would be a second place of the working name. The tests run through `tools/test.sh`.

## Decisions for the owner

1. Merge ztcl#1319, or name another form of the signature command. The sign-in waits for it.
2. Install the guest image of `ztcl::vm` (`ztcl::vm image fetch`) on this host, so the level `vm` can run and get tests.
3. The default level is `process`. Keep it, or choose `none` for speed.
4. Keep the `aws` program as the transport, or add HMAC-SHA256 to ztcl (`ztcl::hash hmac sha256`) for SigV4 in Tcl.
5. A name for the project.

## Planned: remote hosts

A backend `host` above `vm`: the daemon starts a host in the cloud (AWS EC2 first), runs a job there, streams the result lines, and stops the host. Nothing of it is built.

Commands:

- `roost host start --profile P`: starts a host from the profile P (an image, a type of instance, a region, the caps) and gives its id.
- `roost host run ID --commit HASH --job NAME`: runs a job on a commit and streams the result lines to the transcript.
- `roost host stop ID`.
- `start --isolation host --profile P`: an agent whose `run` tool runs on the host.

The interface of `lib/isolate.tcl` stays the same: `check` gives a reason when the profile or the AWS access is absent, `open` starts or takes a host, `run` sends one command and yields until its end, and `close` stops the host.

Requirements:

- The host has no secret: a read-only clone of the repository, no token that can write, and no AWS key that can start an instance. The daemon holds the launch rights; the host gets none.
- The host stops itself after a time limit that it gets at the start, also when the daemon is gone (a shutdown timer in the image, and the instance setting "terminate on shutdown").
- A cap on the count of hosts at one time and on the run time of each host, in `config.json`. A start past a cap fails with the reason.
- The result names the exact commit hash and the tree hash that ran.
- A prepared image with the tools and a warm build cache (the Zig cache of the main branch), so a job does not build from nothing.
- The first user is the gate of ztcl in lanes (`coord-tools/gate-lanes.sh`): a quick phase, then the slow checks in lanes. A host for each lane runs a part of the checks of one commit, and the daemon joins the result lines in the form of `gate.tcl`.
