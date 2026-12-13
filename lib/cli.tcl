# SPDX-License-Identifier: MIT
#
# The command line. `parse` reads the words into a plan dict with no
# host access. The other commands are clients of the daemon: they read
# the port and the token of the state folder and call the HTTP API.
#
# The output is short for a coordinator that pays for each token: one
# line for each item. Text of an agent is data: it goes to the terminal
# with each control character replaced, and no code runs it.

namespace eval jcode::cli {}

proc jcode::cli::usage {} {
    string map [list %P $::jcode::NAME] {usage: %P [TEXT] | %P -c | %P ls | %P config [KEY [VALUE]]
  %P                                    a chat with a new agent in this folder
  %P "fix the failing test"             the same, with a first message
  %P -c                                 the chat of the last agent of this folder
  %P ls                                 the agents, this folder first
  %P config [KEY [VALUE]]               the settings: model, isolation, run
       %P COMMAND ...
  %P serve [--port N] [--secret-login]  run the daemon (127.0.0.1 only)
  %P secret [--new]                     the file of the shared secret of the web sign-in; --new makes a new one and ends each session
  %P start --dir D --model M --brief FILE [--isolation none|process|vm|cloud] [--net]
        [--run off|all|WORD,WORD] [--max-turns N] [--max-tokens N] [--max-out N]
        [--idle-timeout S] [--exec-timeout S] [--mem SIZE] [--write PATH]... [--env K=V]...
        [--check NAME=COMMAND]... [--clone URL|PATH --branch NAME [--seed-cache DIR]] [--instance-type T] [--save-cache NAME=DIR]... [--max-usd N] [--size S|M|L] [--pack N] [--yes-on-demand] [--market spot|on-demand|spot-then-on-demand]
  %P list                               the agents, one line each
  %P send ID TEXT...                    a message to the agent (TEXT - reads stdin)
  %P read ID [--since N] [--full] [--json]  the new transcript entries
  %P tail ID [--since N]                follow the transcript
  %P ask ID                             the full question of the agent
  %P wait ID [--timeout S]              wait until the agent is not running
  %P interrupt ID                       stop the running command; the agent goes on
  %P cost ID                            a Markdown table of tokens, USD, and times
  %P diff ID                            the changes since the start commit
  %P stop ID                            stop the agent
States: queued (waits for Spot room), running, asks, done, stalled, failed (send goes on), capped, stopped.
  %P pr ID --issue N [--dry-run] [--note TEXT]pushes the commits of ID as jcode/N-SLUG and opens a pull request
  %P cloud run --dir D --command CMD --out DIR [--script F] [--result PATH] [--name NAME] [--market M [--yes-on-demand]]
        [--instance-type T] [--limit S] [--disk GB] [--env K=V]... [--save-cache NAME=DIR]...
                                       one command on one instance, with no model
  %P cloud ls | reap                   the instances of the level cloud; reap ends each one past its deadline
  %P coordinate --dir D [--every S] [--send CMD] [--once]  runs `./dev coord tick` in D each S s (60), with no model; CMD gets WORKER TEXT
  %P tui                                the terminal client
  %P gui                                the window client (ztk)
Options of each command: --state DIR (the state folder).}
}

# The commands of the API, for main.tcl: another first word is a chat.
proc jcode::cli::commands {} {
    list serve start list send read wait stop tui gui help tail ask interrupt cost diff cloud worker pr secret coordinate
}

