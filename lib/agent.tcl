# SPDX-License-Identifier: BSD-2-Clause
#
# The agents of the daemon. An agent is a loop of model calls and tool
# calls in a coroutine of the event loop, so many agents run at one time
# in one process. Each wait (a model call, a command) yields.
#
# The states:
#   running  the loop works.
#   asks     the agent called ask_coordinator; `question` holds it.
#   done     the agent called finish; `report` holds its report.
#   stalled  the agent gave no tool call in its last replies (see Nudge).
#   failed   a model call failed, or the loop had a fault.
#   capped   the cap of turns or tokens is reached.
#   stopped  by a stop.
# A text of `send` makes asks, done, stalled, and failed run again.
# capped and stopped are the end.
#
# Each agent has a folder of the state folder: meta.json (the dict of
# `meta`), messages.jsonl (the messages of the Converse API, one for each
# line), transcript.jsonl (one entry for each line: n, t, kind, text),
# and brief.txt. A restart reads them again, and a running agent goes on
# from its saved messages: a tool call that was in flight gets the
# result "interrupted by a restart of the daemon" (its effects can be
# there), and the results of the same reply that were not saved yet are
# lost in the same way.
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
    variable system {You are a coding agent. You work only in your work folder, with your tools. Paths are relative to the work folder. Act only through tool calls: a tool call written as text does nothing. Keep each input of a tool small: write a large file in parts with write_file and edit_file. Keep each answer short. When you need a decision or facts that you do not have, call ask_coordinator. When the work is done, call finish with your report.}
    # The replies with no tool call in a row before the state stalled.
    variable maxNudges 3
    variable metaSchema {object {id string model string dir string level string net bool run string
        state string reason string question string report string turns int max_turns int tokens int max_tokens int
        max_out int in int out int cache_read int cache_write int created int updated int seq int
        nudges int model_ms int tool_ms int idle_ms int paused int idle_timeout int exec_timeout int mem string
        write string env string checks string base string}}
    variable resumable {asks done stalled failed}
    # The retries of a model call that failed in a way that can pass
    # (throttling, a server error, the network), with a wait of
    # retryMs, then twice as long each time.
    variable retries 5
    variable retryMs 2000
    # The most output tokens of one call when a reply stops at the cap.
    variable outLimit 32000
    variable defaults {level none net 0 run off max_turns 40 max_tokens 400000 max_out 4096
        idle_timeout 300 exec_timeout 1800 mem "" write {} env {} checks {} base ""}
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
        set A($id) [dict merge {cache_read 0 cache_write 0 report "" updated 0 nudges 0 model_ms 0 tool_ms 0 idle_ms 0 paused 0
            idle_timeout 300 exec_timeout 1800 mem "" write {} env {} checks {} base ""} $m]
        # The states of version 0.
        switch [dict get $A($id) state] {
            waiting { dict set A($id) state [expr {[dict get $A($id) question] ne "" ? "asks" : "stalled"}] }
            ended { dict set A($id) state capped }
        }
        set M($id) $msgs
        if {[dict get $A($id) state] eq "running"} {
            Log $id state "running: the daemon restarted; the loop goes on from the saved messages"
            after 0 [list harness::agent::Resume $id]
        }
    }
}

