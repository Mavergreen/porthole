#import "PortholeFileDialogs.h"
#import "PortholeFileDialogRequest.h"
@interface PortholeFileDialogGate : NSObject
@property(assign,nonatomic) PortholeFileDialogs *owner;
@end
@implementation PortholeFileDialogGate
@end
@interface PortholeFileDialogs () {
 id<PortholeFileDialogPresenting> _presenter;
 NSMutableArray *_queue;
 NSMutableSet *_seen;
 NSMutableArray *_seenOrder;
 NSDictionary *_active;
 PortholeFileDialogGate *_gate;
 BOOL _stopped;
}
- (void)pump;
- (void)finish:(NSString *)token response:(NSUInteger)response results:(NSDictionary *)results;
@end
@implementation PortholeFileDialogs
- (id)initWithPresenter:(id<PortholeFileDialogPresenting>)presenter {
 if ((self=[super init])) { _presenter=[presenter retain]; _queue=[NSMutableArray new]; _seen=[NSMutableSet new]; _seenOrder=[NSMutableArray new]; _gate=[PortholeFileDialogGate new]; _gate.owner=self; }
 return self;
}
- (void)enqueue:(NSDictionary *)request {
 if (_stopped || !PortholeValidateFileDialogRequest(request)) return;
 NSString *token=request[@"id"];
 if ([_seen containsObject:token]) return;
 if (_queue.count>=32) {
  [_delegate fileDialogs:self completed:@{@"id":token,@"response":@2,@"results":@{}}]; return;
 }
 [_seen addObject:token]; [_seenOrder addObject:token]; [_queue addObject:request];
 // Keep recent replay tombstones bounded without imposing a lifetime quota.
 NSMutableSet *pending=[NSMutableSet set];
 if(_active) [pending addObject:_active[@"id"]];
 for(NSDictionary *queued in _queue) [pending addObject:queued[@"id"]];
 for(NSString *old in [[_seenOrder copy] autorelease]) {
  if(_seenOrder.count<=4096) break;
  if(![pending containsObject:old]) { [_seen removeObject:old]; [_seenOrder removeObject:old]; }
 }
 [self pump];
}
- (void)pump {
 if (_stopped || _active || !_queue.count) return;
 _active=[_queue[0] retain]; [_queue removeObjectAtIndex:0];
 NSString *token=_active[@"id"]; PortholeFileDialogGate *gate=_gate;
 NSWindow *parent = [_delegate fileDialogs:self parentForRequest:_active];
 if ([_delegate respondsToSelector:@selector(fileDialogs:canPresentWithParent:)] &&
     ![_delegate fileDialogs:self canPresentWithParent:parent]) {
  [self finish:token response:1 results:nil];
  return;
 }
 [_presenter beginRequest:_active parent:parent completion:^(NSUInteger response,NSDictionary *results) {
  [gate.owner finish:token response:response results:results];
 }];
}
- (void)finish:(NSString *)token response:(NSUInteger)response results:(NSDictionary *)results {
 if (!_active || ![_active[@"id"] isEqual:token]) return;
 [_active release]; _active=nil;
 [_delegate fileDialogs:self completed:@{@"id":token,@"response":@(response<=2?response:2),@"results":response==0 ? (results?:@{}) : @{}}];
 [self pump];
}
- (void)cancel:(NSString *)token {
 if ([_active[@"id"] isEqual:token]) {
  // Remove authority before canceling AppKit; its completion may be synchronous.
  NSDictionary *request=[_active autorelease]; _active=nil; [_presenter cancel];
  [_delegate fileDialogs:self completed:@{@"id":request[@"id"],@"response":@1,@"results":@{}}];
  [self pump]; return;
 }
 for (NSDictionary *request in [[_queue copy] autorelease]) if ([request[@"id"] isEqual:token]) {
  [_queue removeObjectIdenticalTo:request];
  [_delegate fileDialogs:self completed:@{@"id":token,@"response":@1,@"results":@{}}]; return;
 }
}
- (BOOL)blocksParent:(NSWindow *)parent applicationModal:(BOOL)application {
 if (!_active) return NO;
 NSWindow *originalParent = [_delegate fileDialogs:self parentForRequest:_active];
 return application || !originalParent || originalParent == parent;
}
- (void)cancelParentWid:(long)wid {
 if (wid<=0) return;
 NSMutableArray *tokens=[NSMutableArray array];
 if ([_active[@"parent_wid"] longLongValue]==wid) [tokens addObject:_active[@"id"]];
 for (NSDictionary *request in _queue) if ([request[@"parent_wid"] longLongValue]==wid) [tokens addObject:request[@"id"]];
 for (NSString *token in tokens) [self cancel:token];
}
- (void)stop {
 if (_stopped) return; _stopped=YES;
 if (_active) [self cancel:_active[@"id"]];
 for (NSDictionary *request in [[_queue copy] autorelease]) [self cancel:request[@"id"]];
}
- (void)dealloc { _delegate=nil; _gate.owner=nil; [self stop]; [_gate release]; [_presenter release]; [_queue release]; [_seen release]; [_seenOrder release]; [_active release]; [super dealloc]; }
@end
