#import "VirtualDisplayBridge.h"
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <fcntl.h>
#import <unistd.h>
#import <stdlib.h>
#import <string.h>
#import <stdatomic.h>
#import <os/lock.h>
#import <mach/mach_time.h>
#import <sys/stat.h>
#import <sys/time.h>
#import <sys/uio.h>
#import <sys/sysctl.h>
#import <sys/socket.h>
#import <net/if.h>
#import <net/if_dl.h>
#import <net/route.h>
#import <netinet/in.h>
#import <netinet/if_ether.h>
#import <arpa/inet.h>
#import <ScreenCaptureKit/ScreenCaptureKit.h>

// MARK: - 1. 64KB 双缓冲批量聚合日志引擎 (同秒时间戳缓存 · 0 Block 堆分配 · 合并 write)

#define PAD_LOG_BUF_CAP (64 * 1024)
#define PAD_LOG_FLUSH_THRESHOLD (48 * 1024)

static os_unfair_lock sLogLock = OS_UNFAIR_LOCK_INIT;
static char sLogBufA[PAD_LOG_BUF_CAP];
static char sLogBufB[PAD_LOG_BUF_CAP];
static char *sLogActive = sLogBufA;
static size_t sLogUsed = 0;
static BOOL sLogFlushScheduled = NO;
static BOOL sLogFlushing = NO;
static time_t sCachedLogSec = 0;
static char sCachedTimePrefix[24] = "[1970-01-01 00:00:00.";
static uint64_t sLogSecStartMach = 0;
static uint64_t sLogSecEndMach = 0;
static uint64_t sLogTicksPerSec = 0;
static uint64_t sLogTicksPerMs = 0;
static uint64_t sLogMsRecip = 0; // (1000 << 32) / sLogTicksPerSec，同秒 0 除法毫秒换算
static uint64_t sLogLastCalibMach = 0;
static const char kPadDigits2[200] =
    "00010203040506070809"
    "10111213141516171819"
    "20212223242526272829"
    "30313233343536373839"
    "40414243444546474849"
    "50515253545556575859"
    "60616263646566676869"
    "70717273747576777879"
    "80818283848586878889"
    "90919293949596979899";
static dispatch_queue_t sLogIOQueue = nil;
static int sLogFD = -1;
static size_t sLogFileSize = 0;

static void PadDisplayLogEnsureQueue(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sLogIOQueue = dispatch_queue_create("com.user.PadDisplayBar.log", DISPATCH_QUEUE_SERIAL);
        atexit(PadDisplayLogFlush);
    });
}

static void PadDisplayLogWriteChunkLockedIO(const char *data, size_t len) {
    if (len == 0) return;
    if (sLogFD < 0) {
        NSString *logDir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Logs"];
        mkdir(logDir.fileSystemRepresentation, 0755);
        NSString *logPath = [logDir stringByAppendingPathComponent:@"PadDisplayBar.log"];
        sLogFD = open(logPath.fileSystemRepresentation, O_WRONLY | O_CREAT | O_APPEND, 0644);
        if (sLogFD >= 0) {
            struct stat st;
            if (fstat(sLogFD, &st) == 0 && st.st_size > 0) {
                sLogFileSize = (size_t)st.st_size;
            }
        }
    }
    if (sLogFD < 0) return;

    if (sLogFileSize > 512 * 1024) {
        if (ftruncate(sLogFD, 0) == 0) {
            lseek(sLogFD, 0, SEEK_SET);
            sLogFileSize = 0;
        }
    }

    size_t offset = 0;
    while (offset < len) {
        ssize_t written = write(sLogFD, data + offset, len - offset);
        if (written <= 0) break;
        offset += (size_t)written;
        sLogFileSize += (size_t)written;
    }
}

static void PadDisplayLogDrainAsync(void) {
    PadDisplayLogEnsureQueue();
    dispatch_async(sLogIOQueue, ^{
        for (;;) {
            os_unfair_lock_lock(&sLogLock);
            size_t len = sLogUsed;
            if (len == 0) {
                sLogFlushing = NO;
                sLogFlushScheduled = NO;
                os_unfair_lock_unlock(&sLogLock);
                return;
            }
            char *flushBuf = sLogActive;
            sLogActive = (sLogActive == sLogBufA) ? sLogBufB : sLogBufA;
            sLogUsed = 0;
            sLogFlushing = YES;
            sLogFlushScheduled = NO;
            os_unfair_lock_unlock(&sLogLock);

            PadDisplayLogWriteChunkLockedIO(flushBuf, len);
        }
    });
}

void PadDisplayLogFlush(void) {
    PadDisplayLogEnsureQueue();
    dispatch_sync(sLogIOQueue, ^{
        os_unfair_lock_lock(&sLogLock);
        size_t len = sLogUsed;
        char *flushBuf = sLogActive;
        if (len > 0) {
            sLogActive = (sLogActive == sLogBufA) ? sLogBufB : sLogBufA;
            sLogUsed = 0;
        }
        sLogFlushScheduled = NO;
        os_unfair_lock_unlock(&sLogLock);

        if (len > 0) {
            PadDisplayLogWriteChunkLockedIO(flushBuf, len);
        }
    });
}

void PadDisplayLogUTF8(const char *utf8, size_t length) {
    if (!utf8) {
        utf8 = "";
        length = 0;
    }

    // 前缀长度固定 26 字节: "[YYYY-MM-DD HH:MM:SS.mmm] " + 正文 + '\n'
    const size_t kPrefixLen = 26;
    size_t clampedLen = length;
    if (clampedLen > PAD_LOG_BUF_CAP - kPrefixLen - 1) {
        clampedLen = PAD_LOG_BUF_CAP - kPrefixLen - 1;
    }
    size_t needed = kPrefixLen + clampedLen + 1;

    uint64_t nowMach = mach_continuous_time();

    BOOL triggerImmediate = NO;
    BOOL scheduleDelayed = NO;

    os_unfair_lock_lock(&sLogLock);
    uint32_t ms;
    if (__builtin_expect(nowMach >= sLogSecStartMach && nowMach < sLogSecEndMach, 1)) {
        // 同秒零除法定点乘法快路径: (elapsedTicks * sLogMsRecip) >> 32
        uint64_t elapsedTicks = nowMach - sLogSecStartMach;
        ms = (uint32_t)((elapsedTicks * sLogMsRecip) >> 32);
        if (__builtin_expect(ms > 999U, 0)) ms = 999U;
    } else {
        if (__builtin_expect(sLogTicksPerSec == 0, 0)) {
            mach_timebase_info_data_t tb;
            mach_timebase_info(&tb);
            sLogTicksPerSec = (tb.numer > 0) ? ((1000000000ULL * (uint64_t)tb.denom) / (uint64_t)tb.numer) : 1000000000ULL;
            sLogTicksPerMs = sLogTicksPerSec / 1000ULL;
            if (sLogTicksPerMs == 0) sLogTicksPerMs = 1;
            sLogMsRecip = ((1ULL << 32) * 1000ULL) / sLogTicksPerSec;
        }
        struct timeval tv;
        gettimeofday(&tv, NULL);
        sLogLastCalibMach = nowMach;
        uint64_t subSecTicks = ((uint64_t)tv.tv_usec * sLogTicksPerSec) / 1000000ULL;
        sLogSecStartMach = (nowMach >= subSecTicks) ? (nowMach - subSecTicks) : 0;
        sLogSecEndMach = sLogSecStartMach + sLogTicksPerSec;
        ms = (uint32_t)(tv.tv_usec / 1000);
        if (tv.tv_sec != sCachedLogSec) {
            sCachedLogSec = tv.tv_sec;
            struct tm tmVal;
            localtime_r(&tv.tv_sec, &tmVal);
            snprintf(sCachedTimePrefix, sizeof(sCachedTimePrefix), "[%04d-%02d-%02d %02d:%02d:%02d.",
                     tmVal.tm_year + 1900, tmVal.tm_mon + 1, tmVal.tm_mday,
                     tmVal.tm_hour, tmVal.tm_min, tmVal.tm_sec);
        }
    }

    if (__builtin_expect(sLogUsed + needed > PAD_LOG_BUF_CAP, 0)) {
        sLogUsed = 0;
    }

    char *dst = sLogActive + sLogUsed;
    memcpy(dst, sCachedTimePrefix, 21);
    // 0 除法 3 位毫秒查表格式化 (ms ∈ [0, 999], (ms * 41) >> 12 == ms / 100)
    uint32_t q100 = (ms * 41U) >> 12;
    uint32_t r100 = ms - q100 * 100U;
    dst[21] = (char)('0' + q100);
    dst[22] = kPadDigits2[r100 * 2U];
    dst[23] = kPadDigits2[r100 * 2U + 1U];
    dst[24] = ']';
    dst[25] = ' ';
    if (clampedLen > 0) {
        memcpy(dst + kPrefixLen, utf8, clampedLen);
    }
    dst[kPrefixLen + clampedLen] = '\n';
    sLogUsed += needed;

    if (__builtin_expect(sLogUsed >= PAD_LOG_FLUSH_THRESHOLD && !sLogFlushing, 0)) {
        sLogFlushing = YES;
        triggerImmediate = YES;
    } else if (__builtin_expect(!sLogFlushScheduled && !sLogFlushing, 0)) {
        sLogFlushScheduled = YES;
        scheduleDelayed = YES;
    }
    os_unfair_lock_unlock(&sLogLock);

    if (__builtin_expect(triggerImmediate, 0)) {
        PadDisplayLogDrainAsync();
    } else if (__builtin_expect(scheduleDelayed, 0)) {
        PadDisplayLogEnsureQueue();
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.10 * NSEC_PER_SEC)), sLogIOQueue, ^{
            PadDisplayLogDrainAsync();
        });
    }
}

void PadDisplayLog(NSString *message) {
    if (!message) return;
    // CFStringGetCStringPtr 在 ASCII/UTF8 静态串及多数 TaggedPointer 上为 O(1) 零拷贝直取指针
    const char *fastPtr = CFStringGetCStringPtr((__bridge CFStringRef)message, kCFStringEncodingUTF8);
    if (fastPtr) {
        PadDisplayLogUTF8(fastPtr, strlen(fastPtr));
        return;
    }
    char stackBuf[512];
    if (CFStringGetCString((__bridge CFStringRef)message, stackBuf, (CFIndex)sizeof(stackBuf), kCFStringEncodingUTF8)) {
        PadDisplayLogUTF8(stackBuf, strlen(stackBuf));
        return;
    }
    const char *utf8 = message.UTF8String;
    if (utf8) {
        PadDisplayLogUTF8(utf8, strlen(utf8));
    }
}

// MARK: - 2. BSD 内核路由表 sysctl 零子进程 ARP 扫描

#define PAD_SA_ROUNDUP(a) ((a) > 0 ? (1 + (((a) - 1) | (sizeof(uint32_t) - 1))) : sizeof(uint32_t))

static inline BOOL PadIsXiaomiOUI(uint32_t oui) {
    switch (oui) {
        case 0x68ABBC:
        case 0x14F65A:
        case 0x286C07:
        case 0x64CC2E:
        case 0x742344:
        case 0xB0E5ED:
        case 0x88C397:
        case 0x04CF8C:
            return YES;
        default:
            return NO;
    }
}

NSString * _Nullable PadDisplayScanXiaomiIPFromKernelARP(void) {
    int mib[6] = { CTL_NET, PF_ROUTE, 0, AF_INET, NET_RT_FLAGS, RTF_LLINFO };
    size_t needed = 0;
    if (sysctl(mib, 6, NULL, &needed, NULL, 0) < 0 || needed == 0) {
        return nil;
    }

    uint8_t stackBuf[16384];
    uint8_t *buf = stackBuf;
    BOOL heapAllocated = NO;
    if (needed > sizeof(stackBuf)) {
        buf = (uint8_t *)malloc(needed);
        if (!buf) return nil;
        heapAllocated = YES;
    }

    if (sysctl(mib, 6, buf, &needed, NULL, 0) < 0) {
        if (heapAllocated) free(buf);
        return nil;
    }

    NSString *matchedIP = nil;
    uint8_t *next = buf;
    uint8_t *lim = buf + needed;
    while (next + sizeof(struct rt_msghdr) <= lim) {
        struct rt_msghdr *rtm = (struct rt_msghdr *)next;
        if (rtm->rtm_msglen == 0 || next + rtm->rtm_msglen > lim) {
            break;
        }
        uint8_t *addrStart = next + sizeof(struct rt_msghdr);
        struct sockaddr_inarp *sin = (struct sockaddr_inarp *)addrStart;
        if (addrStart + sizeof(struct sockaddr) <= next + rtm->rtm_msglen && sin->sin_family == AF_INET) {
            size_t sinStep = PAD_SA_ROUNDUP(sin->sin_len);
            uint8_t *dlPtr = addrStart + sinStep;
            if (dlPtr + sizeof(struct sockaddr_dl) <= next + rtm->rtm_msglen) {
                struct sockaddr_dl *sdl = (struct sockaddr_dl *)dlPtr;
                if (sdl->sdl_family == AF_LINK && sdl->sdl_alen == 6) {
                    const uint8_t *mac = (const uint8_t *)LLADDR(sdl);
                    uint32_t oui = ((uint32_t)mac[0] << 16) | ((uint32_t)mac[1] << 8) | (uint32_t)mac[2];
                    if (PadIsXiaomiOUI(oui)) {
                        char ipStr[INET_ADDRSTRLEN];
                        if (inet_ntop(AF_INET, &sin->sin_addr, ipStr, sizeof(ipStr))) {
                            matchedIP = [NSString stringWithUTF8String:ipStr];
                            break;
                        }
                    }
                }
            }
        }
        next += rtm->rtm_msglen;
    }

    if (heapAllocated) {
        free(buf);
    }
    return matchedIP;
}

// MARK: - 3. 原子显示拓扑版本号

static _Atomic uint64_t sTopologyEpoch = 1;

uint64_t PadDisplayGetTopologyEpoch(void) {
    return atomic_load_explicit(&sTopologyEpoch, memory_order_acquire);
}

void PadDisplayBumpTopologyEpoch(void) {
    atomic_fetch_add_explicit(&sTopologyEpoch, 1, memory_order_release);
}

// MARK: - 4. 无锁 C11 SeqLock 鼠标阻尼墙 & 纯 C CGEventTap 热路径

typedef struct {
    _Atomic uint32_t seq;
    CGRect cgFrame;
    CGRect appKitFrame;
    _Atomic uint8_t touchActive;
    _Atomic uint64_t touchSuppressUntilMach;
    int64_t syntheticTag;
    CFMachPortRef eventTap;
    CFRunLoopSourceRef runLoopSource;
} PadBarrierState;

static PadBarrierState sBarrier = {0};

static inline double PadMachTimebaseToNanosFactor(void) {
    static double factor = 0.0;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        mach_timebase_info_data_t info;
        mach_timebase_info(&info);
        factor = (info.denom > 0) ? ((double)info.numer / (double)info.denom) : 1.0;
    });
    return factor;
}

void PadDisplayBarrierUpdatePrimaryFrames(CGRect cgFrame, CGRect appKitFrame) {
    uint32_t seq = atomic_load_explicit(&sBarrier.seq, memory_order_relaxed);
    atomic_store_explicit(&sBarrier.seq, seq + 1, memory_order_release);
    sBarrier.cgFrame = cgFrame;
    sBarrier.appKitFrame = appKitFrame;
    atomic_store_explicit(&sBarrier.seq, seq + 2, memory_order_release);
}

static inline BOOL PadPointInRectFast(CGRect r, CGPoint p) {
    return (p.x >= r.origin.x) & (p.x < (r.origin.x + r.size.width)) &
           (p.y >= r.origin.y) & (p.y < (r.origin.y + r.size.height));
}

