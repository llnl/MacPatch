//
//  MPPatching.m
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


#import "Logger.h"
#import "MPPatching.h"
#import "Constants.h"
#import "MPSettings.h"
#import "MPAsus.h"
#import "MPASUSCatalogs.h"
#import "MPPatchScan.h"
#include <signal.h>
#include <errno.h>
#include <libproc.h>


typedef enum {
	kScanRunning = 1,
	kPatchRunning,
	kInventoryRunning,
	kAVUpdateRunning
} MPTaskRunningType;

@interface MPPatching ()
{
	NSFileManager *fm;
}

@property (nonatomic, strong) NSArray *approvedPatches;
@property (nonatomic, strong) MPSettings *settings;

- (BOOL)isTaskRunning:(MPTaskRunningType)task;
- (void)writeTaskRunning:(MPTaskRunningType)task;
- (void)removeTaskRunning:(MPTaskRunningType)task;
// Networking
- (NSString *)downloadUpdate:(NSString *)url error:(NSError **)err;

- (BOOL)patchingForHostIsPaused;

// Patches that need an application quit before they install (pkg_quit_app)
- (BOOL)patchWantsAppQuit:(NSDictionary *)patchData;
- (NSArray<NSRunningApplication *> *)runningAppsNamed:(NSString *)appName;
- (BOOL)waitForAppsToExit:(NSArray<NSRunningApplication *> *)apps timeout:(NSTimeInterval)seconds;
- (NSArray<NSNumber *> *)pidsOfAppNamed:(NSString *)appName;
- (BOOL)waitForPidsToExit:(NSArray<NSNumber *> *)pids timeout:(NSTimeInterval)seconds;
- (BOOL)quitAppForPatch:(NSDictionary *)patchData patchName:(NSString *)patchName;

@end

@implementation MPPatching

@synthesize forceTaskRun;
@synthesize iLoadMode;
@synthesize settings;
@synthesize installRebootPatchesWhileLoggedIn;

- (id)init
{
	self = [super init];
	if (self)
	{
		fm = [NSFileManager defaultManager];
		[self setForceTaskRun:NO];
		[self setInstallRebootPatchesWhileLoggedIn:NO];
		settings = [MPSettings sharedInstance];
	}
	return self;
}

/**
 Scan system for patches that match a bundleID

 @param aBundleID Custom patch BundleID
 @return NSArray
 */
- (NSArray *)scanForPatchUsingBundleID:(NSString *)aBundleID
{
	return [self scanForPatchesUsingTypeFilterOrBundleID:kCustomPatches bundleID:aBundleID forceRun:NO];
}

/**
 Scan system for needed patches

 @param contentType Filter in scan type Apple, Custom, All, Critical
 @param forceRun Force run even if there is another running
 @return NSArray
 */
- (NSArray *)scanForPatchesUsingTypeFilter:(MPPatchContentType)contentType forceRun:(BOOL)forceRun
{
	return [self scanForPatchesUsingTypeFilterOrBundleIDWithPatchAll:contentType bundleID:NULL forceRun:forceRun patchAllFound:NO];
}

- (NSArray *)scanForPatchesUsingTypeFilterOrBundleID_ORIG:(MPPatchContentType)contentType bundleID:(NSString *)bundleID forceRun:(BOOL)forceRun
{
	NSArray *result = [NSArray array];
	if (!forceTaskRun)
	{
		if (forceRun)
		{
			// Wait up to 60 seconds to see if current running task will complete
			int w = 0;
			while ([self isTaskRunning:kScanRunning])
			{
				w++;
				sleep(1);
			}
		}
		else
		{
			if ([self isTaskRunning:kScanRunning])
			{
				LogInfo(@"Patch scan is already running. Now exiting.");
				[self patchScanCompleted];
				return nil;
			} else {
				[self writeTaskRunning:kScanRunning];
			}
		}
	}
	
	NSMutableArray      *approvedUpdatesArray = [[NSMutableArray alloc] init];
	NSMutableArray      *userInstallApplePatches = [[NSMutableArray alloc] init];
	NSMutableDictionary *tmpDict;
	NSArray             *approvedApplePatches = nil;
	NSArray             *approvedCustomPatches = nil;
	NSArray             *applePatchesArray = nil;
	NSMutableArray      *customPatchesArray;
	NSDictionary        *patchGroupPatches;
	
	// Get Patch Group Patches
	NSError *wsErr = nil;
	MPRESTfull *mprest = [[MPRESTfull alloc] init];
	LogInfo(@"Get approved patches list.");
	if (bundleID != NULL)
	{
		// Filter on BundleID
		patchGroupPatches = [mprest getApprovedPatchesForClient:&wsErr];
	}
	else
	{
		patchGroupPatches = [mprest getApprovedPatchesForClient:&wsErr];
	}
	if (wsErr)
	{
		// Error getting approved patch group patches
		LogError(@"%@",wsErr.localizedDescription);
		[self patchScanCompleted];
		return result;
	}
	
	if (!patchGroupPatches)
	{
		LogError(@"There was a issue getting the approved patches, scan will exit.");
		[self patchScanCompleted];
		return result;
	}
	
	if ((contentType == kApplePatches) || (contentType == kAllPatches))
	{
		approvedApplePatches = patchGroupPatches[@"Apple"];
		if (approvedApplePatches.count <= 0)
		{
			LogInfo(@"Warning: no apple updates have been approved for install.");
		}
	}
	if ((contentType == kCustomPatches) || (contentType == kAllPatches))
	{
		approvedCustomPatches = patchGroupPatches[@"Custom"];
		if (approvedCustomPatches.count <= 0)
		{
			LogInfo(@"Warning: no custom updates have been approved for install.");
		}
	}
	
	// Scan for Apple Patches
	if ((contentType == kApplePatches) || (contentType == kAllPatches))
	{
		LogInfo(@"Scanning for Apple software updates.");
		
		// New way, using the helper daemon
		MPAsus *asus = [MPAsus new];
		asus.delegate = self;
		
		applePatchesArray = [asus scanForAppleUpdates];
		[self wsPostPatchScanResults:applePatchesArray type:kApplePatches];
		
		// Process patches
		// If no items in array, lets bail...
		if (applePatchesArray.count == 0)
		{
			LogInfo(@"No Apple updates found.");
		}
		else
		{
			LogInfo(@"%ld Apple updates found.",applePatchesArray.count);
			for (NSDictionary *d in applePatchesArray) {
				LogInfo(@"Apple Patch Needed: %@",d[@"patch"]);
			}
			
			// We have Apple patches, now add them to the array of approved patches
			// If no items in array, lets bail...
			if (approvedApplePatches.count == 0)
			{
				LogInfo(@"No apple updates found for \"%@\" patch group.",settings.agent.patchGroup);
			}
			else
			{
				// Build Approved Patches
				LogInfo(@"Building approved patch list...");
				
				for (int i=0; i<[applePatchesArray count]; i++)
				{
					NSDictionary *_applePatch = applePatchesArray[i];
					for (int x=0;x < [approvedApplePatches count]; x++)
					{
						NSDictionary *_approvedPatch = approvedApplePatches[x];
						if ([ _approvedPatch[@"supatchname"] isEqualTo:_applePatch[@"patch"]])
						{
							
							// Check to see if the approved apple patch requires a user
							// to install the patch, right now this is for 10.13 os updates
							if (_approvedPatch[@"user_install"])
							{
								if ([_approvedPatch[@"user_install"] intValue] == 1)
								{
									LogInfo(@"Approved (User Install) update %@",_applePatch[@"patch"]);
									LogDebug(@"Approved: %@",_approvedPatch);
									[userInstallApplePatches addObject:@{@"type":@"Apple",@"patch":_applePatch[@"patch"]}];
									break;
								}
							}
							
							LogInfo(@"Approved update %@",_applePatch[@"patch"]);
							tmpDict = [[NSMutableDictionary alloc] init];
							[tmpDict setObject:@"Apple" forKey:@"type"];
							[tmpDict setObject:_applePatch[@"patch"] forKey:@"patch"];
							[tmpDict setObject:_applePatch[@"description"] forKey:@"description"];
							[tmpDict setObject:_applePatch[@"restart"] forKey:@"restart"];
							[tmpDict setObject:_applePatch[@"size"] forKey:@"size"];
							[tmpDict setObject:_applePatch[@"version"] forKey:@"version"];
							[tmpDict setObject:_approvedPatch[@"severity"] forKey:@"severity"];
							[tmpDict setObject:_approvedPatch[@"patch_install_weight"] forKey:@"patch_install_weight"];
							
							if (_approvedPatch[@"hasCriteria"])
							{
								[tmpDict setObject:_approvedPatch[@"hasCriteria"] forKey:@"hasCriteria"];
								if ([_approvedPatch[@"hasCriteria"] boolValue] == YES)
								{
									if ( _approvedPatch[@"criteria_pre"] && [_approvedPatch[@"criteria_pre"] count] > 0)
									{
										[tmpDict setObject:_approvedPatch[@"criteria_pre"] forKey:@"criteria_pre"];
									}
									if (_approvedPatch[@"criteria_post"] && [_approvedPatch[@"criteria_post"] count] > 0)
									{
										[tmpDict setObject:_approvedPatch[@"criteria_post"] forKey:@"criteria_post"];
									}
								}
							}
							
							LogDebug(@"Apple Patch Dictionary Added: %@",tmpDict);
							[approvedUpdatesArray addObject:tmpDict];
							break;
						}
					}
				}
			}
		} // If has applePatchesArray
	} // Scan for Apple or All
	
	// Scan for Custom Patches to see what is relevant for the system
	if ((contentType == kCustomPatches) || (contentType == kAllPatches))
	{
		LogInfo(@"Scanning for custom patch vulnerabilities...");
		MPPatchScan *scanner = [MPPatchScan new];
		scanner.delegate = self;
		
		if (bundleID != NULL)
		{
			customPatchesArray = [NSMutableArray arrayWithArray:[scanner scanForPatchesWithbundleID:bundleID]];
		}
		else
		{
			LogInfo(@"Start custom patch scan.");
			customPatchesArray = [NSMutableArray arrayWithArray:[scanner scanForPatches]];
			LogInfo(@"Custom patch scan completed.");
			LogInfo(@"%ld custom patches needed.",customPatchesArray.count);
			// Only post found patches on full scan, bundle id is for targeting sw install
			// auto-updates
			[self wsPostPatchScanResults:customPatchesArray type:kCustomPatches];
		}
		
		LogInfo(@"Custom Patches Needed: %ld",customPatchesArray.count);
		LogDebug(@"Custom Patches Needed: %@",customPatchesArray);
		LogInfo(@"Approved Custom Patches: %ld",approvedCustomPatches.count);
		LogDebug(@"Approved Custom Patches: %@",approvedCustomPatches);
		
		// Filter List of Patches containing only the approved patches
		LogInfo(@"Building approved patch list...");
		for (int i=0; i < customPatchesArray.count; i++)
		{
			NSDictionary *_customPatch = customPatchesArray[i];
			for (int x=0;x < approvedCustomPatches.count; x++)
			{
				NSDictionary *_approvedPatch = approvedCustomPatches[x];
				if ( [ _customPatch[@"patch_id"] isEqualTo:_approvedPatch[@"puuid"] ] )
				{
					LogInfo(@"Patch %@ approved for update.",_customPatch[@"description"]);
					tmpDict = [[NSMutableDictionary alloc] init];
					[tmpDict setObject:@"Third" forKey:@"type"];
					[tmpDict setObject:_customPatch[@"patch"] forKey:@"patch"];
					[tmpDict setObject:_customPatch[@"description"] forKey:@"description"];
					[tmpDict setObject:_customPatch[@"restart"] forKey:@"restart"];
					[tmpDict setObject:_customPatch[@"version"] forKey:@"version"];
					[tmpDict setObject:_customPatch[@"patchData"] forKey:@"patchData"];
					// CEH - This needs to be fixed, but it will take a lot of refactoring
					[tmpDict setObject:@[_approvedPatch] forKey:@"patches"];
					[tmpDict setObject:_customPatch[@"patch_id"] forKey:@"patch_id"];
					[tmpDict setObject:_customPatch[@"bundleID"] forKey:@"bundleID"];
					[tmpDict setObject:_approvedPatch[@"patch_install_weight"] forKey:@"patch_install_weight"];

					LogDebug(@"Custom Patch Dictionary Added: %@",tmpDict);
					[approvedUpdatesArray addObject:[tmpDict copy]];
					tmpDict = nil;
					break;
				}
			}
		}
	}

    if (approvedUpdatesArray.count >= 1)
    {
        [self addPatchesToClientDatabase:[approvedUpdatesArray copy]];
        LogDebug(@"Approved patches to install: %@",approvedUpdatesArray);
        result = [NSArray arrayWithArray:approvedUpdatesArray];
    }
	
	[self patchScanCompleted];
	return result;
}

