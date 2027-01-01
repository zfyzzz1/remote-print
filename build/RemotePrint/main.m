// RemotePrint — 手机上远程打印（巨魔/TrollStore 用 IPA）
// 本地：iOS 自带 AirPrint（UIPrintInteractionController）
// 远程：把文字或 PDF/图片 上传到家里电脑的小服务（print_server.py），由它发给爱普生打印机
// v1.8.2：更顺滑（去掉背景常驻动画 / 胶囊改 transform 动画 / 大文件读取转后台）
//          + 支持从钉钉等 App 分享「远程打印」直接打印，或「用其他应用打开」直接打印

#import <UIKit/UIKit.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <QuartzCore/QuartzCore.h>
#import <signal.h>
#import <execinfo.h>
#import <unistd.h>
#import <fcntl.h>
#import <stdio.h>
#import <string.h>
#import <math.h>

#pragma mark - 小工具

static void ShowAlert(UIViewController *vc, NSString *title, NSString *msg) {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:title
                                                               message:msg
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [vc presentViewController:a animated:YES completion:nil];
}

static UIColor *RPAccentBlue(void) { return [UIColor colorWithRed:0.08 green:0.40 blue:0.95 alpha:1.0]; }
static UIColor *RPBodyInk(void)    { return [UIColor colorWithRed:0.13 green:0.17 blue:0.28 alpha:1.0]; }
static UIColor *RPCaptionInk(void) { return [UIColor colorWithRed:0.32 green:0.37 blue:0.48 alpha:0.95]; }
static UIColor *RPDeepBlueInk(void){ return [UIColor colorWithRed:0.08 green:0.28 blue:0.70 alpha:1.0]; }
static UIColor *RPGreenInk(void)   { return [UIColor colorWithRed:0.05 green:0.47 blue:0.34 alpha:1.0]; }

// 分享扩展（ShareExt）和主 App 共用设置：优先 App Group，同时在自己的 Documents 里留一份 JSON 兜底
static NSString * const RPShareSuite = @"group.com.doubao.remoteprint";

static void RPWriteShareSettings(NSString *server, NSInteger color, NSInteger sides, NSInteger copies) {
    NSDictionary *d = @{
        @"server_url": server ?: @"",
        @"opt_color": @(color),
        @"opt_sides": @(sides),
        @"opt_copies": @(copies),
    };
    NSUserDefaults *g = [[NSUserDefaults alloc] initWithSuiteName:RPShareSuite];
    if (g) {
        [g setObject:d[@"server_url"] forKey:@"server_url"];
        [g setInteger:color forKey:@"opt_color"];
        [g setInteger:sides forKey:@"opt_sides"];
        [g setInteger:copies forKey:@"opt_copies"];
        [g synchronize];
    }
    NSString *docs = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
    if (docs.length) {
        NSString *path = [docs stringByAppendingPathComponent:@"rp_share_settings.json"];
        NSData *jd = [NSJSONSerialization dataWithJSONObject:d options:0 error:nil];
        if (jd) [jd writeToFile:path atomically:YES];
    }
}

static UILabel *MakeLabel(NSString *text, CGFloat size, UIColor *color, BOOL bold) {
    UILabel *l = [[UILabel alloc] init];
    l.text = text;
    l.numberOfLines = 0;
    l.font = bold ? [UIFont systemFontOfSize:size weight:UIFontWeightSemibold]
                  : [UIFont systemFontOfSize:size];
    l.textColor = color;
    l.translatesAutoresizingMaskIntoConstraints = NO;
    return l;
}

static UIView *MakeOptionRow(UIView *left, UIView *right) {
    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[left, right]];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = 10;
    // 右边的控件保持自己原本的宽度，让左边的文字把空格撑满
    [right setContentHuggingPriority:751 forAxis:UILayoutConstraintAxisHorizontal];
    [right setContentCompressionResistancePriority:751 forAxis:UILayoutConstraintAxisHorizontal];
    return row;
}

static UIView *MakeOptionRowT(NSString *title, UIView *control) {
    UILabel *l = MakeLabel(title, 15, RPBodyInk(), YES);
    return MakeOptionRow(l, control);
}

#pragma mark - Liquid Glass 背景（iOS 26 原生壁纸 + 缓慢呼吸）

@interface RPLiquidBackgroundView : UIView
@end

@implementation RPLiquidBackgroundView {
    UIImageView *_bg;
    BOOL _animated;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.userInteractionEnabled = NO;
        self.backgroundColor = [UIColor colorWithRed:0.86 green:0.92 blue:1.0 alpha:1.0];
        self.clipsToBounds = YES;
        _bg = [[UIImageView alloc] initWithImage:[UIImage imageNamed:@"bg.jpg"]];
        _bg.contentMode = UIViewContentModeScaleAspectFill;
        _bg.clipsToBounds = YES;
        [self addSubview:_bg];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    _bg.frame = self.bounds;
}

@end

static void RPInstallBackground(UIViewController *vc) {
    vc.view.backgroundColor = [UIColor colorWithRed:0.86 green:0.92 blue:1.0 alpha:1.0];
    RPLiquidBackgroundView *bg = [[RPLiquidBackgroundView alloc] initWithFrame:CGRectZero];
    bg.translatesAutoresizingMaskIntoConstraints = NO;
    [vc.view insertSubview:bg atIndex:0];
    [NSLayoutConstraint activateConstraints:@[
        [bg.topAnchor constraintEqualToAnchor:vc.view.topAnchor],
        [bg.leadingAnchor constraintEqualToAnchor:vc.view.leadingAnchor],
        [bg.trailingAnchor constraintEqualToAnchor:vc.view.trailingAnchor],
        [bg.bottomAnchor constraintEqualToAnchor:vc.view.bottomAnchor],
    ]];
}

#pragma mark - Liquid Glass 基底（透出壁纸 + 亮边 + 高光 + 扫光）

@interface RPGlassSurface : UIView
@property (nonatomic, assign) CGFloat cornerRadius;
@property (nonatomic, strong, readonly) CAGradientLayer *tintLayer;
- (instancetype)initWithRadius:(CGFloat)radius;
- (void)playShine;
@end

@implementation RPGlassSurface {
    UIImageView *_backdrop;
    CAGradientLayer *_veil;
    CAGradientLayer *_gloss;
    CAGradientLayer *_rim;
    CAShapeLayer *_rimMask;
    CGFloat _radius;
}

- (instancetype)initWithRadius:(CGFloat)radius {
    self = [super initWithFrame:CGRectZero];
    if (self) {
        _radius = radius;
        self.userInteractionEnabled = NO;
        self.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.18];
        self.clipsToBounds = YES;
        self.layer.cornerRadius = radius;
        self.layer.cornerCurve = kCACornerCurveContinuous;

        // 用壁纸的模糊版做“透过玻璃看到的背景”，并按屏幕位置对齐
        _backdrop = [[UIImageView alloc] initWithImage:[UIImage imageNamed:@"bg_blur.jpg"]];
        _backdrop.contentMode = UIViewContentModeScaleToFill;
        _backdrop.userInteractionEnabled = NO;
        [self addSubview:_backdrop];

        _veil = [CAGradientLayer layer];
        _veil.colors = @[
            (id)[UIColor colorWithWhite:1.0 alpha:0.30].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.10].CGColor,
        ];
        _veil.startPoint = CGPointMake(0.5, 0.0);
        _veil.endPoint = CGPointMake(0.5, 1.0);
        [self.layer addSublayer:_veil];

        // 可被按钮 / 选中胶囊染色的层（默认透明）
        _tintLayer = [CAGradientLayer layer];
        _tintLayer.colors = @[(id)[UIColor clearColor].CGColor, (id)[UIColor clearColor].CGColor];
        _tintLayer.startPoint = CGPointMake(0.5, 0.0);
        _tintLayer.endPoint = CGPointMake(0.5, 1.0);
        [self.layer addSublayer:_tintLayer];

        _gloss = [CAGradientLayer layer];
        _gloss.colors = @[
            (id)[UIColor colorWithWhite:1.0 alpha:0.42].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.00].CGColor,
        ];
        _gloss.locations = @[@0.0, @0.42];
        _gloss.startPoint = CGPointMake(0.5, 0.0);
        _gloss.endPoint = CGPointMake(0.5, 1.0);
        [self.layer addSublayer:_gloss];

        // 亮边：上亮下暗的白色渐变描边，像玻璃的折射棱
        _rimMask = [CAShapeLayer layer];
        _rimMask.fillColor = [UIColor clearColor].CGColor;
        _rimMask.strokeColor = [UIColor whiteColor].CGColor;
        _rimMask.lineWidth = 1.4;
        _rim = [CAGradientLayer layer];
        _rim.colors = @[
            (id)[UIColor colorWithWhite:1.0 alpha:1.00].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.28].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.85].CGColor,
        ];
        _rim.locations = @[@0.0, @0.58, @1.0];
        _rim.startPoint = CGPointMake(0.0, 0.0);
        _rim.endPoint = CGPointMake(0.55, 1.0);
        _rim.mask = _rimMask;
        [self.layer addSublayer:_rim];
    }
    return self;
}

- (void)setCornerRadius:(CGFloat)r {
    if (_radius == r) return;
    _radius = r;
    self.layer.cornerRadius = r;
    [self setNeedsLayout];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.bounds;
    if (b.size.width < 1.0 || b.size.height < 1.0) return;

    [CATransaction begin];
    [CATransaction setDisableActions:YES];

    UIView *win = self.window;
    if (win && self.superview) {
        CGPoint pt = [self.superview convertPoint:self.frame.origin toView:win];
        _backdrop.frame = CGRectMake(-pt.x, -pt.y, win.bounds.size.width, win.bounds.size.height);
    } else {
        _backdrop.frame = b;
    }
    _veil.frame = b;
    _tintLayer.frame = b;
    _gloss.frame = b;
    _rim.frame = b;

    _rimMask.frame = b;
    CGFloat inset = 0.8;
    UIBezierPath *path = [UIBezierPath bezierPathWithRoundedRect:CGRectInset(b, inset, inset)
                                                    cornerRadius:MAX(_radius - inset, 0.0)];
    _rimMask.path = path.CGPath;

    [CATransaction commit];
}

// 一道斜向白色反光从左扫到右（玻璃的流动感）
- (void)playShine {
    CGRect b = self.bounds;
    if (b.size.width < 20 || b.size.height < 10) return;
    CALayer *streak = [CALayer layer];
    streak.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.50].CGColor;
    streak.bounds = CGRectMake(0, 0, 46, b.size.height * 2.4);
    streak.position = CGPointMake(-60, b.size.height / 2.0);
    streak.transform = CATransform3DMakeRotation(0.42, 0, 0, 1);
    [self.layer addSublayer:streak];

    CABasicAnimation *move = [CABasicAnimation animationWithKeyPath:@"position.x"];
    move.fromValue = @(-60);
    move.toValue = @(b.size.width + 60);
    move.duration = 0.9;
    move.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    [streak addAnimation:move forKey:@"shine"];

    __weak CALayer *weakStreak = streak;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakStreak removeFromSuperlayer];
    });
}

@end

#pragma mark - 玻璃卡片（圆角面板 + 投影）

@interface RPGlassView : UIView
- (instancetype)initWithRadius:(CGFloat)radius;
- (void)playShine;
@end

@implementation RPGlassView {
    RPGlassSurface *_surface;
    CGFloat _radius;
}

