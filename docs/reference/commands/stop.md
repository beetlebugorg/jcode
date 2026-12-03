# jcode stop

## Synopsis

```sh
jcode stop ID
```

## Description

Stops the agent ID and the command that it runs, and prints its line. A stopped agent cannot go on: `send` is refused.

## Examples

```console
$ jcode start --dir hello --model fake:run.json --brief brief.md --run all
a1
$ jcode wait a1 --timeout 20 > /dev/null
$ jcode stop a1
a1 stopped none turns 4/40 tokens 480 (in400 out80 cr0 cw0) fake:… …/hello | stopped by a request
$ jcode send a1 go on
jcode: 409: the agent a1 is stopped
```
