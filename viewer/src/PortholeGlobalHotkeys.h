// PortholeGlobalHotkeys -- the global hotkeys an app's menu manifest declares, in keyboard.globalHotkeys:
//   "globalHotkeys": {
//     "cmd+shift+space": {"send": "ctrl+shift+space", "popup": true},   a combo to the app; its next
//                                                                         popup comes forward centred
//     "cmd+shift+l":     {"send": "ctrl+shift+l"},                       a combo to the app's main window
//     "cmd+backslash":   {"run": "/usr/local/mavergreen/<product>/libexec/<program>"}   a program the
//                                                                         preset ships, told the front app
//   }
// Each needs Command, Control or Option, so none can take a bare key from every app on the Mac.
#import <Foundation/Foundation.h>

@interface PortholeGlobalHotkey : NSObject
@property (nonatomic, readonly) UInt32 keyCode;            // a Carbon virtual key code (kVK_*)
@property (nonatomic, readonly) UInt32 carbonModifiers;    // cmdKey | shiftKey | optionKey | controlKey
@property (nonatomic, readonly, copy) NSString *chord;     // as the manifest writes it
@property (nonatomic, readonly, copy) NSString *send;      // a combo for the app, or nil
@property (nonatomic, readonly) BOOL popup;                // with send: the app's next popup comes forward
@property (nonatomic, readonly, copy) NSString *run;       // an absolute program path, or nil
@end

// The hotkeys `keyboardOptions` (the manifest's "keyboard" object) declares, in chord order. Any other
// value of globalHotkeys (the old true/false, or none) declares none. An entry that isn't usable is
// left out and said once on stderr.
NSArray *PortholeGlobalHotkeysFromOptions(id keyboardOptions);
// "cmd+shift+l" -> its key code and Carbon modifiers; NO for anything else.
BOOL PortholeParseChord(NSString *chord, UInt32 *keyCode, UInt32 *carbonModifiers);
