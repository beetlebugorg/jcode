# roost

roost runs coding agents in the background, each in a sandbox, for a coordinator: a person, or an AI session such as Claude Code. You give an agent a brief and a work folder; roost runs the loop of model calls and tool calls, and you read the transcript, answer its questions, and read its report. It is a program in Tcl on [ztcl](https://github.com/beetlebugorg/ztcl), with models from AWS Bedrock.

**Docs: <https://beetlebug.org/roost/>**

![The web page of roost: the list of agents, and the transcript of one agent that changed a shell script and ran it.](docs/images/web.png)

## Start in 60 seconds

You need Linux, git, and AWS credentials for Bedrock. [Install](https://beetlebug.org/roost/install/) has the steps for ztcl.

```sh
git clone https://github.com/beetlebugorg/roost && cd roost
bin/run serve > roost.log 2>&1 &
bin/run start --dir ~/src/hello --model us.amazon.ergo-1.0 --brief brief.md --isolation process --run all
bin/run wait a1
bin/run read a1
```

```
a1
a1 done process turns 5/40 tokens 4730 (in3429 out266 cr0 cw1035) us.amazon.ergo-1.0 … | the agent gave its report
1 brief: Change hello.sh so that it takes a name as its first argument and prints "hello, NAME". …
2 tool: list_files {"path":"."}
…
8 tool: run {"command":"sh hello.sh Alice; sh hello.sh"}
9 result: ok: exit 0 hello, Alice hello, world
10 report: Updated hello.sh to greet the first argument: …
```

Then open <http://localhost:7717/> and add a passkey with the one-time code in `roost.log`.

## Isolation levels

| Level | What a command of the agent can do |
|---|---|
| `none` | Everything that you can do. |
| `process` | Change only the work folder; no network unless `--net`. Linux: Landlock, namespaces, cgroups. |
| `vm` | Run in a new Linux guest that sees only the work folder. Needs KVM. |

[Isolation](https://beetlebug.org/roost/reference/isolation/) says what each level does not protect.

## State

roost is experimental, version 0.1.0, with no release yet.

- Works: the agent loop, the levels `none` and `process`, the command line, the terminal client, the web page, and the cost of each agent.
- Works with limits: the level `vm` (a new guest for each command), and the passkey sign-in (it needs a ztcl with `ztcl::crypto`, in no release yet).
- Not done: providers other than Bedrock, and a level for a cloud host.

## Links

- [Docs](https://beetlebug.org/roost/): [guides](https://beetlebug.org/roost/guides/first-agent/), [commands](https://beetlebug.org/roost/reference/commands/), [security](https://beetlebug.org/roost/security/).
- [CONTRIBUTING.md](CONTRIBUTING.md), [SECURITY.md](SECURITY.md), [CHANGELOG.md](CHANGELOG.md).
- [docs/dev/design.md](docs/dev/design.md): the design, and [docs/dev/faults.md](docs/dev/faults.md): the faults of live runs.

MIT license ([LICENSE](LICENSE)).
