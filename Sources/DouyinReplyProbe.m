// DouyinReplyProbe 1.0.0
// 抖音 AI 回复建议插件（overlay 界面扫描方案，不依赖抖音私有类）
// - 私聊：AWEIMConversationViewController / AWEIMInputTextBarView 为标准 UIKit，
//   扫描可见 UITextField/UITextView 即可定位输入框。
// - 评论：输入层可能为 Lynx 渲染；找不到标准输入框时不显示入口，留待真机验证。
// - 机器人图标三击开关建议、长按进设置；点击候选只填入输入框，不自动发送。
// - 模型服务默认智谱，用户在设置页填自己的 API Key（只存本地 NSUserDefaults）。

#import <UIKit/UIKit.h>
#import <Foundation/Foundation.h>
#import <math.h>

static NSString *const DRPVersion = @"1.0.0";
static NSString *const DRPKeyBaseURL = @"DRPBaseURL";
static NSString *const DRPKeyModel = @"DRPModel";
static NSString *const DRPKeyAPIKey = @"DRPAPIKey";
static NSString *const DRPKeyStyle = @"DRPStyleIndex";
static NSString *const DRPKeyTone = @"DRPTone";
static NSString *const DRPDefaultBaseURL = @"https://open.bigmodel.cn/api/paas/v4";
static NSString *const DRPDefaultModel = @"glm-4.7-flash";

typedef NS_ENUM(NSInteger, DRPScene) {
    DRPSceneNone = 0,
    DRPScenePrivateChat,
    DRPSceneComment,
};

#pragma mark - 设置存取

