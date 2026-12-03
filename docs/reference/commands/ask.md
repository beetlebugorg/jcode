# jcode ask

## Synopsis

```sh
jcode ask ID
```

## Description

Prints the full question of the agent ID, which is in the state `asks`. Answer it with [`jcode send`](send.md).

## Examples

```console
$ jcode start --dir hello --model fake:run.json --brief brief.md --run all
a1
$ jcode wait a1 --timeout 20 > /dev/null
$ jcode ask a1
Both cases work. Shall I also add a --help option?
```
