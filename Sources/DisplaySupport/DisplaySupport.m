#import "include/DisplaySupport.h"

// These optional CoreGraphics classes have no public SDK header. Resolve them at runtime
// so a change in availability leaves regular wake and display assertions functional.
@interface CGVirtualDisplayDescriptor : NSObject
@property(nonatomic, strong) dispatch_queue_t queue;
@property(nonatomic, copy) NSString *name;
@property(nonatomic) CGPoint whitePoint, redPrimary, greenPrimary, bluePrimary;
@property(nonatomic) CGSize sizeInMillimeters;
@property(nonatomic) uint32_t maxPixelsWide, maxPixelsHigh, vendorID, productID, serialNum, serialNumber;
@end

@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(uint32_t)width height:(uint32_t)height refreshRate:(double)rate;
@end

@interface CGVirtualDisplaySettings : NSObject
@property(nonatomic) uint32_t hiDPI;
@property(nonatomic, copy) NSArray *modes;
@end

@interface CGVirtualDisplay : NSObject
@property(nonatomic, readonly) CGDirectDisplayID displayID;
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@end

@implementation AWVirtualDisplay {
    CGVirtualDisplay *_screen;
}

- (instancetype)initWithWidth:(uint32_t)width height:(uint32_t)height {
    self = [super init];
    if (!self || !width || !height || width > 4096 || height > 2560) return nil;
    @try {
        CGVirtualDisplayDescriptor *descriptor = [NSClassFromString(@"CGVirtualDisplayDescriptor") new];
        CGVirtualDisplaySettings *settings = [NSClassFromString(@"CGVirtualDisplaySettings") new];
        CGVirtualDisplayMode *mode = [[NSClassFromString(@"CGVirtualDisplayMode") alloc]
            initWithWidth:width height:height refreshRate:60];
        if (!descriptor || !settings || !mode) return nil;
        descriptor.queue = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);
        descriptor.name = @"Awake Desktop";
        descriptor.whitePoint = CGPointMake(0.3127, 0.3290);
        descriptor.redPrimary = CGPointMake(0.64, 0.33);
        descriptor.greenPrimary = CGPointMake(0.30, 0.60);
        descriptor.bluePrimary = CGPointMake(0.15, 0.06);
        descriptor.sizeInMillimeters = CGSizeMake(width * 25.4 / 110, height * 25.4 / 110);
        descriptor.maxPixelsWide = 2 * width;
        descriptor.maxPixelsHigh = 2 * height;
        descriptor.vendorID = 0x4157;
        descriptor.productID = 1;
        descriptor.serialNum = 1;
        descriptor.serialNumber = 1;
        _screen = [[NSClassFromString(@"CGVirtualDisplay") alloc] initWithDescriptor:descriptor];
        settings.hiDPI = 1;
        settings.modes = @[mode];
        if (![_screen applySettings:settings] || !_screen.displayID) return nil;
        _displayID = _screen.displayID;
        return self;
    } @catch (NSException *exception) {
        return nil;
    }
}
@end
