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
#import "InvUploader.h"

NS_ASSUME_NONNULL_BEGIN

/// The query pack served for this client, cached in /Library/MacPatch/Client/Data/inventory-pack.json.
@interface InvPackManager : NSObject

- (instancetype)initWithStore:(InvStateStore *)store spool:(InvSpool *)spool uploader:(InvUploader *)uploader;

/// Fetches the pack (If-None-Match). On a new pack, resets the state of queries whose version changed,
/// that the server asks to resync, or that left the pack. Returns NO when the server could not be asked,
/// the cached pack stays in use.
- (BOOL)refresh;

/// The validated queries: name, sql, interval, mode, version, ignore_columns, max_rows.
- (NSArray<NSDictionary *> *)queries;

@end

NS_ASSUME_NONNULL_END
