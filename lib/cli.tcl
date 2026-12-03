# SPDX-License-Identifier: BSD-2-Clause
#
# The command line. `parse` reads the words into a plan dict with no
# host access. The other commands are clients of the daemon: they read
# the port and the token of the state folder and call the HTTP API.
#
# The output is short for a coordinator that pays for each token: one
# line for each item. Text of an agent is data: it goes to the terminal
# with each control character replaced, and no code runs it.

namespace eval harness::cli {}

proc harness::cli::usage {} {
    string map [list NAME $::harness::NAME] {usage: NAME COMMAND ...
  NAME serve [--port N]                   run the daemon (127.0.0.1 only)
  NAME start --dir D --model M --brief FILE [--isolation none|process|vm] [--net]
        [--run off|all|WORD,WORD] [--max-turns N] [--max-tokens N] [--max-out N]
  NAME list                               the agents, one line each
  NAME send ID TEXT...                    a message to the agent (TEXT - reads stdin)
  NAME read ID [--since N] [--full]       the new transcript entries
  NAME wait ID [--timeout S]              wait until the agent needs input or ends
  NAME stop ID                            stop the agent
  NAME tui                                the terminal client
  NAME gui                                the window client (ztk)
Options of each command: --state DIR (the state folder).}
}

# Reads ARGV into a plan: a dict with cmd, state, and the options.
proc harness::cli::parse {argv home} {
    set plan [dict create cmd "" state "" home $home args {}]
    set flags {--port 1 --bind 1 --dir 1 --model 1 --brief 1 --isolation 1 --net 0 --run 1
        --max-turns 1 --max-tokens 1 --max-out 1 --since 1 --full 0 --timeout 1 --state 1 --home 1}
    set rest {}
    for {set i 0} {$i < [llength $argv]} {incr i} {
        set w [lindex $argv $i]
        if {[dict exists $flags $w]} {
            set k [string range $w 2 end]
            if {[dict get $flags $w]} {
                if {$i + 1 >= [llength $argv]} { error "$w needs a value" }
                dict set plan $k [lindex $argv [incr i]]
            } else {
                dict set plan $k 1
            }
        } elseif {[string match --* $w] && [dict get $plan cmd] ne "send"} {
            error "unknown option $w"
        } elseif {[dict get $plan cmd] eq ""} {
            dict set plan cmd $w
        } else {
            lappend rest $w
        }
    }
    dict set plan args $rest
    set cmd [dict get $plan cmd]
    set need {serve 0 start 0 list 0 send 2 read 1 wait 1 stop 1 tui 0 gui 0 help 0}
    if {![dict exists $need $cmd]} { error "unknown command \"$cmd\"\n[usage]" }
    if {[llength $rest] < [dict get $need $cmd]} { error [usage] }
    if {$cmd eq "start"} {
        foreach k {dir model brief} { if {![dict exists $plan $k]} { error "start needs --$k" } }
    }
    if {[dict get $plan state] eq ""} {
        if {[dict get $plan home] eq ""} { error "give --state DIR" }
        dict set plan state [file join [dict get $plan home] .local state $::harness::NAME]
    }
    return $plan
}

# The port and the token of the daemon of the state folder.
proc harness::cli::Link {state} {
    set pf [file join $state port]
    set tf [file join $state token]
    if {![file exists $pf] || ![file exists $tf]} { error "no daemon: start it with `$::harness::NAME serve`" }
    list [string trim [harness::u::slurp $pf]] [string trim [harness::u::slurp $tf]]
}

# Calls the API. Gives the parsed JSON of a reply 200, else an error.
proc harness::cli::call {state method path {body ""}} {
    lassign [Link $state] port token
    if {[catch {harness::http::request 127.0.0.1 $port $method $path [list Authorization "Bearer $token" Content-Type application/json] $body} r]} {
        error "no daemon on port $port: $r"
    }
    set v [expr {[ztcl::json valid [dict get $r body]] ? [harness::u::parse [dict get $r body]] : {}}]
    if {[dict get $r status] != 200} {
        set e [expr {[dict exists $v error] ? [dict get $v error] : [dict get $r body]}]
        error "[dict get $r status]: $e"
    }
    return $v
}

