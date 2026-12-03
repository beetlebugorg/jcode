# Changelog

## Unreleased

- The first version: the daemon, the agent loop with the tools, the isolation levels `none`, `process`, and `vm`, the providers (AWS Bedrock with SigV4 in Tcl or the `aws` program, and a fake provider for the tests), the command line, the terminal client, the window client, and the web page with a passkey sign-in.
- The security checks of the daemon: the Host header, the token, the passkey session with the Origin and the CSRF token (also on the sign-in routes of a session), a cap on the open connections, bytes that are not UTF-8 in a request, a cap on the file size of `read_file` and `edit_file`, and a stop that never ends the process group of the daemon.
- The end states `done`, `asks`, `stalled`, `failed`, `capped`, and `stopped`; `interrupt`, the idle and time limits of a command, trusted checks, `cost`, `diff`, `--clone`, and the resume of running agents after a restart.