# Reads ARGV into a plan: a dict with cmd, state, and the options.
proc jcode::cli::parse {argv home} {
    set plan [dict create cmd "" state "" home $home args {}]
    set flags {--secret-login 0 --new 0 --port 1 --bind 1 --dir 1 --model 1 --brief 1 --isolation 1 --net 0 --run 1
        --max-turns 1 --max-tokens 1 --max-out 1 --since 1 --full 0 --json 0 --timeout 1 --state 1 --home 1
        --idle-timeout 1 --exec-timeout 1 --mem 1 --write 1 --env 1 --check 1 --clone 1 --branch 1 --seed-cache 1
        --instance-type 1 --save-cache 1 --issue 1 --dry-run 0 --command 1 --script 1 --result 1 --limit 1 --disk 1 --out 1 --max-usd 1 --market 1 --yes-on-demand 0 --note 1 --pack 1 --name 1 --size 1 --every 1 --send 1 --once 0}
    # The flags that can come more than once: a list.
    set many {--write --env --check --save-cache}
    set rest {}
    for {set i 0} {$i < [llength $argv]} {incr i} {
        set w [lindex $argv $i]
        if {[dict exists $flags $w]} {
            set k [string range $w 2 end]
            if {[dict get $flags $w]} {
                if {$i + 1 >= [llength $argv]} { error "$w needs a value" }
                if {$w in $many} {
                    dict lappend plan $k [lindex $argv [incr i]]
                } else {
                    dict set plan $k [lindex $argv [incr i]]
                }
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
    set need {serve 0 start 0 list 0 send 2 read 1 wait 1 stop 1 tui 0 gui 0 help 0
        tail 1 ask 1 interrupt 1 cost 1 diff 1 cloud 1 pr 1 secret 0 coordinate 0}
    if {![dict exists $need $cmd]} { error "unknown command \"$cmd\"\n[usage]" }
    if {[llength $rest] < [dict get $need $cmd]} { error [usage] }
    if {$cmd eq "coordinate"} {
        if {![dict exists $plan dir]} { error "coordinate needs --dir" }
        if {![file isdirectory [dict get $plan dir]]} { error "no folder [dict get $plan dir] for --dir" }
        if {[dict exists $plan every] && ![string is double -strict [dict get $plan every]]} { error "--every needs a number of seconds" }
    }
    if {$cmd eq "start"} {
        foreach k {dir model brief} { if {![dict exists $plan $k]} { error "start needs --$k" } }
        if {[dict exists $plan clone] != [dict exists $plan branch]} { error "--clone needs --branch, and --branch needs --clone" }
        if {[dict exists $plan seed-cache] && ![dict exists $plan clone]} { error "--seed-cache needs --clone" }
        if {[dict exists $plan mem]} { dict set plan mem [Size [dict get $plan mem]] }
        foreach k {env check save-cache} {
            foreach kv [expr {[dict exists $plan $k] ? [dict get $plan $k] : {}}] {
                if {![regexp {^[^=]+=.} $kv]} { error "--$k needs NAME=VALUE: $kv" }
            }
        }
    }
    if {[dict get $plan state] eq ""} {
        if {[dict get $plan home] eq ""} { error "give --state DIR" }
        # The state folder of the name roost, when it is the only one.
        set st [file join [dict get $plan home] .local state $::jcode::NAME]
        set old [file join [dict get $plan home] .local state $::jcode::OLD]
        if {![file exists $st] && [file isdirectory $old]} { set st $old }
        dict set plan state $st
    }
    return $plan
}

# A size: N, NK, NM, or NG (powers of 1024). Gives bytes.
proc jcode::cli::Size {text} {
    if {![regexp -nocase {^(\d+)([kmg]?)$} $text -> n u]} { error "a bad size \"$text\": use N, NK, NM, or NG" }
    expr {$n * (1 << (10 * [lsearch {"" k m g} [string tolower $u]]))}
}

# The pairs K=V of a list as a dict.
proc jcode::cli::Pairs {list} {
    set d {}
    foreach kv $list {
        set i [string first = $kv]
        dict set d [string range $kv 0 [expr {$i - 1}]] [string range $kv [expr {$i + 1}] end]
    }
    return $d
}

# Makes the work folder DIR as a clone of SRC (not a worktree) on a new
# branch, and copies the cache SEED in. Gives the start commit.
proc jcode::cli::Clone {src dir branch seed} {
    if {[file exists $dir]} { error "the folder of --dir exists: $dir; --clone makes it" }
    if {![regexp {^[A-Za-z0-9._/-]+$} $branch] || [string match -* $branch]} { error "a bad branch name \"$branch\"" }
    exec git clone --quiet -- $src $dir 2>@1
    exec git -C $dir checkout --quiet -b $branch 2>@1
    if {$seed ne ""} {
        if {![file isdirectory $seed]} { error "no folder $seed for --seed-cache" }
        file copy -- [file normalize $seed] [file join $dir [file tail $seed]]
    }
    string trim [exec git -C $dir rev-parse HEAD]
}

# The port and the token of the daemon of the state folder.
proc jcode::cli::Link {state} {
    set pf [file join $state port]
    set tf [file join $state token]
    if {![file exists $pf] || ![file exists $tf]} { error "no daemon: start it with `$::jcode::NAME serve`" }
    list [string trim [jcode::u::slurp $pf]] [string trim [jcode::u::slurp $tf]]
}

# Calls the API. Gives the parsed JSON of a reply 200, else an error.
proc jcode::cli::call {state method path {body ""}} {
    lassign [Link $state] port token
    if {[catch {jcode::http::request 127.0.0.1 $port $method $path [list Authorization "Bearer $token" Content-Type application/json] $body} r]} {
        error "no daemon on port $port: $r"
    }
    set v [expr {[ztcl::json valid [dict get $r body]] ? [jcode::u::parse [dict get $r body]] : {}}]
    if {[dict get $r status] != 200} {
        set e [expr {[dict exists $v error] ? [dict get $v error] : [dict get $r body]}]
        error "[dict get $r status]: $e"
    }
    return $v
}

# The four token counts: input, output, cache read, cache write.
proc jcode::cli::Tok {m} {
    set out {}
    foreach {k t} {in in out out cache_read cr cache_write cw} {
        lappend out $t[expr {[dict exists $m $k] ? [dict get $m $k] : 0}]
    }
    join $out " "
}

# TEXT on one line, cut at a word end before MAX characters.
proc jcode::cli::Cut {text max} {
    set t [jcode::u::line $text 100000]
    if {[string length $t] <= $max} { return $t }
    set c [string range $t 0 [expr {$max - 1}]]
    set i [string last " " $c]
    if {$i > $max / 2} { set c [string range $c 0 [expr {$i - 1}]] }
    return "$c ..."
}

proc jcode::cli::Short {m {usd ""}} {
    set s "[dict get $m id] [dict get $m state] [dict get $m level] turns [dict get $m turns]/[dict get $m max_turns] tokens [dict get $m tokens] ([Tok $m])"
    if {$usd ne ""} { append s " \$$usd" }
    append s " [dict get $m model] [dict get $m dir]"
    if {[dict exists $m callsign] && [dict get $m callsign] ne ""} { append s " \[[dict get $m callsign]\]" }
    if {[dict get $m question] ne ""} {
        append s " | asks: [Cut [dict get $m question] 200]"
    } elseif {[dict get $m reason] ne ""} {
        append s " | [Cut [dict get $m reason] 120]"
    }
    return $s
}

# The cost dict of the API as a Markdown table.
proc jcode::cli::CostTable {c} {
    set lines [list "| Item | Tokens | USD |" "|---|---:|---:|"]
    set names {in input out output cache_read "cache read" cache_write "cache write"}
    foreach r [dict get $c rows] {
        lappend lines "| [dict get $names [dict get $r kind]] | [dict get $r tokens] | [format %.4f [dict get $r usd]] |"
    }
    lappend lines "| **Total** | | **[format %.4f [dict get $c usd]]** |"
    lappend lines ""
    set idle [expr {[dict exists $c idle_ms] ? [dict get $c idle_ms] : 0}]
    lappend lines "| Model calls | Wall time | In model calls | In tools | Waiting for the coordinator |"
    lappend lines "|---:|---:|---:|---:|---:|"
    lappend lines "| [dict get $c calls] | [Dur [dict get $c wall_ms]] | [Dur [dict get $c model_ms]] | [Dur [dict get $c tool_ms]] | [Dur $idle] |"
    if {![dict get $c priced]} { lappend lines "" "No price for the model [dict get $c model] in config.json." }
    join $lines \n
}

proc jcode::cli::Dur {ms} {
    set s [expr {$ms / 1000}]
    if {$s < 60} { return "${s} s" }
    if {$s < 3600} { return "[expr {$s / 60}] min [expr {$s % 60}] s" }
    return "[expr {$s / 3600}] h [expr {$s % 3600 / 60}] min"
}

proc jcode::cli::Entry {e full} {
    if {$full} { return "[dict get $e n] [dict get $e kind]: [jcode::u::text [dict get $e text]]" }
    return "[dict get $e n] [dict get $e kind]: [jcode::u::line [dict get $e text] 160]"
}

# Runs a client command of the plan. Gives the text to print.
proc jcode::cli::run {plan {stdin ""}} {
    set st [dict get $plan state]
    set a [dict get $plan args]
    switch [dict get $plan cmd] {
        start {
            set brief [jcode::u::slurp [dict get $plan brief]]
            set dir [file normalize [dict get $plan dir]]
            set body {}
            if {[dict exists $plan clone]} {
                set src [dict get $plan clone]
                if {[file isdirectory $src]} { set src [file normalize $src] }
                set seed [expr {[dict exists $plan seed-cache] ? [dict get $plan seed-cache] : ""}]
                lappend body base [jcode::u::js [Clone $src $dir [dict get $plan branch] $seed]]
            }
            # The file of the fake provider is a path of the client.
            set model [dict get $plan model]
            if {[string match fake:* $model]} { set model fake:[file normalize [string range $model 5 end]] }
            lappend body model [jcode::u::js $model] dir [jcode::u::js $dir] brief [jcode::u::js $brief]
            foreach {k key} {idle-timeout idle_timeout exec-timeout exec_timeout mem mem} {
                if {[dict exists $plan $k]} { lappend body $key [jcode::u::jn [dict get $plan $k]] }
            }
            if {[dict exists $plan write]} {
                lappend body write [jcode::u::jl [lmap p [dict get $plan write] { jcode::u::js [file normalize $p] }]]
            }
            foreach {k key} {env env check checks save-cache save} {
                if {[dict exists $plan $k]} {
                    set d [Pairs [dict get $plan $k]]
                    lappend body $key [ztcl::json object {*}[concat {*}[lmap {a b} $d { list $a [jcode::u::js $b] }]]]
                }
            }
            # The size of the ticket sets the caps of turns and USD: S 60
            # and 0.50, M 120 and 1.50, L 200 and 4. A flag of its own wins.
            if {[dict exists $plan size]} {
                set z [string toupper [dict get $plan size]]
                if {![dict exists {S 1 M 1 L 1} $z]} { error "--size takes S, M, or L" }
                foreach {k v} [dict get {S {max-turns 60 max-usd 0.50} M {max-turns 120 max-usd 1.50} L {max-turns 200 max-usd 4}} $z] {
                    if {![dict exists $plan $k]} { dict set plan $k $v }
                }
            }
            foreach {k key} {isolation level run run max-turns max_turns max-tokens max_tokens max-out max_out instance-type instance_type max-usd max_usd market market pack pack issue issue} {
                if {[dict exists $plan $k]} {
                    set v [dict get $plan $k]
                    if {$k eq "run" && $v ni {off all}} { set v [join [split $v ,] " "] }
                    lappend body $key [jcode::u::js $v]
                }
            }
            if {[dict exists $plan net]} { lappend body net [jcode::u::jb 1] }
            if {[dict exists $plan yes-on-demand]} { lappend body yes_on_demand [jcode::u::jb 1] }
            return [dict get [call $st POST /api/agents [jcode::u::jo {*}$body]] id]
        }
        list {
            set out {}
            foreach m [dict get [call $st GET /api/agents] agents] {
                set c [call $st GET /api/agents/[dict get $m id]/cost]
                lappend out [Short $m [expr {[dict get $c priced] ? [format %.2f [dict get $c usd]] : ""}]]
                # A question waits for an answer: it gets its own line.
                if {[dict get $m state] eq "asks"} {
                    set cs [expr {[dict exists $m callsign] && [dict get $m callsign] ne "" ? " ([dict get $m callsign])" : ""}]
                    lappend out "  ASKS [dict get $m id]$cs: [jcode::u::line [dict get $m question] 300]  (answer: jcode send [dict get $m id] TEXT)"
                }
            }
            return [join $out \n]
        }
        ask {
            set m [call $st GET /api/agents/[lindex $a 0]]
            if {[dict get $m question] eq ""} { return "[dict get $m id] [dict get $m state]: no question" }
            return [jcode::u::text [dict get $m question]]
        }
        interrupt {
            return [Short [call $st POST /api/agents/[lindex $a 0]/interrupt]]
        }
        cost {
            return [CostTable [call $st GET /api/agents/[lindex $a 0]/cost]]
        }
        pr {
            if {![dict exists $plan issue]} { error "pr needs --issue N" }
            set id [lindex $a 0]
            return [jcode::pr::run [call $st GET /api/agents/$id] [call $st GET /api/agents/$id/cost] \
                [dict get $plan issue] [dict exists $plan dry-run] [file join $st pr-tmp] \
                [expr {[dict exists $plan note] ? [dict get $plan note] : ""}]]
        }
        coordinate {
            set dir [file normalize [dict get $plan dir]]
            set send [expr {[dict exists $plan send] ? [dict get $plan send] : ""}]
            if {[dict exists $plan once]} { return [join [jcode::coord::tick $dir $send] \n] }
            jcode::coord::loop $dir [expr {[dict exists $plan every] ? [dict get $plan every] : 60}] $send 0
        }
        secret {
            set f [file join $st web-secret]
            if {![dict exists $plan new]} {
                return [expr {[file exists $f] ? "the secret is in $f" : "no secret: start the daemon with --secret-login"}]
            }
            set r [call $st POST /api/secret]
            return "a new secret is in [dict get $r file]; each session of the web page ended"
        }
        cloud {
            switch -- [lindex $a 0] {
                ls {
                    set rows [dict get [call $st GET /api/cloud] instances]
                    if {![llength $rows]} { return "no instance" }
                    return [join [lmap i $rows {
                        set left [expr {[dict get $i deadline] - [clock seconds]}]
                        set age [expr {[dict exists $i launched] && [dict get $i launched] > 0 ? ([clock seconds] - [dict get $i launched]) / 60 : 0}]
                        set name [expr {[dict exists $i name] && [dict get $i name] ne "" ? [dict get $i name] : [dict get $i job]}]
                        format "%s %s %s %s | %s | age %d min | deadline in %d min | %s USD" [dict get $i id] [dict get $i type] [dict get $i state] \
                            $name [expr {[dict exists $i model] && [dict get $i model] ne "" ? [dict get $i model] : "-"}] $age [expr {$left / 60}] \
                            [expr {[dict exists $i usd] ? [dict get $i usd] : "-"}]
                    }] \n]
                }
                reap {
                    set r [dict get [call $st POST /api/cloud/reap] reaped]
                    return [expr {[llength $r] ? "terminated: [join $r { }]" : "no instance past its deadline"}]
                }
                run {
                    foreach k {dir command out} { if {![dict exists $plan $k]} { error "cloud run needs --$k" } }
                    set c [jcode::u::parse [jcode::u::slurp [file join $st config.json]]]
                    if {![dict exists $c cloud]} { error "no `cloud` in [file join $st config.json]" }
                    jcode::cloud::configure [dict get $c cloud] $::jcode::daemon::src $::jcode::daemon::runner [dict get $plan home]
                    set o [dict create dir [file normalize [dict get $plan dir]] command [dict get $plan command]]
                    foreach {k key} {script script result result instance-type instance_type limit limit_s disk disk_gb market market name name} {
                        if {[dict exists $plan $k]} { dict set o $key [dict get $plan $k] }
                    }
                    if {[dict exists $o script]} { dict set o script [file normalize [dict get $o script]] }
                    if {[dict exists $plan yes-on-demand]} { dict set o yes_on_demand 1 }
                    if {[dict exists $plan env]} { dict set o env [Pairs [dict get $plan env]] }
                    if {[dict exists $plan save-cache]} { dict set o save [Pairs [dict get $plan save-cache]] }
                    if {[catch {jcode::cloud::runCmd $o [file normalize [dict get $plan out]]} code]} {
                        puts stderr "jcode: [jcode::cloud::Redact $code]"
                        exit 1
                    }
                    exit $code
                }
                default { error "use: $::jcode::NAME cloud ls | reap | run" }
            }
        }
        diff {
            set m [call $st GET /api/agents/[lindex $a 0]]
            set d [dict get $m dir]
            set base [dict get $m base]
            if {$base eq ""} { set base [string trim [exec git -C $d rev-list --max-parents=0 HEAD]] }
            set out [exec git -C $d diff --stat $base 2>@1]
            append out \n[exec git -C $d status --short 2>@1]
            append out \n[exec git -C $d diff $base 2>@1]
            # A new file that is not in the index: its full text.
            foreach f [split [exec git -C $d ls-files --others --exclude-standard -z] \0] {
                if {$f eq ""} continue
                catch {exec git -C $d diff --no-index -- /dev/null $f 2>@1} t
                regsub {\n?child process exited abnormally$} $t "" t
                append out \n[string trimright $t \n]
            }
            return [string trim $out]
        }
        tail {
            set id [lindex $a 0]
            set since [expr {[dict exists $plan since] ? [dict get $plan since] : 0}]
            while 1 {
                set r [call $st GET /api/agents/$id/read?since=$since&wait=25]
                foreach e [dict get $r entries] {
                    puts [Entry $e 0]
                    set since [dict get $e n]
                }
                flush stdout
                if {[dict get $r state] in {capped stopped}} { return "[dict get $r state]" }
            }
        }
        send {
            set id [lindex $a 0]
            set text [join [lrange $a 1 end] " "]
            if {$text eq "-"} { set text $stdin }
            return [Short [call $st POST /api/agents/$id/send [jcode::u::jo text [jcode::u::js $text]]]]
        }
        read {
            set id [lindex $a 0]
            set since [expr {[dict exists $plan since] ? [dict get $plan since] : 0}]
            if {[dict exists $plan json]} {
                lassign [Link $st] port token
                return [dict get [jcode::http::request 127.0.0.1 $port GET /api/agents/$id/read?since=$since [list Authorization "Bearer $token"]] body]
            }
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
