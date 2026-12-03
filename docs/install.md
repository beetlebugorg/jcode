# Install

roost needs ztcl 1.0.0-beta.7 or later, git, and an AWS account with access to a model of Bedrock. The level `process` needs Linux. The tests need no AWS account.

## Install ztcl

Each [release of ztcl](https://github.com/beetlebugorg/ztcl/releases) has the runner for Linux, macOS, and Windows, and the file `SHA256SUMS`. These commands install 1.0.0-beta.8 for Linux on x86_64:

```sh
version=1.0.0-beta.8
target=x86_64-linux-musl
curl -fsSLO https://github.com/beetlebugorg/ztcl/releases/download/v$version/ztcl-$version-$target.tar.gz
curl -fsSLO https://github.com/beetlebugorg/ztcl/releases/download/v$version/SHA256SUMS
sha256sum -c --ignore-missing SHA256SUMS
tar xzf ztcl-$version-$target.tar.gz
./ztcl-$version-$target/ztcl --version
```

```
ztcl-1.0.0-beta.8-x86_64-linux-musl.tar.gz: OK
ztcl 1.0.0-beta.8 (9.1.0) x86_64-linux-musl fast 5945090
```

Put the file `ztcl` in a folder of the `PATH`, or give its path in the variable `ZTCL`.

## Install roost

```sh
git clone https://github.com/beetlebugorg/roost
cd roost
bin/run --help
```

`bin/run` starts `main.tcl` in the ztcl runner with the capabilities that roost needs. A ztcl script reads no environment, so `bin/run` gives the commands of an agent the variables `HOME` and `PATH`, and the AWS variables that are set.

## Check the install

```sh
tools/test.sh
```

```
tests: 82 passed, 0 failed, 17 skipped
```

The tests use a fake model and no network. A test skips when the host does not have what it needs: KVM for the level `vm`, `ztcl::crypto` for the sign-in, or ztk for the window client.

## AWS

roost reads the credentials from `~/.aws/credentials`, or from `aws configure export-credentials` (an SSO profile). `AWS_PROFILE` selects the profile. The default region is `us-east-1`; `region` in [config.json](reference/configuration.md) changes it.

Next: [How it works](how-it-works.md).
