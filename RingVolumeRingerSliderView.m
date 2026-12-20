#import "RingVolumeRingerSliderView.h"

@interface RingVolumeRingerSliderView ()
@property (nonatomic, strong) UIView *trackView;
@property (nonatomic, strong) UIView *fillView;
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

    _trackView = [[UIView alloc] init];
    _trackView.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.10];
    _trackView.clipsToBounds = YES;
    _trackView.layer.borderWidth = 1.0;
    _trackView.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.22].CGColor;
    [self addSubview:_trackView];

    _fillView = [[UIView alloc] init];
    _fillView.backgroundColor = [UIColor whiteColor];
    [_trackView addSubview:_fillView];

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

    _trackView.frame = b;
    _trackView.layer.cornerRadius = R;
    _trackView.layer.masksToBounds = YES;

    CGFloat h = b.size.height;
    CGFloat fillH = h * MAX(0.0, MIN(1.0, self.ringerValue));
    _fillView.frame = CGRectMake(0.0, h - fillH, b.size.width, fillH);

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
    [self refreshFill];
    [self updateLabel];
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

// 从系统媒体卡背景拷贝描边：先看滑条自身层，再看背景 MTMaterialView 层；
// 仅在源边框宽度 > 0 时覆盖，否则保留默认细描边。
- (void)copyBorderFrom:(UIView *)source {
    @try {
        if (!source) return;
        UIView *material = source;
        for (UIView *s in source.subviews) {
            if ([NSStringFromClass(s.class) isEqualToString:@"MTMaterialView"]) { material = s; break; }
        }
        CALayer *cand = material.layer.borderWidth > 0 ? material.layer : source.layer;
        if (cand.borderWidth > 0) {
            _trackView.layer.borderWidth = cand.borderWidth;
            _trackView.layer.borderColor = cand.borderColor;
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

    NSString *name = muted ? @"bell.slash.fill" : @"bell.fill";
    UIImage *img = [UIImage systemImageNamed:name] ?: [UIImage systemImageNamed:@"bell.fill"];
    self.glyphView.image = img;
    self.glyphView.alpha = 1.0;

    [self refreshFill];
    [self updateLabel];
    [self setNeedsLayout];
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
