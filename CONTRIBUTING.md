# Contributing

A contribution to jcode starts in GitHub Discussions.

1. Start a [Discussion](https://github.com/beetlebugorg/jcode/discussions). For a bug, give the steps, what jcode does, and what you expect. For an idea, give the use that you have for it.
2. A maintainer reads the Discussion and asks questions there. When the work is clear, the maintainer makes an issue from it.
3. An AI agent of the project does the work of the issue: the code, the tests, and the docs, on a branch. A maintainer reviews the branch, and the lander puts it on main.

Do not open an issue or a pull request yourself: the project takes no pull requests. A Discussion is the start of each change, so that the maintainer and you agree on the work before the agent starts it.

Report a security problem in private, as [SECURITY.md](SECURITY.md) says. Do not use a Discussion for it.

## Rules for the work

These rules are for the agents and the maintainers.

1. Read [WRITING.md](WRITING.md) and [AGENTS.md](AGENTS.md).
2. Run `tools/test.sh`. Each test must pass.
3. Name the issue in each commit: `#N` for a part, `Closes #N` for the last part. Push the branch as `land/NAME`: the lander rebases it on main.

Text and files that you post in a Discussion can go into the project under the MIT license. Do not post code copied from another project.
