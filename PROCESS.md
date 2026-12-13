# Development process

jcode has the work model of ztcl: one owner, one coordinator, and workers. Each of them but the owner is an AI session. There are no pull requests: a change lands as a branch `land/NAME`. [PROCESS.md of ztcl](https://github.com/beetlebugorg/ztcl/blob/main/PROCESS.md) has the roles, the queue, and the rules of the work. This page has only what is different for jcode.

## The owner

The owner gives the goals and the order of the work, and makes each decision that changes the design, the security rules, or the public text of the project.

## The workers

Agents of jcode itself do much of the work, one issue each. The coordinator writes the brief, starts the agent with the isolation level `process` or `vm`, reviews the change, runs the tests outside the sandbox, and pushes the branch as `land/NAME`. The last commit of such a change states the cost of the agent (`jcode cost ID`).

## The land and the gate

A change lands with a push of its branch as `land/NAME`. The lander of the host (`./dev lander` of ztcl) rebases the branch on main, runs the basic checks, and pushes it to main. It comments on each issue that a commit names, and closes each issue of `Closes #N`. A branch that changes the Docs build lands only after a green Docs run of the branch.

Before a push, the worker runs:

1. `tools/test.sh` with the oldest supported ztcl (1.0.0-beta.7) and with the newest build.
2. `node tests/browser.mjs` with Chromium, when the change touches the web page.
3. A live call (`LIVE=1 tools/test.sh tests/live.test`) when the change touches a provider.

The gate of the host (`./dev gate` of ztcl) runs `tools/test.sh` on main each hour. While main is red, only branches `land/fix-*` land.

## Releases

A release has a tag `vX.Y.Z` and the notes from CHANGELOG.md. The coordinator makes the release when the owner asks.
