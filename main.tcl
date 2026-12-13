# SPDX-License-Identifier: MIT
#
# The start of the program. lib/cli.tcl reads the command line. `serve`
# runs the daemon and its event loop; `tui` runs the terminal client;
# each other command is one call of the API of the daemon.

set here [file dirname [file normalize [info script]]]
foreach f {name util paths isolate tools sigv4 awsapi provider agent http daemon cbor sig webauthn web cli tui chat cloud pr coord} {
    source [file join $here lib $f.tcl]
}

proc stop {text {code 1}} {
    puts stderr "$::jcode::NAME: $text"
    exit $code
}

# The home folder: the first two words from bin/jcode (a ztcl script reads
# no environment), else HOME of the program of `ztcl build`.
set home ""
if {[lindex $argv 0] eq "--home"} {
    set home [lindex $argv 1]
    set argv [lrange $argv 2 end]
} elseif {[info exists ::env(HOME)]} {
    set home $::env(HOME)
}
# The ztcl runner, from bin/jcode: the fake cloud starts its workers
# with it.
set runner [info nameofexecutable]
if {[lindex $argv 0] eq "--runner"} {
    set runner [lindex $argv 1]
    set argv [lrange $argv 2 end]
}
set jcode::provider::home $home
set jcode::daemon::src $here
set jcode::daemon::runner $runner
if {[lindex $argv 0] in {help -h --help}} {
    puts [jcode::cli::usage]
    exit 0
}

# The chat of a person: `jcode`, `jcode TEXT`, `jcode -c`, `jcode ls`,
# and `jcode config`. Each other first word is a command of the API.
set chatState ""
set plain 0
set words {}
for {set i 0} {$i < [llength $argv]} {incr i} {
    set w [lindex $argv $i]
    if {$w eq "--state"} { set chatState [lindex $argv [incr i]] } elseif {$w eq "--plain"} { set plain 1 } else { lappend words $w }
}
set first [lindex $words 0]
if {$first eq "worker"} {
    # The worker of the level cloud, on an instance (lib/cloud.tcl).
    set o [dict create --store "" --job auto --dir ""]
    foreach {k v} [lrange $words 1 end] {
        if {![dict exists $o $k]} { stop "worker: unknown option $k" 2 }
        dict set o $k $v
    }
    if {[catch {jcode::cloud::worker [dict get $o --store] [dict get $o --job] [dict get $o --dir]} e]} {
        puts stderr $::errorInfo
        stop $e
    }
    exit 0
}
if {$first eq "ping"} {
    # For bin/jcode: exit 0 when a daemon answers.
    if {$chatState eq ""} { set chatState [dict get [jcode::cli::parse {list} $home] state] }
    exit [catch {jcode::cli::call $chatState GET /api/agents}]
}
if {[llength $words] == 0 || $first in {-c --continue ls config}
        || ($first ni [jcode::cli::commands] && ![string match -* $first])} {
    if {$chatState eq ""} {
        if {[catch {dict get [jcode::cli::parse {list} $home] state} chatState]} { stop $chatState 2 }
    }
    set jcode::chat::state $chatState
    set code [catch {
        switch -- $first {
            ls { puts [jcode::chat::Ls [pwd]] }
            config { puts [jcode::chat::ConfigCmd $home [lrange $words 1 end]] }
            -c - --continue { jcode::chat::run $chatState $home continue "" $plain }
            default { jcode::chat::run $chatState $home new [join $words " "] $plain }
        }
    } e]
    if {$code} { stop $e }
    exit 0
}
if {[catch {jcode::cli::parse $argv $home} plan]} { stop $plan 2 }
foreach id [lrange [dict get $plan args] 0 0] {
    if {[dict get $plan cmd] in {send read wait stop tail ask interrupt cost diff} && ![regexp {^[a-z0-9]{1,16}$} $id]} { stop "bad agent id \"$id\"" 2 }
}

switch [dict get $plan cmd] {
    serve {
        set port [expr {[dict exists $plan port] ? [dict get $plan port] : 7717}]
        set bind [expr {[dict exists $plan bind] ? [dict get $plan bind] : "127.0.0.1"}]
        if {$bind ni {127.0.0.1 localhost}} {
            stop "this version binds only 127.0.0.1: a passkey on another host needs HTTPS, and the daemon has no TLS server" 2
        }
        set jcode::daemon::secretLogin [dict exists $plan secret-login]
        if {[catch {jcode::daemon::start [dict get $plan state] 127.0.0.1 $port} r]} {
            # With no --port, a port in use gives way to a free one: the
            # clients read the port from the state folder.
            if {[dict exists $plan port] || ![string match "*address already in use*" $r]
                    || [catch {jcode::daemon::start [dict get $plan state] 127.0.0.1 0} r]} { stop $r }
        }
        lassign $r srv code
        puts "$::jcode::NAME [set ::jcode::VERSION]: http://localhost:$::jcode::daemon::port/ state [dict get $plan state]"
        if {$code ne ""} { puts "one-time code for the first passkey: $code" }
        if {[jcode::web::secretOn]} { puts "the sign-in with a shared secret is on: the secret is in [jcode::web::SecretFile]" }
        flush stdout
        vwait forever
    }
    tui {
        if {[catch {jcode::tui::run [dict get $plan state]} e]} { stop $e }
    }
    gui {
        stop "start the window client through the launcher: bin/jcode gui" 2
    }
    default {
        set in ""
        if {[dict get $plan cmd] eq "send" && [lindex [dict get $plan args] 1] eq "-"} {
            fconfigure stdin -encoding utf-8
            set in [read stdin]
        }
        if {[catch {jcode::cli::run $plan $in} out]} { stop $out }
        if {$out ne ""} { puts $out }
    }
}