static NSString *DRPSettingString(NSString *key, NSString *fallback) {
    NSString *value = [[NSUserDefaults standardUserDefaults] stringForKey:key];
    value = [value stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return value.length > 0 ? value : fallback;
}

static NSArray<NSDictionary<NSString *, NSString *> *> *DRPStyles(void) {
    return @[
        @{@"name": @"全能嘴替", @"hint": @"自然得体、贴合语境，像真人随手回的"},
        @{@"name": @"简短直接", @"hint": @"短句直给，不绕弯子，每条不超过20字"},
        @{@"name": @"高情商", @"hint": @"体贴周到、给足面子，不冷场"},
        @{@"name": @"幽默轻松", @"hint": @"带点梗和俏皮，但不油腻"},
        @{@"name": @"温柔暖心", @"hint": @"语气温柔、带关心和安慰"},
        @{@"name": @"犀利反击", @"hint": @"有理有据地回怼，不带脏字"},
    ];
}

static NSInteger DRPStyleIndex(void) {
    NSInteger index = [[NSUserDefaults standardUserDefaults] integerForKey:DRPKeyStyle];
    NSInteger count = (NSInteger)DRPStyles().count;
    if (index < 0 || index >= count) index = 0;
    return index;
}

#pragma mark - 机器人动态图标（复用微信版 18 帧绘制，Telegram 机器人风格）
// Frame params: head scaleX, face shiftX, tilt degrees, eye open (1/0),
// mouth (0 teeth, 1 small o, 2 grin, 3 smile, 4 flat line), antenna ball scale, bob Y.
static UIImage *DRPRobotIconFrame(NSInteger frame) {
    static const CGFloat params[][7] = {
        {1.00,  0,  0, 1, 0, 1.00, 0},
        {1.00,  0,  0, 1, 0, 1.00, 0},
        {0.94, -3, -3, 1, 1, 1.00, 0},
        {0.92, -4, -4, 1, 1, 1.05, 0},
        {0.94,  3,  3, 1, 2, 1.00, 0},
        {0.92,  4,  4, 1, 2, 1.05, 0},
        {1.00,  0,  0, 1, 3, 1.00, 0},
        {0.94, -3, -3, 1, 3, 1.00, 0},
        {1.00,  0,  0, 1, 3, 1.00, 0},
        {1.00,  0,  0, 0, 2, 1.18, -1},
        {1.00,  0,  0, 1, 0, 0.88, 1},
        {1.00,  0,  0, 1, 0, 1.00, 0},
        {1.00,  0,  0, 1, 4, 1.00, 0},
        {0.95,  2,  2, 1, 1, 1.00, 0},
        {1.00,  0,  0, 1, 2, 1.10, -1},
        {1.00,  0,  0, 0, 3, 1.00, 0},
        {1.00,  0,  0, 1, 0, 1.00, 0},
        {1.00,  0,  0, 1, 0, 1.00, 0},
    };
    const CGFloat *par = params[frame % (NSInteger)(sizeof(params) / sizeof(params[0]))];
    UIGraphicsImageRendererFormat *format = [UIGraphicsImageRendererFormat preferredFormat];
    format.opaque = NO;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(100, 100) format:format];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *rendererContext) {
        CGContextRef ctx = rendererContext.CGContext;
        CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
        void (^fillGradient)(CGRect, NSArray<UIColor *> *) = ^(CGRect rect, NSArray<UIColor *> *colors) {
            NSMutableArray *cgColors = [NSMutableArray array];
            for (UIColor *color in colors) [cgColors addObject:(id)color.CGColor];
            CGGradientRef gradient = CGGradientCreateWithColors(space, (__bridge CFArrayRef)cgColors, NULL);
            CGContextDrawLinearGradient(ctx, gradient,
                CGPointMake(CGRectGetMidX(rect), CGRectGetMinY(rect)),
                CGPointMake(CGRectGetMidX(rect), CGRectGetMaxY(rect)), 0);
            CGGradientRelease(gradient);
        };
        UIColor *(^rgb)(CGFloat, CGFloat, CGFloat) = ^UIColor *(CGFloat r, CGFloat g, CGFloat b) {
            return [UIColor colorWithRed:r / 255 green:g / 255 blue:b / 255 alpha:1];
        };

        // Head turn (scaleX + shift + tilt) and bob.
        CGContextTranslateCTM(ctx, 50, 55);
        CGContextRotateCTM(ctx, par[2] * M_PI / 180);
        CGContextScaleCTM(ctx, par[0], 1);
        CGContextTranslateCTM(ctx, -50 + par[1], -55 + par[6]);

        // Red side ears (far ear grows when turning, like the 3D original).
        CGFloat leftEarW = par[1] > 0 ? 11 : 8;
        CGFloat rightEarW = par[1] < 0 ? 11 : 8;
        for (NSArray<NSNumber *> *earInfo in @[@[@(9 - leftEarW), @(leftEarW)], @[@91, @(rightEarW)]]) {
            CGFloat earX = earInfo[0].doubleValue, earW = earInfo[1].doubleValue;
            UIBezierPath *ear = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(earX, 42, earW, 30) cornerRadius:4];
            [rgb(200, 10, 30) setFill];
            [ear fill];
            UIBezierPath *earShine = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(earX + 1.5, 45, 2.5, 24) cornerRadius:1.2];
            [[UIColor colorWithWhite:1 alpha:0.45] setFill];
            [earShine fill];
        }

        // Cyan gradient head.
        CGRect headRect = CGRectMake(9, 22, 82, 74);
        UIBezierPath *head = [UIBezierPath bezierPathWithRoundedRect:headRect cornerRadius:16];
        CGContextSaveGState(ctx);
        [head addClip];
        fillGradient(headRect, @[rgb(205, 245, 240), rgb(120, 215, 215), rgb(18, 145, 168)]);
        [[UIColor colorWithWhite:1 alpha:0.35] setFill];
        [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(18, 24, 64, 20)] fill];
        CGContextRestoreGState(ctx);
        [rgb(10, 105, 125) setStroke];
        head.lineWidth = 2.5;
        [head stroke];

        // Antenna: purple base, orange ball (scales up/down).
        UIBezierPath *base = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(34, 15, 32, 14)];
        [rgb(105, 35, 160) setFill];
        [base fill];
        CGFloat ballR = 10 * par[5];
        CGRect ballRect = CGRectMake(50 - ballR, 11 - ballR, ballR * 2, ballR * 2);
        CGContextSaveGState(ctx);
        [[UIBezierPath bezierPathWithOvalInRect:ballRect] addClip];
        fillGradient(ballRect, @[rgb(255, 205, 40), rgb(255, 120, 0)]);
        [[UIColor colorWithWhite:1 alpha:0.55] setFill];
        [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(50 - ballR * 0.6, 11 - ballR * 0.75, ballR * 0.7, ballR * 0.5)] fill];
        CGContextRestoreGState(ctx);

        // Big ring eyes; blink turns them into cyan discs with a dark line.
        for (NSNumber *eyeX in @[@32, @68]) {
            CGFloat cx = eyeX.doubleValue;
            [rgb(8, 70, 130) setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(cx - 13, 43, 26, 26)] fill];
            [rgb(0, 195, 235) setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(cx - 10.5, 45.5, 21, 21)] fill];
            if (par[3] > 0.5) {
                [UIColor.whiteColor setFill];
                [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(cx - 6.5, 49.5, 13, 13)] fill];
                CGContextSaveGState(ctx);
                [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(cx - 6.5, 49.5, 13, 13)] addClip];
                [[UIColor colorWithWhite:0.75 alpha:0.55] setFill];
                [[UIBezierPath bezierPathWithRect:CGRectMake(cx - 6.5, 58, 13, 5)] fill];
                CGContextRestoreGState(ctx);
            } else {
                [rgb(8, 90, 140) setStroke];
                UIBezierPath *lid = [UIBezierPath bezierPath];
                [lid moveToPoint:CGPointMake(cx - 8, 56)];
                [lid addLineToPoint:CGPointMake(cx + 8, 56)];
                lid.lineWidth = 2.5;
                lid.lineCapStyle = kCGLineCapRound;
                [lid stroke];
            }
        }

        // Red triangle nose.
        UIBezierPath *nose = [UIBezierPath bezierPath];
        [nose moveToPoint:CGPointMake(50, 55)];
        [nose addLineToPoint:CGPointMake(41, 74)];
        [nose addLineToPoint:CGPointMake(59, 74)];
        [nose closePath];
        CGContextSaveGState(ctx);
        [nose addClip];
        fillGradient(CGRectMake(41, 55, 18, 19), @[rgb(255, 70, 80), rgb(200, 5, 35)]);
        CGContextRestoreGState(ctx);
        [rgb(140, 0, 25) setStroke];
        nose.lineWidth = 2;
        nose.lineJoinStyle = kCGLineJoinRound;
        [nose stroke];

        // Mouth variants.
        NSInteger mouthKind = (NSInteger)par[4];
        if (mouthKind == 0 || mouthKind == 2) {
            // Teeth mouth; grin is wider and curved up.
            CGRect mouthRect = mouthKind == 0 ? CGRectMake(30, 80, 40, 11) : CGRectMake(28, 78, 44, 13);
            UIBezierPath *mouth = [UIBezierPath bezierPathWithRoundedRect:mouthRect cornerRadius:mouthRect.size.height / 2];
            [UIColor.whiteColor setFill];
            [mouth fill];
            [rgb(15, 60, 75) setStroke];
            mouth.lineWidth = 2.2;
            [mouth stroke];
            CGContextSaveGState(ctx);
            [mouth addClip];
            [rgb(15, 60, 75) setStroke];
            for (NSNumber *lineX in @[@40, @50, @60]) {
                UIBezierPath *line = [UIBezierPath bezierPath];
                [line moveToPoint:CGPointMake(lineX.doubleValue, CGRectGetMinY(mouthRect))];
                [line addLineToPoint:CGPointMake(lineX.doubleValue, CGRectGetMaxY(mouthRect))];
                line.lineWidth = 1.8;
                [line stroke];
            }
            CGContextRestoreGState(ctx);
        } else if (mouthKind == 1) {
            [UIColor.whiteColor setFill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(45.5, 80, 9, 9)] fill];
            [rgb(15, 60, 75) setStroke];
            UIBezierPath *o = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(45.5, 80, 9, 9)];
            o.lineWidth = 2;
            [o stroke];
        } else if (mouthKind == 3) {
            [rgb(15, 60, 75) setStroke];
            UIBezierPath *smile = [UIBezierPath bezierPath];
            [smile moveToPoint:CGPointMake(38, 82)];
            [smile addQuadCurveToPoint:CGPointMake(62, 82) controlPoint:CGPointMake(50, 92)];
            smile.lineWidth = 2.5;
            smile.lineCapStyle = kCGLineCapRound;
            [smile stroke];
        } else {
            [rgb(15, 60, 75) setStroke];
            UIBezierPath *flat = [UIBezierPath bezierPath];
            [flat moveToPoint:CGPointMake(42, 85)];
            [flat addLineToPoint:CGPointMake(58, 85)];
            flat.lineWidth = 2.5;
            flat.lineCapStyle = kCGLineCapRound;
            [flat stroke];
        }
        CGColorSpaceRelease(space);
    }];
}

