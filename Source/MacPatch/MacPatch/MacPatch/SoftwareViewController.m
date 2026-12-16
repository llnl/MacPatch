//
//  SoftwareViewController.m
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
FOR A PARTICULAR PURPOSE. See the terms and conditions of the GNU General
Public License for more details.

You should have received a copy of the GNU General Public License along
with MacPatch; if not, write to the Free Software Foundation, Inc.,
59 Temple Place, Suite 330, Boston, MA 02111-1307 USA
*/

#import "SoftwareViewController.h"
#import "SWInstallItem.h"
#import "SoftwareCellView.h"
#import "MacPatch.h"

#import <WebKit/WebKit.h>

#define MP_INSTALLED_DATA       @".installed.plist"

// Add this helper category at the top of the implementation
@interface NSDictionary (SafeStringAccess)
- (NSString *)safeStringForKey:(NSString *)key;
- (NSString *)safeStringForKey:(NSString *)key defaultValue:(NSString *)defaultValue;
@end

@implementation NSDictionary (SafeStringAccess)
- (NSString *)safeStringForKey:(NSString *)key {
    return [self safeStringForKey:key defaultValue:@""];
}

- (NSString *)safeStringForKey:(NSString *)key defaultValue:(NSString *)defaultValue {
    id value = self[key];
    if (value == nil || value == [NSNull null]) {
        return defaultValue;
    }
    if ([value isKindOfClass:[NSString class]]) {
        return value;
    }
    // If it's a number or other type, convert it
    if ([value respondsToSelector:@selector(stringValue)]) {
        return [value stringValue];
    }
    return defaultValue;
}
@end

@interface SoftwareViewController () <SoftwareCellViewDelegate>
{
    NSUserDefaults  	*defaults;
	MPSettings 			*settings;
	NSFileManager		*fm;
	NSOperationQueue 	*aQueue;
}

- (BOOL)parseSoftwareItems:(id)jsonData;

// XPC Connection
@property (atomic, strong, readwrite) NSXPCConnection *workerConnection;

- (void)connectToHelperTool;
- (void)connectAndExecuteCommandBlock:(void(^)(NSError *))commandBlock;

@property (nonatomic, weak) NSString *ignoreRow;

// Private
@property (nonatomic, strong) NSURL *SOFTWARE_DATA_DIR;
@property (nonatomic, strong) NSArray *SP_APPS;

// Shared WKProcessPool for all WebViews
@property (nonatomic, strong) WKProcessPool *sharedProcessPool;
@property (nonatomic, strong) WKWebViewConfiguration *sharedWebViewConfiguration;

// WebView
@property (strong, nonatomic) IBOutlet NSProgressIndicator *webSpinner;
@property (strong, nonatomic) IBOutlet NSWindow *webWindow;
@property (strong, nonatomic) IBOutlet WKWebView *webView;
@property (strong, nonatomic) NSString *productURL;

@end

@implementation SoftwareViewController

@synthesize tableView = _tableView;
@synthesize swTasks;
@synthesize filteredSwTasks;
@synthesize installedItems;
@synthesize SOFTWARE_DATA_DIR;

- (id)initWithNibName:(NSString *)nibNameOrNil bundle:(NSBundle *)nibBundleOrNil
{
	LogInfo(@"[SoftwareViewController] initWithNibName called");
    self = [super initWithNibName:nil bundle:nil];
    if (self)
	{
        // Initialization code here.
		settings		= [MPSettings sharedInstance];
        swTasks 		= [[NSMutableArray alloc] init];
        filteredSwTasks = [[NSMutableArray alloc] init];
        defaults 		= [NSUserDefaults standardUserDefaults];
		fm 				= [NSFileManager defaultManager];

		if (![defaults objectForKey:@"SWGroupSelected"])
		{
			[defaults setObject:@"Default" forKey:@"SWGroupSelected"];
			[defaults synchronize];
		}

		[self setupSWDataDir];

		// Initialize shared WKProcessPool and configuration
		[self setupSharedWebViewConfiguration];
    }

    [self setTitle:@"Software"];
    return self;
}

- (void)loadView
{
	LogInfo(@"[SoftwareViewController] loadView called");
	// Manually load NIB to capture top-level objects (macOS 15 fix)
	NSArray *topLevelObjects = nil;
	BOOL nibLoaded = [[NSBundle mainBundle] loadNibNamed:@"SoftwareViewController" owner:self topLevelObjects:&topLevelObjects];
	LogInfo(@"[SoftwareViewController] NIB loaded: %@, topLevelObjects count: %lu", nibLoaded ? @"YES" : @"NO", (unsigned long)topLevelObjects.count);

	if (nibLoaded) {
		// Retain top-level objects to prevent premature deallocation
		self.topLevelObjects = topLevelObjects;
		LogInfo(@"[SoftwareViewController] View set: %@", self.view);
	} else {
		LogError(@"[SoftwareViewController] Failed to load NIB!");
		// Fallback to default behavior
		[super loadView];
	}
}

- (void)setupSharedWebViewConfiguration
{
	// Create shared process pool
	_sharedProcessPool = [[WKProcessPool alloc] init];
	
	// Create shared configuration with the process pool
	_sharedWebViewConfiguration = [[WKWebViewConfiguration alloc] init];
	_sharedWebViewConfiguration.processPool = _sharedProcessPool;
	
	// Configure any other shared settings
	_sharedWebViewConfiguration.suppressesIncrementalRendering = NO;
	
	LogDebug(@"[SoftwareViewController] Created shared WKProcessPool for WebViews");
}

- (void)viewDidLoad
{
	LogInfo(@"[SoftwareViewController] viewDidLoad called");
	[self.view setWantsLayer:YES];

	// Replace existing WebViews with new ones using shared process pool
	[self replaceWebViewsWithSharedProcessPool];

	LogInfo(@"[SoftwareViewController] About to call loadBannerView");
	[self loadBannerView:nil];
	
	[settings refresh];
	[self setupNotification];

	[self populateSoftwareGroupsPopupButton:nil];
	[self getInstalledSoftwareTasks];
    self.tableView.usesAlternatingRowBackgroundColors = YES;
    if (@available(macOS 11.0, *)) {
        self.tableView.style = NSTableViewStyleFullWidth;
    }
}

