# Standard Tk chooser commands delegate to the shared native portal client.
# Pipe arguments and results are Tcl lists; filenames are never evaluated.
namespace eval ::porthole {variable sequence 0; variable pending}
proc ::porthole::jsonString {value} {
    set out "\""
    foreach ch [split $value ""] {
        scan $ch %c code
        if {$ch eq "\\"} {append out "\\\\"} elseif {$ch eq "\""} {append out "\\\""} elseif {$code < 32} {append out [format {\u%04x} $code]} else {append out $ch}
    }
    append out "\""; return $out
}
proc ::porthole::readable {channel token} {
    variable pending
    if {[gets $channel line] >= 0} {
        fileevent $channel readable {}; catch {close $channel}; set pending($token) $line
    } elseif {[eof $channel]} {
        fileevent $channel readable {}; catch {close $channel}; set pending($token) {2 {} {}}
    }
}
proc ::porthole::choose {operation args} {
    variable sequence; variable pending
    array set opt {-title {} -parent . -initialdir {} -initialfile {} -filetypes {} -multiple 0 -defaultextension {} -typevariable {} -confirmoverwrite 1 -mustexist 0 -message {}}
    if {[llength $args] % 2} {error {chooser options must be key/value pairs}}
    foreach {key value} $args {if {![info exists opt($key)]} {error "bad chooser option: $key"}; set opt($key) $value}
    set directory [expr {$operation eq "Directory"}]
    set wireOperation [expr {$directory ? "OpenFile" : $operation}]
    set options [list "\"multiple\":[expr {!!$opt(-multiple)}]" "\"directory\":$directory"]
    if {$opt(-initialdir) ne {}} {lappend options "\"current_folder\":[jsonString $opt(-initialdir)]"}
    if {$operation eq "SaveFile" && $opt(-initialfile) ne {}} {lappend options "\"current_name\":[jsonString $opt(-initialfile)]"}
    if {$operation eq "SaveFile" && $opt(-defaultextension) ne {}} {lappend options "\"default_extension\":[jsonString $opt(-defaultextension)]"}
    set filters {}; set current {}
    if {$opt(-typevariable) ne {} && [uplevel 2 [list info exists $opt(-typevariable)]]} {set current [uplevel 2 [list set $opt(-typevariable)]]}
    foreach type $opt(-filetypes) {
        if {[llength $type] < 2} {error {invalid file type specification}}
        set label [lindex $type 0]; set patterns {}
        foreach pattern [lindex $type 1] {
            if {[string match .* $pattern]} {set pattern *$pattern}
            lappend patterns "\[0,[jsonString $pattern]\]"
        }
        set filter "\[[jsonString $label],\[[join $patterns ,]\]\]"
        lappend filters $filter
        if {$label eq $current} {lappend options "\"current_filter\":$filter"}
    }
    if {[llength $filters]} {lappend options "\"filters\":\[[join $filters ,]\]"}
    set parent {}
    if {[winfo exists $opt(-parent)]} {set parent x11:[format %x [winfo id $opt(-parent)]]}
    set title $opt(-title); if {$title eq {}} {set title [expr {$operation eq "SaveFile" ? "Save" : "Open"}]}
    set json "\{\"operation\":[jsonString $wireOperation],\"parent\":[jsonString $parent],\"title\":[jsonString $title],\"options\":\{[join $options ,]\}\}"
    set client /usr/local/bin/porthole-file-dialog
    if {[info exists ::env(PORTHOLE_FILE_DIALOG_CLIENT)]} {set client $::env(PORTHOLE_FILE_DIALOG_CLIENT)}
    set channel [open "|[list python3 $client --direct-tcl]" r+]
    fconfigure $channel -blocking 0 -buffering line -encoding utf-8
    set token [incr sequence]
    fileevent $channel readable [list ::porthole::readable $channel $token]
    puts -nonewline $channel $json; flush $channel; chan close $channel write
    vwait ::porthole::pending($token)
    set result $pending($token); unset pending($token)
    lassign $result response files filter
    if {$response != 0} {return {}}
    if {$opt(-typevariable) ne {} && $filter ne {}} {uplevel 2 [list set $opt(-typevariable) $filter]}
    if {$opt(-multiple)} {return [lrange $files 0 end]}
    return [lindex $files 0]
}
foreach {command operation} {tk_getOpenFile OpenFile tk_getSaveFile SaveFile tk_chooseDirectory Directory} {
    if {[llength [info commands ::$command]] && ![llength [info commands ::porthole::original_$command]]} {rename ::$command ::porthole::original_$command}
    proc ::$command args [format {return [::porthole::choose %s {*}$args]} $operation]
}
