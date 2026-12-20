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

    _trackView = [[UIView alloc] init];
    _trackView.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.18];
    _trackView.layer.cornerRadius = 18.0;
    _trackView.clipsToBounds = YES;
    [self addSubview:_trackView];

    _fillView = [[UIView alloc] init];
    _fillView.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.55];
    _fillView.layer.cornerRadius = 18.0;
    [_trackView addSubview:_fillView];

    _glyphView = [[UIImageView alloc] init];
    _glyphView.contentMode = UIViewContentModeScaleAspectFit;
    _glyphView.tintColor = [UIColor whiteColor];
    [self addSubview:_glyphView];

    _percentLabel = [[UILabel alloc] init];
    _percentLabel.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightMedium];
    _percentLabel.textColor = [UIColor whiteColor];
    _percentLabel.textAlignment = NSTextAlignmentCenter;
    [self addSubview:_percentLabel];

    UIImage *bell = [UIImage systemImageNamed:@"bell"];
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
    _trackView.frame = b;

    CGFloat h = b.size.height;
    CGFloat fillH = h * MAX(0.0, MIN(1.0, self.ringerValue));
    _fillView.frame = CGRectMake(0.0, h - fillH, b.size.width, fillH);

    _glyphView.frame = CGRectMake((b.size.width - 30.0) / 2.0,
                                  (h - 30.0) / 2.0, 30.0, 30.0);
    _percentLabel.frame = CGRectMake(0.0, h - 30.0, b.size.width, 18.0);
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

    NSString *name = muted ? @"bell.slash.fill" : @"bell";
    UIImage *img = [UIImage systemImageNamed:name] ?: [UIImage systemImageNamed:@"bell"];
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
    self.percentLabel.text = [NSString stringWithFormat:@"%d", (int)roundf(self.ringerValue * 100.0)];
}

@end
