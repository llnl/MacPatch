//
//  MPSWTasks.h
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


@interface MPSWTasks : NSObject

@property(strong) NSString *groupName;
@property(strong) NSString *groupHash;

- (id)initWithGroupAndHash:(NSString *)aGroup hash:(NSString *)aHash;

- (NSArray *)getSoftwareTasksForGroup:(NSError **)err;

/**
 A task that offers several software packages (for example ARM and X86 builds) lists them in
 SoftwarePackages. This returns the task with Software and SoftwareCriteria set to the first package
 that fits this Mac (architecture and OS version), so the rest of the code works as it always did.

 A task without SoftwarePackages (an older server) is returned as is. When no package fits, nil is
 returned: the task is not offered here.
 */
+ (NSDictionary *)taskForThisHost:(NSDictionary *)task;

/// The tasks of an array that have a package for this Mac, each one resolved with taskForThisHost:
+ (NSArray *)tasksForThisHost:(NSArray *)tasks;

- (int)postInstallResults:(int)resultNo resultText:(NSString *)resultString task:(NSDictionary *)taskDict;
- (int)postUnInstallResults:(int)resultNo resultText:(NSString *)resultString task:(NSDictionary *)taskDict;

@end