- (NSArray *)scanForPatchesUsingTypeFilterOrBundleID:(MPPatchContentType)contentType bundleID:(NSString *)bundleID forceRun:(BOOL)forceRun
{
	return [self scanForPatchesUsingTypeFilterOrBundleIDWithPatchAll:contentType bundleID:bundleID forceRun:forceRun patchAllFound:NO];
}

- (NSArray *)scanForPatchesUsingTypeFilterOrBundleIDWithPatchAll:(MPPatchContentType)contentType bundleID:(NSString *)bundleID forceRun:(BOOL)forceRun patchAllFound:(BOOL)patchAll
{
	NSArray *result = [NSArray array];
	if (!forceTaskRun)
	{
		if (forceRun)
		{
			// Wait up to 60 seconds to see if current running task will complete
			int w = 0;
			while ([self isTaskRunning:kScanRunning])
			{
				w++;
				sleep(1);
			}
		}
		else
		{
			if ([self isTaskRunning:kScanRunning])
			{
				LogInfo(@"Patch scan is already running. Now exiting.");
				[self patchScanCompleted];
				return nil;
			} else {
				[self writeTaskRunning:kScanRunning];
			}
		}
	}
	
	NSMutableArray      *approvedUpdatesArray = [[NSMutableArray alloc] init];
	NSMutableArray      *userInstallApplePatches = [[NSMutableArray alloc] init];
	NSMutableDictionary *tmpDict;
	NSArray             *approvedApplePatches = nil;
	NSArray             *approvedCustomPatches = nil;
	NSArray             *applePatchesArray = nil;
	NSMutableArray      *customPatchesArray;
	NSDictionary        *patchGroupPatches;
	
	// Get Patch Group Patches
	NSError *wsErr = nil;
	MPRESTfull *mprest = [[MPRESTfull alloc] init];
	LogInfo(@"Get approved patches list.");
    [self iLoadStatus:@"Status: Getting patch group patches."];
	if (patchAll)
	{
		patchGroupPatches = [mprest getAllPatchesForClient:&wsErr];
	} else {
		if (bundleID != NULL)
		{
			// Filter on BundleID
			patchGroupPatches = [mprest getApprovedPatchesForClient:&wsErr];
		}
		else
		{
			patchGroupPatches = [mprest getApprovedPatchesForClient:&wsErr];
		}
	}
	if (wsErr)
	{
		if (!patchAll) { // If patch all, we dont care about approved patches.
			// Error getting approved patch group patches
			LogError(@"%@",wsErr.localizedDescription);
			[self patchScanCompleted];
            [self iLoadStatus:@"Completed: Error getting patch group patches."];
			return result;
		}
	}
	
	if (!patchGroupPatches && !patchAll)
	{
		LogError(@"");
        [self iLoadStatus:@"Completed: There was a issue getting the approved patches, scan will exit."];
		[self patchScanCompleted];
		return result;
	}
	
	if (!patchAll)
	{
		if ((contentType == kApplePatches) || (contentType == kAllPatches))
		{
			approvedApplePatches = patchGroupPatches[@"Apple"];
			if (approvedApplePatches.count <= 0)
			{
				LogInfo(@"Warning: no apple updates have been approved for install.");
			}
		}
		if ((contentType == kCustomPatches) || (contentType == kAllPatches))
		{
			approvedCustomPatches = patchGroupPatches[@"Custom"];
			if (approvedCustomPatches.count <= 0)
			{
				LogInfo(@"Warning: no custom updates have been approved for install.");
			}
		}
	}
	
	// Scan for Apple Patches
	if ((contentType == kApplePatches) || (contentType == kAllPatches))
	{
		LogInfo(@"Scanning for Apple software updates.");
		
		// New way, using the helper daemon
		MPAsus *asus = [MPAsus new];
		asus.delegate = self;
		
        [self iLoadStatus:@"Status: Scanning for Apple patches."];
		applePatchesArray = [asus scanForAppleUpdates];
		[self wsPostPatchScanResults:applePatchesArray type:kApplePatches];
		
		// Process patches
		// If no items in array, lets bail...
		if (applePatchesArray.count == 0)
		{
			LogInfo(@"No Apple updates found.");
            [self iLoadStatus:@"Status: No Apple updates found."];
		}
		else
		{
			LogInfo(@"%ld Apple updates found.",applePatchesArray.count);
			for (NSDictionary *d in applePatchesArray) {
				LogInfo(@"Apple Patch Needed: %@",d[@"patch"]);
			}
			
			// We have Apple patches, now add them to the array of approved patches
			// If no items in array, lets bail...
			if (approvedApplePatches.count == 0 && !patchAll)
			{
				LogInfo(@"No apple updates found for \"%@\" patch group.",settings.agent.patchGroup);
			}
			else
			{
				// Build Approved Patches
				LogInfo(@"Building approved patch list...");
				
				for (int i=0; i<[applePatchesArray count]; i++)
				{
					NSDictionary *_applePatch = applePatchesArray[i];
					for (int x=0;x < [approvedApplePatches count]; x++)
					{
						NSDictionary *_approvedPatch = approvedApplePatches[x];
						if ([ _approvedPatch[@"supatchname"] isEqualTo:_applePatch[@"patch"]])
						{
							
							// Check to see if the approved apple patch requires a user
							// to install the patch, right now this is for 10.13 os updates
							if (_approvedPatch[@"user_install"])
							{
								if ([_approvedPatch[@"user_install"] intValue] == 1)
								{
									LogInfo(@"Approved (User Install) update %@",_applePatch[@"patch"]);
									LogDebug(@"Approved: %@",_approvedPatch);
									[userInstallApplePatches addObject:@{@"type":@"Apple",@"patch":_applePatch[@"patch"]}];
									break;
								}
							}
							
							LogInfo(@"Approved update %@",_applePatch[@"patch"]);
							tmpDict = [[NSMutableDictionary alloc] init];
							[tmpDict setObject:@"Apple" forKey:@"type"];
							[tmpDict setObject:_applePatch[@"patch"] forKey:@"patch"];
							[tmpDict setObject:_applePatch[@"description"] forKey:@"description"];
							[tmpDict setObject:_applePatch[@"restart"] forKey:@"restart"];
							[tmpDict setObject:_applePatch[@"size"] forKey:@"size"];
							[tmpDict setObject:_applePatch[@"version"] forKey:@"version"];
							[tmpDict setObject:_approvedPatch[@"severity"] forKey:@"severity"];
							[tmpDict setObject:_approvedPatch[@"patch_install_weight"] forKey:@"patch_install_weight"];
							
							if (_approvedPatch[@"hasCriteria"])
							{
								[tmpDict setObject:_approvedPatch[@"hasCriteria"] forKey:@"hasCriteria"];
								if ([_approvedPatch[@"hasCriteria"] boolValue] == YES)
								{
									if ( _approvedPatch[@"criteria_pre"] && [_approvedPatch[@"criteria_pre"] count] > 0)
									{
										[tmpDict setObject:_approvedPatch[@"criteria_pre"] forKey:@"criteria_pre"];
									}
									if (_approvedPatch[@"criteria_post"] && [_approvedPatch[@"criteria_post"] count] > 0)
									{
										[tmpDict setObject:_approvedPatch[@"criteria_post"] forKey:@"criteria_post"];
									}
								}
							}
							
							LogDebug(@"Apple Patch Dictionary Added: %@",tmpDict);
							[approvedUpdatesArray addObject:tmpDict];
							break;
						}
					}
				}
			}
		} // If has applePatchesArray
	} // Scan for Apple or All
	
	// Scan for Custom Patches to see what is relevant for the system
	if ((contentType == kCustomPatches) || (contentType == kAllPatches))
	{
        [self iLoadStatus:@"Scanning for custom patch vulnerabilities..."];
		LogInfo(@"Scanning for custom patch vulnerabilities...");
		MPPatchScan *scanner = [MPPatchScan new];
		scanner.delegate = self;
		
		if (bundleID != NULL)
		{
			customPatchesArray = [NSMutableArray arrayWithArray:[scanner scanForPatchesWithbundleID:bundleID]];
		}
		else
		{
			LogInfo(@"Start custom patch scan.");
			customPatchesArray = [NSMutableArray arrayWithArray:[scanner scanForPatches]];
			LogInfo(@"Custom patch scan completed.");
			LogInfo(@"%ld custom patches needed.",customPatchesArray.count);
			// Only post found patches on full scan, bundle id is for targeting sw install
			// auto-updates
			[self wsPostPatchScanResults:customPatchesArray type:kCustomPatches];
		}
		
		LogInfo(@"Custom Patches Needed: %ld",customPatchesArray.count);
		LogDebug(@"Custom Patches Needed: %@",customPatchesArray);
		LogInfo(@"Approved Custom Patches: %ld",approvedCustomPatches.count);
		LogDebug(@"Approved Custom Patches: %@",approvedCustomPatches);

		
		// Filter List of Patches containing only the approved patches
		LogInfo(@"Building approved patch list...");
		for (int i=0; i < customPatchesArray.count; i++)
		{
			NSDictionary *_customPatch = customPatchesArray[i];
			for (int x=0;x < approvedCustomPatches.count; x++)
			{
				NSDictionary *_approvedPatch = approvedCustomPatches[x];
				if ( [ _customPatch[@"patch_id"] isEqualTo:_approvedPatch[@"puuid"] ] )
				{
					LogInfo(@"Patch %@ approved for update.",_customPatch[@"description"]);
					tmpDict = [[NSMutableDictionary alloc] init];
					[tmpDict setObject:@"Third" forKey:@"type"];
					[tmpDict setObject:_customPatch[@"patch"] forKey:@"patch"];
					[tmpDict setObject:_customPatch[@"description"] forKey:@"description"];
					[tmpDict setObject:_customPatch[@"restart"] forKey:@"restart"];
					[tmpDict setObject:_customPatch[@"version"] forKey:@"version"];
					[tmpDict setObject:_customPatch[@"patchData"] forKey:@"patchData"];
					// CEH - This needs to be fixed, but it will take a lot of refactoring
					[tmpDict setObject:@[_approvedPatch] forKey:@"patches"];
					[tmpDict setObject:_customPatch[@"patch_id"] forKey:@"patch_id"];
					[tmpDict setObject:_customPatch[@"bundleID"] forKey:@"bundleID"];
					[tmpDict setObject:_approvedPatch[@"patch_install_weight"] forKey:@"patch_install_weight"];

					LogDebug(@"Custom Patch Dictionary Added: %@",tmpDict);
					[approvedUpdatesArray addObject:[tmpDict copy]];
					tmpDict = nil;
					break;
				}
			}
		}
	}

    if (approvedUpdatesArray.count >= 1)
    {
        [self addPatchesToClientDatabase:[approvedUpdatesArray copy]];
        LogDebug(@"Approved patches to install: %@",approvedUpdatesArray);
        result = [NSArray arrayWithArray:approvedUpdatesArray];
    } else {
        MPClientDB *cdb = [MPClientDB new];
        [cdb clearRequiredPatches];
    }
	
	[self patchScanCompleted];
	return result;
}

