# SPDX-License-Identifier: BSD-2-Clause
#
# The agents of the daemon. An agent is a loop of model calls and tool
# calls in a coroutine of the event loop, so many agents run at one time
# in one process. Each wait (a model call, a command) yields.
#
# The states: running (the loop works), waiting (the agent needs input:
# it ended its turn, it asked the coordinator, or the daemon restarted),
# stopped (by a stop), and ended (a cap or a fault). Only running and
# waiting go on.
#
# Each agent has a folder of the state folder: meta.json (the dict of
# `meta`), messages.jsonl (the messages of the Converse API, one for each
# line), transcript.jsonl (one entry for each line: n, t, kind, text),
# and brief.txt. A restart reads them again: a running agent becomes
# waiting, and its next input goes on from its messages.
#
# A message of the coordinator goes to the model as text. No code here
# runs it as a command.

namespace eval harness::agent {
    variable root ""
    variable A
    variable M
    variable P
    variable H
    variable Iso
    variable Await
    variable Waiters
    variable system {You are a coding agent. You work only in your work folder, with your tools. Paths are relative to the work folder. Keep each answer short. When you need a decision or facts that you do not have, call ask_coordinator. When the work is done, give a short summary of the result and end your turn.}
    variable metaSchema {object {id string model string dir string level string net bool run string
        state string reason string question string turns int max_turns int tokens int max_tokens int
        max_out int in int out int cache_read int cache_write int created int seq int}}
}

proc harness::agent::Dir {id} {
    variable root
    file join $root agents $id
}

# Reads each agent of the state folder ROOT.
proc harness::agent::init {stateRoot} {
    variable root $stateRoot
    variable A
    variable M
    file mkdir [file join $root agents]
    foreach d [lsort -dictionary [glob -nocomplain -type d -directory [file join $root agents] *]] {
        set id [file tail $d]
        if {[catch {
            set m [harness::u::parse [harness::u::slurp [file join $d meta.json]]]
            set msgs {}
            set f [file join $d messages.jsonl]
            if {[file exists $f]} {
                foreach line [split [harness::u::slurp $f] \n] {
                    if {$line ne ""} { lappend msgs $line }
                }
            }
        } e]} {
            puts stderr "skip the agent $id: $e"
            continue
        }
        set A($id) [dict merge {cache_read 0 cache_write 0} $m]
        set M($id) $msgs
        if {[dict get $m state] eq "running"} {
            dict set A($id) state waiting
            dict set A($id) reason "the daemon restarted"
            Log $id state "waiting: the daemon restarted"
            SaveMeta $id
        }
    }
}

proc harness::agent::exists {id} {
    variable A
    info exists A($id)
}

proc harness::agent::meta {id} {
    variable A
    return $A($id)
}

proc harness::agent::ids {} {
    variable A
    lsort -dictionary [array names A]
}

proc harness::agent::metaJson {m} {
    variable metaSchema
    ztcl::json encode -schema $metaSchema $m
}

proc harness::agent::SaveMeta {id} {
    variable A
    harness::u::spit [file join [Dir $id] meta.json] [metaJson $A($id)] 0o600
}

proc harness::agent::SaveMessages {id} {
    variable M
    harness::u::spit [file join [Dir $id] messages.jsonl] "[join $M($id) \n]\n" 0o600
}

# Adds one entry to the transcript.
proc harness::agent::Log {id kind text} {
    variable A
    dict incr A($id) seq
    set n [dict get $A($id) seq]
    set line [harness::u::jo n [harness::u::jn $n] t [harness::u::jn [harness::u::now]] kind [harness::u::js $kind] text [harness::u::js $text]]
    harness::u::appendLine [file join [Dir $id] transcript.jsonl] $line
    Notify $id
}

