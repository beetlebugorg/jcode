# roost

roost runs coding agents in the background, each in a sandbox, for a coordinator. The coordinator is a person or an AI session, such as Claude Code. It starts an agent with a brief and a work folder, reads what the agent does, answers its questions, and reads its report at the end.

![The web page of roost: the list of agents, and the transcript of one agent that changed a shell script and ran it.](images/web.png)

roost is a program in Tcl. It runs on [ztcl](https://github.com/beetlebugorg/ztcl), a sandboxed Tcl interpreter. The models come from AWS Bedrock.

## What it has

- A daemon with one event loop. Each agent is a loop of model calls and tool calls in one work folder. Many agents run at one time.
- Three isolation levels for the commands of an agent: `none`, `process` (Landlock, namespaces, and cgroups of Linux), and `vm` (a Linux guest for each command).
- A command line, a terminal client, a window client, and a web page with a passkey sign-in.
- The transcript of each agent, its cost in tokens and USD, and the diff of its changes.

## The state of the project

roost is experimental. Version 0.1.0 has no release yet.

- Works: the agent loop, the levels `none` and `process` on Linux, the command line, the terminal client, the web page, and SigV4 in Tcl.
- Works with limits: the level `vm` runs one command in a new guest. The passkey sign-in needs a ztcl with `ztcl::crypto`, which is in no release yet.
- Not done: other providers than Bedrock, and a level for a cloud host.

## Next

- [Install](install.md) ztcl and roost.
- [How it works](how-it-works.md): the daemon, an agent, and the coordinator.
- [Run your first agent](guides/first-agent.md).