- (void)replaceWebViewsWithSharedProcessPool
{
	// Replace _wkWebView (banner view) with a new instance using shared process pool
	if (_wkWebView) {
		NSRect frame = _wkWebView.frame;
		NSView *superview = _wkWebView.superview;
		WKWebView *oldWebView = _wkWebView;
		// Pinning constraints (leading/trailing/top) live on the superview, sizing ones on the view itself
		NSMutableArray<NSLayoutConstraint *> *constraints = [NSMutableArray arrayWithArray:oldWebView.constraints];
		for (NSLayoutConstraint *c in superview.constraints) {
			if (c.firstItem == oldWebView || c.secondItem == oldWebView) [constraints addObject:c];
		}
		BOOL usesAutoLayout = !_wkWebView.translatesAutoresizingMaskIntoConstraints;
		
		[_wkWebView removeFromSuperview];
		
		_wkWebView = [[WKWebView alloc] initWithFrame:frame configuration:_sharedWebViewConfiguration];
		_wkWebView.translatesAutoresizingMaskIntoConstraints = !usesAutoLayout;
		
		[superview addSubview:_wkWebView];
		
		// Restore constraints if using Auto Layout
		if (usesAutoLayout && constraints.count > 0) {
			for (NSLayoutConstraint *constraint in constraints) {
				NSLayoutConstraint *newConstraint = [NSLayoutConstraint
					constraintWithItem:(constraint.firstItem == oldWebView ? _wkWebView : constraint.firstItem)
					attribute:constraint.firstAttribute
					relatedBy:constraint.relation
					toItem:(constraint.secondItem == oldWebView ? _wkWebView : constraint.secondItem)
					attribute:constraint.secondAttribute
					multiplier:constraint.multiplier
					constant:constraint.constant];
				newConstraint.priority = constraint.priority;
				[newConstraint setActive:YES];
			}
		}
		
		LogDebug(@"[SoftwareViewController] Replaced _wkWebView with shared process pool instance");
	}
	
	// Replace webView (popup window) with a new instance using shared process pool
	// This will be created when needed in showSoftwareInfoURLWithTitle:url:
	if (self.webView) {
		NSRect frame = self.webView.frame;
		NSView *superview = self.webView.superview;
		NSAutoresizingMaskOptions mask = self.webView.autoresizingMask;

		[self.webView removeFromSuperview];

		self.webView = [[WKWebView alloc] initWithFrame:frame configuration:_sharedWebViewConfiguration];
		self.webView.autoresizingMask = mask;
		self.webView.navigationDelegate = self;
		
		[superview addSubview:self.webView];
		
		LogDebug(@"[SoftwareViewController] Replaced webView with shared process pool instance");
	}
}

- (IBAction)loadBannerView:(id)sender
{
    LogInfo(@"[SoftwareViewController] loadBannerView called");
	if (!_wkWebView) {
		LogError(@"[SoftwareViewController] _wkWebView is nil! Cannot load banner.");
		return;
	}
	LogDebug(@"[SoftwareViewController] _wkWebView exists: %@", _wkWebView);
	[_wkWebView.enclosingScrollView setHasVerticalScroller:NO];
	NSURL *baseURL;
	NSString *htmlFilePath;
	NSString *htmlStringBase;
	NSString *onDiskBannerDir = [MP_ROOT_CLIENT stringByAppendingPathComponent:@"Data/MacPatch/banner"];
	NSString *onDiskBanner = [onDiskBannerDir stringByAppendingPathComponent:@"default/html/banner.html"];

	NSString *clientGroupBanner = [NSString stringWithFormat:@"%@/clientgroup/%@/html/banner.html",onDiskBannerDir,settings.agent.groupId];

	LogDebug(@"Looking for banner files:");
    LogDebug(@"Client Group Banner: %@", clientGroupBanner);
    LogDebug(@"Default Banner: %@", onDiskBanner);

	// Load Client Group Banner
	if ([fm fileExistsAtPath:clientGroupBanner])
	{
		LogInfo(@"Loading client group banner from: %@", clientGroupBanner);
		baseURL = [NSURL fileURLWithPath:[clientGroupBanner stringByDeletingLastPathComponent]];
		[_wkWebView loadFileURL:[NSURL fileURLWithPath:clientGroupBanner] allowingReadAccessToURL:baseURL];
		return;
	}
	else
	{
		LogDebug(@"Client group banner not found at: %@", clientGroupBanner);
	}

	// Try default banner
	if ([fm fileExistsAtPath:onDiskBanner])
	{
		LogInfo(@"Loading default banner from: %@", onDiskBanner);
		baseURL = [NSURL fileURLWithPath:[onDiskBanner stringByDeletingLastPathComponent]];
		[_wkWebView loadFileURL:[NSURL fileURLWithPath:onDiskBanner] allowingReadAccessToURL:baseURL];
		return;
	}
	else
	{
		LogDebug(@"Default banner not found at: %@", onDiskBanner);
		LogInfo(@"Loading bundled banner from application resources");
		htmlFilePath = [[NSBundle mainBundle] pathForResource:@"banner" ofType:@"html" inDirectory:@"html"];
		htmlStringBase = [NSString stringWithContentsOfFile:htmlFilePath encoding:NSUTF8StringEncoding error:NULL];
		baseURL = [[NSBundle mainBundle] resourceURL];
		[_wkWebView loadHTMLString:htmlStringBase baseURL:baseURL];
		return;
	}
}

#pragma mark - Helper

