#import <Cocoa/Cocoa.h>
#import "PortholeRemoteMenuProducer.h"
#import "PortholeMenuModel.h"
#include <sys/socket.h>
#include <unistd.h>
#include <assert.h>

@interface WireDelegate : NSObject <PortholeMenuProducerDelegate>
@property(retain) NSArray *snapshot;
@property(retain) NSArray *delta;
@property(assign) BOOL ended;
@end
@implementation WireDelegate
- (void)producer:(id)p didSnapshot:(NSArray *)n { self.snapshot = n; }
- (void)producer:(id)p didDelta:(NSArray *)c { self.delta = c; }
- (void)producer:(id)p didPopulate:(NSInteger)i children:(NSArray *)c {}
- (void)producerDidEnd:(id)p { _ended = YES; }
- (void)dealloc { [_snapshot release]; [_delta release]; [super dealloc]; }
@end

// Pump the main run loop until `cond` or timeout (deltas arrive via main queue).
static void pump(BOOL (^cond)(void)) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:2.0];
    while (!cond() && [deadline timeIntervalSinceNow] > 0)
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                                 beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.02]];
}

static void writeLine(int fd, NSString *s) {
    NSData *d = [[s stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
    write(fd, d.bytes, d.length);
}

int main(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        int sv[2];
        assert(socketpair(AF_UNIX, SOCK_STREAM, 0, sv) == 0);
        // sv[0] = producer (test) side; sv[1] = client side.
        PortholeRemoteMenuProducer *rp = [[[PortholeRemoteMenuProducer alloc]
            initWithFileDescriptor:sv[1]] autorelease];
        WireDelegate *del = [[[WireDelegate alloc] init] autorelease];
        rp.delegate = del;
        rp.allowsGuestMacKeymap = YES;
        [rp start];

        // Client should send hello first.
        char buf[256]; ssize_t n = read(sv[0], buf, sizeof(buf)-1);
        assert(n > 0); buf[n] = 0;
        assert(strstr(buf, "\"hello\"") && strstr(buf, "\"backingPopups\":true"));
        assert(strstr(buf, "\"refreshableMenus\":true"));
        assert(strstr(buf, "\"guestMacKeymap\":true"));
        writeLine(sv[0], @"{\"t\":\"keyboard\",\"macKeymap\":true}");

        assert(![rp invokeAppAction:@"about"]);
        writeLine(sv[0], @"{\"t\":\"actions\",\"actions\":[\"about\"]}");
        pump(^BOOL{ return [rp invokeAppAction:@"about"]; });
        n = recv(sv[0], buf, sizeof(buf)-1, MSG_DONTWAIT); assert(n > 0); buf[n] = 0;
        assert(strstr(buf, "\"action\"") && strstr(buf, "\"about\""));
        assert(![rp invokeAppAction:@"unadvertised"]);

        // Producer sends a menu snapshot.
        writeLine(sv[0], @"{\"t\":\"menu\",\"revision\":7,\"root\":[{\"id\":1,\"role\":\"submenu\","
                          "\"label\":\"File\",\"children\":[{\"id\":2,\"role\":\"item\","
                          "\"label\":\"Save\",\"enabled\":true}]}]}");
        pump(^BOOL{ return del.snapshot != nil; });
        assert(del.snapshot.count == 1);
        assert([[del.snapshot[0] label] isEqualToString:@"File"]);
        assert(!rp.guestMacKeymapActive);

        n = read(sv[0], buf, sizeof(buf)-1); assert(n > 0); buf[n] = 0;
        assert(strstr(buf, "\"presented\"") && strstr(buf, "\"revision\":7"));

        writeLine(sv[0], @"{\"t\":\"keyboard\",\"macKeymap\":true}");
        pump(^BOOL{ return rp.guestMacKeymapActive; });
        assert(rp.guestMacKeymapActive && rp.guestMacTextEditingActive);   // unsaid: the keymap's own
        writeLine(sv[0], @"{\"t\":\"keyboard\",\"macKeymap\":true,\"macTextEditing\":false}");
        pump(^BOOL{ return !rp.guestMacTextEditingActive; });
        assert(rp.guestMacKeymapActive && !rp.guestMacTextEditingActive);
        writeLine(sv[0], @"{\"t\":\"keyboard\",\"macKeymap\":false}");
        pump(^BOOL{ return !rp.guestMacKeymapActive; });
        assert(!rp.guestMacKeymapActive);

        // Producer sends a delta.
        writeLine(sv[0], @"{\"t\":\"delta\",\"changes\":[{\"id\":2,\"enabled\":false}]}");
        pump(^BOOL{ return del.delta != nil; });
        assert(del.delta.count == 1);

        // Client invoke -> a line the producer can read.
        [rp invokeNode:2];
        n = read(sv[0], buf, sizeof(buf)-1); assert(n > 0); buf[n] = 0;
        assert(strstr(buf, "\"invoke\"") && strstr(buf, "\"id\":2") && strstr(buf, "\"revision\":7"));

        [rp openNode:2 backingPopupRoot:1];
        n = read(sv[0], buf, sizeof(buf)-1); assert(n > 0); buf[n] = 0;
        assert(strstr(buf, "\"open\"") && strstr(buf, "\"popupRoot\":1"));

        [rp closeBackingPopup];
        n = read(sv[0], buf, sizeof(buf)-1); assert(n > 0); buf[n] = 0;
        assert(strstr(buf, "\"close-popup\""));

        writeLine(sv[0], @"{\"t\":\"keyboard\",\"macKeymap\":true}");
        pump(^BOOL{ return rp.guestMacKeymapActive; });
        assert(rp.guestMacKeymapActive);
        // EOF -> producerDidEnd and disables Meta forwarding.
        close(sv[0]);
        pump(^BOOL{ return del.ended; });
        assert(del.ended && !rp.guestMacKeymapActive);
        assert(![rp invokeAppAction:@"about"]);

        // An AT-SPI producer can send bye on a startup timeout without closing
        // its end. Retire that socket before attempting another connection.
        int pending[2];
        assert(socketpair(AF_UNIX, SOCK_STREAM, 0, pending) == 0);
        PortholeRemoteMenuProducer *waiting = [[[PortholeRemoteMenuProducer alloc]
            initWithFileDescriptor:pending[1]] autorelease];
        WireDelegate *waitingDelegate = [[[WireDelegate alloc] init] autorelease];
        waiting.delegate = waitingDelegate;
        [waiting start];
        assert(read(pending[0], buf, sizeof(buf)) > 0);
        writeLine(pending[0], @"{\"t\":\"bye\"}");
        pump(^BOOL{ return waitingDelegate.ended; });
        assert(waitingDelegate.ended);
        assert(recv(pending[0], buf, sizeof(buf), MSG_DONTWAIT) == 0);
        close(pending[0]);

        // The AT-SPI producer sends no revisions; its keymap report counts after its first menu.
        int plain[2];
        assert(socketpair(AF_UNIX, SOCK_STREAM, 0, plain) == 0);
        PortholeRemoteMenuProducer *atspi = [[[PortholeRemoteMenuProducer alloc]
            initWithFileDescriptor:plain[1]] autorelease];
        WireDelegate *atspiDelegate = [[[WireDelegate alloc] init] autorelease];
        atspi.delegate = atspiDelegate;
        atspi.allowsGuestMacKeymap = YES;
        [atspi start];
        assert(read(plain[0], buf, sizeof(buf)) > 0);
        writeLine(plain[0], @"{\"t\":\"keyboard\",\"macKeymap\":true,\"macTextEditing\":false}");
        writeLine(plain[0], @"{\"t\":\"menu\",\"root\":[{\"id\":1,\"role\":\"submenu\",\"label\":\"File\"}]}");
        pump(^BOOL{ return atspiDelegate.snapshot != nil; });
        assert(!atspi.guestMacKeymapActive);
        writeLine(plain[0], @"{\"t\":\"keyboard\",\"macKeymap\":true,\"macTextEditing\":false}");
        pump(^BOOL{ return atspi.guestMacKeymapActive; });
        assert(atspi.guestMacKeymapActive && !atspi.guestMacTextEditingActive);
        close(plain[0]);
        pump(^BOOL{ return atspiDelegate.ended; });
        assert(!atspi.guestMacKeymapActive);

        printf("test_menu_wire: OK\n");
    }
    return 0;
}
