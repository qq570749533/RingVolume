#import "RingVolumeRingerSliderView.h"
#import <objc/runtime.h>
#import <QuartzCore/QuartzCore.h>

// fill：底部填充材料，按填充高度裁剪，用系统 highlight 填充配方。
static NSString *const RVFillRecipe = @"moduleFill.highlight.generatedRecipe";
// backdrop：优先克隆系统音量卡原生背景实例的 recipe / group（见 adoptNativeBackdropFrom:），
// 以下候选仅在拿不到原生实例时兜底。
static NSArray<NSString *> *RVBackdropRecipes(void) {
    return @[@"modulesBackground", @"modulesBackgroundSheer", @"moduleBackground"];
}
// 背景材质统一压一档 alpha：与媒体卡同色，但材质自带的边缘反光被抹平。
static const CGFloat RVBackdropAlpha = 0.98;

static Class gMaterialCls = Nil;
static Class MaterialClass(void) {
    // 非 nil 才缓存：dispatch_once 会把早期 Nil 钉死，材质永远建不出来。
    if (!gMaterialCls) gMaterialCls = objc_getClass("MTMaterialView");
    return gMaterialCls;
}

// 运行时按类名取 MTMaterialView，调用 +materialViewWithRecipeNamed:；
// 类/选择器缺失或异常时返回 nil，由调用方兜底为纯色视图。
static UIView *RVMakeMaterial(NSString *recipe) {
    @try {
        Class matCls = MaterialClass();
        if (!matCls) return nil;
        SEL sel = @selector(materialViewWithRecipeNamed:);
        if (![matCls respondsToSelector:sel]) return nil;
        IMP imp = [matCls methodForSelector:sel];
        UIView *(*ctor)(Class, SEL, NSString *) = (UIView *(*)(Class, SEL, NSString *))imp;
        UIView *mat = ctor(matCls, sel, recipe);
        if (mat) mat.backgroundColor = [UIColor clearColor];
        return mat;
    } @catch (...) {
        return nil;
    }
}

// 取字符串属性（配方名 / 分组名）：先试公开 getter 名，再兜底 ivar 键名，全部 @try 兜底。
static NSString *RVStringProp(id obj, NSArray<NSString *> *keys) {
    for (NSString *k in keys) {
        @try {
            id v = [obj valueForKey:k];
            if ([v isKindOfClass:[NSString class]] && [(NSString *)v length] > 0) return v;
        } @catch (...) {
        }
    }
    return nil;
}

// 在系统原生卡片子树里广度优先找一个材质视图（MTMaterialView 及其它 *MaterialView 子类）。
static UIView *RVFindNativeMaterial(UIView *source) {
    @try {
        if (!source) return nil;
        Class matCls = MaterialClass();
        NSMutableArray<UIView *> *queue = [NSMutableArray arrayWithObject:source];
        while (queue.count > 0) {
            UIView *v = queue.firstObject;
            [queue removeObjectAtIndex:0];
            if (v != source) {
                if ((matCls && [v isKindOfClass:matCls]) ||
                    [NSStringFromClass([v class]) containsString:@"MaterialView"]) {
                    return v;
                }
            }
            [queue addObjectsFromArray:v.subviews];
        }
    } @catch (...) {
    }
    return nil;
}

// 建背景材质：克隆到的 recipe 优先，失败再逐个试候选配方。
static UIView *RVMakeBackdropFromRecipe(NSString *recipe) {
    NSMutableArray<NSString *> *cands = [NSMutableArray array];
    if (recipe) [cands addObject:recipe];
    [cands addObjectsFromArray:RVBackdropRecipes()];
    for (NSString *r in cands) {
        UIView *m = RVMakeMaterial(r);
        if (m) return m;
    }
    return nil;
}

