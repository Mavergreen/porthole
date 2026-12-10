#import <Cocoa/Cocoa.h>
#import <recaulk/accessibility-element.h>
#import "PortholeAccessibilityMirror.h"

@class PortholeAccessibilityCheck;

// What a Porthole window's content view offers the elements mirrored into it. (Named a11y*, not
// accessibility*, so no AppKit or Recaulk method on NSView can ever be one of them.)
@protocol PortholeAccessibilityHost <NSObject>
// The viewer's copy of the window's Linux app's tree (not retained; nil = nobody to ask).
- (PortholeAccessibilityMirror *)a11yMirror;
// The window's X window id (0 = unknown).
- (long)a11yXid;
// YES for a popup (an override-redirect X window: a menu, dropdown or completion list), whose
// Linux object is a menu, list or window found by its extents rather than a top-level frame.
- (BOOL)a11yPopup;
// The window's content's rectangle on the Mac screen.
- (NSRect)a11yScreenFrame;
// One element per ref, so an element is the same object from question to question.
- (NSMapTable *)a11yElements;
// The window's check mode and question log (PortholeAccessibilitySnapshot.h): its elements log what
// they are asked while a check is on, and refuse to act while it only looks.
- (PortholeAccessibilityCheck *)a11yCheck;
// The ref of the Linux window the view stands for, once the app has said (nil = not yet).
@property(copy) NSString *a11yWindowRef;
// The app is being asked which of its windows the view stands for.
@property BOOL a11yAttaching;
// When it was last asked (by the mirror's clock; 0 = never since the view was forgotten).
@property NSTimeInterval a11yAttachedAt;
// How many times running the app has said it has no such window.
@property NSUInteger a11yAttachMisses;
@end

// One element of a Linux app's accessibility tree, answering Mac accessibility questions from the
// viewer's copy of the tree (PortholeAccessibilityMirror), never waiting on the app. What the copy
// doesn't hold yet answers as what is held (a listed node without its record is an untitled
// AXGroup) and is fetched; the reader is told when it arrives. Actions go to the app and return at
// once. Written to 10.10's NSAccessibilityElement shape on Recaulk's stand-in, which answers 10.9's
// attribute API from it. An element the app no longer has is an empty AXUnknown.
@interface PortholeAccessibilityElement : RecaulkAccessibilityElement
// The view's element for `ref`, made the first time.
+ (instancetype)elementForRef:(NSString *)ref view:(NSView<PortholeAccessibilityHost> *)view;
@property(readonly) NSString *ref;
// Every element answers its live ref as the PortholeRef attribute, for a check to match it with the
// app's. What it is asked (accessibilityAttributeValue:, ...forParameter:, accessibilityPerformAction:)
// goes into the window's question log while a check is on. In "observe", it performs no action and
// sets no value, selected text range, selected rows or focus: each is counted as refused.
// The view is going away, or the node did: answer as gone from now on.
- (void)detach;

// Asks the app which of its windows the view stands for, then for its saved structure and, at the
// same time, warms the window's copy. Without waiting; once at a time. While the app has no such window it asks again
// by itself, soon at first (the app registers it a moment after it shows), then at most every 5 s,
// so a reader sitting on an unmatched window doesn't keep the service matching.
+ (void)attachView:(NSView<PortholeAccessibilityHost> *)view;
// Detaches the view's elements and forgets its window's ref (asked again when next needed).
+ (void)forgetView:(NSView<PortholeAccessibilityHost> *)view;

// The view's own questions.
+ (NSArray *)childrenOfView:(NSView<PortholeAccessibilityHost> *)view;
// A child's place among them (NSNotFound for none): kept, so a lookup rather than a walk.
+ (NSUInteger)indexOfChild:(id)child inView:(NSView<PortholeAccessibilityHost> *)view;
// The deepest element at a Mac screen point, or nil for nothing deeper than the view. Ignored
// elements (accessibilityIsIgnored) are passed over for their nearest ancestor that isn't, here
// and for the focus; their notifications are posted there too.
+ (id)hitTest:(NSPoint)point inView:(NSView<PortholeAccessibilityHost> *)view;
// The focused element if it is in this view's window, else nil.
+ (id)focusedElementInView:(NSView<PortholeAccessibilityHost> *)view;

// The mirror's `changed` report, for this view: posts the Mac notification on the element it is
// about (PortholeAccessibilityNotificationFor), a destroyed element goes (saying so if AppKit was
// ever handed it, in an answer or a notification, whatever it is by then), and a confirmed saved
// element takes its live ref and sends the actions it held. A focus report makes the element when
// the node is in this view's window, or with `claim` (no window says it has it). NO when it was
// about nothing of this view's.
+ (BOOL)noteChange:(NSString *)what of:(NSString *)ref inView:(NSView<PortholeAccessibilityHost> *)view
             claim:(BOOL)claim;
// A batch of the service's pushed events into the mirror. A list that changed, or a node shown or
// hidden, can move what is around it: each window that happens in is told so once
// (framesMayHaveMovedInWindow:), which costs nothing unless a tool is reading it. The focused node
// losing focus with no focus event after it in the batch is reported `blur` (through the mirror's
// `changed`), so that focus coming back to it is told again.
+ (void)applyEvents:(NSArray *)events toMirror:(PortholeAccessibilityMirror *)mirror;
@end

// The Mac notification for each of the mirror's `changed` reports (nil = none). One table, so a
// live check against VoiceOver can tune it in one place.
NSString *PortholeAccessibilityNotificationFor(NSString *what);

// Test seam: how notifications are posted (NULL = NSAccessibilityPostNotification).
extern void (*PortholeAccessibilityPostNotification)(id element, NSString *notification);
