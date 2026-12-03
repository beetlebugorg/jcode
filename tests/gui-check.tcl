# SPDX-License-Identifier: MIT
#
# The headless check of the window client, in `ztk --headless`. The
# arguments: the state folder of a running daemon with the agent a1.
# It selects a1, checks the transcript, sends a text through the input
# line, and prints "gui ok" or the failure.

namespace eval jcode::gui { variable library 1 }
source [file join [file dirname [file normalize [info script]]] .. gui main.tcl]
set jcode::gui::state [lindex $argv 0]
jcode::gui::build
jcode::gui::Refresh
proc fail {t} { puts "gui FAIL: $t"; exit 1 }
if {[lindex $jcode::gui::ids 0] ne "a1"} { fail "no agent a1 in the list: $jcode::gui::ids" }
if {![string match "a1  asks  none  *" [.p.l.agents get 0]]} { fail "the list row: [.p.l.agents get 0]" }
.p.l.agents selection set 0
jcode::gui::Select
if {![string match "*ask Which color?*" [.p.r.log get 1.0 end]]} { fail "the transcript: [.p.r.log get 1.0 end]" }
.p.r.in.text insert 0 green
jcode::gui::Send
if {[.p.r.in.text get] ne ""} { fail "the input line was not cleared" }
set end [expr {[clock milliseconds] + 5000}]
while {[clock milliseconds] < $end && ![string match "*coordinator: green*" [.p.r.log get 1.0 end]]} {
    after 200; jcode::gui::Poll
}
if {![string match "*coordinator: green*" [.p.r.log get 1.0 end]]} { fail "the sent text is not in the transcript" }
update
puts "gui ok: [string trim $jcode::gui::status]"
exit 0
