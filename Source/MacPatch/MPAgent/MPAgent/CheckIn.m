//
//  CheckIn.m
//  MPAgent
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

#import "CheckIn.h"
#import "MPAgent.h"
#import "MacPatch.h"
#import "MPSettings.h"
#import "Software.h"
#import "TaskScheduler.h"
#import "OSQuery/InvOSQ/InvScheduler.h"
#import "AgentData.h"
#import "MPCrypto.h"
#import "MPRESTfull.h"
#import <signal.h>

@implementation CheckIn

- (void)runClientCheckIn
{
	// Collect Agent Checkin Data
	MPClientInfo *ci = [[MPClientInfo alloc] init];
	NSDictionary *agentData = [ci agentData];
	if (!agentData)
	{
		LogError(@"Agent data is nil, can not post client checkin data.");
		return;
	}
	
	// Tell the server which server public key this agent holds, it answers checkSiteKeys when
	// the key was rotated. The hash is not a client column, the server reads it from the body.
	NSString *heldKeyHash = [self heldSiteKeyHash];
	if (heldKeyHash.length > 0) {
		NSMutableDictionary *withKeyHash = [agentData mutableCopy];
		withKeyHash[@"siteKeyHash"] = heldKeyHash;
		agentData = withKeyHash;
	}

	// Post Client Checkin Data to WS
	NSError *error = nil;
	NSDictionary *revsDict;
	MPRESTfull *rest = [[MPRESTfull alloc] init];
	revsDict = [rest postClientCheckinData:agentData error:&error];
	if (error) {
		LogError(@"Running client check in had an error.");
		LogError(@"%@", error.localizedDescription);
	}
	else
	{
		[self updateGroupSettings:revsDict];
		if ([revsDict[@"checkSiteKeys"] boolValue]) {
			[self updateSiteKey:heldKeyHash];
		}
		[self installRequiredSoftware:revsDict];
		[[InvScheduler shared] requestPackRefresh];
	}
	
	LogInfo(@"Running client check in completed.");
	return;
}

#pragma mark - Server (site) key rotation

/// MD5 of the server public key this agent holds, nil when it has none.
- (NSString *)heldSiteKeyHash
{
	AgentData *ad = [[AgentData alloc] init];
	NSData *key = [ad getServerPublicKey];
	if (key.length == 0) {
		return nil;
	}
	NSString *pem = [[NSString alloc] initWithData:key encoding:NSUTF8StringEncoding];
	if (pem.length == 0) {
		return nil;
	}
	return [[[MPCrypto alloc] init] siteKeyHash:pem];
}

/// The server rotated its key. Fetch the new public key, accept it only when it is signed by the
/// key this agent holds (siteKeyUpdateIsTrusted), then replace the stored key. Any failure keeps
/// the current key, the next check-in tries again.
- (void)updateSiteKey:(NSString *)heldKeyHash
{
	LogInfo(@"The server reports a new site key, checking for the update.");

	AgentData *ad = [[AgentData alloc] init];
	NSData *heldData = [ad getServerPublicKey];
	NSString *heldPEM = heldData.length ? [[NSString alloc] initWithData:heldData encoding:NSUTF8StringEncoding] : nil;
	if (heldPEM.length == 0 || heldKeyHash.length == 0) {
		LogError(@"[SiteKey] This agent has no server public key, it has to be registered again.");
		return;
	}

	NSError *error = nil;
	MPRESTfull *rest = [[MPRESTfull alloc] init];
	NSDictionary *update = [rest getSiteKeyUpdate:heldKeyHash error:&error];
	if (error || !update) {
		LogError(@"[SiteKey] Unable to get the new server public key: %@", error.localizedDescription);
		return;
	}

	NSString *reason = nil;
	MPCrypto *crypto = [[MPCrypto alloc] init];
	if (![crypto siteKeyUpdateIsTrusted:update currentPublicKey:heldPEM reason:&reason]) {
		LogError(@"[SiteKey] The new server public key was refused: %@", reason);
		return;
	}

	NSString *newPEM = update[@"pubKey"];
	NSData *newData = [newPEM dataUsingEncoding:NSUTF8StringEncoding];
	[ad setServerPublicKey:newData];

	// Read it back, the archive write does not report failure
	NSData *stored = [[[AgentData alloc] init] getServerPublicKey];
	if (![stored isEqualToData:newData]) {
		LogError(@"[SiteKey] The new server public key could not be saved, restoring the previous key.");
		[ad setServerPublicKey:heldData];
		return;
	}

	LogInfo(@"[SiteKey] Server public key updated (%@ -> %@).", heldKeyHash, update[@"pubKeyHash"]);
}