static inline CGRect PadBarrierReadCGFrameLockFree(void) {
    CGRect cg;
    for (;;) {
        uint32_t s1 = atomic_load_explicit(&sBarrier.seq, memory_order_acquire);
        if (__builtin_expect((s1 & 1U) != 0U, 0)) continue;
        cg = sBarrier.cgFrame;
        atomic_signal_fence(memory_order_acquire);
        uint32_t s2 = atomic_load_explicit(&sBarrier.seq, memory_order_acquire);
        if (__builtin_expect(s1 == s2, 1)) return cg;
    }
}

static inline CGRect PadBarrierReadAppKitFrameLockFree(void) {
    CGRect ak;
    for (;;) {
        uint32_t s1 = atomic_load_explicit(&sBarrier.seq, memory_order_acquire);
        if (__builtin_expect((s1 & 1U) != 0U, 0)) continue;
        ak = sBarrier.appKitFrame;
        atomic_signal_fence(memory_order_acquire);
        uint32_t s2 = atomic_load_explicit(&sBarrier.seq, memory_order_acquire);
        if (__builtin_expect(s1 == s2, 1)) return ak;
    }
}

void PadDisplayBarrierSetTouchActive(BOOL active, double gracePeriodSeconds) {
    if (active) {
        atomic_store_explicit(&sBarrier.touchActive, 1, memory_order_release);
    } else {
        if (gracePeriodSeconds > 0.0) {
            double factor = PadMachTimebaseToNanosFactor();
            uint64_t deltaTicks = (uint64_t)((gracePeriodSeconds * 1e9) / factor);
            uint64_t until = mach_continuous_time() + deltaTicks;
            atomic_store_explicit(&sBarrier.touchSuppressUntilMach, until, memory_order_release);
        } else {
            atomic_store_explicit(&sBarrier.touchSuppressUntilMach, 0, memory_order_release);
        }
        atomic_store_explicit(&sBarrier.touchActive, 0, memory_order_release);
    }
}

BOOL PadDisplayBarrierIsTouchSuppressed(void) {
    if (__builtin_expect(atomic_load_explicit(&sBarrier.touchActive, memory_order_relaxed) != 0, 0)) {
        return YES;
    }
    uint64_t until = atomic_load_explicit(&sBarrier.touchSuppressUntilMach, memory_order_relaxed);
    if (__builtin_expect(until == 0, 1)) {
        // 99.9% 常态路径：0 锁、0 时钟系统调用
        return NO;
    }
    if (mach_continuous_time() < until) {
        return YES;
    }
    // 宽限期已过，原子清零恢复 0-clock 快速路径
    atomic_compare_exchange_weak_explicit(&sBarrier.touchSuppressUntilMach, &until, 0, memory_order_relaxed, memory_order_relaxed);
    return NO;
}

CGRect PadDisplayBarrierGetPrimaryAppKitFrame(void) {
    return PadBarrierReadAppKitFrameLockFree();
}

CGRect PadDisplayBarrierGetPrimaryCGFrame(void) {
    return PadBarrierReadCGFrameLockFree();
}

BOOL PadDisplayBarrierCheckShouldClamp(CGPoint loc, BOOL useCGCoords, BOOL optionPressed, CGRect * _Nullable outFrame) {
    if (__builtin_expect(optionPressed || PadDisplayBarrierIsTouchSuppressed(), 0)) {
        return NO;
    }
    CGRect frame = useCGCoords ? PadBarrierReadCGFrameLockFree() : PadBarrierReadAppKitFrameLockFree();
    if (outFrame) *outFrame = frame;
    return !PadPointInRectFast(frame, loc);
}

static CGEventRef PadDisplayBarrierTapCallback(CGEventTapProxy proxy, CGEventType type, CGEventRef event, void *refcon) {
    (void)proxy;
    (void)refcon;
    if (__builtin_expect(type == kCGEventTapDisabledByTimeout || type == kCGEventTapDisabledByUserInput, 0)) {
        if (sBarrier.eventTap) {
            CGEventTapEnable(sBarrier.eventTap, true);
        }
        return event;
    }
    if (__builtin_expect(PadDisplayBarrierIsTouchSuppressed(), 0)) {
        return event;
    }
    if (__builtin_expect((CGEventGetFlags(event) & kCGEventFlagMaskAlternate) != 0, 0)) {
        return event;
    }
    if (__builtin_expect(CGEventGetIntegerValueField(event, kCGEventSourceUserData) == sBarrier.syntheticTag, 0)) {
        return event;
    }

    CGRect cgFrame = PadBarrierReadCGFrameLockFree();
    CGPoint loc = CGEventGetLocation(event);
    if (__builtin_expect(!PadPointInRectFast(cgFrame, loc), 0)) {
        const CGFloat buffer = 3.0;
        CGFloat cx = loc.x;
        CGFloat cy = loc.y;
        CGFloat maxX = CGRectGetMaxX(cgFrame);
        CGFloat minX = CGRectGetMinX(cgFrame);
        CGFloat maxY = CGRectGetMaxY(cgFrame);
        CGFloat minY = CGRectGetMinY(cgFrame);
        if (loc.x > maxX) cx = maxX - buffer;
        else if (loc.x < minX) cx = minX + buffer;
        if (loc.y > maxY) cy = maxY - buffer;
        else if (loc.y < minY) cy = minY + buffer;

        CGPoint clamped = CGPointMake(cx, cy);
        CGEventSetLocation(event, clamped);
        CGWarpMouseCursorPosition(clamped);
    }
    return event;
}

BOOL PadDisplayBarrierInstallEventTap(int64_t syntheticEventTag) {
    PadDisplayBarrierRemoveEventTap();
    sBarrier.syntheticTag = syntheticEventTag;

    CGEventMask mask = CGEventMaskBit(kCGEventMouseMoved) | CGEventMaskBit(kCGEventLeftMouseDragged);
    CFMachPortRef tap = CGEventTapCreate(kCGSessionEventTap,
                                         kCGHeadInsertEventTap,
                                         kCGEventTapOptionDefault,
                                         mask,
                                         PadDisplayBarrierTapCallback,
                                         NULL);
    if (!tap) {
        return NO;
    }
    CFRunLoopSourceRef source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0);
    CFRunLoopAddSource(CFRunLoopGetMain(), source, kCFRunLoopCommonModes);
    CGEventTapEnable(tap, true);
    sBarrier.eventTap = tap;
    sBarrier.runLoopSource = source;
    return YES;
}

void PadDisplayBarrierRemoveEventTap(void) {
    if (sBarrier.eventTap) {
        CGEventTapEnable(sBarrier.eventTap, false);
        if (sBarrier.runLoopSource) {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), sBarrier.runLoopSource, kCFRunLoopCommonModes);
            CFRelease(sBarrier.runLoopSource);
            sBarrier.runLoopSource = NULL;
        }
        CFMachPortInvalidate(sBarrier.eventTap);
        CFRelease(sBarrier.eventTap);
        sBarrier.eventTap = NULL;
    }
}

// MARK: - 5. 极速纯 C -O3 零分配触控 / 无线日志解析引擎

static inline uint16_t PadLoadU16(const uint8_t *p) {
    uint16_t v;
    memcpy(&v, p, sizeof(v));
    return v;
}

static inline uint32_t PadLoadU32(const uint8_t *p) {
    uint32_t v;
    memcpy(&v, p, sizeof(v));
    return v;
}

static inline uint64_t PadLoadU64(const uint8_t *p) {
    uint64_t v;
    memcpy(&v, p, sizeof(v));
    return v;
}

static const uint8_t kPadHexLUT[256] = {
    ['0'] = 0, ['1'] = 1, ['2'] = 2, ['3'] = 3, ['4'] = 4,
    ['5'] = 5, ['6'] = 6, ['7'] = 7, ['8'] = 8, ['9'] = 9,
    ['A'] = 10, ['B'] = 11, ['C'] = 12, ['D'] = 13, ['E'] = 14, ['F'] = 15,
    ['a'] = 10, ['b'] = 11, ['c'] = 12, ['d'] = 13, ['e'] = 14, ['f'] = 15,
    // 其余字节在下面的初始化判断中通过 kPadHexValidMask 或改用 0xFF 静态表
};

static const uint8_t kPadHexVal[256] = {
    0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,
    0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,
    0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,
    0x00,0x01,0x02,0x03,0x04,0x05,0x06,0x07,0x08,0x09,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,
    0xFF,0x0A,0x0B,0x0C,0x0D,0x0E,0x0F,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,
    0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,
    0xFF,0x0A,0x0B,0x0C,0x0D,0x0E,0x0F,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,
    0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,
    0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,
    0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,
    0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,
    0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,
    0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,
    0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,
    0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,
    0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF,0xFF
};

static inline BOOL PadParseSignedDecimalC(const uint8_t *buf, size_t *pos, size_t end, int32_t *outVal) {
    size_t i = *pos;
    if (i >= end) return NO;
    BOOL neg = NO;
    if (buf[i] == '-') {
        neg = YES;
        i++;
    }
    size_t dStart = i;
    int32_t val = 0;
    while (i < end) {
        uint8_t d = (uint8_t)(buf[i] - '0');
        if (d <= 9) {
            val = val * 10 + (int32_t)d;
            i++;
        } else {
            break;
        }
    }
    if (i == dStart) return NO;
    *pos = i;
    *outVal = neg ? -val : val;
    return YES;
}

static inline BOOL PadParseMinMaxC(const uint8_t *buf, size_t start, size_t end, int32_t *outMin, int32_t *outMax) {
    size_t i = start;
    while (i < end && buf[i] != ':') i++;
    if (i < end) i++;

    BOOL gotMin = NO, gotMax = NO;
    int32_t minV = 0, maxV = 0;
    while (i + 4 <= end) {
        if (buf[i] == 'm') {
            uint8_t b1 = buf[i + 1], b2 = buf[i + 2], b3 = buf[i + 3];
            if (!gotMin && b1 == 'i' && b2 == 'n' && (b3 == ' ' || b3 == '\t')) {
                size_t j = i + 4;
                while (j < end && (buf[j] == ' ' || buf[j] == '\t')) j++;
                if (PadParseSignedDecimalC(buf, &j, end, &minV)) {
                    gotMin = YES;
                    i = j;
                    if (gotMax) { *outMin = minV; *outMax = maxV; return YES; }
                    continue;
                }
            } else if (!gotMax && b1 == 'a' && b2 == 'x' && (b3 == ' ' || b3 == '\t')) {
                size_t j = i + 4;
                while (j < end && (buf[j] == ' ' || buf[j] == '\t')) j++;
                if (PadParseSignedDecimalC(buf, &j, end, &maxV)) {
                    gotMax = YES;
                    i = j;
                    if (gotMin) { *outMin = minV; *outMax = maxV; return YES; }
                    continue;
                }
            }
        }
        i++;
    }
    if (gotMin && gotMax) {
        *outMin = minV;
        *outMax = maxV;
        return YES;
    }
    return NO;
}

static inline BOOL PadContainsInsensitive(const uint8_t *buf, size_t start, size_t end, const char *needle) {
    size_t nLen = strlen(needle);
    if (nLen == 0 || end - start < nLen) return NO;
    size_t limit = end - nLen;
    for (size_t i = start; i <= limit; i++) {
        size_t k = 0;
        while (k < nLen) {
            uint8_t a = buf[i + k];
            if (a >= 'A' && a <= 'Z') a = (uint8_t)(a + 32);
            if (a != (uint8_t)needle[k]) break;
            k++;
        }
        if (k == nLen) return YES;
    }
    return NO;
}

static inline BOOL PadLowerContains(const char *haystack, size_t hayLen, const char *needle, size_t needleLen) {
    return hayLen >= needleLen && memmem(haystack, hayLen, needle, needleLen) != NULL;
}

static inline int32_t PadScoreTouchCandidate(const uint8_t *buf,
                                             int32_t nameStart,
                                             int32_t nameLen,
                                             BOOL hasDirectProp,
                                             BOOL hasBtnMouse,
                                             int32_t minX,
                                             int32_t maxX,
                                             int32_t minY,
                                             int32_t maxY) {
    int32_t score = 100;
    if (hasDirectProp) score += 100;
    if (hasBtnMouse) score -= 150;
    if ((maxX - minX) >= 1000 && (maxY - minY) >= 1000) score += 20;

    if (nameStart >= 0 && nameLen > 0) {
        char lower[128];
        size_t n = (size_t)nameLen;
        if (n > sizeof(lower) - 1) n = sizeof(lower) - 1;
        const uint8_t *src = buf + nameStart;
        for (size_t i = 0; i < n; i++) {
            uint8_t c = src[i];
            lower[i] = (char)((c >= 'A' && c <= 'Z') ? (c + 32) : c);
        }
        lower[n] = '\0';

        // 大幅降权虚拟中继 / uinput / 触控板 / 鼠标 / 手写笔节点
        if (PadLowerContains(lower, n, "relay", 5) ||
            PadLowerContains(lower, n, "uinput", 6) ||
            PadLowerContains(lower, n, "virtual", 7) ||
            PadLowerContains(lower, n, "dummy", 5) ||
            PadLowerContains(lower, n, "inject", 6) ||
            PadLowerContains(lower, n, "remote", 6)) {
            score -= 220;
        }
        if (PadLowerContains(lower, n, "touchpad", 8) ||
            PadLowerContains(lower, n, "trackpad", 8) ||
            PadLowerContains(lower, n, "mouse", 5) ||
            PadLowerContains(lower, n, "keyboard", 8) ||
            PadLowerContains(lower, n, "stylus", 6)) {
            score -= 160;
        }
        // 高权重命中真实物理触控屏 IC
        if (PadLowerContains(lower, n, "touch_input", 11) ||
            PadLowerContains(lower, n, "touchscreen", 11) ||
            PadLowerContains(lower, n, "xiaomi_touch", 12) ||
            PadLowerContains(lower, n, "fts", 3) ||
            PadLowerContains(lower, n, "goodix", 6) ||
            PadLowerContains(lower, n, "synaptics", 9) ||
            PadLowerContains(lower, n, "focaltech", 9) ||
            PadLowerContains(lower, n, "sec_touch", 9)) {
            score += 120;
        }
    }
    return score;
}

typedef struct {
    PadTouchDeviceSpecSpan spec;
    int32_t priority;
} PadTouchRankedSpec;

