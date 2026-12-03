#import <Cocoa/Cocoa.h>
#import "PortholeFileDialogPanel.h"
#include <sys/stat.h>
#define CHECK(x) do { if (!(x)) { fprintf(stderr,"FAIL %d: %s\n",__LINE__,#x); return 1; } } while(0)
@interface LocalPathMapper : NSObject <PortholePathMapper>
@end
@implementation LocalPathMapper
- (NSURL *)nativeURLForClientLocation:(NSString *)location {
 return [location isEqual:@"local://fixture"] ? [NSURL fileURLWithPath:@"/private/tmp"] : nil;
}
- (NSString *)clientLocationForNativeURL:(NSURL *)url {
 return [url.path hasPrefix:@"/private/tmp/"] ?
     [@"local://fixture/" stringByAppendingString:url.lastPathComponent] : nil;
}
@end
int main(void) { @autoreleasepool {
 [NSApplication sharedApplication];
 LocalPathMapper *mapper=[[[LocalPathMapper alloc] init] autorelease];
 NSArray *local=PortholeFileDialogLocations(@{@"operation":@"OpenFile"},
     @[[NSURL fileURLWithPath:@"/private/tmp/document"]],mapper);
 CHECK([local isEqual:@[@"local://fixture/document"]]);
 CHECK(PortholeFileDialogLocations(@{@"operation":@"OpenFile"},
     @[[NSURL fileURLWithPath:@"/private/var/document"]],mapper)==nil);

 NSDictionary *r=@{@"operation":@"SaveFile",@"options":@{@"current_name":@"report.pdf",@"current_folder":@"/Mac/private/tmp"}};
 NSSavePanel *save=PortholeCreateFileDialogPanel(r);
 CHECK(![save isKindOfClass:[NSOpenPanel class]]); CHECK([save.nameFieldStringValue isEqual:@"report.pdf"]);
 struct stat selected,expected; CHECK(stat(save.directoryURL.path.fileSystemRepresentation,&selected)==0); CHECK(stat("/private/tmp",&expected)==0); CHECK(selected.st_dev==expected.st_dev && selected.st_ino==expected.st_ino); CHECK(!save.showsTagField);
 NSOpenPanel *open=(id)PortholeCreateFileDialogPanel(@{@"operation":@"OpenFile",@"options":@{@"multiple":@YES,@"directory":@YES}});
 CHECK(open.allowsMultipleSelection); CHECK(open.canChooseDirectories); CHECK(!open.canChooseFiles);
 NSOpenPanel *mixed=(id)PortholeCreateFileDialogPanel(@{@"operation":@"OpenFile",@"options":@{@"choose_files":@YES,@"choose_directories":@YES,@"multiple":@YES}});
 CHECK(mixed.canChooseFiles && mixed.canChooseDirectories && mixed.allowsMultipleSelection);
 NSString *dir=[NSTemporaryDirectory() stringByAppendingPathComponent:[[NSProcessInfo processInfo] globallyUniqueString]];
 [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];
 [@"fixture" writeToFile:[dir stringByAppendingPathComponent:@"one.pdf"] atomically:YES encoding:NSUTF8StringEncoding error:NULL];
 NSArray *uris=PortholeFileDialogURIs(@{@"operation":@"SaveFiles",@"options":@{@"files":@[@"one.pdf",@"one.pdf"]}},@[[NSURL fileURLWithPath:dir]]);
 CHECK(uris.count==2); CHECK(![uris[0] isEqual:uris[1]]); CHECK([uris[0] rangeOfString:@"one%20(1).pdf"].location!=NSNotFound);
 CHECK(PortholeFileDialogURIs(@{@"operation":@"SaveFile"},@[[NSURL URLWithString:@"https://example.org/a"]])==nil);
 NSArray *caseURIs=PortholeFileDialogURIs(@{@"operation":@"SaveFiles",@"options":@{@"files":@[@"Report.pdf",@"report.pdf"]}},@[[NSURL fileURLWithPath:dir]]);
 CHECK(caseURIs.count==2); CHECK([caseURIs[0] caseInsensitiveCompare:caseURIs[1]]!=NSOrderedSame);
 NSString *dangling=[dir stringByAppendingPathComponent:@"dangling.pdf"];
 [[NSFileManager defaultManager] createSymbolicLinkAtPath:dangling withDestinationPath:@"missing-target" error:NULL];
 NSArray *linkURIs=PortholeFileDialogURIs(@{@"operation":@"SaveFiles",@"options":@{@"files":@[@"dangling.pdf"]}},@[[NSURL fileURLWithPath:dir]]);
 CHECK([linkURIs[0] rangeOfString:@"dangling%20(1).pdf"].location!=NSNotFound);
 NSSavePanel *extensionPanel=PortholeCreateFileDialogPanel(@{@"operation":@"SaveFile",@"options":@{@"default_extension":@".pdf"}});
 CHECK([extensionPanel.allowedFileTypes containsObject:@"pdf"]);
 NSString *png=[dir stringByAppendingPathComponent:@"fixture.png"];
 [@"fixture" writeToFile:png atomically:YES encoding:NSUTF8StringEncoding error:NULL];
 CHECK(PortholeFileDialogFilterMatchesURL(@[@"Images",@[@[@1,@"image/*"]]],[NSURL fileURLWithPath:png]));
 CHECK(!PortholeFileDialogFilterMatchesURL(@[@"Audio",@[@[@1,@"audio/*"]]],[NSURL fileURLWithPath:png]));
 CHECK(PortholeFileDialogFilterMatchesURL(@[@"Archives",@[@[@0,@"*.tar.gz"]]],[NSURL fileURLWithPath:[dir stringByAppendingPathComponent:@"backup.tar.gz"]]));
 // Exercise the actual asynchronous Mavericks panel and its default button.
 PortholeFileDialogPanel *presenter=[PortholeFileDialogPanel new];
 __block BOOL finished=NO; __block NSUInteger status=99; __block NSDictionary *selectedResult=nil;
 [presenter beginRequest:@{@"operation":@"SaveFile",@"title":@"Porthole synthetic native Save",@"options":@{@"current_folder":[@"/Mac" stringByAppendingString:dir],@"current_name":@"native-result",@"default_extension":@".pdf"}} parent:nil completion:^(NSUInteger response,NSDictionary *result) { finished=YES; status=response;selectedResult=[result retain]; }];
 NSDate *deadline=[NSDate dateWithTimeIntervalSinceNow:5]; BOOL clicked=NO;
 while(!finished && [deadline timeIntervalSinceNow]>0) {
  [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:.05]];
  if(!clicked) for(NSWindow *window in [NSApp windows]) if([window isKindOfClass:[NSSavePanel class]] && [window.title isEqual:@"Porthole synthetic native Save"] && [window isVisible]) {
   [window.defaultButtonCell performClick:nil]; clicked=YES; break;
  }
 }
 CHECK(finished && status==0); CHECK([selectedResult[@"uris"][0] hasSuffix:@"native-result.pdf"]);
 CHECK(![[NSFileManager defaultManager] fileExistsAtPath:[dir stringByAppendingPathComponent:@"native-result.pdf"]]);
 [selectedResult release]; [presenter release];
 [[NSFileManager defaultManager] removeItemAtPath:dir error:NULL];
 puts("native panel configuration and result tests passed");
} return 0; }
