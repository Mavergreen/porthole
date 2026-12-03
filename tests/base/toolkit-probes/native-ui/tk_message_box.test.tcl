# Test public Tcl entry points without depending on a desktop's window manager.
proc tk_messageBox args {
    set ::stock $args
    return stock
}
proc winfo {operation path} {
    if {$path ne ".child" && $path ne "."} {error "bad window path name"}
    switch $operation {
        toplevel {return .}
        id {return 0x183}
        server {return X11}
    }
}
set connectors [lindex $argv 0]
source [file join $connectors tk-choosers.tcl]
source [file join $connectors tk-ui.tcl]
set ::porthole::nativeUiClient [file join $connectors native_ui_cli.py]
if {[tk_messageBox -parent .child -type yesnocancel -default no -title Résumé -message "Does \[this\] work?"] ne "no"} {
    error "expected the selected symbolic reply"
}
set ::env(FIXTURE_REPLY) {{"outcome":"cancelled"}}
if {[tk_messageBox -type abortretryignore] ne "abort"} {error "wrong cancel mapping"}
set ::env(FIXTURE_REPLY) {{"outcome":"unavailable"}}
if {[tk_messageBox -message "Try stock"] ne "stock" || $::stock ne {-message {Try stock}}} {
    error "did not retain original arguments on fallback"
}
if {[tk_messageBox -unknown option] ne "stock" || $::stock ne {-unknown option}} {
    error "unrecognized options must be dispatched to the stock command"
}
