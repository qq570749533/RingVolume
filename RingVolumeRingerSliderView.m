#import "RingVolumeRingerSliderView.h"
#import <objc/runtime.h>

// 与系统媒体卡一致的材质配方（iOS 16.5 真机日志采集，参考 Ring(yandevelop) 同款）。
// backdrop：卡片背景毛玻璃；fill：底部填充材料，按填充高度裁剪。
static NSString *const RVBackdropRecipe = @"modulesBackgroundSheer";
static NSString *const RVFillRecipe = @"moduleFill.highlight.generatedRecipe";

static Class gMaterialCls = Nil;
static Class MaterialClass(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{ gMaterialCls = objc_getClass("MTMaterialView"); });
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

@interface RingVolumeRingerSliderView ()
@property (nonatomic, strong) UIView *backdropView;   // 卡片背景材质（毛玻璃）
@property (nonatomic, strong) UIView *fillClip;       // 填充裁剪容器（按填充高度裁剪）
@property (nonatomic, strong) UIView *fillMaterial;   // 底部填充材料
@property (nonatomic, readwrite) UIImageView *glyphView;
@property (nonatomic, strong) UILabel *percentLabel;
@property (nonatomic, assign) BOOL muted;
@property (nonatomic, assign) CGPoint touchStart;
@property (nonatomic, assign) NSTimeInterval touchStartTime;
@property (nonatomic, assign) BOOL touchMoved;
@property (nonatomic, strong) UISelectionFeedbackGenerator *feedback;
@property (nonatomic, assign) NSInteger lastStep;
@end

@implementation RingVolumeRingerSliderView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return self;
    [self buildSubviews];
    [self setupGestures];
    return self;
}

- (void)buildSubviews {
    self.clipsToBounds = YES;
    self.backgroundColor = [UIColor clearColor];

    // 背景：优先系统毛玻璃材质，兜底淡白透纯色。
    UIView *backdrop = RVMakeMaterial(RVBackdropRecipe);
    if (!backdrop) {
        backdrop = [[UIView alloc] init];
        backdrop.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.10];
    }
    backdrop.clipsToBounds = YES;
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
    CGFloat R = self.cornerRadius;
    if (R <= 0.0) R = MIN(b.size.width, b.size.height) * 0.11;
    self.layer.cornerRadius = R;
    self.layer.masksToBounds = YES;

    _backdropView.frame = b;
    _backdropView.layer.cornerRadius = R;
    _backdropView.layer.masksToBounds = YES;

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

// 扫描滑条自身层与各 MTMaterialView 层，取边框最宽者（系统卡片可见描边在滑条自身层 0.5pt）。
- (void)copyBorderFrom:(UIView *)source {
    @try {
        if (!source) return;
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
            _backdropView.layer.borderWidth = best.borderWidth;
            _backdropView.layer.borderColor = best.borderColor;
            _backdropView.layer.cornerRadius = best.cornerRadius;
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
    @try {
        if (!self.feedback) self.feedback = [[UISelectionFeedbackGenerator alloc] init];
        [self.feedback prepare];
    } @catch (...) {
    }
    [self applyValue:[self valueForY:self.touchStart.y inView:self]];
}

- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    UITouch *t = [touches anyObject];
    if (!t) return;
    CGPoint loc = [t locationInView:self];
    if (fabs(loc.x - self.touchStart.x) + fabs(loc.y - self.touchStart.y) > 8.0) {
        self.touchMoved = YES;
    }
    [self applyValue:[self valueForY:loc.y inView:self]];
}

- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    UITouch *t = [touches anyObject];
    // 短按且未拖动：切换静音。
    if (!self.touchMoved && t && (t.timestamp - self.touchStartTime) < 0.35) {
        if (self.onToggleMute) self.onToggleMute();
    }
}

- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
}

#pragma mark - 状态刷新

- (void)setRingerVolume:(float)volume muted:(BOOL)muted {
    self.ringerValue = MAX(0.0, MIN(1.0, volume));
    self.muted = muted;

    [self refreshGlyph];
    [self refreshFill];
    [self updateLabel];
    [self setNeedsLayout];
}

- (void)refreshGlyph {
    NSString *name = self.muted ? @"bell.slash.fill" : @"bell.fill";
    UIImage *img = [UIImage systemImageNamed:name] ?: [UIImage systemImageNamed:@"bell.fill"];
    self.glyphView.image = img;
    self.glyphView.alpha = 1.0;
}

- (void)refreshFill {
    [self setNeedsLayout];
}

- (void)updateLabel {
    self.percentLabel.text = [NSString stringWithFormat:@"%d%%", (int)roundf(self.ringerValue * 100.0)];
    // 数值大于 49%：#99DDDD；小于等于 49%：#003500。
    if (self.ringerValue > 0.49) {
        self.percentLabel.textColor = [UIColor colorWithRed:0.600 green:0.867 blue:0.867 alpha:1.0];
    } else {
        self.percentLabel.textColor = [UIColor colorWithRed:0.000 green:0.208 blue:0.000 alpha:1.0];
    }
}

@end
