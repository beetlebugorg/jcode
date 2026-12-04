# Security

Report a security problem in private, with [a new security advisory](https://github.com/beetlebugorg/jcode/security/advisories/new). Do not use a Discussion or an issue for it. A problem of ztcl itself (an isolation level, a capability, a limit) goes to [the advisories of ztcl](https://github.com/beetlebugorg/ztcl/security/advisories/new).

## What jcode can reach

An agent reads and writes the files of its work folder. With `--run`, it runs commands at its [isolation level](reference/isolation.md). The daemon calls AWS Bedrock with the AWS credentials of the user. It listens on 127.0.0.1 only.

## What protects what

| Part | Protection |
|---|---|
| The file tools | Each path is resolved, with each link followed, and refused outside the work folder. A file larger than 16 MiB is refused. |
| The commands | The isolation level ([Isolation](reference/isolation.md)). `none`, and `--net` at the level `process`, give the agent the power of the user. |
| The checks | A check runs at the level `none` with a command that the agent cannot change. The agent can change the files that the command reads. |
| The API | The token of the state folder (mode 0600), or a passkey session. A request with another `Host` gets 421. A request with the token and an `Origin` is refused. |
| The web page | A passkey; the first one needs the one-time code of the terminal (5 tries). A session cookie that is `HttpOnly` and `SameSite=Strict`. Each POST needs the `Origin` and the CSRF token. A Content Security Policy with no inline script. |
| The shared secret | Off by default (`serve --secret-login`). 160 random bits in the file `web-secret` (mode 0600). A compare in constant time. 5 wrong tries lock it for 10 minutes. It gives the same session cookie as a passkey, with the same `Origin` and CSRF checks. |
| Agent text | Data only. The page puts it into the page as text. The command line and the terminal client replace each control character. |
| The server | At most 64 connections, a head of 16 KiB, a body of 1 MiB, and 30 s for each request. |

## What it does not protect

- An agent at the level `none`, or with `--net`, can use the power of the user.
- A local process of the same user can read the token file and the state folder.
- The work of an agent is not reviewed. Read `diff ID` before you merge it or run it.
- A model can write bad code into the work folder.
- The shared secret is weaker than a passkey. A person with a copy of the secret, from the file or from a password manager, can sign in. Turn it on only when a passkey does not work for you.

## Known gaps

- The check of a path and the open of the file are two steps. A program of the agent that changes a folder into a link between the two steps can move the open outside the folder ([#5](https://github.com/beetlebugorg/jcode/issues/5)).
- The `search` tool runs a regular expression of the model in the event loop of the daemon ([#3](https://github.com/beetlebugorg/jcode/issues/3)).