@interface RingVolumeRingerSliderView ()
@property (nonatomic, strong) UIView *backdropView;   // 卡片背景材质（毛玻璃）
@property (nonatomic, strong) UIView *fillClip;       // 填充裁剪容器（按填充高度裁剪）
@property (nonatomic, strong) UIView *fillMaterial;   // 底部填充材料
@property (nonatomic, readwrite) UIImageView *glyphView;
@property (nonatomic, strong) UILabel *percentLabel;
@property (nonatomic, assign) BOOL backdropAdopted;   // 原生背景是否已克隆换上
@property (nonatomic, assign) BOOL labelHighBand;      // 百分比标签当前是否处于 >49% 配色档
@property (nonatomic, assign) BOOL muted;
@property (nonatomic, assign) CGPoint touchStart;
@property (nonatomic, assign) NSTimeInterval touchStartTime;
@property (nonatomic, assign) BOOL touchMoved;
@property (nonatomic, strong) UISelectionFeedbackGenerator *feedback;
@property (nonatomic, assign) NSInteger lastStep;
@property (nonatomic, assign) NSInteger lastLabelPercent;   // -1 表示尚未渲染
@property (nonatomic, assign) NSInteger lastWrittenPercent; // 上次已写系统的量化百分比，-1 表示未写
@property (nonatomic, assign) NSTimeInterval lastVolumeWriteTime;
@property (nonatomic, assign) float pendingVolume;          // 待合并写入的最新值
@property (nonatomic, assign) BOOL hasPendingVolume;
@property (nonatomic, assign) BOOL volumeFlushScheduled;
@property (nonatomic, assign) NSInteger volumeFlushGeneration;
@end

@implementation RingVolumeRingerSliderView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return self;
    _lastLabelPercent = -1;
    _lastWrittenPercent = -1;
    [self buildSubviews];
    [self setupGestures];
    return self;
}

- (void)buildSubviews {
    self.clipsToBounds = YES;
    self.backgroundColor = [UIColor clearColor];

    // 背景：优先系统毛玻璃材质，兜底淡白透纯色；原生实例到位后由 adoptNativeBackdropFrom: 换上。
    UIView *backdrop = RVMakeBackdropFromRecipe(nil);
    if (!backdrop) {
        backdrop = [[UIView alloc] init];
        backdrop.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.10];
    }
    backdrop.clipsToBounds = NO;   // 圆角交给卡片自身一次裁剪，材质层不再套第二层遮罩
    backdrop.userInteractionEnabled = NO;
    backdrop.alpha = RVBackdropAlpha;
    _backdropView = backdrop;
    [self addSubview:_backdropView];

    // 填充容器：按当前填充高度裁剪；内部为系统填充材料。
    _fillClip = [[UIView alloc] init];
    _fillClip.clipsToBounds = YES;
    UIView *fillMat = RVMakeMaterial(RVFillRecipe);
    if (!fillMat) {
        fillMat = [[UIView alloc] init];
        fillMat.backgroundColor = [UIColor whiteColor];
    }
    _fillMaterial = fillMat;
    [_fillClip addSubview:_fillMaterial];
    [self addSubview:_fillClip];

    _glyphView = [[UIImageView alloc] init];
    _glyphView.contentMode = UIViewContentModeScaleAspectFit;
    _glyphView.tintColor = [UIColor whiteColor];
    [self addSubview:_glyphView];

    _percentLabel = [[UILabel alloc] init];
    _percentLabel.font = [UIFont systemFontOfSize:15.0 weight:UIFontWeightSemibold];
    _percentLabel.textColor = [UIColor whiteColor];
    _percentLabel.textAlignment = NSTextAlignmentCenter;
    [self addSubview:_percentLabel];

    UIImage *bell = [UIImage systemImageNamed:@"bell.fill"];
    if (bell) _glyphView.image = bell;
}

