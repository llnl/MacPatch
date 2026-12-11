//
//  MPSettings.m
//  MPLibrary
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

#import "MPSettings.h"
#import "Constants.h"
static const void *kMPSettingsMutationQueueKey = &kMPSettingsMutationQueueKey;

#import <IOKit/IOKitLib.h>

#import "Agent.h"
#import "Server.h"
#import "Suserver.h"
#import "Task.h"
#import "MPHTTPRequest.h"

#define SCHEMA_REV  340



static MPSettings *_instance = nil; 
static dispatch_once_t _onceToken;
static dispatch_queue_t _settingsQueue = NULL;

@interface MPSettings ()

@property (nonatomic, readwrite) NSFileManager *fm;

@property (nonatomic, strong, readwrite) NSString *ccuid;
@property (nonatomic, strong, readwrite) NSString *clientID;
@property (nonatomic, strong, readwrite) NSString *serialno;
@property (nonatomic, strong, readwrite) NSString *osver;
@property (nonatomic, strong, readwrite) NSString *ostype;
@property (nonatomic, strong, readwrite) NSString *agentVer;
@property (nonatomic, strong, readwrite) NSString *clientVer;

@property (nonatomic, strong, readwrite) Agent *agent;
@property (nonatomic, strong, readwrite) NSArray *servers;
@property (nonatomic, strong, readwrite) NSArray *suservers;
@property (nonatomic, strong, readwrite) NSArray *tasks;

@property (nonatomic, strong) dispatch_queue_t mutationQueue;

@end

@implementation MPSettings

@synthesize fm;

@synthesize ccuid;
@synthesize clientID;
@synthesize serialno;
@synthesize osver;
@synthesize ostype;
@synthesize agentVer;
@synthesize clientVer;

@synthesize agent;
@synthesize servers;
@synthesize suservers;
@synthesize tasks;

+ (MPSettings *)sharedInstance
{
    dispatch_once(&_onceToken, ^{
        _instance = [[super allocWithZone:NULL] init];
        // Initialize
        _instance.fm = [NSFileManager defaultManager];
        {
            dispatch_queue_t q = dispatch_queue_create("gov.llnl.mp.lib.settings", DISPATCH_QUEUE_SERIAL);
            dispatch_queue_set_specific(q, kMPSettingsMutationQueueKey, (void *)kMPSettingsMutationQueueKey, NULL);
            _instance.mutationQueue = q;
        }
        _settingsQueue = _instance.mutationQueue;
        // Set Permissions on db file
        NSMutableDictionary *dict = [[NSMutableDictionary alloc] init];
        dict[NSFilePosixPermissions] = @511; // 0777
        NSError *error = nil;
        [_instance.fm setAttributes:dict ofItemAtPath:MP_AGENT_SETTINGS error:&error];
        [_instance setCcuid:[_instance clientIDStr]];
        [_instance setClientID:_instance.ccuid];
        [_instance setSerialno:[_instance clientSerialNumber]];
        [_instance collectOSInfo];
        (void)[_instance settings];
        [_instance collectAgentVersionData];
    });
    return _instance;
}

#pragma mark Singleton Methods

+ (id)allocWithZone:(NSZone *)zone
{
    return [self sharedInstance];
}

- (id)copyWithZone:(NSZone *)zone
{
    return self;
}

#pragma mark - Public
- (BOOL)refresh
{
    __block BOOL ok = NO;
    if (dispatch_get_specific(kMPSettingsMutationQueueKey)) {
        ok = [self settings];
    } else {
        dispatch_sync(_settingsQueue, ^{
            ok = [self settings];
        });
    }
    return ok;
}