- (void)updateGroupSettings:(NSDictionary *)settingRevisions
{
	// Query for Revisions
	// Call MPSettings to update if nessasary
	LogInfo(@"Check and Update Agent Settings.");
	//LogInfo(@"Setting Revisions from server: %@", settingRevisions);
    
    
    NSDictionary *local = [NSDictionary dictionaryWithContentsOfFile:MP_AGENT_SETTINGS];
    //LogInfo(@"[updateGroupSettings][local]: %@", local);
    
    NSNumber *currTasksRev = [local valueForKeyPath:@"revs.tasks"];
    NSNumber *newTasksRev = [settingRevisions valueForKeyPath:@"revs.tasks"];
    
    if (!newTasksRev || !currTasksRev) {
        LogInfo(@"Missing revision information");
    } else if ([newTasksRev compare:currTasksRev] == NSOrderedDescending) {
        LogInfo(@"Update available: %@ -> %@", currTasksRev, newTasksRev);
        // Perform update
    } else if ([newTasksRev compare:currTasksRev] == NSOrderedSame) {
        LogInfo(@"Revisions match, no update needed");
    } else {
        LogInfo(@"Local revision is newer");
    }
    
	MPSettings *set = [MPSettings sharedInstance];
	[set compareAndUpdateSettings:settingRevisions];
    
    // Compare the revision values, not the NSNumber pointers
    BOOL tasksChanged = (newTasksRev != nil) && ([newTasksRev integerValue] != [currTasksRev integerValue]);
    if (tasksChanged) {
        LogInfo(@"[updateGroupSettings]: Reloading scheduled tasks with updated values.");
        [[TaskScheduler sharedScheduler] listAllTasks];
        [[TaskScheduler sharedScheduler] reloadTasksFromConfig];
        [[TaskScheduler sharedScheduler] listAllTasks];
        //TaskScheduler *scheduler = [[TaskScheduler alloc] init];
        //[scheduler stopAllTasks];
        //[scheduler reloadTasksFromConfig];
        //[scheduler listAllTasks];
    }
	return;
}

- (void)installRequiredSoftware:(NSDictionary *)checkinResult
{
	LogInfo(@"Install required client group software.");
	
	NSArray *swTasks;
	if (!checkinResult[@"swTasks"]) {
		LogError(@"Checkin result did not contain sw tasks object.");
		return;
	}
	
	swTasks = checkinResult[@"swTasks"];
	if (swTasks.count >= 1)
	{
		Software *sw = [[Software alloc] init];
		for (NSDictionary *t in swTasks)
		{
			NSString *task = t[@"tuuid"];
			if ([sw isSoftwareTaskInstalled:task])
			{
				continue;
			}
			else
			{
				NSError *err = nil;
				MPRESTfull *mpRest = [[MPRESTfull alloc] init];
				NSDictionary *swTask = [mpRest getSoftwareTaskUsingTaskID:task error:&err];
				if (err) {
					LogError(@"%@",err.localizedDescription);
					continue;
				}
				LogInfo(@"Begin installing %@.",swTask[@"name"]);
				int res = [sw installSoftwareTask:swTask];
				if (res != 0) {
					LogError(@"Required software, %@ failed to install.",swTask[@"name"]);
				}
			}
		}
	}
}



@end
