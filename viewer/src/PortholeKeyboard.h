#import <Cocoa/Cocoa.h>

@interface PortholeKeyStroke : NSObject
@property(nonatomic, readonly, copy) NSString *name;
@property(nonatomic, readonly) uint32_t keyval;
@property(nonatomic, readonly, copy) NSString *text;
@property(nonatomic, readonly, copy) NSArray *modifiers;
@end

NSArray *PortholeRawModifiers(NSEvent *event);
PortholeKeyStroke *PortholeRawKey(NSEvent *event);
NSArray *PortholeEditingKeys(NSEvent *event);
NSArray *PortholeCommittedKeys(NSString *text);
BOOL PortholeShouldInterpretText(NSEvent *event);

NSDictionary *PortholeMenuManifest(void);      // the app's whole Resources/menu.json ({} without one)
NSDictionary *PortholeKeyboardOptions(void);   // its "keyboard" object
BOOL PortholeUsesMacTextNavigation(void);
BOOL PortholeUsesRawOption(NSEvent *event);
NSString *PortholeShortcutChord(NSString *characters, NSUInteger flags);

NSString *PortholeKeysymForChordName(NSString *name);
NSString *PortholeLinuxShortcutChord(NSString *characters, NSUInteger flags);
NSSet *PortholeReplacedLinuxShortcuts(NSDictionary *replacements);
NSSet *PortholeConfiguredLinuxReplacements(void);
NSDictionary *PortholeShortcutBindings(void);

NSUInteger PortholeLiveMenuModifiers(NSString *key, NSUInteger modifiers, NSDictionary *shortcuts);

BOOL PortholeGuestMacKeymapRequested(void);
NSString *PortholeGuestCommandKeysym(NSEvent *event);

@protocol PortholeGuestMacKeymapRouting <NSObject>
- (BOOL)usesGuestMacKeymap;
@optional
// Whether the guest's keymap also does Mac text editing; if not, the viewer translates it.
- (BOOL)usesGuestMacTextEditing;
@end