size_t PadTouchParseAllDirectDeviceSpecsUTF8(const uint8_t *buf, size_t len, PadTouchDeviceSpecSpan *outSpecs, size_t maxSpecs) {
    if (!buf || len == 0 || !outSpecs || maxSpecs == 0) return 0;

    size_t pos = 0;
    int32_t curPathStart = -1, curPathLen = 0;
    int32_t curNameStart = -1, curNameLen = 0;
    BOOL hasX = NO, hasY = NO, hasDirectProp = NO, hasBtnMouse = NO;
    int32_t minX = 0, maxX = 0, minY = 0, maxY = 0;

    PadTouchRankedSpec ranked[16];
    size_t rankedCount = 0;

    #define PAD_COMMIT_DIRECT() do { \
        if (curPathStart >= 0 && hasX && hasY && maxX > minX && maxY > minY && !hasBtnMouse) { \
            char lower[128]; \
            size_t n = 0; \
            if (curNameStart >= 0 && curNameLen > 0) { \
                n = (size_t)curNameLen; \
                if (n > sizeof(lower) - 1) n = sizeof(lower) - 1; \
                const uint8_t *src = buf + curNameStart; \
                for (size_t li = 0; li < n; li++) { \
                    uint8_t ch = src[li]; \
                    lower[li] = (char)((ch >= 'A' && ch <= 'Z') ? (ch + 32) : ch); \
                } \
            } \
            lower[n] = '\0'; \
            BOOL excluded = PadLowerContains(lower, n, "touchpad", 8) || \
                            PadLowerContains(lower, n, "trackpad", 8) || \
                            PadLowerContains(lower, n, "mouse", 5) || \
                            PadLowerContains(lower, n, "stylus", 6); \
            if (!excluded && (hasDirectProp || PadLowerContains(lower, n, "touch", 5) || PadLowerContains(lower, n, "fts", 3) || PadLowerContains(lower, n, "goodix", 6))) { \
                int32_t prio = hasDirectProp ? 200 : 100; \
                if (PadLowerContains(lower, n, "touch_input", 11) || PadLowerContains(lower, n, "xiaomi_touch", 12) || PadLowerContains(lower, n, "touchscreen", 11)) prio += 120; \
                if (PadLowerContains(lower, n, "relay", 5) || PadLowerContains(lower, n, "uinput", 6) || PadLowerContains(lower, n, "virtual", 7)) prio -= 50; \
                if (rankedCount < 16) { \
                    ranked[rankedCount].spec.pathStart = curPathStart; \
                    ranked[rankedCount].spec.pathLen = curPathLen; \
                    ranked[rankedCount].spec.minX = minX; \
                    ranked[rankedCount].spec.maxX = maxX; \
                    ranked[rankedCount].spec.minY = minY; \
                    ranked[rankedCount].spec.maxY = maxY; \
                    ranked[rankedCount].priority = prio; \
                    rankedCount++; \
                } \
            } \
        } \
    } while (0)

    while (pos < len) {
        size_t lineStart = pos;
        const uint8_t *nl = (const uint8_t *)memchr(buf + pos, '\n', len - pos);
        size_t lineEnd;
        if (nl) {
            lineEnd = (size_t)(nl - buf);
            pos = lineEnd + 1;
        } else {
            lineEnd = len;
            pos = len;
        }
        if (lineEnd > lineStart && buf[lineEnd - 1] == '\r') lineEnd--;

        size_t t = lineStart;
        while (t < lineEnd && (buf[t] == ' ' || buf[t] == '\t')) t++;
        size_t rem = lineEnd - t;
        if (rem < 4) continue;

        uint8_t first = buf[t];
        if (first == 'a') {
            if (rem >= 11 && memcmp(buf + t, "add device ", 11) == 0) {
                PAD_COMMIT_DIRECT();
                curPathStart = -1; curPathLen = 0;
                curNameStart = -1; curNameLen = 0;
                hasX = NO; hasY = NO; hasDirectProp = NO; hasBtnMouse = NO;
                size_t p = t + 11;
                while (p < lineEnd && buf[p] != '/') p++;
                if (lineEnd - p > 16 && memcmp(buf + p, "/dev/input/event", 16) == 0) {
                    size_t pe = p + 16;
                    while (pe < lineEnd && buf[pe] >= '0' && buf[pe] <= '9') pe++;
                    if (pe > p + 16) {
                        curPathStart = (int32_t)p;
                        curPathLen = (int32_t)(pe - p);
                    }
                }
            }
            continue;
        }
        if (curPathStart < 0) continue;

        if (first == 'n') {
            if (rem >= 5 && memcmp(buf + t, "name:", 5) == 0) {
                const uint8_t *q1 = (const uint8_t *)memchr(buf + t + 5, '"', lineEnd - (t + 5));
                if (q1) {
                    size_t ns = (size_t)(q1 - buf) + 1;
                    const uint8_t *q2 = (const uint8_t *)memchr(buf + ns, '"', lineEnd - ns);
                    if (q2 && q2 > q1 + 1) {
                        curNameStart = (int32_t)ns;
                        curNameLen = (int32_t)((size_t)(q2 - buf) - ns);
                    }
                }
            }
        } else if (first == 'I') {
            if (rem >= 17 && memcmp(buf + t, "INPUT_PROP_DIRECT", 17) == 0) {
                hasDirectProp = YES;
            }
        } else if (first == 'K') {
            if (rem >= 10 && memcmp(buf + t, "KEY (0001)", 10) == 0) {
                if (PadContainsInsensitive(buf, t + 10, lineEnd, "btn_mouse")) {
                    hasBtnMouse = YES;
                }
            }
        } else if (first == 'B') {
            if (PadContainsInsensitive(buf, t, lineEnd, "btn_mouse")) {
                hasBtnMouse = YES;
            }
        } else if (first == 'A') {
            if (rem >= 17 &&
                (buf[t + 16] == 'X' || buf[t + 16] == 'Y') &&
                PadLoadU64(buf + t) == 0x505F544D5F534241ULL &&
                PadLoadU64(buf + t + 8) == 0x5F4E4F495449534FULL) {
                int32_t mn = 0, mx = 0;
                if (PadParseMinMaxC(buf, t + 17, lineEnd, &mn, &mx)) {
                    if (buf[t + 16] == 'X') { minX = mn; maxX = mx; hasX = YES; }
                    else { minY = mn; maxY = mx; hasY = YES; }
                }
            } else if (rem >= 20 && memcmp(buf + t, "ABS (0003):", 11) == 0) {
                size_t scan = t + 11;
                while (scan < lineEnd && (buf[scan] == ' ' || buf[scan] == '\t')) scan++;
                if (lineEnd - scan >= 17 &&
                    (buf[scan + 16] == 'X' || buf[scan + 16] == 'Y') &&
                    PadLoadU64(buf + scan) == 0x505F544D5F534241ULL &&
                    PadLoadU64(buf + scan + 8) == 0x5F4E4F495449534FULL) {
                    int32_t mn = 0, mx = 0;
                    if (PadParseMinMaxC(buf, scan + 17, lineEnd, &mn, &mx)) {
                        if (buf[scan + 16] == 'X') { minX = mn; maxX = mx; hasX = YES; }
                        else { minY = mn; maxY = mx; hasY = YES; }
                    }
                }
            }
        } else if (first == '0') {
            if (buf[t + 1] == '0' && buf[t + 2] == '3' && (buf[t + 3] == '5' || buf[t + 3] == '6')) {
                int32_t mn = 0, mx = 0;
                if (PadParseMinMaxC(buf, t + 4, lineEnd, &mn, &mx)) {
                    if (buf[t + 3] == '5') { minX = mn; maxX = mx; hasX = YES; }
                    else { minY = mn; maxY = mx; hasY = YES; }
                }
            }
        }
    }
    PAD_COMMIT_DIRECT();
    #undef PAD_COMMIT_DIRECT

    if (rankedCount == 0) {
        PadTouchDeviceSpecSpan fallback;
        if (PadTouchParseDeviceSpecUTF8(buf, len, &fallback)) {
            outSpecs[0] = fallback;
            return 1;
        }
        return 0;
    }

    // 简单插入排序（<=16 元素，0 堆分配）
    for (size_t i = 1; i < rankedCount; i++) {
        PadTouchRankedSpec key = ranked[i];
        size_t j = i;
        while (j > 0 && ranked[j - 1].priority < key.priority) {
            ranked[j] = ranked[j - 1];
            j--;
        }
        ranked[j] = key;
    }

    size_t outN = rankedCount < maxSpecs ? rankedCount : maxSpecs;
    for (size_t i = 0; i < outN; i++) {
        outSpecs[i] = ranked[i].spec;
    }
    return outN;
}

BOOL PadTouchParseDeviceSpecUTF8(const uint8_t *buf, size_t len, PadTouchDeviceSpecSpan *outSpec) {
    if (!buf || len == 0 || !outSpec) return NO;
    (void)kPadHexLUT;

    size_t pos = 0;
    int32_t curPathStart = -1, curPathLen = 0;
    int32_t curNameStart = -1, curNameLen = 0;
    BOOL hasX = NO, hasY = NO, hasDirectProp = NO, hasBtnMouse = NO;
    int32_t minX = 0, maxX = 0, minY = 0, maxY = 0;

    BOOL hasBest = NO;
    int32_t bestScore = -1000000;
    PadTouchDeviceSpecSpan bestSpec = {0};

    #define PAD_COMMIT_CANDIDATE() do { \
        if (curPathStart >= 0 && hasX && hasY && maxX > minX && maxY > minY) { \
            int32_t sc = PadScoreTouchCandidate(buf, curNameStart, curNameLen, hasDirectProp, hasBtnMouse, minX, maxX, minY, maxY); \
            if (!hasBest || sc > bestScore) { \
                hasBest = YES; \
                bestScore = sc; \
                bestSpec.pathStart = curPathStart; \
                bestSpec.pathLen = curPathLen; \
                bestSpec.minX = minX; bestSpec.maxX = maxX; \
                bestSpec.minY = minY; bestSpec.maxY = maxY; \
            } \
        } \
    } while (0)

    while (pos < len) {
        size_t lineStart = pos;
        const uint8_t *nl = (const uint8_t *)memchr(buf + pos, '\n', len - pos);
        size_t lineEnd;
        if (nl) {
            lineEnd = (size_t)(nl - buf);
            pos = lineEnd + 1;
        } else {
            lineEnd = len;
            pos = len;
        }
        if (lineEnd > lineStart && buf[lineEnd - 1] == '\r') lineEnd--;

        size_t t = lineStart;
        while (t < lineEnd && (buf[t] == ' ' || buf[t] == '\t')) t++;
        size_t rem = lineEnd - t;
        if (rem < 4) continue;

        uint8_t first = buf[t];
        if (first == 'a') {
            if (rem >= 11 && memcmp(buf + t, "add device ", 11) == 0) {
                PAD_COMMIT_CANDIDATE();
                curPathStart = -1; curPathLen = 0;
                curNameStart = -1; curNameLen = 0;
                hasX = NO; hasY = NO; hasDirectProp = NO; hasBtnMouse = NO;

                size_t p = t + 11;
                while (p < lineEnd && buf[p] != '/') p++;
                if (lineEnd - p > 16 && memcmp(buf + p, "/dev/input/event", 16) == 0) {
                    size_t pe = p + 16;
                    while (pe < lineEnd && buf[pe] >= '0' && buf[pe] <= '9') pe++;
                    if (pe > p + 16) {
                        curPathStart = (int32_t)p;
                        curPathLen = (int32_t)(pe - p);
                    }
                }
            }
            continue;
        }

        if (curPathStart < 0) continue;

        if (first == 'n') {
            // name:     "Xiaomi_Touch_Input_0"
            if (rem >= 5 && memcmp(buf + t, "name:", 5) == 0) {
                const uint8_t *q1 = (const uint8_t *)memchr(buf + t + 5, '"', lineEnd - (t + 5));
                if (q1) {
                    size_t ns = (size_t)(q1 - buf) + 1;
                    const uint8_t *q2 = (const uint8_t *)memchr(buf + ns, '"', lineEnd - ns);
                    if (q2 && q2 > q1 + 1) {
                        curNameStart = (int32_t)ns;
                        curNameLen = (int32_t)((size_t)(q2 - buf) - ns);
                    }
                }
            }
            continue;
        }

        if (first == 'I') {
            if (rem >= 17 && memcmp(buf + t, "INPUT_PROP_DIRECT", 17) == 0) {
                hasDirectProp = YES;
            }
            continue;
        }

        if (first == 'K') {
            // KEY (0001): BTN_MOUSE ...
            if (rem >= 10 && memcmp(buf + t, "KEY (0001)", 10) == 0) {
                if (PadContainsInsensitive(buf, t + 10, lineEnd, "btn_mouse")) {
                    hasBtnMouse = YES;
                }
            }
            continue;
        }

        if (first == 'B') {
            if (PadContainsInsensitive(buf, t, lineEnd, "btn_mouse")) {
                hasBtnMouse = YES;
            }
            continue;
        }

        if (first == 'A') {
            if (rem >= 17 &&
                (buf[t + 16] == 'X' || buf[t + 16] == 'Y') &&
                PadLoadU64(buf + t) == 0x505F544D5F534241ULL &&
                PadLoadU64(buf + t + 8) == 0x5F4E4F495449534FULL) {
                int32_t mn = 0, mx = 0;
                if (PadParseMinMaxC(buf, t + 17, lineEnd, &mn, &mx)) {
                    if (buf[t + 16] == 'X') { minX = mn; maxX = mx; hasX = YES; }
                    else { minY = mn; maxY = mx; hasY = YES; }
                }
            } else if (rem >= 20 && memcmp(buf + t, "ABS (0003):", 11) == 0) {
                // 兼容某些版本把第一个 ABS_MT_POSITION_X 紧跟在 "ABS (0003):" 同一行
                size_t scan = t + 11;
                while (scan < lineEnd && (buf[scan] == ' ' || buf[scan] == '\t')) scan++;
                if (lineEnd - scan >= 17 &&
                    (buf[scan + 16] == 'X' || buf[scan + 16] == 'Y') &&
                    PadLoadU64(buf + scan) == 0x505F544D5F534241ULL &&
                    PadLoadU64(buf + scan + 8) == 0x5F4E4F495449534FULL) {
                    int32_t mn = 0, mx = 0;
                    if (PadParseMinMaxC(buf, scan + 17, lineEnd, &mn, &mx)) {
                        if (buf[scan + 16] == 'X') { minX = mn; maxX = mx; hasX = YES; }
                        else { minY = mn; maxY = mx; hasY = YES; }
                    }
                }
            }
        } else if (first == '0') {
            if (buf[t + 1] == '0' && buf[t + 2] == '3' && (buf[t + 3] == '5' || buf[t + 3] == '6')) {
                int32_t mn = 0, mx = 0;
                if (PadParseMinMaxC(buf, t + 4, lineEnd, &mn, &mx)) {
                    if (buf[t + 3] == '5') { minX = mn; maxX = mx; hasX = YES; }
                    else { minY = mn; maxY = mx; hasY = YES; }
                }
            }
        }
    }

    PAD_COMMIT_CANDIDATE();
    #undef PAD_COMMIT_CANDIDATE

    if (hasBest) {
        *outSpec = bestSpec;
        return YES;
    }
    return NO;
}

static inline void PadTouchAffineMap(const PadTouchAffine *tf, int32_t rawX, int32_t rawY, double *outX, double *outY) {
    int32_t cx = rawX < tf->minX ? tf->minX : (rawX > tf->maxX ? tf->maxX : rawX);
    int32_t cy = rawY < tf->minY ? tf->minY : (rawY > tf->maxY ? tf->maxY : rawY);
    double dx = (double)(cx - tf->minX);
    double dy = (double)(cy - tf->minY);
    *outX = tf->tx + tf->a * dx + tf->b * dy;
    *outY = tf->ty + tf->c * dx + tf->d * dy;
}

void PadTouchProcessorResetC(PadTouchProcessorStateC *st, PadTouchActionC * _Nullable outResetAction, BOOL * _Nullable outHasAction) {
    BOOL emitted = NO;
    if (st->isLeftButtonHeld && st->hasLastSinglePoint && outResetAction) {
        outResetAction->kind = PadTouchActionLeftUp;
        outResetAction->x = st->lastSingleX;
        outResetAction->y = st->lastSingleY;
        outResetAction->deltaX = 0;
        outResetAction->deltaY = 0;
        emitted = YES;
    }
    if (outHasAction) *outHasAction = emitted;
    memset(st, 0, sizeof(*st));
    for (int i = 0; i < 16; i++) {
        st->slots[i].trackingId = -1;
    }
}

static inline void PadTouchApplyAbsC(PadTouchProcessorStateC *st, uint16_t code, uint32_t value) {
    int32_t idx = st->currentSlot;
    switch (code) {
        case 0x0035: // ABS_MT_POSITION_X
            if ((uint32_t)idx < 16U) {
                PadTouchSlotC *s = &st->slots[idx];
                s->x = (int32_t)value;
                s->hasX = 1;
                if (s->trackingId != -1 && s->hasY) st->activeSlotMask |= (uint16_t)(1U << idx);
            }
            break;
        case 0x0036: // ABS_MT_POSITION_Y
            if ((uint32_t)idx < 16U) {
                PadTouchSlotC *s = &st->slots[idx];
                s->y = (int32_t)value;
                s->hasY = 1;
                if (s->trackingId != -1 && s->hasX) st->activeSlotMask |= (uint16_t)(1U << idx);
            }
            break;
        case 0x0039: // ABS_MT_TRACKING_ID
            if ((uint32_t)idx < 16U) {
                PadTouchSlotC *s = &st->slots[idx];
                if (value == 0xFFFFFFFFU) {
                    s->trackingId = -1;
                    st->activeSlotMask &= (uint16_t)~(1U << idx);
                } else {
                    s->trackingId = (int32_t)value;
                    if (s->hasX && s->hasY) st->activeSlotMask |= (uint16_t)(1U << idx);
                }
            }
            break;
        case 0x002F: // ABS_MT_SLOT
            st->currentSlot = (int32_t)value;
            break;
        default:
            break;
    }
}

