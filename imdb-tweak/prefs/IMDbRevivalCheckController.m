// Settings > IMDb Revival > Run check: what the install looks like on this
// device, in one page. TLSFix, the keys, IMDb's ratings endpoint, the sync
// service, the route files and the image cache. It changes nothing; every row
// is read live when the page opens or when "Run check again" is tapped.
#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <CoreFoundation/CFPreferences.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>
#include <unistd.h>

// The private Preferences.framework, declared by hand like the other pages in
// this project: the vendored headers use syntax the iOS 6 SDK's compiler setup
// rejects. Only what this page uses, with the framework's own cell values.
typedef enum {
    IMDBGroupCell = 0,
    IMDBLinkCell,
    IMDBLinkListCell,
    IMDBListItemCell,
    IMDBTitleValueCell,
    IMDBSliderCell,
    IMDBSwitchCell,
    IMDBStaticTextCell,
    IMDBEditTextCell,
    IMDBSegmentCell,
    IMDBGiantIconCell,
    IMDBGiantCell,
    IMDBSecureEditTextCell,
    IMDBButtonCell
} IMDBCellKind;

@interface PSSpecifier : NSObject
+ (id)emptyGroupSpecifier;
+ (id)preferenceSpecifierNamed:(NSString *)name target:(id)target
                           set:(SEL)set get:(SEL)get
                        detail:(Class)detail cell:(NSInteger)cell edit:(Class)edit;
- (void)setProperty:(id)value forKey:(NSString *)key;
- (id)propertyForKey:(NSString *)key;
@end

@interface PSListController : UIViewController <UITableViewDelegate, UITableViewDataSource> {
    NSMutableArray *_specifiers;
}
- (NSArray *)specifiers;
- (void)setSpecifiers:(NSMutableArray *)specifiers;
- (void)reloadSpecifiers;
@end

static NSString * const kPrefsDomain = @"com.imdbrevival.settings";
static NSString * const kTLSFix = @"/Library/MobileSubstrate/DynamicLibraries/tlsfix.dylib";
static NSString * const kRoutes = @"/Library/IMDbRevival/routes";

static NSString *gVersion = @"";
static NSString *gTLSFixStatus = @"";
static NSString *gTMDBStatus = @"";
static NSString *gGraphQLStatus = @"";
static NSString *gSyncStatus = @"";
static NSString *gRoutesStatus = @"";
static NSString *gImagesStatus = @"";
static BOOL gChecking = NO;

static id PrefValue(NSString *key) {
    CFPropertyListRef v = CFPreferencesCopyAppValue((__bridge CFStringRef)key, (__bridge CFStringRef)kPrefsDomain);
    return v ? CFBridgingRelease(v) : nil;
}

static BOOL TLSFixLoaded(void) {
    uint32_t total = _dyld_image_count();
    for (uint32_t i = 0; i < total; i++) {
        const char *name = _dyld_get_image_name(i);
        if (name && strstr(name, "tlsfix")) return YES;
    }
    return NO;
}

static NSString *CheckTLSFix(void) {
    if (TLSFixLoaded()) return @"loaded";
    if (access([kTLSFix UTF8String], R_OK) != 0) return @"missing";
    void *h = dlopen([kTLSFix UTF8String], RTLD_NOW | RTLD_GLOBAL);
    if (h || TLSFixLoaded()) return @"loaded";
    const char *e = dlerror();
    return [NSString stringWithFormat:@"failed: %s", e ? e : "dlopen"];
}

// Runs on the background queue that calls it; synchronous on purpose so one
// row cannot show a half-answer.
static NSInteger CheckHTTPS(NSString *method, NSString *url, NSData *body,
                            NSDictionary *headers, NSString *ctype) {
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    [req setTimeoutInterval:8.0];
    [req setHTTPMethod:method];
    [req setValue:@"IMDb Revival/1.9" forHTTPHeaderField:@"User-Agent"];
    [req setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    for (NSString *k in headers) [req setValue:[headers objectForKey:k] forHTTPHeaderField:k];
    if (body) {
        [req setHTTPBody:body];
        [req setValue:(ctype ? ctype : @"application/json") forHTTPHeaderField:@"Content-Type"];
    }
    NSHTTPURLResponse *resp = nil;
    NSError *err = nil;
    [NSURLConnection sendSynchronousRequest:req returningResponse:(NSURLResponse **)&resp error:&err];
    return resp ? [resp statusCode] : 0;
}

static NSString *FindAppContainer(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *uuid in [fm contentsOfDirectoryAtPath:@"/var/mobile/Applications" error:NULL]) {
        NSString *container = [NSString stringWithFormat:@"/var/mobile/Applications/%@", uuid];
        if ([fm fileExistsAtPath:[container stringByAppendingPathComponent:@"IMDb.app"]]) return container;
    }
    return nil;
}

