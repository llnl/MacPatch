//
//  MPHTTPRequest.m
//  MPAgent
//
//  Created by Charles Heizer on 9/15/17.
//  Copyright © 2017 LLNL. All rights reserved.
//

#import "MPHTTPRequest.h"
#import "MacPatch.h"
#import "MPWSResult.h"
#import "STHTTPRequest.h"
#import "MPDownloadManager.h"
static const void *kMPHTTPRequestStateQueueKey = &kMPHTTPRequestStateQueueKey;
#import <CommonCrypto/CommonHMAC.h>
#import <CommonCrypto/CommonDigest.h>
#import "MPCrypto.h"
#import "AgentData.h"

// /api/v6 responses carry a signature, see shared/response_signing.py on the server
static NSString *const kMPSignedAPIPrefix  = @"/api/v6/";
static NSString *const kMPServerPubKeyFile = @"/Library/Application Support/MacPatch/.keys/ServerPub.pem";

// Set once any response has verified. From then on the server's "log" mode is ignored: an attacker
// who can alter a response could otherwise add the header and switch enforcement off. Per process.
static BOOL gMPResponseVerifiedOnce = NO;


@interface MPHTTPRequest ()
{
    NSFileManager   *fm;
    MPSettings      *settings;
}

@property (nonatomic, strong) dispatch_queue_t stateQueue;
@property (nonatomic)         BOOL      allowSelfSignedCert;
@property (nonatomic, strong) NSArray   *serverArray;
@property (nonatomic)         NSInteger requestCount;
@property (nonatomic, strong) NSString  *clientKey;

@property (nonatomic, weak, readwrite) NSError *error;

@property (nonatomic, retain) NSMutableData *dataToDownload;
@property (nonatomic) float downloadSize;

@end

@implementation MPHTTPRequest
{
	struct {
		unsigned int downloadProgress:1;
	} delegateRespondsTo;
}

@synthesize delegate;
@synthesize serverArray;
@synthesize allowSelfSignedCert;
@synthesize clientKey;
@synthesize error;
@synthesize requestTimeout;
@synthesize resourceTimeout;

- (id)init
{
    self = [super init];
    if (self)
    {
        {
            dispatch_queue_t q = dispatch_queue_create("gov.llnl.mphttprequest.state", DISPATCH_QUEUE_SERIAL);
            dispatch_queue_set_specific(q, kMPHTTPRequestStateQueueKey, (void *)kMPHTTPRequestStateQueueKey, NULL);
            self.stateQueue = q;
        }
        
        fm       = [NSFileManager defaultManager];
        settings = [MPSettings sharedInstance];

        if (dispatch_get_specific(kMPHTTPRequestStateQueueKey)) {
            self.requestCount = -1;
            self.allowSelfSignedCert = NO;
        } else {
            dispatch_sync(self.stateQueue, ^{
                self.requestCount = -1;
                self.allowSelfSignedCert = NO;
            });
        }

		self.requestTimeout = 10;
		self.resourceTimeout = 60;
        
        [self populateServerArray];
        [self setClientKey:@"NA"];
    }
    
    return self;
}

- (id)initWithAgentPlist
{
    self = [super init];
    if (self)
    {
        {
            dispatch_queue_t q = dispatch_queue_create("gov.llnl.mphttprequest.state", DISPATCH_QUEUE_SERIAL);
            dispatch_queue_set_specific(q, kMPHTTPRequestStateQueueKey, (void *)kMPHTTPRequestStateQueueKey, NULL);
            self.stateQueue = q;
        }

        fm = [NSFileManager defaultManager];

        if (dispatch_get_specific(kMPHTTPRequestStateQueueKey)) {
            self.requestCount = -1;
            self.allowSelfSignedCert = NO;
        } else {
            dispatch_sync(self.stateQueue, ^{
                self.requestCount = -1;
                self.allowSelfSignedCert = NO;
            });
        }

		self.requestTimeout = 10;
		self.resourceTimeout = 60;
        
        [self populateServerArrayUsingAgentPlist];
        [self setClientKey:@"NA"];
    }
    return self;
}

- (void)setDelegate:(id )aDelegate
{
    if (dispatch_get_specific(kMPHTTPRequestStateQueueKey)) {
        if (delegate != aDelegate) {
            delegate = aDelegate;
            delegateRespondsTo.downloadProgress = [delegate respondsToSelector:@selector(downloadProgress:)];
        }
    } else {
        dispatch_sync(self.stateQueue, ^{
            if (delegate != aDelegate) {
                delegate = aDelegate;
                delegateRespondsTo.downloadProgress = [delegate respondsToSelector:@selector(downloadProgress:)];
            }
        });
    }
}

- (void)populateServerArray
{
    if (!settings.servers || settings.servers.count <= 0)
    {
        [self populateServerArrayUsingAgentPlist];
    }
    else
    {
		// [settings refresh]; // Removed per instructions

        NSArray *serversSnapshot = [settings.servers copy];
        if (dispatch_get_specific(kMPHTTPRequestStateQueueKey)) {
            self.serverArray = serversSnapshot;
            self.requestCount = -1;
        } else {
            dispatch_sync(self.stateQueue, ^{
                self.serverArray = serversSnapshot;
                self.requestCount = -1;
            });
        }
    }
}

- (void)populateServerArrayUsingAgentPlist
{
    NSMutableArray *_servers = [NSMutableArray new];
    NSDictionary *agentData = [NSDictionary dictionaryWithContentsOfFile:MP_AGENT_DEPL_PLIST];

    Server *server1 = [[Server  alloc] init];
    server1.host = agentData[@"MPServerAddress"];
    server1.port = [agentData[@"MPServerPort"] integerValue];
    server1.usessl = [agentData[@"MPServerSSL"] integerValue];
    server1.allowSelfSigned = [agentData[@"MPServerAllowSelfSigned"] integerValue];
    server1.isMaster = 1;
    server1.isProxy = 0;
    [_servers addObject:server1];
    
    if (agentData[@"MPProxyEnabled"])
    {
        if ([agentData[@"MPProxyEnabled"] integerValue] == 1)
        {
            Server *server2 = [[Server  alloc] init];
            server2.host = agentData[@"MPProxyServerAddress"];
            server2.port = [agentData[@"MPProxyServerPort"] integerValue];
            server2.usessl = [agentData[@"MPServerSSL"] integerValue];
            server2.allowSelfSigned = [agentData[@"MPServerAllowSelfSigned"] integerValue];
            server2.isMaster = 0;
            server2.isProxy = 1;
            [_servers addObject:server2];
        }
    }
    
    // Sort the array so that:
    // - Regular servers (isMaster = 0, isProxy = 0) come first
    // - Master server (isMaster = 1) comes second to last
    // - Proxy server (isProxy = 1) comes last
    [_servers sortUsingComparator:^NSComparisonResult(Server *obj1, Server *obj2) {
        // Calculate sort priority for each server
        // Priority: 0 = regular, 1 = master, 2 = proxy
        NSInteger priority1 = obj1.isProxy ? 2 : (obj1.isMaster ? 1 : 0);
        NSInteger priority2 = obj2.isProxy ? 2 : (obj2.isMaster ? 1 : 0);
        
        if (priority1 < priority2) {
            return NSOrderedAscending;
        } else if (priority1 > priority2) {
            return NSOrderedDescending;
        } else {
            return NSOrderedSame;
        }
    }];
    
    if (dispatch_get_specific(kMPHTTPRequestStateQueueKey)) {
        self.serverArray = _servers;
        self.requestCount = -1;
    } else {
        dispatch_sync(self.stateQueue, ^{
            self.serverArray = _servers;
            self.requestCount = -1;
        });
    }
}

