#import "PortholeWindowTitles.h"
#import "PortholeClient.h"
#include <limits.h>
#import "PortholeFileDialogRequest.h"
#import "PortholeProtocol.h"
#import "PortholeNotificationReply.h"
#import "PortholeNotificationNavigation.h"

// Notification IDs are D-Bus uint32 values, not window IDs or arbitrary wire objects.
static BOOL notificationID(id value, uint32_t *nid, BOOL allowZero) {
    if (![value isKindOfClass:[NSNumber class]]) return NO;
    unsigned long long n = [value unsignedLongLongValue];
    if (n > UINT32_MAX || (!n && !allowZero) || [value doubleValue] != (double)n) return NO;
    *nid = (uint32_t)n;
    return YES;
}

// Private backend surface. The C operations in remote_display.h are implemented
// at the bottom of this file and forward to these methods.
@interface PortholeClient () {
    PortholeTransport *_t;
    rds_callbacks _cb;          // events -> native shell
    NSInteger _focusedWid;      // remote focus coordination
    NSMutableSet *_orWids;      // currently-open override-redirect (popup) window ids
    uint64_t _clipReqId;        // monotonic clipboard-request id (Linux->Mac)
    id _pendingClipReqId;       // in-flight remote clipboard request (Mac->Linux)
    id _pendingClipSel;
    NSMutableArray *_keyQueue;  // pending key-action packets, paced to the server
    BOOL _keyDraining;          // a drain loop is currently scheduled
    double _keyIntervalMs;      // min gap between consecutive key-actions
    NSDictionary *_keysymToKeycode;  // X keysym name -> X keycode (from our keymap)
    NSString *_uuid;                 // this client's id (the server routes printer jobs by it)
    NSMutableSet *_submittedReplyTokens;
    NSMutableSet *_navigationRequests;
    BOOL _notificationNavigation;
    BOOL _notificationReplies;
    BOOL _fileDialogs, _nativeUI, _nativePrinting;
    BOOL _disconnected;              // transport failure already reported to the shell (fire-once)
}
// operations invoked by the remote_display C functions at the bottom of the file
- (void)start;
- (void)pointerMoveWid:(long)wid x:(int)x y:(int)y;
- (void)buttonWid:(long)wid button:(int)b pressed:(int)pressed x:(int)x y:(int)y;
- (void)keyWid:(long)wid keysym:(NSString *)ks keyval:(uint32_t)kv text:(NSString *)txt
     modifiers:(NSArray *)mods pressed:(int)pressed;
- (void)focusGained:(long)wid;
- (void)focusLost:(long)wid;
- (void)closeWindow:(long)wid;
- (void)configureWid:(long)wid w:(int)w h:(int)h;
- (void)clipboardChanged;
- (void)provideClipboardText:(NSData *)utf8;
- (void)replyID:(uint32_t)nid token:(NSString *)token text:(NSString *)text;
- (void)navigateRequest:(NSString *)request target:(NSString *)target;
@end

@implementation PortholeClient

- (instancetype)initWithSocketPath:(NSString *)path
                         callbacks:(const rds_callbacks *)cb {
    if ((self = [super init])) {
        _t = [[PortholeTransport alloc] initWithSocketPath:path];
        _t.delegate = self;
        _cb = *cb;
        _orWids = [[NSMutableSet alloc] init];
        _keyQueue = [[NSMutableArray alloc] init];
        _submittedReplyTokens = [[NSMutableSet alloc] init];
        _navigationRequests = [[NSMutableSet alloc] init];
        // The server has no client keymap, so it synthesizes a keycode per keysym
        // and injects press+release on the fly; bursts overrun it and it silently
        // drops keys. Pace key-actions so each is fully applied before the next.
        // Default: NO pacing. Key-actions are sent with their natural timing, which
        // preserves the press/release overlap (rollover) of real typing. Pacing was
        // a band-aid from before we sent a keymap; re-timing keystrokes to a fixed
        // cadence scrambles rollover and drops ~half the keys at natural speed.
        // PORTHOLE_KEY_MS>0 re-enables spacing for experiments.
        const char *iv = getenv("PORTHOLE_KEY_MS");
        _keyIntervalMs = iv ? atof(iv) : 0.0;
        // A per-instance client id (hex). The server requires a uuid before it will
        // enable printer forwarding (it routes print jobs back to us by it).
        _uuid = [[[[NSUUID UUID] UUIDString] stringByReplacingOccurrencesOfString:@"-" withString:@""] copy];
    }
    return self;
}

- (void)dealloc {
    [_t release];
    [_orWids release];
    [_keyQueue release];
    [_submittedReplyTokens release];
    [_navigationRequests release];
    [_keysymToKeycode release];
    [_uuid release];
    [_pendingClipReqId release];
    [_pendingClipSel release];
    [super dealloc];
}

- (void)start { [_t connect]; }

- (void)sendPacket:(NSArray *)packet { [_t sendPayload:[PortholeProtocol encodeValue:packet]]; }

