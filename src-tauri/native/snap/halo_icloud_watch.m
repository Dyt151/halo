// Halo iCloud Drive 零空转文件事件监听（FSEvents）与 .icloud 占位按需触发下载。
//
// 使用 macOS 原生 CoreServices FSEventStream：
// - 空闲时 0% CPU、0 定时唤醒；
// - 监听路径字符串而非 inode，iCloud Drive (bird) 替换目录或原子重命名后依旧持续生效；
// - 遇到「优化 Mac 储存空间」产生的 `.xxx.icloud` 占位文件时，直接调 NSFileManager
//   startDownloadingUbiquitousItemAtURL: 催促系统立刻下载，无需起子进程。

#import <Foundation/Foundation.h>
#import <CoreServices/CoreServices.h>
#include <stdbool.h>

extern void halo_icloud_on_fs_event(void);

static FSEventStreamRef gICloudStream = NULL;
static dispatch_queue_t gICloudQueue = NULL;
static const void *kICloudQueueKey = &kICloudQueueKey;

static dispatch_queue_t HaloICloudQueue(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gICloudQueue = dispatch_queue_create("com.halo.icloud.fsevents", DISPATCH_QUEUE_SERIAL);
        dispatch_queue_set_specific(gICloudQueue, kICloudQueueKey, (void *)kICloudQueueKey, NULL);
    });
    return gICloudQueue;
}

static void HaloRunOnICloudQueueSync(dispatch_block_t block) {
    dispatch_queue_t q = HaloICloudQueue();
    if (dispatch_get_specific(kICloudQueueKey) == kICloudQueueKey) {
        block();
    } else {
        dispatch_sync(q, block);
    }
}

static void HaloICloudFSCallback(ConstFSEventStreamRef streamRef,
                                 void *clientCallBackInfo,
                                 size_t numEvents,
                                 void *eventPaths,
                                 const FSEventStreamEventFlags eventFlags[],
                                 const FSEventStreamEventId eventIds[]) {
    (void)streamRef;
    (void)clientCallBackInfo;
    (void)numEvents;
    (void)eventPaths;
    (void)eventFlags;
    (void)eventIds;
    halo_icloud_on_fs_event();
}

static void HaloStopStreamLocked(void) {
    if (gICloudStream) {
        FSEventStreamStop(gICloudStream);
        FSEventStreamInvalidate(gICloudStream);
        FSEventStreamRelease(gICloudStream);
        gICloudStream = NULL;
    }
}

void halo_icloud_watch_stop(void) {
    HaloRunOnICloudQueueSync(^{
        HaloStopStreamLocked();
    });
}

void halo_icloud_watch_start(const char *inbox_dir_utf8, const char *sync_dir_utf8) {
    @autoreleasepool {
        NSMutableArray<NSString *> *paths = [NSMutableArray array];
        if (inbox_dir_utf8 && inbox_dir_utf8[0] != '\0') {
            NSString *p = [NSString stringWithUTF8String:inbox_dir_utf8];
            if (p.length > 0) [paths addObject:p];
        }
        if (sync_dir_utf8 && sync_dir_utf8[0] != '\0') {
            NSString *p = [NSString stringWithUTF8String:sync_dir_utf8];
            if (p.length > 0) [paths addObject:p];
        }
        if (paths.count == 0) return;

        HaloRunOnICloudQueueSync(^{
            HaloStopStreamLocked();
            FSEventStreamContext ctx = {0, NULL, NULL, NULL, NULL};
            FSEventStreamCreateFlags flags = kFSEventStreamCreateFlagUseCFTypes
                | kFSEventStreamCreateFlagFileEvents
                | kFSEventStreamCreateFlagNoDefer
                | kFSEventStreamCreateFlagIgnoreSelf;

            FSEventStreamRef stream = FSEventStreamCreate(
                kCFAllocatorDefault,
                &HaloICloudFSCallback,
                &ctx,
                (__bridge CFArrayRef)paths,
                kFSEventStreamEventIdSinceNow,
                0.35,
                flags
            );
            if (!stream) return;

            FSEventStreamSetDispatchQueue(stream, HaloICloudQueue());
            if (FSEventStreamStart(stream)) {
                gICloudStream = stream;
            } else {
                FSEventStreamInvalidate(stream);
                FSEventStreamRelease(stream);
            }
        });
    }
}

void halo_icloud_start_download(const char *path_utf8) {
    if (!path_utf8 || path_utf8[0] == '\0') return;
    @autoreleasepool {
        NSString *path = [NSString stringWithUTF8String:path_utf8];
        if (path.length == 0) return;
        NSURL *url = [NSURL fileURLWithPath:path];
        NSError *err = nil;
        [[NSFileManager defaultManager] startDownloadingUbiquitousItemAtURL:url error:&err];
    }
}

void halo_icloud_hide_in_finder(const char *path_utf8) {
    if (!path_utf8 || path_utf8[0] == '\0') return;
    @autoreleasepool {
        NSString *path = [NSString stringWithUTF8String:path_utf8];
        if (path.length == 0) return;
        NSURL *url = [NSURL fileURLWithPath:path];
        [url setResourceValue:@YES forKey:NSURLIsHiddenKey error:nil];
    }
}
