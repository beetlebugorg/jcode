# Development process

jcode has the work model of ztcl: one owner, one coordinator, and workers. Each of them but the owner is an AI session. [PROCESS.md of ztcl](https://github.com/beetlebugorg/ztcl/blob/main/PROCESS.md) has the roles, the queue, and the rules of the work. This page has only what is different for jcode.

## The owner

The owner gives the goals and the order of the work, and makes each decision that changes the design, the security rules, or the public text of the project.

## The workers

Agents of jcode itself do much of the work, one issue each. The coordinator writes the brief, starts the agent with the isolation level `process` or `vm`, reviews the change, runs the tests outside the sandbox, and opens the pull request. A pull request of such an agent states its cost (`jcode cost ID`).

## The gate

Before each merge, the coordinator runs the gate on a tree with the open PRs that are ready:

1. `tools/test.sh` with the oldest supported ztcl (1.0.0-beta.7) and with the newest build.
2. `node tests/browser.mjs` with Chromium.
3. A live call (`LIVE=1 tools/test.sh tests/live.test`) when the change touches a provider.

A check that CI runs is also in the gate.

## Releases

A release has a tag `vX.Y.Z` and the notes from CHANGELOG.md. The coordinator makes the release when the owner asks.