- (BOOL)settings
{
    __block BOOL success = YES;
    void (^work)(void) = ^{
        NSDictionary *_settings;
        if (![self->fm fileExistsAtPath:MP_AGENT_SETTINGS])
        {
            _settings = [self allSettingsFromServer:YES];
            LogInfo(@"Writing new agent settings to disk.");
            if ([self->fm isWritableFileAtPath:[MP_AGENT_SETTINGS stringByDeletingLastPathComponent]]) {
                [_settings writeToFile:MP_AGENT_SETTINGS atomically:YES];
            } else {
                LogError(@"Unable to write file to %@",[MP_AGENT_SETTINGS stringByDeletingLastPathComponent]);
                success = NO;
                return;
            }
        }
        else
        {
            _settings = [NSDictionary dictionaryWithContentsOfFile:MP_AGENT_SETTINGS];
        }
        // Build immutable snapshots
        Agent *newAgent = [[Agent alloc] initWithDictionary:_settings[@"settings"][@"agent"][@"data"]];
        NSArray *newServers = [[self serversFromDictionary:_settings[@"settings"][@"servers"]] copy];
        NSArray *newSUServers = [[self suServersFromDictionary:_settings[@"settings"][@"suservers"]] copy];
        NSArray *newTasks = [_settings[@"settings"][@"tasks"][@"data"] copy];
        self->agent = newAgent;
        self->servers = newServers;
        self->suservers = newSUServers;
        self->tasks = newTasks;
        [self collectAgentVersionData];
    };
    if (dispatch_get_specific(kMPSettingsMutationQueueKey)) {
        work();
    } else {
        dispatch_sync(_settingsQueue, work);
    }
    return success;
}

- (NSDictionary *)settingsRevisionsFromServer:(BOOL)useAgentPlist
{
    NSDictionary *data;
    MPHTTPRequest *req;
    MPWSResult *result;
    
    if (useAgentPlist) {
        req = [[MPHTTPRequest alloc] initWithAgentPlist];
    } else {
        req = [[MPHTTPRequest alloc] init];
    }
    
    NSString *urlPath = [MP_API_PREFIX @"/agent/config/info" stringByAppendingPathComponent:self.ccuid];
    result = [req runSyncGET:urlPath];
    
    if (result.statusCode >= 200 && result.statusCode <= 299) {
        LogInfo(@"Agent Settings data, returned true.");
        data = result.result[@"data"][@"settings"];
    } else {
        LogError(@"Agent Settings data, returned false.");
        LogDebug(@"%@",result.toDictionary);
        return nil;
    }
    
    return data;
}

- (NSDictionary *)allSettingsFromServer:(BOOL)useAgentPlist
{
    NSDictionary *data;
    MPHTTPRequest *req;
    MPWSResult *result;
    
    if (useAgentPlist) {
        LogDebug(@"[MPHTTPRequest] Using Agent Plist");
        req = [[MPHTTPRequest alloc] initWithAgentPlist];
    } else {
        req = [[MPHTTPRequest alloc] init];
    }
    
    NSString *urlPath = [MP_API_PREFIX @"/agent/config/data" stringByAppendingPathComponent:self.ccuid];
    result = [req runSyncGET:urlPath];
    
    if (result.statusCode >= 200 && result.statusCode <= 299) {
        LogInfo(@"Agent Settings data, returned true.");
        data = result.result[@"data"];
    } else {
        LogError(@"Agent Settings data, returned false.");
        LogDebug(@"%@",result.toDictionary);
        return nil;
    }
    
    return data;
}