static NSArray<UIImage *> *DRPRobotIconFrames(void) {
    static NSArray<UIImage *> *frames;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableArray<UIImage *> *images = [NSMutableArray array];
        for (NSInteger i = 0; i < 18; i++) [images addObject:DRPRobotIconFrame(i)];
        frames = [images copy];
    });
    return frames;
}

#pragma mark - 建议栏（只剩最多 3 条候选 + 换一批，无标题无开关）

@interface DRPReplyBarView : UIView
@property (nonatomic, copy) void (^onSelect)(NSString *text);
@property (nonatomic, copy) void (^onRefresh)(void);
- (void)showReplies:(NSArray<NSString *> *)replies status:(NSString *)status busy:(BOOL)busy;
- (CGFloat)preferredHeightForWidth:(CGFloat)width;
@end

@interface DRPReplyBarView ()
@property (nonatomic, strong) NSArray<UIButton *> *choices;
@property (nonatomic, strong) UIButton *refreshButton;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, copy) NSArray<NSString *> *replies;
@property (nonatomic) BOOL busy;
@end

@implementation DRPReplyBarView

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.backgroundColor = [UIColor colorWithWhite:0.12 alpha:0.92];
        self.layer.cornerRadius = 16;
        self.layer.shadowColor = UIColor.blackColor.CGColor;
        self.layer.shadowOpacity = 0.25;
        self.layer.shadowRadius = 8;
        self.layer.shadowOffset = CGSizeMake(0, 2);
        NSMutableArray<UIButton *> *buttons = [NSMutableArray array];
        for (NSInteger i = 0; i < 3; i++) {
            UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
            button.tag = i;
            button.backgroundColor = [UIColor colorWithWhite:1 alpha:0.10];
            button.layer.cornerRadius = 12;
            button.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
            button.contentEdgeInsets = UIEdgeInsetsMake(8, 12, 8, 12);
            button.titleLabel.font = [UIFont systemFontOfSize:14];
            button.titleLabel.numberOfLines = 2;
            button.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
            [button setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
            [button addTarget:self action:@selector(pick:) forControlEvents:UIControlEventTouchUpInside];
            [self addSubview:button];
            [buttons addObject:button];
        }
        self.choices = [buttons copy];
        self.statusLabel = [UILabel new];
        self.statusLabel.font = [UIFont systemFontOfSize:13];
        self.statusLabel.textColor = [UIColor colorWithWhite:1 alpha:0.75];
        self.statusLabel.numberOfLines = 2;
        [self addSubview:self.statusLabel];
        self.refreshButton = [UIButton buttonWithType:UIButtonTypeSystem];
        [self.refreshButton setTitle:@"换一批" forState:UIControlStateNormal];
        self.refreshButton.titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
        [self.refreshButton setTitleColor:[UIColor colorWithRed:0.10 green:0.85 blue:0.90 alpha:1] forState:UIControlStateNormal];
        self.refreshButton.contentHorizontalAlignment = UIControlContentHorizontalAlignmentRight;
        [self.refreshButton addTarget:self action:@selector(refreshTapped) forControlEvents:UIControlEventTouchUpInside];
        [self addSubview:self.refreshButton];
        [self showReplies:@[] status:@"正在准备…" busy:NO];
    }
    return self;
}

- (void)pick:(UIButton *)button {
    if (button.tag >= 0 && button.tag < (NSInteger)self.replies.count && self.onSelect) {
        self.onSelect(self.replies[(NSUInteger)button.tag]);
    }
}

- (void)refreshTapped {
    if (self.onRefresh) self.onRefresh();
}

- (void)showReplies:(NSArray<NSString *> *)replies status:(NSString *)status busy:(BOOL)busy {
    NSUInteger count = MIN(replies.count, (NSUInteger)3);
    self.replies = count > 0 ? [replies subarrayWithRange:NSMakeRange(0, count)] : @[];
    self.busy = busy;
    self.statusLabel.text = status;
    for (NSUInteger i = 0; i < self.choices.count; i++) {
        UIButton *choice = self.choices[i];
        BOOL available = i < self.replies.count;
        [choice setTitle:available ? self.replies[i] : nil forState:UIControlStateNormal];
        choice.enabled = available && !busy;
        choice.alpha = busy ? 0.55 : 1.0;
    }
    self.refreshButton.enabled = !busy;
    [self.refreshButton setTitle:busy ? @"生成中…" : @"换一批" forState:UIControlStateNormal];
    [self setNeedsLayout];
}

- (CGFloat)preferredHeightForWidth:(CGFloat)width {
    (void)width;
    CGFloat rows = self.replies.count > 0 ? (CGFloat)self.replies.count : 1;
    return 10 + rows * 50 + 36;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat width = self.bounds.size.width;
    CGFloat y = 10;
    if (self.replies.count > 0) {
        self.statusLabel.hidden = YES;
        for (NSUInteger i = 0; i < self.choices.count; i++) {
            UIButton *choice = self.choices[i];
            choice.hidden = i >= self.replies.count;
            choice.frame = CGRectMake(10, y, MAX(0, width - 20), 44);
            if (!choice.hidden) y += 50;
        }
    } else {
        for (UIButton *choice in self.choices) choice.hidden = YES;
        self.statusLabel.hidden = NO;
        self.statusLabel.frame = CGRectMake(14, y, MAX(0, width - 28), 44);
        y += 50;
    }
    self.refreshButton.frame = CGRectMake(MAX(0, width - 110), y, 100, 32);
}

