#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <dlfcn.h>

// GlassBall 0.3.0: floating liquid-glass ball for SpringBoard.
// Physics drag/fling/bounce, edge snap, ripple app launcher, clock face,
// in-tweak settings. Clean-room implementation.
//
// Lessons baked in from earlier builds:
//  - Never add subviews directly to UIVisualEffectView (throws, v0.2.0).
//  - Overlay window must be created with initWithWindowScene: using
//    SpringBoard's foreground scene, with retries + activation observers;
//    a frame-only window never attaches to the display (v0.2.1 invisible).
//  - Startup/UI code is exception-guarded so SpringBoard cannot crash-loop.

#pragma mark - Preferences

static NSString *GBHomePrefsPath(void) {
    return [NSHomeDirectory() stringByAppendingPathComponent:
        @"Library/Preferences/com.glassball.tweak.plist"];
}
static NSString *GBDerivedPrefsPath(void) {
    Dl_info info;
    if (dladdr((void *)GBDerivedPrefsPath, &info) && info.dli_fname) {
        NSString *lib = [[@(info.dli_fname) stringByDeletingLastPathComponent]
            stringByDeletingLastPathComponent];
        lib = [lib stringByDeletingLastPathComponent];
        return [lib stringByAppendingPathComponent:
            @"Preferences/com.glassball.tweak.plist"];
    }
    return @"/var/jb/Library/Preferences/com.glassball.tweak.plist";
}
static NSMutableDictionary *GBLoadPrefs(void) {
    NSMutableDictionary *prefs = [NSMutableDictionary dictionary];
    NSDictionary *derived = [NSDictionary dictionaryWithContentsOfFile:GBDerivedPrefsPath()];
    if ([derived isKindOfClass:[NSDictionary class]]) [prefs addEntriesFromDictionary:derived];
    NSDictionary *home = [NSDictionary dictionaryWithContentsOfFile:GBHomePrefsPath()];
    if ([home isKindOfClass:[NSDictionary class]]) [prefs addEntriesFromDictionary:home];
    return prefs;
}
static void GBSavePrefs(NSDictionary *updates) {
    NSMutableDictionary *prefs = GBLoadPrefs();
    [prefs addEntriesFromDictionary:updates];
    NSString *path = GBHomePrefsPath();
    [[NSFileManager defaultManager] createDirectoryAtPath:path.stringByDeletingLastPathComponent
        withIntermediateDirectories:YES attributes:nil error:nil];
    [prefs writeToFile:path atomically:YES];
}
static NSArray<NSString *> *GBLoadApps(void) {
    NSArray *apps = GBLoadPrefs()[@"apps"];
    if ([apps isKindOfClass:[NSArray class]] && apps.count) return apps;
    return @[@"com.apple.mobilesafari", @"com.apple.camera", @"com.apple.mobileslideshow",
             @"com.apple.Preferences", @"com.apple.Music", @"com.apple.Maps",
             @"com.apple.mobiletimer", @"com.apple.weather"];
}
static BOOL GBPrefsBool(NSString *key, BOOL fallback) {
    NSNumber *v = GBLoadPrefs()[key];
    return [v isKindOfClass:[NSNumber class]] ? v.boolValue : fallback;
}

#pragma mark - Private interfaces

@interface LSApplicationProxy : NSObject
@property (nonatomic, readonly) NSString *bundleIdentifier;
@property (nonatomic, readonly) NSString *localizedName;
@end
@interface LSApplicationWorkspace : NSObject
+ (instancetype)defaultWorkspace;
- (NSArray<LSApplicationProxy *> *)allApplications;
- (BOOL)openApplicationWithBundleID:(NSString *)bundleID;
@end
@interface UIImage (GlassBallPrivate)
+ (UIImage *)_applicationIconImageForBundleIdentifier:(NSString *)bid format:(int)format scale:(CGFloat)scale;
@end

