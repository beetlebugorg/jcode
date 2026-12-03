# SPDX-License-Identifier: BSD-2-Clause
#
# The isolation of the tools of an agent: one interface, one backend for
# each level. The level applies to the run tool. The file tools always
# run in the daemon with the path check of paths.tcl.
#
#   none     The run tool is `exec` in the daemon: the command has the
#            full power of the user. Nothing is sandboxed.
#   process  The run tool runs in a thread of ztcl at the isolation level
#            `process`: on Linux, namespaces, Landlock, and a cgroup.
#            Only the work folder is writable. TCP needs the network
#            switch of the agent. The memory limit is the limit of one
#            thread of the daemon (`--thread-mem`), and the cgroup holds
#            each program of the command to it.
#   vm       The run tool runs in a new guest of `ztcl::vm` for each
#            call (`exec -isolation vm`), with the work folder shared in
#            at /mnt/share, the memory of `vmMemory` MB, and a network
#            only with the switch. The guest has the busybox of the image
#            and no other program; the shell gets a function for each
#            applet. A stop deletes the guest. The process ids of `pid` of
#            its channel are ids of the guest, so no kill goes to them.
#
# `check` tells if the host can give a level. `open` makes the handle of
# an agent, and `start` fails when the level is absent: no code falls
# back to a weaker level. `run` must run in a coroutine: it yields until
# the command ends, and gives {code CODE output TEXT}.

namespace eval harness::isolate {
    variable levels {none process vm}
    variable outMax 60000
    variable seq 0
    variable vmImage ztcl-guest
    variable vmMemory 512
    # A function for each applet of busybox, so a command can say `ls`.
    variable vmPre {for a in $(/bin/busybox --list | /bin/busybox grep '^[a-z][a-z0-9_]*$'); do eval "$a() { /bin/busybox $a \"\$@\"; }"; done; }
}

# The reason that LEVEL is absent on this host, or "" when it is there.
proc harness::isolate::check {level} {
    variable levels
    variable vmImage
    if {$level ni $levels} { return "no isolation level \"$level\": use one of [join $levels {, }]" }
    switch $level {
        none { return "" }
        process {
            if {[llength [info commands ::thread::create]] == 0} { return "the daemon has no capability thread" }
            if {[catch {
                set t [thread::create -joinable -isolation process -files host -caps {exec channels file} -write [list [file normalize /tmp]]]
                thread::send $t {exec /bin/sh -c true}
                thread::release $t
                thread::join $t
            } e]} { return "the host gives no process isolation: $e" }
            return ""
        }
        vm {
            if {[llength [info commands ::ztcl::vm]] == 0} { return "the daemon has no capability vm" }
            if {[catch {ztcl::vm image list} imgs]} { return "ztcl::vm gives no images: $imgs" }
            foreach i $imgs { if {[dict get $i name] eq $vmImage} { return "" } }
            return "no guest image \"$vmImage\" in the store of ztcl::vm: the owner installs it with `ztcl::vm image fetch`"
        }
    }
}

# Makes the handle of one agent. DIR is the normalized work folder, NET is
# 1 when the commands can reach the network, and MODE is `all` or a list
# of the first words that the run tool allows.
proc harness::isolate::open {level dir net mode} {
    set why [check $level]
    if {$why ne ""} { error $why }
    set h [dict create level $level dir $dir net $net mode $mode thread ""]
    if {$level eq "process"} {
        set caps {exec channels file}
        if {$net} { lappend caps socket }
        dict set h thread [thread::create -isolation process -files host -caps $caps -write [list $dir]]
    }
    return $h
}

proc harness::isolate::close {h} {
    if {[dict get $h thread] ne ""} { catch {thread::release [dict get $h thread]} }
}

# The argument list of the shell for COMMAND in DIR. With a list of
# allowed words, the command is words with no shell syntax, and its first
# word must be in the list.
proc harness::isolate::argv {h command dir} {
    variable vmPre
    set mode [dict get $h mode]
    set sh /bin/sh
    set pre ""
    if {[dict get $h level] eq "vm"} {
        set sh /bin/busybox
        set pre $vmPre
    }
    if {$mode eq "all"} {
        return [list {*}[expr {$sh eq "/bin/sh" ? "/bin/sh" : "/bin/busybox sh"}] -c "$pre cd -- \"\$1\" && eval \"\$2\"" sh $dir $command]
    }
    set words [regexp -all -inline {\S+} $command]
    if {[llength $words] == 0} { error "an empty command" }
    if {[lindex $words 0] ni $mode} {
        error "the run tool of this agent allows only: [join $mode { }]"
    }
    list {*}[expr {$sh eq "/bin/sh" ? "/bin/sh" : "/bin/busybox sh"}] -c "$pre cd -- \"\$1\" && shift && \"\$@\"" sh $dir {*}$words
}