@end

#pragma mark - 设置页

@interface DRPSettingsViewController : UITableViewController
@property (nonatomic, copy) void (^onClose)(void);
@end

@interface DRPSettingsViewController ()
@property (nonatomic, strong) UITextField *baseField;
@property (nonatomic, strong) UITextField *modelField;
@property (nonatomic, strong) UITextField *keyField;
@property (nonatomic, strong) UITextField *toneField;
@end

@implementation DRPSettingsViewController

- (UITextField *)makeFieldWithPlaceholder:(NSString *)placeholder secure:(BOOL)secure {
    UITextField *field = [UITextField new];
    field.placeholder = placeholder;
    field.font = [UIFont systemFontOfSize:14];
    field.textAlignment = NSTextAlignmentRight;
    field.autocorrectionType = UITextAutocorrectionTypeNo;
    field.autocapitalizationType = UITextAutocapitalizationTypeNone;
    field.secureTextEntry = secure;
    field.clearButtonMode = UITextFieldViewModeWhileEditing;
    [field addTarget:self action:@selector(save) forControlEvents:UIControlEventEditingChanged];
    return field;
}

- (instancetype)init {
    if ((self = [super initWithStyle:UITableViewStyleInsetGrouped])) {
        self.title = @"AI 回复设置";
        self.baseField = [self makeFieldWithPlaceholder:DRPDefaultBaseURL secure:NO];
        self.baseField.keyboardType = UIKeyboardTypeURL;
        self.baseField.text = DRPSettingString(DRPKeyBaseURL, DRPDefaultBaseURL);
        self.modelField = [self makeFieldWithPlaceholder:DRPDefaultModel secure:NO];
        self.modelField.text = DRPSettingString(DRPKeyModel, DRPDefaultModel);
        self.keyField = [self makeFieldWithPlaceholder:@"填你的 API Key" secure:YES];
        self.keyField.text = DRPSettingString(DRPKeyAPIKey, @"");
        self.toneField = [self makeFieldWithPlaceholder:@"如：像朋友聊天，少用表情" secure:NO];
        self.toneField.text = DRPSettingString(DRPKeyTone, @"");
        self.navigationItem.rightBarButtonItem =
            [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone
                                                          target:self
                                                          action:@selector(done)];
    }
    return self;
}

- (void)save {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    [defaults setObject:self.baseField.text ?: @"" forKey:DRPKeyBaseURL];
    [defaults setObject:self.modelField.text ?: @"" forKey:DRPKeyModel];
    [defaults setObject:self.keyField.text ?: @"" forKey:DRPKeyAPIKey];
    [defaults setObject:self.toneField.text ?: @"" forKey:DRPKeyTone];
}

- (void)done {
    [self save];
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self save];
    if (self.isBeingDismissed && self.onClose) self.onClose();
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    (void)tableView;
    return 3;
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    (void)tableView;
    if (section == 0) return 3;
    if (section == 1) return (NSInteger)DRPStyles().count;
    return 1;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    (void)tableView;
    if (section == 0) return @"模型服务";
    if (section == 1) return @"回复风格";
    return @"语气偏好";
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    (void)tableView;
    if (section == 0) return [NSString stringWithFormat:@"默认智谱接口，Key 只存本机。抖音 AI 回复 v%@", DRPVersion];
    if (section == 2) return @"三击机器人开关建议，长按机器人进设置。点击候选只填入，不自动发送。";
    return nil;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:@"DRPCell"];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"DRPCell"];
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    for (UIView *subview in [cell.contentView.subviews copy]) [subview removeFromSuperview];
    cell.textLabel.text = nil;
    if (indexPath.section == 1) {
        cell.textLabel.text = DRPStyles()[(NSUInteger)indexPath.row][@"name"];
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;
        if (indexPath.row == DRPStyleIndex()) cell.accessoryType = UITableViewCellAccessoryCheckmark;
        return cell;
    }
    UILabel *label = [UILabel new];
    label.font = [UIFont systemFontOfSize:15];
    UITextField *field = nil;
    if (indexPath.section == 0 && indexPath.row == 0) { label.text = @"服务器地址"; field = self.baseField; }
    else if (indexPath.section == 0 && indexPath.row == 1) { label.text = @"模型 ID"; field = self.modelField; }
    else if (indexPath.section == 0) { label.text = @"API Key"; field = self.keyField; }
    else { label.text = @"语气"; field = self.toneField; }
    label.frame = CGRectMake(16, 0, 92, 44);
    field.frame = CGRectMake(112, 0, MAX(0, cell.contentView.bounds.size.width - 128), 44);
    field.autoresizingMask = UIViewAutoresizingFlexibleWidth;
    [cell.contentView addSubview:label];
    [cell.contentView addSubview:field];
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (indexPath.section != 1) return;
    [NSUserDefaults.standardUserDefaults setInteger:indexPath.row forKey:DRPKeyStyle];
    [tableView reloadData];
}

@end

#pragma mark - 控制器

@interface DRPController : NSObject
+ (instancetype)shared;
- (void)start;
@end

@interface DRPController ()
@property (nonatomic, strong) NSTimer *timer;
@property (nonatomic, strong) UIView *robotView;
@property (nonatomic, strong) UIImageView *robotIcon;
@property (nonatomic, strong) DRPReplyBarView *replyBar;
@property (nonatomic, weak) UIView *inputView;
@property (nonatomic, weak) UIWindow *hostWindow;
@property (nonatomic) DRPScene scene;
@property (nonatomic) BOOL enabled;
@property (nonatomic) BOOL generating;
@property (nonatomic) BOOL settingsOpen;
@property (nonatomic, copy) NSArray<NSString *> *replies;
@property (nonatomic) NSInteger tapCount;
@property (nonatomic) NSTimeInterval lastTapTime;
@property (nonatomic) NSTimeInterval suppressTapUntil;
@property (nonatomic) NSUInteger generationToken;
@property (nonatomic, copy) NSString *lastTargetSignature;
@end

