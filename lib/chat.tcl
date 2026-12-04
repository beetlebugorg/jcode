# SPDX-License-Identifier: MIT
#
# The chat of a person at a terminal, in its line form: `jcode`,
# `jcode TEXT`, `jcode -c`, `jcode ls`, and `jcode config`.
#
# The chat is one more client of the daemon (jcode::cli::call). It
# starts an agent in the current folder with the settings of
# ~/.config/jcode/config.json, polls the transcript, and prints each new
# entry: the text of the model, one row for each tool call, the output
# of a command, and a diff with colors. Each input line is a message or
# a / command. The text of an agent is data: each line goes out with
# each control character replaced (jcode::u::line), and the chat adds
# only SGR colors of its own.
#
# A line client sees no key until Enter. So Esc and then Enter stops
# the running command, and Ctrl-C ends the chat: the agent keeps
# running, and `jcode -c` opens it again. The full-screen chat of
# docs/dev/ux.md waits for the terminal backend of ztcl::tui.

namespace eval jcode::chat {
    variable state ""
    variable id ""
    variable since 0
    variable last ""
    variable sent {}
    variable color 1
    variable pending {}
    # The SGR color of each part.
    variable sgr {you 34 agent 32 tool 90 ok 32 bad 31 ask 33 dim 90 add 32 del 31 hunk 36 report 32 bold 1}
    variable defaults {model us.amazon.ergo-1.0 isolation "" run all}
}

# Text in the color of PART, or plain with no color.
proc jcode::chat::C {part text} {
    variable color
    variable sgr
    if {!$color || ![dict exists $sgr $part]} { return $text }
    return "\033\[[dict get $sgr $part]m$text\033\[0m"
}

proc jcode::chat::Say {text} {
    puts $text
    flush stdout
}

# --- Settings -------------------------------------------------------

proc jcode::chat::ConfigFile {home} {
    file join $home .config jcode config.json
}

# The settings: the file over the defaults.
proc jcode::chat::Config {home} {
    variable defaults
    set f [ConfigFile $home]
    set c $defaults
    if {[file exists $f]} {
        set v [jcode::u::parse [jcode::u::slurp $f]]
        foreach k [dict keys $defaults] { if {[dict exists $v $k]} { dict set c $k [dict get $v $k] } }
    }
    return $c
}

proc jcode::chat::SaveConfig {home c} {
    set f [ConfigFile $home]
    file mkdir [file dirname $f]
    set parts {}
    dict for {k v} $c { lappend parts $k [jcode::u::js $v] }
    jcode::u::spit $f "[jcode::u::jo {*}$parts]\n" 0o600
}

# The safest level that this host gives.
proc jcode::chat::BestLevel {} {
    foreach l {process vm} { if {[catch {jcode::isolate::check $l} r] == 0 && $r eq ""} { return $l } }
    return none
}

# The questions of the first start: at most two, each with one line.
proc jcode::chat::FirstRun {home} {
    variable defaults
    set c $defaults
    Say "[C bold "Welcome to $::jcode::NAME."] Two questions; Enter takes the default. [C dim "($::jcode::NAME config changes them later.)"]"
    Say "The model of AWS Bedrock that the agent uses. Your AWS credentials pay for its calls."
    set m [Ask "model \[[dict get $c model]\]: "]
    if {$m ne ""} { dict set c model $m }
    set best [BestLevel]
    Say "The isolation of the commands of the agent. process: they can change only this folder. vm: each runs in a new Linux guest. none: no sandbox."
    if {$best eq "none"} { Say [C bad "This host gives no process or vm isolation, so the default is none."] }
    while 1 {
        set l [Ask "isolation \[$best\]: "]
        if {$l eq ""} { set l $best }
        if {$l in {none process vm}} break
        Say "use none, process, or vm"
    }
    dict set c isolation $l
    SaveConfig $home $c
    Say [C dim "saved [ConfigFile $home]"]
    return $c
}

proc jcode::chat::Ask {prompt} {
    puts -nonewline $prompt
    flush stdout
    if {[gets stdin line] < 0} { return "" }
    string trim $line
}

# `jcode config`, `jcode config KEY`, `jcode config KEY VALUE`.
proc jcode::chat::ConfigCmd {home words} {
    variable defaults
    set c [Config $home]
    if {[llength $words] == 0} {
        set out {}
        dict for {k v} $c { lappend out "$k = $v" }
        lappend out "file: [ConfigFile $home]"
        return [join $out \n]
    }
    lassign $words k v
    if {![dict exists $defaults $k]} { error "no setting \"$k\": use one of [join [dict keys $defaults] {, }]" }
    if {[llength $words] == 1} { return [dict get $c $k] }
    if {$k eq "isolation" && $v ni {none process vm}} { error "isolation is none, process, or vm" }
    if {$k eq "run" && $v ni {off all} && ![regexp {^[A-Za-z0-9_.-]+(,[A-Za-z0-9_.-]+)*$} $v]} { error "run is off, all, or WORD,WORD" }
    dict set c $k $v
    SaveConfig $home $c
    return "$k = $v"
}

