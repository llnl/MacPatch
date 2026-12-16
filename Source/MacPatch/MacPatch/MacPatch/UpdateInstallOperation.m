//
//  UpdateInstallOperation.m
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
#import "UpdateInstallOperation.h"
#import "GlobalQueueManager.h"
#import "LongPatchWindow.h"
#import "AppDelegate.h"

@interface UpdateInstallOperation ()

@property (nonatomic, assign) int showRebootWindow; // 0 = Off, 1 = Restart, 2 = Shutdown

@end

@interface UpdateInstallOperation (Private)

- (void)runPatchInstall;

// XPC Connection

- (void)connectToHelperTool;
- (void)connectAndExecuteCommandBlock:(void(^)(NSError *))commandBlock;

- (void)postPatchStatus:(NSString *)status;

@end

@implementation UpdateInstallOperation
{
	NSString *cellStartNote;
	NSString *cellProgressNote;
	NSString *cellStopNote;
}

@synthesize isExecuting;
@synthesize isFinished;
@synthesize workerConnection;
@synthesize userInfo;
@synthesize patch;
@synthesize showRebootWindow;

- (id)init
{
	self = [super init];
	if (self)
	{
		isExecuting = NO;
		isFinished  = NO;
		fm	= [NSFileManager defaultManager];
		patch = nil;
		showRebootWindow = 0;
	}
	return self;
}

- (void)setPatch:(NSDictionary *)arg1
{
	patch = arg1;
	
	NSString *pID = @"NA";
	if ([patch[@"type"] isEqualToString:@"Apple"]) {
		pID = patch[@"patch"];
	} else {
		pID = patch[@"patch_id"];
	}
	
	if (pID) {
		cellStartNote = [NSString stringWithFormat:@"patchStart-%@",pID];
		cellProgressNote = [NSString stringWithFormat:@"patchProg-%@",pID];
		cellStopNote = [NSString stringWithFormat:@"patchStop-%@",pID];
	} else {
		cellStartNote = [NSString stringWithFormat:@"patchStart-%@",@"NA"];
		cellProgressNote = [NSString stringWithFormat:@"patchProg-%@",@"NA"];
		cellStopNote = [NSString stringWithFormat:@"patchStop-%@",@"NA"];
	}
	
	LogDebug(@"Setup Set Patch");
	LogDebug(@"cellStartNote: %@",cellStartNote);
	LogDebug(@"cellProgressNote: %@",cellProgressNote);
	LogDebug(@"cellStopNote: %@",cellStopNote);
}

- (BOOL)isConcurrent
{
	return YES;
}

- (void)cancel
{
	[self finish];
}

- (void)finish
{
	[self willChangeValueForKey:@"isFinished"];
	[self willChangeValueForKey:@"isExecuting"];
	isExecuting = NO;
	isFinished = YES;
	[self didChangeValueForKey:@"isExecuting"];
	[self didChangeValueForKey:@"isFinished"];
	LogDebug(@"-(void)finish ... calling %@",cellStopNote);
	[[NSNotificationCenter defaultCenter] postNotificationName:cellStopNote object:nil userInfo:userInfo];
	//LogInfo(@"finish");
	//(@"showRebootWindow: %d",showRebootWindow);
    //LogInfo(@"[FINISH][GlobalQueueManager sharedInstance].globalQueue.operationCount = %lu",(unsigned long)[GlobalQueueManager sharedInstance].globalQueue.operationCount);
    
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if ([GlobalQueueManager sharedInstance].globalQueue.operationCount == 0) {
        NSInteger rebootWindowAction = 0;
        [self setRebootActionDefault:showRebootWindow];
        
        if ([defaults objectForKey:@"rebootWindowAction"]) {
            rebootWindowAction = [defaults integerForKey:@"rebootWindowAction"];
        }
        
        AppDelegate *appDelegate;
        if (rebootWindowAction == 1) {
            appDelegate = (AppDelegate *)NSApp.delegate;
            dispatch_async(dispatch_get_main_queue(), ^{
                [appDelegate showRestartWindow:0];
            });
            [defaults setInteger:0 forKey:@"rebootWindowAction"];
            [defaults synchronize];
        } else if (rebootWindowAction == 2) {
            appDelegate = (AppDelegate *)NSApp.delegate;
            dispatch_async(dispatch_get_main_queue(), ^{
                [appDelegate showRestartWindow:1];
            });
            [defaults setInteger:0 forKey:@"rebootWindowAction"];
            [defaults synchronize];
        }
        
        [[NSNotificationCenter defaultCenter] postNotificationName:@"enablePatchButtons" object:self];
    } else {
        [self setRebootActionDefault:showRebootWindow];
    }
	//LogInfo(@"finish");
}