# The four token counts: input, output, cache read, cache write.
proc harness::cli::Tok {m} {
    set out {}
    foreach {k t} {in in out out cache_read cr cache_write cw} {
        lappend out $t[expr {[dict exists $m $k] ? [dict get $m $k] : 0}]
    }
    join $out " "
}

proc harness::cli::Short {m} {
    set s "[dict get $m id] [dict get $m state] [dict get $m level] turns [dict get $m turns]/[dict get $m max_turns] tokens [dict get $m tokens] ([Tok $m]) [dict get $m model] [dict get $m dir]"
    if {[dict get $m question] ne ""} {
        append s " | asks: [harness::u::line [dict get $m question] 200]"
    } elseif {[dict get $m reason] ne ""} {
        append s " | [harness::u::line [dict get $m reason] 120]"
    }
    return $s
}

proc harness::cli::Entry {e full} {
    if {$full} { return "[dict get $e n] [dict get $e kind]: [harness::u::text [dict get $e text]]" }
    return "[dict get $e n] [dict get $e kind]: [harness::u::line [dict get $e text] 160]"
}

# Runs a client command of the plan. Gives the text to print.
proc harness::cli::run {plan {stdin ""}} {
    set st [dict get $plan state]
    set a [dict get $plan args]
    switch [dict get $plan cmd] {
        start {
            set brief [harness::u::slurp [dict get $plan brief]]
            set body [list model [harness::u::js [dict get $plan model]] dir [harness::u::js [file normalize [dict get $plan dir]]] brief [harness::u::js $brief]]
            foreach {k key} {isolation level run run max-turns max_turns max-tokens max_tokens max-out max_out} {
                if {[dict exists $plan $k]} {
                    set v [dict get $plan $k]
                    if {$k eq "run" && $v ni {off all}} { set v [join [split $v ,] " "] }
                    lappend body $key [harness::u::js $v]
                }
            }
            if {[dict exists $plan net]} { lappend body net [harness::u::jb 1] }
            return [dict get [call $st POST /api/agents [harness::u::jo {*}$body]] id]
        }
        list {
            set out {}
            foreach m [dict get [call $st GET /api/agents] agents] { lappend out [Short $m] }
            return [join $out \n]
        }
        send {
            set id [lindex $a 0]
            set text [join [lrange $a 1 end] " "]
            if {$text eq "-"} { set text $stdin }
            return [Short [call $st POST /api/agents/$id/send [harness::u::jo text [harness::u::js $text]]]]
        }
        read {
            set id [lindex $a 0]
            set since [expr {[dict exists $plan since] ? [dict get $plan since] : 0}]
            set r [call $st GET /api/agents/$id/read?since=$since]
            set full [dict exists $plan full]
            return [join [lmap e [dict get $r entries] { Entry $e $full }] \n]
        }
        wait {
            set id [lindex $a 0]
            set limit [expr {[dict exists $plan timeout] ? [dict get $plan timeout] : 0}]
            set start [clock seconds]
            while 1 {
                set t 25
                if {$limit > 0} { set t [expr {min(25, max(1, $limit - ([clock seconds] - $start)))}] }
                set r [call $st GET /api/agents/$id/wait?timeout=$t]
                set m [dict get $r agent]
                if {![dict get $r timeout]} { return [Short $m] }
                if {$limit > 0 && [clock seconds] - $start >= $limit} { return "timeout: [Short $m]" }
            }
        }
        stop {
            return [Short [call $st POST /api/agents/[lindex $a 0]/stop]]
        }
    }
    error "not a client command"
}
