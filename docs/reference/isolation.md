# Isolation

The isolation level applies to the commands of the `run` tool. The file tools (`read_file`, `write_file`, `edit_file`, `list_files`, `search`) run in the daemon at each level, and they stay inside the work folder. The model calls run in the daemon.

`--isolation` of `start` sets the level. The default is `isolation` of `config.json`, else `process`. A level that the host cannot give makes `start` fail with the reason. jcode never falls back to a weaker level.

| Level | Protects | Does not protect |
|---|---|---|
| `none` | Nothing. | A command has the full power of the user: each file of the user, each credential in the home folder, the network, and each process of the user. |
| `process` | A command can change only the work folder, the paths of `--write`, and its scratch folder. It has no network unless `--net`. It has the memory limit of `--mem` and the process limits of a cgroup. | A command can read each file that the user can read, also credentials. Linux only. |
| `vm` | A command runs in a new Linux guest. The guest sees only the work folder, at `/mnt/share`, and has no network unless `--net`. | A fault of the guest kernel or of KVM. The work folder is shared: a command can change each file in it, also `.git`. |

## none

The command runs with `sh -c` as a child of the daemon, in its own process group. Use it only with a brief and a model that you trust, or on a machine with no secret.

## process

The command runs in a process thread of ztcl (`thread::create -isolation process`):

- Landlock: the command can write only the work folder, the paths of `--write`, and the scratch folder of the agent (`agents/ID/run` of the state folder). `TMPDIR` is a folder there.
- A new network namespace with no interface but `lo`, unless `--net`.
- A cgroup with the memory limit of `--mem` and a limit of processes.

The level needs Linux with Landlock, user namespaces, and cgroup v2. With ztcl 1.0.0-beta.7:

- a program can still look up names with the network off ([ztcl#1328](https://github.com/beetlebugorg/ztcl/issues/1328));
- the namespace has no loopback interface ([ztcl#1333](https://github.com/beetlebugorg/ztcl/issues/1333));
- at most 8 agents run a command at one time. A later ztcl has `--threads-process`, and `bin/jcode` asks for 64.

## vm

Each command runs in a new guest of `ztcl::vm`: the signed guest image `ztcl-guest` (Linux with busybox), the memory of `--mem` (512 MB by default), and the work folder at `/mnt/share`. Before the command, jcode mounts a tmpfs on `/bin` with busybox and a link for each applet, so `sh` and `#!/bin/sh` work. The guest ends after the command; a stop, an interrupt, or a timeout deletes it.

The level needs KVM and the guest image in the store of `ztcl::vm` ([Run an agent in a VM](../guides/vm.md)). With ztcl 1.0.0-beta.7:

- only the work folder is shared; `--write` has no effect;
- the guest has no cgroups and no Landlock ([ztcl#1315](https://github.com/beetlebugorg/ztcl/issues/1315));
- the close of the channel of a command does not end its guest, so jcode deletes each guest itself ([ztcl#1330](https://github.com/beetlebugorg/ztcl/issues/1330)).

## --net

`--net` gives a command the network. With the network, a command can send each file that it can read to another host. At the level `process`, that is each file of the user. `none`, and `--net` at the level `process`, give the agent the power of the user.
