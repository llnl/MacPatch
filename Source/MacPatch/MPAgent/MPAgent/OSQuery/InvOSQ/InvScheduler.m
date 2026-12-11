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

#import "InvScheduler.h"
#import "InvCore.h"
#import "InvPackManager.h"
#import "InvQueryRunner.h"
#import "InvSpool.h"
#import "InvStateStore.h"
#import "InvUploader.h"
#import "../OSQuery.h"
#import "MacPatch.h"
#import "MPSettings.h"

static const NSTimeInterval kInvTick = 60;
static const NSTimeInterval kInvQueryTimeout = 120;
static const NSTimeInterval kInvRetryAfterFailure = 300;
static const NSTimeInterval kInvPackRefreshEvery = 6 * 3600;
static const NSTimeInterval kInvCapsRepostEvery = 24 * 3600;

static NSString * const kInvMetaCapsHash = @"caps_hash";
static NSString * const kInvMetaCapsPosted = @"caps_posted_at";

@interface InvScheduler ()
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, strong) dispatch_source_t timer;
@property (nonatomic, strong) InvStateStore *store;
@property (nonatomic, strong) InvSpool *spool;
@property (nonatomic, strong) InvUploader *uploader;
@property (nonatomic, strong) InvPackManager *packManager;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDate *> *retryAt;
@property (nonatomic, strong) NSDate *lastPackRefresh;
@property (nonatomic, assign) BOOL packRefreshRequested;
@property (nonatomic, assign) BOOL ticking;
@property (nonatomic, assign) BOOL started;
@end

@implementation InvScheduler

+ (instancetype)shared
{
    static InvScheduler *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shared = [[InvScheduler alloc] init]; });
    return shared;
}

- (instancetype)init
{
    self = [super init];
    if (self) {
        _queue = dispatch_queue_create("gov.llnl.mpagent.inventory.scheduler", DISPATCH_QUEUE_SERIAL);
        _retryAt = [NSMutableDictionary dictionary];
        _store = [InvStateStore shared];
        _spool = [InvSpool shared];
        _uploader = [[InvUploader alloc] initWithStore:_store spool:_spool];
        _packManager = [[InvPackManager alloc] initWithStore:_store spool:_spool uploader:_uploader];
    }
    return self;
}

- (void)start
{
    if (self.started) return;

    NSError *err = nil;
    if (![OSQuery startWithError:&err]) {
        LogError(@"[InvScheduler] osquery failed to start, inventory is disabled: %@", err.localizedDescription);
        return;
    }
    self.started = YES;
    self.packRefreshRequested = YES;

    self.timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self.queue);
    dispatch_source_set_timer(self.timer, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC), (uint64_t)(kInvTick * NSEC_PER_SEC), 5 * NSEC_PER_SEC);
    __weak InvScheduler *weakSelf = self;
    dispatch_source_set_event_handler(self.timer, ^{ [weakSelf tick]; });
    dispatch_resume(self.timer);
    LogInfo(@"[InvScheduler] Inventory started.");
}

- (void)stop
{
    if (!self.started) return;
    self.started = NO;
    if (self.timer) {
        dispatch_source_cancel(self.timer);
        self.timer = nil;
    }
    // let a running tick finish before the library goes away
    dispatch_sync(self.queue, ^{});
    [OSQuery shutdown];
}

- (void)requestPackRefresh
{
    dispatch_async(self.queue, ^{ self.packRefreshRequested = YES; });
}

#pragma mark - Command line

- (int)listPackQueries
{
    if (![self.packManager refresh]) {
        fprintf(stderr, "Could not fetch the query pack, showing the cached pack.\n");
    }
    NSArray *queries = [self.packManager queries];
    if (queries.count == 0) {
        // the server serves nothing until it has this client's table list
        printf("No queries. If this agent has not reported its osquery tables yet, run 'osq --all' once.\n");
        return 0;
    }

    printf("%-32s %-9s %9s %7s  %s\n", "NAME", "MODE", "INTERVAL", "VERSION", "LAST RUN");
    NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
    fmt.dateFormat = @"yyyy-MM-dd HH:mm:ss";
    for (NSDictionary *q in queries) {
        InvQueryState *st = [self.store stateForQuery:q[@"name"]];
        NSString *last = (st && st.lastRun > 0) ? [fmt stringFromDate:[NSDate dateWithTimeIntervalSince1970:st.lastRun]] : @"never";
        printf("%-32s %-9s %8lds %7ld  %s\n", [q[@"name"] UTF8String], [q[@"mode"] UTF8String],
               (long)[q[@"interval"] integerValue], (long)[q[@"version"] integerValue], last.UTF8String);
    }
    return 0;
}

// Runs `work` with osquery started, returns its exit code.
- (int)withOSQuery:(int (^)(void))work
{
    NSError *err = nil;
    if (![OSQuery startWithError:&err]) {
        fprintf(stderr, "osquery failed to start: %s\n", err.localizedDescription.UTF8String);
        return 1;
    }
    int result = 0;
    @autoreleasepool { result = work(); }
    [OSQuery shutdown];
    return result;
}

