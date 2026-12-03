#import "PortholePrintSetup.h"
#import <Quartz/Quartz.h>
#include <math.h>

static const NSUInteger MaxPDFBytes = 8 * 1024 * 1024;
static const NSTimeInterval PreparationLifetime = 300;

static BOOL printToken(id token) {
    return [token isKindOfClass:[NSString class]] && [token length] == 32 &&
        [token rangeOfCharacterFromSet:[[NSCharacterSet characterSetWithCharactersInString:
            @"0123456789abcdef"] invertedSet]].location == NSNotFound;
}

static CGFloat points(id millimeters, BOOL allowZero) {
    if (![millimeters isKindOfClass:[NSNumber class]]) return -1;
    double number = [millimeters doubleValue];
    return isfinite(number) && (allowZero ? number >= 0 : number >= 10) && number <= 1500
        ? number * 72.0 / 25.4 : -1;
}

static BOOL applyPageRange(NSDictionary *settings, NSPrintInfo *info) {
    if (![settings[@"print-pages"] isEqual:@"ranges"]) return YES;
    NSString *range = settings[@"page-ranges"];
    if (![range isKindOfClass:[NSString class]]) return NO;
    NSScanner *scanner = [NSScanner scannerWithString:range];
    NSInteger first, last;
    if (![scanner scanInteger:&first]) return NO;
    last = first;
    if ([scanner scanString:@"-" intoString:NULL] && ![scanner scanInteger:&last]) return NO;
    if (!scanner.isAtEnd || first < 0 || last < first || last >= 1000000) return NO;
    info.dictionary[NSPrintAllPages] = @NO;
    info.dictionary[NSPrintFirstPage] = @(first + 1);
    info.dictionary[NSPrintLastPage] = @(last + 1);
    return YES;
}

static NSDictionary *prepareSettings(NSPrintInfo *info) {
    NSMutableDictionary *settings = [NSMutableDictionary dictionaryWithDictionary:
        @{@"n-copies":@"1", @"collate":@"false", @"reverse":@"false", @"number-up":@"1",
          @"scale":@"100", @"print-pages":@"all", @"output-file-format":@"pdf"}];
    if (![info.dictionary[NSPrintAllPages] boolValue]) {
        NSInteger first = [info.dictionary[NSPrintFirstPage] integerValue];
        NSInteger last = [info.dictionary[NSPrintLastPage] integerValue];
        if (first < 1 || last < first || last > 1000000) return nil;
        settings[@"print-pages"] = @"ranges";
        settings[@"page-ranges"] = first == last ? [NSString stringWithFormat:@"%ld", (long)first - 1] :
            [NSString stringWithFormat:@"%ld-%ld", (long)first - 1, (long)last - 1];
    }
    return settings;
}

static NSDictionary *preparePageSetup(NSPrintInfo *info) {
    BOOL landscape = info.orientation == NSPaperOrientationLandscape;
    NSSize dimensions = info.paperSize;
    CGFloat mm = 25.4 / 72.0;
    NSString *paper = info.paperName ?: @"custom";
    return @{@"Name":paper, @"DisplayName":info.localizedPaperName ?: paper,
        @"Width":@((landscape ? dimensions.height : dimensions.width) * mm),
        @"Height":@((landscape ? dimensions.width : dimensions.height) * mm),
        @"MarginTop":@(info.topMargin * mm), @"MarginBottom":@(info.bottomMargin * mm),
        @"MarginLeft":@(info.leftMargin * mm), @"MarginRight":@(info.rightMargin * mm),
        @"Orientation":landscape ? @"landscape" : @"portrait"};
}

static BOOL printPDF(NSPrintInfo *info, NSData *pdf, NSString *title) {
    if (!info.printer) return NO;
    PDFDocument *document = [[[PDFDocument alloc] initWithData:pdf] autorelease];
    if (!document.pageCount || document.isLocked) return NO;
    NSPrintOperation *operation = [document printOperationForPrintInfo:info scalingMode:kPDFPrintPageScaleNone autoRotate:NO];
    operation.showsPrintPanel = NO;
    operation.showsProgressPanel = NO;
    operation.jobTitle = title;
    return [operation runOperation];
}

