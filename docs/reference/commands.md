# Commands

`jcode COMMAND ...` runs a command. `jcode --help` prints the list. Each command takes `--state DIR`, the [state folder](state-folder.md); the default is `~/.local/state/jcode`.

An error prints `jcode: TEXT` on the standard error, with the exit code 1. An error of the daemon starts with its HTTP status, such as `jcode: 409: the agent a1 is stopped` ([Errors](errors.md)).

| Command | Description |
|---|---|
| [`jcode serve`](commands/serve.md) | Runs the daemon. |
| [`jcode start`](commands/start.md) | Starts an agent. |
| [`jcode list`](commands/list.md) | One line for each agent. |
| [`jcode wait`](commands/wait.md) | Waits until an agent is not running. |
| [`jcode ask`](commands/ask.md) | The question of an agent. |
| [`jcode send`](commands/send.md) | A message to an agent. |
| [`jcode read`](commands/read.md) | The transcript of an agent. |
| [`jcode tail`](commands/tail.md) | Follows the transcript. |
| [`jcode interrupt`](commands/interrupt.md) | Stops the running command of an agent. |
| [`jcode stop`](commands/stop.md) | Stops an agent. |
| [`jcode cost`](commands/cost.md) | The tokens, the USD, and the times of an agent. |
| [`jcode diff`](commands/diff.md) | The changes of an agent. |
| [`jcode cloud`](commands/cloud.md) | The instances of the level `cloud`. |
| [`jcode pr`](commands/pr.md) | Pushes the commits of an agent and opens a pull request. |
| [`jcode coordinate`](commands/coordinate.md) | Runs the coordinator rules of a project, with no model. |
| [`jcode secret`](commands/secret.md) | The file of the shared secret of the web page. |
| [`jcode tui`](commands/tui.md) | The terminal client. |
| [`jcode gui`](commands/gui.md) | The window client. |

The examples of each page run in CI with the fake provider: `tools/doc-examples.tcl` runs each `console` block and compares the output.