- (BOOL)compareAndUpdateSettings:(NSDictionary *)remoteSettingsRevs
{
    __block BOOL ok = YES;
    void (^work)(void) = ^{
        [self refresh];
        
        NSDictionary *local = [NSDictionary dictionaryWithContentsOfFile:MP_AGENT_SETTINGS];
        NSDictionary *localRevs = local[@"revs"];
        NSString *localID = self.agent.groupId;
        NSString *remoteID = @"";
        NSDictionary *remoteRevs = remoteSettingsRevs[@"revs"];
        if (!remoteSettingsRevs) {
            LogError(@"Unable to obtain remote data. Network connection may be down.");
            ok = NO;
            return;
        }
        
        if ([localRevs isEqualToDictionary:remoteRevs])
        {
            LogDebug(@"Setting Revisions did match.");
            ok = YES;
        } else {
            LogInfo(@"Setting Revisions did not match. Updating settings.");
            LogDebug(@"localRevs: %@",localRevs);
            LogDebug(@"remoteSettingsRevs: %@",remoteRevs);
            NSDictionary *remoteSettings = [self allSettingsFromServer:NO];
            
            if (!remoteSettingsRevs[@"id"]) {
                remoteID = remoteSettings[@"settings"][@"agent"][@"data"][@"client_group_id"];
            } else {
                remoteID = remoteSettingsRevs[@"id"];
            }
            
            if (![localID isEqualToString:remoteID])
            {
                // Update all, group id does not match
                LogInfo(@"Client group has been changed. Update all settings.");
                localRevs = @{@"agent":@0,@"servers":@0,@"suservers":@0,@"tasks":@0,@"swrestrictions":@0};
            }
            
            if ([[remoteRevs objectForKey:@"agent"] intValue] != [[localRevs objectForKey:@"agent"] intValue]) {
                // Usdate Agent Settings
                LogInfo(@"Update Agent Settings, settings did not match.");
                [self updateSettingsUsingKey:@"agent" settings:remoteSettings[@"settings"][@"agent"]];
            }
            if ([[remoteRevs objectForKey:@"servers"] intValue] != [[localRevs objectForKey:@"servers"] intValue]) {
                // Usdate Servers
                LogInfo(@"Update Agent Servers, servers did not match.");
                // Massage data before entering it in to the plist
                NSDictionary *d = [self serverSettingsFromDictionary:remoteSettings[@"settings"][@"servers"]];
                [self updateSettingsUsingKey:@"servers" settings:d];
            }
            if ([[remoteRevs objectForKey:@"suservers"] intValue] != [[localRevs objectForKey:@"suservers"] intValue]) {
                // Usdate SUServers
                LogInfo(@"Update Agent SUServers, SUServers did not match.");
                [self updateSettingsUsingKey:@"suservers" settings:remoteSettings[@"settings"][@"suservers"]];
            }
            if ([[remoteRevs objectForKey:@"tasks"] intValue] != [[localRevs objectForKey:@"tasks"] intValue]) {
                // Usdate Tasks
                LogInfo(@"Update Agent tasks, tasks did not match.");
                [self updateSettingsUsingKey:@"tasks" settings:remoteSettings[@"settings"][@"tasks"]];
            }
            if ([[remoteRevs objectForKey:@"swrestrictions"] intValue] != [[localRevs objectForKey:@"swrestrictions"] intValue]) {
                // Update Software Restrictions
                LogInfo(@"Update Software restrictions, restrictions did not match.");
                if ([self writeNewSoftwareRestritionsFile]) {
                    NSMutableDictionary *dict = [NSMutableDictionary dictionaryWithContentsOfFile:MP_AGENT_SETTINGS];
                    [dict[@"revs"] setObject:[remoteRevs objectForKey:@"swrestrictions"] forKey:@"swrestrictions"];
                    [dict writeToFile:MP_AGENT_SETTINGS atomically:YES];
                }
            }
            LogInfo(@"Setting have been updated.");
            ok = YES;
        }
    };
    if (dispatch_get_specific(kMPSettingsMutationQueueKey)) {
        work();
    } else {
        dispatch_sync(_settingsQueue, work);
    }
    return ok;
}

- (void)updateSettingsUsingKey:(NSString *)key settings:(NSDictionary *)agentSettings
{
    if (agentSettings)
    {
        if (dispatch_get_specific(kMPSettingsMutationQueueKey)) {
            NSMutableDictionary *dict = [NSMutableDictionary dictionaryWithContentsOfFile:MP_AGENT_SETTINGS];
            [dict[@"settings"] setObject:agentSettings forKey:key];
            [dict[@"revs"] setObject:agentSettings[@"rev"] forKey:key];
            [dict writeToFile:MP_AGENT_SETTINGS atomically:YES];
        } else {
            dispatch_sync(_settingsQueue, ^{
                NSMutableDictionary *dict = [NSMutableDictionary dictionaryWithContentsOfFile:MP_AGENT_SETTINGS];
                [dict[@"settings"] setObject:agentSettings forKey:key];
                [dict[@"revs"] setObject:agentSettings[@"rev"] forKey:key];
                [dict writeToFile:MP_AGENT_SETTINGS atomically:YES];
            });
        }
    }
    else
    {
        LogError(@"Unable to update setting for key \"%@\", value was null.",key);
    }
}