static inline void PadTouchEmitAction(PadTouchActionC *outActions, size_t maxActions, size_t *ioCount, PadTouchActionKind kind, double x, double y, int32_t dx, int32_t dy) {
    size_t c = *ioCount;
    if (c < maxActions) {
        outActions[c].kind = kind;
        outActions[c].x = x;
        outActions[c].y = y;
        outActions[c].deltaX = dx;
        outActions[c].deltaY = dy;
        *ioCount = c + 1;
    }
}

static inline void PadTouchCommitFrameC(PadTouchProcessorStateC *st,
                                        const PadTouchAffine *tf,
                                        double timestamp,
                                        BOOL coalesceInline,
                                        PadTouchActionC *outActions,
                                        size_t maxActions,
                                        size_t *ioCount) {
    uint16_t mask = st->activeSlotMask;
    int activeCount = __builtin_popcount((unsigned int)mask);

    if (activeCount == 1) {
        int idx0 = __builtin_ctz((unsigned int)mask);
        PadTouchSlotC *s0 = &st->slots[idx0];
        double px, py;
        PadTouchAffineMap(tf, s0->x, s0->y, &px, &py);

        if (st->activeGestureFingerCount == 0) {
            st->isLeftButtonHeld = 1;
            st->hasLastSinglePoint = 1;
            st->lastSingleX = px;
            st->lastSingleY = py;
            PadTouchEmitAction(outActions, maxActions, ioCount, PadTouchActionLeftDown, px, py, 0, 0);
        } else if (st->activeGestureFingerCount == 1 && st->hasLastSinglePoint) {
            double dx = px - st->lastSingleX;
            double dy = py - st->lastSingleY;
            if ((dx * dx + dy * dy) >= 0.25) {
                st->lastSingleX = px;
                st->lastSingleY = py;
                size_t c = *ioCount;
                if (coalesceInline && c > 0 && outActions[c - 1].kind == PadTouchActionLeftDrag) {
                    outActions[c - 1].x = px;
                    outActions[c - 1].y = py;
                } else {
                    PadTouchEmitAction(outActions, maxActions, ioCount, PadTouchActionLeftDrag, px, py, 0, 0);
                }
            }
        }
        st->activeGestureFingerCount = 1;
    } else if (activeCount >= 2) {
        if (st->isLeftButtonHeld && st->hasLastSinglePoint) {
            PadTouchEmitAction(outActions, maxActions, ioCount, PadTouchActionLeftUp, st->lastSingleX, st->lastSingleY, 0, 0);
            st->isLeftButtonHeld = 0;
        }
        int idx0 = __builtin_ctz((unsigned int)mask);
        uint16_t remMask = (uint16_t)(mask & (mask - 1));
        int idx1 = __builtin_ctz((unsigned int)remMask);
        double p0x, p0y, p1x, p1y;
        PadTouchAffineMap(tf, st->slots[idx0].x, st->slots[idx0].y, &p0x, &p0y);
        PadTouchAffineMap(tf, st->slots[idx1].x, st->slots[idx1].y, &p1x, &p1y);
        double cx = (p0x + p1x) * 0.5;
        double cy = (p0y + p1y) * 0.5;

        if (st->activeGestureFingerCount < 2) {
            st->hasTwoFingerStart = 1;
            st->hasTwoFingerLast = 1;
            st->twoFingerStartX = cx; st->twoFingerStartY = cy;
            st->twoFingerLastX = cx;  st->twoFingerLastY = cy;
            st->twoFingerStartTime = timestamp;
            st->twoFingerMaxTravelSq = 0.0;
        } else if (st->hasTwoFingerLast && st->hasTwoFingerStart) {
            double tdx = cx - st->twoFingerStartX;
            double tdy = cy - st->twoFingerStartY;
            double travelSq = tdx * tdx + tdy * tdy;
            if (travelSq > st->twoFingerMaxTravelSq) st->twoFingerMaxTravelSq = travelSq;

            int32_t dx = (int32_t)llround(cx - st->twoFingerLastX);
            int32_t dy = (int32_t)llround(cy - st->twoFingerLastY);
            if (abs(dx) >= 2 || abs(dy) >= 2) {
                size_t c = *ioCount;
                if (coalesceInline && c > 0 && outActions[c - 1].kind == PadTouchActionScroll) {
                    outActions[c - 1].x = cx;
                    outActions[c - 1].y = cy;
                    outActions[c - 1].deltaX += dx;
                    outActions[c - 1].deltaY += dy;
                } else {
                    PadTouchEmitAction(outActions, maxActions, ioCount, PadTouchActionScroll, cx, cy, dx, dy);
                }
                st->twoFingerLastX = cx;
                st->twoFingerLastY = cy;
            }
        }
        st->activeGestureFingerCount = 2;
    } else {
        if (st->isLeftButtonHeld && st->hasLastSinglePoint) {
            PadTouchEmitAction(outActions, maxActions, ioCount, PadTouchActionLeftUp, st->lastSingleX, st->lastSingleY, 0, 0);
            st->isLeftButtonHeld = 0;
        } else if (st->activeGestureFingerCount == 2 &&
                   st->hasTwoFingerStart &&
                   (timestamp - st->twoFingerStartTime) <= 0.35 &&
                   st->twoFingerMaxTravelSq <= 324.0) {
            PadTouchEmitAction(outActions, maxActions, ioCount, PadTouchActionRightClick, st->twoFingerStartX, st->twoFingerStartY, 0, 0);
        }
        st->activeGestureFingerCount = 0;
        st->hasLastSinglePoint = 0;
        st->hasTwoFingerStart = 0;
        st->hasTwoFingerLast = 0;
        st->twoFingerMaxTravelSq = 0.0;
    }
}

size_t PadTouchProcessBinaryChunkC(PadTouchProcessorStateC * __restrict state,
                                   const uint8_t * __restrict buf,
                                   size_t len,
                                   const PadTouchAffine * __restrict tf,
                                   double timestamp,
                                   BOOL coalesceInline,
                                   PadTouchActionC * __restrict outActions,
                                   size_t maxActions,
                                   size_t * __restrict outActionCount) {
    size_t count = 0;
    const uint8_t *ptr = buf;
    const uint8_t *end = buf + len;
    const int32_t minX = tf->minX, maxX = tf->maxX, minY = tf->minY, maxY = tf->maxY;
    const double a = tf->a, b = tf->b, tx = tf->tx, c = tf->c, d = tf->d, ty = tf->ty;

    while (ptr + 24U <= end) {
        uint16_t type = PadLoadU16(ptr + 16);
        uint16_t code = PadLoadU16(ptr + 18);
        uint32_t value = PadLoadU32(ptr + 20);
        ptr += 24U;

        if (__builtin_expect(type == 0x0003, 1)) {
            int32_t idx = state->currentSlot;
            if (__builtin_expect((uint32_t)idx < 16U, 1)) {
                PadTouchSlotC *s = &state->slots[idx];
                if (code == 0x0035) {
                    s->x = (int32_t)value;
                    s->hasX = 1;
                    if (s->trackingId != -1 && s->hasY) state->activeSlotMask |= (uint16_t)(1U << idx);
                } else if (code == 0x0036) {
                    s->y = (int32_t)value;
                    s->hasY = 1;
                    if (s->trackingId != -1 && s->hasX) state->activeSlotMask |= (uint16_t)(1U << idx);
                } else if (code == 0x0039) {
                    if (value == 0xFFFFFFFFU) {
                        s->trackingId = -1;
                        state->activeSlotMask &= (uint16_t)~(1U << idx);
                    } else {
                        s->trackingId = (int32_t)value;
                        if (s->hasX && s->hasY) state->activeSlotMask |= (uint16_t)(1U << idx);
                    }
                } else if (code == 0x002F) {
                    state->currentSlot = (int32_t)value;
                }
            } else if (code == 0x002F) {
                state->currentSlot = (int32_t)value;
            }
        } else if (type == 0x0000 && code == 0x0000) {
            // 99% 高频单指 slot-0 拖动内联快路径：0 popcount / 0 ctz / 寄存器缓存仿射矩阵
            if (__builtin_expect(state->activeSlotMask == 1U && state->activeGestureFingerCount == 1 && state->hasLastSinglePoint != 0, 1)) {
                int32_t rx = state->slots[0].x;
                int32_t ry = state->slots[0].y;
                if (rx < minX) rx = minX; else if (rx > maxX) rx = maxX;
                if (ry < minY) ry = minY; else if (ry > maxY) ry = maxY;
                double dx0 = (double)(rx - minX);
                double dy0 = (double)(ry - minY);
                double px = tx + a * dx0 + b * dy0;
                double py = ty + c * dx0 + d * dy0;
                double ddx = px - state->lastSingleX;
                double ddy = py - state->lastSingleY;
                if ((ddx * ddx + ddy * ddy) >= 0.25) {
                    state->lastSingleX = px;
                    state->lastSingleY = py;
                    if (coalesceInline && count > 0 && outActions[count - 1].kind == PadTouchActionLeftDrag) {
                        outActions[count - 1].x = px;
                        outActions[count - 1].y = py;
                    } else if (count < maxActions) {
                        outActions[count].kind = PadTouchActionLeftDrag;
                        outActions[count].x = px;
                        outActions[count].y = py;
                        outActions[count].deltaX = 0;
                        outActions[count].deltaY = 0;
                        count++;
                    }
                }
            } else {
                PadTouchCommitFrameC(state, tf, timestamp, coalesceInline, outActions, maxActions, &count);
            }
        }
    }
    if (outActionCount) *outActionCount = count;
    return (size_t)(ptr - buf);
}

static inline BOOL PadParseHexU32C(const uint8_t *p, size_t len, uint32_t *outVal) {
    if (__builtin_expect(len == 8, 1)) {
        uint8_t d0 = kPadHexVal[p[0]], d1 = kPadHexVal[p[1]], d2 = kPadHexVal[p[2]], d3 = kPadHexVal[p[3]];
        uint8_t d4 = kPadHexVal[p[4]], d5 = kPadHexVal[p[5]], d6 = kPadHexVal[p[6]], d7 = kPadHexVal[p[7]];
        if (__builtin_expect(((d0 | d1 | d2 | d3 | d4 | d5 | d6 | d7) & 0xF0) != 0, 0)) return NO;
        *outVal = ((uint32_t)d0 << 28) | ((uint32_t)d1 << 24) | ((uint32_t)d2 << 20) | ((uint32_t)d3 << 16) |
                  ((uint32_t)d4 << 12) | ((uint32_t)d5 << 8)  | ((uint32_t)d6 << 4)  | (uint32_t)d7;
        return YES;
    }
    if (len == 0) return NO;
    uint32_t acc = 0;
    for (size_t i = 0; i < len; i++) {
        uint8_t d = kPadHexVal[p[i]];
        if (d == 0xFF) return NO;
        acc = (acc << 4) | (uint32_t)d;
    }
    *outVal = acc;
    return YES;
}

static inline void PadTouchProcessUTF8LineInternal(PadTouchProcessorStateC *st,
                                                   const uint8_t *buf,
                                                   size_t start,
                                                   size_t end,
                                                   const PadTouchAffine *tf,
                                                   double timestamp,
                                                   BOOL coalesceInline,
                                                   PadTouchActionC *outActions,
                                                   size_t maxActions,
                                                   size_t *ioCount) {
    size_t i = start;
    while (i < end && (buf[i] == ' ' || buf[i] == '\t' || buf[i] == '\r')) i++;
    if (i >= end) return;

    if (buf[i] == '[') {
        const uint8_t *rb = (const uint8_t *)memchr(buf + i + 1, ']', end - (i + 1));
        if (!rb) return;
        i = (size_t)(rb - buf) + 1;
        while (i < end && (buf[i] == ' ' || buf[i] == '\t')) i++;
    }

    if (end - i < 18) return;
    if (buf[i] != 'E' || buf[i + 1] != 'V' || buf[i + 2] != '_') return;
    uint8_t sep0 = buf[i + 6];
    if (sep0 != ' ' && sep0 != '\t') return;

    uint8_t b3 = buf[i + 3], b4 = buf[i + 4], b5 = buf[i + 5];
    size_t t1Start = i + 7;
    while (t1Start < end && (buf[t1Start] == ' ' || buf[t1Start] == '\t')) t1Start++;
    size_t t1End = t1Start;
    while (t1End < end && buf[t1End] != ' ' && buf[t1End] != '\t' && buf[t1End] != '\r') t1End++;
    size_t t1Len = t1End - t1Start;

    if (b3 == 'A' && b4 == 'B' && b5 == 'S') {
        size_t t2Start = t1End;
        while (t2Start < end && (buf[t2Start] == ' ' || buf[t2Start] == '\t')) t2Start++;
        size_t t2End = end;
        while (t2End > t2Start && (buf[t2End - 1] == ' ' || buf[t2End - 1] == '\t' || buf[t2End - 1] == '\r')) t2End--;
        if (t2End <= t2Start) return;

        const uint8_t *p1 = buf + t1Start;
        uint32_t val = 0;
        switch (t1Len) {
            case 17: // ABS_MT_POSITION_X / Y
                if (PadLoadU64(p1) == 0x505F544D5F534241ULL && PadLoadU64(p1 + 8) == 0x5F4E4F495449534FULL) {
                    uint8_t axis = p1[16];
                    if (PadParseHexU32C(buf + t2Start, t2End - t2Start, &val)) {
                        if (axis == 'X') PadTouchApplyAbsC(st, 0x0035, val);
                        else if (axis == 'Y') PadTouchApplyAbsC(st, 0x0036, val);
                    }
                }
                break;
            case 18: // ABS_MT_TRACKING_ID
                if (PadLoadU64(p1) == 0x545F544D5F534241ULL &&
                    PadLoadU64(p1 + 8) == 0x5F474E494B434152ULL &&
                    PadLoadU16(p1 + 16) == 0x4449U) {
                    if (PadParseHexU32C(buf + t2Start, t2End - t2Start, &val)) {
                        PadTouchApplyAbsC(st, 0x0039, val);
                    }
                }
                break;
            case 11: // ABS_MT_SLOT
                if (PadLoadU64(p1) == 0x535F544D5F534241ULL && p1[8] == 'L' && p1[9] == 'O' && p1[10] == 'T') {
                    if (!PadParseHexU32C(buf + t2Start, t2End - t2Start, &val)) val = 0;
                    PadTouchApplyAbsC(st, 0x002F, val);
                }
                break;
            default:
                break;
        }
        return;
    }

    if (b3 == 'S' && b4 == 'Y' && b5 == 'N' && t1Len == 10) {
        const uint8_t *p1 = buf + t1Start;
        if (PadLoadU64(p1) == 0x4F5045525F4E5953ULL && PadLoadU16(p1 + 8) == 0x5452U) {
            PadTouchCommitFrameC(st, tf, timestamp, coalesceInline, outActions, maxActions, ioCount);
        }
    }
}

void PadTouchProcessUTF8LineC(PadTouchProcessorStateC *state,
                               const uint8_t *buf,
                               size_t len,
                               const PadTouchAffine *tf,
                               double timestamp,
                               BOOL coalesceInline,
                               PadTouchActionC *outActions,
                               size_t maxActions,
                               size_t *outActionCount) {
    size_t count = 0;
    PadTouchProcessUTF8LineInternal(state, buf, 0, len, tf, timestamp, coalesceInline, outActions, maxActions, &count);
    if (outActionCount) *outActionCount = count;
}

