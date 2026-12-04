# SPDX-License-Identifier: MIT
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

namespace eval jcode::agent {
    variable root ""
    variable A
    variable M
    variable P
    variable H
    variable Iso
    variable Await
    variable Waiters
    variable system {You are a coding agent. You work only in your work folder, with your tools. Paths are relative to the work folder. Act only through tool calls: a tool call written as text does nothing. Keep each input of a tool small: write a large file in parts with write_file and edit_file. Keep each answer short. When you need a decision or facts that you do not have, call ask_coordinator. When the work is done, call finish with your report. Each turn sends the whole conversation again, so each read costs on each later turn: keep reads small. Read a large file in parts: outline first, then read_file with offset and limit. Search with a narrow pattern in a narrow folder. Do not read whole docs; read the sections that the task names. Commit your work with git (git add, then git commit with a message that says what works) after the first passing test, and at least each 25 turns: an instance can end at any time, and only commits are saved.}
    # The replies with no tool call in a row before the state stalled.
    variable maxNudges 3
    variable metaSchema {object {id string model string dir string level string net bool run string
        state string reason string question string report string turns int max_turns int tokens int max_tokens int
        max_out int in int out int cache_read int cache_write int created int updated int seq int
        nudges int model_ms int tool_ms int idle_ms int paused int idle_timeout int exec_timeout int mem string
        write string env string checks string base string
        job string instance string instance_type string launched int deadline int instance_usd string interrupts int saves string rseq int max_usd string price string market string restarts int prior_usd string callsign string ticket string}}
    variable resumable {asks done stalled failed}
    # The retries of a model call that failed in a way that can pass
    # (throttling, a server error, the network), with a wait of
    # retryMs, then twice as long each time.
    variable retries 5
    variable retryMs 2000
    # The most output tokens of one call when a reply stops at the cap.
    variable outLimit 32000
    variable defaults {level none net 0 run off max_turns 40 max_tokens 400000 max_out 4096
        idle_timeout 300 exec_timeout 1800 mem "" write {} env {} checks {} base "" max_usd "" price {}}
}

proc jcode::agent::Dir {id} {
    variable root
    file join $root agents $id
}

# Reads each agent of the state folder ROOT.
proc jcode::agent::init {stateRoot} {
    variable root $stateRoot
    variable A
    variable M
    file mkdir [file join $root agents]
    foreach d [lsort -dictionary [glob -nocomplain -type d -directory [file join $root agents] *]] {
        set id [file tail $d]
        if {[catch {
            set m [jcode::u::parse [jcode::u::slurp [file join $d meta.json]]]
            set msgs {}
            set f [file join $d messages.jsonl]
            if {[file exists $f]} {
                foreach line [split [jcode::u::slurp $f] \n] {
                    if {$line ne ""} { lappend msgs $line }
                }
            }
        } e]} {
            puts stderr "skip the agent $id: $e"
            continue
        }
        set A($id) [dict merge {cache_read 0 cache_write 0 report "" updated 0 nudges 0 model_ms 0 tool_ms 0 idle_ms 0 paused 0
            idle_timeout 300 exec_timeout 1800 mem "" write {} env {} checks {} base ""
            job "" instance "" instance_type "" launched 0 deadline 0 instance_usd "" interrupts 0 saves {} rseq 0 max_usd "" price {} market spot restarts 0 prior_usd "" callsign "" ticket ""} $m]
        # The states of version 0.
        switch [dict get $A($id) state] {
            waiting { dict set A($id) state [expr {[dict get $A($id) question] ne "" ? "asks" : "stalled"}] }
            ended { dict set A($id) state capped }
        }
        set M($id) $msgs
        # The meta can be older than the last entry: the next entry
        # follows the last one of the transcript.
        set last [lindex [read $id 0] end]
        if {$last ne "" && [dict get $last n] > [dict get $A($id) seq]} { dict set A($id) seq [dict get $last n] }
        if {[dict get $A($id) level] eq "cloud"} {
            # The job runs on its instance: the poll goes on.
            if {[dict get $A($id) instance_usd] eq "" && [dict get $A($id) job] ne ""} { after 0 [list jcode::cloud::watch $id] }
            if {[dict get $A($id) state] eq "queued"} { after 0 jcode::cloud::Queue }
            continue
        }
        if {[dict get $A($id) state] eq "running"} {
            Log $id state "running: the daemon restarted; the loop goes on from the saved messages"
            after 0 [list jcode::agent::Resume $id]
        }
    }
}

# Goes on with a running agent after a restart. Each open tool use of
# the last reply gets the result "interrupted by a restart".
proc jcode::agent::Resume {id} {
    variable A
    if {[catch {Reopen $id} e]} {
        Finish $id failed "the resume after a restart failed: [jcode::u::line $e 200]"
        return
    }
    # The loop runs to its first wait in this call: an error before it
    # (such as a state of an older version) ends the agent with the
    # reason, and makes no background error. The catch is outside the
    # coroutine, so it spans no yield of the loop.
    if {[catch {coroutine [Co $id] jcode::agent::Loop $id "" restart} e]} {
        Finish $id failed "the resume after a restart failed: [jcode::u::line $e 200]"
    }
}

proc jcode::agent::exists {id} {
    variable A
    info exists A($id)
}

proc jcode::agent::meta {id} {
    variable A
    return $A($id)
}

