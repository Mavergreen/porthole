#import <Foundation/Foundation.h>
#import "PortholeClient.h"
#import "PortholeProtocol.h"
#include <assert.h>
@interface ChooserClient : PortholeClient
@property(retain) NSMutableArray *packets;
@end
@implementation ChooserClient
- (void)sendPacket:(NSArray *)packet { [self.packets addObject:packet]; }
- (void)dealloc { [_packets release]; [super dealloc]; }
@end
static NSUInteger requests,cancels,reveals,preparedPrints,legacyPrints;
static int preparedPrint(void *ctx,const char *token,const void *pdf,size_t length) {
 (void)ctx;
 assert(!strcmp(token,"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa") && length==8 && !memcmp(pdf,"%PDF-1.4",8));
 ++preparedPrints;
 return 1;
}
static void legacyPrint(void *ctx,const char *name,const char *mime,const void *pdf,size_t length) {
 (void)ctx; (void)name; (void)mime; (void)pdf; (void)length;
 ++legacyPrints;
}
static void request(void *ctx,const char *json) { requests++; }
static void cancel(void *ctx,const char *token) { cancels++; }
static void reveal(void *ctx,int folders,const char * const *paths,size_t count) {
 assert(folders && count == 1 && strcmp(paths[0], "/Mac/Users/test/Folder One") == 0);
 reveals++;
}
static void receive(ChooserClient *c,NSArray *p) { [c transport:nil didReceivePayload:[PortholeProtocol encodeValue:p] rawChunks:@{}]; }
int main(void) { @autoreleasepool {
 rds_callbacks cb={0}; cb.file_dialog=request; cb.file_dialog_cancel=cancel; cb.file_reveal=reveal; cb.prepared_print=preparedPrint; cb.print_file=legacyPrint;
 ChooserClient *client=[[[ChooserClient alloc] initWithSocketPath:@"/unused" callbacks:&cb] autorelease]; client.packets=[NSMutableArray array];
 NSString *token=@"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
 NSDictionary *r=@{@"id":token,@"operation":@"SaveFile",@"parent":@"",@"title":@"Save",@"options":@{}};
 NSString *json=[[[NSString alloc] initWithData:[NSJSONSerialization dataWithJSONObject:r options:0 error:NULL] encoding:NSUTF8StringEncoding] autorelease];
 receive(client,@[@"porthole-file-dialog",json]); assert(requests==0);
 receive(client,@[@"hello",@{@"porthole.file-dialogs":@YES}]); [client.packets removeAllObjects];
 receive(client,@[@"porthole-file-dialog",@"{}"]); assert(requests==0);
 NSMutableDictionary *malformed=[[r mutableCopy] autorelease];malformed[@"title"]=@7;
 NSString *bad=[[[NSString alloc] initWithData:[NSJSONSerialization dataWithJSONObject:malformed options:0 error:NULL] encoding:NSUTF8StringEncoding] autorelease];
 receive(client,@[@"porthole-file-dialog",bad]); assert(requests==0 && client.packets.count==1);
 NSDictionary *error=[NSJSONSerialization JSONObjectWithData:[client.packets[0][1] dataUsingEncoding:NSUTF8StringEncoding] options:0 error:NULL];assert([error[@"response"] isEqual:@2]);[client.packets removeAllObjects];
 receive(client,@[@"porthole-file-dialog",json]); assert(requests==1);
 receive(client,@[@"porthole-file-dialog-cancel",token]); assert(cancels==1);
 NSDictionary *response=@{@"id":token,@"response":@1,@"results":@{}};
 NSString *encoded=[[[NSString alloc] initWithData:[NSJSONSerialization dataWithJSONObject:response options:0 error:NULL] encoding:NSUTF8StringEncoding] autorelease];
 rds_file_dialog_result((rds_session *)client,encoded.UTF8String); assert(client.packets.count==1);
 assert([client.packets[0][0] isEqual:@"porthole-file-dialog-result"]);
 receive(client,@[@"porthole-file-reveal",@1,@[@"/Mac/Users/test/Folder One"]]); assert(reveals==1);
 receive(client,@[@"porthole-file-reveal",@1,@[@"/Mac/Users/../test"]]);
 receive(client,@[@"porthole-file-reveal",@0,@[@"/tmp/other"]]);
 receive(client,@[@"porthole-file-reveal",@1,@[@"/Mac/Users/test/Folder One",@42]]);
 receive(client,@[@"porthole-file-reveal",@2,@[@"/Mac/Users/test/Folder One"]]); assert(reveals==1);
 NSData *pdf=[@"%PDF-1.4" dataUsingEncoding:NSASCIIStringEncoding];
 NSDictionary *ticket=@{@"porthole-print-token":token,@"porthole-print-request":token};
 receive(client,@[@"send-file",@"synthetic.pdf",@"application/pdf",@NO,@NO,@8,pdf,ticket]);
 assert(preparedPrints==0 && legacyPrints==0);
 receive(client,@[@"hello",@{@"porthole.native-ui.v1":@[@"print"]}]);
 receive(client,@[@"send-file",@"synthetic.pdf",@"application/pdf",@NO,@NO,@8,pdf,ticket]);
 assert(preparedPrints==1 && legacyPrints==0);
 assert([client.packets.lastObject[0] isEqual:@"porthole-print-result"]);
 assert([client.packets.lastObject[2] isEqual:@"accepted"]);
 receive(client,@[@"send-file",@"synthetic.pdf",@"application/pdf",@YES,@NO,@8,pdf,ticket]);
 assert(preparedPrints==1 && legacyPrints==0);
 receive(client,@[@"send-file",@"synthetic.pdf",@"application/pdf",@YES,@NO,@8,pdf,@{}]);
 assert(preparedPrints==1 && legacyPrints==1);
 puts("file-dialog wire tests passed");
} return 0; }