- (instancetype)initWithRadius:(CGFloat)radius {
    self = [super initWithFrame:CGRectZero];
    if (self) {
        _radius = radius;
        self.translatesAutoresizingMaskIntoConstraints = NO;
        self.backgroundColor = [UIColor clearColor];
        self.clipsToBounds = NO;
        self.layer.shadowColor = [UIColor colorWithRed:0.05 green:0.12 blue:0.30 alpha:1.0].CGColor;
        self.layer.shadowOpacity = 0.12;
        self.layer.shadowRadius = 18.0;
        self.layer.shadowOffset = CGSizeMake(0, 9);

        _surface = [[RPGlassSurface alloc] initWithRadius:radius];
        _surface.translatesAutoresizingMaskIntoConstraints = NO;
        [self addSubview:_surface];
        [NSLayoutConstraint activateConstraints:@[
            [_surface.topAnchor constraintEqualToAnchor:self.topAnchor],
            [_surface.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
            [_surface.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
            [_surface.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
        ]];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    self.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:self.bounds cornerRadius:_radius].CGPath;
}

- (void)playShine { [_surface playShine]; }

@end

static RPGlassView *MakeGlassCard(UIView *content, CGFloat pad) {
    RPGlassView *g = [[RPGlassView alloc] initWithRadius:28];
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [g addSubview:content];
    [NSLayoutConstraint activateConstraints:@[
        [content.topAnchor constraintEqualToAnchor:g.topAnchor constant:pad],
        [content.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:pad],
        [content.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-pad],
        [content.bottomAnchor constraintEqualToAnchor:g.bottomAnchor constant:-pad],
    ]];
    return g;
}

#pragma mark - 玻璃胶囊按钮

@interface RPGlassButton : UIButton
- (instancetype)initWithTitle:(NSString *)title tint:(UIColor *)tint filled:(BOOL)filled fontSize:(CGFloat)fontSize;
@end

@implementation RPGlassButton {
    RPGlassSurface *_surface;
}

- (instancetype)initWithTitle:(NSString *)title tint:(UIColor *)tint filled:(BOOL)filled fontSize:(CGFloat)fontSize {
    self = [super initWithFrame:CGRectZero];
    if (self) {
        self.translatesAutoresizingMaskIntoConstraints = NO;
        self.backgroundColor = [UIColor clearColor];
        self.clipsToBounds = NO;
        self.layer.shadowColor = [UIColor colorWithRed:0.05 green:0.12 blue:0.30 alpha:1.0].CGColor;
        self.layer.shadowOpacity = 0.14;
        self.layer.shadowRadius = 14.0;
        self.layer.shadowOffset = CGSizeMake(0, 7);

        [self setTitle:title forState:UIControlStateNormal];
        self.titleLabel.font = [UIFont systemFontOfSize:fontSize weight:UIFontWeightSemibold];
        self.titleLabel.adjustsFontSizeToFitWidth = YES;
        self.titleLabel.minimumScaleFactor = 0.78;
        [self setTitleColor:(filled ? [UIColor whiteColor] : (tint ?: RPBodyInk())) forState:UIControlStateNormal];

        _surface = [[RPGlassSurface alloc] initWithRadius:27];
        _surface.translatesAutoresizingMaskIntoConstraints = NO;
        [self insertSubview:_surface atIndex:0];
        [NSLayoutConstraint activateConstraints:@[
            [_surface.topAnchor constraintEqualToAnchor:self.topAnchor],
            [_surface.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
            [_surface.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
            [_surface.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
        ]];

        if (filled) {
            UIColor *c = tint ?: RPAccentBlue();
            _surface.tintLayer.colors = @[
                (id)[c colorWithAlphaComponent:0.72].CGColor,
                (id)[c colorWithAlphaComponent:0.46].CGColor,
            ];
        }
        [self bringSubviewToFront:self.titleLabel];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat r = self.bounds.size.height / 2.0;
    _surface.cornerRadius = r;
    self.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:self.bounds cornerRadius:r].CGPath;
}

- (void)setEnabled:(BOOL)enabled {
    [super setEnabled:enabled];
    self.alpha = enabled ? 1.0 : 0.42;
}

// 按下去：缩一点 + 轻震；松开：弹簧回弹（带轻微过冲）
- (void)setHighlighted:(BOOL)highlighted {
    BOOL was = self.highlighted;
    [super setHighlighted:highlighted];
    if (was == highlighted) return;
    if (highlighted) {
        UIImpactFeedbackGenerator *hb = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        [hb impactOccurred];
        [UIView animateWithDuration:0.14 delay:0 options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState | UIViewAnimationOptionCurveEaseOut animations:^{
            self.transform = CGAffineTransformMakeScale(0.955, 0.955);
        } completion:nil];
    } else {
        [UIView animateWithDuration:0.55 delay:0 usingSpringWithDamping:0.50 initialSpringVelocity:0.9 options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState animations:^{
            self.transform = CGAffineTransformIdentity;
        } completion:nil];
    }
}

@end

static UIButton *MakeButton(NSString *title, UIColor *tint, BOOL filled) {
    RPGlassButton *b = [[RPGlassButton alloc] initWithTitle:title tint:tint filled:filled fontSize:17];
    [b.heightAnchor constraintEqualToConstant:54].active = YES;
    return b;
}

#pragma mark - 玻璃滑动分段控件（白色胶囊会滑过去）

@interface RPSegControl : UIControl
@property (nonatomic, assign) NSInteger selectedSegmentIndex;
- (instancetype)initWithItems:(NSArray<NSString *> *)items;
@end

@implementation RPSegControl {
    NSArray<NSString *> *_items;
    NSMutableArray<UILabel *> *_labels;
    RPGlassSurface *_track;
    RPGlassSurface *_pill;
    BOOL _didLayout;
    BOOL _animatingPill;
}

- (instancetype)initWithItems:(NSArray<NSString *> *)items {
    self = [super initWithFrame:CGRectZero];
    if (self) {
        _items = [items copy];
        self.translatesAutoresizingMaskIntoConstraints = NO;
        self.backgroundColor = [UIColor clearColor];
        self.clipsToBounds = YES;
        self.layer.cornerRadius = 19;
        self.layer.cornerCurve = kCACornerCurveContinuous;

        _track = [[RPGlassSurface alloc] initWithRadius:19];
        [self addSubview:_track];

        _pill = [[RPGlassSurface alloc] initWithRadius:15];
        _pill.tintLayer.colors = @[
            (id)[UIColor colorWithWhite:1.0 alpha:0.66].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.36].CGColor,
        ];
        [self addSubview:_pill];

        _labels = [NSMutableArray array];
        for (NSString *t in items) {
            UILabel *l = [[UILabel alloc] initWithFrame:CGRectZero];
            l.text = t;
            l.textAlignment = NSTextAlignmentCenter;
            l.userInteractionEnabled = NO;
            [self addSubview:l];
            [_labels addObject:l];
        }
        _selectedSegmentIndex = 0;
        [self applyLabelStyleAnimated:NO];
        // 不用 UITapGestureRecognizer：走 UIControl 自带的触摸跟踪（更稳，也不和外面 ScrollView 抢手势）
    }
    return self;
}

- (CGSize)intrinsicContentSize {
    UIFont *f = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    CGFloat total = 8.0;
    for (NSString *t in _items) {
        CGFloat w = [t sizeWithAttributes:@{NSFontAttributeName: f}].width + 30.0;
        if (w < 62.0) w = 62.0;
        total += w;
    }
    return CGSizeMake(total, 38.0);
}

- (CGRect)pillFrameForBounds:(CGRect)b index:(NSInteger)idx {
    NSInteger n = (NSInteger)_labels.count;
    if (n == 0) n = 1;
    CGFloat w = b.size.width / n;
    CGFloat inset = 3.0;
    return CGRectMake(w * idx + inset, inset, w - inset * 2.0, b.size.height - inset * 2.0);
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.bounds;
    CGFloat h = b.size.height;
    _track.cornerRadius = h / 2.0;
    _track.frame = b;
    _pill.cornerRadius = (h - 6.0) / 2.0;
    NSInteger n = (NSInteger)_labels.count;
    if (n == 0) return;
    CGFloat w = b.size.width / n;
    for (NSInteger i = 0; i < n; i++) {
        _labels[i].frame = CGRectMake(w * i, 0, w, h);
    }
    // 胶囊只做 transform 平移（GPU 直接搬图层），不在动画里改 frame，
    // 这样每一帧不会触发玻璃基底重新布局/重画，滑动更跟手。
    // 动画进行中不要动 transform，否则滑动会被打断
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _pill.bounds = CGRectMake(0, 0, w - 6.0, h - 6.0);
    _pill.center = CGPointMake(w / 2.0, h / 2.0);
    if (![_pill.layer animationForKey:@"transform"]) {
        _pill.transform = CGAffineTransformMakeTranslation(w * (CGFloat)self.selectedSegmentIndex, 0);
    }
    [CATransaction commit];
}

- (void)applyLabelStyleAnimated:(BOOL)animated {
    for (NSInteger i = 0; i < (NSInteger)_labels.count; i++) {
        UILabel *l = _labels[i];
        BOOL sel = (i == _selectedSegmentIndex);
        l.font = [UIFont systemFontOfSize:14 weight:(sel ? UIFontWeightSemibold : UIFontWeightMedium)];
        l.textColor = sel ? [UIColor colorWithRed:0.06 green:0.10 blue:0.22 alpha:1.0]
                          : [UIColor colorWithRed:0.28 green:0.32 blue:0.42 alpha:0.85];
        CGAffineTransform tf = sel ? CGAffineTransformMakeScale(1.05, 1.05) : CGAffineTransformIdentity;
        if (animated) {
            [UIView animateWithDuration:0.35 delay:0 usingSpringWithDamping:0.7 initialSpringVelocity:0.4
                                options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                             animations:^{
                l.transform = tf;
            } completion:nil];
        } else {
            l.transform = tf;
        }
    }
}

- (void)setSelectedSegmentIndex:(NSInteger)idx {
    if (idx < 0 || idx >= (NSInteger)_items.count) return;
    if (_selectedSegmentIndex == idx) return;
    _selectedSegmentIndex = idx;
    [self applyLabelStyleAnimated:YES];
    if (self.bounds.size.width > 1 && _labels.count > 0) {
        CGFloat w = self.bounds.size.width / (CGFloat)_labels.count;
        CGAffineTransform tf = CGAffineTransformMakeTranslation(w * idx, 0);
        [UIView animateWithDuration:0.42 delay:0 usingSpringWithDamping:0.80 initialSpringVelocity:0.7
                            options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                         animations:^{
            _pill.transform = tf;
        } completion:nil];
    }
}

// UIControl 自带的触摸跟踪：按下 → 抬起 走 endTrackingWithTouch:，不用再挂 UITapGestureRecognizer
- (void)endTrackingWithTouch:(UITouch *)touch withEvent:(UIEvent *)event {
    [super endTrackingWithTouch:touch withEvent:event];
    CGPoint p = [touch locationInView:self];
    if (!CGRectContainsPoint(self.bounds, p)) return;   // 手指滑出控件才松开 → 不算点中
    [self handleTapAtPoint:p];
}

- (void)handleTapAtPoint:(CGPoint)p {
    NSInteger n = (NSInteger)_items.count;
    if (n == 0) return;
    CGFloat w = self.bounds.size.width / n;
    if (w <= 0) return;
    NSInteger idx = (NSInteger)(p.x / w);
    if (idx < 0) idx = 0;
    if (idx >= n) idx = n - 1;
    if (idx == _selectedSegmentIndex) return;
    self.selectedSegmentIndex = idx;
    UIImpactFeedbackGenerator *hb = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [hb impactOccurred];
    [self sendActionsForControlEvents:UIControlEventValueChanged];
}

@end

#pragma mark - 玻璃步进器（− N +）

@interface RPStepperControl : UIControl
@property (nonatomic, assign) double minimumValue;
@property (nonatomic, assign) double maximumValue;
@property (nonatomic, assign) double value;
@end

@implementation RPStepperControl {
    RPGlassButton *_minus;
    RPGlassButton *_plus;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.translatesAutoresizingMaskIntoConstraints = NO;
        _minimumValue = 1;
        _maximumValue = 5;
        _value = 1;
        _minus = [[RPGlassButton alloc] initWithTitle:@"−" tint:RPDeepBlueInk() filled:NO fontSize:20];
        _plus  = [[RPGlassButton alloc] initWithTitle:@"+" tint:RPDeepBlueInk() filled:NO fontSize:20];
        _minus.translatesAutoresizingMaskIntoConstraints = YES;
        _plus.translatesAutoresizingMaskIntoConstraints = YES;
        [_minus addTarget:self action:@selector(onMinus) forControlEvents:UIControlEventTouchUpInside];
        [_plus addTarget:self action:@selector(onPlus) forControlEvents:UIControlEventTouchUpInside];
        [self addSubview:_minus];
        [self addSubview:_plus];
        [self refreshEnabled];
    }
    return self;
}

- (CGSize)intrinsicContentSize { return CGSizeMake(84.0, 38.0); }

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat h = self.bounds.size.height;
    CGFloat w = self.bounds.size.width;
    _minus.frame = CGRectMake(0, 0, h, h);
    _plus.frame = CGRectMake(w - h, 0, h, h);
}

- (void)onMinus {
    if (self.value > self.minimumValue) {
        self.value = self.value - 1.0;
        [self sendActionsForControlEvents:UIControlEventValueChanged];
    }
}
- (void)onPlus {
    if (self.value < self.maximumValue) {
        self.value = self.value + 1.0;
        [self sendActionsForControlEvents:UIControlEventValueChanged];
    }
}

- (void)setValue:(double)v {
    if (v < self.minimumValue) v = self.minimumValue;
    if (v > self.maximumValue) v = self.maximumValue;
    if (_value == v) { [self refreshEnabled]; return; }
    _value = v;
    [self refreshEnabled];
}

- (void)refreshEnabled {
    _minus.enabled = (self.value > self.minimumValue);
    _plus.enabled = (self.value < self.maximumValue);
}

@end

#pragma mark - 输入框 / 滚动容器 / 入场动效

static UITextView *MakeTextView(NSString *placeholder) {
    UITextView *t = [[UITextView alloc] init];
    t.font = [UIFont systemFontOfSize:16];
    t.backgroundColor = [UIColor clearColor];
    t.textColor = RPBodyInk();
    t.tintColor = RPAccentBlue();
    t.textContainerInset = UIEdgeInsetsMake(10, 8, 10, 8);
    t.translatesAutoresizingMaskIntoConstraints = NO;
    [t.heightAnchor constraintEqualToConstant:150].active = YES;

    // 键盘上方工具条：「收起键盘」按钮
    UIToolbar *bar = [[UIToolbar alloc] initWithFrame:(CGRect){ {0, 0}, {320, 44} }];
    UIBarButtonItem *flex = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:nil];
    UIBarButtonItem *done = [[UIBarButtonItem alloc] initWithTitle:@"收起键盘" style:UIBarButtonItemStyleDone target:t action:@selector(resignFirstResponder)];
    bar.items = @[flex, done];
    t.inputAccessoryView = bar;

    UILabel *ph = MakeLabel(placeholder, 16, [UIColor colorWithRed:0.45 green:0.50 blue:0.60 alpha:0.90], NO);
    ph.tag = 999;
    ph.userInteractionEnabled = NO;
    [t addSubview:ph];
    [NSLayoutConstraint activateConstraints:@[
        [ph.topAnchor constraintEqualToAnchor:t.topAnchor constant:10],
        [ph.leadingAnchor constraintEqualToAnchor:t.leadingAnchor constant:13],
        [ph.trailingAnchor constraintEqualToAnchor:t.trailingAnchor constant:-13],
    ]];
    return t;
}

static void UpdatePlaceholder(UITextView *tv) {
    UIView *ph = [tv viewWithTag:999];
    if (ph) ph.hidden = (tv.text.length > 0);
}

@interface RPDismissTarget : NSObject
@end
@implementation RPDismissTarget
- (void)tapBlank:(UITapGestureRecognizer *)g { [g.view endEditing:YES]; }
@end

static UIScrollView *MakeScroll(UIViewController *vc, UIStackView **outStack) {
    UIScrollView *sv = [[UIScrollView alloc] init];
    sv.translatesAutoresizingMaskIntoConstraints = NO;
    sv.keyboardDismissMode = UIScrollViewKeyboardDismissModeInteractive;
    sv.alwaysBounceVertical = YES;
    sv.backgroundColor = [UIColor clearColor];
    sv.contentInset = UIEdgeInsetsMake(0, 0, 108, 0);
    sv.scrollIndicatorInsets = UIEdgeInsetsMake(0, 0, 108, 0);

    // 点空白处收起键盘（不拦截按钮点击）
    static RPDismissTarget *dismisser;
    if (!dismisser) dismisser = [[RPDismissTarget alloc] init];
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:dismisser action:@selector(tapBlank:)];
    tap.cancelsTouchesInView = NO;
    [sv addGestureRecognizer:tap];

    // 键盘弹出时把底部留出空间，保证按钮能滑出来点到（跟着键盘动画一起动）
    __weak UIScrollView *weakSv = sv;
    [[NSNotificationCenter defaultCenter] addObserverForName:UIKeyboardWillChangeFrameNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *n) {
        UIScrollView *ssv = weakSv;
        if (!ssv) return;
        UIView *root = ssv.superview;
        if (!root) return;
        CGRect kf = [n.userInfo[UIKeyboardFrameEndUserInfoKey] CGRectValue];
        CGFloat overlap = root.bounds.size.height - [root convertRect:kf fromView:nil].origin.y;
        if (overlap < 0) overlap = 0;
        CGFloat targetBottom = overlap > 0 ? overlap : 108.0;
        NSTimeInterval dur = [n.userInfo[UIKeyboardAnimationDurationUserInfoKey] doubleValue];
        UIViewAnimationOptions opt = (UIViewAnimationOptions)([n.userInfo[UIKeyboardAnimationCurveUserInfoKey] integerValue] << 16);
        [UIView animateWithDuration:(dur > 0 ? dur : 0.25) delay:0 options:opt animations:^{
            UIEdgeInsets in = ssv.contentInset;
            in.bottom = targetBottom;
            ssv.contentInset = in;
            ssv.scrollIndicatorInsets = in;
        } completion:nil];
    }];

    [vc.view addSubview:sv];
    [NSLayoutConstraint activateConstraints:@[
        [sv.topAnchor constraintEqualToAnchor:vc.view.safeAreaLayoutGuide.topAnchor],
        [sv.leadingAnchor constraintEqualToAnchor:vc.view.leadingAnchor],
        [sv.trailingAnchor constraintEqualToAnchor:vc.view.trailingAnchor],
        [sv.bottomAnchor constraintEqualToAnchor:vc.view.bottomAnchor],
    ]];
    UIStackView *st = [[UIStackView alloc] init];
    st.axis = UILayoutConstraintAxisVertical;
    st.spacing = 14;
    st.translatesAutoresizingMaskIntoConstraints = NO;
    st.tag = 888;
    [sv addSubview:st];
    [NSLayoutConstraint activateConstraints:@[
        [st.topAnchor constraintEqualToAnchor:sv.contentLayoutGuide.topAnchor constant:16],
        [st.leadingAnchor constraintEqualToAnchor:sv.frameLayoutGuide.leadingAnchor constant:18],
        [st.trailingAnchor constraintEqualToAnchor:sv.frameLayoutGuide.trailingAnchor constant:-18],
        [st.bottomAnchor constraintEqualToAnchor:sv.contentLayoutGuide.bottomAnchor constant:-28],
    ]];
    *outStack = st;
    return sv;
}