static NSDictionary<NSString *, NSString *> *GBAppNames(void) {
    static NSDictionary *names;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableDictionary *map = [NSMutableDictionary dictionary];
        @try {
            for (LSApplicationProxy *app in [LSApplicationWorkspace defaultWorkspace].allApplications) {
                if (app.bundleIdentifier && app.localizedName)
                    map[app.bundleIdentifier] = app.localizedName;
            }
        } @catch (NSException *e) {}
        names = [map copy];
    });
    return names;
}

#pragma mark - Glass look

// Container view wrapping the visual effect view. Callers add subviews and
// gestures to the container only.
static UIView *GBMakeGlass(CGSize size, CGFloat radius) {
    UIView *container = [[UIView alloc] initWithFrame:CGRectMake(0, 0, size.width, size.height)];
    container.backgroundColor = UIColor.clearColor;
    container.layer.cornerRadius = radius;
    container.layer.cornerCurve = kCACornerCurveContinuous;

    UIVisualEffectView *glass = [[UIVisualEffectView alloc]
        initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemUltraThinMaterial]];
    glass.frame = container.bounds;
    glass.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    glass.layer.cornerRadius = radius;
    glass.layer.cornerCurve = kCACornerCurveContinuous;
    glass.clipsToBounds = YES;
    glass.layer.borderWidth = 1.0;
    glass.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.6].CGColor;
    glass.userInteractionEnabled = NO;

    // Soft blue tint so the glass reads on light and dark wallpapers alike.
    UIView *tint = [[UIView alloc] initWithFrame:container.bounds];
    tint.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    tint.backgroundColor = [UIColor colorWithRed:0.35 green:0.55 blue:1.0 alpha:0.16];
    tint.userInteractionEnabled = NO;
    [glass.contentView addSubview:tint];

    // Specular shine, top-left to center.
    CAGradientLayer *shine = [CAGradientLayer layer];
    shine.colors = @[(id)[UIColor colorWithWhite:1 alpha:0.5].CGColor,
                     (id)[UIColor colorWithWhite:1 alpha:0.04].CGColor,
                     (id)[UIColor colorWithWhite:1 alpha:0.16].CGColor];
    shine.locations = @[@0, @0.45, @1];
    shine.startPoint = CGPointMake(0.15, 0);
    shine.endPoint = CGPointMake(0.7, 0.8);
    shine.frame = container.bounds;
    [glass.contentView.layer addSublayer:shine];

    // Chromatic edge fringes (fake dispersion): cyan / magenta hairlines
    // offset by a point, clipped to the glass silhouette.
    for (int i = 0; i < 2; i++) {
        CAShapeLayer *fringe = [CAShapeLayer layer];
        CGFloat inset = 0.75;
        CGRect r = CGRectInset(container.bounds, inset, inset);
        r.origin.x += (i == 0 ? -1.0 : 1.0);
        fringe.path = [UIBezierPath bezierPathWithRoundedRect:r
            cornerRadius:MAX(radius - inset, 0)].CGPath;
        fringe.fillColor = UIColor.clearColor.CGColor;
        fringe.strokeColor = (i == 0
            ? [UIColor colorWithRed:0.3 green:0.9 blue:1.0 alpha:0.35]
            : [UIColor colorWithRed:1.0 green:0.4 blue:0.85 alpha:0.30]).CGColor;
        fringe.lineWidth = 1.0;
        [glass.contentView.layer addSublayer:fringe];
    }

    [container addSubview:glass];
    return container;
}

static void GBHaptic(UIImpactFeedbackStyle style) {
    @try {
        UIImpactFeedbackGenerator *gen =
            [[UIImpactFeedbackGenerator alloc] initWithStyle:style];
        [gen prepare];
        [gen impactOccurred];
    } @catch (NSException *e) {}
}

#pragma mark - Overlay window

@interface GBWindow : UIWindow @end
@implementation GBWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit = [super hitTest:point withEvent:event];
    // Let touches fall through everywhere except our own controls.
    return (hit == self || hit == self.rootViewController.view) ? nil : hit;
}
@end

@interface GBController : UIViewController <UITableViewDataSource, UITableViewDelegate>
@end

