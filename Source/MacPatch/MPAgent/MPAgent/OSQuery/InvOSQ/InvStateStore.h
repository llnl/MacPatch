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

/// What the agent last reported to the server for one query.
@interface InvQueryState : NSObject
@property (nonatomic, copy)   NSString *name;
@property (nonatomic, assign) NSInteger version;
@property (nonatomic, assign) NSTimeInterval lastRun;
@property (nonatomic, copy)   NSString *resultHash;
@end

/// SQLite store (root, 0600) holding the reported row hashes of every query, so that the next run can
/// be diffed. Thread safe.
@interface InvStateStore : NSObject

+ (instancetype)shared;
- (instancetype)initWithPath:(NSString *)path;

- (nullable InvQueryState *)stateForQuery:(NSString *)name;
- (NSArray<NSString *> *)queryNames;

/// row_hash -> canonical row JSON
- (NSDictionary<NSString *, NSString *> *)rowsForQuery:(NSString *)name;

/// Result was unchanged, only remember when it ran.
- (void)setLastRun:(NSTimeInterval)lastRun forQuery:(NSString *)name;

/// Record an uploaded result payload (the JSON object sent to /results). A diff is only applied on top
/// of a state with the same query version, otherwise it is ignored and NO is returned.
- (BOOL)commitPayload:(NSDictionary *)payload;

/// Forget a query, its next run is a full result.
- (void)deleteQuery:(NSString *)name;

- (nullable NSString *)metaValueForKey:(NSString *)key;
- (void)setMetaValue:(nullable NSString *)value forKey:(NSString *)key;
- (NSArray<NSString *> *)metaKeysWithPrefix:(NSString *)prefix;

@end

NS_ASSUME_NONNULL_END