# --- The agents of a folder ----------------------------------------

proc jcode::chat::Agents {} {
    variable state
    dict get [jcode::cli::call $state GET /api/agents] agents
}

# The last agent of the folder DIR, or "".
proc jcode::chat::LastOf {dir} {
    set best ""
    set bn -1
    foreach m [Agents] {
        if {[dict get $m dir] ne $dir} continue
        regexp {(\d+)$} [dict get $m id] -> n
        if {$n > $bn} { set bn $n; set best [dict get $m id] }
    }
    return $best
}

# `jcode ls`: the agents of DIR first, then the others.
proc jcode::chat::Ls {dir} {
    set here {}
    set other {}
    foreach m [Agents] {
        set line [jcode::cli::Short $m]
        # The tokens of one turn: the cost of the context of the agent.
        if {[dict get $m turns] > 0} { append line " ([expr {[dict get $m tokens] / [dict get $m turns]}] tokens/turn)" }
        if {[dict get $m dir] eq $dir} { lappend here "* $line" } else { lappend other "  $line" }
    }
    if {[llength $here] + [llength $other] == 0} { return "no agent: $::jcode::NAME starts one here" }
    join [concat $here $other] \n
}

# --- Rendering ------------------------------------------------------

# The main argument of a tool call, for its row.
proc jcode::chat::Arg {name input} {
    foreach k {command path pattern name} {
        if {[dict exists $input $k]} { return [dict get $input $k] }
    }
    return ""
}

# The lines of TEXT, each safe, at most MAX, with a note of the rest.
proc jcode::chat::Lines {text max {indent "    "} {part ""}} {
    set ls [split [string trimright $text \n] \n]
    set out {}
    foreach l [lrange $ls 0 [expr {$max - 1}]] {
        set l "$indent[jcode::u::line $l 400]"
        lappend out [expr {$part eq "" ? $l : [C $part $l]}]
    }
    if {[llength $ls] > $max} { lappend out [C dim "$indent… [expr {[llength $ls] - $max}] more lines"] }
    return $out
}

# A diff of OLD and NEW as -/+ lines with colors.
proc jcode::chat::EditLines {old new} {
    set out {}
    foreach l [split [string trimright $old \n] \n] { lappend out [C del "    -[jcode::u::line $l 400]"] }
    foreach l [split [string trimright $new \n] \n] { lappend out [C add "    +[jcode::u::line $l 400]"] }
    if {[llength $out] > 24} { set out [concat [lrange $out 0 23] [list [C dim "    … [expr {[llength $out] - 24}] more lines (/diff)"]]] }
    return $out
}

