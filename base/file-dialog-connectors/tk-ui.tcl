# Loaded after porthole-tk-choosers.tcl. Keep the nested Tcl event loop and
# translate only Tk's standard fixed-button message box commands.
namespace eval ::porthole {
    variable nativeUiClient /usr/local/lib/porthole-command-adapters/native_ui_cli.py
}

proc ::porthole::messageBox {args} {
    variable sequence
    variable pending
    variable nativeUiClient
    set original ::porthole::original_tk_messageBox
    array set opt {-default {} -detail {} -icon info -message {} -parent . -title { } -type ok}
    if {[llength $args] % 2} {return [uplevel 1 [linsert $args 0 $original]]}
    foreach {key value} $args {
        # Let Tk report malformed or unsupported options in its own words.
        if {![info exists opt($key)]} {return [uplevel 1 [linsert $args 0 $original]]}
        set opt($key) $value
    }
    switch -- $opt(-type) {
        abortretryignore {set buttons {abort retry ignore}; set cancel abort}
        ok {set buttons ok; set cancel ok}
        okcancel {set buttons {ok cancel}; set cancel cancel}
        retrycancel {set buttons {retry cancel}; set cancel cancel}
        yesno {set buttons {yes no}; set cancel no}
        yesnocancel {set buttons {yes no cancel}; set cancel cancel}
        default {return [uplevel 1 [linsert $args 0 $original]]}
    }
    set default $opt(-default)
    if {$default eq {}} {set default [lindex $buttons 0]}
    if {$opt(-icon) ni {error info question warning} || $default ni $buttons ||
        [catch {winfo id [winfo toplevel $opt(-parent)]} xid] ||
        [catch {format %x $xid} owner] || $owner eq "0"} {
        return [uplevel 1 [linsert $args 0 $original]]
    }

    set title $opt(-title)
    if {$title eq {}} {set title { }}
    set message $opt(-message)
    if {$opt(-detail) ne {}} {
        if {$message ne {}} {append message "\n\n"}
        append message $opt(-detail)
    }
    set actions {}
    foreach button $buttons {
        set label [expr {$button eq "ok" ? "OK" : [string totitle $button]}]
        if {[llength [info commands ::tk::mc]]} {
            set label [string map {& {}} [::tk::mc &$label]]
        }
        set isDefault [expr {$default eq $button ? "true" : "false"}]
        # The single OK button must be an accept action for Return to select it.
        set isCancel [expr {$cancel eq $button && [llength $buttons] > 1 ? "true" : "false"}]
        lappend actions [format {{"id":%s,"label":%s,"default":%s,"cancel":%s}} \
            [jsonString $button] [jsonString $label] $isDefault $isCancel]
    }
    set payload [format {{"kind":"alert","scope":"window","owner":"x11:%s","title":%s,"message":%s,"fields":[],"actions":[%s]}} \
        $owner [jsonString $title] [jsonString $message] [join $actions ,]]
    if {![file isfile $nativeUiClient] || [catch {open "|[list python3 $nativeUiClient 2>@stderr]" r+} channel]} {
        return [uplevel 1 [linsert $args 0 $original]]
    }
    fconfigure $channel -blocking 0 -buffering line -encoding utf-8
    set token [incr sequence]
    fileevent $channel readable [list ::porthole::readable $channel $token]
    if {[catch {puts $channel $payload; flush $channel}]} {
        catch {close $channel}
        return $cancel
    }
    vwait ::porthole::pending($token)
    set result $pending($token)
    unset pending($token)
    if {$result eq "unavailable"} {return [uplevel 1 [linsert $args 0 $original]]}
    if {$result in $buttons} {return $result}
    return $cancel
}

if {[llength [info commands ::tk_messageBox]] && ![llength [info commands ::porthole::original_tk_messageBox]]} {
    rename ::tk_messageBox ::porthole::original_tk_messageBox
    proc ::tk_messageBox args {return [::porthole::messageBox {*}$args]}
}
