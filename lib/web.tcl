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
#   /auth/secret           {secret}: the shared secret of the state
#                          folder (`serve --secret-login`); then a
#                          session cookie, as for a passkey.
#
# The shared secret is a second way in, off by default. It is 160 random
# bits in base32, in the file web-secret of the state folder (mode 0600);
# a restart reuses it, and `jcode secret --new` makes a new one and ends
# each session. The check compares in constant time. Five wrong tries
# lock this way for 10 minutes. The secret is never in a log, a URL, a
# reply, or an error text. It is weaker than a passkey: a copy of the
# file or of the text is enough to sign in.
#
# A challenge is 32 random bytes, valid for one try and 2 minutes. The
# one-time code allows 5 tries; then only a restart of the daemon makes
# a new code. There is no other way in: with no signature check
# (jcode::sig::missing), each sign-in fails.

namespace eval jcode::web {
    variable state ""
    variable origin ""
    variable rpId localhost
    variable code ""
    variable tries 0
    variable challenges {}
    variable keys {}
    variable dir [file join [file dirname [file dirname [file normalize [info script]]]] web]
    variable secret ""
    variable secretTries 0
    variable secretLock 0
    variable csp "default-src 'none'; script-src 'self'; connect-src 'self'; style-src 'self'; img-src 'self'; base-uri 'none'; form-action 'none'; frame-ancestors 'none'"
}

proc jcode::web::KeysFile {} {
    variable state
    file join $state passkeys.json
}

proc jcode::web::Load {} {
    variable keys
    set keys {}
    if {[file exists [KeysFile]]} {
        foreach k [jcode::u::parse [jcode::u::slurp [KeysFile]]] {
            lappend keys [dict create id [jcode::u::unb64url [dict get $k id]] alg [dict get $k alg] \
                pub [binary decode hex [dict get $k pub]] count [dict get $k count] created [dict get $k created]]
        }
    }
}

proc jcode::web::Save {} {
    variable keys
    set items [lmap k $keys {
        jcode::u::jo id [jcode::u::js [jcode::u::b64url [dict get $k id]]] alg [jcode::u::jn [dict get $k alg]] \
            pub [jcode::u::js [binary encode hex [dict get $k pub]]] count [jcode::u::jn [dict get $k count]] \
            created [jcode::u::jn [dict get $k created]]
    }]
    jcode::u::spit [KeysFile] [jcode::u::jl $items] 0o600
}

# Gives the one-time code of the first passkey (or of one more).
proc jcode::web::init {stateDir origin_ {secretOn 0}} {
    variable state $stateDir
    variable origin $origin_
    variable code [jcode::u::randhex 5]
    variable tries 0
    variable challenges {}
    variable secret ""
    variable secretTries 0
    variable secretLock 0
    Load
    if {$secretOn} { LoadSecret }
    return $code
}

proc jcode::web::SecretFile {} { variable state; file join $state web-secret }

# The secret of the file, or a new one in a new file.
proc jcode::web::LoadSecret {} {
    variable secret
    set f [SecretFile]
    if {[file exists $f]} {
        set s [Norm [jcode::u::slurp $f]]
        if {[string length $s] == 32} { set secret $s; return }
    }
    NewSecret
}

# Makes a new secret: 20 random bytes in base32, in the file in groups of
# four letters for typing.
proc jcode::web::NewSecret {} {
    variable secret
    set a ABCDEFGHIJKLMNOPQRSTUVWXYZ234567
    binary scan [binary decode hex [jcode::u::randhex 20]] B* bits
    set s ""
    for {set i 0} {$i < 160} {incr i 5} { append s [string index $a [expr "0b[string range $bits $i [expr {$i + 4}]]"]] }
    set secret $s
    set groups [regexp -all -inline {.{4}} $s]
    jcode::u::spit [SecretFile] "[join $groups -]\n" 0o600
}

# A typed secret in the form of the file: capitals, no space or dash.
proc jcode::web::Norm {s} {
    string toupper [regsub -all {[\s-]} $s ""]
}

# The way of the secret: on or off.
proc jcode::web::secretOn {} { variable secret; expr {$secret ne ""} }

proc jcode::web::Reply {ch code type body {extra {}}} {
    variable csp
    jcode::http::reply $ch $code $type $body [list Content-Security-Policy $csp {*}$extra]
}

proc jcode::web::Json {ch code body {extra {}}} {
    Reply $ch $code application/json $body $extra
}

proc jcode::web::Err {ch code text} {
    Json $ch $code [jcode::u::jo error [jcode::u::js $text]]
}

