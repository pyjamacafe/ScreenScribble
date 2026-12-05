//
//  CGVirtualDisplayPrivate.h
//  ScreenScribble
//
//  Dynamic protocol facades and ARC-safe runtime helpers for CoreGraphics'
//  private CGVirtualDisplay API (zero hard OBJC_CLASS_$_CGVirtualDisplay* linkage).
//

#ifndef CGVirtualDisplayPrivate_h
#define CGVirtualDisplayPrivate_h

#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

typedef NS_SWIFT_SENDABLE void (^SSVirtualDisplayTerminationHandler)(id _Nullable display, NSError * _Nullable error);

@protocol SSVirtualDisplayModeProtocol <NSObject>

@property (readonly, nonatomic) double refreshRate;
@property (readonly, nonatomic) unsigned int width;
@property (readonly, nonatomic) unsigned int height;

- (nullable instancetype)initWithWidth:(unsigned int)width
                                height:(unsigned int)height
                           refreshRate:(double)refreshRate;

@end

@protocol SSVirtualDisplaySettingsProtocol <NSObject>

@property (nonatomic) unsigned int hiDPI;
@property (retain, nonatomic) NSArray<id> *modes;

@end

@protocol SSVirtualDisplayDescriptorProtocol <NSObject>

@property (retain, nonatomic) dispatch_queue_t queue;
@property (retain, nonatomic) NSString *name;
@property (nonatomic) unsigned int maxPixelsWide;
@property (nonatomic) unsigned int maxPixelsHigh;
@property (nonatomic) CGSize sizeInMillimeters;
@property (nonatomic) unsigned int serialNum;
@property (nonatomic) unsigned int productID;
@property (nonatomic) unsigned int vendorID;
@property (nonatomic) CGPoint redPrimary;
@property (nonatomic) CGPoint greenPrimary;
@property (nonatomic) CGPoint bluePrimary;
@property (nonatomic) CGPoint whitePoint;
@property (copy, nonatomic, nullable) SSVirtualDisplayTerminationHandler terminationHandler;

@end

@protocol SSVirtualDisplayProtocol <NSObject>

@property (readonly, nonatomic) CGDirectDisplayID displayID;

- (nullable instancetype)initWithDescriptor:(id)descriptor;
- (BOOL)applySettings:(id)settings;

@end

/// Dynamically instantiates `CGVirtualDisplayMode` via `NSClassFromString` with exact
/// 32-bit `unsigned int` dimensions and `double` refresh rate (`@32@0:8I16I20d24`).
static inline id<SSVirtualDisplayModeProtocol> _Nullable SSCreateVirtualDisplayMode(
    unsigned int width,
    unsigned int height,
    double refreshRate
) {
    Class _Nullable cls = NSClassFromString(@"CGVirtualDisplayMode");
    if (cls == Nil || ![cls instancesRespondToSelector:@selector(initWithWidth:height:refreshRate:)]) {
        return nil;
    }
    id allocated = [cls alloc];
    return [(id<SSVirtualDisplayModeProtocol>)allocated initWithWidth:width
                                                               height:height
                                                          refreshRate:refreshRate];
}

/// Dynamically instantiates `CGVirtualDisplaySettings` via `NSClassFromString`.
static inline id<SSVirtualDisplaySettingsProtocol> _Nullable SSCreateVirtualDisplaySettings(void) {
    Class _Nullable cls = NSClassFromString(@"CGVirtualDisplaySettings");
    if (cls == Nil
        || ![cls instancesRespondToSelector:@selector(setHiDPI:)]
        || ![cls instancesRespondToSelector:@selector(setModes:)]) {
        return nil;
    }
    id instance = [[cls alloc] init];
    return (id<SSVirtualDisplaySettingsProtocol>)instance;
}

/// Dynamically instantiates `CGVirtualDisplayDescriptor` via `NSClassFromString`.
static inline id<SSVirtualDisplayDescriptorProtocol> _Nullable SSCreateVirtualDisplayDescriptor(void) {
    Class _Nullable cls = NSClassFromString(@"CGVirtualDisplayDescriptor");
    if (cls == Nil
        || ![cls instancesRespondToSelector:@selector(setQueue:)]
        || ![cls instancesRespondToSelector:@selector(setName:)]
        || ![cls instancesRespondToSelector:@selector(setMaxPixelsWide:)]
        || ![cls instancesRespondToSelector:@selector(setMaxPixelsHigh:)]
        || ![cls instancesRespondToSelector:@selector(setSizeInMillimeters:)]
        || ![cls instancesRespondToSelector:@selector(setSerialNum:)]
        || ![cls instancesRespondToSelector:@selector(setProductID:)]
        || ![cls instancesRespondToSelector:@selector(setVendorID:)]
        || ![cls instancesRespondToSelector:@selector(setRedPrimary:)]
        || ![cls instancesRespondToSelector:@selector(setGreenPrimary:)]
        || ![cls instancesRespondToSelector:@selector(setBluePrimary:)]
        || ![cls instancesRespondToSelector:@selector(setWhitePoint:)]
        || ![cls instancesRespondToSelector:@selector(setTerminationHandler:)]) {
        return nil;
    }
    id instance = [[cls alloc] init];
    return (id<SSVirtualDisplayDescriptorProtocol>)instance;
}

/// Dynamically instantiates `CGVirtualDisplay` via `NSClassFromString`.
static inline id<SSVirtualDisplayProtocol> _Nullable SSCreateVirtualDisplay(id descriptor) {
    Class _Nullable cls = NSClassFromString(@"CGVirtualDisplay");
    if (cls == Nil
        || ![cls instancesRespondToSelector:@selector(initWithDescriptor:)]
        || ![cls instancesRespondToSelector:@selector(applySettings:)]
        || ![cls instancesRespondToSelector:@selector(displayID)]) {
        return nil;
    }
    id allocated = [cls alloc];
    return [(id<SSVirtualDisplayProtocol>)allocated initWithDescriptor:descriptor];
}

static inline CGDirectDisplayID SSVirtualDisplayGetDisplayID(id display) {
    if (![display respondsToSelector:@selector(displayID)]) {
        return kCGNullDirectDisplay;
    }
    return [(id<SSVirtualDisplayProtocol>)display displayID];
}

static inline BOOL SSVirtualDisplayApplySettings(id display, id settings) {
    if (![display respondsToSelector:@selector(applySettings:)]) {
        return NO;
    }
    return [(id<SSVirtualDisplayProtocol>)display applySettings:settings];
}

NS_ASSUME_NONNULL_END

#endif /* CGVirtualDisplayPrivate_h */