- (NSString *)createTempDownloadDir:(NSString *)urlPath
{
    NSString *tempFilePath;
    NSString *appName = [[NSProcessInfo processInfo] processName];
    NSString *tempDirectoryTemplate = [NSTemporaryDirectory() stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.XXXXXX",appName]];
    
    const char *tempDirectoryTemplateCString = [tempDirectoryTemplate fileSystemRepresentation];
    char *tempDirectoryNameCString = (char *)malloc(strlen(tempDirectoryTemplateCString) + 1);
    strcpy(tempDirectoryNameCString, tempDirectoryTemplateCString);
    char *result = mkdtemp(tempDirectoryNameCString);
    if (!result)
    {
        free(tempDirectoryNameCString);
        // handle directory creation failure
        LogError(@"[MPHTTPRequest] Error, trying to create tmp directory.");
        return [@"/private/tmp" stringByAppendingPathComponent:appName];
    }
    
    NSString *tempDirectoryPath = [fm stringWithFileSystemRepresentation:tempDirectoryNameCString length:strlen(result)];
    free(tempDirectoryNameCString);
    
    tempFilePath = [tempDirectoryPath stringByAppendingPathComponent:[urlPath lastPathComponent]];
    return tempFilePath;
}

#pragma mark - Public ASyncronus Methdos

- (void)runASyncGET:(NSString *)urlPath completion:(void (^)(MPWSResult *result, NSError *error))completion
{
    __block NSInteger index = -1;
    __block NSArray *servers = nil;
    if (dispatch_get_specific(kMPHTTPRequestStateQueueKey)) {
        if (self.requestCount == -1) {
            self.requestCount = 0;
        } else {
            self.requestCount++;
        }
        index = self.requestCount;
        servers = [self.serverArray copy];
    } else {
        dispatch_sync(self.stateQueue, ^{
            if (self.requestCount == -1) {
                self.requestCount = 0;
            } else {
                self.requestCount++;
            }
            index = self.requestCount;
            servers = [self.serverArray copy];
        });
    }
    if (index < 0 || index >= (NSInteger)servers.count) {
        NSDictionary *userInfo = @{NSLocalizedDescriptionKey: @"Error, could not complete request, failed all servers."};
        NSError *err = [NSError errorWithDomain:@"gov.llnl.mphttprequest" code:1001 userInfo:userInfo];
        completion(nil, err);
        return;
    }
    
    Server *server = [servers objectAtIndex:index];
    
    __block BOOL allowSelfSigned = NO;
    if (dispatch_get_specific(kMPHTTPRequestStateQueueKey)) {
        self.allowSelfSignedCert = (server.allowSelfSigned == 1);
        allowSelfSigned = self.allowSelfSignedCert;
    } else {
        dispatch_sync(self.stateQueue, ^{
            self.allowSelfSignedCert = (server.allowSelfSigned == 1);
            allowSelfSigned = self.allowSelfSignedCert;
        });
    }
    
    NSString *url = [NSString stringWithFormat:@"%@://%@:%d%@",server.usessl ? @"https":@"http", server.host, (int)server.port, urlPath];
    LogDebug(@"[runASyncGET]URL: %@",url);
    
    __block STHTTPRequest *r = [STHTTPRequest requestWithURLString:url];
    r.allowSelfSignedCert = allowSelfSigned;
    
    NSString *ts = [self generateTimeStampForSignature];
    NSString *sg = [self signWSRequest:urlPath timeStamp:ts key:[self readClientKey]];
    [r setHeaderWithName:@"X-API-TS" value:ts];
    [r setHeaderWithName:@"X-API-Signature" value:sg];
    [r setHeaderWithName:@"X-Agent-ID" value:@"MacPatch"];
	[r setHeaderWithName:@"X-Agent-VER" value:settings.clientVer];
    [r setHeaderWithName:@"User-Agent" value:[NSString stringWithFormat:@"MacPatch/%@ (%@)", settings.clientVer, [[NSProcessInfo processInfo] processName]]];
    
    NSDictionary *signingHeaders = [self signingHeadersForPath:urlPath];
    [signingHeaders enumerateKeysAndObjectsUsingBlock:^(NSString *k, NSString *v, BOOL *stop) { [r setHeaderWithName:k value:v]; }];
    NSString *requestNonce = signingHeaders[@"X-MP-Nonce"];
    NSURL *requestURL = [NSURL URLWithString:url];
    
    __weak STHTTPRequest *wr = r;
    __block __typeof(self) weakSelf = self;
    
    r.completionDataBlock = ^(NSDictionary *headers, NSData *data)
    {
        __strong STHTTPRequest *sr = wr;
        if(sr == nil) return;
        
        if (sr.responseStatus >= 200 && sr.responseStatus <= 299 &&
            [weakSelf responseIsAcceptable:sr.responseStatus headers:headers body:data method:@"GET" url:requestURL nonce:requestNonce]) {
            completion([[MPWSResult alloc] initWithJSONData:data], nil);
        } else {
            [weakSelf runASyncGET:urlPath completion:(void (^)(MPWSResult *result, NSError *error))completion];
        }
    };
    // Error block
    r.errorBlock = ^(NSError *error)
    {
        [weakSelf runASyncGET:urlPath completion:(void (^)(MPWSResult *result, NSError *error))completion];
    };
    
    [r startAsynchronous];
}

- (void)runASyncPOST:(NSString *)urlPath body:(NSDictionary *)body completion:(void (^)(MPWSResult *result, NSError *error))completion
{
    __block NSInteger index = -1;
    __block NSArray *servers = nil;
    if (dispatch_get_specific(kMPHTTPRequestStateQueueKey)) {
        if (self.requestCount == -1) {
            self.requestCount = 0;
        } else {
            self.requestCount++;
        }
        index = self.requestCount;
        servers = [self.serverArray copy];
    } else {
        dispatch_sync(self.stateQueue, ^{
            if (self.requestCount == -1) {
                self.requestCount = 0;
            } else {
                self.requestCount++;
            }
            index = self.requestCount;
            servers = [self.serverArray copy];
        });
    }
    if (index < 0 || index >= (NSInteger)servers.count) {
        NSDictionary *userInfo = @{NSLocalizedDescriptionKey: @"Error, could not complete request, failed all servers."};
        NSError *err = [NSError errorWithDomain:@"gov.llnl.mphttprequest" code:1001 userInfo:userInfo];
        completion(nil, err);
        return;
    }
    
    Server *server = [servers objectAtIndex:index];
    
    __block BOOL allowSelfSigned = NO;
    if (dispatch_get_specific(kMPHTTPRequestStateQueueKey)) {
        self.allowSelfSignedCert = (server.allowSelfSigned == 1);
        allowSelfSigned = self.allowSelfSignedCert;
    } else {
        dispatch_sync(self.stateQueue, ^{
            self.allowSelfSignedCert = (server.allowSelfSigned == 1);
            allowSelfSigned = self.allowSelfSignedCert;
        });
    }
    
    NSString *url = [NSString stringWithFormat:@"%@://%@:%d%@",server.usessl ? @"https":@"http", server.host, (int)server.port, urlPath];
    LogDebug(@"[runASyncPOST]URL: %@",url);
    
    __block STHTTPRequest *r = [STHTTPRequest requestWithURLString:url];
    r.allowSelfSignedCert = allowSelfSigned;
    r.HTTPMethod = @"POST";
    [r setHeaderWithName:@"content-type" value:@"application/json; charset=utf-8"];
    [r setHeaderWithName:@"Accept" value:@"application/json"];
    [r setHeaderWithName:@"X-Agent-ID" value:@"MacPatch"];
	[r setHeaderWithName:@"X-Agent-VER" value:settings.clientVer];
    [r setHeaderWithName:@"User-Agent" value:[NSString stringWithFormat:@"MacPatch/%@ (%@)", settings.clientVer, [[NSProcessInfo processInfo] processName]]];
    
    NSError *jerror = nil;
    // Convert body to JSON Data
    NSData  *jsonData = [NSJSONSerialization dataWithJSONObject:body options:0 error:&jerror];
    if (!jerror) {
        r.rawPOSTData = jsonData;
    }
    
    NSString *bodyDataStr = [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding];
    NSString *ts = [self generateTimeStampForSignature];
    NSString *sg = [self signWSRequest:bodyDataStr timeStamp:ts key:[self readClientKey]];
    [r setHeaderWithName:@"X-API-TS" value:ts];
    [r setHeaderWithName:@"X-API-Signature" value:sg];
    
    NSDictionary *signingHeaders = [self signingHeadersForPath:urlPath];
    [signingHeaders enumerateKeysAndObjectsUsingBlock:^(NSString *k, NSString *v, BOOL *stop) { [r setHeaderWithName:k value:v]; }];
    NSString *requestNonce = signingHeaders[@"X-MP-Nonce"];
    NSURL *requestURL = [NSURL URLWithString:url];
    
    __weak STHTTPRequest *wr = r;
    __block __typeof(self) weakSelf = self;
    
    r.completionDataBlock = ^(NSDictionary *headers, NSData *data)
    {
        __strong STHTTPRequest *sr = wr;
        if(sr == nil) return;
        
        if (sr.responseStatus >= 200 && sr.responseStatus <= 299 &&
            [weakSelf responseIsAcceptable:sr.responseStatus headers:headers body:data method:@"POST" url:requestURL nonce:requestNonce]) {
            completion([[MPWSResult alloc] initWithJSONData:data], nil);
        } else {
            [weakSelf runASyncPOST:urlPath body:body completion:(void (^)(MPWSResult *result, NSError *error))completion];
        }
    };
    // Error block
    r.errorBlock = ^(NSError *error)
    {
        [weakSelf runASyncPOST:urlPath body:body completion:(void (^)(MPWSResult *result, NSError *error))completion];
    };
    
    [r startAsynchronous];
}

#pragma mark - Public Syncronus Methdos
- (MPWSResult *)runSyncGET:(NSString *)urlPath
{
    return [self runSyncGET:urlPath body:nil];
}

- (MPWSResult *)runSyncGET:(NSString *)urlPath body:(NSDictionary *)body
{
    MPWSResult *wsResult = nil;
    NSString *url;

    __block NSArray *servers = nil;
    if (dispatch_get_specific(kMPHTTPRequestStateQueueKey)) {
        servers = [self.serverArray copy];
    } else {
        dispatch_sync(self.stateQueue, ^{
            servers = [self.serverArray copy];
        });
    }
    
    for (Server *server in servers)
    {
        // Set allowSelfSignedCert based on server configuration
        BOOL allowSelfSigned = (server.allowSelfSigned == 1);
        if (dispatch_get_specific(kMPHTTPRequestStateQueueKey)) {
            self.allowSelfSignedCert = allowSelfSigned;
        } else {
            dispatch_sync(self.stateQueue, ^{
                self.allowSelfSignedCert = allowSelfSigned;
            });
        }

        url = [NSString stringWithFormat:@"%@://%@:%d%@",server.usessl ? @"https":@"http", server.host, (int)server.port, urlPath];
        LogInfo(@"URL: %@",url);
        wsResult = [self syncronusGETWithURL:url body:body];
		if ((int)wsResult.statusCode >= 200 && (int)wsResult.statusCode <= 210) {
            //LogDebug(@"WSResult: %@",wsResult.toDictionary);
            break;
        }
    }
    
    return wsResult;
}

- (MPWSResult *)runSyncPOST:(NSString *)urlPath body:(NSDictionary *)body
{
    MPWSResult *wsResult = nil;
    NSString *url;

    __block NSArray *servers = nil;
    if (dispatch_get_specific(kMPHTTPRequestStateQueueKey)) {
        servers = [self.serverArray copy];
    } else {
        dispatch_sync(self.stateQueue, ^{
            servers = [self.serverArray copy];
        });
    }
    
    for (Server *server in servers)
    {
        // Set allowSelfSignedCert based on server configuration
        BOOL allowSelfSigned = (server.allowSelfSigned == 1);
        if (dispatch_get_specific(kMPHTTPRequestStateQueueKey)) {
            self.allowSelfSignedCert = allowSelfSigned;
        } else {
            dispatch_sync(self.stateQueue, ^{
                self.allowSelfSignedCert = allowSelfSigned;
            });
        }

        LogDebug(@"[runSyncPOST][server]: %@",server.toDictionary);
        url = [NSString stringWithFormat:@"%@://%@:%d%@",server.usessl ? @"https":@"http", server.host, (int)server.port, urlPath];
        LogDebug(@"[runSyncPOST] URL: %@",url);
        wsResult = [self syncronusPOSTWithURL:url body:body];
		LogDebug(@"[runSyncPOST][result]: %d",(int)wsResult.statusCode);
        if ((int)wsResult.statusCode >= 200 && (int)wsResult.statusCode <= 210) {
            //LogDebug(@"WSResult: %@",wsResult.toDictionary);
            break;
        }
    }
    
    return wsResult;
}

- (NSString *)runSyncFileDownload:(NSString *)urlPath downloadDirectory:(NSString *)dlDir error:(NSError * __autoreleasing *)err
{
    return [self runSyncFileDownload:urlPath downloadDirectory:dlDir fromCloudServer:FALSE error:err];
}


- (NSString *)runSyncFileDownload:(NSString *)urlPath downloadDirectory:(NSString *)dlDir fromCloudServer:(BOOL)fromCloud error:(NSError * __autoreleasing *)err
{
	int srvErrs = 0;
	NSError *dlerror = nil;
	NSString *url;
	NSString *dlFilePath = [dlDir stringByAppendingPathComponent:[urlPath lastPathComponent]];
	NSString *res;
    
    if (fromCloud) {
        LogDebug(@"[runSyncFileDownload][fromCloud] dlFilePath: %@",dlFilePath);
        LogInfo(@"[runSyncFileDownload][fromCloud] URL: %@",urlPath);
        dlerror = nil;
        // Set allowSelfSignedCert to NO for cloud downloads
        if (dispatch_get_specific(kMPHTTPRequestStateQueueKey)) {
            self.allowSelfSignedCert = NO;
        } else {
            dispatch_sync(self.stateQueue, ^{
                self.allowSelfSignedCert = NO;
            });
        }
        res = [self runSyncFileDownloadFromServer:urlPath downloadDirectory:dlDir error:&dlerror];
        LogDebug(@"[runSyncFileDownloadFromServer] result: %@",res);
        if (dlerror) {
            LogError(@"[MPHTTPRequest] %@",dlerror.localizedDescription);
            srvErrs++;
        }
    } else {
        __block NSArray *servers = nil;
        if (dispatch_get_specific(kMPHTTPRequestStateQueueKey)) {
            servers = [self.serverArray copy];
        } else {
            dispatch_sync(self.stateQueue, ^{
                servers = [self.serverArray copy];
            });
        }

        for (Server *s in servers)
        {
            BOOL allowSelfSigned = (s.allowSelfSigned == 1);
            // Set allowSelfSignedCert on the state queue for thread safety
            if (dispatch_get_specific(kMPHTTPRequestStateQueueKey)) {
                self.allowSelfSignedCert = allowSelfSigned;
            } else {
                dispatch_sync(self.stateQueue, ^{
                    self.allowSelfSignedCert = allowSelfSigned;
                });
            }
            
            url = [NSString stringWithFormat:@"%@://%@:%d%@",s.usessl ? @"https":@"http", s.host, (int)s.port, urlPath];
            LogInfo(@"URL: %@",url);
            dlerror = nil;
            res = [self runSyncFileDownloadFromServer:url downloadDirectory:dlDir error:&dlerror];
            LogDebug(@"[runSyncFileDownloadFromServer] result: %@",res);
            if (dlerror) {
                LogError(@"[MPHTTPRequest] %@",dlerror.localizedDescription);
                srvErrs++;
                continue;
            } else {
                srvErrs = 0;
                break;
            }
        }
    }

	if (srvErrs > 0) {
		dlFilePath = @"ERR";
		NSDictionary *userInfo = @{NSLocalizedDescriptionKey: @"Error, could not download file, failed all servers."};
		NSError *sError = [NSError errorWithDomain:@"gov.llnl.mphttprequest" code:1001 userInfo:userInfo];
		if (err != NULL) *err = sError;
	}
	return dlFilePath;
}

- (NSString *)runSyncFileDownloadFromServer:(NSString *)urlPath downloadDirectory:(NSString *)dlDir error:(NSError * __autoreleasing *)err
{
	// Create Download Directory if it does not exist
	if (![fm fileExistsAtPath:dlDir]) {
		[fm createDirectoryAtPath:dlDir withIntermediateDirectories:YES attributes:NULL error:NULL];
	}
	
	// Set File name and File path
	__block NSString *flName = [urlPath lastPathComponent];
	__block NSString *flPath = [dlDir stringByAppendingPathComponent:flName];
	
	// If downloaded file exists, remove it first
	if ([fm fileExistsAtPath:flPath]) {
		[fm removeItemAtPath:flPath error:NULL];
	}
	
	// Safely get allowSelfSignedCert value
	__block BOOL allowSelfSigned = NO;
	if (dispatch_get_specific(kMPHTTPRequestStateQueueKey)) {
		allowSelfSigned = self.allowSelfSignedCert;
	} else {
		dispatch_sync(self.stateQueue, ^{
			allowSelfSigned = self.allowSelfSignedCert;
		});
	}
	
	__block NSString *curPercent = @"";
	__block NSString *dlFile = @"ERR";
	dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
	MPDownloadManager *dm = [MPDownloadManager sharedManager];
    dm.allowSelfSignedCert = allowSelfSigned;
	dm.downloadUrl = urlPath;
	dm.downloadDestination = dlDir;
	
	dm.progressHandler = ^(double progressPercent, double sizeDownloaded, double sizeComplete)
	{
		dispatch_async(dispatch_get_main_queue(), ^{
			NSString *progStr = [NSString stringWithFormat:@"%i\uFF05 Downloaded",(int)progressPercent];
			if ((int)progressPercent % 5 == 0) {
				if (![curPercent isEqualToString:[NSString stringWithFormat:@"%i",(int)progressPercent]]) {
					LogInfo(@"%@",progStr);
					curPercent = [NSString stringWithFormat:@"%i",(int)progressPercent];
				}
			}
			[self->delegate downloadProgress:progStr];
		});
	};
	dm.completionHandler = ^(int httpStatusCode, NSURL *downloadedFile, NSError *downloadError)
	{
		if (downloadError)
		{
			LogError(@"[MPHTTPRequest] Error %d. File download error %@", httpStatusCode, downloadError.localizedDescription);
			if (err != NULL) *err = downloadError;
			dispatch_semaphore_signal(semaphore);
		}
		else
		{
			LogInfo(@"dm.completionHandler[httpStatusCode]: %d",httpStatusCode);
			if (httpStatusCode >= 200 && httpStatusCode <= 304) {
				dlFile = [downloadedFile path];
			} else {
				NSString *errStr = [NSString stringWithFormat:@"Error, status code %d",httpStatusCode];
				if (err != NULL) *err = [NSError errorWithDomain:@"gov.llnl.mphttprequest" code:1001 userInfo:@{NSLocalizedDescriptionKey:errStr}];
			}
		}
		dispatch_semaphore_signal(semaphore);
	};
	
	[dm beginDownload];
	dispatch_semaphore_wait(semaphore, DISPATCH_TIME_FOREVER);
	
	return dlFile;
}

- (NSString *)runSyncFileDownloadAltOrig:(NSString *)urlPath downloadDirectory:(NSString *)dlDir error:(NSError * __autoreleasing *)err
{
	LogInfo(@"[runSyncFileDownloadAlt][urlPath], %@", urlPath);
	[self postStatusToDelegate:@"Configuring download for %@",urlPath.lastPathComponent];
	// Create Download Directory if it does not exist
	if (![fm fileExistsAtPath:dlDir]) {
		[fm createDirectoryAtPath:dlDir withIntermediateDirectories:YES attributes:NULL error:NULL];
	}
	
	// Set File name and File path
	__block NSString *flName = [urlPath lastPathComponent];
	__block NSString *flPath = [dlDir stringByAppendingPathComponent:flName];
	
	// If downloaded file exists, remove it first
	if ([fm fileExistsAtPath:flPath]) {
		[fm removeItemAtPath:flPath error:NULL];
	}
	
	// requestCount is the server index of the servers array
	// this gets incremented on failed attempts
	__block NSInteger index = -1;
	__block NSArray *servers = nil;
	if (dispatch_get_specific(kMPHTTPRequestStateQueueKey)) {
		if (self.requestCount == -1) {
			self.requestCount = 0;
		} else {
			self.requestCount++;
		}
		index = self.requestCount;
		servers = [self.serverArray copy];
	} else {
		dispatch_sync(self.stateQueue, ^{
			if (self.requestCount == -1) {
				self.requestCount = 0;
			} else {
				self.requestCount++;
			}
			index = self.requestCount;
			servers = [self.serverArray copy];
		});
	}

	if (index >= (NSInteger)servers.count)
	{
		NSDictionary *userInfo = @{NSLocalizedDescriptionKey: @"Error, could not download file, failed all servers."};
		NSError *srverr = [NSError errorWithDomain:@"gov.llnl.mphttprequest" code:1001 userInfo:userInfo];
		if (err != NULL) *err = srverr;
		return nil;
	}

	Server *server = [servers objectAtIndex:index];
	BOOL allowSelfSigned = (server.allowSelfSigned == 1);

	NSString *url = [NSString stringWithFormat:@"%@://%@:%d%@",server.usessl ? @"https":@"http", server.host, (int)server.port, urlPath];
	LogInfo(@"URL: %@",url);
	
	__block NSString *dlFile = @"ERR";
	__block BOOL didFail = NO;
	dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
	MPDownloadManager *dm = [MPDownloadManager sharedManager];
    dm.allowSelfSignedCert = allowSelfSigned;
	dm.downloadUrl = url;
	dm.downloadDestination = dlDir;
	
	dm.progressHandler = ^(double progressPercent, double sizeDownloaded, double sizeComplete)
	{
		dispatch_async(dispatch_get_main_queue(), ^{
			NSString *progStr = [NSString stringWithFormat:@"%i\uFF05 Downloaded",(int)progressPercent];
			if ((int)progressPercent % 5 == 0) LogInfo(@"%@",progStr);
			[self->delegate downloadProgress:progStr];
		});
	};
	dm.completionHandler = ^(int httpStatusCode, NSURL *downloadedFile, NSError *downloadError)
	{
		if (downloadError)
		{
			LogError(@"[MPHTTPRequest] Error %d. File download error %@", httpStatusCode, downloadError.localizedDescription);
			didFail = YES;
			dispatch_semaphore_signal(semaphore);
		}
		else
		{
			LogInfo(@"dm.completionHandler[httpStatusCode]: %d",httpStatusCode);
			if (httpStatusCode >= 200 && httpStatusCode <= 304) {
				didFail = NO;
				dlFile = [downloadedFile path];
			} else {
				didFail = YES;
			}
		}
		dispatch_semaphore_signal(semaphore);
	};
	
	[dm beginDownload];
	dispatch_semaphore_wait(semaphore, DISPATCH_TIME_FOREVER);
	if (didFail) {
		[self runSyncFileDownloadAltOrig:urlPath downloadDirectory:dlDir error:err];
	}

	return dlFile;
}

// Used to get small images from MP servers
- (NSData *)dataForURLPath:(NSString *)aURLPath
{
	NSData *result = nil;
	NSString *url;
    
	__block NSArray *servers = nil;
    if (dispatch_get_specific(kMPHTTPRequestStateQueueKey)) {
        servers = [self.serverArray copy];
    } else {
        dispatch_sync(self.stateQueue, ^{
            servers = [self.serverArray copy];
        });
    }
    
	for (Server *server in servers)
	{
		url = [NSString stringWithFormat:@"%@://%@:%d%@",server.usessl ? @"https":@"http", server.host, (int)server.port, aURLPath];
		LogInfo(@"URL: %@",url);
		//
		NSError *dataErr = nil;
		result = [NSData dataWithContentsOfURL:[NSURL URLWithString:url] options:NSDataReadingMappedIfSafe error:&dataErr];
		if (!dataErr) {
			break;
		} else {
			LogError(@"[MPHTTPRequest][dataForURLPath] Err\n%@",dataErr.localizedDescription);
		}
	}
	
	return result;
}

- (NSInteger)runSyncRequestWithMethod:(NSString *)method
                              urlPath:(NSString *)urlPath
                                 body:(NSData *)body
                              headers:(NSDictionary<NSString *, NSString *> *)headers
                           signedData:(NSString *)signedData
                      responseHeaders:(NSDictionary **)responseHeaders
                         responseData:(NSData **)responseData
{
    __block NSArray *servers = nil;
    if (dispatch_get_specific(kMPHTTPRequestStateQueueKey)) {
        servers = [self.serverArray copy];
    } else {
        dispatch_sync(self.stateQueue, ^{
            servers = [self.serverArray copy];
        });
    }

    NSInteger status = 9999;
    if (responseHeaders) *responseHeaders = nil;
    if (responseData) *responseData = nil;

    for (Server *server in servers)
    {
        BOOL allowSelfSigned = (server.allowSelfSigned == 1);
        if (dispatch_get_specific(kMPHTTPRequestStateQueueKey)) {
            self.allowSelfSignedCert = allowSelfSigned;
        } else {
            dispatch_sync(self.stateQueue, ^{
                self.allowSelfSignedCert = allowSelfSigned;
            });
        }

        NSString *urlStr = [NSString stringWithFormat:@"%@://%@:%d%@", server.usessl ? @"https":@"http", server.host, (int)server.port, urlPath];
        NSURL *url = [NSURL URLWithString:urlStr];
        if (!url) {
            LogError(@"[MPHTTPRequest][runSyncRequest] Invalid URL: %@", urlStr);
            continue;
        }

        NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
        request.HTTPMethod = method;
        [request setValue:@"MacPatch" forHTTPHeaderField:@"X-Agent-ID"];
        [request setValue:settings.clientVer forHTTPHeaderField:@"X-Agent-VER"];
        if (body) [request setHTTPBody:body];
        [headers enumerateKeysAndObjectsUsingBlock:^(NSString *k, NSString *v, BOOL *stop) {
            [request setValue:v forHTTPHeaderField:k];
        }];

        NSString *ts = [NSString stringWithFormat:@"%lld", (long long)[[NSDate date] timeIntervalSince1970]];
        NSString *sg = [self signWSRequest:(signedData ? signedData : [url path]) timeStamp:ts key:[self readClientKey]];
        [request setValue:ts forHTTPHeaderField:@"X-API-TS"];
        [request setValue:sg forHTTPHeaderField:@"X-API-Signature"];

        NSDictionary *signingHeaders = [self signingHeadersForPath:urlPath];
        [signingHeaders enumerateKeysAndObjectsUsingBlock:^(NSString *k, NSString *v, BOOL *stop) { [request setValue:v forHTTPHeaderField:k]; }];
        NSString *requestNonce = signingHeaders[@"X-MP-Nonce"];

        NSURLSessionConfiguration *sessionConfig = [NSURLSessionConfiguration defaultSessionConfiguration];
        sessionConfig.allowsCellularAccess = YES;
        sessionConfig.timeoutIntervalForRequest = self.requestTimeout;
        sessionConfig.timeoutIntervalForResource = self.resourceTimeout;
        sessionConfig.HTTPMaximumConnectionsPerHost = 1;
        // A signed response is checked as the server sent it, the URL cache would swap a 304 for the cached 200 and its body.
        sessionConfig.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
        sessionConfig.URLCache = nil;
        NSURLSession *session = [NSURLSession sessionWithConfiguration:sessionConfig delegate:self delegateQueue:nil];

        dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
        __block NSInteger code = 9999;
        __block NSDictionary *respHeaders = nil;
        __block NSData *respData = nil;
        NSURLSessionDataTask *task = [session dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *err) {
            if (!err) {
                NSHTTPURLResponse *http = (NSHTTPURLResponse *)response;
                code = http.statusCode;
                respHeaders = http.allHeaderFields;
                respData = data;
            } else {
                LogError(@"[MPHTTPRequest] %@", err.localizedDescription);
            }
            dispatch_semaphore_signal(semaphore);
        }];
        [task resume];
        dispatch_semaphore_wait(semaphore, DISPATCH_TIME_FOREVER);
        [session finishTasksAndInvalidate];

        // A response that does not verify is a failed server, the next one is tried
        if (code != 9999 && ![self responseIsAcceptable:code headers:respHeaders body:respData method:method url:url nonce:requestNonce]) {
            code = 9999;
            respHeaders = nil;
            respData = nil;
        }

        status = code;
        if (responseHeaders) *responseHeaders = respHeaders;
        if (responseData) *responseData = respData;
        if ((status >= 200 && status <= 210) || status == 304) break;
    }

    return status;
}