#pragma mark - Private

- (NSString *)clientIDStr
{
    NSString *result = NULL;
    io_struct_inband_t iokit_entry;
    uint32_t bufferSize = 4096; // this signals the longest entry we will take
    io_registry_entry_t ioRegistryRoot = IORegistryEntryFromPath(kIOMasterPortDefault, "IOService:/");
    IORegistryEntryGetProperty(ioRegistryRoot, kIOPlatformUUIDKey, iokit_entry, &bufferSize);
    result = [NSString stringWithCString:iokit_entry encoding:NSASCIIStringEncoding];
    
    IOObjectRelease((unsigned int) iokit_entry);
    IOObjectRelease(ioRegistryRoot);
    
    return result;
}

- (NSString *)clientSerialNumber
{
    NSString *result = nil;
    
    io_registry_entry_t rootEntry = IORegistryEntryFromPath( kIOMasterPortDefault, "IOService:/" );
    CFTypeRef serialAsCFString = NULL;
    
    serialAsCFString = IORegistryEntryCreateCFProperty( rootEntry,
                                                       CFSTR(kIOPlatformSerialNumberKey),
                                                       kCFAllocatorDefault,
                                                       0);
    
    IOObjectRelease( rootEntry );
    if (serialAsCFString == NULL) {
        result = @"NA";
    } else {
        result = [NSString stringWithFormat:@"%@",(__bridge NSString *)serialAsCFString];
        CFRelease(serialAsCFString);
    }
    
    return result;
}

- (void)collectOSInfo
{
    self.osver = @"10.0.0";
    self.ostype = @"Mac OS X";
    
    NSDictionary *results = nil;
    
    NSString *clientVerPath = @"/System/Library/CoreServices/SystemVersion.plist";
    NSString *serverVerPath = @"/System/Library/CoreServices/ServerVersion.plist";
    
    if ([fm fileExistsAtPath:serverVerPath] == TRUE) {
        results = [NSDictionary dictionaryWithContentsOfFile:serverVerPath];
    } else {
        if ([fm fileExistsAtPath:clientVerPath] == TRUE) {
            results = [NSDictionary dictionaryWithContentsOfFile:clientVerPath];
        }
    }
    
    if (results) {
        if ([results objectForKey:@"ProductVersion"]) self.osver = [results objectForKey:@"ProductVersion"];
        if ([results objectForKey:@"ProductName"]) self.ostype = [results objectForKey:@"ProductName"];
    }
}

- (NSDictionary *)settingsRevisionsFromFile
{
    NSDictionary *result = nil;
    if ([fm fileExistsAtPath:MP_AGENT_SETTINGS])
    {
        NSDictionary *_settingsDict = [NSDictionary dictionaryWithContentsOfFile:MP_AGENT_SETTINGS];
        if ([_settingsDict objectForKey:@"revs"]) {
            result = [_settingsDict objectForKey:@"revs"];
        }
    }
    return result;
}

/// Test a server dictionary, honoring its useHTTPS and allowSelfSigned settings.
- (BOOL)serverIsReachable:(NSDictionary *)srv usingPing:(MPServerPing *)ping
{
    BOOL useSSL = srv[@"useHTTPS"] ? ([srv[@"useHTTPS"] integerValue] != 0) : YES;
    return [ping serverHostIsReachable:srv[@"host"]
                                  port:[srv[@"port"] integerValue]
                                useSSL:useSSL
                       allowSelfSigned:([srv[@"allowSelfSigned"] integerValue] == 1)];
}

