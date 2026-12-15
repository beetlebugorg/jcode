# The level cloud

An agent at the level `cloud` runs on its own EC2 instance. The daemon of this machine sends the job, the instance runs the whole agent loop, and the daemon mirrors the transcript and fetches the result. One instance runs one task and then terminates. Issue #7 has the first stub; this page is the design of the build.

## The flow

1. `jcode start --isolation cloud ...` (or `isolation cloud` in the config of the chat). `--instance-type` changes the type for one job.
2. The daemon checks the limits: the count of running instances, and the USD of instances today.
3. The daemon makes the job: `job.json` (the model, the brief, the run mode, the caps, the timeouts, the time limit, and the base commit), `repo.bundle` (a git bundle of the branch of the work folder), and `src.tgz` (`main.tcl` and `lib/`). A work folder with changes that are not committed is refused: commit or stash them first. A work folder with no git `user.name` and `user.email` is refused too: the worker sets them in its clone, so the commits of the agent carry the identity of the caller. The brief of each job ends with fixed rules: no `git config` and no `--author`, only the tests of the changed files while the agent works and the full suite once at the end, and no push.
4. The daemon starts one Spot instance: Amazon Linux 2023 on arm64, in the subnet and the security group of the config, with no key pair, no SSH, no SSM, the instance profile `jcode-worker`, IMDSv2 only (hop limit 1), `InstanceInitiatedShutdownBehavior=terminate`, and the tags `jcode=1` and `jcode:deadline=UNIXTIME`.
5. The daemon puts the job below the prefix of the instance, `jobs/P/in/`. P is `ROLEID:INSTANCEID`, the user id (`aws:userid`) of the session of the instance profile. So the policy of the worker role gives each instance only its own keys.
6. The user data has no secret and names no job. It runs `shutdown -h +MINUTES` first (the hard time limit), finds P with `aws sts get-caller-identity`, installs git, downloads ztcl and checks its SHA-256, waits for `src.tgz`, and runs `jcode worker`. At the end it puts `worker.log` and runs `shutdown -h now`.
7. The worker clones the bundle and runs the agent at the level `none`: the instance is the sandbox. Each 2 s it reads `in/inbox.jsonl` (the messages of `send`) and `in/control.json` (stop, and a count of interrupts), which the daemon rewrites; the worker cannot list the bucket. It puts `out/transcript.jsonl` and `out/meta.json` when they change, and `out/beat` (the time) each 30 s. On the instance a command with no output is not stopped, because a build or a check is often silent; the hard limits of a command (`--exec-timeout`) and of the instance stay. The daemon writes a note when the heartbeat is older than 300 s.
8. At the end of the task (done, capped, stopped, failed, or a question with no answer for 30 min), the worker commits the changes, and puts `out/result.bundle` (the commits after the base), the last transcript and meta, and `out/end`.
9. The daemon fetches the bundle into the work folder as the branch `jcode/ID`, adds the cost of the instance, and terminates the instance. The bucket deletes each job after 1 day; the daemon fetches the result at the end of the job, and the time limit is at most 11 h.

## Decisions

- **The model calls run on the instance.** The instance profile allows the calls of Bedrock, so no credential of this machine leaves it, and the instance needs no path back to this machine. The bucket is the only channel: no inbound port, no SSH, no SSM.
- **jcode never uses the rights of the user.** Each call of the driver runs `aws --profile jcode-caller`. That profile of `~/.aws/config` assumes the role `jcode-caller` (`role_arn`, `source_profile` or `credential_source`, and `duration_seconds = 3600`). jcode refuses a profile with no `role_arn`. The aws program assumes the role, caches the session, and assumes the role again when the session expires; jcode sees no credential. A source profile from a login session makes a role chain, and AWS limits a role chain to 1 h. So a session lasts 1 h, and a job of more hours works through the next assumption. The worker uses the credentials of its instance profile, which EC2 renews.
- **No credential in the user data.** The instance gets short-lived credentials from its profile through IMDSv2.
- **A job reaches only its own keys.** The worker policy uses `${aws:userid}` in the resource, so an instance reads `jobs/ITS-PREFIX/in/*` and writes `jobs/ITS-PREFIX/out/*`, and nothing else of the bucket.
- **A model allow list.** The worker policy names the model and inference profile ARNs that jobs may call, not `*`.
- **The worker runs from the source files, on the ztcl release.** No cross build is needed, and the job carries the exact code of the daemon.
- **The reaper.** `jcode cloud reap` and the daemon (each 5 min) terminate each instance with the tag `jcode=1` after its tag `jcode:deadline`. `jcode cloud ls` lists them.
- **The fake driver.** `driver fake` in the config: the bucket is a folder, and an "instance" is a local process of `jcode worker`, with the prefix `FAKEROLE:fake-PID`. The tests use it. It has the same keys and the same protocol as the driver `aws`.