- (void)patchScanCompleted
{
	if (!forceTaskRun) {
		[self removeTaskRunning:kScanRunning];
	}
	
	// Post notification on update UI
	[[NSDistributedNotificationCenter defaultCenter] postNotificationName:@"kRequiredPatchesChangeNotification" object:nil userInfo:nil options:NSNotificationPostToAllSessions];
	LogInfo(@"Patch Scan Completed.");
}

- (NSDictionary *)installPatchUsingTypeFilter:(NSDictionary *)approvedPatch typeFilter:(MPPatchContentType)contentType
{
	return [self installPatchesUsingTypeFilter:@[approvedPatch] typeFilter:contentType];
}

- (NSDictionary *)installPatchesUsingTypeFilter:(NSArray *)approvedPatches typeFilter:(MPPatchContentType)contentType
{
	LogDebug(@"installPatchesUsingTypeFilter[approvedPatches]: %@",approvedPatches);
    LogDebug(@"installPatchesUsingTypeFilter[typeFilter]: %d",contentType);
    
    // If MacOS 11 or later than filter out Apple Update
    // We will open the apple sys prefs SU pane
    if (@available(macOS 11.0, *)) {
        NSPredicate *thirdPred = [NSPredicate predicateWithFormat:@"(type == %@)", @"Third"];
        approvedPatches = [approvedPatches filteredArrayUsingPredicate:thirdPred];
    }

	BOOL hasUserLoggedIn = [MPSystemInfo isUserLoggedIn];
	BOOL canInstallRebootPatches = NO;
	
	MPAsus				*mpAsus = nil;
	MPInstaller         *mpInstaller = nil;
	MPScript            *mpScript = nil;
	NSError				*err;
	
	// Staging
	NSString *stageDir;
	
	int i;
	BOOL installResult = NO;
    
	int patchesToInstall = (int)approvedPatches.count;
	int patchesInstalled = 0;
	int patchInstallErrors = 0;
	int patchesSkipped = 0;   // not installed now (application open, user cancelled), not a failure
	NSMutableArray *failedPatches = [NSMutableArray new];
	
	int	patchesNeedingReboot = 0; // # of patches that need to be installed
	int patchesRequireReboot = 0; // # of patches that have been installed
	int patchesRequireHalt = 0; // # of patches that have been installed
	
	// Reboot Patch Install Vars
	if (!hasUserLoggedIn) canInstallRebootPatches = YES; //If no user logged in
	if (self.installRebootPatchesWhileLoggedIn) canInstallRebootPatches = YES; // Class override to allow reboot patches
    
	MPClientDB *cdb = [MPClientDB new];
	LogInfo(@"Begin installing patches.");
	for (i = 0; i < approvedPatches.count; i++)
	{
		// Create/Get Dictionary of Patch to install
		NSDictionary *_patch = approvedPatches[i];
		LogInfo(@"Patching: %@",_patch[@"patch"]);
		LogDebug(@"Patch Data: %@",_patch);
		
		BOOL _patchNeedsReboot = [_patch[@"restart"] stringToBoolValue];
		if (_patchNeedsReboot)
		{
			if (!canInstallRebootPatches)
			{
				LogInfo(@"%@(%@) requires a reboot, this patch will be installed on logout.",_patch[@"patch"],_patch[@"version"]);
				patchesNeedingReboot++;
				continue;
			}
		}
        
        [self iLoadStatus:@"Progress: Installing %ld of %ld",(i+1),approvedPatches.count];
		// -------------------------------------------
		// Now proceed to the download and install
		// -------------------------------------------
		installResult = NO;
		
		if ([[_patch[@"type"] lowercaseString] isEqualTo:@"third"] && (contentType == kAllPatches || contentType == kCustomPatches))
		{
			
			LogInfo(@"Starting install for %@",_patch[@"patch"]);
			[self iLoadStatus:@"Begin: %@", _patch[@"patch"]];
			//[self postStatusToDelegate:@"Begin: %@", _patch[@"patch"]];
			
			LogDebug(@"Patch Data: %@",_patch);
			
			// Get all of the patches, main and subs
			// This is messed up, not sure why I have an array right within an array, needs to be fixed ...later :-)
			NSArray *patchPatchesArray = [NSArray arrayWithArray:_patch[@"patches"]];
			LogInfo(@"Current patch has total patches associated with it %ld", patchPatchesArray.count);
			LogDebug(@"patchPatchesArray: %@", patchPatchesArray);

			// An application the patch changes may have to be quit first (pkg_quit_app, pkg_quit_app_name).
			// Done once, before anything is downloaded or installed. A patch that cannot go ahead now is not a
			// failure, it stays approved and is tried at the next run.
			BOOL quitOK = YES;
			for (id sub in patchPatchesArray)
			{
				if (![sub isKindOfClass:[NSDictionary class]]) continue;
				if (![self quitAppForPatch:sub patchName:_patch[@"patch"]]) { quitOK = NO; break; }
			}
			if (quitOK && [self patchWantsAppQuit:_patch]) {
				quitOK = [self quitAppForPatch:_patch patchName:_patch[@"patch"]];
			}
			if (!quitOK)
			{
				[self iLoadStatus:@"Skipped: %@ (application is open)", _patch[@"patch"]];
				[self postStatusToDelegate:@"%@ was not installed, the application it updates is open.", _patch[@"patch"]];
				patchesSkipped++;
				continue;
			}
			
			MPFileUtils *fu;
			NSString *dlPatchLoc; //Download location Path
			int patchIndex = 0;
			for (patchIndex=0; patchIndex < patchPatchesArray.count; patchIndex++)
			{
				// Make sure we only process the dictionaries in the NSArray
				NSDictionary *currPatchToInstallDict;
				if ([patchPatchesArray[patchIndex] isKindOfClass:[NSDictionary class]])
				{
					currPatchToInstallDict = [NSDictionary dictionaryWithDictionary:patchPatchesArray[patchIndex]];
				}
				else
				{
					LogInfo(@"Object found was not of dictionary type; could be a problem. %@",patchPatchesArray[patchIndex]);
					continue;
				}
				
				BOOL usingStagedPatch = NO;
				BOOL downloadPatch = YES;
				BOOL validHash = NO;
				
				// We have a currPatchToInstallDict to work with
				//LogInfo(@"Start install for patch %@ from %@",currPatchToInstallDict[@"pkg_url"],_patch[@"patch"]);
                LogInfo(@"Start install for patch %@ from %@",[currPatchToInstallDict[@"pkg_url"] lastPathComponent],_patch[@"patch"]);
				[self postStatusToDelegate:@"Start install for patch %@ from %@",[currPatchToInstallDict[@"pkg_url"] lastPathComponent],_patch[@"patch"]];
				
				// *****************************
				// Download the update
				@try
				{
					// -------------------------------------------
					// Check to see if the patch has been staged
					// -------------------------------------------
					NSString *stageDir = [NSString stringWithFormat:@"%@/Data/.stage/%@",MP_ROOT_CLIENT,_patch[@"patch_id"]];
					dlPatchLoc = [stageDir stringByAppendingPathComponent:[currPatchToInstallDict[@"pkg_url"] lastPathComponent]];
					if ([fm fileExistsAtPath:dlPatchLoc])
					{
						LogInfo(@"File has been staged to %@",dlPatchLoc);
						usingStagedPatch = YES;
					}
					
					// Validate hash, of staged patch
					if (usingStagedPatch)
					{
						downloadPatch = NO;
						validHash = [self doesHashMatch:dlPatchLoc knownHash:currPatchToInstallDict[@"hash"]];
						if (!validHash)
						{
							// Invalid hash, remove staged files
							fu = [MPFileUtils new];
							[fu removeContentsOfDirectory:stageDir];
							downloadPatch = YES;
						}
					}
					
					// -------------------------------------------
					// if, download the patch
					// -------------------------------------------
					if (downloadPatch)
					{
						LogInfo(@"Start download for patch %@",[currPatchToInstallDict[@"pkg_url"] lastPathComponent]);
						[self postStatusToDelegate:@"Downloading %@",[currPatchToInstallDict[@"pkg_url"] lastPathComponent]];
						NSString *patchURL;
						BOOL useS3 = NO;
						if ([currPatchToInstallDict[@"pkg_useS3"] intValue] == 1)
						{
							MPRESTfull *mpr = [MPRESTfull new];
							NSDictionary *mpr_res = [mpr getS3URLForType:@"patch" id:_patch[@"patch_id"]];
							if (mpr_res) {
								useS3 = YES;
								patchURL = mpr_res[@"url"];
							} else {
								LogError(@"Result from getting the S3 url was nil. No download can occure.");
								patchInstallErrors++;
								[failedPatches addObject:_patch];
								[cdb recordHistory:kMPPatchType name:_patch[@"patch"] uuid:_patch[@"patch_id"] action:kMPInstallAction result:1 errorMsg:@"Failed to download patch"];
								break;
							}
						} else {
							patchURL = [NSString stringWithFormat:@"/mp-content%@",currPatchToInstallDict[@"pkg_url"]];
						}
						
						
						LogInfo(@"Download patch from: %@",patchURL);
						err = nil;
						if (useS3) {
							dlPatchLoc = [self downloadUpdate:patchURL useFullURL:YES error:&err];
						} else {
							dlPatchLoc = [self downloadUpdate:patchURL error:&err];
						}
						if (err) {
							LogError(@"Error downloading a patch, skipping %@. Err Message: %@",_patch[@"patch"],err.localizedDescription);
							patchInstallErrors++;
							[failedPatches addObject:_patch];
							[cdb recordHistory:kMPPatchType name:_patch[@"patch"] uuid:_patch[@"patch_id"] action:kMPInstallAction result:1 errorMsg:@"Failed to install patch"];
							break;
						}
						LogInfo(@"File downloaded to %@",dlPatchLoc);
						
						// -------------------------------------------
						// Validate hash, before install
						// -------------------------------------------
						[self postStatusToDelegate:@"Verifying file hash..."];
						if (![self doesHashMatch:dlPatchLoc knownHash:currPatchToInstallDict[@"pkg_hash"]])
						{
							LogError(@"The downloaded file did not pass the file hash validation. No install will occur.");
							LogError(@"Remove: %@",dlPatchLoc);
							
							patchInstallErrors++;
							[failedPatches addObject:_patch];
							[cdb recordHistory:kMPPatchType name:_patch[@"patch"] uuid:_patch[@"patch_id"] action:kMPInstallAction result:1 errorMsg:@"Failed to install patch"];
							break;
							
							//continue;
						}
					}
				}
				@catch (NSException *e)
				{
					LogError(@"%@", e);
					patchInstallErrors++;
					[failedPatches addObject:_patch];
					[cdb recordHistory:kMPPatchType name:_patch[@"patch"] uuid:_patch[@"patch_id"] action:kMPInstallAction result:1 errorMsg:@"Failed to install patch"];
					break;
				}
				
				// *****************************
				// Only unzip if the download is a zip file, a plain pkg/mpkg is installed as is
				if ([[dlPatchLoc pathExtension] caseInsensitiveCompare:@"zip"] == NSOrderedSame)
				{
					LogInfo(@"Uncompressing patch, to begin install.");
					LogInfo(@"Begin decompression of file, %@",dlPatchLoc);
					[self postStatusToDelegate:@"Decompressing file, %@",[dlPatchLoc lastPathComponent]];
					err = nil;
					fu = [MPFileUtils new];
					[fu unzip:dlPatchLoc error:&err];
					if (err)
					{
						LogError(@"Error decompressing a patch, skipping %@. Err Message:%@",_patch[@"patch"],err.localizedDescription);
						break;
					}
					LogInfo(@"Patch has been decompressed.");
				}
				else
				{
					LogInfo(@"Patch %@ is not a zip file, skipping decompression.",[dlPatchLoc lastPathComponent]);
				}
				
				// *****************************
				// Run PreInstall Script
				if(![currPatchToInstallDict[@"pkg_preinstall"] isKindOfClass:[NSNull class]])
				{
					if ([currPatchToInstallDict[@"pkg_preinstall"] length] > 0 && ([currPatchToInstallDict[@"pkg_preinstall"] isEqualTo:@"NA"] == NO))
					{
						LogInfo(@"Begin pre install script.");
						[self postStatusToDelegate:@"Begin pre install script."];
						NSString *preInstScript = @"";
						if ([currPatchToInstallDict[@"pkg_preinstall"] isBase64String])
						{
							preInstScript = [currPatchToInstallDict[@"pkg_preinstall"] decodeBase64AsString];
						}
						else
						{
							preInstScript = currPatchToInstallDict[@"pkg_preinstall"];
						}
						
						mpScript = [[MPScript alloc] init];
						if ([mpScript runScript:preInstScript] == NO)
						{
							LogError(@"Error running pre-install script.");
							LogError(@"Pre Install Script: %@",preInstScript);
							mpScript = nil;
							break;
						}
						mpScript = nil;
					}
				}
				
				// *****************************
				// Install the update
				BOOL hadErr = NO;
				@try
				{
					// Look at directory of the uncompressed downloaded file. Install all PKGS
					NSString *pkgPath;
					NSString *pkgBaseDir = [dlPatchLoc stringByDeletingLastPathComponent];
					NSPredicate *pkgPredicate = [NSPredicate predicateWithFormat:@"(SELF like [cd] '*.pkg') OR (SELF like [cd] '*.mpkg')"];
					NSArray *pkgList = [[fm contentsOfDirectoryAtPath:[dlPatchLoc stringByDeletingLastPathComponent] error:NULL] filteredArrayUsingPredicate:pkgPredicate];
					installResult = NO;
					
					// Install pkg(s)
					for (int ii = 0; ii < pkgList.count; ii++)
					{
						pkgPath = [NSString stringWithFormat:@"%@/%@",pkgBaseDir,pkgList[ii]];
						LogInfo(@"Installing %@",pkgPath.lastPathComponent);
						[self postStatusToDelegate:@"Installing %@",pkgPath.lastPathComponent];
						LogInfo(@"Start install of %@",pkgPath);
						mpInstaller = [[MPInstaller alloc] init];
						int instalRes = -1;
						instalRes = [mpInstaller installPkgToRoot:pkgPath env:currPatchToInstallDict[@"pkg_env_var"]];
						if (instalRes != 0)
						{
							LogError(@"Error installing package, error code %d.",instalRes);
							[cdb recordHistory:kMPPatchType name:_patch[@"patch"] uuid:_patch[@"patch_id"] action:kMPInstallAction result:1 errorMsg:@"Failed to install patch"];
							hadErr = YES;
							break;
						} else {
							[cdb recordPatchInstall:_patch];
							LogInfo(@"%@ was installed successfully.",pkgPath);
						}
					} // End Loop
					
					if (!hadErr)
					{
						patchesInstalled++;
						// If the Patch we just installed needed a reboot ...
						if (_patchNeedsReboot) patchesRequireReboot++;
					}
					else
					{
						patchInstallErrors++;
						[failedPatches addObject:_patch];
					}
					
					// Install Complteded Remove downloaded and uncompressed files
					fu = [MPFileUtils new];
					[fu removeContentsOfDirectory:pkgBaseDir];
					
				}
				@catch (NSException *e)
				{
					LogError(@"%@", e);
					LogError(@"Error attempting to install patch, skipping %@.",_patch[@"patch"]);
					break;
				}
				
				if (hadErr) continue; // We had an error, try the next one.
				
				// **********************************************************
				// Run PostInstall Script
				if(![currPatchToInstallDict[@"pkg_postinstall"] isKindOfClass:[NSNull class]])
				{
					if ([currPatchToInstallDict[@"pkg_postinstall"] length] > 0 && [currPatchToInstallDict[@"pkg_postinstall"] isEqualTo:@"NA"] == NO)
					{
						LogInfo(@"Begin post install script.");
						NSString *postInstScript = @"";
						if ([currPatchToInstallDict[@"pkg_postinstall"] isBase64String])
						{
							postInstScript = [currPatchToInstallDict[@"pkg_postinstall"] decodeBase64AsString];
						}
						else
						{
							postInstScript = currPatchToInstallDict[@"pkg_postinstall"];
						}
						
						mpScript = [[MPScript alloc] init];
						if ([mpScript runScript:postInstScript] == NO)
						{
							LogError(@"Error running post-install script.");
							LogError(@"Post Install Script: %@",postInstScript);
							mpScript = nil;
							break;
						}
						mpScript = nil;
					}
				}
				// **********************************************************
				// Install is complete, post result to web service
				@try
				{
					LogInfo(@"Posting patch (%@) install to web service.",_patch[@"patch_id"]);
					[self postPatchInstallData:_patch patchType:kCustomPatches];
				}
				@catch (NSException *e)
				{
					LogError(@"%@", e);
				}
				
				if (iLoadMode == YES) fprintf(stdout, "Completed: %s\n", [_patch[@"patch"] cString]);
				
				// **********************************************************
				// If staged, remove staged patch dir
				if (usingStagedPatch)
				{
					if ([fm fileExistsAtPath:stageDir])
					{
						LogInfo(@"Removing staged patch dir %@",stageDir);
						err = nil;
						[fm removeItemAtPath:stageDir error:&err];
						if (err) {
							LogError(@"Removing staged patch dir %@ failed.",stageDir);
							LogError(@"%@",err.localizedDescription);
						}
					}
				}
				
				LogInfo(@"Patch install completed.");
			}
			// End patchArray To install
			// ***************************************************************************************
		}
		// ***************************************************************************************
		// Process Apple Type Patches
		// ***************************************************************************************
		else if ([[_patch[@"type"] lowercaseString] isEqualTo:@"apple"] && (contentType == kAllPatches || contentType == kApplePatches))
		{
			LogInfo(@"Starting install for %@",_patch[@"patch"]);
			LogDebug(@"Apple Dict:%@",_patch);
			[self iLoadStatus:@"Begin: %s",_patch[@"patch"]];

			mpAsus = [MPAsus new];
            mpAsus.delegate = self;
            
			if ([_patch[@"hasCriteria"] boolValue] == NO || !_patch[@"hasCriteria"])
			{
				LogInfo(@"hasCriteria=No");
                if (_patch[@"forceAppleReboot"]) {
                    
                } else {
                    installResult = [mpAsus installAppleSoftwareUpdate:_patch[@"patch"]];
                }
				LogInfo(@"installResult(1): %@",installResult ? @"Yes":@"No");
			}
			else
			{
				LogInfo(@"%@ has install criteria assigned to it.",_patch[@"patch"]);
				NSDictionary *criteriaDictPre, *criteriaDictPost;
				NSString *scriptText;
				
				int i = 0;
				// PreInstall First
				if (_patch[@"criteria_pre"])
				{
					LogInfo(@"Processing pre-install criteria.");
					for (i=0; i < [_patch[@"criteria_pre"] count]; i++)
					{
						criteriaDictPre = _patch[@"criteria_pre"][i];
						if ([criteriaDictPre[@"data"] isBase64String])
						{
							scriptText = [criteriaDictPre[@"data"] decodeBase64AsString];
						}
						else
						{
							scriptText = criteriaDictPre[@"data"];
						}
						
						mpScript = [MPScript new];
						if (![mpScript runScript:scriptText])
						{
							installResult = NO;
							LogError(@"Pre-install script returned false for %@. No install will occur.",_patch[@"patch"]);
							goto instResult;
						}
						else
						{
							LogInfo(@"Pre-install script returned true.");
						}
					}
				}
				// Run the patch install, now that the install has occured.
				installResult = [mpAsus installAppleSoftwareUpdate:_patch[@"patch"]];
				
				// If Install retuened anything but 0, the dont run post criteria
				if (!installResult)
				{
					LogError(@"The install for %@ returned an error.",_patch[@"patch"]);
					goto instResult;
				}
				if (mpAsus.patchMustShutdown) {
					patchesRequireHalt++;
				}
				
				if (_patch[@"criteria_post"])
				{
					LogInfo(@"Processing post-install criteria.");
					for (i=0; i < [_patch[@"criteria_post"] count]; i++)
					{
						criteriaDictPost = _patch[@"criteria_post"][i];
						if ([criteriaDictPost[@"data"] isBase64String])
						{
							scriptText = [criteriaDictPost[@"data"] decodeBase64AsString];
						}
						else
						{
							scriptText = criteriaDictPost[@"data"];
						}

						mpScript = [MPScript new];
						if (![mpScript runScript:scriptText])
						{
							installResult = NO;
							LogError(@"Post-install script returned false for %@. No install will occur.",_patch[@"patch"]);
							goto instResult;
						} else {
							LogInfo(@"Post-install script returned true.");
						}
					}
				}
			}
			
		instResult:
			if (!installResult)
			{
				LogError(@"Error installing update, error code %@.",installResult ? @"Yes":@"No");
				[cdb recordHistory:kMPPatchType name:_patch[@"patch"] uuid:_patch[@"patch"] action:kMPInstallAction result:1 errorMsg:@"Failed to install patch"];
				[failedPatches addObject:_patch];
				patchInstallErrors++;
				continue;
			}
			else
			{
				LogInfo(@"%@ was installed successfully.",_patch[@"patch"]);
				[cdb recordPatchInstall:_patch];
				patchesInstalled++;
				if (_patchNeedsReboot) patchesRequireReboot++;
			}
			
			// Post the results to web service
			@try
			{
				LogInfo(@"Posting patch (%@) install to web service.",_patch[@"patch"]);
				[self postPatchInstallData:_patch patchType:kApplePatches];
			}
			@catch (NSException *e)
			{
				LogError(@"%@", e);
			}
			
			if (iLoadMode == YES) fprintf(stdout, "Completed: %s\n", [_patch[@"patch"] cString]);
			LogInfo(@"Patch install completed.");
		}
		else
		{
			continue;
		}
	} //End patchesToInstallArray For Loop
	
	// Update MP Client Status to reflect patch install
	[[NSDistributedNotificationCenter defaultCenter] postNotificationName:@"kRequiredPatchesChangeNotification" object:nil userInfo:nil options:NSNotificationPostToAllSessions];
	
	if ( (patchesNeedingReboot >= 1 || patchesRequireReboot >= 1) && !canInstallRebootPatches)
	{
		if (![[NSFileManager defaultManager] fileExistsAtPath:MP_AUTHRUN_FILE])
		{
			[@"reboot" writeToFile:MP_AUTHRUN_FILE atomically:YES encoding:NSUTF8StringEncoding error:NULL];
			[[NSFileManager defaultManager] setAttributes:@{@"NSFilePosixPermissions":[NSNumber numberWithUnsignedLong:0777]} ofItemAtPath:MP_AUTHRUN_FILE error:NULL];
		}
	}
	
	// If any patches that were installed needed a reboot
	LogDebug(@"Number of installed patches needing a reboot, %d.", patchesRequireReboot);
	LogDebug(@"Number of reboot patches needing to be installed, %d.", patchesNeedingReboot);
	NSDictionary *result = @{@"patchesNeedingReboot": [NSNumber numberWithInt:patchesRequireReboot],
							 @"rebootPatchesNeeded": [NSNumber numberWithInt:patchesNeedingReboot],
							 @"totalPatchesToInstall": [NSNumber numberWithInt:patchesToInstall],
							 @"totalPatchesInstalled": [NSNumber numberWithInt:patchesInstalled],
							 @"patchInstallErrors": [NSNumber numberWithInt:patchInstallErrors],
							 @"patchesSkipped": [NSNumber numberWithInt:patchesSkipped],
							 @"failedPatches": [failedPatches copy],
							 @"patchesRequireHalt": [NSNumber numberWithInt:patchesRequireHalt],
							 };
	return result;
}

