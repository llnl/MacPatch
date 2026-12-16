//
//  UpdateInstallOperation.h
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

@interface UpdateInstallOperation : NSOperation
{
	
@private
	NSFileManager 	*fm;
}

@property (nonatomic, readonly) 				BOOL isExecuting;
@property (nonatomic, readonly) 				BOOL isFinished;
@property (nonatomic, strong, readonly) 		NSDictionary *userInfo;
@property (nonatomic, strong, setter=setPatch:)	NSDictionary *patch;
@property (atomic, strong, readwrite) 			NSXPCConnection *workerConnection;
//@property (nonatomic, assign, readonly) int showRebootWindow;

@end

/**
 Asks the user to quit the application a patch is about to change. Shown by MacPatch.app when the helper reports
 that the application named in pkg_quit_app_name is running. Safe to call from any thread, the alert runs on the
 main thread and this returns after the user has answered.
 
 @param retry YES when an earlier quit did not work (unsaved document, hung application), offers Force Quit
 @return 0 = Cancel the patch, 1 = Quit the application, 2 = Force Quit the application
 */
NSInteger MPAskUserToQuitApplication(NSString *appName, NSString *patchName, BOOL retry);

