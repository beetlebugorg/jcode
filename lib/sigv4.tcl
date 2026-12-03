# SPDX-License-Identifier: MIT
#
# AWS Signature Version 4 in Tcl, and the HTTPS transport of Bedrock.
#
# The signature follows the published steps of SigV4:
#   1. The canonical request: the method, the canonical URI (each path
#      segment URI-encoded, then encoded a second time, as each service
#      but S3 needs), the sorted query, the sorted lowercase headers,
#      the list of signed headers, and the SHA-256 hex of the body.
#   2. The string to sign: the algorithm, the date-time, the scope
#      (date/region/service/aws4_request), and the SHA-256 hex of step 1.
#   3. The signing key: HMAC-SHA256 chained over the date, the region,
#      the service, and "aws4_request", from "AWS4" + the secret key.
#   4. The signature: the hex HMAC-SHA256 of step 2 with the key of 3.
# The hash and the HMAC come from `ztcl::crypto` (std.crypto of Zig);
# this file has no primitive of its own.
#
# The credentials come from the standard means of AWS, at run time:
# the [default] keys of ~/.aws/credentials when the file has them, else
# `aws configure export-credentials --format process`. They stay in
# memory and are never written or printed. They load again five minutes
# before they expire.
#
# The transport is HTTP/1.1 over `ztcl::tls socket`. The TLS handshake
# blocks the event loop for one round trip; the read of the reply yields.
# The name lookup of ztcl 1.0.0-beta.7 reads only the hosts file, so the
# address comes from `getent ahostsv4` (the resolver of the host), and
# the socket opens the address with -servername. The network policy of
# the daemon must then allow the address: `--net any`.

namespace eval jcode::sigv4 {
    variable creds {}
    # The name lookup goes through getent (see https): with no getent
    # (macOS), the aws program stays the transport.
    variable getent ""
    foreach p {/usr/bin/getent /bin/getent} { if {$getent eq "" && [file executable $p]} { set getent $p } }
    variable ok [expr {![catch {package require ztcl::crypto}]
        && [llength [info commands ::ztcl::crypto::hmac]]
        && ![catch {package require ztcl::tls}] && $getent ne ""}]
}

proc jcode::sigv4::Hex {bytes} { binary encode hex $bytes }

proc jcode::sigv4::Sha {text} {
    Hex [ztcl::crypto hash sha256 [encoding convertto utf-8 $text]]
}

proc jcode::sigv4::Mac {key text} {
    ztcl::crypto hmac sha256 $key [encoding convertto utf-8 $text]
}

# The URI encoding of SigV4: each byte but A-Z a-z 0-9 - _ . ~ becomes
# %XX. With slash 0, a "/" stays.
proc jcode::sigv4::Enc {text {slash 1}} {
    set out ""
    foreach c [split [encoding convertto utf-8 $text] ""] {
        if {[string match {[A-Za-z0-9_.~-]} $c] || (!$slash && $c eq "/")} {
            append out $c
        } else {
            append out [format %%%02X [scan $c %c]]
        }
    }
    return $out
}

# The signing key for a date (YYYYMMDD), a region, and a service.
proc jcode::sigv4::Key {secret date region service} {
    set k [encoding convertto utf-8 AWS4$secret]
    foreach part [list $date $region $service aws4_request] {
        set k [Mac $k $part]
    }
    return $k
}

