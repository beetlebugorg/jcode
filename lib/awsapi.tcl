# SPDX-License-Identifier: MIT
#
# The AWS calls of the daemon loop, as direct HTTPS requests signed with
# SigV4 (lib/sigv4.tcl), not as starts of the aws program. Each start of
# the aws program costs about 1 s of a core; the daemon makes these
# calls at each poll for each job.
#
# The calls:
#   S3:  ListObjectsV2, GetObject, PutObject, CopyObject (REST, XML list).
#   EC2: DescribeInstances, RunInstances, TerminateInstances (Query API,
#        XML answers).
#   Service Quotas: GetServiceQuota (JSON 1.1).
# The XML readers take only the few fields that jcode uses, with regexp
# on the elements. The tests check them on recorded answers
# (tests/data/aws/).
#
# The credentials come from `aws configure export-credentials` for the
# profile of the config, once, and again five minutes before they
# expire. They stay in memory. A call must run in a coroutine, because
# the reply yields. With JCODE_AWS=cli in the environment, or with no
# ztcl::crypto and ztcl::tls in the runner, jcode starts the aws program
# as before.

namespace eval jcode::aws {
    # The credentials of each profile: a dict PROFILE -> creds.
    variable creds {}
    # The address of each host: HOST -> {ip time}.
    variable addr {}
}

# 1 when the native calls can run here and now.
proc jcode::aws::on {} {
    if {[info exists ::env(JCODE_AWS)] && $::env(JCODE_AWS) eq "cli"} { return 0 }
    if {!$::jcode::sigv4::ok} { return 0 }
    expr {[info coroutine] ne ""}
}

# The credentials of PROFILE, or an error. It runs the aws program once
# for each lifetime of the credentials.
proc jcode::aws::Creds {profile} {
    variable creds
    if {[dict exists $creds $profile]} {
        set c [dict get $creds $profile]
        if {[dict get $c expires] == 0 || [dict get $c expires] > [clock seconds] + 300} { return $c }
    }
    set cmd [list $::jcode::provider::aws configure export-credentials --format process]
    if {$profile ne ""} { lappend cmd --profile $profile }
    set r [jcode::isolate::program [list {*}$cmd < /dev/null 2>@1] 60]
    if {[dict get $r code] != 0} { error "aws configure export-credentials failed (exit [dict get $r code])" }
    if {[catch {
        set t [jcode::u::parse [dict get $r output]]
        set c [dict create id [dict get $t AccessKeyId] secret [dict get $t SecretAccessKey] expires 0 token ""]
        if {[dict exists $t SessionToken]} { dict set c token [dict get $t SessionToken] }
        if {[dict exists $t Expiration] && [dict get $t Expiration] ne ""} {
            set e [regsub {(\.\d+)?(Z|[+-]00:?00)$} [dict get $t Expiration] ""]
            dict set c expires [clock scan $e -format %Y-%m-%dT%H:%M:%S -gmt 1]
        }
    }]} {
        # The text of the error can hold the output, so it is not shown.
        error "a bad reply of aws configure export-credentials"
    }
    dict set creds $profile $c
    return $c
}

# The IPv4 address of HOST, from the resolver of the host, kept 5 min.
proc jcode::aws::Addr {host} {
    variable addr
    if {[dict exists $addr $host] && [clock seconds] - [lindex [dict get $addr $host] 1] < 300} {
        return [lindex [dict get $addr $host] 0]
    }
    set r [jcode::isolate::program [list $::jcode::sigv4::getent ahostsv4 $host < /dev/null 2>@1] 30]
    set ip [lindex [dict get $r output] 0]
    if {[dict get $r code] != 0 || ![regexp {^\d+\.\d+\.\d+\.\d+$} $ip]} { error "no address for $host" }
    dict set addr $host [list $ip [clock seconds]]
    return $ip
}

# One signed request. PATH is not encoded; QUERY is a list of {name
# value} pairs; BODY is bytes. It gives a dict: status, head (the
# lowercase headers as a dict), and body (bytes). It throws on a fault
# of the network.
proc jcode::aws::Call {profile region service host method path query headers body {unsigned 0}} {
    set c [Creds $profile]
    set amzdate [clock format [clock seconds] -format %Y%m%dT%H%M%SZ -gmt 1]
    set ph [expr {$unsigned ? "UNSIGNED-PAYLOAD" : [binary encode hex [ztcl::crypto hash sha256 $body]]}]
    if {$service eq "s3"} { dict set headers x-amz-content-sha256 $ph }
    set s [jcode::sigv4::sign $method $host $path $query $headers "" $region $service $c $amzdate $ph]
    set q [join [lmap p $query { string cat [jcode::sigv4::Enc [lindex $p 0]] = [jcode::sigv4::Enc [lindex $p 1]] }] &]
    set target [jcode::sigv4::Enc $path 0]
    if {$target eq ""} { set target / }
    if {$q ne ""} { append target ?$q }
    set ip [Addr $host]
    set ch [ztcl::tls socket -servername $host $ip 443]
    try {
        fconfigure $ch -translation binary -buffering full
        set h "$method $target HTTP/1.1\r\nConnection: close\r\nContent-Length: [string length $body]\r\n"
        dict for {k v} [dict get $s headers] { append h "$k: $v\r\n" }
        puts -nonewline $ch "$h\r\n"
        puts -nonewline $ch $body
        flush $ch
        fileevent $ch readable [list [info coroutine] more]
        yield
        fileevent $ch readable {}
        set data [read $ch]
    } finally {
        catch {close $ch}
    }
    Parse $data $host
}