@implementation GBController {
    UIView *_ball;
    UILabel *_clockLabel;
    NSMutableArray<UIView *> *_icons;
    UIView *_backdrop;
    BOOL _expanded;
    CGPoint _velocity;
    CADisplayLink *_link;
    CFTimeInterval _lastTime;
    NSTimer *_idleTimer;
    NSTimer *_clockTimer;
    UIView *_panel;
    UITableView *_table;
    UISwitch *_snapSwitch;
    UISwitch *_dimSwitch;
    NSArray<LSApplicationProxy *> *_allApps;
    NSMutableArray<NSString *> *_selected;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.clearColor;
    _icons = [NSMutableArray array];

    CGFloat d = 68;
    _ball = GBMakeGlass(CGSizeMake(d, d), d / 2);
    CGRect b = self.view.bounds;
    NSDictionary *prefs = GBLoadPrefs();
    CGFloat x = [prefs[@"ballX"] isKindOfClass:[NSNumber class]]
        ? [prefs[@"ballX"] doubleValue] : b.size.width - d - 14;
    CGFloat y = [prefs[@"ballY"] isKindOfClass:[NSNumber class]]
        ? [prefs[@"ballY"] doubleValue] : b.size.height * 0.42;
    x = MAX(6, MIN(b.size.width - d - 6, x));
    y = MAX(50, MIN(b.size.height - d - 40, y));
    _ball.frame = CGRectMake(x, y, d, d);
    _ball.layer.shadowColor = UIColor.blackColor.CGColor;
    _ball.layer.shadowOpacity = 0.32;
    _ball.layer.shadowRadius = 14;
    _ball.layer.shadowOffset = CGSizeMake(0, 7);

    _clockLabel = [[UILabel alloc] initWithFrame:_ball.bounds];
    _clockLabel.textAlignment = NSTextAlignmentCenter;
    _clockLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    _clockLabel.textColor = [UIColor colorWithWhite:1 alpha:0.95];
    _clockLabel.layer.shadowColor = UIColor.blackColor.CGColor;
    _clockLabel.layer.shadowOpacity = 0.35;
    _clockLabel.layer.shadowRadius = 3;
    _clockLabel.layer.shadowOffset = CGSizeMake(0, 1);
    _clockLabel.userInteractionEnabled = NO;
    [_ball addSubview:_clockLabel];
    [self updateClock];

    [self.view addSubview:_ball];
    [_ball addGestureRecognizer:[[UIPanGestureRecognizer alloc]
        initWithTarget:self action:@selector(onPan:)]];
    [_ball addGestureRecognizer:[[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(onTap:)]];
    [_ball addGestureRecognizer:[[UILongPressGestureRecognizer alloc]
        initWithTarget:self action:@selector(onLongPress:)]];

    _clockTimer = [NSTimer scheduledTimerWithTimeInterval:15 target:self
        selector:@selector(updateClock) userInfo:nil repeats:YES];
    [self scheduleIdleDim];
    NSLog(@"[GlassBall] ball installed at %@", NSStringFromCGRect(_ball.frame));
}

- (void)updateClock {
    NSDateFormatter *fmt = [[NSDateFormatter alloc] init];
    fmt.dateFormat = @"HH:mm";
    _clockLabel.text = [fmt stringFromDate:[NSDate date]];
}

#pragma mark - Idle dim / persistence

- (void)scheduleIdleDim {
    [_idleTimer invalidate];
    if (!GBPrefsBool(@"idleDim", YES)) return;
    _idleTimer = [NSTimer scheduledTimerWithTimeInterval:4 target:self
        selector:@selector(idleDim) userInfo:nil repeats:NO];
}
- (void)idleDim {
    if (_expanded || _panel) return;
    [UIView animateWithDuration:0.6 animations:^{ self->_ball.alpha = 0.72; }];
}
- (void)wakeBall {
    [_idleTimer invalidate];
    [UIView animateWithDuration:0.2 animations:^{ self->_ball.alpha = 1.0; }];
}
- (void)savePosition {
    GBSavePrefs(@{@"ballX": @(_ball.frame.origin.x),
                  @"ballY": @(_ball.frame.origin.y)});
}

#pragma mark - Physics

- (void)onPan:(UIPanGestureRecognizer *)g {
    CGPoint t = [g translationInView:self.view];
    if (g.state == UIGestureRecognizerStateBegan) {
        [self collapse];
        [self stopPhysics];
        [self wakeBall];
        GBHaptic(UIImpactFeedbackStyleLight);
        [UIView animateWithDuration:0.2 animations:^{
            self->_ball.transform = CGAffineTransformMakeScale(1.12, 1.12);
        }];
    }
    _ball.center = CGPointMake(_ball.center.x + t.x, _ball.center.y + t.y);
    [g setTranslation:CGPointZero inView:self.view];
    if (g.state == UIGestureRecognizerStateEnded ||
        g.state == UIGestureRecognizerStateCancelled) {
        _velocity = [g velocityInView:self.view];
        [UIView animateWithDuration:0.25 animations:^{
            self->_ball.transform = CGAffineTransformIdentity;
        }];
        [self startPhysics];
    }
}
- (void)startPhysics {
    [self stopPhysics];
    _lastTime = CACurrentMediaTime();
    _link = [CADisplayLink displayLinkWithTarget:self selector:@selector(step:)];
    [_link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}
- (void)stopPhysics { [_link invalidate]; _link = nil; }
- (void)step:(CADisplayLink *)link {
    CFTimeInterval now = CACurrentMediaTime();
    CGFloat dt = MIN(now - _lastTime, 1.0 / 30.0);
    _lastTime = now;
    CGRect b = self.view.bounds;
    CGFloat r = _ball.bounds.size.width / 2;
    CGPoint c = _ball.center;
    c.x += _velocity.x * dt;
    c.y += _velocity.y * dt;
    CGFloat restitution = 0.74;
    if (c.x < r) { c.x = r; [self bounce:&_velocity.x restitution:restitution]; [self squashX]; }
    if (c.x > b.size.width - r) { c.x = b.size.width - r; [self bounce:&_velocity.x restitution:restitution]; [self squashX]; }
    if (c.y < r + 24) { c.y = r + 24; [self bounce:&_velocity.y restitution:restitution]; [self squashY]; }
    if (c.y > b.size.height - r - 24) { c.y = b.size.height - r - 24; [self bounce:&_velocity.y restitution:restitution]; [self squashY]; }
    CGFloat friction = pow(0.14, dt);
    _velocity.x *= friction;
    _velocity.y *= friction;
    _ball.center = c;
    if (hypot(_velocity.x, _velocity.y) < 10) {
        [self stopPhysics];
        [self settle];
    }
}
- (void)bounce:(CGFloat *)component restitution:(CGFloat)restitution {
    if (fabs(*component) > 420) GBHaptic(UIImpactFeedbackStyleMedium);
    *component = -*component * restitution;
}
- (void)settle {
    if (GBPrefsBool(@"snap", YES)) {
        CGRect b = self.view.bounds;
        CGFloat r = _ball.bounds.size.width / 2;
        CGFloat targetX = (_ball.center.x < b.size.width / 2) ? r + 6 : b.size.width - r - 6;
        [UIView animateWithDuration:0.45 delay:0 usingSpringWithDamping:0.72
            initialSpringVelocity:0 options:UIViewAnimationOptionCurveEaseOut
            animations:^{ self->_ball.center = CGPointMake(targetX, self->_ball.center.y); }
            completion:^(BOOL f){ [self savePosition]; }];
    } else {
        [self savePosition];
    }
    [self scheduleIdleDim];
}
- (void)squashX {
    [UIView animateWithDuration:0.09 animations:^{
        self->_ball.transform = CGAffineTransformMakeScale(0.82, 1.13);
    } completion:^(BOOL f){
        [UIView animateWithDuration:0.38 delay:0 usingSpringWithDamping:0.34
            initialSpringVelocity:0 options:0 animations:^{
            self->_ball.transform = CGAffineTransformIdentity;
        } completion:nil];
    }];
}
- (void)squashY {
    [UIView animateWithDuration:0.09 animations:^{
        self->_ball.transform = CGAffineTransformMakeScale(1.13, 0.82);
    } completion:^(BOOL f){
        [UIView animateWithDuration:0.38 delay:0 usingSpringWithDamping:0.34
            initialSpringVelocity:0 options:0 animations:^{
            self->_ball.transform = CGAffineTransformIdentity;
        } completion:nil];
    }];
}

#pragma mark - Expand / collapse

- (void)onTap:(UITapGestureRecognizer *)g {
    [self wakeBall];
    _expanded ? [self collapse] : [self expand];
}
- (void)ripple {
    for (int i = 0; i < 3; i++) {
        UIView *ring = [[UIView alloc] initWithFrame:_ball.frame];
        ring.layer.cornerRadius = ring.bounds.size.width / 2;
        ring.layer.borderWidth = 1.5;
        ring.layer.borderColor = [UIColor colorWithWhite:1 alpha:0.75].CGColor;
        ring.userInteractionEnabled = NO;
        [self.view insertSubview:ring belowSubview:_ball];
        [UIView animateWithDuration:0.95 delay:i * 0.15
            options:UIViewAnimationOptionCurveEaseOut animations:^{
            ring.transform = CGAffineTransformMakeScale(3.8, 3.8);
            ring.alpha = 0;
        } completion:^(BOOL f){ [ring removeFromSuperview]; }];
    }
}
- (void)expand {
    @try {
        _expanded = YES;
        [self stopPhysics];
        [self wakeBall];
        GBHaptic(UIImpactFeedbackStyleLight);
        [self ripple];

        _backdrop = [[UIView alloc] initWithFrame:self.view.bounds];
        _backdrop.backgroundColor = [UIColor colorWithWhite:0 alpha:0.16];
        _backdrop.alpha = 0;
        [_backdrop addGestureRecognizer:[[UITapGestureRecognizer alloc]
            initWithTarget:self action:@selector(onTap:)]];
        [self.view insertSubview:_backdrop belowSubview:_ball];
        [UIView animateWithDuration:0.3 animations:^{ self->_backdrop.alpha = 1; }];

        NSArray<NSString *> *apps = GBLoadApps();
        NSDictionary *names = GBAppNames();
        CGFloat radius = apps.count <= 6 ? 98 : (apps.count <= 8 ? 114 : 130);
        CGRect b = self.view.bounds;
        CGPoint center = _ball.center;
        center.x = MAX(radius + 40, MIN(b.size.width - radius - 40, center.x));
        center.y = MAX(radius + 70, MIN(b.size.height - radius - 60, center.y));
        if (!CGPointEqualToPoint(center, _ball.center)) {
            [UIView animateWithDuration:0.35 animations:^{ self->_ball.center = center; }];
        }

        [apps enumerateObjectsUsingBlock:^(NSString *bid, NSUInteger i, BOOL *stop) {
            CGFloat angle = (2 * M_PI * i / apps.count) - M_PI_2;
            CGPoint target = CGPointMake(center.x + radius * cos(angle),
                                         center.y + radius * sin(angle));
            UIView *wrap = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 66, 84)];
            wrap.center = center;
            wrap.alpha = 0;
            wrap.transform = CGAffineTransformMakeScale(0.2, 0.2);
            wrap.accessibilityIdentifier = bid;

            UIView *tile = GBMakeGlass(CGSizeMake(56, 56), 18);
            tile.frame = CGRectMake(5, 0, 56, 56);
            tile.layer.shadowColor = UIColor.blackColor.CGColor;
            tile.layer.shadowOpacity = 0.28;
            tile.layer.shadowRadius = 10;
            tile.layer.shadowOffset = CGSizeMake(0, 5);
            tile.userInteractionEnabled = NO;
            UIImageView *iv = [[UIImageView alloc]
                initWithFrame:CGRectInset(tile.bounds, 7, 7)];
            iv.image = [UIImage _applicationIconImageForBundleIdentifier:bid
                format:2 scale:UIScreen.mainScreen.scale];
            iv.layer.cornerRadius = 10;
            iv.clipsToBounds = YES;
            iv.userInteractionEnabled = NO;
            [tile addSubview:iv];
            [wrap addSubview:tile];

            UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(0, 60, 66, 18)];
            label.text = names[bid] ?: bid.lastPathComponent;
            label.font = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium];
            label.textColor = UIColor.whiteColor;
            label.textAlignment = NSTextAlignmentCenter;
            label.layer.shadowColor = UIColor.blackColor.CGColor;
            label.layer.shadowOpacity = 0.6;
            label.layer.shadowRadius = 3;
            label.layer.shadowOffset = CGSizeMake(0, 1);
            label.userInteractionEnabled = NO;
            [wrap addSubview:label];

            [wrap addGestureRecognizer:[[UITapGestureRecognizer alloc]
                initWithTarget:self action:@selector(onIcon:)]];
            [self.view addSubview:wrap];
            [self->_icons addObject:wrap];
            [UIView animateWithDuration:0.58 delay:i * 0.045
                usingSpringWithDamping:0.62 initialSpringVelocity:0.8
                options:UIViewAnimationOptionCurveEaseOut animations:^{
                wrap.center = target;
                wrap.alpha = 1;
                wrap.transform = CGAffineTransformIdentity;
            } completion:nil];
        }];
    } @catch (NSException *e) {
        NSLog(@"[GlassBall] expand failed: %@", e);
        _expanded = NO;
    }
}
- (void)collapse {
    if (!_expanded) return;
    _expanded = NO;
    CGPoint center = _ball.center;
    UIView *backdrop = _backdrop;
    _backdrop = nil;
    [UIView animateWithDuration:0.3 animations:^{ backdrop.alpha = 0; }
        completion:^(BOOL f){ [backdrop removeFromSuperview]; }];
    for (UIView *icon in _icons) {
        [UIView animateWithDuration:0.32 animations:^{
            icon.center = center;
            icon.alpha = 0;
            icon.transform = CGAffineTransformMakeScale(0.2, 0.2);
        } completion:^(BOOL f){ [icon removeFromSuperview]; }];
    }
    [_icons removeAllObjects];
    [self scheduleIdleDim];
}
- (void)onIcon:(UITapGestureRecognizer *)g {
    NSString *bid = g.view.accessibilityIdentifier;
    GBHaptic(UIImpactFeedbackStyleMedium);
    [self collapse];
    @try {
        [[LSApplicationWorkspace defaultWorkspace] openApplicationWithBundleID:bid];
    } @catch (NSException *e) {
        NSLog(@"[GlassBall] open %@ failed: %@", bid, e);
    }
}

