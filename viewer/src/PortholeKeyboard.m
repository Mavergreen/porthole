#import "PortholeKeyboard.h"
#include <string.h>

// Map a Mac charactersIgnoringModifiers unichar to an X keysym name.
static NSString *PortholeKeyname(unichar c) {
    switch (c) {
        case 0x7f: return @"BackSpace";                 // Mac Delete key deletes backwards
        case NSDeleteFunctionKey: return @"Delete";     // forward-delete
        case 0x0d: return @"Return";
        case 0x03: return @"Return";                    // Enter
        case 0x09: return @"Tab";
        case 0x1b: return @"Escape";
        case ' ':  return @"space";
        case NSLeftArrowFunctionKey:  return @"Left";
        case NSRightArrowFunctionKey: return @"Right";
        case NSUpArrowFunctionKey:    return @"Up";
        case NSDownArrowFunctionKey:  return @"Down";
        case NSHomeFunctionKey:       return @"Home";
        case NSEndFunctionKey:        return @"End";
        case NSPageUpFunctionKey:     return @"Prior";
        case NSPageDownFunctionKey:   return @"Next";
    }
    if (c >= NSF1FunctionKey && c <= NSF20FunctionKey)
        return [NSString stringWithFormat:@"F%d", (int)(c - NSF1FunctionKey + 1)];
    // Printable punctuation -> proper X keysym names (letters/digits map to themselves)
    switch (c) {
        case ',': return @"comma";       case '.': return @"period";
        case '/': return @"slash";       case ';': return @"semicolon";
        case '\'': return @"apostrophe"; case '`': return @"grave";
        case '-': return @"minus";       case '=': return @"equal";
        case '[': return @"bracketleft"; case ']': return @"bracketright";
        case '\\': return @"backslash";
        // Shifted symbols need their X keysym NAME (the literal char is not a valid
        // keysym name, so the keymap-less server would drop it).
        case '!': return @"exclam";      case '@': return @"at";
        case '#': return @"numbersign";  case '$': return @"dollar";
        case '%': return @"percent";     case '^': return @"asciicircum";
        case '&': return @"ampersand";   case '*': return @"asterisk";
        case '(': return @"parenleft";   case ')': return @"parenright";
        case '_': return @"underscore";  case '+': return @"plus";
        case '{': return @"braceleft";   case '}': return @"braceright";
        case '|': return @"bar";         case ':': return @"colon";
        case '"': return @"quotedbl";    case '<': return @"less";
        case '>': return @"greater";     case '?': return @"question";
        case '~': return @"asciitilde";
    }
    if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9'))
        return [NSString stringWithFormat:@"%C", c];
    // Other printable ASCII: let the server fall back to keyval/string
    if (c >= 0x20 && c < 0x7f) return [NSString stringWithFormat:@"%C", c];
    return nil;
}

@interface PortholeKeyStroke ()
- (instancetype)initWithName:(NSString *)name keyval:(uint32_t)keyval text:(NSString *)text modifiers:(NSArray *)mods;
@end

@implementation PortholeKeyStroke
- (instancetype)initWithName:(NSString *)name keyval:(uint32_t)keyval text:(NSString *)text modifiers:(NSArray *)mods {
    if ((self = [super init])) {
        _name = [name copy];
        _keyval = keyval;
        _text = [text copy];
        _modifiers = [mods copy];
    }
    return self;
}
- (void)dealloc {
    [_name release];
    [_text release];
    [_modifiers release];
    [super dealloc];
}
@end

static PortholeKeyStroke *stroke(NSString *name, uint32_t keyval, NSString *text, NSArray *mods) {
    return [[[PortholeKeyStroke alloc] initWithName:name keyval:keyval text:text modifiers:mods] autorelease];
}

static unichar baseCharacter(NSEvent *event) {
    NSString *characters = event.charactersIgnoringModifiers;
    return characters.length ? [characters characterAtIndex:0] : 0;
}

NSArray *PortholeRawModifiers(NSEvent *event) {
    NSUInteger flags = event.modifierFlags;
    NSMutableArray *mods = [NSMutableArray array];
    if (flags & NSShiftKeyMask) [mods addObject:@"shift"];
    if (flags & NSControlKeyMask) [mods addObject:@"control"];
    if (flags & NSAlternateKeyMask) [mods addObject:@"mod1"];
    return mods;
}

PortholeKeyStroke *PortholeRawKey(NSEvent *event) {
    if (event.modifierFlags & NSCommandKeyMask) return nil;
    unichar c = baseCharacter(event);
    NSString *name = PortholeKeyname(c);
    if (!name) return nil;
    return stroke(name, c < 0x100 ? c : 0, event.characters, PortholeRawModifiers(event));
}