- (void)connectToHelperTool
// Ensures that we're connected to our helper tool.
{
    //assert([NSThread isMainThread]);
    if (self.workerConnection == nil)
	{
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
    [self connectToHelperTool];

	if (![self verifyServiceVersion]) {
		NSError *workerErr = [NSError errorWithDomain:@"WorkerConnectionError"
												 code:-9999
											 userInfo:@{NSLocalizedDescriptionKey: NSLocalizedString(@"MP Helper Connection Failed.", nil),
														NSLocalizedFailureReasonErrorKey: @"Could not reach the MacPatch helper application.",
														NSLocalizedRecoverySuggestionErrorKey: @"Verify if gov.llnl.mp.helper is running."}];
		commandBlock(workerErr);
		return;
	}
    commandBlock(nil);
}

- (BOOL)verifyServiceVersion
{
	__block BOOL hasConnection = NO;

	[[self.workerConnection synchronousRemoteObjectProxyWithErrorHandler:^(NSError * proxyError)
	  {
		  //err msg
		  LogError(@"Failed to execute XPC service verification (error: %@)",  proxyError);
		  
	  }] getVersionWithReply:^(NSString *verData) {
		 //dbg msg
		 LogDebug(@"Got Version: %@",verData);

		 if ([verData isEqualToString:@"1"]) {
			 hasConnection = YES;
		 }
	 }];
	
	
	if (!hasConnection)
	{
		// Defer alert to avoid "runModal inside transaction" error
		dispatch_async(dispatch_get_main_queue(), ^{
			NSAlert *alert = [[NSAlert alloc] init];
			[alert setMessageText:@"MacPatch Helper Verification"];
			[alert setInformativeText:@"This application requires a helper application to perform certain actions. The helper applciation can not be verified. MacPatch may not work as expected."];
			[alert addButtonWithTitle:@"OK"];
			[alert setAlertStyle:NSAlertStyleCritical];
			[alert runModal];
		});
	}

	return hasConnection;
}

#pragma mark - Main

// GOOD
/**
 Refresh Will re-load all of the catalog items via API call to Web service to
 get all software tasks for the selected catalog.
 */
- (IBAction)refresh:(id)sender
{
	[self loadCatalogItems];
}

// GOOD
/**
 populateSoftwareGroupsPopupButton will query Webservice API to get all of the
 software catalogs and will load the catalog items for the selected catalog.
 */
- (IBAction)populateSoftwareGroupsPopupButton:(id)sender
{
	MBProgressHUD *hud = [[MBProgressHUD alloc] initWithView:self.view];
	[self.view addSubview:hud];

	[hud showAnimated:YES whileExecutingBlock:^{
		hud.labelText = @"Loading Catalogs...";
		
		NSError *error = nil;
		NSArray *catalogs = [NSArray array];
		MPRESTfull *rest = [[MPRESTfull alloc] init];
		catalogs = [rest getSoftwareCatalogs:&error];
		
		if (error) {
			LogError(@"%@",error.localizedDescription);
			dispatch_async(dispatch_get_main_queue(), ^{
                if (self->settings.agent.swDistGroup) {
                    [self->_swDistGroupsButton addItemWithTitle:self->settings.agent.swDistGroup];
                }
			});
			return;
		}
		
		if ([catalogs count] > 0)
		{
			NSMutableSet *titles = [NSMutableSet new];
			for (NSDictionary *n in catalogs) {
				[titles addObject:n[@"Name"]];
			}
			
			NSArray *sorted = [[titles allObjects] sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)];
			dispatch_async(dispatch_get_main_queue(), ^{
				[self->_swDistGroupsButton addItemsWithTitles:sorted];
			});
			
			if (self->settings.agent.swDistGroup != nil) {
				dispatch_async(dispatch_get_main_queue(), ^{
					[self->_swDistGroupsButton selectItemAtIndex:[[self->_swDistGroupsButton itemTitles] indexOfObject:self->settings.agent.swDistGroup]];
				});
			} else {
				dispatch_async(dispatch_get_main_queue(), ^{
					[self->_swDistGroupsButton selectItemAtIndex:0];
				});
			}
			
		} else {
			dispatch_async(dispatch_get_main_queue(), ^{
				[self->_swDistGroupsButton addItemWithTitle:self->settings.agent.swDistGroup];
			});
		}
		
	} completionBlock:^{
		[hud removeFromSuperview];
		// Set the catalog popup button and load content for the catalog selected
		if ([self->defaults objectForKey:@"SWGroupSelected"])
		{
			dispatch_async(dispatch_get_main_queue(), ^{
				[self->_swDistGroupsButton selectItemWithTitle:[self->defaults objectForKey:@"SWGroupSelected"]];
			});
		}
		else
		{
			dispatch_async(dispatch_get_main_queue(), ^{
				[self->_swDistGroupsButton selectItemWithTitle:@"Default"];
			});
		}
		[self loadCatalogItems];
	}];
}

// GOOD
/**
 changeSoftwareGroup will change the catalog group and load all catalog items
 by calling self.loadCatalogItems
 */
- (IBAction)changeSoftwareGroup:(id)sender
{
	[defaults setValue:[sender title] forKey:@"SWGroupSelected"];
	[defaults synchronize];
	[self getInstalledSoftwareTasks];
	[self loadCatalogItems];
}

// GOOD
/**
 Loads catalog items from web service API
 
 - Will send a notification to install mandatory software tasks
 */
- (void)loadCatalogItems
{
	MBProgressHUD *hud = [[MBProgressHUD alloc] initWithView:self.view];
	[self.view addSubview:hud];
	
	[hud showAnimated:YES whileExecutingBlock:^{
		hud.labelText = @"Loading Catalog Items...";
		
		MPSWTasks *sw = [[MPSWTasks alloc] init];
		[sw setGroupName:[self->defaults objectForKey:@"SWGroupSelected"]];
		NSError *err = nil;
		NSArray *tasks = [sw getSoftwareTasksForGroup:&err];
		if (err) {
			dispatch_async(dispatch_get_main_queue(), ^{
				LogError(@"%@",err.localizedDescription);
				self->_swNetworkStatusImage.hidden = NO;
				[self->_swNetworkStatusText setStringValue:err.localizedDescription ?: @""];
			});
			return;
		} else {
			dispatch_async(dispatch_get_main_queue(), ^{
				[self->swTasks removeAllObjects];
			});
			[self->swTasks addObjectsFromArray:[self filterSoftwareTasks:tasks]];
			//[self filterSoftwareTasks:tasks];
		}
		
		// Send Notification for Mandatory Installs
		//[self checkAndInstallMandatoryApplications];
		
	} completionBlock:^{
		[hud removeFromSuperview];
	}];
}

