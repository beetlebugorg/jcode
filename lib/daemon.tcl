# SPDX-License-Identifier: MIT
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

namespace eval jcode::daemon {
    variable state ""
    # The folder of main.tcl: the level cloud sends its files.
    variable src ""
    variable runner ""
    variable port 0
    variable token ""
    variable config {}
    # prices: USD for 1M tokens of each model (input, output, cache read,
    # cache write).
    variable defaults {isolation process region us-east-1 max_turns 40 max_tokens 400000 max_out 4096
        idle_timeout 300 exec_timeout 1800 mem ""
        prices {us.amazon.ergo-1.0 {in 1.10 out 3.30 cache_read 0.033 cache_write 1.375}
            deepseek.v3.2 {in 0.62 out 1.85 cache_read 0 cache_write 0}}}
    variable sessions
    variable sessionMs 43200000
    # serve --secret-login: the sign-in with the shared secret.
    variable secretLogin 0
    variable holds
    variable on {}
}

proc jcode::daemon::origin {} {
    variable port
    return http://localhost:$port
}

# Reads or makes the token file. Gives the token.
proc jcode::daemon::Token {state} {
    set f [file join $state token]
    if {![file exists $f]} {
        jcode::u::spit $f [jcode::u::randhex 32] 0o600
    }
    jcode::u::private $f 00600
    string trim [jcode::u::slurp $f]
}

proc jcode::daemon::Config {state} {
    variable defaults
    set f [file join $state config.json]
    set c $defaults
    if {[file exists $f]} { set c [dict merge $c [jcode::u::parse [jcode::u::slurp $f]]] }
    return $c
}

# Starts the daemon in the state folder STATE on ADDR:PORT. Gives the
# one-time code of the first passkey.
proc jcode::daemon::start {state addr port} {
    variable token
    variable config
    variable sessions
    file mkdir $state
    jcode::u::private $state 00700
    set ::jcode::daemon::state [file normalize $state]
    set token [Token $state]
    set config [Config $state]
    set ::jcode::provider::region [dict get $config region]
    array unset sessions
    jcode::agent::init $state
    set srv [jcode::http::serve $addr $port jcode::daemon::Handle]
    set ::jcode::daemon::port [lindex [fconfigure $srv -sockname] 2]
    jcode::u::spit [file join $state port] $::jcode::daemon::port
    jcode::u::spit [file join $state pid] [pid]
    if {[dict exists $config cloud]} {
        jcode::cloud::configure [dict get $config cloud] $::jcode::daemon::src $::jcode::daemon::runner $::jcode::provider::home
    }
    set code [jcode::web::init $state [origin] [expr {[dict exists $config secret_login] && [string is true -strict [dict get $config secret_login]]
        || $::jcode::daemon::secretLogin}]]
    return [list $srv $code]
}

# GET /api/cloud: the instances of jcode. POST /api/cloud/reap: ends
# each instance after its deadline.
proc jcode::daemon::Cloud {ch m verb} {
    if {[jcode::cloud::check] ne ""} { return [Err $ch 409 [jcode::cloud::check]] }
    if {$m eq "GET" && $verb eq ""} {
        set rows [lmap i [jcode::cloud::instances] {
            jcode::u::jo id [jcode::u::js [dict get $i id]] job [jcode::u::js [dict get $i job]] type [jcode::u::js [dict get $i type]] \
                state [jcode::u::js [dict get $i state]] deadline [jcode::u::jn [dict get $i deadline]] \
                name [jcode::u::js [expr {[dict exists $i name] ? [dict get $i name] : ""}]] \
                model [jcode::u::js [expr {[dict exists $i model] ? [dict get $i model] : ""}]] \
                launched [jcode::u::jn [expr {[dict exists $i launched] ? [dict get $i launched] : 0}]] \
                usd [jcode::u::jn [expr {[dict exists $i launched] && [dict get $i launched] > 0 ? [format %.4f [jcode::cloud::Usd [dict get $i type] [expr {[clock seconds] - [dict get $i launched]}] [expr {[dict exists $i market] ? [dict get $i market] : "spot"}]]] : 0}]]
        }]
        return [Json $ch 200 [jcode::u::jo instances [jcode::u::jl $rows]]]
    }
    if {$m eq "POST" && $verb eq "reap"} {
        return [Json $ch 200 [jcode::u::jo reaped [jcode::u::jl [lmap i [jcode::cloud::reap] { jcode::u::js $i }]]]]
    }
    Err $ch 404 "no such path"
}

