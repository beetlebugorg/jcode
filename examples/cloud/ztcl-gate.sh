#!/bin/sh
# SPDX-License-Identifier: MIT
#
# The full gate of ztcl on a cloud instance of AL2023 x86_64, for
# `jcode cloud run`. It runs at the top of the ztcl tree, as root:
#
#   jcode cloud run --dir ZTCL-TREE --script examples/cloud/ztcl-gate.sh \
#       --command 'sh "$JOB_SCRIPT"' --result gate-logs --out OUT \
#       --instance-type "c7a.16xlarge c7i.16xlarge c7a.12xlarge m7a.16xlarge" \
#       --limit 5400 --disk 200 --save-cache gx.tgz=/opt/gx
#
# The tools go to /opt/gx (the cache gx.tgz), each one from an https
# address with a fixed version. The packages of AL2023 come from dnf.
# The gate runs as the user `gate`, not as root: some tests of ztcl
# check what a process of a user cannot do. GATE_ARGS adds options of
# tools/gate.tcl, such as --only or --skip.
set -eu
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
GX=/opt/gx
mkdir -p $GX/bin
now() { date +%s; }
t0=$(now)
step() { echo "== $1: $(( $(now) - t0 )) s"; }

dnf install -y -q --setopt=strict=False git tar xz unzip gzip gcc gcc-c++ make cmake python3 python3-pip openssl binutils perf tcl \
    squashfs-tools sqlite util-linux-core shadow-utils libatomic which findutils diffutils procps-ng \
    nss atk at-spi2-atk cups-libs libdrm libxkbcommon libXcomposite libXdamage libXrandr libXfixes \
    mesa-libgbm pango alsa-lib libxshmfence > /dev/null
step "dnf"

get() { # URL FILE: a download over https
    curl -fsSL --retry 3 -o "$2" "$1"
}
if [ ! -x $GX/zig/zig ]; then
    get https://ziglang.org/download/0.17.0/zig-x86_64-linux-0.17.0.tar.xz /tmp/zig.tar.xz
    echo "1cbe9df9f27e6b78d14ccbca43b6703a404ef79ef1c463de901d7f088d4e2026  /tmp/zig.tar.xz" | sha256sum -c -
    mkdir -p $GX/zig && tar xJf /tmp/zig.tar.xz -C $GX/zig --strip-components=1
fi
if [ ! -x $GX/node/bin/node ]; then
    get https://nodejs.org/dist/v26.12.0/node-v26.12.0-linux-x64.tar.xz /tmp/node.tar.xz
    get https://nodejs.org/dist/v26.12.0/SHASUMS256.txt /tmp/node.sums
    (cd /tmp && grep " node-v26.12.0-linux-x64.tar.xz\$" node.sums | awk '{print $1"  node.tar.xz"}' | sha256sum -c -)
    mkdir -p $GX/node && tar xJf /tmp/node.tar.xz -C $GX/node --strip-components=1
fi
if [ ! -x $GX/bin/wasmtime ]; then
    get https://github.com/bytecodealliance/wasmtime/releases/download/v50.0.0/wasmtime-v50.0.0-x86_64-linux.tar.xz /tmp/wt.tar.xz
    tar xJf /tmp/wt.tar.xz -C /tmp && cp /tmp/wasmtime-v50.0.0-x86_64-linux/wasmtime $GX/bin/
fi
if [ ! -x $GX/bin/wasm-tools ]; then
    get https://github.com/bytecodealliance/wasm-tools/releases/download/v1.261.0/wasm-tools-1.261.0-x86_64-linux.tar.gz /tmp/wtools.tgz
    tar xzf /tmp/wtools.tgz -C /tmp && cp /tmp/wasm-tools-1.261.0-x86_64-linux/wasm-tools $GX/bin/
fi
if [ ! -x $GX/chrome/chrome ]; then
    get https://storage.googleapis.com/chrome-for-testing-public/158.0.8127.107/linux64/chrome-linux64.zip /tmp/chrome.zip
    unzip -q /tmp/chrome.zip -d /tmp && rm -rf $GX/chrome && mv /tmp/chrome-linux64 $GX/chrome
fi
if [ ! -x $GX/venv/bin/python ]; then
    python3 -m venv $GX/venv && $GX/venv/bin/pip install -q markdown-it-py
fi
if [ ! -x $GX/cargo/bin/cargo ]; then
    get https://sh.rustup.rs /tmp/rustup.sh
    RUSTUP_HOME=$GX/rustup CARGO_HOME=$GX/cargo sh /tmp/rustup.sh -y -q --no-modify-path --profile minimal > /dev/null
fi
step "tools"
echo "versions: zig $($GX/zig/zig version), node $($GX/node/bin/node --version), $($GX/bin/wasmtime --version | cut -d' ' -f1-2), $($GX/bin/wasm-tools --version), tcl $(echo 'puts [info patchlevel]' | tclsh8.6), $(RUSTUP_HOME=$GX/rustup $GX/cargo/bin/cargo --version | cut -d' ' -f1-2)"
echo "cpus $(nproc), memory $(free -g | awk '/Mem/{print $2}') GB, disk $(df -h / | awk 'NR==2{print $4}') free"

id gate > /dev/null 2>&1 || useradd -m gate
mkdir -p /var/zcache
# /root is closed to other users: the gate runs in a copy of the tree.
TOP=$PWD
rm -rf /home/gate/tree && cp -a . /home/gate/tree
chown -R gate: /home/gate/tree /var/zcache $GX/rustup
set +e
PATHG=$GX/zig:$GX/node/bin:$GX/bin:$GX/chrome:$GX/cargo/bin:/usr/local/bin:/usr/bin:/bin
runuser -u gate -- env HOME=/home/gate PATH=$PATHG RUSTUP_HOME=$GX/rustup CARGO_HOME=/home/gate/.cargo \
    ZIG_GLOBAL_CACHE_DIR=/var/zcache/global CHROME=$GX/chrome/chrome sh -c 'cd /home/gate/tree
    s=$(date +%s)
    zig build > build.log 2>&1 || { tail -30 build.log; exit 1; }
    echo "== build: $(( $(date +%s) - s )) s"
    ln -sf ztcl zig-out/bin/tclsh
    zig-out/bin/tclsh tools/gate.tcl --logs gate-logs --cap none --python '$GX'/venv/bin/python --chrome '$GX'/chrome/chrome '"${GATE_ARGS:-}"'
'
r=$?
rm -rf "$TOP/gate-logs" && cp -a /home/gate/tree/gate-logs "$TOP/gate-logs" 2>/dev/null
step "gate (exit $r)"
exit $r
