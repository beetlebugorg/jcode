# jcode coordinate

## Synopsis

```sh
jcode coordinate --dir D [--every S] [--send CMD] [--once]
```

## Description

Runs the coordinator rules of a project, with no model and no daemon. Each S seconds (default 60), the command runs `./dev coord tick` in the folder D. It runs the program with no shell, and the environment passes through. The output of the tick is one Tcl list for each line.

| Line of the tick | Output |
|---|---|
| `send WORKER TEXT` | With `--send CMD`, runs CMD with WORKER and TEXT as the last two arguments, and prints `sent WORKER: TEXT`. A failure prints `send failed WORKER: ERROR`, and the loop goes on. With no `--send`, prints `send WORKER: TEXT`. |
| `wake TEXT` | Prints `wake: TEXT`. |
| Any other line | Prints `bad line: LINE`. |

A tick that exits with a code other than 0 prints `tick failed: LAST LINE`, and the loop goes on. `--once` runs one tick and exits with 0. Without it, the command runs until you stop it.
