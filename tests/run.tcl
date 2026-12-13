# SPDX-License-Identifier: MIT
#
# The test runner: a small `test` command in the form of tcltest
# (-setup, -body, -cleanup, -result, -match exact|glob|regexp), and a
# run of each tests/*.test file, or of the files of the arguments. It
# prints one line for each failure and the counts, and exits 1 on a
# failure. tools/test.sh starts it with the capabilities of the tests.

set here [file dirname [file normalize [info script]]]
set ::srcRoot [file dirname $here]
foreach f {name util paths isolate tools sigv4 awsapi provider agent http daemon cbor webauthn sig web cli tui chat cloud pr coord} {
    source [file join $::srcRoot lib $f.tcl]
}
set ::passed 0
set ::failed 0
set ::skipped 0
# tools/test.sh gives the temporary folder and the live switch: a
# script of ztcl reads no environment.
set ::tmpBase /tmp
set ::have(live) 0
set ::ztcl ztcl
set ::ztk ""
set ::have(ztk) 0
# The tests of a feature of Linux: Landlock and namespaces (process),
# setsid, getent, /proc.
set ::have(linux) [file exists /proc/self/stat]
set ::have(setsid) [file executable /usr/bin/setsid]
# ztcl has no coroutine on some targets (x86_64 macOS in 1.0.0-beta.8).
# The agent loop needs one, so a test that needs it skips there.
set ::have(coroutine) [expr {![catch {coroutine ::probeCo apply {{} {yield}}}]}]
catch {rename ::probeCo {}}
if {!$::have(coroutine)} { puts "this ztcl has no coroutine: each test that needs one skips" }
set ::have(getent) [expr {[file executable /usr/bin/getent] || [file executable /bin/getent]}]
while {[string match --* [lindex $argv 0]]} {
    switch -- [lindex $argv 0] {
        --tmp { set ::tmpBase [lindex $argv 1]; set argv [lrange $argv 2 end] }
        --live { set ::have(live) 1; set argv [lrange $argv 1 end] }
        --home { set jcode::provider::home [lindex $argv 1]; set argv [lrange $argv 2 end] }
        --ztcl { set ::ztcl [lindex $argv 1]; set argv [lrange $argv 2 end] }
        --ztk { set ::ztk [lindex $argv 1]; set ::have(ztk) [expr {$::ztk ne ""}]; set argv [lrange $argv 2 end] }
        default { puts stderr "unknown option [lindex $argv 0]"; exit 2 }
    }
}
set ::tmpRoot [file join $::tmpBase jcode-tests-[pid]]
file mkdir $::tmpRoot

# A new empty folder for a test.
# The permission bits of a file in octal, such as 600: `file attributes
# -permissions` gives 00600 in the form of Tcl 8 and 0o600 in the form of
# Tcl 9, with the bits of the type of a folder in Tcl 9.
proc perm {path} {
    set p [regsub {^0o?} [file attributes $path -permissions] ""]
    format %o [expr {[scan $p %o] & 0o7777}]
}

proc tmpdir {name} {
    set d [file join $::tmpRoot $name-[incr ::tmpSeq]]
    file mkdir $d
    file normalize $d
}

proc test {name desc args} {
    set o [dict merge {-setup {} -body {} -cleanup {} -result {} -match exact -constraints {}} $args]
    foreach c [dict get $o -constraints] {
        if {![info exists ::have($c)] || !$::have($c)} { incr ::skipped; return }
    }
    set code [catch {
        uplevel #0 [dict get $o -setup]
        set r [uplevel #0 [dict get $o -body]]
    } r opts]
    catch {uplevel #0 [dict get $o -cleanup]}
    set want [dict get $o -result]
    if {$code == 1 && !$::have(coroutine) && [string match "*coroutine is not available*" $r]} {
        incr ::skipped
        return
    }
    if {$code == 1} {
        incr ::failed
        puts "FAIL $name: $desc\n  error: $r\n  [string range [dict get $opts -errorinfo] 0 600]"
        return
    }
    switch [dict get $o -match] {
        glob { set ok [string match $want $r] }
        regexp { set ok [regexp -- $want $r] }
        default { set ok [expr {$r eq $want}] }
    }
    if {$ok} { incr ::passed } else {
        incr ::failed
        puts "FAIL $name: $desc\n  want: $want\n  got:  $r"
    }
}

# Runs the event loop until VAR is set or MS pass. Gives 1 when it was set.
proc waitFor {script {ms 10000}} {
    set end [expr {[clock milliseconds] + $ms}]
    while {[clock milliseconds] < $end} {
        if {[uplevel #0 $script]} { return 1 }
        after 20 {set ::tick 1}
        vwait ::tick
    }
    return 0
}

set files [lmap a $argv { file normalize $a }]
if {[llength $files] == 0} { set files [lsort [glob -directory $here *.test]] }
foreach f $files {
    set before $::failed
    if {[catch {source $f} e]} {
        incr ::failed
        puts "FAIL [file tail $f]: $e\n$::errorInfo"
    }
}
if {![info exists ::env(JCODE_KEEP)]} { catch {file delete -force $::tmpRoot} }
puts "tests: $::passed passed, $::failed failed, $::skipped skipped"
exit [expr {$::failed > 0}]
