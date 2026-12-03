#import "PortholeNativeUIRequest.h"
#include <math.h>

static BOOL boundedString(id value, NSUInteger bound, BOOL required) {
    if (![value isKindOfClass:[NSString class]] || (required && ![value length])) return NO;
    NSData *data = [value dataUsingEncoding:NSUTF8StringEncoding];
    return data && data.length <= bound && !memchr(data.bytes, 0, data.length);
}

static BOOL boolValue(id value) {
    return [value isKindOfClass:[NSNumber class]] && CFGetTypeID((CFTypeRef)value) == CFBooleanGetTypeID();
}

static BOOL integerValue(id value) {
    if (![value isKindOfClass:[NSNumber class]] || boolValue(value)) return NO;
    double number = [value doubleValue];
    return isfinite(number) && fabs(number) <= 9007199254740991.0 && floor(number) == number;
}

static BOOL checkKeys(NSDictionary *value, NSArray *keys) {
    for (NSString *key in value)
        if (![keys containsObject:key]) return NO;
    return YES;
}

static BOOL checkFlags(NSDictionary *value, NSArray *keys) {
    for (NSString *key in keys)
        if (value[key] && !boolValue(value[key])) return NO;
    return YES;
}

static BOOL available(NSDictionary *value) {
    return !value[@"enabled"] || [value[@"enabled"] boolValue];
}

static BOOL optionsValid(id options) {
    if (![options isKindOfClass:[NSArray class]] || ![options count] || [options count] > 128) return NO;
    NSMutableSet *ids = [NSMutableSet set];
    for (id option in options) {
        if (![option isKindOfClass:[NSDictionary class]] ||
            !checkKeys(option, @[@"id", @"label", @"enabled"]) ||
            !boundedString(option[@"id"], 256, YES) || !boundedString(option[@"label"], 4096, YES) ||
            [ids containsObject:option[@"id"]] || !checkFlags(option, @[@"enabled"])) return NO;
        [ids addObject:option[@"id"]];
    }
    return YES;
}

NSArray *PortholeNativeUIOptions(NSDictionary *field, NSDictionary *values) {
    NSString *dependency = field[@"depends_on"];
    return dependency && values[dependency] ? field[@"options_by_value"][values[dependency]] : field[@"options"];
}

static BOOL selectable(id value, NSArray *options) {
    if (!boundedString(value, 256, YES)) return NO;
    for (NSDictionary *option in options)
        if ([option[@"id"] isEqual:value]) return available(option);
    return NO;
}

static BOOL colorValue(id value, NSNumber *allowsAlpha) {
    if (![value isKindOfClass:[NSArray class]] || [value count] != 4 || !boolValue(allowsAlpha)) return NO;
    for (id component in value)
        if (!integerValue(component) || [component doubleValue] < 0 || [component doubleValue] > 65535) return NO;
    return [allowsAlpha boolValue] || [value[3] unsignedIntValue] == 65535;
}

static BOOL valueValid(NSDictionary *field, NSDictionary *values) {
    NSString *type = field[@"type"];
    id value = values[field[@"id"]];
    if ([type isEqual:@"bool"]) return boolValue(value);
    if ([type isEqual:@"color"]) return colorValue(value, field[@"alpha"]);
    if ([type isEqual:@"text"]) return boundedString(value, 4096, NO);
    if ([type isEqual:@"integer"])
        return integerValue(value) && [value compare:field[@"min"]] != NSOrderedAscending &&
            [value compare:field[@"max"]] != NSOrderedDescending;
    NSArray *options = PortholeNativeUIOptions(field, values);
    if ([type isEqual:@"choice"]) return selectable(value, options);
    if (![type isEqual:@"multi_choice"] || ![value isKindOfClass:[NSArray class]] || [value count] > options.count) return NO;
    NSMutableSet *seen = [NSMutableSet set];
    for (id choice in value) {
        if (!selectable(choice, options) || [seen containsObject:choice]) return NO;
        [seen addObject:choice];
    }
    return YES;
}