- (void)setRebootActionDefault:(NSInteger)action
{
    NSInteger defaultsAction = 0;
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    [defaults synchronize];
    
    if ([defaults objectForKey:@"rebootWindowAction"]) {
        defaultsAction = [defaults integerForKey:@"rebootWindowAction"];
    }
    
    if (defaultsAction == action) {
        return;
    } else if (defaultsAction < action) {
        [defaults setInteger:action forKey:@"rebootWindowAction"];
        [defaults synchronize];
    }
}

- (void)start
{
	if ([self isCancelled]) {
		[self willChangeValueForKey:@"isFinished"];
		isFinished = YES;
		[self didChangeValueForKey:@"isFinished"];
	} else {
		NSString *patchID = [patch[@"type"] isEqualToString:@"Apple"] ? patch[@"patch"] : patch[@"patch_id"];
		[[NSNotificationCenter defaultCenter] postNotificationName:cellStartNote object:nil userInfo:@{@"patch_id": patchID ?: @""}];
		[self willChangeValueForKey:@"isExecuting"];
		[self performSelectorInBackground:@selector(main) withObject:nil];
		isExecuting = YES;
		[self didChangeValueForKey:@"isExecuting"];
	}
}

- (void)main
{
	@try
	{
		[self runPatchInstall];
	}
	@catch (NSException * e) {
		LogError(@"[NSException]: %@",e);
	}
	[self finish];
}

- (void)runPatchInstall
{
    LogInfo(@"Start Patch Install");
    LogInfo(@"Patch: %@",self->patch);
    
	[self postPatchStatus:@"Start Patch Install"];
	dispatch_semaphore_t sem = dispatch_semaphore_create(0);
	
	[self connectAndExecuteCommandBlock:^(NSError * connectError) {
		if (connectError != nil) {
			LogError(@"workerConnection[connectError]: %@",connectError.localizedDescription);
			[self willChangeValueForKey:@"userInfo"];
			self->userInfo = @{@"status":connectError.localizedDescription, @"error":connectError};
			[self didChangeValueForKey:@"userInfo"];
			dispatch_semaphore_signal(sem);
			
		} else {

			//int allowRebPtch = [[NSUserDefaults standardUserDefaults] boolForKey:@"allowRebootPatchInstalls"] ? 1 : 0;
            int allowRebPtch = 1;
			
			[[self.workerConnection remoteObjectProxyWithErrorHandler:^(NSError * proxyError) {
				LogError(@"%@",proxyError);
				dispatch_semaphore_signal(sem);
			}] installPatch:self->patch userInstallRebootPatch:allowRebPtch withReply:^(NSError *error, NSInteger resultCode) {
				
				LogDebug(@"installPatch:self->patch withReply");
				LogDebug(@"resultCode: %ld",resultCode);
				
				if (error) {
					LogError(@"%@",error.localizedDescription);
				}
				NSString *_needsReboot = self->patch[@"restart"];
                LogInfo(@"_needsReboot = %@", _needsReboot);
				if (resultCode == 0 || resultCode == 1000) // 1000 is a signal for patch that needs a halt
				{
					LogInfo(@"Install was sucessful");
					[self willChangeValueForKey:@"userInfo"];
					self->userInfo = nil;
					[self didChangeValueForKey:@"userInfo"];
					if (allowRebPtch == 1)
					{
						//AppDelegate *appDelegate = (AppDelegate *)NSApp.delegate;
						if ([_needsReboot.lowercaseString isEqualToString:@"yes"])
						{
							if (resultCode == 1000) {
								//LogInfo(@"resultCode == 1000");
								self->showRebootWindow = 2;
								//LogInfo(@"runPatchInstall: showRebootWindow: %d",self->showRebootWindow);
							} else {
								//LogInfo(@"resultCode == 0");
								self->showRebootWindow = 1;
								//LogInfo(@"runPatchInstall: showRebootWindow: %d",self->showRebootWindow);
							}
						}
					}
				} else if (resultCode == 2000) {
					// Not installed and not a failure: the user cancelled or the application stayed open
					LogInfo(@"Patch %@ was not installed (skipped).", self->patch[@"patch"]);
					[self willChangeValueForKey:@"userInfo"];
					self->userInfo = @{@"skipped":@YES, @"status":@"Not installed"};
					[self didChangeValueForKey:@"userInfo"];
				} else {
					if (!error) {
						// No error obj, need to create one
						error = [NSError errorWithDomain:@"gov.llnl.patch.oper" code:1001 userInfo:@{NSLocalizedDescriptionKey:@"Error installing patch. See helper logs for more details."}];
					}
					
					LogError(@"Error[%ld] installing %@", resultCode, self->patch[@"patch"]);
					// Set Error info
					[self willChangeValueForKey:@"userInfo"];
					self->userInfo = @{@"status":@"", @"error":error};
					[self didChangeValueForKey:@"userInfo"];
					LogError(@"Setting userInfo: %@",self->userInfo);
				}
				
				dispatch_semaphore_signal(sem);
			}];
			
		}
	}];
	
	dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
}

