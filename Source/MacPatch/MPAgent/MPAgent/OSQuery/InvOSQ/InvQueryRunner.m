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

#import "InvQueryRunner.h"
#import "InvCore.h"
#import "../OSQuery.h"
#import "MacPatch.h"

NSErrorDomain const InvQueryRunnerErrorDomain = @"gov.llnl.mp.inventory.runner";

// Written by the runner queue, read by the caller once the semaphore fires.
@interface InvRunResult : NSObject
@property (nonatomic, strong) NSArray *rows;
@property (nonatomic, strong) NSError *error;
@end
@implementation InvRunResult
@end

@interface InvQueryRunner ()
@property (nonatomic, strong) dispatch_queue_t queue;
@end

@implementation InvQueryRunner

+ (instancetype)shared
{
    static InvQueryRunner *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shared = [[InvQueryRunner alloc] init]; });
    return shared;
}

- (instancetype)init
{
    self = [super init];
    if (self) {
        _queue = dispatch_queue_create("gov.llnl.mpagent.inventory.runner", DISPATCH_QUEUE_SERIAL);
    }
    return self;
}

static NSError *InvRunnerError(InvQueryRunnerError code, NSString *message)
{
    return [NSError errorWithDomain:InvQueryRunnerErrorDomain code:code userInfo:@{NSLocalizedDescriptionKey: message}];
}

- (NSArray<NSDictionary<NSString *, NSString *> *> *)runSQL:(NSString *)sql
                                                    timeout:(NSTimeInterval)timeout
                                                    maxRows:(NSUInteger)maxRows
                                                      error:(NSError **)error
{
    NSString *violation = [InvCore selectViolationInSQL:sql];
    if (violation) {
        if (error) *error = InvRunnerError(InvQueryRunnerErrorNotSelect, violation);
        return nil;
    }

    InvRunResult *result = [[InvRunResult alloc] init];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(self.queue, ^{
        @autoreleasepool {
            NSError *err = nil;
            NSString *json = [OSQuery runQuery:sql error:&err];
            if (!json) {
                result.error = err ?: InvRunnerError(InvQueryRunnerErrorFailed, @"osquery returned no result.");
            } else {
                id parsed = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding] options:0 error:&err];
                if (![parsed isKindOfClass:[NSArray class]]) {
                    result.error = err ?: InvRunnerError(InvQueryRunnerErrorFailed, @"osquery result is not a JSON array.");
                } else {
                    result.rows = parsed;
                }
            }
        }
        dispatch_semaphore_signal(done);
    });

    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC))) != 0) {
        if (error) *error = InvRunnerError(InvQueryRunnerErrorTimeout, [NSString stringWithFormat:@"Query timed out after %.0f seconds.", timeout]);
        return nil;
    }
    if (result.error) {
        if (error) *error = result.error;
        return nil;
    }
    if (result.rows.count > maxRows) {
        if (error) *error = InvRunnerError(InvQueryRunnerErrorTooManyRows,
                                           [NSString stringWithFormat:@"Query returned %lu rows, the limit is %lu.", (unsigned long)result.rows.count, (unsigned long)maxRows]);
        return nil;
    }

    // osquery returns strings, make sure nothing else gets through
    NSMutableArray *rows = [NSMutableArray arrayWithCapacity:result.rows.count];
    for (id row in result.rows) {
        if (![row isKindOfClass:[NSDictionary class]]) continue;
        NSMutableDictionary *clean = [NSMutableDictionary dictionaryWithCapacity:[row count]];
        for (id key in row) {
            id v = row[key];
            clean[[key description]] = (v == [NSNull null]) ? @"" : ([v isKindOfClass:[NSString class]] ? v : [v description]);
        }
        [rows addObject:clean];
    }
    return rows;
}

- (NSArray<NSDictionary<NSString *, NSString *> *> *)schemaForTable:(NSString *)table error:(NSError **)error
{
    // PRAGMA is not a SELECT, so this bypasses runSQL:. The name is checked, nothing else goes into the SQL.
    NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:@"^[a-z_][a-z0-9_]{0,127}$" options:0 error:nil];
    if ([re numberOfMatchesInString:table options:0 range:NSMakeRange(0, table.length)] == 0) {
        if (error) *error = InvRunnerError(InvQueryRunnerErrorNotSelect, @"Invalid table name.");
        return nil;
    }

    InvRunResult *result = [[InvRunResult alloc] init];
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    dispatch_async(self.queue, ^{
        @autoreleasepool {
            NSError *err = nil;
            NSString *json = [OSQuery runQuery:[NSString stringWithFormat:@"PRAGMA table_info(%@)", table] error:&err];
            id parsed = json ? [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding] options:0 error:&err] : nil;
            if ([parsed isKindOfClass:[NSArray class]]) result.rows = parsed;
            else result.error = err ?: InvRunnerError(InvQueryRunnerErrorFailed, @"osquery returned no schema.");
        }
        dispatch_semaphore_signal(done);
    });
    if (dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 30 * NSEC_PER_SEC)) != 0) {
        if (error) *error = InvRunnerError(InvQueryRunnerErrorTimeout, @"Schema query timed out.");
        return nil;
    }
    if (result.error) {
        if (error) *error = result.error;
        return nil;
    }
    if (result.rows.count == 0) {
        if (error) *error = InvRunnerError(InvQueryRunnerErrorFailed, @"No such table.");
        return nil;
    }
    NSMutableArray *cols = [NSMutableArray array];
    for (NSDictionary *r in result.rows) {
        [cols addObject:@{@"name": [r[@"name"] description] ?: @"", @"type": [r[@"type"] description] ?: @""}];
    }
    return cols;
}

- (NSDictionary *)capabilities:(NSError **)error
{
    NSArray *ver = [self runSQL:@"SELECT version FROM osquery_info" timeout:30 maxRows:10 error:error];
    if (ver.count == 0) return nil;
    NSArray *tbl = [self runSQL:@"SELECT name FROM osquery_registry WHERE registry = 'table'" timeout:30 maxRows:10000 error:error];
    if (!tbl) return nil;

    NSMutableSet *tables = [NSMutableSet set];
    for (NSDictionary *r in tbl) {
        NSString *table = r[@"name"];
        if (table.length) [tables addObject:table];
    }
    return @{@"osquery_version": ((NSDictionary *)ver.firstObject)[@"version"] ?: @"",
             @"tables": [tables.allObjects sortedArrayUsingSelector:@selector(compare:)]};
}

@end