- (BOOL)installAllApplePatches
{
    BOOL hasUserLoggedIn = [MPSystemInfo isUserLoggedIn];
    BOOL canInstallRebootPatches = NO;
    
    MPAsus              *mpAsus = nil;
    
    BOOL installResult = NO;
    
    // Reboot Patch Install Vars
    if (!hasUserLoggedIn) canInstallRebootPatches = YES; //If no user logged in
    if (self.installRebootPatchesWhileLoggedIn) canInstallRebootPatches = YES; // Class override to allow reboot patches
    
    LogInfo(@"Starting install for all apple patches.");

    mpAsus = [MPAsus new];
    mpAsus.delegate = self;
    
    // Run the patch install, now that the install has occured.
    installResult = [mpAsus installAllAppleSoftwareUpdates];
    
    // If Install retuened anything but 0, the dont run post criteria
    if (!installResult)
    {
        LogError(@"The install(s) for the apple patches returned an error.");
    }
    
    
    // Update MP Client Status to reflect patch install
    [[NSDistributedNotificationCenter defaultCenter] postNotificationName:@"kRequiredPatchesChangeNotification" object:nil userInfo:nil options:NSNotificationPostToAllSessions];
    
    return installResult;
}

#pragma mark - Delegate Methods
// Take the MPPatchScan delegate data and post to MPPatching status delegate
- (void)scanProgress:(NSString *)scanStr
{
	[self.delegate patchingProgress:self progress:scanStr];
}