- (int)printTables
{
    return [self withOSQuery:^int{
        NSError *err = nil;
        NSDictionary *caps = [[InvQueryRunner shared] capabilities:&err];
        if (!caps) {
            fprintf(stderr, "Could not list the tables: %s\n", err.localizedDescription.UTF8String);
            return 1;
        }
        for (NSString *t in caps[@"tables"]) printf("%s\n", t.UTF8String);
        return 0;
    }];
}

- (int)printSchemaForTable:(NSString *)table
{
    return [self withOSQuery:^int{
        NSError *err = nil;
        NSArray *cols = [[InvQueryRunner shared] schemaForTable:table error:&err];
        if (!cols) {
            fprintf(stderr, "%s: %s\n", table.UTF8String, err.localizedDescription.UTF8String);
            return 1;
        }
        for (NSDictionary *c in cols) printf("%-40s %s\n", [c[@"name"] UTF8String], [c[@"type"] UTF8String]);
        return 0;
    }];
}

- (int)printResultOfSQL:(NSString *)sql
{
    return [self withOSQuery:^int{
        NSError *err = nil;
        NSArray *rows = [[InvQueryRunner shared] runSQL:sql timeout:kInvQueryTimeout maxRows:100000 error:&err];
        if (!rows) {
            fprintf(stderr, "%s\n", err.localizedDescription.UTF8String);
            return 1;
        }
        NSData *json = [NSJSONSerialization dataWithJSONObject:rows options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:nil];
        printf("%s\n", json ? [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding].UTF8String : "[]");
        return 0;
    }];
}

- (int)runPackNowWithQuery:(NSString *)queryName print:(BOOL)print
{
    NSError *err = nil;
    if (![OSQuery startWithError:&err]) {
        fprintf(stderr, "osquery failed to start: %s\n", err.localizedDescription.UTF8String);
        return 1;
    }

    int result = 0;
    @autoreleasepool {
        [self syncCapabilitiesIfNeeded];
        if (![self.packManager refresh]) {
            fprintf(stderr, "Could not fetch the query pack, using the cached pack.\n");
        }

        NSMutableArray *queries = [NSMutableArray array];
        for (NSDictionary *q in [self.packManager queries]) {
            if (!queryName || [q[@"name"] isEqualToString:queryName]) [queries addObject:q];
        }
        if (queries.count == 0) {
            if (queryName) {
                NSArray *names = [[self.packManager queries] valueForKey:@"name"];
                fprintf(stderr, "Query '%s' is not in the pack. Queries: %s\n", queryName.UTF8String,
                        names.count ? [names componentsJoinedByString:@", "].UTF8String : "(none)");
            } else {
                fprintf(stderr, "The pack has no queries for this client.\n");
            }
            result = 1;
        }

        // results from earlier runs go first, so the diffs below build on them
        if (!print) [self.uploader drainSpool];
        for (NSDictionary *q in queries) {
            if (![self runQuery:q print:print]) result = 1;
        }
        if (!print) {
            if (![self.uploader drainSpool]) {
                fprintf(stderr, "Some results could not be uploaded, they stay spooled for the daemon.\n");
                result = 1;
            }
        }
    }
    [OSQuery shutdown];
    return result;
}

#pragma mark - Tick

- (void)tick
{
    if (self.ticking || !self.started) return;
    self.ticking = YES;
    @autoreleasepool {
        [self syncCapabilitiesIfNeeded];

        BOOL packDue = self.packRefreshRequested || !self.lastPackRefresh || [self.lastPackRefresh timeIntervalSinceNow] < -kInvPackRefreshEvery;
        if (packDue) {
            self.packRefreshRequested = NO;
            if ([self.packManager refresh]) self.lastPackRefresh = [NSDate date];
        }

        [self.uploader drainSpool];

        for (NSDictionary *q in [self.packManager queries]) {
            if (!self.started) break;
            if ([self isDue:q]) [self runQuery:q print:NO];
        }
    }
    self.ticking = NO;
}

// The server serves no queries until it knows which tables this osquery library has.
- (void)syncCapabilitiesIfNeeded
{
    NSTimeInterval postedAt = [[self.store metaValueForKey:kInvMetaCapsPosted] doubleValue];
    BOOL stale = ([[NSDate date] timeIntervalSince1970] - postedAt) > kInvCapsRepostEvery;

    NSError *err = nil;
    NSDictionary *caps = [[InvQueryRunner shared] capabilities:&err];
    if (!caps) {
        LogError(@"[InvScheduler] Could not read the osquery capabilities: %@", err.localizedDescription);
        return;
    }
    NSString *capsHash = [InvCore sha256Hex:[[NSString stringWithFormat:@"%@\n%@", caps[@"osquery_version"], [caps[@"tables"] componentsJoinedByString:@","]] dataUsingEncoding:NSUTF8StringEncoding]];
    if (!stale && [[self.store metaValueForKey:kInvMetaCapsHash] isEqualToString:capsHash]) return;

    if ([self.uploader postCapabilities:caps]) {
        [self.store setMetaValue:capsHash forKey:kInvMetaCapsHash];
        [self.store setMetaValue:[NSString stringWithFormat:@"%.0f", [[NSDate date] timeIntervalSince1970]] forKey:kInvMetaCapsPosted];
        // the pack depends on the capabilities
        self.packRefreshRequested = YES;
    }
}

