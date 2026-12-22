#import "RLTrollLocationSimulator.h"
#import <CoreLocation/CoreLocation.h>
#import <dlfcn.h>
#import <objc/message.h>

typedef struct __SecTask *RLSecTaskRef;
typedef RLSecTaskRef (*RLSecTaskCreateFromSelfFn)(CFAllocatorRef allocator);
typedef CFTypeRef (*RLSecTaskCopyValueForEntitlementFn)(RLSecTaskRef task, CFStringRef entitlement, CFErrorRef *error);

static BOOL RLProcessHasBooleanEntitlement(NSString *entitlement) {
    static RLSecTaskCreateFromSelfFn createFromSelf = NULL;
    static RLSecTaskCopyValueForEntitlementFn copyValue = NULL;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        void *handle = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_LAZY | RTLD_LOCAL);
        if (handle) {
            createFromSelf = (RLSecTaskCreateFromSelfFn)dlsym(handle, "SecTaskCreateFromSelf");
            copyValue = (RLSecTaskCopyValueForEntitlementFn)dlsym(handle, "SecTaskCopyValueForEntitlement");
        }
    });
    if (!createFromSelf || !copyValue) {
        return NO;
    }
    RLSecTaskRef task = createFromSelf(kCFAllocatorDefault);
    if (!task) {
        return NO;
    }
    CFTypeRef value = copyValue(task, (__bridge CFStringRef)entitlement, NULL);
    CFRelease(task);
    if (!value) {
        return NO;
    }
    BOOL granted = NO;
    if (CFGetTypeID(value) == CFBooleanGetTypeID()) {
        granted = CFBooleanGetValue((CFBooleanRef)value) ? YES : NO;
    }
    CFRelease(value);
    return granted;
}

static NSError *RLTrollSimError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:@"dev.reloc.trollstore.sim"
                               code:code
                           userInfo:@{NSLocalizedDescriptionKey: message}];
}

@interface RLTrollLocationSimulator () {
    dispatch_queue_t _queue;
    id _manager;
    BOOL _simulationRunning;
    CLLocation *_lastSimulatedLocation;
}
@end

@implementation RLTrollLocationSimulator

+ (instancetype)sharedSimulator {
    static RLTrollLocationSimulator *shared = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        shared = [[self alloc] init];
    });
    return shared;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _queue = dispatch_queue_create("dev.reloc.trollstore.clsim", DISPATCH_QUEUE_SERIAL);
        _simulationRunning = NO;
    }
    return self;
}

+ (BOOL)hasSimulationEntitlement {
    static BOOL cached = NO;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        cached = RLProcessHasBooleanEntitlement(@"com.apple.locationd.simulation");
    });
    return cached;
}

+ (BOOL)isSimulationAvailable {
    if (![self hasSimulationEntitlement]) {
        return NO;
    }
    Class cls = NSClassFromString(@"CLSimulationManager");
    if (!cls) {
        return NO;
    }
    return [cls instancesRespondToSelector:NSSelectorFromString(@"appendSimulatedLocation:")]
        && [cls instancesRespondToSelector:NSSelectorFromString(@"startLocationSimulation")]
        && [cls instancesRespondToSelector:NSSelectorFromString(@"stopLocationSimulation")]
        && [cls instancesRespondToSelector:NSSelectorFromString(@"clearSimulatedLocations")]
        && [cls instancesRespondToSelector:NSSelectorFromString(@"flush")];
}

+ (BOOL)canToggleLocationServices {
    static BOOL cached = NO;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        SEL sel = NSSelectorFromString(@"setLocationServicesEnabled:");
        BOOL hasSelector = [CLLocationManager respondsToSelector:sel];
        BOOL hasEntitlement = RLProcessHasBooleanEntitlement(@"com.apple.locationd.authorizeapplications");
        cached = (hasSelector && hasEntitlement);
    });
    return cached;
}

+ (BOOL)setLocationServicesEnabled:(BOOL)enabled {
    if (![self canToggleLocationServices]) {
        return NO;
    }
    SEL sel = NSSelectorFromString(@"setLocationServicesEnabled:");
    @try {
        ((void (*)(id, SEL, BOOL))objc_msgSend)([CLLocationManager class], sel, enabled);
        return YES;
    } @catch (NSException *exception) {
        return NO;
    }
}

- (id _Nullable)ensureManagerLockedWithError:(NSError **)error {
    if (_manager) {
        return _manager;
    }
    if (![RLTrollLocationSimulator hasSimulationEntitlement]) {
        if (error) {
            *error = RLTrollSimError(1, @"Missing TrollStore entitlement (com.apple.locationd.simulation). Install the .tipa with TrollStore.");
        }
        return nil;
    }
    Class cls = NSClassFromString(@"CLSimulationManager");
    if (!cls) {
        if (error) {
            *error = RLTrollSimError(2, @"CLSimulationManager is unavailable on this iOS runtime.");
        }
        return nil;
    }
    @try {
        _manager = [[cls alloc] init];
    } @catch (NSException *exception) {
        if (error) {
            *error = RLTrollSimError(3, exception.reason ?: exception.name);
        }
        return nil;
    }
    if (!_manager) {
        if (error) {
            *error = RLTrollSimError(3, @"Failed to initialize CLSimulationManager.");
        }
    }
    return _manager;
}

