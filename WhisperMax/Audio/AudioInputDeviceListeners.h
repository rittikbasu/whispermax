#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface AudioInputDeviceListeners : NSObject

- (instancetype)initWithChangeHandler:(dispatch_block_t)changeHandler;
- (instancetype)init NS_UNAVAILABLE;
- (void)start;

@end

NS_ASSUME_NONNULL_END
