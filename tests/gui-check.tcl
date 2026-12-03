# SPDX-License-Identifier: BSD-2-Clause
#
# The headless check of the window client, in `ztk --headless`. The
# arguments: the state folder of a running daemon with the agent a1.
# It selects a1, checks the transcript, sends a text through the input
# line, and prints "gui ok" or the failure.

namespace eval harness::gui { variable library 1 }
source [file join [file dirname [file normalize [info script]]] .. gui main.tcl]
set harness::gui::state [lindex $argv 0]
harness::gui::build
harness::gui::Refresh
proc fail {t} { puts "gui FAIL: $t"; exit 1 }
if {[lindex $harness::gui::ids 0] ne "a1"} { fail "no agent a1 in the list: $harness::gui::ids" }
if {![string match "a1  waiting  none  *" [.p.l.agents get 0]]} { fail "the list row: [.p.l.agents get 0]" }
.p.l.agents selection set 0
harness::gui::Select
if {![string match "*ask Which color?*" [.p.r.log get 1.0 end]]} { fail "the transcript: [.p.r.log get 1.0 end]" }
.p.r.in.text insert 0 green
harness::gui::Send
if {[.p.r.in.text get] ne ""} { fail "the input line was not cleared" }
set end [expr {[clock milliseconds] + 5000}]
while {[clock milliseconds] < $end && ![string match "*coordinator: green*" [.p.r.log get 1.0 end]]} {
    after 200; harness::gui::Poll
}
if {![string match "*coordinator: green*" [.p.r.log get 1.0 end]]} { fail "the sent text is not in the transcript" }
update
puts "gui ok: [string trim $harness::gui::status]"
exit 0