size_t PadTouchProcessUTF8ChunkC(PadTouchProcessorStateC *state,
                                 const uint8_t *buf,
                                 size_t len,
                                 const PadTouchAffine *tf,
                                 double timestamp,
                                 BOOL coalesceInline,
                                 PadTouchActionC *outActions,
                                 size_t maxActions,
                                 size_t *outActionCount) {
    size_t count = 0;
    size_t lineStart = 0;
    while (lineStart < len) {
        const uint8_t *nl = (const uint8_t *)memchr(buf + lineStart, '\n', len - lineStart);
        if (!nl) break;
        size_t nlIdx = (size_t)(nl - buf);
        if (nlIdx > lineStart) {
            PadTouchProcessUTF8LineInternal(state, buf, lineStart, nlIdx, tf, timestamp, coalesceInline, outActions, maxActions, &count);
        }
        lineStart = nlIdx + 1;
    }
    if (outActionCount) *outActionCount = count;
    return lineStart;
}

// MARK: - 6. 极速纯 C -O3 RemoComp 输出解析器（零 String 分配切片）

static inline BOOL PadParseUnsignedIntC(const uint8_t *buf, size_t start, size_t end, int32_t *outVal) {
    size_t i = start;
    int32_t acc = 0;
    while (i < end) {
        uint8_t d = (uint8_t)(buf[i] - '0');
        if (d <= 9) { acc = acc * 10 + (int32_t)d; i++; }
        else break;
    }
    if (i == start) return NO;
    *outVal = acc;
    return YES;
}

static inline BOOL PadParseUnsignedU64C(const uint8_t *buf, size_t start, size_t end, uint64_t *outVal) {
    size_t i = start;
    uint64_t acc = 0;
    while (i < end) {
        uint8_t d = (uint8_t)(buf[i] - '0');
        if (d <= 9) { acc = acc * 10ULL + (uint64_t)d; i++; }
        else break;
    }
    if (i == start) return NO;
    *outVal = acc;
    return YES;
}

static inline BOOL PadRemoCompParseLineInternal(const uint8_t *buf, size_t start, size_t end, PadRemoCompEventSpan *outEv) {
    if (end > start && buf[end - 1] == '\r') end--;
    if (end - start < 6) return NO;

    const uint8_t *br = (const uint8_t *)memchr(buf + start, '[', end - start);
    if (!br) return NO;
    size_t b = (size_t)(br - buf);
    if (end - b < 6) return NO;

    switch (buf[b + 1]) {
        case 'P': { // [PAIR]
            if (PadLoadU32(buf + b + 1) != 0x52494150U || buf[b + 5] != ']') return NO;
            size_t scan = b + 6;
            while (scan < end) {
                const uint8_t *eq = (const uint8_t *)memchr(buf + scan, '=', end - scan);
                if (!eq) return NO;
                size_t i = (size_t)(eq - buf);
                if (i >= b + 12 &&
                    buf[i - 6] == 's' && buf[i - 5] == 'e' && buf[i - 4] == 'c' &&
                    buf[i - 3] == 'r' && buf[i - 2] == 'e' && buf[i - 1] == 't') {
                    size_t vs = i + 1;
                    size_t ve = vs;
                    while (ve < end) {
                        uint8_t c = buf[ve];
                        if ((c >= '0' && c <= '9') || (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || c == '-') ve++;
                        else break;
                    }
                    if (ve > vs) {
                        outEv->kind = PadRemoCompEventPair;
                        outEv->strStart = (int32_t)vs;
                        outEv->strLen = (int32_t)(ve - vs);
                        outEv->intVal = 0;
                        outEv->uint64Val = 0;
                        return YES;
                    }
                    return NO;
                }
                scan = i + 1;
            }
            return NO;
        }

        case 'R': { // [READY]
            if (end - b < 7 || PadLoadU32(buf + b + 1) != 0x44414552U || buf[b + 5] != 'Y' || buf[b + 6] != ']') return NO;
            size_t scan = b + 7;
            while (scan < end) {
                const uint8_t *col = (const uint8_t *)memchr(buf + scan, ':', end - scan);
                if (!col) return NO;
                size_t i = (size_t)(col - buf);
                if (i > b + 7 && i + 1 < end && buf[i + 1] >= '0' && buf[i + 1] <= '9') {
                    size_t as = i;
                    BOOL sawDot = NO;
                    while (as > b + 7) {
                        uint8_t prev = buf[as - 1];
                        if (prev >= '0' && prev <= '9') as--;
                        else if (prev == '.') { sawDot = YES; as--; }
                        else break;
                    }
                    if (sawDot && as < i) {
                        size_t ae = i + 1;
                        while (ae < end && buf[ae] >= '0' && buf[ae] <= '9') ae++;
                        int32_t udpPort = 24501;
                        if (ae < end) {
                            const uint8_t *uc = (const uint8_t *)memchr(buf + ae, ':', end - ae);
                            if (uc) {
                                size_t k = (size_t)(uc - buf);
                                if (k >= ae + 4 && buf[k - 4] == 'U' && buf[k - 3] == 'D' && buf[k - 2] == 'P' && buf[k - 1] == ' ') {
                                    PadParseUnsignedIntC(buf, k + 1, end, &udpPort);
                                }
                            }
                        }
                        outEv->kind = PadRemoCompEventReady;
                        outEv->strStart = (int32_t)as;
                        outEv->strLen = (int32_t)(ae - as);
                        outEv->intVal = udpPort;
                        outEv->uint64Val = 0;
                        return YES;
                    }
                }
                scan = i + 1;
            }
            return NO;
        }

        case 'S': { // [STATS]
            if (end - b < 7 || PadLoadU32(buf + b + 1) != 0x54415453U || buf[b + 5] != 'S' || buf[b + 6] != ']') return NO;
            int32_t sessions = 0;
            uint64_t frames = 0;
            BOOL gotS = NO, gotF = NO;
            size_t scan = b + 7;
            while (scan < end && !(gotS && gotF)) {
                const uint8_t *eq = (const uint8_t *)memchr(buf + scan, '=', end - scan);
                if (!eq) break;
                size_t i = (size_t)(eq - buf);
                if (!gotS && i >= b + 22 && buf[i - 1] == 's' && buf[i - 2] == 'n' && memcmp(buf + i - 15, "active_sessions", 15) == 0) {
                    if (PadParseUnsignedIntC(buf, i + 1, end, &sessions)) gotS = YES;
                } else if (!gotF && i >= b + 19 && buf[i - 1] == 's' && buf[i - 2] == 'e' && memcmp(buf + i - 12, "video_frames", 12) == 0) {
                    if (PadParseUnsignedU64C(buf, i + 1, end, &frames)) gotF = YES;
                }
                scan = i + 1;
            }
            outEv->kind = PadRemoCompEventStats;
            outEv->strStart = 0;
            outEv->strLen = 0;
            outEv->intVal = sessions;
            outEv->uint64Val = frames;
            return YES;
        }

        default:
            return NO;
    }
}

BOOL PadRemoCompParseLineUTF8C(const uint8_t *buf, size_t len, PadRemoCompEventSpan *outEvent) {
    if (!buf || !outEvent) return NO;
    return PadRemoCompParseLineInternal(buf, 0, len, outEvent);
}

size_t PadRemoCompParseChunkUTF8C(const uint8_t *buf,
                                  size_t len,
                                  PadRemoCompEventSpan *outEvents,
                                  size_t maxEvents,
                                  size_t *outEventCount) {
    size_t count = 0;
    size_t lineStart = 0;
    while (lineStart < len) {
        const uint8_t *nl = (const uint8_t *)memchr(buf + lineStart, '\n', len - lineStart);
        if (!nl) break;
        size_t nlIdx = (size_t)(nl - buf);
        if (nlIdx > lineStart && count < maxEvents) {
            if (PadRemoCompParseLineInternal(buf, lineStart, nlIdx, &outEvents[count])) {
                count++;
            }
        }
        lineStart = nlIdx + 1;
    }
    if (outEventCount) *outEventCount = count;
    return lineStart;
}

@interface CGVirtualDisplayDescriptor : NSObject
@property (nonatomic, copy) NSString *name;
@property (nonatomic, assign) uint32_t maxPixelsWide;
@property (nonatomic, assign) uint32_t maxPixelsHigh;
@property (nonatomic, assign) CGSize sizeInMillimeters;
@property (nonatomic, strong) dispatch_queue_t queue;
@property (nonatomic, assign) uint32_t productID;
@property (nonatomic, assign) uint32_t vendorID;
@property (nonatomic, assign) uint32_t serialNum;
@property (nonatomic, assign) CGPoint redPrimary;
@property (nonatomic, assign) CGPoint greenPrimary;
@property (nonatomic, assign) CGPoint bluePrimary;
@property (nonatomic, assign) CGPoint whitePoint;
@end

@interface CGVirtualDisplayMode : NSObject
- (instancetype)initWithWidth:(uint32_t)width height:(uint32_t)height refreshRate:(double)refreshRate;
@end

@interface CGVirtualDisplaySettings : NSObject
@property (nonatomic, copy) NSArray *modes;
@property (nonatomic, assign) uint32_t hiDPI;
@property (nonatomic, assign) uint32_t rotation;
@end

@interface CGVirtualDisplay : NSObject
- (instancetype)initWithDescriptor:(CGVirtualDisplayDescriptor *)descriptor;
- (BOOL)applySettings:(CGVirtualDisplaySettings *)settings;
@property (nonatomic, readonly) CGDirectDisplayID displayID;
@end

@interface VirtualDisplayBridge () {
    id _activeDisplay;
    CGDirectDisplayID _currentDisplayID;
    CGDirectDisplayID _mirroredTargetDisplayID;
    BOOL _isMirroring;
    CGSize _logicalSize;
    CGSize _physicalPixelSize;
    double _currentRefreshRate;
    BOOL _isPortrait;
    DisplayPlacement _currentPlacement;
    CGDirectDisplayID _preferredExternalDisplayID;
    BOOL _isConfiguring;
    NSUInteger _configGeneration;
    NSInteger _currentScaleTier;
    MiPadPreset _lastPreset;
    uint32_t _lastCustomW;
    uint32_t _lastCustomH;
    BOOL _lastHiDPI;
    uint32_t _createdMaxWide;
    uint32_t _createdMaxHigh;
    BOOL _createdIsPortrait;
    id _cachedSCFilter;
    CGDirectDisplayID _cachedSCFilterDisplayID;
    CGSize _cachedSCDisplaySize;
}
@end

@implementation VirtualDisplayBridge

+ (instancetype)shared {
    static VirtualDisplayBridge *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[VirtualDisplayBridge alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _activeDisplay = nil;
        _currentDisplayID = 0;
        _mirroredTargetDisplayID = 0;
        _isMirroring = NO;
        _logicalSize = CGSizeZero;
        _physicalPixelSize = CGSizeZero;
        _currentRefreshRate = 60.0;
        _isPortrait = NO;
        _currentPlacement = DisplayPlacementRight;
        _preferredExternalDisplayID = 0;
        _isConfiguring = NO;
        _configGeneration = 0;
        _currentScaleTier = 1;
    }
    return self;
}

- (BOOL)isConfiguring {
    return _isConfiguring;
}

- (BOOL)isActive {
    return _activeDisplay != nil && _currentDisplayID != 0;
}

- (BOOL)isMirroring {
    if (_currentDisplayID == 0 || _mirroredTargetDisplayID == 0) return NO;
    if (!CGDisplayIsOnline(_mirroredTargetDisplayID)) {
        return NO;
    }
    if (!_isConfiguring && CGDisplayMirrorsDisplay(_mirroredTargetDisplayID) != _currentDisplayID) {
        return NO;
    }
    return _isMirroring;
}

- (CGDirectDisplayID)currentDisplayID {
    return _currentDisplayID;
}

- (CGDirectDisplayID)mirroredTargetDisplayID {
    return _mirroredTargetDisplayID;
}

- (CGSize)logicalSize {
    return _logicalSize;
}

- (CGSize)physicalPixelSize {
    return _physicalPixelSize;
}

- (double)currentRefreshRate {
    return _currentRefreshRate;
}

- (CGSize)physicalLinkPixelSize {
    CGDirectDisplayID target = _mirroredTargetDisplayID;
    if (target == 0 || !CGDisplayIsOnline(target)) return CGSizeZero;
    CGDisplayModeRef mode = CGDisplayCopyDisplayMode(target);
    if (!mode) return CGSizeZero;
    CGSize sz = CGSizeMake((CGFloat)CGDisplayModeGetPixelWidth(mode), (CGFloat)CGDisplayModeGetPixelHeight(mode));
    CGDisplayModeRelease(mode);
    return sz;
}

- (double)physicalLinkRefreshRate {
    CGDirectDisplayID target = _mirroredTargetDisplayID;
    if (target == 0 || !CGDisplayIsOnline(target)) return 0.0;
    CGDisplayModeRef mode = CGDisplayCopyDisplayMode(target);
    if (!mode) return 0.0;
    double hz = CGDisplayModeGetRefreshRate(mode);
    CGDisplayModeRelease(mode);
    return hz;
}

- (BOOL)isPortrait {
    return _isPortrait;
}

- (DisplayPlacement)currentPlacement {
    return _currentPlacement;
}

- (CGDirectDisplayID)preferredExternalDisplayID {
    return _preferredExternalDisplayID;
}

- (void)setPreferredExternalDisplayID:(CGDirectDisplayID)preferredExternalDisplayID {
    _preferredExternalDisplayID = preferredExternalDisplayID;
}

+ (NSInteger)scorePhysicalModeWidth:(size_t)width
                             height:(size_t)height
                         pixelWidth:(size_t)pixelWidth
                        pixelHeight:(size_t)pixelHeight
                        refreshRate:(double)refreshRate
                   targetPixelWidth:(size_t)targetPixelWidth
                  targetPixelHeight:(size_t)targetPixelHeight
                  targetRefreshRate:(double)targetRefreshRate {
    if (pixelWidth == 0 || pixelHeight == 0 || width == 0 || height == 0) return -100000;
    NSInteger score = 0;

    // 1. 刷新率匹配权重最高：强烈优先目标刷新率（如 120Hz），杜绝回退到 60Hz
    if (targetRefreshRate > 0.0 && refreshRate > 0.0) {
        double hzDiff = fabs(refreshRate - targetRefreshRate);
        if (hzDiff <= 1.5) {
            score += 1200;
        } else if (refreshRate < targetRefreshRate) {
            score -= (NSInteger)((targetRefreshRate - refreshRate) * 10.0);
        } else {
            score -= (NSInteger)((refreshRate - targetRefreshRate) * 2.0);
        }
    }

    // 2. macOS 硬件镜像机制要求：物理从屏需为 2x HiDPI 模式（pixelWidth >= width * 2 且物理像素 >= 目标像素），
    //    主控虚拟屏才能保持 2x HiDPI (3408x2272) 不降级为 1x 模糊模式
    BOOL isPhysicalHiDPI = (pixelWidth >= width * 2 && pixelHeight >= height * 2);
    if (isPhysicalHiDPI && pixelWidth >= targetPixelWidth && pixelHeight >= targetPixelHeight) {
        score += 800;
    }

    // 3. 物理像素尺寸贴近度（优先点对点匹配，其次最小超集）
    if (pixelWidth == targetPixelWidth && pixelHeight == targetPixelHeight) {
        score += 500;
    } else if (pixelWidth >= targetPixelWidth && pixelHeight >= targetPixelHeight && targetPixelWidth > 0 && targetPixelHeight > 0) {
        double wDiff = ((double)pixelWidth - (double)targetPixelWidth) / (double)targetPixelWidth;
        double hDiff = ((double)pixelHeight - (double)targetPixelHeight) / (double)targetPixelHeight;
        score += 300 - (NSInteger)((wDiff + hDiff) * 200.0);
    } else if (targetPixelWidth > 0 && targetPixelHeight > 0) {
        double wDiff = fabs((double)pixelWidth - (double)targetPixelWidth) / (double)targetPixelWidth;
        double hDiff = fabs((double)pixelHeight - (double)targetPixelHeight) / (double)targetPixelHeight;
        score -= (NSInteger)((wDiff + hDiff) * 300.0);
    }

    return score;
}

- (CGDisplayModeRef _Nullable)copyBestVirtualModeForLogicalSize:(CGSize)targetSize
                                                          hiDPI:(BOOL)hiDPI
                                                    refreshRate:(double)targetRefreshRate {
    if (_currentDisplayID == 0 || !CGDisplayIsOnline(_currentDisplayID)) return NULL;
    CFDictionaryRef opt = (__bridge CFDictionaryRef)@{
        (id)kCGDisplayShowDuplicateLowResolutionModes: @YES
    };
    NSArray *displayModes = CFBridgingRelease(CGDisplayCopyAllDisplayModes(_currentDisplayID, opt));
    if (displayModes.count == 0) return NULL;

    CGDisplayModeRef chosenMode = NULL;
    NSInteger bestScore = NSIntegerMin;
    for (id modeObj in displayModes) {
        CGDisplayModeRef m = (__bridge CGDisplayModeRef)modeObj;
        size_t mw = CGDisplayModeGetWidth(m);
        size_t mh = CGDisplayModeGetHeight(m);
        if (mw == (size_t)targetSize.width && mh == (size_t)targetSize.height) {
            size_t pw = CGDisplayModeGetPixelWidth(m);
            BOOL isHiDPI = (pw >= mw * 2);
            double hz = CGDisplayModeGetRefreshRate(m);
            NSInteger score = 0;
            if (hiDPI && isHiDPI) score += 500;
            else if (!hiDPI && !isHiDPI) score += 500;
            if (fabs(hz - targetRefreshRate) <= 1.5) score += 200;
            if (score > bestScore) {
                bestScore = score;
                chosenMode = m;
            }
        }
    }
    if (chosenMode) {
        CGDisplayModeRetain(chosenMode);
    }
    return chosenMode;
}

- (void)ensureVirtualDisplayHiDPIIfNeeded {
    if (_currentDisplayID == 0 || !CGDisplayIsOnline(_currentDisplayID) || !_lastHiDPI) return;
    CGDisplayModeRef cur = CGDisplayCopyDisplayMode(_currentDisplayID);
    if (!cur) return;
    size_t cw = CGDisplayModeGetWidth(cur);
    size_t ch = CGDisplayModeGetHeight(cur);
    size_t cpw = CGDisplayModeGetPixelWidth(cur);
    CGDisplayModeRelease(cur);

    BOOL matchesLogical = (cw == (size_t)_logicalSize.width && ch == (size_t)_logicalSize.height);
    BOOL isHiDPI = (cpw >= cw * 2);
    if (matchesLogical && isHiDPI) return;

    CGDisplayModeRef bestVirt = [self copyBestVirtualModeForLogicalSize:_logicalSize hiDPI:YES refreshRate:_currentRefreshRate];
    if (!bestVirt) return;
    CGDisplayConfigRef cfg;
    if (CGBeginDisplayConfiguration(&cfg) == kCGErrorSuccess) {
        CGConfigureDisplayWithDisplayMode(cfg, _currentDisplayID, bestVirt, NULL);
        if (CGCompleteDisplayConfiguration(cfg, kCGConfigureForSession) != kCGErrorSuccess) {
            CGCancelDisplayConfiguration(cfg);
        } else {
            PadDisplayLog([NSString stringWithFormat:@"[Probe] restored virtual HiDPI mode: %.0fx%.0f @%.0fHz (physNow=%.0fx%.0f@%.0fHz)",
                           _logicalSize.width, _logicalSize.height, _currentRefreshRate,
                           self.physicalLinkPixelSize.width, self.physicalLinkPixelSize.height, self.physicalLinkRefreshRate]);
        }
    }
    CGDisplayModeRelease(bestVirt);
}

- (CGDisplayModeRef _Nullable)copyBestPhysicalModeForDisplay:(CGDirectDisplayID)displayID
                                             targetPixelSize:(CGSize)targetPixelSize
                                           targetRefreshRate:(double)targetRefreshRate {
    if (displayID == 0 || !CGDisplayIsOnline(displayID)) return NULL;
    CFDictionaryRef opt = (__bridge CFDictionaryRef)@{
        (id)kCGDisplayShowDuplicateLowResolutionModes: @YES
    };
    NSArray *modes = CFBridgingRelease(CGDisplayCopyAllDisplayModes(displayID, opt));
    if (modes.count == 0) return NULL;

    // 物理 DP 面板始终以横向物理像素输出（竖屏时 macOS 会自动旋转镜像内容，DP 链路自身仍是横向 3408x2272）
    size_t targetPW = (size_t)MAX(targetPixelSize.width, targetPixelSize.height);
    size_t targetPH = (size_t)MIN(targetPixelSize.width, targetPixelSize.height);

    CGDisplayModeRef best = NULL;
    NSInteger bestScore = NSIntegerMin;
    for (id obj in modes) {
        CGDisplayModeRef m = (__bridge CGDisplayModeRef)obj;
        NSInteger sc = [VirtualDisplayBridge scorePhysicalModeWidth:CGDisplayModeGetWidth(m)
                                                             height:CGDisplayModeGetHeight(m)
                                                         pixelWidth:CGDisplayModeGetPixelWidth(m)
                                                        pixelHeight:CGDisplayModeGetPixelHeight(m)
                                                        refreshRate:CGDisplayModeGetRefreshRate(m)
                                                   targetPixelWidth:targetPW
                                                  targetPixelHeight:targetPH
                                                  targetRefreshRate:targetRefreshRate];
        if (sc > bestScore) {
            bestScore = sc;
            best = m;
        }
    }
    if (best) {
        CGDisplayModeRetain(best);
    }
    return best;
}

- (CGDirectDisplayID)resolveExternalPadDisplayID {
    CGDirectDisplayID displays[16];
    uint32_t count = 0;
    CGGetOnlineDisplayList(16, displays, &count);
    CGDirectDisplayID mainID = CGMainDisplayID();

    // 若上层显式指定了白名单/匹配到的目标物理屏且在线，严格优先使用
    if (_preferredExternalDisplayID != 0 && _preferredExternalDisplayID != mainID && _preferredExternalDisplayID != _currentDisplayID) {
        for (uint32_t i = 0; i < count; i++) {
            if (displays[i] == _preferredExternalDisplayID) {
                return _preferredExternalDisplayID;
            }
        }
    }

    for (uint32_t i = 0; i < count; i++) {
        CGDirectDisplayID d = displays[i];
        if (d != mainID && d != _currentDisplayID) {
            return d;
        }
    }
    return 0;
}

- (void)beginConfigGuard {
    _isConfiguring = YES;
    _configGeneration += 1;
}

- (void)endConfigGuardAfterDelay:(NSTimeInterval)delay {
    NSUInteger gen = _configGeneration;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        if (self->_configGeneration == gen) {
            self->_isConfiguring = NO;
        }
    });
}

