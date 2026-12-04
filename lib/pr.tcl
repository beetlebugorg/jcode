# SPDX-License-Identifier: MIT
#
# jcode pr ID --issue N: puts the commits of an agent on GitHub as a pull
# request, from this machine. A cloud instance gets no GitHub credential:
# its commits come back as the branch jcode/ID, and this command pushes
# that branch as jcode/N-SLUG and opens the request with `gh`.
#
# Before the push, Check refuses a commit whose author or committer is not
# the git identity of the work folder, a commit text with an attribution
# line, and a file that is binary or generated. The body of the request
# is the report of the agent, a section "Cost", and "Fixes #N".

namespace eval jcode::pr {
    # The lines of a commit text that name a tool or a session.
    variable attribution {(?i)^\s*(co-authored-by|claude-session|generated with|signed-off-by:\s*claude)|🤖}
    # The paths of generated files.
    variable generated {(^|/)(zig-out|\.zig-cache|zig-cache|node_modules|build|dist|__pycache__)/|\.(o|a|so|dylib|dll|exe|wasm|pyc|class)$}
}

# The problems of the commits BASE..BRANCH of the git folder DIR, a list
# of lines. Empty when the branch can go out.
proc jcode::pr::Check {dir base branch} {
    variable attribution
    variable generated
    set out {}
    set name [string trim [exec git -C $dir config user.name]]
    set email [string trim [exec git -C $dir config user.email]]
    set log [exec git -C $dir log --format=%H%x00%an%x00%ae%x00%cn%x00%ce%x00%B%x01 $base..$branch]
    foreach c [split $log \x01] {
        set c [string trimleft $c \n]
        if {$c eq ""} continue
        lassign [split $c \x00] h an ae cn ce body
        set h [string range $h 0 7]
        if {$an ne $name || $ae ne $email} { lappend out "$h: the author is $an <$ae>, not $name <$email>" }
        if {$cn ne $name || $ce ne $email} { lappend out "$h: the committer is $cn <$ce>, not $name <$email>" }
        foreach line [split $body \n] {
            if {[regexp $attribution $line]} { lappend out "$h: an attribution line: [string trim $line]" }
        }
    }
    foreach line [split [exec git -C $dir diff --numstat $base $branch] \n] {
        if {$line eq ""} continue
        lassign [split $line \t] add del path
        if {$add eq "-" && $del eq "-"} { lappend out "a binary file: $path" }
        if {[regexp $generated $path]} { lappend out "a generated file: $path" }
    }
    if {[string trim [exec git -C $dir rev-list $base..$branch]] eq ""} {
        lappend out "the branch $branch has no commit after the base"
    }
    return $out
}

# A slug of TEXT for a branch name: lower case words, at most 5.
proc jcode::pr::Slug {text} {
    set words [regexp -all -inline {[a-z0-9]+} [string tolower $text]]
    set words [lmap w $words { if {$w in {the a an of and to in for}} continue; set w }]
    join [lrange $words 0 4] -
}

# The body of the request: the report, the cost, and the issue.
proc jcode::pr::Body {meta cost issue {note ""}} {
    set report [string trim [dict get $meta report]]
    if {$report eq ""} { set report "The agent gave no report." }
    set min [expr {max(1, ([dict get $meta updated] - [dict get $meta created] + 59999) / 60000)}]
    set inst [expr {[dict exists $meta instance_usd] && [dict get $meta instance_usd] ne "" ? [dict get $meta instance_usd] : "0"}]
    set lines [list $report "" "## Cost" "" "| Minutes | Instance USD | Model USD | Tokens |" "|---:|---:|---:|---:|"]
    lappend lines "| $min | [format %.4f $inst] | [format %.4f [dict get $cost usd]] | [dict get $meta tokens] |"
    if {[dict exists $meta callsign] && [dict get $meta callsign] ne ""} {
        lappend lines "" "Agent: [dict get $meta callsign], [ModelLabel [dict get $meta model]]"
    }
    if {$note ne ""} { lappend lines "" $note }
    lappend lines "" "Fixes #$issue"
    join $lines \n
}

# The run of `jcode pr`: META and COST from the daemon, and TMP a folder
# for the body file. With DRY 1 it gives the plan and pushes nothing.
proc jcode::pr::run {meta cost issue dry tmp {note ""}} {
    set dir [dict get $meta dir]
    set id [dict get $meta id]
    set branch jcode/$id
    if {[catch {exec git -C $dir rev-parse --verify --quiet refs/heads/$branch}]} { error "no branch $branch in $dir: the agent has no result" }
    set base [dict get $meta base]
    if {$base eq ""} { error "the agent $id has no base commit" }
    set problems [Check $dir $base $branch]
    if {[llength $problems]} { error "the branch $branch cannot go out:\n  [join $problems "\n  "]" }
    set iv [jcode::u::parse [exec gh issue view $issue --json title,milestone,number -R [Repo $dir]]]
    set head jcode/$issue-[Slug [dict get $iv title]]
    set title [string trim [exec git -C $dir log -1 --format=%s [lindex [split [string trim [exec git -C $dir rev-list --reverse $base..$branch]] \n] 0]]]
    set body [Body $meta $cost $issue $note]
    set ms [dict get $iv milestone]
    set label [ModelLabel [dict get $meta model]]
    set args [list --repo [Repo $dir] --head $head --title $title --label ergo --label $label]
    if {$ms ne "" && $ms ne "null" && [dict exists $ms title]} { lappend args --milestone [dict get $ms title] }
    if {$dry} { return "push $branch as $head\npr: $args\n\n$body" }
    # The label of the model goes on each request; make it when it is missing.
    catch {exec gh label create $label --repo [Repo $dir] --color 5319e7 --description "Written by the agent model $label" 2>@1}
    exec git -C $dir push --quiet origin refs/heads/$branch:refs/heads/$head 2>@1
    file mkdir $tmp
    set f [file join $tmp pr-[pid].md]
    jcode::u::spit $f $body
    try {
        set url [exec gh pr create {*}$args --body-file $f 2>@1]
    } finally { file delete $f }
    return [string trim $url]
}

# The label of the model id ID: its name and version, such as ergo-1.0
# for us.amazon.ergo-1.0, opus-5.5 for claude-opus-5-5, or the last part
# of the id with no region and no vendor.
proc jcode::pr::ModelLabel {id} {
    set id [string tolower [lindex [split $id /:] end]]
    regsub {^(us|eu|apac|global)\.} $id "" id
    # deepseek.v3.2 → deepseek-v3.2: the version alone names no model.
    if {[regexp {^([a-z]+)\.(v[0-9][0-9.]*)$} $id -> vendor v]} { return $vendor-$v }
    regsub {^[a-z]+\.} $id "" id
    regsub {^(claude|anthropic)-} $id "" id
    regsub -- {-v[0-9]+$} $id "" id
    # name-5-5 or name-5.5 → name-5.5
    if {[regexp {^([a-z]+)-([0-9]+)[-.]([0-9]+)} $id -> n a b]} { return $n-$a.$b }
    if {[regexp {^([a-z]+)-([0-9]+)$} $id -> n a]} { return $n-$a }
    return $id
}

# OWNER/NAME of the remote origin of DIR.
proc jcode::pr::Repo {dir} {
    set u [string trim [exec git -C $dir remote get-url origin]]
    regsub {\.git$} $u "" u
    if {![regexp {github\.com[:/]([^/]+/[^/]+)$} $u -> r]} { error "the remote origin of $dir is not on GitHub: $u" }
    return $r
}