- (void)asusProgress:(NSString *)data
{
    LogInfo(@"asusProgress: %@",data);
	[self.delegate patchingProgress:self progress:data];
    [self postStatusToDelegate:data];
}

- (void)downloadProgress:(NSString *)progressStr
{
	[self.delegate patchingProgress:self progress:progressStr];
}

#pragma mark - Private

- (BOOL)isTaskRunning:(MPTaskRunningType)task
{
	BOOL result = NO;
	if (forceTaskRun == YES) return result;
	
	switch (task)
	{
		case kScanRunning:
			if ([fm fileExistsAtPath:[@"/tmp" stringByAppendingPathComponent:kScanRunningFile]]) result = YES;
			break;
		case kPatchRunning:
			if ([fm fileExistsAtPath:[@"/tmp" stringByAppendingPathComponent:kPatchRunningFile]]) result = YES;
			break;
		case kInventoryRunning:
			if ([fm fileExistsAtPath:[@"/tmp" stringByAppendingPathComponent:kInventoryRunningFile]]) result = YES;
			break;
		case kAVUpdateRunning:
			if ([fm fileExistsAtPath:[@"/tmp" stringByAppendingPathComponent:kAVUpdateRunningFile]]) result = YES;
			break;
		default:
			break;
	}
	
	return result;
}