# Goes on with a running agent after a restart. Each open tool use of
# the last reply gets the result "interrupted by a restart".
proc harness::agent::Resume {id} {
    variable A
    if {[catch {Reopen $id} e]} {
        Finish $id failed "the resume after a restart failed: [harness::u::line $e 200]"
        return
    }
    # The loop runs to its first wait in this call: an error before it
    # (such as a state of an older version) ends the agent with the
    # reason, and makes no background error. The catch is outside the
    # coroutine, so it spans no yield of the loop.
    if {[catch {coroutine [Co $id] harness::agent::Loop $id "" restart} e]} {
        Finish $id failed "the resume after a restart failed: [harness::u::line $e 200]"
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

# The next id. With PEEK 1, the id stays free.
proc harness::agent::NextId {{peek 0}} {
    variable root
    set f [file join $root next-id]
    set n 1
    if {[file exists $f]} { set n [string trim [harness::u::slurp $f]] }
    if {!$peek} { harness::u::spit $f [expr {$n + 1}] }
    return a$n
}

# Starts an agent. OPTS: model, dir, brief, level, net, run (off, all, or
# a list of words), max_turns, max_tokens, max_out, idle_timeout and
# exec_timeout (s for one command; 0 for none), mem (bytes for the
# commands at the level process), write (more writable paths), env (a
# dict for the commands), checks (a dict NAME COMMAND), and base (the
# start commit). Gives the id. The start fails when the folder or the
# isolation level is absent, or when the git folder of the work folder
# is outside the writable paths.
proc harness::agent::start {opts} {
    variable A
    variable M
    variable Iso
    variable defaults
    foreach k {model dir brief} {
        if {![dict exists $opts $k] || [string trim [dict get $opts $k]] eq ""} { error "the start needs $k" }
    }
    set o [dict merge $defaults $opts]
    set dir [harness::paths::root [dict get $o dir]]
    foreach k {max_turns max_tokens max_out} {
        if {![string is integer -strict [dict get $o $k]] || [dict get $o $k] < 1} { error "$k must be a number above 0" }
    }
    foreach k {idle_timeout exec_timeout} {
        if {![string is integer -strict [dict get $o $k]] || [dict get $o $k] < 0} { error "$k must be a number of seconds, 0 or more" }
    }
    if {[dict get $o mem] ne "" && (![string is integer -strict [dict get $o mem]] || [dict get $o mem] < 1)} { error "mem must be a number of bytes" }
    if {[catch {dict size [dict get $o env]}] || [catch {dict size [dict get $o checks]}]} { error "env and checks must be dicts" }
    dict for {k v} [dict get $o env] { if {![regexp {^[A-Za-z_][A-Za-z0-9_]*$} $k]} { error "a bad variable name \"$k\"" } }
    dict for {k v} [dict get $o checks] { if {![regexp {^[A-Za-z0-9_.-]{1,32}$} $k] || [string trim $v] eq ""} { error "a bad check \"$k\"" } }
    set write [lmap p [dict get $o write] { harness::paths::root $p }]
    dict set o write $write
    if {[dict get $o level] ne "none"} { GitCheck $dir $write [dict get $o level] }
    # The scratch folder holds the output of a running command. The id
    # is taken only when the isolation opens.
    set id [NextId 1]
    file mkdir [file join [Dir $id] run]
    if {[catch {harness::isolate::open [dict get $o level] $dir [string is true [dict get $o net]] [Mode [dict get $o run]] \
            [dict replace [IsoOpts $o] scratch [file join [Dir $id] run]]} iso]} {
        file delete -force [Dir $id]
        error $iso
    }
    NextId
    set A($id) [dict create id $id model [dict get $o model] dir $dir level [dict get $o level] \
        net [string is true [dict get $o net]] run [dict get $o run] state running reason "" question "" report "" turns 0 \
        max_turns [dict get $o max_turns] tokens 0 max_tokens [dict get $o max_tokens] \
        max_out [dict get $o max_out] in 0 out 0 cache_read 0 cache_write 0 created [harness::u::now] \
        updated [harness::u::now] seq 0 nudges 0 model_ms 0 tool_ms 0 idle_ms 0 paused 0]
    foreach k {idle_timeout exec_timeout mem write env checks base} { dict set A($id) $k [dict get $o $k] }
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
    if {$st in {stopped capped}} { error "the agent $id is $st" }
    Log $id user "$from: $text"
    set co [Co $id]
    variable resumable
    if {$st in $resumable} {
        if {[llength [info commands $co]] == 0} {
            # After a restart: a new loop goes on from the messages.
            if {[catch {Reopen $id} e]} {
                Finish $id failed "the isolation level is absent: $e"
                return
            }
            SetState $id running
            coroutine $co harness::agent::Loop $id $text
            return
        }
        if {[info exists Await($id)] && $Await($id)} {
            if {[catch {Reopen $id} e]} {
                Finish $id failed "the isolation level is absent: $e"
                return
            }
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
    file mkdir [file join [Dir $id] run]
    set Iso($id) [harness::isolate::open [dict get $m level] [dict get $m dir] [dict get $m net] [Mode [dict get $m run]] \
        [dict replace [IsoOpts $m] scratch [file join [Dir $id] run]]]
}

proc harness::agent::CloseIso {id} {
    variable Iso
    if {[info exists Iso($id)]} {
        harness::isolate::close $Iso($id)
        unset Iso($id)
    }
}

# 1 when the error of a model call can pass with a retry.
proc harness::agent::Transient {err} {
    regexp -nocase {thrott|too many|rate|429|500|502|503|504|unavailable|timeout|timed out|reset|connection|internal|overload|temporar} $err
}

proc harness::agent::Mode {run} { expr {$run eq "off" ? "all" : $run} }

proc harness::agent::IsoOpts {o} {
    dict create write [dict get $o write] env [dict get $o env] mem [dict get $o mem] \
        idle [dict get $o idle_timeout] limit [dict get $o exec_timeout]
}

# A work folder that is a git worktree has its git folder outside: a
# commit then fails in the sandbox. The start fails with the reason
# unless WRITE has the git folders.
proc harness::agent::GitCheck {dir write level} {
    set g [file join $dir .git]
    if {![file isfile $g]} return
    if {![regexp {^gitdir:\s*(\S.*?)\s*$} [string trim [harness::u::slurp $g]] -> gd]} return
    if {[file pathtype $gd] ne "absolute"} { set gd [file join $dir $gd] }
    set need [list [harness::paths::real $gd]]
    set cf [file join $gd commondir]
    if {[file exists $cf]} {
        set c [string trim [harness::u::slurp $cf]]
        if {[file pathtype $c] ne "absolute"} { set c [file join $gd $c] }
        lappend need [harness::paths::real $c]
    }
    set missing {}
    foreach n $need {
        set inside 0
        foreach w [list $dir {*}$write] {
            if {$n eq $w || [string match $w/* $n]} { set inside 1 }
        }
        if {!$inside} { lappend missing $n }
    }
    if {[llength $missing]} {
        error "the work folder is a git worktree, and its git folders are outside it: [join $missing {, }]. A commit fails at the level $level. Use --clone, or give --write for each of these folders (they hold each branch of the repository)"
    }
}

proc harness::agent::stop {id} {
    variable A
    set st [dict get $A($id) state]
    if {$st in {stopped capped}} return
    Finish $id stopped "stopped by a request"
}

# Stops the command that the agent runs now; the agent goes on, and the
# tool result says that the coordinator stopped it. Gives 0 when no
# command runs.
proc harness::agent::interrupt {id} {
    variable A
    if {[dict get $A($id) state] ne "running"} { return 0 }
    set co [Co $id]
    if {![info exists ::harness::isolate::busy($co)] || $::harness::isolate::busy($co) eq ""} { return 0 }
    Log $id state "interrupt: the coordinator stops the running command"
    harness::isolate::kill $co "stopped by the coordinator"
    return 1
}

proc harness::agent::End {id reason} { Finish $id capped $reason }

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
    dict set A($id) updated [harness::u::now]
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
    # The idle time: from a stop of the loop (a question, a report, a
    # failure) to the next run.
    set now [harness::u::now]
    if {$state ne "running" && [dict get $A($id) paused] == 0} {
        dict set A($id) paused $now
    } elseif {$state eq "running" && [dict get $A($id) paused] > 0} {
        dict incr A($id) idle_ms [expr {$now - [dict get $A($id) paused]}]
        dict set A($id) paused 0
    }
    # An agent that is not running holds no process thread: the count of
    # process threads of the daemon has a limit.
    if {$state ne "running"} { CloseIso $id }
    dict set A($id) state $state
    dict set A($id) reason $reason
    dict set A($id) question $question
    dict set A($id) updated [harness::u::now]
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
proc harness::agent::AddUser {id input {why ""}} {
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
        } elseif {$name eq "finish"} {
            lappend blocks [Result $useId 1 "The report is with the coordinator."]
        } elseif {$why eq "restart"} {
            lappend blocks [Result $useId 0 "interrupted by a restart of the daemon: the call may have run in part; check its effects"]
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
proc harness::agent::Loop {id input {why ""}} {
    Run $id $input $why
}

proc harness::agent::Reap {msg} {
    variable A
    foreach id [array names A] {
        if {[dict get $A($id) state] eq "running" && [llength [info commands [Co $id]]] == 0} {
            Finish $id failed "fault: [harness::u::line $msg 300]"
        }
    }
}

proc ::bgerror {msg} {
    puts stderr "background error: [harness::u::line $msg 300]"
    catch {harness::agent::Reap $msg}
}

# A reply with no tool call: an empty reply, a tool call written as
# text, or text only. The agent gets a note and goes on, up to
# maxNudges replies in a row; then its state is stalled. Gives 1 when
# the loop goes on. An empty reply is not kept: the Converse API takes
# no message with no content.
proc harness::agent::Nudge {id r} {
    variable A
    variable M
    variable maxNudges
    set text [join [dict get $r texts] \n]
    if {[string trim $text] eq ""} {
        set kind "empty (stop: [dict get $r stop])"
        set note "Your last reply was empty. Go on with a tool call. Keep the input of each call small."
    } elseif {[regexp {"(name|tool|toolName|function)"\s*:\s*"(read_file|write_file|edit_file|list_files|search|run|check|finish|ask_coordinator)"} $text]
              || [regexp {<(tool_call|function_call|invoke)\M} $text]} {
        set kind text-call
        set note "Your last reply had a tool call written as text, which does nothing. Call the tool itself. Keep the input small: write a large file in parts (write_file, then edit_file)."
        lappend M($id) [dict get $r message]
    } else {
        set kind text
        set note "Your last reply had no tool call. If the work is done, call finish with your report. If you need a decision, call ask_coordinator. Else go on with a tool call."
        lappend M($id) [dict get $r message]
    }
    dict incr A($id) nudges
    if {[dict get $A($id) nudges] > $maxNudges} {
        SaveMessages $id
        return 0
    }
    Log $id note "$kind reply ([dict get $A($id) nudges]/$maxNudges): the agent gets a note and goes on"
    AddUser $id $note
    return 1
}

proc harness::agent::Run {id input {why ""}} {
    variable A
    variable M
    variable H
    variable Iso
    variable Await
    variable system
    variable outLimit
    while 1 {
        AddUser $id $input $why
        set why ""
        # A reply can stop at the output cap with no tool call: the
        # reasoning of the model used each token. Then the next call has
        # twice the cap, up to outLimit.
        set boost 0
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
                tools [harness::tools::config [expr {[dict get $m run] ne "off"}] [dict keys [dict get $m checks]]] \
                maxTokens [expr {min([dict get $m max_out] << $boost, max($outLimit, [dict get $m max_out]))}] turn [dict get $m turns] dir [Dir $id]]
            variable retries
            variable retryMs
            set wait $retryMs
            for {set try 0} {1} {incr try} {
                dict set req turn [dict get $A($id) turns]
                set t0 [clock milliseconds]
                set r [harness::provider::call [dict get $m model] $req]
                dict incr A($id) model_ms [expr {[clock milliseconds] - $t0}]
                dict incr A($id) turns
                if {[dict get $r ok] || $try >= $retries || ![Transient [dict get $r error]]} break
                Log $id error "[dict get $r error] (retry [expr {$try + 1}]/$retries in [expr {$wait / 1000.0}] s)"
                after $wait [list [info coroutine]]
                yield
                set wait [expr {$wait * 2}]
                if {[dict get $A($id) turns] >= [dict get $A($id) max_turns]} break
            }
            if {![dict get $r ok]} {
                Log $id error [dict get $r error]
                SetState $id failed "the model call failed: [harness::u::line [dict get $r error] 160]. Send a text to try again"
                break
            }
            # The token cap counts each token of the call: the input, the
            # output, and the reads and writes of the prompt cache.
            foreach k {in out cache_read cache_write} {
                dict incr A($id) $k [dict get $r $k]
                dict incr A($id) tokens [dict get $r $k]
            }
            foreach t [dict get $r texts] { Log $id agent $t }
            if {[llength [dict get $r uses]] == 0} {
                set cap [dict get $req maxTokens]
                if {[dict get $r stop] eq "max_tokens" && [string trim [join [dict get $r texts] ""]] eq "" && $cap < $outLimit} {
                    incr boost
                    Log $id note "the reply stopped at the output cap of $cap tokens with no text and no tool call (the reasoning used the cap): the next call has [expr {min($cap * 2, $outLimit)}]"
                    SaveMeta $id
                    continue
                }
                if {[Nudge $id $r]} {
                    SaveMeta $id
                    continue
                }
                SetState $id stalled "no tool call in [dict get $A($id) nudges] replies in a row: send a text to go on"
                break
            }
            dict set A($id) nudges 0
            set boost 0
            lappend M($id) [dict get $r message]
            SaveMessages $id
            SaveMeta $id
            set question ""
            set report ""
            set finished 0
            foreach u [dict get $r uses] {
                lassign $u useId name in
                if {$name eq "ask_coordinator"} {
                    set q [expr {[dict exists $in question] ? [dict get $in question] : ""}]
                    Log $id ask $q
                    append question $q
                    continue
                }
                if {$name eq "finish"} {
                    set report [expr {[dict exists $in report] ? [dict get $in report] : ""}]
                    Log $id report $report
                    set finished 1
                    continue
                }
                Log $id tool "$name [harness::u::line [ztcl::json encode -auto $in] 300]"
                set t1 [clock milliseconds]
                if {$name eq "run" && [dict get $A($id) run] eq "off"} {
                    set t [dict create ok 0 text "error: the run tool is off for this agent"]
                } else {
                    set t [harness::tools::call [dict get $A($id) dir] $Iso($id) $name $in [dict get $A($id) checks]]
                }
                dict incr A($id) tool_ms [expr {[clock milliseconds] - $t1}]
                SaveMeta $id
                Log $id result "[expr {[dict get $t ok] ? "ok" : "fail"}]: [dict get $t text]"
                lappend H($id) $useId [Result $useId [dict get $t ok] [dict get $t text]]
            }
            if {$question ne ""} {
                SetState $id asks "the agent asks the coordinator" $question
                break
            }
            if {$finished} {
                dict set A($id) report $report
                SetState $id done "the agent gave its report"
                break
            }
            AddUser $id ""
        }
        set Await($id) 1
        set input [yield]
    }
}