proc jcode::daemon::Json {ch code body {extra {}}} {
    jcode::http::reply $ch $code application/json $body $extra
}

proc jcode::daemon::Err {ch code text} {
    Json $ch $code [jcode::u::jo error [jcode::u::js $text]]
}

proc jcode::daemon::Header {req name} {
    set h [dict get $req headers]
    if {[dict exists $h $name]} { return [dict get $h $name] }
    return ""
}

proc jcode::daemon::Cookie {req name} {
    foreach part [split [Header $req cookie] ";"] {
        if {[regexp {^\s*([^=]+)=(.*)$} $part -> k v] && $k eq $name} { return $v }
    }
    return ""
}

# The session of the request, or "".
proc jcode::daemon::Session {req} {
    variable sessions
    set sid [Cookie $req sid]
    if {$sid eq "" || ![info exists sessions($sid)]} { return "" }
    if {[dict get $sessions($sid) until] < [jcode::u::now]} { unset sessions($sid); return "" }
    return $sid
}

proc jcode::daemon::newSession {} {
    variable sessions
    variable sessionMs
    set sid [jcode::u::randhex 32]
    set sessions($sid) [dict create csrf [jcode::u::randhex 16] until [expr {[jcode::u::now] + $sessionMs}]]
    return $sid
}

proc jcode::daemon::endSession {sid} {
    variable sessions
    catch {unset sessions($sid)}
}

proc jcode::daemon::csrf {sid} {
    variable sessions
    dict get $sessions($sid) csrf
}

# Gives "token", "session", or an error text for the reply 401 or 403.
proc jcode::daemon::Who {req} {
    variable token
    set auth [Header $req authorization]
    if {$auth ne ""} {
        if {[Header $req origin] ne ""} { return "refused: a token from a page" }
        if {[regexp {^Bearer (\S+)$} $auth -> t] && [jcode::u::same $t $token]} { return token }
        return "refused: a bad token"
    }
    set sid [Session $req]
    if {$sid eq ""} { return "refused: no session" }
    if {[dict get $req method] ne "GET"} {
        if {[Header $req origin] ne [origin]} { return "refused: a bad origin" }
        if {![jcode::u::same [Header $req x-csrf] [csrf $sid]]} { return "refused: a bad CSRF token" }
    }
    return session
}

