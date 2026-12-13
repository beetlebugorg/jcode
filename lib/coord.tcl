# SPDX-License-Identifier: MIT
#
# jcode coordinate --dir D: runs the coordinator rules of a project with
# no model and no daemon. Each tick runs `./dev coord tick` in the folder
# D. The output is one Tcl list for each line: `send WORKER TEXT` or
# `wake TEXT`. A send goes to the command of --send, with no shell. A
# wake is printed, and a later step gives it to a model.

namespace eval jcode::coord {}

# The last line of a failure text, without the note that exec adds.
proc jcode::coord::Last {text} {
    set l [split [string trim $text] \n]
    if {[lindex $l end] eq "child process exited abnormally"} { set l [lrange $l 0 end-1] }
    lindex $l end
}

# Runs one tick in DIR. SEND is the send command ("" for none). Gives
# the lines to print.
proc jcode::coord::tick {dir send} {
    set old [pwd]
    cd $dir
    set bad [catch {exec [file join [pwd] dev] coord tick 2>@1} out opts]
    cd $old
    if {$bad} {
        return [list "tick failed: [Last $out]"]
    }
    set res {}
    foreach line [split $out \n] {
        if {[string trim $line] eq ""} continue
        if {[catch {llength $line} n] || $n < 2 || $n > 3} {
            lappend res "bad line: $line"
            continue
        }
        set kind [lindex $line 0]
        if {$kind eq "send" && $n == 3} {
            lassign $line - worker text
            if {$send eq ""} {
                lappend res "send $worker: $text"
            } elseif {[catch {exec {*}[split $send] $worker $text 2>@1} err]} {
                lappend res "send failed $worker: [Last $err]"
            } else {
                lappend res "sent $worker: $text"
            }
        } elseif {$kind eq "wake" && $n == 2} {
            lappend res "wake: [lindex $line 1]"
        } else {
            lappend res "bad line: $line"
        }
    }
    return $res
}

# Runs a tick each EVERY seconds, and prints its lines. It ends after
# one tick with ONCE.
proc jcode::coord::loop {dir every send once} {
    while 1 {
        foreach l [tick $dir $send] { puts $l }
        flush stdout
        if {$once} return
        after [expr {int($every * 1000)}]
    }
}