-(void)writeTaskRunning:(MPTaskRunningType)task
{
	if (forceTaskRun == NO)
	{
		NSString *taskFile;
		switch (task)
		{
			case kScanRunning:
				taskFile = [@"/tmp" stringByAppendingPathComponent:kScanRunningFile];
				break;
			case kPatchRunning:
				taskFile = [@"/tmp" stringByAppendingPathComponent:kPatchRunningFile];
				break;
			case kInventoryRunning:
				taskFile = [@"/tmp" stringByAppendingPathComponent:kInventoryRunningFile];
				break;
			case kAVUpdateRunning:
				taskFile = [@"/tmp" stringByAppendingPathComponent:kAVUpdateRunningFile];
				break;
			default:
				taskFile = nil;
				break;
		}
		if (taskFile)
		{
			[[[NSProcessInfo processInfo] globallyUniqueString] writeToFile:taskFile atomically:YES encoding:NSUTF8StringEncoding error:NULL];
		}
	}
}

-(void)removeTaskRunning:(MPTaskRunningType)task
{
	if (forceTaskRun) return;
	
	NSString *taskFile;
	switch (task)
	{
		case kScanRunning:
			taskFile = [@"/tmp" stringByAppendingPathComponent:kScanRunningFile];
			break;
		case kPatchRunning:
			taskFile = [@"/tmp" stringByAppendingPathComponent:kPatchRunningFile];
			break;
		case kInventoryRunning:
			taskFile = [@"/tmp" stringByAppendingPathComponent:kInventoryRunningFile];
			break;
		case kAVUpdateRunning:
			taskFile = [@"/tmp" stringByAppendingPathComponent:kAVUpdateRunningFile];
			break;
		default:
			taskFile = nil;
			break;
	}
	if (taskFile)
	{
		if ([fm fileExistsAtPath:taskFile])
		{
			NSError *err = nil;
			[fm removeItemAtPath:taskFile error:&err];
			if (err) {
				LogError(@"File remove %@\nError=%@",taskFile,err.localizedDescription);
			}
		}
	}
}