#pragma mark - Private Methdos
- (MPWSResult *)syncronusGETWithURL:(NSString *)aURL body:(NSDictionary *)body
{
    __block MPWSResult *res = nil;
    
    // Result
    __block NSInteger statusCode = 9999;
    NSError *_error = nil;
    
    // Convert body to JSON Data
    NSData  *jsonData;
    if (body) {
        jsonData = [NSJSONSerialization dataWithJSONObject:body options:0 error:&_error];
        if (_error) {
            LogError(@"[MPHTTPRequest] %@",_error.localizedDescription);
            error = _error;
            return res;
        }
    }
    
    // Create URLRequest
    NSURL *url = [NSURL URLWithString:aURL];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.HTTPMethod = @"GET";
    [request setValue:@"MacPatch" forHTTPHeaderField:@"X-Agent-ID"];
	[request setValue:settings.clientVer forHTTPHeaderField:@"X-Agent-VER"];
    
    NSString *sg;
    NSString *ts = [self generateTimeStampForSignature];
    
    // If Get Request with out a body pass nil for the dictionary
    if (body != nil) {
        [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        [request setValue:@"application/json" forHTTPHeaderField:@"Accept"];
        [request setHTTPBody:jsonData];
        
        NSString *bodyDataStr = [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding];
        sg = [self signWSRequest:bodyDataStr timeStamp:ts key:[self readClientKey]];
    } else {
        sg = [self signWSRequest:[url path] timeStamp:ts key:[self readClientKey]];
    }
    
    [request setValue:[self generateTimeStampForSignature] forHTTPHeaderField:@"X-API-TS"];
    [request setValue:sg forHTTPHeaderField:@"X-API-Signature"];
    
    NSDictionary *signingHeaders = [self signingHeadersForPath:[url path]];
    [signingHeaders enumerateKeysAndObjectsUsingBlock:^(NSString *k, NSString *v, BOOL *stop) { [request setValue:v forHTTPHeaderField:k]; }];
    NSString *requestNonce = signingHeaders[@"X-MP-Nonce"];
    
    // Create session for request
    NSURLSessionConfiguration *sessionConfig = [NSURLSessionConfiguration defaultSessionConfiguration];
    sessionConfig.allowsCellularAccess = YES;
    sessionConfig.timeoutIntervalForRequest = self.requestTimeout;
    sessionConfig.timeoutIntervalForResource = self.resourceTimeout;
    sessionConfig.HTTPMaximumConnectionsPerHost = 1;
    // A signed response is checked as the server sent it, the URL cache would swap a 304 for the cached 200 and its body.
    sessionConfig.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    sessionConfig.URLCache = nil;
    
    __block NSError *sesErr = nil;
    __block NSURLSession *session = [NSURLSession sessionWithConfiguration:sessionConfig delegate:self delegateQueue:nil];
    
    // Create semaphore, to wait for block to end
    dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
    
    // Make Request Task
    NSURLSessionDataTask *task = [session dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *_error)
	{
		if (!_error)
		{
			NSHTTPURLResponse *httpResponse = (NSHTTPURLResponse *)response;
			statusCode = httpResponse.statusCode;
			if ([self responseIsAcceptable:statusCode headers:httpResponse.allHeaderFields body:data method:@"GET" url:url nonce:requestNonce]) {
				res = [[MPWSResult alloc] initWithJSONData:data];
				res.statusCode = statusCode;
			} else {
				res = nil;
			}
		}
		else
		{
			LogError(@"[MPHTTPRequest] %@", _error.localizedDescription);
			sesErr = _error;
		}

		dispatch_semaphore_signal(semaphore);
	}];
    // Run Task
    [task resume];
    
    // Wait for semaphore signal
    dispatch_semaphore_wait(semaphore, DISPATCH_TIME_FOREVER);
    
    // Invalidate session to prevent memory leak
    [session finishTasksAndInvalidate];
    
    if (sesErr) {
        error = sesErr;
    }
    
    return res;
}