- (void)showLongPatchInstallAlert
{
	if ([self.patch objectForKey:@"isLongPatch"])
	{
		if ([[self.patch objectForKey:@"isLongPatch"] isEqualTo:@"1"])
		{
			LongPatchWindow *lp = [[LongPatchWindow alloc] initWithPatch:self.patch];
			[lp show];
		}
	}
	
}

#pragma mark - Helper

- (void)connectToHelperTool
// Ensures that we're connected to our helper tool.
{
	//assert([NSThread isMainThread]);
	if (self.workerConnection == nil) {
		self.workerConnection = [[NSXPCConnection alloc] initWithMachServiceName:kHelperServiceName options:NSXPCConnectionPrivileged];
		self.workerConnection.remoteObjectInterface = [NSXPCInterface interfaceWithProtocol:@protocol(MPHelperProtocol)];
		
		// Register Progress Messeges From Helper
		self.workerConnection.exportedInterface = [NSXPCInterface interfaceWithProtocol:@protocol(MPHelperProgress)];
		self.workerConnection.exportedObject = self;
		
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-retain-cycles"
		// We can ignore the retain cycle warning because a) the retain taken by the
		// invalidation handler block is released by us setting it to nil when the block
		// actually runs, and b) the retain taken by the block passed to -addOperationWithBlock:
		// will be released when that operation completes and the operation itself is deallocated
		// (notably self does not have a reference to the NSBlockOperation).
		self.workerConnection.invalidationHandler = ^{
			// If the connection gets invalidated then, on the main thread, nil out our
			// reference to it.  This ensures that we attempt to rebuild it the next time around.
			self.workerConnection.invalidationHandler = nil;
			[[NSOperationQueue mainQueue] addOperationWithBlock:^{
				self.workerConnection = nil;
				LogError(@"connection invalidated");
			}];
		};
#pragma clang diagnostic pop
		[self.workerConnection resume];
	}
}

- (void)connectAndExecuteCommandBlock:(void(^)(NSError *))commandBlock
// Connects to the helper tool and then executes the supplied command block on the
// main thread, passing it an error indicating if the connection was successful.
{
	//assert([NSThread isMainThread]);
	
	// Ensure that there's a helper tool connection in place.
	self.workerConnection = nil;
	[self connectToHelperTool];
	
	commandBlock(nil);
}