proc jcode::daemon::Handle {req} {
    variable port
    set ch [dict get $req chan]
    set host [Header $req host]
    if {$host ni [list localhost:$port 127.0.0.1:$port]} {
        return [jcode::http::reply $ch 421 text/plain "a bad Host header"]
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
    jcode::web::handle $req
}

proc jcode::daemon::Meta {id} {
    jcode::agent::metaJson [jcode::agent::meta $id]
}

proc jcode::daemon::Api {req} {
    variable config
    set ch [dict get $req chan]
    set m [dict get $req method]
    set parts [lrange [split [dict get $req path] /] 2 end]
    set body {}
    if {$m eq "POST" && [string trim [dict get $req body]] ne ""} {
        if {[catch {jcode::u::parse [dict get $req body]} body] || [catch {dict size $body}]} {
            return [Err $ch 400 "the body is not a JSON object"]
        }
    }
    lassign $parts top id verb
    if {$top eq "cloud"} { return [Cloud $ch $m $id] }
    # POST /api/secret: a new shared secret, and the end of each session.
    # Only the token of the state folder (the terminal) may do it.
    if {$top eq "secret" && $m eq "POST"} {
        if {[dict get $req who] ne "token"} { return [Err $ch 403 "refused: only the terminal makes a new secret"] }
        if {![jcode::web::secretOn]} { return [Err $ch 409 "the sign-in with the secret is off: start the daemon with --secret-login"] }
        jcode::web::NewSecret
        variable sessions
        array unset sessions
        return [Json $ch 200 [jcode::u::jo ok [jcode::u::jb 1] file [jcode::u::js [jcode::web::SecretFile]]]]
    }
    if {$top ne "agents"} { return [Err $ch 404 "no such path"] }
    if {$id eq ""} {
        if {$m eq "GET"} {
            # The model USD of each agent, for the list of the page.
            set usd [jcode::u::jo {*}[concat {*}[lmap i [jcode::agent::ids] { list $i [jcode::u::jn [dict get [jcode::u::parse [Cost $i]] usd]] }]]]
            return [Json $ch 200 [jcode::u::jo agents [jcode::u::jl [lmap i [jcode::agent::ids] { Meta $i }]] usd $usd]]
        }
        if {$m eq "POST"} {
            set o [dict filter $body script {k v} { expr {$k in {model dir brief level net run max_turns max_tokens max_out
                idle_timeout exec_timeout mem write env checks base instance_type save max_usd market yes_on_demand pack issue}} }]
            # The price of the model, for a cap in USD (max_usd).
            if {[dict exists $o model] && [dict exists $config prices [dict get $o model]]} {
                dict set o price [dict get $config prices [dict get $o model]]
            }
            if {![dict exists $o max_usd] && [dict exists $config max_usd]} { dict set o max_usd [dict get $config max_usd] }
            set o [dict merge [dict create level [dict get $config isolation] max_turns [dict get $config max_turns] \
                max_tokens [dict get $config max_tokens] max_out [dict get $config max_out] \
                idle_timeout [dict get $config idle_timeout] exec_timeout [dict get $config exec_timeout] mem [dict get $config mem]] $o]
            if {[catch {jcode::agent::start $o} r]} { return [Err $ch 400 $r] }
            return [Json $ch 200 [jcode::u::jo id [jcode::u::js $r]]]
        }
        return [Err $ch 405 "use GET or POST"]
    }
    if {![jcode::agent::exists $id]} { return [Err $ch 404 "no agent $id"] }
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
            if {[catch {jcode::agent::send $id $text [expr {[dict get $req who] eq "token" ? "coordinator" : "owner"}]} e]} {
                return [Err $ch 409 $e]
            }
            return [Json $ch 200 [Meta $id]]
        }
        POST/stop {
            jcode::agent::stop $id
            return [Json $ch 200 [Meta $id]]
        }
        POST/interrupt {
            if {![jcode::agent::interrupt $id]} { return [Err $ch 409 "the agent $id runs no command"] }
            return [Json $ch 200 [Meta $id]]
        }
        GET/cost { return [Json $ch 200 [Cost $id]] }
    }
    Err $ch 404 "no such path"
}

proc jcode::daemon::Num {q k default} {
    if {[dict exists $q $k] && [string is integer -strict [dict get $q $k]] && [dict get $q $k] >= 0} {
        return [dict get $q $k]
    }
    return $default
}

proc jcode::daemon::Entries {id since} {
    jcode::u::jl [lmap e [jcode::agent::read $id $since] {
        jcode::u::jo n [jcode::u::jn [dict get $e n]] t [jcode::u::jn [dict get $e t]] \
            kind [jcode::u::js [dict get $e kind]] text [jcode::u::js [dict get $e text]]
    }]
}