# Runs COMMAND. Must run in a coroutine; it yields until the end. It
# gives an error as the code 126 and its text: no `catch` of ztcl may
# span a `yield` (see docs/dev/design.md), so this proc never throws.
proc harness::isolate::run {h command} {
    variable outMax
    set level [dict get $h level]
    set dir [expr {$level eq "vm" ? "/mnt/share" : [dict get $h dir]}]
    if {[catch {argv $h $command $dir} cmd]} {
        return [dict create code 126 output "error: $cmd"]
    }
    switch $level {
        none {
            set r [Pipe [list {*}$cmd < /dev/null 2>@1]]
        }
        process {
            set r [Thread [dict get $h thread] $cmd]
        }
        vm {
            variable vmMemory
            # The agent of the guest mounts the first share at /mnt/share;
            # another folder of the guest gives EBUSY in ztcl 1.0.0-beta.7.
            variable vmImage
            # One guest for each call, made here so that a stop can
            # delete it: the close of the channel does not end it.
            set opts [list -image $vmImage -memory $vmMemory -share [list [dict get $h dir] /mnt/share rw]]
            if {[dict get $h net]} { lappend opts -net nat }
            if {[catch {
                set vm [ztcl::vm create {*}$opts]
                ztcl::vm start $vm
            } e]} {
                return [dict create code 127 output "error: the guest did not start: $e"]
            }
            set r [Pipe [list -vm $vm {*}$cmd < /dev/null 2>@1] vm $vm]
            catch {ztcl::vm delete $vm}
        }
    }
    set out [dict get $r output]
    if {[string length $out] > $outMax} {
        set out "[string range $out 0 $outMax]\n... ([string length $out] characters; the rest is cut)"
    }
    dict set r output $out
    return $r
}

# Runs a pipeline of the host (or of a guest, with -isolation vm) with
# the output on a channel, and yields until its end.
proc harness::isolate::Pipe {cmd {kind host} {extra ""}} {
    if {[catch {::open |$cmd r} ch]} {
        return [dict create code 127 output "error: $ch"]
    }
    fconfigure $ch -blocking 0 -translation binary
    fileevent $ch readable [list [info coroutine]]
    set out ""
    harness::isolate::Running [list $kind $ch $extra]
    while 1 {
        yield
        append out [read $ch]
        if {[eof $ch]} break
    }
    fileevent $ch readable {}
    fconfigure $ch -blocking 1
    set code 0
    if {[catch {::close $ch} e o]} {
        set ec [dict get $o -errorcode]
        set code [expr {[lindex $ec 0] eq "CHILDSTATUS" ? [lindex $ec 2] : 1}]
        if {[lindex $ec 0] ni {CHILDSTATUS NONE}} { append out "\n$e" }
    }
    harness::isolate::Running ""
    dict create code $code output [encoding convertfrom utf-8 $out]
}

# Sends the command to the process thread and yields until its answer.
proc harness::isolate::Thread {t cmd} {
    variable seq
    set var ::harness::isolate::res[incr seq]
    set script [list apply {{cmd} {
        set code [catch {exec {*}$cmd < /dev/null 2>@1} out o]
        if {$code} {
            set ec [dict get $o -errorcode]
            set code [expr {[lindex $ec 0] eq "CHILDSTATUS" ? [lindex $ec 2] : 1}]
            if {[lindex $ec 0] eq "CHILDSTATUS"} { regsub {\nchild process exited abnormally$} $out "" out }
        }
        list $code $out
    }} $cmd]
    set co [info coroutine]
    trace add variable $var write [list apply {{co args} { after 0 [list $co] }} $co]
    if {[catch {thread::send -async $t $script $var} e]} {
        return [dict create code 127 output "error: $e"]
    }
    harness::isolate::Running [list thread $t]
    yield
    harness::isolate::Running ""
    set r [set $var]
    unset $var
    dict create code [lindex $r 0] output [lindex $r 1]
}

# Notes what the current coroutine waits on, so that a stop can end it.
proc harness::isolate::Running {what} {
    set ::harness::isolate::busy([info coroutine]) $what
}

# Ends the work that the coroutine CO waits on: the pipeline of a channel
# gets a kill, by its process ids. A process thread ends at the release
# of the handle.
proc harness::isolate::kill {co} {
    variable busy
    if {![info exists busy($co)] || $busy($co) eq ""} return
    lassign $busy($co) kind w extra
    switch $kind {
        host { foreach p [pid $w] { catch {exec kill -9 $p} } }
        sock { catch {::close $w} }
        vm {
            catch {ztcl::vm delete $extra}
            catch {fconfigure $w -blocking 0; ::close $w}
        }
    }
    unset busy($co)
}
