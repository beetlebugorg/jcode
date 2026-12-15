# Changelog

## Unreleased

- Warm boxes for `jcode cloud run`: with `warm_s` in the config, the box of a job with `--name NAME` stays up for `warm_s` after the job. The next job of the same name and a type of the job runs on it, with no new launch. The worker deletes the tree of the last job before the next one. A warm box counts in the Spot quota and in `max_instances`.
- `jcode coordinate --dir D [--every S] [--send CMD] [--once]`: runs `./dev coord tick` in D each S seconds, with no model and no daemon. A `send` line goes to CMD with the worker and the text; a `wake` line is printed.
- Fixed: `write_file` and `edit_file` keep the mode of a file in Tcl 9. The mode went through `expr`, which reads 00644 as the decimal 644 in Tcl 9, so the file got the mode 01204 and an agent could not read it.
- The provider `openai:HOST:PORT`: a server with the chat completions API of OpenAI on plain HTTP, such as llama.cpp's `llama-server` on the local machine. The request and the reply are converted from and to the Converse form.
- The menu of the beetlebug projects on the docs site comes from the site kit at run time, from Flight Manual at a new commit. The header keeps a short menu, the home link, for a page with no script.
- The docs site uses the shared sizes of the beetlebug sites, from Flight Manual at a new commit: the side margin, the width of the text, the body text, and the headings are those of beetlebug.org. A click from another beetlebug site moves nothing.
- The isolation level `cloud`: one agent on its own EC2 Spot instance, which ends after the one task. The commits come back as the branch `jcode/ID`. Each AWS call assumes the role `jcode-caller`. `jcode cloud ls` and `jcode cloud reap`, and the limits `max_instances`, `day_usd`, and `limit_s`. A fake driver runs the same protocol on this machine for the tests.
- `jcode` with no command: a chat with a new agent in the current folder (`jcode TEXT`, `jcode -c`, `jcode ls`, `jcode config`).
- The project is now jcode: the program, the command, the Tcl namespace `jcode`, the repository, and the site. With no state folder `~/.local/state/jcode`, jcode uses the folder `~/.local/state/roost` of an earlier install. jcode reads no environment variable of the old name, so no variable changes.
- jcode is a ztcl project (`ztcl.project`): `ztcl build` makes the program `build/jcode`, and `ztcl test` runs the tests that need no capability. The launcher of the source tree is `bin/jcode`.
- The repository has no binary file. The pictures of the docs come from a scripted run with the fake provider at the docs build (`tools/shots.mjs`), and CI runs the examples of the command reference (`tools/doc-examples.tcl`).
- The first version: the daemon, the agent loop with the tools, the isolation levels `none`, `process`, and `vm`, the providers (AWS Bedrock with SigV4 in Tcl or the `aws` program, and a fake provider for the tests), the command line, the terminal client, the window client, and the web page with a passkey sign-in.
- The security checks of the daemon: the Host header, the token, the passkey session with the Origin and the CSRF token (also on the sign-in routes of a session), a cap on the open connections, bytes that are not UTF-8 in a request, a cap on the file size of `read_file` and `edit_file`, and a stop that never ends the process group of the daemon.
- The end states `done`, `asks`, `stalled`, `failed`, `capped`, and `stopped`; `interrupt`, the idle and time limits of a command, trusted checks, `cost`, `diff`, `--clone`, and the resume of running agents after a restart.
