# SPDX-License-Identifier: MIT
#
# The tools of an agent: read_file, write_file, edit_file, list_files,
# search, run, check, finish, and ask_coordinator. `specs` gives the tool list of the
# Converse API. `call` runs one tool and gives {ok 0|1 text TEXT}.
#
# Each path goes through jcode::paths::resolve, so a file tool reaches
# only the work folder of the agent. The run tool goes through the
# isolation backend of the agent (isolate.tcl). At the level `none` a
# command has the full power of the user. ask_coordinator and finish
# have no code here: the agent loop handles them.
#
# A check is a command of the coordinator (`start --check NAME=COMMAND`).
# It runs on the host, outside the sandbox, in the work folder, with
# fixed words: the agent gives only the name, and no text of the agent
# goes to the command line.

namespace eval jcode::tools {
    variable readMax 60000
    # read_file and edit_file refuse a larger file: the daemon reads the
    # whole file into its memory.
    variable fileMax 16777216
    variable listMax 400
    variable searchMax 200
    # A read_file with no limit gives at most this many lines.
    variable readLines 300
    # The lines of outline: the definitions and the headings.
    variable outlineRe {^\s*(proc |namespace eval |(pub )?fn |(pub )?const [A-Za-z_][A-Za-z0-9_]* = (struct|enum|union)|test [-a-z0-9."]|#{1,4} |def |class |func |export (function|const|class) )}
}

proc jcode::tools::Spec {name text props required} {
    set ps {}
    foreach {k type desc} $props {
        lappend ps $k [jcode::u::jo type [jcode::u::js $type] description [jcode::u::js $desc]]
    }
    set req [jcode::u::jl [lmap r $required { jcode::u::js $r }]]
    set schema [jcode::u::jo type [jcode::u::js object] properties [ztcl::json object {*}$ps] required $req]
    jcode::u::jo toolSpec [jcode::u::jo name [jcode::u::js $name] description [jcode::u::js $text] \
        inputSchema [jcode::u::jo json $schema]]
}

# The toolConfig JSON of an agent. RUN is 0 when the run tool is off.
# CHECKS is the list of the names of the trusted checks.
proc jcode::tools::config {run {checks {}}} {
    set t {}
    lappend t [Spec read_file "Read a text file of the work folder. Paths are relative to the work folder." \
        {path string "The path." offset integer "The first line, from 1." limit integer "The most lines."} {path}]
    lappend t [Spec outline "The outline of a text file: the line number and the text of each definition and heading. Use it before read_file on a large file." \
        {path string "The path."} {path}]
    lappend t [Spec write_file "Write a text file of the work folder. Makes the folders of the path." \
        {path string "The path." content string "The full text of the file."} {path content}]
    lappend t [Spec edit_file "Replace one exact text in a file. The old text must occur exactly once." \
        {path string "The path." old string "The exact text to replace." new string "The new text."} {path old new}]
    lappend t [Spec list_files "List the files below a folder of the work folder." \
        {path string "The folder. The default is the work folder."} {}]
    lappend t [Spec search "Search the files below a folder for a regular expression. Gives FILE:LINE: TEXT." \
        {pattern string "A regular expression." path string "The folder or the file."} {pattern}]
    if {$run} {
        lappend t [Spec run "Run a shell command in the work folder. Gives the exit code and the output." \
            {command string "The command."} {command}]
    }
    if {[llength $checks]} {
        lappend t [Spec check "Run a check of the coordinator in the work folder, such as the tests, and get its output. The names: [join $checks {, }]." \
            {name string "The name of the check." args string "Only for a check that takes words: the words, separated by spaces. Each word has only letters, digits, and the characters _ . # / : @ + = , -."} {name}]
    }
    lappend t [Spec finish "Give the final report and end the work. Call it once, when the work is done. The report says what changed, what passed, and what is open." \
        {report string "The final report."} {report}]
    lappend t [Spec ask_coordinator "Ask the coordinator a question and wait for the answer. Use it when you need a decision or data that you do not have." \
        {question string "The question."} {question}]
    jcode::u::jo tools [jcode::u::jl $t]
}

# Runs the tool NAME with the input dict IN for the agent with the work
# folder ROOT and the isolation handle ISO. Gives {ok 0|1 text TEXT}.
proc jcode::tools::call {root iso name in {checks {}}} {
    # The run and check tools yield, and no catch may span a yield.
    if {$name eq "check"} {
        set n [expr {[dict exists $in name] ? [dict get $in name] : ""}]
        if {![dict exists $checks $n]} {
            return [dict create ok 0 text "error: no check \"[jcode::u::line $n 40]\": use one of [join [dict keys $checks] {, }]"]
        }
        if {[catch {CheckCommand [dict get $checks $n] [expr {[dict exists $in args] ? [dict get $in args] : ""}]} cmd]} {
            return [dict create ok 0 text "error: $cmd"]
        }
        set h [dict merge $iso [dict create level none mode all]]
        set r [jcode::isolate::run $h $cmd]
        return [dict create ok [expr {[dict get $r code] == 0}] text "exit [dict get $r code]\n[dict get $r output]"]
    }
    if {$name eq "run"} {
        if {![dict exists $in command]} { return [dict create ok 0 text "error: the input needs \"command\""] }
        set r [jcode::isolate::run $iso [dict get $in command]]
        set out [dict get $r output]
        if {[dict get $r code] == 126 && [string match error:* $out]} { return [dict create ok 0 text $out] }
        return [dict create ok [expr {[dict get $r code] == 0}] text "exit [dict get $r code]\n$out"]
    }
    if {[catch {Do $root $iso $name $in} r]} {
        return [dict create ok 0 text "error: $r"]
    }
    return $r
}

# The command of a check with the words WORDS. A check whose command ends
# in " ..." takes words: each one goes on the end of the command, in
# single quotes. A word has only letters, digits, and _ . # / : @ + = , -
# so the agent cannot add a shell command. Other checks take no words.
proc jcode::tools::CheckCommand {command words} {
    set ws [regexp -all -inline {\S+} $words]
    if {![regexp {^(.*)\s\.\.\.$} $command -> base]} {
        if {[llength $ws]} { error "this check takes no words" }
        return $command
    }
    if {[llength $ws] > 16} { error "at most 16 words" }
    foreach w $ws {
        if {![regexp {^[A-Za-z0-9_.#/:@+=,-]{1,80}$} $w]} { error "a bad word \"[jcode::u::line $w 40]\"" }
        append base " '$w'"
    }
    return $base
}

proc jcode::tools::Arg {in key {default ""}} {
    if {[dict exists $in $key]} { return [dict get $in $key] }
    if {[llength [info level 0]] < 4} { error "the input needs \"$key\"" }
    return $default
}

proc jcode::tools::Do {root iso name in} {
    variable readMax
    variable readLines
    variable outlineRe
    variable listMax
    variable searchMax
    switch $name {
        read_file {
            set p [jcode::paths::resolve $root [Arg $in path]]
            if {![file isfile $p]} { error "no file [Arg $in path]" }
            Size $p
            set lines [split [jcode::u::slurpAny $p] \n]
            set from [expr {max(1, [Arg $in offset 1])}]
            set n [Arg $in limit 0]
            set more ""
            if {$n <= 0 && [llength $lines] - $from + 1 > $readLines} {
                set n $readLines
                set more "\n... (the file has [llength $lines] lines; this is lines $from to [expr {$from + $n - 1}]: use outline, or offset and limit)"
            }
            set to [expr {$n > 0 ? $from + $n - 2 : [llength $lines] - 1}]
            set text [join [lrange $lines [expr {$from - 1}] $to] \n]$more
            if {[string length $text] > $readMax} {
                set text "[string range $text 0 $readMax]\n... (cut: use offset and limit)"
            }
            return [dict create ok 1 text $text]
        }
        outline {
            set p [jcode::paths::resolve $root [Arg $in path]]
            if {![file isfile $p]} { error "no file [Arg $in path]" }
            Size $p
            set out {}
            set n 0
            foreach line [split [jcode::u::slurpAny $p] \n] {
                incr n
                if {[regexp $outlineRe $line]} {
                    lappend out "$n: [jcode::u::line $line 120]"
                    if {[llength $out] >= 300} { lappend out "... (the outline stops at 300 lines)"; break }
                }
            }
            return [dict create ok 1 text "[Arg $in path]: $n lines\n[join $out \n]"]
        }
        write_file {
            set p [jcode::paths::resolve $root [Arg $in path]]
            if {[file isdirectory $p]} { error "a folder has the path [Arg $in path]" }
            set dir [jcode::paths::resolve $root [jcode::paths::rel $root [file dirname $p]]]
            file mkdir $dir
            # mkdir can follow a link: check the path again.
            set p [jcode::paths::resolve $root [Arg $in path]]
            Keep $p { jcode::u::spit $p [Arg $in content] }
            return [dict create ok 1 text "wrote [string length [Arg $in content]] characters to [Arg $in path]"]
        }
        edit_file {
            set p [jcode::paths::resolve $root [Arg $in path]]
            if {![file isfile $p]} { error "no file [Arg $in path]" }
            Size $p
            set text [jcode::u::slurpAny $p]
            set old [Arg $in old]
            if {$old eq ""} { error "old is empty" }
            set n [llength [regexp -all -inline -indices ***=$old $text]]
            if {$n != 1} { error "old occurs $n times; it must occur once" }
            set i [string first $old $text]
            set text [string replace $text $i [expr {$i + [string length $old] - 1}] [Arg $in new]]
            Keep $p { jcode::u::spit $p $text }
            return [dict create ok 1 text "edited [Arg $in path]"]
        }
        list_files {
            set p [jcode::paths::resolve $root [Arg $in path .]]
            set out {}
            Walk $root $p out $listMax
            set text [join $out \n]
            if {[llength $out] >= $listMax} { append text "\n... (the list stops at $listMax)" }
            return [dict create ok 1 text $text]
        }
        search {
            set re [Arg $in pattern]
            if {[catch {regexp -- $re ""}]} { error "bad regular expression" }
            set p [jcode::paths::resolve $root [Arg $in path .]]
            set files {}
            if {[file isfile $p]} { set files [list [jcode::paths::rel $root $p]] } else { Walk $root $p files 5000 }
            set out {}
            foreach f $files {
                if {[string index $f end] eq "/"} continue
                if {[catch {jcode::paths::resolve $root $f} abs] || ![file isfile $abs]} continue
                if {[file size $abs] > 1000000} continue
                if {[catch {jcode::u::slurp $abs} text]} continue
                set n 0
                foreach line [split $text \n] {
                    incr n
                    if {[regexp -- $re $line]} {
                        lappend out "$f:$n: [jcode::u::line $line 200]"
                        if {[llength $out] >= $searchMax} break
                    }
                }
                if {[llength $out] >= $searchMax} break
            }
            return [dict create ok 1 text [expr {[llength $out] ? [join $out \n] : "no match"}]]
        }
        default { error "no tool \"$name\"" }
    }
}

# Runs SCRIPT, which writes the file P in place of the old one, and
# gives the new file the permissions of the old one (such as the
# execute bit).
proc jcode::tools::Keep {p script} {
    # The mode stays text, such as 00644: expr would read it as a number,
    # and in Tcl 9 a leading 0 is decimal, so 00644 became the mode 644.
    set old ""
    if {[file isfile $p] && $::tcl_platform(platform) eq "unix"} { set old [file attributes $p -permissions] }
    uplevel 1 $script
    if {$old ne ""} { file attributes $p -permissions $old }
}

proc jcode::tools::Size {p} {
    variable fileMax
    if {[file size $p] > $fileMax} { error "the file is larger than $fileMax bytes: use run, or search" }
}

# Lists the files below DIR as paths relative to ROOT. A folder ends with
# "/". It skips .git and does not follow a link to a folder.
proc jcode::tools::Walk {root dir var max} {
    upvar 1 $var out
    foreach p [lsort [glob -nocomplain -directory $dir -- * .?*]] {
        if {[llength $out] >= $max} return
        set tail [file tail $p]
        if {$tail in {. .. .git}} continue
        set r [jcode::paths::rel $root $p]
        if {[file type $p] eq "directory"} {
            lappend out $r/
            Walk $root $p out $max
        } else {
            lappend out $r
        }
    }
}
