#import "RingVolumeRingerSliderView.h"
#import <objc/runtime.h>
#import <QuartzCore/QuartzCore.h>

// fill：底部填充材料，按填充高度裁剪，用系统 highlight 填充配方。
static NSString *const RVFillRecipe = @"moduleFill.highlight.generatedRecipe";
// backdrop：优先克隆左侧系统音量滑条的背景材质（见 adoptNativeStyleFromPrimarySlider:），
// 以下候选仅在拿不到原生实例时兜底。
static NSArray<NSString *> *RVBackdropRecipes(void) {
    return @[@"modulesBackground", @"modulesBackgroundSheer", @"moduleBackground"];
}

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

static BOOL RVIsMaterialView(UIView *view) {
    Class matCls = MaterialClass();
    return (matCls && [view isKindOfClass:matCls]) ||
           [NSStringFromClass([view class]) containsString:@"MaterialView"];
}

// 左侧 primary 子树里要克隆的三样：全尺寸背景材质、moduleFill 填充材质、
// 百分比标签。真机层级里背景与填充材质换算到 primary 坐标都是全尺寸，
// 靠 recipe 区分（填充为 moduleFill.*），背景再按可见性/配方/层级打分，
// 避免选到隐藏的 modules 材质或 iOS27 玻璃叠加层。
typedef struct {
    __unsafe_unretained UIView *background;
    NSInteger backgroundScore;
    __unsafe_unretained UIView *fill;
    NSInteger fillScore;
    __unsafe_unretained UILabel *label;
    NSInteger labelScore;
    NSInteger visited;
} RVPrimaryStyle;

static void RVScanPrimaryStyle(UIView *view, UIView *root, NSInteger depth,
                               BOOL visibleChain, RVPrimaryStyle *style) {
    if (!view || !root || !style || depth > 12 || style->visited > 500) return;
    for (UIView *v in view.subviews) {
        style->visited++;
        BOOL visible = visibleChain && !v.hidden && v.alpha > 0.01;
        CGRect frame = [v convertRect:v.bounds toView:root];
        BOOL fullSize = frame.size.width >= root.bounds.size.width * 0.9 &&
                        frame.size.height >= root.bounds.size.height * 0.9;
        // 填充材质的父级是贴底裁剪容器（高度随音量变）；recipe 读不到时靠它兜底识别。
        CGRect parentFrame = view == root ? root.bounds : [view convertRect:view.bounds toView:root];
        BOOL bottomClip = view != root &&
                          parentFrame.size.width >= root.bounds.size.width * 0.9 &&
                          parentFrame.size.height < root.bounds.size.height * 0.98 &&
                          fabs(CGRectGetMaxY(parentFrame) - CGRectGetMaxY(root.bounds)) < 2.0;

        if (RVIsMaterialView(v)) {
            NSString *recipe = RVStringProp(v, @[@"recipeName", @"_recipeName"]);
            NSString *lower = recipe.lowercaseString ?: @"";
            if ([lower containsString:@"modulefill"] || bottomClip) {
                NSInteger score = 1000 + ([lower containsString:@"modulefill"] ? 300 : 0) +
                                  (visible ? 200 : 0) + (fullSize ? 100 : 0) - depth * 5;
                if (score > style->fillScore) {
                    style->fill = v;
                    style->fillScore = score;
                }
            } else if (fullSize) {
                NSInteger score = (visible ? 1000 : 0) - depth * 10 + (depth == 0 ? 50 : 0);
                if ([lower isEqualToString:@"modulessheer"]) score += 300;
                else if ([lower isEqualToString:@"modulesbackground"]) score += 250;
                else if ([lower isEqualToString:@"modules"]) score += 200;
                else if ([lower isEqualToString:@"modulebackground"]) score += 150;
                else if (lower.length > 0) score += 50;
                if (score > style->backgroundScore) {
                    style->background = v;
                    style->backgroundScore = score;
                }
            }
        } else if ([v isKindOfClass:[UILabel class]]) {
            UILabel *label = (UILabel *)v;
            if (label.font.pointSize > 0.0) {
                BOOL percent = [label.text containsString:@"%"];
                CGFloat centerDist = fabs(CGRectGetMidX(frame) - CGRectGetMidX(root.bounds)) +
                                     fabs(CGRectGetMidY(frame) - CGRectGetMidY(root.bounds));
                NSInteger score = (percent ? 1000 : 0) + (visible ? 200 : 0) -
                                  (NSInteger)centerDist - depth * 5;
                if (score > style->labelScore) {
                    style->label = label;
                    style->labelScore = score;
                }
            }
        }
        RVScanPrimaryStyle(v, root, depth + 1, visible, style);
    }
}

