# SPDX-License-Identifier: MIT
#
# The level cloud: one agent on its own EC2 instance (docs/dev/cloud.md).
#
# The daemon starts one instance, and then puts the job below the prefix
# of that instance, jobs/P/in/: job.json, repo.bundle, and src.tgz (the
# Tcl files of jcode). P is the user id of the session of the instance
# profile, "ROLEID:INSTANCEID", so the policy of the worker role gives an
# instance only its own keys (${aws:userid}). The worker on the instance
# runs the whole agent loop and puts its transcript and meta below
# jobs/P/out/. The daemon rewrites in/inbox.jsonl (the messages of send)
# and in/control.json (stop, and a count of interrupts); the worker reads
# both: it may not list the bucket. At the end the worker puts
# result.bundle (its commits after the base) and `end`; the daemon
# fetches the bundle as the branch jcode/ID and terminates the instance.
# The bucket is the only channel between the two.
#
# Each call of the driver aws runs `aws --profile PROFILE`: the profile
# of ~/.aws/config assumes the role jcode-caller, so jcode never uses the
# rights of the user and never sees a credential.
#
# A driver gives the store and the instances. `aws` uses the aws
# program; `fake` keeps the bucket in a folder and runs each "instance"
# as a local process of `jcode worker`. Both have the same keys, so the
# tests of the fake driver test the protocol of the real one.
#
# The daemon calls the aws program in a coroutine of the poll
# (jcode::isolate::program), so a slow call does not stop the event loop.

namespace eval jcode::cloud {
    variable defaults {driver aws bucket "" store "" region us-east-1 instance_type c7g.2xlarge
        profile jcode-caller subnet "" security_group "" worker_role_id "" aws aws
        max_instances 8 day_usd 20 limit_s 7200 poll_ms 2000 reap_ms 300000 answer_s 1800
        prices {c7g.2xlarge 0.12 t4g.micro 0.004}
        ztcl_version 1.0.0-beta.8
        ztcl_sha256 ""}
    variable conf {}
    # The folder of main.tcl, and the runner of a fake instance.
    variable src ""
    variable runner ""
    variable home ""
    variable seq 0
    variable onInstance 0
    variable Polling
}

proc jcode::cloud::configure {c src runner home} {
    variable defaults
    variable conf [dict merge $defaults $c]
    set ::jcode::cloud::src $src
    set ::jcode::cloud::runner $runner
    set ::jcode::cloud::home $home
    if {[dict get $conf bucket] ne "" || [dict get $conf store] ne ""} {
        after [dict get $conf reap_ms] jcode::cloud::ReapTick
    }
}

# The reason that the level is absent, or "".
proc jcode::cloud::check {} {
    variable conf
    if {$conf eq ""} { return "the level cloud needs `cloud` in config.json (docs/dev/cloud.md)" }
    switch [dict get $conf driver] {
        fake { if {[dict get $conf store] eq ""} { return "the fake cloud needs `store`, a folder" } }
        aws {
            set miss {}
            foreach k {bucket subnet security_group worker_role_id profile} { if {[dict get $conf $k] eq ""} { lappend miss $k } }
            if {[llength $miss]} { return "the level cloud needs [join $miss {, }] in `cloud` of config.json (docs/dev/cloud.md)" }
            # The jobs of the bucket expire after 1 day.
            if {[dict get $conf limit_s] > 39600} { return "limit_s is at most 39600 (11 h): the session of the role and the jobs of the bucket end before 1 day" }
        }
        default { return "no cloud driver \"[dict get $conf driver]\": use aws or fake" }
    }
    return ""
}

# --- Running a program ---------------------------------------------

# Runs CMD (a list). In a coroutine it yields until the end. Gives the
# output, or an error with the output.
proc jcode::cloud::Run {cmd {limit 120}} {
    if {[info coroutine] ne ""} {
        set r [jcode::isolate::program $cmd $limit]
        if {[dict get $r code] != 0} { error [string trim [dict get $r output]] }
        return [dict get $r output]
    }
    exec {*}$cmd 2>@1
}