- (MPWSResult *)syncronusPOSTWithURL:(NSString *)aURL body:(NSDictionary *)body
{
    __block MPWSResult *res = nil;
    
    // Result
    __block NSInteger statusCode = 9999;
    NSError *jerror = nil;
    NSData  *jsonData;
    
    // Create URLRequest
    NSURL *url = [NSURL URLWithString:aURL];
	LogDebug(@"Post data to URL: %@",aURL);
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.HTTPMethod = @"POST";
    [request setValue:@"MacPatch" forHTTPHeaderField:@"X-Agent-ID"];
	[request setValue:settings.clientVer forHTTPHeaderField:@"X-Agent-VER"];
    
    // Generate Signture
    NSString *sg;
    NSString *ts = [self generateTimeStampForSignature];
    
    // If Request with out a body pass nil for the dictionary
    if (body != nil)
    {
        // Convert body to JSON Data
        jsonData = [NSJSONSerialization dataWithJSONObject:body options:0 error:&jerror];
        [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
        [request setValue:@"application/json" forHTTPHeaderField:@"Accept"];
        if (!jerror)
        {
            [request setHTTPBody:jsonData];
            NSString *bodyDataStr = [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding];
            sg = [self signWSRequest:bodyDataStr timeStamp:ts key:[self readClientKey]];
        }
    } else {
        sg = [self signWSRequest:[url path] timeStamp:ts key:[self readClientKey]];
    }
    
    [request setValue:[self generateTimeStampForSignature] forHTTPHeaderField:@"X-API-TS"];
    [request setValue:sg forHTTPHeaderField:@"X-API-Signature"];
    
    NSDictionary *signingHeaders = [self signingHeadersForPath:[url path]];
    [signingHeaders enumerateKeysAndObjectsUsingBlock:^(NSString *k, NSString *v, BOOL *stop) { [request setValue:v forHTTPHeaderField:k]; }];
    NSString *requestNonce = signingHeaders[@"X-MP-Nonce"];
    
    // Create session for request
    NSURLSessionConfiguration *sessionConfig = [NSURLSessionConfiguration defaultSessionConfiguration];
    sessionConfig.allowsCellularAccess = YES;
    sessionConfig.timeoutIntervalForRequest = self.requestTimeout;
    sessionConfig.timeoutIntervalForResource = self.resourceTimeout;
    sessionConfig.HTTPMaximumConnectionsPerHost = 1;
    // A signed response is checked as the server sent it, the URL cache would swap a 304 for the cached 200 and its body.
    sessionConfig.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    sessionConfig.URLCache = nil;
    
    __block NSURLSession *session = [NSURLSession sessionWithConfiguration:sessionConfig
                                                                  delegate:self
                                                             delegateQueue:nil];
    // Create semaphore, to wait for block to end
    dispatch_semaphore_t semaphore = dispatch_semaphore_create(0);
    
    // Make Request Task
    NSURLSessionDataTask *task;
    task = [session dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *err)
    {
        if (!err)
        {
            NSHTTPURLResponse *httpResponse = (NSHTTPURLResponse *)response;
            statusCode = httpResponse.statusCode;
            if ([self responseIsAcceptable:statusCode headers:httpResponse.allHeaderFields body:data method:@"POST" url:url nonce:requestNonce]) {
                res = [[MPWSResult alloc] initWithJSONData:data];
                res.statusCode = statusCode;
            } else {
                res = nil;
            }
        }
        else
        {
            LogError(@"[MPHTTPRequest] %@", err.localizedDescription);
        }

        dispatch_semaphore_signal(semaphore);
    }];
    
    // Run Task
    [task resume];
    // Wait for semaphore signal
    dispatch_semaphore_wait(semaphore, DISPATCH_TIME_FOREVER);
    
    // Invalidate session to prevent memory leak
    [session finishTasksAndInvalidate];
    
    return res;
}

