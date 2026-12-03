# Platforms

This page has the state of each part of jcode on each platform. "Tested" means that a test of this repository runs there in CI or on a machine of the project. jcode uses only ztcl and ztk, so a part works where ztcl gives what it needs.

| Part | Linux x86_64 | Linux arm64 | macOS | Windows |
|---|---|---|---|---|
| The daemon, the command line, the API | Tested | Not tested | Tested in CI (the offline tests) | Not tested |
| The web page and the passkey sign-in | Tested (Chromium) | Not tested | Not tested | Not tested |
| The terminal client | Tested | Not tested | Tested in CI | Not tested |
| The window client (ztk) | Tested (headless) | Not tested | Not tested | Not tested |
| Level `none` | Tested | Not tested | Tested in CI | Not tested |
| Level `process` | Tested: Landlock, namespaces, cgroup v2 | Not tested | Absent: ztcl has no isolated thread there | Absent: ztcl has no isolated thread there |
| Level `vm` | Tested: KVM | Not tested | Not tested | Absent |
| Model calls: SigV4 in Tcl | Tested (needs `ztcl::crypto`, `ztcl::tls`, and `getent`) | Not tested | Absent: no `getent`; the `aws` program is the transport | Absent |
| Model calls: the `aws` program | Tested | Not tested | Not tested | Not tested |

## Linux-only parts of the code

- A stop kills the process group of a command. The group comes from `setsid` and the files of `/proc`. With no `setsid`, a stop kills only the processes of the pipeline.
- SigV4 in Tcl looks up the address of Bedrock with `getent`.
- The level `process` is the process thread of ztcl: Landlock, namespaces, and cgroup v2 of Linux.
- The level `vm` needs KVM, or the Hypervisor framework of macOS where ztcl has it.