@implementation DRPController

+ (instancetype)shared {
    static DRPController *controller;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ controller = [DRPController new]; });
    return controller;
}

- (void)start {
    if (self.timer) return;
    __weak typeof(self) weakSelf = self;
    self.timer = [NSTimer scheduledTimerWithTimeInterval:0.3 repeats:YES block:^(NSTimer *timer) {
        (void)timer;
        [weakSelf tick];
    }];
    NSLog(@"[DouyinReplyProbe] v%@ loaded", DRPVersion);
}

#pragma mark 视图扫描

- (UIWindow *)keyWindow {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        if (scene.activationState != UISceneActivationStateForegroundActive) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows) {
            if (window.isKeyWindow) return window;
        }
        UIWindow *first = ((UIWindowScene *)scene).windows.firstObject;
        if (first) return first;
    }
    return nil;
}

- (BOOL)isOurView:(UIView *)view {
    UIView *current = view;
    while (current) {
        if (current == self.robotView || current == self.replyBar) return YES;
        current = current.superview;
    }
    return NO;
}

- (BOOL)isVisibleInWindow:(UIView *)view window:(UIWindow *)window frame:(CGRect *)outFrame {
    if (view.hidden || view.alpha < 0.05 || view.bounds.size.width < 1 || view.bounds.size.height < 1) return NO;
    UIView *current = view.superview;
    while (current && current != window) {
        if (current.hidden || current.alpha < 0.05) return NO;
        current = current.superview;
    }
    CGRect frame = [view convertRect:view.bounds toView:window];
    if (CGRectIsEmpty(frame) || CGRectGetMaxY(frame) < 0 || CGRectGetMinY(frame) > window.bounds.size.height) return NO;
    if (outFrame) *outFrame = frame;
    return YES;
}

- (void)collectFrom:(UIView *)view
             window:(UIWindow *)window
             inputs:(NSMutableArray<UIView *> *)inputs
             labels:(NSMutableArray<NSDictionary *> *)labels {
    if ([self isOurView:view]) return;
    CGRect frame = CGRectZero;
    BOOL visible = [self isVisibleInWindow:view window:window frame:&frame];
    if (visible && ([view isKindOfClass:UITextField.class] || [view isKindOfClass:UITextView.class])) {
        [inputs addObject:view];
    }
    if (visible && [view isKindOfClass:UILabel.class]) {
        NSString *text = [(UILabel *)view text];
        if (text.length > 0) [labels addObject:@{@"text": text, @"frame": [NSValue valueWithCGRect:frame]}];
    }
    for (UIView *subview in view.subviews) {
        [self collectFrom:subview window:window inputs:inputs labels:labels];
    }
}

- (NSString *)placeholderOfInput:(UIView *)input {
    if ([input isKindOfClass:UITextField.class]) {
        NSString *placeholder = [(UITextField *)input placeholder];
        if (placeholder.length > 0) return placeholder;
        return [(UITextField *)input attributedPlaceholder].string ?: @"";
    }
    return @"";
}

- (DRPScene)sceneForInput:(UIView *)input
              inputFrame:(CGRect)inputFrame
                  labels:(NSArray<NSDictionary *> *)labels {
    NSMutableString *haystack = [NSMutableString stringWithString:[self placeholderOfInput:input]];
    // 周边文字：输入框上下 170pt 内的可见标签 + 祖先容器内的标签。
    for (NSDictionary *item in labels) {
        CGRect frame = [item[@"frame"] CGRectValue];
        if (fabs(CGRectGetMidY(frame) - CGRectGetMidY(inputFrame)) < 170) {
            [haystack appendFormat:@" %@", item[@"text"]];
        }
    }
    UIView *ancestor = input.superview;
    for (NSInteger depth = 0; ancestor && depth < 3; depth++, ancestor = ancestor.superview) {
        for (UIView *subview in ancestor.subviews) {
            if ([subview isKindOfClass:UILabel.class] && [(UILabel *)subview text].length > 0) {
                [haystack appendFormat:@" %@", [(UILabel *)subview text]];
            }
            if ([subview isKindOfClass:UIButton.class]) {
                NSString *title = [(UIButton *)subview titleForState:UIControlStateNormal];
                if (title.length > 0) [haystack appendFormat:@" %@", title];
            }
        }
    }
    if ([haystack containsString:@"搜索"] && [self placeholderOfInput:input].length > 0 &&
        [[self placeholderOfInput:input] containsString:@"搜索"]) {
        return DRPSceneNone;
    }
    // 评论关键词优先（评论框 placeholder 也常是「说点什么」）。
    if ([haystack containsString:@"评论"] || [haystack containsString:@"回复"]) return DRPSceneComment;
    for (NSString *keyword in @[@"发送消息", @"发消息", @"私信", @"说点什么", @"发送"]) {
        if ([haystack containsString:keyword]) return DRPScenePrivateChat;
    }
    return DRPSceneNone;
}

#pragma mark 上下文