#pragma mark - Settings (long press)

- (void)onLongPress:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan || _panel) return;
    @try {
        [self collapse];
        [self wakeBall];
        GBHaptic(UIImpactFeedbackStyleMedium);
        _selected = [GBLoadApps() mutableCopy];
        NSArray<LSApplicationProxy *> *all =
            [LSApplicationWorkspace defaultWorkspace].allApplications;
        _allApps = [all sortedArrayUsingComparator:
            ^NSComparisonResult(LSApplicationProxy *a, LSApplicationProxy *b) {
                BOOL aSel = [self->_selected containsObject:a.bundleIdentifier];
                BOOL bSel = [self->_selected containsObject:b.bundleIdentifier];
                if (aSel != bSel) return aSel ? NSOrderedAscending : NSOrderedDescending;
                return [a.localizedName ?: a.bundleIdentifier
                    compare:b.localizedName ?: b.bundleIdentifier];
            }];

        CGRect b = self.view.bounds;
        CGRect panelFrame = CGRectInset(b, 24, 84);
        _panel = GBMakeGlass(panelFrame.size, 28);
        _panel.frame = panelFrame;
        _panel.layer.shadowColor = UIColor.blackColor.CGColor;
        _panel.layer.shadowOpacity = 0.35;
        _panel.layer.shadowRadius = 24;
        _panel.layer.shadowOffset = CGSizeMake(0, 12);
        CGFloat w = panelFrame.size.width;

        UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(20, 16, w - 110, 28)];
        title.text = @"GlassBall 设置";
        title.font = [UIFont boldSystemFontOfSize:19];
        title.textColor = UIColor.labelColor;
        [_panel addSubview:title];

        UILabel *sub = [[UILabel alloc] initWithFrame:CGRectMake(20, 44, w - 40, 20)];
        sub.text = [NSString stringWithFormat:@"已选 %lu 个应用（最多 12 个），点球展开",
            (unsigned long)_selected.count];
        sub.font = [UIFont systemFontOfSize:12];
        sub.textColor = UIColor.secondaryLabelColor;
        sub.tag = 1001;
        [_panel addSubview:sub];

        UIButton *done = [UIButton buttonWithType:UIButtonTypeSystem];
        done.frame = CGRectMake(w - 76, 12, 56, 34);
        [done setTitle:@"完成" forState:UIControlStateNormal];
        done.titleLabel.font = [UIFont boldSystemFontOfSize:16];
        [done addTarget:self action:@selector(closePanel)
            forControlEvents:UIControlEventTouchUpInside];
        [_panel addSubview:done];

        _snapSwitch = [self addToggleRow:@"松手后贴边吸附" y:72
            on:GBPrefsBool(@"snap", YES) width:w];
        _dimSwitch = [self addToggleRow:@"空闲时半透明" y:112
            on:GBPrefsBool(@"idleDim", YES) width:w];

        _table = [[UITableView alloc] initWithFrame:
            CGRectMake(0, 152, w, panelFrame.size.height - 152)
            style:UITableViewStylePlain];
        _table.backgroundColor = UIColor.clearColor;
        _table.separatorColor = [UIColor colorWithWhite:0.5 alpha:0.25];
        _table.dataSource = self;
        _table.delegate = self;
        [_panel addSubview:_table];

        _panel.alpha = 0;
        _panel.transform = CGAffineTransformMakeScale(0.88, 0.88);
        [self.view addSubview:_panel];
        [UIView animateWithDuration:0.42 delay:0 usingSpringWithDamping:0.8
            initialSpringVelocity:0 options:0 animations:^{
            self->_panel.alpha = 1;
            self->_panel.transform = CGAffineTransformIdentity;
        } completion:nil];
    } @catch (NSException *e) {
        NSLog(@"[GlassBall] settings failed: %@", e);
        [_panel removeFromSuperview];
        _panel = nil;
    }
}
- (UISwitch *)addToggleRow:(NSString *)text y:(CGFloat)y on:(BOOL)on width:(CGFloat)w {
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectMake(20, y + 4, w - 110, 24)];
    label.text = text;
    label.font = [UIFont systemFontOfSize:15];
    label.textColor = UIColor.labelColor;
    [_panel addSubview:label];
    UISwitch *sw = [[UISwitch alloc] initWithFrame:CGRectMake(w - 71, y, 51, 31)];
    sw.on = on;
    [_panel addSubview:sw];
    return sw;
}
- (void)closePanel {
    GBSavePrefs(@{@"apps": _selected ?: @[],
                  @"snap": @(_snapSwitch.on),
                  @"idleDim": @(_dimSwitch.on)});
    UIView *panel = _panel;
    _panel = nil;
    [UIView animateWithDuration:0.25 animations:^{ panel.alpha = 0; }
        completion:^(BOOL f){ [panel removeFromSuperview]; }];
    if (!_dimSwitch.on) [self wakeBall];
    [self scheduleIdleDim];
}
- (NSInteger)tableView:(UITableView *)t numberOfRowsInSection:(NSInteger)s {
    return _allApps.count;
}
- (UITableViewCell *)tableView:(UITableView *)t cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *cell = [t dequeueReusableCellWithIdentifier:@"c"] ?:
        [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle
            reuseIdentifier:@"c"];
    LSApplicationProxy *app = _allApps[ip.row];
    cell.backgroundColor = UIColor.clearColor;
    cell.textLabel.text = app.localizedName ?: app.bundleIdentifier;
    cell.detailTextLabel.text = app.bundleIdentifier;
    cell.imageView.image = [UIImage _applicationIconImageForBundleIdentifier:
        app.bundleIdentifier format:1 scale:UIScreen.mainScreen.scale];
    cell.accessoryType = [_selected containsObject:app.bundleIdentifier]
        ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;
    return cell;
}
- (void)tableView:(UITableView *)t didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [t deselectRowAtIndexPath:ip animated:YES];
    NSString *bid = _allApps[ip.row].bundleIdentifier;
    if ([_selected containsObject:bid]) [_selected removeObject:bid];
    else if (_selected.count < 12) [_selected addObject:bid];
    else GBHaptic(UIImpactFeedbackStyleHeavy);
    UILabel *sub = [_panel viewWithTag:1001];
    sub.text = [NSString stringWithFormat:@"已选 %lu 个应用（最多 12 个），点球展开",
        (unsigned long)_selected.count];
    [t reloadRowsAtIndexPaths:@[ip] withRowAnimation:UITableViewRowAnimationNone];
}
@end