#pragma mark - Signed responses (/api/v6)

/// The server public key this agent trusts: the stored key, else the key shipped in the package
/// (a new agent has not registered yet, the registration code copies the file into AgentData).
- (NSString *)trustedServerPublicKey
{
    NSData *stored = [[[AgentData alloc] init] getServerPublicKey];
    if (stored.length == 0) {
        stored = [NSData dataWithContentsOfFile:kMPServerPubKeyFile];
    }
    if (stored.length == 0) {
        return nil;
    }
    return [[NSString alloc] initWithData:stored encoding:NSUTF8StringEncoding];
}

/// The extra headers a /api/v6 request needs (a fresh nonce, the hash of the key this agent holds), nil for any
/// other path, those responses are not signed. The nonce is the value of X-MP-Nonce.
- (NSDictionary<NSString *, NSString *> *)signingHeadersForPath:(NSString *)path
{
    if (![path hasPrefix:kMPSignedAPIPrefix]) {
        return nil;
    }
    NSMutableDictionary *headers = [NSMutableDictionary dictionaryWithObject:[MPCrypto newRequestNonce] forKey:@"X-MP-Nonce"];
    NSString *pem = [self trustedServerPublicKey];
    NSString *hash = pem.length ? [[[MPCrypto alloc] init] siteKeyHash:pem] : nil;
    if (hash.length) {
        headers[@"X-MP-Key-Hash"] = hash;
    }
    return headers;
}