- (NSArray<NSString *> *)contextLinesFromLabels:(NSArray<NSDictionary *> *)labels {
    NSSet<NSString *> *uiWords = [NSSet setWithArray:@[
        @"抖音", @"关注", @"点赞", @"评论", @"分享", @"收藏", @"转发", @"首页", @"朋友",
        @"消息", @"我", @"推荐", @"直播", @"同城", @"搜索", @"发送", @"回复", @"私信",
        @"说点什么", @"发送消息", @"发消息", @"全部评论", @"写评论", @"展开", @"收起",
        @"关注中", @"已关注", @"互相关注", @"粉丝", @"获赞", @"作品", @"喜欢",
    ]];
    NSArray<NSDictionary *> *sorted = [labels sortedArrayUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        CGRect fa = [a[@"frame"] CGRectValue];
        CGRect fb = [b[@"frame"] CGRectValue];
        if (fabs(CGRectGetMinY(fa) - CGRectGetMinY(fb)) > 4) return CGRectGetMinY(fa) < CGRectGetMinY(fb) ? NSOrderedAscending : NSOrderedDescending;
        if (fabs(CGRectGetMinX(fa) - CGRectGetMinX(fb)) > 1) return CGRectGetMinX(fa) < CGRectGetMinX(fb) ? NSOrderedAscending : NSOrderedDescending;
        return NSOrderedSame;
    }];
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (NSDictionary *item in sorted) {
        NSString *text = [item[@"text"] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (text.length < 2 || text.length > 200) continue;
        if ([uiWords containsObject:text]) continue;
        if ([text hasPrefix:@"说点什么"] || [text hasPrefix:@"发送消息"]) continue;
        if ([seen containsObject:text]) continue;
        [seen addObject:text];
        [lines addObject:text];
    }
    if (lines.count > 20) {
        return [lines subarrayWithRange:NSMakeRange(lines.count - 20, 20)];
    }
    return [lines copy];
}

#pragma mark Overlay 布局

- (void)ensureOverlayInWindow:(UIWindow *)window {
    if (!self.robotView) {
        self.robotView = [[UIView alloc] initWithFrame:CGRectMake(0, 0, 52, 52)];
        self.robotView.backgroundColor = [UIColor colorWithWhite:1 alpha:0.92];
        self.robotView.layer.cornerRadius = 26;
        self.robotView.layer.shadowColor = UIColor.blackColor.CGColor;
        self.robotView.layer.shadowOpacity = 0.25;
        self.robotView.layer.shadowRadius = 6;
        self.robotView.layer.shadowOffset = CGSizeMake(0, 2);
        self.robotView.accessibilityLabel = @"AI 回复机器人，三击开关建议，长按进设置";
        self.robotIcon = [[UIImageView alloc] initWithImage:DRPRobotIconFrames().firstObject];
        self.robotIcon.animationImages = DRPRobotIconFrames();
        self.robotIcon.animationDuration = 1.8;
        self.robotIcon.frame = CGRectMake(4, 4, 44, 44);
        self.robotIcon.contentMode = UIViewContentModeScaleAspectFit;
        self.robotIcon.userInteractionEnabled = NO;
        [self.robotView addSubview:self.robotIcon];
        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(robotTapped)];
        [self.robotView addGestureRecognizer:tap];
        UILongPressGestureRecognizer *longPress =
            [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(robotLongPressed:)];
        longPress.minimumPressDuration = 0.5;
        [self.robotView addGestureRecognizer:longPress];
    }
    if (!self.replyBar) {
        self.replyBar = [[DRPReplyBarView alloc] initWithFrame:CGRectZero];
        __weak typeof(self) weakSelf = self;
        self.replyBar.onSelect = ^(NSString *text) { [weakSelf fillInputWithText:text]; };
        self.replyBar.onRefresh = ^{ [weakSelf generate]; };
    }
    if (self.robotView.superview != window) [window addSubview:self.robotView];
    if (self.replyBar.superview != window) [window addSubview:self.replyBar];
    [window bringSubviewToFront:self.replyBar];
    [window bringSubviewToFront:self.robotView];
    if (!self.robotIcon.isAnimating) [self.robotIcon startAnimating];
}

- (void)hideOverlay {
    self.robotView.hidden = YES;
    self.replyBar.hidden = YES;
    [self.robotIcon stopAnimating];
}

- (void)tick {
    if (self.settingsOpen) {
        [self hideOverlay];
        return;
    }
    UIWindow *window = [self keyWindow];
    if (!window) return;
    NSMutableArray<UIView *> *inputs = [NSMutableArray array];
    NSMutableArray<NSDictionary *> *labels = [NSMutableArray array];
    [self collectFrom:window window:window inputs:inputs labels:labels];

    UIView *best = nil;
    CGRect bestFrame = CGRectZero;
    DRPScene bestScene = DRPSceneNone;
    CGFloat bestScore = -1;
    CGFloat windowWidth = window.bounds.size.width;
    CGFloat windowHeight = window.bounds.size.height;
    for (UIView *input in inputs) {
        CGRect frame = CGRectZero;
        if (![self isVisibleInWindow:input window:window frame:&frame]) continue;
        if (frame.size.width < windowWidth * 0.35) continue;
        if (frame.size.height < 26 || frame.size.height > 160) continue;
        if (CGRectGetMinY(frame) < windowHeight * 0.45) continue;
        if ([input isKindOfClass:UITextField.class] && [(UITextField *)input isSecureTextEntry]) continue;
        DRPScene scene = [self sceneForInput:input inputFrame:frame labels:labels];
        if (scene == DRPSceneNone) continue;
        CGFloat score = CGRectGetMinY(frame);
        if ([input isFirstResponder]) score += 10000;
        if ([self placeholderOfInput:input].length > 0) score += 500;
        if (score > bestScore) {
            bestScore = score;
            best = input;
            bestFrame = frame;
            bestScene = scene;
        }
    }

    if (!best) {
        // 找不到标准输入框（评论 Lynx 层等情况）时不显示。
        self.inputView = nil;
        self.scene = DRPSceneNone;
        self.lastTargetSignature = nil;
        [self hideOverlay];
        return;
    }

    BOOL targetChanged = best != self.inputView || bestScene != self.scene;
    self.inputView = best;
    self.scene = bestScene;
    self.hostWindow = window;
    [self ensureOverlayInWindow:window];

    CGFloat barHeight = 0;
    if (self.enabled) {
        CGFloat barWidth = windowWidth - 16;
        barHeight = [self.replyBar preferredHeightForWidth:barWidth];
        self.replyBar.hidden = NO;
        self.replyBar.frame = CGRectMake(8, CGRectGetMinY(bestFrame) - barHeight - 8, barWidth, barHeight);
    } else {
        self.replyBar.hidden = YES;
    }
    self.robotView.hidden = NO;
    CGFloat robotY = CGRectGetMinY(bestFrame) - barHeight - 52 - 14;
    if (robotY < window.safeAreaInsets.top + 4) robotY = window.safeAreaInsets.top + 4;
    self.robotView.frame = CGRectMake(windowWidth - 52 - 12, robotY, 52, 52);

    NSString *signature = [NSString stringWithFormat:@"%p-%ld", best, (long)bestScene];
    if (self.enabled && !self.generating &&
        (targetChanged || ![signature isEqualToString:self.lastTargetSignature])) {
        // 生成中不更新签名，生成结束后的 tick 会为新目标重新生成。
        self.lastTargetSignature = signature;
        [self generate];
    }
}

