#import "PortholePrintSetup.h"
#import <Quartz/Quartz.h>
#include <assert.h>

static NSData *twoPagePDF(void) {
    NSMutableData *bytes = [NSMutableData data];
    CGDataConsumerRef consumer = CGDataConsumerCreateWithCFData((CFMutableDataRef)bytes);
    CGRect box = CGRectMake(0, 0, 612, 792);
    CGContextRef context = CGPDFContextCreate(consumer, &box, NULL);
    for (int page = 0; page < 2; ++page) {
        CGPDFContextBeginPage(context, NULL);
        CGContextFillRect(context, CGRectMake(page * 10, 10, 10, 10));
        CGPDFContextEndPage(context);
    }
    CGPDFContextClose(context);
    CGContextRelease(context);
    CGDataConsumerRelease(consumer);
    return bytes;
}

int main(void) {
    [NSApplication sharedApplication];
    @autoreleasepool {
        __block NSUInteger copies = 0, jobs = 0;
        PortholePrintSetup *setup = [[[PortholePrintSetup alloc] initWithSpooler:
            ^BOOL(NSPrintInfo *printInfo, NSData *pdf, NSString *title) {
                ++jobs;
                copies = [printInfo.dictionary[NSPrintCopies] unsignedIntegerValue];
                assert([printInfo.dictionary[NSPrintAllPages] boolValue]);
                assert([title isEqual:@"Two synthetic pages"]);
                PDFDocument *document = [[[PDFDocument alloc] initWithData:pdf] autorelease];
                return document.pageCount == 2;
            }] autorelease];
        NSPrintInfo *settings = [[[NSPrintInfo alloc] initWithDictionary:
            @{NSPrintCopies:@3, NSPrintAllPages:@NO, NSPrintFirstPage:@2, NSPrintLastPage:@2}] autorelease];
        NSString *token = @"aabbccddeeff00112233445566778899";
        NSDictionary *prepared = [setup recordPrintInfo:settings title:@"Two synthetic pages" token:token];
        assert([prepared[@"settings"][@"page-ranges"] isEqual:@"1"]);
        assert([prepared[@"settings"][@"n-copies"] isEqual:@"1"]);
        settings.dictionary[NSPrintCopies] = @8;
        assert([setup submitPDF:twoPagePDF() token:token]);
        assert(copies == 3 && jobs == 1);
        assert(![setup submitPDF:twoPagePDF() token:token] && jobs == 1);
        NSString *second = @"babbccddeeff00112233445566778899";
        [setup recordPrintInfo:settings title:@"Two synthetic pages" token:second];
        [setup invalidate];
        assert(![setup submitPDF:twoPagePDF() token:second] && jobs == 1);
        NSWindow *owner = [[[NSWindow alloc] initWithContentRect:NSMakeRect(200, 200, 540, 360)
            styleMask:NSTitledWindowMask backing:NSBackingStoreBuffered defer:NO] autorelease];
        [owner orderBack:nil];
        __block NSString *outcome = nil;
        __block BOOL shown = NO;
        [setup presentRequest:@{@"request_id":second, @"title":@"Synthetic Print Setup",
            @"scope":@"window", @"settings":@{}, @"page_setup":@{}} parent:owner
            presented:^{ shown = YES; } completion:^(NSDictionary *result) {
                outcome = [result[@"outcome"] copy];
            }];
        assert(shown && owner.attachedSheet);
        [setup cancelRequest:second];
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.5]];
        assert([outcome isEqual:@"cancelled"]);
        assert(![setup submitPDF:twoPagePDF() token:second] && jobs == 1);
        [outcome release];
        outcome = nil;
        shown = NO;
        [setup presentRequest:@{@"request_id":second, @"title":@"Synthetic application print",
            @"scope":@"application", @"settings":@{}, @"page_setup":@{}} parent:nil
            presented:^{ shown = YES; } completion:^(NSDictionary *result) {
                outcome = [result[@"outcome"] copy];
            }];
        assert(!shown && outcome == nil);
        [setup cancelRequest:second];
        assert(!shown && [outcome isEqual:@"cancelled"]);
        assert(![setup submitPDF:twoPagePDF() token:second] && jobs == 1);
        [outcome release];
        [owner orderOut:nil];
    }
}
