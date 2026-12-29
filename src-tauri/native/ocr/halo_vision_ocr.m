#import <Foundation/Foundation.h>
#import <Vision/Vision.h>
#include <stdlib.h>
#include <string.h>

// 使用 macOS 原生 Vision 框架识别本地图片中的中英文文字。
// 成功返回 strdup 分配的 UTF-8 字符串（调用方须用 halo_ocr_free 释放）；
// 无文字或识别失败返回 NULL。
char *halo_ocr_recognize_file(const char *path_utf8) {
    if (path_utf8 == NULL || path_utf8[0] == '\0') {
        return NULL;
    }
    @autoreleasepool {
      @try {
        NSString *path = [NSString stringWithUTF8String:path_utf8];
        if (!path || path.length == 0 ||
            ![[NSFileManager defaultManager] fileExistsAtPath:path]) {
            return NULL;
        }
        NSURL *url = [NSURL fileURLWithPath:path];
        if (!url) {
            return NULL;
        }
        VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithURL:url options:@{}];
        if (!handler) {
            return NULL;
        }

        VNRecognizeTextRequest *request = [[VNRecognizeTextRequest alloc] init];
        request.recognitionLevel = VNRequestTextRecognitionLevelAccurate;
        request.usesLanguageCorrection = YES;
        request.recognitionLanguages = @[@"zh-Hans", @"zh-Hant", @"en-US"];

        NSError *error = nil;
        BOOL ok = [handler performRequests:@[request] error:&error];
        if (!ok || error != nil) {
            return NULL;
        }

        NSArray<VNRecognizedTextObservation *> *observations = request.results;
        if (!observations || observations.count == 0) {
            return NULL;
        }

        NSMutableArray<NSString *> *lines = [NSMutableArray arrayWithCapacity:observations.count];
        for (VNRecognizedTextObservation *obs in observations) {
            if (![obs isKindOfClass:[VNRecognizedTextObservation class]]) continue;
            VNRecognizedText *top = [obs topCandidates:1].firstObject;
            if (top && top.string.length > 0) {
                [lines addObject:top.string];
            }
        }
        if (lines.count == 0) {
            return NULL;
        }

        NSString *joined = [lines componentsJoinedByString:@"\n"];
        const char *utf8 = [joined UTF8String];
        if (!utf8) {
            return NULL;
        }
        return strdup(utf8);
      } @catch (NSException *exception) {
        // Vision 对损坏图片可能抛异常，不能穿过 C ABI 边界
        return NULL;
      }
    }
}

void halo_ocr_free(char *ptr) {
    if (ptr != NULL) {
        free(ptr);
    }
}