- (CLLocation *)buildLocationWithLatitude:(double)latitude
                                longitude:(double)longitude
                                 altitude:(double)altitude
                       horizontalAccuracy:(double)horizontalAccuracy
                         verticalAccuracy:(double)verticalAccuracy
                                 speedMps:(double)speedMps
                            courseDegrees:(double)courseDegrees {
    CLLocationCoordinate2D coord = CLLocationCoordinate2DMake(latitude, longitude);
    double hAcc = (isfinite(horizontalAccuracy) && horizontalAccuracy > 0.0) ? horizontalAccuracy : 5.0;
    double vAcc = (isfinite(verticalAccuracy) && verticalAccuracy > 0.0) ? verticalAccuracy : 4.0;
    double spd = (isfinite(speedMps) && speedMps >= 0.0) ? speedMps : 0.0;
    BOOL moving = (spd >= 0.05);
    double crs = (moving && isfinite(courseDegrees) && courseDegrees >= 0.0) ? fmod(courseDegrees, 360.0) : -1.0;
    if (crs < 0.0 && moving && isfinite(courseDegrees)) {
        crs = fmod(fmod(courseDegrees, 360.0) + 360.0, 360.0);
    }
    double courseAcc = moving ? 10.0 : -1.0;
    double speedAcc = moving ? 0.5 : -1.0;
    return [[CLLocation alloc] initWithCoordinate:coord
                                         altitude:isfinite(altitude) ? altitude : 10.0
                               horizontalAccuracy:hAcc
                                 verticalAccuracy:vAcc
                                           course:crs
                                   courseAccuracy:courseAcc
                                            speed:spd
                                    speedAccuracy:speedAcc
                                        timestamp:[NSDate date]];
}

- (void)configureBehaviorLocked:(id)mgr {
    @try {
        SEL deliverySel = NSSelectorFromString(@"setLocationDeliveryBehavior:");
        if ([mgr respondsToSelector:deliverySel]) {
            ((void (*)(id, SEL, uint8_t))objc_msgSend)(mgr, deliverySel, (uint8_t)2);
        }
        SEL repeatSel = NSSelectorFromString(@"setLocationRepeatBehavior:");
        if ([mgr respondsToSelector:repeatSel]) {
            ((void (*)(id, SEL, uint8_t))objc_msgSend)(mgr, repeatSel, (uint8_t)1);
        }
        SEL intervalSel = NSSelectorFromString(@"setLocationInterval:");
        if ([mgr respondsToSelector:intervalSel]) {
            ((void (*)(id, SEL, double))objc_msgSend)(mgr, intervalSel, 1.0);
        }
    } @catch (NSException *exception) {
        // Ignore optional behavior tuning if a specific iOS build differs.
    }
}

- (void)pushSignificantChangeIfSupportedLocked:(id)mgr location:(CLLocation *)location {
    SEL sigSel = NSSelectorFromString(@"simulateSignificantLocationChange:");
    if ([mgr respondsToSelector:sigSel]) {
        @try {
            ((void (*)(id, SEL, CLLocation *))objc_msgSend)(mgr, sigSel, location);
        } @catch (NSException *exception) {
            // Optional notification for coarse/network-tier location listeners.
        }
    }
}

- (BOOL)startSimulationWithLatitude:(double)latitude
                          longitude:(double)longitude
                           altitude:(double)altitude
                 horizontalAccuracy:(double)horizontalAccuracy
                   verticalAccuracy:(double)verticalAccuracy
                           speedMps:(double)speedMps
                      courseDegrees:(double)courseDegrees
                              error:(NSError **)error {
    __block BOOL ok = NO;
    __block NSError *localError = nil;
    dispatch_sync(_queue, ^{
        id mgr = [self ensureManagerLockedWithError:&localError];
        if (!mgr) {
            return;
        }
        CLLocation *location = [self buildLocationWithLatitude:latitude
                                                     longitude:longitude
                                                      altitude:altitude
                                            horizontalAccuracy:horizontalAccuracy
                                              verticalAccuracy:verticalAccuracy
                                                      speedMps:speedMps
                                                 courseDegrees:courseDegrees];
        @try {
            SEL stopSel = NSSelectorFromString(@"stopLocationSimulation");
            SEL clearSel = NSSelectorFromString(@"clearSimulatedLocations");
            SEL appendSel = NSSelectorFromString(@"appendSimulatedLocation:");
            SEL startSel = NSSelectorFromString(@"startLocationSimulation");
            SEL flushSel = NSSelectorFromString(@"flush");

            ((void (*)(id, SEL))objc_msgSend)(mgr, stopSel);
            ((void (*)(id, SEL))objc_msgSend)(mgr, clearSel);
            [self configureBehaviorLocked:mgr];
            ((void (*)(id, SEL, CLLocation *))objc_msgSend)(mgr, appendSel, location);
            ((void (*)(id, SEL))objc_msgSend)(mgr, startSel);
            ((void (*)(id, SEL))objc_msgSend)(mgr, flushSel);
            [self pushSignificantChangeIfSupportedLocked:mgr location:location];
            ((void (*)(id, SEL))objc_msgSend)(mgr, flushSel);
            self->_lastSimulatedLocation = location;
            self->_simulationRunning = YES;
            ok = YES;
        } @catch (NSException *exception) {
            localError = RLTrollSimError(4, exception.reason ?: exception.name);
            ok = NO;
        }
    });
    if (error) {
        *error = localError;
    }
    return ok;
}