- (DisplayColorPrimaries)dciP3Primaries {
    DisplayColorPrimaries p;
    p.red = CGPointMake(0.680, 0.320);
    p.green = CGPointMake(0.265, 0.690);
    p.blue = CGPointMake(0.150, 0.060);
    p.white = CGPointMake(0.3127, 0.3290);
    return p;
}

- (CGPoint)originForPlacement:(DisplayPlacement)placement mainBounds:(CGRect)mainBounds padSize:(CGSize)padSize {
    CGFloat padW = padSize.width > 0 ? padSize.width : 1704;
    CGFloat padH = padSize.height > 0 ? padSize.height : 1136;
    switch (placement) {
        case DisplayPlacementRight:
            return CGPointMake(mainBounds.origin.x + mainBounds.size.width, mainBounds.origin.y);
        case DisplayPlacementLeft:
            return CGPointMake(mainBounds.origin.x - padW, mainBounds.origin.y);
        case DisplayPlacementBottom:
            return CGPointMake(mainBounds.origin.x + (mainBounds.size.width - padW) / 2.0,
                               mainBounds.origin.y + mainBounds.size.height);
        case DisplayPlacementTop:
            return CGPointMake(mainBounds.origin.x + (mainBounds.size.width - padW) / 2.0,
                               mainBounds.origin.y - padH);
    }
    return CGPointMake(mainBounds.origin.x + mainBounds.size.width, mainBounds.origin.y);
}

- (CGSize)logicalSizeForPreset:(MiPadPreset)preset
                          tier:(NSInteger)tier
                    isPortrait:(BOOL)isPortrait
                   customWidth:(uint32_t)customWidth
                  customHeight:(uint32_t)customHeight {
    CGSize base = CGSizeMake(1704, 1136);
    switch (preset) {
        case MiPadPresetElevenInch:
            switch (tier) {
                case 0: base = CGSizeMake(1920, 1200); break;
                case 1: base = CGSizeMake(1440, 900); break;
                case 2: base = CGSizeMake(1280, 800); break;
                case 3: base = CGSizeMake(1152, 720); break;
                default: base = CGSizeMake(1440, 900); break;
            }
            break;
        case MiPadPresetTwelveInch:
            switch (tier) {
                case 0: base = CGSizeMake(1800, 1200); break;
                case 1: base = CGSizeMake(1600, 1068); break;
                case 2: base = CGSizeMake(1440, 960); break;
                case 3: base = CGSizeMake(1280, 854); break;
                default: base = CGSizeMake(1600, 1068); break;
            }
            break;
        case MiPadPresetFourteenInch:
            switch (tier) {
                case 0: base = CGSizeMake(1920, 1200); break;
                case 1: base = CGSizeMake(1680, 1050); break;
                case 2: base = CGSizeMake(1440, 900); break;
                case 3: base = CGSizeMake(1280, 800); break;
                default: base = CGSizeMake(1680, 1050); break;
            }
            break;
        case MiPadPresetNineProMax:
            switch (tier) {
                case 0: base = CGSizeMake(1920, 1280); break;
                case 1: base = CGSizeMake(1704, 1136); break;
                case 2: base = CGSizeMake(1536, 1024); break;
                case 3: base = CGSizeMake(1360, 908); break;
                default: base = CGSizeMake(1704, 1136); break;
            }
            break;
        case MiPadPresetCustom: {
            uint32_t w = customWidth > 0 ? customWidth : 1704;
            uint32_t h = customHeight > 0 ? customHeight : 1136;
            base = CGSizeMake(w, h);
            break;
        }
    }
    return isPortrait ? CGSizeMake(base.height, base.width) : base;
}

- (void)appendModeTo:(NSMutableArray *)modes modeClass:(Class)modeClass width:(uint32_t)w height:(uint32_t)h refreshRate:(double)rate isPortrait:(BOOL)isPortrait {
    uint32_t actualW = isPortrait ? h : w;
    uint32_t actualH = isPortrait ? w : h;
    [modes addObject:[[modeClass alloc] initWithWidth:actualW height:actualH refreshRate:rate]];
}

