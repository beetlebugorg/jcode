# jcode tail

## Synopsis

```sh
jcode tail ID ?--since N?
```

## Description

Prints the entries of the transcript after the entry N, and then each new entry as it comes. It ends when the agent is `capped` or `stopped`, with a last line that has the state, and else runs until you stop it.

## Options

| Option | Description |
|---|---|
| `--since N` | Only the entries after the entry N. The default is 0. |

## Examples

```console
$ jcode start --dir hello --model fake:run.json --brief brief.md --run all
a1
$ jcode wait a1 --timeout 20 > /dev/null
$ jcode stop a1 > /dev/null
$ jcode tail a1 --since 10
11 ask: Both cases work. Shall I also add a --help option?
12 state: stopped: stopped by a request
stopped
```
