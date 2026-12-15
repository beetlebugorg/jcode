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
    # The folder of main.tcl, for the workers of a shared box.
    variable srcDir [file dirname [file dirname [file normalize [info script]]]]
    # The rules that end the brief of each cloud job.
    variable rules "Rules of this job:
- Commit with the git identity that the repository has. Do not run `git config`, and do not use `--author` or `-c user.*`.
- While you work, run only the tests of the files that you change. Run the full test suite once, at the end, before your report.
- Do not push."
    variable defaults {driver aws bucket "" store "" region us-east-1 instance_type c7g.2xlarge
        profile jcode-caller subnet "" security_group "" worker_role_id "" aws aws
        cache {} path {}
        max_instances 8 day_usd 20 limit_s 7200 poll_ms 30000 reap_ms 300000 queue_ms 60000 answer_s 1800
        prices {c7g.2xlarge 0.12 t4g.micro 0.004 t4g.small 0.007 t4g.medium 0.014}
        prices_on_demand {c7g.2xlarge 0.29 t4g.micro 0.0084 t4g.small 0.0168 t4g.medium 0.0336 c7a.8xlarge 1.642}
        market spot spot_vcpu "" spot_reserve 4 pack 1 warm_s 0
        ztcl_version 1.0.0-beta.8
        ztcl_sha256 "" disk_gb 30}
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
        set r [jcode::isolate::program [list {*}$cmd < /dev/null 2>@1] $limit]
        if {[dict get $r code] != 0} { error [string trim [dict get $r output]] }
        return [dict get $r output]
    }
    exec {*}$cmd 2>@1
}

# 1 when this call goes to AWS by a direct request (lib/awsapi.tcl), not
# by a start of the aws program: in the daemon, in a coroutine.
proc jcode::cloud::Native {} {
    variable conf
    if {$::jcode::cloud::onInstance || $conf eq "" || [dict get $conf driver] ne "aws"} { return 0 }
    jcode::aws::on
}

# The profile, the region, and the bucket of the direct requests.
proc jcode::cloud::Pr {} { variable conf; dict get $conf profile }
proc jcode::cloud::Rg {} { variable conf; dict get $conf region }
proc jcode::cloud::Bk {store} { string range $store 5 end }

proc jcode::cloud::Aws {args} {
    variable conf
    Run [list [dict get $conf aws] --profile [dict get $conf profile] --region [dict get $conf region] --output json {*}$args]
}

# Refuses a profile that does not assume a role: jcode uses no right of
# the user.
proc jcode::cloud::CheckProfile {} {
    variable conf
    if {[catch {Run [list [dict get $conf aws] configure get role_arn --profile [dict get $conf profile]]} r] || [string trim $r] eq ""} {
        error "the AWS profile \"[dict get $conf profile]\" has no role_arn: add the profile of the role jcode-caller to ~/.aws/config (docs/dev/cloud.md)"
    }
}

# TEXT with no name of the bucket and no account id, for a transcript or
# a reply: an error of aws names them.
proc jcode::cloud::Redact {text} {
    variable conf
    if {[dict exists $conf bucket] && [dict get $conf bucket] ne ""} {
        set text [string map [list [dict get $conf bucket] BUCKET] $text]
    }
    regsub -all {(^|[^0-9])[0-9]{12}([^0-9]|$)} $text {\1ACCOUNT\2} text
    return $text
}

# A job with a command and no model (jcode cloud run): runs COMMAND with
# sh in the work tree; JOB_SCRIPT names the script of the job, if any. It
# puts the log each 10 s, and at the end the log, the exit code, and the
# file or folder RESULT of the tree as result.tgz. The command stops
# 2 min before the time limit of the instance, so its log comes back.
proc jcode::cloud::CommandJob {store job dir work j cacheS} {
    set p [Key $job out]
    set log $dir/log.txt
    set ex $dir/exit.txt
    file delete $ex
    set script $dir/job.sh
    if {![get $store [Key $job in]/job.sh $script]} { jcode::u::spit $script "" }
    set env [expr {[dict exists $j env] ? [dict get $j env] : {}}]
    set exports ""
    dict for {k v} $env {
        if {![regexp {^[A-Za-z_][A-Za-z0-9_]*$} $k]} { error "a bad variable name: $k" }
        append exports "export $k='[string map [list ' {'\''}] $v]'; "
    }
    set sh "${exports}JOB_SCRIPT='$script'; export JOB_SCRIPT; cd '$work' && ( [dict get $j command]
) > '$log' 2>&1 < /dev/null; echo \$? > '$ex.tmp'; mv '$ex.tmp' '$ex'"
    set start [clock seconds]
    set pid [exec setsid sh -c $sh &]
    jcode::u::spit $dir/timing.json [jcode::u::jo setup_s [jcode::u::jn [format %.1f [expr {([clock milliseconds] - $::jcode::cloud::workerStart) / 1000.0}]]] \
        cache_s [jcode::u::jn [format %.1f $cacheS]] ready [jcode::u::jn $start]]
    put $store $p/timing.json $dir/timing.json
    set stop [expr {[dict get $j deadline] - 120}]
    set last 0
    while {![file exists $ex]} {
        after 10000
        if {[clock seconds] > $stop} {
            catch {exec kill -TERM -$pid}
            after 5000
            catch {exec kill -KILL -$pid}
            jcode::u::spit $ex 124
            set f [open $log a]; puts $f "\njcode: the command stopped at the time limit"; close $f
            break
        }
        if {[file exists $log] && [file mtime $log] != $last} {
            set last [file mtime $log]
            catch {put $store $p/log.txt $log}
        }
        if {[clock seconds] - $last >= 30} { putText $store $p/beat [clock seconds] }
    }
    if {[file exists $log]} { put $store $p/log.txt $log }
    set r [dict get $j result]
    if {$r ne "" && [file exists [file join $work $r]]} {
        if {[catch {exec tar czf $dir/result.tgz -C $work $r 2>@1} e]} {
            puts stderr "jcode worker: the result: $e"
        } else { put $store $p/result.tgz $dir/result.tgz }
    }
    foreach c [dict get $j save] {
        set from [CacheDir $store $dir [dict get $c dir]]
        if {[file isdirectory $from]} {
            set f [file join $dir [dict get $c name]]
            if {![catch {exec tar czf $f -C $from . 2>@1} e]} { put $store $p/save/[dict get $c name] $f }
        }
    }
    putText $store $p/exit [string trim [jcode::u::slurp $ex]]
    putText $store $p/end [clock seconds]
}

# jcode cloud run: one command on one instance, from this process, with
# no daemon and no model. O has dir, command, and the options script,
# result, instance_type, limit_s, disk_gb, env, and save; OUT is the
# folder of the log, the exit code, and the result. It prints the new
# lines of the log while the command runs, and gives the exit code of
# the command.
proc jcode::cloud::runCmd {o out} {
    variable conf
    set why [check]
    if {$why ne ""} { error $why }
    set id r[clock seconds]
    # A warm box of the same name (the agent) and a type of the job takes
    # the job, with no new instance (`warm_s` of the config).
    set warm [WarmClaim $o]
    if {$warm ne ""} { dict set o warm_box $warm }
    set c [begin $id $o]
    set inst [dict get $c instance]
    set p [Key [dict get $c job] out]
    set store [Store]
    file mkdir $out
    puts "jcode: $inst ([dict get $c instance_type], [dict get $c market]) runs the command[expr {$warm ne "" ? " on a warm box" : ""}]; time limit [expr {([dict get $c deadline] - [dict get $c launched]) / 60}] min"
    flush stdout
    set shown 0
    set code ""
    try {
        while 1 {
            # A failed poll (the network, a full disk) is tried again: the
            # instance runs on, and a stop here loses the run.
            if {[catch {
                set done [get $store $p/end $out/.end]
                set got [get $store $p/log.txt $out/log.txt]
            } e]} {
                puts stderr "jcode: a poll failed, tried again in 30 s: [jcode::u::line [Redact $e] 200]"
                after 30000
                continue
            }
            if {$got} {
                set text [jcode::u::slurpAny $out/log.txt]
                if {[string length $text] > $shown} {
                    puts -nonewline [string range $text $shown end]
                    flush stdout
                    set shown [string length $text]
                }
            }
            if {$done} break
            if {[clock seconds] > [dict get $c launched] + 180 && ![Alive2 $inst]} {
                set code 125
                get $store $p/worker.log $out/worker.log
                puts "jcode: the instance $inst ended with no result; see $out/worker.log"
                break
            }
            after 5000
        }
        if {$code eq ""} {
            get $store $p/exit $out/exit.txt
            set code [string trim [jcode::u::slurp $out/exit.txt]]
            if {[get $store $p/result.tgz $out/result.tgz]} { puts "jcode: the result is in $out/result.tgz" }
            foreach s [Saves $o] {
                if {[catch {copy $store $p/save/[dict get $s name] cache/[dict get $s name]} e]} {
                    puts "jcode: the cache [dict get $s name] was not saved: [jcode::u::line [Redact $e] 200]"
                } else { puts "jcode: saved the cache [dict get $s name]" }
            }
        }
    } finally {
        file delete $out/.end
        # A job that ended with its exit code leaves its box warm for the
        # next job of the same name; the box ends itself after warm_s.
        if {[dict get $conf warm_s] > 0 && [string is integer -strict $code] && [dict exists $o name] && [dict get $o name] ne ""} {
            WarmAdd $c [dict get $o name]
        } else {
            catch {terminate $inst}
        }
    }
    set secs [expr {[clock seconds] - [dict get $c launched]}]
    puts "jcode: exit $code; the instance ran [expr {($secs + 59) / 60}] min and cost [Usd [dict get $c instance_type] $secs [dict get $c market]] USD"
    if {![string is integer -strict $code]} { set code 125 }
    return $code
}

