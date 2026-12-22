// IMDBCapture 2.0 — serving build (§13.4 step 2).
//
// The 1.x builds logged every IMDb request and then failed it with -1004. That
// proved the interception layer works, but it also stopped the app at its first
// call, so the rest of a title page's request chain was never made. This build
// serves app.imdb.com from on-device fixtures and lets every other host load
// normally, so a title tap runs to completion and each remaining route shows up
// in the log as something still to build.
//
// What it does:
//   * app.imdb.com      -> served from /Library/IMDbRevival/routes (protocol)
//   * every other host  -> handed back to the system loader untouched
//   * IMDb/Amazon hosts -> logged once per second per URL, as a cross-check
//
// Interception is above TLS: the protocol is handed the URLRequest before any
// socket exists, so https://app.imdb.com is answered with plain NSData and no
// certificate, CA profile, hosts entry or listening port is involved.
//
// Build sentinel: IMDB_NEEDS_ROUTES. deploy.sh greps the dylib for it and
// refuses to install unless the routes directory is present and non-empty,
// because this build renders empty pages without its fixtures.
//
// Log paths, in the order they are tried:
//   $HOME/Documents/imdb-probe.jsonl   (app container; survives reboots)
//   /tmp/imdb-probe.jsonl              (root-writable, cleared on reboot)

#import <Foundation/Foundation.h>

#define kBuildTag @"1.9.0"
#import <UIKit/UIWebView.h>
#include <dlfcn.h>
#include <CommonCrypto/CommonDigest.h>
#include <CoreFoundation/CFPreferences.h>
#include <sys/stat.h>
#include <objc/runtime.h>
#include <mach-o/dyld.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

static void InstallDataWrapperAccessorHooks(void);
static BOOL DiagnosticsEnabled(void);
static BOOL LoggingEnabled(void);

__attribute__((used)) static const char kBuild[] = "IMDB_SERVE_BUILD IMDB_NEEDS_ROUTES";

static NSString *gLogPaths[2] = { nil, nil };
static NSLock *gLogLock = nil;
static NSMutableSet *gSeen = nil;      // dedupe for pass-through logging
static NSString * const kRoutesDir = @"/Library/IMDbRevival/routes";

static void ProbeInit(void) {
    static int done = 0;
    if (done) return;
    done = 1;

    gLogLock = [[NSLock alloc] init];
    gSeen = [[NSMutableSet alloc] init];
    gLogPaths[1] = @"/tmp/imdb-probe.jsonl";

    const char *home = getenv("HOME");
    if (home) {
        gLogPaths[0] = [[NSString alloc] initWithFormat:@"%s/Documents/imdb-probe.jsonl", home];
    }
}

static void ProbeEmit(NSDictionary *fields) {
    // The probe log records every request and widget event and grows without
    // limit, so it is off unless the Settings pane's "Logging" switch is on.
    if (!LoggingEnabled()) return;
    ProbeInit();
    if (!fields) return;

    NSData *data = [NSJSONSerialization dataWithJSONObject:fields options:0 error:NULL];
    if (!data) return;
    NSString *line = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    if (!line) return;

    [gLogLock lock];
    for (int i = 0; i < 2; i++) {
        if (!gLogPaths[i]) continue;
        // A debugging log must not fill the app container: once a file passes
        // 2 MB it is rotated to .1 (one old file kept) and a fresh one starts.
        struct stat st;
        if (stat([gLogPaths[i] UTF8String], &st) == 0 && st.st_size > 2 * 1024 * 1024) {
            NSString *old = [gLogPaths[i] stringByAppendingString:@".1"];
            unlink([old UTF8String]);
            rename([gLogPaths[i] UTF8String], [old UTF8String]);
        }
        FILE *f = fopen([gLogPaths[i] UTF8String], "a");
        if (!f) continue;
        fprintf(f, "%s\n", [line UTF8String]);
        fclose(f);
    }
    [gLogLock unlock];

    [line release];
}

static NSString *HexPrefix(NSData *data, NSUInteger max) {
    if (!data) return @"";
    const unsigned char *bytes = (const unsigned char *)[data bytes];
    NSUInteger n = [data length];
    if (n > max) n = max;

    NSMutableString *out = [NSMutableString stringWithCapacity:n * 2];
    for (NSUInteger i = 0; i < n; i++) {
        [out appendFormat:@"%02x", bytes[i]];
    }
    if ([data length] > max) [out appendString:@"..."];
    return out;
}

static NSString *ProbeISO8601(void) {
    time_t now = time(NULL);
    struct tm tmv;
    localtime_r(&now, &tmv);
    char buf[32];
    strftime(buf, sizeof(buf), "%Y-%m-%dT%H:%M:%S", &tmv);
    return [NSString stringWithUTF8String:buf];
}

// An exception raised by the app while it reads our payload used to abort the
// process with no trace of why (iOS 6 crash reports drop the reason). Recording
// it turns a silent crash into one log line, and the caller can carry on.
static void LogException(NSString *where, NSException *e) {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    [d setObject:@"exception" forKey:@"event"];
    [d setObject:(where ? where : @"?") forKey:@"where"];
    [d setObject:([e name] ? [e name] : @"?") forKey:@"name"];
    [d setObject:([e reason] ? [e reason] : @"?") forKey:@"reason"];
    NSString *stack = [[e callStackSymbols] componentsJoinedByString:@" | "];
    if ([stack length] > 1200) stack = [stack substringToIndex:1200];
    if (stack) [d setObject:stack forKey:@"stack"];
    [d setObject:ProbeISO8601() forKey:@"ts"];
    ProbeEmit(d);
}

// Every answer this tweak hands back is for the page that is open right now, so
// none of it may be stored: a cached body is how the same URL kept showing the
// old title after the data behind it changed.
static NSDictionary *ResponseHeaders(NSString *ctype, NSUInteger length) {
    return [NSDictionary dictionaryWithObjectsAndKeys:
            (ctype ? ctype : @"application/json"), @"Content-Type",
            [NSString stringWithFormat:@"%lu", (unsigned long)length], @"Content-Length",
            @"no-store, no-cache, must-revalidate", @"Cache-Control",
            @"no-cache", @"Pragma",
            @"0", @"Expires",
            nil];
}

// One JSON object per line describing a request. headers and body are what the
// 1.x build lacked; both are needed to rebuild a route faithfully.
static void ProbeLogRequest(NSURLRequest *request, NSString *src, NSDictionary *extra) {
    if (!request || !src) return;

    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    [d setObject:@"request" forKey:@"event"];
    [d setObject:src forKey:@"src"];
    [d setObject:ProbeISO8601() forKey:@"ts"];
    [d setObject:[NSNumber numberWithLongLong:(long long)time(NULL)] forKey:@"epoch"];
    [d setObject:[NSNumber numberWithInt:(int)getpid()] forKey:@"pid"];
    [d setObject:(request.HTTPMethod ? request.HTTPMethod : @"GET") forKey:@"method"];
    [d setObject:(request.URL.absoluteString ? request.URL.absoluteString : @"") forKey:@"url"];
    if (request.URL.host) [d setObject:request.URL.host forKey:@"host"];
    if (request.URL.path) [d setObject:request.URL.path forKey:@"path"];
    if (request.URL.query) [d setObject:request.URL.query forKey:@"query"];
    if (request.URL.scheme) [d setObject:[request.URL.scheme lowercaseString] forKey:@"scheme"];
    if (request.allHTTPHeaderFields.count) {
        [d setObject:request.allHTTPHeaderFields forKey:@"headers"];
    }
    if (request.HTTPBody) {
        [d setObject:[NSNumber numberWithUnsignedInteger:request.HTTPBody.length] forKey:@"body_len"];
        [d setObject:HexPrefix(request.HTTPBody, 2048) forKey:@"body_hex"];
    } else if (request.HTTPBodyStream) {
        [d setObject:@"stream" forKey:@"body_stream"];
    }
    [d setObject:[NSNumber numberWithBool:[NSThread isMainThread]] forKey:@"main"];
    if (extra) [d addEntriesFromDictionary:extra];

    ProbeEmit(d);
}

// IMDb's hosts, matched by suffix so app./sg./ia./www. and friends all match.
static BOOL IMDBHostMatches(NSString *host) {
    if (![host length]) return NO;
    NSString *h = [host lowercaseString];
    NSArray *domains = [NSArray arrayWithObjects:@"imdb.com", @"imdbws.com", @"media-imdb.com", nil];
    for (NSString *domain in domains) {
        if ([h isEqualToString:domain]) return YES;
        if ([h hasSuffix:[@"." stringByAppendingString:domain]]) return YES;
    }
    return NO;
}

// Requests that pass through the protocol registry are seen many times (once per
// canInit query). Collapse repeats of the same URL within one second, which keeps
// the log readable without hiding genuine retries.
static void LogPassThrough(NSURLRequest *request) {
    if (!request) return;
    NSString *method = request.HTTPMethod ? request.HTTPMethod : @"GET";
    NSString *key = [NSString stringWithFormat:@"%@|%@|%ld|%d",
                     method, request.URL.absoluteString, (long)time(NULL), (int)getpid()];

    BOOL fresh = NO;
    [gLogLock lock];
    if (![gSeen containsObject:key]) {
        [gSeen addObject:key];
        fresh = YES;
    }
    // Housekeeping: the set only needs to cover the last second or so.
    if ([gSeen count] > 4000) [gSeen removeAllObjects];
    [gLogLock unlock];

    if (fresh) ProbeLogRequest(request, @"passthrough", nil);
}

static void LogLoadContext(void) {
    const char *ins = getenv("DYLD_INSERT_LIBRARIES");
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    [d setObject:@"loadctx" forKey:@"event"];
    [d setObject:kBuildTag forKey:@"build"];
    [d setObject:ProbeISO8601() forKey:@"ts"];
    [d setObject:[NSNumber numberWithInt:(int)getpid()] forKey:@"pid"];
    [d setObject:(ins ? [NSString stringWithUTF8String:ins] : @"(unset)") forKey:@"insert"];

    NSMutableArray *interesting = [NSMutableArray array];
    uint32_t total = _dyld_image_count();
    for (uint32_t i = 0; i < total; i++) {
        const char *name = _dyld_get_image_name(i);
        if (!name) continue;
        if (strstr(name, "IMDBCapture") || strstr(name, "Substrate") ||
            strstr(name, "substrate") || strstr(name, "AppStoreFix") ||
            strstr(name, "SSLPatch") || strstr(name, "tlsfix") ||
            strstr(name, "MobileSafety")) {
            [interesting addObject:[NSString stringWithUTF8String:name]];
        }
    }
    [d setObject:[NSNumber numberWithUnsignedInt:total] forKey:@"image_count"];
    [d setObject:interesting forKey:@"images"];
    ProbeEmit(d);
}

#pragma mark - live data (TLSFix)

// Marks a request as one the tweak issued itself, so canInitWithRequest: lets it
// through instead of serving it again (recursion guard). Declared here because
// both the live fetch and its probe need it before the route table.
static NSString * const kServedKey = @"IMDBServedRequest";

// §17: the stock stack cannot handshake with sg.media-imdb.com or
// api.graphql.imdb.com. The failure is errSSLPeerHandshakeFail (-9824), a
// protocol mismatch, not trust. tlsfix.dylib patches CFNetwork and fixes it —
// but Substrate injects into no new process here (§14.2), so nothing loads it
// by itself. Load it ourselves, before the app's first request.
static NSString * const kTLSFixPath = @"/Library/MobileSubstrate/DynamicLibraries/tlsfix.dylib";
// Presence of this file turns on the live-fetch probe. It is a diagnostic, not a
// feature: without the file nothing extra happens at launch.
static NSString * const kLiveTestMark = @"/Library/IMDbRevival/livetest";

static BOOL TLSFixImageLoaded(void) {
    uint32_t total = _dyld_image_count();
    for (uint32_t i = 0; i < total; i++) {
        const char *name = _dyld_get_image_name(i);
        if (name && strstr(name, "tlsfix")) return YES;
    }
    return NO;
}
// Returns nil on success, or the reason it could not be loaded.
static NSString *LoadTLSFix(void) {
    if (TLSFixImageLoaded()) return nil;
    if (access([kTLSFixPath UTF8String], R_OK) != 0) return @"missing";
    void *h = dlopen([kTLSFixPath UTF8String], RTLD_NOW | RTLD_GLOBAL);
    if (h) return nil;
    const char *e = dlerror();
    return [NSString stringWithFormat:@"dlopen: %s", e ? e : "unknown error"];
}

// One synchronous fetch, logged as a `livetest` line. Runs on a background
// thread so a dead host cannot stall the launch.
static NSDictionary *FetchTitleInfo(NSString *tconst, NSInteger *statusOut, NSString **errOut);
static NSArray *FetchTmdbCast(NSString *tconst, NSString **errOut);
static NSArray *FetchTmdbCastMeta(NSString *tconst, NSString **errOut, NSMutableDictionary **metaOut);
// What `tmdbMeta` in a title cache entry records: which shape of TMDB answer the
// entry holds. 1 = overview + backdrop (4.41), 2 = adds `stills` (4.48),
// 3 = cast entries carry `tmdbId` (4.50), 4 = adds `tmdbKind`, `tagline` and
// `similar` from the details request (4.51). 9 = the fields OMDb used to supply
// (title, year, type, poster, genres, runtime, released) come from what the
// details request already returns, and rating/votes/metascore from IMDb's
// GraphQL endpoint. 10 = adds `primaryVideos` (the trailer's signed playback
// URLs) from that same GraphQL answer. An entry below the current value is
// refetched once.
#define kTmdbMetaVersion 10
#define kTmdbStillsMax 12
#define kHeroImagesMax 5
static NSString *TitleInfoSource(void);
static NSData *FetchHTTPS(NSURL *url, NSTimeInterval timeout, NSInteger *statusOut,
                          NSString **ctypeOut, NSString **errOut);
static NSString *APIKey(NSString *name);
static NSDictionary *RevivalSettings(void);
static NSString *Region(void);
static NSString *TmdbString(id root, NSString *key);
static NSString *TmdbFile(id root, NSString *key);
static NSMutableDictionary *EpisodeRefsLocked(void);
static NSDictionary *TrailerResourceFromInfo(NSDictionary *info);
static BOOL TrailerExpired(NSDictionary *info);
static NSDictionary *FetchImdbVideos(NSString *tconst, NSString **errOut);
static NSDictionary *TmdbImage(NSString *file, NSInteger width, NSInteger height);
static NSArray *UpcomingMovies(void);
static NSArray *ComingSoonGroupsFrom(NSArray *movies);
static NSArray *HeroVideosFrom(NSArray *movies, BOOL allowNetwork);
static NSData *ServeRoute(NSURLRequest *request, NSDictionary *titleInfo,
                          NSInteger *statusOut, NSString **routeOut, NSString **ctypeOut);
static NSString *FirstWidgetTitleIn(id node);
static BOOL IsNameAppRequest(NSURLRequest *request);
static NSString *ExtraRouteName(NSURLRequest *request);
static BOOL IsNameAuxRequest(NSURLRequest *request);

@interface IMDBLiveTest : NSObject
- (void)run:(id)ignored;
@end

@implementation IMDBLiveTest

- (void)probeURL:(NSString *)url label:(NSString *)label bypassTweak:(BOOL)bypass {
    [self probeURL:url label:label bypassTweak:bypass method:@"GET" body:nil ctype:nil timeout:20];
}

// One probe, one `livetest` line.
//
// For a host matrix the decisive field is not `status` but whether an NSError
// came back at all. -9824 (errSSLPeerHandshakeFail) and -1200 are the TLS wall:
// the handshake never completed, so no HTTP status exists. Any status — 200,
// 403, 400 from a GraphQL POST — means TLS succeeded and the host is reachable
// for live data. `error_code` nil + `status` present is the pass condition.
- (void)probeURL:(NSString *)url label:(NSString *)label bypassTweak:(BOOL)bypass
          method:(NSString *)method body:(NSData *)body ctype:(NSString *)ctype
         timeout:(NSTimeInterval)timeout {
    [self probeURL:url label:label bypassTweak:bypass method:method body:body ctype:ctype
           timeout:timeout headers:nil];
}

// `headers` overrides the default UA and adds Origin/Referer/Accept. Called with
// nil by every legacy probe, so only the header experiment changes behaviour.
- (void)probeURL:(NSString *)url label:(NSString *)label bypassTweak:(BOOL)bypass
          method:(NSString *)method body:(NSData *)body ctype:(NSString *)ctype
         timeout:(NSTimeInterval)timeout headers:(NSDictionary *)headers {
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    [req setTimeoutInterval:timeout];
    // Without this a cached body makes a broken TLS path look healthy: the first
    // no-tlsfix run reported 200/3,170 B from cache while the fetch was failing.
    [req setCachePolicy:NSURLRequestReloadIgnoringLocalCacheData];
    // A real UA matters: api.graphql.imdb.com answered 403 to a bare POST in E5.
    [req setValue:@"IMDb/3.4.2 (iPad; iPhone OS 6.1.3)" forHTTPHeaderField:@"User-Agent"];
    for (NSString *k in headers) {
        [req setValue:[headers objectForKey:k] forHTTPHeaderField:k];
    }
    if (method) [req setHTTPMethod:method];
    if (body) {
        [req setHTTPBody:body];
        [req setValue:(ctype ? ctype : @"application/json") forHTTPHeaderField:@"Content-Type"];
    }
    // IsSuggestsRequest matches https too, so without this the "raw" probe is
    // answered by our own protocol and its bytes say nothing about TLS.
    if (bypass) {
        [NSURLProtocol setProperty:[NSNumber numberWithBool:YES] forKey:kServedKey inRequest:req];
    }

    NSHTTPURLResponse *resp = nil;
    NSError *err = nil;
    // Elapsed time separates "refused/failed fast" from "handshake hung until
    // the timeout", which the error code alone does not.
    NSDate *started = [NSDate date];
    NSData *bodyIn = [NSURLConnection sendSynchronousRequest:req
                                           returningResponse:(NSURLResponse **)&resp
                                                       error:&err];
    NSTimeInterval elapsed = -[started timeIntervalSinceNow];

    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    [d setObject:@"livetest" forKey:@"event"];
    [d setObject:label forKey:@"target"];
    [d setObject:url forKey:@"url"];
    [d setObject:ProbeISO8601() forKey:@"ts"];
    [d setObject:[NSNumber numberWithInt:(int)getpid()] forKey:@"pid"];
    [d setObject:[NSNumber numberWithBool:TLSFixImageLoaded()] forKey:@"tlsfix"];
    [d setObject:[NSNumber numberWithInt:(int)(elapsed * 1000)] forKey:@"ms"];

    if (err) {
        [d setObject:[NSNumber numberWithInteger:[err code]] forKey:@"error_code"];
        [d setObject:[[err userInfo] description] forKey:@"error"];
        // -1012 is not a handshake failure: the connection completed and the
        // host answered 401, so the host is reachable and only a key is missing
        // (confirmed from the Mac: OMDb and TMDB both answer 401 JSON).
        [d setObject:([err code] == -1012 ? @"reachable-auth" : @"tls-wall")
               forKey:@"verdict"];
    } else {
        [d setObject:[NSNumber numberWithInteger:[resp statusCode]] forKey:@"status"];
        [d setObject:[NSNumber numberWithUnsignedInteger:[bodyIn length]] forKey:@"bytes"];
        NSString *ct = [[resp allHeaderFields] objectForKey:@"Content-Type"];
        if (ct) [d setObject:ct forKey:@"ctype"];
        // A status means the handshake completed. 200 with a body means usable.
        [d setObject:([resp statusCode] == 200 && [bodyIn length] > 0) ? @"usable" : @"reachable"
               forKey:@"verdict"];
        if ([bodyIn length]) {
            NSUInteger n = [bodyIn length] < 160 ? [bodyIn length] : 160;
            NSString *head = [[[NSString alloc] initWithData:[bodyIn subdataWithRange:NSMakeRange(0, n)]
                                                    encoding:NSUTF8StringEncoding] autorelease];
            if (head) [d setObject:head forKey:@"head"];
        }
    }
    ProbeEmit(d);
}

- (void)run:(id)ignored {
    NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
    // Raw TLS: the tweak is told to keep its hands off these two.
    [self probeURL:@"https://sg.media-imdb.com/suggests/t/the.json" label:@"sg-raw" bypassTweak:YES];
    [self probeURL:@"https://v3.sg.media-imdb.com/suggestion/t/the.json" label:@"v3-raw" bypassTweak:YES];
    // Same request the app makes, so it goes through IMDBServeProtocol: canInit,
    // worker thread, live fetch, delivery back to this client. Proves the route,
    // not just the network.
    [self probeURL:@"http://sg.media-imdb.com/suggests/t/the.json" label:@"sg-protocol" bypassTweak:NO];
    // A prefix upstream has nothing for: must end up on the fixture, not an
    // empty page. The serve line says which side answered.
    [self probeURL:@"http://sg.media-imdb.com/suggests/z/zzzqqqx.json" label:@"sg-fallback" bypassTweak:NO];

    // --- host matrix (3.7-reach) -------------------------------------------------
    // The question this answers: can live per-title data be assembled ON the
    // device, or does it need a relay on the Mac? Each label is one candidate
    // source of title data, probed with the UA the app itself sends.

    // Known-good asset: the poster path the fixture already renders, so a
    // failure here is TLS and not a typo'd URL.
    [self probeURL:@"https://m.media-amazon.com/images/M/MV5BN2NmN2VhMTQtMDNiOS00NDlhLTliMjgtODE2ZTY0ODQyNDRhXkEyXkFqcGc@._V1_.jpg"
             label:@"amazon-image" bypassTweak:YES method:@"GET" body:nil ctype:nil timeout:12];

    // The current IMDb web page: modern pages embed __NEXT_DATA__ / JSON-LD, so
    // if this returns HTML at all, per-title data is one parse away.
    [self probeURL:@"https://www.imdb.com/title/tt0133093/"
             label:@"www-title" bypassTweak:YES method:@"GET" body:nil ctype:nil timeout:12];
    [self probeURL:@"https://m.imdb.com/title/tt0133093/"
             label:@"m-title" bypassTweak:YES method:@"GET" body:nil ctype:nil timeout:12];

    // GraphQL. A 400/403 is still a pass for reachability; only an NSError is
    // the wall. Both hosts are probed because the app and the modern web client
    // use different ones.
    NSData *gql = [[@"{\"query\":\"query { title(id: \\\"tt0133093\\\") { id titleText { text } } }\"}"
                    dataUsingEncoding:NSUTF8StringEncoding] retain];
    [self probeURL:@"https://api.graphql.imdb.com/" label:@"graphql-api" bypassTweak:YES
            method:@"POST" body:gql ctype:@"application/json" timeout:12];

    // The two third-party APIs that could fill the rest of the title page. No
    // key is sent on purpose: what matters here is whether the handshake works
    // at all, and a 401/403 with a JSON body is a pass (status, no NSError).
    [self probeURL:@"https://www.omdbapi.com/?i=tt0133093&plot=short" label:@"omdb-nokey" bypassTweak:YES
            method:@"GET" body:nil ctype:nil timeout:12];
    [self probeURL:@"https://api.themoviedb.org/3/find/tt0133093?external_source=imdb_id" label:@"tmdb-nokey" bypassTweak:YES
            method:@"GET" body:nil ctype:nil timeout:12];
    [self probeURL:@"https://caching.graphql.imdb.com/" label:@"graphql-cache" bypassTweak:YES
            method:@"POST" body:gql ctype:@"application/json" timeout:12];

    // Phase 2: the same three, dressed as a browser. This separates the two
    // explanations for 202/0-byte and 403: "nobody told us we were a browser"
    // (fixable in-request) vs "there is an auth/challenge gate" (needs a relay).
    NSDictionary *browser = [NSDictionary dictionaryWithObjectsAndKeys:
        @"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 "
        @"(KHTML, like Gecko) Chrome/120.0 Safari/537.36", @"User-Agent",
        @"https://www.imdb.com", @"Origin",
        @"https://www.imdb.com/title/tt0133093/", @"Referer",
        @"text/html,application/xhtml+xml,application/json;q=0.9,*/*;q=0.8", @"Accept",
        @"en-US,en;q=0.9", @"Accept-Language",
        nil];
    [self probeURL:@"https://www.imdb.com/title/tt0133093/" label:@"www-browser" bypassTweak:YES
            method:@"GET" body:nil ctype:nil timeout:12 headers:browser];
    [self probeURL:@"https://m.imdb.com/title/tt0133093/" label:@"m-browser" bypassTweak:YES
            method:@"GET" body:nil ctype:nil timeout:12 headers:browser];
    [self probeURL:@"https://api.graphql.imdb.com/" label:@"graphql-browser" bypassTweak:YES
            method:@"POST" body:gql ctype:@"application/json" timeout:12 headers:browser];
    // The ratings query the tweak sends now, with the client name its web
    // client sends: this is the probe that proves OMDb's replacement on the
    // device (without the header the same POST is a 403 from CloudFront).
    NSDictionary *gqlHeaders = [NSDictionary dictionaryWithObjectsAndKeys:
                                @"imdb-web-next", @"x-imdb-client-name",
                                @"US", @"x-imdb-user-country",
                                @"en-US", @"x-imdb-user-language", nil];
    NSData *gqlRating = [@"{\"query\":\"query { title(id: \\\"tt0133093\\\") { ratingsSummary { aggregateRating voteCount } metacritic { metascore { score } } } }\"}"
                         dataUsingEncoding:NSUTF8StringEncoding];
    [self probeURL:@"https://api.graphql.imdb.com/" label:@"graphql-ratings" bypassTweak:YES
            method:@"POST" body:gqlRating ctype:@"application/json" timeout:12 headers:gqlHeaders];
    [gql release];

    // --- per-title path (3.8) -------------------------------------------------
    // Resolve a few tconsts exactly the way a title page does, then build the
    // body the app would receive. Logged as `titleinfo` and `titlebody` so the
    // payload can be checked without tapping through the UI.
    NSArray *ids = [NSArray arrayWithObjects:@"tt0133093", @"tt0068646", @"tt0111161",
                    @"tt9999999", nil];
    for (NSString *tid in ids) {
        NSInteger st = 0;
        NSString *e = nil;
        NSDictionary *info = FetchTitleInfo(tid, &st, &e);
        NSMutableDictionary *d = [NSMutableDictionary dictionary];
        [d setObject:@"titleinfo" forKey:@"event"];
        [d setObject:tid forKey:@"tconst"];
        [d setObject:ProbeISO8601() forKey:@"ts"];
        [d setObject:[NSNumber numberWithInteger:st] forKey:@"status"];
        // The real provenance, not "we have data": cache/disk vs live is the
        // difference this probe exists to show.
        [d setObject:(info ? TitleInfoSource() : @"none") forKey:@"source"];
        if (info) {
            // Every one of these is optional now: an id with no entry has only a
            // tconst, and setObject:nil raises rather than logging nothing.
            if ([info objectForKey:@"title"]) [d setObject:[info objectForKey:@"title"] forKey:@"title"];
            if ([info objectForKey:@"year"]) [d setObject:[info objectForKey:@"year"] forKey:@"year"];
            id starList = [info objectForKey:@"stars"];
            if ([starList isKindOfClass:[NSArray class]] && [starList count]) {
                [d setObject:[starList componentsJoinedByString:@" | "] forKey:@"stars"];
            }
            if ([info objectForKey:@"poster"]) [d setObject:[info objectForKey:@"poster"] forKey:@"poster"];
            // What the synopsis holds, so the log shows it without dumping the text.
            id plot = [info objectForKey:@"plot"];
            if (![plot isKindOfClass:[NSString class]] || ![plot length]) plot = [info objectForKey:@"overview"];
            if ([plot isKindOfClass:[NSString class]]) {
                [d setObject:[NSNumber numberWithUnsignedInteger:[plot length]] forKey:@"plot_len"];
            }
            for (NSString *fk in [NSArray arrayWithObjects:@"rating", @"votes", @"runtime", nil]) {
                if ([info objectForKey:fk]) [d setObject:[info objectForKey:fk] forKey:fk];
            }
            id genres = [info objectForKey:@"genres"];
            if ([genres isKindOfClass:[NSArray class]]) {
                [d setObject:[genres componentsJoinedByString:@","] forKey:@"genres"];
            }
            if ([info objectForKey:@"imdbError"]) {
                [d setObject:[info objectForKey:@"imdbError"] forKey:@"imdb_error"];
            }
            if ([info objectForKey:@"tmdbError"]) {
                [d setObject:[info objectForKey:@"tmdbError"] forKey:@"tmdb_error"];
            }
            id pv = [info objectForKey:@"primaryVideos"];
            if ([pv isKindOfClass:[NSArray class]]) {
                [d setObject:[NSNumber numberWithUnsignedInteger:[pv count]] forKey:@"primary_videos"];
            }
        } else if (e) {
            [d setObject:e forKey:@"error"];
        }
        ProbeEmit(d);

        // The bytes the page actually gets, parsed back.
        NSURLRequest *fake = [NSURLRequest requestWithURL:
                              [NSURL URLWithString:[NSString stringWithFormat:
                                                    @"http://app.imdb.com/title/%@/maindetails", tid]]];
        NSInteger bs = 0;
        NSString *broute = nil;
        NSString *bctype = nil;
        NSData *bbody = ServeRoute(fake, info, &bs, &broute, &bctype);
        NSMutableDictionary *b = [NSMutableDictionary dictionary];
        [b setObject:@"titlebody" forKey:@"event"];
        [b setObject:tid forKey:@"tconst"];
        [b setObject:(broute ? broute : @"(none)") forKey:@"route"];
        [b setObject:[NSNumber numberWithUnsignedInteger:[bbody length]] forKey:@"bytes"];
        [b setObject:ProbeISO8601() forKey:@"ts"];
        id root = [NSJSONSerialization JSONObjectWithData:bbody options:0 error:NULL];
        id data = [root isKindOfClass:[NSDictionary class]] ? [root objectForKey:@"data"] : nil;
        if ([data isKindOfClass:[NSDictionary class]]) {
            if ([data objectForKey:@"title"]) [b setObject:[data objectForKey:@"title"] forKey:@"title"];
            if ([data objectForKey:@"year"]) [b setObject:[data objectForKey:@"year"] forKey:@"year"];
            id cast = [data objectForKey:@"cast_summary"];
            if ([cast isKindOfClass:[NSArray class]]) {
                [b setObject:[NSNumber numberWithUnsignedInteger:[cast count]] forKey:@"cast"];
                if ([cast count]) {
                    id p = [cast objectAtIndex:0];
                    id nm = [p isKindOfClass:[NSDictionary class]] ? [p objectForKey:@"name"] : nil;
                    id n = [nm isKindOfClass:[NSDictionary class]] ? [nm objectForKey:@"name"] : nil;
                    if ([n isKindOfClass:[NSString class]]) [b setObject:n forKey:@"cast0"];
                }
            }
            id img = [data objectForKey:@"image"];
            if ([img isKindOfClass:[NSDictionary class]]) {
                id u = [img objectForKey:@"url"];
                if ([u isKindOfClass:[NSString class]]) [b setObject:u forKey:@"image_url"];
            }
            id plot = [data objectForKey:@"plot"];
            if ([plot isKindOfClass:[NSDictionary class]]) {
                id outline = [plot objectForKey:@"outline"];
                [b setObject:[NSNumber numberWithUnsignedInteger:
                              ([outline isKindOfClass:[NSString class]] ? [outline length] : 0)]
                      forKey:@"plot_len"];
            }
        }
        ProbeEmit(b);

        // The page itself is driven by the auxiliary layout, so build that body
        // too: widgets map, layout `data` copies and the top-level `data` block.
        NSURLRequest *auxReq = [NSURLRequest requestWithURL:
                                [NSURL URLWithString:[NSString stringWithFormat:
                                @"http://api.imdbws.com/template/imdb-ios-writable/ipad-title-auxiliary-v5b.jstl/render?tconst=%@", tid]]];
        NSInteger as = 0;
        NSString *aroute = nil;
        NSString *actype = nil;
        NSData *abody = ServeRoute(auxReq, info, &as, &aroute, &actype);
        id aroot = abody ? [NSJSONSerialization JSONObjectWithData:abody options:0 error:NULL] : nil;
        NSMutableDictionary *a = [NSMutableDictionary dictionary];
        [a setObject:@"titleaux" forKey:@"event"];
        [a setObject:tid forKey:@"tconst"];
        [a setObject:(aroute ? aroute : @"(none)") forKey:@"route"];
        [a setObject:[NSNumber numberWithUnsignedInteger:[abody length]] forKey:@"bytes"];
        [a setObject:[NSNumber numberWithBool:(aroot != nil)] forKey:@"json_ok"];
        [a setObject:ProbeISO8601() forKey:@"ts"];
        if ([aroot isKindOfClass:[NSDictionary class]]) {
            id widgets = [aroot objectForKey:@"widgets"];
            if ([widgets isKindOfClass:[NSDictionary class]]) {
                [a setObject:[NSNumber numberWithUnsignedInteger:[widgets count]] forKey:@"widgets"];
                id hero = [widgets objectForKey:@"hero"];
                if ([hero isKindOfClass:[NSDictionary class]]) {
                    if ([hero objectForKey:@"title"]) [a setObject:[hero objectForKey:@"title"] forKey:@"hero_title"];
                    if ([hero objectForKey:@"year"]) [a setObject:[hero objectForKey:@"year"] forKey:@"hero_year"];
                }
                id pw = [widgets objectForKey:@"pstr"];
                if ([pw isKindOfClass:[NSDictionary class]]) {
                    id iu = [pw objectForKey:@"imageURL"];
                    if ([iu isKindOfClass:[NSString class]]) [a setObject:iu forKey:@"pstr_imageURL"];
                }
                id cw = [widgets objectForKey:@"cast"];
                if ([cw isKindOfClass:[NSDictionary class]]) {
                    id people = [cw objectForKey:@"people"];
                    [a setObject:[NSNumber numberWithUnsignedInteger:
                                  ([people isKindOfClass:[NSArray class]] ? [people count] : 0)]
                          forKey:@"cast_people"];
                }
            }
            id adata = [aroot objectForKey:@"data"];
            if ([adata isKindOfClass:[NSDictionary class]] && [adata objectForKey:@"title"]) {
                [a setObject:[adata objectForKey:@"title"] forKey:@"data_title"];
            }
            NSString *layoutTitle = FirstWidgetTitleIn([aroot objectForKey:@"sections"]);
            if (layoutTitle) [a setObject:layoutTitle forKey:@"layout_title"];
        }
        ProbeEmit(a);

        // Full cast: the same route the "full cast" button hits, built the way
        // the app would get it, so a per-title header can be checked against it.
        NSURLRequest *fcReq = [NSURLRequest requestWithURL:
                               [NSURL URLWithString:[NSString stringWithFormat:
                               @"http://app.imdb.com/title/fullcredits?tconst=%@", tid]]];
        NSInteger fs = 0;
        NSString *froute = nil;
        NSString *fctype = nil;
        NSData *fbody = ServeRoute(fcReq, info, &fs, &froute, &fctype);
        id froot = fbody ? [NSJSONSerialization JSONObjectWithData:fbody options:0 error:NULL] : nil;
        NSMutableDictionary *f = [NSMutableDictionary dictionary];
        [f setObject:@"titlecredits" forKey:@"event"];
        [f setObject:tid forKey:@"tconst"];
        [f setObject:(froute ? froute : @"(none)") forKey:@"route"];
        [f setObject:[NSNumber numberWithUnsignedInteger:[fbody length]] forKey:@"bytes"];
        [f setObject:[NSNumber numberWithBool:(froot != nil)] forKey:@"json_ok"];
        [f setObject:ProbeISO8601() forKey:@"ts"];
        id fdata = [froot isKindOfClass:[NSDictionary class]] ? [froot objectForKey:@"data"] : nil;
        if ([fdata isKindOfClass:[NSDictionary class]]) {
            if ([fdata objectForKey:@"title"]) [f setObject:[fdata objectForKey:@"title"] forKey:@"title"];
            id fgroups = [fdata objectForKey:@"groups"];
            if ([fgroups isKindOfClass:[NSArray class]]) {
                [f setObject:[NSNumber numberWithUnsignedInteger:[fgroups count]] forKey:@"groups"];
                if ([fgroups count]) {
                    id g0 = [fgroups objectAtIndex:0];
                    id gc = [g0 isKindOfClass:[NSDictionary class]] ? [g0 objectForKey:@"credits"] : nil;
                    if ([gc isKindOfClass:[NSArray class]]) {
                        [f setObject:[NSNumber numberWithUnsignedInteger:[gc count]] forKey:@"cast"];
                        NSMutableArray *names = [NSMutableArray array];
                        for (id c in gc) {
                            id nm = [c isKindOfClass:[NSDictionary class]] ? [c objectForKey:@"name"] : nil;
                            id n = [nm isKindOfClass:[NSDictionary class]] ? [nm objectForKey:@"name"] : nil;
                            if ([n isKindOfClass:[NSString class]]) [names addObject:n];
                        }
                        [f setObject:[names componentsJoinedByString:@" | "] forKey:@"names"];
                    }
                }
            }
        }
        ProbeEmit(f);
    }

    // TMDB on its own: two requests (find, credits), logged separately from the
    // title cache so a failure says which hop broke.
    {
        NSString *tmdbErr = nil;
        NSArray *tmdbCast = FetchTmdbCast(@"tt0133093", &tmdbErr);
        NSMutableDictionary *t = [NSMutableDictionary dictionary];
        [t setObject:@"tmdbprobe" forKey:@"event"];
        [t setObject:[NSNumber numberWithUnsignedInteger:[tmdbCast count]] forKey:@"cast"];
        [t setObject:ProbeISO8601() forKey:@"ts"];
        if ([tmdbCast count]) {
            NSDictionary *first = [tmdbCast objectAtIndex:0];
            [t setObject:[first objectForKey:@"name"] forKey:@"first"];
            if ([first objectForKey:@"character"]) [t setObject:[first objectForKey:@"character"] forKey:@"first_char"];
            if ([first objectForKey:@"image"]) [t setObject:[first objectForKey:@"image"] forKey:@"first_image"];
        } else if (tmdbErr) {
            [t setObject:tmdbErr forKey:@"error"];
        }
        ProbeEmit(t);
    }

    [pool release];
}

@end

#pragma mark - per-title data (live suggestion)

// The title routes have always answered from md-2012.json, so every film showed
// Fight Club's name, year, cast and poster with only the tconst corrected. The
// suggestion API fixes that from the device itself: it is the same host the
// app's search already talks to, it was measured reachable with tlsfix
// (3.7-reach: 200/2,146 B), and it accepts a bare tconst as the query —
//
//   https://v3.sg.media-imdb.com/suggestion/t/tt0133093.json
//   {"d":[{"i":{"imageUrl":"https://m.media-amazon.com/...","width":2100,
//               "height":3156},
//          "id":"tt0133093","l":"The Matrix","q":"feature","rank":349,
//          "s":"Keanu Reeves, Laurence Fishburne","y":1999}]}
//
// — so a page opened from a chart or a link needs no search text, and a page
// opened from search costs no second request: every search the app runs passes
// through this tweak and its entries are kept by tconst.
static NSMutableDictionary *gTitleInfo = nil;
static NSLock *gTitleInfoLock = nil;
static NSRecursiveLock *gTitleFetchLock = nil;

// The cache lives in the app's own container so it survives a relaunch: the
// first fetch after a cold start is exactly where a title tap used to time out
// and fall through to the archived film.
static NSString *TitleCachePath(void) {
    const char *home = getenv("HOME");
    if (!home) return nil;
    return [NSString stringWithFormat:@"%s/Library/Caches/imdb-titleinfo.plist", home];
}

static void LoadTitleCacheFromDisk(void) {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    [d setObject:@"titlecache" forKey:@"event"];
    [d setObject:@"load" forKey:@"op"];
    [d setObject:ProbeISO8601() forKey:@"ts"];

    NSString *path = TitleCachePath();
    [d setObject:(path ? path : @"(no home)") forKey:@"path"];
    if (!path) { ProbeEmit(d); return; }

    NSData *raw = [NSData dataWithContentsOfFile:path];
    [d setObject:[NSNumber numberWithUnsignedInteger:[raw length]] forKey:@"bytes"];
    if (![raw length]) {
        [d setObject:@"missing" forKey:@"reason"];
        ProbeEmit(d);
        return;
    }

    NSError *err = nil;
    id root = [NSPropertyListSerialization propertyListWithData:raw
                                                        options:0
                                                         format:NULL
                                                          error:&err];
    if (![root isKindOfClass:[NSDictionary class]]) {
        [d setObject:(err ? [err description] : @"not a dictionary") forKey:@"reason"];
        ProbeEmit(d);
        return;
    }

    NSUInteger loaded = 0;
    [gTitleInfoLock lock];
    for (id key in (NSDictionary *)root) {
        id v = [(NSDictionary *)root objectForKey:key];
        if ([key isKindOfClass:[NSString class]] && [v isKindOfClass:[NSDictionary class]]) {
            [gTitleInfo setObject:v forKey:key];
            loaded++;
        }
    }
    [gTitleInfoLock unlock];

    [d setObject:[NSNumber numberWithUnsignedInteger:loaded] forKey:@"loaded"];
    ProbeEmit(d);
}

// A failed write must never cost a page, so every failure here is silent.
// Writes are rate-limited: search-as-you-type would otherwise rewrite the whole
// plist on every keystroke.
static NSTimeInterval gTitleCacheSavedAt = 0;

static void SaveTitleCacheToDisk(BOOL force) {
    NSString *path = TitleCachePath();
    if (!path) return;
    NSTimeInterval now = [NSDate timeIntervalSinceReferenceDate];
    if (!force && gTitleCacheSavedAt > 0 && (now - gTitleCacheSavedAt) < 10.0) return;

    [gTitleInfoLock lock];
    if ([gTitleInfo count] > 300) {
        // Keep it small: the newest entries matter, and this is a shortcut for
        // titles that are about to be opened, not a library.
        NSArray *keys = [gTitleInfo allKeys];
        for (NSUInteger i = 0; i + 200 < [keys count]; i++) {
            [gTitleInfo removeObjectForKey:[keys objectAtIndex:i]];
        }
    }
    NSDictionary *snapshot = [NSDictionary dictionaryWithDictionary:gTitleInfo];
    [gTitleInfoLock unlock];
    if (![snapshot count]) return;

    NSData *data = [NSPropertyListSerialization dataFromPropertyList:snapshot
                                                             format:NSPropertyListBinaryFormat_v1_0
                                                   errorDescription:NULL];
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    [d setObject:@"titlecache" forKey:@"event"];
    [d setObject:@"save" forKey:@"op"];
    [d setObject:ProbeISO8601() forKey:@"ts"];
    [d setObject:[NSNumber numberWithUnsignedInteger:[snapshot count]] forKey:@"entries"];
    [d setObject:[NSNumber numberWithUnsignedInteger:[data length]] forKey:@"bytes"];
    if (!data) {
        [d setObject:@"plist encode failed" forKey:@"reason"];
        ProbeEmit(d);
        return;
    }
    [[NSFileManager defaultManager] createDirectoryAtPath:[path stringByDeletingLastPathComponent]
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:NULL];
    BOOL ok = [data writeToFile:path atomically:YES];
    if (ok) gTitleCacheSavedAt = now;
    if (!ok) [d setObject:@"write failed" forKey:@"reason"];
    ProbeEmit(d);
}

// A title route with nothing live must still answer for the page that is open.
// `tconst` is all that is certainly known; every other field stays missing.
static NSDictionary *BlankTitleInfo(NSString *tconst) {
    return [NSDictionary dictionaryWithObject:(tconst ? tconst : @"") forKey:@"tconst"];
}

static void TitleInfoInit(void) {
    if (gTitleInfo) return;
    gTitleInfo = [[NSMutableDictionary alloc] init];
    gTitleInfoLock = [[NSLock alloc] init];
    gTitleFetchLock = [[NSRecursiveLock alloc] init];
    LoadTitleCacheFromDisk();
}

// The last title route answered, but only while it is still the page being
// opened. A stale one would attach another film's cast to this header.
static NSString *LastTitleTconstIfFresh(void);


static NSString *SuggestionString(id v) {
    if ([v isKindOfClass:[NSString class]]) return v;
    if ([v isKindOfClass:[NSNumber class]]) return [v stringValue];
    return nil;
}

// The API hands out the original poster (2100x3156, 3.7 MB measured on this
// device). The 2012 layout wants 336x500, so ask the same object for the
// `_SX400` variant instead. Any other URL shape is returned untouched.
// This app predates every image host we can reach: it only ever asks
// ia.media-imdb.com over plain http, and that origin is dead. URLs are rewritten
// onto that host anyway and the tweak's image route relays the real bytes from
// whichever https origin serves them — no image was ever requested while the
// payload carried m.media-amazon.com / image.tmdb.org URLs.
static NSString *ImageURLForApp(NSString *url) {
    if (![url isKindOfClass:[NSString class]] || ![url length]) return url;
    NSRange r = [url rangeOfString:@"/images/"];
    if (r.location == NSNotFound) return url;
    return [@"http://ia.media-imdb.com" stringByAppendingString:[url substringFromIndex:r.location]];
}

static NSString *PosterThumbURL(NSString *url) {
    if (![url isKindOfClass:[NSString class]]) return url;
    NSString *thumb = [url hasSuffix:@"_V1_.jpg"]
        ? [url stringByReplacingOccurrencesOfString:@"_V1_.jpg"
                                         withString:@"_V1_SX400.jpg"
                                            options:NSBackwardsSearch
                                              range:NSMakeRange(0, [url length])]
        : url;
    return ImageURLForApp(thumb);
}

// One suggestion entry -> the fields a title page needs.
static NSMutableDictionary *TitleInfoFromEntry(NSDictionary *e) {
    if (![e isKindOfClass:[NSDictionary class]]) return nil;
    NSString *tid = SuggestionString([e objectForKey:@"id"]);
    NSString *name = SuggestionString([e objectForKey:@"l"]);
    if (![tid hasPrefix:@"tt"] || ![name length]) return nil;

    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    [info setObject:tid forKey:@"tconst"];
    [info setObject:name forKey:@"title"];

    NSString *year = SuggestionString([e objectForKey:@"y"]);
    if (![year length]) year = SuggestionString([e objectForKey:@"tl"]);
    if ([year length]) [info setObject:year forKey:@"year"];

    NSString *type = SuggestionString([e objectForKey:@"q"]);
    if ([type length]) [info setObject:type forKey:@"type"];

    // `s` is the principal cast, comma separated: "Keanu Reeves, Laurence
    // Fishburne". Two names is what the API returns for most titles.
    NSMutableArray *stars = [NSMutableArray array];
    NSString *cast = SuggestionString([e objectForKey:@"s"]);
    if ([cast length]) {
        for (NSString *raw in [cast componentsSeparatedByString:@","]) {
            NSString *n = [raw stringByTrimmingCharactersInSet:
                           [NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if ([n length]) [stars addObject:n];
        }
    }
    [info setObject:stars forKey:@"stars"];

    id img = [e objectForKey:@"i"];
    if ([img isKindOfClass:[NSDictionary class]]) {
        NSString *u = SuggestionString([img objectForKey:@"imageUrl"]);
        if (![u length]) u = SuggestionString([img objectForKey:@"url"]);
        if ([u length]) {
            [info setObject:PosterThumbURL(u) forKey:@"poster"];
            id w = [img objectForKey:@"width"];
            id h = [img objectForKey:@"height"];
            if ([w isKindOfClass:[NSNumber class]]) [info setObject:w forKey:@"width"];
            if ([h isKindOfClass:[NSNumber class]]) [info setObject:h forKey:@"height"];
        }
    }
    return info;
}

// Keeps the entries of any suggestion answer the app itself receives. Bounded:
// a search session is a handful of results, and the map is only a shortcut for
// titles that are about to be opened.
static void CacheSuggestionBody(NSData *body) {
    if (![body length]) return;
    NSData *json = body;
    // The old sg host answers JSONP: imdb$prefix({...}). Only unwrap when the
    // body is not already JSON — a suggestion set can legitimately contain a
    // "(" ("Michael Douglas (I)"), and cutting at the first one corrupts it.
    NSString *text = [[[NSString alloc] initWithData:body encoding:NSUTF8StringEncoding] autorelease];
    if (text && ![text hasPrefix:@"{"] && ![text hasPrefix:@"["] &&
        [text rangeOfString:@"imdb$"].location != NSNotFound) {
        NSRange open = [text rangeOfString:@"("];
        NSRange close = [text rangeOfString:@")" options:NSBackwardsSearch];
        if (open.location != NSNotFound && close.location != NSNotFound &&
            close.location > open.location) {
            json = [[text substringWithRange:NSMakeRange(open.location + 1,
                                                         close.location - open.location - 1)]
                    dataUsingEncoding:NSUTF8StringEncoding];
        }
    }

    id root = [NSJSONSerialization JSONObjectWithData:json options:0 error:NULL];
    NSArray *entries = nil;
    if ([root isKindOfClass:[NSDictionary class]]) entries = [root objectForKey:@"d"];
    else if ([root isKindOfClass:[NSArray class]]) entries = root;
    if (![entries isKindOfClass:[NSArray class]]) return;

    TitleInfoInit();
    [gTitleInfoLock lock];
    if ([gTitleInfo count] > 400) [gTitleInfo removeAllObjects];
    for (id e in entries) {
        NSMutableDictionary *info = TitleInfoFromEntry(e);
        if (info) [gTitleInfo setObject:info forKey:[info objectForKey:@"tconst"]];
    }
    [gTitleInfoLock unlock];
}

// 30 days. Long enough that a normal viewer never pays twice, short enough that
// a bad or outdated answer cannot stick for the life of the install.
static const long long kTitleInfoTTL = 30 * 24 * 3600;

// A suggestion entry is a seed, not an answer. CacheSuggestionBody writes one for
// every search result, and those carry title/year/stars but no plot, cast or
// rating. Serving one as the page is what left a tapped title with "no
// information at all" while the log said `title_source=cache`; OMDb was never
// asked because the cache looked warm.
static NSDictionary *CachedSuggestionEntry(NSString *tconst) {
    if (![tconst length]) return nil;
    TitleInfoInit();
    [gTitleInfoLock lock];
    NSDictionary *raw = [[gTitleInfo objectForKey:tconst] retain];
    [gTitleInfoLock unlock];
    return [raw autorelease];
}

// Only an entry that actually reached a live source carries `fetched`, so only
// that one may be served as-is.
static NSDictionary *CachedTitleInfo(NSString *tconst) {
    if (![tconst length]) return nil;
    TitleInfoInit();

    NSDictionary *hit = nil;
    BOOL expired = NO;
    [gTitleInfoLock lock];
    NSDictionary *raw = [[gTitleInfo objectForKey:tconst] retain];
    if (raw && ![raw objectForKey:@"fetched"]) {
        [raw release];
        raw = nil;
    }
    if (raw) {
        id stamp = [raw objectForKey:@"fetched"];
        // An entry without `tmdbMeta` was written before the overview and the
        // wide backdrop were kept from the /find answer, so it would answer a
        // blank Overview and a poster in the banner for 30 days. Same lesson as
        // the home cache in 4.40: a cache fresher than the code that fills it is
        // stale.
        BOOL oldShape = ([[raw objectForKey:@"tmdbMeta"] intValue] < kTmdbMetaVersion) ||
                        ![[raw objectForKey:@"tmdbRegion"] isEqual:Region()] ||
                        ([[raw objectForKey:@"tmdbKind"] isEqual:@"tv"] && ![raw objectForKey:@"tvSeasons"]);
        if (oldShape ||
            ([stamp respondsToSelector:@selector(longLongValue)] &&
             (long long)time(NULL) - [stamp longLongValue] > kTitleInfoTTL)) {
            expired = YES;
            [gTitleInfo removeObjectForKey:tconst];
        } else {
            hit = [raw retain];
        }
    }
    [gTitleInfoLock unlock];

    if (expired) {
        ProbeEmit([NSDictionary dictionaryWithObjectsAndKeys:
                   @"titlecache", @"event", @"expire", @"op",
                   tconst, @"tconst", ProbeISO8601(), @"ts", nil]);
        SaveTitleCacheToDisk(YES);
    }
    if (raw) [raw release];
    return [hit autorelease];
}

static NSMutableDictionary *PosterImageFromInfo(NSDictionary *info) {
    NSString *poster = [info objectForKey:@"poster"];
    if (![poster length]) return nil;
    NSMutableDictionary *img = [NSMutableDictionary dictionary];
    [img setObject:poster forKey:@"url"];
    id w = [info objectForKey:@"width"];
    id h = [info objectForKey:@"height"];
    [img setObject:(w ? w : [NSNumber numberWithInt:336]) forKey:@"width"];
    [img setObject:(h ? h : [NSNumber numberWithInt:500]) forKey:@"height"];
    return img;
}

// The 2012 person shape: { name: { name, image? } }. `nconst` is unknown here
// and is left out rather than guessed.
// `nconst` is present-but-empty for the same reason as `char`: the aux
// controller's credits set is fed with -addObject:, and a missing key is nil.
static NSDictionary *PersonFromName(NSString *n) {
    return [NSDictionary dictionaryWithObjectsAndKeys:
            n, @"name", @"", @"nconst", nil];
}


// The archived cast entries always carry `char`, and the aux controller builds
// its credits set with -addObject: on that value. A missing key reads as nil and
// aborts the app (-[__NSSetM addObject:]: object cannot be nil — the crash on
// every tap when the cast came from OMDb instead of the archive). Empty string
// when the character is unknown, never an absent key.
static NSMutableArray *CastFromStars(NSArray *stars) {
    NSMutableArray *out = [NSMutableArray array];
    for (id n in stars) {
        if (![n isKindOfClass:[NSString class]]) continue;
        [out addObject:[NSDictionary dictionaryWithObjectsAndKeys:
                        @"", @"char", PersonFromName(n), @"name", nil]];
    }
    return out;
}

// --- synthetic ids ----------------------------------------------------------
// TMDB answers with its own ids, and every tap-through in the app needs an IMDb
// id. FetchHTTPS is serialised (concurrent CFNetwork crashed, see FetchHTTPS), so
// resolving each id up front would hold a page for seconds. Instead the TMDB id
// travels inside an id the app accepts: `nm99` + 8 digits is TMDB person <n>,
// `tt99` + 8 digits a TMDB movie, `tt98` + 8 digits a TMDB series. Real IMDb ids
// are `nm`/`tt` + 7 or 8 digits, so a 12-character id with these prefixes is
// never a real one. A synthetic title is resolved to its real tconst once, when
// it is opened; a synthetic name never needs resolving, TMDB answers by its id.
static NSString *SyntheticId(NSString *prefix, id tmdbId) {
    if (![tmdbId respondsToSelector:@selector(longLongValue)]) return @"";
    long long n = [tmdbId longLongValue];
    if (n <= 0 || n > 99999999LL) return @"";
    return [NSString stringWithFormat:@"%@%08lld", prefix, n];
}

static NSString *SyntheticNconst(id personId) { return SyntheticId(@"nm99", personId); }

static NSString *SyntheticTconst(NSString *kind, id tmdbId) {
    return SyntheticId([kind isEqualToString:@"tv"] ? @"tt98" : @"tt99", tmdbId);
}

// The TMDB id inside a synthetic id with this prefix, or nil.
static NSString *TmdbIdFromSynthetic(NSString *ident, NSString *prefix) {
    if (![ident isKindOfClass:[NSString class]] || [ident length] != 12 || ![ident hasPrefix:prefix]) return nil;
    for (NSUInteger i = 4; i < 12; i++) {
        unichar c = [ident characterAtIndex:i];
        if (c < '0' || c > '9') return nil;
    }
    return [[NSNumber numberWithLongLong:[[ident substringFromIndex:4] longLongValue]] stringValue];
}

// The archive's cast entry is {char, name:{nconst,name,image}}. TMDB supplies the
// character and a headshot per person; the suggestion API's principal cast is
// the fallback when TMDB has nothing, so the row is never empty for a known
// title.
// image.tmdb.org/t/p/<size>/<file> -> ia.media-imdb.com/images/tmdb/<file>,
// which the image route relays (the app sizes and crops IMDb image URLs).
static NSString *TmdbAppImageURL(id img) {
    if (![img isKindOfClass:[NSString class]] || ![img length]) return nil;
    NSRange tp = [(NSString *)img rangeOfString:@"/t/p/"];
    if (tp.location != NSNotFound) {
        NSString *tail = [(NSString *)img substringFromIndex:tp.location + 5];
        NSRange slash = [tail rangeOfString:@"/"];
        if (slash.location != NSNotFound)
            return [@"http://ia.media-imdb.com/images/tmdb/" stringByAppendingString:[tail substringFromIndex:slash.location + 1]];
    }
    return ImageURLForApp((NSString *)img);
}

// TMDB directors or writers (tmdbDirectors / tmdbWriters), or the title's names
// when TMDB had none, as people the app can open: {name, nconst[, image,
// job]}.
static NSMutableArray *CrewPeople(NSDictionary *info, NSString *tmdbKey, NSString *namesKey) {
    NSMutableArray *out = [NSMutableArray array];
    id dirs = [info objectForKey:tmdbKey];
    if ([dirs isKindOfClass:[NSArray class]]) {
        for (id p in dirs) {
            if (![p isKindOfClass:[NSDictionary class]] || ![[p objectForKey:@"name"] length]) continue;
            NSMutableDictionary *person = [NSMutableDictionary dictionaryWithObjectsAndKeys:
                                           [p objectForKey:@"name"], @"name",
                                           SyntheticNconst([p objectForKey:@"tmdbId"]), @"nconst", nil];
            NSString *url = TmdbAppImageURL([p objectForKey:@"image"]);
            if (url) [person setObject:[NSDictionary dictionaryWithObjectsAndKeys:url, @"url",
                                        [NSNumber numberWithInt:185], @"width",
                                        [NSNumber numberWithInt:278], @"height", nil] forKey:@"image"];
            if ([[p objectForKey:@"job"] length]) [person setObject:[p objectForKey:@"job"] forKey:@"job"];
            [out addObject:person];
        }
    }
    if ([out count]) return out;
    for (id n in ([[info objectForKey:namesKey] isKindOfClass:[NSArray class]] ? [info objectForKey:namesKey] : [NSArray array])) {
        if ([n isKindOfClass:[NSString class]]) [out addObject:PersonFromName(n)];
    }
    return out;
}

static NSMutableArray *DirectorPeople(NSDictionary *info) { return CrewPeople(info, @"tmdbDirectors", @"directors"); }
static NSMutableArray *WriterPeople(NSDictionary *info) { return CrewPeople(info, @"tmdbWriters", @"writers"); }

// Writers as the title page lists them: {attr: "(screenplay)", name: person}.
// Every archived entry carries `attr`, so it is always present, empty when
// the job is unknown.
static NSMutableArray *WriterSummary(NSDictionary *info) {
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *person in WriterPeople(info)) {
        NSString *job = [person objectForKey:@"job"];
        NSMutableDictionary *pn = [NSMutableDictionary dictionaryWithDictionary:person];
        [pn removeObjectForKey:@"job"];
        [out addObject:[NSDictionary dictionaryWithObjectsAndKeys:
                        ([job length] ? [NSString stringWithFormat:@"(%@)", job] : @""), @"attr", pn, @"name", nil]];
    }
    return out;
}

static NSMutableArray *DirectorSummary(NSDictionary *info) {
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *person in DirectorPeople(info)) [out addObject:[NSDictionary dictionaryWithObject:person forKey:@"name"]];
    return out;
}

static NSMutableArray *CastEntriesFromInfo(NSDictionary *info) {
    NSMutableArray *out = [NSMutableArray array];
    id tmdb = [info objectForKey:@"tmdbCast"];
    if ([tmdb isKindOfClass:[NSArray class]]) {
        for (id p in (NSArray *)tmdb) {
            if (![p isKindOfClass:[NSDictionary class]]) continue;
            NSString *n = [p objectForKey:@"name"];
            if (![n isKindOfClass:[NSString class]] || ![n length]) continue;
            NSMutableDictionary *person = [NSMutableDictionary dictionary];
            [person setObject:n forKey:@"name"];
            // Present even when unknown: the aux controller adds it with -addObject:.
            [person setObject:SyntheticNconst([p objectForKey:@"tmdbId"]) forKey:@"nconst"];
            id img = [p objectForKey:@"image"];
            if ([img isKindOfClass:[NSString class]] && [img length]) {
                // image.tmdb.org -> ia.media-imdb.com/images/tmdb/<file>, which
                // the image route relays from TMDB.
                NSString *appURL = nil;
                NSRange tmdb = [(NSString *)img rangeOfString:@"/t/p/" ];
                if (tmdb.location != NSNotFound) {
                    NSString *tail = [(NSString *)img substringFromIndex:tmdb.location + 5];
                    NSRange slash = [tail rangeOfString:@"/"];
                    if (slash.location != NSNotFound) {
                        appURL = [@"http://ia.media-imdb.com/images/tmdb/"
                                  stringByAppendingString:[tail substringFromIndex:slash.location + 1]];
                    }
                }
                if (!appURL) appURL = ImageURLForApp((NSString *)img);
                [person setObject:[NSDictionary dictionaryWithObjectsAndKeys:
                                   appURL, @"url",
                                   [NSNumber numberWithInt:185], @"width",
                                   [NSNumber numberWithInt:278], @"height", nil]
                           forKey:@"image"];
            }
            NSString *character = [p objectForKey:@"character"];
            [out addObject:[NSDictionary dictionaryWithObjectsAndKeys:
                            ([character isKindOfClass:[NSString class]] ? character : @""), @"char",
                            person, @"name", nil]];
        }
    }
    if ([out count]) return out;
    NSArray *stars = [info objectForKey:@"stars"];
    return CastFromStars([stars isKindOfClass:[NSArray class]] ? stars : [NSArray array]);
}


// --- your ratings ------------------------------------------------------------
// Ratings made while signed in to the pretend account, kept on the device in the
// app's Documents: tconst -> the IMAppTitle the rating history lists, plus
// user_rating and rating_date. IMDb's servers are gone, so this is the account.
static NSString *RatingsPath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/imdb-revival-ratings.plist"];
}

static NSMutableDictionary *gRatings = nil;

static NSMutableDictionary *RatingsLocked(void) {
    if (!gRatings) {
        NSDictionary *disk = [NSDictionary dictionaryWithContentsOfFile:RatingsPath()];
        gRatings = [[NSMutableDictionary alloc] initWithDictionary:(disk ? disk : [NSDictionary dictionary])];
    }
    return gRatings;
}

static NSDictionary *RatingEntry(NSString *tconst) {
    if (![tconst length]) return nil;
    @synchronized([NSFileManager class]) {
        return [[[RatingsLocked() objectForKey:tconst] retain] autorelease];
    }
}

// An import changes hundreds of entries; writing a 400 KB plist after each
// one took minutes on an iPhone 4S. Between BeginStoreBatch and
// EndStoreBatch the stores are changed in memory and written once at the end.
// Guarded by the same lock as the stores.
static int gStoreBatch = 0;
static BOOL gRatingsDirty = NO, gWatchlistDirty = NO;
static NSString *WatchlistPath(void);
static NSMutableDictionary *WatchlistLocked(void);

static void SaveRatingsLocked(void) {
    if (gStoreBatch) gRatingsDirty = YES;
    else [RatingsLocked() writeToFile:RatingsPath() atomically:YES];
}

static void BeginStoreBatch(void) {
    @synchronized([NSFileManager class]) { gStoreBatch++; }
}

static void EndStoreBatch(void) {
    @synchronized([NSFileManager class]) {
        if (gStoreBatch > 0) gStoreBatch--;
        if (gStoreBatch) return;
        if (gRatingsDirty) [RatingsLocked() writeToFile:RatingsPath() atomically:YES];
        if (gWatchlistDirty) [WatchlistLocked() writeToFile:WatchlistPath() atomically:YES];
        gRatingsDirty = gWatchlistDirty = NO;
    }
}

static void SetRatingEntry(NSString *tconst, NSDictionary *entry) {
    if (![tconst length]) return;
    @synchronized([NSFileManager class]) {
        if (entry) [RatingsLocked() setObject:entry forKey:tconst];
        else [RatingsLocked() removeObjectForKey:tconst];
        SaveRatingsLocked();
    }
}

static NSArray *AllRatingEntries(void) {
    @synchronized([NSFileManager class]) {
        return [RatingsLocked() allValues];
    }
}

// Your watchlist, kept on the device: { modified: epoch seconds, items: {
// tconst: entry } }. An entry is a ratings-style title entry (title, year,
// type, rating, num_votes, image) plus `added` (epoch seconds) and `source`:
// "app" until Simkl has it, then "simkl". IMDb keeps its own copy in its
// database and reloads it from the watchlist routes when `modified` moves.
static NSString *WatchlistPath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/imdb-revival-watchlist.plist"];
}

static NSMutableDictionary *gWatchlist = nil;

static NSMutableDictionary *WatchlistLocked(void) {
    if (!gWatchlist) {
        NSDictionary *disk = [NSDictionary dictionaryWithContentsOfFile:WatchlistPath()];
        gWatchlist = [[NSMutableDictionary alloc] initWithDictionary:(disk ? disk : [NSDictionary dictionary])];
        NSDictionary *items = [gWatchlist objectForKey:@"items"];
        [gWatchlist setObject:[NSMutableDictionary dictionaryWithDictionary:
                               ([items isKindOfClass:[NSDictionary class]] ? items : [NSDictionary dictionary])]
                       forKey:@"items"];
    }
    return gWatchlist;
}

static NSDictionary *WatchlistEntry(NSString *tconst) {
    if (![tconst length]) return nil;
    @synchronized([NSFileManager class]) {
        return [[[[WatchlistLocked() objectForKey:@"items"] objectForKey:tconst] retain] autorelease];
    }
}

static void SetWatchlistEntry(NSString *tconst, NSDictionary *entry) {
    if (![tconst length]) return;
    @synchronized([NSFileManager class]) {
        NSMutableDictionary *items = [WatchlistLocked() objectForKey:@"items"];
        if (entry) [items setObject:entry forKey:tconst];
        else [items removeObjectForKey:tconst];
        [WatchlistLocked() setObject:[NSNumber numberWithDouble:[[NSDate date] timeIntervalSince1970]] forKey:@"modified"];
        if (gStoreBatch) gWatchlistDirty = YES;
        else [WatchlistLocked() writeToFile:WatchlistPath() atomically:YES];
    }
}

static NSArray *AllWatchlistEntries(void) {
    @synchronized([NSFileManager class]) {
        return [[WatchlistLocked() objectForKey:@"items"] allValues];
    }
}

static NSTimeInterval WatchlistModified(void) {
    @synchronized([NSFileManager class]) {
        return [[WatchlistLocked() objectForKey:@"modified"] doubleValue];
    }
}

// Your Check-Ins: what you watched, newest first. Entries are ratings-style
// title entries plus `added` (epoch seconds) and, for an episode, `episode`
// ("S6 E4"). With Simkl connected this is your Simkl watch history; a check-in
// made here shows at once and stays until Simkl has it.
static NSString *CheckinsPath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/imdb-revival-checkins.plist"];
}

static NSMutableArray *gCheckins = nil;

static NSMutableArray *CheckinsLocked(void) {
    if (!gCheckins) {
        NSArray *disk = [NSArray arrayWithContentsOfFile:CheckinsPath()];
        gCheckins = [[NSMutableArray alloc] initWithArray:(disk ? disk : [NSArray array])];
    }
    return gCheckins;
}

static NSArray *AllCheckins(void) {
    @synchronized([NSFileManager class]) {
        return [NSArray arrayWithArray:CheckinsLocked()];
    }
}

static void SetCheckins(NSArray *items) {
    @synchronized([NSFileManager class]) {
        [CheckinsLocked() setArray:items];
        [CheckinsLocked() writeToFile:CheckinsPath() atomically:YES];
    }
}

static void AddCheckin(NSDictionary *e) {
    @synchronized([NSFileManager class]) {
        [CheckinsLocked() insertObject:e atIndex:0];
        while ([CheckinsLocked() count] > 200) [CheckinsLocked() removeLastObject];
        [CheckinsLocked() writeToFile:CheckinsPath() atomically:YES];
    }
}

// Your Letterboxd reviews, by real tconst: {text, date, rating}. Written by the
// Letterboxd sync into its state file; read here for the title page's User
// Reviews, where your review comes first.
static NSString *LetterboxdStatePath(void);
static NSString *LetterboxdUser(void);
static NSString *ReviewSummary(NSString *text);
static NSDictionary *gLbReviews = nil;

static void SetLetterboxdReviews(NSDictionary *reviews) {
    @synchronized([NSFileManager class]) {
        [gLbReviews release];
        gLbReviews = [reviews copy];
    }
}

static NSDictionary *MyLetterboxdComment(NSString *tconst) {
    if (![tconst length]) return nil;
    NSString *user = LetterboxdUser();
    if (!user) return nil;
    NSDictionary *r = nil;
    @synchronized([NSFileManager class]) {
        if (!gLbReviews) {
            NSDictionary *st = [NSDictionary dictionaryWithContentsOfFile:LetterboxdStatePath()];
            gLbReviews = [([st objectForKey:@"reviews"] ? [st objectForKey:@"reviews"] : [NSDictionary dictionary]) copy];
        }
        r = [[[gLbReviews objectForKey:tconst] retain] autorelease];
    }
    NSString *text = [r objectForKey:@"text"];
    if (![text length]) return nil;
    NSMutableDictionary *c = [NSMutableDictionary dictionary];
    [c setObject:user forKey:@"user_name"];
    [c setObject:@"Letterboxd" forKey:@"user_location"];
    [c setObject:text forKey:@"text"];
    [c setObject:ReviewSummary(text) forKey:@"summary"];
    [c setObject:@"G" forKey:@"status"];
    if ([[r objectForKey:@"date"] length]) [c setObject:[r objectForKey:@"date"] forKey:@"date"];
    if ([[r objectForKey:@"rating"] integerValue] > 0) [c setObject:[r objectForKey:@"rating"] forKey:@"user_rating"];
    return c;
}

// The suggestion API knows five things: name, year, type, principal cast and
// poster. Everything else in the fixture would be Fight Club's plot, quote and
// reviews under another film's name, so those keys are emptied rather than
// kept. `has` gates whole widgets, so it is emptied with them.
// The region's own rating, else the title's US one only when the region is the US:
// a US "PG-13" on a Philippine page reads as an MTRCB rating, so it is left out.
static NSString *CertificateFor(NSDictionary *info) {
    NSString *c = [info objectForKey:@"regionCert"];
    if ([c isKindOfClass:[NSString class]] && [c length]) return c;
    if (![[info objectForKey:@"tmdbRegion"] isEqual:@"US"] && [info objectForKey:@"tmdbRegion"]) return nil;
    c = [info objectForKey:@"certificate"];
    return ([c isKindOfClass:[NSString class]] && [c length] && ![c isEqualToString:@"N/A"]) ? c : nil;
}

static void ApplyTitleInfoToTitleData(NSMutableDictionary *d, NSDictionary *info) {
    if (!d || !info) return;
    // Written unconditionally: when the page is answered for its tconst alone,
    // these must be empty rather than keep the fixture's film.
    [d setObject:([info objectForKey:@"tconst"] ? [info objectForKey:@"tconst"] : @"") forKey:@"tconst"];
    [d setObject:([info objectForKey:@"title"] ? [info objectForKey:@"title"] : @"") forKey:@"title"];
    [d setObject:([info objectForKey:@"year"] ? [info objectForKey:@"year"] : @"") forKey:@"year"];
    [d setObject:([info objectForKey:@"type"] ? [info objectForKey:@"type"] : @"") forKey:@"type"];

    NSMutableDictionary *img = PosterImageFromInfo(info);
    if (img) {
        [d setObject:img forKey:@"image"];
        [d setObject:[NSArray arrayWithObject:
                      [NSDictionary dictionaryWithObject:img forKey:@"image"]]
              forKey:@"photos"];
    } else {
        [d removeObjectForKey:@"image"];
        [d setObject:[NSArray array] forKey:@"photos"];
    }

    [d setObject:CastEntriesFromInfo(info) forKey:@"cast_summary"];

    for (NSString *k in [NSArray arrayWithObjects:@"directors_summary", @"writers_summary",
                         @"genres", @"has", nil]) {
        [d setObject:[NSArray array] forKey:k];
    }
    for (NSString *k in [NSArray arrayWithObjects:@"plot", @"best_plot", @"quote", @"trivium",
                         @"goof", @"news", nil]) {
        [d setObject:[NSDictionary dictionary] forKey:k];
    }
    for (NSString *k in [NSArray arrayWithObjects:@"rating", @"num_votes", @"certificate",
                         @"release_date", @"runtime", @"tagline", @"user_comment",
                         @"metascore", nil]) {
        [d removeObjectForKey:k];
    }
    NSDictionary *trailerRes = TrailerResourceFromInfo(info);
    if (trailerRes) [d setObject:trailerRes forKey:@"trailer"];
    else [d removeObjectForKey:@"trailer"];

    // --- the synopsis ---------------------------------------------------------
    // TMDB's overview, carried by the details answer the cast row already
    // needs, is what the Overview row and the Storyline page draw.
    NSString *plot = [info objectForKey:@"plot"];
    if (![plot isKindOfClass:[NSString class]] || ![plot length]) {
        plot = [info objectForKey:@"overview"];
    }
    if ([plot isKindOfClass:[NSString class]] && [plot length]) {
        [d setObject:[NSDictionary dictionaryWithObjectsAndKeys:
                      plot, @"outline", @"", @"more", nil] forKey:@"plot"];
        [d setObject:[NSDictionary dictionaryWithObjectsAndKeys:
                      plot, @"outline", [NSNumber numberWithInt:0], @"total_summaries",
                      @"", @"more", nil] forKey:@"best_plot"];
    }
    if ([info objectForKey:@"rating"]) [d setObject:[info objectForKey:@"rating"] forKey:@"rating"];
    if ([info objectForKey:@"votes"]) [d setObject:[info objectForKey:@"votes"] forKey:@"num_votes"];

    // User Reviews: the first TMDB review is the teaser, and `has` names the
    // list so the widget shows.
    // A page opened by a synthetic id keeps the real one alongside.
    NSString *realT = [info objectForKey:@"realTconst"] ? [info objectForKey:@"realTconst"] : [info objectForKey:@"tconst"];
    NSArray *reviews = [info objectForKey:@"reviews"];
    NSDictionary *own = MyLetterboxdComment(realT);
    if (own || ([reviews isKindOfClass:[NSArray class]] && [reviews count])) {
        [d setObject:(own ? own : [reviews objectAtIndex:0]) forKey:@"user_comment"];
        [d setObject:[NSArray arrayWithObject:@"user_comments"] forKey:@"has"];
    }
    // A series' seasons: with them the Episode Guide row shows.
    NSArray *tvSeasons = [info objectForKey:@"tvSeasons"];
    if ([tvSeasons isKindOfClass:[NSArray class]] && [tvSeasons count]) [d setObject:tvSeasons forKey:@"seasons"];
    else [d removeObjectForKey:@"seasons"];

    // Your rating, from the device's ratings store (IMTitleUserData reads "user").
    NSDictionary *mine = RatingEntry(realT);
    if ([mine objectForKey:@"user_rating"]) {
        [d setObject:[NSDictionary dictionaryWithObjectsAndKeys:
                      [mine objectForKey:@"user_rating"], @"user_rating",
                      @"ur00000001", @"user_uconst", nil] forKey:@"user"];
    } else {
        [d removeObjectForKey:@"user"];
    }

    NSArray *genres = [info objectForKey:@"genres"];
    if ([genres isKindOfClass:[NSArray class]] && [genres count]) {
        NSMutableArray *g = [NSMutableArray array];
        for (id s in genres) {
            if ([s isKindOfClass:[NSString class]]) {
                [g addObject:[NSDictionary dictionaryWithObject:s forKey:@"str"]];
            }
        }
        if ([g count]) [d setObject:g forKey:@"genres"];
    }

    if ([info objectForKey:@"runtime"]) {
        [d setObject:[NSDictionary dictionaryWithObject:[info objectForKey:@"runtime"]
                                                 forKey:@"time"]
              forKey:@"runtime"];
    }
    NSString *cert = CertificateFor(info);
    if (cert) {
        [d setObject:[NSDictionary dictionaryWithObjectsAndKeys:
                      cert, @"certificate", @"", @"attr", nil] forKey:@"certificate"];
    }
    NSString *released = [info objectForKey:@"released"];
    if ([released isKindOfClass:[NSString class]] && [released length]) {
        [d setObject:[NSDictionary dictionaryWithObject:released forKey:@"normal"]
              forKey:@"release_date"];
    }

    NSArray *dirSummary = DirectorSummary(info);
    if ([dirSummary count]) [d setObject:dirSummary forKey:@"directors_summary"];
    NSArray *wrSummary = WriterSummary(info);
    if ([wrSummary count]) [d setObject:wrSummary forKey:@"writers_summary"];
}

// The title page's zulu half (IMTitleMaindetailsZuluResponse) is parsed from the
// title-auxiliary body, and its `responseData` is the WHOLE body (`rawData`), not
// `resource`. Its getters read a newer schema than the 2012 `data` block:
//   image   -> base.image {url,width,height}   (the poster widget's only gate)
//   title   -> base.title      year -> base.year      runtime -> base.runningTimeInMinutes
//   rating  -> ratings.rating  numberOfVotes -> ratings.ratingCount
//   plotOutline -> plot.outline.text   plotSummary -> plot.summaries[0].text
// `+[IMTitlePagePosterWidget shouldShowWidgetWithData:widgetArgs:]` is
// `[data image] != nil`, and the aggregated model's `image` is `[[self zulu] image]`,
// so without `base.image` at the top level the poster widget is never created.
// `base.id` is left out: `identifier` splits it on "/" and indexes the parts.
static NSNumber *ZuluNumber(id v) {
    if ([v isKindOfClass:[NSNumber class]]) return v;
    if (![v isKindOfClass:[NSString class]]) return nil;
    NSString *s = [(NSString *)v stringByReplacingOccurrencesOfString:@"," withString:@""];
    double d = [s doubleValue];
    return d > 0 ? [NSNumber numberWithDouble:d] : nil;
}

// TMDB stills as photo entries. `id` is left out: IMImageDetail's `link` splits
// it on "/" (count-checked), and there is no real IMDb media id to give.
static NSArray *TitlePhotoImagesFromInfo(NSDictionary *info) {
    NSMutableArray *out = [NSMutableArray array];
    NSArray *stills = [info objectForKey:@"stills"];
    if (![stills isKindOfClass:[NSArray class]]) return out;
    for (id s in stills) {
        if (![s isKindOfClass:[NSDictionary class]]) continue;
        NSDictionary *img = TmdbImage([s objectForKey:@"file"],
                                      [[s objectForKey:@"width"] integerValue],
                                      [[s objectForKey:@"height"] integerValue]);
        if (img) [out addObject:img];
    }
    return out;
}

// OMDb's "31 Mar 1999" -> "1999-03-31" (IMTitleRelease reads yyyy-MM-dd).
static NSString *ISODateFromOmdb(id v) {
    if (![v isKindOfClass:[NSString class]] || ![(NSString *)v length]) return nil;
    NSDateFormatter *in = [[[NSDateFormatter alloc] init] autorelease];
    [in setLocale:[[[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"] autorelease]];
    [in setDateFormat:@"dd MMM yyyy"];
    NSDate *d = [in dateFromString:v];
    if (!d) return nil;
    NSDateFormatter *out = [[[NSDateFormatter alloc] init] autorelease];
    [out setLocale:[in locale]];
    [out setDateFormat:@"yyyy-MM-dd"];
    return [out stringFromDate:d];
}

// Metacritic as the app's IMMetacriticInfo: IMDb's GraphQL gives the Metascore
// but not how many critics, so reviewCount is 0 (the widget's gate and wording are
// adjusted for that in the IMTitlePageMetascoreWidget hooks). No metacriticUrl:
// metacritic.com does not load on iOS 6, and without a URL the Metacritic
// screen leaves out its "See All Reviews" link.
static NSDictionary *MetacriticFromInfo(NSDictionary *info) {
    NSNumber *score = [info objectForKey:@"metascore"];
    if (![score isKindOfClass:[NSNumber class]] || [score intValue] <= 0) return nil;
    return [NSDictionary dictionaryWithObjectsAndKeys:
            score, @"metaScore",
            [NSNumber numberWithInt:0], @"reviewCount",
            [NSArray array], @"reviews",
            nil];
}

// One TMDB recommendation (FetchTmdbCastMeta's `similar` entry) as a zulu title.
static NSMutableDictionary *ZuluTitleFromSimilar(NSDictionary *e) {
    NSMutableDictionary *t = [NSMutableDictionary dictionary];
    [t setObject:[NSString stringWithFormat:@"/title/%@/", [e objectForKey:@"tconst"]] forKey:@"id"];
    [t setObject:[e objectForKey:@"title"] forKey:@"title"];
    [t setObject:([[e objectForKey:@"kind"] isEqual:@"tv"] ? @"tvSeries" : @"movie") forKey:@"titleType"];
    NSNumber *y = ZuluNumber([e objectForKey:@"year"]);
    if (y) [t setObject:y forKey:@"year"];
    NSDictionary *pimg = [e objectForKey:@"poster"] ? TmdbImage([e objectForKey:@"poster"], 500, 750) : nil;
    if (pimg) [t setObject:pimg forKey:@"image"];
    if ([e objectForKey:@"rating"]) [t setObject:[e objectForKey:@"rating"] forKey:@"rating"];
    if ([e objectForKey:@"votes"]) [t setObject:[e objectForKey:@"votes"] forKey:@"ratingCount"];
    return t;
}

static void ApplyTitleInfoToZuluBody(NSMutableDictionary *body, NSDictionary *info) {
    if (!body || !info) return;
    NSDictionary *meta = MetacriticFromInfo(info);
    if (meta) [body setObject:meta forKey:@"metacriticScore"];
    else [body removeObjectForKey:@"metacriticScore"];
    NSMutableDictionary *base = [NSMutableDictionary dictionary];
    NSString *title = [info objectForKey:@"title"];
    if ([title isKindOfClass:[NSString class]] && [title length]) [base setObject:title forKey:@"title"];
    NSNumber *year = ZuluNumber([info objectForKey:@"year"]);
    if (year) [base setObject:year forKey:@"year"];
    NSNumber *runtime = ZuluNumber([info objectForKey:@"runtime"]);
    if (runtime) [base setObject:runtime forKey:@"runningTimeInMinutes"];
    NSMutableDictionary *img = PosterImageFromInfo(info);
    if (img) [base setObject:img forKey:@"image"];
    // `identifier` splits this on "/"; the real API's form is /title/<tconst>/.
    NSString *tconst = [info objectForKey:@"tconst"];
    if ([tconst length]) [base setObject:[NSString stringWithFormat:@"/title/%@/", tconst] forKey:@"id"];
    // Raw types the app knows: movie, tvSeries, tvMiniSeries, short, video, ...
    BOOL isTV = [[info objectForKey:@"tmdbKind"] isEqual:@"tv"];
    [base setObject:(isTV ? @"tvSeries" : @"movie") forKey:@"titleType"];
    if ([info objectForKey:@"tvEpisodes"]) [base setObject:[info objectForKey:@"tvEpisodes"] forKey:@"numberOfEpisodes"];
    [body setObject:base forKey:@"base"];

    // Storyline and Details (IMGenre, IMTitleRelease, IMTitleRuntime, IMCertificate).
    NSArray *genres = [info objectForKey:@"genres"];
    if ([genres isKindOfClass:[NSArray class]] && [genres count]) [body setObject:genres forKey:@"genres"];
    NSString *rel = [info objectForKey:@"released"];
    NSString *isoDate = ([rel isKindOfClass:[NSString class]] && [rel length] == 10 && [rel characterAtIndex:4] == '-')
                        ? rel : ISODateFromOmdb(rel);
    if (isoDate) {
        [body setObject:[NSDictionary dictionaryWithObjectsAndKeys:isoDate, @"date", nil] forKey:@"release"];
    }
    if (runtime) {
        [body setObject:[NSArray arrayWithObject:
                         [NSDictionary dictionaryWithObject:runtime forKey:@"timeMinutes"]]
                 forKey:@"runningTimes"];
    }
    NSString *cert = CertificateFor(info);
    if (cert) {
        [body setObject:[NSDictionary dictionaryWithObjectsAndKeys:
                         cert, @"certificate", cert, @"rating", @"", @"attr", nil] forKey:@"certificate"];
    }
    NSString *tagline = [info objectForKey:@"tagline"];
    if ([tagline isKindOfClass:[NSString class]] && [tagline length]) {
        [body setObject:tagline forKey:@"tagline"];
        [body setObject:[NSNumber numberWithInt:1] forKey:@"taglineCount"];
    }

    // More Like This: IMZuluTitle {id, title, year, titleType, image, rating, ratingCount}.
    NSMutableArray *sims = [NSMutableArray array];
    for (NSDictionary *e in ([[info objectForKey:@"similar"] isKindOfClass:[NSArray class]]
                             ? [info objectForKey:@"similar"] : [NSArray array])) {
        if (![e isKindOfClass:[NSDictionary class]]) continue;
        [sims addObject:ZuluTitleFromSimilar(e)];
    }
    [body setObject:sims forKey:@"similarities"];

    NSMutableDictionary *ratings = [NSMutableDictionary dictionary];
    NSNumber *rating = ZuluNumber([info objectForKey:@"rating"]);
    if (rating) [ratings setObject:rating forKey:@"rating"];
    NSNumber *votes = ZuluNumber([info objectForKey:@"votes"]);
    if (votes) [ratings setObject:votes forKey:@"ratingCount"];
    [body setObject:ratings forKey:@"ratings"];

    NSString *plot = [info objectForKey:@"plot"];
    if (![plot isKindOfClass:[NSString class]] || ![plot length]) plot = [info objectForKey:@"overview"];
    if ([plot isKindOfClass:[NSString class]] && [plot length]) {
        NSDictionary *text = [NSDictionary dictionaryWithObject:plot forKey:@"text"];
        [body setObject:[NSDictionary dictionaryWithObjectsAndKeys:
                         text, @"outline",
                         [NSArray arrayWithObject:text], @"summaries",
                         [NSNumber numberWithInt:1], @"totalSummaries", nil]
                 forKey:@"plot"];
    } else {
        [body removeObjectForKey:@"plot"];
    }

    // Photos row (IMTitlePagePhotosWidget): `photos.images` is an array of
    // IMImageDetail, whose `image` is the element itself read as IMImageMetadata
    // (`url`, `width`, `height`). The widget's gate is `[data photos] count`.
    NSArray *stills = TitlePhotoImagesFromInfo(info);

    // The banner: `heroImages` is an array of IMImageDetail read the same way
    // (`{url, width, height}`). The main backdrop goes first, then a few stills.
    // Without the titleHeroImages feature flag (app config) the widget ignores it.
    NSMutableArray *hero = [NSMutableArray array];
    NSString *backdrop = [info objectForKey:@"backdrop"];
    NSDictionary *wide = [backdrop length] ? TmdbImage(backdrop, 1280, 720) : nil;
    if (wide) [hero addObject:wide];
    for (NSDictionary *st in stills) {
        if ([hero count] >= kHeroImagesMax) break;
        if (wide && [[st objectForKey:@"url"] isEqualToString:[wide objectForKey:@"url"]]) continue;
        [hero addObject:st];
    }
    [body setObject:hero forKey:@"heroImages"];

    [body setObject:[NSDictionary dictionaryWithObjectsAndKeys:
                     stills, @"images",
                     [NSNumber numberWithUnsignedInteger:[stills count]], @"totalImageCount", nil]
             forKey:@"photos"];
}

// The same values in the shape the config layout reads: one block per widget
// name. Widgets whose content the API cannot confirm stay empty on purpose.
static NSMutableDictionary *TitleWidgetsFromInfo(NSDictionary *info) {
    NSArray *names = [NSArray arrayWithObjects:
                      @"hero", @"titl", @"pstr", @"arate", @"urate", @"meta", @"oplot", @"plotd",
                      @"drct", @"wrt", @"cast", @"phtos", @"plytlr", @"tAwrd", @"t250", @"pulq",
                      @"triv", @"quot", @"goof", @"crzy", @"sndt", @"tgln", @"gnrs", @"rdat",
                      @"lang", @"altt", @"loctn", @"runt", @"altv", @"sims", @"conns", @"imdbWS",
                      @"crev", @"ocrev", nil];
    NSMutableDictionary *widgets = [NSMutableDictionary dictionary];
    for (NSString *n in names) [widgets setObject:[NSDictionary dictionary] forKey:n];

    NSString *title = [info objectForKey:@"title"];
    NSString *year = [info objectForKey:@"year"];
    NSString *type = [info objectForKey:@"type"];
    NSString *poster = [info objectForKey:@"poster"];
    NSMutableDictionary *img = PosterImageFromInfo(info);
    NSArray *stars = [info objectForKey:@"stars"];
    if (![stars isKindOfClass:[NSArray class]]) stars = [NSArray array];

    NSMutableDictionary *hero = [NSMutableDictionary dictionary];
    if (title) [hero setObject:title forKey:@"title"];
    if (year) [hero setObject:year forKey:@"year"];
    if (type) [hero setObject:type forKey:@"type"];
    [hero setObject:[info objectForKey:@"tconst"] forKey:@"tconst"];
    [hero setObject:[NSArray array] forKey:@"genres"];
    // The hero is the wide banner at the top of the page, so it gets TMDB's
    // backdrop — the same field the home carousel draws — with the portrait
    // poster as the fallback and still on the `pstr` widget. A landscape still
    // fills the band; a 2:3 poster in the same slot leaves two empty sides.
    NSString *backdrop = [info objectForKey:@"backdrop"];
    NSDictionary *wide = [backdrop length] ? TmdbImage(backdrop, 1280, 720) : nil;
    if (wide) {
        [hero setObject:wide forKey:@"image"];
        [hero setObject:[wide objectForKey:@"url"] forKey:@"imageURL"];
        if (img) [hero setObject:img forKey:@"poster"];
    } else if (img) {
        [hero setObject:img forKey:@"image"];
        [hero setObject:img forKey:@"poster"];
        [hero setObject:poster forKey:@"imageURL"];
    }
    [widgets setObject:hero forKey:@"hero"];

    NSMutableDictionary *titl = [NSMutableDictionary dictionary];
    if (title) [titl setObject:title forKey:@"title"];
    if (year) [titl setObject:year forKey:@"year"];
    if (type) [titl setObject:type forKey:@"type"];
    [widgets setObject:titl forKey:@"titl"];

    // The poster widget exposes image / imageURL / posterURL as properties and
    // was never handed data before; carry all three spellings again.
    NSMutableDictionary *pstr = [NSMutableDictionary dictionary];
    if (img) {
        [pstr setObject:img forKey:@"image"];
        [pstr setObject:img forKey:@"poster"];
        [pstr setObject:poster forKey:@"imageURL"];
        [pstr setObject:poster forKey:@"posterURL"];
        [pstr setObject:poster forKey:@"url"];
    }
    [widgets setObject:pstr forKey:@"pstr"];

    [widgets setObject:[NSDictionary dictionaryWithObject:CastEntriesFromInfo(info) forKey:@"people"]
                forKey:@"cast"];

    NSMutableDictionary *photos = [NSMutableDictionary dictionary];
    [photos setObject:(img ? [NSArray arrayWithObject:
                              [NSDictionary dictionaryWithObject:img forKey:@"image"]]
                           : [NSArray array])
               forKey:@"photos"];
    [widgets setObject:photos forKey:@"phtos"];

    // Plot and genres come from TMDB; an absent value stays empty rather than
    // borrowing the archived film's. Both spellings of the text are carried:
    // the fixture uses `plot`, the maindetails model names the same field
    // `outline`.
    NSString *plot = [info objectForKey:@"plot"];
    if (![plot isKindOfClass:[NSString class]] || ![plot length]) {
        plot = [info objectForKey:@"overview"];
    }
    if (![plot isKindOfClass:[NSString class]]) plot = @"";
    NSDictionary *plotWidget = [NSDictionary dictionaryWithObjectsAndKeys:
                                plot, @"plot", plot, @"outline",
                                [NSNumber numberWithBool:NO], @"has_more",
                                [NSNumber numberWithBool:NO], @"hasMorePlot", nil];
    [widgets setObject:plotWidget forKey:@"oplot"];
    [widgets setObject:plotWidget forKey:@"plotd"];

    NSMutableArray *genreDicts = [NSMutableArray array];
    NSArray *genres = [info objectForKey:@"genres"];
    if ([genres isKindOfClass:[NSArray class]]) {
        for (id g in genres) {
            if ([g isKindOfClass:[NSString class]]) {
                [genreDicts addObject:[NSDictionary dictionaryWithObject:g forKey:@"str"]];
            }
        }
    }
    [widgets setObject:[NSDictionary dictionaryWithObject:genreDicts forKey:@"genres"]
                forKey:@"gnrs"];
    [hero setObject:genreDicts forKey:@"genres"];

    NSMutableDictionary *arate = [NSMutableDictionary dictionary];
    if ([info objectForKey:@"rating"]) [arate setObject:[info objectForKey:@"rating"] forKey:@"rating"];
    if ([info objectForKey:@"votes"]) [arate setObject:[info objectForKey:@"votes"] forKey:@"num_votes"];
    [widgets setObject:arate forKey:@"arate"];

    NSArray *dirSummary = DirectorSummary(info);
    if ([dirSummary count]) [widgets setObject:[NSDictionary dictionaryWithObject:dirSummary forKey:@"people"] forKey:@"drct"];
    NSArray *wrSummary = WriterSummary(info);
    if ([wrSummary count]) [widgets setObject:[NSDictionary dictionaryWithObject:wrSummary forKey:@"people"] forKey:@"wrt"];
    // Shapes taken from shim/build-title-aux.py, which the app already renders:
    // runt is {runtime: seconds} and rdat is {release_date: {normal: ...}}.
    // Invented key names here are what threw inside the app's own widgets.
    if ([info objectForKey:@"runtime"]) {
        [widgets setObject:[NSDictionary dictionaryWithObject:[info objectForKey:@"runtime"]
                                                       forKey:@"runtime"]
                    forKey:@"runt"];
    }
    NSString *released = [info objectForKey:@"released"];
    if ([released isKindOfClass:[NSString class]] && [released length]) {
        [widgets setObject:[NSDictionary dictionaryWithObject:
                            [NSDictionary dictionaryWithObject:released forKey:@"normal"]
                                                   forKey:@"release_date"]
                    forKey:@"rdat"];
    }

    [widgets setObject:[NSDictionary dictionaryWithObject:[info objectForKey:@"tconst"]
                                                   forKey:@"tconst"]
                forKey:@"imdbWS"];
    return widgets;
}

// /title/fullcredits is asked for in parallel with maindetails and should agree
// with the header. It is usually sent with ?tconst=; when it is not, the last
// title route this process answered is the page being opened.
static NSString *gLastTitleTconst = nil;
static NSTimeInterval gLastTitleAt = 0;

static void SetLastTitleTconst(NSString *tconst) {
    if (![tconst length]) return;
    TitleInfoInit();
    [gTitleInfoLock lock];
    [gLastTitleTconst release];
    gLastTitleTconst = [tconst copy];
    gLastTitleAt = [NSDate timeIntervalSinceReferenceDate];
    [gTitleInfoLock unlock];
}

// 5 s: long enough for the three routes of one page to arrive, short enough
// that a stale id can never reach a different page's full cast.
static NSString *LastTitleTconstIfFresh(void) {
    TitleInfoInit();
    [gTitleInfoLock lock];
    BOOL fresh = (gLastTitleTconst &&
                  ([NSDate timeIntervalSinceReferenceDate] - gLastTitleAt) < 5.0);
    NSString *t = fresh ? [gLastTitleTconst retain] : nil;
    [gTitleInfoLock unlock];
    return [t autorelease];
}

// Where to watch, by the id the page was opened with (real or synthetic), for
// the Watch Now box. Filled when a title route is served, so the widget never
// touches the network on the main thread.
static NSMutableDictionary *gProviders = nil;

static void RememberProviders(NSString *asked, NSString *real, NSDictionary *info) {
    NSArray *names = [info objectForKey:@"providers"];
    @synchronized([NSMutableDictionary class]) {
        if (!gProviders) gProviders = [[NSMutableDictionary alloc] init];
        for (NSString *t in [NSArray arrayWithObjects:(asked ? asked : @""), (real ? real : @""), nil]) {
            if (![t length]) continue;
            if ([names isKindOfClass:[NSArray class]] && [names count]) [gProviders setObject:names forKey:t];
            else [gProviders removeObjectForKey:t];
        }
    }
}

// "on Netflix", "on Netflix & Prime Video", "on Netflix, Prime Video & 2 more".
static NSString *ProvidersLine(id title) {
    NSString *t = [title respondsToSelector:@selector(identifier)] ? [title performSelector:@selector(identifier)] : nil;
    if (![t isKindOfClass:[NSString class]]) return nil;
    NSArray *names = nil;
    @synchronized([NSMutableDictionary class]) { names = [[[gProviders objectForKey:t] retain] autorelease]; }
    NSUInteger n = [names count];
    if (!n) return nil;
    if (n == 1) return [NSString stringWithFormat:@"on %@", [names objectAtIndex:0]];
    if (n == 2) return [NSString stringWithFormat:@"on %@ & %@", [names objectAtIndex:0], [names objectAtIndex:1]];
    if (n == 3) return [NSString stringWithFormat:@"on %@, %@ & %@", [names objectAtIndex:0], [names objectAtIndex:1], [names objectAtIndex:2]];
    return [NSString stringWithFormat:@"on %@, %@ & %lu more", [names objectAtIndex:0], [names objectAtIndex:1], (unsigned long)(n - 2)];
}

// One credit, in the shape shim/build-fullcredits.py emits: IMCredit reads
// `name`, `char`, `characters`, `job`, `as`. The API knows the names only, so
// there is no character, job or portrait to claim.
static NSDictionary *CreditForName(NSString *name) {
    return [NSDictionary dictionaryWithObjectsAndKeys:
            [NSDictionary dictionaryWithObject:name forKey:@"name"], @"name",
            @"", @"char",
            @"", @"character",
            [NSArray array], @"characters",
            [NSNumber numberWithBool:NO], @"hasCharacter",
            @"", @"job",
            @"", @"as",
            @"", @"attribution",
            nil];
}

// A credit with the character and portrait TMDB knows. `char`/`characters` are
// what IMCredit reads; `image` is the headshot URL the list will request.
static NSDictionary *CreditForPerson(NSString *name, NSString *character, NSString *imageURL,
                                     NSString *nconst) {
    NSMutableDictionary *person = [NSMutableDictionary dictionaryWithObject:(name ? name : @"")
                                                                    forKey:@"name"];
    [person setObject:(nconst ? nconst : @"") forKey:@"nconst"];
    if ([nconst length]) [person setObject:[NSString stringWithFormat:@"/name/%@/", nconst] forKey:@"id"];
    NSDictionary *image = nil;
    NSString *appURL = TmdbAppImageURL(imageURL);
    if (appURL) {
        image = [NSDictionary dictionaryWithObjectsAndKeys:
                 appURL, @"url",
                 [NSNumber numberWithInt:185], @"width",
                 [NSNumber numberWithInt:278], @"height", nil];
        [person setObject:image forKey:@"image"];
    }
    NSMutableDictionary *c = [NSMutableDictionary dictionary];
    [c setObject:person forKey:@"name"];
    [c setObject:(character ? character : @"") forKey:@"char"];
    [c setObject:(character ? character : @"") forKey:@"character"];
    [c setObject:((character && [character length]) ? [NSArray arrayWithObject:character] : [NSArray array])
          forKey:@"characters"];
    [c setObject:[NSNumber numberWithBool:(character && [character length])] forKey:@"hasCharacter"];
    // No job, `as` or `attr`: present but empty, the iPhone list printed
    // "Self - (as )".
    if (image) [c setObject:image forKey:@"image"];
    return c;
}

// Same envelope and the same repeated payload keys as the fixture, so the app
// parses this exactly like the archived body: one group, its credits under
// `credits`/`groups`/`list`, and the cast and groups again at top level.
static NSData *FullCreditsForInfo(NSDictionary *info) {
    if (!info) return nil;
    NSString *title = [info objectForKey:@"title"];
    NSString *tconst = [info objectForKey:@"tconst"];
    NSArray *stars = [info objectForKey:@"stars"];
    if (![stars isKindOfClass:[NSArray class]]) stars = [NSArray array];

    NSMutableArray *cast = [NSMutableArray array];
    NSArray *tmdb = [info objectForKey:@"tmdbCast"];
    if ([tmdb isKindOfClass:[NSArray class]] && [tmdb count]) {
        // Real cast with characters and headshots, in billing order.
        for (id p in tmdb) {
            if (![p isKindOfClass:[NSDictionary class]]) continue;
            [cast addObject:CreditForPerson([p objectForKey:@"name"],
                                            [p objectForKey:@"character"],
                                            [p objectForKey:@"image"],
                                            SyntheticNconst([p objectForKey:@"tmdbId"]))];
        }
    } else {
        // No TMDB: the billed names only. Nothing invented.
        for (NSString *n in stars) {
            if ([n isKindOfClass:[NSString class]]) [cast addObject:CreditForName(n)];
        }
    }

    NSMutableArray *groups = [NSMutableArray array];
    if ([cast count]) {
        [groups addObject:[NSDictionary dictionaryWithObjectsAndKeys:
                           @"Cast", @"name",
                           @"Cast", @"title",
                           @"Cast", @"label",
                           @"cast", @"token",
                           @"cast", @"category",
                           [NSNumber numberWithUnsignedInteger:[cast count]], @"totalCreditsCount",
                           cast, @"credits",
                           cast, @"groups",
                           cast, @"list",
                           nil]];
    }

    // TMDB knows the director for this film, so the section can be real instead
    // of the archived crew.
    NSArray *dirPeople = DirectorPeople(info);
    if ([dirPeople count]) {
        NSMutableArray *dc = [NSMutableArray array];
        for (NSDictionary *person in dirPeople) {
            NSDictionary *img = [person objectForKey:@"image"];
            [dc addObject:CreditForPerson([person objectForKey:@"name"], nil,
                                          [img isKindOfClass:[NSDictionary class]] ? [img objectForKey:@"url"] : nil,
                                          [person objectForKey:@"nconst"])];
        }
        [groups addObject:[NSDictionary dictionaryWithObjectsAndKeys:
                           @"Directed by", @"name",
                           @"Directed by", @"title",
                           @"Directed by", @"label",
                           @"directors", @"token",
                           @"directed by", @"category",
                           [NSNumber numberWithUnsignedInteger:[dc count]], @"totalCreditsCount",
                           dc, @"credits", dc, @"groups", dc, @"list", nil]];
    }

    // Writing credits; the title page's Writers row opens the "writers" group.
    NSArray *wrPeople = WriterPeople(info);
    if ([wrPeople count]) {
        NSMutableArray *wc = [NSMutableArray array];
        for (NSDictionary *person in wrPeople) {
            NSDictionary *img = [person objectForKey:@"image"];
            NSMutableDictionary *c = [NSMutableDictionary dictionaryWithDictionary:
                                      CreditForPerson([person objectForKey:@"name"], nil,
                                                      [img isKindOfClass:[NSDictionary class]] ? [img objectForKey:@"url"] : nil,
                                                      [person objectForKey:@"nconst"])];
            if ([[person objectForKey:@"job"] length]) [c setObject:[person objectForKey:@"job"] forKey:@"job"];
            [wc addObject:c];
        }
        [groups addObject:[NSDictionary dictionaryWithObjectsAndKeys:
                           @"Writing credits", @"name", @"Writing credits", @"title",
                           @"Writing credits", @"label", @"writers", @"token",
                           @"writing credits", @"category",
                           [NSNumber numberWithUnsignedInteger:[wc count]], @"totalCreditsCount",
                           wc, @"credits", wc, @"groups", wc, @"list", nil]];
    }

    NSDictionary *data = [NSDictionary dictionaryWithObjectsAndKeys:
                          (tconst ? tconst : @""), @"tconst",
                          (title ? title : @""), @"title",
                          groups, @"groups",
                          groups, @"credits",
                          cast, @"cast",
                          [NSNumber numberWithUnsignedInteger:[cast count]], @"totalCreditsCount",
                          nil];
    NSDictionary *meta = [NSDictionary dictionaryWithObjectsAndKeys:
                          [NSNumber numberWithInt:21], @"serverTimeMs",
                          @"imdb-revival-local", @"requestId",
                          nil];
    NSDictionary *root = [NSDictionary dictionaryWithObjectsAndKeys:
                          [NSNumber numberWithLongLong:(long long)time(NULL) + 3600], @"exp",
                          meta, @"@meta",
                          data, @"data",
                          nil];
    return [NSJSONSerialization dataWithJSONObject:root options:0 error:NULL];
}

// First widget node in the layout that carries a title — used by the launch
// probe to prove the layout copies were patched, not just the widgets map.
static NSString *FirstWidgetTitleIn(id node) {
    if ([node isKindOfClass:[NSArray class]]) {
        for (id n in (NSArray *)node) {
            NSString *t = FirstWidgetTitleIn(n);
            if (t) return t;
        }
        return nil;
    }
    if (![node isKindOfClass:[NSDictionary class]]) return nil;
    NSDictionary *n = (NSDictionary *)node;
    if ([[n objectForKey:@"type"] isEqualToString:@"widget"]) {
        id d = [n objectForKey:@"data"];
        if ([d isKindOfClass:[NSDictionary class]]) {
            id t = [d objectForKey:@"title"];
            if ([t isKindOfClass:[NSString class]]) return t;
        }
    }
    for (NSString *k in [n allKeys]) {
        id v = [n objectForKey:k];
        if ([v isKindOfClass:[NSArray class]] || [v isKindOfClass:[NSDictionary class]]) {
            NSString *t = FirstWidgetTitleIn(v);
            if (t) return t;
        }
    }
    return nil;
}

// The layout carries a `data` copy on every widget node; patch those too so a
// widget reads its own title no matter which lookup path it uses.
static void PatchWidgetNodes(id node, NSDictionary *widgets) {
    if ([node isKindOfClass:[NSArray class]]) {
        for (id n in (NSArray *)node) PatchWidgetNodes(n, widgets);
        return;
    }
    if (![node isKindOfClass:[NSDictionary class]]) return;
    NSMutableDictionary *n = (NSMutableDictionary *)node;
    NSString *type = [n objectForKey:@"type"];
    NSString *name = [n objectForKey:@"name"];
    if ([type isEqualToString:@"widget"] && [name isKindOfClass:[NSString class]]) {
        id w = [widgets objectForKey:name];
        [n setObject:(w ? w : [NSDictionary dictionary]) forKey:@"data"];
    }
    for (NSString *k in [n allKeys]) {
        id v = [n objectForKey:k];
        if ([v isKindOfClass:[NSArray class]] || [v isKindOfClass:[NSDictionary class]]) {
            PatchWidgetNodes(v, widgets);
        }
    }
}

#pragma mark - route table

// Search-as-you-type is what makes a title reachable at all. The app asks
// sg.media-imdb.com over http, upstream answers 301 to https, and this device's
// TLS cannot handshake with that host (E5: NSURLErrorDomain -1200), so the
// suggestion list comes back empty and there is nothing to tap. Serving
// /suggests here keeps the search path on the shim side of that wall.
static BOOL IsSuggestsRequest(NSURLRequest *request) {
    NSString *host = [request.URL.host lowercaseString];
    return [host isEqualToString:@"sg.media-imdb.com"] &&
           [request.URL.path hasPrefix:@"/suggests/"];
}

// The home page is not an app.imdb.com route: the app asks the template engine on
// api.imdbws.com for a server-rendered layout. The host is alive but rejects the
// app's 2011 AWS3 signature with 403, so the response has to come from here.
static BOOL IsHomepageRequest(NSURLRequest *request) {
    NSString *host = [request.URL.host lowercaseString];
    if (![host isEqualToString:@"api.imdbws.com"]) return NO;
    NSString *path = request.URL.path ? request.URL.path : @"";
    return ([path rangeOfString:@"/template/imdb-ios-writable/"].location != NSNotFound &&
            [path rangeOfString:@"homepage" options:NSCaseInsensitiveSearch].location != NSNotFound);
}

// The home page layout is not part of any response: the app fetches
// ios-app-config.media-imdb.com/<version>/ipad.json.gz and caches the parsed
// result at Library/AppConfigDict-<version>.data. Claiming the config is the
// only way to add a widget to the page, because data.home_page.sections comes
// from this file and not from the homepage payload.
//
// /ad-config/1.0/ipad.json.gz is a second file on the same host and is not ours:
// matching on the host alone would answer the ad layout with the page layout.
static BOOL IsAppConfigRequest(NSURLRequest *request) {
    NSString *host = [[request.URL.host lowercaseString] copy];
    BOOL match = [host isEqualToString:@"ios-app-config.media-imdb.com"];
    [host release];
    if (!match) return NO;
    NSString *path = request.URL.path ? request.URL.path : @"";
    if ([path hasPrefix:@"/ad-config/"]) return NO;
    return [path hasSuffix:@"ipad.json.gz"] || [path hasSuffix:@"iphone.json.gz"];
}

// Rollback switch for the layout work: touch this file and the config is left
// alone, so the app keeps its cached copy (or reaches upstream). Deliberately a
// file and not a rebuild, because the failure mode this guards against is a
// layout the app cannot parse, which looks like a dead home screen.
static BOOL ConfigOff(void) {
    return access("/Library/IMDbRevival/config-off", F_OK) == 0;
}

// The title page is rendered by the same template engine as the home page: the
// app asks for title-auxiliary-v5b.jstl/render with tconst/region/today and
// expects the layout from data.title_page.sections, filled per widget.
static BOOL IsTitleAuxRequest(NSURLRequest *request) {
    NSString *host = [request.URL.host lowercaseString];
    if (![host isEqualToString:@"api.imdbws.com"]) return NO;
    NSString *path = request.URL.path ? request.URL.path : @"";
    return ([path rangeOfString:@"/template/imdb-ios-writable/"].location != NSNotFound &&
            [path rangeOfString:@"title-auxiliary" options:NSCaseInsensitiveSearch].location != NSNotFound);
}

// Actor thumbnails and posters. The app composes these URLs itself as
// http://ia.media-imdb.com/images/... regardless of the host in the fixture, and
// that origin now answers plain http with 403, so every photo stays blank. The
// same path over https on m.media-amazon.com still returns the JPEG (§19).
static BOOL IsImageRequest(NSURLRequest *request) {
    NSString *host = [request.URL.host lowercaseString];
    if (![host isEqualToString:@"ia.media-imdb.com"]) return NO;
    return [request.URL.path hasPrefix:@"/images/"];
}

// The app rewrites every image URL it is given into its own sizing scheme, so a
// TMDB file arrives as `abc._SX81_CR0,0,81,120.jpg` — a name that does not exist
// upstream (10 of 10 relays answered 404 before this). Cut the IMDb suffix off
// and keep the plain file name.
static NSString *StripSizingSuffix(NSString *file) {
    NSRange sx = [file rangeOfString:@"._SX"];
    if (sx.location == NSNotFound) sx = [file rangeOfString:@"_SX"];
    if (sx.location == NSNotFound) return file;
    NSString *base = [file substringToIndex:sx.location];
    NSString *ext = [file pathExtension];
    if (![ext length] || [ext length] > 5) ext = @"jpg";
    return [base stringByAppendingFormat:@".%@", ext];
}

// The app asks for the size it needs (`._SX82_CR0,0,82,120` in a row). Relaying
// the original instead is what killed it: six posters of 45 KB to 1 MB decoded
// at once on a 512 MB iPad 2 is a jetsam. Ask the origin for that width.
static NSInteger RequestedImageWidth(NSString *path) {
    NSRange sx = [path rangeOfString:@"._SX"];
    // The photo viewer asks by longest side (`._SL768`), others by `_SY`/`_UX`.
    for (NSString *tok in [NSArray arrayWithObjects:@"._SL", @"._UX", @"._SY", nil]) {
        if (sx.location == NSNotFound) sx = [path rangeOfString:tok];
    }
    if (sx.location == NSNotFound) return 0;
    NSString *tail = [path substringFromIndex:sx.location + 4];
    NSInteger w = [tail integerValue];
    if (w < 16 || w > 2000) return 0;
    return w;
}

static NSURL *LiveImageURL(NSURLRequest *request) {
    NSString *rawPath = request.URL.path ? request.URL.path : @"/images/";
    NSInteger wantWidth = RequestedImageWidth(rawPath);
    NSString *path = rawPath;
    NSString *query = request.URL.query;
    // Simkl posters (list imports): /images/simkl/<dir>/<id>[._SX…].jpg ->
    // simkl.in/posters/<dir>/<id>_m.jpg, or the small _ca file for a thumbnail.
    if ([path hasPrefix:@"/images/simkl/"]) {
        NSString *file = [path substringFromIndex:[@"/images/simkl/" length]];
        NSRange cut = [file rangeOfString:@"._"];
        if (cut.location != NSNotFound) file = [file substringToIndex:cut.location];
        if ([file hasSuffix:@".jpg"]) file = [file substringToIndex:[file length] - 4];
        NSString *size = (wantWidth > 0 && wantWidth <= 100) ? @"_ca" : @"_m";
        return [NSURL URLWithString:[NSString stringWithFormat:@"https://simkl.in/posters/%@%@.jpg", file, size]];
    }
    // Headshots come from TMDB and are parked under /images/tmdb/ on this host.
    if ([path hasPrefix:@"/images/tmdb/"]) {
        NSString *file = [path substringFromIndex:[@"/images/tmdb/" length]];
        // TMDB file names never contain "._", so everything from there on is the
        // app's sizing suffix (`._SX185_CR…`, `._SL768`), whichever kind it is.
        NSRange cut = [file rangeOfString:@"._"];
        if (cut.location != NSNotFound) {
            NSString *ext = [file pathExtension];
            if (![ext length] || [ext length] > 5) ext = @"jpg";
            file = [[file substringToIndex:cut.location] stringByAppendingFormat:@".%@", ext];
        }
        // A row wants a small file; the hero band is full width and would be a
        // blur at w185, so wide requests get TMDB's largest standard bucket.
        NSString *bucket = @"w185";
        if (wantWidth > 0 && wantWidth <= 92) bucket = @"w92";
        else if (wantWidth > 800) bucket = @"w1280";
        else if (wantWidth > 300) bucket = @"w780";
        return [NSURL URLWithString:[NSString stringWithFormat:
                                     @"https://image.tmdb.org/t/p/%@/%@", bucket, file]];
    }
    path = [@"/images/" stringByAppendingString:
            StripSizingSuffix([path substringFromIndex:[@"/images/" length]])];
    // Always name a width: the strip above leaves `...@._V1.jpg`, so the seam to
    // hang `_SX` on is `._V1`, not `._V1_` — looking for the latter matched
    // nothing and every image was fetched as the original (1.5 MB a poster).
    // Posters arrive with no `_SX` at all, so they get a default width instead.
    NSInteger want = wantWidth > 0 ? wantWidth : 320;
    if (want > 500) want = 500;
    NSRange v = [path rangeOfString:@"._V1" options:NSBackwardsSearch];
    if (v.location != NSNotFound) {
        path = [NSString stringWithFormat:@"%@._V1_SX%ld.jpg",
                [path substringToIndex:v.location], (long)want];
    } else if ([path hasSuffix:@".jpg"]) {
        path = [NSString stringWithFormat:@"%@._SX%ld.jpg",
                [path substringToIndex:[path length] - 4], (long)want];
    }
    NSString *s = [NSString stringWithFormat:@"https://m.media-amazon.com%@%@", path,
                   [query length] ? [@"?" stringByAppendingString:query] : @""];
    return [NSURL URLWithString:s];
}

// The same portrait and poster are asked for again on every open of a page, and a
// sized JPEG is a few KB, so keep the recent ones. Bounded twice over: a 512 MB
// device cannot hold a gallery, and one big entry is not worth caching at all.
// Only the image worker (one serial queue) touches this, so the first initialise
// cannot race.
static NSMutableDictionary *gImgCache = nil;
static NSLock *gImgCacheLock = nil;
static const NSUInteger kImgCacheMax = 24;
static const NSUInteger kImgCacheMaxBytes = 256 * 1024;

static void ImageCacheEnsure(void) {
    if (gImgCache) return;
    gImgCacheLock = [[NSLock alloc] init];
    gImgCache = [[NSMutableDictionary alloc] init];
}

static NSDictionary *ImageCacheGet(NSString *key) {
    if (!key) return nil;
    ImageCacheEnsure();
    NSDictionary *hit = nil;
    [gImgCacheLock lock];
    hit = [[[gImgCache objectForKey:key] retain] autorelease];
    [gImgCacheLock unlock];
    return hit;
}

static void ImageCachePut(NSString *key, NSData *body, NSString *ctype) {
    if (!key || ![body length] || [body length] > kImgCacheMaxBytes) return;
    ImageCacheEnsure();
    [gImgCacheLock lock];
    if ([gImgCache count] >= kImgCacheMax) {
        NSArray *all = [gImgCache allKeys];
        [gImgCache removeObjectsForKeys:[all subarrayWithRange:NSMakeRange(0, 8)]];
    }
    [gImgCache setObject:[NSDictionary dictionaryWithObjectsAndKeys:
                          body, @"body",
                          (ctype ? ctype : @"image/jpeg"), @"ctype",
                          nil]
                  forKey:key];
    [gImgCacheLock unlock];
}

// Images on disk: Library/Caches/imdb-revival-images/<md5 of live URL>. Posters
// and stills never change at a given URL, so nothing expires; the folder is
// trimmed once per launch to kImgDiskCap, oldest first. Kept apart from
// URLCache, which every build bump empties. Settings > Keep images on device
// (KeepImages, default on); switching it off deletes the folder.
// Settings > Keep images size (KeepImagesMB): 20, 40 (default) or 80 MB. The
// trim below 75% of the cap leaves room for a photo session's new files.
static unsigned long long ImageDiskLimit(void) {
    id v = [RevivalSettings() objectForKey:@"KeepImagesMB"];
    NSInteger mb = ([v respondsToSelector:@selector(integerValue)] ? [v integerValue] : 40);
    if (mb != 20 && mb != 40 && mb != 80) mb = 40;
    return (unsigned long long)mb * 1024ULL * 1024ULL;
}

static NSString *ImageDiskDir(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches/imdb-revival-images"];
}

static NSDictionary *RevivalSettings(void);

static BOOL ImageDiskEnabled(void) {
    id v = [RevivalSettings() objectForKey:@"KeepImages"];
    return v ? [v boolValue] : YES;
}

static NSString *ImageDiskPath(NSString *key) {
    const char *u = [key UTF8String];
    unsigned char md[CC_MD5_DIGEST_LENGTH];
    CC_MD5(u, (CC_LONG)strlen(u), md);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_MD5_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_MD5_DIGEST_LENGTH; i++) [hex appendFormat:@"%02x", md[i]];
    return [ImageDiskDir() stringByAppendingPathComponent:hex];
}

static NSData *ImageDiskGet(NSString *key, NSString **ctypeOut) {
    if (!key || !ImageDiskEnabled()) return nil;
    NSData *body = [NSData dataWithContentsOfFile:ImageDiskPath(key)];
    if ([body length] < 4) return nil;
    const unsigned char *b = (const unsigned char *)[body bytes];
    if (ctypeOut) *ctypeOut = (b[0] == 0x89 && b[1] == 'P') ? @"image/png" : @"image/jpeg";
    return body;
}

static void ImageDiskPut(NSString *key, NSData *body) {
    if (!key || ![body length] || [body length] > 1024 * 1024 || !ImageDiskEnabled()) return;
    NSFileManager *fm = [[[NSFileManager alloc] init] autorelease];
    [fm createDirectoryAtPath:ImageDiskDir() withIntermediateDirectories:YES attributes:nil error:NULL];
    [body writeToFile:ImageDiskPath(key) atomically:YES];
}

// Once per launch, in the background: over the cap, delete the oldest files
// until under kImgDiskTrimTo.
static void TrimImageDisk(void) {
    NSFileManager *fm = [[[NSFileManager alloc] init] autorelease];
    NSString *dir = ImageDiskDir();
    if (!ImageDiskEnabled()) {
        [fm removeItemAtPath:dir error:NULL];
        return;
    }
    NSMutableArray *files = [NSMutableArray array];
    unsigned long long total = 0;
    for (NSString *name in [fm contentsOfDirectoryAtPath:dir error:NULL]) {
        NSString *path = [dir stringByAppendingPathComponent:name];
        NSDictionary *a = [fm attributesOfItemAtPath:path error:NULL];
        if (!a) continue;
        total += [a fileSize];
        [files addObject:[NSDictionary dictionaryWithObjectsAndKeys:path, @"path",
                          [a fileModificationDate], @"date",
                          [NSNumber numberWithUnsignedLongLong:[a fileSize]], @"size", nil]];
    }
    NSUInteger removed = 0;
    unsigned long long cap = ImageDiskLimit();
    unsigned long long trimTo = cap - cap / 4;
    if (total > cap) {
        [files sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
            return [[a objectForKey:@"date"] compare:[b objectForKey:@"date"]];
        }];
        for (NSDictionary *f in files) {
            if (total <= trimTo) break;
            if ([fm removeItemAtPath:[f objectForKey:@"path"] error:NULL]) {
                total -= [[f objectForKey:@"size"] unsignedLongLongValue];
                removed++;
            }
        }
    }
    ProbeEmit([NSDictionary dictionaryWithObjectsAndKeys:@"imagedisk", @"event", ProbeISO8601(), @"ts",
               [NSNumber numberWithUnsignedInteger:[files count] - removed], @"files",
               [NSNumber numberWithUnsignedLongLong:total], @"bytes",
               [NSNumber numberWithUnsignedInteger:removed], @"removed",
               [NSNumber numberWithUnsignedLongLong:cap], @"cap", nil]);
}

// The Coming Soon row is its own route, not a homepage collection. Read out of
// -[IMDbEngine comingSoon] (imp 0x2969b1, Thumb): it asks IMAppServerClient
// -operationForPath:@"/feature/comingsoon" params:{country: comingSoonRegion}
// timerName:@"comingSoon" and sets response model class IMComingSoonAppResponse —
// so it is an app.imdb.com route and the archived envelope (exp/data/copyright)
// is exactly what the client parses. IMComingSoonWidget's own -loadOperation is
// [[IMDbEngine sharedEngine] comingSoon], so nothing else is requested for it.
static BOOL IsComingSoonRequest(NSURLRequest *request) {
    NSString *path = request.URL.path;
    if (!path) return NO;
    if (![path isEqualToString:@"/feature/comingsoon"]) return NO;
    return IMDBHostMatches(request.URL.host);
}

// One formatter for the release-date tokens, in UTC so a shifted date cannot
// land on the previous day through a timezone offset.
static NSDateFormatter *YmdFormatter(void) {
    static NSDateFormatter *f = nil;
    if (!f) {
        f = [[NSDateFormatter alloc] init];
        [f setDateFormat:@"yyyy-MM-dd"];
        [f setTimeZone:[NSTimeZone timeZoneForSecondsFromGMT:0]];
        [f setLocale:[[[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"] autorelease]];
    }
    return f;
}

// -[IMComingSoonWidget handleResponse:] drops release-date groups whose date is
// not in the future: -[IMComingSoonReleaseDate date] is
// [IMDateFormatters ymdDateFormatter dateFromString:self.token], and that date is
// compared against today, oldest group first, with -removeObjectAtIndex: while it
// is not later. The archived payload is from 2010-2011, so every group would be
// dropped and the row would draw its header and no cells.
//
// The archive's spacing is weekly and worth keeping, so the whole calendar moves
// forward by whole weeks: the first group lands within the next seven days and
// the relative gaps between groups are unchanged. Nothing else is rewritten.
static BOOL ShiftComingSoonDates(NSMutableDictionary *root) {
    id data = [root objectForKey:@"data"];
    if (![data isKindOfClass:[NSMutableDictionary class]]) return NO;
    id wrap = [(NSMutableDictionary *)data objectForKey:@"list"];
    if (![wrap isKindOfClass:[NSMutableDictionary class]]) return NO;
    id groups = [(NSMutableDictionary *)wrap objectForKey:@"list"];
    if (![groups isKindOfClass:[NSArray class]] || ![groups count]) return NO;

    NSDateFormatter *fmt = YmdFormatter();
    NSDate *first = nil;
    for (id g in (NSArray *)groups) {
        if (![g isKindOfClass:[NSMutableDictionary class]]) continue;
        id t = [(NSMutableDictionary *)g objectForKey:@"token"];
        if ([t isKindOfClass:[NSString class]] && [fmt dateFromString:t]) {
            first = [fmt dateFromString:t];
            break;
        }
    }
    if (!first) return NO;
    NSDate *today = [fmt dateFromString:[fmt stringFromDate:[NSDate date]]];
    if (!today) return NO;

    NSInteger shift = 0;
    NSTimeInterval lag = [today timeIntervalSinceDate:first];
    if (lag > 0) {
        // Round up to a whole number of weeks, so group 0 is 1-7 days out.
        shift = (NSInteger)(lag / (7.0 * 86400.0) + 0.99999) * 7;
    }

    NSUInteger moved = 0;
    for (id g in (NSArray *)groups) {
        if (![g isKindOfClass:[NSMutableDictionary class]]) continue;
        NSMutableDictionary *gd = (NSMutableDictionary *)g;
        id t = [gd objectForKey:@"token"];
        if (![t isKindOfClass:[NSString class]] || ![fmt dateFromString:t]) continue;
        NSDate *d = [fmt dateFromString:t];
        NSString *ymd = [fmt stringFromDate:
                         [d dateByAddingTimeInterval:(NSTimeInterval)shift * 86400.0]];
        if (![ymd length]) continue;
        [gd setObject:ymd forKey:@"token"];
        [gd setObject:[NSString stringWithFormat:@"Release date: %@", ymd] forKey:@"label"];
        moved++;
    }
    return moved > 0;
}

#pragma mark - coming soon: films that are not out yet

// The fixture is what IMDb served in 2010, so every title in it left cinemas
// fifteen years ago. Moving the calendar forward (above) only fixes the dates
// the widget compares against; the row then claims The Green Hornet is out next
// week. TMDB's /movie/upcoming is the one source this device already reaches —
// the same host and key that fill the Now in Theaters row — it carries
// release_date and poster_path, and external_ids supplies the tconst a card
// needs in order to open. The poster goes through the /images/tmdb/ relay the
// cast headshots already use, so drawing it needs nothing new.
// Resolved once per launch and kept in memory. The widget asks for this route
// once, so the only repeat to avoid is the app asking again in the same launch;
// a disk copy and a refresh timer would be the home row's cache machinery for a
// list that is not rendered on the home row anyway. nil means "nothing live"
// and the archive group list stands in.
static NSArray *gComingSoonGroups = nil;
// A failed fetch is not retried within the same launch: the row would stall for
// the budget again on every visit, and the next launch retries anyway.
static BOOL gComingSoonTried = NO;

// One list request plus one id lookup per title, on a device where either can
// take a second: eight posters fill the row without stalling the screen.
static const NSInteger kComingSoonMaxEntries = 8;
static const NSTimeInterval kComingSoonBudgetS = 12.0;

// Published dates only: TMDB lists announced films with an empty release_date.
// One list request plus one id lookup per film, cached for the launch: the hero
// carousel at the top of the home screen and the Coming Soon row are the same
// upcoming films, so they share this answer instead of each fetching it.
static NSArray *gUpcoming = nil;
static BOOL gUpcomingTried = NO;

static NSDictionary *TmdbImage(NSString *file, NSInteger width, NSInteger height) {
    if (![file length]) return nil;
    return [NSDictionary dictionaryWithObjectsAndKeys:
            [@"http://ia.media-imdb.com/images/tmdb/" stringByAppendingString:file], @"url",
            [NSNumber numberWithInteger:width], @"width",
            [NSNumber numberWithInteger:height], @"height", nil];
}

static NSArray *UpcomingMovies(void) {
    if (gUpcoming || gUpcomingTried) return gUpcoming;
    gUpcomingTried = YES;

    NSString *key = APIKey(@"TMDBAPIKey");
    if (![key length]) return nil;

    NSString *listURL = [NSString stringWithFormat:
        @"https://api.themoviedb.org/3/movie/upcoming?api_key=%@&region=%@", key, Region()];
    NSData *body = FetchHTTPS([NSURL URLWithString:listURL], 8.0, NULL, NULL, NULL);
    if (!body) return nil;
    id root = [NSJSONSerialization JSONObjectWithData:body options:0 error:NULL];
    id results = [root isKindOfClass:[NSDictionary class]] ? [root objectForKey:@"results"] : nil;
    if (![results isKindOfClass:[NSArray class]] || ![results count]) return nil;

    NSDateFormatter *fmt = YmdFormatter();
    NSString *today = [fmt stringFromDate:[NSDate date]];
    NSTimeInterval deadline = [NSDate timeIntervalSinceReferenceDate] + kComingSoonBudgetS;
    NSMutableArray *out = [NSMutableArray array];
    NSInteger made = 0;

    for (id r in results) {
        if (made >= kComingSoonMaxEntries) break;
        if ([NSDate timeIntervalSinceReferenceDate] > deadline) break;
        if (![r isKindOfClass:[NSDictionary class]]) continue;

        NSString *released = TmdbString(r, @"release_date");
        if ([released length] < 10) continue;
        NSString *date = [released substringToIndex:10];
        // The widget drops a group that is not later than today, and a film
        // already in cinemas is not coming soon either.
        if ([date compare:today] != NSOrderedDescending) continue;

        id movieId = [r objectForKey:@"id"];
        if (![movieId respondsToSelector:@selector(stringValue)]) continue;
        NSString *idsURL = [NSString stringWithFormat:
            @"https://api.themoviedb.org/3/movie/%@/external_ids?api_key=%@",
            [movieId stringValue], key];
        NSData *idsBody = FetchHTTPS([NSURL URLWithString:idsURL], 6.0, NULL, NULL, NULL);
        if (!idsBody) continue;
        id ids = [NSJSONSerialization JSONObjectWithData:idsBody options:0 error:NULL];
        NSString *tconst = TmdbString(ids, @"imdb_id");
        // A card without an id opens a blank page, so it is left out.
        if (![tconst hasPrefix:@"tt"]) continue;
        NSString *title = TmdbString(r, @"title");
        if (![title length]) continue;

        NSMutableDictionary *e = [NSMutableDictionary dictionary];
        [e setObject:tconst forKey:@"tconst"];
        [e setObject:title forKey:@"title"];
        // The year is the release year, so a card can no longer contradict the
        // date above it the way the archive's 2010 titles did.
        [e setObject:[date substringToIndex:4] forKey:@"year"];
        [e setObject:date forKey:@"date"];
        NSString *poster = TmdbString(r, @"poster_path");
        if ([poster hasPrefix:@"/"]) poster = [poster substringFromIndex:1];
        if ([poster length]) [e setObject:poster forKey:@"poster"];
        // The hero band is full width; a wide still fits it, the portrait poster
        // does not. A film with no backdrop yet keeps its poster.
        NSString *backdrop = TmdbString(r, @"backdrop_path");
        if ([backdrop hasPrefix:@"/"]) backdrop = [backdrop substringFromIndex:1];
        if ([backdrop length]) [e setObject:backdrop forKey:@"backdrop"];
        [out addObject:e];
        made++;
    }
    if (![out count]) return nil;
    gUpcoming = [out retain];
    return gUpcoming;
}

// The Coming Soon row groups the same films by release date; a card carries the
// poster, in the entry shape the widget already parses (tconst/type/title/year/
// image).
static NSArray *ComingSoonGroupsFrom(NSArray *movies) {
    NSMutableDictionary *byDate = [NSMutableDictionary dictionary];
    for (id m in movies) {
        if (![m isKindOfClass:[NSDictionary class]]) continue;
        NSString *date = [m objectForKey:@"date"];
        NSString *tconst = [m objectForKey:@"tconst"];
        NSString *title = [m objectForKey:@"title"];
        if (![date length] || ![tconst length] || ![title length]) continue;

        NSMutableDictionary *e = [NSMutableDictionary dictionary];
        [e setObject:tconst forKey:@"tconst"];
        [e setObject:@"feature" forKey:@"type"];
        [e setObject:title forKey:@"title"];
        [e setObject:[m objectForKey:@"year"] forKey:@"year"];
        NSDictionary *image = TmdbImage([m objectForKey:@"poster"], 336, 500);
        if (image) [e setObject:image forKey:@"image"];

        NSMutableArray *bucket = [byDate objectForKey:date];
        if (!bucket) {
            bucket = [NSMutableArray array];
            [byDate setObject:bucket forKey:date];
        }
        [bucket addObject:e];
    }
    if (![byDate count]) return nil;

    NSMutableArray *groups = [NSMutableArray array];
    for (NSString *date in [[byDate allKeys] sortedArrayUsingSelector:@selector(compare:)]) {
        [groups addObject:[NSDictionary dictionaryWithObjectsAndKeys:
                           [NSString stringWithFormat:@"Release date: %@", date], @"label",
                           date, @"token",
                           [byDate objectForKey:date], @"list",
                           nil]];
    }
    return groups;
}

// Replaces the archive's 51 release-date groups with the live ones, keeping the
// envelope the app already parses: -[IMComingSoonReleaseDate date] reads `token`
// through the ymd formatter and -titles wraps `list`.
static BOOL InjectComingSoon(NSMutableDictionary *root, NSArray *groups) {
    if (![groups count] || ![root isKindOfClass:[NSMutableDictionary class]]) return NO;
    id data = [root objectForKey:@"data"];
    if (![data isKindOfClass:[NSMutableDictionary class]]) return NO;
    id wrap = [(NSMutableDictionary *)data objectForKey:@"list"];
    if (![wrap isKindOfClass:[NSMutableDictionary class]]) return NO;
    [(NSMutableDictionary *)wrap setObject:groups forKey:@"list"];
    return YES;
}

static BOOL IsDashRoute(NSString *path) {
    return ([path rangeOfString:@"maindetails"].location != NSNotFound);
}

// nil means "no fixture yet": the caller answers 404 and the log records it, so
// the missing routes are exactly the set listed in the capture.
static NSString *RouteNameForRequest(NSURLRequest *request) {
    NSString *path = request.URL.path;
    if (!path) return nil;

    if (IsHomepageRequest(request)) return @"homepage.json";
    if (IsTitleAuxRequest(request)) return @"title-auxiliary.json";
    if (IsAppConfigRequest(request)) {
        if (ConfigOff()) return nil;
        return [path hasSuffix:@"iphone.json.gz"] ? @"app-config-iphone.json" : @"app-config-ipad.json";
    }
    if (IsComingSoonRequest(request)) return @"comingsoon.json";

    if ([path isEqualToString:@"/hello"]) return @"hello.json";
    // The title page's cast list (and the actor photos) comes from this route,
    // asked in parallel with maindetails; without it the section stays empty.
    if ([path isEqualToString:@"/title/fullcredits"]) return @"fullcredits.json";

    if ([path hasPrefix:@"/title/"] && IsDashRoute(path)) return @"md-2012.json";
    if ([path isEqualToString:@"/title/maindetails"]) return @"md-2012.json";
    // Built from TMDB, no fixture file: answered by -runNameRoute:.
    if (IsNameAppRequest(request)) return @"name-maindetails";
    if (IsNameAuxRequest(request)) return @"name-auxiliary";
    if (ExtraRouteName(request)) return ExtraRouteName(request);

    return nil;
}

// /title/tt0133093/maindetails/ and ?tconst= are both legacy shapes; take
// whichever the app used.
// IMDb ids outgrew the 9-character `tt` + 7 digits the archived fixtures were
// built for: anything added from 2020 on is `tt` + 8 digits (tt32558705). The old
// `length == 9` test rejected those, so /title/tt…/maindetails was answered with a
// blank body while the query-string routes resolved the same id and served real
// data — a title page with no title, plot or cast, from a perfectly good cache.
static BOOL IsTconst(NSString *s) {
    NSUInteger n = [s length];
    if (n < 3 || n > 12) return NO;
    if (![s hasPrefix:@"tt"]) return NO;
    for (NSUInteger i = 2; i < n; i++) {
        unichar c = [s characterAtIndex:i];
        if (c < '0' || c > '9') return NO;
    }
    return YES;
}

static NSString *TconstForRequest(NSURLRequest *request) {
    NSString *path = request.URL.path;
    if ([path hasPrefix:@"/title/"]) {
        NSArray *parts = [path componentsSeparatedByString:@"/"];
        if ([parts count] > 2) {
            NSString *cand = [parts objectAtIndex:2];
            if (IsTconst(cand)) return cand;
        }
    }
    NSString *q = request.URL.query;
    if (q) {
        NSArray *pairs = [q componentsSeparatedByString:@"&"];
        for (NSString *pair in pairs) {
            if ([pair hasPrefix:@"tconst="]) {
                NSString *cand = [pair substringFromIndex:7];
                if (IsTconst(cand)) return cand;
            }
        }
    }
    return nil;
}

static NSData *JSONErrorBody(NSString *message);

// Offline answer for a suggestions request: the archived capture, re-wrapped in
// the JSONP form the app expects. This is the fallback whenever the live fetch
// fails, so search keeps working with no network and no tlsfix.
// A search row draws its poster straight from the URL in the suggestion entry,
// and this app only ever asks ia.media-imdb.com over http — so every image host
// in a suggestion body lands on that host, where the image route relays the
// bytes (and strips the sizing suffix the app adds to the file name).
static NSData *RewriteImageHosts(NSData *body) {
    if (![body length]) return body;
    NSString *text = [[[NSString alloc] initWithData:body encoding:NSUTF8StringEncoding] autorelease];
    if (!text) return body;
    for (NSString *host in [NSArray arrayWithObjects:
                            @"https://m.media-amazon.com/images/",
                            @"http://m.media-amazon.com/images/",
                            @"https://ia.media-imdb.com/images/",
                            @"https://image.tmdb.org/t/p/w185/", nil]) {
        text = [text stringByReplacingOccurrencesOfString:host
                                              withString:@"http://ia.media-imdb.com/images/"];
    }
    return [text dataUsingEncoding:NSUTF8StringEncoding];
}

// The query text the app typed, recovered from the suggestion path:
// /suggests/<first>/<query>.json, where spaces arrive as underscores.
static NSString *SuggestionQueryText(NSURLRequest *request) {
    NSString *leaf = [[request.URL.path lastPathComponent] stringByDeletingPathExtension];
    if (![leaf length]) return nil;
    NSString *q = [leaf stringByReplacingOccurrencesOfString:@"_" withString:@" "];
    NSString *decoded = [q stringByReplacingPercentEscapesUsingEncoding:NSUTF8StringEncoding];
    if (decoded) q = decoded;
    q = [q stringByReplacingOccurrencesOfString:@"+" withString:@" "];
    q = [q stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return [q length] ? q : nil;
}

static NSString *SuggEscape(NSString *v) {
    return [(NSString *)CFURLCreateStringByAddingPercentEscapes(NULL, (CFStringRef)v, NULL,
            CFSTR(":/?#[]@!$&'()*+,;= "), kCFStringEncodingUTF8) autorelease];
}

// When IMDb's suggestion host does not answer (no tlsfix, no network, or the
// host itself retired), search comes from TMDB instead of stopping at the
// archived fixture. The app parses exactly the JSONP body the old host
// returns: imdb$<query>({d:[...]}), with the same entry keys (id, l, y, q,
// qid, s, i). Every result carries a synthetic id (tt99/tt98 + TMDB id, nm99 +
// TMDB id) that the title and name routes already resolve, so a result with no
// IMDb id still opens. Returns nil when TMDB has no key or no answer; the
// caller then falls back to the fixture.
static NSData *TmdbSuggests(NSURLRequest *request, NSInteger *statusOut,
                            NSString **ctypeOut, NSString **routeOut) {
    NSString *key = APIKey(@"TMDBAPIKey");
    NSString *q = SuggestionQueryText(request);
    if (![key length] || ![q length]) return nil;
    NSString *u = [NSString stringWithFormat:
        @"https://api.themoviedb.org/3/search/multi?api_key=%@&query=%@&include_adult=false&language=en-US&page=1",
        key, SuggEscape(q)];
    NSData *body = FetchHTTPS([NSURL URLWithString:u], 8.0, NULL, NULL, NULL);
    if (!body) return nil;
    id root = [NSJSONSerialization JSONObjectWithData:body options:0 error:NULL];
    id results = [root isKindOfClass:[NSDictionary class]] ? [root objectForKey:@"results"] : nil;
    if (![results isKindOfClass:[NSArray class]]) return nil;

    NSMutableArray *entries = [NSMutableArray array];
    for (id r in (NSArray *)results) {
        if ([entries count] >= 15) break;
        if (![r isKindOfClass:[NSDictionary class]]) continue;
        NSString *media = TmdbString(r, @"media_type");
        if ([media isEqualToString:@"person"]) {
            NSString *nconst = SyntheticNconst([r objectForKey:@"id"]);
            NSString *name = TmdbString(r, @"name");
            if (![nconst length] || ![name length]) continue;
            NSMutableDictionary *e = [NSMutableDictionary dictionary];
            [e setObject:nconst forKey:@"id"];
            [e setObject:name forKey:@"l"];
            NSString *dept = TmdbString(r, @"known_for_department");
            NSString *role = [dept isEqualToString:@"Directing"] ? @"Director"
                           : ([dept isEqualToString:@"Writing"] ? @"Writer" : @"Actor");
            id kfl = [r objectForKey:@"known_for"];
            NSString *known = nil;
            for (id k in ([kfl isKindOfClass:[NSArray class]] ? kfl : nil)) {
                if (![k isKindOfClass:[NSDictionary class]]) continue;
                NSString *kt = TmdbString(k, @"title");
                if (![kt length]) kt = TmdbString(k, @"name");
                if (![kt length]) continue;
                NSString *kd = TmdbString(k, @"release_date");
                if (![kd length]) kd = TmdbString(k, @"first_air_date");
                if ([kd length] >= 4)
                    known = [NSString stringWithFormat:@"%@, %@ (%@)", role, kt, [kd substringToIndex:4]];
                else
                    known = [NSString stringWithFormat:@"%@, %@", role, kt];
                break;
            }
            if ([known length]) [e setObject:known forKey:@"s"];
            NSString *profile = TmdbFile(r, @"profile_path");
            NSDictionary *img = profile ? TmdbImage(profile, 185, 278) : nil;
            if (img) {
                [e setObject:[NSArray arrayWithObjects:[img objectForKey:@"url"],
                               [img objectForKey:@"width"], [img objectForKey:@"height"], nil]
                      forKey:@"i"];
            }
            [entries addObject:e];
            continue;
        }
        BOOL tv = [media isEqualToString:@"tv"];
        if (!tv && ![media isEqualToString:@"movie"]) continue;
        NSString *tid = SyntheticTconst(tv ? @"tv" : @"movie", [r objectForKey:@"id"]);
        NSString *title = TmdbString(r, @"title");
        if (![title length]) title = TmdbString(r, @"name");
        if (![tid length] || ![title length]) continue;
        NSMutableDictionary *e = [NSMutableDictionary dictionary];
        [e setObject:tid forKey:@"id"];
        [e setObject:title forKey:@"l"];
        NSString *date = TmdbString(r, @"release_date");
        if (![date length]) date = TmdbString(r, @"first_air_date");
        if ([date length] >= 4) {
            NSString *yr = [date substringToIndex:4];
            [e setObject:[NSNumber numberWithInteger:[yr integerValue]] forKey:@"y"];
            [e setObject:(tv ? [NSString stringWithFormat:@"%@ TV Series", yr] : yr) forKey:@"tl"];
        }
        [e setObject:(tv ? @"TV series" : @"feature") forKey:@"q"];
        [e setObject:(tv ? @"tvSeries" : @"movie") forKey:@"qid"];
        NSString *poster = TmdbFile(r, @"poster_path");
        NSDictionary *img = poster ? TmdbImage(poster, 336, 500) : nil;
        if (img) {
            [e setObject:[NSArray arrayWithObjects:[img objectForKey:@"url"],
                           [img objectForKey:@"width"], [img objectForKey:@"height"], nil]
                  forKey:@"i"];
        }
        [entries addObject:e];
    }
    if (![entries count]) return nil;

    NSData *json = [NSJSONSerialization dataWithJSONObject:
                    [NSDictionary dictionaryWithObject:entries forKey:@"d"] options:0 error:NULL];
    if (!json) return nil;
    NSString *inner = [[[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding] autorelease];
    NSString *leaf = [[request.URL.path lastPathComponent] stringByDeletingPathExtension];
    if (![leaf length]) leaf = @"x";
    NSString *js = [NSString stringWithFormat:@"imdb$%@(%@)", leaf, inner];
    if (statusOut) *statusOut = 200;
    if (ctypeOut) *ctypeOut = @"application/javascript";
    if (routeOut) *routeOut = @"tmdb-search";
    return [js dataUsingEncoding:NSUTF8StringEncoding];
}

static NSData *FixtureSuggests(NSURLRequest *request, NSInteger *statusOut,
                               NSString **ctypeOut, NSString **routeOut) {
    if (routeOut) *routeOut = @"suggests.json";
    if (ctypeOut) *ctypeOut = @"application/javascript";

    NSData *inner = [NSData dataWithContentsOfFile:
                     [kRoutesDir stringByAppendingPathComponent:@"suggests.json"]];
    if (!inner) {
        *statusOut = 503;
        return JSONErrorBody(@"IMDb revival: suggests.json missing");
    }
    NSString *leaf = [[request.URL.path lastPathComponent] stringByDeletingPathExtension];
    if (![leaf length]) leaf = @"x";
    NSString *payload = [[[NSString alloc] initWithData:inner encoding:NSUTF8StringEncoding] autorelease];
    NSString *text = [NSString stringWithFormat:@"imdb$%@(%@)", leaf, payload ? payload : @"{}"];
    *statusOut = 200;
    return RewriteImageHosts([text dataUsingEncoding:NSUTF8StringEncoding]);
}

static NSData *JSONErrorBody(NSString *message) {
    NSDictionary *d = [NSDictionary dictionaryWithObject:message forKey:@"error"];
    NSDictionary *wrap = [NSDictionary dictionaryWithObject:d forKey:@"data"];
    return [NSJSONSerialization dataWithJSONObject:wrap options:0 error:NULL];
}

// Fixtures are served as-is except for two live fields: `exp` must be in the
// future or the legacy client treats the payload as stale (§4.5), and tconst
// must match what was asked for or the page shows the wrong title's data.
// `titleInfo` is the live suggestion answer for this tconst, or nil when there is
// none: nil means the fixture answers and the page still renders its old title.
// The `titleString` of the first IMSectionHeaderWidget inside a layout node.
static NSString *SectionHeaderTitle(id node) {
    if ([node isKindOfClass:[NSArray class]]) {
        for (id n in (NSArray *)node) {
            NSString *t = SectionHeaderTitle(n);
            if (t) return t;
        }
        return nil;
    }
    if (![node isKindOfClass:[NSDictionary class]]) return nil;
    if ([[node objectForKey:@"class"] isEqual:@"IMSectionHeaderWidget"]) {
        id args = [node objectForKey:@"args"];
        id t = [args isKindOfClass:[NSDictionary class]] ? [args objectForKey:@"titleString"] : nil;
        if ([t isKindOfClass:[NSString class]]) return t;
    }
    return SectionHeaderTitle([node objectForKey:@"items"]);
}

// The archived title layout's "Reviews & Commentary" section only links Critics
// Reviews. The app still ships IMTitlePageUserReviewsWidget (teaser plus a tap
// into the full list), shown when `has` names user_comments: add it on top.
static NSMutableArray *FirstColumnItems(id node) {
    if ([node isKindOfClass:[NSArray class]]) {
        for (id n in (NSArray *)node) {
            NSMutableArray *hit = FirstColumnItems(n);
            if (hit) return hit;
        }
        return nil;
    }
    if (![node isKindOfClass:[NSDictionary class]]) return nil;
    id items = [node objectForKey:@"items"];
    if ([[node objectForKey:@"type"] isEqual:@"column"] && [items isKindOfClass:[NSMutableArray class]]) return items;
    return FirstColumnItems(items);
}

static void InsertUserReviewsWidget(NSMutableArray *sections) {
    for (id sec in sections) {
        if (![SectionHeaderTitle(sec) isEqual:@"Reviews & Commentary"]) continue;
        NSMutableArray *col = FirstColumnItems(sec);
        if (!col) return;
        for (id n in col) {
            if ([n isKindOfClass:[NSDictionary class]] && [[n objectForKey:@"name"] isEqual:@"urev"]) return;
        }
        [col insertObject:[NSDictionary dictionaryWithObjectsAndKeys:
                           @"widget", @"type", @"IMTitlePageUserReviewsWidget", @"class",
                           @"urev", @"name", nil] atIndex:0];
        return;
    }
}

static void StripOrientationGate(id node) {
    if ([node isKindOfClass:[NSArray class]]) {
        for (id n in (NSArray *)node) StripOrientationGate(n);
        return;
    }
    if (![node isKindOfClass:[NSMutableDictionary class]]) return;
    [(NSMutableDictionary *)node removeObjectForKey:@"showOnlyInOrientation"];
    StripOrientationGate([node objectForKey:@"items"]);
}

// Parts of the served layout that can never work again, found by name rather
// than position (the device may serve the comingsoon variant of the file):
//  - "More to Explore" (View on IMDb, Amazon shopping app) on title and name
//    pages: both open services this device cannot use;
//  - sidebar Showtimes (no showtimes source) and Notifications (push is gone);
//  - "More Like This", which duplicates the cast view's "You Might Also Like";
//  - `showOnlyInOrientation`, which hid widgets in landscape.
// The iPad title layout marks its Play Trailer widget as a VoiceOver-only
// control ("voiceoverMustBeEnabled": true), so with VoiceOver off the widget
// is created but never given data and no trailer button shows. Clearing the
// flag gives the iPad the same button the iPhone layout already has.
static void EnableTrailerWidget(id node) {
    if ([node isKindOfClass:[NSMutableDictionary class]]) {
        id cls = [node objectForKey:@"class"];
        if ([cls isKindOfClass:[NSString class]] && [cls isEqualToString:@"IMTitlePagePlayTrailerWidget"]) {
            id args = [node objectForKey:@"args"];
            if ([args isKindOfClass:[NSMutableDictionary class]])
                [(NSMutableDictionary *)args removeObjectForKey:@"voiceoverMustBeEnabled"];
        }
        for (id k in [NSArray arrayWithArray:[(NSDictionary *)node allKeys]])
            EnableTrailerWidget([(NSDictionary *)node objectForKey:k]);
    } else if ([node isKindOfClass:[NSMutableArray class]]) {
        for (id v in (NSArray *)node) EnableTrailerWidget(v);
    }
}

static void PruneDeadLayout(id data) {
    if (![data isKindOfClass:[NSMutableDictionary class]]) return;
    // "More Like This" repeats the cast view's built-in "You Might Also Like"
    // (both read `similarities`), so only the built-in one is kept.
    NSSet *deadHeaders = [NSSet setWithObjects:@"More to Explore", @"More Like This", nil];
    NSSet *deadSidebar = [NSSet setWithObjects:@"mr_1_inth", @"mr_2_inth", @"mr_5_not", @"yls_7_ntfy", nil];
    for (NSString *page in [NSArray arrayWithObjects:@"title_page", @"name_page", nil]) {
        id sections = [[data objectForKey:page] isKindOfClass:[NSDictionary class]]
                      ? [[data objectForKey:page] objectForKey:@"sections"] : nil;
        if (![sections isKindOfClass:[NSMutableArray class]]) continue;
        NSMutableIndexSet *drop = [NSMutableIndexSet indexSet];
        [(NSArray *)sections enumerateObjectsUsingBlock:^(id sec, NSUInteger i, BOOL *stop) {
            NSString *title = SectionHeaderTitle(sec);
            if (title && [deadHeaders containsObject:title]) [drop addIndex:i];
        }];
        [(NSMutableArray *)sections removeObjectsAtIndexes:drop];
        StripOrientationGate(sections);
        if ([page isEqualToString:@"title_page"]) {
            InsertUserReviewsWidget(sections);
            EnableTrailerWidget(sections);
        }
        // No Known For row is inserted: once /name/<nconst>/filmography answers
        // (4.54), the page shows the app's own Known For beside the portrait,
        // and an inserted IMNamePageKnownForWidget was a second copy (4.52-4.54).
    }
    id sidebar = [data objectForKey:@"side_bar"];
    // The archived side bar has no way to the charts, though the app ships every
    // chart screen. Add a Charts section ahead of "More"; each row names the
    // screen's class, which is how the side bar opens anything.
    if ([sidebar isKindOfClass:[NSMutableArray class]]) {
        NSArray *rows = [NSArray arrayWithObjects:
                         [NSArray arrayWithObjects:@"All Charts", @"ch_1_all", @"IMAllChartsViewController", nil],
                         [NSArray arrayWithObjects:@"Top 250", @"ch_2_top", @"IMTop250ChartViewController", nil],
                         [NSArray arrayWithObjects:@"Trending Movies", @"ch_3_mvm", @"IMMovieMeterViewController", nil],
                         [NSArray arrayWithObjects:@"Trending Celebrities", @"ch_4_stm", @"IMStarMeterChartViewController", nil],
                         [NSArray arrayWithObjects:@"Box Office", @"ch_5_box", @"IMBoxOfficeChartViewController", nil],
                         [NSArray arrayWithObjects:@"Popular TV", @"ch_6_tv", @"IMPopularTVChartViewController", nil],
                         nil];
        NSMutableArray *items = [NSMutableArray array];
        for (NSArray *r in rows) {
            [items addObject:[NSDictionary dictionaryWithObjectsAndKeys:
                              [r objectAtIndex:0], @"titleKey", [r objectAtIndex:1], @"name",
                              [r objectAtIndex:2], @"viewControllerClass", nil]];
        }
        NSDictionary *charts = [NSDictionary dictionaryWithObjectsAndKeys:
                                @"Charts", @"sectionTitleKey", items, @"items", nil];
        NSUInteger at = [(NSArray *)sidebar count];
        for (NSUInteger i = 0; i < [(NSArray *)sidebar count]; i++) {
            id sec = [(NSArray *)sidebar objectAtIndex:i];
            if ([sec isKindOfClass:[NSDictionary class]] && [[sec objectForKey:@"sectionTitleKey"] isEqual:@"More"]) {
                at = i;
                break;
            }
        }
        [(NSMutableArray *)sidebar insertObject:charts atIndex:at];
    }
    if ([sidebar isKindOfClass:[NSArray class]]) {
        for (id sec in (NSArray *)sidebar) {
            id items = [sec isKindOfClass:[NSDictionary class]] ? [sec objectForKey:@"items"] : nil;
            if (![items isKindOfClass:[NSMutableArray class]]) continue;
            NSMutableIndexSet *drop = [NSMutableIndexSet indexSet];
            [(NSArray *)items enumerateObjectsUsingBlock:^(id it, NSUInteger i, BOOL *stop) {
                id n = [it isKindOfClass:[NSDictionary class]] ? [it objectForKey:@"name"] : nil;
                if ([n isKindOfClass:[NSString class]] && [deadSidebar containsObject:n]) [drop addIndex:i];
            }];
            [(NSMutableArray *)items removeObjectsAtIndexes:drop];
        }
    }
}

static NSData *ServeRoute(NSURLRequest *request, NSDictionary *titleInfo,
                          NSInteger *statusOut, NSString **routeOut, NSString **ctypeOut) {
    if (ctypeOut) *ctypeOut = @"application/json";

    // Suggestions are JSONP-ish: imdb$<prefix>({...}). The callback name has to
    // match the prefix the app asked for or it is ignored.
    if (IsSuggestsRequest(request)) {
        return FixtureSuggests(request, statusOut, ctypeOut, routeOut);
    }

    NSString *name = RouteNameForRequest(request);
    if (routeOut) *routeOut = name ? name : @"(none)";
    if (!name) {
        *statusOut = 404;
        return JSONErrorBody(@"IMDb revival: route not built yet");
    }

    // A title route never serves the archived film. If nothing live is known it
    // answers for this tconst with every other field missing: another film's
    // name, cast and plot under the right title is the worst possible outcome.
    if (!titleInfo &&
        ([name isEqualToString:@"md-2012.json"] ||
         [name isEqualToString:@"title-auxiliary.json"] ||
         [name isEqualToString:@"fullcredits.json"])) {
        NSString *tid = TconstForRequest(request);
        if (!tid) tid = LastTitleTconstIfFresh();
        titleInfo = BlankTitleInfo(tid);
    }

    NSString *file = [kRoutesDir stringByAppendingPathComponent:name];
    NSData *raw = [NSData dataWithContentsOfFile:file];
    if (!raw) {
        *statusOut = 503;
        return JSONErrorBody([NSString stringWithFormat:@"IMDb revival: fixture %@ unreadable", name]);
    }
    // The app sets its clock from data.time (-[IMDbEngine
    // adjustClockSkewUsingServerDate:]). The archived 2011 time made every
    // "now" in the app 2011, so a celebrity born in 2006 was "age 4".
    if ([name isEqualToString:@"hello.json"]) {
        *statusOut = 200;
        id hroot = [NSJSONSerialization JSONObjectWithData:raw options:NSJSONReadingMutableContainers error:NULL];
        id hdata = [hroot isKindOfClass:[NSDictionary class]] ? [hroot objectForKey:@"data"] : nil;
        if ([hdata isKindOfClass:[NSMutableDictionary class]]) {
            [hdata setObject:[NSNumber numberWithLongLong:(long long)time(NULL)] forKey:@"time"];
            NSData *hout = [NSJSONSerialization dataWithJSONObject:hroot options:0 error:NULL];
            if (hout) return hout;
        }
        return raw;
    }

    // The layout file is served byte for byte: no exp, no @jstlMeta and nothing
    // per request. 4.33 ships the upstream file first (the rollback test), and
    // the variant with the cs widget is swapped in on the device later.
    if ([name hasPrefix:@"app-config-"]) {
        *statusOut = 200;
        // The title page's banner (IMConstPageHeroImageWidget) returns no photos
        // unless `-[IMAppConfigManager featureEnabled:@"titleHeroImages"]`, which
        // reads device_config.features.titleHeroImages.enabled. The archived
        // config has no such entry, so the banner was always empty. Turn it on
        // here; everything else in the file is served as it is.
        id croot = [NSJSONSerialization JSONObjectWithData:raw
                                                   options:NSJSONReadingMutableContainers
                                                     error:NULL];
        id dc = [croot isKindOfClass:[NSDictionary class]]
                ? [[(NSDictionary *)croot objectForKey:@"data"] objectForKey:@"device_config"] : nil;
        id features = [dc isKindOfClass:[NSMutableDictionary class]] ? [dc objectForKey:@"features"] : nil;
        if ([features isKindOfClass:[NSMutableDictionary class]]) {
            // nameHeroImages is the same gate for a name page's banner.
            for (NSString *f in [NSArray arrayWithObjects:@"titleHeroImages", @"nameHeroImages", nil]) {
                [(NSMutableDictionary *)features setObject:
                 [NSDictionary dictionaryWithObject:[NSNumber numberWithBool:YES] forKey:@"enabled"]
                                                    forKey:f];
            }
            // Message boards closed in 2017; Amazon's DVD lists are gone.
            for (NSString *f in [NSArray arrayWithObjects:@"messageBoards", @"amazonProductLists", nil]) {
                [(NSMutableDictionary *)features setObject:
                 [NSDictionary dictionaryWithObject:[NSNumber numberWithBool:NO] forKey:@"enabled"]
                                                    forKey:f];
            }
            PruneDeadLayout([(NSDictionary *)croot objectForKey:@"data"]);
            NSData *cout = [NSJSONSerialization dataWithJSONObject:croot options:0 error:NULL];
            if (cout) return cout;
        }
        return raw;
    }

    // Coming Soon: the archive's release dates are all years in the past, which
    // is exactly the condition the widget drops groups on, so the served copy has
    // the calendar moved forward (see ShiftComingSoonDates). `exp` is refreshed
    // here as it is for every other JSON route.
    if ([name isEqualToString:@"comingsoon.json"]) {
        id croot = [NSJSONSerialization JSONObjectWithData:raw
                                                   options:NSJSONReadingMutableContainers
                                                     error:NULL];
        if ([croot isKindOfClass:[NSMutableDictionary class]]) {
            NSMutableDictionary *cd = (NSMutableDictionary *)croot;
            [cd setObject:[NSNumber numberWithLongLong:(long long)time(NULL) + 3600]
                   forKey:@"exp"];
            // The list is live whenever TMDB could be reached; only the archive
            // needs its calendar moved, because a live list is already ahead.
            if ([gComingSoonGroups count]) InjectComingSoon(cd, gComingSoonGroups);
            ShiftComingSoonDates(cd);
            NSData *cout = [NSJSONSerialization dataWithJSONObject:cd options:0 error:NULL];
            if (cout) {
                *statusOut = 200;
                return cout;
            }
        }
        *statusOut = 200;
        return raw;
    }

    // Full cast follows the header: the billed names of the open title, not the
    // archived film's whole call sheet.
    if ([name isEqualToString:@"fullcredits.json"] && titleInfo) {
        NSData *fc = FullCreditsForInfo(titleInfo);
        if (fc) {
            *statusOut = 200;
            return fc;
        }
    }

    // The homepage payload is not the app.imdb.com envelope: it carries
    // @jstlMeta instead of exp, and a stale timestamp is the same kind of trap
    // that exp is on maindetails.
    if ([name isEqualToString:@"homepage.json"] ||
        [name isEqualToString:@"title-auxiliary.json"]) {
        id hobj = [NSJSONSerialization JSONObjectWithData:raw
                                                  options:NSJSONReadingMutableContainers
                                                    error:NULL];
        if ([hobj isKindOfClass:[NSMutableDictionary class]]) {
            NSMutableDictionary *hd = (NSMutableDictionary *)hobj;
            id meta = [hd objectForKey:@"@jstlMeta"];
            if ([meta isKindOfClass:[NSMutableDictionary class]]) {
                [(NSMutableDictionary *)meta setObject:[NSNumber numberWithLongLong:(long long)time(NULL)]
                                                forKey:@"timestamp"];
                [(NSMutableDictionary *)meta setObject:[NSNumber numberWithInt:12]
                                                forKey:@"serverTimeMs"];
            }
            // The template is per title; the fixture is one title's data.
            NSString *jtconst = TconstForRequest(request);
            if (jtconst) [hd setObject:jtconst forKey:@"tconst"];
            NSMutableDictionary *jdata = [hd objectForKey:@"data"];
            if (jtconst && [jdata isKindOfClass:[NSMutableDictionary class]]) {
                [(NSMutableDictionary *)jdata setObject:jtconst forKey:@"tconst"];
            }
            // Per-title: the layout, its widget data and the `data` block all
            // move to the film that was asked for.
            if ([name isEqualToString:@"title-auxiliary.json"] && titleInfo) {
                if ([jdata isKindOfClass:[NSMutableDictionary class]]) {
                    ApplyTitleInfoToTitleData((NSMutableDictionary *)jdata, titleInfo);
                    // Same reason as maindetails: responseData reads `resource`.
                    [hd setObject:jdata forKey:@"resource"];
                }
                // The zulu model reads the whole body, so its fields sit at the top.
                ApplyTitleInfoToZuluBody(hd, titleInfo);
                NSMutableDictionary *widgets = TitleWidgetsFromInfo(titleInfo);
                [hd setObject:widgets forKey:@"widgets"];
                if ([titleInfo objectForKey:@"title"]) {
                    [hd setObject:[titleInfo objectForKey:@"title"] forKey:@"title"];
                }
                PatchWidgetNodes([hd objectForKey:@"sections"], widgets);
            }
            NSData *hout = [NSJSONSerialization dataWithJSONObject:hd options:0 error:NULL];
            if (hout) {
                *statusOut = 200;
                return hout;
            }
        }
        *statusOut = 200;
        return raw;
    }

    id obj = [NSJSONSerialization JSONObjectWithData:raw
                                             options:NSJSONReadingMutableContainers
                                               error:NULL];
    if ([obj isKindOfClass:[NSMutableDictionary class]]) {
        NSMutableDictionary *d = (NSMutableDictionary *)obj;
        [d setObject:[NSNumber numberWithLongLong:(long long)time(NULL) + 3600] forKey:@"exp"];

        NSString *tconst = TconstForRequest(request);
        id data = [d objectForKey:@"data"];
        if (tconst && [data isKindOfClass:[NSMutableDictionary class]]) {
            [data setObject:tconst forKey:@"tconst"];
        }
        if (titleInfo && [data isKindOfClass:[NSMutableDictionary class]]) {
            ApplyTitleInfoToTitleData((NSMutableDictionary *)data, titleInfo);
            // `responseData` — what the title widgets actually read — is
            // `rawData[[self keyForDataDictionaryInResponse]]`, and the binary's
            // answer for that key is the literal "resource", not "data". The
            // envelope keeps both: same dictionary under both names, so a getter
            // finds the synopsis whichever key it asks for.
            [d setObject:data forKey:@"resource"];
            // -[IMTitleMaindetailsAppResponse userData] reads `user` from the
            // top of the body (rawData), not from data/resource: that is what
            // the Rate button shows.
            id user = [(NSMutableDictionary *)data objectForKey:@"user"];
            if (user) [d setObject:user forKey:@"user"];
            else [d removeObjectForKey:@"user"];
        }
        NSData *out = [NSJSONSerialization dataWithJSONObject:d options:0 error:NULL];
        if (out) {
            *statusOut = 200;
            return out;
        }
    }

    *statusOut = 200;
    return raw;
}

#pragma mark - live suggestions

// The app asks for `http://sg.media-imdb.com/suggests/…`; upstream answers 301 to
// https, and without tlsfix that hop dies at -9824 (§17). With tlsfix loaded
// (§18) the same path over https returns live JSONP — the exact envelope the app
// parses — so the live response can be relayed as-is, no reshaping.
static NSURL *LiveSuggestsURL(NSURLRequest *request) {
    NSString *path = request.URL.path ? request.URL.path : @"/suggests/";
    NSString *query = request.URL.query;
    NSString *s = [NSString stringWithFormat:@"https://sg.media-imdb.com%@%@", path,
                   [query length] ? [@"?" stringByAppendingString:query] : @""];
    return [NSURL URLWithString:s];
}

// Returns the live body, or nil when it is not usable (no tlsfix, no network,
// non-200, empty, or not the JSONP the client expects) — every nil becomes the
// fixture. Runs on a worker thread, so a 6 s timeout cannot stall the UI.
// One live fetch for both relays (suggestions and images). They differ only in
// timeout, in what counts as a usable body, and in caching, so the request
// plumbing lives here once instead of twice.
// One HTTPS fetch at a time. The crash that survived the two-at-a-time image gate
// was EXC_BAD_ACCESS inside CFNetwork, on the thread of our own
// sendSynchronousRequest: this API spins an internal run loop, and several of
// those in flight at once (search + title + OMDb + TMDB + a grid of posters) is
// not something iOS 6 tolerates. A recursive lock keeps the sequential callers
// (title -> OMDb -> TMDB) working without changing their order.
static NSRecursiveLock *gHTTPLock = nil;
static NSData *FetchHTTPSRaw(NSURL *url, NSTimeInterval timeout, NSInteger *statusOut,
                             NSString **ctypeOut, NSString **errOut);
static NSData *SendHTTPS(NSMutableURLRequest *req, NSInteger *statusOut,
                         NSString **ctypeOut, NSString **errOut);

static NSData *FetchHTTPS(NSURL *url, NSTimeInterval timeout, NSInteger *statusOut,
                          NSString **ctypeOut, NSString **errOut) {
    return FetchHTTPSRaw(url, timeout, statusOut, ctypeOut, errOut);
}

// `sendSynchronousRequest` keeps an internal run loop of its own; several alive at
// once crashed inside CFNetwork (EXC_BAD_ACCESS on our worker thread). This drives
// one connection on the caller's thread with an explicit run loop instead.
@interface IMDBHTTPLoader : NSObject {
    NSMutableData *body;
    NSURLResponse *response;
    NSError *err;
    BOOL done;
}
- (BOOL)finished;
- (NSData *)body;
- (NSURLResponse *)response;
- (NSError *)error;
@end

@implementation IMDBHTTPLoader

- (id)init {
    if ((self = [super init])) body = [[NSMutableData alloc] init];
    return self;
}

- (void)dealloc {
    [body release];
    [response release];
    [err release];
    [super dealloc];
}

- (BOOL)finished { return done; }
- (NSData *)body { return body; }
- (NSURLResponse *)response { return response; }
- (NSError *)error { return err; }

- (void)connection:(NSURLConnection *)c didReceiveResponse:(NSURLResponse *)r {
    [response release];
    response = [r retain];
    [body setLength:0];
}

- (void)connection:(NSURLConnection *)c didReceiveData:(NSData *)d {
    [body appendData:d];
}

- (void)connectionDidFinishLoading:(NSURLConnection *)c { done = YES; }

- (void)connection:(NSURLConnection *)c didFailWithError:(NSError *)e {
    [err release];
    err = [e retain];
    done = YES;
}

@end

// Any method, headers and body. Returns the body for every status, so callers
// that read error bodies (sync services answer 201, 400, 401) can; nil only
// when the request never got an answer. One request at a time (gHTTPLock).
static NSData *SendHTTPS(NSMutableURLRequest *req, NSInteger *statusOut,
                         NSString **ctypeOut, NSString **errOut) {
    // Live means live: a cached copy would hide a broken TLS path and make the
    // fixture fallback unreachable (§18.3).
    [req setCachePolicy:NSURLRequestReloadIgnoringLocalCacheData];
    if (![req valueForHTTPHeaderField:@"User-Agent"])
        [req setValue:@"IMDb/3.4.2 (iPad; iPhone OS 6.1.3)" forHTTPHeaderField:@"User-Agent"];
    // Must not be re-intercepted: this request is the tweak talking to the world.
    [NSURLProtocol setProperty:[NSNumber numberWithBool:YES] forKey:kServedKey inRequest:req];

    // The run-loop loader built on IMDBHTTPLoader made things worse: it crashed at
    // launch inside its own delegate callback (thread 20, objc_msgSend on a dead
    // object), so this stays on the synchronous call — now with one request alive
    // at a time (gHTTPLock) and with small image bodies, which was the condition
    // the search crash actually needed.
    if (!gHTTPLock) gHTTPLock = [[NSRecursiveLock alloc] init];
    [gHTTPLock lock];
    NSHTTPURLResponse *resp = nil;
    NSError *err = nil;
    NSData *body = [NSURLConnection sendSynchronousRequest:req
                                         returningResponse:(NSURLResponse **)&resp
                                                     error:&err];
    [gHTTPLock unlock];
    if (statusOut) *statusOut = resp ? [resp statusCode] : 0;
    if (ctypeOut) *ctypeOut = resp ? [[resp allHeaderFields] objectForKey:@"Content-Type"] : nil;
    if (!resp) {
        // A 401 carrying WWW-Authenticate comes back as this error with no
        // response; callers that refresh a token need to see the 401.
        if ([[err domain] isEqualToString:NSURLErrorDomain] && [err code] == NSURLErrorUserCancelledAuthentication) {
            if (statusOut) *statusOut = 401;
            return [NSData data];
        }
        if (errOut) *errOut = err ? [NSString stringWithFormat:@"%@ %ld", [err domain], (long)[err code]] : @"no response";
        return nil;
    }
    return body ? body : [NSData data];
}

static NSData *FetchHTTPSRaw(NSURL *url, NSTimeInterval timeout, NSInteger *statusOut,
                             NSString **ctypeOut, NSString **errOut) {
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url];
    [req setTimeoutInterval:timeout];
    NSInteger status = 0;
    NSData *body = SendHTTPS(req, &status, ctypeOut, errOut);
    if (statusOut) *statusOut = status;
    if (!body) return nil;
    if (status != 200 || ![body length]) {
        if (errOut) *errOut = [NSString stringWithFormat:@"status %ld, %lu bytes",
                               (long)status, (unsigned long)[body length]];
        return nil;
    }
    return body;
}

static NSData *FetchLiveSuggests(NSURL *url, NSInteger *statusOut, NSString **errOut) {
    NSData *body = FetchHTTPS(url, 6.0, statusOut, NULL, errOut);
    if (!body) return nil;
    // Guard the contract, not the content: a non-JSONP body would be silently
    // ignored by the app, which looks exactly like an empty result list.
    NSRange r = [body rangeOfData:[@"imdb$" dataUsingEncoding:NSUTF8StringEncoding]
                          options:0 range:NSMakeRange(0, MIN((NSUInteger)16, [body length]))];
    if (r.location == NSNotFound) {
        if (errOut) *errOut = @"body is not JSONP";
        return nil;
    }
    return body;
}

#pragma mark - live per-title lookup

// A tconst is a valid suggestion query, so a title opened from a chart or a link
// needs no search text. The first path segment is the query's first character;
// the upsream accepts any of them for an id query, and this keeps the URL in the
// shape the endpoint documents.
static NSURL *SuggestionURLForQuery(NSString *query) {
    NSString *prefix = @"t";
    if ([query length]) prefix = [[query substringToIndex:1] lowercaseString];
    NSString *escaped = [query stringByAddingPercentEscapesUsingEncoding:NSUTF8StringEncoding];
    return [NSURL URLWithString:[NSString stringWithFormat:
                                @"https://v3.sg.media-imdb.com/suggestion/%@/%@.json",
                                prefix, escaped]];
}

#pragma mark - user-supplied API keys

// The one key the tweak needs is TMDB's; IMDb's own ratings and Metascore come
// from its public GraphQL endpoint and need none. It is never compiled in and
// never committed: put it in /Library/IMDbRevival/keys.plist as { TMDBAPIKey },
// or in the com.imdbrevival.settings preference domain, which is where the
// Settings pane writes it (and where the first-run alert saves it). A missing
// key simply disables TMDB; the page degrades to what the suggestion API knows.
static NSString * const kKeysPath = @"/Library/IMDbRevival/keys.plist";
static NSMutableDictionary *gKeys = nil;

// Settings, read once per launch. Two sources, the second winning for any
// non-empty value: /Library/IMDbRevival/keys.plist (hand-written) and the
// Settings pane's domain, com.imdbrevival.settings (PreferenceLoader writes
// /var/mobile/Library/Preferences/com.imdbrevival.settings.plist). Keys:
// TMDBAPIKey, Logging, and the rest of the Settings pane. Changing a value
// takes effect on the next launch of IMDb, except a key saved by first launch.
static NSDictionary *RevivalSettings(void) {
    if (gKeys) return gKeys;
    NSMutableDictionary *d = [[NSMutableDictionary alloc] init];
    NSArray *paths = [NSArray arrayWithObjects:kKeysPath,
                      @"/var/mobile/Library/Preferences/com.imdbrevival.settings.plist", nil];
    for (NSString *path in paths) {
        NSData *raw = [NSData dataWithContentsOfFile:path];
        if (![raw length]) continue;
        id root = [NSPropertyListSerialization propertyListWithData:raw options:0 format:NULL error:NULL];
        if (![root isKindOfClass:[NSDictionary class]]) continue;
        for (id k in (NSDictionary *)root) {
            id v = [root objectForKey:k];
            if ([v isKindOfClass:[NSString class]]) {
                v = [(NSString *)v stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                if (![v length]) continue;
            }
            [d setObject:v forKey:k];
        }
    }
    gKeys = d;
    return gKeys;
}

static NSString *APIKey(NSString *name) {
    id v = [RevivalSettings() objectForKey:name];
    if (![v isKindOfClass:[NSString class]] || ![v length]) {
        v = [[NSUserDefaults standardUserDefaults] stringForKey:name];
    }
    if (![v isKindOfClass:[NSString class]] || ![v length]) return nil;
    return v;
}

// The country for certificates, release dates, where to watch and the
// Coming Soon / In Theaters lists. Settings > Region (Region): a two-letter
// code, or "auto" (the default) for the device's region format.
static NSString *Region(void) {
    static NSString *r = nil;
    if (r) return r;
    NSString *v = APIKey(@"Region");
    if (![v length] || [v isEqualToString:@"auto"]) v = [[NSLocale currentLocale] objectForKey:NSLocaleCountryCode];
    r = [([v length] == 2 ? [v uppercaseString] : @"US") copy];
    return r;
}

#pragma mark - IMDb ratings, TMDB (fills what the suggestion API cannot)

// The fields OMDb used to supply that TMDB has no equivalent of are the IMDb
// rating, its vote count and the Metascore. IMDb's public GraphQL endpoint
// answers all three by tconst and needs no key, only the client name its own
// web client sends; without that header CloudFront answers 403 (measured from
// the Mac, 2026-12-21). Films, series and episodes all answer here.
#pragma mark - IMDb GraphQL: ratings, Metascore and trailers

// A GraphQL field that is a LocalizedString ({ value: "..." }) or a plain
// scalar. Returns the text or nil.
static NSString *GraphqlValue(id root, NSString *field) {
    if (![root isKindOfClass:[NSDictionary class]]) return nil;
    id v = [root objectForKey:field];
    if ([v isKindOfClass:[NSDictionary class]]) v = [v objectForKey:@"value"];
    return SuggestionString(v);
}

static NSNumber *GraphqlNumber(id root, NSString *field) {
    if (![root isKindOfClass:[NSDictionary class]]) return nil;
    id v = [root objectForKey:field];
    if ([v isKindOfClass:[NSDictionary class]]) v = [v objectForKey:@"value"];
    if ([v isKindOfClass:[NSNumber class]]) return v;
    if ([v isKindOfClass:[NSString class]] && [v length]) {
        double d = [v doubleValue];
        if (d != 0) return [NSNumber numberWithDouble:d];
    }
    return nil;
}

// The `Expires=...` epoch of a signed IMDb video URL, or 0 when absent.
// CloudFront puts it in the query string; the signature is useless after it.
static long long URLExpiry(NSString *url) {
    if (![url isKindOfClass:[NSString class]]) return 0;
    NSRange r = [url rangeOfString:@"Expires="];
    if (r.location == NSNotFound) return 0;
    NSUInteger i = r.location + r.length;
    long long n = 0;
    NSUInteger digits = 0;
    while (i < [url length] && digits < 12) {
        unichar c = [url characterAtIndex:i];
        if (c < '0' || c > '9') break;
        n = n * 10 + (c - '0');
        digits++;
        i++;
    }
    return digits ? n : 0;
}

// primaryVideos -> [{id, name, description, runtime, expires, playback:
// [{url, mimeType}]}], plus the earliest expiry. Written even when empty, so
// the caller can tell "this title has no trailer" from a failed request.
static void ParseImdbVideos(id title, NSMutableDictionary *out) {
    if (![out isKindOfClass:[NSMutableDictionary class]]) return;
    NSMutableArray *videos = [NSMutableArray array];
    long long minExpiry = 0;
    id pv = [title isKindOfClass:[NSDictionary class]] ? [title objectForKey:@"primaryVideos"] : nil;
    id edges = [pv isKindOfClass:[NSDictionary class]] ? [pv objectForKey:@"edges"] : nil;
    if ([edges isKindOfClass:[NSArray class]]) {
        for (id e in (NSArray *)edges) {
            id node = [e isKindOfClass:[NSDictionary class]] ? [e objectForKey:@"node"] : nil;
            if (![node isKindOfClass:[NSDictionary class]]) continue;
            NSString *vid = SuggestionString([node objectForKey:@"id"]);
            if (![vid length]) continue;
            NSMutableArray *play = [NSMutableArray array];
            long long vexp = 0;
            id urls = [node objectForKey:@"playbackURLs"];
            if ([urls isKindOfClass:[NSArray class]]) {
                for (id u in (NSArray *)urls) {
                    if (![u isKindOfClass:[NSDictionary class]]) continue;
                    NSString *url = SuggestionString([u objectForKey:@"url"]);
                    NSString *mime = SuggestionString([u objectForKey:@"mimeType"]);
                    if (![url length]) continue;
                    [play addObject:[NSDictionary dictionaryWithObjectsAndKeys:
                                      url, @"url", (mime ? mime : @""), @"mimeType", nil]];
                    long long x = URLExpiry(url);
                    if (x > 0 && (vexp == 0 || x < vexp)) vexp = x;
                }
            }
            if (![play count]) continue;
            NSMutableDictionary *v = [NSMutableDictionary dictionary];
            [v setObject:vid forKey:@"id"];
            NSString *name = GraphqlValue(node, @"name");
            if ([name length]) [v setObject:name forKey:@"name"];
            NSString *desc = GraphqlValue(node, @"description");
            if ([desc length]) [v setObject:desc forKey:@"description"];
            NSNumber *rt = GraphqlNumber(node, @"runtime");
            if (rt) [v setObject:rt forKey:@"runtime"];
            [v setObject:play forKey:@"playback"];
            if (vexp > 0) {
                [v setObject:[NSNumber numberWithLongLong:vexp] forKey:@"expires"];
                if (minExpiry == 0 || vexp < minExpiry) minExpiry = vexp;
            }
            [videos addObject:v];
        }
    }
    [out setObject:videos forKey:@"primaryVideos"];
    if (minExpiry > 0) [out setObject:[NSNumber numberWithLongLong:minExpiry] forKey:@"trailerExpires"];
    else [out removeObjectForKey:@"trailerExpires"];
}

// One IMDb GraphQL POST, the title object from its answer. The client name
// header is what makes CloudFront answer 200 instead of 403.
static id ImdbGraphqlTitle(NSString *query, NSString **errOut) {
    NSDictionary *payload = [NSDictionary dictionaryWithObject:query forKey:@"query"];
    NSData *body = [NSJSONSerialization dataWithJSONObject:payload options:0 error:NULL];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:
        [NSURL URLWithString:@"https://api.graphql.imdb.com/"]];
    [req setTimeoutInterval:8.0];
    [req setHTTPMethod:@"POST"];
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [req setValue:@"imdb-web-next" forHTTPHeaderField:@"x-imdb-client-name"];
    [req setValue:Region() forHTTPHeaderField:@"x-imdb-user-country"];
    [req setValue:@"en-US" forHTTPHeaderField:@"x-imdb-user-language"];
    [req setHTTPBody:body];

    NSInteger status = 0;
    NSString *err = nil;
    NSData *d = SendHTTPS(req, &status, NULL, &err);
    if (!d || status != 200) {
        if (errOut) *errOut = err ? err : [NSString stringWithFormat:@"imdb: status %ld", (long)status];
        return nil;
    }
    id root = [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL];
    id data = [root isKindOfClass:[NSDictionary class]] ? [root objectForKey:@"data"] : nil;
    id title = [data isKindOfClass:[NSDictionary class]] ? [data objectForKey:@"title"] : nil;
    if (![title isKindOfClass:[NSDictionary class]]) {
        if (errOut) *errOut = @"imdb: no title";
        return nil;
    }
    return title;
}

// The IMDb rating, votes, Metascore and primary videos (the trailer's signed
// playback URLs) in one request. primaryVideos is what lets the app's own
// trailer button play natively; the URLs are CloudFront-signed and expire in
// about a day, which `trailerExpires` records.
static NSMutableDictionary *FetchImdbGraphql(NSString *tconst, NSString **errOut) {
    if (![tconst hasPrefix:@"tt"]) {
        if (errOut) *errOut = @"imdb: not an id";
        return nil;
    }
    // Synthetic ids (tt99/tt98/tt97 + TMDB id) are not IMDb ids.
    if ([tconst length] == 12) {
        if (errOut) *errOut = @"imdb: synthetic id";
        return nil;
    }
    NSString *query = [NSString stringWithFormat:
        @"query { title(id: \"%@\") { ratingsSummary { aggregateRating voteCount } "
        @"metacritic { metascore { score } } primaryVideos { edges { node { id "
        @"name { value } description { value } runtime { value } playbackURLs { url mimeType } } } } } }",
        tconst];
    id title = ImdbGraphqlTitle(query, errOut);
    if (!title) return nil;

    NSMutableDictionary *info = [NSMutableDictionary dictionaryWithObject:tconst forKey:@"tconst"];
    id rs = [title objectForKey:@"ratingsSummary"];
    id rating = [rs isKindOfClass:[NSDictionary class]] ? [rs objectForKey:@"aggregateRating"] : nil;
    if ([rating isKindOfClass:[NSNumber class]] && [rating doubleValue] > 0)
        [info setObject:rating forKey:@"rating"];
    id votes = [rs isKindOfClass:[NSDictionary class]] ? [rs objectForKey:@"voteCount"] : nil;
    if ([votes isKindOfClass:[NSNumber class]] && [votes longLongValue] > 0)
        [info setObject:votes forKey:@"votes"];
    id mc = [title objectForKey:@"metacritic"];
    id ms = [mc isKindOfClass:[NSDictionary class]] ? [mc objectForKey:@"metascore"] : nil;
    id score = [ms isKindOfClass:[NSDictionary class]] ? [ms objectForKey:@"score"] : nil;
    if ([score isKindOfClass:[NSNumber class]] && [score intValue] > 0)
        [info setObject:score forKey:@"metascore"];
    ParseImdbVideos(title, info);
    return [info count] > 1 ? info : nil;
}

// The same primaryVideos query alone: used to renew the signed trailer URLs
// after they expire, without refetching the whole title.
static NSDictionary *FetchImdbVideos(NSString *tconst, NSString **errOut) {
    if (![tconst hasPrefix:@"tt"]) return nil;
    if ([tconst length] == 12) return nil;
    NSString *query = [NSString stringWithFormat:
        @"query { title(id: \"%@\") { primaryVideos { edges { node { id name { value } "
        @"description { value } runtime { value } playbackURLs { url mimeType } } } } } }",
        tconst];
    id title = ImdbGraphqlTitle(query, errOut);
    if (!title) return nil;
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    ParseImdbVideos(title, out);
    return out;
}

#pragma mark - trailers (primaryVideos -> the app's native player)

// The signed trailer URLs are good for about a day. Refresh shortly before
// they expire; an entry with no known expiry is left alone.
static BOOL TrailerExpired(NSDictionary *info) {
    if (![info isKindOfClass:[NSDictionary class]]) return NO;
    id videos = [info objectForKey:@"primaryVideos"];
    if (![videos isKindOfClass:[NSArray class]] || ![videos count]) return NO;
    id exp = [info objectForKey:@"trailerExpires"];
    long long e = [exp respondsToSelector:@selector(longLongValue)] ? [exp longLongValue] : 0;
    if (e <= 0) return NO;
    return (long long)time(NULL) > e - 900;
}

// One trailer: prefer a video named Official/Theatrical Trailer, then the
// longest one (the main trailer, not a 30-second spot).
static NSDictionary *BestTrailerVideo(NSDictionary *info) {
    if (![info isKindOfClass:[NSDictionary class]]) return nil;
    id videos = [info objectForKey:@"primaryVideos"];
    if (![videos isKindOfClass:[NSArray class]] || ![videos count]) return nil;
    NSDictionary *best = nil;
    double bestScore = -1;
    for (id v in (NSArray *)videos) {
        if (![v isKindOfClass:[NSDictionary class]]) continue;
        id rtv = [v objectForKey:@"runtime"];
        double rt = [rtv respondsToSelector:@selector(doubleValue)] ? [rtv doubleValue] : 0;
        id nv = [v objectForKey:@"name"];
        NSString *name = [nv isKindOfClass:[NSString class]] ? [(NSString *)nv lowercaseString] : @"";
        double score = rt;
        if ([name rangeOfString:@"official trailer"].location != NSNotFound) score += 100000;
        else if ([name rangeOfString:@"theatrical trailer"].location != NSNotFound) score += 90000;
        else if ([name rangeOfString:@"trailer"].location != NSNotFound) score += 10000;
        if (score > bestScore) { bestScore = score; best = v; }
    }
    return best;
}

// The three encodings the app's player asks for by type: 0 = "iPhone 3G"
// (480x270), 1 = "HD 480p" (854x480), 2 = "HD 720p" (1280x720). IMDb's MP4
// variants are identified by the stable code in their path: dx9ykf = 480x270,
// pgv4ql = 854x480, 8cjq25 = 1280x720 (all H.264 + AAC, iOS 6-safe); the HLS
// master is the fallback when a variant is missing. Keyed by format name: the
// title page's `trailer` resource reads it as a dictionary, and the home
// hero turns its values into the IMZuluVideo `encodings` array.
static NSDictionary *TrailerEncodingsFromBest(NSDictionary *best) {
    if (![best isKindOfClass:[NSDictionary class]]) return nil;
    NSString *std = nil, *v480 = nil, *v720 = nil, *hls = nil, *anyMp4 = nil;
    id play = [best objectForKey:@"playback"];
    for (id p in ([play isKindOfClass:[NSArray class]] ? play : [NSArray array])) {
        if (![p isKindOfClass:[NSDictionary class]]) continue;
        NSString *url = [p objectForKey:@"url"];
        if (![url isKindOfClass:[NSString class]] || ![url length]) continue;
        NSString *mime = [p objectForKey:@"mimeType"];
        mime = [mime isKindOfClass:[NSString class]] ? [mime lowercaseString] : @"";
        if ([mime rangeOfString:@"mpegurl"].location != NSNotFound) {
            if (!hls) hls = url;
            continue;
        }
        if ([mime rangeOfString:@"mp4"].location == NSNotFound) continue;
        if (!anyMp4) anyMp4 = url;
        if ([url rangeOfString:@"-dx9ykf"].location != NSNotFound) { if (!std) std = url; }
        else if ([url rangeOfString:@"-pgv4ql"].location != NSNotFound) { if (!v480) v480 = url; }
        else if ([url rangeOfString:@"-8cjq25"].location != NSNotFound) { if (!v720) v720 = url; }
    }
    if (!std) std = v480 ? v480 : (anyMp4 ? anyMp4 : hls);
    if (!v480) v480 = std ? std : hls;
    if (!v720) v720 = hls ? hls : v480;
    if (!std || !v480 || !v720) return nil;

    NSMutableDictionary *enc = [NSMutableDictionary dictionary];
    [enc setObject:[NSDictionary dictionaryWithObjectsAndKeys:
                    @"iPhone 3G", @"format", std, @"url", nil] forKey:@"iPhone 3G"];
    [enc setObject:[NSDictionary dictionaryWithObjectsAndKeys:
                    @"HD 480p", @"format", v480, @"url", nil] forKey:@"HD 480p"];
    [enc setObject:[NSDictionary dictionaryWithObjectsAndKeys:
                    @"HD 720p", @"format", v720, @"url", nil] forKey:@"HD 720p"];
    return enc;
}

// The title's `trailer` resource in the 2012 shape (the same one the archived
// title-auxiliary fixture carries). The app's IMTrailerVideo reads the three
// encodings by format: "iPhone 3G" (standard), "HD 480p" and "HD 720p", and
// IMMoviePlayerViewController plays the URL natively.
static NSDictionary *TrailerResourceFromInfo(NSDictionary *info) {
    if (![info isKindOfClass:[NSDictionary class]]) return nil;
    NSDictionary *best = BestTrailerVideo(info);
    if (!best) return nil;
    id be = [best objectForKey:@"expires"];
    long long bexp = [be respondsToSelector:@selector(longLongValue)] ? [be longLongValue] : 0;
    if (bexp > 0 && (long long)time(NULL) > bexp - 60) return nil;   // expired; refresh should have run
    NSDictionary *enc = TrailerEncodingsFromBest(best);
    if (!enc) return nil;

    NSString *tconst = [info objectForKey:@"tconst"];
    NSString *title = [info objectForKey:@"title"];
    NSString *year = [info objectForKey:@"year"];
    NSString *type = [info objectForKey:@"type"];
    if (![type isKindOfClass:[NSString class]] || ![type length]) type = @"feature";
    NSDictionary *img = PosterImageFromInfo(info);
    NSMutableDictionary *rel = [NSMutableDictionary dictionary];
    if ([title isKindOfClass:[NSString class]] && [title length]) [rel setObject:title forKey:@"title"];
    [rel setObject:type forKey:@"type"];
    if ([tconst isKindOfClass:[NSString class]] && [tconst length]) [rel setObject:tconst forKey:@"title_id"];
    if ([year isKindOfClass:[NSString class]] && [year length]) [rel setObject:year forKey:@"year"];
    if (img) [rel setObject:img forKey:@"image"];

    NSString *vid = [best objectForKey:@"id"];
    if (![vid isKindOfClass:[NSString class]]) vid = @"";
    NSString *vname = [best objectForKey:@"name"];
    if (![vname isKindOfClass:[NSString class]] || ![vname length]) vname = @"Trailer";
    NSString *vdesc = [best objectForKey:@"description"];
    if (![vdesc isKindOfClass:[NSString class]] || ![vdesc length]) {
        vdesc = ([title isKindOfClass:[NSString class]] && [title length])
                ? [NSString stringWithFormat:@"Trailer for %@", title] : @"Trailer";
    }
    NSNumber *rt = [best objectForKey:@"runtime"];
    if (![rt isKindOfClass:[NSNumber class]]) rt = nil;

    NSMutableDictionary *res = [NSMutableDictionary dictionary];
    [res setObject:@"mobile.media.video" forKey:@"@type"];
    [res setObject:vid forKey:@"id"];
    [res setObject:vname forKey:@"title"];
    [res setObject:vdesc forKey:@"description"];
    [res setObject:@"Trailer" forKey:@"content_type"];
    if (rt) [res setObject:[NSNumber numberWithInt:[rt intValue]] forKey:@"duration_seconds"];
    [res setObject:enc forKey:@"encodings"];
    [res setObject:rel forKey:@"relatedTitle"];
    NSDictionary *slate = nil;
    NSString *backdrop = [info objectForKey:@"backdrop"];
    if ([backdrop isKindOfClass:[NSString class]] && [backdrop length])
        slate = TmdbImage(backdrop, 1280, 720);
    if (!slate) slate = img;
    if (slate) [res setObject:[NSArray arrayWithObject:slate] forKey:@"slates"];

    ProbeEmit([NSDictionary dictionaryWithObjectsAndKeys:
               @"trailer", @"event",
               ([tconst isKindOfClass:[NSString class]] ? tconst : @""), @"tconst",
               vid, @"video",
               vname, @"name",
               [NSNumber numberWithUnsignedInteger:[enc count]], @"formats",
               (rt ? rt : [NSNumber numberWithInt:0]), @"runtime",
               ProbeISO8601(), @"ts",
               [NSNumber numberWithInt:(int)getpid()], @"pid", nil]);
    return res;
}

// A TMDB file name (poster_path, backdrop_path) -> the URL the app asks for.
// Posters and stills are parked under /images/tmdb/ on the image host, which
// the image route relays at the width the app draws.
static NSString *TmdbFileURL(NSString *file) {
    if (![file isKindOfClass:[NSString class]] || ![file length]) return nil;
    if ([file hasPrefix:@"/"]) file = [file substringFromIndex:1];
    if (![file length]) return nil;
    return [@"http://ia.media-imdb.com/images/tmdb/" stringByAppendingString:file];
}

// TMDB user reviews in the app's IMUserComment shape (user_name, date as
// yyyy-MM-dd, summary, text, user_rating out of 10). TMDB reviews have no
// headline, so the summary is the review's first sentence, shortened.
static NSString *ReviewSummary(NSString *text) {
    NSString *t = [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    NSRange nl = [t rangeOfCharacterFromSet:[NSCharacterSet newlineCharacterSet]];
    if (nl.location != NSNotFound) t = [t substringToIndex:nl.location];
    NSRange dot = [t rangeOfString:@". "];
    if (dot.location != NSNotFound && dot.location < 100) t = [t substringToIndex:dot.location + 1];
    if ([t length] > 90) {
        t = [[[t substringToIndex:87] stringByTrimmingCharactersInSet:
              [NSCharacterSet whitespaceCharacterSet]] stringByAppendingString:@"\u2026"];
    }
    return t;
}

static NSArray *UserCommentsFromTmdbReviews(id results) {
    NSMutableArray *out = [NSMutableArray array];
    if (![results isKindOfClass:[NSArray class]]) return out;
    for (id r in (NSArray *)results) {
        if ([out count] >= 20) break;
        if (![r isKindOfClass:[NSDictionary class]]) continue;
        NSString *text = TmdbString(r, @"content");
        if (![text length]) continue;
        text = [text stringByReplacingOccurrencesOfString:@"\r\n" withString:@"\n"];
        text = [text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        NSString *author = TmdbString(r, @"author");
        NSMutableDictionary *e = [NSMutableDictionary dictionary];
        [e setObject:([author length] ? author : @"TMDB user") forKey:@"user_name"];
        [e setObject:text forKey:@"text"];
        [e setObject:ReviewSummary(text) forKey:@"summary"];
        [e setObject:@"G" forKey:@"status"];
        NSString *created = TmdbString(r, @"created_at");
        if ([created length] >= 10) [e setObject:[created substringToIndex:10] forKey:@"date"];
        id details = [r objectForKey:@"author_details"];
        id rating = [details isKindOfClass:[NSDictionary class]] ? [details objectForKey:@"rating"] : nil;
        if ([rating isKindOfClass:[NSNumber class]] && [rating doubleValue] > 0) {
            [e setObject:[NSNumber numberWithInt:(int)lround([rating doubleValue])] forKey:@"user_rating"];
        }
        [out addObject:e];
    }
    return out;
}

// Two requests, only on the full-credits route: find the movie from the IMDb id,
// then its credits. Returns [{name, character, profile}] or nil.
// The /find answer carries more than the cast: `overview` is the synopsis and
// `backdrop_path` the wide still, and both come back on the same request the
// cast row already pays for. `metaOut` hands them to the caller instead of
// throwing them away.
// The chosen region's slice of the details answer: certificate (MTRCB "R-13"
// in PH), release date (first theatrical, else digital) and the streaming
// services (flatrate, in TMDB's display order; data by JustWatch). Absent
// values stay absent: the details page shows no certificate or date rather than
// guessing another region's.
static void ApplyRegionalMeta(NSMutableDictionary *meta, id droot, NSString *kind) {
    NSString *R = Region();
    [meta setObject:R forKey:@"tmdbRegion"];
    if ([kind isEqualToString:@"tv"]) {
        id rows = [[droot objectForKey:@"content_ratings"] isKindOfClass:[NSDictionary class]]
                  ? [[droot objectForKey:@"content_ratings"] objectForKey:@"results"] : nil;
        for (id row in ([rows isKindOfClass:[NSArray class]] ? rows : nil)) {
            if (![row isKindOfClass:[NSDictionary class]] || ![TmdbString(row, @"iso_3166_1") isEqualToString:R]) continue;
            NSString *c = TmdbString(row, @"rating");
            if ([c length]) [meta setObject:c forKey:@"regionCert"];
        }
    } else {
        id rows = [[droot objectForKey:@"release_dates"] isKindOfClass:[NSDictionary class]]
                  ? [[droot objectForKey:@"release_dates"] objectForKey:@"results"] : nil;
        for (id row in ([rows isKindOfClass:[NSArray class]] ? rows : nil)) {
            if (![row isKindOfClass:[NSDictionary class]] || ![TmdbString(row, @"iso_3166_1") isEqualToString:R]) continue;
            id dates = [row objectForKey:@"release_dates"];
            NSString *cert = nil, *theatrical = nil, *digital = nil;
            for (id d in ([dates isKindOfClass:[NSArray class]] ? dates : nil)) {
                if (![d isKindOfClass:[NSDictionary class]]) continue;
                int type = [[d objectForKey:@"type"] intValue];
                NSString *c = TmdbString(d, @"certification");
                if ([c length] && (!cert || type == 3)) cert = c;
                NSString *date = TmdbString(d, @"release_date");
                if ([date length] < 10) continue;
                date = [date substringToIndex:10];
                if ((type == 2 || type == 3) && (!theatrical || [date compare:theatrical] == NSOrderedAscending)) theatrical = date;
                if (type == 4 && (!digital || [date compare:digital] == NSOrderedAscending)) digital = date;
            }
            if (cert) [meta setObject:cert forKey:@"regionCert"];
            if (theatrical || digital) [meta setObject:(theatrical ? theatrical : digital) forKey:@"regionReleased"];
        }
    }
    id wp = [[droot objectForKey:@"watch/providers"] isKindOfClass:[NSDictionary class]]
            ? [[droot objectForKey:@"watch/providers"] objectForKey:@"results"] : nil;
    id here = [wp isKindOfClass:[NSDictionary class]] ? [wp objectForKey:R] : nil;
    id flat = [here isKindOfClass:[NSDictionary class]] ? [here objectForKey:@"flatrate"] : nil;
    if ([flat isKindOfClass:[NSArray class]]) {
        NSArray *sorted = [flat sortedArrayUsingComparator:^NSComparisonResult(id a, id b) {
            return [[a objectForKey:@"display_priority"] compare:[b objectForKey:@"display_priority"]];
        }];
        NSMutableArray *names = [NSMutableArray array];
        for (id p in sorted) {
            NSString *n = [p isKindOfClass:[NSDictionary class]] ? TmdbString(p, @"provider_name") : nil;
            if ([n length] && ![names containsObject:n]) [names addObject:n];
        }
        if ([names count]) [meta setObject:names forKey:@"providers"];
    }
}

static NSArray *FetchTmdbCastMeta(NSString *tconst, NSString **errOut,
                                  NSMutableDictionary **metaOut) {
    if (metaOut) *metaOut = nil;
    NSString *key = APIKey(@"TMDBAPIKey");
    if (!key) {
        if (errOut) *errOut = @"no TMDB key";
        return nil;
    }

    NSString *kind = nil;
    id picked = nil;
    NSString *syntheticPath = nil;
    // A synthetic id already names a TMDB title: tt99 + movie id, tt98 + series
    // id, tt97 + a stored episode ref. No /find request exists for those (they
    // are not IMDb ids), so the page is built straight from the TMDB id it
    // carries. This is what lets a search result with no IMDb id still open.
    if ([tconst length] == 12 && [tconst hasPrefix:@"tt99"]) {
        NSString *sid = TmdbIdFromSynthetic(tconst, @"tt99");
        if (sid) { kind = @"movie"; syntheticPath = [NSString stringWithFormat:@"movie/%@", sid]; }
    } else if ([tconst length] == 12 && [tconst hasPrefix:@"tt98"]) {
        NSString *sid = TmdbIdFromSynthetic(tconst, @"tt98");
        if (sid) { kind = @"tv"; syntheticPath = [NSString stringWithFormat:@"tv/%@", sid]; }
    } else if ([tconst length] == 12 && [tconst hasPrefix:@"tt97"]) {
        NSString *ref = nil;
        @synchronized([NSMutableDictionary class]) {
            ref = [[[EpisodeRefsLocked() objectForKey:tconst] retain] autorelease];
        }
        NSArray *p = [ref componentsSeparatedByString:@"/"];
        if ([p count] == 3) {
            kind = @"episode";
            syntheticPath = [NSString stringWithFormat:@"tv/%@/season/%@/episode/%@",
                              [p objectAtIndex:0], [p objectAtIndex:1], [p objectAtIndex:2]];
        }
    }

    if (!kind) {
        NSString *find = [NSString stringWithFormat:
                          @"https://api.themoviedb.org/3/find/%@?external_source=imdb_id&api_key=%@",
                          tconst, key];
        NSData *body = FetchHTTPS([NSURL URLWithString:find], 8.0, NULL, NULL, errOut);
        if (!body) return nil;
        id root = [NSJSONSerialization JSONObjectWithData:body options:0 error:NULL];
        // /find answers with movie_results and tv_results side by side, and a
        // series only ever appears under tv_results. That is why films got a
        // cast and every series answered "tmdb: no movie_result" — tt0412142,
        // tt11198330, tt15677150 and tt8416494 in the 4.25 log — leaving the
        // cast row empty.
        kind = @"movie";
        if ([root isKindOfClass:[NSDictionary class]]) {
            id movies = [root objectForKey:@"movie_results"];
            id shows = [root objectForKey:@"tv_results"];
            // An episode's IMDb id lands under tv_episode_results, with its
            // show id and numbers: its own credits (regulars plus guests).
            id episodes = [root objectForKey:@"tv_episode_results"];
            if ([movies isKindOfClass:[NSArray class]] && [movies count]) {
                picked = [movies objectAtIndex:0];
            } else if ([shows isKindOfClass:[NSArray class]] && [shows count]) {
                picked = [shows objectAtIndex:0];
                kind = @"tv";
            } else if ([episodes isKindOfClass:[NSArray class]] && [episodes count]) {
                picked = [episodes objectAtIndex:0];
                kind = @"episode";
            }
        }
        if (!picked) {
            if (errOut) *errOut = @"tmdb: no movie or tv result";
            return nil;
        }
    }

    BOOL isEpisode = [kind isEqualToString:@"episode"];
    BOOL isTV = [kind isEqualToString:@"tv"];
    // The TMDB path every request below is made on.
    NSString *tmdbPath = syntheticPath;
    if (!tmdbPath) {
        if (isEpisode) {
            id show = [picked objectForKey:@"show_id"];
            id sn = [picked objectForKey:@"season_number"], en = [picked objectForKey:@"episode_number"];
            if (![show respondsToSelector:@selector(stringValue)] || ![sn respondsToSelector:@selector(stringValue)] ||
                ![en respondsToSelector:@selector(stringValue)]) return nil;
            tmdbPath = [NSString stringWithFormat:@"tv/%@/season/%@/episode/%@",
                        [show stringValue], [sn stringValue], [en stringValue]];
        } else {
            id movieId = [picked objectForKey:@"id"];
            if (![movieId respondsToSelector:@selector(stringValue)]) return nil;
            tmdbPath = [NSString stringWithFormat:@"%@/%@", kind, [movieId stringValue]];
        }
    }

    if (metaOut) {
        NSMutableDictionary *meta = [NSMutableDictionary dictionary];
        [meta setObject:kind forKey:@"tmdbKind"];
        // The /find answer carries these already for a movie or series; the
        // details request below overwrites them with the same fields.
        if ([picked isKindOfClass:[NSDictionary class]]) {
            NSString *overview = TmdbString(picked, @"overview");
            if ([overview length]) [meta setObject:overview forKey:@"overview"];
            NSString *backdrop = TmdbString(picked, isEpisode ? @"still_path" : @"backdrop_path");
            if ([backdrop hasPrefix:@"/"]) backdrop = [backdrop substringFromIndex:1];
            if ([backdrop length]) [meta setObject:backdrop forKey:@"backdrop"];
        }
        *metaOut = meta;
    }

    // The title page's Photos row: TMDB's wide stills for the same id. Kept as
    // file names plus size, like `backdrop`, and served through the
    // /images/tmdb/ relay. A failure here costs the row, never the cast.
    if (metaOut && *metaOut) {
        NSString *imagesURL = [NSString stringWithFormat:
                               @"https://api.themoviedb.org/3/%@/images?include_image_language=null,en&api_key=%@",
                               tmdbPath, key];
        NSData *ibody = FetchHTTPS([NSURL URLWithString:imagesURL], 8.0, NULL, NULL, NULL);
        id iroot = ibody ? [NSJSONSerialization JSONObjectWithData:ibody options:0 error:NULL] : nil;
        id backdrops = [iroot isKindOfClass:[NSDictionary class]]
                       ? [iroot objectForKey:(isEpisode ? @"stills" : @"backdrops")] : nil;
        NSMutableArray *stills = [NSMutableArray array];
        if ([backdrops isKindOfClass:[NSArray class]]) {
            for (id b in backdrops) {
                if ([stills count] >= kTmdbStillsMax) break;
                if (![b isKindOfClass:[NSDictionary class]]) continue;
                NSString *file = TmdbString(b, @"file_path");
                if ([file hasPrefix:@"/"]) file = [file substringFromIndex:1];
                if (![file length]) continue;
                id w = [b objectForKey:@"width"];
                id h = [b objectForKey:@"height"];
                [stills addObject:[NSDictionary dictionaryWithObjectsAndKeys:
                                   file, @"file",
                                   ([w isKindOfClass:[NSNumber class]] ? w : [NSNumber numberWithInt:1280]), @"width",
                                   ([h isKindOfClass:[NSNumber class]] ? h : [NSNumber numberWithInt:720]), @"height",
                                   nil]];
            }
        }
        // Written even when empty, so "no stills" is cached as an answer.
        [*metaOut setObject:stills forKey:@"stills"];

        // Details with recommendations: the tagline and More Like This. Each
        // recommended title carries a synthetic tconst (tt99/tt98 + TMDB id),
        // resolved only if it is opened. The same answer carries the fields
        // OMDb used to supply (title, year, type, poster, genres, runtime,
        // released, regional certificate), filled below.
        [*metaOut setObject:kind forKey:@"tmdbKind"];
        if ([picked isKindOfClass:[NSDictionary class]]) {
            id pid = [picked objectForKey:@"id"];
            if ([pid respondsToSelector:@selector(stringValue)]) [*metaOut setObject:[pid stringValue] forKey:@"tmdbId"];
        } else {
            NSString *sid = TmdbIdFromSynthetic(tconst, @"tt99");
            if (!sid) sid = TmdbIdFromSynthetic(tconst, @"tt98");
            if (sid) [*metaOut setObject:sid forKey:@"tmdbId"];
        }
        NSString *detailsURL = isEpisode
            ? [NSString stringWithFormat:@"https://api.themoviedb.org/3/%@?api_key=%@", tmdbPath, key]
            : [NSString stringWithFormat:
               @"https://api.themoviedb.org/3/%@?append_to_response=recommendations,reviews,%@,watch/providers&api_key=%@",
               tmdbPath, (isTV ? @"content_ratings" : @"release_dates"), key];
        NSData *dbody = FetchHTTPS([NSURL URLWithString:detailsURL], 8.0, NULL, NULL, NULL);
        id droot = dbody ? [NSJSONSerialization JSONObjectWithData:dbody options:0 error:NULL] : nil;
        if ([droot isKindOfClass:[NSDictionary class]]) {
            NSString *title = TmdbString(droot, (isTV || isEpisode) ? @"name" : @"title");
            if ([title length]) [*metaOut setObject:title forKey:@"title"];
            [*metaOut setObject:(isEpisode ? @"episode" : (isTV ? @"TV series" : @"feature")) forKey:@"type"];
            NSString *date = TmdbString(droot, isEpisode ? @"air_date" : (isTV ? @"first_air_date" : @"release_date"));
            if ([date length] >= 4) {
                [*metaOut setObject:[date substringToIndex:4] forKey:@"year"];
                if ([date length] >= 10) [*metaOut setObject:[date substringToIndex:10] forKey:@"released"];
            }
            id genres = [droot objectForKey:@"genres"];
            if ([genres isKindOfClass:[NSArray class]]) {
                NSMutableArray *names = [NSMutableArray array];
                for (id g in (NSArray *)genres) {
                    NSString *n = TmdbString(g, @"name");
                    if ([n length] && ![names containsObject:n]) [names addObject:n];
                }
                if ([names count]) [*metaOut setObject:names forKey:@"genres"];
            }
            NSNumber *secs = nil;
            if (isTV) {
                id erts = [droot objectForKey:@"episode_run_time"];
                id first = [erts isKindOfClass:[NSArray class]] && [erts count] ? [erts objectAtIndex:0] : nil;
                if ([first isKindOfClass:[NSNumber class]] && [first intValue] > 0)
                    secs = [NSNumber numberWithInt:[first intValue] * 60];
            } else {
                id rt = [droot objectForKey:@"runtime"];
                if ([rt isKindOfClass:[NSNumber class]] && [rt intValue] > 0)
                    secs = [NSNumber numberWithInt:[rt intValue] * 60];
            }
            if (secs) [*metaOut setObject:secs forKey:@"runtime"];
            NSString *poster = TmdbFile(droot, @"poster_path");
            if (poster) {
                NSString *pu = TmdbFileURL(poster);
                if (pu) {
                    [*metaOut setObject:pu forKey:@"poster"];
                    [*metaOut setObject:[NSNumber numberWithInt:336] forKey:@"width"];
                    [*metaOut setObject:[NSNumber numberWithInt:500] forKey:@"height"];
                }
            }
            NSString *overview = TmdbString(droot, @"overview");
            if ([overview length]) [*metaOut setObject:overview forKey:@"overview"];
            NSString *backdrop = TmdbFile(droot, @"backdrop_path");
            if (!backdrop) backdrop = TmdbFile(droot, @"still_path");
            if (backdrop) [*metaOut setObject:backdrop forKey:@"backdrop"];

            NSString *tagline = TmdbString(droot, @"tagline");
            if ([tagline length]) [*metaOut setObject:tagline forKey:@"tagline"];
            id recs = [[droot objectForKey:@"recommendations"] isKindOfClass:[NSDictionary class]]
                      ? [[droot objectForKey:@"recommendations"] objectForKey:@"results"] : nil;
            NSMutableArray *similar = [NSMutableArray array];
            if ([recs isKindOfClass:[NSArray class]]) {
                for (id r in recs) {
                    if ([similar count] >= 12) break;
                    if (![r isKindOfClass:[NSDictionary class]]) continue;
                    NSString *rkind = TmdbString(r, @"media_type");
                    if (![rkind length]) rkind = kind;
                    NSString *tid = SyntheticTconst(rkind, [r objectForKey:@"id"]);
                    NSString *rt = TmdbString(r, @"title");
                    if (![rt length]) rt = TmdbString(r, @"name");
                    if (![tid length] || ![rt length]) continue;
                    NSMutableDictionary *e = [NSMutableDictionary dictionary];
                    [e setObject:tid forKey:@"tconst"];
                    [e setObject:rt forKey:@"title"];
                    [e setObject:rkind forKey:@"kind"];
                    NSString *rdate = TmdbString(r, @"release_date");
                    if (![rdate length]) rdate = TmdbString(r, @"first_air_date");
                    if ([rdate length] >= 4) [e setObject:[rdate substringToIndex:4] forKey:@"year"];
                    NSString *rposter = TmdbString(r, @"poster_path");
                    if ([rposter hasPrefix:@"/"]) rposter = [rposter substringFromIndex:1];
                    if ([rposter length]) [e setObject:rposter forKey:@"poster"];
                    id va = [r objectForKey:@"vote_average"];
                    if ([va isKindOfClass:[NSNumber class]]) [e setObject:va forKey:@"rating"];
                    id vc = [r objectForKey:@"vote_count"];
                    if ([vc isKindOfClass:[NSNumber class]]) [e setObject:vc forKey:@"votes"];
                    [similar addObject:e];
                }
            }
            [*metaOut setObject:similar forKey:@"similar"];
            id revs = [[droot objectForKey:@"reviews"] isKindOfClass:[NSDictionary class]]
                      ? [[droot objectForKey:@"reviews"] objectForKey:@"results"] : nil;
            [*metaOut setObject:UserCommentsFromTmdbReviews(revs) forKey:@"reviews"];
            ApplyRegionalMeta(*metaOut, droot, kind);
            // A series' seasons (specials and empty seasons left out) and its
            // episode count: the Episode Guide row and its season picker.
            if (isTV) {
                NSMutableArray *nums = [NSMutableArray array];
                id seasons = [droot objectForKey:@"seasons"];
                for (id se in ([seasons isKindOfClass:[NSArray class]] ? seasons : nil)) {
                    if (![se isKindOfClass:[NSDictionary class]]) continue;
                    int n = [[se objectForKey:@"season_number"] intValue];
                    if (n > 0 && [[se objectForKey:@"episode_count"] intValue] > 0) [nums addObject:[NSNumber numberWithInt:n]];
                }
                [nums sortUsingSelector:@selector(compare:)];
                [*metaOut setObject:nums forKey:@"tvSeasons"];
                id ne = [droot objectForKey:@"number_of_episodes"];
                if ([ne isKindOfClass:[NSNumber class]]) [*metaOut setObject:ne forKey:@"tvEpisodes"];
            }
        }
    }

    // /tv/<id>/credits carries the same cast shape as the movie route: name,
    // character, profile_path.
    NSString *credits = [NSString stringWithFormat:
                         @"https://api.themoviedb.org/3/%@/credits?api_key=%@",
                         tmdbPath, key];
    NSData *cbody = FetchHTTPS([NSURL URLWithString:credits], 8.0, NULL, NULL, errOut);
    if (!cbody) return nil;
    id croot = [NSJSONSerialization JSONObjectWithData:cbody options:0 error:NULL];
    id cast = [croot isKindOfClass:[NSDictionary class]] ? [croot objectForKey:@"cast"] : nil;
    id guests = [croot isKindOfClass:[NSDictionary class]] ? [croot objectForKey:@"guest_stars"] : nil;
    if ([guests isKindOfClass:[NSArray class]] && [guests count]) {
        cast = [([cast isKindOfClass:[NSArray class]] ? cast : [NSArray array]) arrayByAddingObjectsFromArray:guests];
    }
    if (![cast isKindOfClass:[NSArray class]]) {
        if (errOut) *errOut = @"tmdb: no cast";
        return nil;
    }

    NSMutableArray *out = [NSMutableArray array];
    for (id p in cast) {
        if (![p isKindOfClass:[NSDictionary class]]) continue;
        NSString *name = SuggestionString([p objectForKey:@"name"]);
        if (![name length]) continue;
        NSString *character = SuggestionString([p objectForKey:@"character"]);
        NSString *profile = SuggestionString([p objectForKey:@"profile_path"]);
        NSMutableDictionary *e = [NSMutableDictionary dictionary];
        [e setObject:name forKey:@"name"];
        if ([character length]) [e setObject:character forKey:@"character"];
        // The person's TMDB id: it becomes the synthetic nconst a tap opens.
        id pid = [p objectForKey:@"id"];
        if ([pid isKindOfClass:[NSNumber class]]) [e setObject:pid forKey:@"tmdbId"];
        // TMDB serves headshots; the app asks for whatever URL the payload
        // carries, and this one is https like the Amazon posters it already
        // loads.
        if ([profile length]) {
            [e setObject:[NSString stringWithFormat:@"https://image.tmdb.org/t/p/w185%@", profile]
                  forKey:@"image"];
        }
        [out addObject:e];
    }
    if (metaOut && *metaOut) {
        NSMutableArray *starNames = [NSMutableArray array];
        for (id p in out) {
            NSString *n = [p isKindOfClass:[NSDictionary class]] ? [p objectForKey:@"name"] : nil;
            if ([n length] && [starNames count] < 6) [starNames addObject:n];
        }
        if ([starNames count]) [*metaOut setObject:starNames forKey:@"stars"];
    }
    // Directors and writers with their TMDB ids, so each opens their own page
    // (v8). A writer credited twice (story and screenplay) is listed once.
    id crew = [croot isKindOfClass:[NSDictionary class]] ? [croot objectForKey:@"crew"] : nil;
    if (metaOut && *metaOut && [crew isKindOfClass:[NSArray class]]) {
        NSMutableArray *dirs = [NSMutableArray array], *writers = [NSMutableArray array];
        NSMutableSet *seenWriters = [NSMutableSet set];
        for (id p in crew) {
            if (![p isKindOfClass:[NSDictionary class]]) continue;
            BOOL director = [[p objectForKey:@"job"] isEqual:@"Director"];
            BOOL writer = [[p objectForKey:@"department"] isEqual:@"Writing"];
            if (!director && !writer) continue;
            NSString *name = SuggestionString([p objectForKey:@"name"]);
            id pid = [p objectForKey:@"id"];
            if (![name length] || ![pid isKindOfClass:[NSNumber class]]) continue;
            if (writer && !director && [seenWriters containsObject:pid]) continue;
            NSMutableDictionary *e = [NSMutableDictionary dictionaryWithObjectsAndKeys:name, @"name", pid, @"tmdbId", nil];
            NSString *profile = SuggestionString([p objectForKey:@"profile_path"]);
            if ([profile length]) [e setObject:[NSString stringWithFormat:@"https://image.tmdb.org/t/p/w185%@", profile] forKey:@"image"];
            if (director) [dirs addObject:e];
            else {
                NSString *job = SuggestionString([p objectForKey:@"job"]);
                if ([job length]) [e setObject:[job lowercaseString] forKey:@"job"];
                [seenWriters addObject:pid];
                [writers addObject:e];
            }
        }
        [*metaOut setObject:dirs forKey:@"tmdbDirectors"];
        [*metaOut setObject:writers forKey:@"tmdbWriters"];
    }
    return out;
}

// Callers that only want the cast keep this name.
static NSArray *FetchTmdbCast(NSString *tconst, NSString **errOut) {
    return FetchTmdbCastMeta(tconst, errOut, NULL);
}

static NSString *TmdbString(id root, NSString *key) {
    if (![root isKindOfClass:[NSDictionary class]]) return nil;
    return SuggestionString([root objectForKey:key]);
}

// The home row is "Now in Theaters", so its titles have to be what is in theaters
// now, not the archived box-office list. TMDB's now_playing gives the current
// films, external_ids gives each one the IMDb id the row needs to open, and the
// per-title cache turns that id into title/year/poster — the same path a title
// page uses, so a film already opened costs nothing here. Two requests per entry
// on a cold cache, none once the cache holds it.
static NSArray *gWideReleases = nil;

// The row must not cost the launch. Resolving it live is a dozen HTTPS requests
// (~14 s measured on the iPad at 01:33:44 -> 01:33:58), and in 4.28 that work ran
// on the fetch queue in front of the answer, so a search typed during launch
// waited behind it. Now the page answers from the last resolved list and the
// refresh happens after everything else the app asked for.
//
// The list lives next to the title cache, in the app's own container: /Library is
// not writable from the sandbox, which is why a marker written there never
// appears.
static NSString *HomeCachePath(void) {
    const char *home = getenv("HOME");
    if (!home) return nil;
    return [NSString stringWithFormat:@"%s/Library/Caches/imdb-homecache.plist", home];
}

// Only the fetch queue touches these, so they need no lock.
static NSArray *gHomeList = nil;
static NSArray *gHomeHero = nil;
static NSTimeInterval gHomeFetched = 0;
static NSString *gHomeSource = nil;
static BOOL gHomeRefreshQueued = NO;

static const NSInteger kHomeMaxAgeS = 12 * 3600;

static void HomeCacheSet(NSArray *list, NSArray *hero, NSTimeInterval fetched, NSString *source) {
    if (list != gHomeList) {
        [gHomeList release];
        gHomeList = [list retain];
    }
    if (hero != gHomeHero) {
        [gHomeHero release];
        gHomeHero = [hero retain];
    }
    gHomeFetched = fetched;
    [gHomeSource release];
    gHomeSource = [source copy];
}

static NSArray *HomeCacheRead(NSTimeInterval *fetchedOut, NSArray **heroOut) {
    NSString *path = HomeCachePath();
    if (!path) return nil;
    NSData *raw = [NSData dataWithContentsOfFile:path];
    if (![raw length]) return nil;
    id root = [NSPropertyListSerialization propertyListWithData:raw
                                                       options:0
                                                        format:NULL
                                                         error:NULL];
    if (![root isKindOfClass:[NSDictionary class]]) return nil;
    id list = [(NSDictionary *)root objectForKey:@"list"];
    id hero = [(NSDictionary *)root objectForKey:@"hero"];
    if (heroOut) *heroOut = [hero isKindOfClass:[NSArray class]] ? hero : nil;
    if (![list isKindOfClass:[NSArray class]] || ![list count]) return nil;
    id fetched = [(NSDictionary *)root objectForKey:@"fetched"];
    if (fetchedOut) {
        *fetchedOut = [fetched respondsToSelector:@selector(doubleValue)]
                      ? [fetched doubleValue] : 0;
    }
    return list;
}

// A failed write must never cost the page, so a failure here is silent: the next
// launch simply refreshes again.
static void HomeCacheWrite(NSArray *list, NSArray *hero, NSTimeInterval fetched) {
    NSString *path = HomeCachePath();
    if (!path || (![list count] && ![hero count])) return;
    NSMutableDictionary *root = [NSMutableDictionary dictionary];
    [root setObject:[NSNumber numberWithLongLong:(long long)fetched] forKey:@"fetched"];
    if ([list count]) [root setObject:list forKey:@"list"];
    // The hero carousel is the same fetch's other shape, so it rides in this file
    // instead of a second cache of its own.
    if ([hero count]) [root setObject:hero forKey:@"hero"];
    NSData *data = [NSPropertyListSerialization dataFromPropertyList:root
                                                             format:NSPropertyListBinaryFormat_v1_0
                                                   errorDescription:NULL];
    if (!data) return;
    [[NSFileManager defaultManager] createDirectoryAtPath:[path stringByDeletingLastPathComponent]
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:NULL];
    [data writeToFile:path atomically:YES];
}

// What the page renders right now: what this launch already resolved, else the
// disk list, else nothing — and the caller then leaves the fixture's own list in
// place. Never a live request.
static NSArray *HomeListForAnswer(NSInteger *ageOut, NSString **sourceOut) {
    static int loaded = 0;
    if (!loaded) {
        loaded = 1;
        NSTimeInterval fetched = 0;
        NSArray *hero = nil;
        NSArray *disk = HomeCacheRead(&fetched, &hero);
        if (disk || hero) HomeCacheSet(disk, hero, fetched, @"disk");
    }
    if (ageOut) {
        *ageOut = (gHomeFetched > 0) ? (NSInteger)(time(NULL) - (time_t)gHomeFetched) : -1;
    }
    if (sourceOut) *sourceOut = (gHomeSource ? gHomeSource : @"fixture");
    return gHomeList;
}

// A hero entry the refresh path built carries `trailersChecked` (trailers were
// asked for, even when the film has none). A hero cached before the top had
// trailers lacks it: it still draws, but its play button has no URLs, so the
// page refreshes once and reloads when the new hero is in.
static BOOL HeroHasTrailersChecked(NSArray *hero) {
    id first = ([hero isKindOfClass:[NSArray class]] && [hero count])
               ? [hero objectAtIndex:0] : nil;
    return [first isKindOfClass:[NSDictionary class]] &&
           [first objectForKey:@"trailersChecked"] != nil;
}

// How many hero entries carry playable encodings, for the log: `hero_videos`
// alone cannot tell a hero with a working play button from a poster band.
static NSInteger HeroTrailerCount(NSArray *hero) {
    NSInteger n = 0;
    for (id v in ([hero isKindOfClass:[NSArray class]] ? hero : [NSArray array])) {
        id e = [v isKindOfClass:[NSDictionary class]] ? [v objectForKey:@"encodings"] : nil;
        if ([e isKindOfClass:[NSArray class]] && [e count]) n++;
    }
    return n;
}

// The hero videos for this answer. The cached ones come first; when the disk
// list predates the hero (or there is none yet) but the upcoming films are
// already in memory — the Coming Soon route asks for the same list at launch —
// the videos are built from those without a second fetch. Never a network call:
// the home page must not wait, and a cold start simply has an empty top. The
// trailer encodings come from the title cache only; the refresh path fills
// them in from IMDb's primaryVideos query.
static NSArray *HomeHeroForAnswer(void) {
    HomeListForAnswer(NULL, NULL);
    if (![gHomeHero count] && [gUpcoming count]) {
        NSArray *videos = HeroVideosFrom(gUpcoming, NO);
        if ([videos count]) {
            HomeCacheSet(gHomeList, videos, gHomeFetched,
                         (gHomeSource ? gHomeSource : @"live"));
        }
    }
    return gHomeHero;
}

static NSArray *LiveWideReleases(void) {
    if (gWideReleases) return gWideReleases;
    NSString *key = APIKey(@"TMDBAPIKey");
    if (![key length]) return nil;

    NSString *nowURL = [NSString stringWithFormat:
        @"https://api.themoviedb.org/3/movie/now_playing?api_key=%@&region=%@", key, Region()];
    NSData *body = FetchHTTPS([NSURL URLWithString:nowURL], 8.0, NULL, NULL, NULL);
    if (!body) return nil;
    id root = [NSJSONSerialization JSONObjectWithData:body options:0 error:NULL];
    id results = [root isKindOfClass:[NSDictionary class]] ? [root objectForKey:@"results"] : nil;
    if (![results isKindOfClass:[NSArray class]] || ![results count]) return nil;

    NSMutableArray *out = [NSMutableArray array];
    // Five fills a row, and every extra entry is two more requests on a cold
    // cache: the home page must not spend its whole fetch budget on the list.
    for (id r in results) {
        if ([out count] >= 5) break;
        id movieId = [r isKindOfClass:[NSDictionary class]] ? [r objectForKey:@"id"] : nil;
        if (![movieId respondsToSelector:@selector(stringValue)]) continue;

        NSString *idsURL = [NSString stringWithFormat:
            @"https://api.themoviedb.org/3/movie/%@/external_ids?api_key=%@",
            [movieId stringValue], key];
        NSData *idsBody = FetchHTTPS([NSURL URLWithString:idsURL], 8.0, NULL, NULL, NULL);
        if (!idsBody) continue;
        id ids = [NSJSONSerialization JSONObjectWithData:idsBody options:0 error:NULL];
        NSString *tconst = TmdbString(ids, @"imdb_id");
        if (![tconst hasPrefix:@"tt"]) continue;

        NSDictionary *info = FetchTitleInfo(tconst, NULL, NULL);
        NSString *title = SuggestionString([info objectForKey:@"title"]);
        if (![title length]) title = TmdbString(r, @"title");
        if (![title length]) continue;
        NSString *year = SuggestionString([info objectForKey:@"year"]);
        if (![year length]) {
            NSString *released = TmdbString(r, @"release_date");
            if ([released length] >= 4) year = [released substringToIndex:4];
        }
        NSString *type = SuggestionString([info objectForKey:@"type"]);

        NSMutableDictionary *e = [NSMutableDictionary dictionary];
        [e setObject:tconst forKey:@"tconst"];
        [e setObject:title forKey:@"title"];
        [e setObject:(year ? year : @"") forKey:@"year"];
        [e setObject:(type ? type : @"feature") forKey:@"type"];
        NSString *poster = [info objectForKey:@"poster"];
        if ([poster isKindOfClass:[NSString class]] && [poster length]) {
            [e setObject:[NSDictionary dictionaryWithObjectsAndKeys:
                          poster, @"url",
                          [NSNumber numberWithInt:336], @"width",
                          [NSNumber numberWithInt:500], @"height",
                          nil]
                  forKey:@"image"];
        }
        [out addObject:e];
    }
    if (![out count]) return nil;
    gWideReleases = [out retain];
    return gWideReleases;
}

// Swaps the fixture's archived list for the live one and leaves the rest of the
// payload — including the @jstlMeta refresh ServeRoute already did — alone. A
// failed lookup returns the body untouched, so the archive list is the fallback
// rather than an empty row.
//
// Read out of the app binary, not guessed: IMHomepageResponse -wideReleaseTitles
// never looks at a key of that name. It is
//
//   [[IMShowtimesInWideReleaseResponse objectWithDictionary:
//       [[self rawData] dictionaryForKey:@"showtimesWideReleases"]] titles]
//
// and -titles on that response is
//
//   [[[self rawData] arrayForKey:@"titlesInWideRelease"] wrappedArray:[IMZuluTitle class]]
//
// so the envelope needs "showtimesWideReleases": {"titlesInWideRelease": [...]}.
// That is why {label, list} (4.27-4.29), {wideReleaseTitles: [...]} (4.30) and a
// plain array (4.31) all drew the header and no cells: none of them put a dict
// under the key the getter reads.
//
// Each entry becomes an IMZuluTitle, whose getters read: title (string), image
// (dict -> IMImage), titleType (string, "movie"/"short"/"tvEpisode"), year
// (string), rating (number) and id — that one is split on "/" and component 2 is
// taken, so it is "/title/tt1320253/" and not a bare tconst.
static NSDictionary *WideReleaseResource(NSArray *live) {
    NSMutableArray *entries = [NSMutableArray arrayWithCapacity:[live count]];
    for (id item in live) {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        NSMutableDictionary *e = [NSMutableDictionary dictionaryWithDictionary:item];
        NSString *tconst = [item objectForKey:@"tconst"];
        if ([tconst isKindOfClass:[NSString class]] && [tconst length]) {
            [e setObject:[NSString stringWithFormat:@"/title/%@/", tconst] forKey:@"id"];
        }
        NSString *type = [item objectForKey:@"type"];
        if ([type isKindOfClass:[NSString class]] && [type length]) {
            [e setObject:([type isEqualToString:@"feature"] ? @"movie" : type)
                  forKey:@"titleType"];
        }
        [entries addObject:e];
    }
    if (![entries count]) return nil;
    return [NSDictionary dictionaryWithObject:entries forKey:@"titlesInWideRelease"];
}

// The archived In Theaters list and trailers, emptied (see -runHomepage:).
static NSData *EmptyArchivedHomeRows(NSData *body) {
    if (![body length]) return body;
    id root = [NSJSONSerialization JSONObjectWithData:body options:NSJSONReadingMutableContainers error:NULL];
    if (![root isKindOfClass:[NSMutableDictionary class]]) return body;
    [(NSMutableDictionary *)root setObject:[NSDictionary dictionaryWithObject:[NSArray array] forKey:@"titlesInWideRelease"]
                                    forKey:@"showtimesWideReleases"];
    [(NSMutableDictionary *)root setObject:[NSArray array] forKey:@"trailers"];
    NSData *out = [NSJSONSerialization dataWithJSONObject:root options:0 error:NULL];
    return out ? out : body;
}

// The home screen while it exists, set and cleared by the hooks on the iPad's
// IMTabletFrontPageViewController and the iPhone's HomeController, so a cold
// start can redraw it once the live lists are in.
static id gFrontPage = nil;
static BOOL gHomeReloadWhenFresh = NO;

static void ReloadHomeScreen(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([gFrontPage respondsToSelector:@selector(reloadPage)]) {
            [gFrontPage performSelector:@selector(reloadPage)];
        } else if ([gFrontPage respondsToSelector:@selector(reloadPageNowIfVisisbleOrNextAppearance)]) {
            // The iPhone's HomeController goes through -refreshContent, which
            // does nothing until lastRefresh is old enough. A refresh that
            // lands seconds after launch (the first launch after an update,
            // when the hero cache has no trailers yet) would be dropped and
            // the old home screen would stay up. Reset it so the reload runs.
            @try {
                [gFrontPage setValue:[NSNumber numberWithDouble:0] forKey:@"lastRefresh"];
            } @catch (NSException *e) {
                LogException(@"reload", e);
            }
            [gFrontPage performSelector:@selector(reloadPageNowIfVisisbleOrNextAppearance)];
        }
    });
}

static NSData *InjectWideReleases(NSData *body, NSArray *live, NSInteger *countOut) {
    if (![live count] || ![body length]) return body;
    id root = [NSJSONSerialization JSONObjectWithData:body
                                             options:NSJSONReadingMutableContainers
                                               error:NULL];
    if (![root isKindOfClass:[NSMutableDictionary class]]) return body;
    NSDictionary *resource = WideReleaseResource(live);
    if (!resource) return body;
    [(NSMutableDictionary *)root setObject:resource forKey:@"showtimesWideReleases"];
    // The old key was never read; leaving it in the body only made the log lie.
    [(NSMutableDictionary *)root removeObjectForKey:@"wideReleaseTitles"];
    NSData *out = [NSJSONSerialization dataWithJSONObject:root options:0 error:NULL];
    if (!out) return body;
    if (countOut) *countOut = [live count];
    return out;
}

// The same three encodings in the array shape IMZuluVideo expects: its
// -encodings getter reads an array of IMZuluVideoEncoding, whose -format getter
// reads `definition` and -url reads `play`; -type maps those definition names
// ("SD" = 0, "480p" = 1, "720p" = 2) to the integer the player asks for. Those
// are not the title resource's keys or format names, so each entry is rebuilt
// with the hero's shape and the same URL. A hero video without `encodings`
// still draws; its play button just has nothing to play.
static NSArray *HeroEncodingsFromInfo(NSDictionary *info) {
    if (![info isKindOfClass:[NSDictionary class]]) return nil;
    NSDictionary *best = BestTrailerVideo(info);
    if (!best) return nil;
    id be = [best objectForKey:@"expires"];
    long long bexp = [be respondsToSelector:@selector(longLongValue)] ? [be longLongValue] : 0;
    if (bexp > 0 && (long long)time(NULL) > bexp - 60) return nil;   // expired; refresh should have run
    NSDictionary *enc = TrailerEncodingsFromBest(best);
    if (!enc) return nil;
    NSArray *titleKeys = [NSArray arrayWithObjects:@"iPhone 3G", @"HD 480p", @"HD 720p", nil];
    NSArray *heroKeys = [NSArray arrayWithObjects:@"SD", @"480p", @"720p", nil];
    NSMutableArray *out = [NSMutableArray array];
    for (NSUInteger i = 0; i < [titleKeys count]; i++) {
        id e = [enc objectForKey:[titleKeys objectAtIndex:i]];
        NSString *url = [e isKindOfClass:[NSDictionary class]] ? [e objectForKey:@"url"] : nil;
        if (![url isKindOfClass:[NSString class]] || ![url length]) continue;
        [out addObject:[NSDictionary dictionaryWithObjectsAndKeys:
                        [heroKeys objectAtIndex:i], @"definition", url, @"play", nil]];
    }
    return [out count] ? out : nil;
}

// The hero's play button is the title page's TrailerSelector: -[IMHeroCarouselWidget
// slateClicked:] hands its IMZuluVideo to it as the trailer to play, so the entry
// needs IMDb's signed playback URLs in `encodings` or the button is dead weight.
// A title already in the title cache with fresh primaryVideos costs nothing;
// otherwise the refresh path asks IMDb's primaryVideos query (one request per
// film). The answer path passes NO so the home page never waits on the network.
static NSArray *HeroTrailerEncodings(NSString *tconst, BOOL allowNetwork) {
    if (![tconst isKindOfClass:[NSString class]] || ![tconst hasPrefix:@"tt"]) return nil;
    if ([tconst length] == 12) return nil;   // synthetic ids are not IMDb ids
    NSDictionary *cached = CachedTitleInfo(tconst);
    if (cached && [cached objectForKey:@"primaryVideos"] && !TrailerExpired(cached)) {
        return HeroEncodingsFromInfo(cached);
    }
    if (!allowNetwork) return nil;
    NSString *err = nil;
    NSDictionary *vmeta = FetchImdbVideos(tconst, &err);
    if (![vmeta count]) return nil;
    return HeroEncodingsFromInfo(vmeta);
}

// The hero carousel at the top of the home screen is `trailers`, and the binary
// settles its contract: -[IMHomepageResponse trailers] is
//
//   [[self rawData] arrayForKey:@"trailers"] wrappedArray:[IMZuluVideo class]
//
// and IMZuluVideo's getters read id, image, contentType, videoTitle,
// durationSeconds, relatedTitles and encodings. Its -slates is derived from
// -image (a one-element array), and -[IMHeroCarouselWidget posterClicked:] opens
// relatedName first and relatedTitle otherwise — so the film is what a tap
// reaches. The poster (the slate) is what the band draws; the play button is
// videoSlateView's, and it calls -slateClicked:, which plays the video through
// TrailerSelector — the same player the title page uses, so the signed URLs
// come from the same primaryVideos answer. `trailersChecked` marks an entry
// the refresh path built (trailers asked for, even when the film has none):
// a hero cached before this build has no marker, and the home page refreshes
// it once and reloads instead of drawing a dead play button for 12 hours.
static NSArray *HeroVideosFrom(NSArray *movies, BOOL allowNetwork) {
    NSMutableArray *out = [NSMutableArray array];
    for (id m in movies) {
        if (![m isKindOfClass:[NSDictionary class]]) continue;
        NSString *tconst = [m objectForKey:@"tconst"];
        NSString *title = [m objectForKey:@"title"];
        if (![tconst hasPrefix:@"tt"] || ![title length]) continue;

        NSString *wide = [m objectForKey:@"backdrop"];
        NSDictionary *image = TmdbImage(([wide length] ? wide : [m objectForKey:@"poster"]),
                                        ([wide length] ? 1280 : 336),
                                        ([wide length] ? 720 : 500));
        if (!image) continue;

        NSMutableDictionary *related = [NSMutableDictionary dictionary];
        [related setObject:[NSString stringWithFormat:@"/title/%@/", tconst] forKey:@"id"];
        [related setObject:title forKey:@"title"];
        [related setObject:@"movie" forKey:@"titleType"];
        NSString *year = [m objectForKey:@"year"];
        if ([year length]) [related setObject:year forKey:@"year"];
        NSDictionary *poster = TmdbImage([m objectForKey:@"poster"], 336, 500);
        if (poster) [related setObject:poster forKey:@"image"];

        NSMutableDictionary *v = [NSMutableDictionary dictionary];
        [v setObject:[NSString stringWithFormat:@"vi%@", tconst] forKey:@"id"];
        [v setObject:title forKey:@"videoTitle"];
        [v setObject:@"Trailer" forKey:@"contentType"];
        [v setObject:[NSNumber numberWithInt:0] forKey:@"durationSeconds"];
        [v setObject:image forKey:@"image"];
        NSArray *encodings = HeroTrailerEncodings(tconst, allowNetwork);
        if ([encodings count]) [v setObject:encodings forKey:@"encodings"];
        if (allowNetwork) [v setObject:[NSNumber numberWithBool:YES] forKey:@"trailersChecked"];
        [v setObject:[NSArray arrayWithObject:related] forKey:@"relatedTitles"];
        [out addObject:v];
    }
    return [out count] ? out : nil;
}

// Swaps the empty archived carousel for the live one. A failed lookup leaves the
// body untouched, so the top is simply empty rather than wrong.
static NSData *InjectTrailers(NSData *body, NSArray *videos, NSInteger *countOut) {
    if (![videos count] || ![body length]) return body;
    id root = [NSJSONSerialization JSONObjectWithData:body
                                              options:NSJSONReadingMutableContainers
                                                error:NULL];
    if (![root isKindOfClass:[NSMutableDictionary class]]) return body;
    [(NSMutableDictionary *)root setObject:videos forKey:@"trailers"];
    NSData *out = [NSJSONSerialization dataWithJSONObject:root options:0 error:NULL];
    if (!out) return body;
    if (countOut) *countOut = [videos count];
    return out;
}

// Where the answer came from, for the log: "disk" on a cold start is the
// difference between a cache that persisted and one that never did.
static NSString *gTitleInfoSource = nil;

static void SetTitleInfoSource(NSString *s) {
    TitleInfoInit();
    [gTitleInfoLock lock];
    [gTitleInfoSource release];
    gTitleInfoSource = [s copy];
    [gTitleInfoLock unlock];
}

static NSString *TitleInfoSource(void) {
    TitleInfoInit();
    [gTitleInfoLock lock];
    NSString *s = [gTitleInfoSource retain];
    [gTitleInfoLock unlock];
    return [s autorelease];
}

// nil means "nothing live": the caller answers for the tconst alone and never
// serves the archived film's content in its place.
static NSDictionary *FetchTitleInfo(NSString *tconst, NSInteger *statusOut, NSString **errOut) {
    if (![tconst length]) return nil;
    NSDictionary *hit = CachedTitleInfo(tconst);
    if (hit) {
        SetTitleInfoSource(@"cache");
        return hit;
    }

    TitleInfoInit();
    // maindetails and title-auxiliary are asked for in parallel for the same
    // page; serialise the miss so only one of them goes to the network.
    [gTitleFetchLock lock];
    hit = CachedTitleInfo(tconst);
    if (hit) {
        SetTitleInfoSource(@"cache");
    } else {
        // A synthetic tconst is not an IMDb id, so the suggestion endpoint
        // cannot answer for it; TMDB does, by the id inside it.
        BOOL synthetic = ([tconst length] == 12 &&
                          ([tconst hasPrefix:@"tt99"] || [tconst hasPrefix:@"tt98"] ||
                           [tconst hasPrefix:@"tt97"]));
        NSData *body = nil;
        if (!synthetic) {
            body = FetchHTTPS(SuggestionURLForQuery(tconst), 8.0, statusOut, NULL, errOut);
            if (!body) {
                // One retry. The first request after launch is where the -1001 race
                // lives, and a real tap must not pay for it with the fixture.
                usleep(1000 * 1000);
                body = FetchHTTPS(SuggestionURLForQuery(tconst), 8.0, statusOut, NULL, errOut);
            }
        }
        NSString *src = nil;
        NSMutableDictionary *info = [NSMutableDictionary dictionary];
        [info setObject:tconst forKey:@"tconst"];

        if (body) {
            CacheSuggestionBody(body);
            NSDictionary *sugg = CachedSuggestionEntry(tconst);
            if (sugg) {
                [info addEntriesFromDictionary:sugg];
                src = @"live";
            } else if (errOut) {
                // The body head is the difference between "the API does not know
                // this id" and "we could not read the answer".
                NSUInteger n = [body length] < 120 ? [body length] : 120;
                NSString *head = [[[NSString alloc] initWithData:[body subdataWithRange:NSMakeRange(0, n)]
                                                        encoding:NSUTF8StringEncoding] autorelease];
                *errOut = [NSString stringWithFormat:@"no entry for this tconst: %@",
                           head ? head : @"(non-utf8)"];
            }
        }

        // TMDB is the source for the cast row and everything OMDb used to
        // supply: the details answer (fetched once, for the cast and the
        // title's own data) carries title, year, type, poster, genres,
        // runtime, release date, regional certificate, plot and tagline. The
        // cast row needs a character and a headshot per person; the suggestion
        // API has neither. Kept with the entry so the title page and the full
        // cast list never disagree. `tmdbMeta` records that the attempt was
        // made: an entry below the current version is refetched once.
        if (![info objectForKey:@"tmdbCast"] ||
            [[info objectForKey:@"tmdbMeta"] intValue] < kTmdbMetaVersion) {
            NSString *tmdbErr = nil;
            NSMutableDictionary *tmdbMeta = nil;
            NSArray *tmdbCast = FetchTmdbCastMeta(tconst, &tmdbErr, &tmdbMeta);
            if ([tmdbCast count]) [info setObject:tmdbCast forKey:@"tmdbCast"];
            if ([tmdbMeta count]) [info addEntriesFromDictionary:tmdbMeta];
            // A details answer that never arrived leaves nothing to serve; not
            // stamping it keeps the entry a seed, so the next tap retries.
            BOOL useful = ([tmdbCast count] ||
                           [[tmdbMeta objectForKey:@"title"] length] ||
                           [[tmdbMeta objectForKey:@"overview"] length]);
            if (useful) {
                src = [src length] ? @"live+tmdb" : @"tmdb";
                if (errOut) *errOut = nil;
            }
            if (tmdbCast || tmdbMeta) [info setObject:[NSNumber numberWithInt:kTmdbMetaVersion] forKey:@"tmdbMeta"];
            if (![tmdbCast count] && ![tmdbMeta count] && tmdbErr) {
                [info setObject:tmdbErr forKey:@"tmdbError"];
                if (![src length] && errOut) {
                    NSString *have = (*errOut ? *errOut : @"no suggestion entry");
                    *errOut = [NSString stringWithFormat:@"%@ / %@", have, tmdbErr];
                }
            }
        }

        // The IMDb rating, votes and Metascore: what OMDb used to supply that
        // TMDB has no equivalent of. No key is needed; a real tconst only.
        if (!synthetic) {
            NSString *imdbErr = nil;
            NSDictionary *imdb = FetchImdbGraphql(tconst, &imdbErr);
            if (imdb) {
                for (NSString *k in [NSArray arrayWithObjects:@"rating", @"votes", @"metascore",
                                     @"primaryVideos", @"trailerExpires", nil]) {
                    if ([imdb objectForKey:k]) [info setObject:[imdb objectForKey:k] forKey:k];
                }
            } else if (imdbErr) {
                [info setObject:imdbErr forKey:@"imdbError"];
            }
        }

        // The region's certificate and date win over the title's first release.
        if ([[info objectForKey:@"regionReleased"] length]) [info setObject:[info objectForKey:@"regionReleased"] forKey:@"released"];

        // Stamped so the disk entry can expire: a wrong answer must not live
        // forever just because it was written once. An answer with nothing live
        // in it is left unstamped on purpose: it stays a seed, and the next tap
        // retries instead of showing a blank page for 30 days.
        if ([src length]) {
            [info setObject:[NSNumber numberWithLongLong:(long long)time(NULL)] forKey:@"fetched"];
        }
        [gTitleInfoLock lock];
        [gTitleInfo setObject:info forKey:tconst];
        [gTitleInfoLock unlock];
        hit = info;
        SetTitleInfoSource(src ? src : @"none");
        SaveTitleCacheToDisk(YES);
    }
    [gTitleFetchLock unlock];
    return hit;
}

#pragma mark - protocol result

// What a worker produces. It travels to the client thread in one performSelector,
// so the fetch and the client callback never share a thread.
// --- name pages and synthetic titles ----------------------------------------
// A name page is two requests, like a title page: `app.imdb.com/name/<nconst>/
// maindetails` (the app half, IMNameMaindetailsAppResponse) and the
// `name-auxiliary-v5.jstl` template (the zulu half, whose getters read the whole
// body). Both are answered from one TMDB /person request.
static BOOL IsNameAppRequest(NSURLRequest *request) {
    NSString *host = [request.URL.host lowercaseString];
    NSString *path = request.URL.path ? request.URL.path : @"";
    return [host isEqualToString:@"app.imdb.com"] && [path hasPrefix:@"/name/"] &&
           [path rangeOfString:@"maindetails"].location != NSNotFound;
}

static BOOL IsNameAuxRequest(NSURLRequest *request) {
    NSString *host = [request.URL.host lowercaseString];
    NSString *path = request.URL.path ? request.URL.path : @"";
    return [host isEqualToString:@"api.imdbws.com"] &&
           [path rangeOfString:@"/template/imdb-ios-writable/"].location != NSNotFound &&
           [path rangeOfString:@"name-auxiliary" options:NSCaseInsensitiveSearch].location != NSNotFound;
}

static BOOL IsNconst(NSString *s) {
    NSUInteger n = [s length];
    if (n < 3 || n > 12 || ![s hasPrefix:@"nm"]) return NO;
    for (NSUInteger i = 2; i < n; i++) {
        unichar c = [s characterAtIndex:i];
        if (c < '0' || c > '9') return NO;
    }
    return YES;
}

static NSString *NconstForRequest(NSURLRequest *request) {
    for (NSString *part in [request.URL.path componentsSeparatedByString:@"/"]) {
        if (IsNconst(part)) return part;
    }
    for (NSString *pair in [request.URL.query componentsSeparatedByString:@"&"]) {
        if ([pair hasPrefix:@"nconst="] && IsNconst([pair substringFromIndex:7])) {
            return [pair substringFromIndex:7];
        }
    }
    return nil;
}

static NSMutableDictionary *gSyntheticTitles = nil;   // synthetic tconst -> real tconst
static NSMutableDictionary *gPersonCache = nil;       // TMDB person id -> parsed person
static NSLock *gNameLock = nil;

static void EnsureNameState(void) {
    if (gNameLock) return;
    gNameLock = [[NSLock alloc] init];
    gSyntheticTitles = [[NSMutableDictionary alloc] init];
    gPersonCache = [[NSMutableDictionary alloc] init];
}

static id TmdbGetJSON(NSString *pathAndQuery) {
    NSString *key = APIKey(@"TMDBAPIKey");
    if (!key) return nil;
    NSString *sep = ([pathAndQuery rangeOfString:@"?"].location == NSNotFound) ? @"?" : @"&";
    NSString *u = [NSString stringWithFormat:@"https://api.themoviedb.org/3/%@%@api_key=%@",
                   pathAndQuery, sep, key];
    NSData *body = FetchHTTPS([NSURL URLWithString:u], 8.0, NULL, NULL, NULL);
    return body ? [NSJSONSerialization JSONObjectWithData:body options:0 error:NULL] : nil;
}

// A synthetic tconst opened from a name page or a list: one /external_ids call,
// cached for the launch. Returns the id unchanged when it is a real tconst, and
// nil when TMDB knows no IMDb id for it.
// Episodes have no id of ours until one is opened: each listed episode gets
// tt97 + a counter, kept on disk with its series/season/episode so a tap after
// a relaunch still resolves. Opening one asks TMDB for its IMDb id.
static NSString *EpisodeRefsPath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/imdb-revival-episodes.plist"];
}
static NSMutableDictionary *gEpisodeRefs = nil;

static NSMutableDictionary *EpisodeRefsLocked(void) {
    if (!gEpisodeRefs) {
        NSDictionary *disk = [NSDictionary dictionaryWithContentsOfFile:EpisodeRefsPath()];
        gEpisodeRefs = [[NSMutableDictionary alloc] initWithDictionary:(disk ? disk : [NSDictionary dictionary])];
    }
    return gEpisodeRefs;
}

// "1399/1/3" -> "tt9700000042" (same answer every time).
static NSString *EpisodeTconst(NSString *ref, BOOL *dirty) {
    NSMutableDictionary *m = EpisodeRefsLocked();
    NSString *have = [m objectForKey:ref];
    if (have) return have;
    NSString *t = [NSString stringWithFormat:@"tt97%08lu", (unsigned long)([m count] / 2 + 1)];
    [m setObject:t forKey:ref];
    [m setObject:ref forKey:t];
    if (dirty) *dirty = YES;
    return t;
}

static NSString *RealTconstFor(NSString *tconst) {
    if ([tconst length] == 12 && [tconst hasPrefix:@"tt97"]) {
        NSString *ref = nil;
        @synchronized([NSMutableDictionary class]) { ref = [[[EpisodeRefsLocked() objectForKey:tconst] retain] autorelease]; }
        NSArray *p = [ref componentsSeparatedByString:@"/"];
        if ([p count] != 3) return nil;
        EnsureNameState();
        [gNameLock lock];
        NSString *hit = [[[gSyntheticTitles objectForKey:tconst] retain] autorelease];
        [gNameLock unlock];
        if (hit) return [hit length] ? hit : nil;
        id root = TmdbGetJSON([NSString stringWithFormat:@"tv/%@/season/%@/episode/%@/external_ids",
                               [p objectAtIndex:0], [p objectAtIndex:1], [p objectAtIndex:2]]);
        NSString *real = [root isKindOfClass:[NSDictionary class]] ? TmdbString(root, @"imdb_id") : nil;
        if (![real hasPrefix:@"tt"]) real = nil;
        if (root) {
            [gNameLock lock];
            [gSyntheticTitles setObject:(real ? real : @"") forKey:tconst];
            [gNameLock unlock];
        }
        return real;
    }
    NSString *movie = TmdbIdFromSynthetic(tconst, @"tt99");
    NSString *tv = movie ? nil : TmdbIdFromSynthetic(tconst, @"tt98");
    if (!movie && !tv) return tconst;
    EnsureNameState();
    [gNameLock lock];
    NSString *hit = [[[gSyntheticTitles objectForKey:tconst] retain] autorelease];
    [gNameLock unlock];
    if (hit) return [hit length] ? hit : nil;
    id root = TmdbGetJSON([NSString stringWithFormat:@"%@/%@/external_ids", (movie ? @"movie" : @"tv"),
                           (movie ? movie : tv)]);
    NSString *real = [root isKindOfClass:[NSDictionary class]] ? TmdbString(root, @"imdb_id") : nil;
    if (![real hasPrefix:@"tt"]) real = nil;
    // A network failure is not cached; "TMDB has no IMDb id" is.
    if (root) {
        [gNameLock lock];
        [gSyntheticTitles setObject:(real ? real : @"") forKey:tconst];
        [gNameLock unlock];
    }
    return real;
}

static NSString *TmdbYear(id credit) {
    NSString *d = TmdbString(credit, @"release_date");
    if (![d length]) d = TmdbString(credit, @"first_air_date");
    return ([d length] >= 4) ? [d substringToIndex:4] : @"";
}

static NSString *TmdbFile(id root, NSString *key) {
    NSString *f = TmdbString(root, key);
    if ([f hasPrefix:@"/"]) f = [f substringFromIndex:1];
    return [f length] ? f : nil;
}

// One request: /person/<id> with its credits and photos. The parsed answer is
// what both name routes are built from, so the second route of a page is free.
static NSDictionary *FetchTmdbPerson(NSString *personId, NSString **errOut) {
    EnsureNameState();
    [gNameLock lock];
    NSDictionary *hit = [[[gPersonCache objectForKey:personId] retain] autorelease];
    [gNameLock unlock];
    if (hit) return hit;

    id root = TmdbGetJSON([NSString stringWithFormat:
                           @"person/%@?append_to_response=combined_credits,images", personId]);
    if (![root isKindOfClass:[NSDictionary class]] || !TmdbString(root, @"name")) {
        if (errOut) *errOut = APIKey(@"TMDBAPIKey") ? @"tmdb: no person" : @"no TMDB key";
        return nil;
    }
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    [out setObject:personId forKey:@"tmdbId"];
    [out setObject:TmdbString(root, @"name") forKey:@"name"];
    for (NSString *k in [NSArray arrayWithObjects:@"biography", @"birthday", @"deathday",
                         @"place_of_birth", nil]) {
        NSString *v = TmdbString(root, k);
        if ([v length]) [out setObject:v forKey:k];
    }
    NSString *profile = TmdbFile(root, @"profile_path");
    if (profile) [out setObject:profile forKey:@"profile"];

    // Photos: the person's portraits.
    NSMutableArray *photos = [NSMutableArray array];
    id profiles = [[root objectForKey:@"images"] isKindOfClass:[NSDictionary class]]
                  ? [[root objectForKey:@"images"] objectForKey:@"profiles"] : nil;
    if ([profiles isKindOfClass:[NSArray class]]) {
        for (id im in profiles) {
            if ([photos count] >= 12) break;
            NSString *f = TmdbFile(im, @"file_path");
            if (!f) continue;
            id w = [im objectForKey:@"width"], h = [im objectForKey:@"height"];
            NSDictionary *img = TmdbImage(f, [w respondsToSelector:@selector(integerValue)] ? [w integerValue] : 500,
                                          [h respondsToSelector:@selector(integerValue)] ? [h integerValue] : 750);
            if (img) [photos addObject:img];
        }
    }
    [out setObject:photos forKey:@"photos"];

    // Known For: acting credits by vote count, one per title, then crew credits
    // for people who never act (directors). Each title id is synthetic.
    NSMutableArray *known = [NSMutableArray array];
    NSMutableArray *banners = [NSMutableArray array];
    id cc = [root objectForKey:@"combined_credits"];
    NSMutableArray *credits = [NSMutableArray array];
    if ([cc isKindOfClass:[NSDictionary class]]) {
        for (NSString *k in [NSArray arrayWithObjects:@"cast", @"crew", nil]) {
            id list = [cc objectForKey:k];
            if ([list isKindOfClass:[NSArray class]]) [credits addObjectsFromArray:list];
        }
    }
    NSArray *sorted = [credits sortedArrayUsingComparator:^NSComparisonResult(id a, id b) {
        double va = [[a objectForKey:@"vote_count"] respondsToSelector:@selector(doubleValue)] ? [[a objectForKey:@"vote_count"] doubleValue] : 0;
        double vb = [[b objectForKey:@"vote_count"] respondsToSelector:@selector(doubleValue)] ? [[b objectForKey:@"vote_count"] doubleValue] : 0;
        return va > vb ? NSOrderedAscending : (va < vb ? NSOrderedDescending : NSOrderedSame);
    }];
    NSMutableSet *seen = [NSMutableSet set];
    for (id c in sorted) {
        if ([known count] >= 8) break;
        if (![c isKindOfClass:[NSDictionary class]]) continue;
        NSString *kind = TmdbString(c, @"media_type");
        if (![kind isEqualToString:@"movie"] && ![kind isEqualToString:@"tv"]) continue;
        NSString *tconst = SyntheticTconst(kind, [c objectForKey:@"id"]);
        if (![tconst length] || [seen containsObject:tconst]) continue;
        [seen addObject:tconst];
        NSString *title = TmdbString(c, @"title");
        if (![title length]) title = TmdbString(c, @"name");
        if (![title length]) continue;
        NSMutableDictionary *t = [NSMutableDictionary dictionary];
        [t setObject:tconst forKey:@"tconst"];
        [t setObject:[NSString stringWithFormat:@"/title/%@/", tconst] forKey:@"id"];
        [t setObject:title forKey:@"title"];
        [t setObject:TmdbYear(c) forKey:@"year"];
        [t setObject:([kind isEqualToString:@"tv"] ? @"tv_series" : @"feature") forKey:@"type"];
        NSString *poster = TmdbFile(c, @"poster_path");
        if (poster) [t setObject:TmdbImage(poster, 500, 750) forKey:@"image"];
        NSString *role = TmdbString(c, @"character");
        if (![role length]) role = TmdbString(c, @"job");
        [known addObject:[NSDictionary dictionaryWithObjectsAndKeys:
                          t, @"title", (role ? role : @""), @"char", @"", @"attr", nil]];
        NSString *bd = TmdbFile(c, @"backdrop_path");
        if (bd && [banners count] < 5) [banners addObject:TmdbImage(bd, 1280, 720)];
    }
    [out setObject:known forKey:@"knownFor"];
    [out setObject:banners forKey:@"banners"];

    // Full filmography (IMZuluRole entries; the role dict is also read as the
    // title): acting credits as actor/actress by TMDB gender, crew credits by
    // job. Newest first; the app regroups by `category`.
    id gender = [root objectForKey:@"gender"];
    NSString *actingCat = ([gender respondsToSelector:@selector(intValue)] && [gender intValue] == 1)
                          ? @"actress" : @"actor";
    NSDictionary *jobCats = [NSDictionary dictionaryWithObjectsAndKeys:
                             @"director", @"Director", @"writer", @"Writer", @"writer", @"Screenplay",
                             @"writer", @"Story", @"writer", @"Novel", @"producer", @"Producer",
                             @"producer", @"Executive Producer", nil];
    NSMutableArray *film = [NSMutableArray array];
    NSMutableSet *filmSeen = [NSMutableSet set];
    for (id c in credits) {
        if (![c isKindOfClass:[NSDictionary class]]) continue;
        NSString *kind = TmdbString(c, @"media_type");
        if (![kind isEqualToString:@"movie"] && ![kind isEqualToString:@"tv"]) continue;
        NSString *job = TmdbString(c, @"job");
        NSString *cat = job ? [jobCats objectForKey:job] : actingCat;
        if (!cat) continue;
        NSString *tconst = SyntheticTconst(kind, [c objectForKey:@"id"]);
        NSString *key = [NSString stringWithFormat:@"%@|%@", cat, tconst];
        if (![tconst length] || [filmSeen containsObject:key]) continue;
        [filmSeen addObject:key];
        NSString *title = TmdbString(c, @"title");
        if (![title length]) title = TmdbString(c, @"name");
        if (![title length]) continue;
        NSMutableDictionary *r = [NSMutableDictionary dictionary];
        [r setObject:cat forKey:@"category"];
        [r setObject:[NSString stringWithFormat:@"/title/%@/", tconst] forKey:@"id"];
        [r setObject:title forKey:@"title"];
        [r setObject:([kind isEqualToString:@"tv"] ? @"tvSeries" : @"movie") forKey:@"titleType"];
        NSString *year = TmdbYear(c);
        if ([year length]) {
            [r setObject:[NSNumber numberWithInteger:[year integerValue]] forKey:@"year"];
            [r setObject:[NSNumber numberWithInteger:[year integerValue]] forKey:@"startYear"];
        }
        // An unreleased film is "pre production"; the app files those apart.
        [r setObject:([year length] ? @"released" : @"pre production") forKey:@"status"];
        NSString *poster = TmdbFile(c, @"poster_path");
        if (poster) [r setObject:TmdbImage(poster, 500, 750) forKey:@"image"];
        NSString *character = TmdbString(c, @"character");
        if ([character length]) [r setObject:[NSArray arrayWithObject:character] forKey:@"characters"];
        if (job) [r setObject:job forKey:@"job"];
        id ep = [c objectForKey:@"episode_count"];
        if ([ep isKindOfClass:[NSNumber class]]) [r setObject:ep forKey:@"episodeCount"];
        [film addObject:r];
    }
    [film sortUsingComparator:^NSComparisonResult(id a, id b) {
        NSInteger ya = [[a objectForKey:@"year"] integerValue], yb = [[b objectForKey:@"year"] integerValue];
        return ya > yb ? NSOrderedAscending : (ya < yb ? NSOrderedDescending : NSOrderedSame);
    }];
    if ([film count] > 300) [film removeObjectsInRange:NSMakeRange(300, [film count] - 300)];
    [out setObject:film forKey:@"filmography"];

    [gNameLock lock];
    [gPersonCache setObject:out forKey:personId];
    [gNameLock unlock];
    return out;
}

// nconst -> TMDB person id: synthetic ids carry it, a real one is looked up once.
static NSString *PersonIdForNconst(NSString *nconst) {
    NSString *pid = TmdbIdFromSynthetic(nconst, @"nm99");
    if (pid) return pid;
    id root = TmdbGetJSON([NSString stringWithFormat:@"find/%@?external_source=imdb_id", nconst]);
    id people = [root isKindOfClass:[NSDictionary class]] ? [root objectForKey:@"person_results"] : nil;
    if (![people isKindOfClass:[NSArray class]] || ![people count]) return nil;
    id i = [[people objectAtIndex:0] objectForKey:@"id"];
    return [i respondsToSelector:@selector(stringValue)] ? [i stringValue] : nil;
}

static NSDictionary *NameImage(NSDictionary *person) {
    NSString *f = [person objectForKey:@"profile"];
    return f ? TmdbImage(f, 500, 750) : nil;
}

// The app half: IMNameMaindetailsAppResponse wraps `responseData` in IMName
// (`name`, `nconst`, `image`, `known_for` as IMRole {char, attr, title}).
static NSData *NameAppBody(NSString *nconst, NSDictionary *person) {
    NSMutableDictionary *r = [NSMutableDictionary dictionary];
    [r setObject:nconst forKey:@"nconst"];
    [r setObject:[NSString stringWithFormat:@"/name/%@/", nconst] forKey:@"id"];
    [r setObject:([person objectForKey:@"name"] ? [person objectForKey:@"name"] : @"") forKey:@"name"];
    NSDictionary *img = NameImage(person);
    if (img) [r setObject:img forKey:@"image"];
    NSString *bio = [person objectForKey:@"biography"];
    if ([bio length]) [r setObject:bio forKey:@"bio"];
    NSArray *known = [person objectForKey:@"knownFor"];
    [r setObject:(known ? known : [NSArray array]) forKey:@"known_for"];
    [r setObject:[NSArray array] forKey:@"has"];
    NSDictionary *body = [NSDictionary dictionaryWithObjectsAndKeys:
                          [NSNumber numberWithLongLong:(long long)time(NULL) + 3600], @"exp",
                          r, @"data", r, @"resource", nil];
    return [NSJSONSerialization dataWithJSONObject:body options:0 error:NULL];
}

// The zulu half reads the whole body: name, image, miniBios[0].text, birthDate
// and deathDate as yyyy-MM-dd, birthPlace, photos.images, heroImages.
static NSData *NameAuxBody(NSString *nconst, NSDictionary *person) {
    NSMutableDictionary *b = [NSMutableDictionary dictionary];
    [b setObject:[NSDictionary dictionaryWithObjectsAndKeys:
                  [NSNumber numberWithLongLong:(long long)time(NULL)], @"timestamp",
                  [NSNumber numberWithInt:12], @"serverTimeMs", nil] forKey:@"@jstlMeta"];
    [b setObject:[NSString stringWithFormat:@"/name/%@/", nconst] forKey:@"id"];
    [b setObject:nconst forKey:@"nconst"];
    [b setObject:([person objectForKey:@"name"] ? [person objectForKey:@"name"] : @"") forKey:@"name"];
    NSDictionary *img = NameImage(person);
    if (img) [b setObject:img forKey:@"image"];
    NSString *bio = [person objectForKey:@"biography"];
    if ([bio length]) {
        [b setObject:[NSArray arrayWithObject:
                      [NSDictionary dictionaryWithObjectsAndKeys:bio, @"text", @"TMDB", @"author", nil]]
              forKey:@"miniBios"];
    }
    NSString *v;
    if ((v = [person objectForKey:@"birthday"])) [b setObject:v forKey:@"birthDate"];
    if ((v = [person objectForKey:@"deathday"])) [b setObject:v forKey:@"deathDate"];
    if ((v = [person objectForKey:@"place_of_birth"])) [b setObject:v forKey:@"birthPlace"];
    NSArray *photos = [person objectForKey:@"photos"];
    if (!photos) photos = [NSArray array];
    [b setObject:[NSDictionary dictionaryWithObjectsAndKeys:
                  photos, @"images",
                  [NSNumber numberWithUnsignedInteger:[photos count]], @"totalImageCount", nil]
          forKey:@"photos"];
    NSArray *banners = [person objectForKey:@"banners"];
    [b setObject:(banners ? banners : [NSArray array]) forKey:@"heroImages"];
    return [NSJSONSerialization dataWithJSONObject:b options:0 error:NULL];
}

// --- photo viewer, plot page, genre chart ------------------------------------
// Three screens the app opens from a title or name page, each its own request:
//  - image-list-v1.jstl?constId=/title/<tt>/ or /name/<nm>/ (IMPhotosResponse,
//    a zulu body read whole: images, totalImageCount, offset, limit). The photo
//    viewer pages through it and closes when it fails, which is why tapping a
//    photo or a poster showed nothing.
//  - api.imdbws.com/title/<tt>/plot (IMTitlePlotResponse: resource.outline,
//    resource.summaries[] of {text, author}): the Storyline page.
//  - app.imdb.com/moviegenre?genre=<key> (IMTitleListAppResponse:
//    data.list.label, data.list.list[] of IMAppTitle): tapping a genre.
static NSString *ExtraRouteName(NSURLRequest *request) {
    NSString *host = [request.URL.host lowercaseString];
    NSString *path = request.URL.path ? request.URL.path : @"";
    if ([host isEqualToString:@"api.imdbws.com"] &&
        [path rangeOfString:@"image-list-v1.jstl"].location != NSNotFound) return @"image-list";
    if ([host isEqualToString:@"api.imdbws.com"] && [path hasPrefix:@"/title/"] &&
        [path hasSuffix:@"/plot"]) return @"title-plot";
    if ([host isEqualToString:@"app.imdb.com"] && [path isEqualToString:@"/moviegenre"]) return @"moviegenre";
    if ([host isEqualToString:@"app.imdb.com"] && [path isEqualToString:@"/keys"]) return @"keys";
    if ([host isEqualToString:@"api.imdbws.com"] &&
        [path rangeOfString:@"tv-episodes-v1.jstl"].location != NSNotFound) return @"tv-episodes";
    if ([host isEqualToString:@"api.imdbws.com"] && [path hasPrefix:@"/name/"] &&
        [path hasSuffix:@"/filmography"]) return @"name-filmography";
    if ([host isEqualToString:@"app.imdb.com"] &&
        ([path hasPrefix:@"/chart/"] || [path isEqualToString:@"/boxoffice"])) return @"chart";
    if ([host isEqualToString:@"app.imdb.com"] &&
        ([path hasPrefix:@"/auth/"] || [path hasPrefix:@"/register/"])) return @"auth";
    // Reviews, Metacritic and your ratings.
    if ([host isEqualToString:@"app.imdb.com"] && [path isEqualToString:@"/title/usercomments"]) return @"user-reviews";
    if ([host isEqualToString:@"api.imdbws.com"] && [path hasPrefix:@"/title/tt"] &&
        [path hasSuffix:@"/metacritic"]) return @"metacritic";
    if ([host isEqualToString:@"app.imdb.com"] && [path hasPrefix:@"/title/tt"] &&
        [[path pathComponents] count] >= 4 &&
        [[[path pathComponents] objectAtIndex:3] isEqualToString:@"rating"]) return @"rating";
    if ([host isEqualToString:@"app.imdb.com"] && [path hasPrefix:@"/user/ur"] &&
        [path hasSuffix:@"/ratings"]) return @"rating-history";
    if ([host isEqualToString:@"api.imdbws.com"] && [path hasPrefix:@"/user/ur"] &&
        [path hasSuffix:@"/recommendations"] &&
        [[request.HTTPMethod uppercaseString] isEqualToString:@"GET"]) return @"recommendations";
    // Your watchlist (IMWatchlistManager): the list itself, the HEAD that says
    // whether it changed, and adding and removing a title.
    if ([host isEqualToString:@"api.imdbws.com"] &&
        [path rangeOfString:@"watchlist-v1.jstl"].location != NSNotFound) return @"watchlist";
    if (([host isEqualToString:@"app.imdb.com"] || [host isEqualToString:@"api.imdbws.com"]) &&
        [path hasPrefix:@"/lists/ur"]) {
        NSString *trimmed = [path hasSuffix:@"/"] ? [path substringToIndex:[path length] - 1] : path;
        NSArray *pc = [trimmed pathComponents];   // "/", "lists", "ur…", list[, item]
        NSString *list = [pc count] > 3 ? [pc objectAtIndex:3] : nil;
        NSString *method = [request.HTTPMethod uppercaseString];
        if ([list isEqualToString:@"watchlist"] && [pc count] == 4 &&
            ([method isEqualToString:@"HEAD"] || [method isEqualToString:@"GET"])) return @"watchlist-head";
        if ([list isEqualToString:@"list-watchlist"] && [pc count] == 4 && [method isEqualToString:@"POST"])
            return @"watchlist-add";
        // The iPhone's Your Watchlist reads the list itself, not the database.
        if ([list isEqualToString:@"list-watchlist"] && [pc count] == 4 && [method isEqualToString:@"GET"])
            return @"watchlist-list";
        if ([list isEqualToString:@"list-watchlist"] && [pc count] == 5 && [method isEqualToString:@"DELETE"])
            return @"watchlist-remove";
        // One item of the iPhone's list (-[IMListItem refreshItemUsingEngine:]
        // asks for each): <list>/<item id>.
        if (([list isEqualToString:@"list-watchlist"] || [list isEqualToString:@"list-checkins"]) &&
            [pc count] >= 5 && [method isEqualToString:@"GET"]) return @"list-item";
        // Your Check-Ins, and Check In > Just Check In on a title.
        if ([list isEqualToString:@"list-checkins"] && [pc count] == 4)
            return [method isEqualToString:@"POST"] ? @"checkin-add" : @"checkins";
    }
    // What the app asks for right after a pretend sign-in: the account's lists,
    // watchlist, recommendations and the SSO cookie call. Answered as an empty
    // new account; a 404 here is what raised "Network Error".
    if (([host isEqualToString:@"app.imdb.com"] && [path hasPrefix:@"/lists/ur"]) ||
        ([host isEqualToString:@"api.imdbws.com"] && [path hasPrefix:@"/user/ur"]) ||
        ([host isEqualToString:@"api.imdbws.com"] &&
         [path rangeOfString:@"watchlist-v1.jstl"].location != NSNotFound) ||
        ([host isEqualToString:@"secure.imdb.com"] && [path isEqualToString:@"/register/mobileauth"]))
        return @"user-empty";
    return nil;
}

// Empty account data, readable by both model halves: app routes read "data",
// zulu routes read "resource". Absent keys read as empty lists in the app.
static NSData *UserEmptyBody(void) {
    NSDictionary *empty = [NSDictionary dictionaryWithObjectsAndKeys:
                           [NSArray array], @"list",
                           [NSArray array], @"lists",
                           [NSArray array], @"items",
                           [NSArray array], @"recommendations",
                           [NSNumber numberWithInt:0], @"total",
                           [NSNumber numberWithInt:0], @"totalCount",
                           [NSNumber numberWithInt:0], @"start",
                           nil];
    NSDictionary *meta = [NSDictionary dictionaryWithObjectsAndKeys:
                          [NSNumber numberWithInt:21], @"serverTimeMs",
                          @"imdb-revival-local", @"requestId", nil];
    NSDictionary *root = [NSDictionary dictionaryWithObjectsAndKeys:
                          meta, @"@meta", empty, @"data", empty, @"resource", nil];
    return [NSJSONSerialization dataWithJSONObject:root options:0 error:NULL];
}

// Pretend sign-in. IMDb accounts are gone, so "Sign in with IMDb" and "Create a
// new IMDb account" (POST app.imdb.com/auth/<user> and /register/<user>) are
// answered with a local account in the shape -[UserManager handleLoginResponse:]
// reads from "data". The app stores it and shows the user as signed in; any
// password works. Watchlist, ratings and lists stay unsynced.
static void SimklStart(BOOL fromSignIn);
static void SimklRatingChanged(NSString *tconst, NSString *type, NSInteger rating);
static void SimklWatchlistChanged(NSString *tconst, NSString *type, BOOL add);
static void TraktStart(BOOL fromSignIn);
static void TraktSync(void);
static void TraktRatingChanged(NSString *tconst, NSString *type, NSInteger rating);
static void TraktWatchlistChanged(NSString *tconst, NSString *type, BOOL add);
static void TraktMarkWatched(NSString *tconst, NSString *type);

static NSData *AuthBody(NSURLRequest *request) {
    SimklStart(YES);
    TraktStart(YES);
    NSString *path = request.URL.path ? request.URL.path : @"";
    NSString *user = [[path lastPathComponent] stringByReplacingPercentEscapesUsingEncoding:NSUTF8StringEncoding];
    user = [user stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (![user length]) user = @"revival";
    NSString *nick = [[user componentsSeparatedByString:@"@"] objectAtIndex:0];
    if (![nick length]) nick = @"revival";
    NSString *email = ([user rangeOfString:@"@"].location != NSNotFound) ? user : @"";
    NSDictionary *data = [NSDictionary dictionaryWithObjectsAndKeys:
                          @"imdb-revival-local", @"apptoken",
                          @"imdb-revival-local", @"ssotoken",
                          @"ur00000001", @"user_uconst",
                          nick, @"realname",
                          nick, @"nick",
                          email, @"email",
                          [NSNumber numberWithBool:NO], @"pro",
                          @"active", @"status",
                          nil];
    NSDictionary *meta = [NSDictionary dictionaryWithObjectsAndKeys:
                          [NSNumber numberWithInt:21], @"serverTimeMs",
                          @"imdb-revival-local", @"requestId", nil];
    NSDictionary *root = [NSDictionary dictionaryWithObjectsAndKeys:
                          meta, @"@meta", data, @"data", nil];
    return [NSJSONSerialization dataWithJSONObject:root options:0 error:NULL];
}

static NSString *QueryValue(NSURLRequest *request, NSString *name) {
    NSString *prefix = [name stringByAppendingString:@"="];
    for (NSString *pair in [request.URL.query componentsSeparatedByString:@"&"]) {
        if ([pair hasPrefix:prefix]) {
            NSString *v = [pair substringFromIndex:[prefix length]];
            NSString *d = [v stringByReplacingPercentEscapesUsingEncoding:NSUTF8StringEncoding];
            return d ? d : v;
        }
    }
    return nil;
}

// `exp` is how long the app's own response cache (Library/Caches/URLCache)
// reuses the answer without asking again. Answers built from the ratings store
// pass 0: Letterboxd imports change it behind the app's back.
static NSData *AppEnvelopeTTL(NSDictionary *data, long long ttl) {
    NSDictionary *meta = [NSDictionary dictionaryWithObjectsAndKeys:
                          [NSNumber numberWithInt:21], @"serverTimeMs",
                          @"imdb-revival-local", @"requestId", nil];
    NSDictionary *root = [NSDictionary dictionaryWithObjectsAndKeys:
                          meta, @"@meta", data, @"data", data, @"resource",
                          [NSNumber numberWithLongLong:(long long)time(NULL) + ttl], @"exp", nil];
    return [NSJSONSerialization dataWithJSONObject:root options:0 error:NULL];
}

static NSData *AppEnvelope(NSDictionary *data) { return AppEnvelopeTTL(data, 3600); }

static NSInteger QueryInt(NSURLRequest *request, NSString *name, NSInteger fallback) {
    NSString *v = QueryValue(request, name);
    return [v length] ? [v integerValue] : fallback;
}

static NSArray *PageOf(NSArray *all, NSInteger start, NSInteger limit) {
    if (start < 0) start = 0;
    if (limit <= 0) limit = 25;
    if ((NSUInteger)start >= [all count]) return [NSArray array];
    NSUInteger n = MIN((NSUInteger)limit, [all count] - (NSUInteger)start);
    return [all subarrayWithRange:NSMakeRange((NSUInteger)start, n)];
}

// app.imdb.com/title/usercomments?tconst=&start=&limit= (data.user_comments).
static NSData *UserReviewsBody(NSURLRequest *request, NSString **errOut) {
    NSString *asked = QueryValue(request, @"tconst");
    NSString *real = RealTconstFor(asked);
    NSString *tconst = [real length] ? real : asked;
    NSDictionary *info = tconst ? FetchTitleInfo(tconst, NULL, errOut) : nil;
    NSArray *all = [[info objectForKey:@"reviews"] isKindOfClass:[NSArray class]]
                   ? [info objectForKey:@"reviews"] : [NSArray array];
    NSDictionary *own = MyLetterboxdComment(tconst);
    if (own) all = [[NSArray arrayWithObject:own] arrayByAddingObjectsFromArray:all];
    NSInteger start = QueryInt(request, @"start", 0), limit = QueryInt(request, @"limit", 25);
    return AppEnvelope([NSDictionary dictionaryWithObjectsAndKeys:
                        PageOf(all, start, limit), @"user_comments",
                        [NSNumber numberWithUnsignedInteger:[all count]], @"total",
                        [NSNumber numberWithInteger:start], @"start",
                        [NSNumber numberWithInteger:limit], @"limit", nil]);
}

// api.imdbws.com/title/<tt>/metacritic: the Metacritic page and the score
// resource. Both read `resource`; the fields also sit at the top.
static NSData *MetacriticBody(NSURLRequest *request, NSString **errOut) {
    NSArray *parts = [request.URL.path pathComponents];
    NSString *asked = ([parts count] > 2) ? [parts objectAtIndex:2] : nil;
    NSString *real = RealTconstFor(asked);
    NSString *tconst = [real length] ? real : asked;
    NSDictionary *info = tconst ? FetchTitleInfo(tconst, NULL, errOut) : nil;
    NSDictionary *meta = info ? MetacriticFromInfo(info) : nil;
    if (!meta) return nil;
    NSMutableDictionary *root = [NSMutableDictionary dictionaryWithDictionary:meta];
    [root setObject:meta forKey:@"resource"];
    return [NSJSONSerialization dataWithJSONObject:root options:0 error:NULL];
}

static NSString *FormValue(NSData *body, NSString *name) {
    NSString *s = body ? [[[NSString alloc] initWithData:body encoding:NSUTF8StringEncoding] autorelease] : nil;
    NSString *prefix = [name stringByAppendingString:@"="];
    for (NSString *pair in [s componentsSeparatedByString:@"&"]) {
        if ([pair hasPrefix:prefix]) return [pair substringFromIndex:[prefix length]];
    }
    return nil;
}

// app.imdb.com/title/<tt>/rating[/<uconst>]: POST rates, DELETE unrates, GET
// reads. Kept in the device's ratings store with the title's name and poster,
// so Your Ratings can list it without asking anyone.
// A ratings-store entry for a title, without the rating: name, year, type,
// votes and poster from the title lookup.
static NSMutableDictionary *RatingEntryForTitle(NSString *tconst) {
    NSDictionary *info = FetchTitleInfo(tconst, NULL, NULL);
    NSMutableDictionary *e = [NSMutableDictionary dictionary];
    [e setObject:tconst forKey:@"tconst"];
    for (NSString *k in [NSArray arrayWithObjects:@"title", @"year", @"type", @"rating", nil]) {
        if ([info objectForKey:k]) [e setObject:[info objectForKey:k] forKey:k];
    }
    if ([info objectForKey:@"votes"]) [e setObject:[info objectForKey:@"votes"] forKey:@"num_votes"];
    NSDictionary *img = info ? PosterImageFromInfo(info) : nil;
    if (img) [e setObject:img forKey:@"image"];
    return e;
}

// Ratings-store dates: local "yyyy-MM-ddTHH:mm:ss".
static NSDateFormatter *RatingDateFormatter(void) {
    NSDateFormatter *f = [[[NSDateFormatter alloc] init] autorelease];
    [f setLocale:[[[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"] autorelease]];
    [f setDateFormat:@"yyyy-MM-dd'T'HH:mm:ss"];
    return f;
}

static void SimklRatingChanged(NSString *tconst, NSString *type, NSInteger rating);

static NSData *RatingBody(NSURLRequest *request, NSString **errOut) {
    NSArray *parts = [request.URL.path pathComponents];
    NSString *asked = ([parts count] > 2) ? [parts objectAtIndex:2] : nil;
    NSString *tconst = RealTconstFor(asked);
    if (![tconst length]) tconst = asked;
    NSString *method = [request.HTTPMethod uppercaseString];
    if ([method isEqualToString:@"POST"]) {
        NSString *v = FormValue(request.HTTPBody, @"user_rating");
        if (![v length]) v = QueryValue(request, @"user_rating");
        NSInteger rating = [v integerValue];
        if (rating < 1 || rating > 10) {
            if (errOut) *errOut = @"no user_rating";
            return nil;
        }
        NSMutableDictionary *e = RatingEntryForTitle(tconst);
        [e setObject:[NSNumber numberWithInteger:rating] forKey:@"user_rating"];
        [e setObject:[RatingDateFormatter() stringFromDate:[NSDate date]] forKey:@"rating_date"];
        SetRatingEntry(tconst, e);
        SimklRatingChanged(tconst, [e objectForKey:@"type"], rating);
        TraktRatingChanged(tconst, [e objectForKey:@"type"], rating);
    } else if ([method isEqualToString:@"DELETE"]) {
        NSDictionary *was = RatingEntry(tconst);
        SetRatingEntry(tconst, nil);
        SimklRatingChanged(tconst, [was objectForKey:@"type"], 0);
        TraktRatingChanged(tconst, [was objectForKey:@"type"], 0);
    }
    NSDictionary *mine = RatingEntry(tconst);
    NSMutableDictionary *data = [NSMutableDictionary dictionary];
    [data setObject:tconst forKey:@"tconst"];
    if ([mine objectForKey:@"user_rating"]) [data setObject:[mine objectForKey:@"user_rating"] forKey:@"user_rating"];
    return AppEnvelopeTTL(data, 0);
}

// The app's date formats: ISO 8601 in UTC with a literal Z, and RFC 1123 for
// Last-Modified.
static NSString *AppDateString(NSTimeInterval t, NSString *format) {
    NSDateFormatter *f = [[[NSDateFormatter alloc] init] autorelease];
    [f setLocale:[[[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"] autorelease]];
    [f setTimeZone:[NSTimeZone timeZoneWithName:@"UTC"]];
    [f setDateFormat:format];
    return [f stringFromDate:[NSDate dateWithTimeIntervalSince1970:t]];
}
static NSString *AppISODate(NSTimeInterval t) { return AppDateString(t, @"yyyy-MM-dd'T'HH:mm:ss'Z'"); }
static NSString *WatchlistLastModified(void) {
    return AppDateString(WatchlistModified(), @"EEE, dd MMM yyyy HH:mm:ss 'GMT'");
}

static NSString *WatchlistUconst(NSURLRequest *request) {
    NSString *u = QueryValue(request, @"uconst");
    if (![u hasPrefix:@"ur"]) {
        NSArray *pc = [request.URL.path pathComponents];
        u = [pc count] > 2 ? [pc objectAtIndex:2] : nil;
    }
    return [u hasPrefix:@"ur"] ? u : @"ur00000001";
}

// api.imdbws.com/template/imdb-ios-writable/watchlist-v1.jstl/render
// ?uconst=&notBefore=&region= : the whole list every time, which
// -[IMWatchlistManager updateWatchlistWithResponse:] imports into the app's
// database (titles it does not see are removed). It reads two root keys:
// `list` (id, modified, items of {listItemId, entityId, added, position}) and
// `itemDetails`, each title's data keyed by its entityId. Field names are the
// import keys of the IMWatchlist / IMWatchlistItem / IMWatchlistTitleItem
// entities in the app's data model.
static NSData *WatchlistBody(NSURLRequest *request) {
    NSString *u = WatchlistUconst(request);
    // Newest first: the list's own order (position) is what the Watchlist
    // shows by default.
    NSArray *entries = [AllWatchlistEntries() sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [(NSNumber *)[b objectForKey:@"added"] compare:(NSNumber *)[a objectForKey:@"added"]];
    }];
    NSMutableArray *items = [NSMutableArray array];
    NSMutableDictionary *details = [NSMutableDictionary dictionary];
    NSInteger position = 0;
    for (NSDictionary *e in entries) {
        NSString *tconst = [e objectForKey:@"tconst"];
        if (![tconst length]) continue;
        NSString *entityId = [NSString stringWithFormat:@"/title/%@/", tconst];
        [items addObject:[NSDictionary dictionaryWithObjectsAndKeys:
                          [NSString stringWithFormat:@"/lists/%@/list-watchlist/%@", u, tconst], @"listItemId",
                          entityId, @"entityId",
                          AppISODate([[e objectForKey:@"added"] doubleValue]), @"added",
                          [NSNumber numberWithInteger:++position], @"position", nil]];
        NSMutableDictionary *it = [NSMutableDictionary dictionary];
        if ([e objectForKey:@"title"]) [it setObject:[e objectForKey:@"title"] forKey:@"title"];
        NSString *type = [[e objectForKey:@"type"] isKindOfClass:[NSString class]] ? [[e objectForKey:@"type"] lowercaseString] : @"";
        BOOL series = [type rangeOfString:@"series"].location != NSNotFound || [type rangeOfString:@"mini"].location != NSNotFound;
        [it setObject:(series ? @"tvSeries" : @"movie") forKey:@"titleType"];
        NSInteger year = [[e objectForKey:@"year"] integerValue];
        if (year > 0) [it setObject:[NSNumber numberWithInteger:year] forKey:@"year"];
        NSMutableDictionary *ir = [NSMutableDictionary dictionary];
        if ([[e objectForKey:@"rating"] isKindOfClass:[NSNumber class]]) [ir setObject:[e objectForKey:@"rating"] forKey:@"rating"];
        if ([[e objectForKey:@"num_votes"] isKindOfClass:[NSNumber class]]) [ir setObject:[e objectForKey:@"num_votes"] forKey:@"ratingCount"];
        NSDictionary *mine = RatingEntry(tconst);
        if ([mine objectForKey:@"user_rating"]) [ir setObject:[mine objectForKey:@"user_rating"] forKey:@"user_rating"];
        [it setObject:ir forKey:@"imdbRating"];
        NSDictionary *img = [e objectForKey:@"image"];
        if ([img isKindOfClass:[NSDictionary class]] && [img objectForKey:@"url"]) {
            NSMutableDictionary *im = [NSMutableDictionary dictionaryWithDictionary:img];
            if (![im objectForKey:@"id"]) [im setObject:[img objectForKey:@"url"] forKey:@"id"];
            [it setObject:im forKey:@"image"];
        }
        [it setObject:[NSArray array] forKey:@"genres"];
        [details setObject:it forKey:entityId];
    }
    NSTimeInterval mod = WatchlistModified();
    NSDictionary *list = [NSDictionary dictionaryWithObjectsAndKeys:
                          [NSString stringWithFormat:@"/lists/%@/watchlist/", u], @"id",
                          AppISODate(mod > 0 ? mod : [[NSDate date] timeIntervalSince1970]), @"modified",
                          [NSNumber numberWithUnsignedInteger:[items count]], @"size",
                          items, @"items", nil];
    NSDictionary *root = [NSDictionary dictionaryWithObjectsAndKeys:list, @"list", details, @"itemDetails",
                          [NSNumber numberWithLongLong:(long long)time(NULL)], @"exp", nil];
    return [NSJSONSerialization dataWithJSONObject:root options:0 error:NULL];
}

static void SimklWatchlistChanged(NSString *tconst, NSString *type, BOOL add);
static void TraktWatchlistChanged(NSString *tconst, NSString *type, BOOL add);
static void TraktRatingChanged(NSString *tconst, NSString *type, NSInteger rating);
static void TraktMarkWatched(NSString *tconst, NSString *type);

// POST app.imdb.com/lists/<uconst>/list-watchlist (const=<tt>): the app reads
// data.id as the item's id and later DELETEs <list>/<last path part of id>.
static NSData *WatchlistAddBody(NSURLRequest *request, NSString **errOut) {
    NSString *asked = FormValue(request.HTTPBody, @"const");
    if (![asked length]) asked = QueryValue(request, @"const");
    asked = [asked stringByReplacingPercentEscapesUsingEncoding:NSUTF8StringEncoding];
    NSString *tconst = RealTconstFor(asked);
    if (![tconst length]) tconst = asked;
    if (![tconst hasPrefix:@"tt"]) {
        if (errOut) *errOut = @"no const";
        return nil;
    }
    NSDictionary *rated = RatingEntry(tconst);
    NSMutableDictionary *e = rated ? [NSMutableDictionary dictionaryWithDictionary:rated] : RatingEntryForTitle(tconst);
    [e removeObjectsForKeys:[NSArray arrayWithObjects:@"user_rating", @"rating_date", @"source", nil]];
    [e setObject:tconst forKey:@"tconst"];
    [e setObject:[NSNumber numberWithDouble:[[NSDate date] timeIntervalSince1970]] forKey:@"added"];
    [e setObject:@"app" forKey:@"source"];
    SetWatchlistEntry(tconst, e);
    SimklWatchlistChanged(tconst, [e objectForKey:@"type"], YES);
    TraktWatchlistChanged(tconst, [e objectForKey:@"type"], YES);
    NSString *u = WatchlistUconst(request);
    return AppEnvelopeTTL([NSDictionary dictionaryWithObject:
                           [NSString stringWithFormat:@"/lists/%@/list-watchlist/%@", u, tconst] forKey:@"id"], 0);
}

// DELETE app.imdb.com/lists/<uconst>/list-watchlist/<tt>.
static NSData *WatchlistRemoveBody(NSURLRequest *request) {
    // "<tt>" from the iPad's database, "<tt>-<added>" from the iPhone's list.
    NSString *tconst = [[[request.URL.path lastPathComponent] componentsSeparatedByString:@"-"] objectAtIndex:0];
    NSDictionary *was = WatchlistEntry(tconst);
    if (was) {
        SetWatchlistEntry(tconst, nil);
        SimklWatchlistChanged(tconst, [was objectForKey:@"type"], NO);
        TraktWatchlistChanged(tconst, [was objectForKey:@"type"], NO);
    }
    return AppEnvelopeTTL([NSDictionary dictionaryWithObject:tconst forKey:@"id"], 0);
}

// GET /lists/<uconst>/list-checkins?start=&limit=&sort=[&view=lite]
// (IMListAppResponse: data.{id, modified, total, items[{id, added, entityId,
// title_data}]}). title_data is the app's IMTitle dictionary.
// One list item: {id, added, entityId, title_data}. The id is
// "<tconst>-<added>"; the app asks for <list>/<id> to refresh an item.
static NSDictionary *ListItemDict(NSDictionary *e) {
    NSString *tconst = [e objectForKey:@"tconst"];
    if (![tconst length]) return nil;
    NSMutableDictionary *td = [NSMutableDictionary dictionary];
    [td setObject:tconst forKey:@"tconst"];
    NSString *title = [e objectForKey:@"title"] ? [e objectForKey:@"title"] : @"";
    if ([[e objectForKey:@"episode"] length]) title = [NSString stringWithFormat:@"%@: %@", title, [e objectForKey:@"episode"]];
    [td setObject:title forKey:@"title"];
    if ([e objectForKey:@"year"]) [td setObject:[NSString stringWithFormat:@"%@", [e objectForKey:@"year"]] forKey:@"year"];
    if ([e objectForKey:@"type"]) [td setObject:[e objectForKey:@"type"] forKey:@"type"];
    // The list item parser reads these with -numberFromString:.
    if ([e objectForKey:@"rating"]) [td setObject:[NSString stringWithFormat:@"%@", [e objectForKey:@"rating"]] forKey:@"average_rating"];
    if ([e objectForKey:@"num_votes"]) [td setObject:[NSString stringWithFormat:@"%@", [e objectForKey:@"num_votes"]] forKey:@"num_ratings"];
    if ([[e objectForKey:@"image"] isKindOfClass:[NSDictionary class]]) [td setObject:[e objectForKey:@"image"] forKey:@"image"];
    NSTimeInterval added = [[e objectForKey:@"added"] doubleValue];
    return [NSDictionary dictionaryWithObjectsAndKeys:
            [NSString stringWithFormat:@"%@-%.0f", tconst, added], @"id",
            AppISODate(added), @"added",
            [NSString stringWithFormat:@"/title/%@/", tconst], @"entityId",
            td, @"title_data", nil];
}

// GET <list>/<tconst>-<added>: that item, from the watchlist or check-ins.
static NSData *ListItemBody(NSURLRequest *request, NSString **errOut) {
    NSString *tconst = [[[request.URL.path lastPathComponent] componentsSeparatedByString:@"-"] objectAtIndex:0];
    NSDictionary *e = nil;
    if ([request.URL.path rangeOfString:@"list-checkins"].location != NSNotFound) {
        for (NSDictionary *c in AllCheckins()) if ([[c objectForKey:@"tconst"] isEqual:tconst]) { e = c; break; }
    } else {
        e = WatchlistEntry(tconst);
    }
    NSDictionary *it = e ? ListItemDict(e) : nil;
    if (!it) {
        if (errOut) *errOut = @"no such list item";
        return nil;
    }
    // -[IMListItem refreshItemUsingEngine:] reads data.item; a missing
    // title_data crashed the app.
    NSDictionary *wrap = [NSDictionary dictionaryWithObject:it forKey:@"item"];
    NSMutableDictionary *root = [NSMutableDictionary dictionary];
    [root setObject:wrap forKey:@"data"];
    [root setObject:wrap forKey:@"resource"];
    [root setObject:[NSNumber numberWithLongLong:(long long)time(NULL)] forKey:@"exp"];
    return [NSJSONSerialization dataWithJSONObject:root options:0 error:NULL];
}

static NSData *ListBody(NSURLRequest *request, NSString *listName, NSString *label, NSArray *all,
                       NSTimeInterval modified);

static NSData *CheckinsBody(NSURLRequest *request) {
    // Rebuilt from Simkl at each sync, so it is always reported as changed.
    return ListBody(request, @"list-checkins", @"Your Check-Ins", AllCheckins(), [[NSDate date] timeIntervalSince1970]);
}

// GET /lists/<uconst>/list-watchlist (the iPhone), newest first.
static NSData *WatchlistListBody(NSURLRequest *request) {
    NSArray *all = [AllWatchlistEntries() sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [(NSNumber *)[b objectForKey:@"added"] compare:(NSNumber *)[a objectForKey:@"added"]];
    }];
    return ListBody(request, @"list-watchlist", @"Your Watchlist", all, WatchlistModified());
}

// A user list as IMListAppResponse, from entries newest first. `modified` is
// when the list last changed: the app keeps its imported copy while this is
// not newer, so it has to move with every change, including older titles
// arriving in an import.
static NSData *ListBody(NSURLRequest *request, NSString *listName, NSString *label, NSArray *all,
                       NSTimeInterval modified) {
    NSString *u = WatchlistUconst(request);
    // The whole list (at most 200) in the first page. The list screen asks
    // for its next page again and again and appends each answer, so any page
    // after the first is empty.
    NSInteger start = QueryInt(request, @"start", 0);
    NSInteger limit = start > 0 ? 0 : (NSInteger)[all count];
    NSMutableArray *items = [NSMutableArray array];
    for (NSDictionary *e in (start > 0 ? [NSArray array] : all)) {
        NSDictionary *it = ListItemDict(e);
        if (it) [items addObject:it];
    }
    return AppEnvelopeTTL([NSDictionary dictionaryWithObjectsAndKeys:
                           [NSString stringWithFormat:@"/lists/%@/%@", u, listName], @"id",
                           label, @"name", @"private", @"visibility", @"title", @"subject",
                           AppISODate(modified > 0 ? modified : [[NSDate date] timeIntervalSince1970]), @"modified",
                           [NSNumber numberWithUnsignedInteger:[all count]], @"total",
                           [NSNumber numberWithInteger:start], @"start",
                           [NSNumber numberWithInteger:limit], @"limit",
                           items, @"items", nil], 0);
}

static void SimklMarkWatched(NSString *tconst, NSString *type);
static void TraktMarkWatched(NSString *tconst, NSString *type);

// POST /lists/<uconst>/list-checkins (const=<tt>&description=&facebook_share=):
// Check In > Just Check In. Shows in Your Check-Ins at once and marks the
// title watched on Simkl.
static NSData *CheckinAddBody(NSURLRequest *request, NSString **errOut) {
    NSString *asked = FormValue(request.HTTPBody, @"const");
    if (![asked length]) asked = QueryValue(request, @"const");
    asked = [asked stringByReplacingPercentEscapesUsingEncoding:NSUTF8StringEncoding];
    if (![asked hasPrefix:@"tt"]) {
        if (errOut) *errOut = @"no const";
        return nil;
    }
    NSString *real = RealTconstFor(asked);
    NSMutableDictionary *e = RatingEntryForTitle([real length] ? real : asked);
    [e removeObjectsForKeys:[NSArray arrayWithObjects:@"user_rating", @"rating_date", @"source", nil]];
    [e setObject:asked forKey:@"tconst"];
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    [e setObject:[NSNumber numberWithDouble:now] forKey:@"added"];
    [e setObject:@"app" forKey:@"source"];
    AddCheckin(e);
    SimklMarkWatched(asked, [e objectForKey:@"type"]);
    TraktMarkWatched(asked, [e objectForKey:@"type"]);
    NSString *u = WatchlistUconst(request);
    NSString *list = [NSString stringWithFormat:@"/lists/%@/list-checkins", u];
    return AppEnvelopeTTL([NSDictionary dictionaryWithObjectsAndKeys:list, @"list",
                           [NSString stringWithFormat:@"%@/%@-%.0f", list, asked, now], @"id", nil], 0);
}

// app.imdb.com/user/<uconst>/ratings?start=&limit=&sort=[&user_rating=N]
// (IMUserRatingHistoryAppResponse: data.user_ratings of IMAppTitle).
static NSData *RatingHistoryBody(NSURLRequest *request) {
    NSString *sort = QueryValue(request, @"sort");
    if (![sort length]) sort = @"rating_date desc";
    NSInteger only = QueryInt(request, @"user_rating", 0);
    NSMutableArray *all = [NSMutableArray array];
    for (NSDictionary *e in AllRatingEntries()) {
        if (only && [[e objectForKey:@"user_rating"] integerValue] != only) continue;
        [all addObject:e];
    }
    BOOL byRating = [sort hasPrefix:@"user_rating"];
    BOOL asc = [sort rangeOfString:@"asc"].location != NSNotFound;
    [all sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSComparisonResult r = NSOrderedSame;
        if (byRating) r = [[a objectForKey:@"user_rating"] compare:[b objectForKey:@"user_rating"]];
        if (r == NSOrderedSame) r = [[a objectForKey:@"rating_date"] compare:[b objectForKey:@"rating_date"]];
        return asc ? r : (NSComparisonResult)(-r);
    }];
    NSInteger start = QueryInt(request, @"start", 0), limit = QueryInt(request, @"limit", 25);
    return AppEnvelopeTTL([NSDictionary dictionaryWithObjectsAndKeys:
                        PageOf(all, start, limit), @"user_ratings",
                        [NSNumber numberWithUnsignedInteger:[all count]], @"total",
                        [NSNumber numberWithInteger:start], @"start",
                        [NSNumber numberWithInteger:limit], @"limit",
                        sort, @"sort", @"ur00000001", @"user_uconst", nil], 0);
}

// api.imdbws.com/user/<uconst>/recommendations (IMRecommendationsResponse:
// resource.recommendations of IMRecTitle {title, reasons, score, imdbRating}).
// Built from TMDB's recommendations for the films you rated 7 or higher, most
// recent first; titles that several of them point to rank first.
static NSData *RecommendationsBody(void) {
    NSMutableArray *liked = [NSMutableArray array];
    NSMutableSet *rated = [NSMutableSet set];
    for (NSDictionary *e in AllRatingEntries()) {
        NSString *t = [e objectForKey:@"title"];
        if ([t isKindOfClass:[NSString class]]) [rated addObject:[t lowercaseString]];
        if ([[e objectForKey:@"user_rating"] integerValue] >= 7) [liked addObject:e];
    }
    [liked sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [[b objectForKey:@"rating_date"] compare:[a objectForKey:@"rating_date"]];
    }];
    NSMutableDictionary *byId = [NSMutableDictionary dictionary];
    NSMutableArray *order = [NSMutableArray array];
    NSUInteger seeds = 0;
    for (NSDictionary *seed in liked) {
        if (seeds++ >= 6) break;
        NSDictionary *info = FetchTitleInfo([seed objectForKey:@"tconst"], NULL, NULL);
        NSArray *similar = [info objectForKey:@"similar"];
        if (![similar isKindOfClass:[NSArray class]]) continue;
        NSDictionary *reason = [NSDictionary dictionaryWithObjectsAndKeys:
                                [NSString stringWithFormat:@"/title/%@/", [seed objectForKey:@"tconst"]], @"id",
                                ([seed objectForKey:@"title"] ? [seed objectForKey:@"title"] : @""), @"title", nil];
        for (NSDictionary *e in similar) {
            NSString *tid = [e objectForKey:@"tconst"];
            NSString *name = [[e objectForKey:@"title"] lowercaseString];
            if (![tid length] || (name && [rated containsObject:name])) continue;
            NSMutableDictionary *rec = [byId objectForKey:tid];
            if (!rec) {
                rec = [NSMutableDictionary dictionary];
                NSMutableDictionary *t = ZuluTitleFromSimilar(e);
                [rec setObject:t forKey:@"title"];
                [rec setObject:[NSMutableArray array] forKey:@"reasons"];
                [rec setObject:[NSNumber numberWithInt:0] forKey:@"score"];
                NSMutableDictionary *ir = [NSMutableDictionary dictionary];
                if ([t objectForKey:@"rating"]) [ir setObject:[t objectForKey:@"rating"] forKey:@"rating"];
                if ([t objectForKey:@"ratingCount"]) [ir setObject:[t objectForKey:@"ratingCount"] forKey:@"ratingCount"];
                [rec setObject:ir forKey:@"imdbRating"];
                [byId setObject:rec forKey:tid];
                [order addObject:rec];
            }
            [[rec objectForKey:@"reasons"] addObject:reason];
            [rec setObject:[NSNumber numberWithInt:[[rec objectForKey:@"score"] intValue] + 1] forKey:@"score"];
        }
    }
    // Stable: equal scores keep TMDB's own order.
    NSArray *ranked = [order sortedArrayWithOptions:NSSortStable
                                    usingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [[b objectForKey:@"score"] compare:[a objectForKey:@"score"]];
    }];
    if ([ranked count] > 24) ranked = [ranked subarrayWithRange:NSMakeRange(0, 24)];
    NSDictionary *res = [NSDictionary dictionaryWithObjectsAndKeys:
                         ranked, @"recommendations", @"ur00000001", @"user_uconst", nil];
    return AppEnvelope(res);
}

// api.imdbws.com/template/imdb-ios-writable/tv-episodes-v1.jstl/render
// ?tconst=&season=&start=&end= (IMTVEpisodesAppResponse, which reads the body
// itself: seasonTitle, allSeasons, season, episodes, totalEpisodes, start, end).
// `season` is the picker's index into allSeasons. One TMDB call per season,
// kept for the launch.
static NSMutableDictionary *gSeasonCache = nil;

static NSData *TvEpisodesBody(NSURLRequest *request, NSString **errOut) {
    NSString *asked = QueryValue(request, @"tconst");
    NSString *real = RealTconstFor(asked);
    NSString *tconst = [real length] ? real : asked;
    NSDictionary *info = tconst ? FetchTitleInfo(tconst, NULL, errOut) : nil;
    NSString *tvId = [info objectForKey:@"tmdbId"];
    NSArray *seasons = [info objectForKey:@"tvSeasons"];
    if (![tvId length] || ![seasons count]) {
        if (errOut) *errOut = @"no seasons";
        return nil;
    }
    NSInteger idx = [QueryValue(request, @"season") integerValue];
    NSNumber *number = (idx >= 0 && idx < (NSInteger)[seasons count]) ? [seasons objectAtIndex:idx] : [seasons objectAtIndex:0];
    NSString *key = [NSString stringWithFormat:@"%@/%@", tvId, number];

    id root = nil;
    @synchronized([NSMutableDictionary class]) {
        if (!gSeasonCache) gSeasonCache = [[NSMutableDictionary alloc] init];
        root = [[[gSeasonCache objectForKey:key] retain] autorelease];
    }
    if (!root) {
        root = TmdbGetJSON([NSString stringWithFormat:@"tv/%@/season/%@", tvId, number]);
        if ([root isKindOfClass:[NSDictionary class]]) {
            @synchronized([NSMutableDictionary class]) { [gSeasonCache setObject:root forKey:key]; }
        }
    }
    id eps = [root isKindOfClass:[NSDictionary class]] ? [root objectForKey:@"episodes"] : nil;
    if (![eps isKindOfClass:[NSArray class]]) {
        if (errOut) *errOut = @"tmdb: no season";
        return nil;
    }
    NSMutableArray *episodes = [NSMutableArray array];
    BOOL dirty = NO;
    @synchronized([NSMutableDictionary class]) {
        for (id e in eps) {
            if (![e isKindOfClass:[NSDictionary class]]) continue;
            NSNumber *en = [e objectForKey:@"episode_number"];
            if (![en isKindOfClass:[NSNumber class]]) continue;
            NSString *t = EpisodeTconst([NSString stringWithFormat:@"%@/%@/%@", tvId, number, en], &dirty);
            NSMutableDictionary *ep = [NSMutableDictionary dictionary];
            [ep setObject:[NSString stringWithFormat:@"/title/%@/", t] forKey:@"id"];
            NSString *name = TmdbString(e, @"name");
            [ep setObject:([name length] ? name : [NSString stringWithFormat:@"Episode %@", en]) forKey:@"title"];
            [ep setObject:@"tvEpisode" forKey:@"titleType"];
            [ep setObject:en forKey:@"episodeNumber"];
            [ep setObject:number forKey:@"seasonNumber"];
            NSString *air = TmdbString(e, @"air_date");
            if ([air length] >= 10) {
                [ep setObject:[air substringToIndex:10] forKey:@"releaseDate"];
                [ep setObject:[NSNumber numberWithInt:[[air substringToIndex:4] intValue]] forKey:@"year"];
            }
            id va = [e objectForKey:@"vote_average"];
            if ([va isKindOfClass:[NSNumber class]] && [va doubleValue] > 0) [ep setObject:va forKey:@"rating"];
            NSString *still = TmdbFile(e, @"still_path");
            if (still) [ep setObject:TmdbImage(still, 1280, 720) forKey:@"image"];
            [episodes addObject:ep];
        }
        if (dirty) [EpisodeRefsLocked() writeToFile:EpisodeRefsPath() atomically:YES];
    }

    NSMutableDictionary *series = [NSMutableDictionary dictionary];
    [series setObject:[NSString stringWithFormat:@"/title/%@/", asked] forKey:@"id"];
    if ([info objectForKey:@"title"]) [series setObject:[info objectForKey:@"title"] forKey:@"title"];
    [series setObject:@"tvSeries" forKey:@"titleType"];
    NSNumber *year = ZuluNumber([info objectForKey:@"year"]);
    if (year) [series setObject:year forKey:@"year"];

    NSMutableDictionary *res = [NSMutableDictionary dictionary];
    [res setObject:series forKey:@"seasonTitle"];
    [res setObject:seasons forKey:@"allSeasons"];
    [res setObject:number forKey:@"season"];
    [res setObject:episodes forKey:@"episodes"];
    [res setObject:[NSNumber numberWithUnsignedInteger:[episodes count]] forKey:@"totalEpisodes"];
    [res setObject:[NSNumber numberWithInt:0] forKey:@"start"];
    [res setObject:[NSNumber numberWithUnsignedInteger:[episodes count]] forKey:@"end"];
    ProbeEmit([NSDictionary dictionaryWithObjectsAndKeys:@"tvepisodes", @"event", ProbeISO8601(), @"ts",
               (QueryValue(request, @"season") ? QueryValue(request, @"season") : @"(none)"), @"season_param",
               number, @"season", [NSNumber numberWithUnsignedInteger:[episodes count]], @"episodes",
               (QueryValue(request, @"start") ? QueryValue(request, @"start") : @""), @"start_param",
               (QueryValue(request, @"end") ? QueryValue(request, @"end") : @""), @"end_param", nil]);

    NSMutableDictionary *out = [NSMutableDictionary dictionaryWithDictionary:res];
    [out setObject:res forKey:@"resource"];
    [out setObject:res forKey:@"data"];
    [out setObject:[NSDictionary dictionaryWithObjectsAndKeys:[NSNumber numberWithInt:21], @"serverTimeMs",
                    @"imdb-revival-local", @"requestId", nil] forKey:@"@meta"];
    [out setObject:[NSNumber numberWithLongLong:(long long)time(NULL) + 3600] forKey:@"exp"];
    return [NSJSONSerialization dataWithJSONObject:out options:0 error:NULL];
}

static NSData *ImageListBody(NSURLRequest *request, NSString **errOut) {
    NSString *constId = QueryValue(request, @"constId");
    NSArray *parts = [constId componentsSeparatedByString:@"/"];
    NSString *ident = ([parts count] > 2) ? [parts objectAtIndex:2] : nil;
    NSMutableArray *images = [NSMutableArray array];
    if ([constId hasPrefix:@"/title/"] && ident) {
        NSString *real = RealTconstFor(ident);
        NSString *key = [real length] ? real : ident;
        NSDictionary *info = key ? FetchTitleInfo(key, NULL, errOut) : nil;
        if (info) {
            [images addObjectsFromArray:TitlePhotoImagesFromInfo(info)];
            NSDictionary *poster = PosterImageFromInfo(info);
            if (poster) [images addObject:poster];
        }
    } else if ([constId hasPrefix:@"/name/"] && ident) {
        NSString *pid = PersonIdForNconst(ident);
        NSDictionary *person = pid ? FetchTmdbPerson(pid, errOut) : nil;
        NSArray *photos = [person objectForKey:@"photos"];
        if (photos) [images addObjectsFromArray:photos];
    } else {
        if (errOut) *errOut = @"image-list: no constId";
        return nil;
    }
    NSInteger offset = [QueryValue(request, @"offset") integerValue];
    NSInteger limit = [QueryValue(request, @"limit") integerValue];
    if (offset < 0) offset = 0;
    if (limit <= 0) limit = 240;
    NSArray *page = [NSArray array];
    if (offset < (NSInteger)[images count]) {
        NSUInteger n = MIN((NSUInteger)limit, [images count] - (NSUInteger)offset);
        page = [images subarrayWithRange:NSMakeRange((NSUInteger)offset, n)];
    }
    NSDictionary *body = [NSDictionary dictionaryWithObjectsAndKeys:
                          (constId ? constId : @""), @"id",
                          page, @"images",
                          [NSNumber numberWithUnsignedInteger:[images count]], @"totalImageCount",
                          [NSNumber numberWithInteger:offset], @"offset",
                          [NSNumber numberWithInteger:limit], @"limit",
                          [NSDictionary dictionary], @"relatedTitles",
                          [NSDictionary dictionary], @"relatedNames", nil];
    return [NSJSONSerialization dataWithJSONObject:body options:0 error:NULL];
}

// All Filmography and the Known For "more" button: IMNameFilmographyResponse,
// a zulu body whose `resource.filmography` the app groups by `category`.
static NSData *NameFilmographyBody(NSURLRequest *request, NSString **errOut) {
    NSString *nconst = nil;
    for (NSString *part in [request.URL.path componentsSeparatedByString:@"/"]) {
        if (IsNconst(part)) nconst = part;
    }
    NSString *pid = nconst ? PersonIdForNconst(nconst) : nil;
    NSDictionary *person = pid ? FetchTmdbPerson(pid, errOut) : nil;
    NSArray *film = [person objectForKey:@"filmography"];
    if (!film) return nil;
    NSDictionary *res = [NSDictionary dictionaryWithObjectsAndKeys:
                         film, @"filmography",
                         [NSString stringWithFormat:@"/name/%@/", nconst], @"id",
                         [person objectForKey:@"name"], @"name", nil];
    return [NSJSONSerialization dataWithJSONObject:
            [NSDictionary dictionaryWithObject:res forKey:@"resource"] options:0 error:NULL];
}

static NSData *TitlePlotBody(NSURLRequest *request, NSString **errOut) {
    NSArray *parts = [request.URL.path componentsSeparatedByString:@"/"];
    NSString *tconst = ([parts count] > 2) ? [parts objectAtIndex:2] : nil;
    NSString *real = tconst ? RealTconstFor(tconst) : nil;
    NSString *key = [real length] ? real : tconst;
    NSDictionary *info = [key length] ? FetchTitleInfo(key, NULL, errOut) : nil;
    if (!info) return nil;
    NSString *outline = [info objectForKey:@"overview"];
    if (![outline isKindOfClass:[NSString class]] || ![outline length]) outline = [info objectForKey:@"plot"];
    NSMutableArray *summaries = [NSMutableArray array];
    if ([outline length]) {
        [summaries addObject:[NSDictionary dictionaryWithObjectsAndKeys:outline, @"text", @"TMDB", @"author", nil]];
    }
    NSMutableDictionary *res = [NSMutableDictionary dictionary];
    if ([outline length]) {
        [res setObject:[NSDictionary dictionaryWithObjectsAndKeys:outline, @"text", @"TMDB", @"author", nil]
                forKey:@"outline"];
    }
    [res setObject:summaries forKey:@"summaries"];
    [res setObject:[NSString stringWithFormat:@"/title/%@/plot", tconst] forKey:@"id"];
    return [NSJSONSerialization dataWithJSONObject:
            [NSDictionary dictionaryWithObject:res forKey:@"resource"] options:0 error:NULL];
}

// The app's genre keys -> TMDB movie genre ids. Biography, sport and film noir
// have no TMDB genre and stay unanswered.
static NSString *TmdbGenreId(NSString *key) {
    NSDictionary *m = [NSDictionary dictionaryWithObjectsAndKeys:
                       @"28", @"action", @"12", @"adventure", @"16", @"animation", @"35", @"comedy",
                       @"80", @"crime", @"99", @"documentary", @"18", @"drama", @"10751", @"family",
                       @"14", @"fantasy", @"36", @"history", @"27", @"horror", @"10402", @"music",
                       @"10402", @"musical", @"9648", @"mystery", @"10749", @"romance", @"878", @"sci_fi",
                       @"53", @"thriller", @"10752", @"war", @"37", @"western", nil];
    return [m objectForKey:[[key lowercaseString] stringByReplacingOccurrencesOfString:@"-" withString:@"_"]];
}

// app.imdb.com/keys?type=genre (IMGenresResponse: data.keys.{label, token,
// list[{key, label}]}): the iPhone's Most Popular by Genre list. Each key
// opens /moviegenre?genre=<key>.
static NSData *KeysBody(NSURLRequest *request, NSString **errOut) {
    if (![QueryValue(request, @"type") isEqualToString:@"genre"]) {
        if (errOut) *errOut = @"keys: only type=genre";
        return nil;
    }
    NSArray *pairs = [NSArray arrayWithObjects:
                      @"action", @"Action", @"adventure", @"Adventure", @"animation", @"Animation",
                      @"comedy", @"Comedy", @"crime", @"Crime", @"documentary", @"Documentary",
                      @"drama", @"Drama", @"family", @"Family", @"fantasy", @"Fantasy",
                      @"history", @"History", @"horror", @"Horror", @"music", @"Music",
                      @"mystery", @"Mystery", @"romance", @"Romance", @"sci_fi", @"Sci-Fi",
                      @"thriller", @"Thriller", @"war", @"War", @"western", @"Western", nil];
    NSMutableArray *list = [NSMutableArray array];
    for (NSUInteger i = 0; i + 1 < [pairs count]; i += 2) {
        [list addObject:[NSDictionary dictionaryWithObjectsAndKeys:
                         [pairs objectAtIndex:i], @"key", [pairs objectAtIndex:i + 1], @"label", nil]];
    }
    return AppEnvelope([NSDictionary dictionaryWithObject:
                        [NSDictionary dictionaryWithObjectsAndKeys:@"Genres", @"label", @"genre", @"token", list, @"list", nil]
                                                   forKey:@"keys"]);
}

static NSData *MovieGenreBody(NSURLRequest *request, NSString **errOut) {
    NSString *key = QueryValue(request, @"genre");
    NSString *gid = key ? TmdbGenreId(key) : nil;
    // TMDB has no Biography genre; its "biography" keyword is the same list.
    BOOL biography = [[key lowercaseString] isEqualToString:@"biography"];
    NSString *filter = biography ? @"with_keywords=5565" : [NSString stringWithFormat:@"with_genres=%@", gid];
    // Documentaries rarely reach 2,000 votes, so their bar is lower.
    NSInteger minVotes = [[key lowercaseString] isEqualToString:@"documentary"] ? 500 : (biography ? 1000 : 2000);
    if (!gid && !biography) {
        if (errOut) *errOut = @"moviegenre: no TMDB genre";
        return nil;
    }
    // "Top N in <genre>": well-known films by rating, not this week's popularity.
    // The app titles the screen "Top 50" while it loads, so fill 50: three
    // TMDB pages of 20, cut to 50.
    NSMutableArray *results = [NSMutableArray array];
    for (int pg = 1; pg <= 3; pg++) {
        id root = TmdbGetJSON([NSString stringWithFormat:
                               @"discover/movie?%@&sort_by=vote_average.desc&vote_count.gte=%ld&page=%d",
                               filter, (long)minVotes, pg]);
        id page = [root isKindOfClass:[NSDictionary class]] ? [root objectForKey:@"results"] : nil;
        if (![page isKindOfClass:[NSArray class]] || ![page count]) break;
        [results addObjectsFromArray:page];
    }
    if ([results count] > 50) [results removeObjectsInRange:NSMakeRange(50, [results count] - 50)];
    if (![results count]) {
        if (errOut) *errOut = @"moviegenre: TMDB discover failed";
        return nil;
    }
    NSMutableArray *list = [NSMutableArray array];
    for (id r in (NSArray *)results) {
        if (![r isKindOfClass:[NSDictionary class]]) continue;
        NSString *tid = SyntheticTconst(@"movie", [r objectForKey:@"id"]);
        NSString *title = TmdbString(r, @"title");
        if (![tid length] || ![title length]) continue;
        NSMutableDictionary *t = [NSMutableDictionary dictionary];
        [t setObject:tid forKey:@"tconst"];
        [t setObject:title forKey:@"title"];
        [t setObject:TmdbYear(r) forKey:@"year"];
        [t setObject:@"feature" forKey:@"type"];
        NSString *poster = TmdbFile(r, @"poster_path");
        if (poster) [t setObject:TmdbImage(poster, 500, 750) forKey:@"image"];
        id va = [r objectForKey:@"vote_average"];
        if ([va isKindOfClass:[NSNumber class]]) [t setObject:va forKey:@"rating"];
        id vc = [r objectForKey:@"vote_count"];
        if ([vc isKindOfClass:[NSNumber class]]) [t setObject:vc forKey:@"num_votes"];
        [list addObject:t];
    }
    NSString *label = [[[key stringByReplacingOccurrencesOfString:@"_" withString:@"-"] capitalizedString]
                       stringByReplacingOccurrencesOfString:@"Sci-Fi" withString:@"Sci-Fi"];
    NSDictionary *data = [NSDictionary dictionaryWithObjectsAndKeys:
                          [NSDictionary dictionaryWithObjectsAndKeys:label, @"label", list, @"list", nil], @"list",
                          nil];
    NSDictionary *body = [NSDictionary dictionaryWithObjectsAndKeys:
                          [NSNumber numberWithLongLong:(long long)time(NULL) + 3600], @"exp",
                          data, @"data",
                          [NSNumber numberWithUnsignedInteger:[list count]], @"total",
                          [NSNumber numberWithInt:0], @"start",
                          [NSNumber numberWithUnsignedInteger:[list count]], @"limit", nil];
    return [NSJSONSerialization dataWithJSONObject:body options:0 error:NULL];
}

// --- charts -------------------------------------------------------------------
// The sidebar charts are app routes with three body shapes:
//  - /chart/top, /chart/bottom, /chart/tv (Popular TV): IMTitleListAppResponse, like
//    /moviegenre (data.list.label, data.list.list[] of IMAppTitle);
//  - /chart/moviemeter, /chart/starmeter: data.list[] of {object, rank, prev},
//    `object` an IMAppTitle or an IMName;
//  - /boxoffice: IMBoxOfficeAppResponse, data.list.list[] of {title, rank,
//    gross, weekend}. TMDB has no weekend grosses, so the amounts are left out.
// Every list is TMDB's, its titles and names carrying synthetic ids. A chart is
// built once per launch: Top 250 is 13 serial TMDB pages.
static NSMutableDictionary *gChartCache = nil;

static NSArray *TmdbPages(NSString *path, int pages, NSUInteger cap) {
    NSMutableArray *out = [NSMutableArray array];
    NSString *sep = ([path rangeOfString:@"?"].location == NSNotFound) ? @"?" : @"&";
    for (int pg = 1; pg <= pages && [out count] < cap; pg++) {
        id root = TmdbGetJSON([NSString stringWithFormat:@"%@%@page=%d", path, sep, pg]);
        id page = [root isKindOfClass:[NSDictionary class]] ? [root objectForKey:@"results"] : nil;
        if (![page isKindOfClass:[NSArray class]] || ![page count]) break;
        [out addObjectsFromArray:page];
    }
    if ([out count] > cap) [out removeObjectsInRange:NSMakeRange(cap, [out count] - cap)];
    return out;
}

static NSDictionary *AppTitleFromTmdb(id r, NSString *kind) {
    if (![r isKindOfClass:[NSDictionary class]]) return nil;
    NSString *tid = SyntheticTconst(kind, [r objectForKey:@"id"]);
    NSString *title = TmdbString(r, @"title");
    if (![title length]) title = TmdbString(r, @"name");
    if (![tid length] || ![title length]) return nil;
    NSMutableDictionary *t = [NSMutableDictionary dictionary];
    [t setObject:tid forKey:@"tconst"];
    [t setObject:title forKey:@"title"];
    [t setObject:TmdbYear(r) forKey:@"year"];
    [t setObject:([kind isEqualToString:@"tv"] ? @"tv_series" : @"feature") forKey:@"type"];
    NSString *poster = TmdbFile(r, @"poster_path");
    if (poster) [t setObject:TmdbImage(poster, 500, 750) forKey:@"image"];
    id va = [r objectForKey:@"vote_average"];
    if ([va isKindOfClass:[NSNumber class]]) [t setObject:va forKey:@"rating"];
    id vc = [r objectForKey:@"vote_count"];
    if ([vc isKindOfClass:[NSNumber class]]) [t setObject:vc forKey:@"num_votes"];
    return t;
}

static NSData *ChartEnvelope(NSDictionary *data, NSUInteger count) {
    NSDictionary *body = [NSDictionary dictionaryWithObjectsAndKeys:
                          [NSNumber numberWithLongLong:(long long)time(NULL) + 3600], @"exp",
                          data, @"data",
                          [NSNumber numberWithUnsignedInteger:count], @"total",
                          [NSNumber numberWithInt:0], @"start",
                          [NSNumber numberWithUnsignedInteger:count], @"limit", nil];
    return [NSJSONSerialization dataWithJSONObject:body options:0 error:NULL];
}

static NSData *ChartBodyUncached(NSString *path, NSURLRequest *request, NSString **errOut) {
    if ([path isEqualToString:@"/chart/top"] || [path isEqualToString:@"/chart/bottom"] ||
        [path isEqualToString:@"/chart/tv"]) {
        NSArray *raw; NSString *label; NSString *kind = @"movie";
        if ([path isEqualToString:@"/chart/top"]) {
            raw = TmdbPages(@"movie/top_rated", 13, 250);
            label = @"Top 250 movies as rated on TMDB";
        } else if ([path isEqualToString:@"/chart/bottom"]) {
            raw = TmdbPages(@"discover/movie?sort_by=vote_average.asc&vote_count.gte=1000", 5, 100);
            label = @"Bottom 100 movies as rated on TMDB";
        } else {
            // The app's TV chart is "Popular TV" ("Top %u TV shows viewed").
            raw = TmdbPages(@"tv/popular", 5, 100);
            label = @"Popular TV shows on TMDB";
            kind = @"tv";
        }
        NSMutableArray *list = [NSMutableArray array];
        for (id r in raw) {
            NSDictionary *t = AppTitleFromTmdb(r, kind);
            if (t) [list addObject:t];
        }
        if (![list count]) return nil;
        return ChartEnvelope([NSDictionary dictionaryWithObject:
                              [NSDictionary dictionaryWithObjectsAndKeys:label, @"label", list, @"list", nil]
                                                         forKey:@"list"], [list count]);
    }
    if ([path isEqualToString:@"/chart/moviemeter"] || [path isEqualToString:@"/chart/starmeter"]) {
        BOOL stars = [path isEqualToString:@"/chart/starmeter"];
        NSInteger want = [QueryValue(request, @"count") integerValue];
        if (want <= 0 || want > 100) want = 100;
        NSArray *raw = TmdbPages(stars ? @"person/popular" : @"movie/popular", (int)((want + 19) / 20), (NSUInteger)want);
        NSMutableArray *list = [NSMutableArray array];
        for (id r in raw) {
            NSDictionary *object = nil;
            if (stars) {
                if (![r isKindOfClass:[NSDictionary class]]) continue;
                NSString *nconst = SyntheticNconst([r objectForKey:@"id"]);
                NSString *name = TmdbString(r, @"name");
                if (![nconst length] || ![name length]) continue;
                NSMutableDictionary *n = [NSMutableDictionary dictionary];
                [n setObject:nconst forKey:@"nconst"];
                [n setObject:name forKey:@"name"];
                NSString *prof = TmdbFile(r, @"profile_path");
                if (prof) [n setObject:TmdbImage(prof, 500, 750) forKey:@"image"];
                // known_for: the line under a name ("Actor, The Matrix").
                NSMutableArray *kf = [NSMutableArray array];
                id kfl = [r objectForKey:@"known_for"];
                if ([kfl isKindOfClass:[NSArray class]]) {
                    for (id k in (NSArray *)kfl) {
                        NSString *kk = TmdbString(k, @"media_type");
                        NSDictionary *t = AppTitleFromTmdb(k, [kk isEqualToString:@"tv"] ? @"tv" : @"movie");
                        if (t) [kf addObject:[NSDictionary dictionaryWithObjectsAndKeys:t, @"title", @"", @"char", @"", @"attr", nil]];
                    }
                }
                [n setObject:kf forKey:@"known_for"];
                object = n;
            } else {
                object = AppTitleFromTmdb(r, @"movie");
            }
            if (!object) continue;
            [list addObject:[NSDictionary dictionaryWithObjectsAndKeys:
                             object, @"object",
                             [NSNumber numberWithUnsignedInteger:[list count] + 1], @"rank",
                             [NSNumber numberWithUnsignedInteger:[list count] + 1], @"prev", nil]];
        }
        if (![list count]) return nil;
        return ChartEnvelope([NSDictionary dictionaryWithObject:list forKey:@"list"], [list count]);
    }
    if ([path isEqualToString:@"/boxoffice"]) {
        NSArray *raw = TmdbPages([NSString stringWithFormat:@"movie/now_playing?region=%@", Region()], 1, 10);
        NSMutableArray *list = [NSMutableArray array];
        for (id r in raw) {
            NSDictionary *t = AppTitleFromTmdb(r, @"movie");
            if (!t) continue;
            NSMutableDictionary *e = [NSMutableDictionary dictionaryWithObjectsAndKeys:
                                      t, @"title", [NSNumber numberWithUnsignedInteger:[list count] + 1], @"rank", nil];
            // TMDB has no weekend grosses; its lifetime worldwide revenue is
            // the only dollar figure it publishes. The app's row formats both
            // `gross` and `weekend` (a missing one is a nil argument inside
            // the phone cell), so the same lifetime figure goes in both and
            // the list's label says which figure it is.
            id mid = [r isKindOfClass:[NSDictionary class]] ? [r objectForKey:@"id"] : nil;
            if ([mid respondsToSelector:@selector(stringValue)]) {
                id det = TmdbGetJSON([NSString stringWithFormat:@"movie/%@", [mid stringValue]]);
                id rev = [det isKindOfClass:[NSDictionary class]] ? [det objectForKey:@"revenue"] : nil;
                if ([rev isKindOfClass:[NSNumber class]] && [rev longLongValue] > 0) {
                    NSDictionary *amount = [NSDictionary dictionaryWithObjectsAndKeys:
                                            @"USD", @"currency", rev, @"amount", nil];
                    [e setObject:amount forKey:@"gross"];
                    [e setObject:amount forKey:@"weekend"];
                }
            }
            [list addObject:e];
        }
        if (![list count]) return nil;
        NSDateFormatter *f = [[[NSDateFormatter alloc] init] autorelease];
        [f setDateFormat:@"yyyy-MM-dd"];
        return ChartEnvelope([NSDictionary dictionaryWithObjectsAndKeys:
                              [f stringFromDate:[NSDate date]], @"date",
                              [NSDictionary dictionaryWithObjectsAndKeys:
                               @"Now in theaters, lifetime gross (TMDB)", @"label", list, @"list", nil], @"list", nil],
                             [list count]);
    }
    if (errOut) *errOut = [NSString stringWithFormat:@"chart %@ not built", path];
    return nil;
}

static NSData *ChartBody(NSURLRequest *request, NSString **errOut) {
    NSString *path = request.URL.path;
    NSString *key = [NSString stringWithFormat:@"%@?%@", path, QueryValue(request, @"count") ?: @""];
    EnsureNameState();
    [gNameLock lock];
    if (!gChartCache) gChartCache = [[NSMutableDictionary alloc] init];
    NSData *hit = [[[gChartCache objectForKey:key] retain] autorelease];
    [gNameLock unlock];
    if (hit) return hit;
    NSData *body = ChartBodyUncached(path, request, errOut);
    if (body) {
        [gNameLock lock];
        [gChartCache setObject:body forKey:key];
        [gNameLock unlock];
    }
    return body;
}

@interface IMDBProtocolResult : NSObject
{
    NSData *body;
    NSString *ctype;
    NSInteger status;
}
- (id)initWithBody:(NSData *)b ctype:(NSString *)c status:(NSInteger)s;
- (NSData *)body;
- (NSString *)ctype;
- (NSInteger)status;
@end

@implementation IMDBProtocolResult

- (id)initWithBody:(NSData *)b ctype:(NSString *)c status:(NSInteger)s {
    if ((self = [super init])) {
        body = [b retain];
        ctype = [[c isKindOfClass:[NSString class]] ? c : @"application/json" retain];
        status = s;
    }
    return self;
}

- (void)dealloc {
    [body release];
    [ctype release];
    [super dealloc];
}

- (NSData *)body { return body; }
- (NSString *)ctype { return ctype; }
- (NSInteger)status { return status; }

@end

// One serial queue for every live fetch. Several sendSynchronousRequest calls
// alive at once — each spinning a run loop of its own — is the shape of the
// EXC_BAD_ACCESS reports inside CFNetwork; serial makes it impossible.
static dispatch_queue_t FetchQueue(void) {
    static dispatch_queue_t q = NULL;
    if (!q) q = dispatch_queue_create("com.imdbrevival.fetch", NULL);
    return q;
}

// Work nobody is waiting for: the Letterboxd sync, the image trim, prefetch.
// Serial, so they run one after another and never all at once.
static dispatch_queue_t BackgroundQueue(void) {
    static dispatch_queue_t q = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("com.imdbrevival.background", NULL);
        dispatch_set_target_queue(q, dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_BACKGROUND, 0));
    });
    return q;
}

// Coming Soon's films, looked up before they are tapped, so their pages open
// from the title cache. In Theaters needs none: its list is built from full
// lookups already. Cached titles cost nothing; a page the user is opening goes
// first (a title route ran in the last 4 s -> wait).
static const NSUInteger kPrefetchMax = 8;

static void PrefetchTitles(NSArray *tconsts) {
    static BOOL started = NO;
    if (started || ![tconsts count]) return;
    started = YES;
    NSArray *list = [tconsts copy];
    dispatch_async(BackgroundQueue(), ^{
        @autoreleasepool {
            NSUInteger fetched = 0;
            NSTimeInterval t0 = [NSDate timeIntervalSinceReferenceDate];
            @try {
                for (NSString *t in list) {
                    if (fetched >= kPrefetchMax) break;
                    if (CachedTitleInfo(t)) continue;
                    for (int i = 0; i < 30 && [NSDate timeIntervalSinceReferenceDate] - gLastTitleAt < 4.0; i++) sleep(1);
                    FetchTitleInfo(t, NULL, NULL);
                    fetched++;
                }
            } @catch (NSException *e) { LogException(@"prefetch", e); }
            ProbeEmit([NSDictionary dictionaryWithObjectsAndKeys:@"prefetch", @"event", ProbeISO8601(), @"ts",
                       [NSNumber numberWithUnsignedInteger:[list count]], @"titles",
                       [NSNumber numberWithUnsignedInteger:fetched], @"fetched",
                       [NSNumber numberWithInteger:(NSInteger)(([NSDate timeIntervalSinceReferenceDate] - t0) * 1000)], @"ms", nil]);
            [list release];
        }
    });
}

#pragma mark - Letterboxd (your public diary feed -> the ratings store)

// letterboxd.com/<user>/rss/ lists the member's recent diary entries (about 50),
// each with letterboxd:memberRating (0.5-5 stars) and tmdb:movieId. Rated films
// are copied into the ratings store, so they show on title pages, in Your
// Ratings and in Recommended for you. One-way: nothing is sent to Letterboxd.
// A rating made in the app after the diary entry wins over it.
static NSString *LetterboxdStatePath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/imdb-revival-letterboxd.plist"];
}

// "kerth", "@kerth", "letterboxd.com/kerth/" -> "kerth"; nil when not a username.
static NSString *LetterboxdUser(void) {
    NSString *v = APIKey(@"LetterboxdUser");
    if (![v length]) return nil;
    NSRange r = [v rangeOfString:@"letterboxd.com/"];
    if (r.location != NSNotFound) v = [v substringFromIndex:NSMaxRange(r)];
    v = [[v componentsSeparatedByString:@"/"] objectAtIndex:0];
    if ([v hasPrefix:@"@"]) v = [v substringFromIndex:1];
    NSCharacterSet *bad = [[NSCharacterSet characterSetWithCharactersInString:
        @"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_"] invertedSet];
    if (![v length] || [v rangeOfCharacterFromSet:bad].location != NSNotFound) return nil;
    return [v lowercaseString];
}

static NSString *FeedTag(NSString *item, NSString *tag) {
    NSRange a = [item rangeOfString:[NSString stringWithFormat:@"<%@>", tag]];
    if (a.location == NSNotFound) return nil;
    NSUInteger from = NSMaxRange(a);
    NSRange b = [item rangeOfString:[NSString stringWithFormat:@"</%@>", tag]
                            options:0 range:NSMakeRange(from, [item length] - from)];
    if (b.location == NSNotFound) return nil;
    return [[item substringWithRange:NSMakeRange(from, b.location - from)]
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

// The review in an item's description: its <p> paragraphs minus the poster,
// "Watched on ..." and the spoiler notice, as plain text. nil for a diary
// entry without one.
static NSString *FeedReview(NSString *item) {
    NSRange a = [item rangeOfString:@"<![CDATA["];
    NSRange b = [item rangeOfString:@"]]>"];
    if (a.location == NSNotFound || b.location == NSNotFound || b.location < NSMaxRange(a)) return nil;
    NSString *html = [item substringWithRange:NSMakeRange(NSMaxRange(a), b.location - NSMaxRange(a))];
    NSMutableArray *paras = [NSMutableArray array];
    for (NSString *chunk in [html componentsSeparatedByString:@"<p>"]) {
        NSRange end = [chunk rangeOfString:@"</p>"];
        if (end.location == NSNotFound) continue;
        NSString *p = [chunk substringToIndex:end.location];
        if ([p rangeOfString:@"<img"].location != NSNotFound) continue;
        p = [p stringByReplacingOccurrencesOfString:@"<br />" withString:@"\n"];
        p = [p stringByReplacingOccurrencesOfString:@"<br/>" withString:@"\n"];
        // Tags out, entities decoded.
        NSMutableString *t = [NSMutableString string];
        BOOL inTag = NO;
        for (NSUInteger i = 0; i < [p length]; i++) {
            unichar c = [p characterAtIndex:i];
            if (c == '<') inTag = YES;
            else if (c == '>') inTag = NO;
            else if (!inTag) [t appendFormat:@"%C", c];
        }
        NSDictionary *named = [NSDictionary dictionaryWithObjectsAndKeys:
                               @"&", @"&amp;", @"<", @"&lt;", @">", @"&gt;", @"\"", @"&quot;",
                               @"'", @"&#039;", @"'", @"&#39;", @" ", @"&nbsp;", nil];
        for (NSString *k in named) [t replaceOccurrencesOfString:k withString:[named objectForKey:k]
                                                           options:0 range:NSMakeRange(0, [t length])];
        NSRange amp;
        while ((amp = [t rangeOfString:@"&#"]).location != NSNotFound) {
            NSRange semi = [t rangeOfString:@";" options:0 range:NSMakeRange(amp.location, MIN((NSUInteger)10, [t length] - amp.location))];
            if (semi.location == NSNotFound) break;
            NSString *num = [t substringWithRange:NSMakeRange(amp.location + 2, semi.location - amp.location - 2)];
            unsigned int code = 0;
            if ([num hasPrefix:@"x"]) [[NSScanner scannerWithString:[num substringFromIndex:1]] scanHexInt:&code];
            else code = (unsigned int)[num intValue];
            NSString *ch = (code > 0 && code < 0xD800) ? [NSString stringWithFormat:@"%C", (unichar)code] : @"";
            [t replaceCharactersInRange:NSMakeRange(amp.location, semi.location - amp.location + 1) withString:ch];
        }
        NSString *clean = [t stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (![clean length] || [clean hasPrefix:@"Watched on "] ||
            [clean isEqualToString:@"This review may contain spoilers."]) continue;
        [paras addObject:clean];
    }
    return [paras count] ? [paras componentsJoinedByString:@"\n\n"] : nil;
}

// pubDate "Sat, 28 Nov 2026 02:58:51 +1300" -> the store's local
// "yyyy-MM-ddTHH:mm:ss"; falls back to the watched date at midnight.
static NSString *FeedRatingDate(NSString *item) {
    NSLocale *posix = [[[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"] autorelease];
    NSDateFormatter *inFmt = [[[NSDateFormatter alloc] init] autorelease];
    [inFmt setLocale:posix];
    [inFmt setDateFormat:@"EEE, dd MMM yyyy HH:mm:ss Z"];
    NSDate *d = FeedTag(item, @"pubDate") ? [inFmt dateFromString:FeedTag(item, @"pubDate")] : nil;
    if (d) {
        NSDateFormatter *out = [[[NSDateFormatter alloc] init] autorelease];
        [out setLocale:posix];
        [out setDateFormat:@"yyyy-MM-dd'T'HH:mm:ss"];
        return [out stringFromDate:d];
    }
    NSString *w = FeedTag(item, @"letterboxd:watchedDate");
    return [w length] == 10 ? [w stringByAppendingString:@"T00:00:00"] : nil;
}

static void SyncLetterboxd(void) {
    NSString *user = LetterboxdUser();
    NSMutableDictionary *state = [NSMutableDictionary dictionaryWithContentsOfFile:LetterboxdStatePath()];
    if (!state) state = [NSMutableDictionary dictionary];
    NSString *prevUser = [state objectForKey:@"user"];
    BOOL changed = !(user ? [user isEqualToString:prevUser] : prevUser == nil);

    // A new or cleared username drops what the old one imported.
    if (changed) {
        for (NSDictionary *e in AllRatingEntries()) {
            if ([[e objectForKey:@"source"] isEqualToString:@"letterboxd"]) SetRatingEntry([e objectForKey:@"tconst"], nil);
        }
        [state removeAllObjects];
        SetLetterboxdReviews([NSDictionary dictionary]);
        if (user) [state setObject:user forKey:@"user"];
        [state writeToFile:LetterboxdStatePath() atomically:YES];
    }
    if (!user) return;
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    // v2 added reviews: one pass right away so earlier imports get theirs.
    BOOL upgrade = [[state objectForKey:@"v"] intValue] < 2;
    if (!changed && !upgrade && now - [[state objectForKey:@"syncedAt"] doubleValue] < 30 * 60) return;

    NSInteger status = 0;
    NSString *err = nil;
    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"https://letterboxd.com/%@/rss/", user]];
    NSData *body = FetchHTTPS(url, 15.0, &status, NULL, &err);
    NSString *xml = body ? [[[NSString alloc] initWithData:body encoding:NSUTF8StringEncoding] autorelease] : nil;
    if (status != 200 || ![xml length]) {
        ProbeEmit([NSDictionary dictionaryWithObjectsAndKeys:@"letterboxd", @"event", ProbeISO8601(), @"ts",
                   [NSNumber numberWithInteger:status], @"status", (err ? err : @"no feed"), @"error", nil]);
        return;
    }

    // tmdb movie id -> tconst, kept across launches so each film costs one
    // TMDB call ever.
    NSMutableDictionary *ids = [NSMutableDictionary dictionaryWithDictionary:
                                ([state objectForKey:@"tconsts"] ? [state objectForKey:@"tconsts"] : [NSDictionary dictionary])];
    NSMutableDictionary *reviews = [NSMutableDictionary dictionaryWithDictionary:
                                    ([state objectForKey:@"reviews"] ? [state objectForKey:@"reviews"] : [NSDictionary dictionary])];
    NSMutableSet *done = [NSMutableSet set];
    NSUInteger imported = 0;
    NSArray *items = [xml componentsSeparatedByString:@"<item>"];
    for (NSUInteger i = 1; i < [items count]; i++) {
        NSString *item = [items objectAtIndex:i];
        NSString *movieId = FeedTag(item, @"tmdb:movieId");
        double stars = [FeedTag(item, @"letterboxd:memberRating") doubleValue];
        // Newest first: a rewatch's latest rating is the one that counts.
        if (![movieId length] || [done containsObject:movieId]) continue;
        [done addObject:movieId];
        NSString *review = FeedReview(item);
        if (stars <= 0 && !review) continue;
        NSInteger rating = stars > 0 ? MAX(1, MIN(10, (NSInteger)lround(stars * 2))) : 0;
        NSString *date = FeedRatingDate(item);

        NSString *tconst = [ids objectForKey:movieId];
        NSDictionary *have = tconst ? RatingEntry(tconst) : nil;
        BOOL needRating = rating > 0 && !(have && [[have objectForKey:@"source"] isEqualToString:@"letterboxd"] &&
                                          [[have objectForKey:@"user_rating"] integerValue] == rating);

        NSMutableDictionary *e = nil;
        if (!tconst || needRating) {
            id r = TmdbGetJSON([NSString stringWithFormat:@"movie/%@", movieId]);
            NSDictionary *t = AppTitleFromTmdb(r, @"movie");
            if (!t) continue;
            e = [NSMutableDictionary dictionaryWithDictionary:t];
            NSString *real = TmdbString(r, @"imdb_id");
            if ([real hasPrefix:@"tt"]) [e setObject:real forKey:@"tconst"];
            tconst = [e objectForKey:@"tconst"];
            [ids setObject:tconst forKey:movieId];
        }

        // The newest entry for a film decides its review, including none.
        if (review) {
            NSString *watched = FeedTag(item, @"letterboxd:watchedDate");
            if ([watched length] != 10) watched = [date length] >= 10 ? [date substringToIndex:10] : @"";
            [reviews setObject:[NSDictionary dictionaryWithObjectsAndKeys:review, @"text", watched, @"date",
                                [NSNumber numberWithInteger:rating], @"rating", nil] forKey:tconst];
        } else {
            [reviews removeObjectForKey:tconst];
        }
        if (!needRating || !e) continue;

        have = RatingEntry(tconst);
        if (have && ![[have objectForKey:@"source"] isEqualToString:@"letterboxd"] &&
            [[have objectForKey:@"rating_date"] compare:(date ? date : @"")] == NSOrderedDescending) continue;
        [e setObject:[NSNumber numberWithInteger:rating] forKey:@"user_rating"];
        if (date) [e setObject:date forKey:@"rating_date"];
        [e setObject:@"letterboxd" forKey:@"source"];
        SetRatingEntry(tconst, e);
        imported++;
    }
    [state setObject:ids forKey:@"tconsts"];
    [state setObject:reviews forKey:@"reviews"];
    [state setObject:[NSNumber numberWithInt:2] forKey:@"v"];
    [state setObject:[NSNumber numberWithDouble:now] forKey:@"syncedAt"];
    [state writeToFile:LetterboxdStatePath() atomically:YES];
    ProbeEmit([NSDictionary dictionaryWithObjectsAndKeys:@"letterboxd", @"event", ProbeISO8601(), @"ts",
               [NSNumber numberWithUnsignedInteger:[items count] - 1], @"entries",
               [NSNumber numberWithUnsignedInteger:imported], @"imported",
               [NSNumber numberWithUnsignedInteger:[reviews count]], @"reviews", nil]);
    SetLetterboxdReviews(reviews);
}

#pragma mark - Simkl (two-way ratings)

// Settings > Sync: SyncService "simkl" plus the user's own SimklClientID, an
// OAuth 2.0 app registered at simkl.com/settings/developer. Sign-in is Simkl's
// device flow: IMDb shows a code in an alert and the user enters it at
// simkl.com/pin on any device. The access token lasts 7 days and is renewed
// with the refresh token (180 days, extended by each use). Each launch sends
// ratings made in the app, then pulls Simkl's ratings into the ratings store
// (source "simkl"), so they show on title pages, in Your Ratings and in
// Recommended for you. Episode ratings stay on the device.
//
// Everything here runs on SimklQueue, so the state needs no lock. The state
// file is in the app's Documents: { access, refresh, expiresAt, ratedAt,
// push: { tconst: { bucket, rating } } }, rating 0 meaning "remove".
static NSString * const kSimklAPI = @"https://api.simkl.com";
static NSString * const kSimklAppName = @"imdbrevival";

static dispatch_queue_t SimklQueue(void) {
    static dispatch_queue_t q = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("com.imdbrevival.simkl", NULL);
        dispatch_set_target_queue(q, dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_BACKGROUND, 0));
    });
    return q;
}

// The app's own Simkl Client ID ("IMDb Revival", a device-flow OAuth 2.0
// app). It names the app, not an account, and needs no secret; each user
// still signs in to their own Simkl account, and Simkl counts requests per
// user. Settings > Simkl Client ID overrides it with the user's own app.
static NSString * const kSimklDefaultClientID = @"6cd1460dad4f4cfc8e7c91ff70b3b95a3ebf94baa187300648e69aae5cc81224";

static NSString *SimklClientID(void) {
    NSString *own = APIKey(@"SimklClientID");
    return [own length] ? own : kSimklDefaultClientID;
}

static BOOL SimklOn(void) {
    return [[APIKey(@"SyncService") lowercaseString] isEqualToString:@"simkl"];
}

static NSString *SimklStatePath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/imdb-revival-simkl.plist"];
}

static NSMutableDictionary *SimklState(void) {
    static NSMutableDictionary *st = nil;
    if (!st) {
        NSDictionary *disk = [NSDictionary dictionaryWithContentsOfFile:SimklStatePath()];
        st = [[NSMutableDictionary alloc] initWithDictionary:(disk ? disk : [NSDictionary dictionary])];
    }
    return st;
}

static void SimklSaveState(void) {
    [SimklState() writeToFile:SimklStatePath() atomically:YES];
}

static NSString *FormEscape(NSString *v) {
    return [(NSString *)CFURLCreateStringByAddingPercentEscapes(NULL, (CFStringRef)v, NULL,
            CFSTR(":/?#[]@!$&'()*+,;= "), kCFStringEncodingUTF8) autorelease];
}

static NSData *FormBody(NSDictionary *fields) {
    NSMutableArray *pairs = [NSMutableArray array];
    for (NSString *k in fields)
        [pairs addObject:[NSString stringWithFormat:@"%@=%@", k, FormEscape([fields objectForKey:k])]];
    return [[pairs componentsJoinedByString:@"&"] dataUsingEncoding:NSUTF8StringEncoding];
}

// One call. `path` starts with "/"; API paths get the client_id, app-name and
// app-version parameters Simkl asks every request to carry. The parsed JSON,
// or nil; *statusOut is 0 when there was no answer at all.
static id SimklSend(NSString *method, NSString *path, BOOL apiParams, NSData *body, NSString *ctype,
                    NSString *bearer, NSInteger *statusOut) {
    NSString *cid = SimklClientID();
    NSString *url = [kSimklAPI stringByAppendingString:path];
    if (apiParams) {
        url = [url stringByAppendingFormat:@"%@client_id=%@&app-name=%@&app-version=%@",
               ([path rangeOfString:@"?"].location == NSNotFound ? @"?" : @"&"), FormEscape(cid), kSimklAppName, kBuildTag];
    }
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    [req setTimeoutInterval:20.0];
    [req setHTTPMethod:method];
    [req setValue:[NSString stringWithFormat:@"%@/%@", kSimklAppName, kBuildTag] forHTTPHeaderField:@"User-Agent"];
    [req setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    if (apiParams) [req setValue:cid forHTTPHeaderField:@"simkl-api-key"];
    if (bearer) [req setValue:[@"Bearer " stringByAppendingString:bearer] forHTTPHeaderField:@"Authorization"];
    if (body) {
        [req setHTTPBody:body];
        [req setValue:ctype forHTTPHeaderField:@"Content-Type"];
    }
    NSInteger status = 0;
    NSString *err = nil;
    NSData *d = SendHTTPS(req, &status, NULL, &err);
    if (statusOut) *statusOut = status;
    id root = [d length] ? [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL] : nil;
    if (status < 200 || status >= 300) {
        NSString *what = [root isKindOfClass:[NSDictionary class]] ? [root objectForKey:@"error"] : nil;
        ProbeEmit([NSDictionary dictionaryWithObjectsAndKeys:@"simkl", @"event", ProbeISO8601(), @"ts",
                   [[path componentsSeparatedByString:@"?"] objectAtIndex:0], @"path",
                   [NSNumber numberWithInteger:status], @"status",
                   ([what isKindOfClass:[NSString class]] ? what : (err ? err : @"")), @"error", nil]);
    }
    return root;
}

static id SimklToken(NSDictionary *fields, NSInteger *statusOut) {
    return SimklSend(@"POST", @"/oauth2/token", NO, FormBody(fields),
                     @"application/x-www-form-urlencoded", nil, statusOut);
}

static BOOL SimklStoreToken(id r) {
    if (![r isKindOfClass:[NSDictionary class]] || ![[r objectForKey:@"access_token"] length]) return NO;
    NSMutableDictionary *st = SimklState();
    [st setObject:[r objectForKey:@"access_token"] forKey:@"access"];
    if ([[r objectForKey:@"refresh_token"] length]) [st setObject:[r objectForKey:@"refresh_token"] forKey:@"refresh"];
    double life = [[r objectForKey:@"expires_in"] doubleValue];
    [st setObject:[NSNumber numberWithDouble:[[NSDate date] timeIntervalSince1970] + (life > 0 ? life : 604800)]
           forKey:@"expiresAt"];
    SimklSaveState();
    return YES;
}

// A refused refresh token means the grant is gone (revoked, or unused for 180
// days): forget it, so the next launch asks for a new code.
static BOOL SimklRefresh(void) {
    NSString *refresh = [SimklState() objectForKey:@"refresh"];
    if (![refresh length]) return NO;
    NSInteger status = 0;
    id r = SimklToken([NSDictionary dictionaryWithObjectsAndKeys:@"refresh_token", @"grant_type",
                       SimklClientID(), @"client_id", refresh, @"refresh_token", nil], &status);
    if (status == 200 && SimklStoreToken(r)) return YES;
    if (status == 400 || status == 401) {
        [SimklState() removeObjectForKey:@"access"];
        [SimklState() removeObjectForKey:@"refresh"];
        SimklSaveState();
    }
    return NO;
}

static NSString *SimklAccessToken(void) {
    NSMutableDictionary *st = SimklState();
    if (![[st objectForKey:@"access"] length]) return nil;
    if ([[NSDate date] timeIntervalSince1970] > [[st objectForKey:@"expiresAt"] doubleValue] - 24 * 3600) SimklRefresh();
    return [st objectForKey:@"access"];
}

// An authenticated API call with a JSON body (or none). A 401 refreshes the
// token once and retries.
static id SimklAPI(NSString *method, NSString *path, id json, NSInteger *statusOut) {
    NSString *token = SimklAccessToken();
    if (!token) {
        if (statusOut) *statusOut = 0;
        return nil;
    }
    NSData *body = json ? [NSJSONSerialization dataWithJSONObject:json options:0 error:NULL] : nil;
    // Simkl allows one write a second; going over blocks the token for a while.
    static NSTimeInterval lastPost = 0;
    if ([method isEqualToString:@"POST"]) {
        NSTimeInterval wait = lastPost + 1.1 - [[NSDate date] timeIntervalSince1970];
        if (wait > 0) usleep((useconds_t)(wait * 1e6));
        lastPost = [[NSDate date] timeIntervalSince1970];
    }
    NSInteger status = 0;
    id r = SimklSend(method, path, YES, body, @"application/json", token, &status);
    if (status == 401 && SimklRefresh()) {
        r = SimklSend(method, path, YES, body, @"application/json", SimklAccessToken(), &status);
    }
    if (statusOut) *statusOut = status;
    return r;
}

#pragma mark Simkl sign-in

static volatile BOOL gSimklCancel = NO;
static BOOL gSimklSigningIn = NO;
static UIAlertView *gSimklAlert = nil;

@interface IMDBSimklAlert : NSObject <UIAlertViewDelegate>
@end

@implementation IMDBSimklAlert
- (void)alertView:(UIAlertView *)alertView clickedButtonAtIndex:(NSInteger)index {
    if (alertView == gSimklAlert) gSimklCancel = YES;
}
@end

// Replaces whatever Simkl alert is up. `waiting` gives it a Cancel button that
// stops the sign-in; otherwise it is a plain OK message.
static void SimklAlert(NSString *title, NSString *message, BOOL waiting) {
    NSString *t = [[title copy] autorelease], *m = [[message copy] autorelease];
    dispatch_async(dispatch_get_main_queue(), ^{
        static IMDBSimklAlert *delegate = nil;
        if (!delegate) delegate = [[IMDBSimklAlert alloc] init];
        if (gSimklAlert) {
            UIAlertView *old = gSimklAlert;
            gSimklAlert = nil;
            [old dismissWithClickedButtonIndex:[old cancelButtonIndex] animated:NO];
            [old release];
        }
        if (!t) return;
        UIAlertView *a = [[UIAlertView alloc] initWithTitle:t message:m
                                                   delegate:(waiting ? delegate : nil)
                                          cancelButtonTitle:(waiting ? @"Cancel" : @"OK")
                                          otherButtonTitles:nil];
        if (waiting) gSimklAlert = a;
        [a show];
        if (!waiting) [a release];
    });
}

static void SimklSync(void);

// The device flow, start to finish, on SimklQueue: ask for a code, show it,
// poll at Simkl's interval until it is entered, Cancel is tapped, or it
// expires (15 minutes).
static void SimklSignIn(void) {
    if (gSimklSigningIn || !SimklOn() || [[SimklState() objectForKey:@"refresh"] length]) return;
    gSimklSigningIn = YES;
    gSimklCancel = NO;
    NSString *cid = SimklClientID();
    NSInteger status = 0;
    id r = SimklSend(@"POST", @"/oauth2/device", NO,
                     FormBody([NSDictionary dictionaryWithObjectsAndKeys:cid, @"client_id",
                               @"media:read media:write", @"scope", nil]),
                     @"application/x-www-form-urlencoded", nil, &status);
    NSString *device = [r isKindOfClass:[NSDictionary class]] ? [r objectForKey:@"device_code"] : nil;
    NSString *code = [r isKindOfClass:[NSDictionary class]] ? [r objectForKey:@"user_code"] : nil;
    if (![device length] || ![code length]) {
        NSString *why = status == 0 ? @"Simkl could not be reached. Relaunch IMDb to try again."
                      : (status == 401 ? @"Simkl did not accept the Client ID. Check it in Settings > IMDb Revival."
                                       : [NSString stringWithFormat:@"Simkl answered %ld. Relaunch IMDb to try again.", (long)status]);
        SimklAlert(@"Simkl sign-in failed", why, NO);
        gSimklSigningIn = NO;
        return;
    }
    NSTimeInterval interval = MAX(5.0, [[r objectForKey:@"interval"] doubleValue]);
    NSTimeInterval deadline = [[NSDate date] timeIntervalSince1970] +
                              MAX(60.0, [[r objectForKey:@"expires_in"] doubleValue]);
    SimklAlert(@"Connect Simkl",
               [NSString stringWithFormat:@"On your phone or computer, go to simkl.com/pin and enter this code:\n\n%@\n\nThis window closes by itself once you approve.", code],
               YES);
    BOOL done = NO;
    while (!gSimklCancel && [[NSDate date] timeIntervalSince1970] < deadline) {
        for (int i = 0; i < (int)interval && !gSimklCancel; i++) sleep(1);
        if (gSimklCancel) break;
        r = SimklToken([NSDictionary dictionaryWithObjectsAndKeys:
                        @"urn:ietf:params:oauth:grant-type:device_code", @"grant_type",
                        cid, @"client_id", device, @"device_code", nil], &status);
        if (status == 200 && SimklStoreToken(r)) { done = YES; break; }
        NSString *e = [r isKindOfClass:[NSDictionary class]] ? [r objectForKey:@"error"] : nil;
        if ([e isEqual:@"slow_down"]) interval += 5;
        else if (status != 0 && ![e isEqual:@"authorization_pending"]) break;
    }
    gSimklSigningIn = NO;
    if (done) {
        BOOL canWrite = [[r objectForKey:@"scope"] rangeOfString:@"media:write"].location != NSNotFound;
        SimklAlert(@"Connected to Simkl",
                   canWrite ? @"Your ratings sync both ways each time IMDb opens."
                            : @"Simkl gave read-only access: your Simkl ratings come in, but ratings made here are not sent.",
                   NO);
        SimklSync();
    } else if (gSimklCancel) {
        SimklAlert(nil, nil, NO);
    } else {
        SimklAlert(@"Simkl sign-in stopped", @"The code expired or was refused. Relaunch IMDb to get a new one.", NO);
    }
}

#pragma mark Simkl ratings

// Store tconst -> Simkl ids: real IMDb ids as imdb, synthetic TMDB ones as
// tmdb. nil for episodes and anything else Simkl cannot rate.
static NSDictionary *SimklIds(NSString *tconst) {
    NSString *tmdb = TmdbIdFromSynthetic(tconst, @"tt99");
    if (!tmdb) tmdb = TmdbIdFromSynthetic(tconst, @"tt98");
    if (tmdb) return [NSDictionary dictionaryWithObject:tmdb forKey:@"tmdb"];
    if ([tconst hasPrefix:@"tt97"] || ![tconst hasPrefix:@"tt"]) return nil;
    return [NSDictionary dictionaryWithObject:tconst forKey:@"imdb"];
}

// "movies" or "shows" for a store type ("feature", "movie", "tv_series",
// "series", "TV Mini-Series"...); nil for an episode.
static NSString *SimklBucket(NSString *tconst, NSString *type) {
    if ([tconst hasPrefix:@"tt97"]) return nil;
    if (TmdbIdFromSynthetic(tconst, @"tt98")) return @"shows";
    if (TmdbIdFromSynthetic(tconst, @"tt99")) return @"movies";
    NSString *t = [type isKindOfClass:[NSString class]] ? [type lowercaseString] : @"";
    if ([t rangeOfString:@"episode"].location != NSNotFound) return nil;
    if ([t rangeOfString:@"series"].location != NSNotFound || [t rangeOfString:@"mini"].location != NSNotFound)
        return @"shows";
    return @"movies";
}

// Sends what waits in `push`: new ratings, then removals. Each succeeds or
// stays queued for the next launch.
static void SimklPush(void) {
    NSMutableDictionary *st = SimklState();
    NSMutableDictionary *push = [NSMutableDictionary dictionaryWithDictionary:
                                 ([st objectForKey:@"push"] ? [st objectForKey:@"push"] : [NSDictionary dictionary])];
    if (![push count]) return;
    NSMutableDictionary *add = [NSMutableDictionary dictionary], *remove = [NSMutableDictionary dictionary];
    NSMutableArray *addKeys = [NSMutableArray array], *removeKeys = [NSMutableArray array];
    for (NSString *tconst in [push allKeys]) {
        NSDictionary *p = [push objectForKey:tconst];
        NSDictionary *ids = SimklIds(tconst);
        NSString *bucket = [p objectForKey:@"bucket"];
        if (!ids || ![bucket length]) { [push removeObjectForKey:tconst]; continue; }
        NSInteger rating = [[p objectForKey:@"rating"] integerValue];
        NSMutableDictionary *into = rating > 0 ? add : remove;
        NSMutableArray *list = [into objectForKey:bucket];
        if (!list) { list = [NSMutableArray array]; [into setObject:list forKey:bucket]; }
        NSMutableDictionary *item = [NSMutableDictionary dictionaryWithObject:ids forKey:@"ids"];
        if (rating > 0) [item setObject:[NSNumber numberWithInteger:rating] forKey:@"rating"];
        [list addObject:item];
        [(rating > 0 ? addKeys : removeKeys) addObject:tconst];
    }
    NSInteger status = 0;
    if ([add count]) {
        SimklAPI(@"POST", @"/sync/ratings", add, &status);
        if (status == 201 || status == 200) [push removeObjectsForKeys:addKeys];
    }
    if ([remove count]) {
        SimklAPI(@"POST", @"/sync/ratings/remove", remove, &status);
        if (status == 201 || status == 200) [push removeObjectsForKeys:removeKeys];
    }
    [st setObject:push forKey:@"push"];
    SimklSaveState();
}

// "2024-05-01T12:34:56Z" / "...56.000Z" (UTC) -> the store's local format.
static NSString *SimklLocalDate(id iso) {
    if (![iso isKindOfClass:[NSString class]] || [iso length] < 19) return nil;
    NSDateFormatter *fmt = [[[NSDateFormatter alloc] init] autorelease];
    [fmt setLocale:[[[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"] autorelease]];
    [fmt setTimeZone:[NSTimeZone timeZoneWithName:@"UTC"]];
    [fmt setDateFormat:@"yyyy-MM-dd'T'HH:mm:ss"];
    NSDate *d = [fmt dateFromString:[iso substringToIndex:19]];
    return d ? [RatingDateFormatter() stringFromDate:d] : nil;
}

static NSString *SimklString(id v) {
    if ([v isKindOfClass:[NSString class]]) return [v length] ? v : nil;
    if ([v isKindOfClass:[NSNumber class]]) return [v stringValue];
    return nil;
}

// A store entry from what Simkl sends with every list item (title, year,
// poster), so an import needs no lookup per title; the title page fills in
// the rest when it is opened. The poster goes through the /images/simkl/ relay.
static NSMutableDictionary *SimklMediaEntry(id m, BOOL movie, NSString *tconst) {
    NSMutableDictionary *e = [NSMutableDictionary dictionary];
    [e setObject:tconst forKey:@"tconst"];
    if (![m isKindOfClass:[NSDictionary class]]) m = nil;
    if (SimklString([m objectForKey:@"title"])) [e setObject:SimklString([m objectForKey:@"title"]) forKey:@"title"];
    if (SimklString([m objectForKey:@"year"])) [e setObject:SimklString([m objectForKey:@"year"]) forKey:@"year"];
    [e setObject:(movie ? @"feature" : @"tv_series") forKey:@"type"];
    NSString *poster = SimklString([m objectForKey:@"poster"]);
    if ([poster length]) {
        [e setObject:[NSDictionary dictionaryWithObjectsAndKeys:
                      [NSString stringWithFormat:@"http://ia.media-imdb.com/images/simkl/%@.jpg", poster], @"url",
                      [NSNumber numberWithInt:340], @"width", [NSNumber numberWithInt:500], @"height", nil]
              forKey:@"image"];
    }
    return e;
}

// The app keeps its own copies of answers in Library/Caches/URLCache (one file
// per request, reused until the body's `exp`), and a title page there has your
// rating baked in. Removing the copies that mention a changed title makes its
// next page ask again. Titles first seen in this import have no copies, so
// only changed and removed ratings are worth the scan.
static void ForgetCachedPages(NSSet *tconsts) {
    NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches/URLCache"];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSUInteger removed = 0;
    for (NSString *f in [fm contentsOfDirectoryAtPath:dir error:NULL]) {
        NSString *path = [dir stringByAppendingPathComponent:f];
        NSData *d = [NSData dataWithContentsOfFile:path];
        if (![d length]) continue;
        for (NSString *t in tconsts) {
            if ([d rangeOfData:[t dataUsingEncoding:NSUTF8StringEncoding] options:0
                         range:NSMakeRange(0, [d length])].location != NSNotFound) {
                if ([fm removeItemAtPath:path error:NULL]) removed++;
                break;
            }
        }
    }
    ProbeEmit([NSDictionary dictionaryWithObjectsAndKeys:@"forget-pages", @"event", ProbeISO8601(), @"ts",
               [NSNumber numberWithUnsignedInteger:[tconsts count]], @"titles",
               [NSNumber numberWithUnsignedInteger:removed], @"removed", nil]);
}

// Pulls every Simkl rating when /sync/activities says ratings changed, and
// mirrors them into the store. A newer rating made in the app wins. A title
// rated on Simkl and new to the store is built from Simkl's own title, year
// and poster (SimklMediaEntry), so a whole library arrives in one launch.
// Ratings removed on Simkl leave the store.
static void SimklPull(NSDictionary *act) {
    NSInteger status = 0;
    NSMutableArray *stamps = [NSMutableArray array];
    for (NSString *k in [NSArray arrayWithObjects:@"movies", @"tv_shows", @"anime", nil]) {
        id b = [act objectForKey:k];
        id v = [b isKindOfClass:[NSDictionary class]] ? [b objectForKey:@"rated_at"] : nil;
        [stamps addObject:([v isKindOfClass:[NSString class]] ? v : @"-")];
    }
    NSString *ratedAt = [stamps componentsJoinedByString:@"|"];
    NSMutableDictionary *st = SimklState();
    if ([ratedAt isEqualToString:[st objectForKey:@"ratedAt"]]) return;

    id all = SimklAPI(@"GET", @"/sync/ratings", nil, &status);
    if (status != 200 || ![all isKindOfClass:[NSDictionary class]]) return;
    // Every rated title, newest rating first, so a fresh change on Simkl lands
    // this launch even while an import of older ratings is still under way.
    NSMutableArray *rated = [NSMutableArray array];
    for (NSString *bucket in [NSArray arrayWithObjects:@"movies", @"shows", @"anime", nil]) {
        id items = [all objectForKey:bucket];
        if (![items isKindOfClass:[NSArray class]]) continue;
        for (id item in items) {
            if (![item isKindOfClass:[NSDictionary class]]) continue;
            NSInteger rating = [[item objectForKey:@"user_rating"] isKindOfClass:[NSNumber class]]
                               ? [[item objectForKey:@"user_rating"] integerValue] : 0;
            if (rating < 1 || rating > 10) continue;
            NSString *when = [[item objectForKey:@"user_rated_at"] isKindOfClass:[NSString class]]
                             ? [item objectForKey:@"user_rated_at"] : @"";
            [rated addObject:[NSDictionary dictionaryWithObjectsAndKeys:item, @"item", bucket, @"bucket", when, @"when", nil]];
        }
    }
    [rated sortUsingComparator:^NSComparisonResult(NSDictionary *x, NSDictionary *y) {
        return [[y objectForKey:@"when"] compare:[x objectForKey:@"when"]];
    }];

    // Two passes. The first is local work only: changed ratings of titles the
    // store already has, and removals. The second looks up titles new to the
    // store, which takes a while, so it never holds up the first.
    NSMutableSet *seen = [NSMutableSet set];
    NSDictionary *pending = [st objectForKey:@"push"];
    NSMutableArray *fresh = [NSMutableArray array];
    NSMutableSet *changed = [NSMutableSet set];
    NSUInteger imported = 0;
    for (NSDictionary *r in rated) {
        NSDictionary *item = [r objectForKey:@"item"];
        NSString *bucket = [r objectForKey:@"bucket"];
        BOOL movie = [bucket isEqualToString:@"movies"];
        NSInteger rating = [[item objectForKey:@"user_rating"] integerValue];
        id m = [item objectForKey:(movie ? @"movie" : @"show")];
        id ids = [m isKindOfClass:[NSDictionary class]] ? [m objectForKey:@"ids"] : nil;
        if (![ids isKindOfClass:[NSDictionary class]]) continue;
        NSString *imdb = SimklString([ids objectForKey:@"imdb"]);
        // Anime's TMDB id can be a film or a series, so anime needs IMDb.
        NSString *tmdb = [bucket isEqualToString:@"anime"] ? nil : SimklString([ids objectForKey:@"tmdb"]);
        NSString *tconst = [imdb hasPrefix:@"tt"] ? imdb
                         : (tmdb ? SyntheticTconst(movie ? @"movie" : @"tv", tmdb) : nil);
        if (![tconst length]) continue;
        [seen addObject:tconst];
        if ([pending objectForKey:tconst]) continue;   // an unsent change made here is newer
        NSString *date = SimklLocalDate([item objectForKey:@"user_rated_at"]);
        NSDictionary *have = RatingEntry(tconst);
        if (!have) {
            NSMutableDictionary *f = [NSMutableDictionary dictionaryWithObjectsAndKeys:
                                      tconst, @"tconst", m, @"media", [NSNumber numberWithBool:movie], @"movie",
                                      [NSNumber numberWithInteger:rating], @"rating", nil];
            if (tmdb) [f setObject:tmdb forKey:@"tmdb"];
            if (date) [f setObject:date forKey:@"date"];
            [fresh addObject:f];
            continue;
        }
        if ([[have objectForKey:@"user_rating"] integerValue] == rating) continue;
        if (![[have objectForKey:@"source"] isEqualToString:@"simkl"] &&
            [[have objectForKey:@"rating_date"] compare:(date ? date : @"")] == NSOrderedDescending) continue;
        NSMutableDictionary *e = [NSMutableDictionary dictionaryWithDictionary:have];
        [e setObject:[NSNumber numberWithInteger:rating] forKey:@"user_rating"];
        if (date) [e setObject:date forKey:@"rating_date"];
        [e setObject:@"simkl" forKey:@"source"];
        SetRatingEntry(tconst, e);
        [changed addObject:tconst];
        imported++;
    }
    NSUInteger dropped = 0;
    for (NSDictionary *e in AllRatingEntries()) {
        if ([[e objectForKey:@"source"] isEqualToString:@"simkl"] && ![seen containsObject:[e objectForKey:@"tconst"]]) {
            SetRatingEntry([e objectForKey:@"tconst"], nil);
            [changed addObject:[e objectForKey:@"tconst"]];
            dropped++;
        }
    }

    BOOL complete = YES;
    for (NSDictionary *f in fresh) {
        NSString *tconst = [f objectForKey:@"tconst"];
        NSMutableDictionary *e = SimklMediaEntry([f objectForKey:@"media"], [[f objectForKey:@"movie"] boolValue], tconst);
        [e setObject:tconst forKey:@"tconst"];
        [e setObject:[f objectForKey:@"rating"] forKey:@"user_rating"];
        if ([f objectForKey:@"date"]) [e setObject:[f objectForKey:@"date"] forKey:@"rating_date"];
        [e setObject:@"simkl" forKey:@"source"];
        // The user may have rated or unrated it here while this ran.
        if (!RatingEntry(tconst)) SetRatingEntry(tconst, e);
        imported++;
    }
    if ([changed count]) ForgetCachedPages(changed);
    if (complete) {
        [st setObject:ratedAt forKey:@"ratedAt"];
        SimklSaveState();
    }
    ProbeEmit([NSDictionary dictionaryWithObjectsAndKeys:@"simkl-pull", @"event", ProbeISO8601(), @"ts",
               [NSNumber numberWithUnsignedInteger:[seen count]], @"rated",
               [NSNumber numberWithUnsignedInteger:imported], @"imported",
               [NSNumber numberWithUnsignedInteger:dropped], @"dropped",
               [NSNumber numberWithBool:complete], @"complete", nil]);
}

// First sync after connecting: ratings made in the app before then go up
// once. Imports (Letterboxd, Simkl) are never sent.
static void SimklQueueLocalRatings(void) {
    NSMutableDictionary *st = SimklState();
    if ([[st objectForKey:@"seeded"] boolValue]) return;
    NSMutableDictionary *push = [NSMutableDictionary dictionaryWithDictionary:
                                 ([st objectForKey:@"push"] ? [st objectForKey:@"push"] : [NSDictionary dictionary])];
    for (NSDictionary *e in AllRatingEntries()) {
        NSString *tconst = [e objectForKey:@"tconst"];
        if ([e objectForKey:@"source"] || ![tconst length] || [push objectForKey:tconst]) continue;
        NSString *bucket = SimklBucket(tconst, [e objectForKey:@"type"]);
        if (!bucket || !SimklIds(tconst)) continue;
        [push setObject:[NSDictionary dictionaryWithObjectsAndKeys:bucket, @"bucket",
                         [e objectForKey:@"user_rating"], @"rating", nil] forKey:tconst];
    }
    [st setObject:push forKey:@"push"];
    [st setObject:[NSNumber numberWithBool:YES] forKey:@"seeded"];
    SimklSaveState();
}

#pragma mark Simkl watchlist (Plan to Watch)

// Store tconst -> Simkl Plan to Watch entry, for films, shows and anime; nil
// when Simkl could not be read. Anime needs an IMDb id (its TMDB id can be a
// film or a series).
static NSDictionary *SimklPlanToWatch(void) {
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    for (NSString *bucket in [NSArray arrayWithObjects:@"movies", @"shows", @"anime", nil]) {
        NSInteger status = 0;
        id r = SimklAPI(@"GET", [NSString stringWithFormat:@"/sync/all-items/%@/plantowatch", bucket], nil, &status);
        if (status != 200) return nil;
        id items = [r isKindOfClass:[NSDictionary class]] ? [r objectForKey:bucket] : nil;
        if (![items isKindOfClass:[NSArray class]]) continue;
        BOOL movie = [bucket isEqualToString:@"movies"];
        for (id item in items) {
            if (![item isKindOfClass:[NSDictionary class]]) continue;
            id m = [item objectForKey:(movie ? @"movie" : @"show")];
            id ids = [m isKindOfClass:[NSDictionary class]] ? [m objectForKey:@"ids"] : nil;
            if (![ids isKindOfClass:[NSDictionary class]]) continue;
            NSString *imdb = SimklString([ids objectForKey:@"imdb"]);
            NSString *tmdb = [bucket isEqualToString:@"anime"] ? nil : SimklString([ids objectForKey:@"tmdb"]);
            NSString *tconst = [imdb hasPrefix:@"tt"] ? imdb
                             : (tmdb ? SyntheticTconst(movie ? @"movie" : @"tv", tmdb) : nil);
            if (![tconst length]) continue;
            NSMutableDictionary *e = [NSMutableDictionary dictionaryWithObjectsAndKeys:
                                      m, @"media", [NSNumber numberWithBool:movie], @"movie", nil];
            if (tmdb) [e setObject:tmdb forKey:@"tmdb"];
            if ([[item objectForKey:@"added_to_watchlist_at"] isKindOfClass:[NSString class]])
                [e setObject:[item objectForKey:@"added_to_watchlist_at"] forKey:@"added"];
            [out setObject:e forKey:tconst];
        }
    }
    return out;
}

static NSTimeInterval SimklEpoch(id iso) {
    if (![iso isKindOfClass:[NSString class]] || [iso length] < 19) return 0;
    NSDateFormatter *fmt = [[[NSDateFormatter alloc] init] autorelease];
    [fmt setLocale:[[[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"] autorelease]];
    [fmt setTimeZone:[NSTimeZone timeZoneWithName:@"UTC"]];
    [fmt setDateFormat:@"yyyy-MM-dd'T'HH:mm:ss"];
    NSDate *d = [fmt dateFromString:[iso substringToIndex:19]];
    return d ? [d timeIntervalSince1970] : 0;
}

// Tells the app's watchlist to ask again now rather than at its next poll
// (every 5 minutes).
static void RefreshAppWatchlist(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        Class c = objc_getClass("IMWatchlistManager");
        id m = [c respondsToSelector:@selector(sharedManager)] ? [c performSelector:@selector(sharedManager)] : nil;
        if ([m respondsToSelector:@selector(updateWatchlist)]) [m performSelector:@selector(updateWatchlist)];
    });
}

// Sends what waits in `wlPush` ({ tconst: { bucket, add } }). Adding files
// the title under Plan to Watch. Removing goes through /sync/history/remove,
// which drops a title from the whole Simkl library, so it is sent only for
// titles Simkl still lists as Plan to Watch: a title watched or rated since
// keeps its history.
static void SimklWatchlistPush(void) {
    NSMutableDictionary *st = SimklState();
    NSMutableDictionary *push = [NSMutableDictionary dictionaryWithDictionary:
                                 ([st objectForKey:@"wlPush"] ? [st objectForKey:@"wlPush"] : [NSDictionary dictionary])];
    if (![push count]) return;
    NSMutableDictionary *add = [NSMutableDictionary dictionary], *remove = [NSMutableDictionary dictionary];
    NSMutableArray *addKeys = [NSMutableArray array], *removeKeys = [NSMutableArray array];
    NSDictionary *ptw = nil;
    for (NSString *tconst in [push allKeys]) {
        NSDictionary *p = [push objectForKey:tconst];
        NSDictionary *ids = SimklIds(tconst);
        NSString *bucket = [p objectForKey:@"bucket"];
        if (!ids || ![bucket length]) { [push removeObjectForKey:tconst]; continue; }
        BOOL isAdd = [[p objectForKey:@"add"] boolValue];
        if (!isAdd) {
            if (!ptw) ptw = SimklPlanToWatch();
            if (!ptw) continue;   // try again next time
            if (![ptw objectForKey:tconst]) { [push removeObjectForKey:tconst]; continue; }
        }
        NSMutableDictionary *into = isAdd ? add : remove;
        NSMutableArray *list = [into objectForKey:bucket];
        if (!list) { list = [NSMutableArray array]; [into setObject:list forKey:bucket]; }
        NSMutableDictionary *item = [NSMutableDictionary dictionaryWithObject:ids forKey:@"ids"];
        if (isAdd) [item setObject:@"plantowatch" forKey:@"to"];
        [list addObject:item];
        [(isAdd ? addKeys : removeKeys) addObject:tconst];
    }
    NSInteger status = 0;
    if ([add count]) {
        SimklAPI(@"POST", @"/sync/add-to-list", add, &status);
        if (status == 201 || status == 200) {
            [push removeObjectsForKeys:addKeys];
            for (NSString *t in addKeys) {
                NSDictionary *e = WatchlistEntry(t);
                if (!e || [[e objectForKey:@"source"] isEqualToString:@"simkl"]) continue;
                NSMutableDictionary *m = [NSMutableDictionary dictionaryWithDictionary:e];
                [m setObject:@"simkl" forKey:@"source"];
                SetWatchlistEntry(t, m);
            }
        }
    }
    if ([remove count]) {
        SimklAPI(@"POST", @"/sync/history/remove", remove, &status);
        if (status == 201 || status == 200) [push removeObjectsForKeys:removeKeys];
    }
    [st setObject:push forKey:@"wlPush"];
    SimklSaveState();
}

// Mirrors Simkl's Plan to Watch into the watchlist when /sync/activities says
// a list changed. Titles new to the device are built from Simkl's data
// (SimklMediaEntry); titles gone from Plan to Watch on Simkl (removed,
// watched) leave the watchlist. Titles added here before connecting go up once.
static void SimklWatchlistPull(NSDictionary *act) {
    NSMutableDictionary *st = SimklState();
    if (![[st objectForKey:@"wlSeeded"] boolValue]) {
        NSMutableDictionary *push = [NSMutableDictionary dictionaryWithDictionary:
                                     ([st objectForKey:@"wlPush"] ? [st objectForKey:@"wlPush"] : [NSDictionary dictionary])];
        for (NSDictionary *e in AllWatchlistEntries()) {
            NSString *t = [e objectForKey:@"tconst"];
            NSString *bucket = SimklBucket(t, [e objectForKey:@"type"]);
            if (![[e objectForKey:@"source"] isEqualToString:@"app"] || !bucket || !SimklIds(t) || [push objectForKey:t]) continue;
            [push setObject:[NSDictionary dictionaryWithObjectsAndKeys:bucket, @"bucket",
                             [NSNumber numberWithBool:YES], @"add", nil] forKey:t];
        }
        [st setObject:push forKey:@"wlPush"];
        [st setObject:[NSNumber numberWithBool:YES] forKey:@"wlSeeded"];
        SimklSaveState();
        SimklWatchlistPush();
    }

    NSMutableArray *stamps = [NSMutableArray array];
    for (NSString *k in [NSArray arrayWithObjects:@"movies", @"tv_shows", @"anime", nil]) {
        id b = [act objectForKey:k];
        id v = [b isKindOfClass:[NSDictionary class]] ? [b objectForKey:@"all"] : nil;
        [stamps addObject:([v isKindOfClass:[NSString class]] ? v : @"-")];
    }
    NSString *key = [stamps componentsJoinedByString:@"|"];
    if ([key isEqualToString:[st objectForKey:@"wlKey"]]) return;

    NSDictionary *ptw = SimklPlanToWatch();
    if (!ptw) return;
    NSDictionary *pending = [st objectForKey:@"wlPush"];
    NSUInteger changed = 0;
    for (NSDictionary *e in AllWatchlistEntries()) {
        NSString *t = [e objectForKey:@"tconst"];
        if ([[e objectForKey:@"source"] isEqualToString:@"simkl"] && ![ptw objectForKey:t] && ![pending objectForKey:t]) {
            SetWatchlistEntry(t, nil);
            changed++;
        }
    }
    NSMutableArray *fresh = [NSMutableArray array];
    for (NSString *t in ptw) {
        if ([pending objectForKey:t]) continue;
        NSDictionary *have = WatchlistEntry(t);
        if (have) {
            if (![[have objectForKey:@"source"] isEqualToString:@"simkl"]) {
                NSMutableDictionary *m = [NSMutableDictionary dictionaryWithDictionary:have];
                [m setObject:@"simkl" forKey:@"source"];
                SetWatchlistEntry(t, m);
            }
            continue;
        }
        [fresh addObject:t];
    }
    [fresh sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        NSString *x = [[ptw objectForKey:a] objectForKey:@"added"], *y = [[ptw objectForKey:b] objectForKey:@"added"];
        return [(y ? y : @"") compare:(x ? x : @"")];
    }];
    if ([fresh count] && changed) RefreshAppWatchlist();   // removals show before the slow part

    BOOL complete = YES;
    for (NSString *t in fresh) {
        NSDictionary *p = [ptw objectForKey:t];
        NSDictionary *rated = RatingEntry(t);
        NSMutableDictionary *e = rated ? [NSMutableDictionary dictionaryWithDictionary:rated]
                                       : SimklMediaEntry([p objectForKey:@"media"], [[p objectForKey:@"movie"] boolValue], t);
        [e removeObjectsForKeys:[NSArray arrayWithObjects:@"user_rating", @"rating_date", nil]];
        [e setObject:t forKey:@"tconst"];
        NSTimeInterval added = SimklEpoch([p objectForKey:@"added"]);
        [e setObject:[NSNumber numberWithDouble:(added > 0 ? added : [[NSDate date] timeIntervalSince1970])] forKey:@"added"];
        [e setObject:@"simkl" forKey:@"source"];
        if (!WatchlistEntry(t)) SetWatchlistEntry(t, e);
        changed++;
    }
    if (changed) RefreshAppWatchlist();
    if (complete) {
        [st setObject:key forKey:@"wlKey"];
        SimklSaveState();
    }
    ProbeEmit([NSDictionary dictionaryWithObjectsAndKeys:@"simkl-watchlist", @"event", ProbeISO8601(), @"ts",
               [NSNumber numberWithUnsignedInteger:[ptw count]], @"plantowatch",
               [NSNumber numberWithUnsignedInteger:changed], @"changed",
               [NSNumber numberWithBool:complete], @"complete", nil]);
}

#pragma mark Simkl history (Your Check-Ins)

static NSString *SimklISONow(void) {
    NSDateFormatter *f = [[[NSDateFormatter alloc] init] autorelease];
    [f setLocale:[[[NSLocale alloc] initWithLocaleIdentifier:@"en_US_POSIX"] autorelease]];
    [f setTimeZone:[NSTimeZone timeZoneWithName:@"UTC"]];
    [f setDateFormat:@"yyyy-MM-dd'T'HH:mm:ss'Z'"];
    return [f stringFromDate:[NSDate date]];
}

// Sends what waits in `hPush`: an array of { bucket, item } for
// /sync/history ("movies" items {ids, watched_at}; "shows" items {ids,
// seasons:[{number, episodes:[{number, watched_at}]}]}).
static void SimklHistoryPush(void) {
    NSMutableDictionary *st = SimklState();
    NSArray *push = [st objectForKey:@"hPush"];
    if (![push count]) return;
    NSMutableDictionary *body = [NSMutableDictionary dictionary];
    for (NSDictionary *p in push) {
        NSString *bucket = [p objectForKey:@"bucket"];
        NSMutableArray *list = [body objectForKey:bucket];
        if (!list) { list = [NSMutableArray array]; [body setObject:list forKey:bucket]; }
        [list addObject:[p objectForKey:@"item"]];
    }
    NSInteger status = 0;
    SimklAPI(@"POST", @"/sync/history", body, &status);
    if (status == 201 || status == 200) {
        [st removeObjectForKey:@"hPush"];
        [st removeObjectForKey:@"hKey"];   // pull the history again, now with these in it
        SimklSaveState();
    }
}

// Check In on a film or an episode: watched now. A whole series is not
// marked, since that would mark every episode.
static void SimklMarkWatched(NSString *tconst, NSString *type) {
    if (!SimklOn()) return;
    NSString *when = SimklISONow();
    NSDictionary *entry = nil;
    if ([tconst hasPrefix:@"tt97"]) {
        NSString *ref = nil;
        @synchronized([NSMutableDictionary class]) { ref = [[[EpisodeRefsLocked() objectForKey:tconst] retain] autorelease]; }
        NSArray *p = [ref componentsSeparatedByString:@"/"];   // tmdb tv id / season / episode
        if ([p count] != 3) return;
        NSDictionary *ep = [NSDictionary dictionaryWithObjectsAndKeys:
                            [NSNumber numberWithInteger:[[p objectAtIndex:2] integerValue]], @"number", when, @"watched_at", nil];
        NSDictionary *season = [NSDictionary dictionaryWithObjectsAndKeys:
                                [NSNumber numberWithInteger:[[p objectAtIndex:1] integerValue]], @"number",
                                [NSArray arrayWithObject:ep], @"episodes", nil];
        entry = [NSDictionary dictionaryWithObjectsAndKeys:@"shows", @"bucket",
                 [NSDictionary dictionaryWithObjectsAndKeys:
                  [NSDictionary dictionaryWithObject:[p objectAtIndex:0] forKey:@"tmdb"], @"ids",
                  [NSArray arrayWithObject:season], @"seasons", nil], @"item", nil];
    } else {
        if (![SimklBucket(tconst, type) isEqualToString:@"movies"] || !SimklIds(tconst)) return;
        entry = [NSDictionary dictionaryWithObjectsAndKeys:@"movies", @"bucket",
                 [NSDictionary dictionaryWithObjectsAndKeys:SimklIds(tconst), @"ids", when, @"watched_at", nil], @"item", nil];
    }
    dispatch_async(SimklQueue(), ^{
        NSMutableDictionary *st = SimklState();
        NSMutableArray *push = [NSMutableArray arrayWithArray:
                                ([st objectForKey:@"hPush"] ? [st objectForKey:@"hPush"] : [NSArray array])];
        [push addObject:entry];
        [st setObject:push forKey:@"hPush"];
        SimklSaveState();
        if (SimklAccessToken()) {
            @try { SimklHistoryPush(); SimklSync(); }
            @catch (NSException *e) { LogException(@"simkl", e); }
        }
    });
}

// "S06E04" -> "S6 E4"; nil otherwise.
static NSString *EpisodeLabel(id v) {
    if (![v isKindOfClass:[NSString class]]) return nil;
    NSScanner *sc = [NSScanner scannerWithString:v];
    NSInteger season = 0, episode = 0;
    if (![sc scanString:@"S" intoString:NULL] || ![sc scanInteger:&season] ||
        ![sc scanString:@"E" intoString:NULL] || ![sc scanInteger:&episode]) return nil;
    return [NSString stringWithFormat:@"S%ld E%ld", (long)season, (long)episode];
}

// Rebuilds Your Check-Ins from Simkl when /sync/activities moved: the 100
// most recently watched films, series (with the latest episode) and anime.
// Check-ins made here that Simkl does not have yet stay on top.
static void SimklHistoryPull(NSDictionary *act) {
    NSMutableDictionary *st = SimklState();
    NSMutableArray *stamps = [NSMutableArray array];
    for (NSString *k in [NSArray arrayWithObjects:@"movies", @"tv_shows", @"anime", nil]) {
        id b = [act objectForKey:k];
        id v = [b isKindOfClass:[NSDictionary class]] ? [b objectForKey:@"all"] : nil;
        [stamps addObject:([v isKindOfClass:[NSString class]] ? v : @"-")];
    }
    NSString *key = [stamps componentsJoinedByString:@"|"];
    if ([key isEqualToString:[st objectForKey:@"hKey"]] && ![[st objectForKey:@"hPush"] count]) return;

    NSMutableArray *watched = [NSMutableArray array];
    for (NSArray *q in [NSArray arrayWithObjects:
                        [NSArray arrayWithObjects:@"/sync/all-items/movies/completed", @"movies", nil],
                        [NSArray arrayWithObjects:@"/sync/all-items/shows", @"shows", nil],
                        [NSArray arrayWithObjects:@"/sync/all-items/anime", @"anime", nil], nil]) {
        NSInteger status = 0;
        id r = SimklAPI(@"GET", [q objectAtIndex:0], nil, &status);
        if (status != 200) return;
        NSString *bucket = [q objectAtIndex:1];
        id items = [r isKindOfClass:[NSDictionary class]] ? [r objectForKey:bucket] : nil;
        if (![items isKindOfClass:[NSArray class]]) continue;
        for (id item in items) {
            if (![item isKindOfClass:[NSDictionary class]]) continue;
            id when = [item objectForKey:@"last_watched_at"];
            if (![when isKindOfClass:[NSString class]]) continue;
            [watched addObject:[NSDictionary dictionaryWithObjectsAndKeys:item, @"item", bucket, @"bucket", when, @"when", nil]];
        }
    }
    [watched sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [[b objectForKey:@"when"] compare:[a objectForKey:@"when"]];
    }];

    NSMutableArray *out = [NSMutableArray array];
    NSMutableDictionary *known = [NSMutableDictionary dictionary];   // tconst -> earlier check-in entry
    for (NSDictionary *e in AllCheckins()) {
        if ([e objectForKey:@"tconst"] && ![known objectForKey:[e objectForKey:@"tconst"]])
            [known setObject:e forKey:[e objectForKey:@"tconst"]];
    }
    for (NSDictionary *w in watched) {
        if ([out count] >= 100) break;
        NSDictionary *item = [w objectForKey:@"item"];
        NSString *bucket = [w objectForKey:@"bucket"];
        BOOL movie = [bucket isEqualToString:@"movies"];
        id m = [item objectForKey:(movie ? @"movie" : @"show")];
        id ids = [m isKindOfClass:[NSDictionary class]] ? [m objectForKey:@"ids"] : nil;
        if (![ids isKindOfClass:[NSDictionary class]]) continue;
        NSString *imdb = SimklString([ids objectForKey:@"imdb"]);
        NSString *tmdb = [bucket isEqualToString:@"anime"] ? nil : SimklString([ids objectForKey:@"tmdb"]);
        NSString *tconst = [imdb hasPrefix:@"tt"] ? imdb
                         : (tmdb ? SyntheticTconst(movie ? @"movie" : @"tv", tmdb) : nil);
        if (![tconst length]) continue;
        NSDictionary *base = [known objectForKey:tconst];
        if (!base) base = RatingEntry(tconst);
        if (!base) base = WatchlistEntry(tconst);
        NSMutableDictionary *e = base ? [NSMutableDictionary dictionaryWithDictionary:base]
                                      : SimklMediaEntry(m, movie, tconst);
        [e removeObjectsForKeys:[NSArray arrayWithObjects:@"user_rating", @"rating_date", @"source", @"episode", nil]];
        [e setObject:tconst forKey:@"tconst"];
        NSString *ep = movie ? nil : EpisodeLabel([item objectForKey:@"last_watched"]);
        if (ep) [e setObject:ep forKey:@"episode"];
        [e setObject:[NSNumber numberWithDouble:SimklEpoch([w objectForKey:@"when"])] forKey:@"added"];
        [e setObject:@"simkl" forKey:@"source"];
        [out addObject:e];
    }
    // Check-ins made here and not sent yet.
    if ([[st objectForKey:@"hPush"] count]) {
        NSMutableArray *mine = [NSMutableArray array];
        for (NSDictionary *e in AllCheckins()) if ([[e objectForKey:@"source"] isEqualToString:@"app"]) [mine addObject:e];
        [out replaceObjectsInRange:NSMakeRange(0, 0) withObjectsFromArray:mine];
    }
    SetCheckins(out);
    [st setObject:key forKey:@"hKey"];
    SimklSaveState();
    ProbeEmit([NSDictionary dictionaryWithObjectsAndKeys:@"simkl-history", @"event", ProbeISO8601(), @"ts",
               [NSNumber numberWithUnsignedInteger:[watched count]], @"watched",
               [NSNumber numberWithUnsignedInteger:[out count]], @"kept", nil]);
}

static void SimklSync(void) {
    if (!SimklOn() || !SimklAccessToken()) return;
    @try {
        SimklQueueLocalRatings();
        SimklPush();
        SimklWatchlistPush();
        SimklHistoryPush();
        NSInteger status = 0;
        id act = SimklAPI(@"GET", @"/sync/activities", nil, &status);
        if (![act isKindOfClass:[NSDictionary class]]) return;
        BeginStoreBatch();
        @try {
            SimklPull(act);
            SimklHistoryPull(act);
            SimklWatchlistPull(act);
        }
        @finally { EndStoreBatch(); }
    }
    @catch (NSException *e) { LogException(@"simkl", e); }
}

// Called by the watchlist routes after the store changed.
static void SimklWatchlistChanged(NSString *tconst, NSString *type, BOOL add) {
    if (!SimklOn()) return;
    NSString *bucket = SimklBucket(tconst, type);
    if (!bucket || !SimklIds(tconst)) return;
    NSString *t = [[tconst copy] autorelease];
    dispatch_async(SimklQueue(), ^{
        NSMutableDictionary *st = SimklState();
        NSMutableDictionary *push = [NSMutableDictionary dictionaryWithDictionary:
                                     ([st objectForKey:@"wlPush"] ? [st objectForKey:@"wlPush"] : [NSDictionary dictionary])];
        [push setObject:[NSDictionary dictionaryWithObjectsAndKeys:bucket, @"bucket",
                         [NSNumber numberWithBool:add], @"add", nil] forKey:t];
        [st setObject:push forKey:@"wlPush"];
        SimklSaveState();
        if (SimklAccessToken()) {
            @try { SimklWatchlistPush(); }
            @catch (NSException *e) { LogException(@"simkl", e); }
        }
    });
}

// Called by the rating route after the store changed: queue the change and
// send it now if signed in. rating 0 = removed.
static void SimklRatingChanged(NSString *tconst, NSString *type, NSInteger rating) {
    if (!SimklOn()) return;
    NSString *bucket = SimklBucket(tconst, type);
    if (!bucket || !SimklIds(tconst)) return;
    NSString *t = [[tconst copy] autorelease];
    dispatch_async(SimklQueue(), ^{
        NSMutableDictionary *st = SimklState();
        NSMutableDictionary *push = [NSMutableDictionary dictionaryWithDictionary:
                                     ([st objectForKey:@"push"] ? [st objectForKey:@"push"] : [NSDictionary dictionary])];
        [push setObject:[NSDictionary dictionaryWithObjectsAndKeys:bucket, @"bucket",
                         [NSNumber numberWithInteger:rating], @"rating", nil] forKey:t];
        [st setObject:push forKey:@"push"];
        SimklSaveState();
        if (SimklAccessToken()) {
            @try { SimklPush(); }
            @catch (NSException *e) { LogException(@"simkl", e); }
        }
    });
}

// Launch, and the app's own Sign In: sync when connected, ask for a code when
// not. With Sync set to anything else, a leftover connection is revoked and
// its imported ratings leave the store.
static void SimklStart(BOOL fromSignIn) {
    dispatch_async(SimklQueue(), ^{
        @autoreleasepool {
            if (!SimklOn()) {
                if (fromSignIn || ![[NSFileManager defaultManager] fileExistsAtPath:SimklStatePath()]) return;
                NSString *token = [SimklState() objectForKey:@"refresh"];
                if ([token length]) {
                    SimklSend(@"POST", @"/oauth2/revoke", NO,
                              FormBody([NSDictionary dictionaryWithObjectsAndKeys:token, @"token",
                                        SimklClientID(), @"client_id", nil]),
                              @"application/x-www-form-urlencoded", nil, NULL);
                }
                for (NSDictionary *e in AllRatingEntries()) {
                    if ([[e objectForKey:@"source"] isEqualToString:@"simkl"]) SetRatingEntry([e objectForKey:@"tconst"], nil);
                }
                for (NSDictionary *e in AllWatchlistEntries()) {
                    if ([[e objectForKey:@"source"] isEqualToString:@"simkl"]) SetWatchlistEntry([e objectForKey:@"tconst"], nil);
                }
                NSMutableArray *mine = [NSMutableArray array];
                for (NSDictionary *e in AllCheckins()) if (![[e objectForKey:@"source"] isEqualToString:@"simkl"]) [mine addObject:e];
                SetCheckins(mine);
                [SimklState() removeAllObjects];
                [[NSFileManager defaultManager] removeItemAtPath:SimklStatePath() error:NULL];
                return;
            }
            if ([[SimklState() objectForKey:@"refresh"] length]) {
                if (!fromSignIn) SimklSync();
            } else {
                SimklSignIn();
            }
        }
    });
}

#pragma mark - Trakt (two-way ratings, watchlist and history)

// Settings > Sync: SyncService "trakt" plus the Client ID of an API app from
// trakt.tv (app.trakt.tv/settings/apps/api/new). Trakt's device flow needs no
// secret, so only the Client ID is required; the optional Client Secret and
// Redirect URI fields are there for an app that has them. Sign-in shows a code
// in an alert and the user enters it at the verification URL on any device.
// The access token lasts 7 days; the refresh token is single-use and is
// replaced by every refresh (Trakt sends a new one with the new access token).
// Ratings and the watchlist sync both ways each time IMDb opens; check-ins show
// the latest watched film or series (with its episode), like Simkl's.
//
// Everything here runs on TraktQueue, so the state needs no lock. The state
// file is in the app's Documents: { access, refresh, expiresAt, seeded,
// wlSeeded, push, wlPush, hPush, ratedAt, wlKey, hKey }.
static NSString * const kTraktAPI = @"https://api.trakt.tv";
static NSString * const kTraktAuth = @"https://auth.trakt.tv";
static NSString * const kTraktDefaultRedirect = @"urn:ietf:wg:oauth:2.0:oob";

static dispatch_queue_t TraktQueue(void) {
    static dispatch_queue_t q = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        q = dispatch_queue_create("com.imdbrevival.trakt", NULL);
        dispatch_set_target_queue(q, dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_BACKGROUND, 0));
    });
    return q;
}

static BOOL TraktOn(void) {
    return [[APIKey(@"SyncService") lowercaseString] isEqualToString:@"trakt"];
}

static NSString *TraktClientID(void) {
    return APIKey(@"TraktClientID");
}

static NSString *TraktClientSecret(void) {
    return APIKey(@"TraktClientSecret");
}

static NSString *TraktRedirectURI(void) {
    NSString *v = APIKey(@"TraktRedirectURI");
    return [v length] ? v : kTraktDefaultRedirect;
}

static NSString *TraktStatePath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:@"Documents/imdb-revival-trakt.plist"];
}

static NSMutableDictionary *TraktState(void) {
    static NSMutableDictionary *st = nil;
    if (!st) {
        NSDictionary *disk = [NSDictionary dictionaryWithContentsOfFile:TraktStatePath()];
        st = [[NSMutableDictionary alloc] initWithDictionary:(disk ? disk : [NSDictionary dictionary])];
    }
    return st;
}

static void TraktSaveState(void) {
    [TraktState() writeToFile:TraktStatePath() atomically:YES];
}

static NSData *TraktJSON(id obj) {
    return obj ? [NSJSONSerialization dataWithJSONObject:obj options:0 error:NULL] : nil;
}

// One call. API paths go to api.trakt.tv with the app's headers and the user's
// bearer token; OAuth paths go to auth.trakt.tv. The parsed JSON, or nil;
// *statusOut is 0 when there was no answer at all.
static id TraktSend(NSString *method, NSString *path, BOOL api, id json, NSString *bearer,
                    NSInteger *statusOut) {
    NSString *base = api ? kTraktAPI : kTraktAuth;
    NSString *url = [base stringByAppendingString:path];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    [req setTimeoutInterval:20.0];
    [req setHTTPMethod:method];
    [req setValue:@"imdbrevival/1.9.0" forHTTPHeaderField:@"User-Agent"];
    [req setValue:@"application/json" forHTTPHeaderField:@"Accept"];
    [req setValue:@"2" forHTTPHeaderField:@"trakt-api-version"];
    NSString *cid = TraktClientID();
    if ([cid length]) [req setValue:cid forHTTPHeaderField:@"trakt-api-key"];
    if ([bearer length]) [req setValue:[@"Bearer " stringByAppendingString:bearer] forHTTPHeaderField:@"Authorization"];
    NSData *body = TraktJSON(json);
    if (body) {
        [req setHTTPBody:body];
        [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    }
    NSInteger status = 0;
    NSString *err = nil;
    NSData *d = SendHTTPS(req, &status, NULL, &err);
    if (statusOut) *statusOut = status;
    id root = [d length] ? [NSJSONSerialization JSONObjectWithData:d options:0 error:NULL] : nil;
    if (status < 200 || status >= 300) {
        NSString *what = nil;
        if ([root isKindOfClass:[NSDictionary class]]) {
            what = [root objectForKey:@"error_description"];
            if (![what isKindOfClass:[NSString class]] || ![what length]) what = [root objectForKey:@"error"];
        }
        ProbeEmit([NSDictionary dictionaryWithObjectsAndKeys:@"trakt", @"event", ProbeISO8601(), @"ts",
                   [[path componentsSeparatedByString:@"?"] objectAtIndex:0], @"path",
                   [NSNumber numberWithInteger:status], @"status",
                   ([what isKindOfClass:[NSString class]] ? what : (err ? err : @"")), @"error", nil]);
    }
    return root;
}

static BOOL TraktStoreToken(id r) {
    if (![r isKindOfClass:[NSDictionary class]] || ![[r objectForKey:@"access_token"] length]) return NO;
    NSMutableDictionary *st = TraktState();
    [st setObject:[r objectForKey:@"access_token"] forKey:@"access"];
    // Refresh tokens are single-use: every refresh replaces this one.
    if ([[r objectForKey:@"refresh_token"] length]) [st setObject:[r objectForKey:@"refresh_token"] forKey:@"refresh"];
    double life = [[r objectForKey:@"expires_in"] doubleValue];
    [st setObject:[NSNumber numberWithDouble:[[NSDate date] timeIntervalSince1970] + (life > 0 ? life : 7 * 86400)]
           forKey:@"expiresAt"];
    TraktSaveState();
    return YES;
}

// A refused refresh token means the grant is gone (revoked, or a legacy token
// from before Trakt's auth migration): forget it, so the next launch asks for
// a new code.
static BOOL TraktRefresh(void) {
    NSString *refresh = [TraktState() objectForKey:@"refresh"];
    NSString *cid = TraktClientID();
    if (![refresh length] || ![cid length]) return NO;
    NSMutableDictionary *b = [NSMutableDictionary dictionaryWithObjectsAndKeys:
                              refresh, @"refresh_token", cid, @"client_id",
                              TraktRedirectURI(), @"redirect_uri", @"refresh_token", @"grant_type", nil];
    NSString *secret = TraktClientSecret();
    if ([secret length]) [b setObject:secret forKey:@"client_secret"];
    NSInteger status = 0;
    id r = TraktSend(@"POST", @"/oauth/token", NO, b, nil, &status);
    if (status == 200 && TraktStoreToken(r)) return YES;
    if (status == 400 || status == 401) {
        [TraktState() removeObjectForKey:@"access"];
        [TraktState() removeObjectForKey:@"refresh"];
        TraktSaveState();
    }
    return NO;
}

static NSString *TraktAccessToken(void) {
    NSMutableDictionary *st = TraktState();
    if (![[st objectForKey:@"access"] length]) return nil;
    if ([[NSDate date] timeIntervalSince1970] > [[st objectForKey:@"expiresAt"] doubleValue] - 24 * 3600) TraktRefresh();
    return [TraktState() objectForKey:@"access"];
}

// An authenticated API call. A 401 refreshes the token once and retries.
static id TraktAPI(NSString *method, NSString *path, id json, NSInteger *statusOut) {
    NSString *token = TraktAccessToken();
    if (!token) {
        if (statusOut) *statusOut = 0;
        return nil;
    }
    NSInteger status = 0;
    id r = TraktSend(method, path, YES, json, token, &status);
    if (status == 401 && TraktRefresh()) {
        r = TraktSend(method, path, YES, json, TraktAccessToken(), &status);
    }
    if (statusOut) *statusOut = status;
    return r;
}

// All pages of a list, oldest page first. nil when any page fails, so a pull
// never deletes imported titles because a later page could not be read.
static NSArray *TraktPages(NSString *base, NSInteger limit, NSUInteger maxItems) {
    NSMutableArray *out = [NSMutableArray array];
    for (int page = 1; page <= 20 && [out count] < maxItems; page++) {
        NSString *sep = ([base rangeOfString:@"?"].location == NSNotFound) ? @"?" : @"&";
        NSString *path = [NSString stringWithFormat:@"%@%@page=%d&limit=%ld", base, sep, page, (long)limit];
        NSInteger status = 0;
        id r = TraktAPI(@"GET", path, nil, &status);
        if (status != 200 || ![r isKindOfClass:[NSArray class]]) return nil;
        if (![r count]) break;
        [out addObjectsFromArray:r];
        if ((NSInteger)[r count] < limit) break;
    }
    if ([out count] > maxItems) [out removeObjectsInRange:NSMakeRange(maxItems, [out count] - maxItems)];
    return out;
}

#pragma mark Trakt sign-in

static volatile BOOL gTraktCancel = NO;
static BOOL gTraktSigningIn = NO;
static UIAlertView *gTraktAlert = nil;

@interface IMDBTraktAlert : NSObject <UIAlertViewDelegate>
@end

@implementation IMDBTraktAlert
- (void)alertView:(UIAlertView *)alertView clickedButtonAtIndex:(NSInteger)index {
    if (alertView == gTraktAlert) gTraktCancel = YES;
}
@end

static void TraktAlert(NSString *title, NSString *message, BOOL waiting) {
    NSString *t = [[title copy] autorelease], *m = [[message copy] autorelease];
    dispatch_async(dispatch_get_main_queue(), ^{
        static IMDBTraktAlert *delegate = nil;
        if (!delegate) delegate = [[IMDBTraktAlert alloc] init];
        if (gTraktAlert) {
            UIAlertView *old = gTraktAlert;
            gTraktAlert = nil;
            [old dismissWithClickedButtonIndex:[old cancelButtonIndex] animated:NO];
            [old release];
        }
        if (!t) return;
        UIAlertView *a = [[UIAlertView alloc] initWithTitle:t message:m
                                                   delegate:(waiting ? delegate : nil)
                                          cancelButtonTitle:(waiting ? @"Cancel" : @"OK")
                                          otherButtonTitles:nil];
        if (waiting) gTraktAlert = [a retain];
        [a show];
        [a release];
    });
}

// The device flow, start to finish, on TraktQueue: ask for a code, show it,
// poll at Trakt's interval until it is entered, Cancel is tapped, or the code
// expires. 400 means the user has not approved yet; 429 asks for a slower
// poll; 404/409/410/418 stop the flow.
static void TraktSignIn(void) {
    if (gTraktSigningIn || !TraktOn()) return;
    NSString *cid = TraktClientID();
    if (![cid length]) {
        TraktAlert(@"Trakt isn't set up", @"Add the Client ID of your Trakt API app in Settings > IMDb Revival > Trakt (create one at app.trakt.tv/settings/apps/api/new).", NO);
        return;
    }
    gTraktSigningIn = YES;
    gTraktCancel = NO;
    NSInteger status = 0;
    id r = TraktSend(@"POST", @"/oauth/device/code", NO,
                     [NSDictionary dictionaryWithObject:cid forKey:@"client_id"], nil, &status);
    if (![r isKindOfClass:[NSDictionary class]] || ![[r objectForKey:@"device_code"] length]) {
        NSString *why = status == 0 ? @"Trakt could not be reached. Relaunch IMDb to try again."
                      : (status == 401 || status == 403 ? @"Trakt did not accept the Client ID. Check it in Settings > IMDb Revival."
                                       : [NSString stringWithFormat:@"Trakt answered %ld. Relaunch IMDb to try again.", (long)status]);
        TraktAlert(@"Trakt sign-in failed", why, NO);
        gTraktSigningIn = NO;
        return;
    }
    NSString *device = [r objectForKey:@"device_code"];
    NSString *code = [r objectForKey:@"user_code"];
    NSString *verify = [r objectForKey:@"verification_url"];
    if (![verify isKindOfClass:[NSString class]] || ![verify length]) verify = @"https://auth.trakt.tv/activate";
    NSTimeInterval interval = MAX(5.0, [[r objectForKey:@"interval"] doubleValue]);
    NSTimeInterval deadline = [[NSDate date] timeIntervalSince1970] +
                              MAX(60.0, [[r objectForKey:@"expires_in"] doubleValue]);
    TraktAlert(@"Connect Trakt",
               [NSString stringWithFormat:@"On your phone or computer, go to %@ and enter this code:\n\n%@\n\nThis window closes by itself once you approve.", verify, code],
               YES);
    BOOL done = NO;
    while (!gTraktCancel && [[NSDate date] timeIntervalSince1970] < deadline) {
        for (int i = 0; i < (int)interval && !gTraktCancel; i++) sleep(1);
        if (gTraktCancel) break;
        NSMutableDictionary *b = [NSMutableDictionary dictionaryWithObjectsAndKeys:
                                  device, @"code", cid, @"client_id", nil];
        NSString *secret = TraktClientSecret();
        if ([secret length]) [b setObject:secret forKey:@"client_secret"];
        r = TraktSend(@"POST", @"/oauth/device/token", NO, b, nil, &status);
        if (status == 200 && TraktStoreToken(r)) { done = YES; break; }
        if (status == 429) { interval += 1; continue; }
        if (status == 400 || status == 0) continue;   // waiting for the user
        break;   // 404 invalid, 409 already used, 410 expired, 418 denied
    }
    gTraktSigningIn = NO;
    if (done) {
        TraktAlert(@"Connected to Trakt", @"Your ratings and watchlist sync both ways each time IMDb opens.", NO);
        TraktSync();
    } else if (gTraktCancel) {
        TraktAlert(nil, nil, NO);
    } else {
        TraktAlert(@"Trakt sign-in stopped", @"The code expired or was refused. Relaunch IMDb to get a new one.", NO);
    }
}

#pragma mark Trakt ratings

// Sends what waits in `push`: new ratings, then removals. Each succeeds or
// stays queued for the next launch.
static void TraktPush(void) {
    NSMutableDictionary *st = TraktState();
    NSMutableDictionary *push = [NSMutableDictionary dictionaryWithDictionary:
                                 ([st objectForKey:@"push"] ? [st objectForKey:@"push"] : [NSDictionary dictionary])];
    if (![push count]) return;
    NSMutableDictionary *add = [NSMutableDictionary dictionary], *remove = [NSMutableDictionary dictionary];
    NSMutableArray *addKeys = [NSMutableArray array], *removeKeys = [NSMutableArray array];
    for (NSString *tconst in [push allKeys]) {
        NSDictionary *p = [push objectForKey:tconst];
        NSDictionary *ids = SimklIds(tconst);
        NSString *bucket = [p objectForKey:@"bucket"];
        if (!ids || ![bucket length]) { [push removeObjectForKey:tconst]; continue; }
        NSInteger rating = [[p objectForKey:@"rating"] integerValue];
        NSMutableDictionary *into = rating > 0 ? add : remove;
        NSMutableArray *list = [into objectForKey:bucket];
        if (!list) { list = [NSMutableArray array]; [into setObject:list forKey:bucket]; }
        NSMutableDictionary *item = [NSMutableDictionary dictionaryWithObject:ids forKey:@"ids"];
        if (rating > 0) [item setObject:[NSNumber numberWithInteger:rating] forKey:@"rating"];
        [list addObject:item];
        [(rating > 0 ? addKeys : removeKeys) addObject:tconst];
    }
    NSInteger status = 0;
    if ([add count]) {
        TraktAPI(@"POST", @"/sync/ratings", add, &status);
        if (status >= 200 && status < 300) [push removeObjectsForKeys:addKeys];
    }
    if ([remove count]) {
        TraktAPI(@"POST", @"/sync/ratings/remove", remove, &status);
        if (status >= 200 && status < 300) [push removeObjectsForKeys:removeKeys];
    }
    [st setObject:push forKey:@"push"];
    TraktSaveState();
}

// First sync after connecting: ratings made in the app before then go up
// once. Imports (Letterboxd, Trakt, Simkl) are never sent.
static void TraktQueueLocalRatings(void) {
    NSMutableDictionary *st = TraktState();
    if ([[st objectForKey:@"seeded"] boolValue]) return;
    NSMutableDictionary *push = [NSMutableDictionary dictionaryWithDictionary:
                                 ([st objectForKey:@"push"] ? [st objectForKey:@"push"] : [NSDictionary dictionary])];
    for (NSDictionary *e in AllRatingEntries()) {
        NSString *tconst = [e objectForKey:@"tconst"];
        if ([e objectForKey:@"source"] || ![tconst length] || [push objectForKey:tconst]) continue;
        NSString *bucket = SimklBucket(tconst, [e objectForKey:@"type"]);
        if (!bucket || !SimklIds(tconst)) continue;
        [push setObject:[NSDictionary dictionaryWithObjectsAndKeys:bucket, @"bucket",
                         [e objectForKey:@"user_rating"], @"rating", nil] forKey:tconst];
    }
    [st setObject:push forKey:@"push"];
    [st setObject:[NSNumber numberWithBool:YES] forKey:@"seeded"];
    TraktSaveState();
}

static NSMutableDictionary *TraktMediaEntry(id m, BOOL movie, NSString *tconst) {
    NSMutableDictionary *e = [NSMutableDictionary dictionaryWithObject:tconst forKey:@"tconst"];
    if (![m isKindOfClass:[NSDictionary class]]) m = nil;
    NSString *title = SimklString([m objectForKey:@"title"]);
    if ([title length]) [e setObject:title forKey:@"title"];
    NSString *year = SimklString([m objectForKey:@"year"]);
    if ([year length]) [e setObject:year forKey:@"year"];
    [e setObject:(movie ? @"feature" : @"tv_series") forKey:@"type"];
    return e;
}

// Pulls every Trakt rating when last_activities says a rating changed, and
// mirrors it into the store. A newer rating made in the app wins. A title
// rated on Trakt and new to the store is built from the title, year and ids
// Trakt sends with every rated item, so a whole library arrives in one launch.
// Ratings removed on Trakt leave the store.
static void TraktRatingsPull(NSDictionary *act) {
    NSMutableArray *stamps = [NSMutableArray array];
    for (NSString *k in [NSArray arrayWithObjects:@"movies", @"shows", nil]) {
        id b = [act objectForKey:k];
        id v = [b isKindOfClass:[NSDictionary class]] ? [b objectForKey:@"rated_at"] : nil;
        [stamps addObject:([v isKindOfClass:[NSString class]] ? v : @"-")];
    }
    NSString *ratedAt = [stamps componentsJoinedByString:@"|"];
    NSMutableDictionary *st = TraktState();
    if ([ratedAt isEqualToString:[st objectForKey:@"ratedAt"]]) return;

    NSArray *movieRatings = TraktPages(@"/sync/ratings/movies?extended=full", 250, 2500);
    if (!movieRatings) return;
    NSArray *showRatings = TraktPages(@"/sync/ratings/shows?extended=full", 250, 2500);
    if (!showRatings) return;

    NSMutableArray *rated = [NSMutableArray array];
    NSArray *buckets = [NSArray arrayWithObjects:
                        [NSArray arrayWithObjects:movieRatings, @"movies", nil],
                        [NSArray arrayWithObjects:showRatings, @"shows", nil], nil];
    for (NSArray *pair in buckets) {
        NSString *bucket = [pair objectAtIndex:1];
        for (id item in [pair objectAtIndex:0]) {
            if (![item isKindOfClass:[NSDictionary class]]) continue;
            NSInteger rating = [[item objectForKey:@"rating"] integerValue];
            if (rating < 1 || rating > 10) continue;
            NSString *when = [[item objectForKey:@"rated_at"] isKindOfClass:[NSString class]]
                             ? [item objectForKey:@"rated_at"] : @"";
            [rated addObject:[NSDictionary dictionaryWithObjectsAndKeys:item, @"item", bucket, @"bucket", when, @"when", nil]];
        }
    }
    [rated sortUsingComparator:^NSComparisonResult(NSDictionary *x, NSDictionary *y) {
        return [[y objectForKey:@"when"] compare:[x objectForKey:@"when"]];
    }];

    NSMutableSet *seen = [NSMutableSet set];
    NSDictionary *pending = [st objectForKey:@"push"];
    NSMutableArray *fresh = [NSMutableArray array];
    NSMutableSet *changed = [NSMutableSet set];
    NSUInteger imported = 0;
    for (NSDictionary *r in rated) {
        NSDictionary *item = [r objectForKey:@"item"];
        NSString *bucket = [r objectForKey:@"bucket"];
        BOOL movie = [bucket isEqualToString:@"movies"];
        NSInteger rating = [[item objectForKey:@"rating"] integerValue];
        id m = [item objectForKey:(movie ? @"movie" : @"show")];
        id ids = [m isKindOfClass:[NSDictionary class]] ? [m objectForKey:@"ids"] : nil;
        if (![ids isKindOfClass:[NSDictionary class]]) continue;
        NSString *imdb = SimklString([ids objectForKey:@"imdb"]);
        NSString *tmdb = SimklString([ids objectForKey:@"tmdb"]);
        NSString *tconst = [imdb hasPrefix:@"tt"] ? imdb
                         : (tmdb ? SyntheticTconst(movie ? @"movie" : @"tv", tmdb) : nil);
        if (![tconst length]) continue;
        [seen addObject:tconst];
        if ([pending objectForKey:tconst]) continue;   // an unsent change made here is newer
        NSString *date = SimklLocalDate([item objectForKey:@"rated_at"]);
        NSDictionary *have = RatingEntry(tconst);
        if (!have) {
            NSMutableDictionary *f = [NSMutableDictionary dictionaryWithObjectsAndKeys:
                                      tconst, @"tconst", m, @"media", [NSNumber numberWithBool:movie], @"movie",
                                      [NSNumber numberWithInteger:rating], @"rating", nil];
            if (date) [f setObject:date forKey:@"date"];
            [fresh addObject:f];
            continue;
        }
        if ([[have objectForKey:@"user_rating"] integerValue] == rating) continue;
        if (![[have objectForKey:@"source"] isEqualToString:@"trakt"] &&
            [[have objectForKey:@"rating_date"] compare:(date ? date : @"")] == NSOrderedDescending) continue;
        NSMutableDictionary *e = [NSMutableDictionary dictionaryWithDictionary:have];
        [e setObject:[NSNumber numberWithInteger:rating] forKey:@"user_rating"];
        if (date) [e setObject:date forKey:@"rating_date"];
        [e setObject:@"trakt" forKey:@"source"];
        SetRatingEntry(tconst, e);
        [changed addObject:tconst];
        imported++;
    }
    NSUInteger dropped = 0;
    for (NSDictionary *e in AllRatingEntries()) {
        if ([[e objectForKey:@"source"] isEqualToString:@"trakt"] && ![seen containsObject:[e objectForKey:@"tconst"]]) {
            SetRatingEntry([e objectForKey:@"tconst"], nil);
            [changed addObject:[e objectForKey:@"tconst"]];
            dropped++;
        }
    }
    for (NSDictionary *f in fresh) {
        NSString *tconst = [f objectForKey:@"tconst"];
        NSMutableDictionary *e = TraktMediaEntry([f objectForKey:@"media"], [[f objectForKey:@"movie"] boolValue], tconst);
        [e setObject:tconst forKey:@"tconst"];
        [e setObject:[f objectForKey:@"rating"] forKey:@"user_rating"];
        if ([f objectForKey:@"date"]) [e setObject:[f objectForKey:@"date"] forKey:@"rating_date"];
        [e setObject:@"trakt" forKey:@"source"];
        if (!RatingEntry(tconst)) SetRatingEntry(tconst, e);
        imported++;
    }
    if ([changed count]) ForgetCachedPages(changed);
    [st setObject:ratedAt forKey:@"ratedAt"];
    TraktSaveState();
    ProbeEmit([NSDictionary dictionaryWithObjectsAndKeys:@"trakt-pull", @"event", ProbeISO8601(), @"ts",
               [NSNumber numberWithUnsignedInteger:[seen count]], @"rated",
               [NSNumber numberWithUnsignedInteger:imported], @"imported",
               [NSNumber numberWithUnsignedInteger:dropped], @"dropped", nil]);
}

#pragma mark Trakt watchlist

// The watchlist as Trakt lists it: tconst -> { media, movie, added }. nil when
// Trakt could not be read, so a pull never deletes the local list on failure.
static NSDictionary *TraktWatchlist(void) {
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    NSArray *buckets = [NSArray arrayWithObjects:
                        [NSArray arrayWithObjects:@"/sync/watchlist/movies/rank/asc?extended=full", @"movies", nil],
                        [NSArray arrayWithObjects:@"/sync/watchlist/shows/rank/asc?extended=full", @"shows", nil], nil];
    for (NSArray *pair in buckets) {
        NSString *bucket = [pair objectAtIndex:1];
        BOOL movie = [bucket isEqualToString:@"movies"];
        NSArray *items = TraktPages([pair objectAtIndex:0], 250, 2500);
        if (!items) return nil;
        for (id item in items) {
            if (![item isKindOfClass:[NSDictionary class]]) continue;
            id m = [item objectForKey:(movie ? @"movie" : @"show")];
            id ids = [m isKindOfClass:[NSDictionary class]] ? [m objectForKey:@"ids"] : nil;
            if (![ids isKindOfClass:[NSDictionary class]]) continue;
            NSString *imdb = SimklString([ids objectForKey:@"imdb"]);
            NSString *tmdb = SimklString([ids objectForKey:@"tmdb"]);
            NSString *tconst = [imdb hasPrefix:@"tt"] ? imdb
                             : (tmdb ? SyntheticTconst(movie ? @"movie" : @"tv", tmdb) : nil);
            if (![tconst length]) continue;
            NSMutableDictionary *e = [NSMutableDictionary dictionaryWithObjectsAndKeys:
                                      m, @"media", [NSNumber numberWithBool:movie], @"movie", nil];
            if ([[item objectForKey:@"listed_at"] isKindOfClass:[NSString class]])
                [e setObject:[item objectForKey:@"listed_at"] forKey:@"added"];
            [out setObject:e forKey:tconst];
        }
    }
    return out;
}

static void TraktWatchlistPush(void) {
    NSMutableDictionary *st = TraktState();
    NSMutableDictionary *push = [NSMutableDictionary dictionaryWithDictionary:
                                 ([st objectForKey:@"wlPush"] ? [st objectForKey:@"wlPush"] : [NSDictionary dictionary])];
    if (![push count]) return;
    NSMutableDictionary *add = [NSMutableDictionary dictionary], *remove = [NSMutableDictionary dictionary];
    NSMutableArray *addKeys = [NSMutableArray array], *removeKeys = [NSMutableArray array];
    for (NSString *tconst in [push allKeys]) {
        NSDictionary *p = [push objectForKey:tconst];
        NSDictionary *ids = SimklIds(tconst);
        NSString *bucket = [p objectForKey:@"bucket"];
        if (!ids || ![bucket length]) { [push removeObjectForKey:tconst]; continue; }
        BOOL isAdd = [[p objectForKey:@"add"] boolValue];
        NSMutableDictionary *into = isAdd ? add : remove;
        NSMutableArray *list = [into objectForKey:bucket];
        if (!list) { list = [NSMutableArray array]; [into setObject:list forKey:bucket]; }
        [list addObject:[NSDictionary dictionaryWithObject:ids forKey:@"ids"]];
        [(isAdd ? addKeys : removeKeys) addObject:tconst];
    }
    NSInteger status = 0;
    if ([add count]) {
        TraktAPI(@"POST", @"/sync/watchlist", add, &status);
        if (status >= 200 && status < 300) {
            [push removeObjectsForKeys:addKeys];
            for (NSString *t in addKeys) {
                NSDictionary *e = WatchlistEntry(t);
                if (!e || [[e objectForKey:@"source"] isEqualToString:@"trakt"]) continue;
                NSMutableDictionary *m = [NSMutableDictionary dictionaryWithDictionary:e];
                [m setObject:@"trakt" forKey:@"source"];
                SetWatchlistEntry(t, m);
            }
        }
    }
    if ([remove count]) {
        TraktAPI(@"POST", @"/sync/watchlist/remove", remove, &status);
        if (status >= 200 && status < 300) [push removeObjectsForKeys:removeKeys];
    }
    [st setObject:push forKey:@"wlPush"];
    TraktSaveState();
}

static void TraktWatchlistPull(NSDictionary *act) {
    NSMutableDictionary *st = TraktState();
    if (![[st objectForKey:@"wlSeeded"] boolValue]) {
        NSMutableDictionary *push = [NSMutableDictionary dictionaryWithDictionary:
                                     ([st objectForKey:@"wlPush"] ? [st objectForKey:@"wlPush"] : [NSDictionary dictionary])];
        for (NSDictionary *e in AllWatchlistEntries()) {
            NSString *t = [e objectForKey:@"tconst"];
            NSString *bucket = SimklBucket(t, [e objectForKey:@"type"]);
            if (![[e objectForKey:@"source"] isEqualToString:@"app"] || !bucket || !SimklIds(t) || [push objectForKey:t]) continue;
            [push setObject:[NSDictionary dictionaryWithObjectsAndKeys:bucket, @"bucket",
                             [NSNumber numberWithBool:YES], @"add", nil] forKey:t];
        }
        [st setObject:push forKey:@"wlPush"];
        [st setObject:[NSNumber numberWithBool:YES] forKey:@"wlSeeded"];
        TraktSaveState();
        TraktWatchlistPush();
    }

    NSMutableArray *stamps = [NSMutableArray array];
    for (NSString *k in [NSArray arrayWithObjects:@"movies", @"shows", nil]) {
        id b = [act objectForKey:k];
        id v = [b isKindOfClass:[NSDictionary class]] ? [b objectForKey:@"watchlisted_at"] : nil;
        [stamps addObject:([v isKindOfClass:[NSString class]] ? v : @"-")];
    }
    NSString *key = [stamps componentsJoinedByString:@"|"];
    if ([key isEqualToString:[st objectForKey:@"wlKey"]]) return;

    NSDictionary *list = TraktWatchlist();
    if (!list) return;
    NSDictionary *pending = [st objectForKey:@"wlPush"];
    NSUInteger changed = 0;
    for (NSDictionary *e in AllWatchlistEntries()) {
        NSString *t = [e objectForKey:@"tconst"];
        if ([[e objectForKey:@"source"] isEqualToString:@"trakt"] && ![list objectForKey:t] && ![pending objectForKey:t]) {
            SetWatchlistEntry(t, nil);
            changed++;
        }
    }
    NSMutableArray *fresh = [NSMutableArray array];
    for (NSString *t in list) {
        if ([pending objectForKey:t]) continue;
        NSDictionary *have = WatchlistEntry(t);
        if (have) {
            if (![[have objectForKey:@"source"] isEqualToString:@"trakt"]) {
                NSMutableDictionary *m = [NSMutableDictionary dictionaryWithDictionary:have];
                [m setObject:@"trakt" forKey:@"source"];
                SetWatchlistEntry(t, m);
            }
            continue;
        }
        [fresh addObject:t];
    }
    [fresh sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        NSString *x = [[list objectForKey:a] objectForKey:@"added"], *y = [[list objectForKey:b] objectForKey:@"added"];
        return [(y ? y : @"") compare:(x ? x : @"")];
    }];
    if ([fresh count] && changed) RefreshAppWatchlist();

    for (NSString *t in fresh) {
        NSDictionary *p = [list objectForKey:t];
        NSDictionary *rated = RatingEntry(t);
        NSMutableDictionary *e = rated ? [NSMutableDictionary dictionaryWithDictionary:rated]
                                       : TraktMediaEntry([p objectForKey:@"media"], [[p objectForKey:@"movie"] boolValue], t);
        [e removeObjectsForKeys:[NSArray arrayWithObjects:@"user_rating", @"rating_date", nil]];
        [e setObject:t forKey:@"tconst"];
        NSTimeInterval added = SimklEpoch([p objectForKey:@"added"]);
        [e setObject:[NSNumber numberWithDouble:(added > 0 ? added : [[NSDate date] timeIntervalSince1970])] forKey:@"added"];
        [e setObject:@"trakt" forKey:@"source"];
        if (!WatchlistEntry(t)) SetWatchlistEntry(t, e);
        changed++;
    }
    if (changed) RefreshAppWatchlist();
    [st setObject:key forKey:@"wlKey"];
    TraktSaveState();
    ProbeEmit([NSDictionary dictionaryWithObjectsAndKeys:@"trakt-watchlist", @"event", ProbeISO8601(), @"ts",
               [NSNumber numberWithUnsignedInteger:[list count]], @"watchlist",
               [NSNumber numberWithUnsignedInteger:changed], @"changed", nil]);
}

#pragma mark Trakt history (Your Check-Ins)

static void TraktHistoryPush(void) {
    NSMutableDictionary *st = TraktState();
    NSArray *push = [st objectForKey:@"hPush"];
    if (![push count]) return;
    NSMutableDictionary *body = [NSMutableDictionary dictionary];
    for (NSDictionary *p in push) {
        NSString *bucket = [p objectForKey:@"bucket"];
        NSMutableArray *list = [body objectForKey:bucket];
        if (!list) { list = [NSMutableArray array]; [body setObject:list forKey:bucket]; }
        [list addObject:[p objectForKey:@"item"]];
    }
    NSInteger status = 0;
    TraktAPI(@"POST", @"/sync/history", body, &status);
    if (status >= 200 && status < 300) {
        [st removeObjectForKey:@"hPush"];
        [st removeObjectForKey:@"hKey"];   // pull the history again, now with these in it
        TraktSaveState();
    }
}

// Check In on a film or an episode: watched now. A whole series is not marked,
// since Trakt would mark every episode of it.
static void TraktMarkWatched(NSString *tconst, NSString *type) {
    if (!TraktOn()) return;
    NSString *when = SimklISONow();
    NSDictionary *entry = nil;
    NSString *bucket = nil;
    if ([tconst hasPrefix:@"tt97"]) {
        NSString *ref = nil;
        @synchronized([NSMutableDictionary class]) { ref = [[[EpisodeRefsLocked() objectForKey:tconst] retain] autorelease]; }
        NSArray *p = [ref componentsSeparatedByString:@"/"];
        if ([p count] != 3) return;
        bucket = @"shows";
        NSDictionary *ep = [NSDictionary dictionaryWithObjectsAndKeys:
                            [NSNumber numberWithInteger:[[p objectAtIndex:2] integerValue]], @"number",
                            when, @"watched_at", nil];
        NSDictionary *season = [NSDictionary dictionaryWithObjectsAndKeys:
                                [NSNumber numberWithInteger:[[p objectAtIndex:1] integerValue]], @"number",
                                [NSArray arrayWithObject:ep], @"episodes", nil];
        NSDictionary *showItem = [NSDictionary dictionaryWithObjectsAndKeys:
                                  [NSDictionary dictionaryWithObject:[p objectAtIndex:0] forKey:@"tmdb"], @"ids",
                                  [NSArray arrayWithObject:season], @"seasons", nil];
        entry = [NSDictionary dictionaryWithObjectsAndKeys:bucket, @"bucket", showItem, @"item", nil];
    } else {
        bucket = SimklBucket(tconst, type);
        if (![bucket isEqualToString:@"movies"] || !SimklIds(tconst)) return;
        entry = [NSDictionary dictionaryWithObjectsAndKeys:
                 bucket, @"bucket",
                 [NSDictionary dictionaryWithObjectsAndKeys:SimklIds(tconst), @"ids", when, @"watched_at", nil], @"item", nil];
    }
    dispatch_async(TraktQueue(), ^{
        NSMutableDictionary *st = TraktState();
        NSMutableArray *push = [NSMutableArray arrayWithArray:
                                ([st objectForKey:@"hPush"] ? [st objectForKey:@"hPush"] : [NSArray array])];
        [push addObject:entry];
        [st setObject:push forKey:@"hPush"];
        TraktSaveState();
        if (TraktAccessToken()) {
            @try { TraktHistoryPush(); TraktSync(); }
            @catch (NSException *e) { LogException(@"trakt", e); }
        }
    });
}

// Rebuilds Your Check-Ins from Trakt when last_activities moved: the latest
// watched films and the latest watched episode of each series, up to 100.
// Check-ins made here that Trakt does not have yet stay on top.
static void TraktHistoryPull(NSDictionary *act) {
    NSMutableDictionary *st = TraktState();
    NSMutableArray *stamps = [NSMutableArray array];
    for (NSString *k in [NSArray arrayWithObjects:@"movies", @"episodes", nil]) {
        id b = [act objectForKey:k];
        id v = [b isKindOfClass:[NSDictionary class]] ? [b objectForKey:@"watched_at"] : nil;
        [stamps addObject:([v isKindOfClass:[NSString class]] ? v : @"-")];
    }
    NSString *key = [stamps componentsJoinedByString:@"|"];
    if ([key isEqualToString:[st objectForKey:@"hKey"]] && ![[st objectForKey:@"hPush"] count]) return;

    NSArray *movies = TraktPages(@"/sync/history/movies?extended=full", 100, 100);
    if (!movies) return;
    NSArray *episodes = TraktPages(@"/sync/history/episodes?extended=full", 100, 100);
    if (!episodes) return;

    NSMutableArray *watched = [NSMutableArray array];
    NSMutableDictionary *latest = [NSMutableDictionary dictionary];   // tconst -> later watched_at
    for (id item in movies) {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        id m = [item objectForKey:@"movie"];
        id ids = [m isKindOfClass:[NSDictionary class]] ? [m objectForKey:@"ids"] : nil;
        id when = [item objectForKey:@"watched_at"];
        if (![ids isKindOfClass:[NSDictionary class]] || ![when isKindOfClass:[NSString class]]) continue;
        NSString *imdb = SimklString([ids objectForKey:@"imdb"]);
        NSString *tmdb = SimklString([ids objectForKey:@"tmdb"]);
        NSString *tconst = [imdb hasPrefix:@"tt"] ? imdb : (tmdb ? SyntheticTconst(@"movie", tmdb) : nil);
        if (![tconst length]) continue;
        NSDictionary *prev = [latest objectForKey:tconst];
        if (prev && [[prev objectForKey:@"when"] compare:when] != NSOrderedAscending) continue;
        latest[tconst] = @{@"when": when};
        [watched addObject:[NSDictionary dictionaryWithObjectsAndKeys:
                            m, @"media", @YES, @"movie", tconst, @"tconst", when, @"when", nil]];
    }
    [latest removeAllObjects];
    for (id item in episodes) {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        id show = [item objectForKey:@"show"];
        id ep = [item objectForKey:@"episode"];
        id ids = [show isKindOfClass:[NSDictionary class]] ? [show objectForKey:@"ids"] : nil;
        id when = [item objectForKey:@"watched_at"];
        if (![ids isKindOfClass:[NSDictionary class]] || ![ep isKindOfClass:[NSDictionary class]] ||
            ![when isKindOfClass:[NSString class]]) continue;
        NSString *imdb = SimklString([ids objectForKey:@"imdb"]);
        NSString *tmdb = SimklString([ids objectForKey:@"tmdb"]);
        NSString *tconst = [imdb hasPrefix:@"tt"] ? imdb : (tmdb ? SyntheticTconst(@"tv", tmdb) : nil);
        if (![tconst length]) continue;
        NSDictionary *prev = [latest objectForKey:tconst];
        if (prev && [[prev objectForKey:@"when"] compare:when] != NSOrderedAscending) continue;
        NSInteger season = [[ep objectForKey:@"season"] integerValue];
        NSInteger number = [[ep objectForKey:@"number"] integerValue];
        latest[tconst] = @{@"when": when};
        [watched addObject:[NSDictionary dictionaryWithObjectsAndKeys:
                            show, @"media", @NO, @"movie", tconst, @"tconst", when, @"when",
                            [NSNumber numberWithInteger:season], @"season",
                            [NSNumber numberWithInteger:number], @"episode", nil]];
    }
    [watched sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [[b objectForKey:@"when"] compare:[a objectForKey:@"when"]];
    }];

    NSMutableArray *out = [NSMutableArray array];
    NSMutableDictionary *known = [NSMutableDictionary dictionary];
    for (NSDictionary *e in AllCheckins()) {
        if ([e objectForKey:@"tconst"] && ![known objectForKey:[e objectForKey:@"tconst"]])
            [known setObject:e forKey:[e objectForKey:@"tconst"]];
    }
    for (NSDictionary *w in watched) {
        if ([out count] >= 100) break;
        NSString *tconst = [w objectForKey:@"tconst"];
        BOOL movie = [[w objectForKey:@"movie"] boolValue];
        NSDictionary *base = [known objectForKey:tconst];
        if (!base) base = RatingEntry(tconst);
        if (!base) base = WatchlistEntry(tconst);
        NSMutableDictionary *e = base ? [NSMutableDictionary dictionaryWithDictionary:base]
                                      : TraktMediaEntry([w objectForKey:@"media"], movie, tconst);
        [e removeObjectsForKeys:[NSArray arrayWithObjects:@"user_rating", @"rating_date", @"source", @"episode", nil]];
        [e setObject:tconst forKey:@"tconst"];
        if (!movie) {
            [e setObject:[NSString stringWithFormat:@"S%ld E%ld",
                          (long)[[w objectForKey:@"season"] integerValue],
                          (long)[[w objectForKey:@"episode"] integerValue]] forKey:@"episode"];
        }
        [e setObject:[NSNumber numberWithDouble:SimklEpoch([w objectForKey:@"when"])] forKey:@"added"];
        [e setObject:@"trakt" forKey:@"source"];
        [out addObject:e];
    }
    if ([[st objectForKey:@"hPush"] count]) {
        NSMutableArray *mine = [NSMutableArray array];
        for (NSDictionary *e in AllCheckins()) if ([[e objectForKey:@"source"] isEqualToString:@"app"]) [mine addObject:e];
        [out replaceObjectsInRange:NSMakeRange(0, 0) withObjectsFromArray:mine];
    }
    SetCheckins(out);
    [st setObject:key forKey:@"hKey"];
    TraktSaveState();
    ProbeEmit([NSDictionary dictionaryWithObjectsAndKeys:@"trakt-history", @"event", ProbeISO8601(), @"ts",
               [NSNumber numberWithUnsignedInteger:[watched count]], @"watched",
               [NSNumber numberWithUnsignedInteger:[out count]], @"kept", nil]);
}

static void TraktSync(void) {
    if (!TraktOn() || !TraktAccessToken()) return;
    @try {
        TraktQueueLocalRatings();
        TraktPush();
        TraktWatchlistPush();
        TraktHistoryPush();
        NSInteger status = 0;
        id act = TraktAPI(@"GET", @"/sync/last_activities", nil, &status);
        if (![act isKindOfClass:[NSDictionary class]]) return;
        BeginStoreBatch();
        @try {
            TraktRatingsPull(act);
            TraktWatchlistPull(act);
            TraktHistoryPull(act);
        } @finally { EndStoreBatch(); }
    }
    @catch (NSException *e) { LogException(@"trakt", e); }
}

// Called by the watchlist routes after the store changed.
static void TraktWatchlistChanged(NSString *tconst, NSString *type, BOOL add) {
    if (!TraktOn()) return;
    NSString *bucket = SimklBucket(tconst, type);
    if (!bucket || !SimklIds(tconst)) return;
    NSString *t = [[tconst copy] autorelease];
    dispatch_async(TraktQueue(), ^{
        NSMutableDictionary *st = TraktState();
        NSMutableDictionary *push = [NSMutableDictionary dictionaryWithDictionary:
                                     ([st objectForKey:@"wlPush"] ? [st objectForKey:@"wlPush"] : [NSDictionary dictionary])];
        [push setObject:[NSDictionary dictionaryWithObjectsAndKeys:bucket, @"bucket",
                         [NSNumber numberWithBool:add], @"add", nil] forKey:t];
        [st setObject:push forKey:@"wlPush"];
        TraktSaveState();
        if (TraktAccessToken()) {
            @try { TraktWatchlistPush(); }
            @catch (NSException *e) { LogException(@"trakt", e); }
        }
    });
}

// Called by the rating route after the store changed: queue the change and
// send it now if signed in. rating 0 = removed.
static void TraktRatingChanged(NSString *tconst, NSString *type, NSInteger rating) {
    if (!TraktOn()) return;
    NSString *bucket = SimklBucket(tconst, type);
    if (!bucket || !SimklIds(tconst)) return;
    NSString *t = [[tconst copy] autorelease];
    dispatch_async(TraktQueue(), ^{
        NSMutableDictionary *st = TraktState();
        NSMutableDictionary *push = [NSMutableDictionary dictionaryWithDictionary:
                                     ([st objectForKey:@"push"] ? [st objectForKey:@"push"] : [NSDictionary dictionary])];
        [push setObject:[NSDictionary dictionaryWithObjectsAndKeys:bucket, @"bucket",
                         [NSNumber numberWithInteger:rating], @"rating", nil] forKey:t];
        [st setObject:push forKey:@"push"];
        TraktSaveState();
        if (TraktAccessToken()) {
            @try { TraktPush(); }
            @catch (NSException *e) { LogException(@"trakt", e); }
        }
    });
}

// Launch, and the app's own Sign In: sync when connected, ask for a code when
// not. With Sync set to anything else, a leftover connection is revoked and its
// imported ratings and watchlist titles leave the device.
static void TraktStart(BOOL fromSignIn) {
    dispatch_async(TraktQueue(), ^{
        @autoreleasepool {
            if (!TraktOn()) {
                if (fromSignIn || ![[NSFileManager defaultManager] fileExistsAtPath:TraktStatePath()]) return;
                NSString *token = [TraktState() objectForKey:@"access"];
                if (![token length]) token = [TraktState() objectForKey:@"refresh"];
                NSString *cid = TraktClientID();
                if ([token length] && [cid length]) {
                    NSMutableDictionary *b = [NSMutableDictionary dictionaryWithObjectsAndKeys:
                                              token, @"token", cid, @"client_id", nil];
                    NSString *secret = TraktClientSecret();
                    if ([secret length]) [b setObject:secret forKey:@"client_secret"];
                    TraktSend(@"POST", @"/oauth/revoke", NO, b, nil, NULL);
                }
                for (NSDictionary *e in AllRatingEntries()) {
                    if ([[e objectForKey:@"source"] isEqualToString:@"trakt"]) SetRatingEntry([e objectForKey:@"tconst"], nil);
                }
                for (NSDictionary *e in AllWatchlistEntries()) {
                    if ([[e objectForKey:@"source"] isEqualToString:@"trakt"]) SetWatchlistEntry([e objectForKey:@"tconst"], nil);
                }
                NSMutableArray *mine = [NSMutableArray array];
                for (NSDictionary *e in AllCheckins()) if (![[e objectForKey:@"source"] isEqualToString:@"trakt"]) [mine addObject:e];
                SetCheckins(mine);
                [TraktState() removeAllObjects];
                [[NSFileManager defaultManager] removeItemAtPath:TraktStatePath() error:NULL];
                return;
            }
            if ([[TraktState() objectForKey:@"refresh"] length]) {
                if (!fromSignIn) TraktSync();
            } else {
                TraktSignIn();
            }
        }
    });
}

// A run-loop callback is only delivered in a mode the client thread runs; default
// and common cover a page at rest as well as one being scrolled.
static NSArray *DeliveryModes(void) {
    static NSArray *modes = nil;
    if (!modes) {
        modes = [[NSArray alloc] initWithObjects:NSDefaultRunLoopMode, NSRunLoopCommonModes, nil];
    }
    return modes;
}

@interface IMDBServeProtocol : NSURLProtocol
{
    BOOL _stopped;             // set and read on the client thread only
    NSThread *_clientThread;   // the thread startLoading was called on
}
- (void)deliver:(IMDBProtocolResult *)result;
- (void)postResult:(IMDBProtocolResult *)result;
- (void)scheduleWork:(SEL)work withRequest:(NSURLRequest *)request;
- (void)runImage:(NSURLRequest *)request;
- (void)runLiveSuggests:(NSURLRequest *)request;
- (void)runTitleRoute:(NSURLRequest *)request;
- (void)runNameRoute:(NSURLRequest *)request;
- (void)runExtraRoute:(NSURLRequest *)request;
- (void)runHomepage:(NSURLRequest *)request;
- (void)queueHomeRefresh;
- (void)runHomeRefresh;
@end

@implementation IMDBServeProtocol

// The only place the protocol client is ever touched, and it always runs on the
// thread that called startLoading: that is the contract NSURLProtocol works to,
// and calling the client from a worker thread is a data race this app died on.
// `_stopped` is written by -stopLoading and read here, both on that thread, so it
// needs no lock.
- (void)deliver:(IMDBProtocolResult *)result {
    if (_stopped) return;
    id client = [self client];
    @try {
        NSData *b = [result body] ? [result body] : [NSData data];
        NSDictionary *headers = ResponseHeaders([result ctype], [b length]);
        // IMWatchlistManager reloads the list only when this is newer than
        // the copy it has.
        if ([ExtraRouteName([self request]) isEqualToString:@"watchlist-head"]) {
            NSMutableDictionary *h = [NSMutableDictionary dictionaryWithDictionary:headers];
            [h setObject:WatchlistLastModified() forKey:@"Last-Modified"];
            headers = h;
        }
        NSHTTPURLResponse *resp = [[NSHTTPURLResponse alloc] initWithURL:[[self request] URL]
                                                              statusCode:[result status]
                                                             HTTPVersion:@"HTTP/1.1"
                                                            headerFields:headers];
        [client URLProtocol:self didReceiveResponse:resp cacheStoragePolicy:NSURLCacheStorageNotAllowed];
        if ([b length]) [client URLProtocol:self didLoadData:b];
        [client URLProtocolDidFinishLoading:self];
        [resp release];

        // The image path is only half answered by "we served 200": this says the
        // callbacks actually reached the client, on which thread, and how much
        // went with them. One line per response, so it waits for the marker.
        if (DiagnosticsEnabled()) {
            ProbeEmit([NSDictionary dictionaryWithObjectsAndKeys:
                       @"delivered", @"event",
                       [NSNumber numberWithUnsignedInteger:[b length]], @"bytes",
                       [NSNumber numberWithInteger:[result status]], @"status",
                       [NSNumber numberWithBool:[[NSThread currentThread] isMainThread]], @"main",
                       NSStringFromClass([client class]), @"client",
                       ProbeISO8601(), @"ts",
                       [NSNumber numberWithInt:(int)getpid()], @"pid",
                       nil]);
        }
    } @catch (NSException *e) {
        // The app parses these bodies on this stack: an exception here used to
        // abort the process with nothing in the log.
        LogException(@"deliver", e);
    }
}

- (void)postResult:(IMDBProtocolResult *)result {
    if (!_clientThread || _clientThread == [NSThread currentThread]) {
        [self deliver:result];
        return;
    }
    [self performSelector:@selector(deliver:)
                 onThread:_clientThread
               withObject:result
            waitUntilDone:NO
                    modes:DeliveryModes()];
}

- (void)scheduleWork:(SEL)work withRequest:(NSURLRequest *)request {
    IMDBServeProtocol *me = [self retain];
    NSURLRequest *req = [request retain];
    dispatch_async(FetchQueue(), ^{
        // iOS 6 does not give a dispatch block a pool of its own.
        NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
        [me performSelector:work withObject:req];
        [req release];
        [me release];
        [pool release];
    });
}

+ (BOOL)canInitWithRequest:(NSURLRequest *)request {
    if (!request) return NO;

    // Never re-enter on our own sub-requests.
    if ([NSURLProtocol propertyForKey:kServedKey inRequest:request]) return NO;

    NSString *host = [[request URL].host lowercaseString];
    BOOL claimsApp = [host isEqualToString:@"app.imdb.com"];
    BOOL claimsSuggests = IsSuggestsRequest(request);
    // Template engine routes: the homepage answers from a fixture, every other
    // template path falls through to a logged 404 so the missing routes are
    // exactly the ones the app asks for.
    BOOL claimsTemplate = [host isEqualToString:@"api.imdbws.com"] &&
                          [[request URL].path hasPrefix:@"/template/"];
    BOOL claimsImage = IsImageRequest(request);
    BOOL claimsConfig = IsAppConfigRequest(request) && !ConfigOff();
    // api.imdbws.com/title/<tt>/plot is outside /template/, so it needs its own claim.
    BOOL claimsExtra = (ExtraRouteName(request) != nil);

    if (claimsApp || claimsSuggests || claimsTemplate || claimsImage || claimsConfig || claimsExtra) {
        // Recorded at claim time as well as at serve time: a request that is
        // claimed and then cancelled by the app never reaches startLoading, and
        // its absence would read as "the app never asked for it".
        NSString *match = claimsConfig ? @"ios-app-config"
                       : (claimsTemplate ? @"api.imdbws.com/template"
                                         : (claimsImage ? @"ia.media-imdb.com/images"
                                                        : (claimsApp ? @"app.imdb.com" : @"suggests")));
        ProbeLogRequest(request, @"claim",
                        [NSDictionary dictionaryWithObject:match forKey:@"claim"]);
        return YES;
    }

    // Everything else is the system's business, but IMDb/Amazon traffic is worth
    // recording: it is how the follow-up calls of a title page show up.
    if (IMDBHostMatches(host)) LogPassThrough(request);
    return NO;
}

+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request {
    return request;
}

// Both title routes carry per-title data now, and resolving that is a network
// call: answered on a worker thread, like search.
static BOOL IsTitleDataRoute(NSURLRequest *request) {
    NSString *name = RouteNameForRequest(request);
    return ([name isEqualToString:@"title-auxiliary.json"] ||
            [name isEqualToString:@"md-2012.json"] ||
            [name isEqualToString:@"fullcredits.json"]);
}

- (void)startLoading {
    NSURLRequest *request = [self request];
    _clientThread = [NSThread currentThread];
    // Entry trace: a route that is claimed and then never served says where the
    // page actually stops.
    ProbeLogRequest(request, @"start",
                    [NSDictionary dictionaryWithObject:(RouteNameForRequest(request) ? RouteNameForRequest(request) : @"(none)")
                                                forKey:@"route"]);

    // Search, photos and title data all need the network. They are handed to one
    // serial queue: the caller is not blocked, and no two live fetches are ever
    // alive at once. A thread per request is what made "concurrent" true.
    if (IsSuggestsRequest(request)) {
        [self scheduleWork:@selector(runLiveSuggests:) withRequest:request];
        return;
    }

    // Photos: relayed at the width the app draws, on the fetch queue.
    if (IsImageRequest(request)) {
        [self scheduleWork:@selector(runImage:) withRequest:request];
        return;
    }

    // The home page is mostly the fixture, but its Now in Theaters row is
    // resolved live, so it waits on the fetch queue like the title routes do.
    if (IsHomepageRequest(request)) {
        [self scheduleWork:@selector(runHomepage:) withRequest:request];
        return;
    }

    // Coming Soon is its own route and its list is live now, so it needs the
    // network on a cold install just like the title routes do.
    if (IsComingSoonRequest(request)) {
        [self scheduleWork:@selector(runComingSoon:) withRequest:request];
        return;
    }

    // Photo viewer, plot page and genre chart: need the title or TMDB data.
    if (ExtraRouteName(request)) {
        [self scheduleWork:@selector(runExtraRoute:) withRequest:request];
        return;
    }

    // Name pages: answered from TMDB on the fetch queue.
    if (IsNameAppRequest(request) || IsNameAuxRequest(request)) {
        [self scheduleWork:@selector(runNameRoute:) withRequest:request];
        return;
    }

    // Title data: may need one live request before it can answer.
    if (IsTitleDataRoute(request)) {
        [self scheduleWork:@selector(runTitleRoute:) withRequest:request];
        return;
    }

    NSInteger status = 200;
    NSString *route = nil;
    NSString *ctype = @"application/json";
    NSData *body = ServeRoute(request, nil, &status, &route, &ctype);
    if (!body) body = [NSData data];

    ProbeLogRequest(request, @"serve",
                    [NSDictionary dictionaryWithObjectsAndKeys:
                     route, @"route",
                     [NSNumber numberWithInteger:status], @"served_status",
                     [NSNumber numberWithUnsignedInteger:[body length]], @"served_bytes",
                     nil]);

    // Already on the client thread, so -deliver: hands this over directly: one
    // delivery path, one exception guard, one place that knows about _stopped.
    [self deliver:[[[IMDBProtocolResult alloc] initWithBody:body
                                                      ctype:ctype
                                                     status:status] autorelease]];
}

- (void)stopLoading {
    // Read only on this thread (see -deliver:), so no lock: the worker has no
    // opinion about whether anyone still wants its answer.
    _stopped = YES;
}

// Worker thread: relay the photo at the size the app draws. A 302 to the https
// origin was tried first and the app never rendered it — it asks for the image,
// gets a redirect, and shows nothing — so the bytes come through here again. What
// is different from the build that crashed is the size and the thread: the origin
// is asked for the width in the URL (a row wants 4 KB, not the 1.5 MB original),
// and -postResult: hands the result to the client on its own thread. Nothing is
// decoded here at all; the app decodes it as it always did.
- (void)runImage:(NSURLRequest *)request {
    NSURL *live = LiveImageURL(request);
    if (!live) {
        [self postResult:[[[IMDBProtocolResult alloc] initWithBody:[NSData data]
                                                             ctype:@"image/jpeg"
                                                            status:404] autorelease]];
        return;
    }

    NSString *key = [live absoluteString];
    NSString *source = @"image-live";
    NSInteger status = 0;
    NSString *ctype = nil;
    NSString *err = nil;
    NSData *body = nil;

    NSDictionary *hit = ImageCacheGet(key);
    if (hit) {
        body = [hit objectForKey:@"body"];
        ctype = [hit objectForKey:@"ctype"];
        status = 200;
        source = @"image-cache";
    } else if ((body = ImageDiskGet(key, &ctype))) {
        status = 200;
        source = @"image-disk";
        ImageCachePut(key, body, ctype);
    } else {
        body = FetchHTTPS(live, 8.0, &status, &ctype, &err);
        if ([body length] && status == 200) {
            ImageCachePut(key, body, ctype);
            ImageDiskPut(key, body);
        }
    }

    if (![body length] || status != 200) {
        // An empty 200 makes the loader ask for the same URL again and again.
        body = [NSData data];
        status = 404;
        source = err ? @"image-failed" : @"image-empty";
    }
    if (!ctype) ctype = @"image/jpeg";

    NSMutableDictionary *extra = [NSMutableDictionary dictionary];
    [extra setObject:source forKey:@"route"];
    [extra setObject:[NSNumber numberWithInteger:status] forKey:@"served_status"];
    [extra setObject:[NSNumber numberWithUnsignedInteger:[body length]] forKey:@"served_bytes"];
    [extra setObject:key forKey:@"live_url"];
    if (err) [extra setObject:err forKey:@"live_error"];
    ProbeLogRequest(request, @"serve", extra);

    [self postResult:[[[IMDBProtocolResult alloc] initWithBody:body
                                                          ctype:ctype
                                                         status:status] autorelease]];
}

// Worker thread: answer from the last known list, then refresh behind everything
// else. The app asks for the homepage three times per launch, so the second or
// third request of the same launch — or the next launch — picks up a fresh list
// without anyone having waited for it.
//
// Logged with wide_releases (how many entries were injected), home_source (disk,
// refresh, fixture) and home_age_s (-1 when there is no disk list), so a row on
// the archived list is visible as wide_releases:0 home_source:fixture rather than
// as an unexplained stale row.
- (void)runHomepage:(NSURLRequest *)request {
    NSInteger homeAge = 0;
    NSString *source = nil;
    NSArray *known = HomeListForAnswer(&homeAge, &source);

    NSInteger status = 200;
    NSString *route = nil;
    NSString *ctype = nil;
    NSInteger live = 0;
    NSInteger hero = 0;
    NSData *body = ServeRoute(request, nil, &status, &route, &ctype);
    // Cold start (nothing cached yet): the archive's 2011 In Theaters titles,
    // which have no posters, would stand in until the refresh lands. The row
    // starts empty instead, and the page reloads once the live list is in.
    BOOL cold = ![known count];
    if (cold) body = EmptyArchivedHomeRows(body);
    body = InjectWideReleases(body, known, &live);
    NSArray *heroVideos = HomeHeroForAnswer();
    BOOL heroOld = ([heroVideos count] && !HeroHasTrailersChecked(heroVideos));
    body = InjectTrailers(body, heroVideos, &hero);
    if (!body) body = [NSData data];
    if (!ctype) ctype = @"application/json";

    ProbeLogRequest(request, @"serve",
                    [NSDictionary dictionaryWithObjectsAndKeys:
                     (route ? route : @"homepage.json"), @"route",
                     [NSNumber numberWithInteger:status], @"served_status",
                     [NSNumber numberWithUnsignedInteger:[body length]], @"served_bytes",
                     [NSNumber numberWithInteger:live], @"wide_releases",
                     [NSNumber numberWithInteger:hero], @"hero_videos",
                     [NSNumber numberWithInteger:HeroTrailerCount(heroVideos)], @"hero_trailers",
                     (source ? source : @"fixture"), @"home_source",
                     [NSNumber numberWithInteger:homeAge], @"home_age_s",
                     nil]);

    [self postResult:[[[IMDBProtocolResult alloc] initWithBody:body
                                                          ctype:ctype
                                                         status:status] autorelease]];

    // Only now, with this answer already handed over, is the refresh queued. It
    // lands at the back of the same serial queue, so the search, title pages and
    // posters the app asked for first are served first.
    // A cache without a hero is one written before 4.39: fresh by age, but it
    // cannot draw the top, so it is refreshed like a stale one. A hero without
    // the trailersChecked marker is one written before the top had trailers:
    // it draws, but its play button has no encodings, so the refresh also
    // reloads the page once the new hero is in.
    if (!gHomeRefreshQueued &&
        (homeAge < 0 || homeAge > kHomeMaxAgeS || ![heroVideos count] || heroOld)) {
        gHomeRefreshQueued = YES;
        gHomeReloadWhenFresh = (cold || heroOld);
        [self queueHomeRefresh];
    }
}

// One refresh per launch, at the back of the fetch queue. Nothing waits on it.
- (void)queueHomeRefresh {
    IMDBServeProtocol *me = [self retain];
    dispatch_async(FetchQueue(), ^{
        // iOS 6 does not give a dispatch block a pool of its own.
        NSAutoreleasePool *pool = [[NSAutoreleasePool alloc] init];
        [me runHomeRefresh];
        [me release];
        [pool release];
    });
}

- (void)runHomeRefresh {
    NSTimeInterval started = [NSDate timeIntervalSinceReferenceDate];
    // The hero is the same upcoming list the Coming Soon row uses — whichever
    // route asks first pays for it — and it is the cheap half of this refresh
    // (one list request plus ids, ~5 s measured, against a dozen for the wide
    // releases), so it is written as soon as it is ready instead of waiting
    // behind the box-office lookups. The trailer encodings add one primaryVideos
    // request per film whose title page is not already in the cache; that is
    // what makes the hero's play button play.
    NSArray *hero = HeroVideosFrom(UpcomingMovies(), YES);
    if ([hero count]) {
        NSTimeInterval now = (NSTimeInterval)time(NULL);
        HomeCacheSet(gHomeList, hero, now, @"refresh");
        HomeCacheWrite(gHomeList, hero, now);
    }
    NSArray *live = LiveWideReleases();
    NSInteger ms = (NSInteger)(([NSDate timeIntervalSinceReferenceDate] - started) * 1000.0);
    if ([live count] || [hero count]) {
        NSTimeInterval now = (NSTimeInterval)time(NULL);
        HomeCacheSet(live, hero, now, @"refresh");
        HomeCacheWrite(live, hero, now);
    }
    if (gHomeReloadWhenFresh && ([live count] || [hero count])) {
        gHomeReloadWhenFresh = NO;
        ReloadHomeScreen();
    }
    ProbeEmit([NSDictionary dictionaryWithObjectsAndKeys:
               @"home_refresh", @"event",
               [NSNumber numberWithUnsignedInteger:[live count]], @"count",
               [NSNumber numberWithUnsignedInteger:[hero count]], @"hero",
               [NSNumber numberWithInteger:HeroTrailerCount(hero)], @"hero_trailers",
               [NSNumber numberWithInteger:ms], @"ms",
               ProbeISO8601(), @"ts",
               [NSNumber numberWithInt:(int)getpid()], @"pid",
               nil]);
}

// Worker thread: answer from the resolved list, the way the home row does —
// except on a cold install, where the archive's 2010 titles must not stand in
// for a live list (they are the row that reads as broken), so the one fetch
// happens before the answer instead of after it.
- (void)runComingSoon:(NSURLRequest *)request {
    if (!gComingSoonGroups && !gComingSoonTried) {
        gComingSoonTried = YES;
        NSTimeInterval started = [NSDate timeIntervalSinceReferenceDate];
        NSArray *groups = ComingSoonGroupsFrom(UpcomingMovies());
        if ([groups count]) gComingSoonGroups = [groups retain];
        PrefetchTitles([UpcomingMovies() valueForKey:@"tconst"]);
        ProbeEmit([NSDictionary dictionaryWithObjectsAndKeys:
                   @"comingsoon_fetch", @"event",
                   [NSNumber numberWithUnsignedInteger:[groups count]], @"groups",
                   [NSNumber numberWithInteger:(NSInteger)(([NSDate timeIntervalSinceReferenceDate]
                                                           - started) * 1000.0)], @"ms",
                   ProbeISO8601(), @"ts",
                   [NSNumber numberWithInt:(int)getpid()], @"pid",
                   nil]);
    }

    NSInteger status = 200;
    NSString *route = nil;
    NSString *ctype = nil;
    NSData *body = ServeRoute(request, nil, &status, &route, &ctype);
    if (!body) body = [NSData data];
    if (!ctype) ctype = @"application/json";

    ProbeLogRequest(request, @"serve",
                    [NSDictionary dictionaryWithObjectsAndKeys:
                     (route ? route : @"comingsoon.json"), @"route",
                     [NSNumber numberWithInteger:status], @"served_status",
                     [NSNumber numberWithUnsignedInteger:[body length]], @"served_bytes",
                     [NSNumber numberWithUnsignedInteger:[gComingSoonGroups count]], @"comingsoon_groups",
                     ([gComingSoonGroups count] ? @"live" : @"fixture"), @"comingsoon_source",
                     nil]);

    [self postResult:[[[IMDBProtocolResult alloc] initWithBody:body
                                                          ctype:ctype
                                                         status:status] autorelease]];
}

// Worker thread: try the live host, log which side answered, deliver either way.
- (void)runLiveSuggests:(NSURLRequest *)request {
    NSInteger status = 0;
    NSString *err = nil;
    NSURL *live = LiveSuggestsURL(request);
    NSData *body = FetchLiveSuggests(live, &status, &err);
    // Every search result the app shows is kept by tconst, so opening one of
    // them needs no further request.
    if (body) {
        CacheSuggestionBody(body);
        // Tapping one of these results must not depend on the network, and the
        // entries should still be there after a relaunch.
        SaveTitleCacheToDisk(NO);
    }
    NSString *source = @"suggests-live";
    NSString *ctype = @"application/javascript";
    BOOL servedTmdb = NO;

    if (!body) {
        // The suggestion host is the one thing search cannot live without: when
        // it does not answer, TMDB answers in its place rather than leaving the
        // search screen at the archived fixture's four titles.
        NSInteger tstatus = 0;
        NSString *tctype = nil;
        NSString *troute = nil;
        body = TmdbSuggests(request, &tstatus, &tctype, &troute);
        if (body) {
            status = tstatus;
            ctype = tctype ? tctype : @"application/javascript";
            source = @"suggests-tmdb";
            servedTmdb = YES;
        }
    }

    if (!body) {
        // Fallback. Reset status so a failed live attempt cannot leak its 0/403
        // into the response the client sees.
        NSInteger fstatus = 0;
        NSString *fctype = nil;
        NSString *froute = nil;
        body = FixtureSuggests(request, &fstatus, &fctype, &froute);
        status = fstatus;
        ctype = fctype ? fctype : @"application/javascript";
        source = [NSString stringWithFormat:@"suggests-fixture(%@)", err ? err : @"no body"];
    }
    if (servedTmdb) {
        // Same seed cache the live host fills: search results are about to be
        // tapped, and those taps should not need the network.
        CacheSuggestionBody(body);
        SaveTitleCacheToDisk(NO);
    }

    body = RewriteImageHosts(body);

    NSDictionary *extra = [NSDictionary dictionaryWithObjectsAndKeys:
                           source, @"route",
                           [NSNumber numberWithInteger:status], @"served_status",
                           [NSNumber numberWithUnsignedInteger:[body length]], @"served_bytes",
                           [live absoluteString], @"live_url",
                           nil];
    ProbeLogRequest(request, @"serve", extra);

    [self postResult:[[[IMDBProtocolResult alloc] initWithBody:body
                                                          ctype:ctype
                                                         status:status] autorelease]];
}

// Worker thread: answer maindetails / title-auxiliary with the film that was
// asked for, not the fixture's. One live suggestion request per new tconst; the
// answer is cached, so the second route of the same page is free and a title
// already seen in search costs no request at all.
- (void)runExtraRoute:(NSURLRequest *)request {
    NSString *route = ExtraRouteName(request);
    NSString *err = nil;
    NSData *body = nil;
    @try {
        if ([route isEqualToString:@"image-list"]) body = ImageListBody(request, &err);
        else if ([route isEqualToString:@"title-plot"]) body = TitlePlotBody(request, &err);
        else if ([route isEqualToString:@"moviegenre"]) body = MovieGenreBody(request, &err);
        else if ([route isEqualToString:@"keys"]) body = KeysBody(request, &err);
        else if ([route isEqualToString:@"name-filmography"]) body = NameFilmographyBody(request, &err);
        else if ([route isEqualToString:@"chart"]) body = ChartBody(request, &err);
        else if ([route isEqualToString:@"auth"]) body = AuthBody(request);
        else if ([route isEqualToString:@"user-empty"]) body = UserEmptyBody();
        else if ([route isEqualToString:@"watchlist"]) body = WatchlistBody(request);
        else if ([route isEqualToString:@"watchlist-head"]) body = UserEmptyBody();
        else if ([route isEqualToString:@"watchlist-add"]) body = WatchlistAddBody(request, &err);
        else if ([route isEqualToString:@"watchlist-remove"]) body = WatchlistRemoveBody(request);
        else if ([route isEqualToString:@"checkins"]) body = CheckinsBody(request);
        else if ([route isEqualToString:@"watchlist-list"]) body = WatchlistListBody(request);
        else if ([route isEqualToString:@"list-item"]) body = ListItemBody(request, &err);
        else if ([route isEqualToString:@"checkin-add"]) body = CheckinAddBody(request, &err);
        else if ([route isEqualToString:@"user-reviews"]) body = UserReviewsBody(request, &err);
        else if ([route isEqualToString:@"metacritic"]) body = MetacriticBody(request, &err);
        else if ([route isEqualToString:@"rating"]) body = RatingBody(request, &err);
        else if ([route isEqualToString:@"rating-history"]) body = RatingHistoryBody(request);
        else if ([route isEqualToString:@"recommendations"]) body = RecommendationsBody();
        else if ([route isEqualToString:@"tv-episodes"]) body = TvEpisodesBody(request, &err);
    } @catch (NSException *e) {
        LogException(@"extraServe", e);
        body = nil;
    }
    NSInteger status = body ? 200 : 404;
    if (!body) body = JSONErrorBody(err ? err : @"IMDb revival: no data");
    NSMutableDictionary *extra = [NSMutableDictionary dictionary];
    [extra setObject:(route ? route : @"(none)") forKey:@"route"];
    [extra setObject:[NSNumber numberWithInteger:status] forKey:@"served_status"];
    [extra setObject:[NSNumber numberWithUnsignedInteger:[body length]] forKey:@"served_bytes"];
    if (err) [extra setObject:err forKey:@"error"];
    ProbeLogRequest(request, @"serve", extra);
    [self postResult:[[[IMDBProtocolResult alloc] initWithBody:body
                                                          ctype:@"application/json"
                                                         status:status] autorelease]];
}

- (void)runNameRoute:(NSURLRequest *)request {
    NSString *nconst = NconstForRequest(request);
    NSString *err = nil;
    NSString *pid = nconst ? PersonIdForNconst(nconst) : nil;
    NSDictionary *person = pid ? FetchTmdbPerson(pid, &err) : nil;
    NSData *body = nil;
    NSInteger status = 200;
    NSString *route = IsNameAuxRequest(request) ? @"name-auxiliary" : @"name-maindetails";
    @try {
        if (person) {
            body = IsNameAuxRequest(request) ? NameAuxBody(nconst, person) : NameAppBody(nconst, person);
        }
    } @catch (NSException *e) {
        LogException(@"nameServe", e);
        body = nil;
    }
    if (!body) {
        status = 404;
        body = JSONErrorBody(err ? err : @"IMDb revival: name not found");
    }
    NSMutableDictionary *extra = [NSMutableDictionary dictionary];
    [extra setObject:route forKey:@"route"];
    [extra setObject:[NSNumber numberWithInteger:status] forKey:@"served_status"];
    [extra setObject:[NSNumber numberWithUnsignedInteger:[body length]] forKey:@"served_bytes"];
    if (nconst) [extra setObject:nconst forKey:@"nconst"];
    if (pid) [extra setObject:pid forKey:@"tmdb_person"];
    if (person) {
        [extra setObject:[person objectForKey:@"name"] forKey:@"name"];
        [extra setObject:[NSNumber numberWithUnsignedInteger:[[person objectForKey:@"knownFor"] count]] forKey:@"known_for"];
        [extra setObject:[NSNumber numberWithUnsignedInteger:[[person objectForKey:@"photos"] count]] forKey:@"photos"];
        [extra setObject:[NSNumber numberWithUnsignedInteger:[[person objectForKey:@"biography"] length]] forKey:@"bio_len"];
    }
    if (err) [extra setObject:err forKey:@"error"];
    ProbeLogRequest(request, @"serve", extra);
    [self postResult:[[[IMDBProtocolResult alloc] initWithBody:body
                                                          ctype:@"application/json"
                                                         status:status] autorelease]];
}

- (void)runTitleRoute:(NSURLRequest *)request {
    ProbeLogRequest(request, @"stage", [NSDictionary dictionaryWithObject:@"begin" forKey:@"stage"]);
    NSString *tconst = TconstForRequest(request);
    // fullcredits is often sent without the id; the page being opened is the
    // one the previous title route answered.
    BOOL fromRequest = ([tconst length] > 0);
    if (!tconst) tconst = LastTitleTconstIfFresh();

    NSInteger liveStatus = 0;
    NSString *liveErr = nil;
    // A title opened from a name page carries a synthetic id (tt99/tt98 + TMDB
    // id). Resolve it once; the page is still answered under the id it asked for.
    NSString *asked = tconst;
    NSString *real = tconst ? RealTconstFor(tconst) : nil;
    // A synthetic id with no IMDb id of its own still opens: TMDB answers by
    // the id inside it, so the page is built under the id the app asked for.
    NSString *key = [real length] ? real : tconst;
    NSDictionary *info = key ? FetchTitleInfo(key, &liveStatus, &liveErr) : nil;
    if (info && real && ![real isEqualToString:asked]) {
        NSMutableDictionary *m = [[info mutableCopy] autorelease];
        [m setObject:asked forKey:@"tconst"];
        [m setObject:real forKey:@"realTconst"];
        info = m;
    }
    if (tconst) SetLastTitleTconst(tconst);
    if (info) RememberProviders(asked, real, info);
    // An empty string here means the page is answered for its tconst alone —
    // never for the archived film.
    NSString *source = info ? TitleInfoSource() : @"blank";

    // Full cast is the only route that wants the real credit list, and TMDB is
    // the only source for characters and headshots: fetched here, once, and
    // kept with the rest of the entry so a second open is free.
    NSString *routeName = RouteNameForRequest(request);
    if (info && [routeName isEqualToString:@"fullcredits.json"] &&
        (![[info objectForKey:@"tmdbCast"] isKindOfClass:[NSArray class]] ||
         [[info objectForKey:@"tmdbMeta"] intValue] < kTmdbMetaVersion)) {
        NSString *tmdbErr = nil;
        NSMutableDictionary *tmdbMeta = nil;
        NSArray *tmdbCast = FetchTmdbCastMeta(tconst, &tmdbErr, &tmdbMeta);
        if ([tmdbCast count] || [tmdbMeta count]) {
            NSMutableDictionary *merged = [[info mutableCopy] autorelease];
            if ([tmdbCast count]) [merged setObject:tmdbCast forKey:@"tmdbCast"];
            if ([tmdbMeta count]) [merged addEntriesFromDictionary:tmdbMeta];
            [merged setObject:[NSNumber numberWithInt:kTmdbMetaVersion] forKey:@"tmdbMeta"];
            info = merged;
            [gTitleInfoLock lock];
            [gTitleInfo setObject:merged forKey:tconst];
            [gTitleInfoLock unlock];
            SaveTitleCacheToDisk(YES);
        } else if (tmdbErr) {
            liveErr = tmdbErr;
        }
    }

    // The trailer URLs are signed for about a day: renew them before building
    // the page, keeping the old entry (and the rest of the data) untouched.
    if (info && TrailerExpired(info)) {
        NSString *vt = [info objectForKey:@"realTconst"];
        if (![vt isKindOfClass:[NSString class]] || ![vt length]) vt = tconst;
        if ([vt isKindOfClass:[NSString class]] && [vt hasPrefix:@"tt"] && [vt length] != 12) {
            NSString *verr = nil;
            NSDictionary *vmeta = FetchImdbVideos(vt, &verr);
            if ([vmeta count]) {
                NSMutableDictionary *merged = [[info mutableCopy] autorelease];
                [merged addEntriesFromDictionary:vmeta];
                info = merged;
                [gTitleInfoLock lock];
                [gTitleInfo setObject:merged forKey:tconst];
                [gTitleInfoLock unlock];
                SaveTitleCacheToDisk(YES);
            } else if (verr) {
                liveErr = verr;
            }
        }
    }

    NSInteger status = 200;
    NSString *route = nil;
    NSString *ctype = nil;
    NSData *body = nil;
    @try {
        body = ServeRoute(request, info, &status, &route, &ctype);
    } @catch (NSException *e) {
        LogException(@"serve", e);
        body = nil;
        status = 500;
    }
    if (!body) body = [NSData data];

    NSMutableDictionary *extra = [NSMutableDictionary dictionary];
    [extra setObject:(route ? route : @"(none)") forKey:@"route"];
    [extra setObject:[NSNumber numberWithInteger:status] forKey:@"served_status"];
    [extra setObject:[NSNumber numberWithUnsignedInteger:[body length]] forKey:@"served_bytes"];
    [extra setObject:(source ? source : @"blank") forKey:@"title_source"];
    [extra setObject:(fromRequest ? @"request" : (tconst ? @"last" : @"none")) forKey:@"tconst_source"];
    if (tconst) [extra setObject:tconst forKey:@"tconst"];
    if (info) {
        if ([info objectForKey:@"title"]) [extra setObject:[info objectForKey:@"title"] forKey:@"title"];
        id stars = [info objectForKey:@"stars"];
        [extra setObject:[NSNumber numberWithUnsignedInteger:
                          ([stars isKindOfClass:[NSArray class]] ? [stars count] : 0)]
                  forKey:@"stars"];
        if ([info objectForKey:@"poster"]) [extra setObject:[info objectForKey:@"poster"] forKey:@"poster"];
        // The Overview and the banner: a length here proves the body carries text
        // and a wide image, not that they were drawn.
        id plot = [info objectForKey:@"plot"];
        if (![plot isKindOfClass:[NSString class]] || ![plot length]) {
            plot = [info objectForKey:@"overview"];
        }
        if ([plot isKindOfClass:[NSString class]]) {
            [extra setObject:[NSNumber numberWithUnsignedInteger:[plot length]] forKey:@"plot_len"];
        }
        if ([info objectForKey:@"overview"]) [extra setObject:@"tmdb" forKey:@"plot_source"];
        else if ([info objectForKey:@"plot"]) [extra setObject:@"live" forKey:@"plot_source"];
        if ([info objectForKey:@"backdrop"]) [extra setObject:@"backdrop" forKey:@"hero_image"];
        id pv = [info objectForKey:@"primaryVideos"];
        if ([pv isKindOfClass:[NSArray class]] && [pv count])
            [extra setObject:[NSNumber numberWithUnsignedInteger:[pv count]] forKey:@"primary_videos"];
    }
    if (liveErr) [extra setObject:liveErr forKey:@"live_error"];
    ProbeLogRequest(request, @"serve", extra);

    [self postResult:[[[IMDBProtocolResult alloc] initWithBody:body
                                                          ctype:ctype
                                                         status:status] autorelease]];
}

@end

// The definitive diagnostic: whatever throws, anywhere, gives us its name and
// reason instead of an empty SIGABRT report. iOS 6 crash logs drop both, and the
// throw happens asynchronously so no @try around the delivery can see it.
static void IMDBUncaughtHandler(NSException *e) {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    [d setObject:@"uncaught" forKey:@"event"];
    [d setObject:([e name] ? [e name] : @"?") forKey:@"name"];
    [d setObject:([e reason] ? [e reason] : @"?") forKey:@"reason"];
    NSString *stack = [[e callStackSymbols] componentsJoinedByString:@" | "];
    if ([stack length] > 2000) stack = [stack substringToIndex:2000];
    if (stack) [d setObject:stack forKey:@"stack"];
    [d setObject:ProbeISO8601() forKey:@"ts"];
    ProbeEmit(d);
}

// Every build changes the shape of the bodies we serve, but the app's own
// URLCache keeps the previous ones and answers a tap without ever asking us: the
// page then renders yesterday's payload and the tweak looks broken. Clear it
// once per build tag.
static void PurgeStaleURLCache(void) {
    // The marker has to live where the sandboxed app can actually write, or it is
    // never created and this purges on every launch: /Library is not writable
    // from the app (no purged-* file has ever existed there).
    NSString *markerDir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches"];
    NSString *marker = [markerDir stringByAppendingPathComponent:
                        [NSString stringWithFormat:@"imdb-purged-%@-%@", kBuildTag, Region()]];
    if (access([marker UTF8String], F_OK) == 0) return;
    // Lists built for another region (or an older build) go too.
    for (NSString *f in [NSArray arrayWithObjects:@"imdb-homecache.plist", @"imdb-comingsoon.plist", nil]) {
        [[NSFileManager defaultManager] removeItemAtPath:[markerDir stringByAppendingPathComponent:f] error:NULL];
    }
    // CFNetwork puts an app's URLCache at Library/Caches/<bundle-id>/Cache.db,
    // not at Library/Caches/URLCache: the old path never existed, so nothing was
    // ever purged and yesterday's bodies answered taps without asking us.
    NSMutableArray *dirs = [NSMutableArray array];
    NSString *bid = [[NSBundle mainBundle] bundleIdentifier];
    if ([bid length]) {
        [dirs addObject:[NSHomeDirectory() stringByAppendingPathComponent:
                         [NSString stringWithFormat:@"Library/Caches/%@", bid]]];
    }
    [dirs addObject:[NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches/URLCache"]];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSUInteger removed = 0;
    for (NSString *dir in dirs) {
        BOOL legacy = [dir hasSuffix:@"/URLCache"];
        for (NSString *item in [fm contentsOfDirectoryAtPath:dir error:NULL]) {
            // Only the cache database and its sidecars; the same directory holds
            // shader and snapshot caches that are none of our business.
            if (!legacy && ![item hasPrefix:@"Cache.db"]) continue;
            if ([fm removeItemAtPath:[dir stringByAppendingPathComponent:item] error:NULL]) removed++;
        }
    }
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    [d setObject:@"urlcache" forKey:@"event"];
    [d setObject:[NSNumber numberWithUnsignedInteger:removed] forKey:@"removed"];
    [d setObject:marker forKey:@"marker"];
    [d setObject:ProbeISO8601() forKey:@"ts"];
    ProbeEmit(d);
    [[NSFileManager defaultManager] createDirectoryAtPath:markerDir
                             withIntermediateDirectories:YES
                                              attributes:nil
                                                   error:NULL];
    [@"" writeToFile:marker atomically:YES encoding:NSUTF8StringEncoding error:NULL];
}

// The app parses the layout once and keeps it at
// Library/AppConfigDict-<version>.data, reading that before it asks again, so a
// new layout only appears one launch late. The marker goes in the container (the
// app cannot write /Library) and keys on the served file's size as well as the
// build tag, so swapping the variant in on the device purges without a rebuild.
static void PurgeStaleAppConfig(void) {
    NSString *caches = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Caches"];
    NSString *marker = [caches stringByAppendingPathComponent:@"imdb-config-purged"];
    NSFileManager *fm = [NSFileManager defaultManager];
    unsigned long long size = 0;
    for (NSString *f in [NSArray arrayWithObjects:@"app-config-ipad.json", @"app-config-iphone.json", nil]) {
        NSDictionary *attrs = [fm attributesOfItemAtPath:[kRoutesDir stringByAppendingPathComponent:f] error:NULL];
        size += [[attrs objectForKey:NSFileSize] unsignedLongLongValue];
    }
    NSString *sig = [NSString stringWithFormat:@"%@-%llu", kBuildTag, size];
    NSString *have = [NSString stringWithContentsOfFile:marker
                                               encoding:NSUTF8StringEncoding
                                                  error:NULL];
    if ([have isEqualToString:sig]) return;

    NSUInteger removed = 0;
    NSMutableArray *dirs = [NSMutableArray arrayWithObjects:
                            [NSHomeDirectory() stringByAppendingPathComponent:@"Library"],
                            caches, nil];
    for (NSString *dir in dirs) {
        for (NSString *item in [fm contentsOfDirectoryAtPath:dir error:NULL]) {
            if (![item hasPrefix:@"AppConfigDict"]) continue;
            if ([fm removeItemAtPath:[dir stringByAppendingPathComponent:item] error:NULL]) removed++;
        }
    }
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    [d setObject:@"appconfig" forKey:@"event"];
    [d setObject:[NSNumber numberWithUnsignedInteger:removed] forKey:@"removed"];
    [d setObject:sig forKey:@"sig"];
    [d setObject:marker forKey:@"marker"];
    [d setObject:[NSNumber numberWithBool:ConfigOff()] forKey:@"config_off"];
    [d setObject:ProbeISO8601() forKey:@"ts"];
    ProbeEmit(d);
    [fm createDirectoryAtPath:caches withIntermediateDirectories:YES attributes:nil error:NULL];
    [sig writeToFile:marker atomically:YES encoding:NSUTF8StringEncoding error:NULL];
}

// --- first launch: the one key the tweak needs --------------------------------
// The App Store app opens with no keys and no way to know it needs one, so the
// first launch asks for TMDB's key, checks it against TMDB, and saves it to
// the same com.imdbrevival.settings domain the Settings pane edits. Nothing
// else is asked for: IMDb's ratings and Metascore need no key now. "Later"
// leaves it for Settings; once dismissed, the wizard does not come back.
static void SettingStore(NSString *name, id value) {
    if (![name length]) return;
    NSString *path = @"/var/mobile/Library/Preferences/com.imdbrevival.settings.plist";
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    NSData *raw = [NSData dataWithContentsOfFile:path];
    if ([raw length]) {
        id root = [NSPropertyListSerialization propertyListWithData:raw
                                                           options:NSPropertyListMutableContainersAndLeaves
                                                            format:NULL
                                                             error:NULL];
        if ([root isKindOfClass:[NSMutableDictionary class]]) d = root;
    }
    if (value) [d setObject:value forKey:name];
    else [d removeObjectForKey:name];
    [d writeToFile:path atomically:YES];
    // Also through cfprefsd, so the Settings pane and this direct write never
    // disagree; APIKey() and the app's own defaults are the third copy, for a
    // sandbox that cannot reach the preferences file at all.
    CFPreferencesSetAppValue((CFStringRef)name, (CFPropertyListRef)value, CFSTR("com.imdbrevival.settings"));
    CFPreferencesAppSynchronize(CFSTR("com.imdbrevival.settings"));
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    if (value) [ud setObject:value forKey:name];
    else [ud removeObjectForKey:name];
    [ud synchronize];
    if (gKeys) { [gKeys release]; gKeys = nil; }
}

// 200 = the key works, 401/403 = TMDB refused it, 0 = no answer. Runs on a
// background thread (blocking on the network).
static NSInteger TmdbValidateKey(NSString *key) {
    if (![key length]) return 0;
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:
        [NSURL URLWithString:[NSString stringWithFormat:
            @"https://api.themoviedb.org/3/configuration?api_key=%@", SuggEscape(key)]]];
    [req setTimeoutInterval:10.0];
    [req setValue:@"IMDb Revival/1.9" forHTTPHeaderField:@"User-Agent"];
    NSInteger status = 0;
    NSString *err = nil;
    SendHTTPS(req, &status, NULL, &err);
    return status;
}

enum {
    IMDBSetupAsk = 0,
    IMDBSetupChecking,
    IMDBSetupBadKey,
    IMDBSetupNoAnswer,
    IMDBSetupSaved
};

@interface IMDBSetupWizard : NSObject <UIAlertViewDelegate> {
    NSString *pendingKey;
    NSInteger stage;
    BOOL started;
}
+ (IMDBSetupWizard *)shared;
- (void)start;
@end

static IMDBSetupWizard *gSetupWizard = nil;
static UIAlertView *gSetupAlert = nil;
static UIAlertView *gSetupChecking = nil;

@implementation IMDBSetupWizard

+ (IMDBSetupWizard *)shared {
    if (!gSetupWizard) gSetupWizard = [[IMDBSetupWizard alloc] init];
    return gSetupWizard;
}

- (void)dealloc {
    [pendingKey release];
    [super dealloc];
}

- (void)dismissCurrent {
    UIAlertView *old = gSetupAlert;
    UIAlertView *checking = gSetupChecking;
    gSetupAlert = nil;
    gSetupChecking = nil;
    if (old) {
        [old setDelegate:nil];
        [old dismissWithClickedButtonIndex:0 animated:NO];
    }
    if (checking) {
        [checking setDelegate:nil];
        [checking dismissWithClickedButtonIndex:0 animated:NO];
    }
}

// Past the wizard: start the sync service exactly as the launch did before,
// and redraw the home screen if a key has just arrived.
- (void)finish:(BOOL)reload {
    [self dismissCurrent];
    [pendingKey release];
    pendingKey = nil;
    SimklStart(NO);
    TraktStart(NO);
    if (reload) ReloadHomeScreen();
}

- (void)showAsk {
    stage = IMDBSetupAsk;
    [self dismissCurrent];
    UIAlertView *a = [[UIAlertView alloc] initWithTitle:@"IMDb Revival setup"
        message:@"Paste your free TMDB API key. Get one at themoviedb.org/settings/api "
                 @"(API key, v3 auth). You can also add it later in Settings > IMDb Revival."
       delegate:self cancelButtonTitle:@"Later" otherButtonTitles:@"Save", nil];
    if ([a respondsToSelector:@selector(setAlertViewStyle:)])
        a.alertViewStyle = UIAlertViewStylePlainTextInput;
    UITextField *f = nil;
    if ([a respondsToSelector:@selector(textFieldAtIndex:)]) f = [a textFieldAtIndex:0];
    if (!f && [a respondsToSelector:@selector(addTextFieldWithPlaceholder:)]) {
        [a performSelector:@selector(addTextFieldWithPlaceholder:) withObject:@"TMDB API key"];
    }
    if (f) {
        f.placeholder = @"TMDB API key";
        f.autocapitalizationType = UITextAutocapitalizationTypeNone;
        f.autocorrectionType = UITextAutocorrectionTypeNo;
        f.keyboardType = UIKeyboardTypeASCIICapable;
    }
    gSetupAlert = a;
    [a show];
    [a release];
}

- (void)showAlert:(NSString *)title message:(NSString *)message stage:(NSInteger)s {
    stage = s;
    [self dismissCurrent];
    UIAlertView *a = [[UIAlertView alloc] initWithTitle:title message:message
       delegate:self cancelButtonTitle:(s == IMDBSetupSaved ? @"OK" : @"Later")
       otherButtonTitles:(s == IMDBSetupSaved ? nil : @"Try again"), nil];
    gSetupAlert = a;
    [a show];
    [a release];
}

- (void)start {
    if (started) return;
    started = YES;
    if ([APIKey(@"TMDBAPIKey") length]) {
        // No wizard: the key is there; start the sync services at once so the
        // launch schedule is the same as before the wizard existed.
        SimklStart(NO);
        TraktStart(NO);
        return;
    }
    if ([[NSUserDefaults standardUserDefaults] boolForKey:@"SetupDismissed"]) {
        SimklStart(NO);
        TraktStart(NO);
        return;
    }
    [self showAsk];
}

- (void)validate:(NSString *)key {
    [self dismissCurrent];
    stage = IMDBSetupChecking;
    UIAlertView *checking = [[UIAlertView alloc] initWithTitle:@"Checking TMDB key…"
                                                       message:nil
                                                      delegate:nil
                                             cancelButtonTitle:nil
                                             otherButtonTitles:nil];
    gSetupChecking = checking;
    [checking show];
    [checking release];

    NSString *k = [key copy];
    dispatch_async(BackgroundQueue(), ^{
        @autoreleasepool {
            NSInteger status = TmdbValidateKey(k);
            dispatch_async(dispatch_get_main_queue(), ^{
                [k release];
                if (gSetupChecking) {
                    UIAlertView *c = gSetupChecking;
                    gSetupChecking = nil;
                    [c setDelegate:nil];
                    [c dismissWithClickedButtonIndex:0 animated:NO];
                }
                if (status == 200) {
                    SettingStore(@"TMDBAPIKey", pendingKey);
                    [self showAlert:@"TMDB connected"
                            message:@"IMDb Revival is ready. If a page still looks empty, "
                                     @"fully close IMDb and open it again."
                              stage:IMDBSetupSaved];
                } else if (status == 401 || status == 403) {
                    [self showAlert:@"TMDB didn't accept that key"
                            message:@"Check that you copied the API key (v3 auth) from "
                                     @"themoviedb.org/settings/api."
                              stage:IMDBSetupBadKey];
                } else {
                    [self showAlert:@"Couldn't reach TMDB"
                            message:@"Check this device's internet connection, then try again."
                              stage:IMDBSetupNoAnswer];
                }
            });
        }
    });
}

- (void)alertView:(UIAlertView *)alertView clickedButtonAtIndex:(NSInteger)index {
    // The system is dismissing this alert as the handler runs; forget it so
    // showing the next one never dismisses it a second time.
    if (alertView == gSetupAlert) gSetupAlert = nil;
    if (stage == IMDBSetupSaved) {
        [self finish:YES];
        return;
    }
    if (stage == IMDBSetupAsk) {
        if (index == 0) {
            [[NSUserDefaults standardUserDefaults] setBool:YES forKey:@"SetupDismissed"];
            [[NSUserDefaults standardUserDefaults] synchronize];
            [self finish:NO];
            return;
        }
        NSString *text = nil;
        if ([alertView respondsToSelector:@selector(textFieldAtIndex:)]) {
            UITextField *f = [alertView textFieldAtIndex:0];
            text = [f text];
        }
        text = [(text ? text : @"") stringByTrimmingCharactersInSet:
                [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if ([text length] < 10) {
            [self showAlert:@"That key looks too short"
                    message:@"Paste the API key (v3 auth) from themoviedb.org/settings/api."
                      stage:IMDBSetupBadKey];
            return;
        }
        [pendingKey release];
        pendingKey = [text copy];
        [self validate:text];
        return;
    }
    if (index == 0) {
        // Later / OK on a bad-key alert.
        if (stage == IMDBSetupBadKey || stage == IMDBSetupNoAnswer) {
            [[NSUserDefaults standardUserDefaults] setBool:YES forKey:@"SetupDismissed"];
            [[NSUserDefaults standardUserDefaults] synchronize];
        }
        [self finish:NO];
        return;
    }
    // Try again: ask for the key again.
    [self showAsk];
}

@end

%ctor {
    ProbeInit();
    NSSetUncaughtExceptionHandler(&IMDBUncaughtHandler);
    PurgeStaleURLCache();
    PurgeStaleAppConfig();
    InstallDataWrapperAccessorHooks();
    [NSURLProtocol registerClass:[IMDBServeProtocol class]];
    LogLoadContext();

    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    [d setObject:@"loaded" forKey:@"event"];
    [d setObject:kBuildTag forKey:@"build"];
    [d setObject:ProbeISO8601() forKey:@"ts"];
    [d setObject:[NSNumber numberWithInt:(int)getpid()] forKey:@"pid"];
    [d setObject:(getenv("HOME") ? [NSString stringWithUTF8String:getenv("HOME")] : @"(null)")
           forKey:@"home"];
    [d setObject:@"IMDBServeProtocol" forKey:@"protocol"];
    [d setObject:kRoutesDir forKey:@"routes"];
    ProbeEmit(d);

    // Live data: without this, sg.media-imdb.com and GraphQL fail -9824 inside
    // the app exactly as they do in E5 (§17). Loading it here is what makes
    // live search and live titles possible without repairing Substrate.
    NSString *tlsFail = LoadTLSFix();
    NSMutableDictionary *t = [NSMutableDictionary dictionary];
    [t setObject:@"tlsfix" forKey:@"event"];
    [t setObject:ProbeISO8601() forKey:@"ts"];
    [t setObject:[NSNumber numberWithInt:(int)getpid()] forKey:@"pid"];
    [t setObject:(tlsFail ? @"failed" : @"loaded") forKey:@"result"];
    if (tlsFail) [t setObject:tlsFail forKey:@"reason"];
    [t setObject:[NSNumber numberWithBool:TLSFixImageLoaded()] forKey:@"image"];
    ProbeEmit(t);

    // Off the fetch queue so a first import (one TMDB call per film) never
    // holds up a page; FetchHTTPS still runs one request at a time.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC), BackgroundQueue(), ^{
        @autoreleasepool {
            BeginStoreBatch();
            @try { SyncLetterboxd(); }
            @catch (NSException *e) { LogException(@"letterboxd", e); }
            @finally { EndStoreBatch(); }
            @try { TrimImageDisk(); }
            @catch (NSException *e) { LogException(@"imagedisk", e); }
        }
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 4 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        [[IMDBSetupWizard shared] start];
    });

    if (access([kLiveTestMark UTF8String], F_OK) == 0) {
        [[[[IMDBLiveTest alloc] init] autorelease] performSelectorInBackground:@selector(run:)
                                                                   withObject:nil];
    }
}

// Parser-side recording (§17): log the payload the auxiliary and homepage
// controllers actually receive, and what `pstr` resolves to. Hooks live in the
// app's own classes, so Foundation is never touched.
static NSString *DescribeValue(id v) {
    if (!v) return @"nil";
    if ([v isKindOfClass:[NSDictionary class]]) {
        NSArray *keys = [(NSDictionary *)v allKeys];
        NSArray *head = [keys count] > 12 ? [keys subarrayWithRange:NSMakeRange(0, 12)] : keys;
        return [NSString stringWithFormat:@"dict(%@)%@",
                [head componentsJoinedByString:@","],
                [keys count] > 12 ? @",..." : @""];
    }
    if ([v isKindOfClass:[NSArray class]]) {
        return [NSString stringWithFormat:@"array(%lu)", (unsigned long)[(NSArray *)v count]];
    }
    if ([v isKindOfClass:[NSString class]]) return [NSString stringWithFormat:@"string(%@)", v];
    return NSStringFromClass([v class]);
}

static void LogPayload(id obj, NSString *where) {
    if (!obj) return;
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    [d setObject:@"payload" forKey:@"event"];
    [d setObject:where forKey:@"where"];
    [d setObject:ProbeISO8601() forKey:@"ts"];
    [d setObject:[NSNumber numberWithInt:(int)getpid()] forKey:@"pid"];
    [d setObject:NSStringFromClass([obj class]) forKey:@"class"];
    [d setObject:[NSNumber numberWithBool:[obj isKindOfClass:[NSDictionary class]]] forKey:@"is_dict"];

    if ([obj isKindOfClass:[NSDictionary class]]) {
        NSDictionary *dict = (NSDictionary *)obj;
        NSArray *keys = [dict allKeys];
        [d setObject:[NSNumber numberWithUnsignedInteger:[keys count]] forKey:@"key_count"];
        [d setObject:[keys componentsJoinedByString:@","] forKey:@"keys"];
        id pstr = [dict objectForKey:@"pstr"];
        [d setObject:DescribeValue(pstr) forKey:@"pstr"];
        if ([pstr isKindOfClass:[NSDictionary class]]) {
            id img = [(NSDictionary *)pstr objectForKey:@"image"];
            if ([img isKindOfClass:[NSDictionary class]]) {
                id u = [(NSDictionary *)img objectForKey:@"url"];
                if ([u isKindOfClass:[NSString class]]) [d setObject:u forKey:@"pstr_image"];
            }
        }
        [d setObject:DescribeValue([dict objectForKey:@"sections"]) forKey:@"sections"];
        [d setObject:DescribeValue([dict objectForKey:@"widgets"]) forKey:@"widgets"];
        [d setObject:DescribeValue([dict objectForKey:@"data"]) forKey:@"data"];
    }
    ProbeEmit(d);
}

// IMDataWrapper is the parser's data path: it wraps a dictionary and serves
// objectForKey:/dictionaryForKey:/arrayForKey:/stringForKey:. Hooking it records
// what the layout asks for, per widget, without touching Foundation.
static NSMutableSet *gWrapSeen = nil;
static NSLock *gWrapLock = nil;

static void LogWrap(NSString *op, NSString *key, id value) {
    if (!key || ![key isKindOfClass:[NSString class]]) return;
    if (!gWrapSeen) {
        gWrapSeen = [[NSMutableSet alloc] init];
        gWrapLock = [[NSLock alloc] init];
    }
    NSString *sig = [NSString stringWithFormat:@"%@|%@", op, key];
    BOOL seen = NO;
    [gWrapLock lock];
    seen = [gWrapSeen containsObject:sig];
    if (!seen && [gWrapSeen count] < 600) [gWrapSeen addObject:sig];
    [gWrapLock unlock];
    if (seen) return;

    ProbeEmit([NSDictionary dictionaryWithObjectsAndKeys:
               @"lookup", @"event",
               op, @"op",
               key, @"key",
               DescribeValue(value), @"value",
               ProbeISO8601(), @"ts",
               [NSNumber numberWithInt:(int)getpid()], @"pid",
               nil]);
}

// armv7 encodes a no-argument object getter as "@8@0:4" and arm64 as "@16@0:8";
// matching the arm64 string meant this hooked nothing at all on the iPad. Match
// the shape instead: returns an object and takes no argument besides self/_cmd.
static BOOL IsNoArgObjectMethod(Method m) {
    const char *enc = method_getTypeEncoding(m);
    if (!enc || enc[0] != '@') return NO;
    if (enc[1] == '?') return NO;   // a block, not an accessor
    return method_getNumberOfArguments(m) == 2;
}

// Deep diagnostics live behind one marker file: the IMDataWrapper accessor
// swizzle (which walks the whole class list and swaps every subclass's
// no-argument getter) and the image delivery traces. Both are a lot of live IMP
// churn and log lines to answer a question the build is usually not asking, so
// they stay off unless /Library/IMDbRevival/accessorhooks exists. The name
// predates it gating more than the accessors; it is the same marker.
static NSString * const kAccessorHookMark = @"/Library/IMDbRevival/accessorhooks";

static BOOL LoggingEnabled(void) {
    static int enabled = -1;
    if (enabled < 0) {
        id v = [RevivalSettings() objectForKey:@"Logging"];
        enabled = ([v respondsToSelector:@selector(boolValue)] && [v boolValue]) ? 1 : 0;
    }
    return enabled == 1;
}

static BOOL DiagnosticsEnabled(void) {
    static int enabled = -1;
    if (enabled < 0) enabled = (access([kAccessorHookMark UTF8String], F_OK) == 0) ? 1 : 0;
    return enabled == 1;
}

static void InstallDataWrapperAccessorHooks(void) {
    if (!DiagnosticsEnabled()) {
        ProbeEmit([NSDictionary dictionaryWithObjectsAndKeys:
                   @"accessor-hooks", @"event",
                   [NSNumber numberWithInt:0], @"hooked",
                   @"marker absent", @"skipped",
                   ProbeISO8601(), @"ts",
                   nil]);
        return;
    }
    Class base = objc_getClass("IMDataWrapper");
    if (!base) { ProbeEmit([NSDictionary dictionaryWithObject:@"no IMDataWrapper class" forKey:@"event"]); return; }

    int total = objc_getClassList(NULL, 0);
    if (total <= 0) return;
    Class *classes = (Class *)malloc(sizeof(Class) * (size_t)total);
    total = objc_getClassList(classes, total);
    int hooked = 0;

    for (int i = 0; i < total; i++) {
        Class c = classes[i];
        BOOL isSub = NO;
        for (Class k = class_getSuperclass(c); k; k = class_getSuperclass(k)) {
            if (k == base) { isSub = YES; break; }
        }
        if (!isSub) continue;

        unsigned int mc = 0;
        Method *methods = class_copyMethodList(c, &mc);
        for (unsigned int j = 0; j < mc; j++) {
            Method m = methods[j];
            if (!IsNoArgObjectMethod(m)) continue;
            SEL sel = method_getName(m);
            IMP orig = method_getImplementation(m);
            NSString *op = [NSString stringWithFormat:@"%s.%s", class_getName(c), sel_getName(sel)];
            __block IMP origBlock = orig;
            __block SEL selBlock = sel;
            IMP repl = imp_implementationWithBlock(^id(id obj) {
                id v = ((id (*)(id, SEL))origBlock)(obj, selBlock);
                LogWrap(op, op, v);
                return v;
            });
            if (repl) { method_setImplementation(m, repl); hooked++; }
        }
        if (methods) free(methods);
    }
    if (classes) free(classes);
    ProbeEmit([NSDictionary dictionaryWithObjectsAndKeys:
               @"accessor-hooks", @"event",
               [NSNumber numberWithInt:hooked], @"hooked",
               ProbeISO8601(), @"ts",
               nil]);
}

%hook IMDataWrapper

- (id)initWithDictionary:(id)dict {
    if ([dict isKindOfClass:[NSDictionary class]]) {
        NSMutableDictionary *d = [NSMutableDictionary dictionary];
        [d setObject:@"wrap" forKey:@"event"];
        [d setObject:[[(NSDictionary *)dict allKeys] componentsJoinedByString:@","] forKey:@"keys"];
        [d setObject:[NSNumber numberWithUnsignedInteger:[(NSDictionary *)dict count]] forKey:@"key_count"];
        [d setObject:ProbeISO8601() forKey:@"ts"];
        [d setObject:[NSNumber numberWithInt:(int)getpid()] forKey:@"pid"];
        // What `pstr` actually resolves to, whenever it is present.
        id pstr = [(NSDictionary *)dict objectForKey:@"pstr"];
        if (pstr) {
            [d setObject:DescribeValue(pstr) forKey:@"pstr"];
            if ([pstr isKindOfClass:[NSDictionary class]]) {
                id img = [(NSDictionary *)pstr objectForKey:@"image"];
                if ([img isKindOfClass:[NSDictionary class]]) {
                    id u = [(NSDictionary *)img objectForKey:@"url"];
                    if ([u isKindOfClass:[NSString class]]) [d setObject:u forKey:@"pstr_image"];
                }
            }
        }
        ProbeEmit(d);
    }
    return %orig;
}

- (id)objectForKey:(id)key {
    id v = %orig;
    LogWrap(@"objectForKey", key, v);
    return v;
}

- (id)dictionaryForKey:(id)key {
    id v = %orig;
    LogWrap(@"dictionaryForKey", key, v);
    return v;
}

- (id)arrayForKey:(id)key {
    id v = %orig;
    LogWrap(@"arrayForKey", key, v);
    return v;
}

- (id)stringForKey:(id)key {
    id v = %orig;
    LogWrap(@"stringForKey", key, v);
    return v;
}

%end

%hook IMTabletConstPageAuxillaryViewController

- (void)setData:(id)data {
    LogPayload(data, @"aux-setData");
    %orig;
}

%end

%hook IMTabletTitlePageAuxillaryViewController

- (void)handleResponse:(id)response {
    LogPayload(response, @"aux-handleResponse");
    %orig;
}

// This is the method that aborted the app: it builds an NSSet from values in the
// payload, so a key we do not emit reads as nil. Log what it received and keep
// the exception from killing the process, so a thin answer degrades instead.
- (void)setTitleCreditsSummary:(id)value {
    LogPayload(value, @"aux-creditsSummary");
    @try {
        %orig;
    } @catch (NSException *e) {
        LogException(@"creditsSummary", e);
    }
}

%end

%hook IMTabletFrontPageViewController

- (void)setDataSource:(id)source {
    LogPayload(source, @"frontpage-setDataSource");
    %orig;
}

- (void)viewDidLoad {
    %orig;
    gFrontPage = self;
}

- (void)dealloc {
    if (gFrontPage == self) gFrontPage = nil;
    %orig;
}

%end

// `setWidgetData:` is never called on the poster widget, which leaves two very
// different worlds: the layout never builds the cell, or it builds it and never
// hands it data. This traces creation of every title-page view, so the log says
// which one it is without guessing.
%hook UIView

- (id)initWithFrame:(CGRect)frame {
    id view = %orig;
    NSString *cls = NSStringFromClass([self class]);
    if ([cls hasPrefix:@"IMTitlePage"]) {
        ProbeEmit([NSDictionary dictionaryWithObjectsAndKeys:
                   @"viewinit", @"event",
                   cls, @"class",
                   NSStringFromCGRect(frame), @"frame",
                   ProbeISO8601(), @"ts",
                   [NSNumber numberWithInt:(int)getpid()], @"pid", nil]);
    }
    return view;
}

%end

// The app draws images through AsyncImageView. If no image every arrives the
// question is whether a URL is ever set on one of these, or whether the widget
// data stops before it. Log both sides.
%hook AsyncImageView

- (void)setImageURL:(id)url {
    NSString *s = [url isKindOfClass:[NSURL class]] ? [(NSURL *)url absoluteString]
                 : ([url isKindOfClass:[NSString class]] ? url : nil);
    ProbeEmit([NSDictionary dictionaryWithObjectsAndKeys:
               @"asyncimage", @"event", @"setImageURL" , @"where",
               (s ? s : @"nil"), @"url",
               ProbeISO8601(), @"ts",
               [NSNumber numberWithInt:(int)getpid()], @"pid", nil]);
    %orig;
}

- (void)setImage:(id)image {
    NSString *cls = image ? NSStringFromClass([image class]) : @"nil";
    ProbeEmit([NSDictionary dictionaryWithObjectsAndKeys:
               @"asyncimage", @"event", @"setImage", @"where",
               cls, @"image",
               ProbeISO8601(), @"ts",
               [NSNumber numberWithInt:(int)getpid()], @"pid", nil]);
    %orig;
}

%end

// What the cast row is handed: keys plus the headshot URL, if any.
%hook IMTitlePagePersonRoleWidget

- (void)setWidgetData:(id)data {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    [d setObject:@"widgetdata" forKey:@"event"];
    [d setObject:@"IMTitlePagePersonRoleWidget" forKey:@"class"];
    [d setObject:ProbeISO8601() forKey:@"ts"];
    [d setObject:[NSNumber numberWithInt:(int)getpid()] forKey:@"pid"];
    if ([data isKindOfClass:[NSDictionary class]]) {
        [d setObject:[NSArray arrayWithArray:[(NSDictionary *)data allKeys]] forKey:@"keys"];
        id n = [(NSDictionary *)data objectForKey:@"name"];
        if ([n isKindOfClass:[NSDictionary class]]) {
            id nm = [(NSDictionary *)n objectForKey:@"name"];
            if ([nm isKindOfClass:[NSString class]]) [d setObject:nm forKey:@"person"];
            id img = [(NSDictionary *)n objectForKey:@"image"];
            if ([img isKindOfClass:[NSDictionary class]]) {
                id u = [(NSDictionary *)img objectForKey:@"url"];
                if ([u isKindOfClass:[NSString class]]) [d setObject:u forKey:@"image_url"];
            } else if (img) {
                [d setObject:NSStringFromClass([img class]) forKey:@"image_class"];
            }
        }
    } else if (data) {
        [d setObject:NSStringFromClass([data class]) forKey:@"data_class"];
    } else {
        [d setObject:@"nil" forKey:@"data_class"];
    }
    ProbeEmit(d);
    %orig;
}

%end

// App-only selectors used by the tap probes below; nothing here is a public
// header, so they are declared rather than imported.
@interface NSObject (IMTapProbe)
- (id)titleForIndexPath:(id)indexPath;
+ (id)titleControllerForTitle:(id)title;
- (id)rawType;
@end

// The front page builds this widget from the config layout, so "is it given data"
// and "does the payload carry data" are separate questions. Behind the same
// marker as the rest of the deep diagnostics.
%hook IMNowInTheatersWidget

- (void)setWidgetData:(id)data {
    if (DiagnosticsEnabled()) {
        NSMutableDictionary *d = [NSMutableDictionary dictionary];
        [d setObject:@"widgetdata" forKey:@"event"];
        [d setObject:@"IMNowInTheatersWidget" forKey:@"class"];
        [d setObject:ProbeISO8601() forKey:@"ts"];
        [d setObject:[NSNumber numberWithInt:(int)getpid()] forKey:@"pid"];
        if ([data isKindOfClass:[NSDictionary class]]) {
            [d setObject:[[(NSDictionary *)data allKeys] componentsJoinedByString:@","] forKey:@"keys"];
            [d setObject:DescribeValue([(NSDictionary *)data objectForKey:@"wideReleaseTitles"])
                  forKey:@"wideReleaseTitles"];
            [d setObject:DescribeValue([(NSDictionary *)data objectForKey:@"titles"]) forKey:@"titles"];
        } else if (data) {
            [d setObject:NSStringFromClass([data class]) forKey:@"data_class"];
            [d setObject:DescribeValue(data) forKey:@"data_value"];
        } else {
            [d setObject:@"nil" forKey:@"data_class"];
        }
        ProbeEmit(d);
    }
    %orig;
}

// Tapping a poster requests nothing at all (measured 4.32: no title route, no
// fullcredits after the tap), yet the handler disassembles to an unconditional
// [cell pushControllerForTitle:title animated:YES] via IMViewControllerFactory and
// -pushViewControllerInNextNav:animated:collection:indexPath: with collection and
// indexPath nil. These hooks pin down where it stops. Behind their own marker so
// the config work can be run without the accessor probe's noise.
- (void)collectionView:(id)collectionView didSelectItemAtIndexPath:(id)indexPath {
    if (access("/Library/IMDbRevival/taphooks", F_OK) == 0) {
        NSMutableDictionary *d = [NSMutableDictionary dictionary];
        [d setObject:@"taphook" forKey:@"event"];
        [d setObject:@"inth.didSelect" forKey:@"where"];
        [d setObject:ProbeISO8601() forKey:@"ts"];
        [d setObject:[NSNumber numberWithInt:(int)getpid()] forKey:@"pid"];
        if ([indexPath respondsToSelector:@selector(section)]) {
            [d setObject:[NSNumber numberWithInteger:(NSInteger)[indexPath section]] forKey:@"section"];
        }
        if ([indexPath respondsToSelector:@selector(row)]) {
            [d setObject:[NSNumber numberWithInteger:(NSInteger)[indexPath row]] forKey:@"row"];
        }
        id title = [(id)self titleForIndexPath:indexPath];
        [d setObject:(title ? NSStringFromClass([title class]) : @"nil") forKey:@"title_class"];
        if ([title respondsToSelector:@selector(identifier)]) {
            id ident = [title identifier];
            [d setObject:(ident ? [ident description] : @"nil") forKey:@"identifier"];
        }
        [d setObject:[NSNumber numberWithBool:
                      [self respondsToSelector:@selector(pushControllerForTitle:animated:)]]
              forKey:@"widget_has_push"];
        // What the title carries, and what the factory makes of it. Measured on
        // the binary first: +titleControllerForTitle: branches on device idiom
        // only, and +[IMTabletTitlePageViewController titleControllerWithTitle:]
        // is just alloc + initWithTitle:, so a nil controller should be
        // impossible. This line proves or disproves that at runtime.
        if ([title respondsToSelector:@selector(rawType)]) {
            id rt = [(id)title rawType];
            [d setObject:(rt ? [rt description] : @"nil") forKey:@"rawType"];
        }
        Class factory = NSClassFromString(@"IMViewControllerFactory");
        [d setObject:(factory ? @"yes" : @"no") forKey:@"factory_found"];
        if (factory) {
            id vc = [factory titleControllerForTitle:title];
            [d setObject:(vc ? NSStringFromClass([vc class]) : @"nil") forKey:@"factory_controller"];
        }
        ProbeEmit(d);
    }
    %orig;
}

- (void)posterInfoButtonTapped:(id)sender {
    if (access("/Library/IMDbRevival/taphooks", F_OK) == 0) {
        NSMutableDictionary *d = [NSMutableDictionary dictionary];
        [d setObject:@"taphook" forKey:@"event"];
        [d setObject:@"inth.posterInfo" forKey:@"where"];
        [d setObject:ProbeISO8601() forKey:@"ts"];
        [d setObject:[NSNumber numberWithInt:(int)getpid()] forKey:@"pid"];
        ProbeEmit(d);
    }
    %orig;
}

%end

// The poster widget never requests its image, so log what it is actually handed:
// an empty/nil data object means the response never reached it, a populated one
// means the widget is gated on something else.
%hook IMTitlePagePosterWidget

// The gate is `[self posterForConst:data] != nil`, and `posterForConst:` is
// `[data image]`. When it says NO no instance exists and `setWidgetData:` below
// never fires, so log the verdict here. Never forced: no image means no poster.
+ (BOOL)shouldShowWidgetWithData:(id)data widgetArgs:(id)args {
    BOOL r = %orig;
    id img = nil;
    @try {
        if ([data respondsToSelector:@selector(image)]) img = [data performSelector:@selector(image)];
    } @catch (NSException *e) {
        LogException(@"posterShouldShow", e);
    }
    NSMutableDictionary *d = [NSMutableDictionary dictionaryWithObjectsAndKeys:
                              @"posterwidget", @"event", @"shouldShow", @"where",
                              ProbeISO8601(), @"ts",
                              [NSNumber numberWithInt:(int)getpid()], @"pid",
                              (data ? NSStringFromClass([data class]) : @"nil"), @"data_class",
                              [NSNumber numberWithBool:r], @"result",
                              (img ? NSStringFromClass([img class]) : @"nil"), @"image_class", nil];
    if ([img respondsToSelector:@selector(url)]) {
        id u = [img performSelector:@selector(url)];
        if ([u isKindOfClass:[NSString class]]) [d setObject:u forKey:@"image_url"];
    }
    ProbeEmit(d);
    return r;
}

- (void)setWidgetData:(id)data {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    [d setObject:@"widgetdata" forKey:@"event"];
    [d setObject:@"IMTitlePagePosterWidget" forKey:@"class"];
    [d setObject:ProbeISO8601() forKey:@"ts"];
    [d setObject:[NSNumber numberWithInt:(int)getpid()] forKey:@"pid"];
    if ([data isKindOfClass:[NSDictionary class]]) {
        [d setObject:[NSArray arrayWithArray:[(NSDictionary *)data allKeys]] forKey:@"keys"];
        id img = [(NSDictionary *)data objectForKey:@"image"];
        if ([img isKindOfClass:[NSDictionary class]]) {
            id u = [(NSDictionary *)img objectForKey:@"url"];
            if ([u isKindOfClass:[NSString class]]) [d setObject:u forKey:@"image_url"];
        }
    } else if (data) {
        [d setObject:NSStringFromClass([data class]) forKey:@"data_class"];
    } else {
        [d setObject:@"nil" forKey:@"data_class"];
    }
    ProbeEmit(d);
    %orig;
}

%end

// The Overview section is drawn by IMTitlePagePlotSummaryWidget, whose text comes
// from `plotToShowForData:`. That data object is an IMTitleMaindetails* model and
// the widget reads `plotOutline` / `bestPlot` off it, so "nothing in the section"
// is one of three things — a dict where a model was expected, a model whose
// fields are empty, or a widget that never gets data or is hidden. Log all three
// so the next build is aimed rather than guessed.
// Short key list for the log: the difference between "the model reads a key we
// never write" and "the model reads a dictionary that is nil" is one line.
static NSString *ProbeKeys(id v) {
    if (!v) return @"nil";
    if (![v isKindOfClass:[NSDictionary class]]) return NSStringFromClass([v class]);
    NSArray *keys = [[(NSDictionary *)v allKeys] sortedArrayUsingSelector:@selector(compare:)];
    if ([keys count] > 24) keys = [keys subarrayWithRange:NSMakeRange(0, 24)];
    return [NSString stringWithFormat:@"dict(%lu):%@", (unsigned long)[(NSDictionary *)v count],
            [keys componentsJoinedByString:@","]];
}

// Does this data object hold any plot text under either name the model uses?
// `plotOutline` is a string, `bestPlot` is normally a dictionary; a raw widget
// dictionary carries the text under `plot`.
static BOOL PlotWidgetHasText(id data) {
    if (!data) return NO;
    NSArray *sels = [NSArray arrayWithObjects:@"plotOutline", @"bestPlot", nil];
    for (NSString *name in sels) {
        SEL s = NSSelectorFromString(name);
        if (![data respondsToSelector:s]) continue;
        id v = [data performSelector:s];
        if ([v isKindOfClass:[NSString class]] && [(NSString *)v length]) return YES;
        if ([v isKindOfClass:[NSDictionary class]]) {
            id o = [(NSDictionary *)v objectForKey:@"outline"];
            if (![o isKindOfClass:[NSString class]]) o = [(NSDictionary *)v objectForKey:@"summary"];
            if ([o isKindOfClass:[NSString class]] && [o length]) return YES;
        }
    }
    if ([data isKindOfClass:[NSDictionary class]]) {
        id p = [(NSDictionary *)data objectForKey:@"plot"];
        if (![p isKindOfClass:[NSString class]]) p = [(NSDictionary *)data objectForKey:@"outline"];
        if ([p isKindOfClass:[NSString class]] && [p length]) return YES;
    }
    return NO;
}

%hook IMTitlePagePlotSummaryWidget

// The gate is a CLASS method (`+shouldShowWidgetWithData:widgetArgs:`), and it is
// what decides whether an instance is ever created: with it returning NO there is
// no `setWidgetData:`, no text block, and an empty section with a header — which
// is exactly what the screen showed while every payload carried the synopsis. It
// reads `bestPlot`, `tagline`, `plotOutline` and `hasMorePlot` off the data
// object; when that object is not the maindetails model, the sends raise and the
// section is dropped. Log the verdict and keep the section when text is there.
+ (BOOL)shouldShowWidgetWithData:(id)data widgetArgs:(id)args {
    BOOL r = NO;
    @try {
        r = %orig;
    } @catch (NSException *e) {
        LogException(@"plotShouldShow", e);
        r = NO;
    }
    BOOL has = PlotWidgetHasText(data);
    ProbeEmit([NSDictionary dictionaryWithObjectsAndKeys:
               @"plotwidget", @"event", @"shouldShow", @"where",
               ProbeISO8601(), @"ts",
               [NSNumber numberWithInt:(int)getpid()], @"pid",
               (data ? NSStringFromClass([data class]) : @"nil"), @"data_class",
               [NSNumber numberWithBool:r], @"result",
               [NSNumber numberWithBool:has], @"has_text", nil]);
    // What the model resolves against: `rawData` is the whole body, `responseData`
    // is `rawData[keyForDataDictionaryInResponse]` — the dictionary every title
    // getter reads. Log both shapes so a key mismatch is visible, not inferred.
    NSMutableDictionary *shape = [NSMutableDictionary dictionaryWithObjectsAndKeys:
                                  @"plotwidget", @"event", @"shape", @"where",
                                  ProbeISO8601(), @"ts",
                                  [NSNumber numberWithInt:(int)getpid()], @"pid", nil];
    if ([data respondsToSelector:@selector(rawData)]) {
        [shape setObject:ProbeKeys([data performSelector:@selector(rawData)]) forKey:@"rawData"];
    }
    if ([data respondsToSelector:@selector(responseData)]) {
        id rd = [data performSelector:@selector(responseData)];
        [shape setObject:ProbeKeys(rd) forKey:@"responseData"];
        if ([rd isKindOfClass:[NSDictionary class]]) {
            id plot = [(NSDictionary *)rd objectForKey:@"plot"];
            id best = [(NSDictionary *)rd objectForKey:@"best_plot"];
            [shape setObject:ProbeKeys(plot) forKey:@"plot"];
            [shape setObject:ProbeKeys(best) forKey:@"best_plot"];
            if ([plot isKindOfClass:[NSDictionary class]]) {
                id o = [(NSDictionary *)plot objectForKey:@"outline"];
                [shape setObject:([o isKindOfClass:[NSString class]]
                                  ? [NSNumber numberWithUnsignedInteger:[o length]] : ProbeKeys(o))
                          forKey:@"plot_outline"];
            }
        }
    }
    if ([data respondsToSelector:@selector(plotOutline)]) {
        id p = [data performSelector:@selector(plotOutline)];
        [shape setObject:([p isKindOfClass:[NSString class]]
                          ? [NSNumber numberWithUnsignedInteger:[p length]] : ProbeKeys(p))
                  forKey:@"plotOutline"];
    }
    ProbeEmit(shape);

    if (has && !r) return YES;
    return r;
}

- (void)setWidgetData:(id)data {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    [d setObject:@"plotwidget" forKey:@"event"];
    [d setObject:@"setWidgetData" forKey:@"where"];
    [d setObject:ProbeISO8601() forKey:@"ts"];
    [d setObject:[NSNumber numberWithInt:(int)getpid()] forKey:@"pid"];
    [d setObject:(data ? NSStringFromClass([data class]) : @"nil") forKey:@"data_class"];
    if ([data respondsToSelector:@selector(plotOutline)]) {
        id p = [data performSelector:@selector(plotOutline)];
        if ([p isKindOfClass:[NSString class]]) {
            [d setObject:[NSNumber numberWithUnsignedInteger:[p length]] forKey:@"plotOutline_len"];
        } else {
            [d setObject:(p ? NSStringFromClass([p class]) : @"nil") forKey:@"plotOutline_class"];
        }
    } else {
        [d setObject:@"absent" forKey:@"plotOutline_class"];
    }
    if ([data respondsToSelector:@selector(bestPlot)]) {
        id b = [data performSelector:@selector(bestPlot)];
        if ([b isKindOfClass:[NSString class]]) {
            [d setObject:[NSNumber numberWithUnsignedInteger:[b length]] forKey:@"bestPlot_len"];
        } else {
            [d setObject:(b ? NSStringFromClass([b class]) : @"nil") forKey:@"bestPlot_class"];
        }
    }
    ProbeEmit(d);
    %orig;
}

+ (id)plotToShowForData:(id)data widgetArgs:(id)args {
    id v = %orig;
    NSMutableDictionary *d = [NSMutableDictionary dictionaryWithObjectsAndKeys:
                              @"plotwidget", @"event", @"plotToShow", @"where",
                              ProbeISO8601(), @"ts",
                              [NSNumber numberWithInt:(int)getpid()], @"pid", nil];
    if ([v isKindOfClass:[NSString class]]) {
        [d setObject:[NSNumber numberWithUnsignedInteger:[v length]] forKey:@"value_len"];
    } else {
        [d setObject:(v ? NSStringFromClass([v class]) : @"nil") forKey:@"value_class"];
    }
    ProbeEmit(d);
    return v;
}

%end

// The title page's model is IMTitleMaindetailsAggregatedResponse, which is a
// container with two halves: `app` (the maindetails body) and `zulu` (the
// title-auxiliary body, fetched by -[IMDbEngine zuluDetailsForTitle:] from the
// template path named in the app config). Its getters delegate —
// `-plotOutline` and `-bestPlot` to `[self zulu]`, `-hasMorePlot` to `[self app]`
// — so when the zulu half is missing or carries no synopsis the Overview has no
// text at all, even though the app half is full of it. These getters look in the
// half that should have it first, then the other one.
static id PlotValueFromHalves(id object, NSString *selectorName) {
    if (!object) return nil;
    SEL sel = NSSelectorFromString(selectorName);
    NSArray *halves = [NSArray arrayWithObjects:
                       ([object respondsToSelector:@selector(zulu)] ? [object performSelector:@selector(zulu)] : nil),
                       ([object respondsToSelector:@selector(app)] ? [object performSelector:@selector(app)] : nil),
                       nil];
    for (id half in halves) {
        if (![half respondsToSelector:sel]) continue;
        id v = [half performSelector:sel];
        if ([v isKindOfClass:[NSString class]] && [(NSString *)v length]) {
            ProbeEmit([NSDictionary dictionaryWithObjectsAndKeys:
                       @"plotwidget", @"event", @"halfText", @"where",
                       ProbeISO8601(), @"ts",
                       [NSNumber numberWithInt:(int)getpid()], @"pid",
                       selectorName, @"selector",
                       ([v isKindOfClass:[NSString class]]
                        ? [NSNumber numberWithUnsignedInteger:[(NSString *)v length]] : @"not-a-string"), @"len",
                       nil]);
            return v;
        }
        if (v && ![v isKindOfClass:[NSString class]] && [v respondsToSelector:@selector(objectForKey:)]) {
            id outline = [(NSDictionary *)v objectForKey:@"outline"];
            if (![outline isKindOfClass:[NSString class]]) outline = [(NSDictionary *)v objectForKey:@"summary"];
            if ([outline isKindOfClass:[NSString class]] && [outline length]) return v;
        }
    }
    return nil;
}

// Name page "All Filmography" never appeared on 4.50 although known_for was
// parsed. Log the gate's verdict and what it counted.
%hook IMNamePageAllFilmographyWidget
+ (BOOL)shouldShowWidgetWithData:(id)data widgetArgs:(id)args {
    BOOL r = NO;
    @try {
        r = %orig;
    } @catch (NSException *e) {
        LogException(@"flmShouldShow", e);
    }
    NSUInteger n = 0;
    id app = nil;
    @try {
        if ([data respondsToSelector:@selector(knownFor)]) n = [[data performSelector:@selector(knownFor)] count];
        if ([data respondsToSelector:@selector(app)]) app = [data performSelector:@selector(app)];
    } @catch (NSException *e) { LogException(@"flmProbe", e); }
    ProbeEmit([NSDictionary dictionaryWithObjectsAndKeys:
               @"flmwidget", @"event", @"shouldShow", @"where", ProbeISO8601(), @"ts",
               [NSNumber numberWithBool:r], @"result",
               [NSNumber numberWithUnsignedInteger:n], @"known_for",
               (data ? NSStringFromClass([data class]) : @"nil"), @"data_class",
               (app ? NSStringFromClass([app class]) : @"nil"), @"app_class", nil]);
    return r;
}
%end

// Tapping a photo opened nothing on 4.50. Trace the tap to the viewer.
%hook IMTitlePagePhotosWidget
- (void)collectionView:(id)cv didSelectItemAtIndexPath:(id)ip {
    ProbeEmit([NSDictionary dictionaryWithObjectsAndKeys:
               @"photostap", @"event", @"didSelect", @"where", ProbeISO8601(), @"ts",
               [NSNumber numberWithInteger:[(NSIndexPath *)ip row]], @"item",
               [NSNumber numberWithInteger:[(NSIndexPath *)ip section]], @"section", nil]);
    @try {
        %orig;
    } @catch (NSException *e) {
        LogException(@"photosTap", e);
    }
}
%end

%hook IMPhotoContainerViewController
+ (id)photoViewerForPhotos:(id)photos initialIndex:(NSInteger)i forConst:(id)c nextResponder:(id)nr pageTypeId:(id)pt {
    id v = %orig;
    ProbeEmit([NSDictionary dictionaryWithObjectsAndKeys:
               @"photostap", @"event", @"viewer", @"where", ProbeISO8601(), @"ts",
               [NSNumber numberWithUnsignedInteger:[photos respondsToSelector:@selector(count)] ? [photos count] : 0], @"photos",
               (c ? NSStringFromClass([c class]) : @"nil"), @"const_class",
               (nr ? NSStringFromClass([nr class]) : @"nil"), @"next_responder",
               (v ? NSStringFromClass([v class]) : @"nil"), @"result", nil]);
    return v;
}
%end

// All Charts is a fixed list of collage tiles set in -init. Two have no source
// any more: Best Picture Winners (/feature/best_picture) and DVD Bestsellers
// (Amazon). They are dropped, and Your History, which reads the app's own
// local browse history and needs no sign-in, takes their place.
// Credit on the app's About screen (side bar > More > About): small footer text
// under the version section, no link.
@interface NSObject (IMRevivalAbout)
- (void)setFooterTitle:(NSString *)title;
@end

%hook AboutController
- (void)addVersionToSection:(id)section {
    %orig;
    if ([section respondsToSelector:@selector(setFooterTitle:)]) {
        [section setFooterTitle:[NSString stringWithFormat:
            @"IMDb Revival %@ \u00b7 made with \u2665 by kerthmfy", kBuildTag]];
    }
}
%end

// Metascore: IMDb's GraphQL has the score but not the critic count. Show the box on the
// score alone, and while it draws, say "on Metacritic" instead of
// "0 critic reviews".
@interface NSObject (IMRevivalMetascore)
- (id)metacriticInfo;
- (id)score;
- (id)reviewCount;
@end

static BOOL gMetascoreNoCount = NO;

// Watch Now box over the banner: built for Amazon Instant Video, it now says
// where the title streams in your region. The text swap is scoped to the one
// synchronous call that builds it; the Amazon icon is hidden and a tap does
// nothing (it would launch the Amazon app with an ASIN we do not have).
static NSString *gWatchLine = nil;

static BOOL ShowWhereToWatch(void) {
    id v = [RevivalSettings() objectForKey:@"WhereToWatch"];
    return v ? [v boolValue] : YES;
}

// Coming Soon's header appends "(<country>)" when the list's country differs
// from the user's; the app fell back to "US" for any country outside its own
// short list. The list is ours now and follows Settings > Region, and the
// header always names it: "Coming Soon (PH)".
%hook IMDbEngine
- (id)comingSoonRegion { return Region(); }
%end

%hook PreferencesManager
+ (BOOL)isUserRegionDifferentThanRegion:(id)region {
    if ([region isKindOfClass:[NSString class]] && [region isEqualToString:Region()]) return YES;
    return %orig;
}
%end

%hook IMTitlePageWatchAvailabilityWidget
+ (BOOL)isPrimeAvailableTitle:(id)title {
    if (ShowWhereToWatch() && ProvidersLine(title)) return YES;
    return %orig;
}
+ (void)setLeftText:(id)left andRightText:(id)right forData:(id)data widgetArgs:(id)args {
    gWatchLine = ProvidersLine(data);
    %orig;
    gWatchLine = nil;
}
- (void)setWidgetData:(id)data {
    %orig;
    if (ShowWhereToWatch() && ProvidersLine(data)) {
        // The Amazon icon, and the > arrow: there is nothing to open.
        for (NSString *sel in [NSArray arrayWithObjects:@"iconView", @"accessoryImageView", nil]) {
            if (![self respondsToSelector:NSSelectorFromString(sel)]) continue;
            UIView *v = [self performSelector:NSSelectorFromString(sel)];
            if ([v isKindOfClass:[UIView class]]) {
                [v setHidden:YES];
                [v removeFromSuperview];
            }
        }
    }
}
- (BOOL)widgetCanBeSelected {
    id t = [self respondsToSelector:@selector(titleItem)] ? [self performSelector:@selector(titleItem)] : nil;
    if (ProvidersLine(t)) return NO;
    return %orig;
}
- (void)widgetWasSelected {
    id t = [self respondsToSelector:@selector(titleItem)] ? [self performSelector:@selector(titleItem)] : nil;
    if (ProvidersLine(t)) return;
    %orig;
}
%end

%hook IMTitlePageMetascoreWidget
+ (BOOL)shouldShowWidgetWithData:(id)data widgetArgs:(id)args {
    BOOL shown = %orig;
    if (shown) return YES;
    id info = [data respondsToSelector:@selector(metacriticInfo)] ? [data metacriticInfo] : nil;
    return [info respondsToSelector:@selector(score)] && [[info score] integerValue] > 0;
}

- (void)setWidgetData:(id)data {
    id info = [data respondsToSelector:@selector(metacriticInfo)] ? [data metacriticInfo] : nil;
    gMetascoreNoCount = [info respondsToSelector:@selector(reviewCount)] && [[info reviewCount] integerValue] == 0;
    %orig;
    gMetascoreNoCount = NO;
}

- (id)accessibilityLabel {
    gMetascoreNoCount = YES;
    id r = %orig;
    gMetascoreNoCount = NO;
    return r;
}
%end

// The widget's second line is built through RichTextBlockBuilder; while the
// Metascore box draws without a critic count, "0 critic reviews" becomes
// "on Metacritic". (The app's GetLocalizedString does not go through NSBundle
// for every key, so the text itself is the reliable place.)
static NSString *MetascoreLine(NSString *text) {
    if (gWatchLine && [text isKindOfClass:[NSString class]] &&
        [text rangeOfString:@"Amazon Prime Instant Video"].location != NSNotFound) return gWatchLine;
    if (gMetascoreNoCount && [text isKindOfClass:[NSString class]] &&
        [text rangeOfString:@"critic review"].location != NSNotFound) return @"on Metacritic";
    return text;
}

%hook RichTextBlockBuilder
- (id)appendText:(NSString *)text fontPoints:(float)points bold:(BOOL)bold color:(id)color {
    return %orig(MetascoreLine(text), points, bold, color);
}
- (id)appendText:(NSString *)text size:(int)size bold:(BOOL)bold color:(id)color {
    return %orig(MetascoreLine(text), size, bold, color);
}
%end


// "Share my rating" posted to the Twitter and Facebook accounts iOS 6 knew;
// both are gone. Hide the switch and its label on the rating screen and never
// open the share sheet after saving.
// The switch sits inside a container, so search the whole tree; its label is
// the rich-text view beside it in the same container.
static void HideShareRow(UIView *root) {
    for (UIView *v in [root subviews]) {
        if ([v isKindOfClass:[UISwitch class]]) {
            [v setHidden:YES];
            for (UIView *sib in [[v superview] subviews]) {
                CGRect a = [sib frame], b = [v frame];
                if (sib != v && [sib respondsToSelector:@selector(textBlock)] &&
                    a.origin.y + a.size.height > b.origin.y &&
                    a.origin.y < b.origin.y + b.size.height) [sib setHidden:YES];
            }
        } else {
            HideShareRow(v);
        }
    }
}

%hook TitleRatingController
- (void)viewDidLoad {
    %orig;
    HideShareRow([(UIViewController *)self view]);
}
- (void)resizeSubviews {
    %orig;
    HideShareRow([(UIViewController *)self view]);
}
%end

%hook PreferencesManager
- (BOOL)shareTitleRatings {
    return NO;
}
%end

// iPhone: Top Box Office rows. The cell formats `gross` and `weekend` and
// searches the result; TMDB has no grosses, so a row without them crashed the
// app (nil argument to -rangeOfString:). Without them it is a plain title row.
%hook IMPosterTableViewCell
- (void)applyBoxOfficeItem:(id)item {
    if ([item respondsToSelector:@selector(gross)] && ![item performSelector:@selector(gross)] &&
        [item respondsToSelector:@selector(title)] && [self respondsToSelector:@selector(applyTitle:)]) {
        [self performSelector:@selector(applyTitle:) withObject:[item performSelector:@selector(title)]];
        return;
    }
    %orig;
}
%end

// iPhone menus (Home, Movies, TV, Celebs) are built in code. Rows whose source
// is gone are taken out by their ref tag, then any section left empty.
//   sh showtimes, feat featured lists / articles, dvd dvdbs DVD & Blu-ray,
//   bpw Best Picture Winners, tvt On Tonight, tvr Episode Recaps,
//   fmi Photo Galleries, brn Born Today, brth Birthdays, bd Message Boards,
//   not Notifications (push is gone).
@interface NSObject (IMDBMenuRows)
- (id)sectionControllerAtIndex:(NSUInteger)i;
- (void)removeSectionControllerAtIndex:(NSUInteger)i;
- (NSArray *)cellControllers;
- (void)removeCellControllerAtIndex:(NSUInteger)i;
@end

static void StripDeadMenuRows(id controller) {
    static NSSet *dead = nil;
    if (!dead) dead = [[NSSet alloc] initWithObjects:@"sh", @"feat", @"dvd", @"dvdbs", @"bpw", @"tvt", @"tvr",
                       @"fmi", @"brn", @"brth", @"bd", @"not", nil];
    id ds = [controller respondsToSelector:@selector(dataSource)] ? [controller performSelector:@selector(dataSource)] : nil;
    if (![ds respondsToSelector:@selector(sectionControllerAtIndex:)]) return;
    @try {
        NSInteger sections = (NSInteger)[ds count];
        for (NSInteger si = sections - 1; si >= 0; si--) {
            id sec = [ds sectionControllerAtIndex:(NSUInteger)si];
            NSArray *cells = [sec respondsToSelector:@selector(cellControllers)] ? [sec cellControllers] : nil;
            for (NSInteger ci = (NSInteger)[cells count] - 1; ci >= 0; ci--) {
                id cell = [cells objectAtIndex:(NSUInteger)ci];
                id tag = [cell respondsToSelector:@selector(refTagFragment)] ? [cell performSelector:@selector(refTagFragment)] : nil;
                if ([tag isKindOfClass:[NSString class]] && [dead containsObject:tag])
                    [sec removeCellControllerAtIndex:(NSUInteger)ci];
            }
            if ([cells count] && [sec respondsToSelector:@selector(count)] && [sec count] == 0)
                [ds removeSectionControllerAtIndex:(NSUInteger)si];
        }
    } @catch (NSException *e) { LogException(@"menu", e); }
    if ([controller respondsToSelector:@selector(tableView)]) [[controller performSelector:@selector(tableView)] reloadData];
}

%hook HomeController
- (void)setUpTableContent {
    %orig;
    StripDeadMenuRows(self);
}
// Movies, TV and Celebs are subclasses; only the home screen itself counts.
- (void)viewDidLoad {
    %orig;
    if ([self class] == objc_getClass("HomeController")) gFrontPage = self;
}
- (void)dealloc {
    if (gFrontPage == self) gFrontPage = nil;
    %orig;
}
// Top, Movie, TV and Celebrity News: there is no news source.
- (void)addNewsTeaserToSection:(id)section forChannel:(id)channel withHeader:(id)header {
}
%end
%hook MoviesHomeController
- (void)setUpTableContent {
    %orig;
    StripDeadMenuRows(self);
}
%end
%hook TVHomeController
- (void)setUpTableContent {
    %orig;
    StripDeadMenuRows(self);
}
%end
%hook PeopleHomeController
- (void)setUpTableContent {
    %orig;
    StripDeadMenuRows(self);
}
%end

%hook IMAllChartsViewController
- (void)setChartContents:(NSArray *)contents {
    if ([contents isKindOfClass:[NSArray class]]) {
        NSSet *dead = [NSSet setWithObjects:@"IMCollageBestPicturesCollectionCell",
                       @"IMCollageDVDBestsellersCollectionCell", nil];
        NSMutableArray *kept = [NSMutableArray array];
        BOOL hasHistory = NO;
        for (id c in contents) {
            if ([c isKindOfClass:[NSString class]] && [dead containsObject:c]) continue;
            if ([c isEqual:@"IMCollageUserHistoryCollectionCell"]) hasHistory = YES;
            [kept addObject:c];
        }
        if (!hasHistory && [kept count] != [contents count]) {
            [kept addObject:@"IMCollageUserHistoryCollectionCell"];
        }
        contents = kept;
    }
    %orig(contents);
}
%end

%hook IMTitleMaindetailsAggregatedResponse

- (id)plotOutline {
    id v = %orig;
    if ([v isKindOfClass:[NSString class]] && [(NSString *)v length]) return v;
    id fallback = PlotValueFromHalves(self, @"plotOutline");
    return fallback ? fallback : v;
}

- (id)bestPlot {
    id v = %orig;
    if ([v isKindOfClass:[NSString class]] && [(NSString *)v length]) return v;
    if ([v respondsToSelector:@selector(objectForKey:)]) {
        id outline = [(NSDictionary *)v objectForKey:@"outline"];
        if ([outline isKindOfClass:[NSString class]] && [outline length]) return v;
    }
    id fallback = PlotValueFromHalves(self, @"bestPlot");
    if (fallback) return fallback;
    id outline = PlotValueFromHalves(self, @"plotOutline");
    return (outline ? outline : v);
}

%end

// Which screens actually appear is the only reliable "does it render" signal:
// there is no screenshot tool on this device, and a page can load its data while
// still being replaced by an error view.
%hook UIViewController

- (void)presentViewController:(UIViewController *)vc animated:(BOOL)a completion:(id)c {
    ProbeEmit([NSDictionary dictionaryWithObjectsAndKeys:
               @"present", @"event", ProbeISO8601(), @"ts",
               NSStringFromClass([self class]), @"presenter",
               (vc ? NSStringFromClass([vc class]) : @"nil"), @"presented", nil]);
    %orig;
}

- (void)viewDidAppear:(BOOL)animated {
    NSString *cls = NSStringFromClass([self class]);
    if (cls) {
        ProbeEmit([NSDictionary dictionaryWithObjectsAndKeys:
                   @"screen", @"event",
                   cls, @"class",
                   ProbeISO8601(), @"ts",
                   [NSNumber numberWithInt:(int)getpid()], @"pid",
                   [NSNumber numberWithBool:animated], @"animated",
                   nil]);
    }
    %orig;
}

%end

%hook NSURLConnection

- (id)initWithRequest:(NSURLRequest *)request delegate:(id)delegate {
    if (IMDBHostMatches(request.URL.host)) ProbeLogRequest(request, @"NSURLConnection:init", nil);
    return %orig;
}

- (id)initWithRequest:(NSURLRequest *)request delegate:(id)delegate startImmediately:(BOOL)startImmediately {
    if (IMDBHostMatches(request.URL.host)) ProbeLogRequest(request, @"NSURLConnection:init-start", nil);
    return %orig;
}

+ (NSURLConnection *)connectionWithRequest:(NSURLRequest *)request delegate:(id)delegate {
    if (IMDBHostMatches(request.URL.host)) ProbeLogRequest(request, @"NSURLConnection:connectionWithRequest", nil);
    return %orig;
}

+ (NSData *)sendSynchronousRequest:(NSURLRequest *)request returningResponse:(NSURLResponse **)response error:(NSError **)error {
    if (IMDBHostMatches(request.URL.host)) ProbeLogRequest(request, @"NSURLConnection:sendSynchronousRequest", nil);
    return %orig;
}

%end

%hook UIWebView

- (void)loadRequest:(NSURLRequest *)request {
    if (IMDBHostMatches(request.URL.host)) ProbeLogRequest(request, @"UIWebView:loadRequest", nil);
    %orig;
}

%end
