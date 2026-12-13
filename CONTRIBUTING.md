# Contributing

A contribution to jcode starts with an issue of a form.

1. Open an [issue](https://github.com/beetlebugorg/jcode/issues/new/choose) with the form **Bug**, **Idea**, or **Question**. For a bug, give the steps, what jcode does, and what you expect. For an idea, give the use that you have for it. [ISSUES.md](https://github.com/beetlebugorg/jcode/blob/main/ISSUES.md) has the facts that each form must give.
2. A maintainer reads the issue and asks questions there. When the work is clear, the owner approves it and the issue goes into a milestone.
3. An AI agent of the project does the work of the issue: the code, the tests, and the docs, on a branch. A maintainer reviews the branch, and the lander puts it on main.

Do not open a pull request yourself: the project takes no pull requests. An issue is the start of each change, so that the maintainer and you agree on the work before the agent starts it.

Report a security problem in private, as [SECURITY.md](SECURITY.md) says. Do not file a public issue for it.

## Rules for the work

These rules are for the agents and the maintainers.

1. Read [WRITING.md](WRITING.md) and [AGENTS.md](AGENTS.md).
2. Run `tools/test.sh`. Each test must pass.
3. Name the issue in each commit: `#N` for a part, `Closes #N` for the last part. Push the branch as `land/NAME`: the lander rebases it on main.

Text and files that you post in an issue can go into the project under the MIT license. Do not post code copied from another project.
