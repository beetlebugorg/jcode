# Commands

`bin/run COMMAND ...` runs a command of roost. `bin/run --help` prints the list. Each command takes `--state DIR`, the [state folder](state-folder.md); the default is `~/.local/state/roost`.

An error prints `roost: TEXT` on the standard error, and the exit code is 1. An error of the daemon starts with its HTTP status, such as `roost: 409: the agent a6 is stopped` ([Errors](errors.md)).

## serve

```sh
bin/run serve [--port N]
```

Runs the daemon on 127.0.0.1, port 7717 by default (`--port 0` takes a free port). It prints the URL, the state folder, and the one-time code of the first passkey. It writes the port to the file `port` of the state folder, and the clients read it there. Each agent that was `running` goes on ([States](states.md#a-restart)).

`--bind` accepts only `127.0.0.1` and `localhost`: a passkey on another host needs HTTPS, and the daemon has no TLS server.

## start

```sh
bin/run start --dir D --model M --brief FILE [options]
```

Starts an agent and prints its id (`a1`, `a2`, and on).

| Option | What it does | Default |
|---|---|---|
| `--dir D` | The work folder. It must exist, unless `--clone` makes it. | none |
| `--model M` | The model id of Bedrock, such as `us.amazon.ergo-1.0`, or `fake:PATH` ([Configuration](configuration.md#models)). | none |
| `--brief FILE` | The file of the task. | none |
| `--isolation L` | `none`, `process`, or `vm` ([Isolation](isolation.md)). | `isolation` of `config.json`, else `process` |
| `--net` | Gives the commands of the agent the network. | off |
| `--run R` | The `run` tool: `off`, `all` (a shell), or `WORD,WORD` (only commands whose first word is in the list, with no shell syntax). | `off` |
| `--max-turns N` | The cap of model calls. | 40 |
| `--max-tokens N` | The cap of the sum of the tokens. | 400000 |
| `--max-out N` | The output tokens of one model call. | 4096 |
| `--idle-timeout S` | A command with no output for S seconds gets a kill. 0 is no limit. | 300 |
| `--exec-timeout S` | The time of one command. 0 is no limit. | 1800 |
| `--mem SIZE` | The memory of the commands at the level `process`, such as `4G`. Needs a ztcl later than beta.7. | none |
| `--write PATH` | One more path that the commands can change. More than once. | none |
| `--env K=V` | A variable for the commands. More than once. | none |
| `--check NAME=COMMAND` | A trusted check: the tool `check NAME` runs COMMAND on the host ([Tools](tools.md#check)). More than once. | none |
| `--clone URL\|PATH` | Makes `--dir` as a clone of the repository. Needs `--branch`. | none |
| `--branch NAME` | The new branch of the clone. | none |
| `--seed-cache DIR` | Copies DIR into the clone, such as a build cache. Needs `--clone`. | none |

## list

```sh
bin/run list
```

One line for each agent: the id, the state, the level, the turns and their cap, the tokens (in, out, cache read, cache write), the USD, the model, the folder, and after `|` the question or the reason, cut at a word end.

## send

```sh
bin/run send ID TEXT...
bin/run send ID -
```

Sends a message to the agent. `-` reads the text from the standard input. It answers a question of an agent in the state `asks`, and makes an agent in the state `done`, `stalled`, or `failed` go on. For a `running` agent, the text goes with the next tool results. It prints the line of the agent.

## read

```sh
bin/run read ID [--since N] [--full] [--json]
```

Prints the transcript entries after the entry N, one line each: `N KIND: TEXT`. The text is cut to one line, with each control character replaced. `--full` prints the full text. `--json` prints the JSON of the API: `{"state":…,"last":N,"entries":[{"n":…,"t":…,"kind":…,"text":…}]}`.

The kinds of an entry: `brief`, `agent` (text of the model), `tool` (a tool call), `result`, `ask`, `user` (a message of the coordinator or the owner), `note`, `state`, `error`, and `report`.

## tail

```sh
bin/run tail ID [--since N]
```

Prints the new entries as they come. It runs until the agent is `capped` or `stopped`, or until you stop it.

## ask

```sh
bin/run ask ID
```

Prints the full question of an agent in the state `asks`.

## wait

```sh
bin/run wait ID [--timeout S]
```

Waits until the agent is not `running`, and prints its line. With `--timeout`, it stops after S seconds and prints `timeout:` before the line.

## interrupt

```sh
bin/run interrupt ID
```

Kills the command that the agent runs now, with its process group. The tool result is "stopped by the coordinator", and the agent goes on. With no command, the error is `409: the agent ID runs no command`.

## cost

```sh
bin/run cost ID
```

Prints a Markdown table: the four token counts and the USD of each, then the count of model calls, the wall time, the time in model calls, the time in tools, and the time of waiting for the coordinator.

## diff

```sh
bin/run diff ID
```

Prints the changes of the work folder against the start commit of `--clone`, or against the first commit of the repository: a summary, the status, the diff, and the full text of each new file.

## stop

```sh
bin/run stop ID
```

Stops the agent and the command that it runs. A stopped agent cannot go on.

## tui and gui

```sh
bin/run tui
bin/run gui
```

The terminal client and the window client ([Clients](clients.md)).