# Signs a request. PATH is the encoded path of the request, QUERY a
# list of {name value} pairs (not encoded), and HEADERS a dict. CREDS
# is a dict: id, secret, and an optional token. AMZDATE is the time as
# YYYYMMDDTHHMMSSZ. It gives the headers to send: HEADERS with
# X-Amz-Date, X-Amz-Security-Token (with a token), and Authorization.
# It gives the steps too, for the tests: a dict with headers, creq,
# sts, and sig.
proc jcode::sigv4::sign {method host path query headers body region service creds amzdate {payload ""}} {
    set date [string range $amzdate 0 7]
    dict set headers Host $host
    dict set headers X-Amz-Date $amzdate
    if {[dict exists $creds token] && [dict get $creds token] ne ""} {
        dict set headers X-Amz-Security-Token [dict get $creds token]
    }
    set canon {}
    dict for {k v} $headers {
        # Trim the value and fold each run of spaces to one.
        dict set canon [string tolower $k] [regsub -all { +} [string trim $v] " "]
    }
    set names [lsort [dict keys $canon]]
    set lines ""
    foreach n $names { append lines "$n:[dict get $canon $n]\n" }
    set signed [join $names ";"]
    set q {}
    foreach pair $query { lappend q "[Enc [lindex $pair 0]]=[Enc [lindex $pair 1]]" }
    set q [join [lsort $q] &]
    set uri [Enc $path 0]
    if {$uri eq ""} { set uri / }
    # PAYLOAD: the hash of a body of bytes, or UNSIGNED-PAYLOAD (S3).
    if {$payload eq ""} { set payload [Sha $body] }
    set creq [join [list $method $uri $q $lines $signed $payload] \n]
    set scope $date/$region/$service/aws4_request
    set sts [join [list AWS4-HMAC-SHA256 $amzdate $scope [Sha $creq]] \n]
    set sig [Hex [Mac [Key [dict get $creds secret] $date $region $service] $sts]]
    dict set headers Authorization "AWS4-HMAC-SHA256 Credential=[dict get $creds id]/$scope, SignedHeaders=$signed, Signature=$sig"
    dict create headers $headers creq $creq sts $sts sig $sig
}

# The [default] keys of a credentials file, or an empty dict.
proc jcode::sigv4::FileCreds {path} {
    if {![file readable $path]} { return {} }
    set in 0
    set d {}
    foreach line [split [jcode::u::slurp $path] \n] {
        set line [string trim $line]
        if {[regexp {^\[(.*)\]$} $line -> name]} {
            set in [expr {[string trim $name] eq "default"}]
        } elseif {$in && [regexp {^([a-z_]+)\s*=\s*(.*)$} $line -> k v]} {
            dict set d $k [string trim $v]
        }
    }
    if {![dict exists $d aws_access_key_id] || ![dict exists $d aws_secret_access_key]} { return {} }
    set c [dict create id [dict get $d aws_access_key_id] secret [dict get $d aws_secret_access_key] expires 0]
    if {[dict exists $d aws_session_token]} { dict set c token [dict get $d aws_session_token] }
    return $c
}

# The credentials, from memory, the file, or the aws program. It must
# run in a coroutine. It gives a dict with ok, and the credentials or
# error. No catch spans the yield of the aws program.
proc jcode::sigv4::creds {home} {
    variable creds
    if {$creds ne "" && ([dict get $creds expires] == 0 || [dict get $creds expires] > [clock seconds] + 300)} {
        return [dict create ok 1 creds $creds]
    }
    if {[catch {FileCreds [file join $home .aws credentials]} c]} { set c {} }
    if {$c ne ""} {
        set creds $c
        return [dict create ok 1 creds $c]
    }
    set r [jcode::isolate::program [list $::jcode::provider::aws configure export-credentials --format process < /dev/null 2>@1] 60]
    if {[dict get $r code] != 0} {
        return [dict create ok 0 error "aws configure export-credentials failed (exit [dict get $r code])"]
    }
    if {[catch {
        set t [jcode::u::parse [dict get $r output]]
        set c [dict create id [dict get $t AccessKeyId] secret [dict get $t SecretAccessKey] expires 0]
        if {[dict exists $t SessionToken]} { dict set c token [dict get $t SessionToken] }
        if {[dict exists $t Expiration] && [dict get $t Expiration] ne ""} {
            set e [regsub {(\.\d+)?(Z|[+-]00:?00)$} [dict get $t Expiration] ""]
            dict set c expires [clock scan $e -format %Y-%m-%dT%H:%M:%S -gmt 1]
        }
    }]} {
        # The text of the error can hold the output, so it is not shown.
        return [dict create ok 0 error "a bad reply of aws configure export-credentials"]
    }
    set creds $c
    dict create ok 1 creds $c
}

