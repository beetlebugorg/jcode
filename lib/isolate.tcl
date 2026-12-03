# SPDX-License-Identifier: MIT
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
#            and no other program, and a read-only root with no /bin/sh.
#            Each command first mounts a tmpfs on /bin with busybox and a
#            link for each applet, so `sh`, `#!/bin/sh`, and each applet
#            work in child processes too. A stop deletes the guest. The process ids of `pid` of
#            its channel are ids of the guest, so no kill goes to them.
#
# `check` tells if the host can give a level. `open` makes the handle of
# an agent, and `start` fails when the level is absent: no code falls
# back to a weaker level. `run` must run in a coroutine: it yields until
# the command ends, and gives {code CODE output TEXT}.

namespace eval jcode::isolate {
    variable levels {none process vm cloud}
    variable outMax 60000
    variable seq 0
    variable vmImage ztcl-guest
    variable vmMemory 512
    # setsid of util-linux: each command leads its own process group, so
    # a kill reaches its children. macOS has none: a kill there reaches
    # only the processes of the pipeline.
    variable setsid [expr {[file executable /usr/bin/setsid] ? "/usr/bin/setsid" : ""}]
    # The shell of a command on the host: /bin/sh, or on Windows the sh of
    # Git for Windows. With no shell, the run tool of the levels none and
    # process gives an error with the reason.
    variable sh ""
    foreach p {/bin/sh {C:/Program Files/Git/bin/sh.exe} {C:/Program Files/Git/usr/bin/sh.exe}} {
        if {$sh eq "" && ([file executable $p] || ($::tcl_platform(platform) eq "windows" && [file isfile $p]))} { set sh $p }
    }
    # The setup of a guest: /bin as a tmpfs with busybox and its applets.
    # The shell of the command is root in the guest.
    variable vmPre {{ B=/bin/busybox; $B mkdir -p /tmp/.bb && $B cp $B /tmp/.bb/busybox && $B mount -t tmpfs bin /bin && /tmp/.bb/busybox cp /tmp/.bb/busybox /bin/busybox && /bin/busybox --install -s /bin && /bin/busybox rm -rf /tmp/.bb; } || { echo "the setup of the guest failed"; exit 125; }; unset B;}
}

