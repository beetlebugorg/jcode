# roost

roost is a small agent harness in Tcl. It runs on the ztcl runner. The window client runs on ztk. `roost` is a working name: `lib/name.tcl` and the name of the folder hold it.

A coordinator, such as a Claude Code session, starts the daemon in the background and runs coding agents on it. Each agent is a loop of model calls and tool calls in one work folder. The coordinator and each agent exchange messages through a short command line. The owner opens the web page of the daemon, signs in with a passkey, and talks to an agent too.

## Start

```sh
bin/run serve > ~/.local/state/roost.log 2>&1 &
bin/run start --dir ~/src/project --model us.amazon.ergo-1.0 --brief brief.md --isolation process
bin/run wait a1
```

`bin/run` starts `main.tcl` in the ztcl runner with the capabilities of the program. Put a ztcl on the `PATH`, or give it in `ZTCL`. A ztcl script reads no environment, so `bin/run` gives the programs of `exec` the variables `HOME` and `PATH`, and the AWS variables that are set.

## Commands

| Command | What it does |
|---|---|
| `serve [--port N]` | Runs the daemon on 127.0.0.1 (port 7717 by default). It prints the URL and the one-time code of the first passkey. |
| `start --dir D --model M --brief FILE` | Starts an agent and prints its id. Options: `--isolation none\|process\|vm`, `--net`, `--run off\|all\|WORD,WORD`, `--max-turns N`, `--max-tokens N`, `--max-out N`. |
| `list` | One line for each agent: the id, the state, the isolation level, the turns, the tokens, the model, the folder, and the question or the reason. |
| `send ID TEXT...` | Sends a message to the agent. `-` as TEXT reads the standard input. It answers a question of the agent. |
| `read ID [--since N] [--full]` | Prints the transcript entries after N, one line each: `N KIND: TEXT`. `--full` prints the full text. |
| `wait ID [--timeout S]` | Waits until the agent needs input or ends, and prints its line. |
| `stop ID` | Stops the agent and the command that it runs. |
| `tui` | The terminal client. |
| `gui` | The window client in ztk (`ZTK` names the runner). |

Each command takes `--state DIR`. The default state folder is `~/.local/state/roost`.

The states of an agent: `running`, `waiting` (it ended its turn, it asks a question, a model call failed, or the daemon restarted), `stopped`, and `ended` (a cap or a fault).

## Models

A model id goes to AWS Bedrock through the Converse API. With `ztcl::crypto hmac` and `ztcl::tls`, the daemon signs the HTTPS call with SigV4 in Tcl. Without them, the `aws` program is the transport. The credentials come from `~/.aws/credentials` or `aws configure export-credentials`. `config.json` in the state folder can set `region` (default `us-east-1`). `fake:PATH` is the fake provider of the tests: PATH is a JSON array of replies.

## The tools of an agent

`read_file`, `write_file`, `edit_file`, `list_files`, `search`, `run` (only with `--run`), and `ask_coordinator`. Each path is relative to the work folder, and the file tools refuse each path outside it, also through a symbolic link.

## Isolation

The level applies to the `run` tool. The model calls run in the daemon.

| Level | What it protects against |
|---|---|
| `none` | Nothing. The command runs with `exec` and has the full power of the user. It can read and change each file of the user and reach the network. |
| `process` | A command can change only the work folder, has no TCP network unless `--net`, and has a memory limit (`THREAD_MEM` of `bin/run`, 1 GiB by default) and the process limits of the cgroup. It can still read the files of the user, send UDP (such as DNS), and ask a service of the user session over a UNIX socket to act for it. |
| `vm` | A command runs in a new Linux guest of `ztcl::vm` for each call, with the work folder at `/work` and a network only with `--net`. It needs KVM and the guest image `ztcl-guest`. |

The default level is `process` (`isolation` in `config.json`). A level that the host cannot give makes `start` fail with the reason. The daemon never falls back to a weaker level.

`--run off` (the default) removes the `run` tool. `--run all` gives a shell. `--run git,make` gives only commands whose first word is in the list, with no shell syntax.

## Security

- The daemon listens on 127.0.0.1 only, and it refuses a request with another Host header.
- The command line reads the token file (`token`, mode 0600) of the state folder. A request with the token and an Origin header is refused.
- The web page needs a passkey. The first passkey needs the one-time code that `serve` prints. The session cookie is HttpOnly and SameSite=Strict. Each POST of a session needs the Origin of the daemon and the CSRF token of the session.
- The sign-in needs the command `ztcl::crypto verify` (ztcl pull request "Add ztcl::crypto"). A ztcl without it refuses each sign-in, and the page says why.
- Text from an agent is data. The command line prints it with each control character replaced, and no code path runs it as a command.

## Tests

```sh
tools/test.sh                 # the offline tests, with the fake provider
LIVE=1 tools/test.sh tests/live.test   # one smoke test with AWS Bedrock
```

The test of the window client runs when `ztk` is on the `PATH` or in `ZTK`.

## Files

| Path | What it has |
|---|---|
| `main.tcl` | The start: it reads the command line and runs a command. |
| `bin/run` | The launcher. |
| `lib/name.tcl` | The name and the version. |
| `lib/agent.tcl` | The agent loop, the transcript, and the state on disk. |
| `lib/provider.tcl` | The model providers: Bedrock and the fake. |
| `lib/tools.tcl`, `lib/paths.tcl` | The tools and the path check. |
| `lib/isolate.tcl` | The isolation levels. |
| `lib/daemon.tcl`, `lib/http.tcl` | The daemon, the API, and the HTTP server and client. |
| `lib/web.tcl`, `lib/webauthn.tcl`, `lib/cbor.tcl`, `lib/sig.tcl` | The web routes and the passkey checks. |
| `lib/cli.tcl`, `lib/tui.tcl`, `gui/main.tcl` | The clients. |
| `web/` | The web page. |
| `tests/` | The tests and their runner. |
| `docs/dev/design.md` | The design and what is not done. |
