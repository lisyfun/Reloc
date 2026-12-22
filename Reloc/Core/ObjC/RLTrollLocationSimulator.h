#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// Safe dynamic bridge to iOS `CLSimulationManager` (CoreLocation private simulation API)
/// and privileged Location Services helpers when installed via TrollStore.
@interface RLTrollLocationSimulator : NSObject

+ (instancetype)sharedSimulator;

/// YES when the current process carries `com.apple.locationd.simulation` (e.g. TrollStore install).
+ (BOOL)hasSimulationEntitlement;

/// YES when `CLSimulationManager` is available AND this process holds the simulation entitlement.
+ (BOOL)isSimulationAvailable;

/// YES when the current process can programmatically toggle system Location Services via TrollStore.
+ (BOOL)canToggleLocationServices;

/// Programmatically enables or disables global iOS Location Services (TrollStore privileged helper).
+ (BOOL)setLocationServicesEnabled:(BOOL)enabled;

/// Starts system-wide location simulation at the specified WGS-84 coordinates.
- (BOOL)startSimulationWithLatitude:(double)latitude
                          longitude:(double)longitude
                           altitude:(double)altitude
                 horizontalAccuracy:(double)horizontalAccuracy
                   verticalAccuracy:(double)verticalAccuracy
                           speedMps:(double)speedMps
                      courseDegrees:(double)courseDegrees
                              error:(NSError * _Nullable * _Nullable)error;

/// Updates the active simulated location in-place without stopping simulation (zero real-GPS flicker).
- (BOOL)updateSimulationWithLatitude:(double)latitude
                           longitude:(double)longitude
                            altitude:(double)altitude
                  horizontalAccuracy:(double)horizontalAccuracy
                    verticalAccuracy:(double)verticalAccuracy
                            speedMps:(double)speedMps
                       courseDegrees:(double)courseDegrees
                               error:(NSError * _Nullable * _Nullable)error;

/// Stops system-wide location simulation and flushes cached simulated coordinates immediately.
- (BOOL)stopSimulationWithError:(NSError * _Nullable * _Nullable)error;

@end

NS_ASSUME_NONNULL_END
