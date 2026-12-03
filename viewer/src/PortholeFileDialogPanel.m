#import "PortholeFileDialogPanel.h"
#import "PortholeFileDialogRequest.h"
#import <CoreServices/CoreServices.h>
#include <fnmatch.h>
#include <sys/stat.h>

BOOL PortholeFileDialogFilterMatchesURL(NSArray *filter, NSURL *url) {
 NSNumber *directory=nil; [url getResourceValue:&directory forKey:NSURLIsDirectoryKey error:NULL];
 if ([directory boolValue]) return YES;
 for (NSArray *rule in filter[1]) {
  NSString *pattern=rule[1];
  if ([rule[0] intValue]==0) {
   if (fnmatch(pattern.UTF8String,url.lastPathComponent.UTF8String,0)==0) return YES;
  } else {
   if ([pattern isEqual:@"*/*"]) return YES;
   NSString *actual=nil; [url getResourceValue:&actual forKey:NSURLTypeIdentifierKey error:NULL];
   if (!actual) continue;
   if ([pattern hasSuffix:@"/*"]) {
    CFStringRef mime=UTTypeCopyPreferredTagWithClass((CFStringRef)actual,kUTTagClassMIMEType);
    BOOL match=mime && [(NSString *)mime hasPrefix:[pattern substringToIndex:pattern.length-1]];
    if (mime) CFRelease(mime);
    if (match) return YES;
   } else {
    CFStringRef expected=UTTypeCreatePreferredIdentifierForTag(kUTTagClassMIMEType,(CFStringRef)pattern,NULL);
    BOOL match=expected && UTTypeConformsTo((CFStringRef)actual,expected);
    if (expected) CFRelease(expected); if (match) return YES;
   }
  }
 }
 return NO;
}

@interface PortholeManagedPathMapper : NSObject <PortholePathMapper>
@end
@implementation PortholeManagedPathMapper
- (NSURL *)nativeURLForClientLocation:(NSString *)location { return PortholeMacURLForLinuxPath(location); }
- (NSString *)clientLocationForNativeURL:(NSURL *)url { return PortholeLinuxFileURI(url); }
@end