proc jcode::agent::ids {} {
    variable A
    lsort -dictionary [array names A]
}

proc jcode::agent::metaJson {m} {
    variable metaSchema
    ztcl::json encode -schema $metaSchema $m
}

proc jcode::agent::SaveMeta {id} {
    variable A
    jcode::u::spit [file join [Dir $id] meta.json] [metaJson $A($id)] 0o600
}

proc jcode::agent::SaveMessages {id} {
    variable M
    jcode::u::spit [file join [Dir $id] messages.jsonl] "[join $M($id) \n]\n" 0o600
}

# Adds one entry to the transcript.
proc jcode::agent::Log {id kind text {t ""}} {
    variable A
    dict incr A($id) seq
    set n [dict get $A($id) seq]
    if {$t eq ""} { set t [jcode::u::now] }
    set line [jcode::u::jo n [jcode::u::jn $n] t [jcode::u::jn $t] kind [jcode::u::js $kind] text [jcode::u::js $text]]
    jcode::u::appendLine [file join [Dir $id] transcript.jsonl] $line
    Notify $id
}

# The entries with n above SINCE, as a list of dicts.
proc jcode::agent::read {id since} {
    set out {}
    set f [file join [Dir $id] transcript.jsonl]
    if {![file exists $f]} { return {} }
    foreach line [split [jcode::u::slurp $f] \n] {
        if {$line eq ""} continue
        set e [jcode::u::parse $line]
        if {[dict get $e n] > $since} { lappend out $e }
    }
    return $out
}

