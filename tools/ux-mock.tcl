# SPDX-License-Identifier: MIT
#
# The mock captures of the chat of docs/dev/ux.md, drawn with ztcl::tui:
#
#   ztcl --allow tui,file,channels tools/ux-mock.tcl
#
# They show the design. They are no capture of the code.
set C {bg #171612 fg #ece7da dim #a39c8a green #9fd6a9 red #f5a698 yellow #ecc877 blue #abc4f2 magenta #cfb5ee cyan #93dcd6 bar #2a2721 sel #3a352b}
proc c {k} { dict get $::C $k }
set n 0
# A row: a list of {text color ?bg?} segments.
proc row {segs {bg bg}} {
    global n
    set f .r[incr n]
    tui::frame $f -bg [c $bg]
    set i 0
    foreach s $segs {
        lassign $s t k b; if {$k eq ""} { set k fg }
        if {$b eq ""} { set b $bg }
        tui::label $f.l[incr i] -text $t -fg [c $k] -bg [c $b]
        tui::pack $f.l$i -side left
    }
    tui::label $f.fill -text "" -bg [c $bg]
    tui::pack $f.fill -side left -fill x -expand 1
    tui::pack $f -side top -fill x
}
proc shot {file} {
    set f [open $file w]; puts -nonewline $f [tui::snapshot -svg -theme dark]; close $f
    foreach w [tui::winfo children .] { tui::destroy $w }
}
set out [file join [file dirname [file dirname [file normalize [info script]]]] docs dev ux]
file mkdir $out
tui::configure -size {96 32}

# 1. The chat while the agent works.
row {{" jcode " bg yellow} {"  a3 · ergo-1.0 · process · ~/src/hello (main) · 12.4k tok · \$0.03 " fg bar} {"" fg bar}} bar
row {{""}}
row {{" you " bg blue} {"  hello.sh should take a name; with none it says hello, world. Fix it and run it." fg}}
row {{""}}
row {{" ✓ " green} {"read_file " dim} {"hello.sh" fg} {"                                      3 lines · 4 ms" dim}}
row {{" ✓ " green} {"list_files " dim} {"." fg} {"                                           2 files · 1 ms" dim}}
row {{" ▾ " yellow} {"edit_file " dim} {"hello.sh" fg} {"                                    +2 −2 · Enter folds" dim}}
row {{"     @@ -1,3 +1,3 @@" cyan}}
row {{"      #!/bin/sh" dim}}
row {{"     -# Prints a greeting." red}}
row {{"     -echo \"hello\"" red}}
row {{"     +# Prints a greeting: hello, NAME, or hello, world." green}}
row {{"     +echo \"hello, " green} {"\${1:-world}" yellow} {"\"" green}}
row {{" ⠹ " yellow} {"run " dim} {"sh hello.sh Alice; sh hello.sh" fg} {"                         2.1 s · Esc stops it" dim}}
row {{"     hello, Alice" fg}}
row {{"     hello, world" fg}}
row {{""}}
row {{" agent " bg green} {"  Both cases work. I want to add a test file tests/hello.t and run it." fg}}
row {{""}}
row {{" ? " yellow} {"run " dim} {"mkdir tests && cp hello.sh tests/" fg} {"   (outside the allow list)" dim}}
row {{"   " fg} {" y " bg green} {" allow once   " fg} {" a " bg cyan} {" allow always   " fg} {" n " bg red} {" deny, with a note" fg}}
row {{""}}
row {{""}}
row {{""}}
row {{"   @hello.sh       " fg sel} {"  file · 87 B" dim sel}}
row {{"   @hello.t        " dim} {"  new" dim}}
row {{" ╭──────────────────────────────────────────────────────────────────────────────────────────╮" dim}}
row {{" │ " dim} {"also print the name in " fg} {"@hel" yellow} {"█" fg} {"                                                             │" dim}}
row {{" ╰──────────────────────────────────────────────────────────────────────────────────────────╯" dim}}
row {{" Enter sends · Alt-Enter new line · ↑ history · Tab completes · Esc stops · ^C^C leaves" dim}}
shot $out/tui-chat.svg

# 2. The diff, a comment, and a search of the scrollback.
row {{" jcode " bg yellow} {"  a3 · done · ergo-1.0 · process · ~/src/hello (main) · 15.1k tok · \$0.04 " fg bar}} bar
row {{""}}
row {{" /diff " bg magenta} {"  2 files changed, +9 −2 against 4f1c2a7" fg}}
row {{""}}
row {{" ▾ " yellow} {"hello.sh" fg} {"                                                                    +2 −2" dim}}
row {{"   1   " dim} {" #!/bin/sh" fg}}
row {{"   2 − " red} {" # Prints a greeting." red}}
row {{"   2 + " green} {" # Prints a greeting: hello, NAME, or hello, world." green}}
row {{"   3 − " red} {" echo \"hello\"" red}}
row {{"   3 + " green} {" echo \"hello, " green} {"\${1:-world}" yellow} {"\"" green}}
row {{"       " dim} {" ┃ " yellow} {"you: quote \$1 for a name with spaces" yellow} {"   (comment c2 · sent to the agent)" dim}}
row {{" ▸ " yellow} {"tests/hello.t" fg} {"                                                         new · +7 · Enter opens" dim}}
row {{""}}
row {{" /cost " bg magenta} {"" fg}}
row {{"   model calls 9 · wall 1m 12s · in model 41 s · in tools 3 s · waiting for you 28 s" fg}}
row {{"   input 13.2k  output 1.9k  cache read 0  cache write 0                        \$0.0412" dim}}
row {{""}}
row {{" ✓ " green} {"run " dim} {"sh tests/hello.t" fg} {"                                          exit 0 · 0.2 s" dim}}
row {{"     " fg} {"ok 1 - " green} {"no name" fg}}
row {{"     " fg} {"ok 2 - " green} {"a name with spaces" fg}}
row {{""}}
row {{" report " bg green} {"  hello.sh greets \$1 or the world, quoted. tests/hello.t covers both." fg}}
row {{""}}
row {{""}}
row {{""}}
row {{""}}
row {{" /search " bg blue} {" hello, world" fg} {"   2 of 5   n next · N back · Esc closes" dim}}
row {{" ╭──────────────────────────────────────────────────────────────────────────────────────────╮" dim}}
row {{" │ " dim} {"/comment " cyan} {"tests/hello.t:3 " yellow} {"use printf, not echo -e█" fg} {"                                       │" dim}}
row {{" ╰──────────────────────────────────────────────────────────────────────────────────────────╯" dim}}
row {{" done · jcode -c continues here · /help" dim}}
shot $out/tui-diff.svg