// 入场：每张卡片错峰弹簧浮入 + 玻璃卡片扫一道光；第二次进来只做轻淡入
static void RPRunEntranceAnimation(UIViewController *vc) {
    UIView *st = [vc.view viewWithTag:888];
    if (!st) return;
    [vc.view layoutIfNeeded];

    static NSMutableSet *seenSet;
    if (!seenSet) seenSet = [NSMutableSet set];
    NSValue *key = [NSValue valueWithNonretainedObject:vc];
    BOOL seen = [seenSet containsObject:key];

    NSArray<UIView *> *items = [st.subviews copy];
    if (seen) {
        st.alpha = 0.0;
        [UIView animateWithDuration:0.30 delay:0 options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState animations:^{
            st.alpha = 1.0;
        } completion:nil];
        return;
    }
    [seenSet addObject:key];

    NSInteger i = 0;
    for (UIView *v in items) {
        v.alpha = 0.0;
        v.transform = CGAffineTransformMakeTranslation(0, 26);
        [UIView animateWithDuration:0.65 delay:0.045 * i usingSpringWithDamping:0.84 initialSpringVelocity:0.45
                            options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                         animations:^{
            v.alpha = 1.0;
            v.transform = CGAffineTransformIdentity;
        } completion:nil];
        i++;
    }

    NSInteger j = 0;
    for (UIView *v in items) {
        if ([v isKindOfClass:[RPGlassView class]]) {
            __weak RPGlassView *gv = (RPGlassView *)v;
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((0.22 + 0.07 * j) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                [gv playShine];
            });
            j++;
        }
    }
}

#pragma mark - Crash Log（崩溃自记录）

static char gCrashLogPath[1024] = {0};
static char gCrashVersion[32] = {0};