# The status, the headers, and the body of the bytes of a reply.
proc jcode::aws::Parse {data host} {
    set end [string first \r\n\r\n $data]
    if {$end < 0 || ![regexp {^HTTP/1\.[01] (\d+)} $data -> code]} { error "a bad reply of $host" }
    set head {}
    foreach line [lrange [split [string range $data 0 [expr {$end - 1}]] \n] 1 end] {
        if {[regexp {^([^:]+):\s*(.*?)\r?$} $line -> k v]} { dict set head [string tolower $k] $v }
    }
    set rest [string range $data [expr {$end + 4}] end]
    if {[dict exists $head transfer-encoding] && [string match -nocase *chunked* [dict get $head transfer-encoding]]} {
        set rest [jcode::sigv4::Unchunk $rest]
    }
    dict create status $code head $head body $rest
}

# The text of an XML element NAME in TEXT (the first one), decoded.
proc jcode::aws::El {text name} {
    if {![regexp "<$name>(\[^<\]*)</$name>" $text -> v]} { return "" }
    Unxml $v
}

proc jcode::aws::Unxml {s} {
    string map {&quot; \" &apos; ' &lt; < &gt; > &amp; &} $s
}

# The message of an error answer of AWS (XML or JSON), short.
proc jcode::aws::Why {r} {
    set b [encoding convertfrom -profile replace utf-8 [dict get $r body]]
    set code [El $b Code]
    set msg [El $b Message]
    if {$code eq "" && [regexp {"(?:__type|code)"\s*:\s*"([^"]*)"} $b -> code]} {}
    if {$msg eq "" && [regexp {"[Mm]essage"\s*:\s*"([^"]*)"} $b -> msg]} {}
    string trim "HTTP [dict get $r status] $code: [string range $msg 0 300]"
}

# --- S3 -----------------------------------------------------------------

proc jcode::aws::S3Host {bucket region} { return $bucket.s3.$region.amazonaws.com }

# The keys below PREFIX: a list of {key etag size}.
proc jcode::aws::ls {profile region bucket prefix} {
    set out {}
    set token ""
    while 1 {
        set q [::list [::list list-type 2] [::list prefix $prefix]]
        if {$token ne ""} { lappend q [::list continuation-token $token] }
        set r [Call $profile $region s3 [S3Host $bucket $region] GET / $q {} "" 1]
        if {[dict get $r status] != 200} { error "S3 ListObjectsV2: [Why $r]" }
        set b [encoding convertfrom utf-8 [dict get $r body]]
        lappend out {*}[ListXml $b]
        if {[El $b IsTruncated] ne "true"} break
        set token [El $b NextContinuationToken]
    }
    return $out
}

# The {key etag size} of each Contents element of a ListObjectsV2 answer.
proc jcode::aws::ListXml {b} {
    set out {}
    foreach {- c} [regexp -all -inline {<Contents>(.*?)</Contents>} $b] {
        lappend out [::list [El $c Key] [string trim [El $c ETag] \"] [El $c Size]]
    }
    return $out
}

# Gets KEY into FILE. Gives 0 when KEY does not exist.
proc jcode::aws::get {profile region bucket key file} {
    set r [Call $profile $region s3 [S3Host $bucket $region] GET /$key {} {} "" 1]
    if {[dict get $r status] in {403 404}} { return 0 }
    if {[dict get $r status] != 200} { error "S3 GetObject: [Why $r]" }
    set f [open $file wb]
    try { puts -nonewline $f [dict get $r body] } finally { close $f }
    return 1
}

proc jcode::aws::put {profile region bucket key file} {
    set f [open $file rb]
    try { set body [read $f] } finally { close $f }
    set r [Call $profile $region s3 [S3Host $bucket $region] PUT /$key {} {} $body 1]
    if {[dict get $r status] != 200} { error "S3 PutObject: [Why $r]" }
}

proc jcode::aws::copy {profile region bucket from to} {
    set r [Call $profile $region s3 [S3Host $bucket $region] PUT /$to {} \
        [dict create x-amz-copy-source /$bucket/[jcode::sigv4::Enc $from 0]] "" 1]
    # A copy can fail after the status 200: the body has an Error.
    if {[dict get $r status] != 200 || [string first <Error> [dict get $r body]] >= 0} { error "S3 CopyObject: [Why $r]" }
}

# --- EC2 ----------------------------------------------------------------

# One call of the Query API of EC2. PARAMS is a list of {name value}.
proc jcode::aws::Ec2 {profile region action params} {
    set body [join [lmap p [concat [::list [::list Action $action] [::list Version 2016-11-15]] $params] {
        string cat [jcode::sigv4::Enc [lindex $p 0]] = [jcode::sigv4::Enc [lindex $p 1]]
    }] &]
    set body [encoding convertto utf-8 $body]
    set r [Call $profile $region ec2 ec2.$region.amazonaws.com POST / {} \
        [dict create Content-Type "application/x-www-form-urlencoded; charset=utf-8"] $body]
    if {[dict get $r status] != 200} { error "EC2 $action: [Why $r]" }
    encoding convertfrom utf-8 [dict get $r body]
}

# The instances of a DescribeInstances answer: a list of dicts with id,
# type, state, market, and tags (a dict).
proc jcode::aws::InstancesXml {b} {
    set out {}
    set parts [lrange [split [string map [::list <instanceId> \x01] $b] \x01] 1 end]
    foreach p $parts {
        set id [lindex [split $p <] 0]
        set tags {}
        if {[regexp {<tagSet>(.*?)</tagSet>} $p -> ts]} {
            foreach {- k v} [regexp -all -inline {<key>([^<]*)</key>\s*<value>([^<]*)</value>} $ts] { dict set tags [Unxml $k] [Unxml $v] }
        }
        set state ""
        regexp {<instanceState>.*?<name>([^<]*)</name>} $p -> state
        set life [El $p instanceLifecycle]
        lappend out [dict create id $id type [El $p instanceType] state $state launched [El $p launchTime] \
            market [expr {$life eq "spot" ? "spot" : "on-demand"}] tags $tags]
    }
    return $out
}

proc jcode::aws::describe {profile region filters} {
    set params {}
    set i 0
    foreach {name values} $filters {
        incr i
        lappend params [::list Filter.$i.Name $name]
        set j 0
        foreach v $values { lappend params [::list Filter.$i.Value.[incr j] $v] }
    }
    set out {}
    set token ""
    while 1 {
        set p $params
        if {$token ne ""} { lappend p [::list NextToken $token] }
        set b [Ec2 $profile $region DescribeInstances $p]
        lappend out {*}[InstancesXml $b]
        # The nextToken of the answer is the last element of the root.
        if {![regexp {</reservationSet>\s*<nextToken>([^<]*)</nextToken>} $b -> token]} break
    }
    return $out
}

proc jcode::aws::terminate {profile region id} {
    Ec2 $profile $region TerminateInstances [::list [::list InstanceId.1 $id]]
    return
}

# RunInstances with the parameters of jcode::cloud::LaunchIn. It gives
# the id of the instance.
proc jcode::aws::run {profile region opts} {
    set p {}
    foreach {k v} {ImageId image InstanceType type SubnetId subnet} { lappend p [::list $k [dict get $opts $v]] }
    lappend p {MinCount 1} {MaxCount 1} [::list IamInstanceProfile.Name [dict get $opts profile_name]] \
        {InstanceInitiatedShutdownBehavior terminate} \
        {BlockDeviceMapping.1.DeviceName /dev/xvda} [::list BlockDeviceMapping.1.Ebs.VolumeSize [dict get $opts disk]] \
        {BlockDeviceMapping.1.Ebs.VolumeType gp3} {BlockDeviceMapping.1.Ebs.DeleteOnTermination true} \
        {MetadataOptions.HttpTokens required} {MetadataOptions.HttpPutResponseHopLimit 1} {MetadataOptions.HttpEndpoint enabled} \
        [::list UserData [binary encode base64 [encoding convertto utf-8 [dict get $opts user_data]]]]
    set i 0
    foreach g [dict get $opts groups] { lappend p [::list SecurityGroupId.[incr i] $g] }
    if {[dict get $opts market] eq "spot"} {
        lappend p {InstanceMarketOptions.MarketType spot} {InstanceMarketOptions.SpotOptions.SpotInstanceType one-time} \
            {InstanceMarketOptions.SpotOptions.InstanceInterruptionBehavior terminate}
    }
    set n 0
    foreach rt {instance volume} {
        incr n
        lappend p [::list TagSpecification.$n.ResourceType $rt]
        set j 0
        dict for {k v} [dict get $opts tags] {
            incr j
            lappend p [::list TagSpecification.$n.Tag.$j.Key $k] [::list TagSpecification.$n.Tag.$j.Value $v]
        }
    }
    set b [Ec2 $profile $region RunInstances $p]
    set id [El $b instanceId]
    if {$id eq ""} { error "EC2 RunInstances: no instance id in the answer" }
    return $id
}

# --- Service Quotas -------------------------------------------------------

proc jcode::aws::quota {profile region service code} {
    set body [encoding convertto utf-8 [jcode::u::jo ServiceCode [jcode::u::js $service] QuotaCode [jcode::u::js $code]]]
    set r [Call $profile $region servicequotas servicequotas.$region.amazonaws.com POST / {} \
        [dict create Content-Type application/x-amz-json-1.1 X-Amz-Target ServiceQuotasV20190624.GetServiceQuota] $body]
    if {[dict get $r status] != 200} { error "GetServiceQuota: [Why $r]" }
    dict get [jcode::u::parse [encoding convertfrom utf-8 [dict get $r body]]] Quota Value
}
