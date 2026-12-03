# SPDX-License-Identifier: MIT
#
# The window client in ztk: the agent list with the state and the
# isolation level of each agent, the transcript of the selected agent,
# an input line, and Send and Stop. It uses the API of the command line
# (jcode::cli::call) and polls the daemon each second. Text of an agent
# goes into a text widget as text: no code runs it.
#
# Arguments: --home HOME (from the launcher) or --state DIR.

set here [file dirname [file normalize [info script]]]
foreach f {name util http cli} {
    source [file join [file dirname $here] lib $f.tcl]
}

namespace eval jcode::gui {
    variable state ""
    variable open ""
    variable since 0
    variable ids {}
    variable status ""
}

proc jcode::gui::build {} {
    wm title . $::jcode::NAME
    ttk::panedwindow .p -orient horizontal
    ttk::frame .p.l
    listbox .p.l.agents -width 44 -exportselection 0
    bind .p.l.agents <<ListboxSelect>> jcode::gui::Select
    pack .p.l.agents -fill both -expand 1
    ttk::frame .p.r
    text .p.r.log -wrap word -height 24 -width 90
    .p.r.log tag configure ask -background #fff7d6
    .p.r.log tag configure user -foreground #2050c0
    .p.r.log tag configure kind -foreground #808080
    ttk::label .p.r.head -textvariable jcode::gui::status
    ttk::frame .p.r.in
    ttk::entry .p.r.in.text
    ttk::button .p.r.in.send -text Send -command jcode::gui::Send
    ttk::button .p.r.in.stop -text Stop -command jcode::gui::Stop
    bind .p.r.in.text <Return> jcode::gui::Send
    pack .p.r.in.text -side left -fill x -expand 1
    pack .p.r.in.send .p.r.in.stop -side left
    pack .p.r.head -fill x
    pack .p.r.log -fill both -expand 1
    pack .p.r.in -fill x
    .p add .p.l
    .p add .p.r
    pack .p -fill both -expand 1
}

proc jcode::gui::Call {method path {body ""}} {
    variable state
    variable status
    if {[catch {jcode::cli::call $state $method $path $body} r]} {
        set status "error: $r"
        return -code error $r
    }
    return $r
}

proc jcode::gui::Refresh {} {
    variable ids
    variable open
    variable status
    if {[catch {Call GET /api/agents} r]} return
    set ids {}
    set sel [.p.l.agents curselection]
    .p.l.agents delete 0 end
    foreach m [dict get $r agents] {
        lappend ids [dict get $m id]
        .p.l.agents insert end "[dict get $m id]  [dict get $m state]  [dict get $m level]  [dict get $m tokens]  [file tail [dict get $m dir]]"
        if {[dict get $m id] eq $open} {
            set status [jcode::u::line [jcode::cli::Short $m] 200]
            .p.l.agents selection set end
        }
    }
}

proc jcode::gui::Poll {} {
    variable open
    variable since
    if {$open ne "" && ![catch {Call GET /api/agents/$open/read?since=$since} r]} {
        foreach e [dict get $r entries] {
            set k [dict get $e kind]
            .p.r.log insert end "[dict get $e n] $k " kind "[jcode::u::text [dict get $e text]]\n" $k
            set since [dict get $e n]
        }
        if {[llength [dict get $r entries]]} { .p.r.log see end }
    }
    Refresh
}

proc jcode::gui::Loop {} {
    Poll
    after 1000 jcode::gui::Loop
}

proc jcode::gui::Select {} {
    variable ids
    variable open
    variable since
    set i [.p.l.agents curselection]
    if {$i eq ""} return
    set id [lindex $ids $i]
    if {$id eq $open} return
    set open $id
    set since 0
    .p.r.log delete 1.0 end
    Poll
}

proc jcode::gui::Send {} {
    variable open
    set text [.p.r.in.text get]
    if {$open eq "" || [string trim $text] eq ""} return
    if {![catch {Call POST /api/agents/$open/send [jcode::u::jo text [jcode::u::js $text]]}]} {
        .p.r.in.text delete 0 end
    }
    Poll
}

proc jcode::gui::Stop {} {
    variable open
    if {$open ne ""} { catch {Call POST /api/agents/$open/stop} }
    Poll
}

proc jcode::gui::main {argv} {
    variable state
    set home ""
    foreach {k v} $argv {
        switch -- $k {
            --home { set home $v }
            --state { set state $v }
        }
    }
    if {$state eq ""} { set state [file join $home .local state $::jcode::NAME] }
    build
    Loop
}

if {![info exists ::jcode::gui::library]} {
    jcode::gui::main $argv
}