@implementation PortholePrintSetup {
    NSMutableDictionary *_prepared;
    PortholePDFSpooler _spooler;
    NSPrintPanel *_panel;
    NSPrintInfo *_presentedInfo;
    NSWindow *_owner;
    NSString *_requestID;
    NSString *_title;
    void (^_completion)(NSDictionary *);
    void (^_presented)(void);
    BOOL _applicationModal;
    BOOL _runningModal;
}

- (instancetype)initWithSpooler:(PortholePDFSpooler)spooler {
    if ((self = [super init])) {
        _prepared = [NSMutableDictionary new];
        if (spooler) _spooler = [spooler copy];
    }
    return self;
}

- (BOOL)blocksParent:(NSWindow *)parent applicationModal:(BOOL)applicationModal {
    return _completion && (applicationModal || _applicationModal || parent == _owner);
}

- (void)presentRequest:(NSDictionary *)request parent:(NSWindow *)parent
             presented:(void (^)(void))presented completion:(void (^)(NSDictionary *))completion {
    NSString *token = request[@"request_id"], *title = request[@"title"], *scope = request[@"scope"];
    BOOL application = [scope isEqual:@"application"];
    if (!printToken(token) || ![title isKindOfClass:[NSString class]] ||
        [title lengthOfBytesUsingEncoding:NSUTF8StringEncoding] > 4096 ||
        (!application && (![scope isEqual:@"window"] || !parent))) {
        completion(@{@"outcome":@"unavailable"});
        return;
    }
    if (_completion || parent.attachedSheet) {
        completion(@{@"outcome":@"cancelled"});
        return;
    }

    NSDictionary *page = request[@"page_setup"], *settings = request[@"settings"];
    if (![page isKindOfClass:[NSDictionary class]] || ![settings isKindOfClass:[NSDictionary class]]) {
        completion(@{@"outcome":@"unavailable"});
        return;
    }
    _presentedInfo = [[NSPrintInfo sharedPrintInfo] copy];
    _presentedInfo.jobDisposition = NSPrintSpoolJob;
    _presentedInfo.dictionary[NSPrintAllPages] = @YES;
    if (!applyPageRange(settings, _presentedInfo)) {
        [_presentedInfo release]; _presentedInfo = nil;
        completion(@{@"outcome":@"unavailable"});
        return;
    }
    CGFloat width = points(page[@"Width"], NO), height = points(page[@"Height"], NO);
    if (width > 0 && height > 0) _presentedInfo.paperSize = NSMakeSize(width, height);
    if ([page[@"Orientation"] isEqual:@"portrait"]) _presentedInfo.orientation = NSPaperOrientationPortrait;
    if ([page[@"Orientation"] isEqual:@"landscape"]) _presentedInfo.orientation = NSPaperOrientationLandscape;
    CGFloat top = points(page[@"MarginTop"], YES), bottom = points(page[@"MarginBottom"], YES);
    CGFloat left = points(page[@"MarginLeft"], YES), right = points(page[@"MarginRight"], YES);
    if (top >= 0) _presentedInfo.topMargin = top;
    if (bottom >= 0) _presentedInfo.bottomMargin = bottom;
    if (left >= 0) _presentedInfo.leftMargin = left;
    if (right >= 0) _presentedInfo.rightMargin = right;
    if ([settings[@"collate"] isEqual:@"true"]) _presentedInfo.dictionary[NSPrintMustCollate] = @YES;
    if ([settings[@"collate"] isEqual:@"false"]) _presentedInfo.dictionary[NSPrintMustCollate] = @NO;
    if ([settings[@"n-copies"] isKindOfClass:[NSString class]]) {
        NSInteger copies = [settings[@"n-copies"] integerValue];
        if (copies > 0 && copies <= 999) _presentedInfo.dictionary[NSPrintCopies] = @(copies);
    }

    _panel = [[NSPrintPanel printPanel] retain];
    _panel.options = NSPrintPanelShowsCopies | NSPrintPanelShowsPageRange | NSPrintPanelShowsPaperSize |
                     NSPrintPanelShowsOrientation;
    _owner = [parent retain];
    _requestID = [token copy];
    _title = [title copy];
    _completion = [completion copy];
    _applicationModal = application;
    if (parent && !application) {
        [self retain];
        [_panel beginSheetWithPrintInfo:_presentedInfo modalForWindow:parent delegate:self
                     didEndSelector:@selector(printPanelDidEnd:returnCode:contextInfo:) contextInfo:NULL];
        if (presented) presented();
    } else {
        _presented = [presented copy];
        [self performSelector:@selector(runApplicationPanel) withObject:nil afterDelay:0];
    }
}