# The decoded body of a chunked reply.
proc jcode::sigv4::Unchunk {data} {
    set out ""
    set i 0
    while {1} {
        set e [string first \r\n $data $i]
        if {$e < 0} { error "a bad chunk" }
        set n [scan [lindex [split [string range $data $i [expr {$e - 1}]] ";"] 0] %x]
        if {$n eq "" || $n == 0} { return $out }
        append out [string range $data [expr {$e + 2}] [expr {$e + 1 + $n}]]
        set i [expr {$e + 4 + $n}]
    }
}

# One HTTPS request. It must run in a coroutine. It gives a dict:
# status and body (text), or status 0 and error. It never throws.
proc jcode::sigv4::https {host path headers body} {
    set bytes [encoding convertto utf-8 $body]
    set r [jcode::isolate::program [list $::jcode::sigv4::getent ahostsv4 $host < /dev/null 2>@1] 30]
    set ip [lindex [dict get $r output] 0]
    if {[dict get $r code] != 0 || ![regexp {^\d+\.\d+\.\d+\.\d+$} $ip]} {
        return [dict create status 0 error "no address for $host"]
    }
    if {[catch {
        set ch [ztcl::tls socket -servername $host $ip 443]
        fconfigure $ch -translation binary -buffering full
        set h "POST $path HTTP/1.1\r\nConnection: close\r\nContent-Length: [string length $bytes]\r\n"
        dict for {k v} $headers { append h "$k: $v\r\n" }
        puts -nonewline $ch "$h\r\n$bytes"
        flush $ch
        fileevent $ch readable [list [info coroutine] more]
    } e]} {
        catch {close $ch}
        return [dict create status 0 error "the connection to $host: $e"]
    }
    # A TLS channel of ztcl has no non-blocking mode: the wait for the
    # first byte (the time of the model) yields, and the read of the
    # rest blocks.
    jcode::isolate::Running [list sock $ch ""]
    yield
    if {[catch {
        fileevent $ch readable {}
        set data [read $ch]
    } e]} {
        set data ""
        set err $e
    }
    jcode::isolate::Running ""
    catch {close $ch}
    if {[info exists err]} { return [dict create status 0 error "the reply of $host: $err"] }
    set end [string first \r\n\r\n $data]
    if {$end < 0 || ![regexp {^HTTP/1\.[01] (\d+)} $data -> code]} {
        return [dict create status 0 error "a bad reply of $host"]
    }
    set head [string range $data 0 $end]
    set rest [string range $data [expr {$end + 4}] end]
    if {[regexp -nocase {\ntransfer-encoding:\s*chunked} $head]} {
        if {[catch {Unchunk $rest} rest]} { return [dict create status 0 error "a bad chunked reply of $host"] }
    }
    dict create status $code body [encoding convertfrom -profile replace utf-8 $rest]
}

# The Converse call of Bedrock, signed in Tcl. It gives the reply JSON
# as text, or an error.
proc jcode::sigv4::converse {home region model json} {
    set c [creds $home]
    if {![dict get $c ok]} { return [dict create ok 0 error [dict get $c error]] }
    set host bedrock-runtime.$region.amazonaws.com
    set path /model/[Enc $model]/converse
    set amzdate [clock format [clock seconds] -format %Y%m%dT%H%M%SZ -gmt 1]
    set s [sign POST $host $path {} {Content-Type application/json Accept application/json} $json $region bedrock [dict get $c creds] $amzdate]
    set r [https $host $path [dict get $s headers] $json]
    if {[dict get $r status] == 0} { return [dict create ok 0 error [dict get $r error]] }
    if {[dict get $r status] != 200} {
        # A 403 can come from old credentials: load them again next time.
        if {[dict get $r status] == 403} { variable creds; set creds {} }
        return [dict create ok 0 error "Bedrock gave HTTP [dict get $r status]: [jcode::u::line [dict get $r body] 400]"]
    }
    dict create ok 1 body [dict get $r body]
}