// A US-QWERTY keymap for the handshake. Without one, the server improvises a
// keycode per keysym and cannot reliably hold shift -- so capitals/symbols came
// out wrong and keys dropped under load (and overlapping/rollover keys dropped).
// We send both `keycodes` (keysym->keycode/level, for shift handling) and
// `x11_keycodes` (keycode->keysyms, which flips the server onto its native
// keycode-injection path so real keycodes in key-actions inject directly). We do
// NOT send `query_struct`, so the server preserves its own keymap and just builds
// a translation from ours (the non-X11-client path) rather than a full remap.
// `keycodes` entry: (keyval, keyname, keycode, group, level); keyval is ignored
// here so we send 0. level 0 = unshifted, level 1 = shifted, at standard evdev
// keycodes (reconciled to the server's by keysym).
- (NSDictionary *)keyboardMap {
    static const struct { int kc; const char *lo; const char *hi; } K[] = {
        {38,"a","A"},{56,"b","B"},{54,"c","C"},{40,"d","D"},{26,"e","E"},
        {41,"f","F"},{42,"g","G"},{43,"h","H"},{31,"i","I"},{44,"j","J"},
        {45,"k","K"},{46,"l","L"},{58,"m","M"},{57,"n","N"},{32,"o","O"},
        {33,"p","P"},{24,"q","Q"},{27,"r","R"},{39,"s","S"},{28,"t","T"},
        {30,"u","U"},{55,"v","V"},{25,"w","W"},{53,"x","X"},{29,"y","Y"},{52,"z","Z"},
        {10,"1","exclam"},{11,"2","at"},{12,"3","numbersign"},{13,"4","dollar"},
        {14,"5","percent"},{15,"6","asciicircum"},{16,"7","ampersand"},{17,"8","asterisk"},
        {18,"9","parenleft"},{19,"0","parenright"},
        {20,"minus","underscore"},{21,"equal","plus"},
        {34,"bracketleft","braceleft"},{35,"bracketright","braceright"},
        {51,"backslash","bar"},{47,"semicolon","colon"},{48,"apostrophe","quotedbl"},
        {49,"grave","asciitilde"},{59,"comma","less"},{60,"period","greater"},{61,"slash","question"},
        {65,"space",NULL},{22,"BackSpace",NULL},{36,"Return",NULL},{23,"Tab",NULL},{9,"Escape",NULL},
        {113,"Left",NULL},{114,"Right",NULL},{111,"Up",NULL},{116,"Down",NULL},
        {110,"Home",NULL},{115,"End",NULL},{112,"Prior",NULL},{117,"Next",NULL},{119,"Delete",NULL},
        {50,"Shift_L",NULL},{62,"Shift_R",NULL},{37,"Control_L",NULL},{105,"Control_R",NULL},
        {64,"Alt_L",NULL},{108,"Alt_R",NULL},{66,"Caps_Lock",NULL},
        {133,"Meta_L",NULL},{134,"Meta_R",NULL},
        {63,"KP_Multiply",NULL},
    };
    NSMutableArray *codes = [NSMutableArray array];
    NSMutableDictionary *x11 = [NSMutableDictionary dictionary];    // keycode -> [level0, level1]
    NSMutableDictionary *sym2kc = [NSMutableDictionary dictionary]; // keysym name -> keycode
    for (size_t i = 0; i < sizeof(K)/sizeof(K[0]); i++) {
        NSString *lo = @(K[i].lo);
        if (!_cb.command_as_meta && [lo hasPrefix:@"Meta_"]) continue;
        [codes addObject:@[@0, lo, @(K[i].kc), @0, @0]];
        sym2kc[lo] = @(K[i].kc);
        if (K[i].hi) {
            NSString *hi = @(K[i].hi);
            [codes addObject:@[@0, hi, @(K[i].kc), @0, @1]];
            sym2kc[hi] = @(K[i].kc);
            x11[@(K[i].kc)] = @[lo, hi];
        } else {
            x11[@(K[i].kc)] = @[lo];
        }
    }
    if (!_keysymToKeycode) _keysymToKeycode = [sym2kc copy];
    NSMutableDictionary *modifiers = [@{
        @"Shift_L": @"shift", @"Shift_R": @"shift",
        @"Control_L": @"control", @"Control_R": @"control",
        @"Alt_L": @"mod1", @"Alt_R": @"mod1", @"Caps_Lock": @"lock",
    } mutableCopy];
    if (_cb.command_as_meta) {
        modifiers[@"Meta_L"] = @"mod4";
        modifiers[@"Meta_R"] = @"mod4";
    }
    return @{
        @"keycodes": codes,
        // x11_keycodes makes the server take its NATIVE keycode-injection path
        // (do_get_keycode: x11_keycodes set + client_keycode>0) instead of
        // translating each keysym on the fly -- the per-key translation is what
        // dropped overlapping (rollover) keys.
        @"x11_keycodes": x11,
        @"mod_meanings": [modifiers autorelease],
        @"layout": @"us",
        @"options": _cb.command_as_meta ? @"altwin:meta_win" : @"",
        @"layout_groups": @NO,
    };
}

// ---- handshake ----
- (void)transportDidConnect:(PortholeTransport *)t {
    char _hn[256] = {0}; gethostname(_hn, sizeof _hn - 1);
    NSString *hostname = _hn[0] ? [NSString stringWithUTF8String:_hn] : @"Porthole";
    const char *_u = getenv("USER");
    NSString *username = _u ? [NSString stringWithUTF8String:_u] : @"porthole";
    NSDictionary *caps = @{
        @"version": @"6.5.1",
        @"client_type": @"Porthole",
        @"porthole.file-dialogs": @(_cb.file_dialog != NULL),
        @"porthole.native-ui.v1": _cb.native_ui ?
            (_cb.prepared_print ? @[@"form", @"alert", @"popup", @"color", @"font", @"print"] :
                                  @[@"form", @"alert", @"popup", @"color", @"font"]) : @[],
        @"porthole.file-reveal": @(_cb.file_reveal != NULL),
        @"uuid": _uuid ?: @"",       // required before the server enables printer forwarding
        // `username` (or user/name) is what triggers the server's ClientInfoMixin,
        // which initializes source.hostname -- the printer subsystem dereferences it.
        @"username": username,
        @"name": username,
        @"hostname": hostname,

        // rgb only, no jpeg. jpeg can't carry alpha, so the server jpeg-encoding a
        // 32-bit BGRA popup dropped its transparent Chromium shadow margin and drew a
        // fat black block (worse mid-navigation). "auto" still picked jpeg for some
        // popup redraws, so we drop jpeg entirely: every draw is rgb (alpha preserved,
        // lz4-compressed over the tunnel). 1Password's flat UI compresses well as rgb.
        @"encoding": @"rgb",
        @"encodings": @[@"rgb", @"rgb24", @"rgb32"],
        @"encodings.core": @[@"rgb", @"rgb24", @"rgb32"],
        @"rencodeplus": @YES,
        // We implement lz4 block decompression, so let the server compress its
        // stream to us (bandwidth win over the tunnel). The server reads either a
        // "compressors" list or a boolean "lz4"; advertise both.
        @"lz4": @YES,
        @"compressors": @[@"lz4"],
        // BGRA/RGBA (with alpha) let the server send a window's real alpha channel
        // -- needed so override-redirect popups (Chromium menus) send their
        // shadow-margin transparency instead of a solid black block.
        @"encodings.rgb_formats": @[@"BGRA", @"RGBA", @"RGBX", @"BGRX", @"RGB"],
        @"encoding.transparency": @YES,
        // Declare a desktop that spans the whole server root (the container's Xvfb
        // is 8192x4096). The server CLAMPS pointer events to this declared size, and
        // app windows can spawn anywhere in the big root -- a small desktop made
        // every click on an off-origin window clamp to the desktop edge and miss.
        // We composite each window into its own Mac NSWindow regardless of its
        // server position, so a large desktop costs us nothing.
        @"desktop_size": @[@8192, @4096],
        @"keyboard": @YES,   // enable keyboard input (server drops keys otherwise)
        @"keymap": [self keyboardMap],   // US-QWERTY map so the server manages shift reliably
        @"pointer": @YES,    // enable mouse/pointer input (server drops clicks otherwise)
        @"mouse": @YES,
        @"windows": @YES,
        // Cursor forwarding: show the app's real pointer shapes (I-beam, resize,
        // hand). Advertise "raw" only (not png) so the server sends BGRA pixels,
        // lz4-compressed as a raw chunk our transport already inflates -- no PNG
        // decoder needed.
        @"cursors": @YES,
        @"cursor": @{@"encodings": @[@"raw"]},
        // System-tray forwarding: the app's tray icon becomes a Mac menu-bar item.
        // The server sends a "new-tray" packet + normal draws for its icon.
        @"system_tray": @YES,
        @"chunks": @NO,   // inline pixel data in the draw packet (no separate chunks)
        // Clipboard: the server reads `clipboard` as a NESTED DICT (enabled/greedy/
        // ...). Be greedy + want text targets so the server pushes copied text to us
        // inline with the token. A non-empty dict also satisfies is_needed's boolget.
        @"clipboard": @{
            @"enabled": @YES,
            @"greedy": @YES,
            @"want_targets": @YES,
            @"selections": @[@"CLIPBOARD"],
            @"preferred-targets": @[@"UTF8_STRING", @"text/plain;charset=utf-8", @"STRING", @"TEXT"],
        },
        // Open-URL forwarding: when a link is activated inside the app, the server
        // sends us an ["open-url", url, send_id] packet to open locally. The server
        // reads open-url from the "file" namespace (authoritative); we also mirror
        // it at top level for older servers' backwards-compatible path. ask=NO so
        // the server forwards directly instead of prompting. We do NOT enable file
        // send/receive -- only URL opening.
        // File transfer: enable receiving so the server can push a file for us to
        // open (a download/attachment). We advertise NO chunk support, which makes
        // the server inline the whole file in one send-file packet (no chunk state
        // machine on our side). open-url rides in the same namespace.
        @"file": @{
            @"enabled": @YES,
            @"open": @YES,
            @"open-ask": @NO,
            // The server refuses to send any file larger than the limit WE
            // advertise; absent, it reads 0 and rejects everything ("too large").
            // Cap accepted files at 100 MB.
            @"size-limit": @(100 * 1024 * 1024),
            // Printing rides the same send-file path (printit flag). The server
            // reads printing from this "file" namespace (backwards-compatible).
            @"printing": @YES,
            @"printing-ask": @NO,
            @"open-url": @YES,
            @"open-url-ask": @NO,
        },
        @"printer": @{@"printing": @YES, @"printing-ask": @NO},
        @"open-url": @YES,
        // Notification forwarding: the server posts app notifications to us as
        // ["notify_show", ...]. The server reads the plural "notifications" dict
        // (enabled) and/or the singular "notification" bool; advertise both. The
        // server must also be launched with --notifications=yes.
        @"notification": @YES,
        @"notifications": @{@"enabled": @YES},
        // Sound: receive the app's audio + play it locally. We decode only mp3 (10.9
        // AudioToolbox decodes it natively -> nothing bundled). Server needs --speaker=on.
        // xpra 5/6 renamed the capability key "sound" -> "audio": the server reads our
        // caps from `hello["audio"]` (parse_client_caps -> dictget("audio")), and if it's
        // absent it decides "audio is not enabled for this connection" and IGNORES our
        // start request. Advertise under BOTH keys -- "audio" for this server, "sound" for
        // pre-rename ones. (The wire packet names sound-control/sound-data still work via
        // the server's legacy aliases; only the capability key had to move.)
        @"audio": @{@"receive": @YES, @"send": @NO,
                    @"decoders": @[@"mp3"], @"decoder": @"mp3"},
        @"sound": @{@"receive": @YES, @"send": @NO,
                    @"decoders": @[@"mp3"], @"decoder": @"mp3"},
    };
    [self sendPacket:@[@"hello", caps]];
}