static NSString *CheckSync(NSString *container) {
    NSString *service = PrefValue(@"SyncService");
    service = [service isKindOfClass:[NSString class]] ? [service lowercaseString] : @"none";
    if (![service length] || [service isEqualToString:@"none"]) return @"off";
    NSString *name = [service isEqualToString:@"trakt"] ? @"Trakt" : @"Simkl";
    if ([service isEqualToString:@"trakt"]) {
        id cid = PrefValue(@"TraktClientID");
        if (![cid isKindOfClass:[NSString class]] || ![cid length]) return @"Trakt: no Client ID, not signed in";
    }
    if (![container length]) return [NSString stringWithFormat:@"%@: IMDb app not found", name];
    NSString *file = [service isEqualToString:@"trakt"] ? @"imdb-revival-trakt.plist" : @"imdb-revival-simkl.plist";
    NSDictionary *st = [NSDictionary dictionaryWithContentsOfFile:
                        [[container stringByAppendingPathComponent:@"Documents"] stringByAppendingPathComponent:file]];
    if ([[st objectForKey:@"refresh"] length]) return [NSString stringWithFormat:@"%@: connected", name];
    return [NSString stringWithFormat:@"%@: not signed in (relaunch IMDb)", name];
}

static NSString *CheckImages(NSString *container) {
    id keep = PrefValue(@"KeepImages");
    if (keep && [keep respondsToSelector:@selector(boolValue)] && ![keep boolValue]) return @"off";
    id mbValue = PrefValue(@"KeepImagesMB");
    NSInteger mb = [mbValue respondsToSelector:@selector(integerValue)] ? [mbValue integerValue] : 40;
    if (mb != 20 && mb != 40 && mb != 80) mb = 40;
    if (![container length]) return [NSString stringWithFormat:@"no cache (limit %ld MB)", (long)mb];
    NSString *dir = [[container stringByAppendingPathComponent:@"Library/Caches"]
                     stringByAppendingPathComponent:@"imdb-revival-images"];
    unsigned long long total = 0;
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *name in [fm contentsOfDirectoryAtPath:dir error:NULL]) {
        NSDictionary *a = [fm attributesOfItemAtPath:[dir stringByAppendingPathComponent:name] error:NULL];
        total += [[a objectForKey:NSFileSize] unsignedLongLongValue];
    }
    double used = (double)total / (1024.0 * 1024.0);
    return [NSString stringWithFormat:@"%.1f MB / %ld MB", used, (long)mb];
}

static NSString *CheckRoutes(void) {
    NSUInteger count = 0;
    for (NSString *name in [[NSFileManager defaultManager] contentsOfDirectoryAtPath:kRoutes error:NULL]) {
        if (![name hasPrefix:@"."]) count++;
    }
    if (!count) return @"missing or empty";
    return [NSString stringWithFormat:@"%lu files", (unsigned long)count];
}

@interface IMDbRevivalCheckController : PSListController
@end

@implementation IMDbRevivalCheckController

- (PSSpecifier *)row:(NSString *)name get:(SEL)get {
    return [PSSpecifier preferenceSpecifierNamed:name target:self set:NULL
                                             get:get detail:NULL
                                            cell:IMDBTitleValueCell edit:NULL];
}

