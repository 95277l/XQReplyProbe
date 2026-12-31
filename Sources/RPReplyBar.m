#import "RPReplyBar.h"
@interface RPReplyBar ()
@property(nonatomic,strong) UIButton *compact;
@property(nonatomic,strong) UILabel *title;
@property(nonatomic,strong) NSArray<UIButton *> *choices;
@property(nonatomic,strong) NSArray<UIButton *> *speakButtons;
@property(nonatomic,strong) UIButton *refresh;
@property(nonatomic,strong) UIButton *settings;
@property(nonatomic,strong) UILabel *usage;
@property(nonatomic,strong) UILabel *footerHint;
@property(nonatomic,strong) UIView *stateCard;
@property(nonatomic,strong) UIImageView *stateIcon;
@property(nonatomic,strong) UIActivityIndicatorView *spinner;
@property(nonatomic,strong) UILabel *stateTitle;
@property(nonatomic,strong) UILabel *stateDetail;
@property(nonatomic,strong) UIButton *unlock;
@property(nonatomic,copy) NSArray<NSString *> *replies;
@property(nonatomic) BOOL busy;
@property(nonatomic) BOOL keptAfterRefreshFailure;
@property(nonatomic) BOOL lacksTextComposer;
@end
@implementation RPReplyBar
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self=[super initWithFrame:frame])) {
        self.backgroundColor=UIColor.clearColor;
        self.compact=[UIButton buttonWithType:UIButtonTypeSystem];
        [self.compact setTitle:@"开启 AI 回复建议" forState:UIControlStateNormal]; self.compact.titleLabel.font=[UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
        self.compact.tintColor=UIColor.systemTealColor;
        self.compact.backgroundColor=UIColor.tertiarySystemFillColor;
        self.compact.layer.cornerRadius=12;
        self.compact.contentEdgeInsets=UIEdgeInsetsMake(0,14,0,14);
        self.compact.accessibilityLabel=@"开启 AI 回复建议";
        [self.compact addTarget:self action:@selector(compactTapped) forControlEvents:UIControlEventTouchUpInside];
        [self addSubview:self.compact];
        self.title=[UILabel new]; self.title.text=@"AI 回复建议"; self.title.font=[UIFont boldSystemFontOfSize:14]; self.title.textColor=UIColor.labelColor; [self addSubview:self.title];
        self.toggle=[UISwitch new]; self.toggle.onTintColor=UIColor.systemTealColor; self.toggle.transform=CGAffineTransformMakeScale(0.72,0.72); self.toggle.accessibilityLabel=@"帮我回复，开启自动建议";
        [self.toggle addTarget:self action:@selector(changed) forControlEvents:UIControlEventValueChanged]; [self addSubview:self.toggle];
        NSMutableArray *buttons=[NSMutableArray array];
        for (NSUInteger i=0;i<3;i++) {
            UIButton *b=[UIButton buttonWithType:UIButtonTypeSystem]; b.tag=i;
            b.backgroundColor=UIColor.tertiarySystemGroupedBackgroundColor; b.layer.cornerRadius=12;
            b.contentHorizontalAlignment=UIControlContentHorizontalAlignmentLeft; b.contentEdgeInsets=UIEdgeInsetsMake(8,12,8,12);
            b.titleLabel.font=[UIFont systemFontOfSize:13]; b.titleLabel.numberOfLines=2; b.titleLabel.lineBreakMode=NSLineBreakByTruncatingTail;
            [b setTitleColor:UIColor.labelColor forState:UIControlStateNormal]; [b addTarget:self action:@selector(pick:) forControlEvents:UIControlEventTouchUpInside]; [b addGestureRecognizer:[[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(longChoice:)]]; [self addSubview:b]; [buttons addObject:b];
        } self.choices=buttons;
        NSMutableArray *speakers=[NSMutableArray array];
        for (NSUInteger i=0;i<3;i++) {
            UIButton *sp=[UIButton buttonWithType:UIButtonTypeSystem]; sp.tag=i;
            UIImageSymbolConfiguration *cfg=[UIImageSymbolConfiguration configurationWithPointSize:15 weight:UIImageSymbolWeightMedium];
            [sp setImage:[UIImage systemImageNamed:@"speaker.wave.2.fill" withConfiguration:cfg] forState:UIControlStateNormal];
            sp.tintColor=UIColor.systemTealColor; sp.backgroundColor=UIColor.tertiarySystemFillColor; sp.layer.cornerRadius=12;
            sp.accessibilityLabel=@"朗读这条建议";
            [sp addTarget:self action:@selector(speak:) forControlEvents:UIControlEventTouchUpInside];
            [self addSubview:sp]; [speakers addObject:sp];
        } self.speakButtons=speakers;
        self.footerHint=[UILabel new]; self.footerHint.text=@"点击填入 · 长按可发送"; self.footerHint.font=[UIFont systemFontOfSize:10]; self.footerHint.textColor=UIColor.secondaryLabelColor; [self addSubview:self.footerHint];
        self.usage=[UILabel new]; self.usage.font=[UIFont systemFontOfSize:10]; self.usage.textColor=UIColor.secondaryLabelColor; self.usage.textAlignment=NSTextAlignmentRight; self.usage.lineBreakMode=NSLineBreakByTruncatingTail; [self addSubview:self.usage];
        self.unlock=[self action:@"解锁畅聊" selector:@selector(unlockTapped)]; self.unlock.titleLabel.font=[UIFont systemFontOfSize:11 weight:UIFontWeightSemibold]; self.unlock.tintColor=UIColor.systemBlueColor; self.unlock.accessibilityLabel=@"配置自定义服务以解锁畅聊";
        self.refresh=[self action:@"换一批" selector:@selector(refreshTapped)];
        self.refresh.contentHorizontalAlignment=UIControlContentHorizontalAlignmentRight;
        self.settings=[self iconAction:@"gearshape" label:@"设置" selector:@selector(settingsTapped)];
        self.stateCard=[UIView new];
        self.stateCard.backgroundColor=UIColor.tertiarySystemGroupedBackgroundColor;
        self.stateCard.layer.cornerRadius=12;
        self.stateCard.isAccessibilityElement=YES;
        [self addSubview:self.stateCard];
        self.stateIcon=[[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"bubble.left" withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:17 weight:UIImageSymbolWeightMedium]]];
        self.stateIcon.tintColor=UIColor.systemTealColor;
        self.stateIcon.contentMode=UIViewContentModeCenter;
        [self.stateCard addSubview:self.stateIcon];
        self.spinner=[[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
        self.spinner.color=UIColor.systemTealColor;
        [self.stateCard addSubview:self.spinner];
        self.stateTitle=[UILabel new];
        self.stateTitle.font=[UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
        self.stateTitle.textColor=UIColor.labelColor;
        [self.stateCard addSubview:self.stateTitle];
        self.stateDetail=[UILabel new];
        self.stateDetail.font=[UIFont systemFontOfSize:11];
        self.stateDetail.textColor=UIColor.secondaryLabelColor;
        self.stateDetail.numberOfLines=0;
        [self.stateCard addSubview:self.stateDetail];
        [self showReplies:@[] status:@"收到新消息后自动生成，也可以点换一批。" busy:NO];
    } return self;
}
- (UIButton *)action:(NSString *)title selector:(SEL)sel {
    UIButton *b=[UIButton buttonWithType:UIButtonTypeSystem]; [b setTitle:title forState:UIControlStateNormal]; b.titleLabel.font=[UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
    [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside]; [self addSubview:b]; return b;
}
- (UIButton *)iconAction:(NSString *)symbol label:(NSString *)label selector:(SEL)selector {
    UIButton *button=[self action:nil selector:selector];
    UIImageSymbolConfiguration *configuration=[UIImageSymbolConfiguration configurationWithPointSize:14 weight:UIImageSymbolWeightMedium];
    [button setImage:[UIImage systemImageNamed:symbol withConfiguration:configuration] forState:UIControlStateNormal];
    button.tintColor=UIColor.secondaryLabelColor;
    button.backgroundColor=UIColor.tertiarySystemFillColor;
    button.layer.cornerRadius=9;
    button.accessibilityLabel=label;
    return button;
}
- (void)setUsageText:(NSString *)text { self.usage.text=text; self.usage.accessibilityLabel=text; [self setNeedsLayout]; }
- (void)longChoice:(UILongPressGestureRecognizer *)gesture { if(gesture.state==UIGestureRecognizerStateBegan) { UIButton *b=(UIButton *)gesture.view; if(b.enabled && b.tag<(NSInteger)self.replies.count && self.onSend) self.onSend(self.replies[b.tag]); } }
- (void)compactTapped { if(self.onToggle) self.onToggle(YES); }
- (void)changed { if(self.onToggle) self.onToggle(self.toggle.on); [self setNeedsLayout]; }
- (void)speak:(UIButton *)b { if(b.tag < (NSInteger)self.replies.count && self.onSpeak) self.onSpeak(self.replies[b.tag]); }
- (void)pick:(UIButton *)b { if(b.tag < (NSInteger)self.replies.count && self.onSelect) self.onSelect(self.replies[b.tag]); }
- (void)refreshTapped { if(self.onRefresh) self.onRefresh(); }
- (void)unlockTapped { if(self.onUnlock) self.onUnlock(); }
- (void)settingsTapped { if(self.onSettings) self.onSettings(); }
- (CGFloat)stateCardHeightForWidth:(CGFloat)width {
    CGFloat textWidth=MAX(1,width-70);
    CGFloat detailHeight=ceil([self.stateDetail sizeThatFits:CGSizeMake(textWidth,CGFLOAT_MAX)].height);
    return MAX(62,29+detailHeight+10);
}
- (CGFloat)preferredHeightForWidth:(CGFloat)width {
    // Variant B (v0.8.47): whole reply bar never shows and takes no
    // space, on or off. Generation still runs; candidates stay unseen.
    // Robot icon short-press toggles, long-press opens settings.
    (void)width;
    return 0;
}
- (void)showGenerationFailure:(NSString *)status {
    [self showReplies:@[] status:status busy:NO];
    self.stateTitle.text=@"生成失败";
    self.stateCard.accessibilityLabel=[NSString stringWithFormat:@"生成失败，%@",status ?: @""];
}
- (void)showReplies:(NSArray<NSString *> *)replies status:(NSString *)status busy:(BOOL)busy {
    self.keptAfterRefreshFailure=NO;
    self.replies=[replies subarrayWithRange:NSMakeRange(0,MIN(replies.count,self.choices.count))] ?: @[];
    self.busy=busy;
    self.stateTitle.text=busy ? @"正在生成回复" : @"暂无回复建议";
    self.stateDetail.text=status;
    self.stateCard.accessibilityLabel=[@[self.stateTitle.text,status ?: @""] componentsJoinedByString:@"，"];
    for (NSUInteger index=0; index<self.choices.count; index++) {
        UIButton *choice=self.choices[index];
        BOOL available=index<self.replies.count;
        [choice setTitle:available ? self.replies[index] : nil forState:UIControlStateNormal];
        choice.enabled=available && !busy;
        self.speakButtons[index].enabled=available && !busy;
    }
    self.refresh.enabled=!busy;
    [self.refresh setTitle:busy ? @"生成中…" : @"换一批" forState:UIControlStateNormal];
    [self setNeedsLayout];
}
- (void)showRefreshFailureKeepingReplies:(NSArray<NSString *> *)replies {
    [self showReplies:replies status:nil busy:NO];
    self.keptAfterRefreshFailure=YES;
}
- (void)setHasTextComposer:(BOOL)available {
    if (self.lacksTextComposer==!available) return;
    self.lacksTextComposer=!available;
    [self setNeedsLayout];
}
- (void)layoutSubviews {
    [super layoutSubviews]; CGFloat w=self.bounds.size.width;
    CGFloat compactWidth=MIN(MAX(0,w-16),MAX(156,ceil(self.compact.intrinsicContentSize.width)));
    // Variant A: compact entry, title, switch, gear, footer hint and
    // usage/unlock never show; only candidates + refresh remain.
    // Toggle object stays as the on/off state holder for the robot icon.
    self.compact.hidden=YES;
    self.compact.frame=CGRectMake((w-compactWidth)/2,10,compactWidth,44);
    self.toggle.hidden=self.title.hidden=self.settings.hidden=YES;
    self.refresh.hidden=YES; // Variant B: refresh hidden too
    BOOL showsUsage=NO;
    self.usage.hidden=self.unlock.hidden=YES;
    self.footerHint.hidden=YES;
    self.footerHint.text=self.keptAfterRefreshFailure ? @"换一批失败 · 已保留上批" :
        (self.lacksTextComposer ? @"切回键盘后可填入或发送" : @"点击填入 · 长按可发送");
    self.stateCard.hidden=YES; // Variant B
    self.stateIcon.hidden=self.busy;
    if (self.busy && !self.stateCard.hidden) [self.spinner startAnimating];
    else [self.spinner stopAnimating];
    CGFloat titleWidth=ceil(self.title.intrinsicContentSize.width);
    self.title.frame=CGRectMake(8,0,titleWidth,34);
    self.toggle.center=CGPointMake(CGRectGetMaxX(self.title.frame)+6+CGRectGetWidth(self.toggle.frame)/2,17);
    self.settings.frame=CGRectMake(w-38,2,30,30);
    self.refresh.frame=CGRectMake(w-92,1,84,28);
    for (NSUInteger index=0; index<self.choices.count; index++) {
        UIButton *choice=self.choices[index];
        choice.hidden=YES; // Variant B
        choice.frame=CGRectMake(8,34+index*50,MAX(0,w-68),44);
        self.speakButtons[index].hidden=YES; // Variant B, follows candidates
        self.speakButtons[index].frame=CGRectMake(MAX(8,w-52),34+index*50,44,44);
        choice.accessibilityHint=self.lacksTextComposer ? @"切回键盘后可填入或发送" : @"点击填入输入框，长按可直接发送";
    }
    CGFloat cardHeight=[self stateCardHeightForWidth:w];
    self.stateCard.frame=CGRectMake(8,34,MAX(0,w-16),cardHeight);
    self.stateIcon.frame=CGRectMake(10,19,24,24);
    self.spinner.center=CGPointMake(22,31);
    CGFloat detailWidth=MAX(0,CGRectGetWidth(self.stateCard.bounds)-54);
    self.stateTitle.frame=CGRectMake(42,11,detailWidth,17);
    self.stateDetail.frame=CGRectMake(42,29,detailWidth,cardHeight-39);
    CGFloat footerY=[self preferredHeightForWidth:w]-26;
    self.footerHint.frame=CGRectMake(8,footerY+3,MAX(0,w-(showsUsage ? 166 : 16)),18);
    self.usage.frame=CGRectMake(w-158,footerY+3,82,18);
    self.unlock.frame=CGRectMake(w-72,footerY,68,24);
}
@end
