/*
 * oslog: print the live unified log of the phone (iOS 27 here has no `log` tool).
 *   oslog [-s SECONDS] [-v] [WORD ...]
 *     WORD     only messages of processes whose name contains one of the words
 *     -v       info and debug messages as well
 *     -s N     stop after N seconds (default: run until killed)
 * It asks diagnosticd for a live stream through the private LoggingSupport framework, so the binary needs the
 * entitlements in oslog-ents.plist.
 */
#import <Foundation/Foundation.h>
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/time.h>
#include <time.h>

/* The few LoggingSupport methods I call; looked up at run time. */
@interface NSObject (SweetLiveLog)
+ (id)liveLocalStore;
- (void)prepareWithCompletionHandler:(void (^)(id source, NSError *error))done;
- (id)initWithLiveSource:(id)source;
- (void)setFlags:(unsigned long long)flags;
- (void)setEventHandler:(void (^)(id event))handler;
- (void)setInvalidationHandler:(void (^)(int reason, id position))handler;
- (void)activate;
- (NSString *)process;
- (int)processIdentifier;
- (NSString *)subsystem;
- (NSString *)composedMessage;
- (unsigned long long)logType;
- (struct timeval *)unixDate;
@end

static NSArray<NSString *> *words;
static id liveStream;

static char
level_letter(unsigned long long type)
{
	if (type == 0x01) {
		return 'I';
	}
	if (type == 0x02) {
		return 'D';
	}
	if (type == 0x10) {
		return 'E';
	}
	if (type == 0x11) {
		return 'F';
	}
	return '-';
}

static BOOL
wanted(NSString *process)
{
	if (words.count == 0) {
		return YES;
	}
	for (NSString *w in words) {
		if ([process containsString:w]) {
			return YES;
		}
	}
	return NO;
}

static void
print_event(id ev)
{
	NSString *process = [ev process] ?: @"?";
	if (!wanted(process)) {
		return;
	}
	struct timeval *tv = [ev unixDate];
	time_t secs = tv ? tv->tv_sec : time(NULL);
	struct tm local;
	localtime_r(&secs, &local);
	NSString *sub = [ev subsystem] ?: @"";
	printf("%02d:%02d:%02d.%03d %c %s[%d] %s: %s\n", local.tm_hour, local.tm_min, local.tm_sec,
	    tv ? (int)(tv->tv_usec / 1000) : 0, level_letter([ev logType]), process.UTF8String,
	    [ev processIdentifier], sub.UTF8String, ([ev composedMessage] ?: @"").UTF8String);
}

int
main(int argc, char **argv)
{
	@autoreleasepool {
		int seconds = 0;
		BOOL verbose = NO;
		NSMutableArray<NSString *> *list = [NSMutableArray array];

		for (int i = 1; i < argc; i++) {
			if (strcmp(argv[i], "-v") == 0) {
				verbose = YES;
			} else if (strcmp(argv[i], "-s") == 0 && i + 1 < argc) {
				seconds = atoi(argv[++i]);
			} else {
				[list addObject:[NSString stringWithUTF8String:argv[i]]];
			}
		}
		words = list;
		setvbuf(stdout, NULL, _IOLBF, 0);

		if (!dlopen("/System/Library/PrivateFrameworks/LoggingSupport.framework/LoggingSupport", RTLD_NOW)) {
			fprintf(stderr, "oslog: LoggingSupport: %s\n", dlerror());
			return 1;
		}
		Class storeClass = NSClassFromString(@"OSLogEventLiveStore");
		Class streamClass = NSClassFromString(@"OSLogEventLiveStream");
		if (!storeClass || !streamClass) {
			fprintf(stderr, "oslog: live log classes missing\n");
			return 1;
		}
		[[storeClass liveLocalStore] prepareWithCompletionHandler:^(id source, NSError *error) {
			if (!source) {
				fprintf(stderr, "oslog: no live source (%s)\n", error.localizedDescription.UTF8String);
				exit(1);
			}
			liveStream = [[streamClass alloc] initWithLiveSource:source];
			[liveStream setFlags:verbose ? 0x7 : 0x0];
			[liveStream setEventHandler:^(id ev) {
				print_event(ev);
			}];
			[liveStream setInvalidationHandler:^(int reason, id position) {
				fprintf(stderr, "oslog: stream closed (%d)\n", reason);
				exit(0);
			}];
			[liveStream activate];
		}];

		NSDate *until = seconds > 0 ? [NSDate dateWithTimeIntervalSinceNow:seconds] : [NSDate distantFuture];
		[[NSRunLoop currentRunLoop] runUntilDate:until];
	}
	return 0;
}