static BOOL fieldsValid(id fields, BOOL form) {
    if (![fields isKindOfClass:[NSArray class]] || [fields count] > 32 || (!form && [fields count])) return NO;
    NSMutableDictionary *byID = [NSMutableDictionary dictionary];
    NSMutableDictionary *initial = [NSMutableDictionary dictionary];
    NSArray *types = @[@"label", @"bool", @"text", @"integer", @"choice", @"multi_choice"];
    for (id field in fields) {
        if (![field isKindOfClass:[NSDictionary class]] || !boundedString(field[@"id"], 256, YES) ||
            byID[field[@"id"]] || !boundedString(field[@"label"], 4096, YES) ||
            ![types containsObject:field[@"type"]]) return NO;
        byID[field[@"id"]] = field;
        NSString *type = field[@"type"];
        NSMutableArray *keys = [NSMutableArray arrayWithArray:@[@"id", @"label", @"type"]];
        if (![type isEqual:@"label"]) {
            if (!field[@"initial"]) return NO;
            initial[field[@"id"]] = field[@"initial"];
            [keys addObject:@"initial"];
        }
        if ([type isEqual:@"integer"]) {
            [keys addObjectsFromArray:@[@"min", @"max"]];
            if (!integerValue(field[@"min"]) || !integerValue(field[@"max"]) ||
                [field[@"min"] compare:field[@"max"]] == NSOrderedDescending) return NO;
        }
        if ([type isEqual:@"choice"] || [type isEqual:@"multi_choice"]) {
            id dependency = field[@"depends_on"];
            if (dependency) {
                id branches = field[@"options_by_value"];
                [keys addObjectsFromArray:@[@"depends_on", @"options_by_value", @"invalidation"]];
                if (![type isEqual:@"choice"] || !boundedString(dependency, 256, YES) ||
                    ![branches isKindOfClass:[NSDictionary class]] || ![branches count] ||
                    [branches count] > 128 ||
                    ![@[@"preserve_value", @"preserve_index"] containsObject:field[@"invalidation"]]) return NO;
                for (NSString *branch in branches)
                    if (!boundedString(branch, 256, YES) || !optionsValid(branches[branch])) return NO;
            } else {
                [keys addObject:@"options"];
                if (!optionsValid(field[@"options"])) return NO;
            }
        }
        if (!checkKeys(field, keys)) return NO;
    }
    for (NSDictionary *field in fields) {
        NSMutableSet *seen = [NSMutableSet set];
        for (NSDictionary *node = field; node[@"depends_on"]; ) {
            if ([seen containsObject:node[@"id"]]) return NO;
            [seen addObject:node[@"id"]];
            node = byID[node[@"depends_on"]];
            if (![node[@"type"] isEqual:@"choice"]) return NO;
        }
        if (field[@"depends_on"]) {
            NSDictionary *parent = byID[field[@"depends_on"]];
            NSArray *lists = parent[@"depends_on"] ? [parent[@"options_by_value"] allValues] : @[parent[@"options"]];
            for (NSArray *list in lists)
                for (NSDictionary *option in list)
                    if (available(option) && !field[@"options_by_value"][option[@"id"]]) return NO;
        }
        if (![field[@"type"] isEqual:@"label"] && !valueValid(field, initial)) return NO;
    }
    return YES;
}

static BOOL colorFieldsValid(id fields) {
    if (![fields isKindOfClass:[NSArray class]] || [fields count] != 1) return NO;
    id field = fields[0];
    return [field isKindOfClass:[NSDictionary class]] &&
        checkKeys(field, @[@"id", @"type", @"label", @"initial", @"alpha"]) &&
        [field[@"id"] isEqual:@"color"] && [field[@"type"] isEqual:@"color"] &&
        boundedString(field[@"label"], 4096, YES) && colorValue(field[@"initial"], field[@"alpha"]);
}

static BOOL fontFieldsValid(NSArray *fields, id names) {
    if (!fieldsValid(fields, YES) || fields.count != 2 ||
        ![names isKindOfClass:[NSDictionary class]]) return NO;
    NSDictionary *face = fields[0], *size = fields[1];
    if (![face[@"id"] isEqual:@"face"] || ![face[@"type"] isEqual:@"choice"] ||
        ![size[@"id"] isEqual:@"size"] || ![size[@"type"] isEqual:@"integer"] ||
        [size[@"min"] integerValue] < 1024 || [size[@"max"] integerValue] > 524288 ||
        [names count] != [face[@"options"] count]) return NO;
    static NSString *const postScriptCharacters = @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-";
    NSCharacterSet *invalid = [[NSCharacterSet characterSetWithCharactersInString:postScriptCharacters] invertedSet];
    NSMutableSet *unique = [NSMutableSet set];
    for (NSDictionary *option in face[@"options"]) {
        NSString *name = names[option[@"id"]];
        if (!boundedString(name, 128, YES) || [name rangeOfCharacterFromSet:invalid].location != NSNotFound ||
            [unique containsObject:name]) return NO;
        [unique addObject:name];
    }
    return YES;
}