# The lines of one transcript entry E. A tool row waits for its result,
# so a call and its result are one row with the result after it.
proc jcode::chat::Render {e} {
    variable pending
    variable sent
    set k [dict get $e kind]
    set t [dict get $e text]
    switch -- $k {
        brief - user {
            # The echo of a line that this chat sent is already on the screen.
            regsub {^(coordinator|owner): } $t "" t
            set i [lsearch -exact $sent $t]
            if {$i >= 0} { set sent [lreplace $sent $i $i]; return {} }
            set ls [split [string trimright $t \n] \n]
            set out [list "[C you you] [jcode::u::line [lindex $ls 0] 400]"]
            foreach l [lrange $ls 1 end] { lappend out "    [jcode::u::line $l 400]" }
            return $out
        }
        agent {
            set out {}
            set first 1
            foreach l [split [string trimright $t \n] \n] {
                lappend out "[expr {$first ? "[C agent agent] " : "    "}][jcode::u::line $l 400]"
                set first 0
            }
            return $out
        }
        tool {
            set i [string first " " $t]
            set name [expr {$i < 0 ? $t : [string range $t 0 [expr {$i - 1}]]}]
            set args {}
            if {$i >= 0} { catch { set args [jcode::u::parse [string range $t [expr {$i + 1}] end]] } }
            set pending [list $name $args]
            return [list "[C tool "  ▸ $name"] [jcode::u::line [Arg $name $args] 200]"]
        }
        result {
            lassign $pending name args
            set pending {}
            set ok [string match ok:* $t]
            set body [string trimleft [string range $t [expr {[string first : $t] + 1}] end]]
            set mark [expr {$ok ? [C ok "  ✓"] : [C bad "  ✗"]}]
            switch -- $name {
                edit_file {
                    if {$ok && [dict exists $args old] && [dict exists $args new]} {
                        return [list "$mark [jcode::u::line $body 200]" {*}[EditLines [dict get $args old] [dict get $args new]]]
                    }
                }
                write_file {
                    if {$ok && [dict exists $args path]} {
                        set d ""
                        catch {set d [exec git diff -- [dict get $args path] 2>/dev/null]}
                        set ls [lrange [split $d \n] 4 end]
                        if {[llength $ls] > 24} { set ls [concat [lrange $ls 0 23] [list "… [expr {[llength $ls] - 24}] more lines (/diff)"]] }
                        return [list "$mark [jcode::u::line $body 200]" {*}[lmap l $ls { Colored "    [jcode::u::line $l 400]" }]]
                    }
                }
                read_file - list_files {
                    if {$ok} {
                        set n [llength [split [string trimright $body \n] \n]]
                        return [list "$mark [jcode::u::line [lindex [split $body \n] 0] 120][expr {$name eq "write_file" ? "" : [C dim " · $n [expr {$n == 1 ? "line" : "lines"}]"]}]"]
                    }
                }
            }
            set ls [split [string trimright $body \n] \n]
            set head [lindex $ls 0]
            return [list "$mark [jcode::u::line $head 200]" {*}[Lines [join [lrange $ls 1 end] \n] 12]]
        }
        ask { return [list "[C ask ?] [C ask [jcode::u::line $t 2000]]"] }
        report {
            set out {}
            set first 1
            foreach l [split [string trimright $t \n] \n] {
                lappend out "[expr {$first ? "[C report report] " : "    "}][jcode::u::line $l 400]"
                set first 0
            }
            return $out
        }
        error { return [list [C bad "error: [jcode::u::line $t 400]"]] }
        default { return [list [C dim "$k: [jcode::u::line $t 300]"]] }
    }
}

# The status line of the agent M.
proc jcode::chat::Status {m} {
    set tok [expr {[dict get $m tokens] >= 1000 ? "[format %.1f [expr {[dict get $m tokens] / 1000.0}]]k" : [dict get $m tokens]}]
    set s "── [dict get $m id] [dict get $m state] · [dict get $m model] · [dict get $m level] · turns [dict get $m turns]/[dict get $m max_turns] · $tok tok"
    if {[dict exists $m usd] && [dict get $m usd] ne ""} { append s " · \$[dict get $m usd]" }
    return "$s ──"
}

# --- The loop -------------------------------------------------------

proc jcode::chat::Poll {} {
    variable state
    variable id
    variable since
    variable last
    if {[catch {
        # The state first, then the entries: an entry comes before its
        # change of state, so the status line follows its entries.
        set m [jcode::cli::call $state GET /api/agents/$id]
        set r [jcode::cli::call $state GET /api/agents/$id/read?since=$since]
        foreach e [dict get $r entries] {
            foreach l [Render $e] { Say $l }
            set since [dict get $e n]
        }
        set st [dict get $m state]
        if {$st ne $last} {
            set last $st
            if {$st ne "running"} {
                Say [C dim [Status $m]]
                switch -- $st {
                    asks { Say [C dim "Type the answer."] }
                    done - stalled - failed { Say [C dim "Type a message to go on, /diff to see the changes, or Ctrl-C to leave."] }
                    capped - stopped { Say [C dim "The agent ended. $::jcode::NAME starts a new one."] }
                }
            }
        }
    } e]} {
        Say [C bad "error: $e"]
    }
    after 400 jcode::chat::Poll
}

proc jcode::chat::Help {} {
    join [list \
        "Type a message and Enter. The agent gets it at its next step, or goes on with it." \
        "Esc then Enter   stop the running command; the agent goes on" \
        "Ctrl-C           leave; the agent keeps running ($::jcode::NAME -c opens it again)" \
        "/diff            the changes in this folder" \
        "/cost            tokens, USD, and times" \
        "/interrupt       stop the running command" \
        "/stop            stop the agent" \
        "/status          the state of the agent" \
        "/model, /isolation  the settings of the next agent ($::jcode::NAME config)" \
        "/quit            leave, as Ctrl-C" \
        "@FILE in a message names a file of the folder for the agent."] \n
}

