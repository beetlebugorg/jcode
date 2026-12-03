# Agent instructions

jcode is an agent harness in Tcl for ztcl. A daemon runs coding agents in the background. A coordinator, a person or an AI session, talks to them with a command line, a terminal client, a window client (ztk), or a web page with a passkey sign-in.

Read [WRITING.md](WRITING.md) before you write code comments, commits, or PRs. Read [PROCESS.md](PROCESS.md) for the work model. Read [docs/dev/design.md](docs/dev/design.md) before you change the daemon, the isolation, or the sign-in.

Put plans, task lists, reviews, and results in `docs/dev/`. The user pages are in `docs/`, and `site.fm` lists them. A command on a user page is one that ran, with its real output. [docs/dev/faults.md](docs/dev/faults.md) lists the faults of live runs and their state.

## Commands

Use ztcl 1.0.0-beta.7 or later. The tests need no network and no AWS account.

| Command | What it does |
|---|---|
| `ztcl build` | Builds the program `build/jcode` from `ztcl.project`. |
| `ztcl test` | Runs the tests of `tests/unit/`, which need no capability. |
| `tools/test.sh` | Runs `ztcl test`, then each other test with the fake provider. `ZTCL` names the runner, `ZTK` the ztk runner for the window client, and `LIVE=1` adds one call of Bedrock. |
| `tools/test.sh tests/agent.test` | Runs one test file. |
| `node tests/browser.mjs CHROMIUM ZTCL` | Tests the web page in headless Chromium, with a virtual passkey. |
| `bin/jcode serve` | Runs the daemon. |
| `ztcl --allow file,channels,exec,clock,event --tclsh tools/doc-examples.tcl build/jcode TMP docs/reference/commands/*.md` | Runs the examples of the command reference. |
| `node tools/shots.mjs CHROMIUM ZTCL docs/images` | Makes the pictures of the docs. The repository has no binary file. |
| `flight-manual build -strict _site` | Builds the docs site from `site.fm` and `docs/`. `.github/workflows/docs.yml` has the version of Flight Manual. |

## Rules

1. Run `tools/test.sh` before each commit. The tests must pass, also with a runner that has no `ztcl::crypto` (such as 1.0.0-beta.7).
2. Add no dependency: the code is Tcl on ztcl and ztk, and the web page uses no library. Copy no code from another project.
3. Each input is hostile: the HTTP requests, the JSON of the API, the replies of the model, the output of each tool, and each path. No reply and no tool output may end an agent or the daemon.
4. A security check of the daemon has a test: the Host header, the token, the session, the Origin, the CSRF header, the paths of the work folder, and the escape of agent text.
5. No `catch` spans a `yield` (beetlebugorg/ztcl#1321).
6. An isolation level that the host cannot give makes `start` fail with the reason. The daemon never falls back to a weaker level.
7. Write no secret to a file or a log: the token is in the state folder with mode 0600, and the AWS credentials stay in memory.
8. Each source file starts with a comment that explains it, and an SPDX line for MIT.

## Commits and merges

- Follow the commit rules in WRITING.md.
- Add no attribution lines, co-author lines, or session links.
- Merge by rebase only.