- (NSArray *)specifiers {
    if (!_specifiers) {
        NSMutableArray *list = [NSMutableArray array];
        PSSpecifier *intro = [PSSpecifier emptyGroupSpecifier];
        [intro setProperty:@"Checks this install on the device. Network rows use TLSFix if it is present. Run check again after changing a key or a sync service; nothing here is changed."
                  forKey:@"footerText"];
        [list addObject:intro];
        [list addObject:[self row:@"Version" get:@selector(versionStatus:)]];
        [list addObject:[self row:@"TLSFix" get:@selector(tlsfixStatus:)]];
        [list addObject:[self row:@"TMDB key" get:@selector(tmdbStatus:)]];
        [list addObject:[self row:@"IMDb ratings" get:@selector(graphqlStatus:)]];
        [list addObject:[self row:@"Sync" get:@selector(syncStatus:)]];
        [list addObject:[self row:@"Routes" get:@selector(routesStatus:)]];
        [list addObject:[self row:@"Image cache" get:@selector(imagesStatus:)]];
        PSSpecifier *again = [PSSpecifier preferenceSpecifierNamed:@"Run check again"
                                                            target:self set:NULL get:NULL
                                                          detail:NULL
                                                              cell:IMDBButtonCell edit:NULL];
        [again setProperty:@"runCheck" forKey:@"action"];
        [again setProperty:@"runCheck" forKey:@"buttonAction"];
        [list addObject:again];
        _specifiers = list;
    }
    return _specifiers;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    static BOOL started = NO;
    if (!started) {
        started = YES;
        [self runCheck];
    }
}

- (void)runCheck {
    if (gChecking) return;
    gChecking = YES;
    gVersion = @IMDB_VERSION;
    gTLSFixStatus = gTMDBStatus = gGraphQLStatus = gSyncStatus = gRoutesStatus = gImagesStatus = @"checking…";
    [self reloadSpecifiers];

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        @autoreleasepool {
            NSString *tls = CheckTLSFix();
            NSString *container = FindAppContainer();
            NSString *routes = CheckRoutes();
            NSString *images = CheckImages(container);
            NSString *sync = CheckSync(container);

            id key = PrefValue(@"TMDBAPIKey");
            NSString *tmdb = @"not set";
            if ([key isKindOfClass:[NSString class]] && [key length]) {
                NSString *u = [NSString stringWithFormat:
                    @"https://api.themoviedb.org/3/configuration?api_key=%@", key];
                NSInteger status = CheckHTTPS(@"GET", u, nil, nil, nil);
                if (status == 200) tmdb = @"valid";
                else if (status == 401 || status == 403) tmdb = [NSString stringWithFormat:@"refused (%ld)", (long)status];
                else if (status == 0) tmdb = @"no answer";
                else tmdb = [NSString stringWithFormat:@"answered %ld", (long)status];
            }

            NSData *q = [@"{\"query\":\"query { title(id: \\\"tt0133093\\\") { ratingsSummary { aggregateRating voteCount } } }\"}" dataUsingEncoding:NSUTF8StringEncoding];
            NSDictionary *headers = [NSDictionary dictionaryWithObjectsAndKeys:
                                     @"imdb-web-next", @"x-imdb-client-name",
                                     @"US", @"x-imdb-user-country",
                                     @"en-US", @"x-imdb-user-language", nil];
            NSInteger gstatus = CheckHTTPS(@"POST", @"https://api.graphql.imdb.com/", q, headers, @"application/json");
            NSString *graphql = gstatus == 200 ? @"reachable"
                              : (gstatus == 0 ? @"no answer"
                               : (gstatus == 403 ? @"blocked (403)"
                                 : [NSString stringWithFormat:@"answered %ld", (long)gstatus]));

            gTLSFixStatus = tls;
            gTMDBStatus = tmdb;
            gGraphQLStatus = graphql;
            gSyncStatus = sync;
            gRoutesStatus = routes;
            gImagesStatus = images;
            gChecking = NO;
            dispatch_async(dispatch_get_main_queue(), ^{ [self reloadSpecifiers]; });
        }
    });
}

- (id)versionStatus:(PSSpecifier *)specifier { return gVersion; }
- (id)tlsfixStatus:(PSSpecifier *)specifier { return gTLSFixStatus; }
- (id)tmdbStatus:(PSSpecifier *)specifier { return gTMDBStatus; }
- (id)graphqlStatus:(PSSpecifier *)specifier { return gGraphQLStatus; }
- (id)syncStatus:(PSSpecifier *)specifier { return gSyncStatus; }
- (id)routesStatus:(PSSpecifier *)specifier { return gRoutesStatus; }
- (id)imagesStatus:(PSSpecifier *)specifier { return gImagesStatus; }

@end
