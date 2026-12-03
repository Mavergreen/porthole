#import "PortholeNativeUIRequest.h"
#include <assert.h>

static NSMutableDictionary *request(NSArray *fields) {
    return [@{@"request_id":@"012345678901234567890123456789ab", @"kind":@"form",
      @"scope":@"window", @"owner":@"local-owner", @"title":@"Export", @"fields":fields,
      @"actions":@[@{@"id":@"save",@"label":@"Save",@"default":@YES},
                   @{@"id":@"cancel",@"label":@"Cancel",@"cancel":@YES}]} mutableCopy];
}

static NSArray *duplicates(void) {
    return @[@{@"id":@"pdf-a",@"label":@"PDF"}, @{@"id":@"pdf-b",@"label":@"PDF"}];
}

int main(void) {
    @autoreleasepool {
        NSDictionary *format = @{@"id":@"format",@"type":@"choice",@"label":@"Format",
                                  @"initial":@"pdf-b",@"options":duplicates()};
        NSDictionary *metadata = @{@"id":@"metadata",@"type":@"bool",@"label":@"Include metadata",
                                    @"initial":@YES};
        NSMutableDictionary *form = [request(@[format,metadata]) autorelease];
        assert(PortholeValidateNativeUIRequest(form));
        assert(PortholeValidateNativeUIValues(form, @"save", @{@"format":@"pdf-b",@"metadata":@NO}));
        assert(!PortholeValidateNativeUIValues(form, @"save", @{@"format":@"PDF",@"metadata":@NO}));
        assert(!PortholeValidateNativeUIValues(form, @"save", @{@"format":@"pdf-b",@"metadata":@3}));
        assert(!PortholeValidateNativeUIValues(form, @"cancel", @{@"format":@"pdf-b",@"metadata":@NO}));
        form[@"fields"] = @[format,format];
        assert(!PortholeValidateNativeUIRequest(form));

        form[@"fields"] = @[@{@"id":@"one",@"type":@"choice",@"label":@"One",@"initial":@"pdf-a",
          @"depends_on":@"two",@"invalidation":@"preserve_index",
          @"options_by_value":@{@"pdf-a":duplicates(),@"pdf-b":duplicates()}},
          @{@"id":@"two",@"type":@"choice",@"label":@"Two",@"initial":@"pdf-a",
          @"depends_on":@"one",@"invalidation":@"preserve_index",
          @"options_by_value":@{@"pdf-a":duplicates(),@"pdf-b":duplicates()}}];
        assert(!PortholeValidateNativeUIRequest(form));
        form[@"fields"] = @[format, @{@"id":@"detail",@"type":@"choice",@"label":@"Detail",
          @"initial":@"pdf-a",@"depends_on":@"format",@"invalidation":@"preserve_index",
          @"options_by_value":@{@"pdf-a":duplicates(),@"pdf-b":@[@{@"id":@"pdf-a",@"label":@"PDF"}]}}];
        assert(PortholeValidateNativeUIRequest(form));
        assert(!PortholeValidateNativeUIValues(form, @"save", @{@"format":@"pdf-b",@"detail":@"pdf-b"}));
        form[@"owner"] = @"";
        assert(!PortholeValidateNativeUIRequest(form));
        form[@"owner"] = @"local-owner";
        form[@"title"] = [@"*" stringByPaddingToLength:4097 withString:@"*" startingAtIndex:0];
        assert(!PortholeValidateNativeUIRequest(form));
        form[@"title"] = @"Export";
        form[@"actions"] = @[@{@"id":@"save",@"label":@"Save",@"default":@YES,@"enabled":@NO}];
        assert(!PortholeValidateNativeUIRequest(form));
        NSMutableDictionary *color = [request(@[@{@"id":@"color", @"type":@"color", @"label":@"Color",
             @"initial":@[@65535,@0,@0,@12345], @"alpha":@YES}]) autorelease];
        color[@"kind"] = @"color";
        assert(PortholeValidateNativeUIRequest(color));
        assert(PortholeValidateNativeUIValues(color, @"save", @{@"color":@[@65535,@0,@0,@12345]}));
        assert(!PortholeValidateNativeUIValues(color, @"save", @{@"color":@[@65536,@0,@0,@12345]}));
        assert(!PortholeValidateNativeUIValues(color, @"save", @{@"color":@[@YES,@0,@0,@12345]}));
        color[@"fields"] = @[@{@"id":@"color", @"type":@"color", @"label":@"Color",
             @"initial":@[@65535,@0,@0,@12345], @"alpha":@NO}];
        assert(!PortholeValidateNativeUIRequest(color));
        printf("native_ui_request: OK\n");
    }
}
