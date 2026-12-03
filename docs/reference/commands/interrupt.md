# jcode interrupt

## Synopsis

```sh
jcode interrupt ID
```

## Description

Kills the command that the agent ID runs now, with each process of its process group, or deletes its guest at the level `vm`. The tool result is "stopped by the coordinator", and the agent goes on: it can try another command. To end the agent, use [`jcode stop`](stop.md).

## Examples

```console
$ jcode start --dir hello --model fake:run.json --brief brief.md --run all
a1
$ jcode wait a1 --timeout 20 > /dev/null
$ jcode interrupt a1
jcode: 409: the agent a1 runs no command
```

## Errors

| Message | Cause |
|---|---|
| `409: the agent ID runs no command` | No command of the agent runs now. |