#pragma mark - Window installation

static GBWindow *gWindow;
static NSInteger gRetries;
static BOOL gObserving;

static UIWindowScene *GBForegroundScene(void) {
    UIApplication *app = UIApplication.sharedApplication;
    UIWindowScene *fallback = nil;
    for (UIScene *scene in app.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *ws = (UIWindowScene *)scene;
        if (ws.activationState == UISceneActivationStateForegroundActive) return ws;
        if (!fallback && ws.activationState != UISceneActivationStateUnattached)
            fallback = ws;
    }
    if (!fallback) {
        for (UIWindow *window in app.windows) {
            if (window.windowScene) return window.windowScene;
        }
    }
    return fallback;
}

static void GBShow(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (gWindow) {
            gWindow.hidden = NO;
            return;
        }
        @try {
            UIWindowScene *scene = GBForegroundScene();
            if (!scene && gRetries < 40) {
                // SpringBoard may not have connected its scene yet.
                gRetries++;
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                    (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    GBShow();
                });
                return;
            }
            gWindow = scene
                ? [[GBWindow alloc] initWithWindowScene:scene]
                : [[GBWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
            gWindow.frame = UIScreen.mainScreen.bounds;
            gWindow.windowLevel = UIWindowLevelAlert + 100;
            gWindow.backgroundColor = UIColor.clearColor;
            gWindow.opaque = NO;
            gWindow.rootViewController = [GBController new];
            gWindow.hidden = NO;
            gRetries = 0;
            NSLog(@"[GlassBall] overlay installed scene=%@ level=%.0f",
                  scene, gWindow.windowLevel);
        } @catch (NSException *e) {
            NSLog(@"[GlassBall] disabled after exception: %@", e);
            gWindow.hidden = YES;
            gWindow = nil;
        }
    });
}