- (void)iLoadStatus:(NSString *)str, ...
{
	va_list va;
	va_start(va, str);
	NSString *string = [[NSString alloc] initWithFormat:str arguments:va];
	va_end(va);
    if (iLoadMode == YES) {
        LogInfo(@"Send to iLoad: %@",string);
        fprintf(stdout,"%s\n", [string cStringUsingEncoding:NSUTF8StringEncoding]);
    }
}

- (BOOL)doesHashMatch:(NSString *)filePath knownHash:(NSString *)knownHash
{
	MPCrypto *crypto = [MPCrypto new];
	NSString *fileHash = [crypto md5HashForFile:filePath];
	
	if ([[knownHash uppercaseString] isEqualToString:[fileHash uppercaseString]])
	{
		LogInfo(@"%@ passed file hash check.",filePath.lastPathComponent);
		return YES;
	}
	else
	{
		LogError(@"Error, %@ failed file hash check.",filePath.lastPathComponent);
		LogDebug(@"Known: %@ Found: %@",knownHash,fileHash);
		return NO;
	}
}

- (BOOL)checkPatchPreAndPostForRebootRequired:(NSArray *)aDictArray
{
	BOOL result = NO;
	int x = 0;
	// Look for reboots in other patches attached
	for (x = 0; x < [aDictArray count];x++) {
		if ([[[aDictArray objectAtIndex:x] objectForKey:@"reboot"] isEqualTo:@"Yes"]) {
			result = YES;
			break;
		}
	}
	
	return result;
}

- (void)addPatchesToClientDatabase:(NSArray *)patches
{
    @try
    {
        LogInfo(@"Adding required patches to client database.");
        MPClientDB *cdb = [MPClientDB new];
        [cdb clearRequiredPatches];

        for (NSDictionary *p in patches)
        {
            if (p) {
                [cdb addRequiredPatch:p];
                LogDebug(@"Added %@",p[@"patch"]);
            }
        }
        return;
    } @catch (NSException *exception) {
        LogError(@"%@",exception);
        return;
    }
    return;
}

- (BOOL)patchingForHostIsPaused
{
	BOOL res = NO;
	NSDictionary *data;
	NSString *_file = @"/private/var/db/.MPPatchState.plist";
	if ([[NSFileManager defaultManager] fileExistsAtPath:_file]) {
		data = [NSDictionary dictionaryWithContentsOfFile:_file];
		if ([data objectForKey:@"pausePatching"]) {
			res = [[data objectForKey:@"pausePatching"] boolValue];
		}
	}
	
	return res;
}

+ (NSString *)isPatchingForHostIsPausedAsString
{
    NSString *res = @"0";
	NSDictionary *data;
	NSString *_file = @"/private/var/db/.MPPatchState.plist";
	if ([[NSFileManager defaultManager] fileExistsAtPath:_file]) {
		data = [NSDictionary dictionaryWithContentsOfFile:_file];
		if ([data objectForKey:@"pausePatching"]) {
			res = [[data objectForKey:@"pausePatching"] boolValue] ? @"1": @"0";
		}
	}
	
	return res;
}

#pragma mark Networking
- (NSString *)downloadUpdate:(NSString *)url error:(NSError **)err
{
	return [self downloadUpdate:url useFullURL:NO error:err];
}

- (NSString *)downloadUpdate:(NSString *)url useFullURL:(BOOL)isFullURL error:(NSError **)err
{
	NSString *res = nil;
	NSError *error = nil;
	MPHTTPRequest *req = [[MPHTTPRequest alloc] init];
	req.delegate = self;
	NSString *uuid = [[NSUUID UUID] UUIDString];
	NSString *dlDir = [@"/private/tmp" stringByAppendingPathComponent:uuid];
	if (isFullURL) {
		res = [req runSyncFileDownloadFromServer:url downloadDirectory:dlDir error:&error];
	} else {
		res = [req runSyncFileDownload:url downloadDirectory:dlDir error:&error];
	}
	LogError(@"[downloadUpdate][res]:%@",res);
	if (error) {
		LogError(@"[downloadUpdate][error]:%@",error.localizedDescription);
		if (err != NULL) {
			*err = error;
		} else {
			LogError(@"%@",error.localizedDescription);
		}
	}
	
	return res;
}

- (BOOL)postPatchInstallData:(NSDictionary *)patch patchType:(MPPatchContentType)type
{
	NSString *pType;
	NSString *patchID;
	switch (type) {
		case kApplePatches:
			pType = @"apple";
			patchID = [patch[@"patch"] urlEncode]; // Apple Patches can have spaces etc.
			break;
		case kCustomPatches:
			pType = @"third";
			patchID = patch[@"patch_id"];
			break;
		default:
			pType = nil;
			break;
	}
	
	if (!pType) {
		LogError(@"Error, invalid patch type. Can not post patch install." );
	}
	
	NSString *urlPath = [NSString stringWithFormat:MP_API_PREFIX @"/client/patch/install/%@/%@/%@",patchID,pType,settings.ccuid];
	return [self postDataToWebService:urlPath data:nil];
}

- (BOOL)postDataToWebService:(NSString *)urlPath data:(NSDictionary *)data
{
	MPHTTPRequest *req;
	MPWSResult *result;
	
	req = [[MPHTTPRequest alloc] init];
	result = [req runSyncPOST:urlPath body:data];
	
	if (result.statusCode >= 200 && result.statusCode <= 299)
	{
		LogInfo(@"Results posted to web service.");
		LogDebug(@"[MPMpatching][postDataToWebService]: Data post to web service (%@), returned true.", urlPath);
		LogDebug(@"Data Result: %@",result.result);
	} else {
		LogError(@"Data post to web service (%@), returned false.", urlPath);
		LogDebug(@"%@",result.toDictionary);
		return NO;
	}
	
	return YES;
}

- (BOOL)wsPostPatchScanResults:(NSArray *)data type:(MPPatchContentType)type
{
	NSString *urlPath;
	switch (type)
	{
		case kApplePatches:
			urlPath = [NSString stringWithFormat:MP_API_PREFIX @"/client/patch/scan/1/%@",settings.ccuid];
			break;
		case kCustomPatches:
			urlPath = [NSString stringWithFormat:MP_API_PREFIX @"/client/patch/scan/2/%@",settings.ccuid];
			break;
		default:
			urlPath = [NSString stringWithFormat:MP_API_PREFIX @"/client/patch/scan/3/%@",settings.ccuid];
			break;
	}
	
	NSDictionary *_data = @{@"rows": [NSArray array]};
	if (data)
	{
		_data = @{@"rows": data};
	}
	
	return [self postDataToWebService:urlPath data:_data];
}

#pragma mark Local Database


- (void)postStatusToDelegate:(NSString *)str, ...
{
	va_list va;
	va_start(va, str);
	NSString *string = [[NSString alloc] initWithFormat:str arguments:va];
	va_end(va);
	LogDebug(@"postStatusToDelegate: %@",string);
	if ([self.delegate respondsToSelector:@selector(patchProgress:)]) {
		[self.delegate patchProgress:string];
	}
}

#pragma mark - Quit application before a patch installs (pkg_quit_app)

static const NSTimeInterval kQuitAppWait = 15.0;       // seconds to wait for an application to exit after asking it to
static const NSTimeInterval kQuitAppAnswerWait = 600.0; // seconds to wait for the user to answer the prompt

/// pkg_quit_app arrives as 1/0, true/false or yes/no depending on where the data came from
- (BOOL)patchWantsAppQuit:(NSDictionary *)patchData
{
	id value = patchData[@"pkg_quit_app"];
	if (value == nil || [value isKindOfClass:[NSNull class]]) value = patchData[@"quitApp"];
	if ([value isKindOfClass:[NSNumber class]]) return [(NSNumber *)value boolValue];
	if ([value isKindOfClass:[NSString class]]) {
		NSString *v = [(NSString *)value lowercaseString];
		return [v isEqualToString:@"1"] || [v isEqualToString:@"true"] || [v isEqualToString:@"yes"];
	}
	return NO;
}

/// NSRunningApplication.terminated only changes while a run loop is turning, and this runs on a helper or
/// daemon thread that has none, so the process itself is checked. kill(pid, 0) sends nothing, it only tests
/// that the process still exists.
static BOOL AppIsStillRunning(NSRunningApplication *app)
{
	pid_t pid = app.processIdentifier;
	if (pid <= 0) return NO;
	if (kill(pid, 0) == 0) return YES;
	return errno == EPERM;      // exists, we just may not signal it
}

