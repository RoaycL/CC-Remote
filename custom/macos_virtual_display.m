#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <dispatch/dispatch.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <unistd.h>

// Declare selector signatures for ARC and the struct arguments. Classes are
// looked up by name, so the binary has no references to private class symbols.
@protocol MdVirtualDisplayMethods <NSObject>
- (void)setName:(NSString *)name;
- (void)setVendorID:(unsigned int)vendor;
- (void)setProductID:(unsigned int)product;
- (void)setSerialNum:(unsigned int)serial;
- (void)setSerialNumber:(unsigned int)serial;
- (void)setMaxPixelsWide:(unsigned int)width;
- (void)setMaxPixelsHigh:(unsigned int)height;
- (void)setSizeInMillimeters:(CGSize)size;
- (void)setWhitePoint:(CGPoint)point;
- (void)setRedPrimary:(CGPoint)point;
- (void)setGreenPrimary:(CGPoint)point;
- (void)setBluePrimary:(CGPoint)point;
- (void)setDispatchQueue:(dispatch_queue_t)queue;
- (void)setQueue:(dispatch_queue_t)queue;
- (void)setTerminationHandler:(void (^)(id, id))handler;
- (void)setHiDPI:(unsigned int)hiDPI;
- (void)setModes:(NSArray *)modes;
- (id)initWithWidth:(unsigned int)width height:(unsigned int)height refreshRate:(double)rate;
- (id)initWithDescriptor:(id)descriptor;
- (BOOL)applySettings:(id)settings;
- (CGDirectDisplayID)displayID;
@end

// The owning reference and all private instance messages stay on the main
// queue. The Aqua server's tray event loop services that queue.
static id gDisplay;
static _Atomic(CGDirectDisplayID) gDisplayID;

void MdVirtualDisplayOnMain(void (*run)(void *), void *context) {
    dispatch_async(dispatch_get_main_queue(), ^{
        @autoreleasepool {
            run(context);
        }
    });
}

bool MdVirtualDisplayMayCreate(void) {
    if (@available(macOS 12.0, *)) {
        return geteuid() != 0;
    }
    return false;
}

CGDirectDisplayID MdVirtualDisplayId(void) {
    return atomic_load(&gDisplayID);
}

bool MdVirtualDisplayIsActive(CGDirectDisplayID displayID) {
    return CGDisplayIsActive(displayID) != 0;
}

void MdVirtualDisplayDestroy(void) {
    gDisplay = nil;
    atomic_store(&gDisplayID, 0);
}

static CGDirectDisplayID CreateVirtualDisplay(void) {
    if (gDisplay || !MdVirtualDisplayMayCreate()) {
        return MdVirtualDisplayId();
    }

    Class displayClass = NSClassFromString(@"CGVirtualDisplay");
    Class descriptorClass = NSClassFromString(@"CGVirtualDisplayDescriptor");
    Class settingsClass = NSClassFromString(@"CGVirtualDisplaySettings");
    Class modeClass = NSClassFromString(@"CGVirtualDisplayMode");
    if (!displayClass || !descriptorClass || !settingsClass || !modeClass ||
        ![displayClass instancesRespondToSelector:@selector(initWithDescriptor:)] ||
        ![displayClass instancesRespondToSelector:@selector(applySettings:)] ||
        ![displayClass instancesRespondToSelector:@selector(displayID)] ||
        ![modeClass instancesRespondToSelector:@selector(initWithWidth:height:refreshRate:)]) {
        return 0;
    }

    id<MdVirtualDisplayMethods> descriptor = [[descriptorClass alloc] init];
    const SEL descriptorSetters[] = {
        @selector(setName:), @selector(setVendorID:), @selector(setProductID:),
        @selector(setSerialNum:), @selector(setMaxPixelsWide:), @selector(setMaxPixelsHigh:),
        @selector(setSizeInMillimeters:), @selector(setWhitePoint:), @selector(setRedPrimary:),
        @selector(setGreenPrimary:), @selector(setBluePrimary:), @selector(setTerminationHandler:),
    };
    for (size_t i = 0; i < sizeof(descriptorSetters) / sizeof(descriptorSetters[0]); i++) {
        if (![descriptor respondsToSelector:descriptorSetters[i]]) {
            return 0;
        }
    }
    if ([descriptor respondsToSelector:@selector(setDispatchQueue:)]) {
        [descriptor setDispatchQueue:dispatch_get_main_queue()];
    } else if ([descriptor respondsToSelector:@selector(setQueue:)]) {
        [descriptor setQueue:dispatch_get_main_queue()];
    } else {
        return 0;
    }

    [descriptor setName:NSProcessInfo.processInfo.processName];
    [descriptor setVendorID:0xCC01];
    [descriptor setProductID:1];
    [descriptor setSerialNum:0x4D445644];
    if ([descriptor respondsToSelector:@selector(setSerialNumber:)]) {
        [descriptor setSerialNumber:0x4D445644];
    }
    [descriptor setMaxPixelsWide:2560];
    [descriptor setMaxPixelsHigh:1440];
    [descriptor setSizeInMillimeters:CGSizeMake(527, 296)];
    [descriptor setWhitePoint:CGPointMake(0.3127, 0.3290)];
    [descriptor setRedPrimary:CGPointMake(0.6400, 0.3300)];
    [descriptor setGreenPrimary:CGPointMake(0.3000, 0.6000)];
    [descriptor setBluePrimary:CGPointMake(0.1500, 0.0600)];
    [descriptor setTerminationHandler:^(__unused id sender, id terminated) {
        if (gDisplay && gDisplay == terminated) {
            MdVirtualDisplayDestroy();
        }
    }];

    id<MdVirtualDisplayMethods> settings = [[settingsClass alloc] init];
    if (![settings respondsToSelector:@selector(setHiDPI:)] ||
        ![settings respondsToSelector:@selector(setModes:)]) {
        return 0;
    }
    NSMutableArray *modes = [NSMutableArray array];
    const unsigned int sizes[][2] = {{1920, 1080}, {1280, 720}, {1600, 900}, {2560, 1440}};
    for (size_t i = 0; i < sizeof(sizes) / sizeof(sizes[0]); i++) {
        id mode = [(id<MdVirtualDisplayMethods>)[modeClass alloc]
            initWithWidth:sizes[i][0] height:sizes[i][1] refreshRate:60.0];
        if (!mode) {
            return 0;
        }
        [modes addObject:mode];
    }
    [settings setHiDPI:0];
    [settings setModes:modes];

    id<MdVirtualDisplayMethods> display = [(id<MdVirtualDisplayMethods>)[displayClass alloc]
        initWithDescriptor:descriptor];
    if (!display || ![display applySettings:settings]) {
        return 0;
    }
    CGDirectDisplayID displayID = [display displayID];
    if (displayID != 0) {
        gDisplay = display;
        atomic_store(&gDisplayID, displayID);
    }
    return displayID;
}

CGDirectDisplayID MdVirtualDisplayCreate(void) {
    @try {
        return CreateVirtualDisplay();
    } @catch (__unused NSException *exception) {
        return 0;
    }
}