#pragma mark 手势

- (void)robotTapped {
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    if (now < self.suppressTapUntil) return;
    if (now - self.lastTapTime > 0.8) self.tapCount = 0;
    self.lastTapTime = now;
    self.tapCount += 1;
    if (self.tapCount >= 3) {
        self.tapCount = 0;
        self.enabled = !self.enabled;
        if (self.enabled) {
            self.lastTargetSignature = nil;
            [self tick];
            if (!self.generating) [self generate];
        } else {
            self.replyBar.hidden = YES;
            [self tick];
        }
    }
    // 单击/双击无动作。
}

- (void)robotLongPressed:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    self.tapCount = 0;
    self.suppressTapUntil = NSDate.date.timeIntervalSince1970 + 0.8;
    [self presentSettings];
}

- (UIViewController *)topViewController {
    UIViewController *top = self.hostWindow.rootViewController;
    if (!top) top = [self keyWindow].rootViewController;
    while (top) {
        if (top.presentedViewController) {
            top = top.presentedViewController;
        } else if ([top isKindOfClass:UINavigationController.class]) {
            UIViewController *visible = [(UINavigationController *)top visibleViewController];
            if (!visible || visible == top) break;
            top = visible;
        } else if ([top isKindOfClass:UITabBarController.class]) {
            UIViewController *selected = [(UITabBarController *)top selectedViewController];
            if (!selected || selected == top) break;
            top = selected;
        } else {
            break;
        }
    }
    return top;
}

- (void)presentSettings {
    if (self.settingsOpen) return;
    UIViewController *top = [self topViewController];
    if (!top) return;
    DRPSettingsViewController *settings = [DRPSettingsViewController new];
    __weak typeof(self) weakSelf = self;
    settings.onClose = ^{
        weakSelf.settingsOpen = NO;
        [weakSelf tick];
        if (weakSelf.enabled && !weakSelf.generating) [weakSelf generate];
    };
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:settings];
    nav.modalPresentationStyle = UIModalPresentationFormSheet;
    self.settingsOpen = YES;
    [self hideOverlay];
    [top presentViewController:nav animated:YES completion:nil];
}

#pragma mark 填入输入框（不自动发送）

- (void)fillInputWithText:(NSString *)text {
    UIView *input = self.inputView;
    if (!input || text.length == 0) return;
    if ([input isKindOfClass:UITextField.class]) {
        UITextField *field = (UITextField *)input;
        field.text = text;
        [field sendActionsForControlEvents:UIControlEventEditingChanged];
    } else if ([input isKindOfClass:UITextView.class]) {
        UITextView *textView = (UITextView *)input;
        textView.text = text;
        [NSNotificationCenter.defaultCenter postNotificationName:UITextViewTextDidChangeNotification object:textView];
        if ([textView.delegate respondsToSelector:@selector(textViewDidChange:)]) {
            [textView.delegate textViewDidChange:textView];
        }
    }
    [input becomeFirstResponder];
}

#pragma mark 生成

- (NSArray<NSString *> *)parseCandidates:(NSString *)content {
    NSMutableArray<NSString *> *result = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    void (^add)(NSString *) = ^(NSString *raw) {
        NSString *text = [raw stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        // 只剥行首编号/项目符号（如「1. 」「- 」），不误伤「666」这类正文。
        NSRegularExpression *prefix =
            [NSRegularExpression regularExpressionWithPattern:@"^(?:\\d+\\s*[.、)）:：]|[-•·*])\\s*"
                                                      options:0
                                                        error:nil];
        text = [prefix stringByReplacingMatchesInString:text
                                                options:0
                                                  range:NSMakeRange(0, text.length)
                                           withTemplate:@""];
        NSCharacterSet *strip = [NSCharacterSet characterSetWithCharactersInString:@"\"'“”‘’「」 "];
        text = [text stringByTrimmingCharactersInSet:strip];
        if (text.length < 1 || text.length > 120) return;
        if ([seen containsObject:text]) return;
        [seen addObject:text];
        if (result.count < 3) [result addObject:text];
    };
    // 优先解析 JSON 数组（容忍代码块/前后缀文字）。
    NSRange open = [content rangeOfString:@"["];
    NSRange close = [content rangeOfString:@"]" options:NSBackwardsSearch];
    if (open.location != NSNotFound && close.location != NSNotFound && close.location > open.location) {
        NSString *json = [content substringWithRange:NSMakeRange(open.location, close.location - open.location + 1)];
        id parsed = [NSJSONSerialization JSONObjectWithData:[json dataUsingEncoding:NSUTF8StringEncoding] options:0 error:nil];
        if ([parsed isKindOfClass:NSArray.class]) {
            for (id item in (NSArray *)parsed) {
                if ([item isKindOfClass:NSString.class]) add(item);
            }
        }
    }
    if (result.count == 0) {
        for (NSString *line in [content componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) {
            add(line);
        }
    }
    return [result copy];
}

- (void)finishGeneration:(NSArray<NSString *> *)replies status:(NSString *)status token:(NSUInteger)token {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (token != self.generationToken) return;
        self.generating = NO;
        self.replies = replies ?: @[];
        [self.replyBar showReplies:self.replies status:status busy:NO];
        [self tick];
    });
}