/// YES when the response may be used. Responses to /api/v6 requests must verify, anything else passes.
/// A response that fails is logged and refused (the caller treats it like a failed server and tries the next).
/// nonce is nil for requests that are not signed.
- (BOOL)responseIsAcceptable:(NSInteger)status headers:(NSDictionary *)headers body:(NSData *)body
                      method:(NSString *)method url:(NSURL *)url nonce:(NSString *)nonce
{
    if (nonce == nil) {
        return YES;
    }

    NSString *mode = @"enforce";
    NSString *reason = nil;
    NSString *query = url.query ?: @"";
    MPResponseCheck result = [[[MPCrypto alloc] init] checkResponseHeaders:headers status:status method:method
                                                                       path:url.path query:query nonce:nonce
                                                                       body:body publicKeyPEM:[self trustedServerPublicKey]
                                                                       mode:&mode reason:&reason];
    if (result == MPResponseCheckValid) {
        @synchronized ([MPHTTPRequest class]) {
            gMPResponseVerifiedOnce = YES;
        }
        return YES;
    }

    // The server's log mode is only honoured before any response has verified, it is a rollout aid.
    // An attacker can add the header to a response they changed, so it never overrides a strict agent.
    BOOL logOnly = NO;
    if (result == MPResponseCheckInvalid) {
        NSString *stated = nil;
        for (id k in headers) {
            if ([k isKindOfClass:[NSString class]] && [(NSString *)k caseInsensitiveCompare:@"X-MP-Verify-Mode"] == NSOrderedSame) {
                stated = headers[k];
            }
        }
        @synchronized ([MPHTTPRequest class]) {
            logOnly = [stated isEqualToString:@"log"] && !gMPResponseVerifiedOnce;
        }
    }

    if (logOnly) {
        LogWarning(@"[Signature] Response for %@ %@ not verified (%@), accepted because the server is in log mode.", method, url.path, reason);
        return YES;
    }
    LogError(@"[MPHTTPRequest][Signature] Response for %@ %@ refused: %@", method, url.path, reason);
    if ([reason isEqualToString:@"The response signature does not verify."]) {
        // What the agent signed against, to compare with the server's [ResponseSigning] debug line
        unsigned char dg[CC_SHA256_DIGEST_LENGTH];
        NSData *bd = body ?: [NSData data];
        CC_SHA256(bd.bytes, (CC_LONG)bd.length, dg);
        LogError(@"[MPHTTPRequest][Signature] Agent saw status=%ld path=%@ query=%@ body_len=%lu body_sha256=%02x%02x%02x%02x%02x%02x%02x%02x.. content-encoding=%@",
                 (long)status, url.path, query, (unsigned long)bd.length,
                 dg[0], dg[1], dg[2], dg[3], dg[4], dg[5], dg[6], dg[7],
                 headers[@"Content-Encoding"] ?: @"none");
    }
    return NO;
}

