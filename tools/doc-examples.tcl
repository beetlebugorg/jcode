# SPDX-License-Identifier: MIT
#
# Runs the examples of the docs and checks their output. An example is a
# `console` block: each line that starts with "$ " is a command, and the
# lines after it are its output. In the output, "…" matches any text.
#
#   ztcl --allow file,channels,exec,clock,event --tclsh tools/doc-examples.tcl JCODE TMP [--show] FILE...
#
# JCODE is the program of `ztcl build`. For each block, the script makes a
# new home folder in TMP with a git repository `hello` (the script
# hello.sh), the brief `brief.md`, the steps of the fake provider
# `run.json` (tools/shots-run.json), and a config.json with the level
# none, starts `jcode serve` there, and runs each command with /bin/sh in
# that folder, with HOME set to it and the folder of JCODE first on the
# PATH. --show prints the output of each command in place of a check.
# The exit code is 1 when an output differs.

set here [file dirname [file dirname [file normalize [info script]]]]
lassign $argv jcode tmp
set argv [lrange $argv 2 end]
set show 0
if {[lindex $argv 0] eq "--show"} { set show 1; set argv [lrange $argv 1 end] }
set jcode [file normalize $jcode]
set path "[file dirname $jcode]:/usr/local/bin:/usr/bin:/bin"

proc slurp {f} { set c [open $f r]; fconfigure $c -encoding utf-8; set t [read $c]; close $c; return $t }
proc spit {f t} { set c [open $f w]; fconfigure $c -encoding utf-8; puts -nonewline $c $t; close $c }

# The blocks of a page: a list of blocks, each a list of
# {line command output}.
proc examples {file} {
    set blocks {}
    set out {}
    set in 0
    set n 0
    set cmd ""
    foreach l [split [slurp $file] \n] {
        incr n
        if {!$in} {
            if {[string trim $l] eq "```console"} { set in 1 }
            continue
        }
        if {[string trim $l] eq "```"} {
            if {$cmd ne ""} { lappend out [list $at $cmd [join $o \n]] }
            if {[llength $out]} { lappend blocks $out }
            set out {}
            set in 0
            set cmd ""
            continue
        }
        if {[string match {$ *} $l]} {
            if {$cmd ne ""} { lappend out [list $at $cmd [join $o \n]] }
            set cmd [string range $l 2 end]
            set at $n
            set o {}
        } else {
            lappend o $l
        }
    }
    return $blocks
}

# Does the text GOT match the text WANT, with "…" as any text?
proc matches {want got} {
    # Spaces at the end of a line do not count.
    regsub -all -line {[ \t]+$} $want "" want
    regsub -all -line {[ \t]+$} $got "" got
    set p [string map {\\ \\\\ * \\* ? \\? [ \\[ ] \\]} $want]
    string match [string map {… *} $p] $got
}

proc run {home cmd} {
    global path
    catch {exec /usr/bin/env HOME=$home PATH=$path /bin/sh -c "cd \"\$1\" && $cmd" sh $home 2>@1} r
    regsub {\n?child process exited abnormally$} $r "" r
    # The terminal client starts each line with a carriage return.
    set r [string map {\r ""} $r]
    string trimright $r
}

set failed 0
set count 0
set k 0
foreach file $argv {
  # Each block starts in a new home folder, with a new daemon.
  foreach ex [examples $file] {
    set home [file join $tmp doc-[pid]-[incr k]]
    file mkdir $home/hello $home/.local/state/jcode
    spit $home/hello/hello.sh "#!/bin/sh\n# Prints a greeting.\necho \"hello\"\n"
    file attributes $home/hello/hello.sh -permissions 00755
    exec git -C $home/hello init -q -b main
    exec git -C $home/hello add .
    exec git -C $home/hello -c user.name=jcode -c user.email=jcode@example.com commit -qm init
    spit $home/brief.md "Change hello.sh so that it takes a name as its first argument and prints \"hello, NAME\". With no argument it prints \"hello, world\". Run it to check both cases, then finish with a short report.\n"
    file copy [file join $here tools shots-run.json] $home/run.json
    spit $home/.local/state/jcode/config.json "{\"isolation\": \"none\"}\n"
    set d [open |[list /usr/bin/env HOME=$home PATH=$path $jcode serve --port 0 2>@1] r]
    for {set i 0} {$i < 100 && ![file exists $home/.local/state/jcode/port]} {incr i} { after 100 }
    after 200
    foreach e $ex {
        lassign $e line cmd want
        set got [run $home $cmd]
        incr count
        if {$show} {
            puts "$file:$line: \$ $cmd\n$got\n"
        } elseif {![matches [string trimright $want] $got]} {
            incr failed
            puts "FAIL $file:$line: \$ $cmd\n--- want\n$want\n--- got\n$got\n"
        }
    }
    catch {exec kill [pid $d]}
    catch {close $d}
    file delete -force $home
  }
}
puts "doc examples: $count run, $failed failed"
exit [expr {$failed > 0}]
