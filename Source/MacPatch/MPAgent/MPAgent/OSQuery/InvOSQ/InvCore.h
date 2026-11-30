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

/// Pure helpers shared by the osquery inventory classes. The hashing rules must match the server
/// (Server/apps/api/mpapi/shared/osq_core.py, fixture tests/fixtures/hash_parity.json).
@interface InvCore : NSObject

/// Canonical JSON of a row: ignore_columns removed, every value a string (null becomes ''), keys sorted
/// by code point, separators ',' and ':', non-ASCII written as is, '/' not escaped.
+ (NSString *)canonicalRow:(NSDictionary *)row ignoreColumns:(nullable NSArray<NSString *> *)ignore;

/// SHA-256 (hex) of the canonical row.
+ (NSString *)rowHash:(NSDictionary *)row ignoreColumns:(nullable NSArray<NSString *> *)ignore;

/// SHA-256 (hex) of the sorted, distinct row hashes joined with '\n'.
+ (NSString *)resultHashForRowHashes:(id<NSFastEnumeration>)rowHashes;

+ (NSString *)sha256Hex:(NSData *)data;

/// Returns nil when `sql` is a single read-only SELECT (or WITH ... SELECT) that reads no *_events table,
/// otherwise a message saying why not.
+ (nullable NSString *)selectViolationInSQL:(NSString *)sql;

+ (nullable NSData *)gzip:(NSData *)data;
+ (nullable NSData *)gunzip:(NSData *)data;

@end

NS_ASSUME_NONNULL_END
