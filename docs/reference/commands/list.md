# jcode list

## Synopsis

```sh
jcode list
```

## Description

Prints one line for each agent: the id, the [state](../states.md), the isolation level, the turns and their cap, the tokens (input, output, cache read, cache write), the USD when the model has a price, the model, the work folder, and after `|` the question or the reason, cut at the end of a word.

## Examples

```console
$ jcode start --dir hello --model fake:run.json --brief brief.md --run all
a1
$ jcode wait a1 --timeout 20 > /dev/null
$ jcode list
a1 asks none turns 4/40 tokens 480 (in400 out80 cr0 cw0) fake:… …/hello | asks: Both cases work. Shall I also add a --help option?
```

## Errors

| Message | Cause |
|---|---|
| `no daemon: start it with `jcode serve`` | The state folder has no daemon. |
