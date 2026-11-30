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

/// Runs the osquery inventory: every 60 seconds it uploads what is spooled and runs each query of the
/// pack that is due, reporting full results or diffs. Query packs are defined on the server.
@interface InvScheduler : NSObject

+ (instancetype)shared;

/// Starts osquery and the tick timer. Call on the main thread, osquery wants the thread that started it
/// to shut it down.
- (void)start;

/// Stops the timer and osquery. Call on the thread that called -start, before the process exits.
- (void)stop;

/// Command line: prints the queries of the pack (name, mode, interval, version, last run) after
/// fetching it, or from the cached pack when the server can't be reached. Does not start osquery.
/// Returns a process exit code.
- (int)listPackQueries;

/// Command line helpers that only use the local osquery library, no server. Each starts osquery, does
/// its work on stdout and shuts it down again. Same threading rules as -runPackNowWithQuery:print:.
- (int)printTables;
- (int)printSchemaForTable:(NSString *)table;
- (int)printResultOfSQL:(NSString *)sql;

/// Command line run: starts osquery, fetches the pack, runs the queries now (all of them, or just
/// `queryName`, nil for all) and uploads the results, then shuts osquery down. With `print` the rows of each query
/// are written to stdout instead, nothing is uploaded and the local state is left alone. Call on the
/// main thread, not together with -start. Returns a process exit code.
- (int)runPackNowWithQuery:(nullable NSString *)queryName print:(BOOL)print;

/// Fetch the pack on the next tick, called at client check in.
- (void)requestPackRefresh;

@end

NS_ASSUME_NONNULL_END