# The reason that LEVEL is absent on this host, or "" when it is there.
proc jcode::isolate::check {level} {
    variable levels
    variable vmImage
    if {$level ni $levels} { return "no isolation level \"$level\": use one of [join $levels {, }]" }
    switch $level {
        none { return "" }
        cloud { return [jcode::cloud::check] }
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
# Opens a handle. OPTS (all optional): write (more writable paths),
# env (a dict of variables for the commands), mem (the memory of the
# commands in bytes, for the level process), scratch (a folder of the
# state for the output of a command; the level process needs it to see
# the output while the command runs), idle (s with no output before a
# kill, 0 for none), and limit (s of one command, 0 for none).
proc jcode::isolate::open {level dir net mode {opts {}}} {
    variable seq
    set why [check $level]
    if {$why ne ""} { error $why }
    set o [dict merge {write {} env {} mem "" scratch "" idle 0 limit 0} $opts]
    set h [dict merge $o [dict create level $level dir $dir net $net mode $mode key h[incr seq]]]
    # A process thread gets no variable of the runner: HOME is the home
    # folder (git reads its config there). /tmp is not writable: TMPDIR
    # names a folder of the scratch folder.
    if {$level eq "process"} {
        set home $::jcode::provider::home
        if {$home ne "" && ![dict exists $h env HOME]} { dict set h env HOME $home }
        if {[dict get $h scratch] ne "" && ![dict exists $h env TMPDIR]} {
            set tmp [file join [dict get $h scratch] tmp]
            file mkdir $tmp
            dict set h env TMPDIR $tmp
        }
    }
    if {$level eq "process"} {
        variable T
        set T([dict get $h key]) [NewThread $h]
    }
    return $h
}

proc jcode::isolate::NewThread {h} {
    set caps {exec channels file}
    if {[dict get $h net]} { lappend caps socket }
    set write [list [dict get $h dir] {*}[dict get $h write]]
    if {[dict get $h scratch] ne ""} { lappend write [dict get $h scratch] }
    set mem {}
    if {[dict get $h mem] ne ""} {
        if {![MemOk]} { error "this ztcl has no -memory option of thread::create: a memory limit for one agent (--mem) needs a later build" }
        set mem [list -memory [dict get $h mem]]
    }
    thread::create -isolation process -files host -caps $caps -write $write {*}$mem
}

# 1 when thread::create has the option -memory (after ztcl 1.0.0-beta.7).
proc jcode::isolate::MemOk {} {
    variable memOk
    if {![info exists memOk]} {
        set memOk [expr {![catch {thread::release [thread::create -memory 100000000 {}]}]}]
    }
    return $memOk
}

proc jcode::isolate::close {h} {
    variable T
    set k [dict get $h key]
    if {[info exists T($k)]} {
        catch {thread::release $T($k)}
        unset T($k)
    }
}

proc jcode::isolate::argv {h command dir {marker sh}} {
    variable vmPre
    set mode [dict get $h mode]
    set guest [expr {[dict get $h level] eq "vm"}]
    set host $::jcode::isolate::sh
    if {!$guest && $host eq ""} { error "this host has no shell: install Git for Windows, which has sh" }
    set pre ""
    if {$guest} { set pre $vmPre }
    # On the host, each command is the leader of its own process group
    # (setsid), with a marker as $0, so that a stop or a timeout can find
    # it in /proc and kill the whole group. The variables of `env` go
    # first, as exports of the shell, so that no env program is needed.
    set lead {}
    if {!$guest} {
        variable setsid
        set lead [expr {$setsid eq "" ? {} : [list $setsid -w]}]
        lappend lead $host
        dict for {k v} [dict get $h env] {
            if {![regexp {^[A-Za-z_][A-Za-z0-9_]*$} $k]} { error "a bad variable name: $k" }
            append pre "export $k='[string map [list ' {'\''}] $v]'; "
        }
    } else {
        set lead {}
        if {[dict size [dict get $h env]] > 0} {
            lappend lead /bin/busybox env
            dict for {k v} [dict get $h env] { lappend lead $k=$v }
        }
        lappend lead /bin/busybox sh
    }
    if {$mode eq "all"} {
        # $0 is "sh", so a message of the shell names no marker.
        return [list {*}$lead -c "$pre cd -- \"\$2\" && shift 2 && eval \"\$1\"" sh $marker $dir $command]
    }
    set words [regexp -all -inline {\S+} $command]
    if {[llength $words] == 0} { error "an empty command" }
    if {[lindex $words 0] ni $mode} {
        error "the run tool of this agent allows only: [join $mode { }]"
    }
    list {*}$lead -c "$pre cd -- \"\$2\" && shift 2 && \"\$@\"" sh $marker $dir {*}$words
}

# Runs COMMAND. Must run in a coroutine; it yields until the end. It
# gives an error as the code 126 and its text: no `catch` of ztcl may
# span a `yield` (see docs/dev/design.md), so this proc never throws.
proc jcode::isolate::run {h command} {
    variable outMax
    variable seq
    set level [dict get $h level]
    set dir [expr {$level eq "vm" ? "/mnt/share" : [dict get $h dir]}]
    set marker jcode-run-[pid]-[incr seq]
    if {[catch {argv $h $command $dir $marker} cmd]} {
        return [dict create code 126 output "error: $cmd"]
    }
    switch $level {
        none {
            set r [Pipe [list {*}$cmd < /dev/null 2>@1] host $marker $h]
        }
        process {
            set r [Thread $h $cmd $marker]
        }
        vm {
            variable vmMemory
            # The agent of the guest mounts the first share at /mnt/share;
            # another folder of the guest gives EBUSY in ztcl 1.0.0-beta.7.
            variable vmImage
            # One guest for each call, made here so that a stop can
            # delete it: the close of the channel does not end it
            # (beetlebugorg/ztcl#1330).
            # --mem sets the memory of the guest, in MB.
            set mb $vmMemory
            if {[dict get $h mem] ne ""} { set mb [expr {max(64, [dict get $h mem] / 1048576)}] }
            set opts [list -image $vmImage -memory $mb -share [list [dict get $h dir] /mnt/share rw]]
            if {[dict get $h net]} { lappend opts -net nat }
            if {[catch {
                set vm [ztcl::vm create {*}$opts]
                ztcl::vm start $vm
            } e]} {
                return [dict create code 127 output "error: the guest did not start: $e"]
            }
            set r [Pipe [list -vm $vm {*}$cmd < /dev/null 2>@1] vm $vm $h]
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

# The state of the command of a coroutine: busy(CO) is {kind channel
# extra}, Seen(CO) the time of the last output, Start(CO) its start, and
# Why(CO) the reason of a kill. A watch runs each second.
proc jcode::isolate::Begin {kind w extra h} {
    variable Seen
    variable Start
    variable Why
    variable Watch
    set co [info coroutine]
    Running [list $kind $w $extra]
    set Seen($co) [clock milliseconds]
    set Start($co) $Seen($co)
    unset -nocomplain Why($co)
    set Watch($co) [after 1000 [list jcode::isolate::Watch $co [dict get $h idle] [dict get $h limit]]]
}

proc jcode::isolate::Done {} {
    variable Seen
    variable Start
    variable Watch
    variable Why
    set co [info coroutine]
    if {[info exists Watch($co)]} { after cancel $Watch($co) }
    unset -nocomplain Watch($co) Seen($co) Start($co)
    Running ""
    set why ""
    if {[info exists Why($co)]} { set why $Why($co); unset Why($co) }
    return $why
}

proc jcode::isolate::Watch {co idle limit} {
    variable Seen
    variable Start
    variable Watch
    variable busy
    if {![info exists Start($co)]} return
    lassign $busy($co) kind w
    if {$kind eq "file"} {
        # The output file of a process thread: a new size is new output.
        if {![catch {file size $w} n] && (![info exists ::jcode::isolate::Size($co)] || $n != $::jcode::isolate::Size($co))} {
            set ::jcode::isolate::Size($co) $n
            set Seen($co) [clock milliseconds]
        }
    }
    set now [clock milliseconds]
    if {$idle > 0 && $now - $Seen($co) > $idle * 1000} {
        kill $co "stopped: no output for $idle s (the idle timeout)"
        return
    }
    if {$limit > 0 && $now - $Start($co) > $limit * 1000} {
        kill $co "stopped: the command ran for $limit s (the time limit)"
        return
    }
    set Watch($co) [after 1000 [list jcode::isolate::Watch $co $idle $limit]]
}

# Runs a program of the daemon itself (the aws program, getent) with the
# output on a channel, and yields until its end, at most LIMIT seconds.
# A stop of the agent kills it by its process ids.
proc jcode::isolate::program {cmd {limit 600}} {
    Pipe $cmd prog "" [dict create idle 0 limit $limit]
}

# Runs a pipeline of the host (or of a guest, with -isolation vm) with
# the output on a channel, and yields until its end. KIND is host (a
# command of an agent, with the marker EXTRA), vm (the guest EXTRA), or
# prog (a program of the daemon). H has idle and limit.
proc jcode::isolate::Pipe {cmd kind extra h} {
    variable Seen
    if {[catch {::open |$cmd r} ch]} {
        return [dict create code 127 output "error: $ch"]
    }
    fconfigure $ch -blocking 0 -translation binary
    fileevent $ch readable [list [info coroutine]]
    set out ""
    Begin $kind $ch $extra $h
    set co [info coroutine]
    variable Gone
    while 1 {
        yield
        if {[info exists Gone($co)]} {
            unset Gone($co)
            catch {fconfigure $ch -blocking 0; ::close $ch}
            set why [Done]
            return [dict create code 137 output [jcode::u::utf8 [string trimleft "[string trimright $out \n]\n$why" \n]]]
        }
        set got [read $ch]
        if {$got ne ""} { set Seen($co) [clock milliseconds] }
        append out $got
        if {[eof $ch]} break
    }
    fileevent $ch readable {}
    fconfigure $ch -blocking 1
    set code 0
    if {[catch {::close $ch} e o]} {
        set ec [dict get $o -errorcode]
        set code [expr {[lindex $ec 0] eq "CHILDSTATUS" ? [lindex $ec 2] : 1}]
        set why0 [expr {[info exists ::jcode::isolate::Why([info coroutine])]}]
        if {[lindex $ec 0] ni {CHILDSTATUS NONE} && !$why0} { append out "\n$e" }
    }
    set why [Done]
    if {$why ne ""} { set out [string trimleft "[string trimright $out \n]\n$why" \n]; set code 137 }
    dict create code $code output [jcode::u::utf8 $out]
}

# Sends the command to the process thread and yields until its answer.
# The output goes to a file of the scratch folder, so that the watch sees
# it grow.
proc jcode::isolate::Thread {h cmd marker} {
    variable seq
    variable T
    set t $T([dict get $h key])
    set var ::jcode::isolate::res[incr seq]
    set out ""
    if {[dict get $h scratch] ne ""} { set out [file join [dict get $h scratch] $marker.out] }
    set script [list apply {{cmd out} {
        if {$out eq ""} {
            set code [catch {exec {*}$cmd < /dev/null 2>@1} text o]
        } else {
            set code [catch {exec {*}$cmd < /dev/null >& $out} text o]
            set f [open $out rb]
            set text [read $f]
            close $f
            file delete $out
        }
        if {$code} {
            set ec [dict get $o -errorcode]
            set code [expr {[lindex $ec 0] eq "CHILDSTATUS" ? [lindex $ec 2] : 1}]
            if {[lindex $ec 0] eq "CHILDSTATUS"} { regsub {\nchild process exited abnormally$} $text "" text }
        }
        list $code $text
    }} $cmd $out]
    set co [info coroutine]
    trace add variable $var write [list apply {{co args} { after 0 [list $co] }} $co]
    if {[catch {thread::send -async $t $script $var} e]} {
        return [dict create code 127 output "error: $e"]
    }
    Begin [expr {$out eq "" ? "thread" : "file"}] [expr {$out eq "" ? $marker : $out}] $marker $h
    yield
    set why [Done]
    unset -nocomplain ::jcode::isolate::Size($co)
    set r [set $var]
    unset $var
    set text [jcode::u::utf8 [lindex $r 1]]
    set code [lindex $r 0]
    if {$why ne ""} { set text [string trimleft "[string trimright $text \n]\n$why" \n]; set code 137 }
    dict create code $code output $text
}

# Notes what the current coroutine waits on, so that a stop can end it.
proc jcode::isolate::Running {what} {
    set ::jcode::isolate::busy([info coroutine]) $what
}

# Ends the work that the coroutine CO waits on, with WHY as the note of
# the tool result. A command of the host or of a process thread is found
# by its marker in /proc, and its process group gets SIGKILL: a process
# of a thread is in another PID namespace, but /proc of the host shows
# it with its host ids. The coroutine goes on when its channel or its
# thread answers.
proc jcode::isolate::kill {co {why ""}} {
    variable busy
    variable Why
    if {![info exists busy($co)] || $busy($co) eq ""} return
    lassign $busy($co) kind w extra
    if {$why ne ""} { set Why($co) $why }
    switch $kind {
        host - file - thread {
            set marker $extra
            foreach g [Groups $marker] { catch {exec kill -KILL -- -$g} }
            if {$kind eq "host"} { foreach p [pid $w] { KillPid $p } }
        }
        prog { foreach p [pid $w] { KillPid $p } }
        sock { catch {::close $w} }
        vm {
            # The end of the guest gives its channel no end of file:
            # mark the run, and wake the coroutine, which closes it.
            variable Gone
            set Gone($co) 1
            catch {ztcl::vm delete $extra}
            catch {fileevent $w readable {}}
            after 0 [list jcode::isolate::Wake $co $w]
        }
    }
}

# Ends the process PID: SIGKILL on Unix, and on Windows taskkill with
# its tree of child processes.
proc jcode::isolate::KillPid {p} {
    if {$::tcl_platform(platform) eq "windows"} {
        catch {exec taskkill /F /T /PID $p}
    } else {
        catch {exec kill -KILL $p}
    }
}

# Resumes the coroutine CO of a killed guest, or closes its channel W
# when the coroutine is gone.
proc jcode::isolate::Wake {co w} {
    if {[llength [info commands $co]]} { catch {$co}; return }
    variable Gone
    unset -nocomplain Gone($co)
    catch {fconfigure $w -blocking 0; ::close $w}
}

# The process groups of the processes whose command line has MARKER.
proc jcode::isolate::Groups {marker} {
    # Never the group of the daemon: with no setsid, a command stays in it.
    set own 0
    catch {
        set f [::open /proc/self/stat r]
        set st [::read $f]
        ::close $f
        set own [lindex [string range $st [expr {[string last ")" $st] + 2}] end] 2]
    }
    set out {}
    foreach d [glob -nocomplain -directory /proc -types d {[0-9]*}] {
        if {[catch {
            set f [::open $d/cmdline rb]
            set c [::read $f]
            ::close $f
        }]} continue
        if {[string first \0$marker\0 $c] < 0} continue
        if {[catch {
            set f [::open $d/stat r]
            set st [::read $f]
            ::close $f
        }]} continue
        # The fields after the name (in parentheses): state ppid pgrp.
        set rest [string range $st [expr {[string last ")" $st] + 2}] end]
        set g [lindex $rest 2]
        if {[string is integer -strict $g] && $g > 1 && $g != $own && $g ni $out} { lappend out $g }
    }
    return $out
}
