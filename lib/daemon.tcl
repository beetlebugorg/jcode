# SPDX-License-Identifier: BSD-2-Clause
#
# The daemon: one process with an event loop that runs the agents, and
# one HTTP port on 127.0.0.1 for the API, the web page, and the sign-in.
#
# The state folder holds: token (mode 0600, the key of the command line),
# port and pid (of the running daemon), config.json, agents/, and
# passkeys.json. The daemon refuses each request with a Host other than
# localhost or 127.0.0.1 of its port, against DNS rebinding.
#
# Two kinds of caller:
#   - the command line, the TUI, and the GUI send "Authorization: Bearer
#     TOKEN". A request with a token and an Origin header is refused: a
#     page in a browser never gets the token.
#   - the web page has a session cookie (HttpOnly, SameSite=Strict) after
#     a passkey sign-in. Each POST of a session needs the Origin of the
#     daemon and the header X-CSRF with the token of the session.

namespace eval harness::daemon {
    variable state ""
    variable port 0
    variable token ""
    variable config {}
    # prices: USD for 1M tokens of each model (input, output, cache read,
    # cache write).
    variable defaults {isolation process region us-east-1 max_turns 40 max_tokens 400000 max_out 4096
        idle_timeout 300 exec_timeout 1800 mem ""
        prices {us.amazon.ergo-1.0 {in 1.10 out 3.30 cache_read 0.033 cache_write 1.375}}}
    variable sessions
    variable sessionMs 43200000
    variable holds
    variable on {}
}

proc harness::daemon::origin {} {
    variable port
    return http://localhost:$port
}

# Reads or makes the token file. Gives the token.
proc harness::daemon::Token {state} {
    set f [file join $state token]
    if {![file exists $f]} {
        harness::u::spit $f [harness::u::randhex 32] 0o600
    }
    file attributes $f -permissions 00600
    string trim [harness::u::slurp $f]
}

proc harness::daemon::Config {state} {
    variable defaults
    set f [file join $state config.json]
    set c $defaults
    if {[file exists $f]} { set c [dict merge $c [harness::u::parse [harness::u::slurp $f]]] }
    return $c
}

# Starts the daemon in the state folder STATE on ADDR:PORT. Gives the
# one-time code of the first passkey.
proc harness::daemon::start {state addr port} {
    variable token
    variable config
    variable sessions
    file mkdir $state
    file attributes $state -permissions 00700
    set ::harness::daemon::state [file normalize $state]
    set token [Token $state]
    set config [Config $state]
    set harness::provider::region [dict get $config region]
    array unset sessions
    harness::agent::init $state
    set srv [harness::http::serve $addr $port harness::daemon::Handle]
    set ::harness::daemon::port [lindex [fconfigure $srv -sockname] 2]
    harness::u::spit [file join $state port] $::harness::daemon::port
    harness::u::spit [file join $state pid] [pid]
    set code [harness::web::init $state [origin]]
    return [list $srv $code]
}

proc harness::daemon::Json {ch code body {extra {}}} {
    harness::http::reply $ch $code application/json $body $extra
}

proc harness::daemon::Err {ch code text} {
    Json $ch $code [harness::u::jo error [harness::u::js $text]]
}

proc harness::daemon::Header {req name} {
    set h [dict get $req headers]
    if {[dict exists $h $name]} { return [dict get $h $name] }
    return ""
}

proc harness::daemon::Cookie {req name} {
    foreach part [split [Header $req cookie] ";"] {
        if {[regexp {^\s*([^=]+)=(.*)$} $part -> k v] && $k eq $name} { return $v }
    }
    return ""
}

# The session of the request, or "".
proc harness::daemon::Session {req} {
    variable sessions
    set sid [Cookie $req sid]
    if {$sid eq "" || ![info exists sessions($sid)]} { return "" }
    if {[dict get $sessions($sid) until] < [harness::u::now]} { unset sessions($sid); return "" }
    return $sid
}

proc harness::daemon::newSession {} {
    variable sessions
    variable sessionMs
    set sid [harness::u::randhex 32]
    set sessions($sid) [dict create csrf [harness::u::randhex 16] until [expr {[harness::u::now] + $sessionMs}]]
    return $sid
}

proc harness::daemon::endSession {sid} {
    variable sessions
    catch {unset sessions($sid)}
}

proc harness::daemon::csrf {sid} {
    variable sessions
    dict get $sessions($sid) csrf
}

