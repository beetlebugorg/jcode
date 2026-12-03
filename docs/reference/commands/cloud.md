# jcode cloud

## Synopsis

```sh
jcode cloud ls
jcode cloud reap
```

## Description

The instances of the level `cloud` ([Isolation](../isolation.md#cloud)).

| Subcommand | Description |
|---|---|
| `jcode cloud ls` | One line for each running instance with the tag `jcode=1`: the id, the type, the state, the prefix of its job, and the minutes to its time limit. |
| `jcode cloud reap` | Terminates each instance past its time limit, and prints their ids. The daemon also does this each 5 min. |

## Errors

| Message | Cause |
|---|---|
| `409: the level cloud needs `cloud` in config.json (docs/dev/cloud.md)` | No `cloud` in config.json. |
| `409: the level cloud needs KEYS in `cloud` of config.json (docs/dev/cloud.md)` | A key of the driver `aws` is missing. |
| `the AWS profile "PROFILE" has no role_arn: …` | The profile does not assume the role `jcode-caller`. |
