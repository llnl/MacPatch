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

#import <Foundation/Foundation.h>
#import "InvStateStore.h"
#import "InvSpool.h"

NS_ASSUME_NONNULL_BEGIN

/// Talks to /api/v6/inventory: capabilities, pack and results.
@interface InvUploader : NSObject

- (instancetype)initWithStore:(InvStateStore *)store spool:(InvSpool *)spool;

/// POST /capabilities. YES on a 2xx.
- (BOOL)postCapabilities:(NSDictionary *)caps;

/// GET /pack. Returns the HTTP status (200, 304, 9999 when the server could not be reached ...).
/// On a 200 `data` is the response body and `etag` the ETag the server sent.
- (NSInteger)getPackWithETag:(nullable NSString *)etag
                        data:(NSData * _Nullable * _Nonnull)data
                responseETag:(NSString * _Nullable * _Nonnull)responseETag;

/// Uploads the spool oldest first, deleting each payload on a 2xx and only then committing its result to
/// the state store. A failure that may pass (network, 5xx, signature) stops the drain and backs off
/// exponentially (1 minute, doubling, up to 1 hour); a payload the server rejects (400, 413) is dropped.
/// Does nothing while backing off. Returns YES when the spool is empty afterwards.
- (BOOL)drainSpool;

@end

NS_ASSUME_NONNULL_END
