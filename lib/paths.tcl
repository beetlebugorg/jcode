# SPDX-License-Identifier: BSD-2-Clause
#
# The path check of the file tools. Each path of an agent is relative to
# its work folder. `resolve` joins the path to the folder, walks it one
# part at a time from the root of the file system, follows each symbolic
# link (up to 40), and refuses a result outside the folder. The walk is
# in this file because `file normalize` of ztcl 1.0.0-beta.7 does not
# follow a link in the middle of a path. A path with a NUL byte is
# refused.
#
# A known limit: the check and the open of the file are two steps. A
# program of the agent that changes a folder into a link between the two
# steps can move the open outside the folder. At the isolation levels
# process and vm, the programs of the agent cannot write outside the
# work folder, but the link can be inside it.

namespace eval harness::paths {}

# The real path of the absolute path ABS: each link followed, and each
# "." and ".." removed. The last part need not exist.
proc harness::paths::real {abs} {
    set out {}
    set todo [lrange [file split $abs] 1 end]
    set links 0
    while {[llength $todo]} {
        set todo [lassign $todo p]
        if {$p in {. ""}} continue
        if {$p eq ".."} { set out [lrange $out 0 end-1]; continue }
        set cand /[join [concat $out [list $p]] /]
        if {![catch {file type $cand} t] && $t eq "link"} {
            if {[incr links] > 40} { error "too many links" }
            set target [file readlink $cand]
            set tp [file split $target]
            if {[file pathtype $target] eq "absolute"} {
                set out {}
                set tp [lrange $tp 1 end]
            }
            set todo [concat $tp $todo]
            continue
        }
        lappend out $p
    }
    return /[join $out /]
}

# The real path of the work folder, or an error when it is not a folder.
proc harness::paths::root {dir} {
    set p [real [file normalize $dir]]
    if {![file isdirectory $p]} { error "no folder $dir" }
    return $p
}

proc harness::paths::Inside {root p} {
    expr {$p eq $root || [string first "$root/" $p] == 0}
}

# The real path of REL in ROOT, or the error "outside the work folder".
proc harness::paths::resolve {root rel} {
    if {[string first \x00 $rel] >= 0} { error "bad path: a NUL byte" }
    set p [real [file join $root $rel]]
    if {![Inside $root $p]} { error "path is outside the work folder: $rel" }
    return $p
}

# The path of ABS relative to ROOT, for the output of a tool.
proc harness::paths::rel {root abs} {
    if {$abs eq $root} { return . }
    string range $abs [expr {[string length $root] + 1}] end
}