static void RPSignalHandler(int sig) {
    int fd = open(gCrashLogPath, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    if (fd >= 0) {
        const char *name = "未知信号";
        switch (sig) {
            case SIGSEGV: name = "SIGSEGV 内存访问错误"; break;
            case SIGABRT: name = "SIGABRT 异常中止"; break;
            case SIGBUS: name = "SIGBUS 总线错误"; break;
            case SIGILL: name = "SIGILL 非法指令"; break;
            case SIGFPE: name = "SIGFPE 算术错误"; break;
            case SIGTRAP: name = "SIGTRAP 陷阱"; break;
        }
        char head[256];
        int n = snprintf(head, sizeof(head), "【崩溃】v%s 信号 %d: %s\n", gCrashVersion, sig, name);
        if (n > 0) write(fd, head, (size_t)n);
        void *frames[64];
        int cnt = backtrace(frames, 64);
        if (cnt > 0) backtrace_symbols_fd(frames, cnt, fd);
        close(fd);
    }
    signal(sig, SIG_DFL);
    raise(sig);
    _exit(1);
}

static void RPUncaughtExceptionHandler(NSException *e) {
    NSString *s = [NSString stringWithFormat:@"【崩溃】v%s 未捕获异常\n名称: %@\n原因: %@\n调用栈:\n%@\n",
                   gCrashVersion,
                   e.name ?: @"(无)", e.reason ?: @"(无)",
                   [e.callStackSymbols componentsJoinedByString:@"\n"]];
    [s writeToFile:[NSString stringWithUTF8String:gCrashLogPath] atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

static void RPSetupCrashLogging(void) {
    NSString *dir = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (dir.length == 0) dir = NSTemporaryDirectory();
    NSString *p = [dir stringByAppendingPathComponent:@"last_crash.txt"];
    [p getCString:gCrashLogPath maxLength:sizeof(gCrashLogPath) encoding:NSUTF8StringEncoding];
    // 崩溃日志里的版本号从 Info.plist 动态读，读不到再兜底，避免升级后还写旧版本
    NSString *ver = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    if (![ver isKindOfClass:[NSString class]] || ver.length == 0) ver = @"未知";
    if (![ver getCString:gCrashVersion maxLength:sizeof(gCrashVersion) encoding:NSUTF8StringEncoding] || gCrashVersion[0] == 0) {
        snprintf(gCrashVersion, sizeof(gCrashVersion), "未知");
    }
    NSSetUncaughtExceptionHandler(&RPUncaughtExceptionHandler);
    signal(SIGSEGV, RPSignalHandler);
    signal(SIGABRT, RPSignalHandler);
    signal(SIGBUS, RPSignalHandler);
    signal(SIGILL, RPSignalHandler);
    signal(SIGFPE, RPSignalHandler);
    signal(SIGTRAP, RPSignalHandler);
}

static NSString *RPLastCrashLog(void) {
    if (gCrashLogPath[0] == 0) return nil;
    NSString *s = [NSString stringWithContentsOfFile:[NSString stringWithUTF8String:gCrashLogPath]
                                             encoding:NSUTF8StringEncoding error:nil];
    return s.length ? s : nil;
}

static void RPClearCrashLog(void) {
    if (gCrashLogPath[0]) {
        [[NSFileManager defaultManager] removeItemAtPath:[NSString stringWithUTF8String:gCrashLogPath] error:nil];
    }
}

@interface CrashLogViewController : UIViewController
@property (nonatomic, copy) NSString *logText;
@end

@implementation CrashLogViewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"上次崩溃记录";
    self.view.backgroundColor = [UIColor systemBackgroundColor];

    UITextView *tv = [[UITextView alloc] init];
    tv.editable = NO;
    tv.selectable = YES;
    tv.font = [UIFont monospacedSystemFontOfSize:11 weight:UIFontWeightRegular];
    tv.text = self.logText.length ? self.logText : @"（空）";
    tv.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:tv];
    [NSLayoutConstraint activateConstraints:@[
        [tv.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
        [tv.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [tv.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [tv.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];

    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"关闭"
                                                                             style:UIBarButtonItemStylePlain
                                                                            target:self action:@selector(onClose)];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"清空"
                                                                              style:UIBarButtonItemStyleDone
                                                                             target:self action:@selector(onClear)];
}
- (void)onClose { [self dismissViewControllerAnimated:YES completion:nil]; }
- (void)onClear { RPClearCrashLog(); [self dismissViewControllerAnimated:YES completion:nil]; }
@end

static void RPShowCrashLog(UIViewController *from, NSString *log) {
    CrashLogViewController *c = [[CrashLogViewController alloc] init];
    c.logText = log;
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:c];
    nav.modalPresentationStyle = UIModalPresentationFullScreen;
    [from presentViewController:nav animated:YES completion:nil];
}

#pragma mark - Local Print (AirPrint)

@interface LocalPrintViewController : UIViewController <UIDocumentPickerDelegate, UITextViewDelegate>
@property (nonatomic, strong) UITextView *textView;
@property (nonatomic, strong) UIActivityIndicatorView *spin;
@property (nonatomic, strong) RPSegControl *colorSeg;
@property (nonatomic, strong) RPSegControl *duplexSeg;
@end

@implementation LocalPrintViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"本地打印";
    self.view.backgroundColor = [UIColor clearColor];

    UIStackView *st = nil;
    MakeScroll(self, &st);

    UILabel *intro = MakeLabel(@"手机和打印机连同一个 Wi‑Fi（温暖小家）时，用这里的 AirPrint 直接打印，不需要开电脑。", 14, RPBodyInk(), NO);
    [st addArrangedSubview:MakeGlassCard(intro, 16)];

    self.colorSeg = [[RPSegControl alloc] initWithItems:@[@"彩色", @"黑白"]];
    self.colorSeg.selectedSegmentIndex = 0;
    self.duplexSeg = [[RPSegControl alloc] initWithItems:@[@"单面", @"双面"]];
    self.duplexSeg.selectedSegmentIndex = 0;

    UILabel *optTip = MakeLabel(@"L4160 支持自动双面；份数、页面范围都在弹出来的系统打印面板里调。⚠️ 苹果系统面板有时不认 App 里的「双面」预设 —— 面板里一定要确认「双面打印」开关是打开的，不然打出来还是单面。", 12, RPCaptionInk(), NO);
    UIStackView *opts = [[UIStackView alloc] initWithArrangedSubviews:@[
        MakeOptionRowT(@"颜色", self.colorSeg),
        MakeOptionRowT(@"双面", self.duplexSeg),
        optTip,
    ]];
    opts.axis = UILayoutConstraintAxisVertical;
    opts.spacing = 12;
    [st addArrangedSubview:MakeGlassCard(opts, 16)];

    self.textView = MakeTextView(@"在这里输入要打印的文字…");
    self.textView.delegate = self;
    [st addArrangedSubview:MakeGlassCard(self.textView, 6)];

    UIButton *b1 = MakeButton(@"打印这段文字", RPAccentBlue(), YES);
    [b1 addTarget:self action:@selector(onPrintText) forControlEvents:UIControlEventTouchUpInside];
    [st addArrangedSubview:b1];

    UIButton *b2 = MakeButton(@"选择文件打印（PDF / 图片）", RPDeepBlueInk(), NO);
    [b2 addTarget:self action:@selector(onPickFile) forControlEvents:UIControlEventTouchUpInside];
    [st addArrangedSubview:b2];

    UILabel *tip = MakeLabel(@"点完会弹出系统打印面板：打印机会自动列出「EPSON L4160 Series」，点它 → 打印。", 13, RPCaptionInk(), NO);
    [st addArrangedSubview:tip];

    self.spin = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.spin.color = RPAccentBlue();
    [st addArrangedSubview:self.spin];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    RPRunEntranceAnimation(self);
}

- (void)applyOptionsToInfo:(UIPrintInfo *)info {
    info.outputType = (self.colorSeg.selectedSegmentIndex == 1) ? UIPrintInfoOutputGrayscale : UIPrintInfoOutputGeneral;
    info.duplex = (self.duplexSeg.selectedSegmentIndex == 1) ? UIPrintInfoDuplexLongEdge : UIPrintInfoDuplexNone;
}

- (void)textViewDidChange:(UITextView *)textView { UpdatePlaceholder(textView); }

- (void)onPrintText {
    [self.view endEditing:YES];
    NSString *text = [self.textView.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (text.length == 0) { ShowAlert(self, @"没有文字", @"先在上面输入要打印的内容。"); return; }

    NSString *escaped = text;
    escaped = [escaped stringByReplacingOccurrencesOfString:@"&" withString:@"&amp;"];
    escaped = [escaped stringByReplacingOccurrencesOfString:@"<" withString:@"&lt;"];
    escaped = [escaped stringByReplacingOccurrencesOfString:@">" withString:@"&gt;"];
    escaped = [escaped stringByReplacingOccurrencesOfString:@"\n" withString:@"<br/>"];
    NSString *html = [NSString stringWithFormat:@"<meta charset='utf-8'><div style='font-size:16px; line-height:1.5;'>%@</div>", escaped];

    UIMarkupTextPrintFormatter *fmt = [[UIMarkupTextPrintFormatter alloc] initWithMarkupText:html];
    fmt.perPageContentInsets = UIEdgeInsetsMake(36, 36, 36, 36);

    UIPrintInteractionController *pc = [UIPrintInteractionController sharedPrintController];
    UIPrintInfo *info = [UIPrintInfo printInfo];
    [self applyOptionsToInfo:info];
    info.jobName = @"文字打印";
    pc.printInfo = info;
    pc.printFormatter = fmt;
    [pc presentAnimated:YES completionHandler:^(UIPrintInteractionController *c, BOOL completed, NSError *err) {
        if (!completed && err) ShowAlert(self, @"打印失败", err.localizedDescription);
    }];
}

- (void)onPickFile {
    [self.view endEditing:YES];
    UIDocumentPickerViewController *p = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypePDF, UTTypeImage]];
    p.delegate = self;
    p.allowsMultipleSelection = NO;
    [self presentViewController:p animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (!url) return;
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSData *data = [NSData dataWithContentsOfURL:url];
    if (scoped) [url stopAccessingSecurityScopedResource];
    if (data.length == 0) { ShowAlert(self, @"读不到文件", @"这个文件读不出来，换一个试试。"); return; }

    UIPrintInteractionController *pc = [UIPrintInteractionController sharedPrintController];
    UIPrintInfo *info = [UIPrintInfo printInfo];
    [self applyOptionsToInfo:info];
    info.jobName = url.lastPathComponent;
    pc.printInfo = info;

    if ([url.pathExtension.lowercaseString isEqualToString:@"pdf"]) {
        pc.printingItem = data;
    } else {
        UIImage *img = [UIImage imageWithData:data];
        if (!img) { ShowAlert(self, @"不支持的文件", @"本地打印只支持 PDF 和图片。"); return; }
        pc.printingItem = img;
    }
    [pc presentAnimated:YES completionHandler:^(UIPrintInteractionController *c, BOOL completed, NSError *err) {
        if (!completed && err) ShowAlert(self, @"打印失败", err.localizedDescription);
    }];
}

@end

#pragma mark - 打印队列页（看进度 / 取消）

@interface RPJobCancelButton : RPGlassButton
@property (nonatomic, copy) NSString *jobID;
@end
@implementation RPJobCancelButton
@end

@interface RPQueueViewController : UIViewController
@property (nonatomic, copy) NSString *serverBase;
@end

@implementation RPQueueViewController {
    UIStackView *_listStack;
    UILabel *_hintLabel;
    NSTimer *_timer;
    BOOL _cancelling;
    NSString *_lastSig;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"打印队列";
    self.view.backgroundColor = [UIColor clearColor];

    UIStackView *st = nil;
    MakeScroll(self, &st);

    UILabel *intro = MakeLabel(@"每一份打印都在这儿看进度：排队中 / 正在处理 / 正在打印 / 已完成 / 失败 / 已取消。还没打完的，点右边红色「取消」就行。列表每 1.5 秒自动刷新。", 13, RPCaptionInk(), NO);
    [st addArrangedSubview:MakeGlassCard(intro, 14)];

    _listStack = [[UIStackView alloc] init];
    _listStack.axis = UILayoutConstraintAxisVertical;
    _listStack.spacing = 12;

    _hintLabel = MakeLabel(@"正在加载打印队列…", 14, RPCaptionInk(), NO);
    _hintLabel.textAlignment = NSTextAlignmentCenter;
    _hintLabel.numberOfLines = 0;
    [_listStack addArrangedSubview:_hintLabel];

    [st addArrangedSubview:_listStack];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self reloadJobs];
    [_timer invalidate];
    _timer = [NSTimer scheduledTimerWithTimeInterval:1.5 target:self selector:@selector(onTick) userInfo:nil repeats:YES];
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    [_timer invalidate];
    _timer = nil;
}

- (void)onTick { [self reloadJobs]; }

- (void)reloadJobs {
    NSString *base = self.serverBase;
    if (base.length == 0) return;
    NSString *urlStr = [NSString stringWithFormat:@"%@/jobs", base];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlStr]
                                                       cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                   timeoutInterval:10];
    __weak RPQueueViewController *weakSelf = self;
    [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        id parsed = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            RPQueueViewController *ss = weakSelf;
            if (!ss) return;
            if (ss->_cancelling) return;   // 正在取消，先别重画
            if (err || ![parsed isKindOfClass:[NSDictionary class]]) {
                if (ss->_lastSig == nil) {
                    ss->_hintLabel.hidden = NO;
                    ss->_hintLabel.text = [NSString stringWithFormat:@"连不上家里电脑：%@", err.localizedDescription ?: @"无回应"];
                }
                return;
            }
            NSArray *jobs = [parsed[@"jobs"] isKindOfClass:[NSArray class]] ? parsed[@"jobs"] : @[];
            [ss renderJobs:jobs];
        });
    }] resume];
}

- (void)renderJobs:(NSArray *)jobs {
    // 内容没变就不重建，避免手指刚按到「取消」那一瞬间按钮被刷新掉、点了没反应
    NSMutableString *sig = [NSMutableString string];
    for (NSDictionary *j in jobs) {
        if (![j isKindOfClass:[NSDictionary class]]) continue;
        [sig appendFormat:@"%@|%@|%@|%ld#", j[@"id"] ?: @"", j[@"state"] ?: @"", j[@"detail"] ?: @"", (long)[j[@"pos"] integerValue]];
    }
    if (_lastSig != nil && [sig isEqualToString:_lastSig]) return;
    _lastSig = [sig copy];

    for (UIView *v in [_listStack.arrangedSubviews copy]) {
        if (v == _hintLabel) continue;
        [_listStack removeArrangedSubview:v];
        [v removeFromSuperview];
    }
    if (jobs.count == 0) {
        _hintLabel.hidden = NO;
        _hintLabel.text = @"还没有打印任务。\n在「远程打印」页发一份文件或文字，或者从别的 App 分享过来，这里就会出现。";
        return;
    }
    _hintLabel.hidden = YES;
    _hintLabel.text = @"";
    for (NSDictionary *job in jobs) {
        if (![job isKindOfClass:[NSDictionary class]]) continue;
        [_listStack addArrangedSubview:[self cardForJob:job]];
    }
}