- (void)getInstalledSoftwareTasks
{
	dispatch_semaphore_t sem = dispatch_semaphore_create(0);
	[self connectAndExecuteCommandBlock:^(NSError * connectError) {
		if (connectError != nil) {
			LogError(@"%@",connectError.localizedDescription);
			dispatch_semaphore_signal(sem);
		} else {
			[[self.workerConnection remoteObjectProxyWithErrorHandler:^(NSError * proxyError) {
				LogError(@"%@",proxyError.localizedDescription);
				dispatch_semaphore_signal(sem);
			}] retrieveInstalledSoftwareTasksWithReply:^(NSData *result) {
				NSArray *tasks = [NSKeyedUnarchiver unarchiveObjectWithData:result];
				[self setInstalledItems:tasks];
				dispatch_semaphore_signal(sem);
			}];
		}
	}];
	dispatch_semaphore_wait(sem, DISPATCH_TIME_FOREVER);
}

// GOOD
- (NSArray *)filterSoftwareTasks:(NSArray *)swTasks
{
	NSArray *_a;
	int c = 0;
	NSMutableDictionary *d;
	NSDictionary *_SoftwareCriteria;
	NSMutableArray *_SoftwareArray = [[NSMutableArray alloc] init];
	NSMutableArray *_MandatorySoftware = [[NSMutableArray alloc] init];
	NSError *err = nil;
	if (swTasks)
	{
		/* If there is content */
		BOOL isDir;
		BOOL dirExists = [fm fileExistsAtPath:[SOFTWARE_DATA_DIR path] isDirectory:&isDir];
		if (!dirExists) {
			[fm createDirectoryAtPath:[SOFTWARE_DATA_DIR path] withIntermediateDirectories:YES attributes:nil error:&err];
			if (err) {
				LogError(@"%@",[err localizedDescription]);
				return [NSArray array];
			}
		}
		
		for (id item in swTasks)
		{
			d = [[NSMutableDictionary alloc] initWithDictionary:item];
			LogDebug(@"------------------------------------------------");
			LogDebug(@"Checking %@",[d objectForKey:@"name"]);
			c = 0;
			MPOSCheck *mpos = [[MPOSCheck alloc] init];
			_SoftwareCriteria = [item objectForKey:@"SoftwareCriteria"];
			// OSArch
			if ([mpos checkOSArch:[_SoftwareCriteria objectForKey:@"arch_type"]]) {
				LogDebug(@"OSArch=TRUE: %@",[_SoftwareCriteria objectForKey:@"arch_type"]);
			} else {
				LogDebug(@"OSArch=FALSE: %@",[_SoftwareCriteria objectForKey:@"arch_type"]);
				c++;
			}
			// OSType
            /* CEH: Dsable for now, no longer needed.
			if ([mpos checkOSType:[_SoftwareCriteria objectForKey:@"os_type"]]) {
				LogDebug(@"OSType=TRUE: %@",[_SoftwareCriteria objectForKey:@"os_type"]);
			} else {
				LogDebug(@"OSType=FALSE: %@",[_SoftwareCriteria objectForKey:@"os_type"]);
				c++;
			}
             */
			// OSVersion
			if ([mpos checkOSVer:[_SoftwareCriteria objectForKey:@"os_vers"]]) {
				LogDebug(@"OSVersion=TRUE: %@",[_SoftwareCriteria objectForKey:@"os_vers"]);
			} else {
				LogDebug(@"OSVersion=FALSE: %@",[_SoftwareCriteria objectForKey:@"os_vers"]);
				c++;
			}
			mpos = nil;
			// Did not pass the criteria check
			if (c >= 1) {
				continue;
			}
			// Check Start Date
			NSDate *now = [NSDate date];
			NSDate *startDate = [NSDate dateFromString:[d objectForKey:@"sw_start_datetime"]];
			NSDate *endDate = [NSDate dateFromString:[d objectForKey:@"sw_end_datetime"]];
			
			if ([now timeIntervalSince1970] < [startDate timeIntervalSince1970]) {
				// Software is not ready for deployment
				LogError(@"Failed start date. Needs to be greater than %@",startDate);
				continue;
			}
			// Check for Mandatory apps
			BOOL isMandatory = NO;
			if ([now timeIntervalSince1970] >= [endDate timeIntervalSince1970])
			{
				if ([d[@"sw_task_type"] containsString:@"m" ignoringCase:YES]) {
					isMandatory = YES;
				}
			}
			
			// Check to see if it's installed
			NSString *installFile = [[SOFTWARE_DATA_DIR path] stringByAppendingPathComponent:MP_INSTALLED_DATA];
			if ([fm fileExistsAtPath:installFile]) {
				NSArray *a = [NSArray arrayWithContentsOfFile:installFile];
				for (int i = 0; i < [a count];i++) {
					if ([[[a objectAtIndex:i] objectForKey:@"id"] isEqualTo:[item objectForKey:@"id"]]) {
						[d setObject:[NSNumber numberWithInt:1] forKey:@"installed"];
						isMandatory = NO; // It's installed ... no need to install
					}
				}
			}
			
			// Has not been installed, and is mandatory
			if (isMandatory == YES) {
				LogInfo(@"Adding %@ to mandatory installs.",[d objectForKey:@"name"]);
				[_MandatorySoftware addObject:d];
			}
			
			// Populate install by date
			if ([[[d objectForKey:@"sw_task_type"] uppercaseString] containsString:@"m"]) {
				[d setObject:[d objectForKey:@"sw_end_datetime"] forKey:@"installBy"];
			}
			
			d[@"swImgData"] = nil;
			[_SoftwareArray addObject:d];
			d = nil;
		}
		
	}
	else
	{
		/* If there is no content, display only installed items */
		if ([fm fileExistsAtPath:[[SOFTWARE_DATA_DIR path] stringByAppendingPathComponent:@"content.plist"]])
		{
			_a = [NSKeyedUnarchiver unarchiveObjectWithFile:[[SOFTWARE_DATA_DIR path] stringByAppendingPathComponent:@"content.plist"]];
			if (_a)
			{
				for (id item in _a)
				{
					d = [[NSMutableDictionary alloc] initWithDictionary:item];
					
					// Check to see if it's installed
					NSString *installFile = [[SOFTWARE_DATA_DIR path] stringByAppendingPathComponent:MP_INSTALLED_DATA];
					if ([fm fileExistsAtPath:installFile]) {
						NSArray *a = [NSArray arrayWithContentsOfFile:installFile];
						for (int i = 0; i < [a count];i++) {
							if ([[[a objectAtIndex:i] objectForKey:@"id"] isEqualTo:[item objectForKey:@"id"]]) {
								[d setObject:[NSNumber numberWithInt:1] forKey:@"installed"];
								[d setObject:[NSNumber numberWithInt:1] forKey:@"isReceipt"];
								// Populate install by date
								if ([[[d objectForKey:@"sw_task_type"] uppercaseString] containsString:@"m"]) {
									[d setObject:[d objectForKey:@"sw_end_datetime"] forKey:@"installBy"];
								}
								
								[_SoftwareArray addObject:d];
							}
						}
					}
					d = nil;
				}
			}
		}
	}

	LogDebug(@"Approved Software tasks:");
	for (NSDictionary *s in _SoftwareArray)
	{
		LogDebug(@"- %@",s[@"name"]);
	}

	dispatch_async(dispatch_get_main_queue(), ^{
		[self->filteredSwTasks removeAllObjects];
		if (_SoftwareArray && [_SoftwareArray count] > 0)
		{
			NSSortDescriptor *sortBy;
			sortBy = [NSSortDescriptor sortDescriptorWithKey:@"name" ascending:YES];
			NSArray *sortDescriptors = [NSArray arrayWithObject:sortBy];
			NSArray *sortedArray = [_SoftwareArray sortedArrayUsingDescriptors:sortDescriptors];
			[self->filteredSwTasks addObjectsFromArray:[sortedArray mutableCopy]];
		}
		[self->_tableView reloadData];
		[self->_tableView display];
	});
	
	if ([_MandatorySoftware count] >= 1) {
		LogInfo(@"Need to install mandatory apps");
	}
	
	return [_SoftwareArray copy];
}