// A wire value that is meant to be text may arrive as NSData (raw bytes) or
// already as NSString; normalize to an NSString (UTF-8).
- (NSString *)stringFromWire:(id)v {
    if ([v isKindOfClass:[NSString class]]) return v;
    if ([v isKindOfClass:[NSData class]])
        return [[[NSString alloc] initWithData:v encoding:NSUTF8StringEncoding] autorelease];
    return nil;
}

- (BOOL)hasNotificationAction:(NSString *)action in:(id)value {
    if (![value isKindOfClass:[NSArray class]] || [value count] % 2) return NO;
    BOOL found = NO;
    for (NSUInteger i = 0; i < [value count]; i += 2) {
        NSString *key = [self stringFromWire:value[i]];
        NSString *label = [self stringFromWire:value[i+1]];
        if (!key || !label) return NO;
        if ([key isEqualToString:action]) found = YES;
    }
    return found;
}

// Look up a string key in a decoded wire dict, whose keys may be NSString or
// NSData depending on how the peer encoded them.
- (id)wireDict:(NSDictionary *)d get:(NSString *)key {
    if (!d) return nil;
    id v = d[key];
    if (!v) v = d[[key dataUsingEncoding:NSUTF8StringEncoding]];
    return v;
}

// Decode text from a clipboard wire payload (encoding "bytes", UTF-8).
- (NSData *)textDataFromWire:(id)wireData encoding:(NSString *)enc {
    if (![enc isEqualToString:@"bytes"]) return nil;
    if ([wireData isKindOfClass:[NSData class]]) return wireData;
    if ([wireData isKindOfClass:[NSString class]]) return [wireData dataUsingEncoding:NSUTF8StringEncoding];
    return nil;
}

// Renderers consume BGRA. Xpra's encoding label can say rgb24 when the
// pixels are really BGRX, and a row can be padded independently of its format.
static NSData *bgraDrawData(NSData *pixels, NSString *format, int w, int h, int stride) {
    if (w <= 0 || w > INT_MAX / 4 || h <= 0 || stride <= 0) return nil;
    // Older servers omitted rgb_format; keep their historical decoding.
    if (!format) format = stride >= w * 4 ? @"BGRA" : @"RGB";
    BOOL bgra = [format isEqualToString:@"BGRA"];
    BOOL bgrx = [format isEqualToString:@"BGRX"];
    BOOL rgba = [format isEqualToString:@"RGBA"];
    BOOL rgbx = [format isEqualToString:@"RGBX"];
    BOOL rgb = [format isEqualToString:@"RGB"];
    if (!(bgra || bgrx || rgba || rgbx || rgb)) return nil;
    NSUInteger srcBpp = rgb ? 3 : 4;
    NSUInteger srcRow = (NSUInteger)w * srcBpp;
    NSUInteger dstRow = (NSUInteger)w * 4;
    if ((NSUInteger)stride < srcRow || pixels.length < srcRow ||
        (NSUInteger)(h - 1) > (pixels.length - srcRow) / (NSUInteger)stride ||
        (NSUInteger)h > NSUIntegerMax / dstRow) return nil;
    NSUInteger length = dstRow * (NSUInteger)h;
    if (bgra && (NSUInteger)stride == dstRow && pixels.length == length) return pixels;

    NSMutableData *normalized = [NSMutableData dataWithLength:length];
    const uint8_t *src = pixels.bytes;
    uint8_t *dst = normalized.mutableBytes;
    for (int y = 0; y < h; y++) {
        const uint8_t *s = src + (NSUInteger)y * (NSUInteger)stride;
        uint8_t *d = dst + (NSUInteger)y * dstRow;
        if (bgra) {
            memcpy(d, s, dstRow);
            continue;
        }
        for (int x = 0; x < w; x++, s += srcBpp, d += 4) {
            d[0] = bgrx ? s[0] : s[2];
            d[1] = s[1];
            d[2] = bgrx ? s[2] : s[0];
            d[3] = rgba ? s[3] : 255;
        }
    }
    return normalized;
}

