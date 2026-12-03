# SPDX-License-Identifier: MIT
#
# A small HTTP/1.1 server and client. The server reads each request with
# events, with caps on the head (16 KiB), the body (1 MiB), and the time
# (30 s), and calls the handler with a dict: method, path, query (a
# dict), headers (a dict with lower-case names), body, and chan. The
# handler answers with `reply`, now or later (a long poll). Each
# connection carries one request. At most 64 connections are open at one
# time: the server closes each one past that cap with no reply. A byte
# of the body or of the query that is not UTF-8 becomes U+FFFD.
#
# The client is a blocking call for the command line, the TUI, and the
# GUI: one request, then the status and the body.

namespace eval harness::http {
    variable headMax 16384
    variable bodyMax 1048576
    variable connMax 64
    variable conns
}

proc harness::http::serve {addr port handler} {
    socket -server [list harness::http::Accept $handler] -myaddr $addr $port
}

proc harness::http::Accept {handler ch addr port} {
    variable conns
    variable connMax
    if {[array size conns] >= $connMax} { catch {close $ch}; return }
    fconfigure $ch -blocking 0 -translation binary -buffering full
    set conns($ch) [dict create buf "" handler $handler peer $addr timer [after 30000 [list harness::http::Drop $ch]]]
    fileevent $ch readable [list harness::http::Read $ch]
}

proc harness::http::Drop {ch} {
    variable conns
    if {[info exists conns($ch)]} {
        after cancel [dict get $conns($ch) timer]
        set drops [expr {[dict exists $conns($ch) drops] ? [dict get $conns($ch) drops] : {}}]
        unset conns($ch)
        foreach d $drops { catch {uplevel #0 $d} }
    }
    catch {close $ch}
}

# Runs SCRIPT when the connection closes: for the cleanup of a long poll.
proc harness::http::onDrop {ch script} {
    variable conns
    if {[info exists conns($ch)]} { dict lappend conns($ch) drops $script }
}

# A long poll can wait past the cap of 30 s of a request.
proc harness::http::longPoll {ch ms} {
    variable conns
    if {![info exists conns($ch)]} return
    after cancel [dict get $conns($ch) timer]
    dict set conns($ch) timer [after $ms [list harness::http::Drop $ch]]
}

proc harness::http::Read {ch} {
    variable conns
    variable headMax
    variable bodyMax
    if {[catch {read $ch} data] || ([eof $ch] && $data eq "")} { Drop $ch; return }
    dict append conns($ch) buf $data
    set buf [dict get $conns($ch) buf]
    set end [string first "\r\n\r\n" $buf]
    if {$end < 0} {
        if {[string length $buf] > $headMax} { Fail $ch 431 "the head is too large" }
        return
    }
    set head [string range $buf 0 [expr {$end - 1}]]
    set lines [split $head \n]
    if {![regexp {^([A-Z]+) (/[^ ]*) HTTP/1\.[01]\r?$} [lindex $lines 0] -> method target]} {
        Fail $ch 400 "a bad request line"; return
    }
    set headers {}
    foreach l [lrange $lines 1 end] {
        if {[regexp {^([^:]+):\s*(.*?)\s*\r?$} $l -> k v]} { dict set headers [string tolower $k] $v }
    }
    set len 0
    if {[dict exists $headers content-length]} {
        set len [dict get $headers content-length]
        if {![string is integer -strict $len] || $len < 0} { Fail $ch 400 "a bad length"; return }
    }
    if {$len > $bodyMax} { Fail $ch 413 "the body is too large"; return }
    set body [string range $buf [expr {$end + 4}] end]
    if {[string length $body] < $len} return
    set body [string range $body 0 [expr {$len - 1}]]
    fileevent $ch readable {}
    set path $target
    set query {}
    if {[set q [string first ? $target]] >= 0} {
        set path [string range $target 0 [expr {$q - 1}]]
        foreach kv [split [string range $target [expr {$q + 1}] end] &] {
            lassign [split $kv =] k v
            dict set query [Unescape $k] [Unescape $v]
        }
    }
    set req [dict create method $method path $path query $query headers $headers \
        body [encoding convertfrom -profile replace utf-8 $body] chan $ch peer [dict get $conns($ch) peer]]
    set handler [dict get $conns($ch) handler]
    if {[catch {{*}$handler $req} e o]} {
        puts stderr "request $method $path: [dict get $o -errorinfo]"
        catch {reply $ch 500 text/plain "internal error"}
    }
}

proc harness::http::Unescape {s} {
    set s [string map {+ " "} $s]
    set out ""
    while {[regexp -indices {%([0-9A-Fa-f]{2})} $s m h]} {
        append out [string range $s 0 [expr {[lindex $m 0] - 1}]]
        append out [binary format H2 [string range $s {*}$h]]
        set s [string range $s [expr {[lindex $m 1] + 1}] end]
    }
    encoding convertfrom -profile replace utf-8 $out$s
}

proc harness::http::Fail {ch code text} {
    catch {reply $ch $code text/plain $text}
}

proc harness::http::Status {code} {
    dict get {200 OK 204 {No Content} 302 Found 400 {Bad Request} 401 Unauthorized 403 Forbidden
        404 {Not Found} 405 {Method Not Allowed} 409 Conflict 413 {Content Too Large} 421 {Misdirected Request}
        429 {Too Many Requests} 431 {Request Header Fields Too Large} 500 {Internal Server Error}
        503 {Service Unavailable}} $code
}

# Writes the reply and closes the connection. EXTRA is a list of header
# names and values.
proc harness::http::reply {ch code type body {extra {}}} {
    variable conns
    if {![info exists conns($ch)]} return
    set bytes [encoding convertto utf-8 $body]
    set h "HTTP/1.1 $code [Status $code]\r\nContent-Type: $type\r\nContent-Length: [string length $bytes]\r\n"
    append h "Connection: close\r\nCache-Control: no-store\r\nX-Content-Type-Options: nosniff\r\nReferrer-Policy: no-referrer\r\n"
    append h "X-Frame-Options: DENY\r\n"
    foreach {k v} $extra {
        if {[regexp {[\r\n]} "$k$v"]} { error "a header with a line end" }
        append h "$k: $v\r\n"
    }
    append h "\r\n"
    if {[catch {
        fconfigure $ch -blocking 1
        puts -nonewline $ch $h$bytes
        flush $ch
    }]} {}
    Drop $ch
}

proc harness::http::open? {ch} {
    variable conns
    info exists conns($ch)
}

# The client. Gives {status N body TEXT}.
proc harness::http::request {host port method path {headers {}} {body ""}} {
    set ch [socket $host $port]
    fconfigure $ch -translation binary -buffering full
    set bytes [encoding convertto utf-8 $body]
    set h "$method $path HTTP/1.1\r\nHost: $host:$port\r\nConnection: close\r\nContent-Length: [string length $bytes]\r\n"
    foreach {k v} $headers { append h "$k: $v\r\n" }
    append h "\r\n"
    puts -nonewline $ch $h$bytes
    flush $ch
    set data [read $ch]
    close $ch
    set end [string first "\r\n\r\n" $data]
    if {$end < 0 || ![regexp {^HTTP/1\.[01] (\d+)} $data -> code]} { error "a bad reply from the daemon" }
    dict create status $code body [encoding convertfrom utf-8 [string range $data [expr {$end + 4}] end]]
}
