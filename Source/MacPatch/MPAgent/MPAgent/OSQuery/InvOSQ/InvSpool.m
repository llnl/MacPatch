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

#import "InvSpool.h"
#import "InvCore.h"
#import "MacPatch.h"

static NSString * const kInvSpoolDir = @"/Library/MacPatch/Client/Data/inventory-spool";
static const unsigned long long kInvSpoolMaxBytes = 100ULL * 1024 * 1024;
static NSString * const kInvSpoolExt = @".json.gz";

@interface InvSpool ()
@property (nonatomic, copy)   NSString *directory;
@property (nonatomic, assign) unsigned long long maxBytes;
@property (nonatomic, strong) NSLock *lock;
@end

@implementation InvSpool

+ (instancetype)shared
{
    static InvSpool *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shared = [[InvSpool alloc] initWithDirectory:kInvSpoolDir maxBytes:kInvSpoolMaxBytes]; });
    return shared;
}

- (instancetype)initWithDirectory:(NSString *)directory maxBytes:(unsigned long long)maxBytes
{
    self = [super init];
    if (self) {
        _directory = [directory copy];
        _maxBytes = maxBytes;
        _lock = [[NSLock alloc] init];
    }
    return self;
}

// File names are "<16 digit milliseconds>-<query>.json.gz", so a name sort is FIFO.
- (NSArray<NSString *> *)sortedNames
{
    NSArray *names = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:self.directory error:nil] ?: @[];
    names = [names filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"SELF ENDSWITH %@", kInvSpoolExt]];
    return [names sortedArrayUsingSelector:@selector(compare:)];
}

static NSString *InvQueryOfFile(NSString *name)
{
    NSRange dash = [name rangeOfString:@"-"];
    if (dash.location == NSNotFound) return @"";
    NSString *rest = [name substringFromIndex:dash.location + 1];
    return [rest substringToIndex:rest.length - kInvSpoolExt.length];
}

- (BOOL)enqueuePayload:(NSDictionary *)payload
{
    NSError *err = nil;
    NSData *json = [NSJSONSerialization dataWithJSONObject:payload options:0 error:&err];
    NSData *gz = json ? [InvCore gzip:json] : nil;
    if (!gz) {
        LogError(@"[InvSpool] Failed to encode payload for %@: %@", payload[@"query"], err.localizedDescription);
        return NO;
    }

    [self.lock lock];
    @try {
        NSFileManager *fm = [NSFileManager defaultManager];
        [fm createDirectoryAtPath:self.directory withIntermediateDirectories:YES attributes:@{NSFilePosixPermissions: @(0700)} error:nil];

        unsigned long long stamp = (unsigned long long)([[NSDate date] timeIntervalSince1970] * 1000);
        NSString *path;
        do {
            path = [self.directory stringByAppendingPathComponent:[NSString stringWithFormat:@"%016llu-%@%@", stamp++, payload[@"query"], kInvSpoolExt]];
        } while ([fm fileExistsAtPath:path]);

        if (![gz writeToFile:path options:NSDataWritingAtomic error:&err]) {
            LogError(@"[InvSpool] Failed to write %@: %@", path, err.localizedDescription);
            return NO;
        }
        [fm setAttributes:@{NSFilePosixPermissions: @(0600)} ofItemAtPath:path error:nil];
        [self enforceLimitKeeping:path];
        return YES;
    } @finally {
        [self.lock unlock];
    }
}

// Drops the oldest payloads until the spool fits. The caller holds the lock.
- (void)enforceLimitKeeping:(NSString *)newest
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray *names = [self sortedNames];
    unsigned long long total = 0;
    NSMutableArray *sizes = [NSMutableArray array];
    for (NSString *n in names) {
        unsigned long long sz = [[fm attributesOfItemAtPath:[self.directory stringByAppendingPathComponent:n] error:nil] fileSize];
        [sizes addObject:@(sz)];
        total += sz;
    }
    for (NSUInteger i = 0; i < names.count && total > self.maxBytes; i++) {
        NSString *path = [self.directory stringByAppendingPathComponent:names[i]];
        if ([path isEqualToString:newest]) break;
        LogWarning(@"[InvSpool] Spool is over its limit, dropping %@", names[i]);
        [fm removeItemAtPath:path error:nil];
        total -= [sizes[i] unsignedLongLongValue];
    }
}

- (NSArray<NSString *> *)pendingFiles
{
    [self.lock lock];
    NSMutableArray *paths = [NSMutableArray array];
    for (NSString *n in [self sortedNames]) [paths addObject:[self.directory stringByAppendingPathComponent:n]];
    [self.lock unlock];
    return paths;
}

- (BOOL)hasPendingForQuery:(NSString *)name
{
    BOOL found = NO;
    [self.lock lock];
    for (NSString *n in [self sortedNames]) {
        if ([InvQueryOfFile(n) isEqualToString:name]) { found = YES; break; }
    }
    [self.lock unlock];
    return found;
}

- (void)removeFile:(NSString *)path
{
    [self.lock lock];
    [[NSFileManager defaultManager] removeItemAtPath:path error:nil];
    [self.lock unlock];
}

- (void)removeAllForQuery:(NSString *)name
{
    [self.lock lock];
    for (NSString *n in [self sortedNames]) {
        if ([InvQueryOfFile(n) isEqualToString:name]) {
            [[NSFileManager defaultManager] removeItemAtPath:[self.directory stringByAppendingPathComponent:n] error:nil];
        }
    }
    [self.lock unlock];
}

@end
