#import <CoreGraphics/CoreGraphics.h>

@interface YTSingleVideoTime : NSObject
@property (nonatomic, readonly, assign) CGFloat absoluteTime;
@property (nonatomic, readonly, assign) CGFloat time;
@property (nonatomic, readonly, assign) CGFloat productionTime;
@property (nonatomic, readonly, assign) double ingestionWallTime; // Live: when the frame was ingested (epoch seconds)
+ (instancetype)zero;
+ (instancetype)timeWithTime:(CGFloat)time;
+ (instancetype)timeWithTime:(CGFloat)time productionTime:(CGFloat)productionTime;
@end