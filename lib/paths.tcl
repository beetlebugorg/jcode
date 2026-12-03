# SPDX-License-Identifier: BSD-2-Clause
#
# The path check of the file tools. Each path of an agent is relative to
# its work folder. `resolve` joins the path to the folder, normalizes it,
# and refuses a result outside the folder. `file normalize` follows each
# symbolic link except the last part, so `resolve` follows the last part
# too, up to 16 links, and checks each target. A path with a NUL byte is
# refused.

namespace eval harness::paths {}

# The normalized work folder, or an error when it is not a folder.
proc harness::paths::root {dir} {
    if {![file isdirectory $dir]} { error "no folder $dir" }
    # The "." makes normalize follow a link at the last part.
    file normalize [file join $dir .]
}

proc harness::paths::Inside {root p} {
    expr {$p eq $root || [string first "$root/" $p] == 0}
}

# The absolute path of REL in ROOT, or the error "outside the work folder".
proc harness::paths::resolve {root rel} {
    if {[string first \x00 $rel] >= 0} { error "bad path: a NUL byte" }
    if {$rel eq ""} { set rel . }
    set p [file normalize [file join $root $rel]]
    for {set i 0} {$i < 16} {incr i} {
        if {![Inside $root $p]} { error "path is outside the work folder: $rel" }
        if {[catch {file type $p} t] || $t ne "link"} { return $p }
        set p [file normalize [file join [file dirname $p] [file readlink $p]]]
    }
    error "too many links: $rel"
}

# The path of ABS relative to ROOT, for the output of a tool.
proc harness::paths::rel {root abs} {
    if {$abs eq $root} { return . }
    string range $abs [expr {[string length $root] + 1}] end
}