- (BOOL)parseSoftwareItems:(NSDictionary *)swItems
{
    NSArray *jsonResult = nil;

    @try {
        jsonResult = [swItems objectForKey:@"Tasks"];
        
        // For Testing
        [jsonResult writeToFile:@"/tmp/software.plist" atomically:NO];
        
        [swTasks removeAllObjects];
        [filteredSwTasks removeAllObjects];
        
        for (NSDictionary *d in jsonResult)
        {
            NSMutableDictionary *s = [[NSMutableDictionary alloc] init];
            [s addEntriesFromDictionary:d];
            [s setObject:[NSNumber numberWithInt:0] forKey:@"installed"];
            for (SWInstallItem *si in installedItems)
            {
                if ([si.swuuid isEqualTo:[d objectForKey:@"id"]])
                {
                    [s setObject:[NSNumber numberWithInt:1] forKey:@"installed"];
                    break;
                }
            }
            [swTasks addObject:s];
        }
        
        [filteredSwTasks addObjectsFromArray:swTasks];
        dispatch_async(dispatch_get_main_queue(), ^{
			[self->_tableView reloadData];
        });
    }
    @catch (NSException *exception)
    {
        LogError(@"%@",exception);
        return NO;
    }
    return YES;
}

- (IBAction)testButton:(id)sender
{
	MBProgressHUD *hud = [[MBProgressHUD alloc] initWithView:self.view];
	[self.view addSubview:hud];
	hud.labelText = @"Test Helper...";
	[hud show:YES];
	
	[self connectAndExecuteCommandBlock:^(NSError * connectError) {
		if (connectError != nil) {
			LogError(@"%@",connectError);
			[NSThread sleepForTimeInterval:3.0];
			dispatch_async(dispatch_get_main_queue(), ^{
				[hud removeFromSuperview];
			});
		} else {
			[[self.workerConnection remoteObjectProxyWithErrorHandler:^(NSError * proxyError) {
				[NSThread sleepForTimeInterval:3.0];
				dispatch_async(dispatch_get_main_queue(), ^{
					[hud removeFromSuperview];
				});
			}] getTestWithReply:^(NSString *aString) {
				[NSThread sleepForTimeInterval:3.0];
				dispatch_async(dispatch_get_main_queue(), ^{
					[hud removeFromSuperview];
				});
			}];
		}
	}];
}

#pragma mark - Notifications
// Setup User Notification for Software Install Operation
- (void)setupNotification
{
	[[NSNotificationCenter defaultCenter] addObserverForName:kRefreshSoftwareTable object:nil queue:nil usingBlock:^(NSNotification *note)
	 {
		 [self getInstalledSoftwareTasks];
		 //NSDictionary *userInfo = note.userInfo;
		 dispatch_async(dispatch_get_main_queue(), ^{
			 [self->_tableView reloadData];
			 [self->_tableView display];
		 });
	 }];
	
	[[NSNotificationCenter defaultCenter] addObserverForName:@"disableSWCatalogMenu" object:nil queue:nil usingBlock:^(NSNotification *note)
	 {
		 dispatch_async(dispatch_get_main_queue(), ^{
			 [self.swDistGroupsButton setEnabled:NO];
		 });
	 }];
	
	[[NSNotificationCenter defaultCenter] addObserverForName:@"enableSWCatalogMenu" object:nil queue:nil usingBlock:^(NSNotification *note)
	 {
		 dispatch_async(dispatch_get_main_queue(), ^{
			 [self.swDistGroupsButton setEnabled:YES];
		 });
	 }];
}

#pragma mark - XPC Methods

- (void)workerStatusText:(NSString *)aStatus
{
    _swNetworkStatusText.stringValue = aStatus ?: @"";
}

