//
//  MPPatching.h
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

#import <Foundation/Foundation.h>
#import "MPPatchScan.h"
#import "MPAsus.h"
#import "MPHTTPRequest.h"

@class MPPatching;

typedef NS_ENUM(NSInteger, MPQuitAppAnswer) {
	MPQuitAppAnswerCancel    = 0,   // do not install the patch now
	MPQuitAppAnswerQuit      = 1,   // ask the application to quit
	MPQuitAppAnswerForceQuit = 2    // kill the application
};


@protocol MPPatchingDelegate <NSObject>

@optional

- (void)patchProgress:(NSString *)progressStr;
- (void)patchingProgress:(MPPatching *)mpPatching progress:(NSString *)progressStr;

/**
 A patch needs an application quit before it can install (pkg_quit_app) and that application is running.
 A delegate that can talk to the logged in user (MacPatch.app, through the helper) answers with one of
 MPQuitAppAnswerQuit, MPQuitAppAnswerForceQuit or MPQuitAppAnswerCancel. The reply may be called on any thread.
 When the delegate does not implement this, the patching code quits the application itself without asking.
 
 @param appName The application as named in pkg_quit_app_name
 @param patchName The patch being installed
 @param retry YES when an earlier quit did not work, the user is asked again and can force quit
 */
- (void)patching:(MPPatching *)mpPatching requestQuitOfApp:(NSString *)appName patch:(NSString *)patchName
		   retry:(BOOL)retry reply:(void(^)(NSInteger answer))reply;

@end

@class MPPatchScan;

@interface MPPatching : NSObject <MPPatchingDelegate, MPPatchScanDelegate, MPAsusDelegate, MPHTTPRequestDelegate>

@property (weak, nonatomic) id <MPPatchingDelegate> delegate;

@property (nonatomic, assign) BOOL forceTaskRun;
@property (nonatomic, assign) BOOL iLoadMode;
@property (nonatomic, assign) BOOL installRebootPatchesWhileLoggedIn;

- (BOOL)patchingForHostIsPaused;
+ (NSString *)isPatchingForHostIsPausedAsString;

// Scan for Patches
- (NSArray *)scanForPatchUsingBundleID:(NSString *)aBundleID;
- (NSArray *)scanForPatchesUsingTypeFilter:(MPPatchContentType)contentType forceRun:(BOOL)forceRun;
- (NSArray *)scanForPatchesUsingTypeFilterOrBundleIDWithPatchAll:(MPPatchContentType)contentType bundleID:(NSString *)bundleID forceRun:(BOOL)forceRun patchAllFound:(BOOL)patchAll;

// Patch System

/**
 Install single patch
 
 This is just a convience method. It simple wraps the dictionary in an array and
 passes it on the installPatchesUsingTypeFilter method

 @param approvedPatch Dictionary containf the patch
 @param contentType - Content type filter All, Apple, Custom
 @return NSDictionary
 */
- (NSDictionary *)installPatchUsingTypeFilter:(NSDictionary *)approvedPatch typeFilter:(MPPatchContentType)contentType;

// Returns NSDictionary with 2 keys
// - patchesNeedingReboot = Number of installed patches needing reboot
// - rebootPatchesNeeded = Number of reboot patches needing to be installed
- (NSDictionary *)installPatchesUsingTypeFilter:(NSArray *)approvedPatches typeFilter:(MPPatchContentType)contentType;

// Simple method to install all apple software updates
- (BOOL)installAllApplePatches;


@end

