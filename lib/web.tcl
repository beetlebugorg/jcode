# SPDX-License-Identifier: MIT
#
# The web page of the daemon and the passkey sign-in.
#
# The page (web/index.html, web/app.js, web/app.css) is static. It reads
# and changes the agents through the API with the session cookie.
# The RP id is "localhost", so the page must load from
# http://localhost:PORT: a browser treats that origin as a secure
# context, and a GET to 127.0.0.1 gets a redirect to it.
#
# The sign-in routes, each a POST with the Origin of the daemon:
#   /auth/register/begin   {code}: the one-time code of the terminal, or
#                          a session. Gives the options of create().
#   /auth/register/finish  the result of create(). Stores the passkey.
#                          It does not sign in.
#   /auth/login/begin      gives the options of get().
#   /auth/login/finish     the result of get(). The checks of
#                          webauthn.tcl; then a session cookie.
#   /auth/logout
# GET /auth/state gives {registered, signedIn, csrf, missing}.
#
# A challenge is 32 random bytes, valid for one try and 2 minutes. The
# one-time code allows 5 tries; then only a restart of the daemon makes
# a new code. There is no other way in: with no signature check
# (harness::sig::missing), each sign-in fails.

namespace eval harness::web {
    variable state ""
    variable origin ""
    variable rpId localhost
    variable code ""
    variable tries 0
    variable challenges {}
    variable keys {}
    variable dir [file join [file dirname [file dirname [file normalize [info script]]]] web]
    variable csp "default-src 'none'; script-src 'self'; connect-src 'self'; style-src 'self'; img-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'"
}

proc harness::web::KeysFile {} {
    variable state
    file join $state passkeys.json
}

proc harness::web::Load {} {
    variable keys
    set keys {}
    if {[file exists [KeysFile]]} {
        foreach k [harness::u::parse [harness::u::slurp [KeysFile]]] {
            lappend keys [dict create id [harness::u::unb64url [dict get $k id]] alg [dict get $k alg] \
                pub [binary decode hex [dict get $k pub]] count [dict get $k count] created [dict get $k created]]
        }
    }
}

proc harness::web::Save {} {
    variable keys
    set items [lmap k $keys {
        harness::u::jo id [harness::u::js [harness::u::b64url [dict get $k id]]] alg [harness::u::jn [dict get $k alg]] \
            pub [harness::u::js [binary encode hex [dict get $k pub]]] count [harness::u::jn [dict get $k count]] \
            created [harness::u::jn [dict get $k created]]
    }]
    harness::u::spit [KeysFile] [harness::u::jl $items] 0o600
}

# Gives the one-time code of the first passkey (or of one more).
proc harness::web::init {stateDir origin_} {
    variable state $stateDir
    variable origin $origin_
    variable code [harness::u::randhex 5]
    variable tries 0
    variable challenges {}
    Load
    return $code
}

proc harness::web::Reply {ch code type body {extra {}}} {
    variable csp
    harness::http::reply $ch $code $type $body [list Content-Security-Policy $csp {*}$extra]
}

proc harness::web::Json {ch code body {extra {}}} {
    Reply $ch $code application/json $body $extra
}

proc harness::web::Err {ch code text} {
    Json $ch $code [harness::u::jo error [harness::u::js $text]]
}

proc harness::web::Challenge {kind} {
    variable challenges
    set c [harness::u::b64url [binary decode hex [harness::u::randhex 32]]]
    dict set challenges $kind [dict create value $c until [expr {[harness::u::now] + 120000}]]
    return $c
}

# Takes the pending challenge of KIND: one try only.
proc harness::web::Take {kind} {
    variable challenges
    if {![dict exists $challenges $kind]} { error "no challenge: begin again" }
    set c [dict get $challenges $kind]
    dict unset challenges $kind
    if {[dict get $c until] < [harness::u::now]} { error "the challenge is too old: begin again" }
    dict get $c value
}

