#import <Cocoa/Cocoa.h>
#import "PortholeFileDialogs.h"
#define CHECK(x) do { if (!(x)) { fprintf(stderr,"FAIL %d: %s\n",__LINE__,#x); return 1; } } while(0)
@interface FakePresenter : NSObject <PortholeFileDialogPresenting> { @public NSInteger starts, cancels; void (^reply)(NSUInteger,NSDictionary *); }
@end
@implementation FakePresenter
- (void)beginRequest:(NSDictionary *)request parent:(NSWindow *)parent completion:(void (^)(NSUInteger,NSDictionary *))completion { starts++; [reply release]; reply=[completion copy]; }
- (void)cancel { cancels++; }
- (void)dealloc { [reply release]; [super dealloc]; }
@end
@interface Sink : NSObject <PortholeFileDialogsDelegate> { @public NSMutableArray *results; }
@end
@implementation Sink
- (id)init { if ((self=[super init])) results=[NSMutableArray new]; return self; }
- (NSWindow *)fileDialogs:(PortholeFileDialogs *)dialogs parentForRequest:(NSDictionary *)request { return nil; }
- (void)fileDialogs:(PortholeFileDialogs *)dialogs completed:(NSDictionary *)result { [results addObject:result]; }
- (void)dealloc { [results release]; [super dealloc]; }
@end
static NSDictionary *request(NSString *token) { return @{ @"id":token,@"operation":@"OpenFile",@"parent":@"",@"title":@"Open",@"options":@{} }; }
int main(void) { @autoreleasepool {
 FakePresenter *panel=[FakePresenter new]; Sink *sink=[Sink new];
 PortholeFileDialogs *dialogs=[[PortholeFileDialogs alloc] initWithPresenter:panel]; dialogs.delegate=sink;
 NSString *a=@"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", *b=@"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
 [dialogs enqueue:request(a)]; [dialogs enqueue:request(b)]; CHECK(panel->starts==1);
 [dialogs enqueue:request(a)]; CHECK(panel->starts==1);
 void (^late)(NSUInteger,NSDictionary *)=[panel->reply copy];
 [dialogs cancel:a]; CHECK(panel->cancels==1); CHECK(sink->results.count==1); CHECK([sink->results[0][@"response"] isEqual:@1]); CHECK(panel->starts==2);
 late(0,@{@"uris":@[@"file:///Mac/private/tmp/stale"]}); [late release]; CHECK(sink->results.count==1);
 panel->reply(0,@{@"uris":@[@"file:///Mac/private/tmp/chosen"]}); CHECK(sink->results.count==2);
 CHECK([sink->results[1][@"id"] isEqual:b]);
 [dialogs enqueue:request(a)]; CHECK(panel->starts==2); // completed IDs stay tombstoned for session
 [dialogs enqueue:request(@"cccccccccccccccccccccccccccccccc")]; [dialogs stop]; CHECK(panel->cancels==2); CHECK(sink->results.count==3);
 [dialogs enqueue:request(@"dddddddddddddddddddddddddddddddd")]; CHECK(panel->starts==3);
 [dialogs release];
 dialogs=[[PortholeFileDialogs alloc] initWithPresenter:panel]; dialogs.delegate=sink;
 NSMutableDictionary *parented=[[request(@"eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee") mutableCopy] autorelease]; parented[@"parent_wid"]=@42;
 [dialogs enqueue:parented]; [dialogs cancelParentWid:42]; CHECK(panel->cancels==3); CHECK(sink->results.count==4);
 void (^afterDeath)(NSUInteger,NSDictionary *)=[panel->reply copy];
 [dialogs release]; afterDeath(0,@{}); [afterDeath release]; CHECK(sink->results.count==4);
 dialogs=[[PortholeFileDialogs alloc] initWithPresenter:panel]; dialogs.delegate=sink;
 NSInteger initial=panel->starts;
 for(NSUInteger i=0;i<4100;i++) {
  [dialogs enqueue:request([NSString stringWithFormat:@"%032lx",(unsigned long)i])];
  CHECK(panel->starts==initial+(NSInteger)i+1);panel->reply(1,@{});
 }
 [dialogs release];
 [panel release]; [sink release]; puts("file-dialog lifecycle tests passed");
} return 0; }
