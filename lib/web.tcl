# SPDX-License-Identifier: BSD-2-Clause
#
# The web page and the passkey sign-in (a stub for now).

namespace eval harness::web {}

proc harness::web::init {state origin} { harness::u::randhex 4 }

proc harness::web::handle {req} {
    harness::http::reply [dict get $req chan] 404 text/plain "not found"
}