proc jcode::web::Challenge {kind} {
    variable challenges
    set c [jcode::u::b64url [binary decode hex [jcode::u::randhex 32]]]
    dict set challenges $kind [dict create value $c until [expr {[jcode::u::now] + 120000}]]
    return $c
}

# Takes the pending challenge of KIND: one try only.
proc jcode::web::Take {kind} {
    variable challenges
    if {![dict exists $challenges $kind]} { error "no challenge: begin again" }
    set c [dict get $challenges $kind]
    dict unset challenges $kind
    if {[dict get $c until] < [jcode::u::now]} { error "the challenge is too old: begin again" }
    dict get $c value
}

proc jcode::web::handle {req} {
    variable origin
    variable dir
    set ch [dict get $req chan]
    set path [dict get $req path]
    set m [dict get $req method]
    if {[string match 127.0.0.1:* [jcode::daemon::Header $req host]] && $m eq "GET" && ![string match /auth/* $path]} {
        return [jcode::http::reply $ch 302 text/plain "use $origin/" [list Location $origin$path]]
    }
    if {$m eq "GET"} {
        switch -- $path {
            / { return [Reply $ch 200 "text/html; charset=utf-8" [jcode::u::slurp [file join $dir index.html]]] }
            /app.js { return [Reply $ch 200 "text/javascript; charset=utf-8" [jcode::u::slurp [file join $dir app.js]]] }
            /app.css { return [Reply $ch 200 "text/css; charset=utf-8" [jcode::u::slurp [file join $dir app.css]]] }
            /auth/state { return [State $req] }
        }
        return [Err $ch 404 "not found"]
    }
    if {$m ne "POST" || ![string match /auth/* $path]} { return [Err $ch 405 "not allowed"] }
    if {[jcode::daemon::Header $req origin] ne $origin} { return [Err $ch 403 "refused: a bad origin"] }
    # A route that a session can use also needs the CSRF token of it.
    set sid [jcode::daemon::Session $req]
    if {$sid ne "" && $path in {/auth/register/begin /auth/register/finish /auth/logout}
        && ![jcode::u::same [jcode::daemon::Header $req x-csrf] [jcode::daemon::csrf $sid]]} {
        return [Err $ch 403 "refused: a bad CSRF token"]
    }
    set body {}
    if {[string trim [dict get $req body]] ne "" && ([catch {jcode::u::parse [dict get $req body]} body] || [catch {dict size $body}])} {
        return [Err $ch 400 "the body is not a JSON object"]
    }
    if {[catch {Auth $req $path $body} r]} {
        return [Err $ch 400 $r]
    }
    lassign $r json extra
    Json $ch 200 $json $extra
}

proc jcode::web::State {req} {
    variable keys
    set sid [jcode::daemon::Session $req]
    set out [list registered [jcode::u::jb [expr {[llength $keys] > 0}]] signedIn [jcode::u::jb [expr {$sid ne ""}]] \
        secret [jcode::u::jb [secretOn]] \
        missing [jcode::u::js [jcode::sig::missing]] name [jcode::u::js $::jcode::NAME]]
    if {$sid ne ""} { lappend out csrf [jcode::u::js [jcode::daemon::csrf $sid]] }
    Json [dict get $req chan] 200 [jcode::u::jo {*}$out]
}

proc jcode::web::Field {body k} {
    if {![dict exists $body $k] || [dict get $body $k] eq ""} { error "the request has no $k" }
    dict get $body $k
}

# Runs one sign-in route. Gives {json extraHeaders}.
proc jcode::web::Auth {req path body} {
    variable code
    variable tries
    variable keys
    variable origin
    variable rpId
    set name $::jcode::NAME
    switch -- $path {
        /auth/secret {
            variable secret
            variable secretTries
            variable secretLock
            if {$secret eq ""} { error "the sign-in with the secret is off" }
            if {$secretLock > [jcode::u::now]} {
                error "the sign-in with the secret is locked for [expr {($secretLock - [jcode::u::now] + 59999) / 60000}] min after 5 wrong tries"
            }
            set given [expr {[dict exists $body secret] ? [Norm [dict get $body secret]] : ""}]
            # jcode::u::same takes the same time for each text of the
            # length of the secret: no early end at the first difference.
            if {![jcode::u::same $given $secret]} {
                if {[incr secretTries] >= 5} {
                    set secretTries 0
                    set secretLock [expr {[jcode::u::now] + 600000}]
                    puts "[clock format [clock seconds] -format %H:%M:%S]: the sign-in with the secret is locked for 10 min after 5 wrong tries"
                    flush stdout
                }
                error "a wrong secret"
            }
            set secretTries 0
            set sid [jcode::daemon::newSession]
            return [list [jcode::u::jo ok [jcode::u::jb 1] csrf [jcode::u::js [jcode::daemon::csrf $sid]]] \
                [list Set-Cookie "sid=$sid; HttpOnly; SameSite=Strict; Path=/; Max-Age=43200"]]
        }
        /auth/register/begin {
            set sid [jcode::daemon::Session $req]
            if {$sid eq ""} {
                if {$code eq "" || $tries >= 5} { error "no one-time code is valid: restart the daemon for a new one" }
                set given [expr {[dict exists $body code] ? [string trim [dict get $body code]] : ""}]
                if {![jcode::u::same $given $code]} {
                    incr tries
                    error "a wrong one-time code"
                }
            }
            set c [Challenge register]
            set exclude [lmap k $keys { jcode::u::jo type [jcode::u::js public-key] id [jcode::u::js [jcode::u::b64url [dict get $k id]]] }]
            set opts [jcode::u::jo challenge [jcode::u::js $c] \
                rp [jcode::u::jo id [jcode::u::js $rpId] name [jcode::u::js $name]] \
                user [jcode::u::jo id [jcode::u::js [jcode::u::b64url owner]] name [jcode::u::js owner] displayName [jcode::u::js "the owner"]] \
                pubKeyCredParams [jcode::u::ja [jcode::u::jo type [jcode::u::js public-key] alg [jcode::u::jn -7]] [jcode::u::jo type [jcode::u::js public-key] alg [jcode::u::jn -8]]] \
                authenticatorSelection [jcode::u::jo userVerification [jcode::u::js required] residentKey [jcode::u::js preferred]] \
                excludeCredentials [jcode::u::jl $exclude] \
                attestation [jcode::u::js none] timeout [jcode::u::jn 300000] hints [jcode::u::ja [jcode::u::js hybrid]]]
            return [list $opts {}]
        }
        /auth/register/finish {
            set c [Take register]
            set k [jcode::webauthn::register [Field $body clientDataJSON] [Field $body attestationObject] $c $origin $rpId]
            foreach old $keys { if {[dict get $old id] eq [dict get $k id]} { error "this passkey is already registered" } }
            dict set k created [jcode::u::now]
            lappend keys $k
            Save
            # The code was for one passkey.
            if {[jcode::daemon::Session $req] eq ""} { set code "" }
            return [list [jcode::u::jo ok [jcode::u::jb 1]] {}]
        }
        /auth/login/begin {
            if {[llength $keys] == 0} { error "no passkey is registered" }
            set c [Challenge login]
            set allow [lmap k $keys { jcode::u::jo type [jcode::u::js public-key] id [jcode::u::js [jcode::u::b64url [dict get $k id]]] }]
            return [list [jcode::u::jo challenge [jcode::u::js $c] rpId [jcode::u::js $rpId] \
                allowCredentials [jcode::u::jl $allow] userVerification [jcode::u::js required] timeout [jcode::u::jn 300000] \
                hints [jcode::u::ja [jcode::u::js hybrid]]] {}]
        }
        /auth/login/finish {
            set c [Take login]
            set id [jcode::u::unb64url [Field $body id]]
            set found -1
            set i 0
            foreach k $keys { if {[dict get $k id] eq $id} { set found $i }; incr i }
            if {$found < 0} { error "an unknown passkey" }
            set count [jcode::webauthn::assert [Field $body clientDataJSON] [Field $body authenticatorData] \
                [Field $body signature] [lindex $keys $found] $c $origin $rpId]
            lset keys $found [dict replace [lindex $keys $found] count $count]
            Save
            set sid [jcode::daemon::newSession]
            return [list [jcode::u::jo ok [jcode::u::jb 1] csrf [jcode::u::js [jcode::daemon::csrf $sid]]] \
                [list Set-Cookie "sid=$sid; HttpOnly; SameSite=Strict; Path=/; Max-Age=43200"]]
        }
        /auth/logout {
            set sid [jcode::daemon::Session $req]
            if {$sid ne ""} { jcode::daemon::endSession $sid }
            return [list [jcode::u::jo ok [jcode::u::jb 1]] [list Set-Cookie "sid=; HttpOnly; SameSite=Strict; Path=/; Max-Age=0"]]
        }
    }
    error "no such route"
}
