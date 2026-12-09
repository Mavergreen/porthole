#import <Foundation/Foundation.h>

// Where a Linux app's accessibility answers land on the Mac, and how its offsets count.
//
// The Linux side reports positions in the Xvfb root's pixels (origin top left); the Mac wants
// screen points (origin bottom left). Both are placed relative to the window itself: an element's
// offset from its window's own accessibility record (`windowRecordOrigin`, the top left of that
// record's root extents) is its offset from the top left of the window's content on the Mac
// (`windowMacFrame`, the content view's rectangle on screen). So nothing depends on where X thinks
// the window is. `scale` is Mac points per Xvfb pixel: 1 today; if a Retina-class display ever
// makes it otherwise, it changes here and nowhere else.
NSRect PortholeMacRectFromRoot(NSRect rootRect, NSPoint windowRecordOrigin, NSRect windowMacFrame, CGFloat scale);
NSPoint PortholeRootPointFromMac(NSPoint macPoint, NSPoint windowRecordOrigin, NSRect windowMacFrame, CGFloat scale);

// The Linux side counts characters (code points), the Mac UTF-16 units. Offsets past the end of
// `text` clamp to it.
NSRange PortholeUTF16RangeFromCodePoints(NSString *text, NSUInteger start, NSUInteger end);
// The inverse: location is the start in code points, length the code points covered.
NSRange PortholeCodePointRangeFromUTF16(NSString *text, NSRange utf16);
