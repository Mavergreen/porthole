#import "PortholeAccessibilityGeometry.h"

NSRect PortholeMacRectFromRoot(NSRect rootRect, NSPoint windowRecordOrigin, NSRect windowMacFrame, CGFloat scale) {
    CGFloat w = rootRect.size.width * scale, h = rootRect.size.height * scale;
    CGFloat x = NSMinX(windowMacFrame) + (rootRect.origin.x - windowRecordOrigin.x) * scale;
    CGFloat top = NSMaxY(windowMacFrame) - (rootRect.origin.y - windowRecordOrigin.y) * scale;
    return NSMakeRect(x, top - h, w, h);
}

NSPoint PortholeRootPointFromMac(NSPoint macPoint, NSPoint windowRecordOrigin, NSRect windowMacFrame, CGFloat scale) {
    if (scale <= 0) scale = 1;
    return NSMakePoint(windowRecordOrigin.x + (macPoint.x - NSMinX(windowMacFrame)) / scale,
                       windowRecordOrigin.y + (NSMaxY(windowMacFrame) - macPoint.y) / scale);
}

// The UTF-16 index of code point `n` in `text`, clamped to its end.
static NSUInteger PortholeUTF16IndexOfCodePoint(NSString *text, NSUInteger n) {
    NSUInteger units = 0, length = text.length;
    for (NSUInteger seen = 0; seen < n && units < length; seen++) {
        unichar c = [text characterAtIndex:units];
        units += (CFStringIsSurrogateHighCharacter(c) && units + 1 < length &&
                  CFStringIsSurrogateLowCharacter([text characterAtIndex:units + 1])) ? 2 : 1;
    }
    return units;
}

// The code points in the first `units` UTF-16 units of `text` (half a pair counts as one).
static NSUInteger PortholeCodePointsBeforeUTF16(NSString *text, NSUInteger units) {
    NSUInteger at = 0, seen = 0, length = text.length;
    if (units > length) units = length;
    while (at < units) {
        unichar c = [text characterAtIndex:at];
        at += (CFStringIsSurrogateHighCharacter(c) && at + 1 < length &&
               CFStringIsSurrogateLowCharacter([text characterAtIndex:at + 1])) ? 2 : 1;
        seen++;
    }
    return seen;
}

NSRange PortholeUTF16RangeFromCodePoints(NSString *text, NSUInteger start, NSUInteger end) {
    if (end < start) end = start;
    NSUInteger from = PortholeUTF16IndexOfCodePoint(text, start);
    return NSMakeRange(from, PortholeUTF16IndexOfCodePoint(text, end) - from);
}

NSRange PortholeCodePointRangeFromUTF16(NSString *text, NSRange utf16) {
    NSUInteger start = PortholeCodePointsBeforeUTF16(text, utf16.location);
    NSUInteger end = PortholeCodePointsBeforeUTF16(text, utf16.location + utf16.length);
    return NSMakeRange(start, end - start);
}
