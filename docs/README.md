# jcode

**Run coding agents in the background, each in a sandbox, and stay in charge of them.**

You give an agent a brief and a work folder. jcode runs the loop of model calls and tool calls; you read the run as it happens, answer its questions, and read its report and its diff. The coordinator can be you, on the web page from a phone, or an AI session such as Claude Code, on the command line.

[Install](install.md) · [Run your first agent](guides/first-agent.md) · [Commands](reference/commands.md)

![The web page of jcode: the list of agents, and the transcript of one agent that changed a shell script and ran it.](images/web.png)

## In one minute

In a folder of your code, chat with an agent ([Chat in a terminal](guides/chat.md)):

```sh
cd ~/src/hello
jcode "hello.sh should take a name; with none it says hello, world"
```

A coordinator uses the commands ([Run your first agent](guides/first-agent.md)):

```sh
jcode start --dir hello --model us.amazon.ergo-1.0 --brief brief.md --run all
jcode wait a1
jcode read a1
```

## What it has

- **A daemon** with one event loop. Many agents run at one time, each in its own work folder.
- **Three isolation levels** for the commands of an agent: `none`, `process` (Landlock, namespaces, and cgroups of Linux), and `vm` (a new Linux guest for each command) ([Isolation](reference/isolation.md)).
- **Four clients**: the [command line](reference/commands.md), the [terminal client](reference/clients.md#the-terminal-client), the [window client](reference/clients.md#the-window-client), and the [web page](reference/clients.md#the-web-page) with a passkey sign-in.
- **The cost** of each agent in tokens and USD, and caps of turns and tokens ([Cap the cost](guides/cost.md)).

![The terminal client of jcode: the list of agents and the transcript of one agent.](images/tui.svg)

## The state of the project

jcode is experimental: version 0.1.0, with no release yet. It is a program in Tcl on [ztcl](https://github.com/beetlebugorg/ztcl), with models from AWS Bedrock.

- Works: the agent loop, the levels `none` and `process` on Linux, the level `vm` with KVM, the command line, the terminal client, the web page, and the cost of each agent.
- Works with limits: the passkey sign-in needs a ztcl with `ztcl::crypto`, in no release yet. The program of `ztcl build` runs the level `none` only ([Install](install.md#build-jcode)).
- Not done: other providers than Bedrock, and a level for a cloud host. [Platforms](platforms.md) has the state of each platform.
