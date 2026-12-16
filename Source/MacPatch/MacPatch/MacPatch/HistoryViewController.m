//
//  HistoryViewController.m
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

#import "HistoryViewController.h"
//#import "DBModels.h"

@interface ActionValueTransformer: NSValueTransformer

@end

@implementation ActionValueTransformer

+ (Class)transformedValueClass { return [NSString class]; }
+ (BOOL)allowsReverseTransformation { return YES; }
- (id)transformedValue:(id)value
{
    NSString *result = @"Error";
    switch ([value integerValue]) {
        case 0:
            result = @"Install";
            break;
        case 1:
            result = @"UnInstall";
            break;
        default:
            break;
    }
    return result;
}
@end

@interface TypeValueTransformer: NSValueTransformer

@end

@implementation TypeValueTransformer

+ (Class)transformedValueClass { return [NSNumber class]; }
+ (BOOL)allowsReverseTransformation { return YES; }
- (id)transformedValue:(id)value
{
	NSString *result = @"Error";
	switch ([value integerValue]) {
		// Same values as DBHistoryType in History.h
		case 0:
			result = @"Patch";
			break;
		case 1:
			result = @"Software";
			break;
		case 2:
			result = @"Profile";
			break;
		default:
			break;
	}
	return result;
}
@end

@interface ActionValueTransformer: NSValueTransformer

@end

@implementation ActionValueTransformer

+ (Class)transformedValueClass { return [NSString class]; }
+ (BOOL)allowsReverseTransformation { return NO; }
- (id)transformedValue:(id)value
{
	// Same values as DBHistoryAction in History.h
	switch ([value integerValue]) {
		case 0:  return @"Install";
		case 1:  return @"Uninstall";
		default: return [NSString stringWithFormat:@"%@", value ?: @""];
	}
}
@end


@interface HistoryViewController ()
{
    //DBLocal *db;
    NSMutableArray *historyArray;
	//FMXDatabaseManager *dbManager;
	//FMDatabase *db;
}

@property(nonatomic) IBOutlet NSTableView *tableView;

@end

@implementation HistoryViewController

- (id)initWithNibName:(NSString *)nibNameOrNil bundle:(NSBundle *)nibBundleOrNil
{
    self = [super initWithNibName:nil bundle:nil];
    if (self) {
        // Init code here
    }
    return self;
}

- (void)loadView
{
    LogInfo(@"[HistoryViewController] loadView called");
    // Manually load NIB to capture top-level objects (macOS 15 fix)
    NSArray *topLevelObjects = nil;
    BOOL nibLoaded = [[NSBundle mainBundle] loadNibNamed:@"HistoryViewController" owner:self topLevelObjects:&topLevelObjects];
    LogInfo(@"[HistoryViewController] NIB loaded: %@, topLevelObjects count: %lu", nibLoaded ? @"YES" : @"NO", (unsigned long)topLevelObjects.count);

    if (nibLoaded) {
        // Retain top-level objects to prevent premature deallocation
        self.topLevelObjects = topLevelObjects;
        LogInfo(@"[HistoryViewController] View set: %@", self.view);
    } else {
        LogError(@"[HistoryViewController] Failed to load NIB!");
        [super loadView];
    }
}

- (void)viewDidLoad
{
    [super viewDidLoad];

    historyArray = [[NSMutableArray alloc] init];

    // Newest history first. Set on the array controller so the Date header shows the sort arrow too.
    NSSortDescriptor *byDate = [NSSortDescriptor sortDescriptorWithKey:@"install_date" ascending:NO];
    arrayController.sortDescriptors = @[byDate];
    _tableView.sortDescriptors = @[byDate];
    NSTableColumn *dateColumn = _tableView.tableColumns.firstObject;
    if (dateColumn) {
        dateColumn.sortDescriptorPrototype = [NSSortDescriptor sortDescriptorWithKey:@"install_date" ascending:NO];
    }
	//dbManager = [FMXDatabaseManager sharedManager];
	//[dbManager registerDefaultDatabaseWithPath:MP_AGENT_DB migration:nil];
	
	// Connect to default database
	//db = [dbManager defaultDatabase];
}

- (void)viewDidAppear
{
    [self loadTableData];
}

- (NSArray *)databaseRecords
{
	//[db open];
    NSMutableSet *_set = [NSMutableSet new];
	//NSMutableArray *array = [NSMutableArray new];
	
	// Query all records
	MPClientDB *db = [MPClientDB new];
	NSArray *records = [db retrieveHistory];
	
	if (records) {
		[arrayController removeObjects:[arrayController arrangedObjects]];
		for (History *hst in records) {
			// Use nil-coalescing for all values to prevent nil insertion
			NSDictionary *d = @{@"install_date":[hst valueForKey:@"cdate"] ?: @"",
								@"type":[hst valueForKey:@"type"] ?: @0,
								@"uuid":[hst valueForKey:@"uuid"] ?: @"",
								@"action":[hst valueForKey:@"action"] ?: @0,
								@"error_code":[hst valueForKey:@"result_code"] ?: @0,
								@"name":[hst valueForKey:@"name"] ?: @"",
								@"error_msg":[hst valueForKey:@"error_msg"] ?: @""
								};
			//[array addObject:d];
            [_set addObject:d];
		}
	}
	
    return [NSArray arrayWithArray:[_set allObjects]];
	//return [NSArray arrayWithArray:array];
}

- (void)loadTableData
{
	NSArray *array = [self databaseRecords];
	[arrayController removeObjects:[arrayController arrangedObjects]];
	[arrayController addObjects:array];
	[_tableView reloadData];
}

- (IBAction)loadTableUsingType:(id)sender
{
	
    _statusText.stringValue = @"";
    _statusText.hidden = YES;
    _statusImage.hidden = YES;
    
    NSArray *records = [self databaseRecords];
    NSString *_reqType = [sender title];
	
    if ([_reqType isEqualToString:@"Software"])
	{
		records = [records filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"(type == %@)", @(1)]]; // software (DBHistoryType in History.h)
    }
    if ([_reqType isEqualToString:@"Patches"])
	{
        records = [records filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"(type == %@)", @(0)]]; // patch
    }
    
    if (records && [records count] > 0) {
        [arrayController removeObjects:[arrayController arrangedObjects]];
        [arrayController addObjects:records];
        [_tableView reloadData];
    } else {
        _statusText.stringValue = @"No records found.";
        _statusText.hidden = NO;
        _statusImage.image = [NSImage imageNamed:@"WarningImage"];
        _statusImage.hidden = NO;
    }
}

@end
