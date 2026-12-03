# SPDX-License-Identifier: MIT
#
# A small CBOR reader (RFC 8949) for WebAuthn, and a writer for the
# tests. The reader takes a byte string and gives a tagged value:
#
#   {i N}          an integer, negative or not
#   {b BYTES}      a byte string
#   {t TEXT}       a text string
#   {a LIST}       an array of tagged values
#   {m PAIRS}      a map: a list of tagged keys and tagged values
#   {s true|false|null}
#
# It refuses floats, tags, indefinite lengths, and a nesting past 16:
# WebAuthn needs none of them.

namespace eval jcode::cbor {}

proc jcode::cbor::decode {bytes} {
    lassign [item $bytes 0] v end
    if {$end != [string length $bytes]} { error "CBOR: bytes after the value" }
    return $v
}

# Reads one value at the offset I. Gives {value end}.
proc jcode::cbor::item {b i {depth 0}} {
    if {$depth > 16} { error "CBOR: too deep" }
    if {$i >= [string length $b]} { error "CBOR: the end of the data" }
    binary scan $b @${i}cu ib
    incr i
    set major [expr {$ib >> 5}]
    set info [expr {$ib & 31}]
    if {$major == 7} {
        switch $info {
            20 { return [list {s false} $i] }
            21 { return [list {s true} $i] }
            22 { return [list {s null} $i] }
            default { error "CBOR: no simple value or float $info" }
        }
    }
    lassign [Arg $b $i $info] n i
    # A length or a count past the data is an error: an item needs at
    # least a byte. An integer (major 0 and 1) can be larger.
    if {$major >= 2 && $n > [string length $b]} { error "CBOR: the end of the data" }
    switch $major {
        0 { return [list [list i $n] $i] }
        1 { return [list [list i [expr {-1 - $n}]] $i] }
        2 - 3 {
            if {$i + $n > [string length $b]} { error "CBOR: the end of the data" }
            set s [string range $b $i [expr {$i + $n - 1}]]
            incr i $n
            if {$major == 2} { return [list [list b $s] $i] }
            return [list [list t [encoding convertfrom utf-8 $s]] $i]
        }
        4 {
            set out {}
            for {set k 0} {$k < $n} {incr k} {
                lassign [item $b $i [expr {$depth + 1}]] v i
                lappend out $v
            }
            return [list [list a $out] $i]
        }
        5 {
            set out {}
            for {set k 0} {$k < $n} {incr k} {
                lassign [item $b $i [expr {$depth + 1}]] key i
                lassign [item $b $i [expr {$depth + 1}]] v i
                lappend out $key $v
            }
            return [list [list m $out] $i]
        }
        6 { error "CBOR: a tag" }
    }
}

proc jcode::cbor::Arg {b i info} {
    if {$info < 24} { return [list $info $i] }
    switch $info {
        24 { set f cu; set n 1 }
        25 { set f Su; set n 2 }
        26 { set f Iu; set n 4 }
        27 { set f Wu; set n 8 }
        default { error "CBOR: an indefinite length" }
    }
    if {$i + $n > [string length $b]} { error "CBOR: the end of the data" }
    binary scan $b @$i$f v
    # A scan of Wu can give a negative number.
    if {$v < 0} { error "CBOR: the end of the data" }
    list $v [expr {$i + $n}]
}

# The value of KEY (a tagged value) in the map M, or "".
proc jcode::cbor::get {m key} {
    if {[lindex $m 0] ne "m"} { return "" }
    foreach {k v} [lindex $m 1] {
        if {$k eq $key} { return $v }
    }
    return ""
}

# The writer, for the tests: the same tagged values.
proc jcode::cbor::encode {v} {
    lassign $v tag x
    switch $tag {
        i { if {$x >= 0} { return [Head 0 $x] } else { return [Head 1 [expr {-1 - $x}]] } }
        b { return "[Head 2 [string length $x]]$x" }
        t { set u [encoding convertto utf-8 $x]; return "[Head 3 [string length $u]]$u" }
        a { set out [Head 4 [llength $x]]; foreach e $x { append out [encode $e] }; return $out }
        m { set out [Head 5 [expr {[llength $x] / 2}]]; foreach {k e} $x { append out [encode $k][encode $e] }; return $out }
        s { return [binary format c [dict get {false 0xf4 true 0xf5 null 0xf6} $x]] }
    }
    error "CBOR: no tag $tag"
}

proc jcode::cbor::Head {major n} {
    set m [expr {$major << 5}]
    if {$n < 24} { return [binary format c [expr {$m | $n}]] }
    if {$n < 256} { return [binary format cc [expr {$m | 24}] $n] }
    if {$n < 65536} { return [binary format cS [expr {$m | 25}] $n] }
    return [binary format cI [expr {$m | 26}] $n]
}