# The entries with n above SINCE, as a list of dicts.
proc harness::agent::read {id since} {
    set out {}
    set f [file join [Dir $id] transcript.jsonl]
    if {![file exists $f]} { return {} }
    foreach line [split [harness::u::slurp $f] \n] {
        if {$line eq ""} continue
        set e [harness::u::parse $line]
        if {[dict get $e n] > $since} { lappend out $e }
    }
    return $out
}

proc harness::agent::NextId {} {
    variable root
    set f [file join $root next-id]
    set n 1
    if {[file exists $f]} { set n [string trim [harness::u::slurp $f]] }
    harness::u::spit $f [expr {$n + 1}]
    return a$n
}

# Starts an agent. OPTS: model, dir, brief, level, net, run (off, all, or
# a list of words), max_turns, max_tokens, max_out. Gives the id. The
# start fails when the folder or the isolation level is absent.
proc harness::agent::start {opts} {
    variable A
    variable M
    variable Iso
    foreach k {model dir brief} {
        if {![dict exists $opts $k] || [string trim [dict get $opts $k]] eq ""} { error "the start needs $k" }
    }
    set o [dict merge {level none net 0 run off max_turns 40 max_tokens 400000 max_out 4096} $opts]
    set dir [harness::paths::root [dict get $o dir]]
    foreach k {max_turns max_tokens max_out} {
        if {![string is integer -strict [dict get $o $k]] || [dict get $o $k] < 1} { error "$k must be a number above 0" }
    }
    set run [dict get $o run]
    set iso [harness::isolate::open [dict get $o level] $dir [string is true [dict get $o net]] [expr {$run eq "off" ? "all" : $run}]]
    set id [NextId]
    file mkdir [Dir $id]
    set A($id) [dict create id $id model [dict get $o model] dir $dir level [dict get $o level] \
        net [string is true [dict get $o net]] run $run state running reason "" question "" turns 0 \
        max_turns [dict get $o max_turns] tokens 0 max_tokens [dict get $o max_tokens] \
        max_out [dict get $o max_out] in 0 out 0 cache_read 0 cache_write 0 created [harness::u::now] seq 0]
    set M($id) {}
    set Iso($id) $iso
    harness::u::spit [file join [Dir $id] brief.txt] [dict get $o brief] 0o600
    SaveMeta $id
    SaveMessages $id
    Log $id brief [dict get $o brief]
    coroutine [Co $id] harness::agent::Loop $id [dict get $o brief]
    return $id
}

proc harness::agent::Co {id} { return ::harness::agent::co_$id }

# A text of the coordinator or of the owner for the agent.
proc harness::agent::send {id text {from cli}} {
    variable A
    variable P
    variable Await
    if {[string trim $text] eq ""} { error "an empty message" }
    set st [dict get $A($id) state]
    if {$st in {stopped ended}} { error "the agent $id is $st" }
    Log $id user "$from: $text"
    set co [Co $id]
    if {$st eq "waiting"} {
        if {[llength [info commands $co]] == 0} {
            # After a restart: a new loop goes on from the messages.
            if {[catch {Reopen $id} e]} {
                End $id "the isolation level is absent: $e"
                return
            }
            SetState $id running
            coroutine $co harness::agent::Loop $id $text
            return
        }
        if {[info exists Await($id)] && $Await($id)} {
            set Await($id) 0
            SetState $id running
            after 0 [list $co $text]
            return
        }
    }
    lappend P($id) $text
}

proc harness::agent::Reopen {id} {
    variable A
    variable Iso
    if {[info exists Iso($id)]} return
    set m $A($id)
    set run [dict get $m run]
    set Iso($id) [harness::isolate::open [dict get $m level] [dict get $m dir] [dict get $m net] [expr {$run eq "off" ? "all" : $run}]]
}

proc harness::agent::stop {id} {
    variable A
    set st [dict get $A($id) state]
    if {$st in {stopped ended}} return
    Finish $id stopped "stopped by a request"
}

proc harness::agent::End {id reason} { Finish $id ended $reason }

