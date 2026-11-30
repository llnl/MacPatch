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

#import "InvStateStore.h"
#import "InvCore.h"
#import "MacPatch.h"
#import <sqlite3.h>

@implementation InvQueryState
@end

static NSString * const kInvDBPath = @"/Library/MacPatch/Client/Data/inventory.db";

@interface InvStateStore ()
{
    sqlite3 *_db;
    NSString *_path;
}
@property (nonatomic, strong) dispatch_queue_t queue;
@end

@implementation InvStateStore

+ (instancetype)shared
{
    static InvStateStore *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shared = [[InvStateStore alloc] initWithPath:kInvDBPath]; });
    return shared;
}

- (instancetype)initWithPath:(NSString *)path
{
    self = [super init];
    if (self) {
        _path = [path copy];
        _queue = dispatch_queue_create("gov.llnl.mpagent.inventory.store", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

- (void)dealloc
{
    if (_db) sqlite3_close(_db);
}

#pragma mark - Database

// Opens the database on first use. Call on the queue.
- (BOOL)open
{
    if (_db) return YES;

    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:[_path stringByDeletingLastPathComponent] withIntermediateDirectories:YES attributes:nil error:nil];
    if (sqlite3_open_v2(_path.fileSystemRepresentation, &_db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, NULL) != SQLITE_OK) {
        LogError(@"[InvStateStore] Failed to open %@: %s", _path, _db ? sqlite3_errmsg(_db) : "unknown error");
        if (_db) { sqlite3_close(_db); _db = NULL; }
        return NO;
    }
    [fm setAttributes:@{NSFilePosixPermissions: @(0600)} ofItemAtPath:_path error:nil];

    const char *schema =
        "PRAGMA journal_mode=WAL;"
        "CREATE TABLE IF NOT EXISTS query_state(name TEXT PRIMARY KEY, version INTEGER NOT NULL, last_run REAL NOT NULL, result_hash TEXT NOT NULL);"
        "CREATE TABLE IF NOT EXISTS row_hashes(name TEXT NOT NULL, row_hash TEXT NOT NULL, row_json TEXT NOT NULL, PRIMARY KEY(name, row_hash));"
        "CREATE TABLE IF NOT EXISTS meta(key TEXT PRIMARY KEY, value TEXT NOT NULL);";
    char *err = NULL;
    if (sqlite3_exec(_db, schema, NULL, NULL, &err) != SQLITE_OK) {
        LogError(@"[InvStateStore] Failed to create schema: %s", err);
        sqlite3_free(err);
        sqlite3_close(_db);
        _db = NULL;
        return NO;
    }
    // the WAL side files inherit the mode of the database, make sure they are private too
    [fm setAttributes:@{NSFilePosixPermissions: @(0600)} ofItemAtPath:[_path stringByAppendingString:@"-wal"] error:nil];
    [fm setAttributes:@{NSFilePosixPermissions: @(0600)} ofItemAtPath:[_path stringByAppendingString:@"-shm"] error:nil];
    return YES;
}

- (sqlite3_stmt *)prepare:(const char *)sql
{
    sqlite3_stmt *stmt = NULL;
    if (sqlite3_prepare_v2(_db, sql, -1, &stmt, NULL) != SQLITE_OK) {
        LogError(@"[InvStateStore] Prepare failed (%s): %s", sql, sqlite3_errmsg(_db));
        return NULL;
    }
    return stmt;
}

static void InvBindText(sqlite3_stmt *s, int idx, NSString *v)
{
    sqlite3_bind_text(s, idx, v.UTF8String, -1, SQLITE_TRANSIENT);
}

static NSString *InvColumnText(sqlite3_stmt *s, int idx)
{
    const unsigned char *t = sqlite3_column_text(s, idx);
    return t ? [NSString stringWithUTF8String:(const char *)t] : @"";
}

- (BOOL)exec:(const char *)sql
{
    char *err = NULL;
    if (sqlite3_exec(_db, sql, NULL, NULL, &err) != SQLITE_OK) {
        LogError(@"[InvStateStore] %s failed: %s", sql, err);
        sqlite3_free(err);
        return NO;
    }
    return YES;
}

#pragma mark - State

- (InvQueryState *)stateForQuery:(NSString *)name
{
    __block InvQueryState *state = nil;
    dispatch_sync(self.queue, ^{
        if (![self open]) return;
        sqlite3_stmt *s = [self prepare:"SELECT version, last_run, result_hash FROM query_state WHERE name = ?"];
        if (!s) return;
        InvBindText(s, 1, name);
        if (sqlite3_step(s) == SQLITE_ROW) {
            state = [[InvQueryState alloc] init];
            state.name = name;
            state.version = sqlite3_column_int64(s, 0);
            state.lastRun = sqlite3_column_double(s, 1);
            state.resultHash = InvColumnText(s, 2);
        }
        sqlite3_finalize(s);
    });
    return state;
}

- (NSArray<NSString *> *)queryNames
{
    __block NSMutableArray *names = [NSMutableArray array];
    dispatch_sync(self.queue, ^{
        if (![self open]) return;
        sqlite3_stmt *s = [self prepare:"SELECT name FROM query_state"];
        if (!s) return;
        while (sqlite3_step(s) == SQLITE_ROW) [names addObject:InvColumnText(s, 0)];
        sqlite3_finalize(s);
    });
    return names;
}

- (NSDictionary<NSString *, NSString *> *)rowsForQuery:(NSString *)name
{
    __block NSMutableDictionary *rows = [NSMutableDictionary dictionary];
    dispatch_sync(self.queue, ^{
        if (![self open]) return;
        sqlite3_stmt *s = [self prepare:"SELECT row_hash, row_json FROM row_hashes WHERE name = ?"];
        if (!s) return;
        InvBindText(s, 1, name);
        while (sqlite3_step(s) == SQLITE_ROW) rows[InvColumnText(s, 0)] = InvColumnText(s, 1);
        sqlite3_finalize(s);
    });
    return rows;
}

- (void)setLastRun:(NSTimeInterval)lastRun forQuery:(NSString *)name
{
    dispatch_sync(self.queue, ^{
        if (![self open]) return;
        sqlite3_stmt *s = [self prepare:"UPDATE query_state SET last_run = ? WHERE name = ?"];
        if (!s) return;
        sqlite3_bind_double(s, 1, lastRun);
        InvBindText(s, 2, name);
        sqlite3_step(s);
        sqlite3_finalize(s);
    });
}

- (void)deleteQuery:(NSString *)name
{
    dispatch_sync(self.queue, ^{
        if (![self open]) return;
        [self deleteQueryLocked:name];
    });
}

- (void)deleteQueryLocked:(NSString *)name
{
    const char *statements[] = {"DELETE FROM row_hashes WHERE name = ?", "DELETE FROM query_state WHERE name = ?"};
    for (int i = 0; i < 2; i++) {
        sqlite3_stmt *s = [self prepare:statements[i]];
        if (!s) continue;
        InvBindText(s, 1, name);
        sqlite3_step(s);
        sqlite3_finalize(s);
    }
}

- (BOOL)commitPayload:(NSDictionary *)payload
{
    NSString *name = payload[@"query"];
    NSInteger version = [payload[@"query_version"] integerValue];
    NSString *resultHash = payload[@"result_hash"];
    NSTimeInterval collected = [payload[@"collected_at"] doubleValue];
    BOOL full = [payload[@"mode"] isEqualToString:@"snapshot"] || [payload[@"full"] boolValue];
    if (!name.length || !resultHash.length) return NO;

    __block BOOL committed = NO;
    dispatch_sync(self.queue, ^{
        if (![self open]) return;

        if (!full)
        {
            // a diff only means something on top of the rows it was computed from
            sqlite3_stmt *c = [self prepare:"SELECT version FROM query_state WHERE name = ?"];
            if (!c) return;
            InvBindText(c, 1, name);
            BOOL ok = (sqlite3_step(c) == SQLITE_ROW && sqlite3_column_int64(c, 0) == version);
            sqlite3_finalize(c);
            if (!ok) return;
        }

        if (![self exec:"BEGIN IMMEDIATE"]) return;
        if (full) {
            sqlite3_stmt *d = [self prepare:"DELETE FROM row_hashes WHERE name = ?"];
            if (d) { InvBindText(d, 1, name); sqlite3_step(d); sqlite3_finalize(d); }
        } else {
            sqlite3_stmt *d = [self prepare:"DELETE FROM row_hashes WHERE name = ? AND row_hash = ?"];
            for (NSString *h in payload[@"removed"]) {
                if (!d) break;
                sqlite3_reset(d);
                InvBindText(d, 1, name);
                InvBindText(d, 2, h);
                sqlite3_step(d);
            }
            if (d) sqlite3_finalize(d);
        }

        sqlite3_stmt *ins = [self prepare:"INSERT OR REPLACE INTO row_hashes(name, row_hash, row_json) VALUES(?, ?, ?)"];
        void (^insert)(NSString *, NSDictionary *) = ^(NSString *hash, NSDictionary *data) {
            sqlite3_reset(ins);
            InvBindText(ins, 1, name);
            InvBindText(ins, 2, hash);
            InvBindText(ins, 3, [InvCore canonicalRow:data ignoreColumns:nil]);
            sqlite3_step(ins);
        };
        if (ins) {
            if (full) {
                // A snapshot query is never diffed, the result hash is all that is needed.
                // Rows are sent already stripped of ignore_columns.
                if (![payload[@"mode"] isEqualToString:@"snapshot"]) {
                    for (NSDictionary *row in payload[@"rows"]) insert([InvCore rowHash:row ignoreColumns:nil], row);
                }
            } else {
                for (NSDictionary *a in payload[@"added"]) insert(a[@"row_hash"], a[@"data"]);
            }
            sqlite3_finalize(ins);
        }

        sqlite3_stmt *st = [self prepare:"INSERT OR REPLACE INTO query_state(name, version, last_run, result_hash) VALUES(?, ?, ?, ?)"];
        if (st) {
            InvBindText(st, 1, name);
            sqlite3_bind_int64(st, 2, version);
            sqlite3_bind_double(st, 3, collected);
            InvBindText(st, 4, resultHash);
            committed = (sqlite3_step(st) == SQLITE_DONE);
            sqlite3_finalize(st);
        }
        if (committed) {
            committed = [self exec:"COMMIT"];
        }
        if (!committed) [self exec:"ROLLBACK"];
    });
    return committed;
}

#pragma mark - Meta

- (NSString *)metaValueForKey:(NSString *)key
{
    __block NSString *value = nil;
    dispatch_sync(self.queue, ^{
        if (![self open]) return;
        sqlite3_stmt *s = [self prepare:"SELECT value FROM meta WHERE key = ?"];
        if (!s) return;
        InvBindText(s, 1, key);
        if (sqlite3_step(s) == SQLITE_ROW) value = InvColumnText(s, 0);
        sqlite3_finalize(s);
    });
    return value;
}

- (void)setMetaValue:(NSString *)value forKey:(NSString *)key
{
    dispatch_sync(self.queue, ^{
        if (![self open]) return;
        sqlite3_stmt *s = [self prepare:value ? "INSERT OR REPLACE INTO meta(key, value) VALUES(?, ?)" : "DELETE FROM meta WHERE key = ?"];
        if (!s) return;
        InvBindText(s, 1, key);
        if (value) InvBindText(s, 2, value);
        sqlite3_step(s);
        sqlite3_finalize(s);
    });
}

- (NSArray<NSString *> *)metaKeysWithPrefix:(NSString *)prefix
{
    __block NSMutableArray *keys = [NSMutableArray array];
    dispatch_sync(self.queue, ^{
        if (![self open]) return;
        sqlite3_stmt *s = [self prepare:"SELECT key FROM meta"];
        if (!s) return;
        while (sqlite3_step(s) == SQLITE_ROW) {
            NSString *k = InvColumnText(s, 0);
            if ([k hasPrefix:prefix]) [keys addObject:k];
        }
        sqlite3_finalize(s);
    });
    return keys;
}

@end