- (BOOL)createDisplayWithPreset:(MiPadPreset)preset
             customLogicalWidth:(uint32_t)customLogicalWidth
            customLogicalHeight:(uint32_t)customLogicalHeight
                          hiDPI:(BOOL)hiDPI
                    refreshRate:(double)refreshRate
                     isPortrait:(BOOL)isPortrait
                      placement:(DisplayPlacement)placement
                   outDisplayID:(nullable CGDirectDisplayID *)outDisplayID {
    
    [self beginConfigGuard];
    _currentPlacement = placement;
    _lastPreset = preset;
    _lastCustomW = customLogicalWidth;
    _lastCustomH = customLogicalHeight;
    _lastHiDPI = hiDPI;
    _isPortrait = isPortrait;
    if (refreshRate <= 0) refreshRate = 60.0;
    _currentRefreshRate = refreshRate;

    static Class descClass = Nil;
    static Class modeClass = Nil;
    static Class settingsClass = Nil;
    static Class displayClass = Nil;
    static dispatch_once_t classOnce;
    dispatch_once(&classOnce, ^{
        descClass = NSClassFromString(@"CGVirtualDisplayDescriptor");
        modeClass = NSClassFromString(@"CGVirtualDisplayMode");
        settingsClass = NSClassFromString(@"CGVirtualDisplaySettings");
        displayClass = NSClassFromString(@"CGVirtualDisplay");
    });

    if (!descClass || !modeClass || !settingsClass || !displayClass) {
        NSLog(@"[VirtualDisplayBridge] 错误: 无法在系统运行时加载 CGVirtualDisplay 相关私有类");
        _isConfiguring = NO;
        return NO;
    }

    NSString *displayName = @"XiaomiPad-Retina";
    uint32_t maxWide = 3408;
    uint32_t maxHigh = 2272;
    CGSize mmSize = CGSizeMake(290, 195);
    NSMutableArray *modes = [NSMutableArray array];

    switch (preset) {
        case MiPadPresetElevenInch: { // 小米平板 6/7 (11寸 2.8K 16:10)
            displayName = isPortrait ? @"XiaomiPad 6/7 [Portrait]" : @"XiaomiPad 6/7 (2.8K Retina)";
            maxWide = 2880;
            maxHigh = 1800;
            mmSize = CGSizeMake(253, 165);
            [self appendModeTo:modes modeClass:modeClass width:1440 height:900 refreshRate:refreshRate isPortrait:isPortrait];
            [self appendModeTo:modes modeClass:modeClass width:1920 height:1200 refreshRate:refreshRate isPortrait:isPortrait];
            [self appendModeTo:modes modeClass:modeClass width:1280 height:800 refreshRate:refreshRate isPortrait:isPortrait];
            [self appendModeTo:modes modeClass:modeClass width:1152 height:720 refreshRate:refreshRate isPortrait:isPortrait];
            _logicalSize = isPortrait ? CGSizeMake(900, 1440) : CGSizeMake(1440, 900);
            _physicalPixelSize = isPortrait ? CGSizeMake(1800, 2880) : CGSizeMake(2880, 1800);
            break;
        }

        case MiPadPresetTwelveInch: { // 小米平板 6S Pro/7 Max (12.4寸 3.2K 3:2)
            displayName = isPortrait ? @"XiaomiPad 6S Pro [Portrait]" : @"XiaomiPad 6S Pro (3.2K Retina)";
            maxWide = 3200;
            maxHigh = 2136;
            mmSize = CGSizeMake(278, 191);
            [self appendModeTo:modes modeClass:modeClass width:1600 height:1068 refreshRate:refreshRate isPortrait:isPortrait];
            [self appendModeTo:modes modeClass:modeClass width:1800 height:1200 refreshRate:refreshRate isPortrait:isPortrait];
            [self appendModeTo:modes modeClass:modeClass width:1440 height:960 refreshRate:refreshRate isPortrait:isPortrait];
            [self appendModeTo:modes modeClass:modeClass width:1280 height:854 refreshRate:refreshRate isPortrait:isPortrait];
            _logicalSize = isPortrait ? CGSizeMake(1068, 1600) : CGSizeMake(1600, 1068);
            _physicalPixelSize = isPortrait ? CGSizeMake(2136, 3200) : CGSizeMake(3200, 2136);
            break;
        }

        case MiPadPresetFourteenInch: { // 小米平板 6 Max (14寸 2.8K 16:10)
            displayName = isPortrait ? @"XiaomiPad 6 Max [Portrait]" : @"XiaomiPad 6 Max (2.8K Retina)";
            maxWide = 2880;
            maxHigh = 1800;
            mmSize = CGSizeMake(318, 206);
            [self appendModeTo:modes modeClass:modeClass width:1680 height:1050 refreshRate:refreshRate isPortrait:isPortrait];
            [self appendModeTo:modes modeClass:modeClass width:1920 height:1200 refreshRate:refreshRate isPortrait:isPortrait];
            [self appendModeTo:modes modeClass:modeClass width:1440 height:900 refreshRate:refreshRate isPortrait:isPortrait];
            [self appendModeTo:modes modeClass:modeClass width:1280 height:800 refreshRate:refreshRate isPortrait:isPortrait];
            _logicalSize = isPortrait ? CGSizeMake(1050, 1680) : CGSizeMake(1680, 1050);
            _physicalPixelSize = isPortrait ? CGSizeMake(1800, 2880) : CGSizeMake(2880, 1800);
            break;
        }

        case MiPadPresetNineProMax: { // 小米平板 9 Pro Max (13.3寸 3.4K 3408×2272 3:2)
            displayName = isPortrait ? @"XiaomiPad 9 Pro Max [Portrait]" : @"XiaomiPad 9 Pro Max (3.4K Retina)";
            maxWide = 3408;
            maxHigh = 2272;
            mmSize = CGSizeMake(290, 195);
            // 4 档 HiDPI 缩放矩阵
            [self appendModeTo:modes modeClass:modeClass width:1704 height:1136 refreshRate:refreshRate isPortrait:isPortrait];
            [self appendModeTo:modes modeClass:modeClass width:1920 height:1280 refreshRate:refreshRate isPortrait:isPortrait];
            [self appendModeTo:modes modeClass:modeClass width:1536 height:1024 refreshRate:refreshRate isPortrait:isPortrait];
            [self appendModeTo:modes modeClass:modeClass width:1360 height:908 refreshRate:refreshRate isPortrait:isPortrait];
            _logicalSize = isPortrait ? CGSizeMake(1136, 1704) : CGSizeMake(1704, 1136);
            _physicalPixelSize = isPortrait ? CGSizeMake(2272, 3408) : CGSizeMake(3408, 2272);
            break;
        }

        case MiPadPresetCustom: { // 自定义尺寸
            if (customLogicalWidth == 0) customLogicalWidth = 1704;
            if (customLogicalHeight == 0) customLogicalHeight = 1136;
            displayName = [NSString stringWithFormat:@"XiaomiPad-Custom (%ux%u)", customLogicalWidth, customLogicalHeight];
            maxWide = customLogicalWidth * (hiDPI ? 2 : 1);
            maxHigh = customLogicalHeight * (hiDPI ? 2 : 1);
            mmSize = CGSizeMake(250, 160);
            [self appendModeTo:modes modeClass:modeClass width:customLogicalWidth height:customLogicalHeight refreshRate:refreshRate isPortrait:isPortrait];
            _logicalSize = isPortrait ? CGSizeMake(customLogicalHeight, customLogicalWidth) : CGSizeMake(customLogicalWidth, customLogicalHeight);
            _physicalPixelSize = isPortrait ? CGSizeMake(maxHigh, maxWide) : CGSizeMake(maxWide, maxHigh);
            break;
        }
    }

    // 优先使用上层已识别的 MI DISPLAY / 白名单外接屏 ID
    CGDirectDisplayID mainID = CGMainDisplayID();
    CGDirectDisplayID externalPadID = [self resolveExternalPadDisplayID];

    CGRect mainBounds = CGDisplayBounds(mainID);
    CGPoint origin = [self originForPlacement:placement mainBounds:mainBounds padSize:_logicalSize];
    int32_t newX = (int32_t)origin.x;
    int32_t newY = (int32_t)origin.y;

    // 预先计算物理 DP-IN 面板最佳原生点对点高刷模式（如 3408x2272 @ 120Hz）
    CGDisplayModeRef bestPhysMode = (externalPadID != 0)
        ? [self copyBestPhysicalModeForDisplay:externalPadID targetPixelSize:_physicalPixelSize targetRefreshRate:refreshRate]
        : NULL;

    // 🌟 核心突破：如果虚拟屏已存在且底层 descriptor 像素上限与方向兼容，直接原地 applySettings！
    // 仅当切换横竖屏或新预设所需像素超过既有 descriptor 上限时才销毁重建，大幅缩短切换延迟并避免主屏黑屏。
    uint32_t targetDescMaxW = isPortrait ? maxHigh : maxWide;
    uint32_t targetDescMaxH = isPortrait ? maxWide : maxHigh;
    BOOL canReuseInPlace = (_activeDisplay != nil &&
                            _currentDisplayID != 0 &&
                            _createdIsPortrait == isPortrait &&
                            targetDescMaxW <= _createdMaxWide &&
                            targetDescMaxH <= _createdMaxHigh);

    if (canReuseInPlace) {
        CGVirtualDisplaySettings *settings = [[settingsClass alloc] init];
        settings.modes = modes;
        settings.hiDPI = hiDPI ? 1 : 0;
        [_activeDisplay applySettings:settings];

        CGDisplayConfigRef config;
        if (CGBeginDisplayConfiguration(&config) == kCGErrorSuccess) {
            CGConfigureDisplayOrigin(config, _currentDisplayID, newX, newY);
            if (externalPadID != 0) {
                if (bestPhysMode) {
                    CGConfigureDisplayWithDisplayMode(config, externalPadID, bestPhysMode, NULL);
                }
                CGConfigureDisplayMirrorOfDisplay(config, externalPadID, _currentDisplayID);
                _mirroredTargetDisplayID = externalPadID;
                _isMirroring = YES;
            }
            if (CGCompleteDisplayConfiguration(config, kCGConfigureForSession) != kCGErrorSuccess) {
                CGCancelDisplayConfiguration(config);
            }
        }
        if (bestPhysMode) CGDisplayModeRelease(bestPhysMode);

        if (outDisplayID) {
            *outDisplayID = _currentDisplayID;
        }

        [self endConfigGuardAfterDelay:0.25];
        return YES;
    }

    if (_activeDisplay != nil) {
        [self destroyCurrentDisplay];
        [self beginConfigGuard];
    }

    // 首次创建虚拟屏（或 descriptor 上限/方向变化时重建）
    CGVirtualDisplayDescriptor *descriptor = [[descClass alloc] init];
    descriptor.name = displayName;
    descriptor.maxPixelsWide = targetDescMaxW;
    descriptor.maxPixelsHigh = targetDescMaxH;
    descriptor.sizeInMillimeters = isPortrait ? CGSizeMake(mmSize.height, mmSize.width) : mmSize;
    descriptor.queue = dispatch_get_main_queue();
    descriptor.productID = 0x5821;
    descriptor.vendorID = 1;
    descriptor.serialNum = 33554401; // 固定序列号，避免每次生成新设备标识
    DisplayColorPrimaries p3 = [self dciP3Primaries];
    descriptor.redPrimary = p3.red;
    descriptor.greenPrimary = p3.green;
    descriptor.bluePrimary = p3.blue;
    descriptor.whitePoint = p3.white;

    CGVirtualDisplay *display = [[displayClass alloc] initWithDescriptor:descriptor];
    if (!display) {
        if (bestPhysMode) CGDisplayModeRelease(bestPhysMode);
        NSLog(@"[VirtualDisplayBridge] 错误: 创建 CGVirtualDisplay 实例失败");
        _isConfiguring = NO;
        return NO;
    }

    CGVirtualDisplaySettings *settings = [[settingsClass alloc] init];
    settings.modes = modes;
    settings.hiDPI = hiDPI ? 1 : 0;

    if (![display applySettings:settings]) {
        if (bestPhysMode) CGDisplayModeRelease(bestPhysMode);
        NSLog(@"[VirtualDisplayBridge] 错误: applySettings 失败");
        _isConfiguring = NO;
        return NO;
    }

    _activeDisplay = display;
    _currentDisplayID = display.displayID;
    _createdMaxWide = targetDescMaxW;
    _createdMaxHigh = targetDescMaxH;
    _createdIsPortrait = isPortrait;
    _cachedSCFilter = nil;
    _cachedSCFilterDisplayID = 0;
    PadDisplayBumpTopologyEpoch();

    if (outDisplayID) {
        *outDisplayID = _currentDisplayID;
    }

    NSLog(@"[VirtualDisplayBridge] 成功创建虚拟副屏: ID=%u, 逻辑尺寸=%@, 刷新率=%.1f Hz",
          _currentDisplayID,
          NSStringFromSize(_logicalSize),
          refreshRate);

    // 在单次原子事务中完成：主控虚拟屏 HiDPI 120Hz + 物理 DP 120Hz 原生点对点模式 + 方位 + 镜像提交
    CGDisplayModeRef bestVirtMode = [self copyBestVirtualModeForLogicalSize:_logicalSize hiDPI:hiDPI refreshRate:refreshRate];
    CGDisplayConfigRef config;
    CGError beginErr = CGBeginDisplayConfiguration(&config);
    if (beginErr == kCGErrorSuccess) {
        if (bestVirtMode) {
            CGConfigureDisplayWithDisplayMode(config, _currentDisplayID, bestVirtMode, NULL);
        }
        CGError origErr = CGConfigureDisplayOrigin(config, _currentDisplayID, newX, newY);
        CGError physErr = kCGErrorSuccess;
        CGError mirErr = kCGErrorSuccess;
        if (externalPadID != 0) {
            if (bestPhysMode) {
                physErr = CGConfigureDisplayWithDisplayMode(config, externalPadID, bestPhysMode, NULL);
            }
            mirErr = CGConfigureDisplayMirrorOfDisplay(config, externalPadID, _currentDisplayID);
            _mirroredTargetDisplayID = externalPadID;
            _isMirroring = YES;
        }
        CGError compErr = CGCompleteDisplayConfiguration(config, kCGConfigureForSession);
        if (compErr != kCGErrorSuccess) {
            CGCancelDisplayConfiguration(config);
        } else {
            [self ensureVirtualDisplayHiDPIIfNeeded];
        }
        PadDisplayLog([NSString stringWithFormat:@"[Probe] createDisplay tx: virtual=%u online=%d ext=%u origin=(%d,%d) origErr=%d physErr=%d mirErr=%d compErr=%d physNow=%.0fx%.0f@%.0fHz",
                       _currentDisplayID, CGDisplayIsOnline(_currentDisplayID), externalPadID, newX, newY,
                       (int)origErr, (int)physErr, (int)mirErr, (int)compErr,
                       self.physicalLinkPixelSize.width, self.physicalLinkPixelSize.height, self.physicalLinkRefreshRate]);
    } else {
        PadDisplayLog([NSString stringWithFormat:@"[Probe] createDisplay CGBeginDisplayConfiguration failed: %d", (int)beginErr]);
    }
    if (bestVirtMode) CGDisplayModeRelease(bestVirtMode);
    if (bestPhysMode) CGDisplayModeRelease(bestPhysMode);

    // 首次创建 CGVirtualDisplay 时，WindowServer 往往在 0.1s~2.2s 内异步加载系统历史拓扑并可能冲掉镜像/方位/物理刷新率；
    // 这里在后台渐进巡检并自动补齐（镜像 + 方位 + 原生 120Hz 物理模式），避免主线程阻塞或掉到 60Hz。
    if (externalPadID != 0) {
        CGDirectDisplayID createdVirtualID = _currentDisplayID;
        CGDirectDisplayID targetPadID = externalPadID;
        CGSize targetPhysPixels = _physicalPixelSize;
        double targetHz = refreshRate;
        NSUInteger gen = _configGeneration;

        __block void (^scheduleCheck)(NSInteger);
        __weak typeof(self) weakSelf = self;
        static const NSTimeInterval kCheckDelays[4] = { 0.12, 0.45, 1.15, 2.20 };

        scheduleCheck = ^(NSInteger step) {
            NSTimeInterval delay = kCheckDelays[step];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                VirtualDisplayBridge *strongSelf = weakSelf;
                if (!strongSelf || strongSelf->_configGeneration != gen || !strongSelf->_isMirroring || strongSelf->_currentDisplayID != createdVirtualID) {
                    scheduleCheck = nil;
                    return;
                }
                CGDirectDisplayID currentMirrorTarget = CGDisplayMirrorsDisplay(targetPadID);
                CGRect curBounds = CGDisplayBounds(createdVirtualID);
                double curPhysHz = strongSelf.physicalLinkRefreshRate;
                BOOL originOK = (fabs(curBounds.origin.x - (CGFloat)newX) <= 2.0 && fabs(curBounds.origin.y - (CGFloat)newY) <= 2.0);
                BOOL hzOK = (targetHz <= 60.0 || curPhysHz <= 0.0 || fabs(curPhysHz - targetHz) <= 2.0);

                if (currentMirrorTarget == createdVirtualID && originOK && hzOK) {
                    if (step == 0) {
                        strongSelf->_isConfiguring = NO;
                        [[NSNotificationCenter defaultCenter] postNotificationName:@"PadDisplayBridgeDidSettleNotification" object:nil];
                    }
                    // 在 step < 3 时继续做一次轻量静默复核，兜底 WindowServer 2s 延迟踢镜像
                    if (step >= 3) {
                        scheduleCheck = nil;
                        return;
                    }
                    if (scheduleCheck) {
                        scheduleCheck(step + 1);
                    }
                    return;
                }

                CGDisplayModeRef retryVirtMode = [strongSelf copyBestVirtualModeForLogicalSize:strongSelf->_logicalSize hiDPI:strongSelf->_lastHiDPI refreshRate:targetHz];
                CGDisplayModeRef retryPhysMode = [strongSelf copyBestPhysicalModeForDisplay:targetPadID targetPixelSize:targetPhysPixels targetRefreshRate:targetHz];
                CGDisplayConfigRef retryConfig;
                CGError rBegin = CGBeginDisplayConfiguration(&retryConfig);
                if (rBegin == kCGErrorSuccess) {
                    if (retryVirtMode) {
                        CGConfigureDisplayWithDisplayMode(retryConfig, createdVirtualID, retryVirtMode, NULL);
                    }
                    CGError rOrig = CGConfigureDisplayOrigin(retryConfig, createdVirtualID, newX, newY);
                    CGError rPhys = kCGErrorSuccess;
                    if (retryPhysMode) {
                        rPhys = CGConfigureDisplayWithDisplayMode(retryConfig, targetPadID, retryPhysMode, NULL);
                    }
                    CGError rMir = CGConfigureDisplayMirrorOfDisplay(retryConfig, targetPadID, createdVirtualID);
                    CGError rComp = CGCompleteDisplayConfiguration(retryConfig, kCGConfigureForSession);
                    if (rComp != kCGErrorSuccess) {
                        CGCancelDisplayConfiguration(retryConfig);
                    } else {
                        [strongSelf ensureVirtualDisplayHiDPIIfNeeded];
                    }
                    CGDirectDisplayID afterMirror = CGDisplayMirrorsDisplay(targetPadID);
                    PadDisplayLog([NSString stringWithFormat:@"[Probe] step=%ld reconcile: origErr=%d physErr=%d mirErr=%d compErr=%d afterMirror=%u physNow=%.0fx%.0f@%.0fHz",
                                   (long)step, (int)rOrig, (int)rPhys, (int)rMir, (int)rComp, afterMirror,
                                   strongSelf.physicalLinkPixelSize.width, strongSelf.physicalLinkPixelSize.height, strongSelf.physicalLinkRefreshRate]);
                    strongSelf->_isConfiguring = NO;
                    [[NSNotificationCenter defaultCenter] postNotificationName:@"PadDisplayBridgeDidSettleNotification" object:nil];
                }
                if (retryVirtMode) CGDisplayModeRelease(retryVirtMode);
                if (retryPhysMode) CGDisplayModeRelease(retryPhysMode);

                if (step >= 3) {
                    strongSelf->_isConfiguring = NO;
                    scheduleCheck = nil;
                    [[NSNotificationCenter defaultCenter] postNotificationName:@"PadDisplayBridgeDidSettleNotification" object:nil];
                    return;
                }
                if (scheduleCheck) {
                    scheduleCheck(step + 1);
                }
            });
        };

        scheduleCheck(0);
    } else {
        [self endConfigGuardAfterDelay:0.15];
    }
    return YES;
}