proc harness::agent::Finish {id state reason} {
    variable A
    variable Iso
    variable Await
    set co [Co $id]
    harness::isolate::kill $co
    if {[info exists Iso($id)]} { harness::isolate::close $Iso($id); unset Iso($id) }
    set Await($id) 0
    dict set A($id) state $state
    dict set A($id) reason $reason
    dict set A($id) question ""
    SaveMeta $id
    Log $id state "$state: $reason"
    # A coroutine cannot delete itself while it runs: the next event does.
    if {[llength [info commands $co]] && [info coroutine] ne $co} {
        rename $co {}
    } elseif {[info coroutine] eq $co} {
        after 0 [list catch [list rename $co {}]]
    }
}

proc harness::agent::SetState {id state {reason ""} {question ""}} {
    variable A
    dict set A($id) state $state
    dict set A($id) reason $reason
    dict set A($id) question $question
    SaveMeta $id
    Notify $id
}

# Calls each waiter of the agent: the long polls of `wait` and of the web
# page.
proc harness::agent::Notify {id} {
    variable Waiters
    if {![info exists Waiters($id)]} return
    set ws $Waiters($id)
    set Waiters($id) {}
    foreach w $ws { after 0 $w }
}

proc harness::agent::onChange {id cmd} {
    variable Waiters
    lappend Waiters($id) $cmd
}

proc harness::agent::dropWaiter {id cmd} {
    variable Waiters
    if {[info exists Waiters($id)]} {
        set Waiters($id) [lsearch -all -inline -exact -not $Waiters($id) $cmd]
    }
}

# The tool uses of the last message when it is a reply of the model.
proc harness::agent::LastUses {id} {
    variable M
    if {[llength $M($id)] == 0} { return {} }
    set t [ztcl::json parse -typed [lindex $M($id) end]]
    if {[harness::u::tval [harness::u::tget $t role]] ne "assistant"} { return {} }
    set uses {}
    foreach b [lindex [harness::u::tget $t content] 1] {
        set u [harness::u::tget $b toolUse]
        if {$u ne ""} { lappend uses [list [harness::u::tval [harness::u::tget $u toolUseId]] [harness::u::tval [harness::u::tget $u name]]] }
    }
    return $uses
}

proc harness::agent::Result {useId ok text} {
    set r [harness::u::jo toolUseId [harness::u::js $useId] content [harness::u::ja [harness::u::jo text [harness::u::js $text]]]]
    if {!$ok} { set r [harness::u::jo toolUseId [harness::u::js $useId] content [harness::u::ja [harness::u::jo text [harness::u::js $text]]] status [harness::u::js error]] }
    harness::u::jo toolResult $r
}

# Adds the next user message: the held tool results, an answer or a note
# for each other open tool use, the texts that came while the agent ran,
# and INPUT.
proc harness::agent::AddUser {id input} {
    variable M
    variable P
    variable H
    set blocks {}
    set done {}
    if {[info exists H($id)]} {
        foreach {useId block} $H($id) { lappend blocks $block; lappend done $useId }
    }
    set H($id) {}
    set answered 0
    foreach u [LastUses $id] {
        lassign $u useId name
        if {$useId in $done} continue
        if {$name eq "ask_coordinator" && $input ne ""} {
            lappend blocks [Result $useId 1 "The answer of the coordinator: $input"]
            set answered 1
        } else {
            lappend blocks [Result $useId 0 "not run: the call was interrupted"]
        }
    }
    if {[info exists P($id)]} {
        foreach t $P($id) { lappend blocks [harness::u::jo text [harness::u::js "A message of the coordinator: $t"]] }
        set P($id) {}
    }
    if {$input ne "" && !$answered} { lappend blocks [harness::u::jo text [harness::u::js $input]] }
    if {[llength $blocks] == 0} return
    # Two user messages in a row are one message for the Converse API.
    if {[llength $M($id)] > 0} {
        set last [ztcl::json parse -typed [lindex $M($id) end]]
        if {[harness::u::tval [harness::u::tget $last role]] eq "user"} {
            set old [lmap b [lindex [harness::u::tget $last content] 1] { ztcl::json encode -typed $b }]
            set blocks [concat $old $blocks]
            set M($id) [lrange $M($id) 0 end-1]
        }
    }
    lappend M($id) [harness::u::jo role [harness::u::js user] content [harness::u::jl $blocks]]
    SaveMessages $id
}