- (void)generate {
    if (!self.enabled || self.generating) return;
    NSString *apiKey = DRPSettingString(DRPKeyAPIKey, @"");
    if (apiKey.length == 0) {
        self.replies = @[];
        [self.replyBar showReplies:@[] status:@"还没填 API Key：长按机器人进设置填写。" busy:NO];
        [self tick];
        return;
    }
    UIWindow *window = self.hostWindow ?: [self keyWindow];
    if (!window) return;
    NSMutableArray<UIView *> *inputs = [NSMutableArray array];
    NSMutableArray<NSDictionary *> *labels = [NSMutableArray array];
    [self collectFrom:window window:window inputs:inputs labels:labels];
    NSArray<NSString *> *context = [self contextLinesFromLabels:labels];

    NSDictionary<NSString *, NSString *> *style = DRPStyles()[(NSUInteger)DRPStyleIndex()];
    NSString *tone = DRPSettingString(DRPKeyTone, @"");
    NSString *sceneText = self.scene == DRPSceneComment ? @"抖音评论区，你要回复其中一条评论" : @"抖音私聊，你要回复对方";
    NSMutableString *prompt = [NSMutableString stringWithFormat:
        @"场景：%@。\n回复风格：%@（%@）。", sceneText, style[@"name"], style[@"hint"]];
    if (tone.length > 0) [prompt appendFormat:@"\n语气偏好：%@", tone];
    [prompt appendString:@"\n屏幕上最近的文字（从上到下，可能混有昵称和无关文字，只挑对话内容理解）：\n"];
    [prompt appendString:context.count > 0 ? [context componentsJoinedByString:@"\n"] : @"（没扫到文字，凭场景给通用回复）"];
    [prompt appendString:@"\n\n请给出3条可以直接发送的回复候选，彼此风格略有区别。"
                          "只输出一个JSON字符串数组，不要解释、不要编号，如：[\"回复一\",\"回复二\",\"回复三\"]"];

    NSString *base = DRPSettingString(DRPKeyBaseURL, DRPDefaultBaseURL);
    while ([base hasSuffix:@"/"]) base = [base substringToIndex:base.length - 1];
    NSString *urlString = [base hasSuffix:@"/chat/completions"] ? base : [base stringByAppendingString:@"/chat/completions"];
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) {
        [self.replyBar showReplies:@[] status:@"服务器地址不对：长按机器人进设置检查。" busy:NO];
        return;
    }
    NSDictionary *body = @{
        @"model": DRPSettingString(DRPKeyModel, DRPDefaultModel),
        @"messages": @[
            @{@"role": @"system", @"content": @"你是一个帮用户想回复的助手，回复要像真人打字，不要AI腔。"},
            @{@"role": @"user", @"content": prompt},
        ],
        @"temperature": @0.8,
    };
    NSData *bodyData = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    if (!bodyData) {
        [self.replyBar showReplies:@[] status:@"请求组装失败，点换一批重试。" busy:NO];
        return;
    }
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.HTTPMethod = @"POST";
    request.timeoutInterval = 30;
    [request setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [request setValue:[NSString stringWithFormat:@"Bearer %@", apiKey] forHTTPHeaderField:@"Authorization"];
    request.HTTPBody = bodyData;

    self.generating = YES;
    NSUInteger token = ++self.generationToken;
    [self.replyBar showReplies:self.replies status:@"正在生成回复…" busy:YES];
    [self tick];

    __weak typeof(self) weakSelf = self;
    NSURLSessionDataTask *task = [NSURLSession.sharedSession dataTaskWithRequest:request
        completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf) return;
            if (error) {
                [strongSelf finishGeneration:@[]
                                      status:[NSString stringWithFormat:@"生成失败：%@。点换一批重试。", error.localizedDescription]
                                       token:token];
                return;
            }
            NSInteger statusCode = [response isKindOfClass:NSHTTPURLResponse.class]
                ? [(NSHTTPURLResponse *)response statusCode] : 0;
            id json = data ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
            NSString *content = nil;
            NSString *serverError = nil;
            if ([json isKindOfClass:NSDictionary.class]) {
                id choices = json[@"choices"];
                if ([choices isKindOfClass:NSArray.class] && [(NSArray *)choices count] > 0) {
                    id first = [(NSArray *)choices firstObject];
                    if ([first isKindOfClass:NSDictionary.class]) {
                        id message = first[@"message"];
                        if ([message isKindOfClass:NSDictionary.class] &&
                            [message[@"content"] isKindOfClass:NSString.class]) {
                            content = message[@"content"];
                        }
                    }
                }
                id errorObject = json[@"error"];
                if ([errorObject isKindOfClass:NSDictionary.class] &&
                    [errorObject[@"message"] isKindOfClass:NSString.class]) {
                    serverError = errorObject[@"message"];
                } else if ([errorObject isKindOfClass:NSString.class]) {
                    serverError = errorObject;
                }
            }
            if (statusCode < 200 || statusCode >= 300 || content.length == 0) {
                NSString *detail = serverError.length > 0 ? serverError
                    : [NSString stringWithFormat:@"HTTP %ld", (long)statusCode];
                [strongSelf finishGeneration:@[]
                                      status:[NSString stringWithFormat:@"生成失败（%@）。检查设置里的地址/模型/Key，点换一批重试。", detail]
                                       token:token];
                return;
            }
            NSArray<NSString *> *candidates = [strongSelf parseCandidates:content];
            if (candidates.count == 0) {
                [strongSelf finishGeneration:@[] status:@"模型没给出可用回复，点换一批重试。" token:token];
                return;
            }
            [strongSelf finishGeneration:candidates status:nil token:token];
        }];
    [task resume];
}

@end

#pragma mark - 加载入口

__attribute__((constructor))
static void DRPLoad(void) {
    dispatch_async(dispatch_get_main_queue(), ^{
        [[DRPController shared] start];
    });
}
