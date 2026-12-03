# SPDX-License-Identifier: BSD-2-Clause
#
# The terminal client: a line interface on plain terminal output. It
# uses the API of the command line (harness::cli::call). `ztcl::vt` keeps
# the state of a terminal for a program that emulates one; it does not
# draw on the terminal of the user, so this client prints lines.
#
# Commands: /list, /open ID, /stop, /help, /quit. Each other line goes
# to the open agent as a message. The client polls the daemon each
# second and prints the new entries of the open agent, one line each,
# with each control character of the agent text replaced.

namespace eval harness::tui {
    variable state ""
    variable open ""
    variable since 0
    variable last ""
    variable colors {brief 36 agent 32 tool 35 result 90 ask 33 user 34 error 31 state 31}
}

proc harness::tui::Say {text} {
    puts "\r$text"
    flush stdout
}

proc harness::tui::List {} {
    variable state
    set out {}
    foreach m [dict get [harness::cli::call $state GET /api/agents] agents] {
        lappend out [harness::cli::Short $m]
    }
    if {[llength $out] == 0} { return "no agent" }
    join $out \n
}

proc harness::tui::Poll {} {
    variable state
    variable open
    variable since
    variable colors
    variable last
    if {$open ne ""} {
        if {[catch {harness::cli::call $state GET /api/agents/$open/read?since=$since} r]} {
            Say "error: $r"
        } else {
            foreach e [dict get $r entries] {
                set k [dict get $e kind]
                set c [expr {[dict exists $colors $k] ? [dict get $colors $k] : 0}]
                Say "\033\[${c}m[dict get $e n] $k\033\[0m [harness::u::line [dict get $e text] 300]"
                set since [dict get $e n]
            }
            set m [harness::cli::call $state GET /api/agents/$open]
            set now [harness::cli::Short $m]
            if {$now ne $last} {
                Say "\033\[1m[harness::u::line $now 200]\033\[0m"
                set last $now
            }
        }
    }
    after 1000 harness::tui::Poll
}

proc harness::tui::Line {} {
    variable state
    variable open
    variable since
    variable last
    if {[gets stdin line] < 0} {
        if {[eof stdin]} { set ::harness::tui::done 1 }
        return
    }
    set line [string trim $line]
    if {$line eq ""} return
    if {[catch {
        switch -glob -- $line {
            /quit { set ::harness::tui::done 1 }
            /help { Say "/list  /open ID  /stop  /quit  (other text: a message to the open agent)" }
            /list { Say [List] }
            "/open *" {
                set id [string trim [string range $line 6 end]]
                if {![regexp {^[a-z0-9]{1,16}$} $id]} { error "bad agent id" }
                harness::cli::call $state GET /api/agents/$id
                set open $id
                set since 0
                set last ""
            }
            /stop {
                if {$open eq ""} { error "no open agent: /open ID" }
                Say [harness::cli::Short [harness::cli::call $state POST /api/agents/$open/stop]]
            }
            /* { error "unknown command: /help" }
            default {
                if {$open eq ""} { error "no open agent: /open ID" }
                harness::cli::call $state POST /api/agents/$open/send [harness::u::jo text [harness::u::js $line]]
            }
        }
    } e]} { Say "error: $e" }
}

proc harness::tui::run {stateDir} {
    variable state $stateDir
    Say "$::harness::NAME [set ::harness::VERSION]: /help for the commands"
    Say [List]
    fconfigure stdin -blocking 0 -encoding utf-8
    fileevent stdin readable harness::tui::Line
    after 0 harness::tui::Poll
    vwait ::harness::tui::done
}