// Target/selector observers with a retained observer object. Block-based
// observers whose token is not retained crashed SpringBoard in 0.3.0
// (CFRelease on a bad pointer while disposing the observer).
@interface GBObserver : NSObject
@end
@implementation GBObserver
- (void)gbDidBecomeActive:(NSNotification *)n { GBShow(); }
- (void)gbSceneDidActivate:(NSNotification *)n { GBShow(); }
@end

static GBObserver *gObserver;
static void GBInstallObservers(void) {
    if (gObserving) return;
    gObserving = YES;
    gObserver = [GBObserver new];
    NSNotificationCenter *nc = NSNotificationCenter.defaultCenter;
    [nc addObserver:gObserver selector:@selector(gbDidBecomeActive:)
        name:UIApplicationDidBecomeActiveNotification object:nil];
    [nc addObserver:gObserver selector:@selector(gbSceneDidActivate:)
        name:UISceneDidActivateNotification object:nil];
}

%hook SpringBoard
- (void)applicationDidFinishLaunching:(id)application {
    %orig;
    GBInstallObservers();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
        dispatch_get_main_queue(), ^{ GBShow(); });
}
%end

%ctor {
    dispatch_async(dispatch_get_main_queue(), ^{
        GBInstallObservers();
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
            dispatch_get_main_queue(), ^{ GBShow(); });
    });
}