- (void)setupGestures {
    // 参考插件同款：直接覆写 touches*，不依赖手势识别器，避免被系统滑条拦截。
    self.userInteractionEnabled = YES;
    self.multipleTouchEnabled = NO;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.bounds;

    // 圆角：优先外部传入（对齐系统 continuousSliderCornerRadius），否则按短边比例。
    // 连续曲率 + 只在卡片自身做一次裁剪：材质层不再套第二层圆角遮罩，
    // 否则两层圆角半径/曲率差一点，四个角就会挤出一圈亮边（玻璃反光感）。
    CGFloat R = self.cornerRadius;
    if (R <= 0.0) R = MIN(b.size.width, b.size.height) * 0.11;
    self.layer.cornerRadius = R;
    self.layer.masksToBounds = YES;
    if (@available(iOS 13.0, *)) {
        self.layer.cornerCurve = kCACornerCurveContinuous;
    }

    _backdropView.frame = b;
    _backdropView.layer.cornerRadius = 0.0;
    _backdropView.layer.masksToBounds = NO;

    CGFloat h = b.size.height;
    CGFloat fillH = h * MAX(0.0, MIN(1.0, self.ringerValue));
    _fillClip.frame = CGRectMake(0.0, h - fillH, b.size.width, fillH);
    _fillMaterial.frame = _fillClip.bounds;

    // 铃铛若已被挂到外层头部行，则不在卡片内重新定位。
    if (self.glyphView.superview == self) {
        _glyphView.frame = CGRectMake((b.size.width - 34.0) / 2.0, 24.0, 34.0, 34.0);
    }
    _percentLabel.frame = CGRectMake(0.0, (h - 18.0) / 2.0, b.size.width, 18.0);
}

#pragma mark - 触控（touches 直接处理）

- (float)valueForY:(CGFloat)y inView:(UIView *)view {
    CGFloat h = view.bounds.size.height;
    if (h <= 0) return 0.0;
    return MAX(0.0, MIN(1.0, 1.0 - y / h));
}

- (void)applyValue:(float)v {
    self.ringerValue = v;

    // 拖到 0% 即静音显斜杠，离开 0% 恢复铃铛；状态变化时回调主插件写入控制。
    BOOL wantMuted = (v <= 0.001);
    if (wantMuted != self.muted) {
        self.muted = wantMuted;
        if (self.onMuteChange) self.onMuteChange(wantMuted);
    }

    [self refreshFill];
    [self updateLabel];
    [self refreshGlyph];
    [self fireHaptic];
    [self scheduleVolumeWrite:v];
}

// 音量写入合并：onVolumeChange 是同步 Celestial XPC，拖动 60-120Hz 事件逐个
// 直写太贵。量化到 1% 且两次写入至少间隔 16ms，中间值只留最新一个待写，
// 松手/取消时补写精确终值，界面填充仍每事件跟手。
- (void)scheduleVolumeWrite:(float)v {
    self.pendingVolume = v;
    self.hasPendingVolume = YES;
    NSInteger percent = (NSInteger)roundf(v * 100.0f);
    if (percent == self.lastWrittenPercent) return;
    NSTimeInterval now = CACurrentMediaTime();
    if (now - self.lastVolumeWriteTime >= 0.016) {
        [self flushPendingVolume];
        return;
    }
    if (self.volumeFlushScheduled) return;
    self.volumeFlushScheduled = YES;
    NSInteger generation = ++self.volumeFlushGeneration;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.016 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || generation != self.volumeFlushGeneration) return;
        self.volumeFlushScheduled = NO;
        [self flushPendingVolume];
    });
}

- (void)flushPendingVolume {
    if (!self.hasPendingVolume) return;
    self.hasPendingVolume = NO;
    self.volumeFlushScheduled = NO;
    self.volumeFlushGeneration++; // 作废已排队的合并写入
    float v = self.pendingVolume;
    self.lastWrittenPercent = (NSInteger)roundf(v * 100.0f);
    self.lastVolumeWriteTime = CACurrentMediaTime();
    if (self.onVolumeChange) self.onVolumeChange(v);
}