# 1 while the instance ID runs.
proc jcode::cloud::Alive2 {id} {
    foreach i [instances] { if {[dict get $i id] eq $id} { return 1 } }
    return 0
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
    if {[Native]} { return [jcode::aws::put [Pr] [Rg] [Bk $store] $key $file] }
    Run [list {*}[S3] s3 cp --only-show-errors --no-progress $file $store/$key]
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
    if {!$::jcode::cloud::onInstance && [Mirrored $key] && [info exists ::jcode::cloud::syncAt]} {
        set src [file join [MirrorDir] [string range $key 5 end]]
        if {![file exists $src]} { return 0 }
        file copy -force $src $file
        return 1
    }
    if {[Native]} { return [jcode::aws::get [Pr] [Rg] [Bk $store] $key $file] }
    if {[catch {Run [list {*}[S3] s3 cp --only-show-errors --no-progress $store/$key $file]} e]} {
        if {[string match "*404*" $e] || [string match "*does not exist*" $e] || [string match "*Not Found*" $e]} { return 0 }
        # The worker has no s3:ListBucket, so a missing key gives 403.
        if {$::jcode::cloud::onInstance && ([string match "*403*" $e] || [string match "*Forbidden*" $e])} { return 0 }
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
            ? [list $runner --allow file,channels,exec,socket,clock,event,thread,meter --exec-env HOME=$home --exec-env PATH=/usr/local/bin:/usr/bin:/bin --tclsh [file join $src main.tcl] --home $home --runner $runner]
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
        return [dict create id $id prefix $prefix type [lindex $type 0]]
    }
    CheckProfile
    set ud [file join [Tmp] ud-[pid]-[incr ::jcode::cloud::seq].sh]
    # The tags: jcode and the deadline, then the labels of the job (Name
    # and jcode:repo, issue, model, agent, task), so a person sees in the
    # console what each box works on.
    variable labels
    set tags [dict create jcode 1 jcode:deadline $deadline]
    if {[info exists labels]} { set tags [dict merge $tags $labels] }
    # TYPE and SUBNET are lists. The launch takes the first pair of a type
    # and a zone with capacity, in the order of the types. The market
    # spot-then-on-demand tries each pair on Spot first, then each pair
    # on demand. A Spot launch that does not fit in the Spot quota is
    # not tried.
    variable market
    set m [expr {[info exists market] && $market ne "" ? $market : [dict get $conf market]}]
    set markets [expr {$m eq "spot-then-on-demand" ? {spot on-demand} : [list $m]}]
    set tried {}
    set why ""
    try {
        foreach mk $markets {
            foreach t $type {
                if {$mk eq "spot" && [set q [SpotRoom $t]] ne ""} { set why $q; lappend tried $t/spot; continue }
                jcode::u::spit $ud [UserData $deadline [Arch $t]] 0o600
                foreach subnet [dict get $conf subnet] {
                    if {![catch {LaunchIn $subnet $t $ud $tags $mk} r]} {
                        set id [dict get [lindex [dict get [jcode::u::parse $r] Instances] 0] InstanceId]
                        return [dict create id $id prefix [dict get $conf worker_role_id]:$id type $t market $mk]
                    }
                    if {[string match *MaxSpotInstanceCountExceeded* $r]} { set why "the Spot vCPU quota is full"; lappend tried $t/spot; break }
                    if {![string match *InsufficientInstanceCapacity* $r] && ![string match *Unsupported* $r]} { error $r }
                    lappend tried $t/$subnet/$mk
                }
            }
        }
    } finally { file delete $ud }
    error "no capacity for [join $tried {, }][expr {$why ne "" ? ": $why" : ""}]"
}

# The architecture of an instance type: a family with a g after its
# generation (c7g, m7g, t4g, c8g, r8gd) is arm64.
# The --tag-specifications JSON of the aws program for the tags TAGS.
proc jcode::cloud::TagSpec {tags} {
    set t [jcode::u::ja {*}[lmap {k v} $tags { jcode::u::jo Key [jcode::u::js $k] Value [jcode::u::js $v] }]]
    jcode::u::ja [jcode::u::jo ResourceType [jcode::u::js instance] Tags $t] [jcode::u::jo ResourceType [jcode::u::js volume] Tags $t]
}