- (NSString *)stateTextForJob:(NSDictionary *)job {
    NSString *state = [job[@"state"] isKindOfClass:[NSString class]] ? job[@"state"] : @"";
    NSString *detail = [job[@"detail"] isKindOfClass:[NSString class]] ? job[@"detail"] : @"";
    if ([state isEqualToString:@"queued"]) {
        NSInteger pos = [job[@"pos"] integerValue];
        return pos > 0 ? [NSString stringWithFormat:@"排队中（前面还有 %d 个）", (int)pos] : @"排队中（马上开始）";
    }
    if ([state isEqualToString:@"rendering"]) return detail.length ? detail : @"正在准备文件…";
    if ([state isEqualToString:@"printing"])  return detail.length ? detail : @"正在打印…";
    if ([state isEqualToString:@"done"])      return detail.length ? detail : @"已完成";
    if ([state isEqualToString:@"error"])     return detail.length ? detail : @"失败";
    if ([state isEqualToString:@"cancelled"]) return detail.length ? detail : @"已取消";
    return detail.length ? detail : state;
}

- (UIView *)cardForJob:(NSDictionary *)job {
    NSString *name = [job[@"name"] isKindOfClass:[NSString class]] ? job[@"name"] : @"任务";
    NSString *state = [job[@"state"] isKindOfClass:[NSString class]] ? job[@"state"] : @"";
    NSString *stateText = [self stateTextForJob:job];

    UIColor *red = [UIColor colorWithRed:0.82 green:0.16 blue:0.16 alpha:1.0];
    UIColor *stateColor = RPCaptionInk();
    BOOL active = NO;
    if ([state isEqualToString:@"done"]) stateColor = RPGreenInk();
    else if ([state isEqualToString:@"error"]) stateColor = red;
    else if ([state isEqualToString:@"queued"] || [state isEqualToString:@"rendering"] || [state isEqualToString:@"printing"]) { stateColor = RPDeepBlueInk(); active = YES; }

    UILabel *title = MakeLabel(name, 15, RPBodyInk(), YES);
    title.numberOfLines = 2;
    title.lineBreakMode = NSLineBreakByTruncatingMiddle;

    NSString *timeStr = @"";
    NSInteger ts = [job[@"created"] integerValue];
    if (ts > 0) {
        NSDateFormatter *df = [[NSDateFormatter alloc] init];
        df.dateFormat = @"HH:mm";
        timeStr = [df stringFromDate:[NSDate dateWithTimeIntervalSince1970:ts]];
    }
    NSString *subText = timeStr.length ? [NSString stringWithFormat:@"%@ · %@", timeStr, stateText] : stateText;
    UILabel *sub = MakeLabel(subText, 13, stateColor, NO);
    sub.numberOfLines = 0;

    UIStackView *texts = [[UIStackView alloc] initWithArrangedSubviews:@[title, sub]];
    texts.axis = UILayoutConstraintAxisVertical;
    texts.spacing = 4;
    texts.alignment = UIStackViewAlignmentFill;
    texts.translatesAutoresizingMaskIntoConstraints = NO;

    // 正在打印：下面加一条进度条（第几页 / 共几页 在 sub 的文字里，这里再画出来更直观）
    if ([state isEqualToString:@"printing"]) {
        NSInteger pages = [job[@"pages"] integerValue];
        NSInteger printed = [job[@"printed_pages"] integerValue];
        if (pages > 0) {
            UIView *barBg = [[UIView alloc] init];
            barBg.translatesAutoresizingMaskIntoConstraints = NO;
            barBg.backgroundColor = [UIColor colorWithRed:0.08 green:0.40 blue:0.95 alpha:0.14];
            barBg.layer.cornerRadius = 4.0;
            barBg.clipsToBounds = YES;
            UIView *barFill = [[UIView alloc] init];
            barFill.translatesAutoresizingMaskIntoConstraints = NO;
            barFill.backgroundColor = RPAccentBlue();
            barFill.layer.cornerRadius = 4.0;
            [barBg addSubview:barFill];
            [NSLayoutConstraint activateConstraints:@[
                [barBg.heightAnchor constraintEqualToConstant:8],
                [barFill.leadingAnchor constraintEqualToAnchor:barBg.leadingAnchor],
                [barFill.topAnchor constraintEqualToAnchor:barBg.topAnchor],
                [barFill.bottomAnchor constraintEqualToAnchor:barBg.bottomAnchor],
            ]];
            if (printed <= 0) {
                [barFill.widthAnchor constraintEqualToConstant:0].active = YES;
            } else {
                CGFloat ratio = MIN(1.0, (CGFloat)printed / (CGFloat)pages);
                if (ratio < 0.02) ratio = 0.02;
                [barFill.widthAnchor constraintEqualToAnchor:barBg.widthAnchor multiplier:ratio].active = YES;
            }
            [texts addArrangedSubview:barBg];
        }
    }

    UIView *row = [[UIView alloc] init];
    [row addSubview:texts];

    if (active) {
        RPJobCancelButton *btn = [[RPJobCancelButton alloc] initWithTitle:@"取消" tint:red filled:NO fontSize:14];
        btn.jobID = [job[@"id"] isKindOfClass:[NSString class]] ? job[@"id"] : @"";
        btn.translatesAutoresizingMaskIntoConstraints = NO;
        [btn.heightAnchor constraintEqualToConstant:40].active = YES;
        [btn.widthAnchor constraintEqualToConstant:66].active = YES;
        [btn addTarget:self action:@selector(onCancelTapped:) forControlEvents:UIControlEventTouchUpInside];
        [row addSubview:btn];
        [NSLayoutConstraint activateConstraints:@[
            [texts.leadingAnchor constraintEqualToAnchor:row.leadingAnchor],
            [texts.topAnchor constraintEqualToAnchor:row.topAnchor constant:2],
            [texts.bottomAnchor constraintEqualToAnchor:row.bottomAnchor constant:-2],
            [btn.leadingAnchor constraintEqualToAnchor:texts.trailingAnchor constant:10],
            [btn.trailingAnchor constraintEqualToAnchor:row.trailingAnchor],
            [btn.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        ]];
    } else {
        [NSLayoutConstraint activateConstraints:@[
            [texts.leadingAnchor constraintEqualToAnchor:row.leadingAnchor],
            [texts.topAnchor constraintEqualToAnchor:row.topAnchor constant:2],
            [texts.bottomAnchor constraintEqualToAnchor:row.bottomAnchor constant:-2],
            [texts.trailingAnchor constraintEqualToAnchor:row.trailingAnchor],
        ]];
    }
    return MakeGlassCard(row, 14);
}

- (void)onCancelTapped:(RPJobCancelButton *)btn {
    if (_cancelling) return;
    NSString *jid = btn.jobID;
    if (jid.length == 0) return;
    __weak RPQueueViewController *weakSelf = self;
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"取消这份打印？"
                                                               message:@"取消后这份文件 / 文字就不会打印了。"
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"先不取消" style:UIAlertActionStyleCancel handler:nil]];
    [ac addAction:[UIAlertAction actionWithTitle:@"取消打印" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *a) {
        [weakSelf doCancelJob:jid];
    }]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)doCancelJob:(NSString *)jid {
    if (_cancelling) return;
    _cancelling = YES;
    NSString *base = self.serverBase;
    NSString *enc = [jid stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLQueryAllowedCharacterSet]];
    NSString *urlStr = [NSString stringWithFormat:@"%@/cancel?id=%@", base, enc];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlStr]
                                                       cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                   timeoutInterval:15];
    req.HTTPMethod = @"POST";
    req.HTTPBody = [NSData data];
    __weak RPQueueViewController *weakSelf = self;
    [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        id parsed = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
        NSString *msg = nil;
        BOOL ok = NO;
        if ([parsed isKindOfClass:[NSDictionary class]]) {
            msg = [parsed[@"msg"] isKindOfClass:[NSString class]] ? parsed[@"msg"] : nil;
            ok = [parsed[@"ok"] boolValue];
        }
        if (err) msg = [NSString stringWithFormat:@"取消失败：%@", err.localizedDescription ?: @"连不上家里电脑"];
        dispatch_async(dispatch_get_main_queue(), ^{
            RPQueueViewController *ss = weakSelf;
            if (!ss) return;
            ss->_cancelling = NO;
            ss->_lastSig = nil;          // 强制刷新一次
            ShowAlert(ss, ok ? @"已取消" : @"没取消成", msg ?: (ok ? @"已经取消了" : @"请再试一次"));
            [ss reloadJobs];
        });
    }] resume];
}

@end

#pragma mark - Remote Print

@interface RemotePrintViewController : UIViewController <UIDocumentPickerDelegate, UITextViewDelegate, UITextFieldDelegate>
@property (nonatomic, strong) UITextField *serverField;
@property (nonatomic, strong) UITextView *textView;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UIActivityIndicatorView *spin;
@property (nonatomic, strong) NSString *server;
@property (nonatomic, strong) RPSegControl *colorSeg;
@property (nonatomic, strong) RPSegControl *sidesSeg;
@property (nonatomic, strong) RPStepperControl *copiesStep;
@property (nonatomic, strong) UILabel *copiesLabel;
@property (nonatomic, strong) UIButton *queueButton;
@property (nonatomic, copy) NSString *watchingJobID;
@property (nonatomic, copy) NSString *pollBase;
@property (nonatomic, strong) NSTimer *jobTimer;
@property (nonatomic, assign) NSInteger jobPollFails;
- (void)printIncomingFileURL:(NSURL *)url;
@end

