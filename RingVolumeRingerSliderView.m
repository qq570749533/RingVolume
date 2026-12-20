#import "RingVolumeRingerSliderView.h"

@interface RingVolumeRingerSliderView ()
@property (nonatomic, strong) UIView *trackView;
@property (nonatomic, strong) UIView *fillView;
@property (nonatomic, strong) UIImageView *glyphView;
@property (nonatomic, strong) UILabel *percentLabel;
@property (nonatomic, assign) BOOL muted;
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
    _trackView.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.12];
    _trackView.clipsToBounds = YES;
    _trackView.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.22].CGColor;
    _trackView.layer.borderWidth = 1.0;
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
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc]
        initWithTarget:self action:@selector(handlePan:)];
    [self addGestureRecognizer:pan];

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(handleTap:)];
    [self addGestureRecognizer:tap];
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

    // 图标置顶，百分比标签居中，与系统媒体滑条对齐。
    _glyphView.frame = CGRectMake((b.size.width - 34.0) / 2.0, 24.0, 34.0, 34.0);
    _percentLabel.frame = CGRectMake(0.0, (h - 18.0) / 2.0, b.size.width, 18.0);
}

#pragma mark - 手势

- (float)valueForY:(CGFloat)y inView:(UIView *)view {
    CGFloat h = view.bounds.size.height;
    if (h <= 0) return 0.0;
    return MAX(0.0, MIN(1.0, 1.0 - y / h));
}

- (void)handlePan:(UIPanGestureRecognizer *)pan {
    CGPoint loc = [pan locationInView:self];
    float v = [self valueForY:loc.y inView:self];
    self.ringerValue = v;
    [self refreshFill];
    [self updateLabel];
    if (self.onVolumeChange) self.onVolumeChange(v);
}

- (void)handleTap:(UITapGestureRecognizer *)tap {
    if (self.onToggleMute) self.onToggleMute();
}

#pragma mark - 状态刷新

- (void)setRingerVolume:(float)volume muted:(BOOL)muted {
    self.ringerValue = MAX(0.0, MIN(1.0, volume));
    self.muted = muted;

    NSString *name = muted ? @"bell.slash.fill" : @"bell.fill";
    UIImage *img = [UIImage systemImageNamed:name] ?: [UIImage systemImageNamed:@"bell.fill"];
    self.glyphView.image = img;
    self.glyphView.alpha = muted ? 0.4 : 1.0;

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