# One input line LINE. Gives 1 to end the chat.
proc jcode::chat::Input {line} {
    variable state
    variable id
    variable sent
    if {[string trim $line \x1b] eq "" && [string first \x1b $line] >= 0} { set line /interrupt }
    set line [string trim $line]
    if {$line eq ""} { return 0 }
    switch -glob -- $line {
        /quit - /exit { return 1 }
        /help { Say [Help] }
        /diff { Say [Colored [jcode::cli::run [dict create cmd diff state $state args [list $id]]]] }
        /cost { Say [jcode::cli::run [dict create cmd cost state $state args [list $id]]] }
        /status { Say [Status [jcode::cli::call $state GET /api/agents/$id]] }
        /interrupt {
            if {[catch {jcode::cli::call $state POST /api/agents/$id/interrupt} e]} { Say [C dim "no command runs now"] } else { Say [C dim "stopped the command"] }
        }
        /stop { jcode::cli::call $state POST /api/agents/$id/stop; Say [C dim "stopped the agent"] }
        "/model*" - "/isolation*" {
            set w [regexp -all -inline {\S+} [string range $line 1 end]]
            Say [ConfigCmd $::jcode::chat::home $w]
            if {[llength $w] > 1} { Say [C dim "The next agent uses it. This agent keeps its settings."] }
        }
        /* { Say "unknown command [lindex [split $line] 0]: /help has the list" }
        default {
            foreach {- f} [regexp -all -inline {(?:^|\s)@(\S+)} $line] {
                if {![file exists $f]} { Say [C bad "no file $f in this folder"] }
            }
            lappend sent $line
            if {[catch {jcode::cli::call $state POST /api/agents/$id/send [jcode::u::jo text [jcode::u::js $line]]} e]} {
                Say [C bad "error: $e"]
            }
        }
    }
    return 0
}

proc jcode::chat::Line {} {
    if {[gets stdin line] < 0} {
        if {[eof stdin]} { set ::jcode::chat::done 1 }
        return
    }
    if {[catch {Input $line} r]} { Say [C bad "error: $r"]; return }
    if {$r} { set ::jcode::chat::done 1 }
}

# The output of `jcode diff`, with colors.
proc jcode::chat::Colored {text} {
    set out {}
    foreach l [split $text \n] {
        switch -glob -- [string trimleft $l " "] {
            "+++*" - "---*" - "diff *" - "index *" { lappend out [C bold $l] }
            "+*" { lappend out [C add $l] }
            "-*" { lappend out [C del $l] }
            "@@*" { lappend out [C hunk $l] }
            default { lappend out $l }
        }
    }
    join $out \n
}

# The git branch of DIR, or "".
proc jcode::chat::Branch {dir} {
    if {[catch {exec git -C $dir rev-parse --abbrev-ref HEAD 2>/dev/null} b]} { return "" }
    string trim $b
}

# The entry of the chat. MODE is new (TEXT is the first message, or ""
# to ask for it) or continue.
proc jcode::chat::run {stateDir home mode text {plain 0}} {
    variable state $stateDir
    variable id
    variable color [expr {!$plain}]
    set ::jcode::chat::home $home
    set dir [pwd]
    if {[catch {Agents}]} {
        error "no daemon: start it with `$::jcode::NAME serve > ~/jcode.log 2>&1 &`, then run $::jcode::NAME again"
    }
    if {$mode eq "continue"} {
        set id [LastOf $dir]
        if {$id eq ""} { error "no agent in this folder: run $::jcode::NAME to start one" }
    } else {
        set c [expr {[file exists [ConfigFile $home]] ? [Config $home] : [FirstRun $home]}]
        if {[dict get $c isolation] eq ""} { dict set c isolation [BestLevel] }
        if {$text eq ""} {
            set text [Ask "[C bold "What should the agent do?"] "]
            if {$text eq ""} { error "no task: $::jcode::NAME TEXT starts an agent with a task" }
        }
        variable sent
        lappend sent $text
        set body [jcode::u::jo model [jcode::u::js [dict get $c model]] dir [jcode::u::js $dir] \
            brief [jcode::u::js $text] level [jcode::u::js [dict get $c isolation]] run [jcode::u::js [dict get $c run]]]
        set id [dict get [jcode::cli::call $state POST /api/agents $body] id]
    }
    set m [jcode::cli::call $state GET /api/agents/$id]
    set b [Branch $dir]
    set short [expr {$home ne "" && [string first $home/ $dir/] == 0 ? "~[string range $dir [string length $home] end]" : $dir}]
    Say [C bold "$::jcode::NAME [set ::jcode::VERSION] · $id · [dict get $m model] · [dict get $m level] · $short[expr {$b eq "" ? "" : " ($b)"}]"]
    Say [C dim "/help for the commands · Esc then Enter stops a command · Ctrl-C leaves, and the agent keeps running"]
    fconfigure stdin -blocking 0 -encoding utf-8
    fileevent stdin readable jcode::chat::Line
    after 0 jcode::chat::Poll
    vwait ::jcode::chat::done
    Say [C dim "The agent $id keeps running. $::jcode::NAME -c opens it again."]
}