/// Process IDs of applications whose bundle is named like appName (Safari, Safari.app). Read from the process
/// table, so it also works from a root daemon that has no window server connection and cannot see the user's
/// applications through NSWorkspace. Matches the app folder of the executable, never a partial name.
static NSArray<NSNumber *> *PidsOfAppNamed(NSString *appName)
{
	NSString *name = [appName stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
	if (name.length == 0) return @[];
	NSString *bare = [name.lowercaseString hasSuffix:@".app"] ? [name substringToIndex:name.length - 4] : name;

	int count = proc_listallpids(NULL, 0);
	if (count <= 0) return @[];
	size_t slots = (size_t)count + 64;
	pid_t *pids = calloc(slots, sizeof(pid_t));
	if (pids == NULL) return @[];
	count = proc_listallpids(pids, (int)(slots * sizeof(pid_t)));

	NSMutableArray<NSNumber *> *found = [NSMutableArray array];
	char path[PROC_PIDPATHINFO_MAXSIZE];
	for (int i = 0; i < count; i++)
	{
		if (proc_pidpath(pids[i], path, sizeof(path)) <= 0) continue;
		NSString *exe = [NSString stringWithUTF8String:path];
		NSRange marker = [exe rangeOfString:@".app/Contents/MacOS/"];
		if (marker.location == NSNotFound) continue;
		NSString *appFolder = [[exe substringToIndex:marker.location] lastPathComponent];
		if ([appFolder caseInsensitiveCompare:bare] == NSOrderedSame) [found addObject:@(pids[i])];
	}
	free(pids);
	return found;
}

static BOOL PidIsRunning(pid_t pid)
{
	if (pid <= 0) return NO;
	if (kill(pid, 0) == 0) return YES;
	return errno == EPERM;
}

/// Running applications that match pkg_quit_app_name: a bundle ID, else the display name, else the .app file name
- (NSArray<NSRunningApplication *> *)runningAppsNamed:(NSString *)appName
{
	NSString *name = [appName stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
	if (name.length == 0 || [name isEqualToString:@"NA"]) return @[];
	NSString *bare = [name.lowercaseString hasSuffix:@".app"] ? [name substringToIndex:name.length - 4] : name;

	NSMutableArray *found = [NSMutableArray array];
	for (NSRunningApplication *app in [[NSWorkspace sharedWorkspace] runningApplications])
	{
		if (!AppIsStillRunning(app)) continue;
		if (app.activationPolicy == NSApplicationActivationPolicyProhibited && app.bundleIdentifier == nil) continue;

		BOOL match = NO;
		if (app.bundleIdentifier && [app.bundleIdentifier caseInsensitiveCompare:name] == NSOrderedSame) match = YES;
		if (!match && app.localizedName && [app.localizedName caseInsensitiveCompare:bare] == NSOrderedSame) match = YES;
		if (!match && app.bundleURL) {
			NSString *file = [[app.bundleURL lastPathComponent] stringByDeletingPathExtension];
			if ([file caseInsensitiveCompare:bare] == NSOrderedSame) match = YES;
		}
		if (match) [found addObject:app];
	}
	return found;
}

- (BOOL)waitForAppsToExit:(NSArray<NSRunningApplication *> *)apps timeout:(NSTimeInterval)seconds
{
	NSDate *end = [NSDate dateWithTimeIntervalSinceNow:seconds];
	while (YES)
	{
		BOOL allGone = YES;
		for (NSRunningApplication *app in apps) {
			if (AppIsStillRunning(app)) { allGone = NO; break; }
		}
		if (allGone) return YES;
		if ([end timeIntervalSinceNow] <= 0) return NO;
		[NSThread sleepForTimeInterval:0.25];
	}
}

/// Every process ID of the application: what NSWorkspace sees plus what the process table has
- (NSArray<NSNumber *> *)pidsOfAppNamed:(NSString *)appName
{
	NSMutableOrderedSet<NSNumber *> *pids = [NSMutableOrderedSet orderedSet];
	for (NSRunningApplication *app in [self runningAppsNamed:appName]) [pids addObject:@(app.processIdentifier)];
	[pids addObjectsFromArray:PidsOfAppNamed(appName)];
	NSMutableArray<NSNumber *> *alive = [NSMutableArray array];
	for (NSNumber *pid in pids) if (PidIsRunning(pid.intValue)) [alive addObject:pid];
	return alive;
}

- (BOOL)waitForPidsToExit:(NSArray<NSNumber *> *)pids timeout:(NSTimeInterval)seconds
{
	NSDate *end = [NSDate dateWithTimeIntervalSinceNow:seconds];
	while (YES)
	{
		BOOL allGone = YES;
		for (NSNumber *pid in pids) if (PidIsRunning(pid.intValue)) { allGone = NO; break; }
		if (allGone) return YES;
		if ([end timeIntervalSinceNow] <= 0) return NO;
		[NSThread sleepForTimeInterval:0.25];
	}
}

/**
 Makes sure the application named by pkg_quit_app_name is not running before the patch installs.
 
 If the delegate can ask the user (MacPatch.app) it decides. Without one (MPAgent) the application is quit
 without asking, there is no one to ask. An application that will not quit is never killed without that choice:
 the agent skips the patch and tries again at the next run.
 
 @return YES when the patch can install now, NO when it has to wait (cancelled, or the application would not quit)
 */
- (BOOL)quitAppForPatch:(NSDictionary *)patchData patchName:(NSString *)patchName
{
	if (![self patchWantsAppQuit:patchData]) return YES;

	NSString *appName = patchData[@"pkg_quit_app_name"];
	if (![appName isKindOfClass:[NSString class]] || appName.length == 0) appName = patchData[@"quitAppName"];
	if (![appName isKindOfClass:[NSString class]] || appName.length == 0 || [appName isEqualToString:@"NA"]) {
		LogWarning(@"[%@] pkg_quit_app is set but pkg_quit_app_name is empty, nothing to quit.", patchName);
		return YES;
	}

	BOOL canAsk = [self.delegate respondsToSelector:@selector(patching:requestQuitOfApp:patch:retry:reply:)];
	BOOL retry = NO;

	for (int attempt = 0; attempt < 3; attempt++)
	{
		NSArray<NSNumber *> *pids = [self pidsOfAppNamed:appName];
		if (pids.count == 0) {
			if (attempt > 0) LogInfo(@"[%@] %@ has quit.", patchName, appName);
			return YES;
		}
		LogInfo(@"[%@] %@ is running and has to be quit before this patch can install.", patchName, appName);

		MPQuitAppAnswer answer = MPQuitAppAnswerQuit;
		if (canAsk)
		{
			__block NSInteger userAnswer = MPQuitAppAnswerCancel;
			dispatch_semaphore_t sem = dispatch_semaphore_create(0);
			[self.delegate patching:self requestQuitOfApp:appName patch:patchName retry:retry reply:^(NSInteger a) {
				userAnswer = a;
				dispatch_semaphore_signal(sem);
			}];
			if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kQuitAppAnswerWait * NSEC_PER_SEC))) != 0) {
				LogWarning(@"[%@] No answer to the quit %@ prompt, patch will be tried again later.", patchName, appName);
				return NO;
			}
			answer = (MPQuitAppAnswer)userAnswer;
			if (answer == MPQuitAppAnswerCancel) {
				LogInfo(@"[%@] User cancelled the patch, %@ was left running.", patchName, appName);
				return NO;
			}
		}

		// SIGTERM is a normal quit for an application (it can still ask to save), SIGKILL only when the user chose it
		int sig = (answer == MPQuitAppAnswerForceQuit) ? SIGKILL : SIGTERM;
		if (answer == MPQuitAppAnswerForceQuit) LogWarning(@"[%@] Force quitting %@.", patchName, appName);
		else LogInfo(@"[%@] Asking %@ to quit.", patchName, appName);

		NSMutableSet<NSNumber *> *signalled = [NSMutableSet set];
		for (NSRunningApplication *app in [self runningAppsNamed:appName]) {
			// AppKit's own quit: applicationShouldTerminate runs, so "save changes?" works
			if (sig == SIGKILL) [app forceTerminate]; else [app terminate];
			[signalled addObject:@(app.processIdentifier)];
		}
		for (NSNumber *pid in pids) {
			if (![signalled containsObject:pid]) kill(pid.intValue, sig);   // not visible to NSWorkspace (root daemon)
		}

		if ([self waitForPidsToExit:pids timeout:kQuitAppWait]) {
			LogInfo(@"[%@] %@ has quit.", patchName, appName);
			return YES;
		}

		// It would not quit (an unsaved document prompt, or it hung)
		if (!canAsk) {
			LogWarning(@"[%@] %@ did not quit, the patch is skipped and will be tried again at the next run.", patchName, appName);
			return NO;
		}
		LogWarning(@"[%@] %@ did not quit.", patchName, appName);
		retry = YES;
	}

	LogWarning(@"[%@] %@ is still running, the patch will be tried again later.", patchName, appName);
	return NO;
}

@end