- (BOOL)updateSimulationWithLatitude:(double)latitude
                           longitude:(double)longitude
                            altitude:(double)altitude
                  horizontalAccuracy:(double)horizontalAccuracy
                    verticalAccuracy:(double)verticalAccuracy
                            speedMps:(double)speedMps
                       courseDegrees:(double)courseDegrees
                               error:(NSError **)error {
    __block BOOL ok = NO;
    __block NSError *localError = nil;
    dispatch_sync(_queue, ^{
        id mgr = [self ensureManagerLockedWithError:&localError];
        if (!mgr) {
            return;
        }
        CLLocation *location = [self buildLocationWithLatitude:latitude
                                                     longitude:longitude
                                                      altitude:altitude
                                            horizontalAccuracy:horizontalAccuracy
                                              verticalAccuracy:verticalAccuracy
                                                      speedMps:speedMps
                                                 courseDegrees:courseDegrees];
        @try {
            SEL clearSel = NSSelectorFromString(@"clearSimulatedLocations");
            SEL appendSel = NSSelectorFromString(@"appendSimulatedLocation:");
            SEL startSel = NSSelectorFromString(@"startLocationSimulation");
            SEL flushSel = NSSelectorFromString(@"flush");

            BOOL bigJump = (!self->_lastSimulatedLocation || [location distanceFromLocation:self->_lastSimulatedLocation] > 500.0);
            if (!self->_simulationRunning) {
                SEL stopSel = NSSelectorFromString(@"stopLocationSimulation");
                ((void (*)(id, SEL))objc_msgSend)(mgr, stopSel);
                ((void (*)(id, SEL))objc_msgSend)(mgr, clearSel);
                [self configureBehaviorLocked:mgr];
                ((void (*)(id, SEL, CLLocation *))objc_msgSend)(mgr, appendSel, location);
                ((void (*)(id, SEL))objc_msgSend)(mgr, startSel);
                ((void (*)(id, SEL))objc_msgSend)(mgr, flushSel);
                self->_simulationRunning = YES;
            } else {
                ((void (*)(id, SEL))objc_msgSend)(mgr, clearSel);
                ((void (*)(id, SEL, CLLocation *))objc_msgSend)(mgr, appendSel, location);
                ((void (*)(id, SEL))objc_msgSend)(mgr, startSel);
                ((void (*)(id, SEL))objc_msgSend)(mgr, flushSel);
            }
            if (bigJump) {
                [self pushSignificantChangeIfSupportedLocked:mgr location:location];
                ((void (*)(id, SEL))objc_msgSend)(mgr, flushSel);
            }
            self->_lastSimulatedLocation = location;
            ok = YES;
        } @catch (NSException *exception) {
            localError = RLTrollSimError(5, exception.reason ?: exception.name);
            ok = NO;
        }
    });
    if (error) {
        *error = localError;
    }
    return ok;
}

- (BOOL)stopSimulationWithError:(NSError **)error {
    __block BOOL ok = NO;
    __block NSError *localError = nil;
    dispatch_sync(_queue, ^{
        id mgr = [self ensureManagerLockedWithError:&localError];
        self->_lastSimulatedLocation = nil;
        if (!mgr) {
            self->_simulationRunning = NO;
            return;
        }
        @try {
            SEL stopSel = NSSelectorFromString(@"stopLocationSimulation");
            SEL clearSel = NSSelectorFromString(@"clearSimulatedLocations");
            SEL flushSel = NSSelectorFromString(@"flush");
            ((void (*)(id, SEL))objc_msgSend)(mgr, stopSel);
            ((void (*)(id, SEL))objc_msgSend)(mgr, clearSel);
            ((void (*)(id, SEL))objc_msgSend)(mgr, flushSel);
            self->_simulationRunning = NO;
            ok = YES;
        } @catch (NSException *exception) {
            self->_simulationRunning = NO;
            localError = RLTrollSimError(6, exception.reason ?: exception.name);
            ok = NO;
        }
    });
    if (error) {
        *error = localError;
    }
    return ok;
}

@end