#pragma mark - Quit an application before a patch installs

NSInteger MPAskUserToQuitApplication(NSString *appName, NSString *patchName, BOOL retry)
{
	__block NSInteger answer = 0;     // Cancel
	void (^ask)(void) = ^{
		NSAlert *alert = [[NSAlert alloc] init];
		alert.alertStyle = NSAlertStyleWarning;
		if (retry) {
			alert.messageText = [NSString stringWithFormat:@"%@ did not quit", appName];
			alert.informativeText = [NSString stringWithFormat:@"%@ has to be quit before \"%@\" can be installed, but it is still open. It may be waiting for you to save a document. You can force it to quit, any unsaved changes will be lost.", appName, patchName];
			[alert addButtonWithTitle:@"Cancel"];
			[alert addButtonWithTitle:@"Force Quit"];
		} else {
			alert.messageText = [NSString stringWithFormat:@"%@ is open", appName];
			alert.informativeText = [NSString stringWithFormat:@"\"%@\" can not be installed until %@ has been quit. Save your work, then quit %@ here or cancel this update.", patchName, appName, appName];
			[alert addButtonWithTitle:@"Cancel"];
			[alert addButtonWithTitle:[NSString stringWithFormat:@"Quit %@", appName]];
		}
		// Cancel is the first button, so it is the default one (Return). Quitting is never a keystroke by accident.
		[NSApp activateIgnoringOtherApps:YES];
		NSModalResponse r = [alert runModal];
		if (r == NSAlertSecondButtonReturn) answer = retry ? 2 : 1;
	};
	if ([NSThread isMainThread]) ask(); else dispatch_sync(dispatch_get_main_queue(), ask);
	return answer;
}

#pragma mark - MPHelperProgress protocol

- (void)requestQuitOfApplication:(NSString *)appName forPatch:(NSString *)patchName retry:(BOOL)retry withReply:(void(^)(NSInteger answer))reply
{
	// The helper is waiting on this, never leave without answering
	dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
		reply(MPAskUserToQuitApplication(appName, patchName, retry));
	});
}

- (void)patchProgress:(NSString *)progressStr
{
	//LogInfo(@"patchProgress: %@",progressStr);
	[self postPatchStatus:progressStr];
}

- (void)postStatus:(NSString *)status type:(MPPostDataType)type
{
	if (type == kMPProcessStatus) {
		LogInfo(@"%@",status);
		[self postPatchStatus:status];
	}
}

#pragma mark - Notifications

- (void)postPatchStatus:(NSString *)status
{
	NSString *patchID = [patch[@"type"] isEqualToString:@"Apple"] ? patch[@"patch"] : patch[@"patch_id"];
	[[NSNotificationCenter defaultCenter] postNotificationName:cellProgressNote object:nil userInfo:@{@"status":status, @"patch_id": patchID ?: @""}];
}

- (void)postStopHasError:(BOOL)arg1 errorString:(NSString *)arg2
{
	NSString *patchID = [patch[@"type"] isEqualToString:@"Apple"] ? patch[@"patch"] : patch[@"patch_id"];
	NSError *err = nil;
	if (arg1) {
		err = [NSError errorWithDomain:@"gov.llnl.sw.oper" code:1001 userInfo:@{NSLocalizedDescriptionKey:arg2}];
		[[NSNotificationCenter defaultCenter] postNotificationName:cellStopNote object:nil userInfo:@{@"error":err, @"patch_id": patchID ?: @""}];
	} else {
		[[NSNotificationCenter defaultCenter] postNotificationName:cellStopNote object:nil userInfo:@{@"patch_id": patchID ?: @""}];
	}
}

#pragma mark - MPHelperProgress protocol (unused callbacks)

// Required by the MPHelperProgress protocol. The helper messages the exported
// object directly, so a missing method raises an unrecognized selector exception.

- (void)postPatchInstallStatus:(NSString *)patchID type:(MPPostDataType)type
{
}

@end