- (BOOL)isDue:(NSDictionary *)q
{
    NSString *name = q[@"name"];
    NSDate *retry = self.retryAt[name];
    if (retry && [retry timeIntervalSinceNow] > 0) return NO;
    // the result of the last run has not reached the server yet
    if ([self.spool hasPendingForQuery:name]) return NO;

    InvQueryState *st = [self.store stateForQuery:name];
    if (!st) return YES;
    return ([[NSDate date] timeIntervalSince1970] - st.lastRun) >= [q[@"interval"] doubleValue];
}

#pragma mark - Running a query

// Returns NO when the query could not be run or its result not queued.
- (BOOL)runQuery:(NSDictionary *)q print:(BOOL)print
{
    NSString *name = q[@"name"];
    BOOL snapshot = [q[@"mode"] isEqualToString:@"snapshot"];
    NSInteger version = [q[@"version"] integerValue];
    NSArray *ignore = q[@"ignore_columns"];

    NSError *err = nil;
    NSArray *rows = [[InvQueryRunner shared] runSQL:q[@"sql"] timeout:kInvQueryTimeout maxRows:[q[@"max_rows"] unsignedIntegerValue] error:&err];
    if (!rows) {
        LogError(@"[InvScheduler] Query %@ failed: %@", name, err.localizedDescription);
        self.retryAt[name] = [NSDate dateWithTimeIntervalSinceNow:kInvRetryAfterFailure];
        if (print) fprintf(stderr, "Query %s failed: %s\n", name.UTF8String, err.localizedDescription.UTF8String);
        return NO;
    }
    [self.retryAt removeObjectForKey:name];

    if (print) {
        NSData *json = [NSJSONSerialization dataWithJSONObject:@{name: rows} options:NSJSONWritingPrettyPrinted | NSJSONWritingSortedKeys error:nil];
        printf("%s\n", json ? [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding].UTF8String : "{}");
        return YES;
    }

    // Rows without ignore_columns, keyed by hash (identical rows collapse, as they do on the server).
    NSMutableDictionary<NSString *, NSDictionary *> *current = [NSMutableDictionary dictionaryWithCapacity:rows.count];
    for (NSDictionary *row in rows) {
        NSMutableDictionary *stripped = [row mutableCopy];
        [stripped removeObjectsForKeys:ignore];
        current[[InvCore rowHash:stripped ignoreColumns:nil]] = stripped;
    }
    NSString *resultHash = [InvCore resultHashForRowHashes:current.allKeys];
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];

    InvQueryState *st = [self.store stateForQuery:name];
    BOOL haveBaseline = (st && st.version == version);
    if (haveBaseline && [st.resultHash isEqualToString:resultHash]) {
        [self.store setLastRun:now forQuery:name];
        LogDebug(@"[InvScheduler] %@ is unchanged.", name);
        return YES;
    }

    BOOL full = snapshot || !haveBaseline;
    NSMutableDictionary *payload = [@{@"client_id": [MPSettings sharedInstance].ccuid ?: @"",
                                      @"query": name,
                                      @"query_version": @(version),
                                      @"collected_at": @((long long)now),
                                      @"mode": q[@"mode"],
                                      @"full": [NSNumber numberWithBool:(full && !snapshot)],  // a JSON true/false, @(int expression) would be 0/1
                                      @"result_hash": resultHash} mutableCopy];
    if (full) {
        payload[@"rows"] = current.allValues;
    } else {
        NSDictionary *previous = [self.store rowsForQuery:name];
        NSMutableArray *added = [NSMutableArray array], *removed = [NSMutableArray array];
        [current enumerateKeysAndObjectsUsingBlock:^(NSString *hash, NSDictionary *row, BOOL *stop) {
            if (!previous[hash]) [added addObject:@{@"row_hash": hash, @"data": row}];
        }];
        for (NSString *hash in previous) {
            if (!current[hash]) [removed addObject:hash];
        }
        payload[@"added"] = added;
        payload[@"removed"] = removed;
    }

    if (![self.spool enqueuePayload:payload]) {
        self.retryAt[name] = [NSDate dateWithTimeIntervalSinceNow:kInvRetryAfterFailure];
        return NO;
    }
    LogInfo(@"[InvScheduler] %@ queued (%@, %lu rows).", name, full ? @"full" : @"diff", (unsigned long)current.count);
    [self.uploader drainSpool];
    return YES;
}

@end
