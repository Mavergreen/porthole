#import <Foundation/Foundation.h>
#import "PortholeNotificationNavigation.h"
#include <assert.h>
@interface NavigationRecord : NSObject <PortholeNotificationNavigationDelegate>
@property(retain) NSMutableArray *sent;
@property NSUInteger openedApp;
@property NSUInteger openedTarget;
@end
@implementation NavigationRecord
- (instancetype)init { if ((self = [super init])) _sent = [[NSMutableArray alloc] init]; return self; }
- (void)notificationNavigation:(PortholeNotificationNavigation *)navigation sendRequest:(NSString *)request target:(NSString *)target {
    [self.sent addObject:@[request, target]];
}
- (void)notificationNavigationDidOpen:(PortholeNotificationNavigation *)navigation { self.openedTarget++; }
- (void)notificationNavigationOpenApp:(PortholeNotificationNavigation *)navigation { self.openedApp++; }
- (void)dealloc { [_sent release]; [super dealloc]; }
@end
int main(void) {
    @autoreleasepool {
        PortholeNotificationNavigation *navigation = [[NSClassFromString(@"PortholeNotificationNavigation") alloc] init];
        NavigationRecord *record = [[[NavigationRecord alloc] init] autorelease];
        navigation.delegate = record;
        NSString *first = @"11111111111111111111111111111111";
        NSString *second = @"22222222222222222222222222222222";
        [navigation resumeTarget:@"{opaque:first}" request:first];
        [navigation resumeTarget:@"{opaque:second}" request:second];
        assert(record.sent.count == 0 && record.openedApp == 0);
        [navigation serverAvailable:YES];
        assert([record.sent isEqual:(@[@[second, @"{opaque:second}"]])]);
        [navigation resumeTarget:@"{opaque:second}" request:second];
        [navigation resumeTarget:@"{changed:target}" request:second];
        assert(record.sent.count == 1);
        [navigation resultRequest:first status:@"unknown"];
        assert(record.openedApp == 0);
        [navigation resultRequest:second status:@"opened"];
        assert(record.openedApp == 0 && navigation.target == nil && record.openedTarget == 1);
        [navigation resultRequest:second status:@"unknown"];
        assert(record.openedApp == 0);
        [navigation resumeTarget:@"third" request:@"33333333333333333333333333333333"];
        assert(record.sent.count == 2);
        [navigation resultRequest:@"33333333333333333333333333333333" status:@"profile-mismatch"];
        assert(record.openedApp == 1 && navigation.request == nil);
        [navigation serverAvailable:NO];
        [navigation resumeTarget:@"fourth" request:@"44444444444444444444444444444444"];
        assert(record.openedApp == 2 && record.sent.count == 2);
        [navigation resumeTarget:@"" request:first];
        [navigation resumeTarget:@"fifth" request:@"invalid"];
        assert(record.openedApp == 2 && record.sent.count == 2);
        [navigation serverAvailable:YES];
        NSString *sixth = @"66666666666666666666666666666666";
        NSString *seventh = @"77777777777777777777777777777777";
        [navigation resumeTarget:@"in-flight first" request:sixth];
        [navigation resumeTarget:@"in-flight latest" request:seventh];
        assert(record.sent.count == 4);
        [navigation resultRequest:sixth status:@"opened"];
        assert(record.openedTarget == 1 && record.openedApp == 2);
        [navigation resultRequest:seventh status:@"opened"];
        assert(record.openedTarget == 2 && record.openedApp == 2);
        [navigation resumeTarget:@"lost result" request:@"88888888888888888888888888888888"];
        NSTimer *deadline = [[[navigation valueForKey:@"timer"] retain] autorelease];
        [deadline fire];
        assert(record.openedApp == 3 && navigation.request == nil);
        [navigation resultRequest:@"88888888888888888888888888888888" status:@"opened"];
        assert(record.openedTarget == 2);
        [navigation stop];
        [navigation resumeTarget:@"after-stop" request:@"55555555555555555555555555555555"];
        [navigation serverAvailable:YES];
        assert(record.openedApp == 3 && record.sent.count == 5);
        [navigation release];
        puts("test_notification_navigation: OK");
    }
    return 0;
}
