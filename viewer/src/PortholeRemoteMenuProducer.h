#import <Foundation/Foundation.h>
#import "PortholeMenuProducer.h"

// Speaks the newline-JSON menu wire over an AF_UNIX socket. Reads on a background
// thread; delivers to the delegate on the main thread.
@interface PortholeRemoteMenuProducer : NSObject <PortholeMenuProducer>
@property(assign, nonatomic) id<PortholeMenuProducerDelegate> delegate;
@property(assign, nonatomic) BOOL allowsGuestMacKeymap;
@property(readonly, nonatomic) BOOL guestMacKeymapActive;
// Whether that keymap also does Mac text editing (Command-Left, Option-Delete). A guest says
// macTextEditing:false when it takes Command chords but edits text the Linux way.
@property(readonly, nonatomic) BOOL guestMacTextEditingActive;
// Production: connect to a Unix socket path.
- (id)initWithSocketPath:(NSString *)path;
// Test seam: use an already-connected fd (e.g. one end of socketpair()).
- (id)initWithFileDescriptor:(int)fd;
// Returns YES when the live producer advertised the action and the request was sent.
- (BOOL)invokeAppAction:(NSString *)action;
@end
