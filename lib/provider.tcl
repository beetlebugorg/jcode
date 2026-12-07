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
#   openai:HOST:PORT  A server with the chat completions API of OpenAI on
#               plain HTTP, such as llama.cpp's llama-server on the local
#               machine. The request and the reply are converted from and
#               to the Converse form, so the rest of jcode sees one form.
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
    if {[string match openai:* $model]} {
        return [OpenAI [string range $model 7 end] $req]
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

# The text of the content of a toolResult block: its text items, and
# each json item as JSON text.
proc jcode::provider::ResultText {content} {
    set out {}
    foreach item [lindex $content 1] {
        set t [jcode::u::tget $item text]
        if {$t ne ""} { lappend out [jcode::u::tval $t]; continue }
        set j [jcode::u::tget $item json]
        if {$j ne ""} { lappend out [ztcl::json encode -typed $j] }
    }
    join $out \n
}

# The messages of a chat completions request from the system text and
# the Converse messages (JSON texts).
proc jcode::provider::ChatMessages {system messages} {
    set u jcode::u
    set out [list [${u}::jo role [${u}::js system] content [${u}::js $system]]]
    foreach m $messages {
        set tree [ztcl::json parse -typed $m]
        set role [${u}::tval [${u}::tget $tree role]]
        set texts {}
        set calls {}
        foreach block [lindex [${u}::tget $tree content] 1] {
            set t [${u}::tget $block text]
            if {$t ne ""} { lappend texts [${u}::tval $t] }
            set use [${u}::tget $block toolUse]
            if {$use ne ""} {
                lappend calls [${u}::jo id [${u}::js [${u}::tval [${u}::tget $use toolUseId]]] type [${u}::js function] \
                    function [${u}::jo name [${u}::js [${u}::tval [${u}::tget $use name]]] \
                        arguments [${u}::js [ztcl::json encode -typed [${u}::tget $use input]]]]]
            }
            set res [${u}::tget $block toolResult]
            if {$res ne ""} {
                lappend out [${u}::jo role [${u}::js tool] tool_call_id [${u}::js [${u}::tval [${u}::tget $res toolUseId]]] \
                    content [${u}::js [ResultText [${u}::tget $res content]]]]
            }
        }
        if {$role eq "assistant"} {
            set fields [list role [${u}::js assistant] content [${u}::js [join $texts \n]]]
            if {[llength $calls]} { lappend fields tool_calls [${u}::jl $calls] }
            lappend out [${u}::jo {*}$fields]
        } elseif {[llength $texts]} {
            lappend out [${u}::jo role [${u}::js user] content [${u}::js [join $texts \n]]]
        }
    }
    return $out
}

# The tools of a chat completions request from the toolConfig JSON.
proc jcode::provider::ChatTools {toolConfig} {
    set u jcode::u
    set out {}
    foreach t [lindex [${u}::tget [ztcl::json parse -typed $toolConfig] tools] 1] {
        set spec [${u}::tget $t toolSpec]
        lappend out [${u}::jo type [${u}::js function] function [${u}::jo \
            name [${u}::js [${u}::tval [${u}::tget $spec name]]] \
            description [${u}::js [${u}::tval [${u}::tget $spec description]]] \
            parameters [ztcl::json encode -typed [${u}::tget $spec inputSchema json]]]]
    }
    return $out
}

# A POST of JSON on plain HTTP. It yields until the whole reply is in.
proc jcode::provider::Post {host port path body} {
    set bytes [encoding convertto utf-8 $body]
    if {[catch {
        set ch [socket $host $port]
        fconfigure $ch -translation binary -buffering full -blocking 0
        puts -nonewline $ch "POST $path HTTP/1.1\r\nHost: $host:$port\r\nConnection: close\r\nContent-Type: application/json\r\nContent-Length: [string length $bytes]\r\n\r\n$bytes"
        flush $ch
    } e]} {
        catch {close $ch}
        return [dict create status 0 error "the connection to $host:$port: $e"]
    }
    set data ""
    fileevent $ch readable [list [info coroutine] more]
    jcode::isolate::Running [list sock $ch ""]
    while 1 {
        yield
        if {[catch {append data [read $ch]} e]} { set err $e; break }
        if {[eof $ch]} break
    }
    jcode::isolate::Running ""
    catch {close $ch}
    if {[info exists err]} { return [dict create status 0 error "the reply of $host:$port: $err"] }
    set end [string first \r\n\r\n $data]
    if {$end < 0 || ![regexp {^HTTP/1\.[01] (\d+)} $data -> code]} {
        return [dict create status 0 error "a bad reply of $host:$port"]
    }
    set head [string range $data 0 $end]
    set rest [string range $data [expr {$end + 4}] end]
    if {[regexp -nocase {\ntransfer-encoding:\s*chunked} $head]} {
        if {[catch {jcode::sigv4::Unchunk $rest} rest]} { return [dict create status 0 error "a bad chunked reply of $host:$port"] }
    }
    dict create status $code body [encoding convertfrom -profile replace utf-8 $rest]
}

# A call of a chat completions server. ADDR is HOST:PORT.
proc jcode::provider::OpenAI {addr req} {
    set u jcode::u
    if {![regexp {^([^:]+):(\d+)$} $addr -> host port]} { return [Fail "openai: the address must be HOST:PORT: $addr"] }
    if {[catch {
        set json [${u}::jo \
            messages [${u}::jl [ChatMessages [dict get $req system] [dict get $req messages]]] \
            tools [${u}::jl [ChatTools [dict get $req tools]]] \
            max_tokens [${u}::jn [dict get $req maxTokens]]]
    } e]} { return [Fail "the request: $e"] }
    set r [Post $host $port /v1/chat/completions $json]
    if {[dict get $r status] != 200} {
        set why [expr {[dict exists $r error] ? [dict get $r error] : "status [dict get $r status]: [jcode::u::line [dict get $r body] 400]"}]
        return [Fail "openai: $why"]
    }
    if {[catch {ChatReply [dict get $r body]} d]} { return [Fail "openai: a bad reply: $d"] }
    return $d
}

# The dict of a chat completions reply, as `Reply` gives for Converse.
proc jcode::provider::ChatReply {body} {
    set u jcode::u
    set tree [ztcl::json parse -typed $body]
    set choice [${u}::tget $tree choices 0]
    set msg [${u}::tget $choice message]
    if {$msg eq ""} { error "a reply with no message" }
    set blocks {}
    set text [string trim [${u}::tval [${u}::tget $msg content]]]
    if {$text ne ""} { lappend blocks [${u}::jo text [${u}::js $text]] }
    set i 0
    foreach c [lindex [${u}::tget $msg tool_calls] 1] {
        incr i
        set id [${u}::tval [${u}::tget $c id]]
        if {$id eq ""} { set id call$i }
        set args [${u}::tval [${u}::tget $c function arguments]]
        if {$args eq "" || ![ztcl::json valid $args]} { set args "{}" }
        lappend blocks [${u}::jo toolUse [${u}::jo toolUseId [${u}::js $id] \
            name [${u}::js [${u}::tval [${u}::tget $c function name]]] input $args]]
    }
    if {![llength $blocks]} { lappend blocks [${u}::jo text [${u}::js "(no text)"]] }
    set d [Parts [ztcl::json parse -typed [${u}::jo role [${u}::js assistant] content [${u}::jl $blocks]]]]
    dict set d ok 1
    set why [${u}::tval [${u}::tget $choice finish_reason]]
    dict set d stop [expr {$i > 0 ? "tool_use" : ($why eq "length" ? "max_tokens" : "end_turn")}]
    foreach {k key} {in prompt_tokens out completion_tokens} {
        set n [${u}::tval [${u}::tget $tree usage $key]]
        dict set d $k [expr {[string is integer -strict $n] ? $n : 0}]
    }
    dict set d cache_read 0
    dict set d cache_write 0
    return $d
}
