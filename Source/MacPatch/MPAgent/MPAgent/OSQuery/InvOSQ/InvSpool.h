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

NS_ASSUME_NONNULL_BEGIN

/// Directory of gzipped result payloads waiting to be uploaded, oldest first. Thread safe.
@interface InvSpool : NSObject

+ (instancetype)shared;
- (instancetype)initWithDirectory:(NSString *)directory maxBytes:(unsigned long long)maxBytes;

/// Gzips and stores a result payload (the JSON object for /results). Drops the oldest payloads when the
/// spool is over its size limit.
- (BOOL)enqueuePayload:(NSDictionary *)payload;

/// Full paths, oldest first.
- (NSArray<NSString *> *)pendingFiles;
- (BOOL)hasPendingForQuery:(NSString *)name;
- (void)removeFile:(NSString *)path;
- (void)removeAllForQuery:(NSString *)name;

@end

NS_ASSUME_NONNULL_END