- (NSString *)generateTimeStampForSignature
{
    NSDateFormatter *format = [[NSDateFormatter alloc] init];
    [format setTimeZone:[NSTimeZone timeZoneWithName:@"UTC"]];
    [format setDateFormat:@"yyyy-MM-dd HH:mm:00"];
    NSDate *now = [NSDate date];
    NSString *nsstr = [format stringFromDate:now];
    return nsstr;
}

- (NSString *)signWSRequest:(NSString *)aData timeStamp:(NSString *)aTimeStamp key:(NSString *)aKey
{
    LogDebug(@"Key for Signature: (%@)",[aKey substringFromIndex:MAX((int)[aKey length]-4, 0)]);
    LogDebug(@"Data for Signature: (%@)",aData);
    LogDebug(@"Time Stamp for Signature: (%@)",aTimeStamp);
    
    NSString *aStrToSign = [NSString stringWithFormat:@"%@-%@",aData,aTimeStamp];
    
    LogDebug(@"String to Sign: (%@)",aStrToSign);
    
    const char *cKey  = [aKey cStringUsingEncoding:NSUTF8StringEncoding];
    const char *cData = [aStrToSign cStringUsingEncoding:NSUTF8StringEncoding];
    
    if (!cData || !cKey) {
        LogError(@"[MPHTTPRequest] Data or key to sign is null.");
        return @"";
    }
    
    unsigned char cHMAC[CC_SHA256_DIGEST_LENGTH];
    CCHmac(kCCHmacAlgSHA256, cKey, strlen(cKey), cData, strlen(cData), cHMAC);
    
    // Lower case hex of the digest. [NSData description] is not a format to rely on, newer macOS prints
    // {length=32,bytes=0x...} instead of <...>.
    NSMutableString *result = [NSMutableString stringWithCapacity:sizeof(cHMAC) * 2];
    for (size_t i = 0; i < sizeof(cHMAC); i++) {
        [result appendFormat:@"%02x", cHMAC[i]];
    }
    
    LogDebug(@"Signature for request: %@",result);
    return result;
}

