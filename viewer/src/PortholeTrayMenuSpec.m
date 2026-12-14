#import "PortholeTrayMenuSpec.h"

@implementation PortholeTrayMenuItem
- (instancetype)initWithEntry:(NSDictionary *)e separator:(BOOL)separator {
    if ((self = [super init])) {
        _separator = separator;
        if (!separator) {
            _title = [e[@"title"] copy];
            _send = [e[@"send"] copy];
            id label = e[@"shortcutLabel"], when = e[@"enabledWhen"], popup = e[@"popup"];
            _shortcutLabel = [label isKindOfClass:[NSString class]] && [label length] ? [label copy] : nil;
            _enabledWhen = [when isKindOfClass:[NSString class]] && [when length] ? [when copy] : nil;
            _popup = [popup isKindOfClass:[NSNumber class]] && [popup boolValue];
        }
    }
    return self;
}
- (void)dealloc { [_title release]; [_shortcutLabel release]; [_send release]; [_enabledWhen release]; [super dealloc]; }
@end

NSArray *PortholeTrayMenuItemsFromManifest(id manifest) {
    NSMutableArray *out = [NSMutableArray array];
    id entries = [manifest isKindOfClass:[NSDictionary class]] ? manifest[@"trayMenu"] : nil;
    if (![entries isKindOfClass:[NSArray class]]) return out;
    for (id e in entries) {
        if (![e isKindOfClass:[NSDictionary class]]) continue;
        BOOL separator = [e[@"separator"] isKindOfClass:[NSNumber class]] && [e[@"separator"] boolValue];
        if (!separator) {
            id title = e[@"title"], send = e[@"send"];
            if (![title isKindOfClass:[NSString class]] || ![title length]) continue;
            if (![send isKindOfClass:[NSString class]] || ![send length]) continue;
        }
        PortholeTrayMenuItem *item = [[PortholeTrayMenuItem alloc] initWithEntry:e separator:separator];
        [out addObject:item];
        [item release];
    }
    return out;
}