@implementation RemotePrintViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"远程打印";
    self.view.backgroundColor = [UIColor clearColor];

    UIStackView *st = nil;
    MakeScroll(self, &st);

    UILabel *intro = MakeLabel(@"把家里电脑的地址填在下面（带口令的完整网址，比如 http://[2408:...]:8123/口令），点「测试连接」确认能连上。支持文字、PDF、图片和 Word（doc / docx，直接打不用转 PDF）。", 14, RPBodyInk(), NO);
    [st addArrangedSubview:MakeGlassCard(intro, 16)];

    // ── 服务器地址卡片 ──
    UILabel *srvTitle = MakeLabel(@"家里电脑地址", 13, RPCaptionInk(), YES);

    self.serverField = [[UITextField alloc] init];
    self.serverField.placeholder = @"http://192.168.3.5:8123";
    self.serverField.borderStyle = UITextBorderStyleNone;
    self.serverField.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.45];
    self.serverField.layer.cornerRadius = 14;
    self.serverField.layer.cornerCurve = kCACornerCurveContinuous;
    self.serverField.layer.borderWidth = 1.0;
    self.serverField.layer.borderColor = [UIColor colorWithWhite:1.0 alpha:0.62].CGColor;
    self.serverField.textColor = RPBodyInk();
    self.serverField.tintColor = RPAccentBlue();
    self.serverField.clearButtonMode = UITextFieldViewModeWhileEditing;
    self.serverField.leftView = [[UIView alloc] initWithFrame:(CGRect){ {0, 0}, {12, 44} }];
    self.serverField.leftViewMode = UITextFieldViewModeAlways;
    self.serverField.keyboardType = UIKeyboardTypeURL;
    self.serverField.autocapitalizationType = UITextAutocapitalizationTypeNone;
    self.serverField.autocorrectionType = UITextAutocorrectionTypeNo;
    self.serverField.font = [UIFont systemFontOfSize:15];
    self.serverField.delegate = self;
    self.serverField.translatesAutoresizingMaskIntoConstraints = NO;

    UIButton *pingBtn = [[RPGlassButton alloc] initWithTitle:@"测试连接" tint:RPAccentBlue() filled:YES fontSize:15];
    pingBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [pingBtn addTarget:self action:@selector(onPing) forControlEvents:UIControlEventTouchUpInside];
    [pingBtn.heightAnchor constraintEqualToConstant:46].active = YES;
    [pingBtn.widthAnchor constraintEqualToConstant:96].active = YES;

    UIView *row = [[UIView alloc] init];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    [row addSubview:self.serverField];
    [row addSubview:pingBtn];
    [NSLayoutConstraint activateConstraints:@[
        [self.serverField.leadingAnchor constraintEqualToAnchor:row.leadingAnchor],
        [self.serverField.topAnchor constraintEqualToAnchor:row.topAnchor],
        [self.serverField.bottomAnchor constraintEqualToAnchor:row.bottomAnchor],
        [self.serverField.heightAnchor constraintEqualToConstant:46],
        [pingBtn.leadingAnchor constraintEqualToAnchor:self.serverField.trailingAnchor constant:8],
        [pingBtn.trailingAnchor constraintEqualToAnchor:row.trailingAnchor],
        [pingBtn.centerYAnchor constraintEqualToAnchor:self.serverField.centerYAnchor],
        [row.heightAnchor constraintEqualToConstant:46],
    ]];

    UIStackView *serverStack = [[UIStackView alloc] initWithArrangedSubviews:@[srvTitle, row]];
    serverStack.axis = UILayoutConstraintAxisVertical;
    serverStack.spacing = 8;
    [st addArrangedSubview:MakeGlassCard(serverStack, 14)];

    // ── 打印选项卡片 ──
    self.colorSeg = [[RPSegControl alloc] initWithItems:@[@"彩色", @"黑白"]];
    [self.colorSeg addTarget:self action:@selector(saveOptions) forControlEvents:UIControlEventValueChanged];

    self.sidesSeg = [[RPSegControl alloc] initWithItems:@[@"单面", @"双面（自动）"]];
    [self.sidesSeg addTarget:self action:@selector(saveOptions) forControlEvents:UIControlEventValueChanged];

    self.copiesLabel = MakeLabel(@"份数 1", 15, RPBodyInk(), YES);
    self.copiesStep = [[RPStepperControl alloc] initWithFrame:CGRectZero];
    self.copiesStep.minimumValue = 1;
    self.copiesStep.maximumValue = 5;
    [self.copiesStep addTarget:self action:@selector(onCopiesChanged) forControlEvents:UIControlEventValueChanged];

    UILabel *optTip = MakeLabel(@"双面 = 打印机自动翻面：一次把正反面都打完，不用手动翻纸。", 12, RPCaptionInk(), NO);
    UIStackView *opts = [[UIStackView alloc] initWithArrangedSubviews:@[
        MakeOptionRowT(@"颜色", self.colorSeg),
        MakeOptionRowT(@"双面", self.sidesSeg),
        MakeOptionRow(self.copiesLabel, self.copiesStep),
        optTip,
    ]];
    opts.axis = UILayoutConstraintAxisVertical;
    opts.spacing = 12;
    [st addArrangedSubview:MakeGlassCard(opts, 16)];

    NSUserDefaults *optUD = [NSUserDefaults standardUserDefaults];
    self.colorSeg.selectedSegmentIndex = [optUD objectForKey:@"opt_color"] ? [optUD integerForKey:@"opt_color"] : 0;
    self.sidesSeg.selectedSegmentIndex = [optUD objectForKey:@"opt_sides"] ? [optUD integerForKey:@"opt_sides"] : 0;
    self.copiesStep.value = [optUD objectForKey:@"opt_copies"] ? [optUD integerForKey:@"opt_copies"] : 1;
    self.copiesLabel.text = [NSString stringWithFormat:@"份数 %d", (int)self.copiesStep.value];

    NSString *saved = [[NSUserDefaults standardUserDefaults] stringForKey:@"server_url"];
    self.serverField.text = saved.length ? saved : @"http://192.168.3.5:8123";

    // ── 文字输入卡片 ──
    self.textView = MakeTextView(@"在这里输入要远程打印的文字…");
    self.textView.delegate = self;
    [st addArrangedSubview:MakeGlassCard(self.textView, 6)];

    UIButton *b1 = MakeButton(@"远程打印这段文字", RPAccentBlue(), YES);
    [b1 addTarget:self action:@selector(onPrintText) forControlEvents:UIControlEventTouchUpInside];
    [st addArrangedSubview:b1];

    UIButton *b2 = MakeButton(@"选择文件远程打印（PDF / 图片 / Word）", RPDeepBlueInk(), NO);
    [b2 addTarget:self action:@selector(onPickFile) forControlEvents:UIControlEventTouchUpInside];
    [st addArrangedSubview:b2];

    UIButton *b3 = MakeButton(@"在浏览器打开网页版", RPGreenInk(), NO);
    [b3 addTarget:self action:@selector(onOpenWeb) forControlEvents:UIControlEventTouchUpInside];
    [st addArrangedSubview:b3];

    // ── 状态行 ──
    self.spin = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.spin.color = RPAccentBlue();
    self.statusLabel = MakeLabel(@"", 13, RPCaptionInk(), NO);
    UIStackView *statusRow = [[UIStackView alloc] initWithArrangedSubviews:@[self.spin, self.statusLabel]];
    statusRow.axis = UILayoutConstraintAxisHorizontal;
    statusRow.alignment = UIStackViewAlignmentCenter;
    statusRow.spacing = 8;
    [self.spin setContentHuggingPriority:751 forAxis:UILayoutConstraintAxisHorizontal];
    [st addArrangedSubview:statusRow];

    // ── 打印队列按钮（看进度 / 取消） ──
    self.queueButton = [[RPGlassButton alloc] initWithTitle:@"打印队列（看进度 / 取消）" tint:RPDeepBlueInk() filled:NO fontSize:15];
    [self.queueButton addTarget:self action:@selector(onOpenQueue) forControlEvents:UIControlEventTouchUpInside];
    [self.queueButton.heightAnchor constraintEqualToConstant:48].active = YES;
    [st addArrangedSubview:self.queueButton];

    UIButton *crashBtn = [[RPGlassButton alloc] initWithTitle:@"查看上次崩溃记录" tint:RPCaptionInk() filled:NO fontSize:13];
    [crashBtn addTarget:self action:@selector(onShowCrash) forControlEvents:UIControlEventTouchUpInside];
    [crashBtn.heightAnchor constraintEqualToConstant:42].active = YES;
    [st addArrangedSubview:crashBtn];

    // 把当前地址和打印选项同步给分享扩展（钉钉里分享「远程打印」时用）
    [self syncShareSettings];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    RPRunEntranceAnimation(self);
}

- (NSString *)optColor { return self.colorSeg.selectedSegmentIndex == 1 ? @"bw" : @"color"; }
- (NSString *)optSides { return self.sidesSeg.selectedSegmentIndex == 1 ? @"two" : @"one"; }
- (NSInteger)optCopies { return (NSInteger)self.copiesStep.value; }

- (void)saveOptions {
    NSUserDefaults *ud = [NSUserDefaults standardUserDefaults];
    [ud setInteger:self.colorSeg.selectedSegmentIndex forKey:@"opt_color"];
    [ud setInteger:self.sidesSeg.selectedSegmentIndex forKey:@"opt_sides"];
    [ud setInteger:(NSInteger)self.copiesStep.value forKey:@"opt_copies"];
    [self syncShareSettings];
}

- (void)syncShareSettings {
    NSString *srv = [[NSUserDefaults standardUserDefaults] stringForKey:@"server_url"];
    if (srv.length == 0 && self.serverField.text.length > 0) {
        srv = [self.serverField.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    }
    RPWriteShareSettings(srv, self.colorSeg.selectedSegmentIndex, self.sidesSeg.selectedSegmentIndex, (NSInteger)self.copiesStep.value);
}

- (void)onCopiesChanged {
    self.copiesLabel.text = [NSString stringWithFormat:@"份数 %d", (int)self.copiesStep.value];
    [UIView animateWithDuration:0.22 delay:0 usingSpringWithDamping:0.5 initialSpringVelocity:0.8 options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState animations:^{
        self.copiesLabel.transform = CGAffineTransformMakeScale(1.14, 1.14);
    } completion:^(BOOL finished) {
        [UIView animateWithDuration:0.28 delay:0 usingSpringWithDamping:0.65 initialSpringVelocity:0.4 options:UIViewAnimationOptionAllowUserInteraction animations:^{
            self.copiesLabel.transform = CGAffineTransformIdentity;
        } completion:nil];
    }];
    [self saveOptions];
}

- (void)textViewDidChange:(UITextView *)textView { UpdatePlaceholder(textView); }

- (NSString *)currentServer {
    NSString *s = [self.serverField.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    while ([s hasSuffix:@"/"]) s = [s substringToIndex:s.length - 1];
    if (s.length == 0) return nil;
    if (![s hasPrefix:@"http://"] && ![s hasPrefix:@"https://"]) s = [@"http://" stringByAppendingString:s];
    self.server = s;
    [[NSUserDefaults standardUserDefaults] setObject:s forKey:@"server_url"];
    [self syncShareSettings];
    return s;
}

- (void)textFieldDidEndEditing:(UITextField *)textField { [self currentServer]; }
- (BOOL)textFieldShouldReturn:(UITextField *)textField { [textField resignFirstResponder]; return YES; }

- (void)setStatus:(NSString *)text error:(BOOL)err {
    BOOL changed = ![self.statusLabel.text isEqualToString:text];
    self.statusLabel.text = text;
    self.statusLabel.textColor = err ? [UIColor systemRedColor] : RPCaptionInk();
    if (changed) {
        self.statusLabel.alpha = 0.0;
        [UIView animateWithDuration:0.25 animations:^{
            self.statusLabel.alpha = 1.0;
        }];
    }
}

- (void)onPing {
    [self.view endEditing:YES];
    NSString *base = [self currentServer];
    if (!base) { ShowAlert(self, @"没填地址", @"先把家里电脑的地址填上。"); return; }
    [self setStatus:@"正在测试连接…" error:NO];
    [self.spin startAnimating];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[base stringByAppendingString:@"/ping"]]
                                                       cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                   timeoutInterval:8];
    [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self.spin stopAnimating];
            if (err || data.length == 0) {
                [self setStatus:[NSString stringWithFormat:@"连不上：%@", err.localizedDescription ?: @"无回应"] error:YES];
                return;
            }
            NSString *txt = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
            if ([txt containsString:@"\"ok\":true"] || [txt containsString:@"\"ok\": true"]) {
                [self setStatus:[NSString stringWithFormat:@"连接成功！返回：%@", txt] error:NO];
            } else {
                [self setStatus:[NSString stringWithFormat:@"有回应但不太对：%@", txt] error:YES];
            }
        });
    }] resume];
}

- (void)onPrintText {
    [self.view endEditing:YES];
    [self stopWatchingJob];
    NSString *text = [self.textView.text stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (text.length == 0) { ShowAlert(self, @"没有文字", @"先在上面输入要打印的内容。"); return; }
    NSString *base = [self currentServer];
    if (!base) { ShowAlert(self, @"没填地址", @"先把家里电脑的地址填上。"); return; }

    [self setStatus:@"正在发送给家里电脑…" error:NO];
    [self.spin startAnimating];

    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:[base stringByAppendingString:@"/print_text"]]
                                                       cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                   timeoutInterval:180];
    req.HTTPMethod = @"POST";
    [req setValue:@"application/json; charset=utf-8" forHTTPHeaderField:@"Content-Type"];
    NSDictionary *payload = @{@"text": text, @"color": [self optColor], @"sides": [self optSides], @"copies": @([self optCopies])};
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:payload options:0 error:nil];

    [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self handleResultData:data error:err];
        });
    }] resume];
}

