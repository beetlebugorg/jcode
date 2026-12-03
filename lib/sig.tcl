# SPDX-License-Identifier: BSD-2-Clause
#
# The two primitives of the passkey check, behind one small interface:
#
#   harness::sig::sha256 BYTES          the SHA-256 of BYTES, 32 bytes
#   harness::sig::verify ALG PUB MSG SIG 1 when SIG is a valid signature
#   harness::sig::missing               "" or the reason of a refusal
#
# This file has no algorithm of its own.
#
# verify uses `ztcl::crypto verify` (Ed25519 and ECDSA P-256 with
# SHA-256). ztcl 1.0.0-beta.7 has no such command: the module comes
# with the pull request "Add ztcl::crypto". With no module, `verify`
# gives 0 and `missing` gives the reason, so each sign-in fails.
#
# sha256 uses `ztcl::meter record -script TEXT`, whose record holds the
# SHA-256 of the UTF-8 of TEXT: the only SHA-256 of ztcl 1.0.0-beta.7
# for a script. It takes only bytes that are valid UTF-8, such as the
# client data of WebAuthn (JSON text) and an RP id.

namespace eval harness::sig {
    variable crypto [expr {![catch {package require ztcl::crypto}]}]
}

proc harness::sig::missing {} {
    variable crypto
    if {!$crypto} {
        return "this ztcl has no command that checks a signature: it needs `ztcl::crypto verify` (Ed25519 and ECDSA P-256)"
    }
    if {[llength [info commands ::ztcl::meter]] == 0} {
        return "the daemon has no capability meter, the source of SHA-256"
    }
    return ""
}

proc harness::sig::sha256 {bytes} {
    if {[llength [info commands ::ztcl::meter]] == 0} { error "no SHA-256: the daemon needs the capability meter" }
    set text [encoding convertfrom utf-8 $bytes]
    if {[encoding convertto utf-8 $text] ne $bytes} { error "SHA-256 here takes only valid UTF-8" }
    if {"harness-sha" ni [ztcl::meter list]} { ztcl::meter create harness-sha }
    set rec [ztcl::meter record harness-sha -script $text]
    binary decode hex [ztcl::json get $rec script_sha256]
}

# ALG is the COSE number: -7 (ES256: PUB is the SEC 1 point, SIG is DER)
# or -8 (EdDSA: PUB is the Ed25519 key of 32 bytes).
proc harness::sig::verify {alg pub msg sig} {
    variable crypto
    if {!$crypto} { return 0 }
    switch -- $alg {
        -7 { set name ecdsa-p256-sha256 }
        -8 { set name ed25519 }
        default { return 0 }
    }
    if {[catch {ztcl::crypto verify $name $pub $msg $sig} ok]} { return 0 }
    expr {$ok == 1}
}