proc jcode::cloud::Aws {args} {
    variable conf
    Run [list [dict get $conf aws] --profile [dict get $conf profile] --region [dict get $conf region] --output json {*}$args]
}

# Refuses a profile that does not assume a role: jcode uses no right of
# the user.
proc jcode::cloud::CheckProfile {} {
    variable conf
    if {[catch {Run [list [dict get $conf aws] configure get role_arn --profile [dict get $conf profile]]} r] || [string trim $r] eq ""} {
        error "the AWS profile "[dict get $conf profile]" has no role_arn: add the profile of the role jcode-caller to ~/.aws/config (docs/dev/cloud.md)"
    }
}

# --- The store -----------------------------------------------------
# A store is fake:DIR or s3://BUCKET. KEY is below jobs/.

proc jcode::cloud::Store {} {
    variable conf
    expr {[dict get $conf driver] eq "fake" ? "fake:[dict get $conf store]" : "s3://[dict get $conf bucket]"}
}

proc jcode::cloud::put {store key file} {
    if {[string match fake:* $store]} {
        set dst [file join [string range $store 5 end] $key]
        file mkdir [file dirname $dst]
        file copy -force $file $dst.part
        file rename -force $dst.part $dst
        return
    }
    Run [list {*}[S3] s3 cp --quiet --no-progress $file $store/$key]
}

proc jcode::cloud::putText {store key text} {
    variable seq
    set tmp [file join [Tmp] put-[pid]-[incr seq]]
    jcode::u::spit $tmp $text 0o600
    try { put $store $key $tmp } finally { file delete $tmp }
}

# Gets KEY into FILE. Gives 0 when KEY does not exist.
proc jcode::cloud::get {store key file} {
    if {[string match fake:* $store]} {
        set src [file join [string range $store 5 end] $key]
        if {![file exists $src]} { return 0 }
        file copy -force $src $file
        return 1
    }
    if {[catch {Run [list {*}[S3] s3 cp --quiet --no-progress $store/$key $file]} e]} {
        if {[string match "*404*" $e] || [string match "*does not exist*" $e] || [string match "*Not Found*" $e]} { return 0 }
        error $e
    }
    return 1
}

# The aws program for the store: on the daemon with the profile of the
# role jcode-caller, on an instance with the credentials of its profile.
proc jcode::cloud::S3 {} {
    variable conf
    if {$conf ne "" && [dict get $conf profile] ne "" && !$::jcode::cloud::onInstance} {
        return [list [dict get $conf aws] --profile [dict get $conf profile] --region [dict get $conf region]]
    }
    return [list aws]
}

proc jcode::cloud::Tmp {} {
    variable home
    set d [file join $::jcode::agent::root cloud-tmp]
    if {$::jcode::agent::root eq ""} { set d [file join $home .cache jcode cloud-tmp] }
    file mkdir $d
    return $d
}

# --- The instances -------------------------------------------------

