# SPDX-License-Identifier: MIT
#
# The start of the program. lib/cli.tcl reads the command line. `serve`
# runs the daemon and its event loop; `tui` runs the terminal client;
# each other command is one call of the API of the daemon.

set here [file dirname [file normalize [info script]]]
foreach f {name util paths isolate tools sigv4 provider agent http daemon cbor sig webauthn web cli tui} {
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
set jcode::provider::home $home
if {[llength $argv] == 0 || [lindex $argv 0] in {help -h --help}} {
    puts [jcode::cli::usage]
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
        if {[catch {jcode::daemon::start [dict get $plan state] 127.0.0.1 $port} r]} { stop $r }
        lassign $r srv code
        puts "$::jcode::NAME [set ::jcode::VERSION]: http://localhost:$::jcode::daemon::port/ state [dict get $plan state]"
        if {$code ne ""} { puts "one-time code for the first passkey: $code" }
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
