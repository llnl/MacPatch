#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

extern NSErrorDomain const OSQueryErrorDomain;

@interface OSQuery : NSObject

/// Initialize embedded osquery (idempotent). Call once at launch, ideally on the main thread.
+ (BOOL)startWithError:(NSError **)error;

/// Run a SQL query. Returns a JSON array of row objects (all values are strings).
+ (nullable NSString *)runQuery:(NSString *)sql error:(NSError **)error;

/// Stop osquery's background services. Call once before the process exits,
/// on the same thread that called startWithError: (osquery enforces this).
/// osquery cannot be restarted afterwards in the same process.
+ (void)shutdown;

@end

NS_ASSUME_NONNULL_END