# Starts one instance of TYPE that runs to DEADLINE. Gives a dict: id,
# and prefix (the folder of its keys below jobs/).
proc jcode::cloud::Launch {type deadline} {
    variable conf
    variable src
    variable runner
    variable home
    set store [Store]
    if {[dict get $conf driver] eq "fake"} {
        set n [incr ::jcode::cloud::seq]
        set dir [file join [dict get $conf store] run [clock seconds]-$n]
        file mkdir $dir
        if {$runner eq ""} { error "the fake cloud needs the ztcl runner: start the daemon with bin/jcode" }
        set cmd [expr {[file exists [file join $src main.tcl]]
            ? [list $runner --allow file,channels,exec,socket,clock,event,thread,meter --exec-env HOME=$home --exec-env PATH=/usr/local/bin:/usr/bin:/bin --tclsh [file join $src main.tcl] --home $home]
            : [list [info nameofexecutable]]}]
        # The prefix of a fake instance comes from its process id, as the
        # prefix of a real one comes from its instance id.
        set pid [exec {*}$cmd worker --store $store --job auto --dir $dir >& [file join $dir worker.log] &]
        set id fake-$pid
        set prefix FAKEROLE:$id
        file mkdir [file join [dict get $conf store] instances]
        jcode::u::spit [file join [dict get $conf store] instances $id.json] \
            [jcode::u::jo id [jcode::u::js $id] job [jcode::u::js $prefix] pid [jcode::u::jn $pid] type [jcode::u::js $type] \
                deadline [jcode::u::jn $deadline] launched [jcode::u::jn [clock seconds]]]
        return [dict create id $id prefix $prefix]
    }
    CheckProfile
    set ud [file join [Tmp] ud-[pid]-[incr ::jcode::cloud::seq].sh]
    jcode::u::spit $ud [UserData $deadline] 0o600
    set tags "\[{Key=jcode,Value=1},{Key=jcode:deadline,Value=$deadline}\]"
    try {
        set r [Aws ec2 run-instances --image-id resolve:ssm:/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-arm64 \
            --instance-type $type --count 1 --iam-instance-profile Name=jcode-worker \
            --subnet-id [dict get $conf subnet] --security-group-ids [dict get $conf security_group] \
            --instance-market-options {MarketType=spot,SpotOptions={SpotInstanceType=one-time,InstanceInterruptionBehavior=terminate}} \
            --instance-initiated-shutdown-behavior terminate \
            --metadata-options HttpTokens=required,HttpPutResponseHopLimit=1,HttpEndpoint=enabled \
            --tag-specifications "ResourceType=instance,Tags=$tags" "ResourceType=volume,Tags=$tags" --user-data file://$ud]
    } finally { file delete $ud }
    set id [dict get [lindex [dict get [jcode::u::parse $r] Instances] 0] InstanceId]
    dict create id $id prefix [dict get $conf worker_role_id]:$id
}

# The user data of an instance. It has no secret and names no job: the
# instance finds its prefix from the user id of its own session.
proc jcode::cloud::UserData {deadline} {
    variable conf
    set v [dict get $conf ztcl_version]
    set name ztcl-$v-aarch64-linux-musl
    set min [expr {max(1, ($deadline - [clock seconds]) / 60)}]
    string map [list @MIN@ $min @V@ $v @NAME@ $name @SHA@ [dict get $conf ztcl_sha256] @B@ [dict get $conf bucket] @R@ [dict get $conf region]] {#!/bin/bash
# jcode worker: one job, then the instance terminates.
shutdown -h +@MIN@
cd /root
export HOME=/root AWS_REGION=@R@
P=$(aws sts get-caller-identity --query UserId --output text)
(
set -e
dnf install -y -q git tar
curl -fsSLo z.tgz https://github.com/beetlebugorg/ztcl/releases/download/v@V@/@NAME@.tar.gz
echo "@SHA@  z.tgz" | sha256sum -c -
tar xzf z.tgz
for i in $(seq 120); do aws s3 cp --quiet "s3://@B@/jobs/$P/in/src.tgz" src.tgz && break; sleep 5; done
mkdir -p src && tar xzf src.tgz -C src
./@NAME@/ztcl --allow file,channels,exec,socket,clock,event,thread,meter --net any \
  --exec-env HOME=/root --exec-env PATH=/usr/local/bin:/usr/bin:/bin --exec-env AWS_REGION=@R@ \
  --tclsh src/main.tcl --home /root worker --store s3://@B@ --job "$P" --dir /root/job
) > /root/worker.log 2>&1
aws s3 cp --quiet /root/worker.log "s3://@B@/jobs/$P/out/worker.log"
shutdown -h now
}
}

# The instances with the tag jcode=1 that run: a list of dicts with id,
# job, type, deadline, and state.
proc jcode::cloud::instances {} {
    variable conf
    if {[dict get $conf driver] eq "fake"} {
        set out {}
        foreach f [glob -nocomplain -directory [file join [dict get $conf store] instances] *.json] {
            set m [jcode::u::parse [jcode::u::slurp $f]]
            if {![Alive [dict get $m pid]]} continue
            lappend out [dict create id [dict get $m id] job [dict get $m job] type [dict get $m type] \
                deadline [dict get $m deadline] state running]
        }
        return $out
    }
    set r [Aws ec2 describe-instances --filters Name=tag:jcode,Values=1 \
        Name=instance-state-name,Values=pending,running,stopping,shutting-down]
    set out {}
    foreach res [dict get [jcode::u::parse $r] Reservations] {
        foreach i [dict get $res Instances] {
            set t {}
            foreach tag [dict get $i Tags] { dict set t [dict get $tag Key] [dict get $tag Value] }
            lappend out [dict create id [dict get $i InstanceId] job [expr {[dict exists $t jcode:job] ? [dict get $t jcode:job] : ""}] \
                type [dict get $i InstanceType] deadline [expr {[dict exists $t jcode:deadline] ? [dict get $t jcode:deadline] : 0}] \
                state [dict get $i State Name]]
        }
    }
    return $out
}

proc jcode::cloud::Alive {pid} {
    if {[file isdirectory /proc]} {
        # A process that ended and waits for its parent (Z) is gone.
        if {[catch {set f [open /proc/$pid/stat r]; set st [read $f]; close $f}]} { return 0 }
        return [expr {[lindex [string range $st [expr {[string last ")" $st] + 2}] end] 0] ne "Z"}]
    }
    expr {![catch {exec kill -0 $pid}]}
}

proc jcode::cloud::terminate {id} {
    variable conf
    if {[dict get $conf driver] eq "fake"} {
        if {[regexp {^fake-(\d+)$} $id -> pid] && [Alive $pid]} { catch {exec kill $pid} }
        return
    }
    Aws ec2 terminate-instances --instance-ids $id
}

# Terminates each instance of jcode after its deadline. Gives the ids.
proc jcode::cloud::reap {} {
    set out {}
    set now [clock seconds]
    foreach i [instances] {
        if {[dict get $i deadline] > 0 && [dict get $i deadline] < $now && [dict get $i state] ne "shutting-down"} {
            terminate [dict get $i id]
            lappend out [dict get $i id]
        }
    }
    return $out
}

proc jcode::cloud::ReapTick {} {
    variable conf
    coroutine ::jcode::cloud::reaper[incr ::jcode::cloud::seq] apply {{} {
        if {[catch {jcode::cloud::reap} e]} { puts stderr "jcode: the reaper of the cloud: $e" }
    }}
    after [dict get $conf reap_ms] jcode::cloud::ReapTick
}

# --- The daemon side of an agent ----------------------------------

# The USD of an instance of TYPE for SECONDS.
proc jcode::cloud::Usd {type seconds} {
    variable conf
    set p [expr {[dict exists $conf prices $type] ? double([dict get $conf prices $type]) : 0.0}]
    format %.4f [expr {$p * $seconds / 3600.0}]
}

# Refuses a start past the count of instances or the USD of today.
proc jcode::cloud::Limits {type} {
    variable conf
    set n [llength [instances]]
    if {$n >= [dict get $conf max_instances]} {
        error "the cloud has $n instances, the limit of `max_instances`: wait for one to end, or raise the limit"
    }
    set day [clock format [clock seconds] -format %Y-%m-%d -gmt 1]
    set usd 0.0
    foreach id [jcode::agent::ids] {
        set m [jcode::agent::meta $id]
        if {[dict get $m level] ne "cloud" || [dict get $m launched] == 0} continue
        if {[clock format [dict get $m launched] -format %Y-%m-%d -gmt 1] ne $day} continue
        if {[dict get $m instance_usd] ne ""} {
            set usd [expr {$usd + [dict get $m instance_usd]}]
        } else {
            set usd [expr {$usd + [Usd [dict get $m instance_type] [expr {[dict get $m deadline] - [dict get $m launched]}]]}]
        }
    }
    set next [Usd $type [dict get $conf limit_s]]
    if {$usd + $next > [dict get $conf day_usd]} {
        error "the instances of today can cost [format %.2f [expr {$usd + $next}]] USD with this one, past `day_usd` [dict get $conf day_usd]"
    }
}

# Starts the instance of the agent ID with the options O, and puts the
# job below its prefix. Gives a dict: job (the prefix), instance,
# instance_type, launched, deadline, base.
proc jcode::cloud::begin {id o} {
    variable conf
    variable src
    set dir [dict get $o dir]
    if {[catch {exec git -C $dir rev-parse HEAD} base]} { error "the level cloud needs a git repository with a commit: $dir" }
    set base [string trim $base]
    if {[string trim [exec git -C $dir status --porcelain]] ne ""} {
        error "the work folder has changes that are not committed: commit or stash them; the instance gets only the commits"
    }
    set type [expr {[dict exists $o instance_type] && [dict get $o instance_type] ne "" ? [dict get $o instance_type] : [dict get $conf instance_type]}]
    if {![regexp {^[a-z0-9]+\.[a-z0-9]+$} $type]} { error "a bad instance type \"$type\"" }
    Limits $type
    set tmp [file join [Tmp] job-[pid]-[incr ::jcode::cloud::seq]]
    file mkdir $tmp/src/lib
    set deadline [expr {[clock seconds] + [dict get $conf limit_s]}]
    try {
        # The job first: a failure here starts no instance.
        exec git -C $dir bundle create $tmp/repo.bundle HEAD 2>@1
        file copy [file join $src main.tcl] $tmp/src/main.tcl
        foreach f [glob -directory [file join $src lib] *.tcl] { file copy $f $tmp/src/lib/[file tail $f] }
        exec tar czf $tmp/src.tgz -C $tmp/src main.tcl lib 2>@1
        jcode::u::spit $tmp/job.json [jcode::u::jo id [jcode::u::js $id] model [jcode::u::js [dict get $o model]] \
            brief [jcode::u::js [dict get $o brief]] run [jcode::u::js [dict get $o run]] base [jcode::u::js $base] \
            region [jcode::u::js [dict get $conf region]] max_turns [jcode::u::jn [dict get $o max_turns]] \
            max_tokens [jcode::u::jn [dict get $o max_tokens]] max_out [jcode::u::jn [dict get $o max_out]] \
            idle_timeout [jcode::u::jn [dict get $o idle_timeout]] exec_timeout [jcode::u::jn [dict get $o exec_timeout]] \
            answer_s [jcode::u::jn [dict get $conf answer_s]] deadline [jcode::u::jn $deadline]] 0o600
        set inst [Launch $type $deadline]
        set p jobs/[dict get $inst prefix]/in
        set store [Store]
        put $store $p/job.json $tmp/job.json
        put $store $p/repo.bundle $tmp/repo.bundle
        putText $store $p/inbox.jsonl ""
        putText $store $p/control.json [Control 0 0]
        # The worker waits for src.tgz, so it goes last.
        put $store $p/src.tgz $tmp/src.tgz
    } finally {
        file delete -force $tmp
    }
    dict create job [dict get $inst prefix] instance [dict get $inst id] instance_type $type \
        launched [clock seconds] deadline $deadline base $base
}

proc jcode::cloud::Control {stop interrupts} {
    jcode::u::jo stop [jcode::u::jn $stop] interrupts [jcode::u::jn $interrupts]
}

# Polls the job of the agent ID until its end.
proc jcode::cloud::watch {id} {
    variable Polling
    if {[info exists Polling($id)]} return
    set Polling($id) 1
    after 0 [list jcode::cloud::Tick $id]
}

proc jcode::cloud::Tick {id} {
    coroutine ::jcode::cloud::poll_${id}_[incr ::jcode::cloud::seq] jcode::cloud::Poll $id
}

proc jcode::cloud::Poll {id} {
    variable conf
    variable Polling
    set again 1
    if {[catch {set again [Mirror $id]} e]} {
        jcode::agent::Log $id error "cloud: [jcode::u::line $e 300]"
    }
    if {$again} {
        after [dict get $conf poll_ms] [list jcode::cloud::Tick $id]
    } else {
        unset -nocomplain Polling($id)
    }
}

# One poll: the transcript and the meta of the worker, and the end.
# Gives 0 at the end of the job.
proc jcode::cloud::Mirror {id} {
    set m [jcode::agent::meta $id]
    set p jobs/[dict get $m job]/out
    set store [Store]
    set adir [jcode::agent::Dir $id]
    set tag [string map {: -} [dict get $m job]]
    set tmp [file join [Tmp] $tag-meta.json]
    if {[get $store $p/meta.json $tmp]} {
        set r [jcode::u::parse [jcode::u::slurp $tmp]]
        file delete $tmp
        set tf [file join [Tmp] $tag-transcript.jsonl]
        if {[get $store $p/transcript.jsonl $tf]} {
            file rename -force $tf [file join $adir transcript.jsonl]
        }
        jcode::agent::remote $id $r
    }
    set end [file join [Tmp] $tag-end]
    if {[get $store $p/end $end]} {
        file delete $end
        Finish $id
        return 0
    }
    # An instance that is gone with no end: the job failed.
    if {[clock seconds] > [dict get $m launched] + 120} {
        set alive 0
        foreach i [instances] { if {[dict get $i id] eq [dict get $m instance]} { set alive 1 } }
        if {!$alive} {
            set log [file join [Tmp] $tag-worker.log]
            set why "the instance [dict get $m instance] ended with no result"
            if {[get $store $p/worker.log $log]} {
                append why ": [jcode::u::line [string range [jcode::u::slurp $log] end-400 end] 400]"
                file delete $log
            }
            jcode::agent::cloudEnd $id failed $why [Usd [dict get $m instance_type] [expr {[clock seconds] - [dict get $m launched]}]]
            return 0
        }
    }
    return 1
}

# The end of a job: the commits as the branch jcode/ID, the cost of the
# instance, and its termination. The bucket deletes the job after 1 day.
proc jcode::cloud::Finish {id} {
    set m [jcode::agent::meta $id]
    set b [file join [Tmp] [string map {: -} [dict get $m job]].bundle]
    set note ""
    if {[get [Store] jobs/[dict get $m job]/out/result.bundle $b]} {
        if {[catch {exec git -C [dict get $m dir] fetch --quiet $b +HEAD:refs/heads/jcode/$id 2>@1} e]} {
            set note "the result bundle did not fetch: [jcode::u::line $e 200]"
        } else {
            set note "the commits of the agent are on the branch jcode/$id"
        }
        file delete $b
    } else {
        set note "the agent made no change"
    }
    catch {terminate [dict get $m instance]}
    set secs [expr {[clock seconds] - [dict get $m launched]}]
    jcode::agent::cloudEnd $id "" "$note; the instance ran [expr {($secs + 59) / 60}] min" [Usd [dict get $m instance_type] $secs]
}

# send: the daemon keeps the messages in inbox.jsonl of the agent folder
# and puts the whole file; stop and interrupt: control.json.
proc jcode::cloud::message {id text from} {
    set m [jcode::agent::meta $id]
    set f [file join [jcode::agent::Dir $id] inbox.jsonl]
    jcode::u::appendLine $f [jcode::u::jo text [jcode::u::js $text] from [jcode::u::js $from]]
    put [Store] jobs/[dict get $m job]/in/inbox.jsonl $f
}

proc jcode::cloud::control {id stop interrupts} {
    set m [jcode::agent::meta $id]
    putText [Store] jobs/[dict get $m job]/in/control.json [Control $stop $interrupts]
}

# --- The worker on the instance ------------------------------------

# Runs the job of the prefix JOB of the store STORE in the folder DIR,
# then puts the result. JOB "auto" is the user id of the session (on an
# instance) or FAKEROLE:fake-PID (a fake instance). The agent runs at the
# level none: the instance is the sandbox.
proc jcode::cloud::worker {store job dir} {
    set ::jcode::cloud::onInstance 1
    if {$job eq "auto"} {
        set job [expr {[string match fake:* $store] ? "FAKEROLE:fake-[pid]" : [string trim [exec aws sts get-caller-identity --query UserId --output text]]}]
    }
    file mkdir $dir
    set p jobs/$job/in
    # The daemon puts the job after the start of the instance.
    for {set i 0} {![get $store $p/src.tgz $dir/src.tgz]} {incr i} {
        if {$i > 300} { error "no job below jobs/$job after 10 min" }
        after 2000
    }
    get $store $p/job.json $dir/job.json
    get $store $p/repo.bundle $dir/repo.bundle
    set j [jcode::u::parse [jcode::u::slurp $dir/job.json]]
    set work [file join $dir work]
    file delete -force $work
    exec git clone --quiet $dir/repo.bundle $work 2>@1
    exec git -C $work checkout --quiet -B jcode-work [dict get $j base] 2>@1
    set jcode::provider::region [dict get $j region]
    jcode::agent::init [file join $dir state]
    set id [jcode::agent::start [dict create model [dict get $j model] dir $work brief [dict get $j brief] level none \
        run [dict get $j run] max_turns [dict get $j max_turns] max_tokens [dict get $j max_tokens] \
        max_out [dict get $j max_out] idle_timeout [dict get $j idle_timeout] exec_timeout [dict get $j exec_timeout]]]
    variable W [dict create store $store job $job dir $dir id $id inbox 0 interrupts 0 stopped 0 sent "" last running since [clock seconds] j $j]
    after 0 jcode::cloud::WorkTick
    vwait ::jcode::cloud::workDone
    Result
}

# Each 2 s: read the inbox and the controls of the daemon, and put the
# transcript and the meta when they changed.
proc jcode::cloud::WorkTick {} {
    variable W
    set store [dict get $W store]
    set p jobs/[dict get $W job]
    set id [dict get $W id]
    set adir [jcode::agent::Dir $id]
    set dir [dict get $W dir]
    if {[catch {
        if {[get $store $p/in/inbox.jsonl $dir/inbox.jsonl]} {
            set lines [lmap l [split [jcode::u::slurp $dir/inbox.jsonl] \n] { if {$l eq ""} continue; set l }]
            foreach l [lrange $lines [dict get $W inbox] end] {
                set msg [jcode::u::parse $l]
                catch {jcode::agent::send $id [dict get $msg text] [dict get $msg from]}
            }
            dict set W inbox [llength $lines]
        }
        if {[get $store $p/in/control.json $dir/control.json]} {
            set c [jcode::u::parse [jcode::u::slurp $dir/control.json]]
            if {[dict get $c stop] && ![dict get $W stopped]} {
                dict set W stopped 1
                jcode::agent::stop $id
            }
            while {[dict get $W interrupts] < [dict get $c interrupts]} {
                dict incr W interrupts
                jcode::agent::interrupt $id
            }
        }
        set m [jcode::agent::meta $id]
        set sig [list [dict get $m seq] [dict get $m state] [dict get $m tokens]]
        if {$sig ne [dict get $W sent]} {
            put $store $p/out/transcript.jsonl [file join $adir transcript.jsonl]
            put $store $p/out/meta.json [file join $adir meta.json]
            dict set W sent $sig
        }
    } e]} { puts stderr "jcode worker: $e" }
    set st [dict get [jcode::agent::meta $id] state]
    if {$st ne [dict get $W last]} { dict set W since [clock seconds] }
    dict set W last $st
    set waited [expr {[clock seconds] - [dict get $W since]}]
    if {$st in {done capped stopped failed} || ($st in {asks stalled} && $waited > [dict get $W j answer_s])} {
        set ::jcode::cloud::workDone 1
        return
    }
    after 2000 jcode::cloud::WorkTick
}

# The end of the job: commit the changes, put the bundle of the commits
# after the base, the last transcript and meta, and `end`.
proc jcode::cloud::Result {} {
    variable W
    set store [dict get $W store]
    set p jobs/[dict get $W job]/out
    set id [dict get $W id]
    set dir [dict get $W dir]
    set work [file join $dir work]
    set adir [jcode::agent::Dir $id]
    set base [dict get $W j base]
    catch {
        exec git -C $work add -A 2>@1
        set first [lindex [split [dict get $W j brief] \n] 0]
        exec git -C $work -c user.name=jcode -c user.email=jcode@localhost commit --quiet -m "jcode [dict get $W j id]: [string range $first 0 60]" 2>@1
    }
    if {[string trim [exec git -C $work rev-list $base..HEAD]] ne ""} {
        exec git -C $work bundle create $dir/result.bundle $base..HEAD 2>@1
        put $store $p/result.bundle $dir/result.bundle
    }
    put $store $p/transcript.jsonl [file join $adir transcript.jsonl]
    put $store $p/meta.json [file join $adir meta.json]
    putText $store $p/end [clock seconds]
}
