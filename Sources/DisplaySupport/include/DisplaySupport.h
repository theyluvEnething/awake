#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Retaining this object keeps a temporary display connected to WindowServer.
@interface AWVirtualDisplay : NSObject
@property(nonatomic, readonly) CGDirectDisplayID displayID;
- (nullable instancetype)initWithWidth:(uint32_t)width height:(uint32_t)height;
- (instancetype)init NS_UNAVAILABLE;
@end

NS_ASSUME_NONNULL_END
