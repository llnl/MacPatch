//
//  MPHTTPRequest.h
//
//  MPHTTPRequest uses NSURLSession for it's requests
//
//  Created by Charles Heizer on 9/15/17.
//  Copyright © 2017 LLNL. All rights reserved.
//

#import <Foundation/Foundation.h>

@class MPWSResult;

@protocol MPHTTPRequestDelegate <NSObject>
@optional
- (void)downloadProgress:(NSString *)progressStr;
@end

@interface MPHTTPRequest : NSObject <NSURLSessionDelegate, MPHTTPRequestDelegate>

@property (nonatomic, weak) id <MPHTTPRequestDelegate> delegate;
@property (nonatomic, weak, readonly) NSError *error;

@property (nonatomic, assign) NSTimeInterval	requestTimeout;
@property (nonatomic, assign) NSTimeInterval	resourceTimeout;

- (id)initWithAgentPlist;

/**
 Create temporary download directory using url path

 @param urlPath URL path
 @return path to temp download file
 */
- (NSString *)createTempDownloadDir:(NSString *)urlPath;

/**
 ASyncronus GET Request

 @param urlPath - URL Path, server info will automatically be populated
 @param completion - MPWSResult object will get returned
 */
- (void)runASyncGET:(NSString *)urlPath completion:(void (^)(MPWSResult *result, NSError *error))completion;

/**
 ASyncronus POST Request

 @param urlPath - URL Path, server info will automatically be populated
 @param body Dictionary, will be converted to JSON object, use nil if empty
 @param completion - MPWSResult object will get returned
 */
- (void)runASyncPOST:(NSString *)urlPath body:(NSDictionary *)body completion:(void (^)(MPWSResult *result, NSError *error))completion;

- (MPWSResult *)runSyncGET:(NSString *)urlPath;
- (MPWSResult *)runSyncGET:(NSString *)urlPath body:(NSDictionary *)body;
- (MPWSResult *)runSyncPOST:(NSString *)urlPath body:(NSDictionary *)body;

- (NSString *)runSyncFileDownload:(NSString *)urlPath downloadDirectory:(NSString *)dlDir error:(NSError **)err;
- (NSString *)runSyncFileDownload:(NSString *)urlPath downloadDirectory:(NSString *)dlDir fromCloudServer:(BOOL)fromCloud error:(NSError **)err;
- (NSString *)runSyncFileDownloadFromServer:(NSString *)urlPath downloadDirectory:(NSString *)dlDir error:(NSError **)err;

- (NSData *)dataForURLPath:(NSString *)aURLPath;

/**
 Raw synchronous request, used where the body is not a JSON dictionary or the response headers matter
 (osquery inventory: gzip bodies, ETag / If-None-Match). Servers are tried in order until one answers 2xx or 304.
 The signature uses an epoch time stamp, as the /api/v5 and /api/v6 endpoints expect.

 @param method GET or POST
 @param urlPath URL path, server info will automatically be populated
 @param body request body, nil if none
 @param headers extra request headers, can be nil
 @param signedData string the HMAC covers, nil signs the URL path
 @param responseHeaders response headers of the last server tried
 @param responseData response body of the last server tried
 @return HTTP status code of the last server tried, 9999 when none could be reached
 */
- (NSInteger)runSyncRequestWithMethod:(NSString *)method
                              urlPath:(NSString *)urlPath
                                 body:(nullable NSData *)body
                              headers:(nullable NSDictionary<NSString *, NSString *> *)headers
                           signedData:(nullable NSString *)signedData
                      responseHeaders:(NSDictionary * _Nullable * _Nullable)responseHeaders
                         responseData:(NSData * _Nullable * _Nullable)responseData;
@end