#pragma mark - TableView
- (NSInteger)numberOfRowsInTableView:(NSTableView *)tableView
{
    return [filteredSwTasks count];
}

- (NSView *)tableView:(NSTableView *)tableView viewForTableColumn:(NSTableColumn *)tableColumn row:(NSInteger)row
{
    NSMutableDictionary *sw = filteredSwTasks[row];
    
    NSString *identifier = [tableColumn identifier];
    if ([identifier isEqualToString:@"MainCell"])
    {
        BOOL isMandatory = NO;
        NSFileManager *fm = [NSFileManager defaultManager];
        NSURL *appSupportDir = [[fm URLsForDirectory:NSApplicationSupportDirectory inDomains:NSSystemDomainMask] objectAtIndex:0];
        NSURL *appSupportMPDir = [appSupportDir URLByAppendingPathComponent:@"MacPatch/SW_Data"];

        SoftwareCellView *cellView = [tableView makeViewWithIdentifier:@"MainCell" owner:self];
        cellView.delegate = self;
        cellView.serverArray = [settings.servers copy];
        cellView.mp_SOFTWARE_DATA_DIR = appSupportMPDir;
        cellView.rowData = [sw copy];
        cellView.actionButton.title = @"Install";
        [cellView.actionButton setState:0];
        
        // Removed setting target/action here to keep original SoftwareCellView runInstall: action
        
        // CRITICAL: Reset and configure per-row UI state based on model
        // This ensures cells are properly configured when reused
        NSNumber *isInstalling = sw[@"isInstalling"] ?: @NO;
        NSNumber *progress = sw[@"progress"] ?: @0;
        NSString *statusText = sw[@"statusText"] ?: @"";

        // Configure the NSProgressIndicator
        cellView.progressBar.hidden = !isInstalling.boolValue;
        if (isInstalling.boolValue) {
            //cellView.progressBar.indeterminate = NO;
            cellView.progressBar.indeterminate = YES;
            //cellView.progressBar.minValue = 0.0;
            //cellView.progressBar.maxValue = 100.0;
            //cellView.progressBar.doubleValue = progress.doubleValue;
        } else {
            cellView.progressBar.indeterminate = YES;
            cellView.progressBar.doubleValue = 0.0;
        }

        // Configure status text
        cellView.swActionStatusText.hidden = !isInstalling.boolValue;
        cellView.swActionStatusText.stringValue = statusText;
        
        // Configure action button based on install state
        if (isInstalling.boolValue) {
            cellView.actionButton.enabled = NO;
            // Keep the current title from notifications
        } else {
            cellView.actionButton.enabled = YES;
        }
        
        //NSString *appImage = sw[@"image"]?:@"AppStore";
        [cellView.swIcon setImage:[NSImage imageNamed:@"AppStore"]];
        
        // FIX: Use safeStringForKey for all dictionary accesses
        [cellView.swTitle setStringValue:[sw safeStringForKey:@"name"]];
        [cellView.swCompany setPlaceholderString:@""];
        [cellView.swCompany setStringValue:[NSString stringWithFormat:@"%@", [sw[@"Software"] safeStringForKey:@"vendor"]]];
        [cellView.swVersion setStringValue:[NSString stringWithFormat:@"Version %@", [sw[@"Software"] safeStringForKey:@"version"]]];
        
        long lSize = ([[sw[@"Software"] safeStringForKey:@"sw_size"] longLongValue] * 1000);
        NSString *xSize = [NSByteCountFormatter stringFromByteCount:lSize countStyle:NSByteCountFormatterCountStyleFile];
        [cellView.swSize setStringValue:[NSString stringWithFormat:@"Size: %@", xSize]];
        [cellView.swDescription setPlaceholderString:@""];
        [cellView.swDescription setStringValue:[sw[@"Software"] safeStringForKey:@"description"]];
        
        if ([sw[@"sw_task_type"] isEqualToString:@"om"]) {
            NSString *istBy = [NSString stringWithFormat:@"Install by: %@", [sw safeStringForKey:@"sw_end_datetime"]];
            [cellView.swInstallBy setStringValue:istBy];
        } else if ([sw[@"sw_task_type"] isEqualToString:@"m"]) {
            isMandatory = YES;
        } else {
            [cellView.swInstallBy setStringValue:@""];
        }
        if ([[sw[@"Software"] safeStringForKey:@"reboot"] isEqualToString:@"0"]) {
            [cellView.swRebootTextFlag setStringValue:@""];
            [cellView.installedStateImage setImage:[NSImage imageNamed:@"EmptyImage"]];
        } else {
            [cellView.swRebootTextFlag setStringValue:@"Reboot Required"];
            [cellView.installedStateImage setImage:[NSImage imageNamed:@"RebootImage"]];
        }
        
        cellView.isAppInstalled = NO;
        cellView.isLocalAppInstalled = NO;
        
        for (NSString *_tid in installedItems) {
            if ([_tid isEqualToString:sw[@"id"]])
            {
                cellView.isAppInstalled = YES;
                break;
            }
        }
        
        // if sw_app_path exists and is does not have a value of None
        if (sw[@"Software"][@"sw_app_path"]) {
            if (![[sw[@"Software"] safeStringForKey:@"sw_app_path"] isEqualToString:@"None"])
            {
                if ([self isAppInstalledOnSystem:[sw[@"Software"] safeStringForKey:@"sw_app_path"]]) {
                    //[cellView.installedStateImage setImage:[NSImage imageNamed:@"GoodImageHD"]];
                    cellView.isLocalAppInstalled = YES;
                    //cellView.isAppInstalled = YES;
                }
            }
        }
        
        if (isMandatory) {
            if (!cellView.isAppInstalled) {
                [cellView runInstall:cellView.actionButton];
            }
        }
        
        // CRITICAL: Configure cell UI after all properties are set
        [cellView configureCellUI];
        
        return cellView;
    }
    return nil;
}


#pragma mark - Search
- (IBAction)searchString:(id)sender
{
    //NSLog(@"%@",[_searchField stringValue]);
}