## The config (config.json, `cloud`)

The ids of the account, the bucket, the subnet, and the group go only in the config of the state folder, never in the repository.

| Key | Default | Rule |
|---|---|---|
| `driver` | `aws` | `aws` or `fake`. |
| `bucket` | none | The bucket of the jobs. |
| `subnet`, `security_group` | none | The public subnets of the VPC of jcode (a list: after a capacity error of a zone, the launch tries the next one), and the group `jcode-worker`. |
| `worker_role_id` | none | The role id (`AROA...`) of `jcode-worker`: the first part of the prefix of a job. |
| `profile` | `jcode-caller` | The profile of `~/.aws/config` that assumes the role `jcode-caller`. |
| `region` | `us-east-1` | |
| `instance_type` | `c7g.2xlarge` | The type of a job, or a list of types. The launch takes the first type, and the first zone, with Spot capacity. The smoke test uses `t4g.micro t4g.small t4g.medium`. |
| `cache` | none | A dict NAME DIR: a cache below `cache/NAME` of the bucket (a `.tgz`) that the worker unpacks into DIR before the agent starts, such as the Zig cache. A cache that is not in the bucket yet is skipped. |
| `path` | none | Folders to put first in the PATH of the agent on the instance, such as the folder of a Zig of the cache. |
| `max_instances` | 8 | A start past it is refused. |
| `day_usd` | 20 | The USD of instances today (UTC), with a running instance counted to its time limit. A start past it is refused. |
| `limit_s` | 7200 | The hard time limit of an instance, at most 39600. |
| `prices` | `c7g.2xlarge 0.12`, `t4g.micro 0.004` | USD for each hour, for the cost of an instance. |
| `ztcl_version`, `ztcl_sha256` | `1.0.0-beta.8`, none | The ztcl release of the worker, and the SHA-256 of its arm64 Linux file. |
| `store` | none | The folder of the fake driver. |
| `disk_gb` | 30 | The size of the disk of an instance. |
| `market` | `spot` | `spot`, `on-demand`, or `spot-then-on-demand`. A job can set its own (`--market`). The last one tries each type and zone on Spot first, then each one on demand. A market other than `spot` also needs `--yes-on-demand` on each job, also when the config names it. |
| `queue_ms` | 60000 | While a job waits in the queue, the daemon tries it again after this many ms, and after the end of each instance. |
| `prices_on_demand` | `c7a.8xlarge 1.642` and the defaults of `prices` | USD for each hour of an on-demand instance. The daily limit uses this price for a job that can run on demand. |
| `spot_vcpu` | the Service Quota | The Spot vCPU quota. With no value, jcode reads the quota L-34B43A08 once. Before a Spot launch, jcode adds the vCPU of its running Spot instances: a launch past the quota is not tried. Other Spot instances of the account also count against the quota: then set `spot_vcpu` below it. |
| `spot_reserve` | 4 | The vCPU of the Spot quota that the jobs of this state folder leave free, for example for the gate. The state folder of the gate sets 0. |
| `warm_s` | 0 | The seconds that the box of `jcode cloud run --name NAME` stays up after its job. The next job of the same NAME and a type of the job takes the warm box: no new instance, no new start. The worker deletes the tree of the last job first. With no next job in `warm_s`, the box shuts down. A warm box counts in the Spot quota and in `max_instances`. The daemon keeps the warm boxes in `warm.json` of the state folder. |

