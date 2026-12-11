/*
 Copyright (c) 2026, Lawrence Livermore National Security, LLC.
 Produced at the Lawrence Livermore National Laboratory (cf, DISCLAIMER).
 Written by Charles Heizer <heizer1 at llnl.gov>.
 LLNL-CODE-636469 All rights reserved.
 
 This file is part of MacPatch, a program for installing and patching
 software.
 
 MacPatch is free software; you can redistribute it and/or modify it under
 the terms of the GNU General Public License (as published by the Free
 Software Foundation) version 2, dated June 1991.
 
 MacPatch is distributed in the hope that it will be useful, but WITHOUT ANY
 WARRANTY; without even the IMPLIED WARRANTY OF MERCHANTABILITY or FITNESS
 FOR A PARTICULAR PURPOSE. See the terms and conditions of the GNU General Public
 License for more details.
 
 You should have received a copy of the GNU General Public License along
 with MacPatch; if not, write to the Free Software Foundation, Inc.,
 59 Temple Place, Suite 330, Boston, MA 02111-1307 USA
 */

#import "InvUploader.h"
#import "InvCore.h"
#import "MacPatch.h"
#import "MPHTTPRequest.h"
#import "MPSettings.h"

static NSString * const kInvAPIBase = @"/api/v6/inventory";

@interface InvUploader ()
@property (nonatomic, strong) InvStateStore *store;
@property (nonatomic, strong) InvSpool *spool;
@property (nonatomic, assign) NSInteger failures;
@property (nonatomic, strong) NSDate *nextAttempt;
@end

@implementation InvUploader

- (instancetype)initWithStore:(InvStateStore *)store spool:(InvSpool *)spool
{
    self = [super init];
    if (self) {
        _store = store;
        _spool = spool;
    }
    return self;
}

- (NSString *)clientID
{
    return [MPSettings sharedInstance].ccuid;
}

- (BOOL)postCapabilities:(NSDictionary *)caps
{
    NSString *cuuid = [self clientID];
    NSMutableDictionary *body = [caps mutableCopy];
    body[@"client_id"] = cuuid;
    NSData *json = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    if (!json || !cuuid.length) return NO;

    MPHTTPRequest *req = [[MPHTTPRequest alloc] init];
    NSInteger status = [req runSyncRequestWithMethod:@"POST"
                                             urlPath:[NSString stringWithFormat:@"%@/capabilities/%@", kInvAPIBase, cuuid]
                                                body:json
                                             headers:@{@"Content-Type": @"application/json"}
                                          signedData:[[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding]
                                     responseHeaders:nil
                                        responseData:nil];
    if (status < 200 || status > 299) {
        LogError(@"[InvUploader] Posting capabilities failed (%ld).", (long)status);
        return NO;
    }
    return YES;
}

- (NSInteger)getPackWithETag:(NSString *)etag data:(NSData **)data responseETag:(NSString **)responseETag
{
    *data = nil;
    *responseETag = nil;
    NSString *cuuid = [self clientID];
    if (!cuuid.length) return 9999;

    NSDictionary *headers = etag.length ? @{@"If-None-Match": etag, @"Accept": @"application/json"} : @{@"Accept": @"application/json"};
    NSDictionary *respHeaders = nil;
    NSData *respData = nil;
    MPHTTPRequest *req = [[MPHTTPRequest alloc] init];
    NSInteger status = [req runSyncRequestWithMethod:@"GET"
                                             urlPath:[NSString stringWithFormat:@"%@/pack/%@", kInvAPIBase, cuuid]
                                                body:nil
                                             headers:headers
                                          signedData:nil
                                     responseHeaders:&respHeaders
                                        responseData:&respData];
    if (status == 200) {
        *data = respData;
        // header names are case insensitive
        for (NSString *k in respHeaders) {
            if ([k caseInsensitiveCompare:@"ETag"] == NSOrderedSame) *responseETag = respHeaders[k];
        }
    }
    return status;
}

- (BOOL)drainSpool
{
    if (self.nextAttempt && [self.nextAttempt timeIntervalSinceNow] > 0) {
        return [self.spool pendingFiles].count == 0;
    }

    NSString *cuuid = [self clientID];
    NSString *path = [NSString stringWithFormat:@"%@/results/%@", kInvAPIBase, cuuid];

    for (NSString *file in [self.spool pendingFiles])
    {
        NSData *gz = [NSData dataWithContentsOfFile:file];
        NSData *json = gz ? [InvCore gunzip:gz] : nil;
        NSDictionary *payload = json ? [NSJSONSerialization JSONObjectWithData:json options:0 error:nil] : nil;
        if (![payload isKindOfClass:[NSDictionary class]]) {
            LogError(@"[InvUploader] Dropping unreadable spool file %@", file.lastPathComponent);
            [self.spool removeFile:file];
            continue;
        }

        NSData *respData = nil;
        MPHTTPRequest *req = [[MPHTTPRequest alloc] init];
        NSInteger status = [req runSyncRequestWithMethod:@"POST"
                                                 urlPath:path
                                                    body:gz
                                                 headers:@{@"Content-Type": @"application/json"}
                                              signedData:[InvCore sha256Hex:gz]
                                         responseHeaders:nil
                                            responseData:&respData];

        if (status >= 200 && status <= 299) {
            // local state only moves once the server has the result
            [self.store commitPayload:payload];
            [self.spool removeFile:file];
            self.failures = 0;
            self.nextAttempt = nil;
        } else if (status == 400 || status == 413) {
            NSString *why = respData.length ? [[NSString alloc] initWithData:respData encoding:NSUTF8StringEncoding] : @"";
            LogError(@"[InvUploader] Server rejected %@ (%ld): %@ Dropping it.", file.lastPathComponent, (long)status, why);
            [self.spool removeFile:file];
        } else {
            self.failures++;
            NSTimeInterval delay = MIN(60.0 * pow(2, MIN(self.failures - 1, 6)), 3600.0);
            self.nextAttempt = [NSDate dateWithTimeIntervalSinceNow:delay];
            LogWarning(@"[InvUploader] Upload failed (%ld), retrying in %.0f seconds.", (long)status, delay);
            return NO;
        }
    }
    return YES;
}

@end