- (BOOL)createDisplayWithPreset:(MiPadPreset)preset
             customLogicalWidth:(uint32_t)customLogicalWidth
            customLogicalHeight:(uint32_t)customLogicalHeight
                          hiDPI:(BOOL)hiDPI
                    refreshRate:(double)refreshRate
                     isPortrait:(BOOL)isPortrait
                   outDisplayID:(nullable CGDirectDisplayID *)outDisplayID {
    return [self createDisplayWithPreset:preset
                      customLogicalWidth:customLogicalWidth
                     customLogicalHeight:customLogicalHeight
                                   hiDPI:hiDPI
                             refreshRate:refreshRate
                              isPortrait:isPortrait
                               placement:_currentPlacement
                            outDisplayID:outDisplayID];
}

- (BOOL)mirrorToExternalDisplay {
    if (_currentDisplayID == 0) return NO;

    CGDirectDisplayID mainID = CGMainDisplayID();
    CGDirectDisplayID externalPadID = [self resolveExternalPadDisplayID];

    if (externalPadID != 0) {
        _isMirroring = YES;
        _mirroredTargetDisplayID = externalPadID;

        CGRect mainBounds = CGDisplayBounds(mainID);
        CGPoint targetOrigin = [self originForPlacement:_currentPlacement mainBounds:mainBounds padSize:_logicalSize];
        CGRect curBounds = CGDisplayBounds(_currentDisplayID);
        BOOL originMatches = (fabs(curBounds.origin.x - targetOrigin.x) <= 2.0 && fabs(curBounds.origin.y - targetOrigin.y) <= 2.0);
        double curPhysHz = self.physicalLinkRefreshRate;
        BOOL hzMatches = (_currentRefreshRate <= 60.0 || curPhysHz <= 0.0 || fabs(curPhysHz - _currentRefreshRate) <= 2.0);

        // 如果镜像、方位、物理刷新率全部已达标，无需重复提交配置事务
        if (CGDisplayMirrorsDisplay(externalPadID) == _currentDisplayID && originMatches && hzMatches) {
            return YES;
        }

        CGDisplayModeRef bestVirtMode = [self copyBestVirtualModeForLogicalSize:_logicalSize
                                                                          hiDPI:_lastHiDPI
                                                                    refreshRate:_currentRefreshRate];
        CGDisplayModeRef bestPhysMode = [self copyBestPhysicalModeForDisplay:externalPadID
                                                             targetPixelSize:_physicalPixelSize
                                                           targetRefreshRate:_currentRefreshRate];

        [self beginConfigGuard];
        CGDisplayConfigRef config;
        CGError beginErr = CGBeginDisplayConfiguration(&config);
        if (beginErr == kCGErrorSuccess) {
            if (bestVirtMode) {
                CGConfigureDisplayWithDisplayMode(config, _currentDisplayID, bestVirtMode, NULL);
            }
            CGConfigureDisplayOrigin(config, _currentDisplayID, (int32_t)targetOrigin.x, (int32_t)targetOrigin.y);
            if (bestPhysMode) {
                CGConfigureDisplayWithDisplayMode(config, externalPadID, bestPhysMode, NULL);
            }
            CGError mirErr = CGConfigureDisplayMirrorOfDisplay(config, externalPadID, _currentDisplayID);
            if (mirErr == kCGErrorSuccess) {
                CGError compErr = CGCompleteDisplayConfiguration(config, kCGConfigureForSession);
                if (compErr == kCGErrorSuccess) {
                    [self ensureVirtualDisplayHiDPIIfNeeded];
                    PadDisplayLog([NSString stringWithFormat:@"[Probe] mirrorToExternalDisplay ok: ext=%u -> virtual=%u origin=(%.0f,%.0f) phys=%.0fx%.0f@%.0fHz",
                                   externalPadID, _currentDisplayID, targetOrigin.x, targetOrigin.y,
                                   self.physicalLinkPixelSize.width, self.physicalLinkPixelSize.height, self.physicalLinkRefreshRate]);
                } else {
                    CGCancelDisplayConfiguration(config);
                    PadDisplayLog([NSString stringWithFormat:@"[Probe] mirrorToExternalDisplay complete failed: %d", (int)compErr]);
                }
            } else {
                CGCancelDisplayConfiguration(config);
                PadDisplayLog([NSString stringWithFormat:@"[Probe] mirrorToExternalDisplay config failed: %d", (int)mirErr]);
            }
        } else {
            PadDisplayLog([NSString stringWithFormat:@"[Probe] mirrorToExternalDisplay begin failed: %d", (int)beginErr]);
        }
        if (bestVirtMode) CGDisplayModeRelease(bestVirtMode);
        if (bestPhysMode) CGDisplayModeRelease(bestPhysMode);
        [self endConfigGuardAfterDelay:0.4];
        return YES;
    }
    return NO;
}

- (BOOL)unmirrorExternalDisplay {
    _isMirroring = NO;
    if (_mirroredTargetDisplayID != 0) {
        [self beginConfigGuard];
        CGDirectDisplayID target = _mirroredTargetDisplayID;
        _mirroredTargetDisplayID = 0;
        CGDisplayConfigRef config;
        if (CGBeginDisplayConfiguration(&config) == kCGErrorSuccess) {
            CGConfigureDisplayMirrorOfDisplay(config, target, kCGNullDirectDisplay);
            if (CGCompleteDisplayConfiguration(config, kCGConfigureForSession) == kCGErrorSuccess) {
                NSLog(@"[VirtualDisplayBridge] 🌟 副屏 (ID=%u) 已解除镜像恢复为独立扩展桌面", target);
            } else {
                CGCancelDisplayConfiguration(config);
            }
        }
        [self endConfigGuardAfterDelay:0.4];
        return YES;
    }
    return NO;
}

// 🌟 能力 4: 动态切换视网膜缩放档位
- (BOOL)switchScaleTier:(NSInteger)tier {
    _currentScaleTier = tier;
    if (![self isActive]) return NO;

    CFDictionaryRef opt = (__bridge CFDictionaryRef)@{
        (id)kCGDisplayShowDuplicateLowResolutionModes: @YES
    };
    NSArray *displayModes = CFBridgingRelease(CGDisplayCopyAllDisplayModes(_currentDisplayID, opt));
    if (displayModes.count == 0) return NO;

    CGSize targetSize = [self logicalSizeForPreset:_lastPreset
                                              tier:tier
                                        isPortrait:_isPortrait
                                       customWidth:_lastCustomW
                                      customHeight:_lastCustomH];

    CGDisplayModeRef chosenMode = NULL;
    NSInteger bestModeScore = NSIntegerMin;
    for (id modeObj in displayModes) {
        CGDisplayModeRef m = (__bridge CGDisplayModeRef)modeObj;
        size_t mw = CGDisplayModeGetWidth(m);
        size_t mh = CGDisplayModeGetHeight(m);
        if (mw == (size_t)targetSize.width && mh == (size_t)targetSize.height) {
            size_t pw = CGDisplayModeGetPixelWidth(m);
            BOOL isHiDPI = (pw >= mw * 2);
            double hz = CGDisplayModeGetRefreshRate(m);
            NSInteger score = 0;
            if (_lastHiDPI && isHiDPI) score += 500;
            else if (!_lastHiDPI && !isHiDPI) score += 500;
            if (fabs(hz - _currentRefreshRate) <= 1.5) score += 200;
            if (score > bestModeScore) {
                bestModeScore = score;
                chosenMode = m;
            }
        }
    }

    if (chosenMode) {
        [self beginConfigGuard];
        CGDisplayConfigRef config;
        if (CGBeginDisplayConfiguration(&config) == kCGErrorSuccess) {
            CGConfigureDisplayWithDisplayMode(config, _currentDisplayID, chosenMode, NULL);
            if (_mirroredTargetDisplayID != 0) {
                CGConfigureDisplayMirrorOfDisplay(config, _mirroredTargetDisplayID, _currentDisplayID);
            }
            if (CGCompleteDisplayConfiguration(config, kCGConfigureForSession) == kCGErrorSuccess) {
                _logicalSize = targetSize;
                NSLog(@"[VirtualDisplayBridge] 成功平滑切换至缩放档位: %@", NSStringFromSize(targetSize));
            } else {
                CGCancelDisplayConfiguration(config);
            }
        }
        [self endConfigGuardAfterDelay:0.4];
        return YES;
    }
    return NO;
}

// 🌟 能力 2: 切换竖屏 / 横屏
- (BOOL)setOrientationPortrait:(BOOL)portrait {
    if (_isPortrait == portrait) return YES;
    NSInteger savedTier = _currentScaleTier;
    BOOL ok = [self createDisplayWithPreset:_lastPreset
                         customLogicalWidth:_lastCustomW
                        customLogicalHeight:_lastCustomH
                                      hiDPI:_lastHiDPI
                                refreshRate:_currentRefreshRate
                                 isPortrait:portrait
                                  placement:_currentPlacement
                               outDisplayID:NULL];
    if (ok && savedTier != 1) {
        [self switchScaleTier:savedTier];
    }
    return ok;
}

// 🌟 能力 1: 一键调整副屏摆放位置 (右/左/下/上)
- (BOOL)arrangePlacement:(DisplayPlacement)placement {
    if (_currentDisplayID == 0) return NO;

    CGDirectDisplayID mainID = CGMainDisplayID();
    CGRect mainBounds = CGDisplayBounds(mainID);
    CGPoint origin = [self originForPlacement:placement mainBounds:mainBounds padSize:_logicalSize];
    int32_t newX = (int32_t)origin.x;
    int32_t newY = (int32_t)origin.y;

    [self beginConfigGuard];
    CGDisplayConfigRef config;
    if (CGBeginDisplayConfiguration(&config) == kCGErrorSuccess) {
        // 🌟 必须对主控虚拟屏 _currentDisplayID 调整方位
        CGConfigureDisplayOrigin(config, _currentDisplayID, newX, newY);
        // 🌟 必须在事务中重新注入镜像关系，防止 macOS 重置物理副屏
        if (_mirroredTargetDisplayID != 0) {
            CGConfigureDisplayMirrorOfDisplay(config, _mirroredTargetDisplayID, _currentDisplayID);
        }
        if (CGCompleteDisplayConfiguration(config, kCGConfigureForSession) == kCGErrorSuccess) {
            _currentPlacement = placement;
            NSLog(@"[VirtualDisplayBridge] 成功将副屏重置方位至: %ld (坐标: %d, %d)", (long)placement, newX, newY);
        } else {
            CGCancelDisplayConfiguration(config);
        }
    }
    [self endConfigGuardAfterDelay:0.4];
    return YES;
}

// 🌟 能力 8: 捕获微缩帧用于画中画与实时缩略预览 (带 SCContentFilter 缓存，免去每帧全系统窗口枚举 IPC)
- (nullable NSImage *)captureThumbnailForDisplay:(CGDirectDisplayID)displayID maxDimension:(CGFloat)maxDim {
    if (displayID == 0 || !CGDisplayIsOnline(displayID)) return nil;

    CGImageRef screenshot = NULL;
    if (@available(macOS 14.0, *)) {
        SCContentFilter *filter = nil;
        CGSize dispSize = CGSizeZero;
        @synchronized(self) {
            if (_cachedSCFilter != nil && _cachedSCFilterDisplayID == displayID) {
                filter = (SCContentFilter *)_cachedSCFilter;
                dispSize = _cachedSCDisplaySize;
            }
        }

        if (!filter) {
            dispatch_semaphore_t contentSem = dispatch_semaphore_create(0);
            __block SCContentFilter *resolvedFilter = nil;
            __block CGSize resolvedSize = CGSizeZero;
            [SCShareableContent getShareableContentWithCompletionHandler:^(SCShareableContent * _Nullable content, NSError * _Nullable error) {
                if (!error && content) {
                    for (SCDisplay *d in content.displays) {
                        if (d.displayID == displayID) {
                            resolvedFilter = [[SCContentFilter alloc] initWithDisplay:d excludingWindows:@[]];
                            resolvedSize = CGSizeMake((CGFloat)d.width, (CGFloat)d.height);
                            break;
                        }
                    }
                }
                dispatch_semaphore_signal(contentSem);
            }];
            dispatch_semaphore_wait(contentSem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)));
            if (resolvedFilter) {
                filter = resolvedFilter;
                dispSize = resolvedSize;
                @synchronized(self) {
                    _cachedSCFilter = resolvedFilter;
                    _cachedSCFilterDisplayID = displayID;
                    _cachedSCDisplaySize = resolvedSize;
                }
            }
        }

        if (filter) {
            SCStreamConfiguration *config = [[SCStreamConfiguration alloc] init];
            CGFloat aspect = dispSize.height > 0 ? dispSize.width / dispSize.height : 1.5;
            if (dispSize.width >= dispSize.height) {
                config.width = (size_t)MIN(maxDim, dispSize.width > 0 ? dispSize.width : maxDim);
                config.height = (size_t)MAX(1.0, config.width / aspect);
            } else {
                config.height = (size_t)MIN(maxDim, dispSize.height > 0 ? dispSize.height : maxDim);
                config.width = (size_t)MAX(1.0, config.height * aspect);
            }
            config.showsCursor = YES;

            dispatch_semaphore_t capSem = dispatch_semaphore_create(0);
            __block CGImageRef captured = NULL;
            [SCScreenshotManager captureImageWithFilter:filter
                                          configuration:config
                                      completionHandler:^(CGImageRef _Nullable image, NSError * _Nullable capError) {
                if (image) {
                    captured = CGImageRetain(image);
                } else if (capError) {
                    @synchronized(self) {
                        self->_cachedSCFilter = nil;
                        self->_cachedSCFilterDisplayID = 0;
                    }
                }
                dispatch_semaphore_signal(capSem);
            }];
            dispatch_semaphore_wait(capSem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)));
            screenshot = captured;
        }
    } else {
        typedef CGImageRef (*CGDisplayCreateImageFn)(CGDirectDisplayID);
        CGDisplayCreateImageFn fn = (CGDisplayCreateImageFn)dlsym(RTLD_DEFAULT, "CGDisplayCreateImage");
        if (fn) {
            screenshot = fn(displayID);
        }
    }
    if (!screenshot) return nil;

    size_t width = CGImageGetWidth(screenshot);
    size_t height = CGImageGetHeight(screenshot);
    if (width == 0 || height == 0) {
        CGImageRelease(screenshot);
        return nil;
    }

    CGFloat scale = 1.0;
    if (width > height && width > maxDim) {
        scale = maxDim / (CGFloat)width;
    } else if (height > maxDim) {
        scale = maxDim / (CGFloat)height;
    }

    NSSize targetSize = NSMakeSize(width * scale, height * scale);
    NSImage *image = [[NSImage alloc] initWithCGImage:screenshot size:targetSize];
    CGImageRelease(screenshot);
    return image;
}

- (void)destroyCurrentDisplay {
    _isMirroring = NO;
    if (_activeDisplay) {
        [self beginConfigGuard];
        NSLog(@"[VirtualDisplayBridge] 正在销毁虚拟副屏 ID=%u", _currentDisplayID);
        
        if (_mirroredTargetDisplayID != 0) {
            CGDisplayConfigRef config;
            if (CGBeginDisplayConfiguration(&config) == kCGErrorSuccess) {
                CGConfigureDisplayMirrorOfDisplay(config, _mirroredTargetDisplayID, kCGNullDirectDisplay);
                if (CGCompleteDisplayConfiguration(config, kCGConfigureForSession) == kCGErrorSuccess) {
                    NSLog(@"[VirtualDisplayBridge] 已恢复副屏 (ID=%u) 为独立扩展桌面", _mirroredTargetDisplayID);
                } else {
                    CGCancelDisplayConfiguration(config);
                }
            }
            _mirroredTargetDisplayID = 0;
        }

        _activeDisplay = nil;
        _currentDisplayID = 0;
        _logicalSize = CGSizeZero;
        _physicalPixelSize = CGSizeZero;
        _createdMaxWide = 0;
        _createdMaxHigh = 0;
        PadDisplayBumpTopologyEpoch();
        @synchronized(self) {
            _cachedSCFilter = nil;
            _cachedSCFilterDisplayID = 0;
        }

        [self endConfigGuardAfterDelay:0.4];
    }
}

- (void)dealloc {
    [self destroyCurrentDisplay];
}

@end
