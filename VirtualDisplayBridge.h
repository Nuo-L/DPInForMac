#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>
#import <AppKit/AppKit.h>

NS_ASSUME_NONNULL_BEGIN

void PadDisplayLog(NSString *message);
void PadDisplayLogUTF8(const char *utf8, size_t length);
void PadDisplayLogFlush(void);

/// 直接通过 BSD 内核路由表 sysctl (NET_RT_FLAGS / RTF_LLINFO) 读取 ARP 缓存并匹配小米 OUI，0 fork/exec
NSString * _Nullable PadDisplayScanXiaomiIPFromKernelARP(void);

/// 显示拓扑原子版本号（每次 CGDisplayRegisterReconfigurationCallback 原子递增，供无锁快速校验缓存）
uint64_t PadDisplayGetTopologyEpoch(void);
void PadDisplayBumpTopologyEpoch(void);

/// 无锁 C11 SeqLock + 原子状态鼠标阻尼墙核心（0 锁竞争、常态 0 时钟系统调用）
void PadDisplayBarrierUpdatePrimaryFrames(CGRect cgFrame, CGRect appKitFrame);
void PadDisplayBarrierSetTouchActive(BOOL active, double gracePeriodSeconds);
BOOL PadDisplayBarrierIsTouchSuppressed(void);
CGRect PadDisplayBarrierGetPrimaryAppKitFrame(void);
CGRect PadDisplayBarrierGetPrimaryCGFrame(void);
BOOL PadDisplayBarrierCheckShouldClamp(CGPoint loc, BOOL useCGCoords, BOOL optionPressed, CGRect * _Nullable outFrame);
BOOL PadDisplayBarrierInstallEventTap(int64_t syntheticEventTag);
void PadDisplayBarrierRemoveEventTap(void);

// MARK: - 极速纯 C -O3 零分配触控 / 无线日志解析引擎

typedef struct {
    int32_t pathStart;
    int32_t pathLen;
    int32_t minX;
    int32_t maxX;
    int32_t minY;
    int32_t maxY;
} PadTouchDeviceSpecSpan;

BOOL PadTouchParseDeviceSpecUTF8(const uint8_t *buf, size_t len, PadTouchDeviceSpecSpan *outSpec);
size_t PadTouchParseAllDirectDeviceSpecsUTF8(const uint8_t *buf, size_t len, PadTouchDeviceSpecSpan *outSpecs, size_t maxSpecs);

typedef struct {
    int32_t minX;
    int32_t maxX;
    int32_t minY;
    int32_t maxY;
    double a;
    double b;
    double tx;
    double c;
    double d;
    double ty;
} PadTouchAffine;

typedef NS_ENUM(uint8_t, PadTouchActionKind) {
    PadTouchActionLeftDown = 0,
    PadTouchActionLeftDrag = 1,
    PadTouchActionLeftUp = 2,
    PadTouchActionRightClick = 3,
    PadTouchActionScroll = 4
};

typedef struct {
    PadTouchActionKind kind;
    int32_t deltaX;
    int32_t deltaY;
    double x;
    double y;
} PadTouchActionC;

typedef struct {
    int32_t trackingId;
    int32_t x;
    int32_t y;
    uint8_t hasX;
    uint8_t hasY;
} PadTouchSlotC;

typedef struct {
    int32_t currentSlot;
    PadTouchSlotC slots[16];
    uint16_t activeSlotMask;
    uint8_t activeGestureFingerCount;
    uint8_t isLeftButtonHeld;
    uint8_t hasLastSinglePoint;
    uint8_t hasTwoFingerStart;
    uint8_t hasTwoFingerLast;
    double lastSingleX;
    double lastSingleY;
    double twoFingerStartX;
    double twoFingerStartY;
    double twoFingerLastX;
    double twoFingerLastY;
    double twoFingerStartTime;
    double twoFingerMaxTravelSq;
} PadTouchProcessorStateC;