// ---- incoming packets -> shell callbacks ----
- (void)transport:(PortholeTransport *)t didReceivePayload:(NSData *)payload
        rawChunks:(NSDictionary *)rawChunks {
    NSUInteger o = 0; id pkt = [PortholeProtocol decodeValue:payload offset:&o];
    if (![pkt isKindOfClass:[NSArray class]] || [(NSArray*)pkt count]==0) return;
    NSArray *p = pkt;
    // Substitute any raw sub-packets back into the positions the server extracted
    // them from (their placeholder decodes as an empty value). Present only for
    // packets that carried a compressed/large item (e.g. send-file's file-data).
    if (rawChunks.count) {
        NSMutableArray *m = [p mutableCopy];
        for (NSNumber *idx in rawChunks) {
            NSUInteger i = [idx unsignedIntegerValue];
            if (i < m.count) m[i] = rawChunks[idx];
        }
        p = [m autorelease];
    }
    NSString *type;
    if ([p[0] isKindOfClass:[NSData class]]) {
        type = [[[NSString alloc] initWithData:p[0] encoding:NSUTF8StringEncoding] autorelease];
    } else {
        type = [p[0] description];
    }

    long rWid; int rW, rH;   // a resize the app made (PortholeAppResize)
    if ([type isEqualToString:@"hello"]) {
        NSDictionary *caps = p.count > 1 && [p[1] isKindOfClass:[NSDictionary class]] ? p[1] : nil;
        id replyCap = [self wireDict:caps get:@"porthole.notification-replies"];
        _notificationReplies = [replyCap isKindOfClass:[NSNumber class]] && [replyCap isEqual:@YES];
        id navCap = [self wireDict:caps get:@"porthole.notification-navigation"];
        _notificationNavigation = [navCap isKindOfClass:[NSNumber class]] && [navCap isEqual:@YES];
        id chooserCap = [self wireDict:caps get:@"porthole.file-dialogs"];
        _fileDialogs = [chooserCap isKindOfClass:[NSNumber class]] && [chooserCap isEqual:@YES];
        id nativeUICap = [self wireDict:caps get:@"porthole.native-ui.v1"];
        _nativeUI = [nativeUICap isKindOfClass:[NSArray class]] && [nativeUICap count] > 0;
        _nativePrinting = NO;
        if (_nativeUI)
            for (id operation in nativeUICap)
                if ([[self stringFromWire:operation] isEqual:@"print"]) _nativePrinting = YES;
        NSLog(@"server hello ok");
        // The server defaults XPRA_DELAY_KEYBOARD_DATA=True, so a keymap sent in
        // `hello` is parsed but NEVER applied -- set_keymap only runs on a
        // `keymap-changed` packet. Send it now (force=YES) so the server builds the
        // keysym->keycode translation and can hold shift for capitals/symbols.
        [self sendPacket:@[@"keymap-changed", @{@"keymap": [self keyboardMap], @"modifiers": @[]}, @YES]];
        // Advertise one synthetic "print on the Mac" printer so the server
        // registers a virtual PDF/PostScript printer (via its xpraforwarder cups
        // backend); jobs printed to it forward to us as send-file(printit) ->
        // print_file -> `lp`. The device-uri must NOT start with "xpraforwarder"
        // (the peer skips those to avoid loops).
        [self sendPacket:@[@"print-devices", @{
            @"Porthole": @{
                @"printer-info": @"Porthole (Mac)",
                @"device-uri": @"porthole://mac",
                @"mimetypes": @[@"application/pdf", @"application/postscript"],
            }
        }]];
        // Kick off speaker forwarding. The server (--speaker=on) does NOT auto-start on
        // connect -- parse_audio_caps only records our receive/decoders; the stream only
        // begins when the client explicitly asks. So request it here, after hello, naming
        // the codec we can decode (mp3). "sound-control" is accepted via the server's
        // legacy alias -> "audio-control", and with the server's BACKWARDS_COMPATIBLE
        // default the audio arrives back as "sound-data" (which we handle below).
        [self sendPacket:@[@"sound-control", @"start", @"mp3"]];
        if (_cb.notification_navigation_available)
            _cb.notification_navigation_available(_cb.ctx, _notificationNavigation);
    }
    else if ([type isEqualToString:@"new-window"] || [type isEqualToString:@"new-override-redirect"]) {
        if (p.count < 6) return;
        long wid=[p[1] integerValue]; int x=[p[2] intValue], y=[p[3] intValue], w=[p[4] intValue], h=[p[5] intValue];
        BOOL isOR = [type isEqualToString:@"new-override-redirect"];
        if (isOR) [_orWids addObject:@(wid)];
        // Window metadata (title etc.) rides at index 6 as a dict.
        id metadata = p.count > 6 ? p[6] : nil;
        NSString *title = PortholeTitleFromMetadata(metadata);
        long menuParent = 0;
        if (isOR && [metadata isKindOfClass:[NSDictionary class]]) {
            NSArray *types = metadata[@"window-type"];
            NSNumber *parent = metadata[@"transient-for"];
            if ([types isKindOfClass:[NSArray class]] && [types containsObject:@"POPUP_MENU"] &&
                [parent isKindOfClass:[NSNumber class]] && parent.longValue > 0 &&
                parent.doubleValue == (double)parent.longValue) menuParent = parent.longValue;
        }
        long xid = PortholeXidFromMetadata(metadata);
        NSLog(@"[WIN] %@ wid=%ld frame=(%d,%d %dx%d) title=%@ xid=%#lx", type, wid, x, y, w, h, title, xid);
        if (_cb.new_window) _cb.new_window(_cb.ctx, wid, x, y, w, h, isOR ? 1 : 0,
                                           title ? [title UTF8String] : NULL, menuParent, xid);
        // Tell the server the window is mapped so it starts sending draws.
        [self sendPacket:@[@"map-window", @(wid), @(x), @(y), @(w), @(h), @{}]];
    }
    else if ([type isEqualToString:@"window-metadata"]) {
        // ["window-metadata", wid, {changed keys}]: e.g. 1Password retitling its window on lock/unlock.
        if (p.count < 3) return;
        NSString *title = PortholeTitleFromMetadata(p[2]);
        if (title && _cb.window_title) _cb.window_title(_cb.ctx, [p[1] integerValue], [title UTF8String]);
    }
    else if ([type isEqualToString:@"raise-window"] || [type isEqualToString:@"window-raise"]) {
        if (p.count != 2 || ![p[1] isKindOfClass:[NSNumber class]]) return;
        long wid = [p[1] longValue];
        if (wid > 0 && ![_orWids containsObject:@(wid)] && _cb.window_raise)
            _cb.window_raise(_cb.ctx, wid);
    }
    else if (PortholeAppResize(type, p, &rWid, &rW, &rH)) {
        if (_cb.window_resized) _cb.window_resized(_cb.ctx, rWid, rW, rH);
    }
    else if ([type isEqualToString:@"new-tray"]) {
        // ["new-tray", wid, w, h, metadata]; icon pixels then arrive as `draw`
        // packets for this wid, and it goes away via `lost-window`.
        if (p.count < 4) return;
        long wid=[p[1] integerValue]; int w=[p[2] intValue], h=[p[3] intValue];
        NSLog(@"[TRAY] new-tray wid=%ld %dx%d", wid, w, h);
        // GTK can dock its initial 1x1 XEmbed window before allocating the icon.
        // The tray host chooses the slot: echoing that placeholder back races
        // GTK's initial allocation and pins subsequent app redraws to one pixel.
        // Request at least a normal 1x menu-bar slot; the app repaints into it.
        // This does not scale a captured raster, or reduce larger app icons.
        if (w < 16 || h < 16) {
            w = MAX(16, w); h = MAX(16, h);
            NSLog(@"[TRAY] allocating initial slot wid=%ld %dx%d", wid, w, h);
        }
        // Xpra parks the XEmbed corral at (-200,-200) until configured. XTest
        // cannot click off-screen, so even a window-relative tray click misses.
        // Place it on the virtual screen BEFORE exposing it to the shell.
        [self configureWid:wid w:w h:h];
        if (_cb.new_tray) _cb.new_tray(_cb.ctx, wid, w, h);
        // Do NOT map a tray: icon draws arrive automatically, and map-window
        // requires the client-geometry property that trays do not have.
        // configure-window, unlike map-window, explicitly supports trays.
    }
    else if ([type isEqualToString:@"draw"]) {
        // draw: [ "draw", wid, x, y, w, h, coding, pixels, seq, rowstride, opts ]
        if (p.count < 9) return;
        long wid=[p[1] integerValue]; int x=[p[2] intValue], y=[p[3] intValue], w=[p[4] intValue], h=[p[5] intValue];
        NSString *coding = [p[6] isKindOfClass:[NSString class]] ? (NSString *)p[6]
                            : [[[NSString alloc] initWithData:p[6] encoding:NSUTF8StringEncoding] autorelease];
        NSData *pixels = [p[7] isKindOfClass:[NSData class]] ? p[7] : nil;
        NSInteger seq=[p[8] integerValue];
        int stride = p.count>9 ? [p[9] intValue] : w*4;
        NSDictionary *opts = (p.count>10 && [p[10] isKindOfClass:[NSDictionary class]]) ? p[10] : nil;
        // rgb pixel data can itself be lz4-compressed (flagged by opts["lz4"] once
        // we advertise lz4); inflate it before handing raw pixels to the renderer.
        // The rowstride still describes the *uncompressed* pixels, so it is unchanged.
        if (pixels && [self wireDict:opts get:@"lz4"]) {
            pixels = [PortholeProtocol inflateLZ4:pixels];
            if (!pixels) NSLog(@"[DRAW] lz4 pixel inflate failed (%@ %dx%d)", coding, w, h);
        }
        if (getenv("PORTHOLE_WIRELOG"))
            NSLog(@"[DRAW] %@ %dx%d opts=%@ pixlen=%lu stride=%d", coding, w, h, opts, (unsigned long)pixels.length, stride);
        if (_cb.draw && pixels && [coding hasPrefix:@"rgb"]) {
            NSString *format = [self stringFromWire:[self wireDict:opts get:@"rgb_format"]];
            pixels = bgraDrawData(pixels, format, w, h, stride);
            if (pixels) {
                coding = @"rgb32";
                stride = w * 4;
            }
        }
        if (pixels && _cb.draw) _cb.draw(_cb.ctx, wid, x, y, w, h, [coding UTF8String], pixels.bytes, pixels.length, stride);
        [self sendPacket:@[@"damage-sequence", @(seq), @(wid), @(w), @(h), @0, @""]];
    }
    else if ([type isEqualToString:@"lost-window"]) {
        if (p.count < 2) return;
        long wid=[p[1] integerValue];
        NSLog(@"[LOST] wid=%ld", wid);
        [_orWids removeObject:@(wid)];
        if (_cb.lost_window) _cb.lost_window(_cb.ctx, wid);
    }
    // ---- clipboard ----
    // Remote copied: greedy tokens carry the text inline (index 3..7); else request it.
    else if ([type isEqualToString:@"clipboard-token"]) {
        if (p.count >= 8) {
            NSData *d = [self textDataFromWire:p[7] encoding:[p[6] description]];
            if (d && _cb.clipboard_set_text) _cb.clipboard_set_text(_cb.ctx, d.bytes, d.length);
        } else {
            [self sendPacket:@[@"clipboard-request", @(++_clipReqId), @"CLIPBOARD", @"UTF8_STRING"]];
        }
    }
    // Remote is pasting and wants our clipboard.
    else if ([type isEqualToString:@"clipboard-request"]) {
        if (p.count < 4) return;
        id reqid = p[1]; id sel = p[2]; NSString *target = [p[3] description];
        if ([target isEqualToString:@"TARGETS"]) {
            [self sendPacket:@[@"clipboard-contents", reqid, sel, @"ATOM", @32, @"atoms",
                               @[@"TARGETS", @"UTF8_STRING", @"STRING", @"TEXT"], @0]];
        } else {
            BOOL isText = [target isEqualToString:@"UTF8_STRING"] || [target isEqualToString:@"STRING"] ||
                          [target isEqualToString:@"TEXT"] || [target hasPrefix:@"text/plain"];
            if (isText) {
                // Remember the request; the shell answers via rds_provide_clipboard_text.
                [_pendingClipReqId release]; _pendingClipReqId = [reqid retain];
                [_pendingClipSel release];   _pendingClipSel = [sel retain];
                if (_cb.clipboard_wants_text) _cb.clipboard_wants_text(_cb.ctx);
                else [self provideClipboardText:nil];
            } else {
                [self sendPacket:@[@"clipboard-contents-none", reqid, sel]];
            }
        }
    }
    // Response to our request (remote -> local).
    else if ([type isEqualToString:@"clipboard-contents"]) {
        if (p.count >= 7) {
            NSData *d = [self textDataFromWire:p[6] encoding:[p[5] description]];
            if (d && _cb.clipboard_set_text) _cb.clipboard_set_text(_cb.ctx, d.bytes, d.length);
        }
    }
    else if ([type isEqualToString:@"clipboard-contents-none"]) { /* nothing to paste */ }
    // ---- open-url: a link activated in the app -> open it locally ----
    else if ([type isEqualToString:@"open-url"]) {
        // ["open-url", url, send_id]; send_id is unused by us.
        if (p.count < 2) return;
        NSString *url = [self stringFromWire:p[1]];
        NSLog(@"[OPEN-URL] %@", url);
        if (url.length && _cb.open_url) _cb.open_url(_cb.ctx, [url UTF8String]);
    }
    else if ([type isEqualToString:@"porthole-file-reveal"]) {
        if (!_cb.file_reveal || p.count != 3 || ![p[1] isKindOfClass:[NSNumber class]] ||
            (![p[1] isEqual:@0] && ![p[1] isEqual:@1]) || ![p[2] isKindOfClass:[NSArray class]]) return;
        NSArray *values = p[2];
        if (!values.count || values.count > 32) return;
        const char *paths[32];
        NSMutableArray *retained = [NSMutableArray arrayWithCapacity:values.count];
        NSUInteger bytes = 0;
        for (id value in values) {
            NSString *path = [self stringFromWire:value];
            if (!PortholeMacURLForLinuxPath(path)) return;
            bytes += [path lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
            if (bytes > 65536) return;
            paths[retained.count] = path.UTF8String;
            [retained addObject:path];
        }
        _cb.file_reveal(_cb.ctx, [p[1] boolValue], paths, values.count);
    }
    else if ([type isEqualToString:@"porthole-native-ui-request"]) {
        if (!_nativeUI || p.count != 2 || !_cb.native_ui) return;
        NSString *json = [self stringFromWire:p[1]];
        if (json && [json lengthOfBytesUsingEncoding:NSUTF8StringEncoding] <= 262144)
            _cb.native_ui(_cb.ctx, json.UTF8String);
    }
    else if ([type isEqualToString:@"porthole-native-ui-cancel"]) {
        if (!_nativeUI || p.count != 2 || !_cb.native_ui_cancel) return;
        NSString *token = [self stringFromWire:p[1]];
        if (token.length == 32) _cb.native_ui_cancel(_cb.ctx, token.UTF8String);
    }
    else if ([type isEqualToString:@"porthole-file-dialog"]) {
        if (!_fileDialogs || p.count!=2 || !_cb.file_dialog) return;
        NSString *json=[self stringFromWire:p[1]];
        NSData *data=[json dataUsingEncoding:NSUTF8StringEncoding];
        if (!data || data.length>262144) return;
        id request=[NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
        if (!PortholeValidateFileDialogRequest(request)) {
            NSString *token=[request isKindOfClass:[NSDictionary class]] ? request[@"id"] : nil;
            if([token isKindOfClass:[NSString class]] && token.length==32 && [token rangeOfCharacterFromSet:[[NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"] invertedSet]].location==NSNotFound) {
                NSData *failure=[NSJSONSerialization dataWithJSONObject:@{@"id":token,@"response":@2,@"results":@{}} options:0 error:NULL];
                NSString *response=[[[NSString alloc] initWithData:failure encoding:NSUTF8StringEncoding] autorelease];
                [self sendPacket:@[@"porthole-file-dialog-result",response]];
            }
            return;
        }
        _cb.file_dialog(_cb.ctx,json.UTF8String);
    }
    else if ([type isEqualToString:@"porthole-file-dialog-cancel"]) {
        if (!_fileDialogs || p.count!=2 || !_cb.file_dialog_cancel) return;
        NSString *token=[self stringFromWire:p[1]];
        if (token.length!=32 || [token rangeOfCharacterFromSet:[[NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"] invertedSet]].location!=NSNotFound) return;
        _cb.file_dialog_cancel(_cb.ctx,token.UTF8String);
    }
    // ---- notification: app posted a desktop notification -> show it locally ----
    else if ([type isEqualToString:@"notify_show"] || [type isEqualToString:@"notification-show"]) {
        // [type, dbus_id, nid, app_name, replaces_nid, app_icon, summary, body,
        //  expire_timeout, icon, actions, hints]
        uint32_t nid, replaces;
        if (p.count < 8 || !notificationID(p[2], &nid, NO) || !notificationID(p[4], &replaces, YES)) return;
        NSString *summary = [self stringFromWire:p[6]] ?: @"";
        NSString *body = [self stringFromWire:p[7]] ?: @"";
        BOOL hasDefault = p.count > 10 && [self hasNotificationAction:@"default" in:p[10]];
        NSLog(@"[NOTIFY] id=%u default-action=%d", nid, hasDefault);
        NSString *token = nil;
        if (_notificationReplies && p.count > 11 && [p[11] isKindOfClass:[NSDictionary class]] &&
            [self hasNotificationAction:@"inline-reply" in:p[10]]) {
            NSString *candidate = [self stringFromWire:[self wireDict:p[11] get:@"x-porthole-reply-token"]];
            if (PortholeReplyTokenValid(candidate)) token = candidate;
        }
        NSString *target = nil;
        if (p.count > 11 && [p[11] isKindOfClass:[NSDictionary class]]) {
            NSString *candidate = [self stringFromWire:[self wireDict:p[11] get:@"x-porthole-navigation-target"]];
            if (PortholeNavigationTargetValid(candidate)) target = candidate;
        }
        if (_cb.notify_rich) {
            NSMutableArray *actions=[NSMutableArray array];
            if (p.count>10 && [p[10] isKindOfClass:[NSArray class]] && [p[10] count]<=32) {
                for (id value in p[10]) { NSString *s=[self stringFromWire:value]; if (!s) { [actions removeAllObjects]; break; } [actions addObject:s]; }
            }
            NSData *json=[NSJSONSerialization dataWithJSONObject:actions options:0 error:NULL];
            NSString *encoded=[[[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding] autorelease];
            id image=p.count>11 && [p[11] isKindOfClass:[NSDictionary class]] ? [self wireDict:p[11] get:@"x-porthole-image"] : nil;
            if (![image isKindOfClass:[NSData class]] || [image length]>262144) image=nil;
            _cb.notify_rich(_cb.ctx,nid,replaces,hasDefault,summary.UTF8String,body.UTF8String,token.UTF8String,target.UTF8String,encoded.UTF8String,[image bytes],[image length]);
        } else if (_cb.notify) _cb.notify(_cb.ctx, nid, replaces, hasDefault, [summary UTF8String], [body UTF8String], [token UTF8String], [target UTF8String]);
    }
    else if ([type isEqualToString:@"notification-navigation-result"]) {
        if (p.count != 3) return;
        NSString *request = [self stringFromWire:p[1]], *status = [self stringFromWire:p[2]];
        if (!PortholeReplyTokenValid(request) || !PortholeNavigationStatusValid(status)) return;
        if (_cb.notification_navigation_result)
            _cb.notification_navigation_result(_cb.ctx, [request UTF8String], [status UTF8String]);
    }
    else if ([type isEqualToString:@"notification-reply-result"]) {
        uint32_t nid;
        if (p.count != 4 || !notificationID(p[1], &nid, NO)) return;
        NSString *token = [self stringFromWire:p[2]], *status = [self stringFromWire:p[3]];
        if (!PortholeReplyTokenValid(token) ||
            ![@[@"accepted", @"rejected", @"unknown", @"unsupported"] containsObject:status]) return;
        if (_cb.notify_reply_result) _cb.notify_reply_result(_cb.ctx, nid, [token UTF8String], [status UTF8String]);
    }
    else if ([type isEqualToString:@"notify_close"] || [type isEqualToString:@"notification-close"]) {
        uint32_t nid;
        if (p.count < 2 || !notificationID(p[1], &nid, NO)) return;
        NSLog(@"[NOTIFY-CLOSE] id=%u", nid);
        if (_cb.notify_close) _cb.notify_close(_cb.ctx, nid);
    }
    // ---- send-file: the app wants a file opened (or printed) locally ----
    else if ([type isEqualToString:@"send-file"]) {
        // ["send-file", basefilename, mimetype, printit, openit, filesize, cdata, options, send_id]
        if (p.count < 7) return;
        NSString *fname = [self stringFromWire:p[1]] ?: @"download";
        NSString *mime = [self stringFromWire:p[2]] ?: @"";
        BOOL printit = [p[3] boolValue];
        BOOL openit = [p[4] boolValue];
        NSDictionary *opts = (p.count > 7 && [p[7] isKindOfClass:[NSDictionary class]]) ? p[7] : nil;
        id printToken = [self wireDict:opts get:@"porthole-print-token"];
        id printRequest = [self wireDict:opts get:@"porthole-print-request"];
        if (printToken || printRequest) {
            NSString *token = [self stringFromWire:printToken];
            NSString *requestID = [self stringFromWire:printRequest];
            NSData *pdf = [p[6] isKindOfClass:[NSData class]] ? p[6] : nil;
            if (requestID.length != 32) return;
            BOOL accepted = _nativePrinting && _cb.prepared_print && !printit && !openit &&
                [mime isEqual:@"application/pdf"] && token.length == 32 && [p[5] isKindOfClass:[NSNumber class]] &&
                pdf.length && pdf.length == [p[5] unsignedLongLongValue] &&
                !opts[@"file-chunk-id"] && _cb.prepared_print(_cb.ctx, token.UTF8String, pdf.bytes, pdf.length);
            [self sendPacket:@[@"porthole-print-result", requestID, accepted ? @"accepted" : @"cancelled"]];
            return;
        }
        // We advertised no chunk support, so the whole file should be inline. If a
        // chunked transfer arrives anyway we can't assemble it -- drop cleanly.
        if (opts[@"file-chunk-id"]) { NSLog(@"[SEND-FILE] chunked transfer unsupported, dropping %@", fname); return; }
        NSData *data = [p[6] isKindOfClass:[NSData class]] ? p[6] : nil;
        NSLog(@"[SEND-FILE] %@ mime=%@ print=%d open=%d bytes=%lu", fname, mime, printit, openit, (unsigned long)data.length);
        if (!data.length) return;
        // Print takes precedence: the print control command sets both flags.
        if (printit && _cb.print_file)
            _cb.print_file(_cb.ctx, [fname UTF8String], [mime UTF8String], data.bytes, data.length);
        else if (openit && _cb.open_file)
            _cb.open_file(_cb.ctx, [fname UTF8String], [mime UTF8String], data.bytes, data.length);
    }
    // ---- cursor: the app's pointer shape changed ----
    else if ([type isEqualToString:@"cursor"]) {
        // ["cursor", ""] (len<=2) = revert to the default cursor; otherwise
        // ["cursor", encoding, x, y, w, h, xhot, yhot, serial, pixels, name, ...].
        if (p.count <= 2) {
            if (_cb.reset_cursor) _cb.reset_cursor(_cb.ctx);
        } else if (p.count >= 10) {
            NSString *enc = [self stringFromWire:p[1]] ?: @"";
            if ([enc hasPrefix:@"default:"]) enc = [enc substringFromIndex:8];  // default-cursor def
            int w = [p[4] intValue], h = [p[5] intValue];
            int xhot = [p[6] intValue], yhot = [p[7] intValue];
            NSData *pix = [p[9] isKindOfClass:[NSData class]] ? p[9] : nil;
            NSUInteger need = (NSUInteger)(w * h * 4);
            // "raw" cursor pixels arrive lz4-compressed INLINE (a Compressed item,
            // not a frame-level chunk, so the transport didn't inflate them);
            // inflate here if they don't already match the raw BGRA size.
            if (pix && pix.length != need) {
                NSData *raw = [PortholeProtocol inflateLZ4:pix];
                if (raw) pix = raw;
            }
            if (getenv("PORTHOLE_WIRELOG"))
                NSLog(@"[CURSOR] enc=%@ %dx%d hot=(%d,%d) pixlen=%lu need=%lu", enc, w, h, xhot, yhot,
                      (unsigned long)pix.length, (unsigned long)need);
            if ([enc isEqualToString:@"raw"] && w > 0 && h > 0 && pix.length >= need) {
                if (_cb.set_cursor) _cb.set_cursor(_cb.ctx, w, h, xhot, yhot, pix.bytes, pix.length);
            } else if (_cb.reset_cursor) {
                _cb.reset_cursor(_cb.ctx);   // empty/png -> fall back to the default
            }
        }
    }
    else if ([type isEqualToString:@"sound-data"] || [type isEqualToString:@"audio-data"]) {
        // ["sound-data", codec, data, metadata]. One chunk of the forwarded audio
        // stream -> hand it to the shell to decode + play. The server names it
        // "sound-data" under its BACKWARDS_COMPATIBLE default and "audio-data"
        // otherwise; accept both so we don't depend on that server flag.
        NSString *codec = [self stringFromWire:(p.count>1?p[1]:nil)] ?: @"";
        NSData *d = (p.count>2 && [p[2] isKindOfClass:[NSData class]]) ? p[2] : nil;
        if (getenv("PORTHOLE_WIRELOG")) NSLog(@"[SOUND] %@ %lu bytes", codec, (unsigned long)d.length);
        if (d.length && _cb.audio_out) _cb.audio_out(_cb.ctx, [codec UTF8String], d.bytes, d.length);
    }
    else if ([type isEqualToString:@"sound-control"] || [type isEqualToString:@"audio-control"]) {
        // ["sound-control", command, ...]; a stop means the stream ended -> flush.
        NSString *cmd = [self stringFromWire:(p.count>1?p[1]:nil)] ?: @"";
        if ([cmd isEqualToString:@"stop"] && _cb.audio_out) _cb.audio_out(_cb.ctx, "", NULL, 0);
    }
    else if ([type isEqualToString:@"ping"]) { [self sendPacket:@[@"ping_echo", p.count>1?p[1]:@0, @0, @0, @0]]; }
}

- (void)transport:(PortholeTransport *)t didFailWithError:(NSString *)msg {
    (void)t;
    NSLog(@"transport error: %@", msg);
    // A transport failure means the session is over (no reconnect). Tell the shell once
    // -- EOF can arrive as both a zero-length read and an end-of-stream event, and a
    // teardown may surface several errors -- so it can end cleanly instead of hanging on
    // as a zombie with a dead connection.
    if (_disconnected) return;
    _disconnected = YES;
    if (_cb.disconnected) _cb.disconnected(_cb.ctx);
}

// ---- operations: input ----
// Coordinates are WINDOW-RELATIVE (view-local). The server reads a 2-element pos
// as absolute root coords, but a 4-element pos [ax,ay,rx,ry] as "window geometry
// origin + (rx,ry)". We send the relative coords in BOTH slots so the server adds
// them to the window's LIVE position -- correct wherever the window sits on the
// virtual display (a 2-element form only worked while the window was at 0,0).
- (void)navigateRequest:(NSString *)request target:(NSString *)target {
    if (!PortholeReplyTokenValid(request) || !PortholeNavigationTargetValid(target) ||
        [_navigationRequests containsObject:request]) return;
    [_navigationRequests addObject:request];
    if (!_notificationNavigation || _disconnected) {
        if (_cb.notification_navigation_result)
            _cb.notification_navigation_result(_cb.ctx, [request UTF8String], _disconnected ? "unavailable" : "unsupported");
        return;
    }
    [self sendPacket:@[@"notification-navigate", request, target]];
}

- (void)replyID:(uint32_t)nid token:(NSString *)token text:(NSString *)text {
    if (!nid || !PortholeReplyTokenValid(token) || !PortholeReplyTextValid(text) ||
        [_submittedReplyTokens containsObject:token]) return;
    [_submittedReplyTokens addObject:token];
    if (!_notificationReplies || _disconnected) {
        if (_cb.notify_reply_result) _cb.notify_reply_result(_cb.ctx, nid, [token UTF8String],
            _disconnected ? "unknown" : "unsupported");
        return;
    }
    [self sendPacket:@[@"notification-reply", @(nid), token, text]];
}

- (void)pointerMoveWid:(long)wid x:(int)x y:(int)y {
    [self sendPacket:@[@"pointer-position", @(wid), @[@(x), @(y), @(x), @(y)], @[], @{}]];
}
- (void)buttonWid:(long)wid button:(int)b pressed:(int)pressed x:(int)x y:(int)y {
    [self sendPacket:@[@"button-action", @(wid), @(b), @(pressed?YES:NO), @[@(x), @(y), @(x), @(y)], @[]]];
}
- (void)keyWid:(long)wid keysym:(NSString *)ks keyval:(uint32_t)kv text:(NSString *)txt
     modifiers:(NSArray *)mods pressed:(int)pressed {
    if (!ks.length) return;
    // Native keycode for this keysym (0 if we don't map it -> server falls back to
    // keysym translation). Sending it lets the server inject directly, which
    // survives rollover.
    NSNumber *keycode = _keysymToKeycode[ks] ?: @0;
    if (getenv("PORTHOLE_KEYLOG"))
        NSLog(@"[KEY] %@ %@ kc=%@ mods=%@ kv=%u", pressed?@"v":@"^", ks, keycode, mods ?: @[], kv);
    [self enqueueKey:@[@"key-action", @(wid), ks, @(pressed?YES:NO),
                       mods ?: @[], @(kv), txt ?: @"", keycode, @0]];
}

// Serialize key-actions and drain them at a fixed minimum interval so the
// keymap-less server has time to apply each before the next arrives.
- (void)enqueueKey:(NSArray *)pkt {
    if (_keyIntervalMs <= 0) { [self sendPacket:pkt]; return; }   // no pacing: natural timing
    [_keyQueue addObject:pkt];
    if (!_keyDraining) { _keyDraining = YES; [self drainKeyQueue]; }
}
- (void)drainKeyQueue {
    if (_keyQueue.count == 0) { _keyDraining = NO; return; }
    NSArray *pkt = [[_keyQueue objectAtIndex:0] retain];
    [_keyQueue removeObjectAtIndex:0];
    [self sendPacket:pkt];
    [pkt release];
    [self performSelector:@selector(drainKeyQueue) withObject:nil
               afterDelay:_keyIntervalMs/1000.0 inModes:@[NSRunLoopCommonModes]];
}

// ---- operations: focus coordination ----
// Xpra keeps a focused toplevel; an unfocused toplevel dismisses its popups. So
// establishing focus on our windows keeps popups alive; dropping focus dismisses
// them. focus(0) alone does not move X focus, so if a popup is open when we lose
// focus we also send Escape to the parent to dismiss it.
- (void)focusGained:(long)wid {
    [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(sendLostFocus) object:nil];
    if (getenv("PORTHOLE_KEYLOG")) NSLog(@"[FOCUS] gained wid=%ld (was %ld)", wid, (long)_focusedWid);
    if (_focusedWid != wid) { _focusedWid = wid; [self sendPacket:@[@"focus", @(wid), @[]]]; }
}
- (void)closeWindow:(long)wid { [self sendPacket:@[@"close-window", @(wid)]]; }
- (void)focusLost:(long)wid {
    (void)wid;
    [self performSelector:@selector(sendLostFocus) withObject:nil afterDelay:0.05
                  inModes:@[NSRunLoopCommonModes]];
}
- (void)sendLostFocus {
    NSInteger prev = _focusedWid;
    if (getenv("PORTHOLE_KEYLOG")) NSLog(@"[FOCUS] LOST -> focus 0 (was %ld, popups=%lu)", (long)prev, (unsigned long)_orWids.count);
    _focusedWid = 0;
    if (_orWids.count > 0 && prev) {
        [self sendPacket:@[@"key-action", @(prev), @"Escape", @YES, @[], @0xff1b, @"", @0, @0]];
        [self sendPacket:@[@"key-action", @(prev), @"Escape", @NO,  @[], @0xff1b, @"", @0, @0]];
    }
    [self sendPacket:@[@"focus", @0, @[]]];
}

// ---- operations: geometry ----
- (void)configureWid:(long)wid w:(int)w h:(int)h {
    [self sendPacket:@[@"configure-window", @(wid), @0, @0, @(w), @(h), @{}]];
}
// ---- operations: clipboard ----
- (void)clipboardChanged {
    // Claim the remote clipboard and advertise our text targets so a remote
    // paste can request them.
    [self sendPacket:@[@"clipboard-token", @"CLIPBOARD",
                       @[@"UTF8_STRING", @"STRING", @"TEXT", @"text/plain;charset=utf-8", @"text/plain", @"TARGETS"]]];
}
- (void)provideClipboardText:(NSData *)utf8 {
    if (!_pendingClipReqId) return;
    if (utf8.length) {
        [self sendPacket:@[@"clipboard-contents", _pendingClipReqId, _pendingClipSel,
                           @"UTF8_STRING", @8, @"bytes", utf8, @0]];
    } else {
        [self sendPacket:@[@"clipboard-contents-none", _pendingClipReqId, _pendingClipSel]];
    }
    [_pendingClipReqId release]; _pendingClipReqId = nil;
    [_pendingClipSel release];   _pendingClipSel = nil;
}

@end

// ============================================================================
// remote_display C interface -- the Xpra backend. rds_session is an PortholeClient.
// ============================================================================
rds_session *rds_xpra_create(const char *socket_path, const rds_callbacks *cb) {
    PortholeClient *c = [[PortholeClient alloc]
        initWithSocketPath:[NSString stringWithUTF8String:socket_path] callbacks:cb];
    return (rds_session *)c;
}
void rds_start(rds_session *s)   { [(PortholeClient *)s start]; }
void rds_destroy(rds_session *s) { [(PortholeClient *)s release]; }

void rds_pointer_move(rds_session *s, long wid, int x, int y) {
    [(PortholeClient *)s pointerMoveWid:wid x:x y:y];
}
void rds_button(rds_session *s, long wid, int button, int pressed, int x, int y) {
    [(PortholeClient *)s buttonWid:wid button:button pressed:pressed x:x y:y];
}
void rds_key(rds_session *s, long wid, const char *keysym, uint32_t keyval,
             const char *text, const char *const *modifiers, size_t modifier_count, int pressed) {
    NSMutableArray *mods = [NSMutableArray arrayWithCapacity:modifier_count];
    for (size_t i = 0; i < modifier_count; i++)
        [mods addObject:[NSString stringWithUTF8String:modifiers[i]]];
    [(PortholeClient *)s keyWid:wid
                      keysym:(keysym ? [NSString stringWithUTF8String:keysym] : @"")
                      keyval:keyval
                        text:(text ? [NSString stringWithUTF8String:text] : @"")
                   modifiers:mods
                     pressed:pressed];
}
void rds_window_focus_gained(rds_session *s, long wid) { [(PortholeClient *)s focusGained:wid]; }
void rds_window_focus_lost(rds_session *s, long wid)   { [(PortholeClient *)s focusLost:wid]; }
void rds_window_close(rds_session *s, long wid)        { [(PortholeClient *)s closeWindow:wid]; }
void rds_configure_window(rds_session *s, long wid, int w, int h) {
    [(PortholeClient *)s configureWid:wid w:w h:h];
}
void rds_clipboard_changed(rds_session *s) { [(PortholeClient *)s clipboardChanged]; }
void rds_provide_clipboard_text(rds_session *s, const char *utf8, size_t len) {
    NSData *d = (utf8 && len) ? [NSData dataWithBytes:utf8 length:len] : nil;
    [(PortholeClient *)s provideClipboardText:d];
}

void rds_notification_action(rds_session *s, uint32_t nid, const char *action) {
    if (!nid || !action || !*action) return;
    NSLog(@"[NOTIFY-ACTION] id=%u", nid);
    [(PortholeClient *)s sendPacket:@[@"notification-action", @(nid), [NSString stringWithUTF8String:action]]];
}

void rds_notification_close(rds_session *s, uint32_t nid, uint32_t reason) {
    if (!nid || reason < 1 || reason > 4) return;
    [(PortholeClient *)s sendPacket:@[@"notification-close", @(nid), @(reason), @"dismissed"]];
}

void rds_notification_reply(rds_session *s, uint32_t nid, const char *token, const char *text) {
    if (!s || !token || !text) return;
    [(PortholeClient *)s replyID:nid token:[NSString stringWithUTF8String:token]
                           text:[NSString stringWithUTF8String:text]];
}

void rds_notification_navigate(rds_session *s, const char *request, const char *target) {
    if (!s || !request || !target) return;
    [(PortholeClient *)s navigateRequest:[NSString stringWithUTF8String:request]
                                target:[NSString stringWithUTF8String:target]];
}

void rds_native_ui_presented(rds_session *s, const char *request_id) {
    if (s && request_id)
        [(PortholeClient *)s sendPacket:@[@"porthole-native-ui-presented", [NSString stringWithUTF8String:request_id]]];
}

void rds_native_ui_result(rds_session *s, const char *response_json) {
    if (s && response_json)
        [(PortholeClient *)s sendPacket:@[@"porthole-native-ui-result", [NSString stringWithUTF8String:response_json]]];
}

void rds_file_dialog_result(rds_session *s, const char *response_json) {
    if (!s || !response_json) return;
    NSString *json=[NSString stringWithUTF8String:response_json];
    if (!json || [json lengthOfBytesUsingEncoding:NSUTF8StringEncoding]>262144) return;
    [(PortholeClient *)s sendPacket:@[@"porthole-file-dialog-result",json]];
}