- (void)onPickFile {
    [self.view endEditing:YES];
    if (![self currentServer]) { ShowAlert(self, @"没填地址", @"先把家里电脑的地址填上。"); return; }
    NSMutableArray<UTType *> *types = [NSMutableArray arrayWithObjects:UTTypePDF, UTTypeImage, nil];
    UTType *doc = [UTType typeWithIdentifier:@"com.microsoft.word.doc"];
    if (doc) [types addObject:doc];
    UTType *docx = [UTType typeWithIdentifier:@"org.openxmlformats.wordprocessingml.document"];
    if (docx) [types addObject:docx];
    UTType *rtf = [UTType typeWithIdentifier:@"public.rtf"];
    if (rtf) [types addObject:rtf];
    UIDocumentPickerViewController *p = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:types];
    p.delegate = self;
    p.allowsMultipleSelection = NO;
    [self presentViewController:p animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSURL *url = urls.firstObject;
    if (!url) return;
    [self printIncomingFileURL:url];
}

// 收到文件（从文件选择器挑的，或从钉钉/微信等 App「分享 → 远程打印」「用其他应用打开」进来的）
// 读取放到后台线程，界面不卡；读完直接上传打印，不用先保存到本地
- (void)printIncomingFileURL:(NSURL *)url {
    if (!url) return;
    NSString *name = url.lastPathComponent.length ? url.lastPathComponent : @"文件";
    [self.view layoutIfNeeded];
    [self setStatus:[NSString stringWithFormat:@"正在读取「%@」…", name] error:NO];
    [self.spin startAnimating];
    __weak RemotePrintViewController *weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        BOOL scoped = [url startAccessingSecurityScopedResource];
        NSData *data = [NSData dataWithContentsOfURL:url];
        if (scoped) [url stopAccessingSecurityScopedResource];
        dispatch_async(dispatch_get_main_queue(), ^{
            RemotePrintViewController *ss = weakSelf;
            if (!ss) return;
            if (data.length == 0) {
                [ss.spin stopAnimating];
                [ss setStatus:@"读不到这个文件" error:YES];
                ShowAlert(ss, @"读不到文件", @"这个文件读不出来，换一个试试。");
                return;
            }
            [ss uploadData:data filename:name];
        });
    });
}

- (void)uploadData:(NSData *)data filename:(NSString *)filename {
    [self stopWatchingJob];
    NSString *base = [self currentServer];
    if (!base) { ShowAlert(self, @"没填地址", @"先把家里电脑的地址填上。"); return; }
    NSString *color = [self optColor];
    NSString *sides = [self optSides];
    NSInteger copies = [self optCopies];

    [self setStatus:[NSString stringWithFormat:@"正在上传「%@」…", filename] error:NO];
    [self.spin startAnimating];

    // 拼 multipart 和发请求都放后台，大文件也不会卡住界面/转圈动效
    __weak RemotePrintViewController *weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *boundary = @"----RemotePrintBoundary7d3f9a";
        NSMutableData *body = [NSMutableData dataWithCapacity:data.length + 512];
        NSString *head = [NSString stringWithFormat:@"--%@\r\nContent-Disposition: form-data; name=\"file\"; filename=\"%@\"\r\nContent-Type: application/octet-stream\r\n\r\n", boundary, filename];
        [body appendData:[head dataUsingEncoding:NSUTF8StringEncoding]];
        [body appendData:data];
        [body appendData:[[NSString stringWithFormat:@"\r\n--%@--\r\n", boundary] dataUsingEncoding:NSUTF8StringEncoding]];

        NSString *qs = [NSString stringWithFormat:@"?color=%@&sides=%@&copies=%d", color, sides, (int)copies];
        NSString *urlStr = [NSString stringWithFormat:@"%@/print_file%@", base, qs];
        NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlStr]
                                                           cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                       timeoutInterval:300];
        req.HTTPMethod = @"POST";
        [req setValue:[NSString stringWithFormat:@"multipart/form-data; boundary=%@", boundary] forHTTPHeaderField:@"Content-Type"];
        req.HTTPBody = body;

        [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *resp, NSError *err) {
            dispatch_async(dispatch_get_main_queue(), ^{
                RemotePrintViewController *ss = weakSelf;
                if (ss) [ss handleResultData:d error:err];
            });
        }] resume];
    });
}

- (void)handleResultData:(NSData *)data error:(NSError *)err {
    [self.spin stopAnimating];
    if (err) { [self setStatus:[NSString stringWithFormat:@"发送失败：%@", err.localizedDescription] error:YES]; return; }
    NSString *txt = [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
    NSDictionary *obj = nil;
    if (data.length) {
        id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
        if ([parsed isKindOfClass:[NSDictionary class]]) obj = parsed;
    }
    BOOL ok;
    if (obj) {
        ok = [obj[@"ok"] boolValue];
    } else {
        ok = txt.length && ![txt containsString:@"\"ok\": false"] && ![txt containsString:@"\"ok\":false"];
    }
    if (!ok) {
        NSString *msg = ([obj[@"msg"] isKindOfClass:[NSString class]] ? obj[@"msg"] : nil) ?: txt ?: @"";
        if (msg.length == 0) msg = @"发送失败";
        [self setStatus:msg error:YES];
        ShowAlert(self, @"没发出去", msg);
        return;
    }
    NSString *msg = obj[@"msg"] ?: txt ?: @"已发送";
    // 服务端 v2.1 是「秒回执」：先返回 job_id，真正的进度靠轮询 /jobs（排队 → 准备 → 打印 → 完成 / 失败 / 取消）
    NSString *jobID = [obj[@"job_id"] isKindOfClass:[NSString class]] ? obj[@"job_id"] : nil;
    if (jobID.length > 0) {
        self.pollBase = [self currentServer] ?: @"";
        [self startWatchingJob:jobID firstMessage:msg];
        return;
    }
    [self setStatus:msg error:NO];
    if ([obj[@"need_back"] boolValue]) {
        NSString *token = obj[@"token"] ?: @"";
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"正面已打印"
                                                                   message:@"把打出来的纸翻面放回纸盒，再点「继续打印背面」。不翻面就直接点取消。"
                                                            preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        __weak RemotePrintViewController *weakSelf = self;
        [ac addAction:[UIAlertAction actionWithTitle:@"继续打印背面" style:UIAlertActionStyleDefault handler:^(UIAlertAction *a) {
            [weakSelf printBackWithToken:token];
        }]];
        [self presentViewController:ac animated:YES completion:nil];
        return;
    }
    ShowAlert(self, @"已发送打印", msg);
}

- (void)printBackWithToken:(NSString *)token {
    if (token.length == 0) { ShowAlert(self, @"无法继续", @"没拿到双面打印的凭证，请重新打印。"); return; }
    NSString *base = [self currentServer];
    if (!base) return;
    NSString *enc = [token stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLQueryAllowedCharacterSet]];
    NSString *urlStr = [NSString stringWithFormat:@"%@/print_continue?token=%@", base, enc];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlStr]
                                                       cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                   timeoutInterval:180];
    req.HTTPMethod = @"POST";
    [self setStatus:@"正在打印背面…" error:NO];
    [self.spin startAnimating];
    [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *d, NSURLResponse *resp, NSError *err) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self handleResultData:d error:err];
        });
    }] resume];
}

- (void)onOpenWeb {
    NSString *base = [self currentServer];
    if (!base) return;
    [[UIApplication sharedApplication] openURL:[NSURL URLWithString:base] options:@{} completionHandler:nil];
}

- (void)stopWatchingJob {
    [self.jobTimer invalidate];
    self.jobTimer = nil;
    self.watchingJobID = nil;
    self.jobPollFails = 0;
}

- (void)startWatchingJob:(NSString *)jobID firstMessage:(NSString *)msg {
    [self stopWatchingJob];
    self.watchingJobID = jobID;
    self.jobPollFails = 0;
    [self setStatus:(msg.length ? msg : @"已收到，正在排队…") error:NO];
    [self.spin startAnimating];
    self.jobTimer = [NSTimer scheduledTimerWithTimeInterval:1.2 target:self selector:@selector(pollCurrentJob) userInfo:nil repeats:YES];
    [self pollCurrentJob];
}

- (void)pollCurrentJob {
    NSString *jobID = self.watchingJobID;
    NSString *base = self.pollBase;
    if (jobID.length == 0 || base.length == 0) { [self stopWatchingJob]; return; }
    NSString *enc = [jobID stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLQueryAllowedCharacterSet]];
    NSString *urlStr = [NSString stringWithFormat:@"%@/jobs?id=%@", base, enc];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlStr]
                                                       cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                   timeoutInterval:10];
    __weak RemotePrintViewController *weakSelf = self;
    [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        dispatch_async(dispatch_get_main_queue(), ^{
            RemotePrintViewController *ss = weakSelf;
            if (!ss) return;
            if (![jobID isEqualToString:ss.watchingJobID ?: @""]) return;   // 已经换了新任务
            if (err || data.length == 0) {
                ss.jobPollFails += 1;
                if (ss.jobPollFails >= 8) {
                    [ss stopWatchingJob];
                    [ss.spin stopAnimating];
                    [ss setStatus:@"看不到打印进度，去「打印队列」里确认一下结果" error:YES];
                }
                return;
            }
            ss.jobPollFails = 0;
            id parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            NSDictionary *job = nil;
            if ([parsed isKindOfClass:[NSDictionary class]] && [parsed[@"job"] isKindOfClass:[NSDictionary class]]) job = parsed[@"job"];
            if (!job) return;
            NSString *state = [job[@"state"] isKindOfClass:[NSString class]] ? job[@"state"] : @"";
            NSString *detail = [job[@"detail"] isKindOfClass:[NSString class]] ? job[@"detail"] : @"";
            if ([state isEqualToString:@"queued"]) {
                NSInteger pos = [job[@"pos"] isKindOfClass:[NSNumber class]] ? [job[@"pos"] integerValue] : 0;
                [ss setStatus:(pos > 0 ? [NSString stringWithFormat:@"排队中…前面还有 %d 个", (int)pos] : @"排队中…马上开始") error:NO];
            } else if ([state isEqualToString:@"rendering"]) {
                [ss setStatus:(detail.length ? detail : @"正在准备文件…") error:NO];
            } else if ([state isEqualToString:@"printing"]) {
                [ss setStatus:(detail.length ? detail : @"正在打印…") error:NO];
            } else if ([state isEqualToString:@"done"]) {
                [ss stopWatchingJob];
                [ss.spin stopAnimating];
                [ss setStatus:(detail.length ? detail : @"已发送打印") error:NO];
            } else if ([state isEqualToString:@"error"]) {
                [ss stopWatchingJob];
                [ss.spin stopAnimating];
                NSString *m = detail.length ? detail : @"打印失败了";
                [ss setStatus:m error:YES];
                ShowAlert(ss, @"打印失败", m);
            } else if ([state isEqualToString:@"cancelled"]) {
                [ss stopWatchingJob];
                [ss.spin stopAnimating];
                [ss setStatus:@"已取消" error:NO];
            }
        });
    }] resume];
}

- (void)onOpenQueue {
    [self.view endEditing:YES];
    NSString *base = [self currentServer];
    if (!base) { ShowAlert(self, @"没填地址", @"先把家里电脑的地址填上。"); return; }
    RPQueueViewController *q = [[RPQueueViewController alloc] init];
    q.serverBase = base;
    [self.navigationController pushViewController:q animated:YES];
}

- (void)onShowCrash {
    NSString *log = RPLastCrashLog();
    if (!log) { ShowAlert(self, @"没有崩溃记录", @"上次没有崩过，或者已经清空了。"); return; }
    RPShowCrashLog(self, log);
}

@end

#pragma mark - AppDelegate

static void RPStyleNavigation(UINavigationController *nav) {
    UIColor *titleColor = [UIColor colorWithRed:0.07 green:0.10 blue:0.20 alpha:1.0];
    NSDictionary *attrs = @{
        NSForegroundColorAttributeName: titleColor,
        NSFontAttributeName: [UIFont systemFontOfSize:17 weight:UIFontWeightBold],
    };
    UINavigationBarAppearance *trans = [[UINavigationBarAppearance alloc] init];
    [trans configureWithTransparentBackground];
    trans.titleTextAttributes = attrs;

    nav.navigationBar.standardAppearance = trans;
    nav.navigationBar.scrollEdgeAppearance = trans;
    nav.navigationBar.compactAppearance = trans;
    nav.navigationBar.tintColor = RPAccentBlue();
    nav.navigationBar.translucent = YES;
    nav.view.backgroundColor = [UIColor clearColor];
}