static NSSavePanel *createPanel(NSDictionary *request, id<PortholePathMapper> mapper) {
 NSDictionary *options=request[@"options"]?:@{};
 BOOL save=[request[@"operation"] isEqual:@"SaveFile"];
 NSSavePanel *panel=save ? [NSSavePanel savePanel] : [NSOpenPanel openPanel];
 if (!save) {
  NSOpenPanel *open=(id)panel;
  BOOL directory=[request[@"operation"] isEqual:@"SaveFiles"] || [options[@"directory"] boolValue];
  open.canChooseDirectories=options[@"choose_directories"]?[options[@"choose_directories"] boolValue]:directory;
  open.canChooseFiles=options[@"choose_files"]?[options[@"choose_files"] boolValue]:!directory;
  open.allowsMultipleSelection=[request[@"operation"] isEqual:@"OpenFile"] && [options[@"multiple"] boolValue];
  open.resolvesAliases=YES;
 }
 if (save && [options[@"default_extension"] length]) {
  NSString *extension=options[@"default_extension"];
  if ([extension hasPrefix:@"."]) extension=[extension substringFromIndex:1];
  if (extension.length) { panel.allowedFileTypes=@[extension]; panel.allowsOtherFileTypes=YES; }
 }
 panel.canCreateDirectories=YES; panel.showsTagField=NO;
 panel.title=request[@"title"]?:@"";
 if ([options[@"accept_label"] length]) panel.prompt=[options[@"accept_label"] stringByReplacingOccurrencesOfString:@"_" withString:@""];
 NSURL *current=[mapper nativeURLForClientLocation:options[@"current_file"]];
 NSURL *folder=[mapper nativeURLForClientLocation:options[@"current_folder"]];
 if (current) { panel.directoryURL=[current URLByDeletingLastPathComponent]; if (save) panel.nameFieldStringValue=current.lastPathComponent; }
 else if (folder) panel.directoryURL=folder;
 if (save && [options[@"current_name"] length]) panel.nameFieldStringValue=options[@"current_name"];
 return panel;
}
NSSavePanel *PortholeCreateFileDialogPanel(NSDictionary *request) {
 return createPanel(request, [[[PortholeManagedPathMapper alloc] init] autorelease]);
}
NSArray *PortholeFileDialogLocations(NSDictionary *request, NSArray *urls, id<PortholePathMapper> mapper) {
 if (!urls.count) return nil;
 NSMutableArray *uris=[NSMutableArray array];
 if ([request[@"operation"] isEqual:@"SaveFiles"]) {
  if (urls.count!=1) return nil;
  NSURL *folder=urls[0]; if (![mapper clientLocationForNativeURL:folder]) return nil;
  NSNumber *caseSensitive=nil;
  [folder getResourceValue:&caseSensitive forKey:NSURLVolumeSupportsCaseSensitiveNamesKey error:NULL];
  NSString *(^key)(NSString *)=^NSString *(NSString *value) {
   NSString *canonical=[value precomposedStringWithCanonicalMapping];
   return [caseSensitive boolValue]?canonical:[canonical stringByFoldingWithOptions:NSCaseInsensitiveSearch locale:[NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"]];
  };
  NSMutableSet *reserved=[NSMutableSet set];
  for (NSString *name in request[@"options"][@"files"]) {
   NSString *candidate=name; NSUInteger counter=0;
   struct stat occupied;
   while ([reserved containsObject:key(candidate)] || lstat([[folder.path stringByAppendingPathComponent:candidate] fileSystemRepresentation],&occupied)==0) {
    if (++counter>10000) return nil;
    NSString *ext=name.pathExtension, *base=ext.length?[name stringByDeletingPathExtension]:name;
    candidate=[NSString stringWithFormat:@"%@ (%lu)%@%@",base,(unsigned long)counter,ext.length?@".":@"",ext];
   }
   [reserved addObject:key(candidate)];
   NSString *uri=[mapper clientLocationForNativeURL:[folder URLByAppendingPathComponent:candidate]]; if (!uri) return nil;
   [uris addObject:uri];
  }
 } else {
  for (NSURL *url in urls) { NSString *uri=[mapper clientLocationForNativeURL:url]; if (!uri) return nil; [uris addObject:uri]; }
 }
 return uris;
}
NSArray *PortholeFileDialogURIs(NSDictionary *request, NSArray *urls) {
 return PortholeFileDialogLocations(request, urls, [[[PortholeManagedPathMapper alloc] init] autorelease]);
}
@interface PortholeSheetScrim : NSView
@end
@implementation PortholeSheetScrim
- (void)drawRect:(NSRect)rect {
 [[NSColor colorWithCalibratedWhite:0 alpha:0.22] setFill];
 NSRectFillUsingOperation(rect, NSCompositeSourceOver);
}
@end

@interface PortholeFileDialogPanel () {
 id<PortholePathMapper> _mapper;
 NSSavePanel *_panel;
 NSAlert *_choiceAlert;
 NSView *_scrim;
 NSPopUpButton *_groupMenu, *_itemMenu;
 NSDictionary *_request;
 NSArray *_filters;
 NSPopUpButton *_filterMenu;
 NSMutableArray *_choiceControls;
 void (^_completion)(NSUInteger,NSDictionary *);
}
@end
@implementation PortholeFileDialogPanel
- (instancetype)init {
 return [self initWithPathMapper:[[[PortholeManagedPathMapper alloc] init] autorelease]];
}
- (instancetype)initWithPathMapper:(id<PortholePathMapper>)mapper {
 if ((self = [super init])) _mapper = [mapper retain];
 return self;
}
- (void)addLabel:(NSString *)title view:(NSView *)view y:(CGFloat)y {
 NSTextField *label=[[[NSTextField alloc] initWithFrame:NSMakeRect(0,y,140,24)] autorelease];
 label.stringValue=title; label.editable=NO; label.selectable=NO; label.bordered=NO; label.drawsBackground=NO;
 [view addSubview:label];
}
- (void)selectFilter:(id)sender {
 if (!_filterMenu || !_filters.count) return;
 NSArray *filter=_filters[_filterMenu.indexOfSelectedItem]; NSMutableArray *types=[NSMutableArray array];
 for (NSArray *rule in filter[1]) {
  NSString *pattern=rule[1];
  if ([rule[0] intValue]==1) {
   if ([pattern rangeOfString:@"*"].location!=NSNotFound) { [types removeAllObjects]; break; }
   CFStringRef uti=UTTypeCreatePreferredIdentifierForTag(kUTTagClassMIMEType,(CFStringRef)pattern,NULL);
   if (uti) { [types addObject:(id)uti]; CFRelease(uti); }
  } else if ([pattern hasPrefix:@"*."] && [[pattern substringFromIndex:2] rangeOfCharacterFromSet:[NSCharacterSet characterSetWithCharactersInString:@".*?[]/"]].location==NSNotFound) [types addObject:[pattern substringFromIndex:2]];
  else { [types removeAllObjects]; break; }
 }
 _panel.allowedFileTypes=types.count?types:nil; _panel.allowsOtherFileTypes=YES;
 [_panel validateVisibleColumns];
}
- (void)configureAccessories {
 NSMutableArray *filters=[NSMutableArray arrayWithArray:_request[@"options"][@"filters"]?:@[]];
 NSArray *current=_request[@"options"][@"current_filter"];
 if (current && ![filters containsObject:current]) [filters insertObject:current atIndex:0];
 _filters=[filters copy]; _choiceControls=[NSMutableArray new];
 NSArray *choices=_request[@"options"][@"choices"]?:@[];
 NSUInteger rows=choices.count+(_filters.count?1:0); if (!rows) return;
 NSView *accessory=[[[NSView alloc] initWithFrame:NSMakeRect(0,0,440,rows*30)] autorelease];
 CGFloat y=(rows-1)*30;
 if (_filters.count) {
  [self addLabel:@"Format:" view:accessory y:y];
  _filterMenu=[[NSPopUpButton alloc] initWithFrame:NSMakeRect(145,y,290,26) pullsDown:NO];
  for (NSArray *filter in _filters) [_filterMenu addItemWithTitle:filter[0]];
  if (current) [_filterMenu selectItemAtIndex:[_filters indexOfObject:current]];
  _filterMenu.target=self; _filterMenu.action=@selector(selectFilter:); [accessory addSubview:_filterMenu]; y-=30;
 }
 for (NSArray *choice in choices) {
  [self addLabel:choice[1] view:accessory y:y];
  NSControl *control;
  if ([choice[2] count]) {
   NSPopUpButton *menu=[[[NSPopUpButton alloc] initWithFrame:NSMakeRect(145,y,290,26) pullsDown:NO] autorelease];
   for (NSArray *option in choice[2]) { [menu addItemWithTitle:option[1]]; [[menu lastItem] setRepresentedObject:option[0]]; if ([option[0] isEqual:choice[3]]) [menu selectItem:[menu lastItem]]; }
   control=menu;
  } else {
   NSButton *button=[[[NSButton alloc] initWithFrame:NSMakeRect(145,y,28,24)] autorelease]; [button setButtonType:NSSwitchButton]; button.title=@""; button.state=[choice[3] isEqual:@"true"]?NSOnState:NSOffState; control=button;
  }
  [accessory addSubview:control]; [_choiceControls addObject:control]; y-=30;
 }
 _panel.accessoryView=accessory; [self selectFilter:nil];
}
- (BOOL)panel:(id)sender shouldEnableURL:(NSURL *)url {
 NSNumber *directory=nil; [url getResourceValue:&directory forKey:NSURLIsDirectoryKey error:NULL];
 if ([directory boolValue] || !_filters.count || !_filterMenu) return YES;
 return PortholeFileDialogFilterMatchesURL(_filters[_filterMenu.indexOfSelectedItem],url);
}
- (NSDictionary *)results {
 NSArray *urls=[_panel isKindOfClass:[NSOpenPanel class]]?[(NSOpenPanel *)_panel URLs]:@[_panel.URL];
 NSArray *uris=PortholeFileDialogLocations(_request,urls,_mapper); if (!uris.count) return nil;
 NSMutableDictionary *result=[NSMutableDictionary dictionaryWithObject:uris forKey:@"uris"];
 NSMutableArray *choices=[NSMutableArray array]; NSArray *options=_request[@"options"][@"choices"]?:@[];
 for (NSUInteger i=0;i<options.count;i++) {
  id control=_choiceControls[i]; NSString *value=[control isKindOfClass:[NSPopUpButton class]]?[[control selectedItem] representedObject]:([control state]==NSOnState?@"true":@"false");
  [choices addObject:@[options[i][0],value?:@""]];
 }
 if (choices.count) result[@"choices"]=choices;
 if (_filterMenu) result[@"current_filter"]=_filters[_filterMenu.indexOfSelectedItem];
 result[@"writable"]=@(![_request[@"operation"] isEqual:@"OpenFile"]);
 return result;
}
- (void)updateChoiceItems:(id)sender {
 NSInteger index = MAX(0, _itemMenu.indexOfSelectedItem);
 NSArray *group = _groupMenu.selectedItem.representedObject;
 [_itemMenu removeAllItems];
 for (NSArray *item in group[2]) {
  [_itemMenu addItemWithTitle:item[1]];
  _itemMenu.lastItem.representedObject = item[0];
 }
 [_itemMenu selectItemAtIndex:MIN(index, _itemMenu.numberOfItems-1)];
}
- (void)beginChoiceSheetForParent:(NSWindow *)parent {
 NSDictionary *options = _request[@"options"];
 _choiceAlert = [NSAlert new];
 _choiceAlert.messageText = _request[@"title"];
 _choiceAlert.informativeText = options[@"message"];
 [_choiceAlert addButtonWithTitle:options[@"accept_label"]];
 NSButton *cancel = [_choiceAlert addButtonWithTitle:options[@"cancel_label"]];
 cancel.keyEquivalent = @"\e";

 NSView *content = [[[NSView alloc] initWithFrame:NSMakeRect(0,0,340,64)] autorelease];
 [self addLabel:options[@"item_label"] view:content y:36];
 [self addLabel:options[@"group_label"] view:content y:4];
 _itemMenu = [[[NSPopUpButton alloc] initWithFrame:NSMakeRect(145,36,190,26) pullsDown:NO] autorelease];
 _groupMenu = [[[NSPopUpButton alloc] initWithFrame:NSMakeRect(145,4,190,26) pullsDown:NO] autorelease];
 [_itemMenu accessibilitySetOverrideValue:options[@"item_label"] forAttribute:NSAccessibilityDescriptionAttribute];
 [_groupMenu accessibilitySetOverrideValue:options[@"group_label"] forAttribute:NSAccessibilityDescriptionAttribute];
 [content addSubview:_itemMenu];
 [content addSubview:_groupMenu];
 _groupMenu.target = self;
 _groupMenu.action = @selector(updateChoiceItems:);
 NSArray *selected = options[@"selected"];
 for (NSArray *group in options[@"groups"]) {
  [_groupMenu addItemWithTitle:group[1]];
  _groupMenu.lastItem.representedObject = group;
  if ([group[0] isEqual:selected[0]]) [_groupMenu selectItem:_groupMenu.lastItem];
 }
 [self updateChoiceItems:nil];
 for (NSMenuItem *item in _itemMenu.itemArray)
  if ([item.representedObject isEqual:selected[1]]) [_itemMenu selectItem:item];
 _choiceAlert.accessoryView = content;

 NSView *parentView = parent.contentView;
 _scrim = [[PortholeSheetScrim alloc] initWithFrame:parentView.bounds];
 _scrim.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
 [parentView addSubview:_scrim positioned:NSWindowAbove relativeTo:nil];
 NSAlert *expected = _choiceAlert;
 [_choiceAlert beginSheetModalForWindow:parent completionHandler:^(NSModalResponse response) {
  if (_choiceAlert != expected || !_completion) return;
  void (^completion)(NSUInteger,NSDictionary *) = [_completion copy];
  BOOL accepted = response == NSAlertFirstButtonReturn;
  NSArray *group = _groupMenu.selectedItem.representedObject;
  NSDictionary *result = accepted ? [@{@"selected":@[group[0],_itemMenu.selectedItem.representedObject]} retain] : nil;
  [self clear];
  completion(accepted ? 0 : 1, result ?: @{});
  [result release];
  [completion release];
 }];
}
- (void)clear {
 [_scrim removeFromSuperview]; [_scrim release]; _scrim=nil;
 [_choiceAlert release]; _choiceAlert=nil; _groupMenu=nil; _itemMenu=nil;
 _panel.delegate=nil; [_panel release]; _panel=nil; [_request release]; _request=nil;
 [_filters release]; _filters=nil; [_filterMenu release]; _filterMenu=nil; [_choiceControls release]; _choiceControls=nil;
 [_completion release]; _completion=nil;
}
- (void)beginRequest:(NSDictionary *)request parent:(NSWindow *)parent completion:(void (^)(NSUInteger,NSDictionary *))completion {
 [self cancel];
 if ([request[@"operation"] isEqual:@"SelectPair"]) {
  if (!parent || parent.attachedSheet) { completion(2, @{}); return; }
  _request=[request retain]; _completion=[completion copy];
  [self beginChoiceSheetForParent:parent];
  return;
 }
 _request=[request retain]; _completion=[completion copy];
 _panel=[createPanel(request,_mapper) retain]; _panel.delegate=self; [self configureAccessories];
 NSSavePanel *expected=_panel;
 void (^done)(NSInteger)=^(NSInteger response) {
  if (!_completion || _panel!=expected) return;
  void (^callback)(NSUInteger,NSDictionary *)=[_completion copy];
  NSDictionary *result=response==NSFileHandlingPanelOKButton?[[self results] retain]:nil;
  NSUInteger status=response==NSFileHandlingPanelOKButton?(result?0:2):1;
  [self clear]; callback(status,result?:@{}); [callback release]; [result release];
 };
 [NSApp activateIgnoringOtherApps:YES];
 if (parent && (!_request[@"options"][@"modal"] || [_request[@"options"][@"modal"] boolValue])) [_panel beginSheetModalForWindow:parent completionHandler:done];
 else [_panel beginWithCompletionHandler:done];
}
- (void)cancel {
 if (_choiceAlert) {
  NSAlert *alert = [_choiceAlert retain];
  [self clear];
  NSWindow *sheet = alert.window;
  [sheet.sheetParent endSheet:sheet returnCode:NSAlertSecondButtonReturn];
  [sheet orderOut:nil];
  [alert release];
  return;
 }
 if (!_panel) return;
 // Retain across AppKit's callback; clear the completion before dismissing.
 NSSavePanel *panel=[_panel retain]; [self clear];
 if (panel.sheetParent) [panel.sheetParent endSheet:panel returnCode:NSFileHandlingPanelCancelButton];
 else [panel cancel:nil]; [panel orderOut:nil]; [panel release];
}
- (void)dealloc { [self cancel]; [_mapper release]; [super dealloc]; }
@end
