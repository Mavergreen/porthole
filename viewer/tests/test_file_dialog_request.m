#import <Foundation/Foundation.h>
#import "PortholeFileDialogRequest.h"
#define CHECK(x) do { if (!(x)) { fprintf(stderr,"FAIL line %d: %s\n",__LINE__,#x); return 1; } } while (0)
int main(void) { @autoreleasepool {
    NSURL *mac = [NSURL fileURLWithPath:@"/Users/example/My files/naïve #1.pdf"];
    NSString *uri = PortholeLinuxFileURI(mac);
    CHECK([uri hasPrefix:@"file:///Mac/Users/example/My%20files/"]);
    CHECK([uri rangeOfString:@"%231.pdf"].location != NSNotFound);
    CHECK([[[[NSURL URLWithString:uri] path] precomposedStringWithCanonicalMapping] isEqualToString:@"/Mac/Users/example/My files/naïve #1.pdf"]);
    CHECK([[PortholeMacURLForLinuxPath(@"/Mac/Users/example/new file.pdf") path] isEqualToString:@"/Users/example/new file.pdf"]);
    CHECK(PortholeMacURLForLinuxPath(@"/home/signal/profile") == nil);
    CHECK(PortholeMacURLForLinuxPath(@"/Mac/../etc/passwd") == nil);
    CHECK(PortholeMacURLForLinuxPath(@"/Macintosh/file") == nil);
    CHECK(PortholeLinuxFileURI([NSURL URLWithString:@"https://example.org/a"]) == nil);
    NSDictionary *request = @{ @"id":@"0123456789abcdef0123456789abcdef", @"operation":@"SaveFile", @"parent":@"x11:ff", @"title":@"Save", @"options":@{@"current_name":@"hello.pdf"} };
    CHECK(PortholeValidateFileDialogRequest(request));
    NSMutableDictionary *bad = [[request mutableCopy] autorelease];
    bad[@"operation"] = @"LaunchFile"; CHECK(!PortholeValidateFileDialogRequest(bad));
    bad[@"operation"] = @"SaveFile"; bad[@"id"] = @"../other"; CHECK(!PortholeValidateFileDialogRequest(bad));
    bad[@"id"] = request[@"id"]; bad[@"options"] = @{@"current_name":@"../escape.pdf"}; CHECK(!PortholeValidateFileDialogRequest(bad));
    bad[@"options"] = @{@"multiple":@"yes"}; CHECK(!PortholeValidateFileDialogRequest(bad));
    bad[@"options"] = @{@"filters":@[@[@"PDF",@[@[@0,@"*.pdf"]]]]}; CHECK(PortholeValidateFileDialogRequest(bad));
    bad[@"options"] = @{@"filters":@[@[@"bad",@[@[@7,@"*.pdf"]]]]}; CHECK(!PortholeValidateFileDialogRequest(bad));
    bad[@"options"] = @{@"choices":@[@[@"tag",@"Tag",@[],@"false"]]}; CHECK(PortholeValidateFileDialogRequest(bad));
    bad[@"operation"] = @"SaveFiles"; bad[@"options"] = @{@"files":@[@"one.pdf",@"two.pdf"]}; CHECK(PortholeValidateFileDialogRequest(bad));
    bad[@"options"] = @{@"files":@[@"../one.pdf"]}; CHECK(!PortholeValidateFileDialogRequest(bad));
    NSMutableDictionary *pair = [[request mutableCopy] autorelease];
    pair[@"operation"] = @"SelectPair";
    pair[@"parent_wid"] = @7;
    NSMutableDictionary *choices = [@{@"group_label":@"Units",@"item_label":@"Duration",
        @"accept_label":@"Set",@"cancel_label":@"Cancel",@"message":@"Choose a duration",
        @"groups":@[@[@"minutes",@"Minutes",@[@[@"1",@"1"],@[@"2",@"2"]]]],
        @"selected":@[@"minutes",@"2"]} mutableCopy];
    pair[@"options"] = choices;
    CHECK(PortholeValidateFileDialogRequest(pair));
    choices[@"selected"] = @[@"minutes",@"300"];
    CHECK(!PortholeValidateFileDialogRequest(pair));
    choices[@"selected"] = @[@"minutes",@"1"];
    pair[@"parent_wid"] = @0;
    CHECK(!PortholeValidateFileDialogRequest(pair));
    [choices release];
    puts("file-dialog request and path tests passed");
} return 0; }