- (NSArray *)serversFromDictionary:(NSDictionary *)settings
{
    MPServerPing *ping = [MPServerPing new];
    NSMutableArray *_srvs = [NSMutableArray new];
    NSMutableArray *_srvsRaw = [NSMutableArray new];
    NSArray *_raw_srvs = settings[@"data"];
    
    NSDictionary *_master = nil;
    NSDictionary *_proxy = nil;
    
    for (NSDictionary *_srv in _raw_srvs)
    {
        if ([_srv[@"serverType"] integerValue] == 0) {
            _master = [_srv copy];
            continue;
        }
        
        if ([_srv[@"serverType"] integerValue] == 2) {
            if ([self serverIsReachable:_srv usingPing:ping]) {
                _proxy = [_srv copy];
            }
            continue;
        }
        
        if ([self serverIsReachable:_srv usingPing:ping]) {
            [_srvsRaw addObject:[_srv copy]];
        }
    }
    
    BOOL masterReachable = NO;
    if (_master) {
        masterReachable = [self serverIsReachable:_master usingPing:ping];
        if (masterReachable) {
            // Master is a valid server even when it is the only one defined
            [_srvsRaw addObject:_master];
        }
    }
    
    if (_srvsRaw.count == 0 && _master) {
        // No servers which are reachable, add the master server so there
        // is at least 1 server in the array and it can timeout.
        [_srvsRaw addObject:_master];
        LogError(@"No reachable servers. Adding master (%@) to prevent issues. This will timeout.",_master[@"host"]);
    }
    
    if (_proxy) [_srvsRaw addObject:_proxy]; // Add the proxy
    for (NSDictionary *s in _srvsRaw)
    {
        [_srvs addObject:[[Server alloc] initWithDictionary:s]];
    }
    
    // Now we just read the plist, it's server list is randomized on version rev
    return (NSArray *)_srvs;
}


/// Read and randomize and sort MacPatch servers. Returns servers in normal
/// dictionary format, serversFromDictionary method will translate to the
/// model format.
///
/// @param settings servers dictionary
- (NSDictionary *)serverSettingsFromDictionary:(NSDictionary *)settings
{
    NSMutableDictionary *_newSettings = [NSMutableDictionary dictionaryWithDictionary:settings];
    NSMutableArray *_srvs = [NSMutableArray new];
    NSArray *_raw_srvs = settings[@"data"];
    
    NSDictionary *_master = nil;
    NSDictionary *_proxy = nil;
    
    for (NSDictionary *_srv in _raw_srvs)
    {
        if ([_srv[@"serverType"] integerValue] == 0) {
            _master = [_srv copy];
            continue;
        }
        
        if ([_srv[@"serverType"] integerValue] == 2) {
            _proxy = [_srv copy];
            continue;
        }
        
        [_srvs addObject:[_srv copy]];
    }
    
    _srvs = [[self randomizeArray:_srvs] mutableCopy]; // Randomize the array of servers
    if (_master) [_srvs addObject:_master]; // Add the master
    if (_proxy) [_srvs addObject:_proxy]; // Add the proxy
    
    _newSettings[@"data"] = _srvs;
    return _newSettings;
}

- (NSArray *)suServersFromDictionary:(NSDictionary *)settings
{
    NSMutableArray *_srvs = [NSMutableArray new];
    if (@available(macOS 11.0, *)) {
        // macOS 10.13 or later code path
        LogDebug(@"suServersFromDictionary is no longer supported by Apple.");
    } else {
        // code for earlier than 10.14
        
        NSArray *_raw_srvs = settings[@"data"];
        
        NSSortDescriptor * descriptor = [[NSSortDescriptor alloc] initWithKey:@"serverType" ascending:YES];
        _raw_srvs = [_raw_srvs sortedArrayUsingDescriptors:@[descriptor]];
        
        for (NSDictionary *_srv in _raw_srvs)
        {
            [_srvs addObject:[[Suserver alloc] initWithDictionary:_srv]];
        }
    }
    return (NSArray *)_srvs;
}

- (NSArray *)tasksFromDictionary:(NSDictionary *)settings
{
    return settings[@"data"];
}

