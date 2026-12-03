#import "PortholeFileDialogRequest.h"

static BOOL text(id value, NSUInteger limit) {
    if (![value isKindOfClass:[NSString class]]) return NO;
    NSData *utf8 = [value dataUsingEncoding:NSUTF8StringEncoding];
    return utf8 && utf8.length <= limit && [value rangeOfString:[NSString stringWithFormat:@"%C",(unichar)0]].location == NSNotFound;
}
static BOOL name(id value) {
    return text(value, 4096) && [value length] && ![value isEqual:@"."] && ![value isEqual:@".."] && [value rangeOfString:@"/"].location == NSNotFound;
}
static BOOL boolean(id value) {
    return [value isKindOfClass:[NSNumber class]] && ([value isEqual:@0] || [value isEqual:@1]);
}
static BOOL filter(id value) {
    if (![value isKindOfClass:[NSArray class]] || [value count] != 2 || !text(value[0],4096) || ![value[1] isKindOfClass:[NSArray class]] || [value[1] count] > 128) return NO;
    for (id item in value[1]) {
        if (![item isKindOfClass:[NSArray class]] || [item count] != 2 || !boolean(item[0]) || !text(item[1],4096)) return NO;
    }
    return YES;
}
static BOOL label(id value) {
    return text(value, 512) && [value length];
}
static BOOL selectPair(NSDictionary *options) {
    id groups = options[@"groups"], selected = options[@"selected"];
    if (![groups isKindOfClass:[NSArray class]] || ![groups count] || [groups count]>32 ||
        ![selected isKindOfClass:[NSArray class]] || [selected count]!=2 ||
        !label(selected[0]) || !label(selected[1])) return NO;
    for (NSString *key in @[@"group_label",@"item_label",@"accept_label",@"cancel_label"])
        if (!label(options[key])) return NO;
    if (!text(options[@"message"],4096)) return NO;
    NSMutableSet *keys=[NSMutableSet set];
    BOOL found=NO;
    for (id group in groups) {
        if (![group isKindOfClass:[NSArray class]] || [group count]!=3 ||
            !label(group[0]) || !label(group[1]) || [keys containsObject:group[0]] ||
            ![group[2] isKindOfClass:[NSArray class]] || ![group[2] count] || [group[2] count]>128) return NO;
        [keys addObject:group[0]];
        NSMutableSet *items=[NSMutableSet set];
        for (id item in group[2]) {
            if (![item isKindOfClass:[NSArray class]] || [item count]!=2 ||
                !label(item[0]) || !label(item[1]) || [items containsObject:item[0]]) return NO;
            [items addObject:item[0]];
        }
        if ([group[0] isEqual:selected[0]]) found=[items containsObject:selected[1]];
    }
    return found;
}
BOOL PortholeValidateFileDialogRequest(id request) {
    if (![request isKindOfClass:[NSDictionary class]] || ![NSJSONSerialization isValidJSONObject:request]) return NO;
    NSData *encoded = [NSJSONSerialization dataWithJSONObject:request options:0 error:NULL];
    if (!encoded || encoded.length > 262144) return NO;
    id token = request[@"id"];
    if (!text(token,32) || [token length] != 32 || [token rangeOfCharacterFromSet:[[NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"] invertedSet]].location != NSNotFound) return NO;
    if (![@[@"OpenFile",@"SaveFile",@"SaveFiles",@"SelectPair"] containsObject:request[@"operation"]]) return NO;
    if (!text(request[@"parent"],256) || !text(request[@"title"],4096)) return NO;
    id wid=request[@"parent_wid"];
    if (wid && (![wid isKindOfClass:[NSNumber class]] || [wid doubleValue]<0 || [wid doubleValue]>UINT32_MAX || [wid doubleValue]!=(double)[wid unsignedLongLongValue])) return NO;
    NSDictionary *options = request[@"options"];
    if (![options isKindOfClass:[NSDictionary class]]) return NO;
    if ([request[@"operation"] isEqual:@"SelectPair"]) return [wid unsignedLongValue]>0 && selectPair(options);
    for (NSString *key in @[@"multiple",@"directory",@"modal",@"choose_files",@"choose_directories"]) if (options[key] && !boolean(options[key])) return NO;
    for (NSString *key in @[@"accept_label",@"current_folder",@"current_file"]) if (options[key] && !text(options[key],65536)) return NO;
    if (options[@"default_extension"] && !name(options[@"default_extension"])) return NO;
    if (options[@"current_name"] && !name(options[@"current_name"])) return NO;
    if (options[@"filters"]) {
        id filters = options[@"filters"];
        if (![filters isKindOfClass:[NSArray class]] || [filters count] > 64) return NO;
        for (id item in filters) if (!filter(item)) return NO;
    }
    if (options[@"current_filter"] && !filter(options[@"current_filter"])) return NO;
    if (options[@"files"]) {
        id files = options[@"files"];
        if (![files isKindOfClass:[NSArray class]] || [files count] > 1024) return NO;
        for (id item in files) if (!name(item)) return NO;
    }
    if ([request[@"operation"] isEqual:@"SaveFiles"] && ![options[@"files"] count]) return NO;
    if (options[@"choices"]) {
        id choices = options[@"choices"];
        if (![choices isKindOfClass:[NSArray class]] || [choices count] > 32) return NO;
        NSMutableSet *identifiers = [NSMutableSet set];
        for (id choice in choices) {
            if (![choice isKindOfClass:[NSArray class]] || [choice count] != 4 || !text(choice[0],256) || ![choice[0] length] || [identifiers containsObject:choice[0]] || !text(choice[1],4096) || ![choice[2] isKindOfClass:[NSArray class]] || [choice[2] count] > 128 || !text(choice[3],256)) return NO;
            [identifiers addObject:choice[0]];
            NSMutableSet *values = [NSMutableSet set];
            for (id option in choice[2]) {
                if (![option isKindOfClass:[NSArray class]] || [option count] != 2 || !text(option[0],256) || ![option[0] length] || [values containsObject:option[0]] || !text(option[1],4096)) return NO;
                [values addObject:option[0]];
            }
            if ([choice[2] count] ? ([choice[3] length] && ![values containsObject:choice[3]]) : ![@[@"true",@"false"] containsObject:choice[3]]) return NO;
        }
    }
    return YES;
}
NSURL *PortholeMacURLForLinuxPath(NSString *path) {
    if (!text(path,65536) || (![path isEqual:@"/Mac"] && ![path hasPrefix:@"/Mac/"])) return nil;
    NSArray *parts = [path pathComponents];
    if ([parts containsObject:@".."] || [parts containsObject:@"."]) return nil;
    NSString *host = [path substringFromIndex:4];
    return [NSURL fileURLWithPath:host.length ? host : @"/"];
}
NSString *PortholeLinuxFileURI(NSURL *macURL) {
    if (![macURL isKindOfClass:[NSURL class]] || !macURL.isFileURL || (macURL.host.length && ![macURL.host isEqual:@"localhost"])) return nil;
    NSString *path = macURL.path;
    if (!text(path,65536) || ![path hasPrefix:@"/"]) return nil;
    return [[NSURL fileURLWithPath:[@"/Mac" stringByAppendingString:path]] absoluteString];
}