#pragma mark - 悬浮玻璃标签栏（iOS 26 风格：浮在内容上的胶囊）

@interface RPFloatingTabBar : UIView
@property (nonatomic, copy) void (^onSelect)(NSInteger idx);
@property (nonatomic, assign, readonly) NSInteger selectedIndex;
- (void)selectIndex:(NSInteger)idx animated:(BOOL)animated;
@end

@implementation RPFloatingTabBar {
    RPGlassSurface *_surface;
    RPGlassSurface *_pill;
    NSMutableArray<UIImageView *> *_icons;
    NSMutableArray<UILabel *> *_labels;
    NSArray<NSString *> *_titles;
    NSArray<NSString *> *_symbols;
    NSInteger _sel;
    BOOL _animating;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.translatesAutoresizingMaskIntoConstraints = NO;
        self.backgroundColor = [UIColor clearColor];
        self.layer.shadowColor = [UIColor colorWithRed:0.05 green:0.12 blue:0.30 alpha:1.0].CGColor;
        self.layer.shadowOpacity = 0.22;
        self.layer.shadowRadius = 20.0;
        self.layer.shadowOffset = CGSizeMake(0, 10);

        _titles = @[@"本地打印", @"远程打印"];
        _symbols = @[@"printer.fill", @"wifi"];
        _icons = [NSMutableArray array];
        _labels = [NSMutableArray array];

        _surface = [[RPGlassSurface alloc] initWithRadius:33];
        [self addSubview:_surface];

        _pill = [[RPGlassSurface alloc] initWithRadius:27];
        _pill.tintLayer.colors = @[
            (id)[UIColor colorWithWhite:1.0 alpha:0.66].CGColor,
            (id)[UIColor colorWithWhite:1.0 alpha:0.38].CGColor,
        ];
        [self addSubview:_pill];

        for (NSInteger i = 0; i < 2; i++) {
            UIImageView *iv = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:_symbols[i]]];
            iv.contentMode = UIViewContentModeScaleAspectFit;
            iv.userInteractionEnabled = NO;
            [self addSubview:iv];
            [_icons addObject:iv];

            UILabel *l = [[UILabel alloc] init];
            l.text = _titles[i];
            l.font = [UIFont systemFontOfSize:10.5 weight:UIFontWeightSemibold];
            l.textAlignment = NSTextAlignmentCenter;
            l.userInteractionEnabled = NO;
            [self addSubview:l];
            [_labels addObject:l];
        }
        _sel = 0;
        [self applyColorsAnimated:NO];
        [self addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onTap:)]];
    }
    return self;
}

- (NSInteger)selectedIndex { return _sel; }

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.bounds;
    if (b.size.width < 1.0 || b.size.height < 1.0) return;
    CGFloat h = b.size.height;
    _surface.frame = b;
    _surface.cornerRadius = h / 2.0;
    self.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:b cornerRadius:h / 2.0].CGPath;

    CGFloat w = b.size.width / 2.0;
    for (NSInteger i = 0; i < 2; i++) {
        CGFloat x = w * i;
        _icons[i].frame = CGRectMake(x + (w - 24.0) / 2.0, 10.0, 24.0, 24.0);
        _labels[i].frame = CGRectMake(x, 36.0, w, 14.0);
    }
    _pill.cornerRadius = (h - 8.0) / 2.0;
    // 胶囊用 transform 平移（不逐帧改 frame、不触发布局），切换时更顺。
    // 注意：动画进行中不要重设 transform，否则滑动动画会被打断、直接跳到终点
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _pill.bounds = CGRectMake(0, 0, w - 8.0, h - 8.0);
    _pill.center = CGPointMake(w / 2.0, h / 2.0);
    if (![_pill.layer animationForKey:@"transform"]) {
        _pill.transform = CGAffineTransformMakeTranslation(w * (CGFloat)_sel, 0);
    }
    [CATransaction commit];
}

- (void)applyColorsAnimated:(BOOL)animated {
    UIColor *selColor = RPAccentBlue();
    UIColor *idleColor = [UIColor colorWithRed:0.20 green:0.25 blue:0.38 alpha:0.92];
    for (NSInteger i = 0; i < 2; i++) {
        BOOL sel = (i == _sel);
        _icons[i].tintColor = sel ? selColor : idleColor;
        _labels[i].textColor = sel ? selColor : idleColor;
        CGAffineTransform tf = sel ? CGAffineTransformMakeScale(1.12, 1.12) : CGAffineTransformIdentity;
        if (animated) {
            [UIView animateWithDuration:0.35 delay:0 usingSpringWithDamping:0.7 initialSpringVelocity:0.4
                                options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                             animations:^{
                _icons[i].transform = tf;
            } completion:nil];
        } else {
            _icons[i].transform = tf;
        }
    }
}

- (void)selectIndex:(NSInteger)idx animated:(BOOL)animated {
    if (idx < 0 || idx > 1) return;
    if (_sel == idx) return;
    _sel = idx;
    [self applyColorsAnimated:YES];
    if (self.bounds.size.width > 1.0) {
        CGFloat w = self.bounds.size.width / 2.0;
        CGAffineTransform tf = CGAffineTransformMakeTranslation(w * (CGFloat)idx, 0);
        if (animated) {
            __weak RPFloatingTabBar *weakSelf = self;
            [UIView animateWithDuration:0.44 delay:0 usingSpringWithDamping:0.80 initialSpringVelocity:0.75
                                options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                             animations:^{
                RPFloatingTabBar *s = weakSelf;
                if (s) s->_pill.transform = tf;
            } completion:nil];
        } else {
            _pill.transform = tf;
        }
    }
}

- (void)onTap:(UITapGestureRecognizer *)g {
    CGFloat w = self.bounds.size.width / 2.0;
    if (w <= 0) return;
    NSInteger idx = (NSInteger)([g locationInView:self].x / w);
    if (idx < 0) idx = 0;
    if (idx > 1) idx = 1;
    if (idx == _sel) return;
    [self selectIndex:idx animated:YES];
    UIImpactFeedbackGenerator *hb = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [hb impactOccurred];
    if (self.onSelect) self.onSelect(idx);
}

@end

#pragma mark - 根控制器（两个页面 + 悬浮玻璃标签栏）

@interface RPRootViewController : UIViewController
@property (nonatomic, strong) UINavigationController *nav;
@property (nonatomic, strong) LocalPrintViewController *localVC;
@property (nonatomic, strong) RemotePrintViewController *remoteVC;
@property (nonatomic, strong) RPFloatingTabBar *tabBar;
@property (nonatomic, assign) NSInteger currentIndex;
@end

@implementation RPRootViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithRed:0.86 green:0.92 blue:1.0 alpha:1.0];
    RPInstallBackground(self);

    // 只保留一个导航栈，两个页面靠「切换栈里的 root」来切：
    // 以前用 hidden / transform 叠两个导航栈，很容易出现「标签动画动了、内容却没切」的错位，单栈没这个问题
    self.localVC = [[LocalPrintViewController alloc] init];
    self.remoteVC = [[RemotePrintViewController alloc] init];
    self.nav = [[UINavigationController alloc] initWithRootViewController:self.localVC];
    RPStyleNavigation(self.nav);
    self.currentIndex = 0;

    [self addChildViewController:self.nav];
    self.nav.view.translatesAutoresizingMaskIntoConstraints = NO;
    self.nav.view.backgroundColor = [UIColor clearColor];
    [self.view addSubview:self.nav.view];
    [NSLayoutConstraint activateConstraints:@[
        [self.nav.view.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [self.nav.view.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.nav.view.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.nav.view.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
    ]];
    [self.nav didMoveToParentViewController:self];

    self.tabBar = [[RPFloatingTabBar alloc] initWithFrame:CGRectZero];
    [self.view addSubview:self.tabBar];
    [NSLayoutConstraint activateConstraints:@[
        [self.tabBar.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [self.tabBar.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-12],
        [self.tabBar.widthAnchor constraintEqualToConstant:248],
        [self.tabBar.heightAnchor constraintEqualToConstant:66],
    ]];
    __weak RPRootViewController *weakSelf = self;
    self.tabBar.onSelect = ^(NSInteger idx) {
        [weakSelf switchToIndex:idx];
    };
}

- (void)switchToIndex:(NSInteger)idx {
    if (idx < 0 || idx > 1) return;
    UIViewController *target = (idx == 0) ? self.localVC : self.remoteVC;
    BOOL changed = (idx != self.currentIndex);
    self.currentIndex = idx;

    // 不在目标页（比如还停在「打印队列」子页面）才换 root；已经在了就不动，避免打断当前操作
    if (self.nav.topViewController != target) {
        [self.nav setViewControllers:@[target] animated:NO];
    }
    if (changed) {
        // 只做一次很轻的淡入：不用 hidden 叠层、也不动 transform，稳且不卡
        [self.nav.view.layer removeAllAnimations];
        self.nav.view.alpha = 0.0;
        [UIView animateWithDuration:0.22 delay:0
                            options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                         animations:^{
            self.nav.view.alpha = 1.0;
        } completion:nil];
    }
}

// 被别的 App「用其他应用打开」调起：切到远程打印页并直接打印这个文件
- (void)openIncomingFileURL:(NSURL *)url {
    if (!url.isFileURL) return;
    if (self.currentIndex != 1 || self.nav.topViewController != self.remoteVC) {
        self.currentIndex = 1;
        [self.tabBar selectIndex:1 animated:NO];
        [self.nav setViewControllers:@[self.remoteVC] animated:NO];
        [self.nav.view.layer removeAllAnimations];
        self.nav.view.alpha = 1.0;
    }
    [self.remoteVC printIncomingFileURL:url];
}

@end

@interface AppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@property (nonatomic, copy) NSString *lastIncomingKey;
@property (nonatomic, assign) CFAbsoluteTime lastIncomingTime;
@end

@implementation AppDelegate

// 同一份文件冷启动时可能被「launchOptions + openURL」各通知一次，这里去重，避免同一份文件打印两遍
- (void)handleIncomingURL:(NSURL *)url {
    if (![url isKindOfClass:[NSURL class]] || !url.isFileURL) return;
    NSString *key = url.path ?: @"";
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (key.length > 0 && [key isEqualToString:self.lastIncomingKey] && (now - self.lastIncomingTime) < 4.0) return;
    self.lastIncomingKey = key;
    self.lastIncomingTime = now;
    UIViewController *rvc = self.window.rootViewController;
    if ([rvc isKindOfClass:[RPRootViewController class]]) [(RPRootViewController *)rvc openIncomingFileURL:url];
}

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    RPSetupCrashLogging();
    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    if (@available(iOS 13.0, *)) {
        self.window.overrideUserInterfaceStyle = UIUserInterfaceStyleLight;
    }

    RPRootViewController *root = [[RPRootViewController alloc] init];
    self.window.rootViewController = root;
    [self.window makeKeyAndVisible];

    // 通过「用其他应用打开 / 分享」冷启动：稍等一下界面出来再直接打印（与 openURL 回调去重）
    NSURL *launchURL = launchOptions[UIApplicationLaunchOptionsURLKey];
    if ([launchURL isKindOfClass:[NSURL class]] && launchURL.isFileURL) {
        __weak AppDelegate *weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [weakSelf handleIncomingURL:launchURL];
        });
    }

    // 上次闪退过 → 这次启动后自动把崩溃记录弹出来
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        NSString *log = RPLastCrashLog();
        if (log) RPShowCrashLog(root, log);
    });
    return YES;
}

// 别的 App「用其他应用打开」或分享到本 App（iOS 15 走这里）
- (BOOL)application:(UIApplication *)application openURL:(NSURL *)url options:(NSDictionary<UIApplicationOpenURLOptionsKey, id> *)options {
    if ([url isKindOfClass:[NSURL class]] && url.isFileURL) {
        [self handleIncomingURL:url];
        return YES;
    }
    return NO;
}

@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([AppDelegate class]));
    }
}