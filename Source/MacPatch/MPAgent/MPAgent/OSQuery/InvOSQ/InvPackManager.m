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

#import "InvPackManager.h"
#import "MacPatch.h"

static NSString * const kInvPackPath = @"/Library/MacPatch/Client/Data/inventory-pack.json";
static NSString * const kInvMetaETag = @"pack_etag";
static NSString * const kInvMetaResyncPrefix = @"resync:";
static const NSInteger kInvMinInterval = 60;
static const NSInteger kInvDefaultMaxRows = 5000;

@interface InvPackManager ()
@property (nonatomic, strong) InvStateStore *store;
@property (nonatomic, strong) InvSpool *spool;
@property (nonatomic, strong) InvUploader *uploader;
@property (nonatomic, strong) NSDictionary *pack;
@end

@implementation InvPackManager

- (instancetype)initWithStore:(InvStateStore *)store spool:(InvSpool *)spool uploader:(InvUploader *)uploader
{
    self = [super init];
    if (self) {
        _store = store;
        _spool = spool;
        _uploader = uploader;
        NSData *cached = [NSData dataWithContentsOfFile:kInvPackPath];
        id obj = cached ? [NSJSONSerialization JSONObjectWithData:cached options:0 error:nil] : nil;
        if ([obj isKindOfClass:[NSDictionary class]]) _pack = obj;
    }
    return self;
}

- (BOOL)refresh
{
    // only ask for a 304 when the cached pack is there to fall back on
    NSString *etag = self.pack ? [self.store metaValueForKey:kInvMetaETag] : nil;
    NSData *data = nil;
    NSString *newETag = nil;
    NSInteger status = [self.uploader getPackWithETag:etag data:&data responseETag:&newETag];

    if (status == 304) {
        LogDebug(@"[InvPackManager] Pack is unchanged.");
        return YES;
    }
    if (status != 200 || !data) {
        LogWarning(@"[InvPackManager] Fetching the pack failed (%ld).", (long)status);
        return NO;
    }

    // the body is the standard {errorno, errormsg, result} envelope
    NSDictionary *envelope = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    NSDictionary *pack = [envelope isKindOfClass:[NSDictionary class]] ? envelope[@"result"] : nil;
    if (![pack isKindOfClass:[NSDictionary class]] || ![pack[@"queries"] isKindOfClass:[NSArray class]]) {
        LogError(@"[InvPackManager] The pack response is not valid.");
        return NO;
    }

    NSData *packJSON = [NSJSONSerialization dataWithJSONObject:pack options:0 error:nil];
    if (packJSON) {
        [packJSON writeToFile:kInvPackPath options:NSDataWritingAtomic error:nil];
        [[NSFileManager defaultManager] setAttributes:@{NSFilePosixPermissions: @(0600)} ofItemAtPath:kInvPackPath error:nil];
    }
    self.pack = pack;
    [self.store setMetaValue:newETag forKey:kInvMetaETag];
    [self reconcile];
    LogInfo(@"[InvPackManager] Pack updated, %lu queries.", (unsigned long)[self queries].count);
    return YES;
}

- (NSArray<NSDictionary *> *)queries
{
    NSMutableArray *out = [NSMutableArray array];
    NSMutableSet *seen = [NSMutableSet set];
    NSRegularExpression *nameRE = [NSRegularExpression regularExpressionWithPattern:@"^[A-Za-z0-9_.-]{1,64}$" options:0 error:nil];

    for (id item in self.pack[@"queries"]) {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        NSString *name = item[@"name"], *sql = item[@"sql"], *mode = item[@"mode"];
        NSInteger interval = [item[@"interval"] integerValue];
        NSInteger version = [item[@"version"] integerValue];
        NSInteger maxRows = [item[@"max_rows"] integerValue];

        if (![name isKindOfClass:[NSString class]] || [nameRE numberOfMatchesInString:name options:0 range:NSMakeRange(0, name.length)] == 0
            || [seen containsObject:name]) {
            LogError(@"[InvPackManager] Skipping a query with an invalid name.");
            continue;
        }
        if (![sql isKindOfClass:[NSString class]] || ![@[@"snapshot", @"diff"] containsObject:mode ?: @""] || version < 1) {
            LogError(@"[InvPackManager] Skipping invalid query %@.", name);
            continue;
        }
        NSArray *ignore = [item[@"ignore_columns"] isKindOfClass:[NSArray class]] ? item[@"ignore_columns"] : @[];
        ignore = [ignore filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(id v, id b) { return [v isKindOfClass:[NSString class]]; }]];

        [seen addObject:name];
        [out addObject:@{@"name": name, @"sql": sql, @"mode": mode, @"version": @(version),
                         @"interval": @(MAX(interval, kInvMinInterval)),
                         @"ignore_columns": ignore,
                         @"max_rows": @(maxRows > 0 ? maxRows : kInvDefaultMaxRows)}];
    }
    return out;
}

#pragma mark - Reconcile

// Forget a query: its next run sends a full result and nothing computed against the old rows is sent.
- (void)resetQuery:(NSString *)name reason:(NSString *)reason
{
    LogInfo(@"[InvPackManager] Resetting %@ (%@).", name, reason);
    [self.store deleteQuery:name];
    [self.spool removeAllForQuery:name];
}

- (void)reconcile
{
    NSArray *queries = [self queries];
    NSMutableSet *names = [NSMutableSet set];
    for (NSDictionary *q in queries) [names addObject:q[@"name"]];

    for (NSString *stored in [self.store queryNames]) {
        if (![names containsObject:stored]) [self resetQuery:stored reason:@"removed from the pack"];
    }
    for (NSDictionary *q in queries) {
        InvQueryState *st = [self.store stateForQuery:q[@"name"]];
        if (st && st.version != [q[@"version"] integerValue]) [self resetQuery:q[@"name"] reason:@"new query version"];
    }

    // A resync stays on the server until its full result is applied; reset once per pack so the pending
    // full result is not thrown away by the next refresh.
    NSString *packHash = [self.pack[@"pack_hash"] description] ?: @"";
    NSSet *resync = [NSSet setWithArray:[self.pack[@"resync"] isKindOfClass:[NSArray class]] ? self.pack[@"resync"] : @[]];
    for (NSString *key in [self.store metaKeysWithPrefix:kInvMetaResyncPrefix]) {
        if (![resync containsObject:[key substringFromIndex:kInvMetaResyncPrefix.length]]) [self.store setMetaValue:nil forKey:key];
    }
    for (NSString *name in resync) {
        if (![names containsObject:name]) continue;
        NSString *key = [kInvMetaResyncPrefix stringByAppendingString:name];
        if ([[self.store metaValueForKey:key] isEqualToString:packHash]) continue;
        [self resetQuery:name reason:@"resync requested"];
        [self.store setMetaValue:packHash forKey:key];
    }
}

@end