void PadTouchProcessorResetC(PadTouchProcessorStateC *state, PadTouchActionC * _Nullable outResetAction, BOOL * _Nullable outHasAction);
size_t PadTouchProcessBinaryChunkC(PadTouchProcessorStateC *state,
                                   const uint8_t *buf,
                                   size_t len,
                                   const PadTouchAffine *tf,
                                   double timestamp,
                                   BOOL coalesceInline,
                                   PadTouchActionC *outActions,
                                   size_t maxActions,
                                   size_t *outActionCount);
size_t PadTouchProcessUTF8ChunkC(PadTouchProcessorStateC *state,
                                 const uint8_t *buf,
                                 size_t len,
                                 const PadTouchAffine *tf,
                                 double timestamp,
                                 BOOL coalesceInline,
                                 PadTouchActionC *outActions,
                                 size_t maxActions,
                                 size_t *outActionCount);
void PadTouchProcessUTF8LineC(PadTouchProcessorStateC *state,
                               const uint8_t *buf,
                               size_t len,
                               const PadTouchAffine *tf,
                               double timestamp,
                               BOOL coalesceInline,
                               PadTouchActionC *outActions,
                               size_t maxActions,
                               size_t *outActionCount);

typedef NS_ENUM(uint8_t, PadRemoCompEventKind) {
    PadRemoCompEventNone = 0,
    PadRemoCompEventPair = 1,
    PadRemoCompEventReady = 2,
    PadRemoCompEventStats = 3
};

typedef struct {
    PadRemoCompEventKind kind;
    int32_t strStart;
    int32_t strLen;
    int32_t intVal;
    uint64_t uint64Val;
} PadRemoCompEventSpan;

BOOL PadRemoCompParseLineUTF8C(const uint8_t *buf, size_t len, PadRemoCompEventSpan *outEvent);
size_t PadRemoCompParseChunkUTF8C(const uint8_t *buf,
                                  size_t len,
                                  PadRemoCompEventSpan *outEvents,
                                  size_t maxEvents,
                                  size_t *outEventCount);

typedef NS_ENUM(NSInteger, MiPadPreset) {
    MiPadPresetElevenInch   = 0,   // 小米平板 6/6 Pro/7/7 Pro (11寸 2.8K 16:10)
    MiPadPresetTwelveInch   = 1,   // 小米平板 6S Pro/7 Max (12.4寸 3.2K 3:2)
    MiPadPresetFourteenInch = 2,   // 小米平板 6 Max (14寸 2.8K 16:10)
    MiPadPresetNineProMax   = 3,   // 旗舰: 小米平板 9 Pro Max (13.3寸 3.4K 3408×2272 3:2)
    MiPadPresetCustom       = 4    // 自定义分辨率
};

typedef NS_ENUM(NSInteger, DisplayPlacement) {
    DisplayPlacementRight   = 0,   // 右侧 (默认)
    DisplayPlacementLeft    = 1,   // 左侧
    DisplayPlacementBottom  = 2,   // 下方 (下副屏模式)
    DisplayPlacementTop     = 3    // 上方
};

typedef struct {
    CGPoint red;
    CGPoint green;
    CGPoint blue;
    CGPoint white;
} DisplayColorPrimaries;

@interface VirtualDisplayBridge : NSObject

+ (instancetype)shared;

@property (nonatomic, readonly) BOOL isActive;
@property (nonatomic, readonly) BOOL isConfiguring;
@property (nonatomic, readonly) BOOL isMirroring;
@property (nonatomic, readonly) CGDirectDisplayID currentDisplayID;
@property (nonatomic, readonly) CGDirectDisplayID mirroredTargetDisplayID;
@property (nonatomic, readonly) CGSize logicalSize;
@property (nonatomic, readonly) CGSize physicalPixelSize;
@property (nonatomic, readonly) double currentRefreshRate;
@property (nonatomic, readonly) CGSize physicalLinkPixelSize;
@property (nonatomic, readonly) double physicalLinkRefreshRate;
@property (nonatomic, readonly) BOOL isPortrait;
@property (nonatomic, readonly) DisplayPlacement currentPlacement;
/// 可选：指定要镜像的目标物理外接屏 ID（0 表示自动选择；用于多显示器安全过滤）
@property (nonatomic, assign) CGDirectDisplayID preferredExternalDisplayID;

