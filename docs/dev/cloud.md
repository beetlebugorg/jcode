# The level cloud

An agent at the level `cloud` runs on its own EC2 instance. The daemon of this machine sends the job, the instance runs the whole agent loop, and the daemon mirrors the transcript and fetches the result. One instance runs one task and then terminates. Issue #7 has the first stub; this page is the design of the build.

## The flow

1. `jcode start --isolation cloud ...` (or `isolation cloud` in the config of the chat). `--instance-type` changes the type for one job.
2. The daemon checks the limits: the count of running instances, and the USD of instances today.
3. The daemon makes the job: `job.json` (the model, the brief, the run mode, the caps, the timeouts, the time limit, and the base commit), `repo.bundle` (a git bundle of the branch of the work folder), and `src.tgz` (`main.tcl` and `lib/`). A work folder with changes that are not committed is refused: commit or stash them first.
4. The daemon starts one Spot instance: Amazon Linux 2023 on arm64, in the subnet and the security group of the config, with no key pair, no SSH, no SSM, the instance profile `jcode-worker`, IMDSv2 only (hop limit 1), `InstanceInitiatedShutdownBehavior=terminate`, and the tags `jcode=1` and `jcode:deadline=UNIXTIME`.
5. The daemon puts the job below the prefix of the instance, `jobs/P/in/`. P is `ROLEID:INSTANCEID`, the user id (`aws:userid`) of the session of the instance profile. So the policy of the worker role gives each instance only its own keys.
6. The user data has no secret and names no job. It runs `shutdown -h +MINUTES` first (the hard time limit), finds P with `aws sts get-caller-identity`, installs git, downloads ztcl and checks its SHA-256, waits for `src.tgz`, and runs `jcode worker`. At the end it puts `worker.log` and runs `shutdown -h now`.
7. The worker clones the bundle and runs the agent at the level `none`: the instance is the sandbox. Each 2 s it reads `in/inbox.jsonl` (the messages of `send`) and `in/control.json` (stop, and a count of interrupts), which the daemon rewrites; the worker cannot list the bucket. It puts `out/transcript.jsonl` and `out/meta.json` when they change.
8. At the end of the task (done, capped, stopped, failed, or a question with no answer for 30 min), the worker commits the changes, and puts `out/result.bundle` (the commits after the base), the last transcript and meta, and `out/end`.
9. The daemon fetches the bundle into the work folder as the branch `jcode/ID`, adds the cost of the instance, and terminates the instance. The bucket deletes each job after 1 day; the daemon fetches the result at the end of the job, and the time limit is at most 11 h.

## Decisions

- **The model calls run on the instance.** The instance profile allows the calls of Bedrock, so no credential of this machine leaves it, and the instance needs no path back to this machine. The bucket is the only channel: no inbound port, no SSH, no SSM.
- **jcode never uses the rights of the user.** Each call of the driver runs `aws --profile jcode-caller`. That profile of `~/.aws/config` assumes the role `jcode-caller` (`role_arn`, `source_profile` or `credential_source`, `duration_seconds = 43200`). jcode refuses a profile with no `role_arn`. The aws program assumes the role and caches its session; jcode sees no credential.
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
| `subnet`, `security_group` | none | A public subnet of the VPC of jcode, and the group `jcode-worker`. |
| `worker_role_id` | none | The role id (`AROA...`) of `jcode-worker`: the first part of the prefix of a job. |
| `profile` | `jcode-caller` | The profile of `~/.aws/config` that assumes the role `jcode-caller`. |
| `region` | `us-east-1` | |
| `instance_type` | `c7g.2xlarge` | The type of a job. The smoke test uses `t4g.micro`. |
| `max_instances` | 8 | A start past it is refused. |
| `day_usd` | 20 | The USD of instances today (UTC), with a running instance counted to its time limit. A start past it is refused. |
| `limit_s` | 7200 | The hard time limit of an instance, at most 39600. |
| `prices` | `c7g.2xlarge 0.12`, `t4g.micro 0.004` | USD for each hour, for the cost of an instance. |
| `ztcl_version`, `ztcl_sha256` | `1.0.0-beta.8`, none | The ztcl release of the worker, and the SHA-256 of its arm64 Linux file. |
| `store` | none | The folder of the fake driver. |

## The AWS resources

The owner creates them; jcode creates no IAM resource and no bucket. ACCOUNT is the account id.

- The bucket `jcode-jobs-ACCOUNT-us-east-1`: block all public access, SSE-S3, a lifecycle rule that deletes `jobs/` after 1 day.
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

The role `jcode-caller` (trust: the IAM user of this machine; maximum session 12 h) has this policy. jcode assumes it for each call:

```json
{"Version": "2012-10-17", "Statement": [
  {"Effect": "Allow", "Action": ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"], "Resource": "arn:aws:s3:::jcode-jobs-ACCOUNT-us-east-1/jobs/*"},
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
  {"Effect": "Allow", "Action": ["ssm:GetParameter", "ssm:GetParameters"], "Resource": "arn:aws:ssm:us-east-1::parameter/aws/service/ami-amazon-linux-latest/*"},
  {"Effect": "Allow", "Action": "iam:PassRole", "Resource": "arn:aws:iam::ACCOUNT:role/jcode-worker",
   "Condition": {"StringEquals": {"iam:PassedToService": "ec2.amazonaws.com"}}}
]}
```

`ssm:GetParameter` reads only the public parameter of the AMI id of Amazon Linux 2023; the instances have no SSM agent access.