# The next id. With PEEK 1, the id stays free.
proc jcode::agent::NextId {{peek 0}} {
    variable root
    set f [file join $root next-id]
    set n 1
    if {[file exists $f]} { set n [string trim [jcode::u::slurp $f]] }
    if {!$peek} { jcode::u::spit $f [expr {$n + 1}] }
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
proc jcode::agent::start {opts} {
    variable A
    variable M
    variable Iso
    variable defaults
    foreach k {model dir brief} {
        if {![dict exists $opts $k] || [string trim [dict get $opts $k]] eq ""} { error "the start needs $k" }
    }
    set o [dict merge $defaults $opts]
    set dir [jcode::paths::root [dict get $o dir]]
    foreach k {max_turns max_tokens max_out} {
        if {![string is integer -strict [dict get $o $k]] || [dict get $o $k] < 1} { error "$k must be a number above 0" }
    }
    foreach k {idle_timeout exec_timeout} {
        if {![string is integer -strict [dict get $o $k]] || [dict get $o $k] < 0} { error "$k must be a number of seconds, 0 or more" }
    }
    if {[dict get $o max_usd] ne "" && (![string is double -strict [dict get $o max_usd]] || [dict get $o max_usd] <= 0)} {
        error "max_usd must be a number above 0"
    }
    if {[dict get $o max_usd] ne "" && ![dict exists [dict get $o price] out]} { error "max_usd needs a price of the model in config.json (prices)" }
    if {[dict get $o mem] ne "" && (![string is integer -strict [dict get $o mem]] || [dict get $o mem] < 1)} { error "mem must be a number of bytes" }
    if {[catch {dict size [dict get $o env]}] || [catch {dict size [dict get $o checks]}]} { error "env and checks must be dicts" }
    dict for {k v} [dict get $o env] { if {![regexp {^[A-Za-z_][A-Za-z0-9_]*$} $k]} { error "a bad variable name \"$k\"" } }
    dict for {k v} [dict get $o checks] { if {![regexp {^[A-Za-z0-9_.-]{1,32}$} $k] || [string trim $v] eq ""} { error "a bad check \"$k\"" } }
    set write [lmap p [dict get $o write] { jcode::paths::root $p }]
    dict set o write $write
    if {[dict get $o level] ni {none cloud}} { GitCheck $dir $write [dict get $o level] }
    if {[dict get $o level] eq "cloud"} { return [StartCloud $o $dir] }
    # The scratch folder holds the output of a running command. The id
    # is taken only when the isolation opens.
    set id [NextId 1]
    file mkdir [file join [Dir $id] run]
    if {[catch {jcode::isolate::open [dict get $o level] $dir [string is true [dict get $o net]] [Mode [dict get $o run]] \
            [dict replace [IsoOpts $o] scratch [file join [Dir $id] run]]} iso]} {
        file delete -force [Dir $id]
        error $iso
    }
    NextId
    set A($id) [dict create id $id model [dict get $o model] dir $dir level [dict get $o level] \
        net [string is true [dict get $o net]] run [dict get $o run] state running reason "" question "" report "" turns 0 \
        max_turns [dict get $o max_turns] tokens 0 max_tokens [dict get $o max_tokens] \
        max_out [dict get $o max_out] in 0 out 0 cache_read 0 cache_write 0 created [jcode::u::now] \
        updated [jcode::u::now] seq 0 nudges 0 model_ms 0 tool_ms 0 idle_ms 0 paused 0 \
        job "" instance "" instance_type "" launched 0 deadline 0 instance_usd "" interrupts 0 saves {} rseq 0 \
        max_usd [dict get $o max_usd] price [dict get $o price] market "" restarts 0 prior_usd "" callsign "" ticket ""]
    foreach k {idle_timeout exec_timeout mem write env checks base} { dict set A($id) $k [dict get $o $k] }
    set M($id) {}
    set Iso($id) $iso
    jcode::u::spit [file join [Dir $id] brief.txt] [dict get $o brief] 0o600
    SaveMeta $id
    SaveMessages $id
    Log $id brief [dict get $o brief]
    coroutine [Co $id] jcode::agent::Loop $id [dict get $o brief]
    return $id
}

proc jcode::agent::Co {id} { return ::jcode::agent::co_$id }

# Starts an agent at the level cloud: its loop runs on an instance, and a
# poll mirrors its transcript and meta (lib/cloud.tcl).
# The callsigns of the cloud agents: bird names, plain ASCII. An agent
# keeps its callsign for the life of its job, also across a restart; a
# callsign is free again when its agent ends.
namespace eval jcode::agent {
    variable birds {kestrel osprey heron swift merlin wren tern harrier plover egret lark pipit dunlin avocet curlew
        fulmar gannet shrike martin siskin linnet finch robin thrush raven rook jackdaw magpie jay starling
        sparrow bunting warbler chiffchaff whinchat stonechat wheatear redstart nightjar hoopoe kingfisher bittern
        crane stork ibis spoonbill grebe coot moorhen rail crake snipe woodcock godwit whimbrel sanderling
        knot ruff stint redshank greenshank sandpiper turnstone oystercatcher lapwing skua petrel shearwater
        puffin guillemot razorbill eider teal wigeon pintail garganey shoveler pochard scaup goldeneye smew
        goosander merganser kite buzzard goshawk hobby peregrine owl}
}

proc jcode::agent::Callsign {} {
    variable A
    variable birds
    set used {}
    foreach id [array names A] {
        if {[dict exists $A($id) callsign] && [dict get $A($id) state] in {running queued asks}} { lappend used [dict get $A($id) callsign] }
    }
    foreach b $birds { if {$b ni $used} { return $b } }
    for {set n 2} {1} {incr n} { foreach b $birds { if {"$b$n" ni $used} { return $b$n } } }
}

# The ticket of a cloud job: REPO#ISSUE, or REPO.
proc jcode::agent::Ticket {id o dir} {
    if {[catch {jcode::cloud::Labels $id [dict merge {command "" model ""} $o] $dir} l]} { return "" }
    set t [dict get $l jcode:repo]
    if {[dict get $l jcode:issue] ne "none"} { append t #[dict get $l jcode:issue] }
    return $t
}

proc jcode::agent::StartCloud {o dir} {
    variable A
    variable M
    set why [jcode::isolate::check cloud]
    if {$why ne ""} { error $why }
    set id [NextId 1]
    set o [dict replace $o dir $dir]
    if {![dict exists $o callsign] || [dict get $o callsign] eq ""} { dict set o callsign [Callsign] }
    if {[catch {jcode::cloud::begin $id $o} c]} {
        if {![jcode::cloud::waitsForRoom $c]} { error [jcode::cloud::Redact $c] }
        # No Spot room now: the job waits in the queue, and the daemon
        # starts it when an instance of jcode ends.
        set c [dict create base "" job "" instance "" instance_type "" market "" launched 0 deadline 0 why $c]
    }
    NextId
    file mkdir [Dir $id]
    Record $id $o $c
    return $id
}

# Makes the meta of the cloud agent ID from the options O and the job C
# (from jcode::cloud::begin, or a job of the queue with no instance).
proc jcode::agent::Record {id o c} {
    variable A
    variable M
    set dir [dict get $o dir]
    set queued [expr {[dict get $c job] eq ""}]
    set A($id) [dict create id $id model [dict get $o model] dir $dir level cloud \
        net 1 run [dict get $o run] state running reason "" question "" report "" turns 0 \
        max_turns [dict get $o max_turns] tokens 0 max_tokens [dict get $o max_tokens] \
        max_out [dict get $o max_out] in 0 out 0 cache_read 0 cache_write 0 created [jcode::u::now] \
        updated [jcode::u::now] seq 0 nudges 0 model_ms 0 tool_ms 0 idle_ms 0 paused 0 \
        idle_timeout [dict get $o idle_timeout] exec_timeout [dict get $o exec_timeout] mem "" write {} \
        env [expr {[dict exists $o env] ? [dict get $o env] : {}}] checks {} \
        base [dict get $c base] job [dict get $c job] instance [dict get $c instance] instance_type [dict get $c instance_type] \
        launched [dict get $c launched] deadline [dict get $c deadline] instance_usd "" interrupts 0 \
        saves [expr {[dict exists $o save] ? [dict keys [dict get $o save]] : {}}] rseq 0 \
        max_usd [dict get $o max_usd] price [dict get $o price] market [dict get $c market] restarts 0 prior_usd "" \
        callsign [dict get $o callsign] ticket [Ticket $id $o $dir]]
    set M($id) {}
    jcode::u::spit [file join [Dir $id] brief.txt] [dict get $o brief] 0o600
    if {$queued} {
        dict set A($id) state queued
        dict set A($id) reason [jcode::cloud::Redact [dict get $c why]]
        jcode::u::spit [file join [Dir $id] queued.json] [jcode::u::jo opts [jcode::u::js $o]] 0o600
        SaveMeta $id
        Log $id brief [dict get $o brief]
        Log $id note "cloud: the job waits for Spot room: [dict get $A($id) reason]"
        after 1000 jcode::cloud::Queue
        return
    }
    SaveMeta $id
    Log $id brief [dict get $o brief]
    Launched $id $c
}

# The note of a launch, and the watch of the job.
proc jcode::agent::Launched {id c} {
    Log $id note "cloud: the instance [dict get $c instance] ([dict get $c instance_type], [dict get $c market]) runs the job; time limit [expr {([dict get $c deadline] - [dict get $c launched]) / 60}] min"
    jcode::cloud::watch $id
}

# Starts the queued cloud agent ID. Gives 1 when it has an instance, 0
# when it still waits for room. Another error fails the agent.
proc jcode::agent::dequeue {id} {
    variable A
    set f [file join [Dir $id] queued.json]
    if {![file exists $f]} { return 1 }
    set o [dict get [jcode::u::parse [jcode::u::slurp $f]] opts]
    if {[catch {jcode::cloud::begin $id $o} c]} {
        if {[jcode::cloud::waitsForRoom $c]} { return 0 }
        file delete $f
        Finish $id failed "the launch failed: [jcode::cloud::Redact $c]"
        return 1
    }
    file delete $f
    foreach k {base job instance instance_type market launched deadline} { dict set A($id) $k [dict get $c $k] }
    dict set A($id) state running
    dict set A($id) reason ""
    SaveMeta $id
    Launched $id $c
    return 1
}

# Starts the cloud agent ID again after a Spot interruption, on a new
# instance, from the commit START that holds its work so far.
# WHY is spot (a Spot interruption: the work is the WIP commit START) or
# dead (the worker sent no heartbeat: the job starts again from its
# base on TYPE, a larger instance).
proc jcode::agent::restart {id start usd {why spot} {type ""}} {
    variable A
    set note [dict get {
        spot "A Spot interruption stopped an earlier run of this task. Its work is the last commit (WIP) of the branch; the text of that commit has its state. Read `git show --stat HEAD` first, and go on from there."
        spotnew "A Spot interruption stopped an earlier run of this task before it made a change. Start again, and commit early."
        dead "An earlier run of this task stopped: its instance did not answer for 3 min, most likely out of memory. Its work did not come back. This instance is larger. Run one build or one test suite at a time."
    } $why]
    set o [dict create model [dict get $A($id) model] dir [dict get $A($id) dir] run [dict get $A($id) run] \
        max_turns [dict get $A($id) max_turns] max_tokens [dict get $A($id) max_tokens] max_out [dict get $A($id) max_out] \
        idle_timeout [dict get $A($id) idle_timeout] exec_timeout [dict get $A($id) exec_timeout] \
        max_usd [dict get $A($id) max_usd] price [dict get $A($id) price] base [dict get $A($id) base] start $start \
        callsign [dict get $A($id) callsign] \
        instance_type [expr {$type ne "" ? $type : [dict get $A($id) instance_type]}] \
        env [dict get $A($id) env] \
        brief "[jcode::u::slurp [file join [Dir $id] brief.txt]]\n\n$note"]
    dict incr A($id) restarts
    dict set A($id) rseq 0
    dict set A($id) instance_usd ""
    set prior [expr {[dict exists $A($id) prior_usd] && [dict get $A($id) prior_usd] ne "" ? [dict get $A($id) prior_usd] : 0.0}]
    dict set A($id) prior_usd [expr {$prior + $usd}]
    jcode::u::spit [file join [Dir $id] queued.json] [jcode::u::jo opts [jcode::u::js $o]] 0o600
    dict set A($id) state queued
    if {$why in {spot spotnew}} {
        dict set A($id) reason "a restart after a Spot interruption"
        SaveMeta $id
        Log $id note "cloud: a Spot interruption ended the instance; the work is on the branch jcode/$id; the job starts again on a new instance"
    } else {
        dict set A($id) reason "a restart on $type: the worker did not answer"
        SaveMeta $id
        Log $id note "cloud: the worker sent no heartbeat for 3 min; jcode ended the instance; the job starts again on $type"
    }
    # After the end of the poll of the old job.
    after 0 jcode::cloud::Queue
}

# The entries of the transcript of the worker of a cloud agent: each one
# after the last that the daemon copied, with its time, and a number of
# the local transcript.
proc jcode::agent::mirror {id entries} {
    variable A
    foreach e $entries {
        if {[dict get $e n] <= [dict get $A($id) rseq]} continue
        if {[dict get $e kind] eq "brief"} {
            dict set A($id) rseq [dict get $e n]
            continue
        }
        Log $id [dict get $e kind] [dict get $e text] [dict get $e t]
        dict set A($id) rseq [dict get $e n]
    }
    SaveMeta $id
}

# The meta R of the worker of a cloud agent: its state and its counts.
proc jcode::agent::remote {id r} {
    variable A
    variable Hold
    # After a send, the state of the worker is old until it logs the
    # message: its seq is past the seq of the send.
    if {[info exists Hold($id)]} {
        if {[dict exists $r seq] && [dict get $r seq] > $Hold($id)} {
            unset Hold($id)
        } else {
            dict unset r state
            dict unset r reason
            dict unset r question
        }
    }
    foreach k {state reason question report turns tokens in out cache_read cache_write model_ms tool_ms idle_ms paused nudges} {
        if {[dict exists $r $k]} { dict set A($id) $k [dict get $r $k] }
    }
    dict set A($id) updated [jcode::u::now]
    SaveMeta $id
    Notify $id
}

# The end of a cloud job: the cost of the instance, a note, and STATE
# when the worker gave none.
proc jcode::agent::cloudEnd {id state why usd} {
    variable A
    set why [jcode::cloud::Redact $why]
    if {[dict get $A($id) prior_usd] ne ""} { set usd [format %.4f [expr {$usd + [dict get $A($id) prior_usd]}]] }
    dict set A($id) instance_usd $usd
    if {$state ne ""} {
        dict set A($id) state $state
        dict set A($id) reason $why
        dict set A($id) question ""
    } elseif {[dict get $A($id) state] in {running asks stalled}} {
        dict set A($id) state stopped
        dict set A($id) reason "the job ended with no answer"
    }
    dict set A($id) updated [jcode::u::now]
    Log $id note "cloud: $why; the instance cost $usd USD"
    SaveMeta $id
    Notify $id
    # An instance ended: a queued job can have room now.
    after 0 jcode::cloud::Queue
}

# A text of the coordinator or of the owner for the agent.
proc jcode::agent::send {id text {from cli}} {
    variable A
    variable P
    variable Await
    if {[string trim $text] eq ""} { error "an empty message" }
    set st [dict get $A($id) state]
    if {$st in {stopped capped}} { error "the agent $id is $st" }
    if {[dict get $A($id) level] eq "cloud"} {
        if {[dict get $A($id) instance_usd] ne ""} { error "the cloud job of $id ended: start a new agent" }
        jcode::cloud::message $id $text $from
        # The worker goes on with the message: a wait waits for its
        # next state.
        variable resumable
        variable Hold
        set Hold($id) [dict get $A($id) rseq]
        if {$st in $resumable} { SetState $id running }
        return
    }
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
            coroutine $co jcode::agent::Loop $id $text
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

proc jcode::agent::Reopen {id} {
    variable A
    variable Iso
    if {[info exists Iso($id)]} return
    set m $A($id)
    file mkdir [file join [Dir $id] run]
    set Iso($id) [jcode::isolate::open [dict get $m level] [dict get $m dir] [dict get $m net] [Mode [dict get $m run]] \
        [dict replace [IsoOpts $m] scratch [file join [Dir $id] run]]]
}

proc jcode::agent::CloseIso {id} {
    variable Iso
    if {[info exists Iso($id)]} {
        jcode::isolate::close $Iso($id)
        unset Iso($id)
    }
}

# 1 when the error of a model call can pass with a retry.
proc jcode::agent::Transient {err} {
    regexp -nocase {thrott|too many|rate|429|500|502|503|504|unavailable|timeout|timed out|reset|connection|internal|overload|temporar} $err
}

proc jcode::agent::Mode {run} { expr {$run eq "off" ? "all" : $run} }

proc jcode::agent::IsoOpts {o} {
    dict create write [dict get $o write] env [dict get $o env] mem [dict get $o mem] \
        idle [dict get $o idle_timeout] limit [dict get $o exec_timeout]
}

# A work folder that is a git worktree has its git folder outside: a
# commit then fails in the sandbox. The start fails with the reason
# unless WRITE has the git folders.
proc jcode::agent::GitCheck {dir write level} {
    set g [file join $dir .git]
    if {![file isfile $g]} return
    if {![regexp {^gitdir:\s*(\S.*?)\s*$} [string trim [jcode::u::slurp $g]] -> gd]} return
    if {[file pathtype $gd] ne "absolute"} { set gd [file join $dir $gd] }
    set need [list [jcode::paths::real $gd]]
    set cf [file join $gd commondir]
    if {[file exists $cf]} {
        set c [string trim [jcode::u::slurp $cf]]
        if {[file pathtype $c] ne "absolute"} { set c [file join $gd $c] }
        lappend need [jcode::paths::real $c]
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

proc jcode::agent::stop {id} {
    variable A
    set st [dict get $A($id) state]
    if {$st in {stopped capped}} return
    if {$st eq "queued"} {
        file delete [file join [Dir $id] queued.json]
        Finish $id stopped "stopped by a request in the queue"
        return
    }
    if {[dict get $A($id) level] eq "cloud"} {
        # The worker stops the agent and puts its result; the poll ends it.
        if {[dict get $A($id) instance_usd] eq ""} { jcode::cloud::control $id 1 [dict get $A($id) interrupts] }
        return
    }
    Finish $id stopped "stopped by a request"
}

# Stops the command that the agent runs now; the agent goes on, and the
# tool result says that the coordinator stopped it. Gives 0 when no
# command runs.
proc jcode::agent::interrupt {id} {
    variable A
    if {[dict get $A($id) state] ne "running"} { return 0 }
    if {[dict get $A($id) level] eq "cloud"} {
        dict incr A($id) interrupts
        SaveMeta $id
        jcode::cloud::control $id 0 [dict get $A($id) interrupts]
        return 1
    }
    set co [Co $id]
    if {![info exists ::jcode::isolate::busy($co)] || $::jcode::isolate::busy($co) eq ""} { return 0 }
    Log $id state "interrupt: the coordinator stops the running command"
    jcode::isolate::kill $co "stopped by the coordinator"
    return 1
}

proc jcode::agent::End {id reason} { Finish $id capped $reason }

# The USD of the model calls of the meta M at its price: a dict in, out,
# cache_read, and cache_write, in USD for each 1M tokens.
proc jcode::agent::Usd {m} {
    set usd 0.0
    foreach k {in out cache_read cache_write} {
        if {[dict exists $m price $k]} { set usd [expr {$usd + [dict get $m $k] * double([dict get $m price $k]) / 1e6}] }
    }
    return $usd
}

proc jcode::agent::Finish {id state reason} {
    variable A
    variable Iso
    variable Await
    set co [Co $id]
    jcode::isolate::kill $co
    if {[info exists Iso($id)]} { jcode::isolate::close $Iso($id); unset Iso($id) }
    set Await($id) 0
    dict set A($id) state $state
    dict set A($id) reason $reason
    dict set A($id) question ""
    dict set A($id) updated [jcode::u::now]
    SaveMeta $id
    Log $id state "$state: $reason"
    # A coroutine cannot delete itself while it runs: the next event does.
    if {[llength [info commands $co]] && [info coroutine] ne $co} {
        rename $co {}
    } elseif {[info coroutine] eq $co} {
        after 0 [list catch [list rename $co {}]]
    }
}

proc jcode::agent::SetState {id state {reason ""} {question ""}} {
    variable A
    # The idle time: from a stop of the loop (a question, a report, a
    # failure) to the next run.
    set now [jcode::u::now]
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
    dict set A($id) updated [jcode::u::now]
    SaveMeta $id
    Notify $id
}

# Calls each waiter of the agent: the long polls of `wait` and of the web
# page.
proc jcode::agent::Notify {id} {
    variable Waiters
    if {![info exists Waiters($id)]} return
    set ws $Waiters($id)
    set Waiters($id) {}
    foreach w $ws { after 0 $w }
}

proc jcode::agent::onChange {id cmd} {
    variable Waiters
    lappend Waiters($id) $cmd
}

proc jcode::agent::dropWaiter {id cmd} {
    variable Waiters
    if {[info exists Waiters($id)]} {
        set Waiters($id) [lsearch -all -inline -exact -not $Waiters($id) $cmd]
    }
}

# The tool uses of the last message when it is a reply of the model.
proc jcode::agent::LastUses {id} {
    variable M
    if {[llength $M($id)] == 0} { return {} }
    set t [ztcl::json parse -typed [lindex $M($id) end]]
    if {[jcode::u::tval [jcode::u::tget $t role]] ne "assistant"} { return {} }
    set uses {}
    foreach b [lindex [jcode::u::tget $t content] 1] {
        set u [jcode::u::tget $b toolUse]
        if {$u ne ""} { lappend uses [list [jcode::u::tval [jcode::u::tget $u toolUseId]] [jcode::u::tval [jcode::u::tget $u name]]] }
    }
    return $uses
}

proc jcode::agent::Result {useId ok text} {
    set r [jcode::u::jo toolUseId [jcode::u::js $useId] content [jcode::u::ja [jcode::u::jo text [jcode::u::js $text]]]]
    if {!$ok} { set r [jcode::u::jo toolUseId [jcode::u::js $useId] content [jcode::u::ja [jcode::u::jo text [jcode::u::js $text]]] status [jcode::u::js error]] }
    jcode::u::jo toolResult $r
}

# Adds the next user message: the held tool results, an answer or a note
# for each other open tool use, the texts that came while the agent ran,
# and INPUT.
proc jcode::agent::AddUser {id input {why ""}} {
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
        foreach t $P($id) { lappend blocks [jcode::u::jo text [jcode::u::js "A message of the coordinator: $t"]] }
        set P($id) {}
    }
    if {$input ne "" && !$answered} { lappend blocks [jcode::u::jo text [jcode::u::js $input]] }
    if {[llength $blocks] == 0} return
    # Two user messages in a row are one message for the Converse API.
    if {[llength $M($id)] > 0} {
        set last [ztcl::json parse -typed [lindex $M($id) end]]
        if {[jcode::u::tval [jcode::u::tget $last role]] eq "user"} {
            set old [lmap b [lindex [jcode::u::tget $last content] 1] { ztcl::json encode -typed $b }]
            set blocks [concat $old $blocks]
            set M($id) [lrange $M($id) 0 end-1]
        }
    }
    lappend M($id) [jcode::u::jo role [jcode::u::js user] content [jcode::u::jl $blocks]]
    SaveMessages $id
}

# No catch of ztcl may span a yield: in ztcl 1.0.0-beta.7 the resume of
# a coroutine from the event loop inside such a catch ends the process.
# So the loop has no catch around it. An error of the loop goes to
# `bgerror`, and Reap ends each running agent whose loop is gone.
# The output cap of the model calls of the meta M: {first limit}. A reply
# that stops at the cap with no text and no tool call gets twice the cap
# on the next call, up to the limit. Ergo starts at 8192 and goes up
# once, to 16384: a larger cap paid for reasoning with no result.
proc jcode::agent::Caps {m} {
    variable outLimit
    set out [dict get $m max_out]
    if {[string match *ergo* [dict get $m model]]} { return [list [expr {max(8192, $out)}] 16384] }
    list $out [expr {max($outLimit, $out)}]
}

# The guards against a waste of money, for each run of the loop:
# maxEmpty replies in a row with no text and no tool call stop the
# agent (stuck); the same tool call with the same input sameNote times
# in a row gives the agent a note, and sameStop times stops it.
namespace eval jcode::agent {
    # The context: a tool result keeps at most outMax characters (its
    # head and its tail). When the input of a call passes compactAt
    # tokens, the history becomes the brief, a summary of the work, and
    # the last call with its results. The prefix stays the same between
    # two compactions, so the prompt cache works.
    variable outMax 8000
    variable compactAt 60000
    # The product: with no edit by turn noEdit, or no commit by turn
    # noCommit, the agent stops; at turn commitNote with no commit it
    # gets a note. Each count starts at the start of the run.
    variable noEdit 25
    variable commitNote 40
    variable noCommit 60
    variable maxEmpty 3
    variable sameNote 3
    variable sameStop 5
}

# TEXT cut to outMax characters: its head and its tail, with a note.
proc jcode::agent::Cut {text} {
    variable outMax
    set n [string length $text]
    if {$n <= $outMax} { return $text }
    set head [expr {$outMax * 5 / 8}]
    set tail [expr {$outMax * 3 / 8}]
    return "[string range $text 0 $head-1]\n\n… jcode cut [expr {$n - $head - $tail}] characters here: read a smaller part …\n\n[string range $text end-[expr {$tail - 1}] end]"
}

# Replaces the history of ID with the brief and a summary of the work,
# then the last call of the model and its results. Gives 0 when the
# history has no such form.
proc jcode::agent::Compact {id} {
    variable M
    set msgs $M($id)
    if {[llength $msgs] < 5} { return 0 }
    set last [jcode::u::parse [lindex $msgs end-1]]
    set next [jcode::u::parse [lindex $msgs end]]
    if {[dict get $last role] ne "assistant" || [dict get $next role] ne "user"} { return 0 }
    set brief {}
    foreach b [dict get [jcode::u::parse [lindex $msgs 0]] content] {
        if {[dict exists $b text]} { lappend brief [dict get $b text] }
    }
    set calls {}
    set files {}
    set notes {}
    foreach raw [lrange $msgs 1 end-2] {
        set msg [jcode::u::parse $raw]
        if {[dict get $msg role] ne "assistant"} continue
        foreach b [dict get $msg content] {
            if {[dict exists $b text] && [string trim [dict get $b text]] ne ""} { lappend notes [jcode::u::line [dict get $b text] 300] }
            if {![dict exists $b toolUse]} continue
            set name [dict get $b toolUse name]
            set in [dict get $b toolUse input]
            set arg ""
            foreach k {command path pattern name} { if {[dict exists $in $k]} { set arg [dict get $in $k]; break } }
            lappend calls "- $name [jcode::u::line $arg 160]"
            if {$name in {write_file edit_file} && [dict exists $in path] && [dict get $in path] ni $files} { lappend files [dict get $in path] }
        }
    }
    set text "[join $brief \n]\n\n## The work so far\n\njcode compacted the history of this task to keep each call small: the older tool results are gone. The files on disk and your commits hold the work. Read a file again when you need it.\n\nThe last tool calls, oldest first:\n[join [lrange $calls end-59 end] \n]"
    if {[llength $files]} { append text "\n\nThe files that you changed: [join $files {, }]" }
    if {[llength $notes]} { append text "\n\nYour last notes:\n[join [lmap n [lrange $notes end-5 end] { string cat "- " $n }] \n]" }
    set M($id) [list [jcode::u::jo role [jcode::u::js user] content [jcode::u::ja [jcode::u::jo text [jcode::u::js $text]]]] \
        [lindex $msgs end-1] [lindex $msgs end]]
    SaveMessages $id
    return 1
}

# The commits in DIR since the commit FROM, or -1 when DIR has no git.
proc jcode::agent::Commits {dir from} {
    if {$from eq "" || [catch {exec git -C $dir rev-list --count $from..HEAD 2>/dev/null} n]} { return -1 }
    return [string trim $n]
}

proc jcode::agent::Head {dir} {
    if {[catch {exec git -C $dir rev-parse HEAD 2>/dev/null} h]} { return "" }
    string trim $h
}

proc jcode::agent::Loop {id input {why ""}} {
    Run $id $input $why
}

proc jcode::agent::Reap {msg} {
    variable A
    foreach id [array names A] {
        if {[dict get $A($id) state] eq "running" && [llength [info commands [Co $id]]] == 0} {
            Finish $id failed "fault: [jcode::u::line $msg 300]"
        }
    }
}

proc ::bgerror {msg} {
    puts stderr "background error: [jcode::u::line $msg 300]"
    catch {jcode::agent::Reap $msg}
}

# A reply with no tool call: an empty reply, a tool call written as
# text, or text only. The agent gets a note and goes on, up to
# maxNudges replies in a row; then its state is stalled. Gives 1 when
# the loop goes on. An empty reply is not kept: the Converse API takes
# no message with no content.
proc jcode::agent::Nudge {id r} {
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

proc jcode::agent::Run {id input {why ""}} {
    variable A
    variable M
    variable H
    variable Iso
    variable Await
    variable system
    variable maxEmpty
    variable sameNote
    variable sameStop
    variable compactAt
    variable noEdit
    variable commitNote
    variable noCommit
    set empty 0
    set lastCall ""
    set same 0
    set lastIn 0
    set edits 0
    set startTurn [dict get $A($id) turns]
    set startHead [Head [dict get $A($id) dir]]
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
            if {[dict get $m max_usd] ne "" && [Usd $m] >= [dict get $m max_usd]} {
                End $id "the cap of [dict get $m max_usd] USD is reached ([format %.4f [Usd $m]] USD)"
                return
            }
            if {$lastIn > $compactAt && [Compact $id]} {
                Log $id note "context: the last call had $lastIn input tokens; jcode compacted the history to the brief, a summary, and the last call"
                set lastIn 0
            }
            lassign [Caps $m] capFirst capLimit
            set req [dict create system $system messages $M($id) \
                tools [jcode::tools::config [expr {[dict get $m run] ne "off"}] [dict keys [dict get $m checks]]] \
                maxTokens [expr {min($capFirst << $boost, $capLimit)}] turn [dict get $m turns] dir [Dir $id]]
            variable retries
            variable retryMs
            set wait $retryMs
            for {set try 0} {1} {incr try} {
                dict set req turn [dict get $A($id) turns]
                set t0 [clock milliseconds]
                set r [jcode::provider::call [dict get $m model] $req]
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
                SetState $id failed "the model call failed: [jcode::u::line [dict get $r error] 160]. Send a text to try again"
                break
            }
            # The token cap counts each token of the call: the input, the
            # output, and the reads and writes of the prompt cache.
            foreach k {in out cache_read cache_write} {
                dict incr A($id) $k [dict get $r $k]
                dict incr A($id) tokens [dict get $r $k]
            }
            set lastIn [expr {[dict get $r in] + [dict get $r cache_read] + [dict get $r cache_write]}]
            foreach t [dict get $r texts] { Log $id agent $t }
            if {[llength [dict get $r uses]] == 0 && [string trim [join [dict get $r texts] ""]] eq ""} {
                if {[incr empty] >= $maxEmpty} {
                    Log $id note "stuck: $empty replies in a row had no text and no tool call; jcode stops the agent"
                    End $id "stuck: $empty replies in a row had no text and no tool call"
                    return
                }
            } else {
                set empty 0
            }
            if {[llength [dict get $r uses]] == 0} {
                set cap [dict get $req maxTokens]
                if {[dict get $r stop] eq "max_tokens" && [string trim [join [dict get $r texts] ""]] eq "" && $cap < $capLimit} {
                    incr boost
                    Log $id note "the reply stopped at the output cap of $cap tokens with no text and no tool call (the reasoning used the cap): the next call has [expr {min($cap * 2, $capLimit)}]"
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
                set call "$name [ztcl::json encode -auto $in]"
                set same [expr {$call eq $lastCall ? $same + 1 : 1}]
                set lastCall $call
                Log $id tool "$name [jcode::u::line [ztcl::json encode -auto $in] 300]"
                set t1 [clock milliseconds]
                if {$name eq "run" && [dict get $A($id) run] eq "off"} {
                    set t [dict create ok 0 text "error: the run tool is off for this agent"]
                } else {
                    set t [jcode::tools::call [dict get $A($id) dir] $Iso($id) $name $in [dict get $A($id) checks]]
                }
                dict incr A($id) tool_ms [expr {[clock milliseconds] - $t1}]
                SaveMeta $id
                if {$name in {write_file edit_file} && [dict get $t ok]} { incr edits }
                if {$same == $sameNote} {
                    Log $id note "loop: the same tool call with the same input $same times in a row; the agent gets a note"
                    dict set t text "[dict get $t text]\n\nNote of jcode: this is the same call with the same input $same times in a row. It gives the same result. Change the approach, or call ask_coordinator."
                }
                Log $id result "[expr {[dict get $t ok] ? "ok" : "fail"}]: [dict get $t text]"
                lappend H($id) $useId [Result $useId [dict get $t ok] [Cut [dict get $t text]]]
                set lastT [list $useId $t]
                if {$same >= $sameStop} break
            }
            # The product: an agent that makes no edit, or no commit, stops.
            set turns [expr {[dict get $A($id) turns] - $startTurn}]
            set commits [Commits [dict get $A($id) dir] $startHead]
            if {$commits >= 0} {
                if {$turns >= $noEdit && $edits == 0 && $commits == 0
                        && [catch {exec git -C [dict get $A($id) dir] status --porcelain 2>/dev/null} dirty] == 0 && [string trim $dirty] eq ""} {
                    Log $id note "no product: no edit in $turns turns; jcode stops the agent"
                    End $id "no product: no edit in $turns turns"
                    return
                }
                if {$turns >= $noCommit && $commits == 0} {
                    Log $id note "no product: no commit in $turns turns; jcode stops the agent"
                    End $id "no product: no commit in $turns turns"
                    return
                }
                if {$turns >= $commitNote && $commits == 0 && ![info exists noted] && [info exists lastT] && [llength $H($id)]} {
                    set noted 1
                    Log $id note "no commit in $turns turns: the agent gets a note"
                    lassign $lastT u t
                    lset H($id) end [Result $u [dict get $t ok] "[Cut [dict get $t text]]\n\nNote of jcode: $turns turns and no commit. Commit the work that you have now (git add, git commit). With no commit by turn $noCommit, jcode stops this task."]
                }
            }
            if {$same >= $sameStop} {
                Log $id note "stuck: the same tool call with the same input $same times in a row; jcode stops the agent"
                End $id "stuck: the same tool call with the same input $same times in a row"
                return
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