- (void)controlTextDidChange:(NSNotification *)aNotification
{
    if ([[_searchField stringValue] length] <= 0) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self->filteredSwTasks removeAllObjects];
            [self->filteredSwTasks addObjectsFromArray:self->swTasks];
            [self->_tableView reloadData];
        });
        return;
    }
    
    NSMutableArray *preds = [NSMutableArray array];
    [preds addObject:[NSPredicate predicateWithFormat:@"%K CONTAINS[c] %@",@"name",[_searchField stringValue]]];
    [preds addObject:[NSPredicate predicateWithFormat:@"%K CONTAINS[c] %@",@"Software.vendor",[_searchField stringValue]]];
    [preds addObject:[NSPredicate predicateWithFormat:@"%K CONTAINS[c] %@",@"Software.description",[_searchField stringValue]]];
    
    NSPredicate *predicate = [NSCompoundPredicate orPredicateWithSubpredicates:preds];
    NSArray *aNames = [swTasks filteredArrayUsingPredicate:predicate];
    
    dispatch_async(dispatch_get_main_queue(), ^{
        [self->filteredSwTasks removeAllObjects];
        [self->filteredSwTasks addObjectsFromArray:aNames];
        [self->_tableView reloadData];
    });
}

#pragma mark - Progress Methods
- (void)startWheel
{
    _swNetworkStatusText.stringValue = @"";
    [_swNetworkStatusImage setHidden:YES];
    [_swProgressWheel setHidden:NO];
    [_swProgressWheel startAnimation:nil];
}

- (void)stopWheel
{
    [_swProgressWheel stopAnimation:nil];
    [_swProgressWheel setHidden:YES];
    [_swNetworkStatusImage setHidden:YES];
}

#pragma mark - Private

- (void)setupSWDataDir
{
	// Set Data Directory
	NSURL *appSupportDir = [[fm URLsForDirectory:NSApplicationSupportDirectory inDomains:NSSystemDomainMask] objectAtIndex:0];
	NSURL *appSupportMPDir = [appSupportDir URLByAppendingPathComponent:@"MacPatch"];
	[self setSOFTWARE_DATA_DIR:[appSupportMPDir URLByAppendingPathComponent:@"SW_Data"]];
	if ([fm fileExistsAtPath:[SOFTWARE_DATA_DIR path]] == NO) {
		NSError *err = nil;
		NSDictionary *attributes = [NSDictionary dictionaryWithObject:[NSNumber numberWithShort:0777] forKey:NSFilePosixPermissions];
		[fm createDirectoryAtPath:[SOFTWARE_DATA_DIR path] withIntermediateDirectories:YES attributes:attributes error:&err];
		if (err) {
			LogError(@"%@",[err description]);
		}
	}
	if ([fm fileExistsAtPath:[[SOFTWARE_DATA_DIR URLByAppendingPathComponent:@"sw"] path]] == NO) {
		NSError *err = nil;
		NSDictionary *attributes = [NSDictionary dictionaryWithObject:[NSNumber numberWithShort:0777] forKey:NSFilePosixPermissions];
		[fm createDirectoryAtPath:[[SOFTWARE_DATA_DIR URLByAppendingPathComponent:@"sw"] path] withIntermediateDirectories:YES attributes:attributes error:&err];
		if (err) {
			LogError(@"%@",[err description]);
		}
		[[SOFTWARE_DATA_DIR URLByAppendingPathComponent:@"sw"] setResourceValue:[NSNumber numberWithBool:YES] forKey:NSURLIsHiddenKey error:NULL];
	}
}

- (void)readSystemApps
{
	if (![fm fileExistsAtPath:@"/private/tmp/sp_temp.plist"]) {
		NSLog(@"Need to add collection here...");
		return;
	}
	
	[self setSP_APPS:[NSArray arrayWithContentsOfFile:@"/tmp/sp_app.plist"]];
}

- (BOOL)isAppInstalledOnSystem:(NSString *)appPath
{
	if ([fm fileExistsAtPath:appPath]) {
		LogDebug(@"%@, was found.",appPath);
		return YES;
	} else {
		LogDebug(@"%@, was not found.",appPath);
	}
	
	return NO;
}

// Will want a method to show a update needed if the app is OLD

#pragma mark - HUD Views

#pragma mark MBProgressHUDDelegate methods

- (void)hudWasHidden:(MBProgressHUD *)hud
{
	// Remove HUD from screen when the HUD was hidded
	[HUD removeFromSuperview];
	HUD = nil;
}

#pragma mark - MPHelperProgress protocol

- (void)postStatus:(NSString *)status type:(MPPostDataType)type
{
	
}

#pragma mark - Web URL Info

- (void)showSoftwareInfoURLWithTitle:(NSString *)windowTitle url:(NSString *)url;
{
	// Create webView if it doesn't exist, using shared process pool
	if (!self.webView) {
		NSRect frame = NSMakeRect(0, 0, 800, 600); // Default frame, will be resized
		self.webView = [[WKWebView alloc] initWithFrame:frame configuration:_sharedWebViewConfiguration];
		self.webView.navigationDelegate = self;
		LogDebug(@"[SoftwareViewController] Created webView on-demand with shared process pool");
	}
	
	[_webSpinner startAnimation:nil];
	[_webView.window setTitle:windowTitle];
	[_webWindow makeKeyAndOrderFront:self];
	[NSApp activateIgnoringOtherApps:YES];
	NSURL *nsurl=[NSURL URLWithString:url];
	NSURLRequest *nsrequest=[NSURLRequest requestWithURL:nsurl];
	[self.webView setHidden:YES];
	[self.webView loadRequest:nsrequest];
}

- (void)webView:(WKWebView *)webView didCommitNavigation:(WKNavigation *)navigation
{
	//NSLog(@"didCommitNavigation");
}

- (void)webView:(WKWebView *)webView
decidePolicyForNavigationAction:(WKNavigationAction *)navigationAction decisionHandler:(void (^)(WKNavigationActionPolicy))decisionHandler
{
	if (navigationAction.navigationType == WKNavigationTypeLinkActivated)
	{
		[[NSWorkspace sharedWorkspace] openURL:[navigationAction.request URL]];
		decisionHandler(WKNavigationActionPolicyCancel);
	}
	
	decisionHandler(WKNavigationActionPolicyAllow);
}