- (NSArray *)randomizeArray:(NSArray *)arrayToRandomize
{
    NSMutableArray *_newArray = [[NSMutableArray alloc] initWithArray:arrayToRandomize];
    NSUInteger count = [_newArray count];
    for (NSUInteger i = 0; i < count; ++i) {
        // Select a random element between i and end of array to swap with.
        NSInteger nElements = count - i;
        NSInteger n = (arc4random() % nElements) + i;
        [_newArray exchangeObjectAtIndex:i withObjectAtIndex:n];
    }
    
    return (NSArray *)_newArray;
}

- (NSString *)readSoftwareRestrictionRevisionFromFile
{
    if (![fm fileExistsAtPath:SW_RESTRICTIONS_PLIST]) return @"0-0";
    
    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:SW_RESTRICTIONS_PLIST];
    if ([d objectForKey:@"revision"]) {
        return [d objectForKey:@"revision"];
    }
    
    return @"0-0";
}

- (BOOL)writeNewSoftwareRestritionsFile
{
    NSError *err = nil;
    MPRESTfull *mpr = [MPRESTfull new];
    NSDictionary *res = [mpr getSoftwareRestrictions:&err];
    if (err) {
        LogError(@"%@",err.localizedDescription);
        return NO;
    }
    LogInfo(@"[writeNewSoftwareRestritionsFile]: write restrictions to %@",SW_RESTRICTIONS_PLIST);
    LogInfo(@"[writeNewSoftwareRestritionsFile]: restrictions data = %@",res);
    [res writeToFile:SW_RESTRICTIONS_PLIST atomically:NO];
    return YES;
}

- (void)collectAgentVersionData
{
    if (dispatch_get_specific(kMPSettingsMutationQueueKey)) {
        NSDictionary *verData = nil;
        if ([self->fm fileExistsAtPath:AGENT_VER_PLIST]) {
            if ([self->fm isReadableFileAtPath:AGENT_VER_PLIST] == NO ) {
                [self->fm setAttributes:@{NSFilePosixPermissions:@(0664)} ofItemAtPath:AGENT_VER_PLIST error:NULL];
            }
            verData = [NSDictionary dictionaryWithContentsOfFile:AGENT_VER_PLIST];
        } else {
            verData = [NSDictionary dictionaryWithObjects:@[@"NA",@"NA",@"NA",@"NA",@"NA",@"NA"]
                                                   forKeys:@[@"version",@"major",@"minor",@"bug",@"build",@"framework"]];
        }
        self->agentVer = [NSString stringWithFormat:@"%@.%@.%@",verData[@"major"],verData[@"minor"],verData[@"bug"]];
        self->clientVer = [NSString stringWithFormat:@"%@.%@.%@.%@",verData[@"major"],verData[@"minor"],verData[@"bug"],verData[@"build"]];
    } else {
        dispatch_sync(_settingsQueue, ^{
            NSDictionary *verData = nil;
            if ([self->fm fileExistsAtPath:AGENT_VER_PLIST]) {
                if ([self->fm isReadableFileAtPath:AGENT_VER_PLIST] == NO ) {
                    [self->fm setAttributes:@{NSFilePosixPermissions:@(0664)} ofItemAtPath:AGENT_VER_PLIST error:NULL];
                }
                verData = [NSDictionary dictionaryWithContentsOfFile:AGENT_VER_PLIST];
            } else {
                verData = [NSDictionary dictionaryWithObjects:@[@"NA",@"NA",@"NA",@"NA",@"NA",@"NA"]
                                                       forKeys:@[@"version",@"major",@"minor",@"bug",@"build",@"framework"]];
            }
            self->agentVer = [NSString stringWithFormat:@"%@.%@.%@",verData[@"major"],verData[@"minor"],verData[@"bug"]];
            self->clientVer = [NSString stringWithFormat:@"%@.%@.%@.%@",verData[@"major"],verData[@"minor"],verData[@"bug"],verData[@"build"]];
        });
    }
}

- (void)serversCache
{
    
}
@end