NSArray *PortholeEditingKeys(NSEvent *event) {
    NSUInteger flags = event.modifierFlags & (NSCommandKeyMask | NSAlternateKeyMask | NSControlKeyMask);
    unichar c = baseCharacter(event);
    BOOL shift = (event.modifierFlags & NSShiftKeyMask) != 0;
    NSString *name = nil;
    BOOL control = NO;
    if (flags == NSCommandKeyMask) {
        switch (c) {
            case NSLeftArrowFunctionKey: name = @"Home"; break;
            case NSRightArrowFunctionKey: name = @"End"; break;
            case NSUpArrowFunctionKey: name = @"Home"; control = YES; break;
            case NSDownArrowFunctionKey: name = @"End"; control = YES; break;
        }
    } else if (flags == NSAlternateKeyMask) {
        switch (c) {
            case NSLeftArrowFunctionKey: name = @"Left"; break;
            case NSRightArrowFunctionKey: name = @"Right"; break;
            case NSUpArrowFunctionKey: name = @"Up"; break;
            case NSDownArrowFunctionKey: name = @"Down"; break;
            case 0x7f: name = @"BackSpace"; break;
            case NSDeleteFunctionKey: name = @"Delete"; break;
        }
        control = YES;
    }
    if (!name) return @[];
    NSMutableArray *mods = [NSMutableArray array];
    if (shift) [mods addObject:@"shift"];
    if (control) [mods addObject:@"control"];
    return @[stroke(name, 0, nil, mods)];
}

BOOL PortholeShouldInterpretText(NSEvent *event) {
    if (event.modifierFlags & (NSCommandKeyMask | NSControlKeyMask)) return NO;
    unichar c = baseCharacter(event);
    if (!c) return (event.modifierFlags & NSAlternateKeyMask) != 0;
    return c >= 0x20 && c != 0x7f && !(c >= 0xf700 && c <= 0xf8ff);
}

NSArray *PortholeCommittedKeys(NSString *text) {
    NSMutableArray *keys = [NSMutableArray array];
    for (NSUInteger i = 0; i < text.length; i++) {
        NSUInteger start = i;
        uint32_t c = [text characterAtIndex:i];
        if (CFStringIsSurrogateHighCharacter(c)) {
            if (i + 1 >= text.length || !CFStringIsSurrogateLowCharacter([text characterAtIndex:i+1])) continue;
            c = CFStringGetLongCharacterForSurrogatePair(c, [text characterAtIndex:++i]);
        } else if (CFStringIsSurrogateLowCharacter(c)) continue;
        if (c < 0x20 || (c >= 0x7f && c < 0xa0)) continue;
        NSString *name = c < 0x7f ? PortholeKeyname(c) : [NSString stringWithFormat:@"U%04X", c];
        // X11 matches the printable symbol to the keyboard level. For an ASCII
        // capital or punctuation this can require Shift even for committed text.
        NSArray *mods = c < 0x7f && strchr("ABCDEFGHIJKLMNOPQRSTUVWXYZ!@#$%^&*()_+{}|:\"<>?~", (int)c)
            ? @[@"shift"] : @[];
        if (name) [keys addObject:stroke(name, c <= 0xff ? c : 0x01000000 | c,
                                        [text substringWithRange:NSMakeRange(start, i-start+1)], mods)];
    }
    return keys;
}

NSDictionary *PortholeMenuManifest(void) {
    static NSDictionary *manifest;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *path = [[NSBundle mainBundle] pathForResource:@"menu" ofType:@"json"];
        NSData *data = path ? [NSData dataWithContentsOfFile:path] : nil;
        id read = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL] : nil;
        manifest = [read isKindOfClass:[NSDictionary class]] ? [read copy] : [[NSDictionary alloc] init];
    });
    return manifest;
}

NSDictionary *PortholeKeyboardOptions(void) {
    id keyboard = PortholeMenuManifest()[@"keyboard"];
    return [keyboard isKindOfClass:[NSDictionary class]] ? keyboard : @{};
}

BOOL PortholeUsesMacTextNavigation(void) {
    id enabled = PortholeKeyboardOptions()[@"macTextNavigation"];
    return ![enabled isKindOfClass:[NSNumber class]] || [enabled boolValue];
}

BOOL PortholeUsesRawOption(NSEvent *event) {
    if (!(event.modifierFlags & NSAlternateKeyMask)) return NO;
    NSArray *keys = PortholeKeyboardOptions()[@"rawOptionKeys"];
    if (![keys isKindOfClass:[NSArray class]]) return NO;
    NSString *name = PortholeKeyname(baseCharacter(event));
    return name && [keys containsObject:[name lowercaseString]];
}

static NSString *keyChord(NSString *characters, NSUInteger flags) {
    if (characters.length != 1) return nil;
    NSString *name = PortholeKeyname([[characters lowercaseString] characterAtIndex:0]);
    if (!name) return nil;
    NSMutableArray *parts = [NSMutableArray array];
    if (flags & NSCommandKeyMask) [parts addObject:@"cmd"];
    if (flags & NSControlKeyMask) [parts addObject:@"ctrl"];
    if (flags & NSAlternateKeyMask) [parts addObject:@"alt"];
    if (flags & NSShiftKeyMask) [parts addObject:@"shift"];
    [parts addObject:[name lowercaseString]];
    return [parts componentsJoinedByString:@"+"];
}

