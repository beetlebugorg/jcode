# SPDX-License-Identifier: BSD-2-Clause
#
# The server checks of WebAuthn (Level 2) for one relying party, with no
# host access. `register` checks a new passkey and gives its record.
# `assert` checks a sign-in and gives the new signature counter. Each
# failed check is an error with the reason, so a caller that does not
# catch it lets no one in.
#
# The checks of `register`: the client data (type webauthn.create, the
# challenge, the origin, not cross-origin), the RP id hash, the flags
# user present (UP), user verified (UV), and attested data (AT), and a
# COSE key of ES256 (P-256) or EdDSA (Ed25519). The attestation
# statement is not checked: the one-time code of the terminal of the
# daemon is the trust of the first passkey.
#
# The checks of `assert`: the client data (type webauthn.get, the
# challenge, the origin), the RP id hash, UP and UV, the counter (it must
# grow, unless both counts are 0), and the signature over the
# authenticator data and the SHA-256 of the client data
# (harness::sig::verify).

namespace eval harness::webauthn {
    variable UP 0x01
    variable UV 0x04
    variable AT 0x40
    variable ED 0x80
}

proc harness::webauthn::ClientData {b64 type challenge origin} {
    set bytes [harness::u::unb64url $b64]
    if {[catch {harness::u::parse [encoding convertfrom utf-8 $bytes]} cd] || [catch {dict size $cd}]} {
        error "the client data is not JSON"
    }
    foreach k {type challenge origin} {
        if {![dict exists $cd $k]} { error "the client data has no $k" }
    }
    if {[dict get $cd type] ne $type} { error "the client data type is not $type" }
    if {![harness::u::same [dict get $cd challenge] $challenge]} { error "the challenge does not match" }
    if {[dict get $cd origin] ne $origin} { error "the origin [dict get $cd origin] is not $origin" }
    if {[dict exists $cd crossOrigin] && [dict get $cd crossOrigin] eq "true"} { error "a cross-origin request" }
    return $bytes
}

# Reads the authenticator data. Gives a dict: flags, count, and with AT
# the credential id, alg, and pub.
proc harness::webauthn::AuthData {ad rpId} {
    variable UP
    variable UV
    variable AT
    variable ED
    if {[string length $ad] < 37} { error "the authenticator data is too short" }
    if {![harness::u::same [string range $ad 0 31] [harness::sig::sha256 [encoding convertto utf-8 $rpId]]]} {
        error "the RP id hash does not match"
    }
    binary scan $ad @32cuIu flags count
    if {!($flags & $UP)} { error "the user was not present" }
    if {!($flags & $UV)} { error "the user was not verified" }
    set d [dict create flags $flags count $count]
    set i 37
    if {$flags & $AT} {
        if {[string length $ad] < $i + 18} { error "the attested data is too short" }
        binary scan $ad @[expr {$i + 16}]Su n
        set i [expr {$i + 18}]
        if {$n < 16 || $n > 1023 || [string length $ad] < $i + $n} { error "a bad credential id" }
        dict set d id [string range $ad $i [expr {$i + $n - 1}]]
        incr i $n
        lassign [harness::cbor::item $ad $i] key i
        lassign [Cose $key] alg pub
        dict set d alg $alg
        dict set d pub $pub
    }
    if {$flags & $ED} {
        lassign [harness::cbor::item $ad $i] ext i
    }
    if {$i != [string length $ad]} { error "bytes after the authenticator data" }
    return $d
}

# A COSE key of ES256 or EdDSA. Gives {alg pub}.
proc harness::webauthn::Cose {key} {
    set kty [lindex [harness::cbor::get $key {i 1}] 1]
    set alg [lindex [harness::cbor::get $key {i 3}] 1]
    set crv [lindex [harness::cbor::get $key {i -1}] 1]
    set x [harness::cbor::get $key {i -2}]
    if {[lindex $x 0] ne "b" || [string length [lindex $x 1]] != 32} { error "a bad key: x" }
    if {$kty == 2 && $alg == -7 && $crv == 1} {
        set y [harness::cbor::get $key {i -3}]
        if {[lindex $y 0] ne "b" || [string length [lindex $y 1]] != 32} { error "a bad key: y" }
        return [list -7 "\x04[lindex $x 1][lindex $y 1]"]
    }
    if {$kty == 1 && $alg == -8 && $crv == 6} {
        return [list -8 [lindex $x 1]]
    }
    error "the key is not ES256 or EdDSA"
}

# Checks a new passkey. Gives a dict: id (bytes), alg, pub, count.
proc harness::webauthn::register {clientData attObj challenge origin rpId} {
    ClientData $clientData webauthn.create $challenge $origin
    set att [harness::cbor::decode [harness::u::unb64url $attObj]]
    set ad [harness::cbor::get $att {t authData}]
    if {[lindex $ad 0] ne "b"} { error "the attestation has no authenticator data" }
    set d [AuthData [lindex $ad 1] $rpId]
    if {![dict exists $d id]} { error "the authenticator data has no credential" }
    dict create id [dict get $d id] alg [dict get $d alg] pub [dict get $d pub] count [dict get $d count]
}

# Checks a sign-in with the stored passkey CRED. Gives the new count.
proc harness::webauthn::assert {clientData authData signature cred challenge origin rpId} {
    set missing [harness::sig::missing]
    if {$missing ne ""} { error "sign-in is off: $missing" }
    set cdBytes [ClientData $clientData webauthn.get $challenge $origin]
    set ad [harness::u::unb64url $authData]
    set d [AuthData $ad $rpId]
    set old [dict get $cred count]
    set new [dict get $d count]
    if {($old != 0 || $new != 0) && $new <= $old} { error "the counter did not grow: a copied passkey?" }
    set msg $ad[harness::sig::sha256 $cdBytes]
    if {![harness::sig::verify [dict get $cred alg] [dict get $cred pub] $msg [harness::u::unb64url $signature]]} {
        error "the signature is not valid"
    }
    return $new
}