/// 评估物理显示模式与目标像素/刷新率的匹配分数（用于单测验证 120Hz 原生点对点优选策略）
+ (NSInteger)scorePhysicalModeWidth:(size_t)width
                             height:(size_t)height
                         pixelWidth:(size_t)pixelWidth
                        pixelHeight:(size_t)pixelHeight
                        refreshRate:(double)refreshRate
                   targetPixelWidth:(size_t)targetPixelWidth
                  targetPixelHeight:(size_t)targetPixelHeight
                  targetRefreshRate:(double)targetRefreshRate;

/// 创建或更新虚拟显示器（单事务一次到位提交高刷、HiDPI、方位与物理副屏镜像，已有虚拟屏绝不重复销毁重建）
- (BOOL)createDisplayWithPreset:(MiPadPreset)preset
             customLogicalWidth:(uint32_t)customLogicalWidth
            customLogicalHeight:(uint32_t)customLogicalHeight
                          hiDPI:(BOOL)hiDPI
                    refreshRate:(double)refreshRate
                     isPortrait:(BOOL)isPortrait
                      placement:(DisplayPlacement)placement
                   outDisplayID:(nullable CGDirectDisplayID *)outDisplayID;

- (BOOL)createDisplayWithPreset:(MiPadPreset)preset
             customLogicalWidth:(uint32_t)customLogicalWidth
            customLogicalHeight:(uint32_t)customLogicalHeight
                          hiDPI:(BOOL)hiDPI
                    refreshRate:(double)refreshRate
                     isPortrait:(BOOL)isPortrait
                   outDisplayID:(nullable CGDirectDisplayID *)outDisplayID;

/// 动态切换视网膜缩放档位 (0: 更多空间, 1: 推荐标准, 2: 舒适大字, 3: 极大字)
- (BOOL)switchScaleTier:(NSInteger)tier;

/// 一键切换横屏 / 竖屏
- (BOOL)setOrientationPortrait:(BOOL)portrait;

/// 一键调整副屏相对于主屏的摆放方位 (左/右/下/上)
- (BOOL)arrangePlacement:(DisplayPlacement)placement;

/// 返回 DCI-P3 D65 标准基色坐标
- (DisplayColorPrimaries)dciP3Primaries;

/// 计算指定摆放方位对应的显示原点坐标
- (CGPoint)originForPlacement:(DisplayPlacement)placement mainBounds:(CGRect)mainBounds padSize:(CGSize)padSize;

/// 计算指定型号与缩放档位对应的逻辑分辨率
- (CGSize)logicalSizeForPreset:(MiPadPreset)preset
                          tier:(NSInteger)tier
                    isPortrait:(BOOL)isPortrait
                   customWidth:(uint32_t)customWidth
                  customHeight:(uint32_t)customHeight;

/// 捕获指定屏幕的高性能微缩动态帧 (用于画中画与实时预览)
- (nullable NSImage *)captureThumbnailForDisplay:(CGDirectDisplayID)displayID maxDimension:(CGFloat)maxDim;

/// 将外部副屏镜像至当前虚拟屏 (单次原子提交)
- (BOOL)mirrorToExternalDisplay;

/// 解除外部副屏的镜像 (恢复独立扩展屏，保留底层虚拟屏不销毁，防止 Mac 主屏黑屏)
- (BOOL)unmirrorExternalDisplay;

/// 彻底销毁当前虚拟显示器 (仅在退出应用时调用)
- (void)destroyCurrentDisplay;

@end

NS_ASSUME_NONNULL_END