/// The secret this agent made at registration (AgentData, the server holds the same string). Requests are signed
/// with it. An agent that has not registered has none yet, those requests use "NA" and only reach the endpoints
/// that do not check the signature.
- (NSString *)readClientKey
{
    NSString *key = [[[AgentData alloc] init] getClientKey];
    return key.length > 0 ? key : @"NA";
}

- (NSString *)getClientKeyFromKeychain
{
	/* CEH
    NSError *err = nil;
    MPSimpleKeychain *skc = [[MPSimpleKeychain alloc] initWithKeychainFile:MP_KEYCHAIN_FILE];
    MPKeyItem *keyItem = [skc retrieveKeyItemForService:kMPClientService error:&err];
    if (err) {
        LogWarning(@"getClientKey: %@",err.localizedDescription);
        return @"NA";
    }
    return keyItem.secret;
	 */
	return @"BOB";
}

#pragma mark - NSURLSessionDelegate

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didReceiveChallenge:(NSURLAuthenticationChallenge *)challenge completionHandler:(void (^)(NSURLSessionAuthChallengeDisposition disposition, NSURLCredential *credential))completionHandler
{
    // accept self-signed SSL certificates
    SecTrustRef serverTrust = challenge.protectionSpace.serverTrust;
    SecTrustResultType result;
    SecTrustEvaluate(serverTrust, &result);
    
    if ([challenge.protectionSpace.authenticationMethod isEqualToString:NSURLAuthenticationMethodServerTrust])
    {
        NSURLCredential *credential = nil;
        
        if (result == kSecTrustResultProceed || result == kSecTrustResultUnspecified) {
            credential = [NSURLCredential credentialForTrust:challenge.protectionSpace.serverTrust];
        } else if (result == kSecTrustResultConfirm || result == kSecTrustResultRecoverableTrustFailure) {
            // Safely read allowSelfSignedCert
            __block BOOL allowSelfSigned = NO;
            if (dispatch_get_specific(kMPHTTPRequestStateQueueKey)) {
                allowSelfSigned = self.allowSelfSignedCert;
            } else {
                dispatch_sync(self.stateQueue, ^{
                    allowSelfSigned = self.allowSelfSignedCert;
                });
            }
            
            if (allowSelfSigned) {
                credential = [NSURLCredential credentialForTrust:challenge.protectionSpace.serverTrust];
            } else {
                
            }
        }
        completionHandler(NSURLSessionAuthChallengeUseCredential,credential);
    } else {
        completionHandler(NSURLSessionAuthChallengePerformDefaultHandling, nil);
    }
}

- (void)postStatusToDelegate:(NSString *)str, ...
{
	va_list va;
	va_start(va, str);
	NSString *string = [[NSString alloc] initWithFormat:str arguments:va];
	va_end(va);

	__block id localDelegate = nil;
    if (dispatch_get_specific(kMPHTTPRequestStateQueueKey)) {
        localDelegate = self->delegate;
    } else {
        dispatch_sync(self.stateQueue, ^{
            localDelegate = self->delegate;
        });
    }
	[localDelegate downloadProgress:string];
}
@end

