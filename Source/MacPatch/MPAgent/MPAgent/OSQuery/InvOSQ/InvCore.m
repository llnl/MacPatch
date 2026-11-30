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

#import "InvCore.h"
#import <CommonCrypto/CommonDigest.h>
#import <zlib.h>

@implementation InvCore

#pragma mark - Hashing

static NSString *InvText(id value)
{
    if (!value || value == [NSNull null]) return @"";
    if ([value isKindOfClass:[NSString class]]) return value;
    return [value description];
}

// Appends `s` as a JSON string the way Python's json.dumps(ensure_ascii=False) writes it.
static void InvAppendJSONString(NSMutableString *out, NSString *s)
{
    [out appendString:@"\""];
    NSUInteger len = s.length, runStart = 0;
    for (NSUInteger i = 0; i < len; i++)
    {
        unichar c = [s characterAtIndex:i];
        NSString *esc = nil;
        switch (c) {
            case '"':  esc = @"\\\""; break;
            case '\\': esc = @"\\\\"; break;
            case '\n': esc = @"\\n";  break;
            case '\r': esc = @"\\r";  break;
            case '\t': esc = @"\\t";  break;
            case '\b': esc = @"\\b";  break;
            case '\f': esc = @"\\f";  break;
            default:
                if (c < 0x20) esc = [NSString stringWithFormat:@"\\u%04x", c];
                break;
        }
        if (esc) {
            if (i > runStart) [out appendString:[s substringWithRange:NSMakeRange(runStart, i - runStart)]];
            [out appendString:esc];
            runStart = i + 1;
        }
    }
    if (len > runStart) [out appendString:[s substringWithRange:NSMakeRange(runStart, len - runStart)]];
    [out appendString:@"\""];
}

+ (NSString *)canonicalRow:(NSDictionary *)row ignoreColumns:(NSArray<NSString *> *)ignore
{
    NSSet *skip = ignore.count ? [NSSet setWithArray:ignore] : nil;
    NSMutableDictionary<NSString *, NSString *> *data = [NSMutableDictionary dictionaryWithCapacity:row.count];
    for (id key in row) {
        NSString *k = InvText(key);
        if ([skip containsObject:k]) continue;
        data[k] = InvText(row[key]);
    }

    // UTF-8 byte order is code point order, which is what Python sorts by.
    NSArray *keys = [data.allKeys sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        const char *x = a.UTF8String, *y = b.UTF8String;
        int r = strcmp(x, y);
        return r < 0 ? NSOrderedAscending : (r > 0 ? NSOrderedDescending : NSOrderedSame);
    }];

    NSMutableString *out = [NSMutableString stringWithString:@"{"];
    BOOL first = YES;
    for (NSString *k in keys) {
        if (!first) [out appendString:@","];
        first = NO;
        InvAppendJSONString(out, k);
        [out appendString:@":"];
        InvAppendJSONString(out, data[k]);
    }
    [out appendString:@"}"];
    return out;
}

+ (NSString *)rowHash:(NSDictionary *)row ignoreColumns:(NSArray<NSString *> *)ignore
{
    return [self sha256Hex:[[self canonicalRow:row ignoreColumns:ignore] dataUsingEncoding:NSUTF8StringEncoding]];
}