# The entries after SINCE. With WAIT above 0 and no new entry, the reply
# waits up to WAIT seconds for one.
proc jcode::daemon::Read {ch id since wait} {
    set seq [dict get [jcode::agent::meta $id] seq]
    if {$seq > $since || $wait == 0} {
        return [Json $ch 200 [jcode::u::jo state [jcode::u::js [dict get [jcode::agent::meta $id] state]] last [jcode::u::jn $seq] entries [Entries $id $since]]]
    }
    Hold $ch $id $wait [list jcode::daemon::Read $ch $id $since 0] [list jcode::daemon::Read $ch $id $since 0]
}

# Replies when the agent needs input or ends, or after T seconds.
proc jcode::daemon::Wait {ch id t {timedOut 0}} {
    set m [jcode::agent::meta $id]
    if {[dict get $m state] ni {running queued} || $timedOut || $t == 0} {
        return [Json $ch 200 [jcode::u::jo timeout [jcode::u::jb $timedOut] agent [Meta $id]]]
    }
    Hold $ch $id $t [list jcode::daemon::Wait $ch $id $t] [list jcode::daemon::Wait $ch $id 0 1]
}

# Holds the connection CH: each change of the agent runs ON (which can
# hold it again), and the end of T seconds runs LATE. The close of the
# connection removes both.
proc jcode::daemon::Hold {ch id t on late} {
    variable holds
    if {![info exists holds($ch)]} {
        set holds($ch) [after [expr {$t * 1000}] [list jcode::daemon::Late $ch $id $late]]
        jcode::http::longPoll $ch [expr {$t * 1000 + 5000}]
        jcode::http::onDrop $ch [list jcode::daemon::Unhold $ch $id]
    }
    dict set ::jcode::daemon::on $ch $on
    jcode::agent::onChange $id [list jcode::daemon::Fire $ch]
}

proc jcode::daemon::Fire {ch} {
    variable on
    if {![dict exists $on $ch]} return
    set cmd [dict get $on $ch]
    dict unset on $ch
    {*}$cmd
}

proc jcode::daemon::Late {ch id late} {
    variable holds
    unset -nocomplain holds($ch)
    variable on
    dict unset on $ch
    {*}$late
}

proc jcode::daemon::Unhold {ch id} {
    variable holds
    variable on
    if {[info exists holds($ch)]} { after cancel $holds($ch); unset holds($ch) }
    if {[info exists on]} { dict unset on $ch }
    jcode::agent::dropWaiter $id [list jcode::daemon::Fire $ch]
}

# The cost of an agent: the four token counts, the USD of each with the
# prices of the config, the model calls, and the times.
proc jcode::daemon::Cost {id} {
    variable config
    set m [jcode::agent::meta $id]
    set p {}
    if {[dict exists $config prices [dict get $m model]]} { set p [dict get $config prices [dict get $m model]] }
    set rows {}
    set total 0.0
    foreach k {in out cache_read cache_write} {
        set n [dict get $m $k]
        set usd [expr {[dict exists $p $k] ? $n * double([dict get $p $k]) / 1e6 : 0.0}]
        set total [expr {$total + $usd}]
        lappend rows [jcode::u::jo kind [jcode::u::js $k] tokens [jcode::u::jn $n] usd [jcode::u::jn [format %.4f $usd]]]
    }
    set end [expr {[dict get $m state] eq "running" ? [jcode::u::now] : max([dict get $m updated], [dict get $m created])}]
    jcode::u::jo id [jcode::u::js $id] model [jcode::u::js [dict get $m model]] priced [jcode::u::jb [expr {$p ne ""}]] \
        rows [jcode::u::jl $rows] usd [jcode::u::jn [format %.4f $total]] calls [jcode::u::jn [dict get $m turns]] \
        wall_ms [jcode::u::jn [expr {$end - [dict get $m created]}]] model_ms [jcode::u::jn [dict get $m model_ms]] \
        tool_ms [jcode::u::jn [dict get $m tool_ms]] \
        idle_ms [jcode::u::jn [expr {[dict get $m idle_ms] + ([dict get $m paused] > 0 && [dict get $m state] ne "running" ? $end - [dict get $m paused] : 0)}]]
}