// 按 5% 档位变化触发选择触感，避免每帧重发震动。
- (void)fireHaptic {
    @try {
        NSInteger step = (NSInteger)roundf(self.ringerValue * 20.0);
        if (step == self.lastStep) return;
        self.lastStep = step;
        if (!self.feedback) self.feedback = [[UISelectionFeedbackGenerator alloc] init];
        [self.feedback selectionChanged];
        [self.feedback prepare];
    } @catch (...) {
    }
}

#pragma mark - 系统原生背景

// 背景改成系统原生：在系统音量卡背景子树里找原生材质实例，克隆它的 recipe 与 group，
// 让本卡毛玻璃/亮暗/取景与旁边媒体卡完全同源；只换一次，拿不到原生实例就保留现有兜底。
- (void)adoptNativeBackdropFrom:(UIView *)source {
    if (self.backdropAdopted || !source) return;
    @try {
        UIView *native = RVFindNativeMaterial(source);
        if (!native) return;

        NSString *recipe = RVStringProp(native, @[@"recipeName", @"_recipeName"]);
        NSString *group = RVStringProp(native, @[@"groupName", @"_groupName"]);

        UIView *mat = nil;
        // 原生若是 UIVisualEffectView，直接复用它的 effect，参数与系统一字不差。
        if ([native isKindOfClass:[UIVisualEffectView class]]) {
            UIVisualEffectView *v = [[UIVisualEffectView alloc] initWithEffect:((UIVisualEffectView *)native).effect];
            v.userInteractionEnabled = NO;
            mat = v;
        } else {
            mat = RVMakeBackdropFromRecipe(recipe);
        }
        if (!mat) return;

        // group 必须与原生一致：分组不同取的是另一组 backdrop，会发灰发暗。
        if (group) {
            @try { [mat setValue:group forKey:@"groupName"]; } @catch (...) {}
        }
        @try {
            NSNumber *w = [native valueForKey:@"weighting"];
            if (w) [mat setValue:w forKey:@"weighting"];
        } @catch (...) {}

        // 模糊半径/取景倍率也照抄原生：半径偏小会显得比媒体卡更透，透出背后内容。
        for (NSString *k in @[@"blurRadius", @"backdropScale", @"useSettingsBackdrop", @"luminanceAlpha"]) {
            @try {
                id v = [native valueForKey:k];
                if (v) [mat setValue:v forKey:k];
            } @catch (...) {}
        }

        mat.clipsToBounds = NO;
        mat.userInteractionEnabled = NO;
        // 压掉材质自带的一档透明度：0.98 仍与媒体卡同色，但四角那圈边缘反光被抹平。
        mat.alpha = RVBackdropAlpha;
        mat.frame = _backdropView ? _backdropView.frame : self.bounds;
        [self insertSubview:mat atIndex:0];
        [_backdropView removeFromSuperview];
        _backdropView = mat;

        // 不在材质层上再加描边：原生材质自带边缘，再叠一层白边会在四角挤出亮反光。
        self.backdropAdopted = YES;
        [self setNeedsLayout];
    } @catch (...) {
    }
}

// 描边只画在卡片自身一层（对齐系统卡片可见的 0.5pt 细边）；
// 背景材质层不再单独描边，避免双层白边在圆角处叠亮。
- (void)copyBorderFrom:(UIView *)source {
    @try {
        if (!source) return;
        // 已经拷到过一次就跳过：本方法在每次布局都被调用，
        // 而系统卡片子树扫描（每节点看 borderWidth）没必要逐帧重跑。
        if (self.layer.borderWidth > 0.0) return;
        CALayer *best = source.layer;
        CGFloat bestW = source.layer.borderWidth;
        NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:source];
        while (stack.count > 0) {
            UIView *v = [stack lastObject]; [stack removeLastObject];
            if ([v class] == MaterialClass() && v.layer.borderWidth > bestW) {
                best = v.layer; bestW = v.layer.borderWidth;
            }
            for (UIView *s in v.subviews) [stack addObject:s];
        }
        if (best && bestW > 0.0) {
            self.layer.borderWidth = best.borderWidth;
            self.layer.borderColor = best.borderColor;
        }
    } @catch (...) {
    }
}

- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    UITouch *t = [touches anyObject];
    if (!t) return;
    self.touchStart = [t locationInView:self];
    self.touchStartTime = t.timestamp;
    self.touchMoved = NO;
    self.lastStep = -1;
    self.lastWrittenPercent = -1;
    self.lastVolumeWriteTime = 0;
    @try {
        if (!self.feedback) self.feedback = [[UISelectionFeedbackGenerator alloc] init];
        [self.feedback prepare];
    } @catch (...) {
    }
    // 按下先不跳音量：短按是切静音，若按下就 applyValue 跳到手指位置，
    // 松手再切静音，一次短按同时改音量+切静音互相打架。拖动超过阈值
    // 或长按松手才落音量（见 touchesMoved/touchesEnded）。
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    UITouch *t = [touches anyObject];
    if (!t) return;
    CGPoint loc = [t locationInView:self];
    if (fabs(loc.x - self.touchStart.x) + fabs(loc.y - self.touchStart.y) > 8.0) {
        self.touchMoved = YES;
    }
    // 未过拖动阈值不落值，留给短按切静音；过了阈值才跟手调音量。
    if (self.touchMoved) {
        [self applyValue:[self valueForY:loc.y inView:self]];
    }
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    UITouch *t = [touches anyObject];
    // 短按且未拖动：只切换静音，不跳音量（按下/移动阶段都没落值）。
    if (!self.touchMoved && t && (t.timestamp - self.touchStartTime) < 0.35) {
        if (self.onToggleMute) self.onToggleMute();
        return;
    }
    // 拖动或长按：落到松手位置的音量并补写精确终值。
    if (t) [self applyValue:[self valueForY:[t locationInView:self].y inView:self]];
    [self flushPendingVolume];
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [self flushPendingVolume];
}

#pragma mark - 状态刷新

- (void)setRingerVolume:(float)volume muted:(BOOL)muted {
    self.ringerValue = MAX(0.0, MIN(1.0, volume));
    self.muted = muted;

    [self refreshGlyph];
    [self refreshFill];   // 内含 setNeedsLayout，不必再单独调一次
    [self updateLabel];
}

- (void)refreshGlyph {
    // 两张图标只解一次；systemImageNamed: 每帧调用会白走一次缓存查找。
    static UIImage *bellImage = nil;
    static UIImage *bellSlashImage = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        bellImage = [UIImage systemImageNamed:@"bell.fill"];
        bellSlashImage = [UIImage systemImageNamed:@"bell.slash.fill"] ?: bellImage;
    });
    UIImage *img = self.muted ? bellSlashImage : bellImage;
    if (img && self.glyphView.image != img) self.glyphView.image = img;
    if (self.glyphView.alpha != 1.0) self.glyphView.alpha = 1.0;
}

- (void)refreshFill {
    [self setNeedsLayout];
}

- (void)updateLabel {
    NSInteger percent = (NSInteger)roundf(self.ringerValue * 100.0f);
    BOOL high = self.ringerValue > 0.49;
    // 百分比/配色没变就不格式化、不回写：stringWithFormat 与 setText:
    // 都会在拖动热路径上白付分配与标签重排。
    if (percent == self.lastLabelPercent && self.labelHighBand == high) return;
    self.lastLabelPercent = percent;
    self.labelHighBand = high;
    self.percentLabel.text = [NSString stringWithFormat:@"%ld%%", (long)percent];
    // 数值大于 49%：#99DDDD；小于等于 49%：#003500。
    if (high) {
        self.percentLabel.textColor = [UIColor colorWithRed:0.600 green:0.867 blue:0.867 alpha:1.0];
    } else {
        self.percentLabel.textColor = [UIColor colorWithRed:0.000 green:0.208 blue:0.000 alpha:1.0];
    }
}

@end