+ (NSString *)resultHashForRowHashes:(id<NSFastEnumeration>)rowHashes
{
    NSMutableSet *distinct = [NSMutableSet set];
    for (NSString *h in rowHashes) [distinct addObject:h];
    // Hex digests are ASCII, so a plain string sort matches Python's.
    NSArray *sorted = [distinct.allObjects sortedArrayUsingSelector:@selector(compare:)];
    return [self sha256Hex:[[sorted componentsJoinedByString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding]];
}

+ (NSString *)sha256Hex:(NSData *)data
{
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", digest[i]];
    return hex;
}

#pragma mark - SQL check

// Lower case copy of the SQL with comments removed and string literals replaced by 0, mirroring the
// server check. Returns nil on an unterminated quote or comment.
static NSString *InvMaskSQL(NSString *sql)
{
    static NSRegularExpression *token;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        token = [NSRegularExpression regularExpressionWithPattern:@"'(?:[^']|'')*'|\"(?:[^\"]|\"\")*\"|`[^`]*`|--[^\\n]*|/\\*.*?\\*/"
                                                          options:NSRegularExpressionDotMatchesLineSeparators
                                                            error:nil];
    });
    NSMutableString *out = [sql mutableCopy];
    NSArray *matches = [token matchesInString:sql options:0 range:NSMakeRange(0, sql.length)];
    for (NSTextCheckingResult *m in [matches reverseObjectEnumerator]) {
        NSString *t = [sql substringWithRange:m.range];
        NSString *rep = @" ";
        if ([t hasPrefix:@"'"]) rep = @" 0 ";
        else if ([t hasPrefix:@"\""] || [t hasPrefix:@"`"]) rep = [t substringWithRange:NSMakeRange(1, t.length - 2)];
        [out replaceCharactersInRange:m.range withString:rep];
    }
    NSString *lower = out.lowercaseString;
    if ([lower containsString:@"'"] || [lower containsString:@"\""] || [lower containsString:@"`"] || [lower containsString:@"/*"]) {
        return nil;
    }
    return lower;
}

+ (NSString *)selectViolationInSQL:(NSString *)sql
{
    NSString *trimmed = [sql stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (trimmed.length == 0) return @"SQL is empty.";

    NSString *masked = InvMaskSQL(trimmed);
    if (!masked) return @"Unterminated quote or comment.";
    masked = [masked stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([masked hasSuffix:@";"]) masked = [masked substringToIndex:masked.length - 1];
    if ([masked containsString:@";"]) return @"Only one statement is allowed.";

    static NSRegularExpression *start, *forbidden, *events;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        start = [NSRegularExpression regularExpressionWithPattern:@"^\\s*(select|with)\\b" options:0 error:nil];
        forbidden = [NSRegularExpression regularExpressionWithPattern:@"\\b(insert|update|delete|drop|create|alter|attach|detach|pragma|vacuum|reindex)\\b" options:0 error:nil];
        events = [NSRegularExpression regularExpressionWithPattern:@"\\b[a-z_][a-z0-9_]*_events\\b" options:0 error:nil];
    });
    NSRange all = NSMakeRange(0, masked.length);
    if ([start numberOfMatchesInString:masked options:0 range:all] == 0) return @"Only SELECT statements are allowed.";
    if ([forbidden numberOfMatchesInString:masked options:0 range:all] > 0) return @"Only read-only statements are allowed.";
    if ([events numberOfMatchesInString:masked options:0 range:all] > 0) return @"Event tables are not available to the agent.";
    return nil;
}

#pragma mark - gzip

+ (NSData *)gzip:(NSData *)data
{
    z_stream zs = {0};
    // windowBits 15 + 16 writes a gzip wrapper
    if (deflateInit2(&zs, Z_DEFAULT_COMPRESSION, Z_DEFLATED, 15 + 16, 8, Z_DEFAULT_STRATEGY) != Z_OK) return nil;
    NSMutableData *out = [NSMutableData dataWithLength:deflateBound(&zs, (uLong)data.length) + 32];
    zs.next_in = (Bytef *)data.bytes;
    zs.avail_in = (uInt)data.length;
    zs.next_out = out.mutableBytes;
    zs.avail_out = (uInt)out.length;
    int rc = deflate(&zs, Z_FINISH);
    deflateEnd(&zs);
    if (rc != Z_STREAM_END) return nil;
    out.length = zs.total_out;
    return out;
}

+ (NSData *)gunzip:(NSData *)data
{
    z_stream zs = {0};
    if (inflateInit2(&zs, 15 + 32) != Z_OK) return nil;
    NSMutableData *out = [NSMutableData dataWithLength:MAX(data.length * 4, 4096)];
    zs.next_in = (Bytef *)data.bytes;
    zs.avail_in = (uInt)data.length;
    int rc = Z_OK;
    while (rc == Z_OK) {
        if (zs.total_out >= out.length) out.length += out.length;
        zs.next_out = (Bytef *)out.mutableBytes + zs.total_out;
        zs.avail_out = (uInt)(out.length - zs.total_out);
        rc = inflate(&zs, Z_NO_FLUSH);
    }
    inflateEnd(&zs);
    if (rc != Z_STREAM_END) return nil;
    out.length = zs.total_out;
    return out;
}

@end
