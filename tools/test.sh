#!/bin/sh
# SPDX-License-Identifier: MIT
#
# Runs the offline tests: first `ztcl test` (the tests of tests/unit,
# which need no capability), then the other tests with the capabilities
# that they need. The thread memory limit of 256 MiB is the limit of the
# test of the isolation level process. LIVE=1 also runs the smoke test
# with AWS Bedrock (tests/live.test), which makes one or two model
# calls. ZTK names the ztk runner of the test of the window client.

here=$(cd "$(dirname "$0")/.." && pwd)
ztcl=$(command -v "${ZTCL:-ztcl}")
ztk=$(command -v "${ZTK:-ztk}" || true)
(cd "$here" && "$ztcl" test) || exit 1

# A word in single quotes, for eval.
quote() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }

# The words of the tests (the files to run), quoted.
tests=""
for a in "$@"; do tests="$tests $(quote "$a")"; done

# The environment of the programs of the tests, one word each, so that
# a value with spaces (a PATH of Windows) stays one word.
set -- --exec-env "HOME=$HOME" --exec-env "PATH=$PATH"
for v in AWS_PROFILE AWS_REGION AWS_CONFIG_FILE AWS_SHARED_CREDENTIALS_FILE; do
    eval "val=\${$v:-}"
    [ -n "$val" ] && set -- "$@" --exec-env "$v=$val"
done
[ -n "${LIVE:-}" ] && tests="--live $tests"

eval "exec \"\$ztcl\" --allow file,channels,exec,socket,clock,event,thread,meter,vm \
    --net any --thread-mem 268435456 --exec-timeout 120000 \"\$@\" \
    --tclsh \"\$here/tests/run.tcl\" --tmp \"\${TMPDIR:-/tmp}\" --home \"\$HOME\" \
    --ztcl \"\$ztcl\" --ztk \"\$ztk\" $tests"
