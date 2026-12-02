#ifndef PORTHOLE_NOTIFICATION_REPLY_H
#define PORTHOLE_NOTIFICATION_REPLY_H
#import <Foundation/Foundation.h>

// The native UI and backend enforce the same plain-text reply contract.
static inline BOOL PortholeReplyTokenValid(NSString *token) {
    if (![token isKindOfClass:[NSString class]] || token.length != 32) return NO;
    return [token rangeOfCharacterFromSet:[[NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"] invertedSet]].location == NSNotFound;
}
static inline BOOL PortholeReplyTextValid(NSString *text) {
    if (![text isKindOfClass:[NSString class]]) return NO;
    NSData *bytes = [text dataUsingEncoding:NSUTF8StringEncoding allowLossyConversion:NO];
    return bytes && bytes.length <= 65536 &&
        [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]].length &&
        [text rangeOfCharacterFromSet:[NSCharacterSet characterSetWithRange:NSMakeRange(0, 1)]].location == NSNotFound;
}

#endif