// 克隆一个原生材质：recipe 建新实例，再把 group/weighting/模糊等参数照抄。
// group 真名是 groupNameBase（旧代码只写 groupName 没生效，材质取不到
// ControlCenterModuleBackground 分组的 backdrop，所以比左侧透）。
static UIView *RVCloneMaterial(UIView *native) {
    if (!native) return nil;
    UIView *mat = nil;
    if ([native isKindOfClass:[UIVisualEffectView class]]) {
        mat = [[UIVisualEffectView alloc] initWithEffect:((UIVisualEffectView *)native).effect];
    } else {
        NSString *recipe = RVStringProp(native, @[@"recipeName", @"_recipeName"]);
        if (!recipe) return nil;
        mat = RVMakeMaterial(recipe);
    }
    if (!mat) return nil;
    for (NSString *k in @[@"groupNameBase", @"groupName", @"weighting", @"blurRadius",
                          @"backdropScale", @"useSettingsBackdrop", @"luminanceAlpha",
                          @"zoomEnabled"]) {
        @try {
            id value = [native valueForKey:k];
            if (value) [mat setValue:value forKey:k];
        } @catch (...) {
        }
    }
    mat.backgroundColor = [UIColor clearColor];
    mat.clipsToBounds = NO;
    mat.userInteractionEnabled = NO;
    mat.alpha = 1.0;
    return mat;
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
@property (nonatomic, assign) BOOL backdropAdopted;   // 左侧背景材质是否已克隆换上
@property (nonatomic, assign) BOOL fillAdopted;       // 左侧填充材质是否已克隆换上
@property (nonatomic, assign) BOOL percentFontAdopted; // 左侧百分比字体是否已抄上
@property (nonatomic, assign) BOOL labelHighBand;      // 百分比标签当前是否处于 >=50% 配色档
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

    // 背景：优先系统毛玻璃材质，兜底淡白透纯色；左侧 primary 到位后
    // 由 adoptNativeStyleFromPrimarySlider: 换上同源材质。
    UIView *backdrop = RVMakeBackdropFromRecipe(nil);
    if (!backdrop) {
        backdrop = [[UIView alloc] init];
        backdrop.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.10];
    }
    backdrop.clipsToBounds = NO;   // 圆角交给卡片自身一次裁剪，材质层不再套第二层遮罩
    backdrop.userInteractionEnabled = NO;
    backdrop.alpha = 1.0;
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
    // 与左侧原生一致：填充材质保持整卡高度，只靠底部裁剪容器露出一截；
    // 旧做法把材质压到填充高度，highlight 渐变被压缩，看着比左侧透。
    _fillMaterial.frame = CGRectMake(0.0, fillH - h, b.size.width, h);

    // 铃铛若已被挂到外层头部行，则不在卡片内重新定位。
    if (self.glyphView.superview == self) {
        _glyphView.frame = CGRectMake((b.size.width - 34.0) / 2.0, 24.0, 34.0, 34.0);
    }
    CGFloat labelH = MAX(18.0, ceil(_percentLabel.font.lineHeight));
    _percentLabel.frame = CGRectMake(0.0, (h - labelH) / 2.0, b.size.width, labelH);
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

#pragma mark - 与左侧系统滑条统一外观

// 背景/填充材质与百分比字体全部抄左侧 primary：背景取可见全尺寸材质、
// 填充取 moduleFill 材质，recipe/group/weighting/blur 照抄且 alpha=1；
// 百分比字体抄左侧标签，找不到保留兜底字号。每样只换一次，
// 没找齐的下次布局再试，找齐后不再扫描 primary 子树。
- (void)adoptNativeStyleFromPrimarySlider:(UIView *)primary {
    if (!primary || (self.backdropAdopted && self.fillAdopted && self.percentFontAdopted)) return;
    @try {
        RVPrimaryStyle style = {0};
        style.backgroundScore = NSIntegerMin;
        style.fillScore = NSIntegerMin;
        style.labelScore = NSIntegerMin;
        RVScanPrimaryStyle(primary, primary, 0, YES, &style);
        BOOL changed = NO;

        if (!self.backdropAdopted && style.background) {
            UIView *mat = RVCloneMaterial(style.background);
            if (mat) {
                mat.frame = _backdropView ? _backdropView.frame : self.bounds;
                [self insertSubview:mat atIndex:0];
                [_backdropView removeFromSuperview];
                _backdropView = mat;
                self.backdropAdopted = YES;
                changed = YES;
            }
        }
        if (!self.fillAdopted && style.fill) {
            UIView *mat = RVCloneMaterial(style.fill);
            if (mat) {
                mat.frame = _fillMaterial ? _fillMaterial.frame : self.bounds;
                [_fillClip addSubview:mat];
                [_fillMaterial removeFromSuperview];
                _fillMaterial = mat;
                self.fillAdopted = YES;
                changed = YES;
            }
        }
        if (!self.percentFontAdopted && style.labelScore > 0 && style.label.font) {
            _percentLabel.font = style.label.font;
            self.percentFontAdopted = YES;
            changed = YES;
        }
        if (changed) [self setNeedsLayout];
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
    BOOL high = percent >= 50;
    // 百分比/配色没变就不格式化、不回写：stringWithFormat 与 setText:
    // 都会在拖动热路径上白付分配与标签重排。
    if (percent == self.lastLabelPercent && self.labelHighBand == high) return;
    self.lastLabelPercent = percent;
    self.labelHighBand = high;
    self.percentLabel.text = [NSString stringWithFormat:@"%ld%%", (long)percent];
    // 与左侧一致：50% 及以上黑色（压在白色填充上），50% 以下白色（压在深色背景上）。
    self.percentLabel.textColor = high ? [UIColor blackColor] : [UIColor whiteColor];
}

@end