# Gives "token", "session", or an error text for the reply 401 or 403.
proc harness::daemon::Who {req} {
    variable token
    set auth [Header $req authorization]
    if {$auth ne ""} {
        if {[Header $req origin] ne ""} { return "refused: a token from a page" }
        if {[regexp {^Bearer (\S+)$} $auth -> t] && [harness::u::same $t $token]} { return token }
        return "refused: a bad token"
    }
    set sid [Session $req]
    if {$sid eq ""} { return "refused: no session" }
    if {[dict get $req method] ne "GET"} {
        if {[Header $req origin] ne [origin]} { return "refused: a bad origin" }
        if {![harness::u::same [Header $req x-csrf] [csrf $sid]]} { return "refused: a bad CSRF token" }
    }
    return session
}

proc harness::daemon::Handle {req} {
    variable port
    set ch [dict get $req chan]
    set host [Header $req host]
    if {$host ni [list localhost:$port 127.0.0.1:$port]} {
        return [harness::http::reply $ch 421 text/plain "a bad Host header"]
    }
    set path [dict get $req path]
    if {[string match /api/* $path]} {
        set who [Who $req]
        if {$who ni {token session}} {
            return [Err $ch [expr {$who eq "refused: no session" || $who eq "refused: a bad token" ? 401 : 403}] $who]
        }
        dict set req who $who
        return [Api $req]
    }
    harness::web::handle $req
}

proc harness::daemon::Meta {id} {
    harness::agent::metaJson [harness::agent::meta $id]
}

proc harness::daemon::Api {req} {
    variable config
    set ch [dict get $req chan]
    set m [dict get $req method]
    set parts [lrange [split [dict get $req path] /] 2 end]
    set body {}
    if {$m eq "POST" && [string trim [dict get $req body]] ne ""} {
        if {[catch {harness::u::parse [dict get $req body]} body] || [catch {dict size $body}]} {
            return [Err $ch 400 "the body is not a JSON object"]
        }
    }
    lassign $parts top id verb
    if {$top ne "agents"} { return [Err $ch 404 "no such path"] }
    if {$id eq ""} {
        if {$m eq "GET"} {
            return [Json $ch 200 [harness::u::jo agents [harness::u::jl [lmap i [harness::agent::ids] { Meta $i }]]]]
        }
        if {$m eq "POST"} {
            set o [dict filter $body script {k v} { expr {$k in {model dir brief level net run max_turns max_tokens max_out
                idle_timeout exec_timeout mem write env checks base}} }]
            set o [dict merge [dict create level [dict get $config isolation] max_turns [dict get $config max_turns] \
                max_tokens [dict get $config max_tokens] max_out [dict get $config max_out] \
                idle_timeout [dict get $config idle_timeout] exec_timeout [dict get $config exec_timeout] mem [dict get $config mem]] $o]
            if {[catch {harness::agent::start $o} r]} { return [Err $ch 400 $r] }
            return [Json $ch 200 [harness::u::jo id [harness::u::js $r]]]
        }
        return [Err $ch 405 "use GET or POST"]
    }
    if {![harness::agent::exists $id]} { return [Err $ch 404 "no agent $id"] }
    switch -- $m/$verb {
        GET/ { return [Json $ch 200 [Meta $id]] }
        GET/read {
            set since [Num [dict get $req query] since 0]
            set wait [Num [dict get $req query] wait 0]
            return [Read $ch $id $since [expr {min($wait, 30)}]]
        }
        GET/wait {
            set t [Num [dict get $req query] timeout 25]
            return [Wait $ch $id [expr {min($t, 60)}]]
        }
        POST/send {
            set text [expr {[dict exists $body text] ? [dict get $body text] : ""}]
            if {[catch {harness::agent::send $id $text [expr {[dict get $req who] eq "token" ? "coordinator" : "owner"}]} e]} {
                return [Err $ch 409 $e]
            }
            return [Json $ch 200 [Meta $id]]
        }
        POST/stop {
            harness::agent::stop $id
            return [Json $ch 200 [Meta $id]]
        }
        POST/interrupt {
            if {![harness::agent::interrupt $id]} { return [Err $ch 409 "the agent $id runs no command"] }
            return [Json $ch 200 [Meta $id]]
        }
        GET/cost { return [Json $ch 200 [Cost $id]] }
    }
    Err $ch 404 "no such path"
}

proc harness::daemon::Num {q k default} {
    if {[dict exists $q $k] && [string is integer -strict [dict get $q $k]] && [dict get $q $k] >= 0} {
        return [dict get $q $k]
    }
    return $default
}

proc harness::daemon::Entries {id since} {
    harness::u::jl [lmap e [harness::agent::read $id $since] {
        harness::u::jo n [harness::u::jn [dict get $e n]] t [harness::u::jn [dict get $e t]] \
            kind [harness::u::js [dict get $e kind]] text [harness::u::js [dict get $e text]]
    }]
}

# The entries after SINCE. With WAIT above 0 and no new entry, the reply
# waits up to WAIT seconds for one.
proc harness::daemon::Read {ch id since wait} {
    set seq [dict get [harness::agent::meta $id] seq]
    if {$seq > $since || $wait == 0} {
        return [Json $ch 200 [harness::u::jo state [harness::u::js [dict get [harness::agent::meta $id] state]] last [harness::u::jn $seq] entries [Entries $id $since]]]
    }
    Hold $ch $id $wait [list harness::daemon::Read $ch $id $since 0] [list harness::daemon::Read $ch $id $since 0]
}

# Replies when the agent needs input or ends, or after T seconds.
proc harness::daemon::Wait {ch id t {timedOut 0}} {
    set m [harness::agent::meta $id]
    if {[dict get $m state] ne "running" || $timedOut || $t == 0} {
        return [Json $ch 200 [harness::u::jo timeout [harness::u::jb $timedOut] agent [Meta $id]]]
    }
    Hold $ch $id $t [list harness::daemon::Wait $ch $id $t] [list harness::daemon::Wait $ch $id 0 1]
}

# Holds the connection CH: each change of the agent runs ON (which can
# hold it again), and the end of T seconds runs LATE. The close of the
# connection removes both.
proc harness::daemon::Hold {ch id t on late} {
    variable holds
    if {![info exists holds($ch)]} {
        set holds($ch) [after [expr {$t * 1000}] [list harness::daemon::Late $ch $id $late]]
        harness::http::longPoll $ch [expr {$t * 1000 + 5000}]
        harness::http::onDrop $ch [list harness::daemon::Unhold $ch $id]
    }
    dict set ::harness::daemon::on $ch $on
    harness::agent::onChange $id [list harness::daemon::Fire $ch]
}

proc harness::daemon::Fire {ch} {
    variable on
    if {![dict exists $on $ch]} return
    set cmd [dict get $on $ch]
    dict unset on $ch
    {*}$cmd
}

proc harness::daemon::Late {ch id late} {
    variable holds
    unset -nocomplain holds($ch)
    variable on
    dict unset on $ch
    {*}$late
}

proc harness::daemon::Unhold {ch id} {
    variable holds
    variable on
    if {[info exists holds($ch)]} { after cancel $holds($ch); unset holds($ch) }
    if {[info exists on]} { dict unset on $ch }
    harness::agent::dropWaiter $id [list harness::daemon::Fire $ch]
}

# The cost of an agent: the four token counts, the USD of each with the
# prices of the config, the model calls, and the times.
proc harness::daemon::Cost {id} {
    variable config
    set m [harness::agent::meta $id]
    set p {}
    if {[dict exists $config prices [dict get $m model]]} { set p [dict get $config prices [dict get $m model]] }
    set rows {}
    set total 0.0
    foreach k {in out cache_read cache_write} {
        set n [dict get $m $k]
        set usd [expr {[dict exists $p $k] ? $n * double([dict get $p $k]) / 1e6 : 0.0}]
        set total [expr {$total + $usd}]
        lappend rows [harness::u::jo kind [harness::u::js $k] tokens [harness::u::jn $n] usd [harness::u::jn [format %.4f $usd]]]
    }
    set end [expr {[dict get $m state] eq "running" ? [harness::u::now] : max([dict get $m updated], [dict get $m created])}]
    harness::u::jo id [harness::u::js $id] model [harness::u::js [dict get $m model]] priced [harness::u::jb [expr {$p ne ""}]] \
        rows [harness::u::jl $rows] usd [harness::u::jn [format %.4f $total]] calls [harness::u::jn [dict get $m turns]] \
        wall_ms [harness::u::jn [expr {$end - [dict get $m created]}]] model_ms [harness::u::jn [dict get $m model_ms]] \
        tool_ms [harness::u::jn [dict get $m tool_ms]] \
        idle_ms [harness::u::jn [expr {[dict get $m idle_ms] + ([dict get $m paused] > 0 && [dict get $m state] ne "running" ? $end - [dict get $m paused] : 0)}]]
}
