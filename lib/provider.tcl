# SPDX-License-Identifier: MIT
#
# The model providers, behind one interface:
#
#   jcode::provider::call MODEL REQ
#
# REQ is a dict: system (text), messages (a list of JSON messages of the
# Converse API), tools (the toolConfig JSON), maxTokens, turn (the count
# of model calls before this one), and dir (a folder for the request
# files). The call must run in a coroutine: it yields until the reply.
# It gives a dict: ok 1, message (the JSON of the reply message), texts,
# uses (a list of {id name input}), stop, and the token counts in, out,
# cache_read, and cache_write; or ok 0 and error.
#
# MODEL picks the provider:
#   fake:PATH   The fake provider for tests. PATH is a JSON array of
#               steps. Step N is the reply to model call N.
#   anything    A model id of AWS Bedrock. With `ztcl::crypto hmac` and
#               `ztcl::tls`, the call is HTTPS, signed with SigV4 in Tcl
#               (sigv4.tcl). Without them, the `aws` program is the
#               transport. The variable `transport` holds the choice.

namespace eval jcode::provider {
    variable region us-east-1
    # The aws program: a name on PATH, or a path (the tests use a stub).
    variable aws aws
    variable transport [expr {$::jcode::sigv4::ok ? "sigv4" : "aws"}]
    # The home folder, for the credentials file of AWS.
    variable home ""
}

# No catch may span a yield, so each step before and after the wait has
# its own catch, and the call never throws.
proc jcode::provider::call {model req} {
    if {[string match fake:* $model]} {
        return [Fake [string range $model 5 end] $req]
    }
    Bedrock $model $req
}

proc jcode::provider::Fail {text} {
    dict create ok 0 error $text
}

# The parts of a reply message as a dict: texts, uses, and the message.
proc jcode::provider::Parts {msgTree} {
    set texts {}
    set uses {}
    foreach block [lindex [jcode::u::tget $msgTree content] 1] {
        set t [jcode::u::tget $block text]
        # DeepSeek V3.2 ends a text before a tool call with the start of
        # its own markup of a call; the call itself is a toolUse block.
        if {$t ne ""} {
            set t [regsub "\\s*<\uff5cDSML\uff5c.*$" [jcode::u::tval $t] ""]
            if {$t ne ""} { lappend texts $t }
        }
        set u [jcode::u::tget $block toolUse]
        if {$u ne ""} {
            set in [jcode::u::parse [ztcl::json encode -typed [jcode::u::tget $u input]]]
            lappend uses [list [jcode::u::tval [jcode::u::tget $u toolUseId]] [jcode::u::tval [jcode::u::tget $u name]] $in]
        }
    }
    dict create texts $texts uses $uses message [ztcl::json encode -typed $msgTree]
}

proc jcode::provider::Bedrock {model req} {
    variable region
    variable transport
    variable home
    if {$transport eq "sigv4"} {
        if {[catch {
            set u jcode::u
            set json [${u}::jo \
                messages "\[[join [dict get $req messages] ,]\]" \
                system [${u}::ja [${u}::jo text [${u}::js [dict get $req system]]]] \
                toolConfig [dict get $req tools] \
                inferenceConfig [${u}::jo maxTokens [${u}::jn [dict get $req maxTokens]]]]
        } e]} { return [Fail "the request: $e"] }
        set r [jcode::sigv4::converse $home $region $model $json]
        if {![dict get $r ok]} { return [Fail [dict get $r error]] }
        return [Reply [dict get $r body]]
    }
    set dir [dict get $req dir]
    if {[catch {
        set messages "\[[join [dict get $req messages] ,]\]"
        jcode::u::spit [file join $dir req-messages.json] $messages 0o600
        jcode::u::spit [file join $dir req-system.json] [jcode::u::ja [jcode::u::jo text [jcode::u::js [dict get $req system]]]] 0o600
        jcode::u::spit [file join $dir req-tools.json] [dict get $req tools] 0o600
    } e]} { return [Fail "the request files: $e"] }
    set cfg [jcode::u::jo maxTokens [jcode::u::jn [dict get $req maxTokens]]]
    variable aws
    set cmd [list $aws bedrock-runtime converse --region $region --model-id $model --output json \
        --messages file://[file join $dir req-messages.json] \
        --system file://[file join $dir req-system.json] \
        --tool-config file://[file join $dir req-tools.json] \
        --inference-config $cfg]
    set r [jcode::isolate::program [list {*}$cmd < /dev/null 2>@1]]
    set out [dict get $r output]
    if {[dict get $r code] != 0 || ![ztcl::json valid $out]} {
        return [dict create ok 0 error "the aws program failed (exit [dict get $r code]): [jcode::u::line $out 400]"]
    }
    Reply $out
}

