#import "PortholeGlobalHotkeys.h"
#import <Carbon/Carbon.h>

@interface PortholeGlobalHotkey ()
- (instancetype)initWithChord:(NSString *)chord keyCode:(UInt32)code modifiers:(UInt32)mods
                         send:(NSString *)send popup:(BOOL)popup run:(NSString *)run;
@end

@implementation PortholeGlobalHotkey
- (instancetype)initWithChord:(NSString *)chord keyCode:(UInt32)code modifiers:(UInt32)mods
                         send:(NSString *)send popup:(BOOL)popup run:(NSString *)run {
    if ((self = [super init])) {
        _chord = [chord copy]; _keyCode = code; _carbonModifiers = mods;
        _send = [send copy]; _popup = popup; _run = [run copy];
    }
    return self;
}
- (void)dealloc { [_chord release]; [_send release]; [_run release]; [super dealloc]; }
@end

static BOOL PortholeKeyCodeFor(NSString *key, UInt32 *code) {
    static NSDictionary *named;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        named = [@{@"space": @(kVK_Space), @"backslash": @(kVK_ANSI_Backslash), @"comma": @(kVK_ANSI_Comma),
                   @"period": @(kVK_ANSI_Period), @"slash": @(kVK_ANSI_Slash), @"semicolon": @(kVK_ANSI_Semicolon),
                   @"quote": @(kVK_ANSI_Quote), @"bracketleft": @(kVK_ANSI_LeftBracket),
                   @"bracketright": @(kVK_ANSI_RightBracket), @"minus": @(kVK_ANSI_Minus),
                   @"equal": @(kVK_ANSI_Equal), @"grave": @(kVK_ANSI_Grave),
                   @"a": @(kVK_ANSI_A), @"b": @(kVK_ANSI_B), @"c": @(kVK_ANSI_C), @"d": @(kVK_ANSI_D),
                   @"e": @(kVK_ANSI_E), @"f": @(kVK_ANSI_F), @"g": @(kVK_ANSI_G), @"h": @(kVK_ANSI_H),
                   @"i": @(kVK_ANSI_I), @"j": @(kVK_ANSI_J), @"k": @(kVK_ANSI_K), @"l": @(kVK_ANSI_L),
                   @"m": @(kVK_ANSI_M), @"n": @(kVK_ANSI_N), @"o": @(kVK_ANSI_O), @"p": @(kVK_ANSI_P),
                   @"q": @(kVK_ANSI_Q), @"r": @(kVK_ANSI_R), @"s": @(kVK_ANSI_S), @"t": @(kVK_ANSI_T),
                   @"u": @(kVK_ANSI_U), @"v": @(kVK_ANSI_V), @"w": @(kVK_ANSI_W), @"x": @(kVK_ANSI_X),
                   @"y": @(kVK_ANSI_Y), @"z": @(kVK_ANSI_Z),
                   @"0": @(kVK_ANSI_0), @"1": @(kVK_ANSI_1), @"2": @(kVK_ANSI_2), @"3": @(kVK_ANSI_3),
                   @"4": @(kVK_ANSI_4), @"5": @(kVK_ANSI_5), @"6": @(kVK_ANSI_6), @"7": @(kVK_ANSI_7),
                   @"8": @(kVK_ANSI_8), @"9": @(kVK_ANSI_9)} retain];
    });
    NSNumber *n = named[key];
    if (!n) return NO;
    *code = (UInt32)[n unsignedIntValue];
    return YES;
}

BOOL PortholeParseChord(NSString *chord, UInt32 *keyCode, UInt32 *carbonModifiers) {
    if (![chord isKindOfClass:[NSString class]] || !chord.length) return NO;
    NSArray *parts = [[chord lowercaseString] componentsSeparatedByString:@"+"];
    UInt32 mods = 0, code = 0;
    for (NSUInteger i = 0; i + 1 < parts.count; i++) {
        NSString *m = parts[i];
        if ([m isEqualToString:@"cmd"]) mods |= cmdKey;
        else if ([m isEqualToString:@"shift"]) mods |= shiftKey;
        else if ([m isEqualToString:@"alt"]) mods |= optionKey;
        else if ([m isEqualToString:@"ctrl"]) mods |= controlKey;
        else return NO;
    }
    if (!(mods & (cmdKey | optionKey | controlKey))) return NO;
    if (!PortholeKeyCodeFor([parts lastObject], &code)) return NO;
    *keyCode = code; *carbonModifiers = mods;
    return YES;
}

static void PortholeIgnoreHotkey(NSString *chord, NSString *why) {
    fprintf(stderr, "porthole: global hotkey %s ignored: %s\n", [[chord description] UTF8String], [why UTF8String]);
}

NSArray *PortholeGlobalHotkeysFromOptions(id keyboardOptions) {
    NSMutableArray *out = [NSMutableArray array];
    id declared = [keyboardOptions isKindOfClass:[NSDictionary class]] ? keyboardOptions[@"globalHotkeys"] : nil;
    if (![declared isKindOfClass:[NSDictionary class]]) return out;
    for (NSString *chord in [[declared allKeys] sortedArrayUsingSelector:@selector(compare:)]) {
        id action = declared[chord];
        UInt32 code = 0, mods = 0;
        if (!PortholeParseChord(chord, &code, &mods)) { PortholeIgnoreHotkey(chord, @"not a chord with cmd, ctrl or alt"); continue; }
        if (![action isKindOfClass:[NSDictionary class]]) { PortholeIgnoreHotkey(chord, @"its action isn't an object"); continue; }
        id send = action[@"send"], run = action[@"run"];
        BOOL hasSend = [send isKindOfClass:[NSString class]] && [send length];
        BOOL hasRun = [run isKindOfClass:[NSString class]] && [run length];
        if (hasSend == hasRun) { PortholeIgnoreHotkey(chord, @"it needs one of send or run"); continue; }
        if (hasRun && ![run isAbsolutePath]) { PortholeIgnoreHotkey(chord, @"run isn't an absolute path"); continue; }
        BOOL popup = [action[@"popup"] isKindOfClass:[NSNumber class]] && [action[@"popup"] boolValue];
        PortholeGlobalHotkey *k = [[PortholeGlobalHotkey alloc] initWithChord:chord keyCode:code modifiers:mods
                                                                         send:hasSend ? send : nil popup:popup
                                                                          run:hasRun ? run : nil];
        [out addObject:k];
        [k release];
    }
    return out;
}