- (void)handleCellActionButton:(NSButton *)sender {
    // Find the row for this button
    NSPoint pointInTable = [sender convertPoint:NSZeroPoint toView:self.tableView];
    NSInteger row = [self.tableView rowAtPoint:pointInTable];
    if (row == -1 || row >= self->filteredSwTasks.count) { return; }

    NSMutableDictionary *sw = self->filteredSwTasks[row];
    // Initialize install state when user taps install
    sw[@"isInstalling"] = @YES;
    sw[@"progress"] = @0;
    sw[@"statusText"] = @"Starting…";

    // Reload just this row to apply consistent UI state
    NSIndexSet *rowSet = [NSIndexSet indexSetWithIndex:row];
    NSIndexSet *colSet = [NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, self.tableView.numberOfColumns)];
    [self.tableView reloadDataForRowIndexes:rowSet columnIndexes:colSet];
}

#pragma mark - SoftwareCellViewDelegate Methods

- (void)softwareCellViewDidStartInstall:(SoftwareCellView *)cell rowData:(NSDictionary *)rowData {
    NSInteger row = [self.tableView rowForView:cell];
    if (row == -1 || row >= self->filteredSwTasks.count) { return; }
    NSMutableDictionary *sw = self->filteredSwTasks[row];
    sw[@"isInstalling"] = @YES;
    sw[@"progress"] = @0;
    sw[@"statusText"] = @"Starting…";
    
    // Store the operation type (Install or Uninstall) based on current install state
    if (cell.isAppInstalled) {
        sw[@"operationType"] = @"Uninstall";
    } else {
        sw[@"operationType"] = @"Install";
    }
    
    // Update the visible cell directly (only if it's the right cell)
    SoftwareCellView *visibleCell = (SoftwareCellView *)[self.tableView viewAtColumn:0 row:row makeIfNecessary:NO];
    if (visibleCell == cell) {
        dispatch_async(dispatch_get_main_queue(), ^{
            visibleCell.progressBar.hidden = NO;
            visibleCell.progressBar.indeterminate = YES; //was no
            //visibleCell.progressBar.minValue = 0.0;
            //visibleCell.progressBar.maxValue = 100.0;
            //visibleCell.progressBar.doubleValue = 0.0;
            
            visibleCell.swActionStatusText.hidden = NO;
            visibleCell.swActionStatusText.stringValue = @"Starting…";
        });
    }
}

- (void)softwareCellView:(SoftwareCellView *)cell didUpdateProgress:(double)progress status:(NSString *)status rowData:(NSDictionary *)rowData {
    NSInteger row = [self.tableView rowForView:cell];
    if (row == -1 || row >= self->filteredSwTasks.count) { return; }
    NSMutableDictionary *sw = self->filteredSwTasks[row];
    sw[@"isInstalling"] = @YES;
    sw[@"progress"] = @(progress);
    if (status) { sw[@"statusText"] = status; }

    // Update the visible cell directly (only if it's the right cell)
    SoftwareCellView *visibleCell = (SoftwareCellView *)[self.tableView viewAtColumn:0 row:row makeIfNecessary:NO];
    if (visibleCell == cell) {
        dispatch_async(dispatch_get_main_queue(), ^{
            visibleCell.progressBar.hidden = NO;
            visibleCell.progressBar.indeterminate = YES;
            /*
            if (progress == 0) {
                visibleCell.progressBar.indeterminate = YES;
            } else {
                visibleCell.progressBar.indeterminate = NO;
                //visibleCell.progressBar.doubleValue = progress;
            }
            */
            
            visibleCell.swActionStatusText.hidden = NO;
            visibleCell.swActionStatusText.stringValue = status ?: @"";
            /*
            NSLog(@"[NSLOG] sw = %@",sw);
            NSLog(@"[NSLOG] progress = %f",progress);
            NSLog(@"[NSLOG] status = %@",status);
             */
        });
    }
}

- (void)softwareCellViewDidFinish:(SoftwareCellView *)cell success:(BOOL)success errorMessage:(NSString *)message rowData:(NSDictionary *)rowData {
    NSInteger row = [self.tableView rowForView:cell];
    if (row == -1 || row >= self->filteredSwTasks.count) { return; }
    NSMutableDictionary *sw = self->filteredSwTasks[row];
    sw[@"isInstalling"] = @NO;
    sw[@"progress"] = @0;
    sw[@"statusText"] = success ? @"" : (message ?: @"Error");
    sw[@"operationType"] = nil; // Clear operation type

    // Update the visible cell directly (only if it's the right cell)
    SoftwareCellView *visibleCell = (SoftwareCellView *)[self.tableView viewAtColumn:0 row:row makeIfNecessary:NO];
    if (visibleCell == cell) {
        dispatch_async(dispatch_get_main_queue(), ^{
            visibleCell.progressBar.hidden = YES;
            visibleCell.progressBar.indeterminate = YES;
            visibleCell.progressBar.doubleValue = 0.0;
            
            visibleCell.swActionStatusText.hidden = YES;
            visibleCell.swActionStatusText.stringValue = sw[@"statusText"];
        });
    } else if (!visibleCell) {
        // Cell is not visible, will be configured correctly when it scrolls back
        NSIndexSet *rowSet = [NSIndexSet indexSetWithIndex:row];
        NSIndexSet *colSet = [NSIndexSet indexSetWithIndexesInRange:NSMakeRange(0, self.tableView.numberOfColumns)];
        dispatch_async(dispatch_get_main_queue(), ^{
            [self.tableView reloadDataForRowIndexes:rowSet columnIndexes:colSet];
        });
    }
}

#pragma mark - MPHelperProgress protocol (unused callbacks)

// Required by the MPHelperProgress protocol. The helper messages the exported
// object directly, so a missing method raises an unrecognized selector exception.

- (void)patchProgress:(NSString *)progressStr
{
}

- (void)postPatchInstallStatus:(NSString *)patchID type:(MPPostDataType)type
{
}

@end