# No catch of ztcl may span a yield: in ztcl 1.0.0-beta.7 the resume of
# a coroutine from the event loop inside such a catch ends the process.
# So the loop has no catch around it. An error of the loop goes to
# `bgerror`, and Reap ends each running agent whose loop is gone.
proc harness::agent::Loop {id input} {
    Run $id $input
}

proc harness::agent::Reap {msg} {
    variable A
    foreach id [array names A] {
        if {[dict get $A($id) state] eq "running" && [llength [info commands [Co $id]]] == 0} {
            End $id "fault: [harness::u::line $msg 300]"
        }
    }
}

proc ::bgerror {msg} {
    puts stderr "background error: $msg\n$::errorInfo"
    catch {harness::agent::Reap $msg}
}

proc harness::agent::Run {id input} {
    variable A
    variable M
    variable H
    variable Iso
    variable Await
    variable system
    while 1 {
        AddUser $id $input
        while 1 {
            set m $A($id)
            if {[dict get $m turns] >= [dict get $m max_turns]} {
                End $id "the cap of [dict get $m max_turns] turns is reached"
                return
            }
            if {[dict get $m tokens] >= [dict get $m max_tokens]} {
                End $id "the cap of [dict get $m max_tokens] tokens is reached"
                return
            }
            set req [dict create system $system messages $M($id) \
                tools [harness::tools::config [expr {[dict get $m run] ne "off"}]] \
                maxTokens [dict get $m max_out] turn [dict get $m turns] dir [Dir $id]]
            set r [harness::provider::call [dict get $m model] $req]
            dict incr A($id) turns
            if {![dict get $r ok]} {
                Log $id error [dict get $r error]
                SetState $id waiting "the model call failed: send a text to try again"
                break
            }
            # The token cap counts each token of the call: the input, the
            # output, and the reads and writes of the prompt cache.
            foreach k {in out cache_read cache_write} {
                dict incr A($id) $k [dict get $r $k]
                dict incr A($id) tokens [dict get $r $k]
            }
            lappend M($id) [dict get $r message]
            SaveMessages $id
            SaveMeta $id
            foreach t [dict get $r texts] { Log $id agent $t }
            if {[llength [dict get $r uses]] == 0} {
                SetState $id waiting "the agent ended its turn"
                break
            }
            set question ""
            foreach u [dict get $r uses] {
                lassign $u useId name in
                if {$name eq "ask_coordinator"} {
                    set q [expr {[dict exists $in question] ? [dict get $in question] : ""}]
                    Log $id ask $q
                    append question $q
                    continue
                }
                Log $id tool "$name [harness::u::line [ztcl::json encode -auto $in] 300]"
                if {$name eq "run" && [dict get $A($id) run] eq "off"} {
                    set t [dict create ok 0 text "error: the run tool is off for this agent"]
                } else {
                    set t [harness::tools::call [dict get $A($id) dir] $Iso($id) $name $in]
                }
                Log $id result "[expr {[dict get $t ok] ? "ok" : "fail"}]: [dict get $t text]"
                lappend H($id) $useId [Result $useId [dict get $t ok] [dict get $t text]]
            }
            if {$question ne ""} {
                SetState $id waiting "the agent asks the coordinator" $question
                break
            }
            AddUser $id ""
        }
        set Await($id) 1
        set input [yield]
    }
}