NSString *PortholeShortcutChord(NSString *characters, NSUInteger flags) {
    return flags & NSCommandKeyMask ? keyChord(characters, flags) : nil;
}

NSString *PortholeLinuxShortcutChord(NSString *characters, NSUInteger flags) {
    if ((flags & NSCommandKeyMask) || !(flags & (NSControlKeyMask | NSAlternateKeyMask))) return nil;
    return keyChord(characters, flags);
}

NSString *PortholeKeysymForChordName(NSString *name) {
    if (!name.length) return nil;
    static NSDictionary *keysyms;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableDictionary *names = [NSMutableDictionary dictionary];
        for (unichar c = 0; c < 128; c++) {
            NSString *keysym = PortholeKeyname(c);
            if (keysym) names[keysym.lowercaseString] = keysym;
        }
        for (unichar c = NSUpArrowFunctionKey; c <= NSModeSwitchFunctionKey; c++) {
            NSString *keysym = PortholeKeyname(c);
            if (keysym) names[keysym.lowercaseString] = keysym;
        }
        keysyms = [names copy];
    });
    return keysyms[name];
}

static BOOL validChord(id value, BOOL command) {
    if (![value isKindOfClass:[NSString class]]) return NO;
    NSArray *parts = [value componentsSeparatedByString:@"+"];
    if (parts.count < 2) return NO;
    NSArray *modifiers = @[@"cmd", @"ctrl", @"alt", @"shift"];
    if (command != [parts.firstObject isEqual:@"cmd"]) return NO;
    if (!command && ![parts.firstObject isEqual:@"ctrl"]) return NO;
    NSInteger previous = -1;
    for (NSUInteger i = 0; i + 1 < parts.count; i++) {
        NSUInteger index = [modifiers indexOfObject:parts[i]];
        if (index == NSNotFound || (NSInteger)index <= previous) return NO;
        previous = index;
    }
    return PortholeKeysymForChordName(parts.lastObject) != nil;
}

NSSet *PortholeReplacedLinuxShortcuts(NSDictionary *replacements) {
    NSMutableSet *keys = [NSMutableSet set];
    for (id shortcut in replacements) {
        id replaced = replacements[shortcut];
        if (validChord(shortcut, YES) && validChord(replaced, NO)) [keys addObject:replaced];
    }
    return keys;
}

NSDictionary *PortholeShortcutBindings(void) {
    id options = PortholeKeyboardOptions()[@"shortcuts"];
    return [options isKindOfClass:[NSDictionary class]] ? options : nil;
}

NSSet *PortholeConfiguredLinuxReplacements(void) {
    static NSSet *keys;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        id configured = PortholeKeyboardOptions()[@"replaceShortcuts"];
        if (![configured isKindOfClass:[NSArray class]]) return;
        NSDictionary *bindings = PortholeShortcutBindings();
        NSMutableDictionary *replacements = [NSMutableDictionary dictionary];
        for (id shortcut in configured) {
            if (![shortcut isKindOfClass:[NSString class]]) continue;
            id replaced = bindings[shortcut];
            if (replaced) replacements[shortcut] = replaced;
        }
        keys = [PortholeReplacedLinuxShortcuts(replacements) copy];
    });
    return keys;
}

NSUInteger PortholeLiveMenuModifiers(NSString *key, NSUInteger modifiers, NSDictionary *shortcuts) {
    if (!(modifiers & NSControlKeyMask) || (modifiers & NSCommandKeyMask)) return modifiers;
    NSUInteger nativeModifiers = (modifiers & ~NSControlKeyMask) | NSCommandKeyMask;
    NSString *nativeChord = PortholeShortcutChord(key, nativeModifiers);
    NSString *guestChord = PortholeLinuxShortcutChord(key, modifiers);
    if (nativeChord && [shortcuts[nativeChord] isEqual:guestChord]) return nativeModifiers;
    // A real Control key still follows the guest's keymap.
    return 0;
}

BOOL PortholeGuestMacKeymapRequested(void) {
    return [PortholeKeyboardOptions()[@"guestMacKeymap"] isEqual:@YES];
}

NSString *PortholeGuestCommandKeysym(NSEvent *event) {
    if (!(event.modifierFlags & NSCommandKeyMask)) return nil;
    unichar c = baseCharacter(event);
    if (event.modifierFlags & NSNumericPadKeyMask) {
        if (c >= '0' && c <= '9') return [NSString stringWithFormat:@"KP_%C", c];
        switch (c) {
            case '*': return @"KP_Multiply";
            case '+': return @"KP_Add";
            case '-': return @"KP_Subtract";
            case '/': return @"KP_Divide";
            case '.': return @"KP_Decimal";
            case '=': return @"KP_Equal";
            case 0x03: return @"KP_Enter";
        }
    }
    return PortholeKeyname(c);
}
