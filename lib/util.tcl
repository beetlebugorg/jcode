# SPDX-License-Identifier: MIT
#
# Small helpers that the other files share: random bytes from the system,
# base64url, the time, files that are written in one step, the JSON
# builders, the walk of a typed JSON tree, and the text of one safe line.
#
# Random bytes come from /dev/urandom: `expr rand()` of ztcl has a fixed
# seed, so it never makes a secret.

package require ztcl::json

namespace eval jcode::u {}

# N random bytes from the system, as hex.
proc jcode::u::randhex {n} {
    set f [open /dev/urandom rb]
    try { set b [read $f $n] } finally { close $f }
    if {[string length $b] != $n} { error "short read of /dev/urandom" }
    binary encode hex $b
}

proc jcode::u::now {} { clock milliseconds }

proc jcode::u::b64url {bytes} {
    string map {+ - / _ = {}} [binary encode base64 $bytes]
}

proc jcode::u::unb64url {text} {
    if {![regexp {^[A-Za-z0-9_-]*$} $text]} { error "bad base64url" }
    set t [string map {- + _ /} $text]
    switch [expr {[string length $t] % 4}] {
        1 { error "bad base64url" }
        2 { append t == }
        3 { append t = }
    }
    binary decode base64 $t
}

# Compares two texts in a time that does not depend on the first
# difference.
proc jcode::u::same {a b} {
    if {[string length $a] != [string length $b]} { return 0 }
    set d 0
    foreach x [split $a ""] y [split $b ""] {
        set d [expr {$d | ([scan $x %c] ^ [scan $y %c])}]
    }
    expr {$d == 0}
}

# Bytes as UTF-8 text. A byte that is not UTF-8 becomes U+FFFD, and the
# text gets a note, so that the JSON of the state is always valid.
proc jcode::u::utf8 {bytes} {
    if {![catch {encoding convertfrom utf-8 $bytes} t]} { return $t }
    set t [encoding convertfrom -profile replace utf-8 $bytes]
    return "$t\n(the output has bytes that are not UTF-8: each is shown as U+FFFD)"
}

# Reads a file as UTF-8 text, with each byte that is not UTF-8 replaced.
proc jcode::u::slurpAny {path} {
    set f [open $path rb]
    try { return [utf8 [read $f]] } finally { close $f }
}

# Reads a file as UTF-8 text.
proc jcode::u::slurp {path} {
    set f [open $path r]
    fconfigure $f -encoding utf-8
    try { return [read $f] } finally { close $f }
}

# Writes a file as UTF-8 text in one step: a new file, then a rename.
proc jcode::u::spit {path text {mode 0o644}} {
    set tmp $path.tmp[pid]
    set f [open $tmp w $mode]
    fconfigure $f -encoding utf-8 -translation lf
    try { puts -nonewline $f $text } finally { close $f }
    file rename -force $tmp $path
}

# Sets the permission bits of PATH on Unix. Windows has no such bits:
# the ACL of the profile folder keeps the files of the user.
proc jcode::u::private {path mode} {
    if {$::tcl_platform(platform) eq "unix"} { file attributes $path -permissions $mode }
}

proc jcode::u::spitBytes {path bytes {mode 0o600}} {
    set f [open $path wb $mode]
    try { puts -nonewline $f $bytes } finally { close $f }
}

proc jcode::u::appendLine {path line} {
    set f [open $path a 0o600]
    fconfigure $f -encoding utf-8 -translation lf
    try { puts $f $line } finally { close $f }
}

# One line of text that is safe to show on a terminal: each control
# character becomes a space, and the text stops at MAX characters.
proc jcode::u::line {text {max 0}} {
    set t [regsub -all {[\x00-\x1f\x7f-\x9f]} $text " "]
    if {$max > 0 && [string length $t] > $max} { set t "[string range $t 0 [expr {$max - 2}]]…" }
    return $t
}

# Text that is safe to show on a terminal and keeps its line ends.
proc jcode::u::text {text} {
    regsub -all {[\x00-\x09\x0b-\x1f\x7f-\x9f]} $text " "
}

# The JSON builders, with short names.
proc jcode::u::js {s} { ztcl::json string $s }
proc jcode::u::jn {n} { ztcl::json number $n }
proc jcode::u::jb {b} { ztcl::json bool $b }
proc jcode::u::jo {args} { ztcl::json object {*}$args }
proc jcode::u::ja {args} { ztcl::json array {*}$args }
proc jcode::u::jl {items} { ztcl::json array {*}$items }

# Parses JSON text to Tcl values, with null as an empty string.
proc jcode::u::parse {text} { ztcl::json parse -null "" $text }

# Walks a typed tree of `ztcl::json parse -typed` by keys and indexes.
# Gives an empty string when the path has no value.
proc jcode::u::tget {tree args} {
    foreach k $args {
        switch [lindex $tree 0] {
            object {
                set found 0
                foreach {key val} [lindex $tree 1] {
                    if {$key eq $k} { set tree $val; set found 1; break }
                }
                if {!$found} { return "" }
            }
            array {
                if {![string is integer -strict $k]} { return "" }
                set tree [lindex $tree 1 $k]
                if {$tree eq ""} { return "" }
            }
            default { return "" }
        }
    }
    return $tree
}

# The plain value of a typed leaf.
proc jcode::u::tval {tree} {
    switch [lindex $tree 0] {
        string - number - bool { lindex $tree 1 }
        default { return "" }
    }
}
