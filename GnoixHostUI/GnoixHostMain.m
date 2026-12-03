//
//  GnoixHostMain.m
//  GnoixHostUI
//
//  Entry point for Gnoix's lazy-loaded host UI framework.
//  Only dlopen'd by the minimal Gnoix shell binary when launching Gnoix itself (never in guest app mode).
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "LCMachOHelper.h"

static NSString *g_hostFrameworkBootLogPath = nil;

__attribute__((visibility("default")))
void GnoixWriteContainerBootLog(NSString *message) {
    @autoreleasepool {
        NSString *msg = message ?: @"";
        NSLog(@"[GnoixContainer] %@", msg);

        NSString *logPath = g_hostFrameworkBootLogPath;
        if (!logPath) {
            const char *realDocs = getenv("GNOIX_REAL_DOCUMENTS");
            NSString *docs = (realDocs && realDocs[0] != '\0')
                ? [NSString stringWithUTF8String:realDocs]
                : NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
            if (docs.length > 0) {
                logPath = [docs stringByAppendingPathComponent:@"container_boot.log"];
                g_hostFrameworkBootLogPath = [logPath copy];
            }
        }
        if (!logPath) return;

        static NSDateFormatter *s_bootDateFormatter = nil;
        static dispatch_once_t s_onceToken;
        dispatch_once(&s_onceToken, ^{
            s_bootDateFormatter = [[NSDateFormatter alloc] init];
            [s_bootDateFormatter setDateFormat:@"yyyy-MM-dd HH:mm:ss.SSS"];
        });
        NSString *line = [NSString stringWithFormat:@"[%@] %@\n", [s_bootDateFormatter stringFromDate:[NSDate date]], msg];

        NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:logPath];
        if (handle) {
            [handle seekToEndOfFile];
            // 不做 fsync：日志只需对进程崩溃可见，fsync 每次几毫秒，启动路径上会累积成明显延迟
            [handle writeData:[line dataUsingEncoding:NSUTF8StringEncoding]];
            [handle closeFile];
        } else {
            [line writeToFile:logPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
        }
    }
}

__attribute__((visibility("default")))
int GnoixHostMain(int argc, char *argv[]) {
    @autoreleasepool {
        [LCMachOHelper setHostRealBundle:[NSBundle mainBundle]];
        return UIApplicationMain(argc, argv, nil, @"GnoixAppDelegate");
    }
}