An instance type with a `g` after its generation (`c7g`, `t4g`) is arm64; another is x86_64, and gets the x86_64 image and the x86_64 file of ztcl. Then `ztcl_sha256` is a dict: `aarch64 SHA x86_64 SHA`.

## The queue and Spot interruptions

A start that finds no Spot room (the vCPU quota, or `max_instances`) does not fail: the agent gets the state `queued`, and the daemon starts it when an instance of jcode ends, oldest first. `jcode stop` removes a job from the queue.

The worker reads the Spot notice of IMDSv2 (`spot/instance-action`) each 5 s. At the notice, it stops the agent, commits the work tree as a WIP commit with a note of its state, and puts the result and `out/interrupted`. The daemon fetches the branch `jcode/ID` and queues the job again, from that commit, with a line in the brief that says so. The new instance starts a new conversation; the counts of the model start again from 0, and the cost of the instances adds up.

## The warm cache

A job with `--save-cache NAME=DIR` packs DIR at its end into `out/save/NAME` of its prefix, and the daemon copies it to `cache/NAME`. The next job unpacks each cache of `cache` in the config. The daemon copies a cache into the prefix of the job (`in/cache/NAME`), so the worker reads only its own keys. The last note of a job gives the seconds from the launch to the start of the agent, and the seconds of the caches: compare a job with no cache and a job with one.

## The AWS resources

The owner creates them; jcode creates no IAM resource and no bucket. ACCOUNT is the account id.

- The bucket `jcode-jobs-ACCOUNT-us-east-1`: block all public access, SSE-S3, a lifecycle rule that deletes `jobs/` after 1 day, and `cache/` after 7 days.
- A VPC of jcode with public subnets, and the security group `jcode-worker`: no inbound rule; outbound TCP 443 only. Package mirrors must be HTTPS.
- The tags of each instance and volume: `jcode=1` and `jcode:deadline=UNIXTIME`.

The role `jcode-worker` (trust: `ec2.amazonaws.com`), with the instance profile of the same name:

```json
{"Version": "2012-10-17", "Statement": [
  {"Effect": "Allow", "Action": "s3:GetObject", "Resource": "arn:aws:s3:::jcode-jobs-ACCOUNT-us-east-1/jobs/${aws:userid}/in/*"},
  {"Effect": "Allow", "Action": "s3:PutObject", "Resource": "arn:aws:s3:::jcode-jobs-ACCOUNT-us-east-1/jobs/${aws:userid}/out/*"},
  {"Effect": "Allow", "Action": ["bedrock:InvokeModel", "bedrock:InvokeModelWithResponseStream"],
   "Resource": ["arn:aws:bedrock:us-east-1::foundation-model/MODEL", "arn:aws:bedrock:us-east-1:ACCOUNT:inference-profile/PROFILE"]}
]}
```

MODEL and PROFILE are the allow list: one line for each model that jobs may call. The worker has no `s3:ListBucket`, so a key that does not exist gives 403, not 404: the worker reads only keys that the daemon put first.

The role `jcode-caller` (trust: the IAM user of this machine) has this policy. jcode assumes it for each call:

```json
{"Version": "2012-10-17", "Statement": [
  {"Effect": "Allow", "Action": ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"], "Resource": ["arn:aws:s3:::jcode-jobs-ACCOUNT-us-east-1/jobs/*", "arn:aws:s3:::jcode-jobs-ACCOUNT-us-east-1/cache/*"]},
  {"Effect": "Allow", "Action": "s3:ListBucket", "Resource": "arn:aws:s3:::jcode-jobs-ACCOUNT-us-east-1"},
  {"Effect": "Allow", "Action": "ec2:RunInstances",
   "Resource": ["arn:aws:ec2:us-east-1::image/*", "arn:aws:ec2:us-east-1:ACCOUNT:subnet/*", "arn:aws:ec2:us-east-1:ACCOUNT:security-group/*",
                "arn:aws:ec2:us-east-1:ACCOUNT:network-interface/*", "arn:aws:ec2:us-east-1:ACCOUNT:volume/*"]},
  {"Effect": "Allow", "Action": "ec2:RunInstances", "Resource": "arn:aws:ec2:us-east-1:ACCOUNT:instance/*",
   "Condition": {"StringEquals": {"aws:RequestTag/jcode": "1"}}},
  {"Effect": "Allow", "Action": "ec2:RunInstances", "Resource": "arn:aws:ec2:us-east-1:ACCOUNT:spot-instances-request/*"},
  {"Effect": "Allow", "Action": "ec2:CreateTags", "Resource": "*", "Condition": {"StringEquals": {"ec2:CreateAction": "RunInstances"}}},
  {"Effect": "Allow", "Action": "ec2:TerminateInstances", "Resource": "*", "Condition": {"StringEquals": {"ec2:ResourceTag/jcode": "1"}}},
  {"Effect": "Allow", "Action": ["ec2:DescribeInstances", "ec2:DescribeSpotPriceHistory"], "Resource": "*"},
  {"Effect": "Allow", "Action": "servicequotas:GetServiceQuota", "Resource": "*"},
  {"Effect": "Allow", "Action": ["ssm:GetParameter", "ssm:GetParameters"], "Resource": "arn:aws:ssm:us-east-1::parameter/aws/service/ami-amazon-linux-latest/*"},
  {"Effect": "Allow", "Action": "iam:PassRole", "Resource": "arn:aws:iam::ACCOUNT:role/jcode-worker",
   "Condition": {"StringEquals": {"iam:PassedToService": "ec2.amazonaws.com"}}}
]}
```

`ssm:GetParameter` reads only the public parameter of the AMI id of Amazon Linux 2023; the instances have no SSM agent access.

## The load of the daemon on the host

The daemon polls its cloud jobs each `poll_ms` (30 s). One poll makes these calls for all the jobs of the state folder:

- one list of the out keys of each running job, and a get only for a key with a new ETag (the meta, the transcript, the heartbeat, and the end). The keys go to `cloud-tmp/mirror/` of the state folder.
- one DescribeInstances. The list stays for half a poll.

A queued job gets no poll. The large files (bundles, archives, saves, the worker log) do not go to the mirror: the daemon gets them at the end of the job.

The daemon makes the calls of S3, EC2, and Service Quotas as direct HTTPS requests with SigV4 (`lib/awsapi.tcl`), with no start of the aws program. This needs a ztcl with `ztcl::crypto` and `ztcl::tls`. The daemon runs `aws configure export-credentials` once for the profile, and again 5 min before the credentials expire. The credentials stay in memory. With `JCODE_AWS=cli` in the environment, or with a ztcl that has no `ztcl::crypto`, the daemon starts the aws program as before.

## The labels of a box

At the launch, jcode sets these tags on the instance and its volume, so the console shows what each box does:

| Tag | Value |
|---|---|
| `Name` | `jcode CALLSIGN REPO#ISSUE TITLE` for an agent, `jcode tool NAME` for `cloud run --name NAME` |
| `jcode:repo` | the name of the repository of the job |
| `jcode:issue` | `--issue N` of `jcode start`, else the first "issue #N" of the brief, else `none` |
| `jcode:model` | the short model name, such as `ergo-1.0` |
| `jcode:agent` | the state folder and the id of the agent, such as `wz a3` |
| `jcode:task` | `agent` or `tool` |
| `jcode:name` | the callsign of the agent |

Each cloud agent gets a callsign: a bird name from a fixed list, free among the live agents of the state folder. The agent keeps it across a restart. `jcode list`, the line of a question, and the cost section of `jcode pr` show it. The tags hold only ASCII text, and no secret or account data.