BOOL PortholeValidateNativeUIRequest(id request) {
    if (![request isKindOfClass:[NSDictionary class]] || ![NSJSONSerialization isValidJSONObject:request]) return NO;
    NSData *data = [NSJSONSerialization dataWithJSONObject:request options:0 error:NULL];
    if (!data || data.length > 262144 ||
        !checkKeys(request, @[@"request_id", @"kind", @"scope", @"owner", @"title", @"message", @"fields", @"actions", @"anchor", @"escape_action", @"postscript_names"])) return NO;
    NSString *requestID = request[@"request_id"];
    if (!boundedString(requestID, 32, YES) || requestID.length != 32 ||
        [requestID rangeOfCharacterFromSet:[[NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"] invertedSet]].location != NSNotFound) return NO;
    NSString *kind = request[@"kind"], *scope = request[@"scope"];
    BOOL popup = [kind isEqual:@"popup"], window = [scope isEqual:@"window"];
    BOOL font = [kind isEqual:@"font"];
    if (![@[@"form", @"alert", @"popup", @"color", @"font"] containsObject:kind] ||
        (!font && request[@"postscript_names"]) ||
        ![@[@"window", @"application"] containsObject:scope] ||
        (window && !boundedString(request[@"owner"], 256, YES)) ||
        (!window && (popup || request[@"owner"])) ||
        !boundedString(request[@"title"], 4096, !popup) ||
        (request[@"message"] && !boundedString(request[@"message"], 4096, NO)) ||
        !([kind isEqual:@"color"] ? colorFieldsValid(request[@"fields"]) :
            font ? fontFieldsValid(request[@"fields"], request[@"postscript_names"]) :
            fieldsValid(request[@"fields"], [kind isEqual:@"form"]))) return NO;
    id anchor = request[@"anchor"];
    if (anchor && (!popup || ![anchor isKindOfClass:[NSDictionary class]] ||
                   !checkKeys(anchor, @[@"x", @"y"]) || !integerValue(anchor[@"x"]) ||
                   !integerValue(anchor[@"y"]) || fabs([anchor[@"x"] doubleValue]) > 65536 ||
                   fabs([anchor[@"y"] doubleValue]) > 65536)) return NO;

    id actions = request[@"actions"];
    if (![actions isKindOfClass:[NSArray class]] || ![actions count] || [actions count] > 16) return NO;
    NSMutableSet *ids = [NSMutableSet set];
    NSString *escape = request[@"escape_action"];
    if (escape && (popup || !boundedString(escape, 256, YES))) return NO;
    BOOL escapeAvailable = NO;
    NSUInteger defaults = 0, cancels = 0, enabled = 0;
    for (id action in actions) {
        if (![action isKindOfClass:[NSDictionary class]] ||
            !checkKeys(action, @[@"id", @"label", @"enabled", @"default", @"cancel", @"destructive", @"checked"]) ||
            !boundedString(action[@"id"], 256, YES) || !boundedString(action[@"label"], 4096, YES) ||
            [ids containsObject:action[@"id"]] ||
            !checkFlags(action, @[@"enabled", @"default", @"cancel", @"destructive", @"checked"]) ||
            (!available(action) && ([action[@"default"] boolValue] || [action[@"cancel"] boolValue])) ||
            (!popup && action[@"checked"])) return NO;
        [ids addObject:action[@"id"]];
        defaults += [action[@"default"] boolValue];
        cancels += [action[@"cancel"] boolValue];
        enabled += available(action);
        if ([escape isEqual:action[@"id"]] && available(action)) escapeAvailable = YES;
    }
    return enabled && defaults <= 1 && cancels <= 1 && (!escape || (escapeAvailable && !cancels));
}

BOOL PortholeValidateNativeUIValues(NSDictionary *request, NSString *actionID, NSDictionary *values) {
    if (![values isKindOfClass:[NSDictionary class]]) return NO;
    BOOL accepted = NO;
    for (NSDictionary *action in request[@"actions"])
        if ([action[@"id"] isEqual:actionID] && available(action) && ![action[@"cancel"] boolValue]) accepted = YES;
    if (!accepted) return NO;
    NSUInteger fields = 0;
    for (NSDictionary *field in request[@"fields"]) {
        if ([field[@"type"] isEqual:@"label"]) continue;
        ++fields;
        if (!valueValid(field, values)) return NO;
    }
    return fields == values.count;
}
