#import "RingVolumeRingerSliderView.h"

@interface RingVolumeRingerSliderView ()
@property (nonatomic, strong) UIImageView *bellIcon;
@property (nonatomic, strong) UISlider *slider;
@property (nonatomic, strong) UILabel *percentLabel;
@end

@implementation RingVolumeRingerSliderView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (!self) return self;
    [self buildSubviews];
    return self;
}

- (void)buildSubviews {
    _bellIcon = [[UIImageView alloc] init];
    _bellIcon.contentMode = UIViewContentModeScaleAspectFit;
    _bellIcon.userInteractionEnabled = YES;
    _bellIcon.tintColor = [UIColor whiteColor];
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(bellTapped:)];
    [_bellIcon addGestureRecognizer:tap];

    _slider = [[UISlider alloc] init];
    _slider.minimumValue = 0.0;
    _slider.maximumValue = 1.0;
    _slider.continuous = YES;
    [_slider addTarget:self action:@selector(sliderValueChanged:)
        forControlEvents:UIControlEventValueChanged];

    _percentLabel = [[UILabel alloc] init];
    _percentLabel.font = [UIFont systemFontOfSize:12.0 weight:UIFontWeightMedium];
    _percentLabel.textColor = [UIColor whiteColor];
    _percentLabel.textAlignment = NSTextAlignmentRight;

    for (UIView *v in @[_bellIcon, _slider, _percentLabel]) {
        v.translatesAutoresizingMaskIntoConstraints = NO;
        [self addSubview:v];
    }

    UIImage *bell = [UIImage systemImageNamed:@"bell"];
    if (bell) _bellIcon.image = bell;

    [NSLayoutConstraint activateConstraints:@[
        [_bellIcon.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [_bellIcon.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [_bellIcon.widthAnchor constraintEqualToConstant:26.0],
        [_bellIcon.heightAnchor constraintEqualToConstant:26.0],

        [_slider.leadingAnchor constraintEqualToAnchor:_bellIcon.trailingAnchor constant:8.0],
        [_slider.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],

        [_percentLabel.leadingAnchor constraintEqualToAnchor:_slider.trailingAnchor constant:8.0],
        [_percentLabel.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [_percentLabel.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [_percentLabel.widthAnchor constraintEqualToConstant:40.0],
    ]];
}

- (void)bellTapped:(UITapGestureRecognizer *)tap {
    if (self.onToggleMute) self.onToggleMute();
}

- (void)sliderValueChanged:(UISlider *)slider {
    [self updateLabelForValue:slider.value];
    if (self.onVolumeChange) self.onVolumeChange(slider.value);
}

- (void)setRingerVolume:(float)volume muted:(BOOL)muted {
    float clamped = MAX(0.0, MIN(1.0, volume));
    [self.slider setValue:clamped animated:NO];
    [self updateLabelForValue:clamped];

    NSString *name = muted ? @"bell.slash.fill" : @"bell";
    UIImage *img = [UIImage systemImageNamed:name] ?: [UIImage systemImageNamed:@"bell"];
    self.bellIcon.image = img;
    self.bellIcon.alpha = muted ? 0.4 : 1.0;
}

- (void)updateLabelForValue:(float)value {
    self.percentLabel.text = [NSString stringWithFormat:@"%d", (int)roundf(value * 100.0)];
}

@end