# The dict of a Converse reply (JSON text).
proc jcode::provider::Reply {out} {
    if {[catch {
        set tree [ztcl::json parse -typed $out]
        set msg [jcode::u::tget $tree output message]
        if {$msg eq ""} { error "a reply with no message" }
        set d [Parts $msg]
        # The message goes back to the model in each later call: it must
        # be valid JSON, or the reply is a failed call.
        if {![ztcl::json valid [dict get $d message]]} { error "the reply message is not valid JSON" }
        ztcl::json parse -typed [dict get $d message]
        dict set d ok 1
        dict set d stop [jcode::u::tval [jcode::u::tget $tree stopReason]]
        # Bedrock counts the prompt cache apart: the four counts add up to
        # the tokens of the call.
        foreach {k key} {in inputTokens out outputTokens cache_read cacheReadInputTokens cache_write cacheWriteInputTokens} {
            set n [jcode::u::tval [jcode::u::tget $tree usage $key]]
            dict set d $k [expr {[string is integer -strict $n] ? $n : 0}]
        }
    } e]} { return [Fail "a bad reply: $e"] }
    return $d
}

# A step of the fake script is an object with the optional keys text,
# tools (a list of {name, input}), in, out, delay (ms), and error. Past
# the end of the script, each reply is the text "done." and a call of
# finish with the report "done.".
proc jcode::provider::Fake {path req} {
    if {[catch {
        set steps [ztcl::json parse -typed [jcode::u::slurp $path]]
        set n [dict get $req turn]
        set step [jcode::u::tget $steps $n]
        if {$step eq ""} { set step [ztcl::json parse -typed {{"text":"done.","tools":[{"name":"finish","input":{"report":"done."}}]}}] }
        set delay [jcode::u::tval [jcode::u::tget $step delay]]
    } e]} { return [Fail "the fake script: $e"] }
    after [expr {$delay eq "" ? 1 : $delay}] [list [info coroutine]]
    yield
    if {[catch {FakeReply $step $n} d]} { return [Fail "the fake script: $d"] }
    return $d
}

proc jcode::provider::FakeReply {step n} {
    set err [jcode::u::tval [jcode::u::tget $step error]]
    if {$err ne ""} { return [dict create ok 0 error $err] }
    set blocks {}
    set text [jcode::u::tval [jcode::u::tget $step text]]
    if {$text ne ""} { lappend blocks [jcode::u::jo text [jcode::u::js $text]] }
    set i 0
    foreach t [lindex [jcode::u::tget $step tools] 1] {
        set input [jcode::u::tget $t input]
        if {$input eq ""} { set input {object {}} }
        lappend blocks [jcode::u::jo toolUse [jcode::u::jo toolUseId [jcode::u::js f${n}_[incr i]] \
            name [jcode::u::js [jcode::u::tval [jcode::u::tget $t name]]] input [ztcl::json encode -typed $input]]]
    }
    set msg [ztcl::json parse -typed [jcode::u::jo role [jcode::u::js assistant] content [jcode::u::jl $blocks]]]
    set d [Parts $msg]
    dict set d ok 1
    dict set d stop [expr {$i > 0 ? "tool_use" : "end_turn"}]
    set stop [jcode::u::tval [jcode::u::tget $step stop]]
    if {$stop ne ""} { dict set d stop $stop }
    foreach {k v} {in 100 out 20 cache_read 0 cache_write 0} {
        set x [jcode::u::tval [jcode::u::tget $step $k]]
        dict set d $k [expr {$x eq "" ? $v : $x}]
    }
    return $d
}