- (void)runApplicationPanel {
    if (!_completion) return;
    [self retain];
    void (^presented)(void) = [_presented autorelease];
    _presented = nil;
    if (presented) presented();
    if (_completion) {
        _runningModal = YES;
        NSInteger code = [_panel runModalWithPrintInfo:_presentedInfo];
        _runningModal = NO;
        [self finishPanel:code];
    }
    [self release];
}

- (void)printPanelDidEnd:(NSPrintPanel *)panel returnCode:(NSInteger)code contextInfo:(void *)context {
    (void)panel;
    (void)context;
    [self finishPanel:code];
    [self release];
}

- (void)finishPanel:(NSInteger)code {
    if (!_completion) return;
    NSDictionary *result = nil;
    if (code == NSOKButton && [_presentedInfo.jobDisposition isEqual:NSPrintSpoolJob] && _presentedInfo.printer)
        result = [self recordPrintInfo:_presentedInfo title:_title token:_requestID];
    void (^completion)(NSDictionary *) = _completion;
    _completion = nil;
    [_panel release]; _panel = nil;
    [_presented release]; _presented = nil;
    [_presentedInfo release]; _presentedInfo = nil;
    [_owner release]; _owner = nil;
    [_requestID release]; _requestID = nil;
    [_title release]; _title = nil;
    completion(result ?: @{@"outcome":@"cancelled"});
    [completion release];
}

- (void)cancelRequest:(NSString *)requestID {
    if (!_completion || ![_requestID isEqual:requestID]) return;
    if (_runningModal) [NSApp abortModal];
    else if (_applicationModal) {
        [NSObject cancelPreviousPerformRequestsWithTarget:self selector:@selector(runApplicationPanel) object:nil];
        [self finishPanel:NSCancelButton];
    } else if (_owner.attachedSheet) [_owner endSheet:_owner.attachedSheet returnCode:NSCancelButton];
}

- (void)cancelForParent:(NSWindow *)parent {
    if (parent && parent == _owner) [self cancelRequest:_requestID];
}

- (NSDictionary *)recordPrintInfo:(NSPrintInfo *)printInfo title:(NSString *)title token:(NSString *)token {
    if (!printToken(token) || !printInfo || !title) return nil;
    NSTimeInterval now = [NSProcessInfo processInfo].systemUptime;
    for (NSString *key in [_prepared allKeys])
        if ([_prepared[key][@"expires"] doubleValue] <= now) [_prepared removeObjectForKey:key];
    NSDictionary *settings = prepareSettings(printInfo);
    if (_prepared.count >= 16 || _prepared[token] || !settings) return nil;
    NSPrintInfo *spoolSettings = [[printInfo copy] autorelease];
    spoolSettings.dictionary[NSPrintAllPages] = @YES;
    [spoolSettings.dictionary removeObjectForKey:NSPrintFirstPage];
    [spoolSettings.dictionary removeObjectForKey:NSPrintLastPage];
    spoolSettings.jobDisposition = NSPrintSpoolJob;
    _prepared[token] = @{@"printInfo":spoolSettings, @"title":[[title copy] autorelease],
                         @"expires":@(now + PreparationLifetime)};
    return @{@"outcome":@"accepted", @"prepare_id":token, @"settings":settings,
             @"page_setup":preparePageSetup(printInfo)};
}

- (BOOL)submitPDF:(NSData *)pdf token:(NSString *)token {
    if (!printToken(token)) return NO;
    NSDictionary *job = [[_prepared[token] retain] autorelease];
    [_prepared removeObjectForKey:token];
    if (!job || [job[@"expires"] doubleValue] <= [NSProcessInfo processInfo].systemUptime ||
        pdf.length < 5 || pdf.length > MaxPDFBytes || memcmp(pdf.bytes, "%PDF-", 5)) return NO;
    return _spooler ? _spooler(job[@"printInfo"], pdf, job[@"title"]) :
        printPDF(job[@"printInfo"], pdf, job[@"title"]);
}

- (void)invalidate {
    [_prepared removeAllObjects];
    [self cancelRequest:_requestID];
}

- (void)dealloc {
    [_prepared release];
    [_spooler release];
    [super dealloc];
}
@end
