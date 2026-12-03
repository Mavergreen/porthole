#import <Foundation/Foundation.h>

BOOL PortholeValidateNativeUIRequest(id request);
BOOL PortholeValidateNativeUIValues(NSDictionary *request, NSString *actionID, NSDictionary *values);
NSArray *PortholeNativeUIOptions(NSDictionary *field, NSDictionary *values);