proc harness::web::handle {req} {
    variable origin
    variable dir
    set ch [dict get $req chan]
    set path [dict get $req path]
    set m [dict get $req method]
    if {[string match 127.0.0.1:* [harness::daemon::Header $req host]] && $m eq "GET" && ![string match /auth/* $path]} {
        return [harness::http::reply $ch 302 text/plain "use $origin/" [list Location $origin$path]]
    }
    if {$m eq "GET"} {
        switch -- $path {
            / { return [Reply $ch 200 "text/html; charset=utf-8" [harness::u::slurp [file join $dir index.html]]] }
            /app.js { return [Reply $ch 200 "text/javascript; charset=utf-8" [harness::u::slurp [file join $dir app.js]]] }
            /app.css { return [Reply $ch 200 "text/css; charset=utf-8" [harness::u::slurp [file join $dir app.css]]] }
            /auth/state { return [State $req] }
        }
        return [Err $ch 404 "not found"]
    }
    if {$m ne "POST" || ![string match /auth/* $path]} { return [Err $ch 405 "not allowed"] }
    if {[harness::daemon::Header $req origin] ne $origin} { return [Err $ch 403 "refused: a bad origin"] }
    # A route that a session can use also needs the CSRF token of it.
    set sid [harness::daemon::Session $req]
    if {$sid ne "" && $path in {/auth/register/begin /auth/register/finish /auth/logout}
        && ![harness::u::same [harness::daemon::Header $req x-csrf] [harness::daemon::csrf $sid]]} {
        return [Err $ch 403 "refused: a bad CSRF token"]
    }
    set body {}
    if {[string trim [dict get $req body]] ne "" && ([catch {harness::u::parse [dict get $req body]} body] || [catch {dict size $body}])} {
        return [Err $ch 400 "the body is not a JSON object"]
    }
    if {[catch {Auth $req $path $body} r]} {
        return [Err $ch 400 $r]
    }
    lassign $r json extra
    Json $ch 200 $json $extra
}

proc harness::web::State {req} {
    variable keys
    set sid [harness::daemon::Session $req]
    set out [list registered [harness::u::jb [expr {[llength $keys] > 0}]] signedIn [harness::u::jb [expr {$sid ne ""}]] \
        missing [harness::u::js [harness::sig::missing]] name [harness::u::js $::harness::NAME]]
    if {$sid ne ""} { lappend out csrf [harness::u::js [harness::daemon::csrf $sid]] }
    Json [dict get $req chan] 200 [harness::u::jo {*}$out]
}

proc harness::web::Field {body k} {
    if {![dict exists $body $k] || [dict get $body $k] eq ""} { error "the request has no $k" }
    dict get $body $k
}

# Runs one sign-in route. Gives {json extraHeaders}.
proc harness::web::Auth {req path body} {
    variable code
    variable tries
    variable keys
    variable origin
    variable rpId
    set name $::harness::NAME
    switch -- $path {
        /auth/register/begin {
            set sid [harness::daemon::Session $req]
            if {$sid eq ""} {
                if {$code eq "" || $tries >= 5} { error "no one-time code is valid: restart the daemon for a new one" }
                set given [expr {[dict exists $body code] ? [string trim [dict get $body code]] : ""}]
                if {![harness::u::same $given $code]} {
                    incr tries
                    error "a wrong one-time code"
                }
            }
            set c [Challenge register]
            set exclude [lmap k $keys { harness::u::jo type [harness::u::js public-key] id [harness::u::js [harness::u::b64url [dict get $k id]]] }]
            set opts [harness::u::jo challenge [harness::u::js $c] \
                rp [harness::u::jo id [harness::u::js $rpId] name [harness::u::js $name]] \
                user [harness::u::jo id [harness::u::js [harness::u::b64url owner]] name [harness::u::js owner] displayName [harness::u::js "the owner"]] \
                pubKeyCredParams [harness::u::ja [harness::u::jo type [harness::u::js public-key] alg [harness::u::jn -8]] [harness::u::jo type [harness::u::js public-key] alg [harness::u::jn -7]]] \
                authenticatorSelection [harness::u::jo userVerification [harness::u::js required] residentKey [harness::u::js preferred]] \
                excludeCredentials [harness::u::jl $exclude] \
                attestation [harness::u::js none] timeout [harness::u::jn 120000]]
            return [list $opts {}]
        }
        /auth/register/finish {
            set c [Take register]
            set k [harness::webauthn::register [Field $body clientDataJSON] [Field $body attestationObject] $c $origin $rpId]
            foreach old $keys { if {[dict get $old id] eq [dict get $k id]} { error "this passkey is already registered" } }
            dict set k created [harness::u::now]
            lappend keys $k
            Save
            # The code was for one passkey.
            if {[harness::daemon::Session $req] eq ""} { set code "" }
            return [list [harness::u::jo ok [harness::u::jb 1]] {}]
        }
        /auth/login/begin {
            if {[llength $keys] == 0} { error "no passkey is registered" }
            set c [Challenge login]
            set allow [lmap k $keys { harness::u::jo type [harness::u::js public-key] id [harness::u::js [harness::u::b64url [dict get $k id]]] }]
            return [list [harness::u::jo challenge [harness::u::js $c] rpId [harness::u::js $rpId] \
                allowCredentials [harness::u::jl $allow] userVerification [harness::u::js required] timeout [harness::u::jn 120000]] {}]
        }
        /auth/login/finish {
            set c [Take login]
            set id [harness::u::unb64url [Field $body id]]
            set found -1
            set i 0
            foreach k $keys { if {[dict get $k id] eq $id} { set found $i }; incr i }
            if {$found < 0} { error "an unknown passkey" }
            set count [harness::webauthn::assert [Field $body clientDataJSON] [Field $body authenticatorData] \
                [Field $body signature] [lindex $keys $found] $c $origin $rpId]
            lset keys $found [dict replace [lindex $keys $found] count $count]
            Save
            set sid [harness::daemon::newSession]
            return [list [harness::u::jo ok [harness::u::jb 1] csrf [harness::u::js [harness::daemon::csrf $sid]]] \
                [list Set-Cookie "sid=$sid; HttpOnly; SameSite=Strict; Path=/; Max-Age=43200"]]
        }
        /auth/logout {
            set sid [harness::daemon::Session $req]
            if {$sid ne ""} { harness::daemon::endSession $sid }
            return [list [harness::u::jo ok [harness::u::jb 1]] [list Set-Cookie "sid=; HttpOnly; SameSite=Strict; Path=/; Max-Age=0"]]
        }
    }
    error "no such route"
}
