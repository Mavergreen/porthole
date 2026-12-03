#import "PortholeFontDirectory.h"
#import <CoreText/CoreText.h>

void PortholeRegisterSharedFonts(NSString *directory) {
    if (![directory isAbsolutePath]) return;
    NSURL *root = [NSURL fileURLWithPath:directory isDirectory:YES];
    NSArray *entries = [[NSFileManager defaultManager] contentsOfDirectoryAtURL:root
        includingPropertiesForKeys:@[NSURLIsRegularFileKey] options:NSDirectoryEnumerationSkipsHiddenFiles error:NULL];
    NSSet *supported = [NSSet setWithArray:@[@"ttf", @"otf", @"ttc"]];
    for (NSURL *entry in entries) {
        NSNumber *regular = nil;
        if (![supported containsObject:entry.pathExtension.lowercaseString] ||
            ![entry getResourceValue:&regular forKey:NSURLIsRegularFileKey error:NULL] || !regular.boolValue)
            continue;
        CTFontManagerRegisterFontsForURL((CFURLRef)entry, kCTFontManagerScopeProcess, NULL);
    }
}