# A tag value: ASCII letters, digits, and a few marks, at most N chars.
proc jcode::cloud::TagText {s {n 80}} {
    string range [string trim [regsub -all {\s+} [regsub -all {[^A-Za-z0-9 .,:#()/+_=@-]} $s ""] " "]] 0 [expr {$n - 1}]
}

# The labels of a job of the options O in the repository DIR, for the
# agent ID: Name, jcode:repo, jcode:issue, jcode:model, jcode:agent, and
# jcode:task (agent or tool).
proc jcode::cloud::Labels {id o dir} {
    set repo ""
    if {![catch {exec git -C $dir remote get-url origin 2>/dev/null} url]} {
        set repo [regsub {\.git$} [file tail [string trimright $url /]] ""]
    }
    if {$repo eq ""} { set repo [file tail $dir] }
    set brief [expr {[dict exists $o brief] ? [dict get $o brief] : ""}]
    set issue [expr {[dict exists $o issue] ? [dict get $o issue] : ""}]
    set title ""
    if {$issue eq ""} { regexp {[Ii]ssue #(\d+)} $brief -> issue }
    if {$issue ne ""} { regexp "#$issue\[^:\"\n\]*\[:\"\]\\s*\"?(\[^\n\"\]*)" $brief -> title }
    set st [expr {$::jcode::agent::root ne "" ? [file tail [file dirname $::jcode::agent::root]] : ""}]
    if {[dict exists $o name] && [dict get $o name] ne ""} {
        set name "jcode tool [dict get $o name]"; set task tool
    } elseif {[dict get $o command] ne ""} {
        set name "jcode tool run"; set task tool
    } else {
        set cs [expr {[dict exists $o callsign] ? [dict get $o callsign] : ""}]
        set name [string map {"  " " "} "jcode $cs $repo#$issue [TagText $title 40]"]; set task agent
    }
    set model [expr {[dict get $o model] ne "" ? [jcode::pr::ModelLabel [dict get $o model]] : "none"}]
    dict create Name [TagText $name 120] jcode:repo [TagText $repo] jcode:issue [TagText [expr {$issue eq "" ? "none" : $issue}]] \
        jcode:model [TagText $model] jcode:agent [TagText [string trim "$st $id"]] jcode:task $task \
        {*}[expr {$task eq "agent" && [dict exists $o callsign] ? [list jcode:name [TagText [dict get $o callsign]]] : {}}]
}

# On an instance: a line of the transcript and the key out/oom when the
# kernel killed a process for lack of memory since the last look, so the
# cause of a dead job is known.
proc jcode::cloud::Oom {store pout id} {
    variable oomSeen
    if {[string match fake:* $store]} return
    if {[catch {exec dmesg 2>/dev/null} log]} return
    set lines [lsearch -all -inline -regexp [split $log \n] {Out of memory|oom-kill|Killed process}]
    if {![info exists oomSeen]} { set oomSeen 0 }
    if {[llength $lines] <= $oomSeen} return
    set oomSeen [llength $lines]
    set line [string trim [lindex $lines end]]
    catch {jcode::agent::Log $id note "the kernel killed a process for lack of memory: [jcode::u::line $line 300]"}
    catch {putText $store $pout/oom $line}
}

# The memory of an instance type in GB, from its family and size: c has
# 2 GB for each vCPU, m 4, r 8; t4g and the others as AWS lists them.
proc jcode::cloud::Mem {type} {
    if {![regexp {^([a-z]+)[0-9]+[a-z]*\.(.+)$} $type -> f size]} { return 0 }
    set v [Vcpu $type]
    switch -glob -- $f {
        c* { return [expr {2 * $v}] }
        m* { return [expr {4 * $v}] }
        r* { return [expr {8 * $v}] }
        t* { return [dict get {nano 0.5 micro 1 small 2 medium 4 large 8 xlarge 16 2xlarge 32} $size] }
    }
    return [expr {2 * $v}]
}

# 1 when the job of the options O compiles (Zig): its brief, command, or
# environment names zig. Such a job gets no instance with less than
# 8 GB: a compile of ztcl takes 3 to 4 GB, and a test suite more.
proc jcode::cloud::Compiles {o} {
    foreach k {brief command} {
        if {[dict exists $o $k] && [regexp -nocase {zig build|zig test|suite\.sh} [dict get $o $k]]} { return 1 }
    }
    if {[dict exists $o env]} { foreach {k v} [dict get $o env] { if {[string match ZIG_* $k]} { return 1 } } }
    return 0
}

# The next larger size of TYPE in its family (c7g.large -> c7g.xlarge),
# or "".
proc jcode::cloud::Bigger {type} {
    set sizes {nano micro small medium large xlarge 2xlarge 4xlarge}
    if {![regexp {^([^.]+)\.(.+)$} $type -> fam size]} { return "" }
    set i [lsearch -exact $sizes $size]
    if {$i < 0 || $i + 1 >= [llength $sizes]} { return "" }
    return $fam.[lindex $sizes $i+1]
}

proc jcode::cloud::Arch {type} {
    expr {[regexp {^[a-z]+[0-9]+g[a-z]*\.} $type] ? "aarch64" : "x86_64"}
}

proc jcode::cloud::LaunchIn {subnet type ud tags {market spot}} {
    variable conf
    variable disk
    set mo [expr {$market eq "spot" ? [list --instance-market-options {MarketType=spot,SpotOptions={SpotInstanceType=one-time,InstanceInterruptionBehavior=terminate}}] : {}}]
    set ami [expr {[Arch $type] eq "aarch64" ? "arm64" : "x86_64"}]
    set gb [expr {[info exists disk] && $disk ne "" ? $disk : [dict get $conf disk_gb]}]
    Fresh
    if {[Native]} {
        set id [jcode::aws::run [Pr] [Rg] [dict create image resolve:ssm:/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-$ami \
            type $type subnet $subnet profile_name jcode-worker disk $gb groups [dict get $conf security_group] market $market \
            user_data [jcode::u::slurp $ud] tags $tags]]
        return [jcode::u::jo Instances [jcode::u::ja [jcode::u::jo InstanceId [jcode::u::js $id]]]]
    }
    set r [Aws ec2 run-instances --image-id resolve:ssm:/aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-$ami \
            --block-device-mappings "DeviceName=/dev/xvda,Ebs={VolumeSize=$gb,VolumeType=gp3,DeleteOnTermination=true}" \
            --instance-type $type --count 1 --iam-instance-profile Name=jcode-worker \
            --subnet-id $subnet --security-group-ids [dict get $conf security_group] \
            {*}$mo --instance-initiated-shutdown-behavior terminate \
            --metadata-options HttpTokens=required,HttpPutResponseHopLimit=1,HttpEndpoint=enabled \
            --tag-specifications [TagSpec $tags] --user-data file://$ud]
    return $r
}

# The user data of an instance. It has no secret and names no job: the
# instance finds its prefix from the user id of its own session.
proc jcode::cloud::UserData {deadline {arch aarch64}} {
    variable conf
    set v [dict get $conf ztcl_version]
    set name ztcl-$v-$arch-linux-musl
    # ztcl_sha256: one SHA-256 (of the arm64 file), or a dict ARCH SHA.
    set sums [dict get $conf ztcl_sha256]
    set sha [expr {[llength $sums] == 1 ? ($arch eq "aarch64" ? $sums : "") : ([dict exists $sums $arch] ? [dict get $sums $arch] : "")}]
    if {$sha eq ""} { error "no ztcl_sha256 for $arch in `cloud` of config.json" }
    set min [expr {max(1, ($deadline - [clock seconds]) / 60)}]
    set path [join [lmap d [dict get $conf path] { string cat $d : }] ""]
    if {![regexp {^[A-Za-z0-9_./:-]*$} $path]} { error "a bad folder in `path`: [dict get $conf path]" }
    string map [list @PATH@ $path @MIN@ $min @V@ $v @NAME@ $name @SHA@ $sha @B@ [dict get $conf bucket] @R@ [dict get $conf region]] {#!/bin/bash
# jcode worker: one job, then the instance terminates.
shutdown -h +@MIN@
# /opt/jcode, not /root: the workers of a shared box run as users of
# their own, and read the runner and the source files here.
mkdir -p /opt/jcode && chmod 755 /opt/jcode && cd /opt/jcode
export HOME=/root AWS_REGION=@R@
echo "/opt/jcode/@NAME@/ztcl" > /opt/jcode/runner.txt
echo "@PATH@/opt/jcode/@NAME@:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" > /opt/jcode/path.txt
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
  --exec-env HOME=/root --exec-env PATH=@PATH@/opt/jcode/@NAME@:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin --exec-env AWS_REGION=@R@ \
  --tclsh /opt/jcode/src/main.tcl --home /root worker --store s3://@B@ --job "$P" --dir /opt/jcode/job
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
                deadline [dict get $m deadline] state running market spot]
        }
        return $out
    }
    # One call for all the jobs of a poll: the list stays for half a poll.
    variable instCache
    set ttl [expr {max(1000, [dict get $conf poll_ms] / 2)}]
    if {[info exists instCache] && [clock milliseconds] - [lindex $instCache 0] < $ttl} { return [lindex $instCache 1] }
    if {[Native]} {
        set out {}
        foreach i [jcode::aws::describe [Pr] [Rg] {tag:jcode 1 instance-state-name {pending running stopping shutting-down}}] {
            set t [dict get $i tags]
            lappend out [dict create id [dict get $i id] job [expr {[dict exists $t jcode:job] ? [dict get $t jcode:job] : ""}] \
                type [dict get $i type] deadline [expr {[dict exists $t jcode:deadline] ? [dict get $t jcode:deadline] : 0}] \
                state [dict get $i state] market [dict get $i market] launched [LaunchSec [dict get $i launched]] \
                name [expr {[dict exists $t Name] ? [dict get $t Name] : ""}] model [expr {[dict exists $t jcode:model] ? [dict get $t jcode:model] : ""}]]
        }
        set instCache [list [clock milliseconds] $out]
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
                state [dict get $i State Name] market [expr {[dict exists $i InstanceLifecycle] ? [dict get $i InstanceLifecycle] : "on-demand"}] \
                launched [LaunchSec [expr {[dict exists $i LaunchTime] ? [dict get $i LaunchTime] : ""}]] \
                name [expr {[dict exists $t Name] ? [dict get $t Name] : ""}] model [expr {[dict exists $t jcode:model] ? [dict get $t jcode:model] : ""}]]
        }
    }
    set instCache [list [clock milliseconds] $out]
    return $out
}

# The seconds of a LaunchTime of AWS (2026-12-03T23:41:27.000Z), or 0.
proc jcode::cloud::LaunchSec {t} {
    if {![regexp {^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d)} $t -> s]} { return 0 }
    clock scan $s -format %Y-%m-%dT%H:%M:%S -gmt 1
}

# Forgets the list of instances: after a launch or a termination.
proc jcode::cloud::Fresh {} { variable instCache; unset -nocomplain instCache }

# --- The mirror of the out keys -----------------------------------------
# The daemon reads the out keys of its running jobs (meta, transcript,
# beat, end) from one `aws s3 sync` of all the jobs at each poll, not
# with one call for each key and each job. The large files (bundles,
# archives, saves, the worker log) stay out of the mirror: a get reads
# them from the store.

proc jcode::cloud::MirrorDir {} { file join [Tmp] mirror }

# 1 when KEY comes from the mirror.
proc jcode::cloud::Mirrored {key} {
    if {![regexp {^jobs/[^/]+/out/} $key]} { return 0 }
    foreach pat {*.bundle *.tgz */save/* *worker.log} { if {[string match $pat $key]} { return 0 } }
    return 1
}

# Syncs the out keys of the running cloud jobs, at most once in half a
# poll.
proc jcode::cloud::Sync {} {
    variable conf
    variable syncAt
    set ttl [expr {max(1000, [dict get $conf poll_ms] / 2)}]
    if {[info exists syncAt] && [clock milliseconds] - $syncAt < $ttl} return
    set syncAt [clock milliseconds]
    set inc {}
    foreach id [jcode::agent::ids] {
        set m [jcode::agent::meta $id]
        if {[dict get $m job] eq "" || [dict get $m state] ni {running asks}} continue
        set p [lindex [split [dict get $m job] |] 0]
        lappend inc --include $p/out/*
    }
    if {![llength $inc]} return
    set dir [MirrorDir]
    file mkdir $dir
    if {[Native]} {
        # One list of each prefix; a get only for a key with a new ETag.
        variable etags
        foreach {- pat} $inc {
            set pre jobs/[string range $pat 0 end-1]
            foreach k [jcode::aws::ls [Pr] [Rg] [Bk [Store]] $pre] {
                lassign $k key etag
                if {![Mirrored $key]} continue
                if {[info exists etags($key)] && $etags($key) eq $etag} continue
                set f [file join $dir [string range $key 5 end]]
                file mkdir [file dirname $f]
                if {[jcode::aws::get [Pr] [Rg] [Bk [Store]] $key $f.part]} {
                    file rename -force $f.part $f
                    set etags($key) $etag
                }
            }
        }
        return
    }
    Run [list {*}[S3] s3 sync --only-show-errors --no-progress [Store]/jobs/ $dir/ --exclude * {*}$inc \
        --exclude *.bundle --exclude *.tgz --exclude */save/* --exclude *worker.log]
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
    Fresh
    if {[Native]} { return [jcode::aws::terminate [Pr] [Rg] $id] }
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
proc jcode::cloud::Usd {type seconds {market spot}} {
    variable conf
    set k [expr {$market eq "on-demand" ? "prices_on_demand" : "prices"}]
    set p [expr {[dict exists $conf $k $type] ? double([dict get $conf $k $type]) : 0.0}]
    format %.4f [expr {$p * $seconds / 3600.0}]
}

# Refuses a start past the count of instances or the USD of today.
# The vCPU of an instance type, from its size: a nano to a large has 2
# (a t4g up to large), an xlarge 4, and an Nxlarge 4N.
proc jcode::cloud::Vcpu {type} {
    set size [lindex [split $type .] 1]
    if {$size in {nano micro small medium large}} { return 2 }
    if {$size eq "xlarge"} { return 4 }
    if {[regexp {^([0-9]+)xlarge$} $size -> n]} { return [expr {4 * $n}] }
    if {$size eq "metal"} { return 192 }
    error "no vCPU count for the type $type"
}

# Empty when a Spot instance of TYPE fits in the Spot vCPU quota, else
# the reason. The quota is `spot_vcpu` of the config, or the Service
# Quota L-34B43A08 (read once for each daemon). The count is the vCPU of
# the running Spot instances of jcode: other Spot instances of the
# account also count against the quota, so keep `spot_vcpu` below it
# when there are some.
proc jcode::cloud::SpotRoom {type} {
    variable conf
    variable quota
    if {[dict get $conf driver] eq "fake"} { return "" }
    # With no quota or no list of instances, the launch goes on, and AWS
    # refuses it when the quota is full.
    if {[dict get $conf spot_vcpu] ne ""} {
        set quota [dict get $conf spot_vcpu]
    } elseif {![info exists quota]} {
        if {[Native]} {
            if {[catch {jcode::aws::quota [Pr] [Rg] ec2 L-34B43A08} v]} { return "" }
            set quota [expr {int($v)}]
        } else {
            if {[catch {jcode::u::parse [Aws service-quotas get-service-quota --service-code ec2 --quota-code L-34B43A08]} r]} { return "" }
            set quota [expr {int([dict get $r Quota Value])}]
        }
    }
    if {[catch {instances} all]} { return "" }
    set used 0
    foreach i $all { if {[dict get $i market] eq "spot"} { incr used [Vcpu [dict get $i type]] } }
    # spot_reserve vCPU stay free for the gate: its state folder sets 0.
    set free [expr {$quota - [dict get $conf spot_reserve]}]
    if {$used + [Vcpu $type] > $free} { return "the Spot quota is $quota vCPU ([dict get $conf spot_reserve] of them kept free), and jcode runs $used vCPU of Spot" }
    return ""
}

# 1 when the launch error E says that the job must wait for Spot room.
proc jcode::cloud::waitsForRoom {e} {
    # No Spot capacity of the types in each zone: AWS has room again later.
    expr {[string match "*Spot quota*" $e] || [string match "*Spot vCPU quota*" $e] || [string match "*max_instances*" $e]
        || [string match "no capacity for *" $e]}
}

# Starts the queued cloud agents, oldest first, while there is room. The
# daemon calls it after the end of each instance and each 60 s while a
# job waits.
proc jcode::cloud::Queue {} {
    variable conf
    variable queueTimer
    if {[info exists queueTimer]} { after cancel $queueTimer; unset queueTimer }
    set waiting 0
    foreach id [lsort -dictionary [jcode::agent::ids]] {
        if {[dict get [jcode::agent::meta $id] state] ne "queued"} continue
        if {[catch {jcode::agent::dequeue $id} ok]} { set ok 1; puts stderr "jcode: the queue: $ok" }
        if {!$ok} { set waiting 1; break }
    }
    if {$waiting} { set queueTimer [after [dict get $conf queue_ms] jcode::cloud::Queue] }
}

proc jcode::cloud::Limits {type {market spot}} {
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
            set usd [expr {$usd + [Usd [dict get $m instance_type] [expr {[dict get $m deadline] - [dict get $m launched]}] [dict get $m market]]}]
        }
    }
    # TYPE is a list: the cost of the dearest one counts.
    set next 0.0
    foreach t $type {
        foreach mk [expr {$market eq "spot-then-on-demand" ? {spot on-demand} : [list $market]}] {
            set next [expr {max($next, [Usd $t [dict get $conf limit_s] $mk])}]
        }
    }
    if {$usd + $next > [dict get $conf day_usd]} {
        error "the instances of today can cost [format %.2f [expr {$usd + $next}]] USD with this one, past `day_usd` [dict get $conf day_usd]"
    }
}

# The caches of a job: `cache` of the config, a dict NAME DIR. NAME is a
# .tgz below cache/ of the store; the worker unpacks it into DIR before
# the agent starts. A cache that is not in the store yet is skipped.
proc jcode::cloud::Caches {o} {
    variable conf
    set out {}
    dict for {name dir} [dict get $conf cache] {
        CheckCache $name $dir
        if {[Has [Store] cache/$name]} { lappend out [dict create name $name dir $dir] }
    }
    return $out
}

# The folders that a job saves as caches at its end: `save` of the
# options, a dict NAME DIR. The daemon copies each one to cache/.
proc jcode::cloud::Saves {o} {
    set out {}
    if {[dict exists $o save]} {
        dict for {name dir} [dict get $o save] {
            CheckCache $name $dir
            lappend out [dict create name $name dir $dir]
        }
    }
    return $out
}

# The folder of a cache on the instance. The fake driver keeps it below
# the folder of the worker, so a test writes no path of this machine.
# Unpacks the cache file F into TO once for each box: the jobs of a
# shared box use the same folders, so the first job unpacks, and a lock
# makes the others wait. The folder is open to each user of the box.
proc jcode::cloud::CacheOnce {f to name} {
    file mkdir [file dirname $to]
    set mark [file join $to .jcode-$name]
    set lock $to.jcode-lock
    for {set i 0} {[catch {exec mkdir $lock 2>@1}]} {incr i} {
        if {$i > 600} { error "the cache $name: the lock $lock stays" }
        after 1000
    }
    try {
        if {[file exists $mark]} return
        file mkdir $to
        exec tar xzf $f -C $to 2>@1
        jcode::u::spit $mark ""
        catch {exec chmod -R a+rwX $to 2>@1}
    } finally { file delete $lock }
}

# The CPU % of the box since the last call, from /proc/stat: the time
# that is not idle and not iowait, for each core. "" at the first call.
proc jcode::cloud::CpuSample {} {
    variable cpuLast
    if {[catch {lrange [lindex [split [jcode::u::slurp /proc/stat] \n] 0] 1 8} v]} { return "" }
    set total 0
    foreach n $v { incr total $n }
    set idle [expr {[lindex $v 3] + [lindex $v 4]}]
    set pct ""
    if {[info exists cpuLast]} {
        lassign $cpuLast t0 i0
        if {$total > $t0} { set pct [expr {round(100.0 * (($total - $t0) - ($idle - $i0)) / ($total - $t0))}] }
    }
    set cpuLast [list $total $idle]
    return $pct
}

# Puts out/cpu.json of the box P: the average and the last CPU %.
proc jcode::cloud::CpuPut {store p dir samples} {
    if {![llength $samples]} return
    set avg [expr {round([tcl::mathop::+ {*}$samples] / double([llength $samples]))}]
    jcode::u::spit $dir/cpu.json [jcode::u::jo avg [jcode::u::jn $avg] last [jcode::u::jn [lindex $samples end]] n [jcode::u::jn [llength $samples]]]
    catch {put $store jobs/$p/out/cpu.json $dir/cpu.json}
}

# The worker of a shared box P: starts a worker for each new id of
# in/jobs.txt, each as a user of its own with a folder of its own, and
# puts the CPU % of the box each 30 s. The daemon ends the box when its
# last job ends.
proc jcode::cloud::Pool {store p dir} {
    variable srcDir
    set started {}
    set samples {}
    set last 0
    CpuSample
    while 1 {
        if {![catch {get $store jobs/$p/in/jobs.txt $dir/jobs.txt} ok] && $ok} {
            foreach j [split [string trim [jcode::u::slurp $dir/jobs.txt]] \n] {
                if {$j in $started || ![regexp {^[a-z][a-z0-9]{0,15}$} $j]} continue
                lappend started $j
                if {[catch {SubWorker $store $p $j $dir} e]} { puts stderr "jcode pool: $j: $e" }
            }
        }
        if {[clock seconds] - $last >= 30} {
            set last [clock seconds]
            set pct [CpuSample]
            if {$pct ne ""} { lappend samples $pct; CpuPut $store $p $dir $samples }
        }
        after 5000
    }
}

# Starts the worker of the job J of the box P, in DIR/J. On an instance
# it runs as the user jcode-J; the fake driver runs it as this user.
proc jcode::cloud::SubWorker {store p j dir} {
    variable srcDir
    set jd [file join $dir $j]
    file mkdir $jd
    # The PATH of the jobs, from the user data of the box.
    set path /usr/local/bin:/usr/bin:/bin
    if {[file exists /opt/jcode/path.txt]} { set path [string trim [jcode::u::slurp /opt/jcode/path.txt]] }
    set home [file join $dir $j-home]
    set pre {}
    if {![string match fake:* $store]} {
        set u jcode-$j
        exec useradd -M -d $home -s /bin/sh $u 2>@1
        file mkdir $home
        exec chown -R $u $jd $home 2>@1
        set pre [list runuser -u $u --]
    } else { file mkdir $home }
    # The runner: the program of this worker (main.tcl --runner), or the
    # ztcl of the box.
    set run [expr {$::jcode::daemon::runner ne "" ? $::jcode::daemon::runner : [info nameofexecutable]}]
    if {$run eq "" && [file exists /opt/jcode/runner.txt]} { set run [string trim [jcode::u::slurp /opt/jcode/runner.txt]] }
    if {$run eq ""} { error "no ztcl runner for the workers of the box" }
    set cmd [list {*}$pre $run --allow file,channels,exec,socket,clock,event,thread,meter --net any \
        --exec-env HOME=$home --exec-env PATH=$path \
        --exec-env AWS_REGION=$::jcode::provider::region \
        --tclsh [file join $srcDir main.tcl] --home $home worker --store $store --job $p|$j --dir $jd]
    exec {*}$cmd >& [file join $dir $j.log] &
}

proc jcode::cloud::CacheDir {store dir path} {
    if {[string match fake:* $store]} { return [file join $dir root [string trimleft $path /]] }
    return $path
}

# 1 when KEY is in the store.
proc jcode::cloud::Has {store key} {
    if {[string match fake:* $store]} { return [file exists [file join [string range $store 5 end] $key]] }
    expr {![catch {Run [list {*}[S3] s3api head-object --bucket [string range $store 5 end] --key $key]}]}
}

proc jcode::cloud::CheckCache {name dir} {
    if {![regexp {^[A-Za-z0-9_.-]+\.tgz$} $name]} { error "a bad cache name \"$name\": use NAME.tgz" }
    if {![regexp {^/[A-Za-z0-9_./-]+$} $dir] || [string match *..* $dir]} { error "a bad cache folder \"$dir\": use a full path" }
}

# Copies a key of the store to another key, inside the store.
proc jcode::cloud::copy {store from to} {
    if {[string match fake:* $store]} {
        set root [string range $store 5 end]
        if {![file exists [file join $root $from]]} { error "no cache $from in the store" }
        file mkdir [file dirname [file join $root $to]]
        file copy -force [file join $root $from] [file join $root $to]
        return
    }
    if {[Native]} { return [jcode::aws::copy [Pr] [Rg] [Bk $store] $from $to] }
    Run [list {*}[S3] s3 cp --only-show-errors --copy-props none $store/$from $store/$to]
}

# Starts the instance of the agent ID with the options O, and puts the
# job below its prefix. Gives a dict: job (the prefix), instance,
# instance_type, launched, deadline, base.
proc jcode::cloud::begin {id o} {
    variable conf
    variable src
    variable disk
    variable market
    set o [dict merge {model "" brief "" run off max_turns 0 max_tokens 0 max_out 0 idle_timeout 0 exec_timeout 0
        command "" script "" result "" limit_s "" disk_gb "" market ""} $o]
    set market [expr {[dict get $o market] ne "" ? [dict get $o market] : [dict get $conf market]}]
    if {$market ni {spot on-demand spot-then-on-demand}} { error "a bad market \"$market\": use spot, on-demand, or spot-then-on-demand" }
    # An on-demand instance costs about 3 times a Spot one: a job asks for
    # it each time, also when the config names it.
    if {$market ne "spot" && !([dict exists $o yes_on_demand] && [string is true -strict [dict get $o yes_on_demand]])} {
        error "the market $market needs --yes-on-demand: an on-demand instance costs about 3 times a Spot one"
    }
    set cmd [dict get $o command]
    set disk [dict get $o disk_gb]
    if {$disk ne "" && (![string is integer -strict $disk] || $disk < 8 || $disk > 2000)} { error "a bad disk size: $disk (8 to 2000 GB)" }
    set limit [expr {[dict get $o limit_s] ne "" ? [dict get $o limit_s] : [dict get $conf limit_s]}]
    if {![string is integer -strict $limit] || $limit < 300 || $limit > 39600} { error "a bad time limit: $limit (300 to 39600 s)" }
    set dir [dict get $o dir]
    if {[catch {exec git -C $dir rev-parse HEAD} base]} { error "the level cloud needs a git repository with a commit: $dir" }
    set base [string trim $base]
    if {[string trim [exec git -C $dir status --porcelain]] ne ""} {
        error "the work folder has changes that are not committed: commit or stash them; the instance gets only the commits"
    }
    # The commits of the agent carry the git identity of the work folder.
    foreach k {name email} {
        if {$cmd ne ""} { set who($k) ""; continue }
        if {[catch {exec git -C $dir config user.$k} who($k)] || [string trim $who($k)] eq ""} {
            error "the work folder has no git user.$k: set user.name and user.email (git config) before a cloud job"
        }
        set who($k) [string trim $who($k)]
    }
    variable rules
    set brief [expr {$cmd eq "" ? "[string trimright [dict get $o brief]]\n\n$rules" : ""}]
    set type [expr {[dict exists $o instance_type] && [dict get $o instance_type] ne "" ? [dict get $o instance_type] : [dict get $conf instance_type]}]
    foreach t $type { if {![regexp {^[a-z0-9]+\.[a-z0-9]+$} $t]} { error "a bad instance type \"$t\"" } }
    if {![llength $type]} { error "no instance type" }
    # A compile job: no type with less than 8 GB.
    if {[Compiles $o]} {
        set big [lmap t $type { expr {[Mem $t] >= 8 ? $t : [continue]} }]
        if {![llength $big]} {
            foreach t $type { set b $t; while {$b ne "" && [Mem $b] < 8} { set b [Bigger $b] }; if {$b ne "" && $b ni $big} { lappend big $b } }
        }
        set type $big
    }
    set warm [expr {[dict exists $o warm_box] ? [dict get $o warm_box] : ""}]
    # A warm box is an instance that runs already: no new instance counts.
    if {$warm eq ""} { Limits $type $market }
    set tmp [file join [Tmp] job-[pid]-[incr ::jcode::cloud::seq]]
    file mkdir $tmp/src/lib
    set deadline [expr {[clock seconds] + $limit}]
    set pack [expr {[dict exists $o pack] && [dict get $o pack] ne "" ? [dict get $o pack] : [dict get $conf pack]}]
    if {![string is integer -strict $pack] || $pack < 1 || $pack > 32} { error "a bad pack: $pack (1 to 32 jobs on a box)" }
    set box ""
    if {$warm ne ""} { set deadline [dict get $warm deadline] }
    if {$pack > 1 && $warm eq ""} {
        set box [FindBox $type $pack $limit]
        if {$box ne ""} { set deadline [dict get $box deadline] }
    }
    try {
        # The job first: a failure here starts no instance.
        # A restart carries the branch of the earlier run, with its WIP commit.
        if {[dict exists $o start] && [dict get $o start] ne ""} {
            exec git -C $dir bundle create $tmp/repo.bundle HEAD refs/heads/jcode/$id 2>@1
        } else {
            exec git -C $dir bundle create $tmp/repo.bundle HEAD 2>@1
        }
        file copy [file join $src main.tcl] $tmp/src/main.tcl
        foreach f [glob -directory [file join $src lib] *.tcl] { file copy $f $tmp/src/lib/[file tail $f] }
        exec tar czf $tmp/src.tgz -C $tmp/src main.tcl lib 2>@1
        jcode::u::spit $tmp/job.json [jcode::u::jo id [jcode::u::js $id] model [jcode::u::js [dict get $o model]] \
            brief [jcode::u::js $brief] user_name [jcode::u::js $who(name)] user_email [jcode::u::js $who(email)] run [jcode::u::js [dict get $o run]] base [jcode::u::js $base] \
            region [jcode::u::js [dict get $conf region]] max_turns [jcode::u::jn [dict get $o max_turns]] \
            max_tokens [jcode::u::jn [dict get $o max_tokens]] max_out [jcode::u::jn [dict get $o max_out]] \
            idle_timeout [jcode::u::jn [dict get $o idle_timeout]] exec_timeout [jcode::u::jn [dict get $o exec_timeout]] \
            env [ztcl::json object {*}[concat {*}[lmap {k v} [expr {[dict exists $o env] ? [dict get $o env] : {}}] { list $k [jcode::u::js $v] }]]] \
            answer_s [jcode::u::jn [dict get $conf answer_s]] deadline [jcode::u::jn $deadline] \
            command [jcode::u::js $cmd] result [jcode::u::js [dict get $o result]] \
            warm_s [jcode::u::jn [expr {$cmd ne "" ? [dict get $conf warm_s] : 0}]] \
            start [jcode::u::js [expr {[dict exists $o start] ? [dict get $o start] : ""}]] \
            max_usd [jcode::u::js [expr {[dict exists $o max_usd] ? [dict get $o max_usd] : ""}]] \
            price [ztcl::json object {*}[concat {*}[lmap {k v} [expr {[dict exists $o price] ? [dict get $o price] : {}}] { list $k [jcode::u::jn $v] }]]] \
            cache [jcode::u::jl [lmap c [Caches $o] { jcode::u::jo name [jcode::u::js [dict get $c name]] dir [jcode::u::js [dict get $c dir]] }]] \
            save [jcode::u::jl [lmap c [Saves $o] { jcode::u::jo name [jcode::u::js [dict get $c name]] dir [jcode::u::js [dict get $c dir]] }]]] 0o600
        if {$warm ne ""} {
            set inst [dict create id [dict get $warm id] prefix [dict get $warm prefix] type [dict get $warm type] market [dict get $warm market]]
            set disk ""; set market ""
        } elseif {$box ne ""} {
            set inst [dict create id [dict get $box id] prefix [dict get $box prefix] type [dict get $box type] market [dict get $box market]]
            set disk ""; set market ""
        } else {
            variable labels [Labels $id $o $dir]
            try { set inst [Launch $type $deadline] } finally { set disk ""; set market ""; unset -nocomplain labels }
        }
        set type [dict get $inst type]
        set job [expr {$warm ne "" ? "[dict get $inst prefix]|w[dict get $warm seq]" : $pack > 1 ? "[dict get $inst prefix]|$id" : [dict get $inst prefix]}]
        set p [Key $job in]
        set store [Store]
        put $store $p/job.json $tmp/job.json
        put $store $p/repo.bundle $tmp/repo.bundle
        if {[dict get $o script] ne ""} { put $store $p/job.sh [dict get $o script] }
        # A cache goes in by a copy inside the store: the worker reads
        # only the keys of its own job.
        foreach c [Caches $o] { copy $store cache/[dict get $c name] $p/cache/[dict get $c name] }
        putText $store $p/inbox.jsonl ""
        putText $store $p/control.json [Control 0 0]
        # The worker waits for src.tgz, so it goes last.
        put $store $p/src.tgz $tmp/src.tgz
        # A warm box reads the name of its next job in in/next.txt.
        if {$warm ne ""} { putText $store jobs/[dict get $inst prefix]/in/next.txt w[dict get $warm seq] }
        if {$pack > 1} {
            BoxAdd $inst $id $pack $deadline
            # The worker of a new box waits for src.tgz of the box.
            if {$box eq ""} { put $store jobs/[dict get $inst prefix]/in/src.tgz $tmp/src.tgz }
        }
    } finally {
        file delete -force $tmp
    }
    dict create job $job instance [dict get $inst id] instance_type $type \
        market [expr {[dict exists $inst market] ? [dict get $inst market] : "spot"}] launched [clock seconds] deadline $deadline base $base
}

# The keys of a job: JOB is the prefix P of its instance, or P|J for the
# job J on a shared box. DIR is in or out.
# The end of the job of the meta M on its instance: a job alone ends its
# instance; a job on a shared box ends it when it was the last job.
proc jcode::cloud::Release {m} {
    set job [dict get $m job]
    if {[string first | $job] >= 0} {
        if {![BoxRelease [dict get $m instance] [lindex [split $job |] 1]]} return
    }
    catch {terminate [dict get $m instance]}
}

# The average CPU % of the box of the meta M, from out/cpu.json of the
# box, or "".
proc jcode::cloud::BoxCpu {m} {
    set p [lindex [split [dict get $m job] |] 0]
    set f [file join [Tmp] [string map {: -} $p]-cpu.json]
    if {[catch {get [Store] jobs/$p/out/cpu.json $f} ok] || !$ok} { return "" }
    set c [jcode::u::parse [jcode::u::slurp $f]]
    file delete $f
    return [dict get $c avg]
}

proc jcode::cloud::Key {job dir} {
    if {[string first | $job] >= 0} {
        lassign [split $job |] p j
        return jobs/$p/$dir/$j
    }
    return jobs/$job/$dir
}

# --- Shared boxes -----------------------------------------------------
# A box runs up to `pack` jobs at once. The daemon keeps the boxes in
# boxes.json of its state folder: for each instance, its prefix, type,
# market, deadline, pack, and the ids of its running jobs. The box puts
# in/jobs.txt (the ids, one on each line) of its prefix; the worker of
# the box starts a worker for each new id, as a user of its own.

proc jcode::cloud::BoxFile {} { file join [Tmp] .. boxes.json }

proc jcode::cloud::Boxes {} {
    set f [BoxFile]
    if {![file exists $f]} { return {} }
    jcode::u::parse [jcode::u::slurp $f]
}

proc jcode::cloud::SaveBoxes {b} {
    jcode::u::spit [BoxFile] [ztcl::json object {*}[concat {*}[lmap {k v} $b {
        list $k [jcode::u::jo prefix [jcode::u::js [dict get $v prefix]] type [jcode::u::js [dict get $v type]] \
            market [jcode::u::js [dict get $v market]] deadline [jcode::u::jn [dict get $v deadline]] \
            pack [jcode::u::jn [dict get $v pack]] jobs [jcode::u::jl [lmap j [dict get $v jobs] { jcode::u::js $j }]] \
            all [jcode::u::jl [lmap j [dict get $v all] { jcode::u::js $j }]]]
    }]]] 0o600
}

# A box with a free place for a job of a type of TYPES that needs LIMIT
# seconds, or "".
proc jcode::cloud::FindBox {types pack limit} {
    set live [lmap i [instances] { dict get $i id }]
    dict for {id b} [Boxes] {
        if {$id ni $live} continue
        if {[dict get $b type] ni $types || [dict get $b pack] != $pack} continue
        if {[llength [dict get $b jobs]] >= $pack} continue
        # A job on a box ends at the deadline of the box: it needs half
        # of its own time limit there at least.
        if {[dict get $b deadline] - [clock seconds] < $limit / 2} continue
        return [dict replace $b id $id]
    }
    return ""
}

# Adds the job ID to the box INST, and puts the list of the box.
proc jcode::cloud::BoxAdd {inst id pack deadline} {
    set b [Boxes]
    set i [dict get $inst id]
    if {![dict exists $b $i]} {
        dict set b $i [dict create prefix [dict get $inst prefix] type [dict get $inst type] \
            market [expr {[dict exists $inst market] ? [dict get $inst market] : "spot"}] deadline $deadline pack $pack jobs {} all {}]
    }
    dict with b $i { lappend jobs $id; lappend all $id }
    SaveBoxes $b
    putText [Store] jobs/[dict get $inst prefix]/in/jobs.txt [join [dict get $b $i all] \n]
}

# Removes the job ID from its box. Gives 1 when the box has no job left.
proc jcode::cloud::BoxRelease {inst id} {
    set b [Boxes]
    if {![dict exists $b $inst]} { return 1 }
    dict with b $inst { set jobs [lsearch -all -inline -not -exact $jobs $id] }
    set empty [expr {[llength [dict get $b $inst jobs]] == 0}]
    if {$empty} { dict unset b $inst }
    SaveBoxes $b
    return $empty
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
        jcode::agent::Log $id error "cloud: [jcode::u::line [Redact $e] 300]"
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
    if {![string match fake:* [Store]]} { Sync }
    set m [jcode::agent::meta $id]
    set p [Key [dict get $m job] out]
    set store [Store]
    set adir [jcode::agent::Dir $id]
    set tag [string map {: -} [dict get $m job]]
    # The end first: the meta and the transcript after it are the last.
    set end [file join [Tmp] $tag-end]
    set ended [get $store $p/end $end]
    file delete $end
    set tmp [file join [Tmp] $tag-meta.json]
    if {[get $store $p/meta.json $tmp]} {
        set r [jcode::u::parse [jcode::u::slurp $tmp]]
        file delete $tmp
        set tf [file join [Tmp] $tag-transcript.jsonl]
        if {[get $store $p/transcript.jsonl $tf]} {
            set entries {}
            foreach line [split [jcode::u::slurp $tf] \n] {
                if {$line ne ""} { lappend entries [jcode::u::parse $line] }
            }
            file delete $tf
            jcode::agent::mirror $id $entries
        }
        # The stop of an interrupted job is not its end: it starts again.
        if {[dict exists $r state] && [dict get $r state] eq "stopped"} {
            set it [file join [Tmp] $tag-int]
            if {[get $store $p/interrupted $it]} { dict unset r state; dict unset r reason }
            file delete $it
        }
        jcode::agent::remote $id $r
    }
    # The heartbeat of the worker: each 30 s while the job runs.
    set bf [file join [Tmp] $tag-beat]
    if {[get $store $p/beat $bf]} {
        set beat [string trim [jcode::u::slurp $bf]]
        file delete $bf
        variable Beat
        if {[string is integer -strict $beat]} {
            set late [expr {[clock seconds] - $beat}]
            if {$late > 180 && [clock seconds] - [dict get $m launched] > 300 && ![info exists Beat($id)]} {
                set Beat($id) 1
                # A dead worker (most often out of memory): the box ends,
                # and the job starts again once, on a larger type.
                jcode::agent::Log $id note "cloud: no heartbeat of the worker for $late s"
                set log [file join [Tmp] $tag-worker.log]
                if {![catch {get $store $p/oom $log} got] && $got} {
                    jcode::agent::Log $id note "cloud: the kernel killed a process for lack of memory: [jcode::u::line [jcode::u::slurp $log] 300]"
                }
                file delete $log
                set bigger [Bigger [dict get $m instance_type]]
                set usd [Usd [dict get $m instance_type] [expr {[clock seconds] - [dict get $m launched]}] [dict get $m market]]
                Release $m
                if {[dict get $m restarts] < 2 && $bigger ne ""} {
                    jcode::agent::restart $id "" $usd dead $bigger
                } else {
                    jcode::agent::cloudEnd $id failed "the worker sent no heartbeat for $late s; jcode ended the instance" $usd
                }
                unset -nocomplain Beat($id)
                return 0
            } elseif {$late <= 180} { unset -nocomplain Beat($id) }
        }
    }
    if {$ended} {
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
            jcode::agent::cloudEnd $id failed $why [Usd [dict get $m instance_type] [expr {[clock seconds] - [dict get $m launched]}] [dict get $m market]]
            return 0
        }
    }
    return 1
}

# The end of a job: the commits as the branch jcode/ID, the cost of the
# instance, and its termination. The bucket deletes the job after 1 day.
proc jcode::cloud::Finish {id} {
    variable Finished
    set m [jcode::agent::meta $id]
    # Once for each job: a second poll of an ended job does nothing.
    if {[info exists Finished([dict get $m job])]} return
    set Finished([dict get $m job]) 1
    set t [file join [Tmp] [string map {: -} [dict get $m job]]-int]
    set interrupted [get [Store] [Key [dict get $m job] out]/interrupted $t]
    file delete $t
    set b [file join [Tmp] [string map {: -} [dict get $m job]].bundle]
    set note ""
    if {[get [Store] [Key [dict get $m job] out]/result.bundle $b]} {
        if {[catch {exec git -C [dict get $m dir] fetch --quiet $b +HEAD:refs/heads/jcode/$id 2>@1} e]} {
            set note "the result bundle did not fetch: [jcode::u::line $e 200]"
        } else {
            set note "the commits of the agent are on the branch jcode/$id"
        }
        file delete $b
    } else {
        set note "the agent made no change"
    }
    foreach name [dict get $m saves] {
        if {[catch {copy [Store] [Key [dict get $m job] out]/save/$name cache/$name} e]} {
            append note "; the cache $name was not saved: [jcode::u::line $e 160]"
        } else {
            append note "; saved the cache $name"
        }
    }
    set t [file join [Tmp] [string map {: -} [dict get $m job]]-timing.json]
    if {[get [Store] [Key [dict get $m job] out]/timing.json $t]} {
        set tm [jcode::u::parse [jcode::u::slurp $t]]
        file delete $t
        append note "; the agent started [expr {[dict get $tm ready] - [dict get $m launched]}] s after the launch (the worker [dict get $tm setup_s] s, the caches [dict get $tm cache_s] s)"
    }
    set cpu [BoxCpu $m]
    if {$cpu ne ""} { append note "; the box averaged $cpu% CPU" }
    Release $m
    set secs [expr {[clock seconds] - [dict get $m launched]}]
    if {$interrupted && [string match "*on the branch*" $note]} {
        set start [string trim [exec git -C [dict get $m dir] rev-parse refs/heads/jcode/$id]]
        jcode::agent::restart $id $start [Usd [dict get $m instance_type] $secs [dict get $m market]]
        return
    }
    # A Spot interruption before any change: the job starts again from
    # its base, at most twice.
    if {$interrupted && [dict get $m restarts] < 2} {
        jcode::agent::restart $id "" [Usd [dict get $m instance_type] $secs [dict get $m market]] spotnew
        return
    }
    jcode::agent::cloudEnd $id "" "$note; the instance ran [expr {($secs + 59) / 60}] min" [Usd [dict get $m instance_type] $secs [dict get $m market]]
}

# send: the daemon keeps the messages in inbox.jsonl of the agent folder
# and puts the whole file; stop and interrupt: control.json.
proc jcode::cloud::message {id text from} {
    set m [jcode::agent::meta $id]
    set f [file join [jcode::agent::Dir $id] inbox.jsonl]
    jcode::u::appendLine $f [jcode::u::jo text [jcode::u::js $text] from [jcode::u::js $from]]
    put [Store] [Key [dict get $m job] in]/inbox.jsonl $f
}

proc jcode::cloud::control {id stop interrupts} {
    set m [jcode::agent::meta $id]
    putText [Store] [Key [dict get $m job] in]/control.json [Control $stop $interrupts]
}

# --- The worker on the instance ------------------------------------

# Runs the job of the prefix JOB of the store STORE in the folder DIR,
# then puts the result. JOB "auto" is the user id of the session (on an
# instance) or FAKEROLE:fake-PID (a fake instance). The agent runs at the
# level none: the instance is the sandbox.
proc jcode::cloud::worker {store job dir} {
    set ::jcode::cloud::onInstance 1
    set ::jcode::cloud::workerStart [clock milliseconds]
    if {$job eq "auto"} {
        set job [expr {[string match fake:* $store] ? "FAKEROLE:fake-[pid]" : [string trim [exec aws sts get-caller-identity --query UserId --output text]]}]
    }
    file mkdir $dir
    set p [Key $job in]
    # The daemon puts the job after the start of the instance.
    for {set i 0} {![get $store $p/src.tgz $dir/src.tgz]} {incr i} {
        if {$i > 300} { error "no job below jobs/$job after 10 min" }
        after 2000
    }
    # A shared box: the worker of the box starts a worker for each job.
    if {[string first | $job] < 0 && [get $store jobs/$job/in/jobs.txt $dir/jobs.txt]} {
        return [Pool $store $job $dir]
    }
    get $store $p/job.json $dir/job.json
    get $store $p/repo.bundle $dir/repo.bundle
    set j [jcode::u::parse [jcode::u::slurp $dir/job.json]]
    set t1 [clock milliseconds]
    foreach c [dict get $j cache] {
        CheckCache [dict get $c name] [dict get $c dir]
        set f [file join $dir [dict get $c name]]
        if {![get $store $p/cache/[dict get $c name] $f]} { error "no cache [dict get $c name] in the job" }
        set to [CacheDir $store $dir [dict get $c dir]]
        CacheOnce $f $to [dict get $c name]
        file delete $f
    }
    set cacheS [expr {([clock milliseconds] - $t1) / 1000.0}]
    set work [file join $dir work]
    file delete -force $work
    exec git clone --quiet $dir/repo.bundle $work 2>@1
    if {[dict exists $j command] && [dict get $j command] ne ""} {
        exec git -C $work checkout --quiet [dict get $j base] 2>@1
        CommandJob $store $job $dir $work $j $cacheS
        return [WarmWait $store $job $dir $j]
    }
    if {[dict get $j user_name] eq "" || [dict get $j user_email] eq ""} { error "the job has no git identity" }
    exec git -C $work config user.name [dict get $j user_name]
    exec git -C $work config user.email [dict get $j user_email]
    set from [expr {[dict exists $j start] && [dict get $j start] ne "" ? [dict get $j start] : [dict get $j base]}]
    exec git -C $work checkout --quiet -B jcode-work $from 2>@1
    set ::jcode::provider::region [dict get $j region]
    jcode::agent::init [file join $dir state]
    set id [jcode::agent::start [dict create model [dict get $j model] dir $work brief [dict get $j brief] level none \
        run [dict get $j run] max_turns [dict get $j max_turns] max_tokens [dict get $j max_tokens] \
        max_out [dict get $j max_out] idle_timeout 0 exec_timeout [dict get $j exec_timeout] \
        env [expr {[dict exists $j env] ? [dict get $j env] : {}}] \
        max_usd [expr {[dict exists $j max_usd] ? [dict get $j max_usd] : ""}] price [expr {[dict exists $j price] ? [dict get $j price] : {}}]]]
    # On the instance a command with no output is not stopped (a build or
    # a check is often silent): the worker puts a heartbeat, and the hard
    # limit of the command (exec_timeout) and of the instance stay.
    set setupS [expr {([clock milliseconds] - $::jcode::cloud::workerStart) / 1000.0}]
    jcode::u::spit $dir/timing.json [jcode::u::jo setup_s [jcode::u::jn [format %.1f $setupS]] cache_s [jcode::u::jn [format %.1f $cacheS]] ready [jcode::u::jn [clock seconds]]]
    put $store [Key $job out]/timing.json $dir/timing.json
    variable W [dict create store $store job $job dir $dir id $id inbox 0 interrupts 0 stopped 0 interrupted 0 sent "" last running since [clock seconds] j $j beat 0]
    after 0 jcode::cloud::WorkTick
    vwait ::jcode::cloud::workDone
    Result
}

# --- Warm boxes -------------------------------------------------------
# With `warm_s` in the config, the box of a command job (jcode cloud run
# --name NAME) stays up for warm_s after its job, for the next job of the
# same name. The daemon keeps the warm boxes in warm.json of its state
# folder. A job that takes a warm box puts its keys below the prefix of
# the box as the job P|wN, and then in/next.txt with wN. The worker of
# the box deletes its job folder (the tree of the last job) and runs the
# job. With no next job in warm_s, the worker ends, and the box shuts
# down. A warm box still runs, so the vCPU quota and max_instances count it.

# On the box, after a command job: waits up to warm_s for the next job,
# and runs it. The job J has warm_s.
proc jcode::cloud::WarmWait {store job dir j} {
    set warm [expr {[dict exists $j warm_s] ? [dict get $j warm_s] : 0}]
    # An older ztcl parses a JSON number as a double, such as 30.0.
    if {![string is double -strict $warm] || $warm <= 0} return
    set warm [expr {int($warm)}]
    set base [lindex [split $job |] 0]
    set last [expr {[string first | $job] >= 0 ? [lindex [split $job |] 1] : ""}]
    set until [expr {[clock seconds] + $warm}]
    set f $dir.next
    while {[clock seconds] < $until} {
        if {![catch {get $store jobs/$base/in/next.txt $f} ok] && $ok} {
            set n [string trim [jcode::u::slurp $f]]
            file delete $f
            if {[regexp {^w[0-9]{1,6}$} $n] && $n ne $last} {
                # No tree of an earlier job stays for the next one.
                file delete -force $dir
                return [worker $store $base|$n $dir]
            }
        }
        after 5000
    }
}

proc jcode::cloud::WarmFile {} { file join [Tmp] .. warm.json }

# Runs SCRIPT with the lock of warm.json: the processes of `cloud run`
# of one state folder share it.
proc jcode::cloud::WarmLocked {script} {
    set lock [WarmFile].lock
    file mkdir $lock
    for {set i 0} {[catch {exec mkdir $lock/held 2>@1}]} {incr i} {
        if {$i > 100} { file delete -force $lock/held; break }
        after 100
    }
    try { uplevel 1 $script } finally { file delete -force $lock/held }
}

proc jcode::cloud::WarmRead {} {
    set f [WarmFile]
    if {![file exists $f]} { return {} }
    if {[catch {jcode::u::parse [jcode::u::slurp $f]} w]} { return {} }
    return $w
}

proc jcode::cloud::WarmSave {w} {
    jcode::u::spit [WarmFile] [ztcl::json object {*}[concat {*}[lmap {k v} $w {
        list $k [jcode::u::jo prefix [jcode::u::js [dict get $v prefix]] type [jcode::u::js [dict get $v type]] \
            market [jcode::u::js [dict get $v market]] deadline [jcode::u::jn [dict get $v deadline]] \
            name [jcode::u::js [dict get $v name]] free [jcode::u::jn [dict get $v free]] seq [jcode::u::jn [dict get $v seq]]]
    }]]] 0o600
}

# Takes the warm box of the job of the options O, or gives "": a box of
# the same name and a type of the job, free for less than warm_s less a
# margin (so it does not shut down under the job), that runs, with half the
# time limit of the job before its deadline. The box leaves warm.json.
proc jcode::cloud::WarmClaim {o} {
    variable conf
    set warm [dict get $conf warm_s]
    if {$warm <= 0 || ![dict exists $o name] || [dict get $o name] eq ""} { return "" }
    set types [expr {[dict exists $o instance_type] && [dict get $o instance_type] ne "" ? [dict get $o instance_type] : [dict get $conf instance_type]}]
    set limit [expr {[dict exists $o limit_s] && [dict get $o limit_s] ne "" ? [dict get $o limit_s] : [dict get $conf limit_s]}]
    set now [clock seconds]
    # The list of instances first: no catch or try spans a yield.
    set live [lmap i [instances] { dict get $i id }]
    WarmLocked {
        set w [WarmRead]
        set got ""
        dict for {id b} $w {
            if {$id ni $live || [dict get $b free] + $warm - min(90, $warm / 3) < $now} { dict unset w $id; continue }
            if {$got ne "" || [dict get $b name] ne [dict get $o name] || [dict get $b type] ni $types} continue
            if {[dict get $b deadline] - $now < $limit / 2} continue
            set got [dict replace $b id $id seq [expr {int([dict get $b seq]) + 1}]]
            dict unset w $id
        }
        WarmSave $w
    }
    return $got
}

# Puts the box of the job C (a dict of begin) in warm.json for the jobs
# of NAME.
proc jcode::cloud::WarmAdd {c name} {
    set inst [dict get $c instance]
    set job [dict get $c job]
    set prefix [lindex [split $job |] 0]
    set seq [expr {[regexp {\|w([0-9]+)$} $job -> n] ? $n : 0}]
    WarmLocked {
        set w [WarmRead]
        dict set w $inst [dict create prefix $prefix type [dict get $c instance_type] market [dict get $c market] \
            deadline [dict get $c deadline] name $name free [clock seconds] seq $seq]
        WarmSave $w
    }
}

# Each 2 s: read the inbox and the controls of the daemon, and put the
# transcript and the meta when they changed.
# 1 when the instance has the notice of a Spot interruption. IMDSv2: a
# token, then the key spot/instance-action, which exists only after the
# notice. The fake driver reads the file `interrupt` of the job folder.
proc jcode::cloud::SpotNotice {} {
    variable W
    variable spotCheck
    if {[string match fake:* [dict get $W store]]} { return [file exists [file join [dict get $W dir] interrupt]] }
    set now [clock seconds]
    if {[info exists spotCheck] && $now - $spotCheck < 5} { return 0 }
    set spotCheck $now
    if {[catch {
        set tok [exec curl -s -m 2 -X PUT -H "X-aws-ec2-metadata-token-ttl-seconds: 60" http://169.254.169.254/latest/api/token]
        exec curl -s -f -m 2 -H "X-aws-ec2-metadata-token: $tok" http://169.254.169.254/latest/meta-data/spot/instance-action
    }]} { return 0 }
    return 1
}

proc jcode::cloud::WorkTick {} {
    variable W
    set store [dict get $W store]
    set pin [Key [dict get $W job] in]
    set pout [Key [dict get $W job] out]
    set id [dict get $W id]
    set adir [jcode::agent::Dir $id]
    set dir [dict get $W dir]
    if {[catch {
        if {[get $store $pin/inbox.jsonl $dir/inbox.jsonl]} {
            set lines [lmap l [split [jcode::u::slurp $dir/inbox.jsonl] \n] { if {$l eq ""} continue; set l }]
            foreach l [lrange $lines [dict get $W inbox] end] {
                set msg [jcode::u::parse $l]
                catch {jcode::agent::send $id [dict get $msg text] [dict get $msg from]}
            }
            dict set W inbox [llength $lines]
        }
        if {[get $store $pin/control.json $dir/control.json]} {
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
        # The 2-minute notice of a Spot interruption: stop the agent, and
        # the result keeps its work as a WIP commit.
        if {![dict get $W stopped] && [SpotNotice]} {
            dict set W stopped 1
            dict set W interrupted 1
            putText $store $pout/interrupted [clock seconds]
            jcode::agent::stop $id
        }
        if {[clock seconds] - [dict get $W beat] >= 30} {
            jcode::u::spit $dir/beat [clock seconds]
            put $store $pout/beat $dir/beat
            dict set W beat [clock seconds]
            Oom $store $pout $id
        }
        set m [jcode::agent::meta $id]
        set sig [list [dict get $m seq] [dict get $m state] [dict get $m tokens]]
        if {$sig ne [dict get $W sent]} {
            put $store $pout/transcript.jsonl [file join $adir transcript.jsonl]
            put $store $pout/meta.json [file join $adir meta.json]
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
# The text of the commit of the work that the agent did not commit: it
# is marked WIP, and its body is a note of 5 lines on the state, so that
# a second run or a reviewer can go on.
proc jcode::cloud::WipText {id title} {
    set m [jcode::agent::meta $id]
    set last ""
    foreach e [jcode::agent::read $id 0] { if {[dict get $e kind] eq "tool"} { set last [dict get $e text] } }
    set report [dict get $m report]
    set lines [list "WIP: $title" "" \
        "State: [dict get $m state]: [dict get $m reason]" \
        "Turns: [dict get $m turns] of [dict get $m max_turns]; tokens: [dict get $m tokens]; model USD: [format %.4f [jcode::agent::Usd $m]]" \
        "Last tool call: [jcode::u::line $last 160]" \
        "Report: [expr {$report eq "" ? "none" : [jcode::u::line $report 200]}]" \
        "Next: read the diff of this commit and the transcript of the job, and go on from there."]
    join $lines \n
}

proc jcode::cloud::Result {} {
    variable W
    set store [dict get $W store]
    set p [Key [dict get $W job] out]
    set id [dict get $W id]
    set dir [dict get $W dir]
    set work [file join $dir work]
    set adir [jcode::agent::Dir $id]
    set base [dict get $W j base]
    catch {
        exec git -C $work add -A 2>@1
        # No generated file, no binary file, and no file over 5 MB goes
        # into the commit of the worker; a note names each one.
        foreach line [split [exec git -C $work diff --cached --numstat] \n] {
            if {$line eq ""} continue
            lassign [split $line \t] add del path
            set big [expr {[file isfile [file join $work $path]] && [file size [file join $work $path]] > 5 << 20}]
            if {($add eq "-" && $del eq "-") || $big || [regexp $::jcode::pr::generated $path]} {
                exec git -C $work rm --cached --quiet -- $path 2>@1
                jcode::agent::Log $id note "cloud: left out of the commit: $path"
            }
        }
        set first [lindex [split [dict get $W j brief] \n] 0]
        exec git -C $work commit --quiet -m [WipText $id [string range $first 0 60]] 2>@1
    }
    if {[string trim [exec git -C $work rev-list $base..HEAD]] ne ""} {
        exec git -C $work bundle create $dir/result.bundle $base..HEAD 2>@1
        put $store $p/result.bundle $dir/result.bundle
    }
    foreach c [dict get $W j save] {
        set from [CacheDir $store $dir [dict get $c dir]]
        if {[file isdirectory $from]} {
            set f [file join $dir [dict get $c name]]
            if {![catch {exec tar czf $f -C $from . 2>@1} e]} {
                put $store $p/save/[dict get $c name] $f
            } else { puts stderr "jcode worker: the cache [dict get $c name]: $e" }
        }
    }
    put $store $p/transcript.jsonl [file join $adir transcript.jsonl]
    put $store $p/meta.json [file join $adir meta.json]
    putText $store $p/end [clock seconds]
}
