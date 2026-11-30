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

extern NSErrorDomain const InvQueryRunnerErrorDomain;

typedef NS_ERROR_ENUM(InvQueryRunnerErrorDomain, InvQueryRunnerError) {
    InvQueryRunnerErrorNotSelect = 1,
    InvQueryRunnerErrorTimeout,
    InvQueryRunnerErrorTooManyRows,
    InvQueryRunnerErrorFailed,
};

/// Runs SQL through the embedded osquery library, one query at a time.
@interface InvQueryRunner : NSObject

+ (instancetype)shared;

/// Runs a single SELECT. Only a SELECT is accepted, a query that takes longer than `timeout` seconds or
/// returns more than `maxRows` rows fails. A timed out query cannot be interrupted, it keeps the runner
/// busy until it returns, so the next query waits for it.
- (nullable NSArray<NSDictionary<NSString *, NSString *> *> *)runSQL:(NSString *)sql
                                                             timeout:(NSTimeInterval)timeout
                                                             maxRows:(NSUInteger)maxRows
                                                               error:(NSError **)error;

/// Columns of a table as {name, type} rows, in table order. `table` must be a plain table name.
- (nullable NSArray<NSDictionary<NSString *, NSString *> *> *)schemaForTable:(NSString *)table error:(NSError **)error;

/// The osquery library version and the tables it has: {osquery_version, tables}.
- (nullable NSDictionary *)capabilities:(NSError **)error;

@end

NS_ASSUME_NONNULL_END
