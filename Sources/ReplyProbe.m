#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <os/log.h>
#import <Security/Security.h>
#import <AVFoundation/AVFoundation.h>
#import <CommonCrypto/CommonDigest.h>
#import "RPJevClient.h"
#import "RPFeatures.h"
#import "RPMedia.h"
#import "RPVoice.h"
#import "RPReplyBar.h"

static NSString *const RPVersion = @"0.8.50";
static NSString *RPCustomGenerationBase(void) {
    NSString *base=[NSUserDefaults.standardUserDefaults stringForKey:@"rp.baseURL"];
    return base ?: @"";
}
static id RPValue(id object, NSString *key) {
    @try { return [object valueForKey:key]; } @catch (__unused NSException *e) { return nil; }
}
static BOOL RPChat(UIViewController *vc) {
    for (Class c = vc.class; c; c = class_getSuperclass(c)) {
        NSString *n = NSStringFromClass(c);
        if ([n isEqualToString:@"BaseMsgContentViewController"] ||
            [n isEqualToString:@"NewChatViewController"] ||
            [n isEqualToString:@"ChatRoomViewController"]) return YES;
    }
    return NO;
}
static BOOL RPVisible(UIViewController *vc) {
    if (!vc.isViewLoaded || !vc.view.window) return NO;
    UIView *view = vc.view;
    UIWindow *window = view.window;
    for (UIView *v = view; v; v = v.superview)
        if (v.hidden || v.alpha < 0.01) return NO;
    CGRect rect = [view convertRect:view.bounds toView:window];
    CGRect intersection = CGRectIntersection(rect, window.bounds);
    return !CGRectIsNull(intersection) && intersection.size.width > 1 && intersection.size.height > 1;
}
static BOOL RPEmpty(UIViewController *vc) {
    return [NSStringFromClass(vc.class) containsString:@"SplitViewEmpty"];
}
static UIViewController *RPTop(UIViewController *vc) {
    if (vc.presentedViewController && !vc.presentedViewController.isBeingDismissed)
        return RPTop(vc.presentedViewController);
    if ([vc isKindOfClass:UINavigationController.class])
        return RPTop(((UINavigationController *)vc).visibleViewController);
    if ([vc isKindOfClass:UITabBarController.class])
        return RPTop(((UITabBarController *)vc).selectedViewController);
    if (RPChat(vc)) return vc;
    // Split containers can retain a visible empty secondary branch on iPhone.
    for (UIViewController *child in vc.childViewControllers.reverseObjectEnumerator) {
        if (!RPVisible(child)) continue;
        UIViewController *candidate = RPTop(child);
        if (candidate && !RPEmpty(candidate)) return candidate;
    }
    return vc;
}
// Invoke only verified no-argument Objective-C object getters.
static id RPObjectGetter(id object, NSString *name) {
    if (!object) return nil;
    SEL selector = NSSelectorFromString(name);
    @try {
        if (![object respondsToSelector:selector]) return nil;
        NSMethodSignature *sig = [object methodSignatureForSelector:selector];
        if (sig.numberOfArguments != 2 || strcmp(sig.methodReturnType, @encode(id)) != 0) return nil;
        NSInvocation *call = [NSInvocation invocationWithMethodSignature:sig];
        call.target = object; call.selector = selector;
        [call invoke];
        __unsafe_unretained id result = nil;
        [call getReturnValue:&result];
        return result;
    } @catch (__unused NSException *e) { return nil; }
}
static NSString *RPString(id object, NSString *key) {
    id value = RPValue(object, key);
    return [value isKindOfClass:NSString.class] ? value : nil;
}
static NSString *RPContactID(id contact) {
    NSMutableSet *values = [NSMutableSet set];
    for (NSString *field in @[@"m_nsUsrName", @"m_nsUserName", @"m_nsChatName"]) {
        NSString *value = RPString(contact, field);
        if (value.length) [values addObject:value];
    }
    return values.count == 1 ? values.anyObject : nil;
}
static NSString *RPSession(UIViewController *vc) {
    // The chat controller's own contact getter is preferred over speculative ivars.
    NSMutableSet *contacts = [NSMutableSet set];
    for (NSString *getter in @[@"GetContact", @"getContact"]) {
        NSString *identifier = RPContactID(RPObjectGetter(vc, getter));
        if (identifier.length) [contacts addObject:identifier];
    }
    if (contacts.count) return contacts.count == 1 ? contacts.anyObject : nil;
    NSMutableSet *values = [NSMutableSet set];
    for (NSString *key in @[@"m_contact", @"m_chatRoomContact", @"m_contactWrap", @"m_chatContact", @"m_oContact"]) {
        id contact = RPValue(vc, key);
        for (NSString *field in @[@"m_nsUsrName", @"m_nsUserName", @"m_nsChatName"]) {
            id value = RPValue(contact, field);
            if ([value isKindOfClass:NSString.class] && [value length]) [values addObject:value];
        }
    }
    for (NSString *key in @[@"m_nsUsrName", @"m_nsUserName", @"m_chatName", @"m_nsChatName", @"m_sessionId"]) {
        id value = RPValue(vc, key);
        if ([value isKindOfClass:NSString.class] && [value length]) [values addObject:value];
    }
    // Conflicting values must be diagnosed, never guessed from another visible message.
    return values.count == 1 ? values.anyObject : nil;
}
static BOOL RPEditor(UIView *view, UIView *root) {
    if (![view isKindOfClass:UITextView.class]) return NO;
    UITextView *text = (UITextView *)view;
    if (!text.editable || !text.userInteractionEnabled || text.secureTextEntry) return NO;
    for (UIView *v = view; v; v = v.superview) {
        if (v.hidden || v.alpha < 0.01) return NO;
        if (v == root) return YES;
    }
    return NO;
}
static NSArray<UITextView *> *RPEditors(UIView *root) {
    NSMutableArray *result = [NSMutableArray array];
    if (!root) return result;
    NSMutableArray *queue = [NSMutableArray arrayWithObject:root];
    NSUInteger visited = 0;
    while (queue.count && visited++ < 6000) {
        UIView *view = queue.lastObject;
        [queue removeLastObject];
        if (RPEditor(view, root)) [result addObject:view];
        [queue addObjectsFromArray:view.subviews];
    }
    return result;
}

// Read only messages already held by this chat page. No database access or message hooks.
static NSDictionary *RPSnapshot(UIViewController *chat, BOOL allowAutoVoice) {
    if (!chat) return @{@"messages":@[], @"summary":@"未找到聊天页面"};
    NSString *session=RPSession(chat);
    BOOL autoVoice=session.length && [NSUserDefaults.standardUserDefaults boolForKey:[@"rp.autoVoice." stringByAppendingString:session]];
    NSMutableArray<NSDictionary *> *voiceCandidates=[NSMutableArray array];
    NSMutableArray *queue = [NSMutableArray arrayWithObject:@{@"object":chat, @"depth":@0}];
    NSHashTable *seen = [NSHashTable hashTableWithOptions:NSPointerFunctionsObjectPointerPersonality];
    NSMutableDictionary<NSString *, NSDictionary *> *records = [NSMutableDictionary dictionary];
    NSMutableArray *wraps = [NSMutableArray array];
    NSMapTable *voiceTranscripts = [NSMapTable mapTableWithKeyOptions:NSPointerFunctionsObjectPointerPersonality valueOptions:NSPointerFunctionsStrongMemory];
    NSMutableDictionary<NSString *, NSMutableSet<NSString *> *> *voiceTexts=[NSMutableDictionary dictionary];
    NSMutableSet *voiceOwners=[NSMutableSet set];
    NSMutableSet *sources = [NSMutableSet set];
    NSUInteger visited = 0;
    while (queue.count && visited++ < 1800) {
        NSDictionary *entry = queue.firstObject; [queue removeObjectAtIndex:0];
        id object = entry[@"object"]; NSUInteger depth = [entry[@"depth"] unsignedIntegerValue];
        if ([seen containsObject:object]) continue;
        [seen addObject:object];
        if ([NSStringFromClass([object class]) containsString:@"MessageWrap"]) {
            [wraps addObject:@{@"object":object,@"order":@(visited)}];
            continue;
        }
        if (depth >= 12) continue;
        NSMutableArray *children = [NSMutableArray array];
        if ([object isKindOfClass:NSArray.class]) {
            NSArray *array = object;
            NSUInteger start = array.count > 250 ? array.count - 250 : 0;
            for (NSUInteger i = start; i < array.count; i++) [children addObject:array[i]];
        } else {
            for (NSString *getter in @[@"getCurrentMessageWrap", @"getMessageWrap", @"messageWrap"]) {
                id value = RPObjectGetter(object, getter);
                if (value && value != object) { [children addObject:value]; [sources addObject:[NSString stringWithFormat:@"%@.%@",NSStringFromClass([object class]),getter]]; }
            }
            for (NSString *key in @[@"m_arrMsgList", @"m_arrMessage", @"m_arrMessages", @"m_messageList", @"m_messages", @"m_arrMessageNodeData", @"m_arrMessageNodeViewModel", @"m_tableView", @"m_viewModel", @"viewModel", @"m_tableViewModel", @"m_chatViewModel", @"m_messageNodeData", @"m_nodeData", @"m_messageWrap", @"messageWrap", @"m_msgWrap", @"m_oMsgWrap", @"m_msg", @"m_message"]) {
                id value = RPValue(object,key);
                if (value && value != object && ![value isKindOfClass:NSString.class] && ![value isKindOfClass:NSNumber.class]) {
                    [children addObject:value]; [sources addObject:[NSString stringWithFormat:@"%@.%@",NSStringFromClass([object class]),key]];
                }
            }
            id boundVoice=RPVoiceBoundWrap(object);
            if (boundVoice) {
                [voiceOwners addObject:NSStringFromClass([object class])];
                NSString *text=RPVoiceTranscript(object);
                if (!text && autoVoice && allowAutoVoice && [object isKindOfClass:UIView.class] && [object respondsToSelector:NSSelectorFromString(@"onVoiceTrans:")] &&
                    ([RPString(boundVoice,@"m_nsFromUsr") isEqual:session] || [RPString(boundVoice,@"m_nsToUsr") isEqual:session]))
                    [voiceCandidates addObject:@{@"view":object,@"wrap":boundVoice}];
                if (text) {
                    [voiceTranscripts setObject:text forKey:boundVoice];
                    NSString *identity=RPVoiceIdentity(boundVoice);
                    if (identity) {
                        if (!voiceTexts[identity]) voiceTexts[identity]=[NSMutableSet set];
                        [voiceTexts[identity] addObject:text];
                    }
                }
            }
            if ([object isKindOfClass:UIViewController.class]) {
                UIViewController *vc = object;
                if (vc.isViewLoaded) [children addObject:vc.view];
            }
            if ([object isKindOfClass:UIView.class]) [children addObjectsFromArray:((UIView *)object).subviews];
        }
        for (id child in children) [queue addObject:@{@"object":child,@"depth":@(depth+1)}];
    }
    for (NSDictionary *entry in wraps) {
        id object=entry[@"object"];
        id type = RPValue(object, @"m_uiMessageType");
        NSString *text = RPString(object, @"m_nsContent");
        NSString *rawText=text ?: @"";
        NSString *from = RPString(object, @"m_nsFromUsr");
        NSString *to = RPString(object, @"m_nsToUsr");
        if (session.length && ![from isEqual:session] && ![to isEqual:session]) continue;
        NSInteger kind=[type respondsToSelector:@selector(integerValue)] ? [type integerValue] : 0;
        if (kind == 49) text=RPLinkText(text);
        else if (kind == 34) {
            NSString *identity=RPVoiceIdentity(object);
            NSSet *matches=identity ? voiceTexts[identity] : nil;
            text=RPVoiceTranscript(object) ?: (matches.count==1 ? matches.anyObject : nil);
            if (!text && !identity) text=[voiceTranscripts objectForKey:object];
            if (!text) text=RPMediaText(object,kind);
        }
        else if (kind == 3) {
            text=RPMediaText(object,kind);
            if (!text || !RPMessageHasContext(@{@"kind":@3,@"text":text})) continue;
        }
        else if (kind != 1) text=nil;
        if (text.length > 4000) text=[text substringToIndex:4000];
        if (text.length && from.length && to.length) {
            id time = RPValue(object, @"m_uiCreateTime");
            id local = RPValue(object, @"m_uiMesLocalID");
            id server = RPValue(object, @"m_n64MesSvrID");
            unsigned long long stamp = [time respondsToSelector:@selector(unsignedLongLongValue)] ? [time unsignedLongLongValue] : 0;
            NSString *key = [NSString stringWithFormat:@"%@|%@|%@|%@|%@|%@", from,to,time ?: @0,local ?: @0,server ?: @0,text];
            NSString *identity=[NSString stringWithFormat:@"%@|%@|%@|%@|%@",from,to,time ?: @0,local ?: @0,server ?: @0];
            if (![local respondsToSelector:@selector(unsignedLongLongValue)] || (![local unsignedLongLongValue] && ![server unsignedLongLongValue])) identity=[NSString stringWithFormat:@"%@|%@|%@|%ld|%@",from,to,time ?: @0,(long)kind,rawText];
            if (kind==34) {
                key=identity;
                if ([records[key][@"text"] hasPrefix:@"[语音转文字] "] && ![text hasPrefix:@"[语音转文字] "]) continue;
            }
            records[key] = @{@"id":identity,@"kind":@(kind),@"text":text, @"from":from, @"to":to,
                @"sender":RPString(object,@"m_nsRealChatUsr") ?: @"",
                @"selfID":RPString(object,@"m_nsSelfUsr") ?: RPString(object,@"m_nsMyUsrName") ?: @"",
                @"time":@(stamp), @"order":entry[@"order"]};
        }
    }
    NSMutableArray *messages = [NSMutableArray array];
    NSUInteger excluded = 0;
    for (NSDictionary *record in records.allValues) {
        if (session.length && ![record[@"from"] isEqual:session] && ![record[@"to"] isEqual:session]) { excluded++; continue; }
        [messages addObject:record];
    }
    [messages sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSComparisonResult result = [a[@"time"] compare:b[@"time"]];
        return result == NSOrderedSame ? [a[@"order"] compare:b[@"order"]] : result;
    }];

    NSUInteger voiceCount=0, transcriptCount=0;
    for (NSDictionary *record in messages) if ([record[@"kind"] integerValue]==34) {
        voiceCount++;
        if ([record[@"text"] hasPrefix:@"[语音转文字] "]) transcriptCount++;
    }
    NSMutableOrderedSet<NSString *> *voiceStates=[NSMutableOrderedSet orderedSet];
    for (NSDictionary *candidate in voiceCandidates.reverseObjectEnumerator) {
        NSString *identity=RPVoiceIdentity(candidate[@"wrap"]);
        if (identity && voiceTexts[identity].count) continue;
        NSString *state=RPVoiceRequestTranscription(candidate[@"view"],candidate[@"wrap"],chat.view);
        if (state) [voiceStates addObject:state];
    }
    NSString *voiceStatus=!autoVoice ? @"关闭" : (!allowAutoVoice ? @"开启（仅读取，不触发）" : (voiceStates.count ? [voiceStates.array componentsJoinedByString:@"；"] : @"没有可触发的可见语音节点"));
    return @{@"messages":messages, @"summary":[NSString stringWithFormat:@"检查对象 %lu；支持消息 %lu；排除其他会话 %lu；%@\n语音 %lu 条；已读取转写 %lu 条；未取得 %lu 条\n自动语音转写：%@\n语音绑定类型：%@\n探测路径：%@",
        (unsigned long)visited,(unsigned long)messages.count,(unsigned long)excluded,
        session.length ? @"已按会话标识过滤" : @"会话未知，仅按当前页面归属读取，角色可能未知",
        (unsigned long)voiceCount,(unsigned long)transcriptCount,(unsigned long)(voiceCount-transcriptCount),
        voiceStatus,
        [[voiceOwners.allObjects sortedArrayUsingSelector:@selector(compare:)] componentsJoinedByString:@", "],
        [[sources.allObjects sortedArrayUsingSelector:@selector(compare:)] componentsJoinedByString:@", "]]};
}
@interface RPMessagePreview : UIViewController
@property(nonatomic, copy) NSString *previewText;
@end
@implementation RPMessagePreview
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"聊天上下文 · 本机预览";
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"关闭" style:UIBarButtonItemStylePlain target:self action:@selector(close)];
    UITextView *text = [UITextView new]; text.editable = NO; text.selectable = YES;
    text.font = [UIFont systemFontOfSize:15]; text.backgroundColor = UIColor.systemBackgroundColor;
    text.text = self.previewText; self.view = text;
}
- (void)close { if (self.navigationController.viewControllers.count > 1) [self.navigationController popViewControllerAnimated:YES]; else [self dismissViewControllerAnimated:YES completion:nil]; }
@end

// Choose a unique visible WeChat composer without requiring keyboard focus.
static UITextView *RPComposer(UIViewController *chat) {
    NSArray<UITextView *> *all = RPEditors(chat.view);
    NSMutableArray *wechat = [NSMutableArray array];
    for (UITextView *editor in all) {
        if (editor.isFirstResponder) return editor;
        for (Class cls = editor.class; cls; cls = class_getSuperclass(cls)) {
            if ([NSStringFromClass(cls) isEqualToString:@"MMTextView"]) { [wechat addObject:editor]; break; }
        }
    }
    if (wechat.count == 1) return wechat.firstObject;
    return all.count == 1 ? all.firstObject : nil;
}
static NSString *RPMissingComposer(UIViewController *chat, NSString *session) {
    return [NSString stringWithFormat:@"%@ 的输入框未能唯一识别（可见编辑器 %lu 个；会话%@）",NSStringFromClass(chat.class),
        (unsigned long)RPEditors(chat.view).count,session.length ? @"已识别" : @"未识别"];
}

static UIWindow *RPWindow(void) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (scene.activationState != UISceneActivationStateForegroundActive || ![scene isKindOfClass:UIWindowScene.class]) continue;
        for (UIWindow *window in ((UIWindowScene *)scene).windows)
            if (window.isKeyWindow && window.windowLevel == UIWindowLevelNormal) return window;
    }
    // Older WeChat builds still use the UIApplicationDelegate window lifecycle.
    id delegate = UIApplication.sharedApplication.delegate;
    id legacy = RPValue(delegate, @"window");
    if ([legacy isKindOfClass:UIWindow.class] && ![legacy isHidden]) return legacy;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    for (UIWindow *window in UIApplication.sharedApplication.windows.reverseObjectEnumerator)
        if (!window.hidden && window.windowLevel == UIWindowLevelNormal && window.rootViewController) return window;
#pragma clang diagnostic pop
    return nil;
}
static NSArray<UIViewController *> *RPChildren(UIViewController *vc) {
    if ([vc isKindOfClass:UINavigationController.class]) {
        UIViewController *visible = ((UINavigationController *)vc).visibleViewController;
        return visible ? @[visible] : @[];
    }
    if ([vc isKindOfClass:UITabBarController.class]) {
        UIViewController *selected = ((UITabBarController *)vc).selectedViewController;
        return selected ? @[selected] : @[];
    }
    return vc.childViewControllers;
}
static NSArray<UIViewController *> *RPPath(UIViewController *root) {
    if (!root) return @[];
    NSMutableArray *all = [NSMutableArray array];
    NSMutableArray *queue = [NSMutableArray arrayWithObject:root];
    NSHashTable *seen = [NSHashTable hashTableWithOptions:NSPointerFunctionsObjectPointerPersonality];
    while (queue.count && all.count < 128) {
        UIViewController *vc = queue.firstObject;
        [queue removeObjectAtIndex:0];
        if ([seen containsObject:vc]) continue;
        [seen addObject:vc];
        [all addObject:vc];
        // Inspect every active child branch rather than choosing the last one.
        [queue addObjectsFromArray:RPChildren(vc)];
        if (vc.presentedViewController && !vc.presentedViewController.isBeingDismissed)
            [queue addObject:vc.presentedViewController];
    }
    return all;
}
static UIViewController *RPFindChatWithCount(UIWindow *window, NSUInteger *count) {
    if (count) *count=0;
    if (!window) return nil;
    NSMutableArray *candidates = [NSMutableArray array];
    for (UIViewController *vc in RPPath(window.rootViewController)) {
        if (!RPVisible(vc) || RPEmpty(vc)) continue;
        if (RPChat(vc) || (RPSession(vc).length && RPEditors(vc.view).count)) [candidates addObject:vc];
    }
    // Multiple simultaneously visible chats must not silently target one conversation.
    if (candidates.count > 1) {
        NSMutableArray *leaves = [candidates mutableCopy];
        for (UIViewController *vc in candidates)
            for (UIViewController *other in candidates) {
                if (vc == other) continue;
                for (UIViewController *parent = other.parentViewController; parent; parent = parent.parentViewController)
                    if (parent == vc) { [leaves removeObjectIdenticalTo:vc]; break; }
            }
        candidates = leaves;
    }
    if (count) *count=candidates.count;
    return candidates.count == 1 ? candidates.firstObject : nil;
}
static UIViewController *RPFindChat(UIWindow *window) { return RPFindChatWithCount(window,NULL); }
static NSDictionary *RPKeyQuery(NSString *account) {
    return @{(__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
             (__bridge id)kSecAttrService: @"local.replyprobe.model",
             (__bridge id)kSecAttrAccount: account};
}
static NSString *RPReadKey(NSString *account) {
    NSMutableDictionary *q = [RPKeyQuery(account) mutableCopy];
    q[(__bridge id)kSecReturnData] = @YES;
    CFTypeRef value = NULL;
    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)q, &value);
    if (status != errSecSuccess) return @"";
    NSData *data = CFBridgingRelease(value);
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] ?: @"";
}
static OSStatus RPSaveKey(NSString *key, NSString *account) {
    NSDictionary *q = RPKeyQuery(account);
    if (!key.length) { OSStatus r = SecItemDelete((__bridge CFDictionaryRef)q); return r == errSecItemNotFound ? errSecSuccess : r; }
    NSData *data = [key dataUsingEncoding:NSUTF8StringEncoding];
    OSStatus status = SecItemUpdate((__bridge CFDictionaryRef)q, (__bridge CFDictionaryRef)@{(__bridge id)kSecValueData:data});
    if (status == errSecItemNotFound) {
        NSMutableDictionary *add = [q mutableCopy];
        add[(__bridge id)kSecValueData] = data;
        add[(__bridge id)kSecAttrAccessible] = (__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly;
        status = SecItemAdd((__bridge CFDictionaryRef)add, NULL);
    }
    return status;
}

static NSDictionary<NSString *, NSString *> *RPStyleRules(void) {
    return @{
        @"自然": @"像本人在这个聊天里随手回一句：直接接话，不复述问题，不套客服开场或收尾，不刻意写成完整段落。",
        @"简短": @"尽量用一到十二个字直接回应，先回答最核心的问题。删掉解释、客套和重复，不主动展开，不做没有依据的承诺。",
        @"轻松幽默": @"口语化、轻松一点，可以有轻微自嘲或小玩笑，但不讽刺对方、不骂人、不油腻。先把事情回应清楚，再加入一点自然的趣味。",
        @"温柔共情": @"先识别并接住对方的情绪，再给实际回应或下一步。语气温和但不说教，不用空泛安慰，不把对方的感受说得比对方更严重。",
        @"专业礼貌": @"像可靠的同事沟通：先说结论，只补充已知的负责人、进度或时间点。需要信息时问一个明确的问题，避免推诿、空话和过度道歉。",
        @"坚定有边界": @"平和地说清能做什么、不能做什么。有上下文支持时给一个替代方案，避免用‘我尽量’搪塞对方，不替用户承诺时间。",
        @"高情商话术": @"先用一句话承接对方的情绪，再交代事实和可行的下一步。拒绝时可以提出有依据的替代方案，语气体贴，少用语气词。",
        @"贴吧老哥 v1.0": @"用贴吧式口语和短句，可用‘有一说一’之类的网感表达，适合时轻微自嘲或玩梗。熟悉时才用哥、兄弟，不骂人，不用书面客套。",
        @"拒绝加班": @"有加班要求时明确说出今晚的边界。上下文给了可行时间就提出改期，让对方知道今晚不用等。理由至多一句，不给含糊的承诺。",
        @"卑微乙方": @"用略夸张的乙方口吻，称‘您’，先确认收到或表示理解，可以加一句‘麻烦您了’。把分寸留在玩梗上，不虚构责任或随叫随到的承诺。",
        @"稳如老狗": @"像经验老到的同事，只给简短结论和已有的进度或时间点。语气平稳，省略客套、铺垫和多余解释。",
        @"已读乱回": @"用极短的一句话礼貌接住，能用一到六个字就不展开。不给时间或承诺，有明确问题时尽量保留必要回答。",
        @"鱼塘主": @"关系和话题合适时，先轻轻调侃，再接一点真诚的兴趣或赞许。句子短，给对方接话空间。不冷嘲、不油腻，严肃消息直接回应。",
        @"职场黑话": @"用对齐、闭环、拉通、复盘等办公室行话把一件事说得一本正经。合适时在一句里用两处，但要让对方看得懂重点。",
        @"阴阳怪气": @"表面客气，用一句反问或略夸张的客气表达轻微吐槽。只针对事情，不做人身攻击，冲突已经激化时收敛语气。",
        @"情绪价值": @"具体回应对方为什么会累、委屈或烦，认可感受，避免附和对方的自责。对方没求建议时先陪他把话说完，省去说教、泛泛安慰和生硬昵称。",
        @"夸夸": @"抓住对方提到的一处具体表现，真诚而热烈地夸一句，然后接住对方的正事。感叹号适量，避免浮夸奉承。",
        @"讨好型人格": @"先照顾对方的偏好，再用较软的口语给出回应，可用一句确认问题收尾。轻微自嘲适可而止，别虚构过失、承诺或委屈。"
    };
}

static NSArray<NSArray<NSString *> *> *RPStyleGroups(void) {
    return @[@[@"自然",@"简短",@"轻松幽默",@"温柔共情",@"专业礼貌",@"坚定有边界"],
             @[@"高情商话术",@"贴吧老哥 v1.0",@"拒绝加班",@"卑微乙方",@"稳如老狗",@"已读乱回",@"鱼塘主",@"职场黑话",@"阴阳怪气",@"情绪价值",@"夸夸",@"讨好型人格"]];
}

static NSString *RPStyleName(NSString *session) {
    NSString *name = [NSUserDefaults.standardUserDefaults stringForKey:[@"rp.style." stringByAppendingString:session ?: @""]];
    return name.length && RPStyleRules()[name] ? name : @"自然";
}

static NSString *RPStyleInstruction(NSString *style) {
    NSDictionary *rules = RPStyleRules();
    return rules[style] ?: rules[@"自然"];
}

// ---- Edge online TTS (read suggestions aloud) ----
static NSArray<NSArray<NSString *> *> *RPTTSVoices(void) {
    return @[@[@"晓晓", @"zh-CN-XiaoxiaoNeural"], @[@"云希", @"zh-CN-YunxiNeural"],
             @[@"晓伊", @"zh-CN-XiaoyiNeural"], @[@"云健", @"zh-CN-YunjianNeural"]];
}
static NSString *RPTTSVoiceID(void) {
    NSString *saved = [NSUserDefaults.standardUserDefaults stringForKey:@"rp.ttsVoice"];
    for (NSArray<NSString *> *v in RPTTSVoices()) if ([v[1] isEqualToString:saved]) return saved;
    return @"zh-CN-XiaoxiaoNeural";
}
static NSString *RPTTSVoiceName(void) {
    NSString *vid = RPTTSVoiceID();
    for (NSArray<NSString *> *v in RPTTSVoices()) if ([v[1] isEqualToString:vid]) return v[0];
    return @"晓晓";
}
static NSInteger RPTTSRateIndex(void) { // 0 slow, 1 normal, 2 fast
    NSInteger i = [NSUserDefaults.standardUserDefaults integerForKey:@"rp.ttsRate"];
    return (i >= 0 && i <= 2) ? i : 1;
}
@interface RPTTS : NSObject <AVAudioPlayerDelegate>
+ (instancetype)shared;
- (void)speakText:(NSString *)text;
- (void)stop;
@property(nonatomic, strong) AVAudioPlayer *player;
@property(nonatomic, strong) AVSpeechSynthesizer *synthesizer;
@property(nonatomic, strong) NSURLSessionWebSocketTask *task;
@property(nonatomic, strong) NSMutableData *audio;
@property(nonatomic, copy) NSString *currentText;
@property(nonatomic) NSUInteger generation;
@end
@implementation RPTTS
+ (instancetype)shared { static RPTTS *one; static dispatch_once_t once; dispatch_once(&once, ^{ one = [RPTTS new]; }); return one; }
- (BOOL)isSpeaking { return self.player.isPlaying || self.synthesizer.isSpeaking || self.task != nil; }
- (void)stop {
    self.generation++;
    [self.task cancelWithCloseCode:NSURLSessionWebSocketCloseCodeNormalClosure reason:nil]; self.task = nil;
    [self.player stop]; self.player = nil;
    [self.synthesizer stopSpeakingAtBoundary:AVSpeechBoundaryImmediate];
    self.currentText = nil;
}
- (void)speakText:(NSString *)text {
    NSString *clean = [text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!clean.length) return;
    if ([self isSpeaking] && [self.currentText isEqualToString:clean]) { [self stop]; return; } // tap again stops
    [self stop];
    self.currentText = clean;
    NSUInteger gen = ++self.generation;
    [self synthesizeEdge:clean generation:gen];
    // Fallback to system voice if Edge does not deliver in time.
    __weak RPTTS *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(12 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        RPTTS *strongSelf = weakSelf;
        if (strongSelf && strongSelf.generation == gen && strongSelf.task && !strongSelf.player.isPlaying)
            [strongSelf speakSystem:clean generation:gen];
    });
}
- (void)speakSystem:(NSString *)text generation:(NSUInteger)gen {
    if (self.generation != gen) return;
    [self.task cancelWithCloseCode:NSURLSessionWebSocketCloseCodeNormalClosure reason:nil]; self.task = nil;
    if (!self.synthesizer) self.synthesizer = [AVSpeechSynthesizer new];
    AVSpeechUtterance *utterance = [AVSpeechUtterance speechUtteranceWithString:text];
    utterance.voice = [AVSpeechSynthesisVoice voiceWithLanguage:@"zh-CN"];
    utterance.rate = ((NSNumber *)@[@0.42, @0.52, @0.62][RPTTSRateIndex()]).floatValue;
    [self.synthesizer speakUtterance:utterance];
}
- (NSString *)secMSGEC:(NSString *)token {
    // Edge readaloud requires a time-based proof: SHA256 of the Windows
    // tick count (rounded to 5 minutes) concatenated with the token.
    double ticks = (NSDate.date.timeIntervalSince1970 + 11644473600.0) * 10000000.0;
    ticks -= fmod(ticks, 3000000000.0);
    NSString *input = [NSString stringWithFormat:@"%.0f%@", ticks, token];
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(input.UTF8String, (CC_LONG)strlen(input.UTF8String), digest);
    NSMutableString *hex = [NSMutableString string];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) [hex appendFormat:@"%02X", digest[i]];
    return hex;
}
- (void)synthesizeEdge:(NSString *)text generation:(NSUInteger)gen {
    NSString *token = @"6A5AA1D4EAFF4E9FB37E23D68491D6F4";
    NSString *connectionID = [NSUUID.UUID.UUIDString stringByReplacingOccurrencesOfString:@"-" withString:@""].lowercaseString;
    NSString *urlString = [NSString stringWithFormat:
        @"wss://speech.platform.bing.com/consumer/speech/synthesize/readaloud/edge/v1?TrustedClientToken=%@&Sec-MS-GEC=%@&Sec-MS-GEC-Version=1-130.0.2849.68&ConnectionId=%@",
        token, [self secMSGEC:token], connectionID];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:urlString]];
    [request setValue:@"https://www.bing.com" forHTTPHeaderField:@"Origin"];
    [request setValue:@"Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/130.0.0.0 Safari/537.36 Edg/130.0.0.0" forHTTPHeaderField:@"User-Agent"];
    self.audio = [NSMutableData data];
    self.task = [NSURLSession.sharedSession webSocketTaskWithRequest:request];
    [self.task resume];
    NSString *rate = @[@"-25%", @"+0%", @"+25%"][RPTTSRateIndex()];
    NSString *escaped = [[[[text stringByReplacingOccurrencesOfString:@"&" withString:@"&amp;"]
        stringByReplacingOccurrencesOfString:@"<" withString:@"&lt;"]
        stringByReplacingOccurrencesOfString:@">" withString:@"&gt;"]
        stringByReplacingOccurrencesOfString:@"\"" withString:@"&quot;"];
    NSString *config = @"X-Timestamp:Thu Jan 01 1970 00:00:00 GMT+0000 (Coordinated Universal Time)\r\nContent-Type:application/json; charset=utf-8\r\nPath:speech.config\r\n\r\n{\"context\":{\"synthesis\":{\"audio\":{\"metadataoptions\":{\"sentenceBoundaryEnabled\":\"false\",\"wordBoundaryEnabled\":\"false\"},\"outputFormat\":\"audio-24khz-48kbitrate-mono-mp3\"}}}}";
    NSString *ssml = [NSString stringWithFormat:
        @"X-RequestId:%@\r\nContent-Type:application/ssml+xml\r\nX-Timestamp:Thu Jan 01 1970 00:00:00 GMT+0000 (Coordinated Universal Time)Z\r\nPath:ssml\r\n\r\n<speak version='1.0' xmlns='http://www.w3.org/2001/10/synthesis' xml:lang='zh-CN'><voice name='%@'><prosody pitch='+0Hz' rate='%@' volume='+0%%'>%@</prosody></voice></speak>",
        connectionID, RPTTSVoiceID(), rate, escaped];
    __weak RPTTS *weakSelf = self;
    [self.task sendMessage:[[NSURLSessionWebSocketMessage alloc] initWithString:config] completionHandler:^(NSError *error) {
        RPTTS *strongSelf = weakSelf; if (!strongSelf || strongSelf.generation != gen) return;
        if (error) { [strongSelf speakSystem:text generation:gen]; return; }
        [strongSelf.task sendMessage:[[NSURLSessionWebSocketMessage alloc] initWithString:ssml] completionHandler:^(NSError *error2) {
            RPTTS *s2 = weakSelf; if (!s2 || s2.generation != gen) return;
            if (error2) [s2 speakSystem:text generation:gen];
        }];
    }];
    [self receiveLoop:text generation:gen];
}
- (void)receiveLoop:(NSString *)text generation:(NSUInteger)gen {
    __weak RPTTS *weakSelf = self;
    [self.task receiveMessageWithCompletionHandler:^(NSURLSessionWebSocketMessage *message, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            RPTTS *strongSelf = weakSelf;
            if (!strongSelf || strongSelf.generation != gen) return;
            if (error) { if (!strongSelf.audio.length) [strongSelf speakSystem:text generation:gen]; return; }
            if (message.type == NSURLSessionWebSocketMessageTypeData) {
                NSData *data = message.data;
                if (data.length > 2) {
                    const unsigned char *bytes = data.bytes;
                    NSUInteger headerLength = (bytes[0] << 8) | bytes[1];
                    if (data.length > 2 + headerLength)
                        [strongSelf.audio appendData:[data subdataWithRange:NSMakeRange(2 + headerLength, data.length - 2 - headerLength)]];
                }
            } else if ([message.string containsString:@"Path:turn.end"]) {
                [strongSelf finishEdge:text generation:gen];
                return;
            }
            [strongSelf receiveLoop:text generation:gen];
        });
    }];
}
- (void)finishEdge:(NSString *)text generation:(NSUInteger)gen {
    [self.task cancelWithCloseCode:NSURLSessionWebSocketCloseCodeNormalClosure reason:nil]; self.task = nil;
    if (self.generation != gen) return;
    NSError *error = nil;
    AVAudioPlayer *player = self.audio.length ? [[AVAudioPlayer alloc] initWithData:self.audio error:&error] : nil;
    if (!player) { [self speakSystem:text generation:gen]; return; }
    self.player = player;
    player.delegate = self;
    [player prepareToPlay];
    if (![player play]) [self speakSystem:text generation:gen];
}
- (void)audioPlayerDidFinishPlaying:(__unused AVAudioPlayer *)player successfully:(__unused BOOL)flag {
    self.player = nil; self.currentText = nil;
}
@end

@interface RPStylePicker : UITableViewController
@property(nonatomic, copy) NSArray<NSArray<NSString *> *> *groups;
@property(nonatomic, copy) NSString *selectedStyle;
@property(nonatomic, copy) void (^onSelect)(NSString *);
@end

@implementation RPStylePicker
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title=@"回复风格";
    self.navigationItem.rightBarButtonItem=[[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemCancel target:self action:@selector(close)];
}
- (NSInteger)numberOfSectionsInTableView:(__unused UITableView *)tableView { return self.groups.count; }
- (NSInteger)tableView:(__unused UITableView *)tableView numberOfRowsInSection:(NSInteger)section { return self.groups[section].count; }
- (NSString *)tableView:(__unused UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return section==0 ? @"常用风格" : @"进阶话术";
}
- (NSString *)tableView:(__unused UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return section==0 ? @"所选风格会在下次生成时生效。" : nil;
}
- (UITableViewCell *)tableView:(__unused UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell=[[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    NSString *name=self.groups[path.section][path.row];
    cell.textLabel.text=name;
    cell.textLabel.font=[UIFont preferredFontForTextStyle:UIFontTextStyleBody];
    cell.textLabel.adjustsFontForContentSizeCategory=YES;
    if ([name isEqualToString:self.selectedStyle]) {
        cell.accessoryType=UITableViewCellAccessoryCheckmark;
        cell.accessibilityTraits|=UIAccessibilityTraitSelected;
    }
    return cell;
}
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)path {
    tableView.userInteractionEnabled=NO;
    if (self.onSelect) self.onSelect(self.groups[path.section][path.row]);
    [self close];
}
- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    if (self.navigationController.viewControllers.count > 1) self.navigationItem.rightBarButtonItem=nil;
}
- (void)close {
    if (self.navigationController.viewControllers.count > 1) [self.navigationController popViewControllerAnimated:YES];
    else [self dismissViewControllerAnimated:YES completion:nil];
}
@end

@interface RPSettings : UITableViewController
@property(nonatomic, copy) NSString *session;
@property(nonatomic, strong) UISwitch *autoVoiceTranscription;
@property(nonatomic, strong) NSArray<UITextField *> *fields;
@property(nonatomic, strong) UISegmentedControl *protocolChoice;
@property(nonatomic, strong) UITextField *generationBase;
@property(nonatomic, copy) void (^onContext)(UIViewController *presenter);
@property(nonatomic, copy) void (^onStyleChanged)(NSString *name);
@property(nonatomic, strong) UISegmentedControl *ttsRateChoice;
@property(nonatomic, copy) NSString *(^latestReply)(void);
@end
@implementation RPSettings
- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"回复助手";
    self.edgesForExtendedLayout = UIRectEdgeNone;
    self.extendedLayoutIncludesOpaqueBars = NO;
    self.tableView.backgroundColor=UIColor.systemGroupedBackgroundColor;
    self.tableView.contentInsetAdjustmentBehavior=UIScrollViewContentInsetAdjustmentAutomatic;
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"关闭" style:UIBarButtonItemStylePlain target:self action:@selector(close)];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"保存" style:UIBarButtonItemStyleDone target:self action:@selector(save)];
    [NSUserDefaults.standardUserDefaults registerDefaults:@{@"rp.autoConsent":@NO}];
    NSMutableArray *fields = [NSMutableArray array];
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    NSArray *values = @[ [d stringForKey:@"rp.model"] ?: @"", RPReadKey(@"api-key"), [d stringForKey:@"rp.tone"] ?: @"自然、简洁、礼貌，不编造承诺" ];
    NSArray *placeholders = @[@"模型 ID（手动填写）", @"生成 API Key（Keychain）", @"回复语气，可自行修改"];
    for (NSUInteger i = 0; i < values.count; i++) {
        UITextField *field = [UITextField new];
        field.text = values[i]; field.placeholder = placeholders[i];
        field.autocorrectionType = UITextAutocorrectionTypeNo;
        field.autocapitalizationType = UITextAutocapitalizationTypeNone;
        field.clearButtonMode = UITextFieldViewModeWhileEditing;
        field.secureTextEntry = i == 1;
        field.font = [UIFont systemFontOfSize:14];
        field.accessibilityLabel = @[@"生成模型", @"生成密钥", @"回复语气"][i];
        [fields addObject:field];
    }
    self.fields = fields;
    self.generationBase=[UITextField new];
    self.generationBase.text=RPCustomGenerationBase();
    self.generationBase.placeholder=@"服务器地址（https://…）";
    self.generationBase.accessibilityLabel=@"生成服务服务器地址";
    self.generationBase.keyboardType=UIKeyboardTypeURL;
    self.generationBase.autocapitalizationType=UITextAutocapitalizationTypeNone;
    self.generationBase.autocorrectionType=UITextAutocorrectionTypeNo;
    self.generationBase.clearButtonMode=UITextFieldViewModeWhileEditing;
    self.generationBase.font=self.fields.firstObject.font;
    self.protocolChoice = [[UISegmentedControl alloc] initWithItems:@[@"Chat",@"Responses"]];
    self.protocolChoice.selectedSegmentIndex = [d boolForKey:@"rp.responses"] ? 1 : 0;
    self.autoVoiceTranscription=[UISwitch new];
    self.autoVoiceTranscription.on=self.session.length && [d boolForKey:[@"rp.autoVoice." stringByAppendingString:self.session]];
    [self.autoVoiceTranscription addTarget:self action:@selector(autoVoiceChanged:) forControlEvents:UIControlEventValueChanged];
    self.ttsRateChoice = [[UISegmentedControl alloc] initWithItems:@[@"慢", @"正常", @"快"]];
    self.ttsRateChoice.selectedSegmentIndex = RPTTSRateIndex();
    [self.ttsRateChoice addTarget:self action:@selector(ttsRateChanged:) forControlEvents:UIControlEventValueChanged];
}
- (void)ttsRateChanged:(UISegmentedControl *)sender {
    [NSUserDefaults.standardUserDefaults setInteger:sender.selectedSegmentIndex forKey:@"rp.ttsRate"];
}
- (void)autoVoiceChanged:(UISwitch *)sender {
    if (!self.session.length) { sender.on=NO; return; }
    [NSUserDefaults.standardUserDefaults setBool:sender.on forKey:[@"rp.autoVoice." stringByAppendingString:self.session]];
}
- (NSInteger)numberOfSectionsInTableView:(__unused UITableView *)tableView { return 4; }
- (NSInteger)tableView:(__unused UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return [@[@2,@4,@2,@3][section] integerValue];
}
- (NSString *)tableView:(__unused UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    return @[@"使用说明", @"模型服务", @"回复风格", @"朗读建议"][section];
}
- (NSString *)tableView:(__unused UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section == 0) return @"自动转写仅在当前聊天内对可见语音触发微信转文字；开启后微信会处理语音，是否联网由微信决定。建议栏的语音转写文字才会进入模型上下文。回到后台会关闭建议并清空历史缓存。";
    if (section == 2) return @"通用语气偏好适用于所有会话。当前会话风格在这里选择，下次生成时生效。";
    if (section == 3) return @"Edge 在线音色朗读建议，失败自动降级系统语音。再点一次停止。";
    return nil;
}
- (UITableViewCell *)tableView:(__unused UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCellStyle cellStyle = ((path.section == 2 && path.row == 0) || (path.section == 3 && path.row == 0)) ? UITableViewCellStyleValue1 : UITableViewCellStyleDefault;
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:cellStyle reuseIdentifier:nil];
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    if (path.section == 0) {
        if (path.row == 0) { cell.textLabel.text=@"自动转写当前聊天语音"; cell.textLabel.numberOfLines=0; cell.accessoryView=self.autoVoiceTranscription; return cell; }
        cell.textLabel.text=@"聊天上下文"; cell.accessoryType=UITableViewCellAccessoryDisclosureIndicator; cell.selectionStyle=UITableViewCellSelectionStyleDefault; return cell;
    }
    if (path.section == 1) {
        if (path.row==0) { cell.textLabel.text=@"接口协议"; cell.accessoryView=self.protocolChoice; return cell; }
        UITextField *field=path.row==1 ? self.generationBase : self.fields[path.row-2];
        field.translatesAutoresizingMaskIntoConstraints=NO; [cell.contentView addSubview:field];
        [NSLayoutConstraint activateConstraints:@[[field.leadingAnchor constraintEqualToAnchor:cell.contentView.layoutMarginsGuide.leadingAnchor],[field.trailingAnchor constraintEqualToAnchor:cell.contentView.layoutMarginsGuide.trailingAnchor],[field.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor constant:8],[field.bottomAnchor constraintEqualToAnchor:cell.contentView.bottomAnchor constant:-8]]];
        return cell;
    }
    else if (path.section == 2 && path.row == 0) {
        cell.textLabel.text=@"当前会话风格";
        cell.detailTextLabel.text=RPStyleName(self.session);
        cell.accessoryType=UITableViewCellAccessoryDisclosureIndicator;
        cell.selectionStyle=UITableViewCellSelectionStyleDefault;
        cell.accessibilityLabel=@"当前会话风格";
        cell.accessibilityValue=RPStyleName(self.session);
        cell.accessibilityHint=@"所选风格用于下一次生成";
        return cell;
    }
    else if (path.section == 3) {
        if (path.row == 0) {
            cell.textLabel.text=@"音色"; cell.detailTextLabel.text=RPTTSVoiceName();
            cell.accessoryType=UITableViewCellAccessoryDisclosureIndicator; cell.selectionStyle=UITableViewCellSelectionStyleDefault;
            cell.accessibilityLabel=@"朗读音色"; cell.accessibilityValue=RPTTSVoiceName();
            return cell;
        }
        if (path.row == 1) { cell.textLabel.text=@"语速"; cell.accessoryView=self.ttsRateChoice; return cell; }
        cell.textLabel.text=@"朗读最新建议";
        cell.imageView.image=[UIImage systemImageNamed:@"speaker.wave.2.fill"];
        cell.imageView.tintColor=UIColor.systemTealColor;
        cell.selectionStyle=UITableViewCellSelectionStyleDefault;
        cell.accessibilityHint=@"朗读最近生成的第一条建议，再点一次停止";
        return cell;
    }
    else if (path.section == 2) {
        UITextField *field = self.fields[2];
        field.translatesAutoresizingMaskIntoConstraints = NO;
        [cell.contentView addSubview:field];
        [NSLayoutConstraint activateConstraints:@[[field.leadingAnchor constraintEqualToAnchor:cell.contentView.layoutMarginsGuide.leadingAnchor], [field.trailingAnchor constraintEqualToAnchor:cell.contentView.layoutMarginsGuide.trailingAnchor], [field.topAnchor constraintEqualToAnchor:cell.contentView.topAnchor constant:8], [field.bottomAnchor constraintEqualToAnchor:cell.contentView.bottomAnchor constant:-8]]];
    }
    return cell;
}
- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)path {
    [tableView deselectRowAtIndexPath:path animated:YES];
    if (path.section == 0 && path.row == 1 && self.onContext) self.onContext(self);
    if (path.section == 2 && path.row == 0) [self chooseStyle];
    if (path.section == 3 && path.row == 0) [self chooseTTSVoice];
    if (path.section == 3 && path.row == 2) {
        NSString *latest = self.latestReply ? self.latestReply() : nil;
        if (latest.length) [[RPTTS shared] speakText:latest];
        else [self message:@"还没有生成建议。先在聊天里三击机器人开启建议，生成后再来朗读。"];
    }
}
- (void)chooseTTSVoice {
    UIAlertController *sheet=[UIAlertController alertControllerWithTitle:@"朗读音色" message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    __weak RPSettings *weakSelf=self;
    for (NSArray<NSString *> *voice in RPTTSVoices()) {
        NSString *title=[voice[0] isEqualToString:RPTTSVoiceName()] ? [voice[0] stringByAppendingString:@" ✓"] : voice[0];
        [sheet addAction:[UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) {
            [NSUserDefaults.standardUserDefaults setObject:voice[1] forKey:@"rp.ttsVoice"];
            [weakSelf.tableView reloadRowsAtIndexPaths:@[[NSIndexPath indexPathForRow:0 inSection:3]] withRowAnimation:UITableViewRowAnimationNone];
        }]];
    }
    [sheet addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
    sheet.popoverPresentationController.sourceView=self.view;
    sheet.popoverPresentationController.sourceRect=CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    [self presentViewController:sheet animated:YES completion:nil];
}
- (void)chooseStyle {
    if (!self.session.length) { [self message:@"未识别当前会话，无法选择会话风格。"]; return; }
    NSString *session=self.session;
    RPStylePicker *picker=[[RPStylePicker alloc] initWithStyle:UITableViewStyleInsetGrouped];
    picker.groups=RPStyleGroups();
    picker.selectedStyle=RPStyleName(session);
    __weak RPSettings *weakSelf=self;
    picker.onSelect=^(NSString *name) {
        if ([name isEqualToString:RPStyleName(session)]) return;
        [NSUserDefaults.standardUserDefaults setObject:name forKey:[@"rp.style." stringByAppendingString:session]];
        RPSettings *settings=weakSelf;
        [settings.tableView reloadRowsAtIndexPaths:@[[NSIndexPath indexPathForRow:0 inSection:2]] withRowAnimation:UITableViewRowAnimationNone];
        if (settings.onStyleChanged) settings.onStyleChanged(name);
    };
    [self.navigationController pushViewController:picker animated:YES];
}
- (void)message:(NSString *)message {
    UIAlertController *a = [UIAlertController alertControllerWithTitle:@"回复助手" message:message preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}
- (NSString *)enteredGenerationBase {
    return [self.generationBase.text ?: @"" stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
}
- (NSString *)savedActorKeyForBase:(NSString *)base {
    NSString *saved=[NSUserDefaults.standardUserDefaults stringForKey:@"rp.baseURL"] ?: @"";
    NSURLComponents *savedURL=[NSURLComponents componentsWithString:saved];
    NSURLComponents *newURL=[NSURLComponents componentsWithString:base];
    BOOL sameServer=[savedURL.host.lowercaseString isEqualToString:newURL.host.lowercaseString] &&
        [(savedURL.port ?: @443) isEqual:(newURL.port ?: @443)];
    return sameServer ? RPReadKey(@"actor-key") : @"";
}
- (void)save {
    NSString *base = [self enteredGenerationBase];
    NSString *model = [self.fields[0].text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!RPGenerationURL(base,self.protocolChoice.selectedSegmentIndex == 1)) { [self message:@"请填写有效的 HTTPS 服务器地址，并确认地址与所选接口协议匹配。"]; return; }
    OSStatus status = RPSaveKey(self.fields[1].text ?: @"", @"api-key");
    if (status != errSecSuccess) { [self message:[NSString stringWithFormat:@"Keychain 保存失败（%d），配置未保存。", (int)status]]; return; }
    if (![self savedActorKeyForBase:base].length && RPReadKey(@"actor-key").length && RPSaveKey(@"",@"actor-key") != errSecSuccess) {
        [self message:@"无法清除旧服务的额外鉴权值，请重试。"]; return;
    }
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    [d setBool:NO forKey:@"rp.useBuiltin"];
    [d setObject:model ?: @"" forKey:@"rp.model"];
    [d setObject:base forKey:@"rp.baseURL"];
    [d setObject:self.fields[2].text ?: @"" forKey:@"rp.tone"];
    [d setBool:self.protocolChoice.selectedSegmentIndex == 1 forKey:@"rp.responses"];
    [d setBool:NO forKey:@"rp.judgeEnabled"];
    [self.view endEditing:YES];
    [self message:@"配置已保存。打开聊天页回复助手，检查上下文后点击生成建议。"];
}
- (void)close {
    [self dismissViewControllerAnimated:YES completion:nil];
}
@end

static NSDictionary *RPCloudConfig(void) {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    NSMutableDictionary *config = [@{@"genBase":[d stringForKey:@"rp.baseURL"] ?: @"",@"genModel":[d stringForKey:@"rp.model"] ?: @"",@"genKey":RPReadKey(@"api-key"),@"actorKey":RPReadKey(@"actor-key"),@"responses":@([d boolForKey:@"rp.responses"]),
        @"judgeBase":@"",@"judgeModel":@"",@"judgeKey":@"",@"judgeEnabled":@NO,@"tone":[d stringForKey:@"rp.tone"] ?: @"自然、简洁、礼貌"} mutableCopy];
    config[@"builtin"]=@NO;
    return config;
}

static NSDictionary *RPConfigWithStyle(NSDictionary *config, NSString *session) {
    if (!session.length) return config;
    NSString *style=RPStyleName(session);
    NSMutableDictionary *styled=[config mutableCopy];
    styled[@"matchOwnVoice"]=@([style isEqualToString:@"自然"]);
    styled[@"tone"]=[NSString stringWithFormat:@"会话风格「%@」：%@\n通用语气偏好（与会话风格相容时采用）：%@",style,RPStyleInstruction(style),config[@"tone"] ?: @""];
    return styled;
}

@interface RPAssistant : UITableViewController
@property(nonatomic, copy) NSString *conversation;
@property(nonatomic, copy) NSString *session;
@property(nonatomic, copy) NSString *status;
@property(nonatomic, strong) UITextView *context;
@property(nonatomic, strong) RPJevClient *client;
@property(nonatomic, strong) NSArray<NSString *> *replies;
@property(nonatomic, copy) void (^onSelect)(NSString *);
@property(nonatomic) BOOL running;
@property(nonatomic) BOOL closed;
@end
@implementation RPAssistant
- (void)viewDidLoad {
    [super viewDidLoad]; self.title = @"JEV 回复助手";
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"关闭" style:UIBarButtonItemStylePlain target:self action:@selector(close)];
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"生成建议" style:UIBarButtonItemStyleDone target:self action:@selector(generate)];
    self.context = [UITextView new]; self.context.text = self.conversation;
    self.context.font = [UIFont systemFontOfSize:15]; self.context.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
    self.context.accessibilityLabel = @"发送给模型的聊天上下文，可编辑";
    self.context.frame = CGRectMake(0,0,self.view.bounds.size.width,190);
    self.tableView.tableHeaderView = self.context;
    self.tableView.rowHeight = UITableViewAutomaticDimension; self.tableView.estimatedRowHeight = 65;
    if (!self.status) self.status = @"检查或编辑上方文本，再点击生成。";
}
- (NSInteger)numberOfSectionsInTableView:(__unused UITableView *)tableView { return 2; }
- (NSInteger)tableView:(__unused UITableView *)tableView numberOfRowsInSection:(NSInteger)section { return section == 0 ? 1 : self.replies.count; }
- (NSString *)tableView:(__unused UITableView *)tableView titleForHeaderInSection:(NSInteger)section { return section == 0 ? @"状态" : @"候选回复 · 点击填入"; }
- (NSString *)tableView:(__unused UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (section != 0) return @"不自动发送。若会话标识未知，候选仅可手动复制。";
    NSDictionary *c = RPCloudConfig();
    return [NSString stringWithFormat:@"生成服务：%@\nJEV 判断：%@\n点击生成会把上方文本发往这些服务，可先删改；不自动保存文本。", [NSURL URLWithString:c[@"genBase"]].host ?: @"未配置", [c[@"judgeEnabled"] boolValue] ? ([NSURL URLWithString:c[@"judgeBase"]].host ?: @"未配置") : @"关闭"];
}
- (UITableViewCell *)tableView:(__unused UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)path {
    UITableViewCell *cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
    cell.textLabel.numberOfLines = 0; cell.textLabel.font = [UIFont systemFontOfSize:15];
    cell.textLabel.text = path.section == 0 ? self.status : self.replies[path.row];
    if (path.section == 1) cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    return cell;
}
- (void)tableView:(__unused UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)path {
    if (path.section != 1 || self.running || self.closed) return;
    NSString *reply = self.replies[path.row];
    self.closed = YES; [self.client cancel];
    void (^select)(NSString *) = self.onSelect;
    [self dismissViewControllerAnimated:YES completion:^{ if (select) select(reply); }];
}
- (void)generate {
    if (self.running || self.closed) return;
    [self.view endEditing:YES];
    [self.client cancel]; self.client = [[RPJevClient alloc] initWithConfig:RPConfigWithStyle(RPCloudConfig(),self.session)];
    self.running = YES; self.replies = @[]; self.context.editable = NO;
    self.navigationItem.rightBarButtonItem.enabled = NO;
    self.status = @"正在判断、生成与排序…可关闭取消。"; [self.tableView reloadData];
    __weak RPAssistant *weakSelf = self;
    [self.client analyze:self.context.text completion:^(NSArray<NSString *> *replies, NSString *status) {
        RPAssistant *vc = weakSelf; if (!vc || vc.closed) return;
        vc.running = NO; vc.context.editable = YES; vc.navigationItem.rightBarButtonItem.enabled = YES;
        vc.replies = replies; vc.status = status; [vc.tableView reloadData];
    }];
}
- (void)close { self.closed = YES; [self.client cancel]; [self dismissViewControllerAnimated:YES completion:nil]; }
- (void)viewDidDisappear:(BOOL)animated { [super viewDidDisappear:animated]; if (!self.view.window) { self.closed = YES; [self.client cancel]; } }
@end

@interface RPProbe : NSObject
@property(nonatomic,strong) RPReplyBar *replyBar;
@property(nonatomic,weak) UIScrollView *reservedList;
@property(nonatomic,strong) UIView *originalFooter;
@property(nonatomic,strong) UIView *footerHost;
@property(nonatomic) CGRect reservedOriginal;
@property(nonatomic) CGRect reservedApplied;

@property(nonatomic,strong) NSMutableDictionary<NSString *,NSArray *> *histories;
@property(nonatomic,strong) RPJevClient *inlineClient;
@property(nonatomic,strong) NSArray *inlineReplies;
@property(nonatomic,strong) NSMutableDictionary *replyCache;
@property(nonatomic,copy) NSString *inlineSession;
@property(nonatomic,copy) NSString *contextFingerprint;
@property(nonatomic,copy) NSString *requestedFingerprint;
@property(nonatomic,copy) NSDictionary *inlineConfig;
@property(nonatomic) BOOL inlineEnabled;
@property(nonatomic) BOOL inlineBusy;
@property(nonatomic) NSTimeInterval lastScan;
@property(nonatomic) NSTimeInterval lastGeneration;
@property(nonatomic) NSTimeInterval contextChangedAt;
@property(nonatomic) NSUInteger inlineEpoch;

@property(nonatomic, copy) NSString *messageSummary;
@property(nonatomic, copy) NSString *generationTiming;
@property(nonatomic, copy) NSString *replyBarDiagnostics;
@property(nonatomic, strong) NSTimer *timer;
@property(nonatomic, weak) UIViewController *chat;
@property(nonatomic, weak) UINavigationController *replyPanelModal;
@property(nonatomic, weak) UIAlertController *consentAlert;
@property(nonatomic, copy) NSString *visiblePath;
@property(nonatomic, strong) UITapGestureRecognizer *settingsGesture;
@property(nonatomic, weak) UITextView *focused;
@property(nonatomic, copy) NSString *lastResult;
@property(nonatomic) NSUInteger routeEpoch;
@property(nonatomic, copy) NSString *routeSession;
@property(nonatomic, strong) UIView *attachmentEntry;
@property(nonatomic) NSTimeInterval suppressAttachmentTapUntil;
@property(nonatomic) NSUInteger attachmentTapCount;
@property(nonatomic) NSTimeInterval attachmentFirstTapAt;
@property(nonatomic, strong) NSMapTable<UIView *, NSDictionary *> *shiftedCells;
@end

@implementation RPProbe
- (void)start {
    [NSUserDefaults.standardUserDefaults setBool:NO forKey:@"rp.useBuiltin"];
    self.replyCache=[NSMutableDictionary dictionary];
    self.histories=[NSMutableDictionary dictionary]; self.inlineReplies=@[];
    self.replyBar=[[RPReplyBar alloc] initWithFrame:CGRectZero];
    __weak RPProbe *weakSelf=self;
    self.replyBar.onToggle=^(BOOL on) { [weakSelf animateInlineToggle:on]; };
    self.replyBar.onRefresh=^{ [weakSelf generateInline:YES]; };
    self.replyBar.onSettings=^{ [weakSelf settings]; };
    self.replyBar.onSpeak=^(NSString *text) { [[RPTTS shared] speakText:text]; };
    self.replyBar.onUnlock=^{ [weakSelf unlockChat]; };
    self.replyBar.onSend=^(NSString *text) { [weakSelf sendSuggestion:text]; };
    self.replyBar.onSelect=^(NSString *text) {
        RPProbe *probe=weakSelf; UIViewController *chat=probe.chat; UITextView *editor=RPComposer(chat);
        if (!probe.inlineEnabled || !RPBoundSessionMatches(probe.inlineSession,RPSession(chat),probe.inlineEpoch,probe.routeEpoch)) { [probe notice:@"会话已变化，请重新生成建议"]; return; }
        if (!editor) { [probe notice:@"请先切回微信键盘，再点击填入建议。"]; return; }
        NSString *current=RPReplyStateFingerprint([probe capture:chat][@"messages"],RPSession(chat));
        if (![current isEqual:probe.requestedFingerprint]) { [probe notice:@"上下文已变化，请换一批后再填入。"]; return; }
        if(editor.text.length) { [probe notice:@"输入框已有草稿，请先清空，避免覆盖或拼接错误。"]; return; }
        [probe writeDraft:chat editor:editor session:probe.inlineSession text:text];
    };
    self.lastResult = @"草稿：尚未测试";
    [self refreshUsage];
    self.timer = [NSTimer scheduledTimerWithTimeInterval:0.25 target:self selector:@selector(tick) userInfo:nil repeats:YES];
    [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(backgrounded) name:UIApplicationDidEnterBackgroundNotification object:nil];
    [self tick];
}
- (void)backgrounded {
    [self removeAttachmentEntry];
    UINavigationController *modal=self.replyPanelModal;
    if ([modal.viewControllers.firstObject isKindOfClass:RPStylePicker.class]) [modal dismissViewControllerAnimated:NO completion:nil];
    [self restoreMessageSpace];
    self.routeSession=nil;
    self.replyBarDiagnostics=nil;
    self.routeEpoch++; [self.inlineClient cancel]; self.inlineClient=nil; self.inlineBusy=NO;
    self.inlineEnabled=NO; self.replyBar.toggle.on=NO; self.replyBar.hidden=YES;
    [self.histories removeAllObjects]; RPMediaReset(); self.inlineReplies=@[]; self.requestedFingerprint=nil; self.contextFingerprint=nil;
}
- (void)refreshUsage {
    [self.replyBar setUsageText:nil];
}
- (void)tick {
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
    if (self.replyPanelModal || self.consentAlert) return;
    UIWindow *window = RPWindow();
    UINavigationController *chatNavigation=self.chat.navigationController;
    if (chatNavigation.transitionCoordinator) return;
    UIViewController *top = RPTop(window.rootViewController);
    if (!top || top.transitionCoordinator) return;
    // A presented assistant may temporarily detach the underlying chat view.
    // Preserve the captured route while our modal owns navigation; check again after dismissal.
    if ([top isKindOfClass:RPAssistant.class]) { [self restoreMessageSpace]; self.replyBar.hidden=YES; return; }
    if (self.settingsGesture.view != window) {
        [self.settingsGesture.view removeGestureRecognizer:self.settingsGesture];
        self.settingsGesture = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(settings)];
        self.settingsGesture.numberOfTouchesRequired = 2;
        self.settingsGesture.numberOfTapsRequired = 3;
        self.settingsGesture.cancelsTouchesInView = NO;
        [window addGestureRecognizer:self.settingsGesture];
    }
    NSMutableArray *names = [NSMutableArray array];
    for (UIViewController *vc in RPPath(window.rootViewController)) {
        NSMutableArray *children = [NSMutableArray array];
        for (UIViewController *child in RPChildren(vc)) [children addObject:NSStringFromClass(child.class)];
        [names addObject:[NSString stringWithFormat:@"%@ [%@] → {%@}", NSStringFromClass(vc.class), RPVisible(vc) ? @"可见" : @"屏外", [children componentsJoinedByString:@", "]]];
    }
    if (![top isKindOfClass:RPSettings.class] && ![top isKindOfClass:UIAlertController.class])
        self.visiblePath = [names componentsJoinedByString:@"\n"];
    // Keep the window-level entry above nested containers. Never attach to a transient child view.
    NSUInteger candidates=0;
    UIViewController *chat = RPFindChatWithCount(window,&candidates);
    if (!chat) {
        self.replyBarDiagnostics=candidates>1 ? [NSString stringWithFormat:@"未定位：%lu 个可见聊天候选，拒绝猜测会话",(unsigned long)candidates] : @"未定位：没有可见聊天候选";
        if (self.chat && top==self.chat) return;
    }
    NSString *route = RPSession(chat);
    if (self.chat != chat || ![(self.routeSession ?: @"") isEqual:(route ?: @"")]) {
        self.routeEpoch++;
        if (self.inlineBusy) { [self.inlineClient cancel]; self.inlineClient=nil; }
        self.inlineBusy=NO;
        self.inlineEnabled=route.length && [NSUserDefaults.standardUserDefaults boolForKey:[@"rp.enabled." stringByAppendingString:route]]; self.inlineSession=route; self.replyBar.toggle.on=self.inlineEnabled; self.inlineReplies=@[];
        self.contextFingerprint=nil; self.requestedFingerprint=nil; self.lastScan=0;
        NSDictionary *cached=self.replyCache[route ?: @""];
        if(cached && [cached[@"requestConfig"] isEqual:RPConfigWithStyle(RPCloudConfig(),route)]) {
            self.inlineReplies=cached[@"replies"]; self.requestedFingerprint=cached[@"context"]; self.inlineEpoch=self.routeEpoch;
            if(cached[@"records"]) self.histories[route]=cached[@"records"];
        }
        [self.replyBar showReplies:self.inlineReplies status:@"收到新消息后自动生成，也可以点换一批。" busy:NO];
    }
    self.routeSession = route;
    if (self.chat != chat) { self.chat = chat; self.focused = nil; self.messageSummary = nil; }
    UIViewController *modal = RPTop(window.rootViewController);
    BOOL actionSheet = [modal isKindOfClass:UIAlertController.class] && ((UIAlertController *)modal).preferredStyle==UIAlertControllerStyleActionSheet;
    BOOL pluginModal = [modal isKindOfClass:RPAssistant.class] || [modal isKindOfClass:RPSettings.class] || [modal isKindOfClass:RPMessagePreview.class] ||
        [modal.navigationController.viewControllers.firstObject isKindOfClass:RPSettings.class] || ([modal isKindOfClass:UIAlertController.class] && !actionSheet);
    if (!pluginModal && chat && top == chat) [self updateAttachmentEntryInWindow:window];
    else [self removeAttachmentEntry];
    [self updateInline:window modal:pluginModal];
    for (UITextView *editor in RPEditors(chat.view)) if (editor.isFirstResponder) self.focused = editor;
}
- (NSDictionary *)capture:(UIViewController *)chat { return [self capture:chat allowAutoVoice:NO]; }
- (NSDictionary *)capture:(UIViewController *)chat allowAutoVoice:(BOOL)allowAutoVoice {
    NSDictionary *snapshot=RPSnapshot(chat,allowAutoVoice);
    NSString *session=RPSession(chat);
    if (!session.length) return snapshot;
    if (!self.histories[session] && self.histories.count>=3) [self.histories removeAllObjects];
    NSArray *merged=RPMergeHistory(self.histories[session],snapshot[@"messages"],160);
    self.histories[session]=merged;
    return @{@"messages":merged,@"summary":[snapshot[@"summary"] stringByAppendingFormat:@"\n当前会话累计 %lu 条（最多160）",(unsigned long)merged.count]};
}
- (void)animateInlineToggle:(BOOL)on {
    RPReplyBar *bar=self.replyBar;
    UIWindow *window=bar.window;
    if (!window || (on && (![NSUserDefaults.standardUserDefaults boolForKey:@"rp.autoConsent"] || !RPSession(self.chat).length))) {
        [self toggleInline:on];
        return;
    }
    NSTimeInterval duration=UIAccessibilityIsReduceMotionEnabled() ? 0 : 0.24;
    [UIView transitionWithView:bar duration:duration options:UIViewAnimationOptionTransitionCrossDissolve | UIViewAnimationOptionBeginFromCurrentState animations:^{
        [self toggleInline:on];
        [self reserveMessageSpaceInWindow:window stickToBottom:YES];
        [bar setNeedsLayout];
        [bar layoutIfNeeded];
    } completion:nil];
}
- (void)toggleInline:(BOOL)on {
    NSString *session=RPSession(self.chat);
    if (session.length && (!on || [NSUserDefaults.standardUserDefaults boolForKey:@"rp.autoConsent"])) [NSUserDefaults.standardUserDefaults setBool:on forKey:[@"rp.enabled." stringByAppendingString:session]];
    if (!on) { self.replyBar.toggle.on=NO; [self.inlineClient cancel]; self.inlineClient=nil; self.inlineBusy=NO; self.inlineEnabled=NO; self.inlineReplies=@[]; self.requestedFingerprint=nil; [self.replyBar showReplies:@[] status:@"收到新消息后自动生成，也可以点换一批。" busy:NO]; return; }
    if (!session.length) { self.replyBar.toggle.on=NO; [self notice:@"暂未识别当前会话，不能开启自动建议。可在上下文面板手动生成。 "]; return; }
    if (![NSUserDefaults.standardUserDefaults boolForKey:@"rp.autoConsent"]) {
        self.replyBar.toggle.on=NO;
        UIAlertController *a=[UIAlertController alertControllerWithTitle:@"开启帮我回复" message:@"开启后，插件在本机筛选当前会话已加载的文字、图片识别文字、语音转写和链接卡片，并按需发送至设置中的模型服务。不会自动发送微信消息；长按候选可直接发送。" preferredStyle:UIAlertControllerStyleAlert];
        [a addAction:[UIAlertAction actionWithTitle:@"取消" style:UIAlertActionStyleCancel handler:nil]];
        __weak RPProbe *weakSelf=self;
        [a addAction:[UIAlertAction actionWithTitle:@"开启" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) {
            [NSUserDefaults.standardUserDefaults setBool:YES forKey:@"rp.autoConsent"];
            RPProbe *probe=weakSelf;
            if ([session isEqualToString:RPSession(probe.chat)]) [probe animateInlineToggle:YES];
        }]];
        self.consentAlert=a;
        [RPTop(RPWindow().rootViewController) presentViewController:a animated:YES completion:nil]; return;
    }
    NSDictionary *cached=self.replyCache[session ?: @""];
    if(cached && [cached[@"requestConfig"] isEqual:RPConfigWithStyle(RPCloudConfig(),session)]) {
        self.inlineReplies=cached[@"replies"]; self.requestedFingerprint=cached[@"context"];
        if(cached[@"records"]) self.histories[session]=cached[@"records"];
        [self.replyBar showReplies:self.inlineReplies status:@"点击填入 · 长按可发送" busy:NO];
    }
    self.replyBar.toggle.on=YES;
    self.inlineEnabled=YES; self.inlineEpoch=self.routeEpoch; self.inlineConfig=RPCloudConfig(); self.inlineSession=session; self.lastScan=0;
    [self generateInline:NO];
}
- (void)restoreMessageSpace {
    if ([self.reservedList isKindOfClass:UITableView.class]) {
        UITableView *table=(UITableView *)self.reservedList;
        if(table.tableFooterView==self.footerHost) table.tableFooterView=self.originalFooter;
    }
    [self.replyBar removeFromSuperview]; self.footerHost=nil; self.originalFooter=nil; self.reservedList=nil;
}
- (BOOL)reserveMessageSpaceInWindow:(UIWindow *)window stickToBottom:(BOOL)stickToBottom {
    UIView *chatView=self.chat.view;
    CGRect chatBounds=CGRectIntersection([chatView convertRect:chatView.bounds toView:window],window.bounds);
    CGFloat chatWidth=CGRectIsNull(chatBounds) ? 0 : CGRectGetWidth(chatBounds);
    NSMutableArray *queue=[NSMutableArray arrayWithObject:chatView]; UITableView *best=nil; CGFloat area=0;
    while(queue.count) { UIView *v=queue.lastObject; [queue removeLastObject];
        if (v.hidden || v.alpha<0.01) continue;
        if ([v isKindOfClass:UITableView.class] && v.window==window && chatWidth>0) {
            CGRect visible=CGRectIntersection([v convertRect:v.bounds toView:window],chatBounds);
            if (!CGRectIsNull(visible) && CGRectGetWidth(visible)>chatWidth*0.7) {
                CGFloat size=CGRectGetWidth(visible)*CGRectGetHeight(visible);
                if (size>area) { best=(UITableView *)v; area=size; }
            }
        }
        [queue addObjectsFromArray:v.subviews];
    }
    if(!best) return self.replyBar.superview==self.footerHost && self.footerHost &&
        [self.reservedList isDescendantOfView:self.chat.view];
    if(self.reservedList==best && best.tableFooterView!=self.footerHost) { [self restoreMessageSpace]; }
    if(self.reservedList!=best) { [self restoreMessageSpace]; self.reservedList=best; self.originalFooter=best.tableFooterView; }
    CGFloat originalHeight=self.originalFooter ? self.originalFooter.bounds.size.height : 0;
    CGFloat width=MAX(0,best.bounds.size.width-16);
    CGFloat height=[self.replyBar preferredHeightForWidth:width];
    BOOL changed=!self.footerHost || fabs(self.footerHost.bounds.size.height-(originalHeight+height))>0.5 || fabs(self.footerHost.bounds.size.width-best.bounds.size.width)>0.5;
    BOOL bottom=best.contentOffset.y+best.bounds.size.height>=best.contentSize.height+best.adjustedContentInset.bottom-30;
    if(!self.footerHost) self.footerHost=[UIView new];
    // UITableView owns the footer origin in content coordinates. Preserve it on polling.
    CGRect footerFrame=self.footerHost.frame;
    footerFrame.size=CGSizeMake(best.bounds.size.width,originalHeight+height);
    self.footerHost.frame=footerFrame;
    if(self.originalFooter && self.originalFooter.superview!=self.footerHost) [self.footerHost addSubview:self.originalFooter];
    if (self.replyBar.superview!=self.footerHost) [self.footerHost addSubview:self.replyBar];
    self.replyBar.frame=CGRectMake(8,originalHeight,width,height);
    if(best.tableFooterView!=self.footerHost || changed) { best.tableFooterView=self.footerHost;
        [best layoutIfNeeded];
        if ((stickToBottom || bottom) && !best.dragging && !best.decelerating) {
            CGFloat offset=MAX(-best.adjustedContentInset.top,best.contentSize.height+best.adjustedContentInset.bottom-best.bounds.size.height);
            if (fabs(best.contentOffset.y-offset)>0.5) [best setContentOffset:CGPointMake(best.contentOffset.x,offset) animated:NO];
        }
    }
    return YES;
}
- (void)updateInline:(UIWindow *)window modal:(BOOL)modal {
    [self refreshUsage];
    UITextView *editor=RPComposer(self.chat);
    BOOL hide=!self.chat || (!editor && !self.routeSession.length) || modal;
    self.replyBar.hidden=hide;
    [self.replyBar setHasTextComposer:editor!=nil];
    if (hide) {
        if (self.chat) self.replyBarDiagnostics=modal ? @"暂停：当前页面由弹窗覆盖" : [@"隐藏：" stringByAppendingString:RPMissingComposer(self.chat,self.routeSession)];
        [self restoreMessageSpace]; return;
    }
    if (![self reserveMessageSpaceInWindow:window stickToBottom:NO]) {
        self.replyBar.hidden=YES;
        self.replyBarDiagnostics=@"未挂载：未找到可见且足够宽的 UITableView 消息列表";
        return;
    }
    CGRect barRect=[self.replyBar convertRect:self.replyBar.bounds toView:self.reservedList];
    self.replyBarDiagnostics=[NSString stringWithFormat:@"已挂载：%@ · %@ · 会话%@ · %@",self.inlineEnabled ? @"建议区" : @"开启入口",
        CGRectIntersectsRect(barRect,UIEdgeInsetsInsetRect(self.reservedList.bounds,self.reservedList.adjustedContentInset)) ? @"在列表可视区" : @"不在列表可视区，请滚到底部",self.routeSession.length ? @"已识别" : @"未识别",editor ? @"文字输入框可用" : @"无文字输入框，建议仅供查看"];
    NSDictionary *config=RPCloudConfig();
    if (self.inlineEnabled && self.inlineConfig && ![config isEqual:self.inlineConfig]) {
        [self toggleInline:NO]; self.replyBar.toggle.on=NO;
        [self.replyBar showReplies:@[] status:@"配置已改变，请重新开启" busy:NO];
    }
    NSTimeInterval now=NSDate.timeIntervalSinceReferenceDate;
    NSTimeInterval scanInterval=self.inlineEnabled && !self.inlineBusy ? 0.5 : 1;
    if (now-self.lastScan>=scanInterval) {
        self.lastScan=now;
        NSDictionary *snapshot=[self capture:self.chat allowAutoVoice:!self.inlineBusy]; self.messageSummary=snapshot[@"summary"];
        NSString *context=RPReplyStateFingerprint(snapshot[@"messages"],RPSession(self.chat));
        if (![context isEqual:self.contextFingerprint]) {
            self.contextFingerprint=context; self.contextChangedAt=now;
            if (self.inlineEnabled && !self.inlineBusy) {
                if (!context.length) {
                    self.inlineReplies=@[];
                    self.requestedFingerprint=nil;
                    [self.replyBar showReplies:@[] status:@"未读到支持消息，滚动聊天后点换一批" busy:NO];
                } else if (![context isEqual:self.requestedFingerprint]) {
                    [self.replyBar showReplies:self.inlineReplies status:@"聊天已更新，正在检查是否需要刷新建议…" busy:YES];
                } else if (self.inlineReplies.count) {
                    [self.replyBar showReplies:self.inlineReplies status:@"点击填入 · 长按可发送" busy:NO];
                }
            }
        }
    }
    if (self.inlineEnabled && !self.inlineBusy && self.contextFingerprint.length && ![self.contextFingerprint isEqual:self.requestedFingerprint] && now-self.contextChangedAt>=0.25 && now-self.lastGeneration>=1) [self generateInline:NO];
}
- (void)generateInline:(BOOL)manual {
    if (!self.inlineEnabled || self.inlineBusy) return;
    UIViewController *chat=self.chat; NSString *session=RPSession(chat);
    if (!session.length || ![session isEqual:self.inlineSession]) return;
    NSTimeInterval started=NSProcessInfo.processInfo.systemUptime;
    NSArray *records=[self capture:chat][@"messages"];
    NSString *fingerprint=RPReplyStateFingerprint(records,session);
    if (!fingerprint.length) { self.inlineReplies=@[]; [self.replyBar showReplies:@[] status:@"未读到支持消息，滚动聊天后点换一批" busy:NO]; return; }
    if (!manual && [fingerprint isEqual:self.requestedFingerprint]) return;
    NSDictionary *latest=records.lastObject;
    if (!manual && !RPIsIncomingMessage(latest,session)) {
        self.requestedFingerprint=fingerprint;
        self.inlineReplies=@[];
        [self.replyBar showReplies:@[] status:@"等待对方新消息，或点换一批" busy:NO]; return;
    }
    NSTimeInterval tokenizerDuration;
    NSString *conversation=RPTimedReplyContext(records,session,&tokenizerDuration);
    NSDictionary *config=RPCloudConfig();
    NSDictionary *requestConfig=RPConfigWithStyle(config,session);
    NSDictionary *cached=self.replyCache[session];
    NSArray *cachedRecords=cached[@"records"];
    BOOL sameInput=[requestConfig isEqual:cached[@"requestConfig"]] && RPReplyInputMatches(cachedRecords.lastObject,cached[@"outgoing"],latest,conversation);
    if (!manual && self.inlineReplies.count && sameInput && [self.inlineReplies isEqual:cached[@"replies"]]) {
        self.requestedFingerprint=fingerprint; self.contextFingerprint=fingerprint; self.inlineEpoch=self.routeEpoch;
        NSMutableDictionary *updated=[cached mutableCopy];
        updated[@"context"]=fingerprint; updated[@"records"]=records;
        self.replyCache[session]=updated;
        [self.replyBar showReplies:self.inlineReplies status:@"已沿用建议，发送上下文未变。" busy:NO];
        return;
    }
    BOOL matchesPrevious=[fingerprint isEqual:cached[@"context"]] && [requestConfig isEqual:cached[@"requestConfig"]];
    NSArray *visibleReplies=manual && matchesPrevious && [self.inlineReplies isEqual:cached[@"replies"]] ? self.inlineReplies : @[];
    self.requestedFingerprint=fingerprint; self.contextFingerprint=fingerprint;
    self.lastGeneration=NSDate.timeIntervalSinceReferenceDate; self.inlineEpoch=self.routeEpoch;
    NSUInteger epoch=self.routeEpoch; self.inlineBusy=YES; self.inlineReplies=@[];
    [self.replyBar showReplies:visibleReplies status:@"正在参考当前会话和所选风格。" busy:YES];
    self.inlineConfig=config;
    NSURL *endpoint=RPGenerationURL(requestConfig[@"genBase"],[requestConfig[@"responses"] boolValue]);
    BOOL reuseSession=[endpoint.host isEqualToString:@"maas-api.antdigital.com"] || [endpoint.host isEqualToString:@"api.qnaigc.com"];
    BOOL reusedClient=reuseSession && [self.inlineClient updateReplyStyleForConfig:requestConfig];
    if (!reusedClient) {
        [self.inlineClient cancel];
        self.inlineClient=[[RPJevClient alloc] initWithConfig:requestConfig];
    }
    __weak RPJevClient *weakClient=self.inlineClient;
    __weak RPProbe *weakSelf=self;
    [self.inlineClient analyze:conversation completion:^(NSArray *replies, NSString *status) {
        RPProbe *probe=weakSelf;
        RPJevClient *client=weakClient;
        if (!probe || !client || probe.inlineClient!=client || !probe.inlineEnabled || !RPBoundSessionMatches(session,RPSession(probe.chat),epoch,probe.routeEpoch)) return;
        NSTimeInterval totalDuration=NSProcessInfo.processInfo.systemUptime-started;
        NSString *tokenizerTiming=tokenizerDuration>=0 ? [NSString stringWithFormat:@"%.1f ms",tokenizerDuration*1000] : @"未运行（无需分词）";
        NSString *apiTiming=client.apiDuration ? [NSString stringWithFormat:@"%.1f ms",client.apiDuration.doubleValue*1000] : @"未发起请求";
        probe.generationTiming=[NSString stringWithFormat:@"最近一次生成（%@）\n服务：%@ · 模型：%@ · JEV：%@\n客户端网络会话：%@\n本地选段：%lu/%lu 条 · %lu 字符（UTF-16）\nApple NLTokenizer 耗时：%@\n接口累计耗时：%@\n总耗时：%.1f ms\n%@",
            replies.count ? @"成功" : @"失败",endpoint.host ?: @"未配置",config[@"genModel"] ?: @"未配置",[config[@"judgeEnabled"] boolValue] ? @"开" : @"关",
            reusedClient ? @"沿用" : @"新建",(unsigned long)[conversation componentsSeparatedByString:@"\n"].count,
            (unsigned long)records.count,(unsigned long)conversation.length,tokenizerTiming,apiTiming,totalDuration*1000,client.generationDiagnostics ?: @"无生成请求记录"];
        NSArray *currentRecords=[probe capture:probe.chat][@"messages"];
        NSString *currentFingerprint=RPReplyStateFingerprint(currentRecords,session);
        BOOL sameContext=[currentFingerprint isEqual:fingerprint];
        NSDictionary *currentLatest=currentRecords.lastObject;
        BOOL sameLatest=RPReplyInputMatches(latest,conversation,currentLatest,conversation);
        BOOL compatibleContext=sameLatest && (sameContext || (replies.count && [conversation isEqual:RPReplyContext(currentRecords,session)]));
        BOOL sameConfig=[requestConfig isEqual:RPConfigWithStyle(RPCloudConfig(),session)];
        probe.inlineBusy=NO;
        if (!reuseSession) { [probe.inlineClient cancel]; probe.inlineClient=nil; }
        [probe refreshUsage];
        if (!compatibleContext || !sameConfig) {
            if (!sameLatest) probe.requestedFingerprint=nil;
            probe.contextFingerprint=currentFingerprint;
            probe.contextChangedAt=NSDate.timeIntervalSinceReferenceDate;
            probe.generationTiming=[probe.generationTiming stringByAppendingString:@"\n未展示：等待期间聊天或配置有变化"];
            [probe.replyBar showReplies:@[] status:sameConfig ? @"聊天已更新，已跳过旧建议。" : @"配置已更新，请按当前设置重新生成。" busy:NO];
            return;
        }
        if (replies.count) {
            probe.requestedFingerprint=currentFingerprint;
            probe.contextFingerprint=currentFingerprint;
            probe.inlineReplies=replies;
            if(probe.replyCache.count>=20 && !probe.replyCache[session]) [probe.replyCache removeAllObjects];
            probe.replyCache[session]=@{@"replies":replies,@"context":currentFingerprint,@"outgoing":conversation,@"requestConfig":requestConfig,@"records":currentRecords};
        }
        if (replies.count) [probe.replyBar showReplies:replies status:status busy:NO];
        else if (visibleReplies.count) {
            probe.inlineReplies=visibleReplies;
            [probe.replyBar showRefreshFailureKeepingReplies:visibleReplies];
        }
        else [probe.replyBar showGenerationFailure:status];
    }];
}
- (void)sendSuggestion:(NSString *)text {
    UIViewController *chat=self.chat; UITextView *editor=RPComposer(chat); NSString *session=RPSession(chat); NSUInteger epoch=self.routeEpoch;
    if (!self.inlineEnabled || !RPBoundSessionMatches(self.inlineSession,session,self.inlineEpoch,epoch)) return;
    if (!editor) { [self notice:@"请先切回微信键盘，再长按发送建议。"]; return; }
    if (![self canFill:chat editor:editor session:session]) return;
    if(editor.text.length) { [self notice:@"已有草稿，请先处理后再发送建议。"]; return; }
    NSString *context=RPReplyStateFingerprint([self capture:chat][@"messages"],session);
    if(![context isEqual:self.requestedFingerprint]) { [self notice:@"聊天已更新，请换一批后再发送。"]; return; }
    BOOL wasFocused=editor.isFirstResponder;
    [self writeDraft:chat editor:editor session:session text:text];
    __weak RPProbe *weakSelf=self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,150*NSEC_PER_MSEC),dispatch_get_main_queue(), ^{
        RPProbe *p=weakSelf;
        if(!p || p.routeEpoch!=epoch || ![p canFill:chat editor:editor session:session] || ![editor.text isEqual:text]) return;
        NSMutableArray *queue=[NSMutableArray arrayWithObject:chat.view]; NSMutableArray *matches=[NSMutableArray array];
        while(queue.count) { UIView *v=queue.lastObject; [queue removeLastObject];
            if(v==p.replyBar) continue;
            if([v isKindOfClass:UIButton.class] && !v.hidden && v.alpha>0.1 && v.window && ((UIButton *)v).enabled) {
                UIButton *button=(UIButton *)v;
                if([button.currentTitle isEqual:@"发送"] || [button.accessibilityLabel isEqual:@"发送"]) [matches addObject:button];
            } [queue addObjectsFromArray:v.subviews];
        }
        if(matches.count==1) { [(UIButton *)matches.firstObject sendActionsForControlEvents:UIControlEventTouchUpInside]; [p.replyBar showReplies:@[] status:@"已触发微信发送，请核对发送结果" busy:NO]; p.inlineReplies=@[]; }
        else if (matches.count==0 && editor.returnKeyType==UIReturnKeySend &&
                 [editor.delegate respondsToSelector:@selector(textView:shouldChangeTextInRange:replacementText:)]) {
            // Invoke the same delegate event as the keyboard Return key. Never insert a newline
            // ourselves and never try a second send path after handing this event to WeChat.
            id<UITextViewDelegate> delegate=editor.delegate;
            BOOL allowsNewline=[delegate textView:editor shouldChangeTextInRange:NSMakeRange(editor.text.length,0) replacementText:@"\n"];
            p.inlineReplies=@[];
            [p.replyBar showReplies:@[] status:allowsNewline ? @"微信未接管发送键，草稿已保留，请手动发送" : @"已交给微信发送键处理，请核对消息是否发出" busy:NO];
        }
        else [p notice:@"已填入草稿；未识别微信发送控件或发送键，请手动发送。"];
        if(!wasFocused && p.routeEpoch==epoch) [editor resignFirstResponder];
    });
}


// Telegram robot emoji style icon, drawn in code (no image assets).
// Frame params: head scaleX, face shiftX, tilt degrees, eye open (1/0),
// mouth (0 teeth, 1 small o, 2 grin, 3 smile, 4 flat line), antenna ball scale, bob Y.
static UIImage *RPRobotIconFrame(NSInteger frame) {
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

static NSArray<UIImage *> *RPRobotIconFrames(void) {
    static NSArray<UIImage *> *frames;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableArray<UIImage *> *images = [NSMutableArray array];
        for (NSInteger i = 0; i < 18; i++) [images addObject:RPRobotIconFrame(i)];
        frames = [images copy];
    });
    return frames;
}

#pragma mark - Attachment panel entry (5th slot, before 问小微)

- (void)removeAttachmentEntry {
    [(UIImageView *)[self.attachmentEntry viewWithTag:2] stopAnimating];
    [self.attachmentEntry removeFromSuperview];
    self.attachmentEntry = nil;
    // Restore any WeChat cells we shifted right, if they are still where we left them.
    for (UIView *cell in self.shiftedCells.keyEnumerator.allObjects) {
        NSDictionary *info = [self.shiftedCells objectForKey:cell];
        if (fabs(cell.frame.origin.x - [info[@"shiftedX"] doubleValue]) < 1) {
            CGRect frame = cell.frame;
            frame.origin.x = [info[@"originalX"] doubleValue];
            cell.frame = frame;
        }
    }
    [self.shiftedCells removeAllObjects];
}

- (UIView *)attachmentEntryView {
    if (self.attachmentEntry) {
        UIImageView *icon = (UIImageView *)[self.attachmentEntry viewWithTag:2];
        if (!icon.isAnimating) [icon startAnimating];
        return self.attachmentEntry;
    }
    UIView *entry = [UIView new];
    entry.tag = 0x5250;
    entry.accessibilityLabel = @"回复助手";
    entry.accessibilityTraits = UIAccessibilityTraitButton;
    UIImageView *icon = [[UIImageView alloc] initWithImage:RPRobotIconFrames().firstObject];
    icon.tag = 2;
    icon.userInteractionEnabled = NO;
    icon.contentMode = UIViewContentModeScaleAspectFit;
    icon.animationImages = RPRobotIconFrames();
    icon.animationDuration = 3.6;
    icon.animationRepeatCount = 0;
    [icon startAnimating];
    [entry addSubview:icon];
    UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
    button.tag = 4;
    button.accessibilityLabel = @"回复助手";
    [button addTarget:self action:@selector(attachmentEntryTapped) forControlEvents:UIControlEventTouchUpInside];
    UILongPressGestureRecognizer *longPress = [[UILongPressGestureRecognizer alloc]
        initWithTarget:self action:@selector(attachmentEntryLongPressed:)];
    longPress.minimumPressDuration = 0.5;
    [button addGestureRecognizer:longPress];
    [entry addSubview:button];
    self.attachmentEntry = entry;
    return entry;
}

- (void)attachmentEntryLongPressed:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    // Suppress the TouchUpInside that fires when the finger lifts after a long press.
    self.suppressAttachmentTapUntil = NSDate.timeIntervalSinceReferenceDate + 1.0;
    self.attachmentTapCount = 0;
    [self removeAttachmentEntry];
    [self.focused resignFirstResponder];
    [self.chat.view endEditing:YES];
    __weak RPProbe *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakSelf settings];
    });
}

- (void)attachmentEntryTapped {
    // Triple tap within 0.8s silently toggles AI suggestions; single and
    // double taps do nothing. Long press still opens settings.
    NSTimeInterval now = NSDate.timeIntervalSinceReferenceDate;
    if (now < self.suppressAttachmentTapUntil) { self.attachmentTapCount = 0; return; }
    if (self.attachmentTapCount == 0 || now - self.attachmentFirstTapAt > 0.8) {
        self.attachmentTapCount = 1;
        self.attachmentFirstTapAt = now;
        return;
    }
    self.attachmentTapCount += 1;
    if (self.attachmentTapCount < 3) return;
    self.attachmentTapCount = 0;
    BOOL on = !self.inlineEnabled;
    // Silent: never trigger the consent alert or notices from here.
    if (on && (![NSUserDefaults.standardUserDefaults boolForKey:@"rp.autoConsent"] ||
               !RPSession(self.chat).length)) return;
    [self removeAttachmentEntry];
    [self.focused resignFirstResponder];
    [self.chat.view endEditing:YES];
    __weak RPProbe *weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [weakSelf animateInlineToggle:on];
    });
}

- (UIView *)attachmentCellForLabel:(UIView *)label rowHeight:(CGFloat)rowHeight window:(UIWindow *)window {
    UIView *cell = label;
    while (cell.superview && cell.superview != window &&
           cell.superview.bounds.size.width < window.bounds.size.width * 0.6 &&
           cell.superview.bounds.size.height < rowHeight * 1.8) {
        cell = cell.superview;
    }
    return cell;
}

- (void)shiftAttachmentCellForLabel:(UIView *)label expectedCenterX:(CGFloat)expectedCenterX
                        columnWidth:(CGFloat)columnWidth rowHeight:(CGFloat)rowHeight window:(UIWindow *)window {
    if (!label) return;
    UIView *cell = [self attachmentCellForLabel:label rowHeight:rowHeight window:window];
    if (!cell.superview) return;
    if (!self.shiftedCells)
        self.shiftedCells = [NSMapTable mapTableWithKeyOptions:NSPointerFunctionsWeakMemory
                                                  valueOptions:NSPointerFunctionsStrongMemory];
    NSDictionary *info = [self.shiftedCells objectForKey:cell];
    if (info) {
        // WeChat layout passes may reset the frame; re-apply the shift every scan.
        CGFloat targetX = [info[@"originalX"] doubleValue] + columnWidth;
        if (fabs(cell.frame.origin.x - targetX) > 0.5) {
            CGRect frame = cell.frame;
            frame.origin.x = targetX;
            cell.frame = frame;
            [self.shiftedCells setObject:@{@"originalX": info[@"originalX"], @"shiftedX": @(targetX)} forKey:cell];
        }
        return;
    }
    CGPoint center = [label convertPoint:CGPointMake(label.bounds.size.width / 2, label.bounds.size.height / 2) toView:window];
    if (fabs(center.x - expectedCenterX) > columnWidth * 0.6) return;
    CGFloat originalX = cell.frame.origin.x;
    CGRect frame = cell.frame;
    frame.origin.x = originalX + columnWidth;
    cell.frame = frame;
    [self.shiftedCells setObject:@{@"originalX": @(originalX), @"shiftedX": @(frame.origin.x)} forKey:cell];
}

- (void)updateAttachmentEntryInWindow:(UIWindow *)window {
    if (!window) { [self removeAttachmentEntry]; return; }
    // Only visible labels in the bottom half count; hidden/offscreen copies of the
    // panel exist in the window and must never anchor the entry.
    NSSet<NSString *> *wanted = [NSSet setWithObjects:@"照片", @"拍摄", @"视频通话", @"位置", @"问小微", @"收藏", nil];
    NSMutableDictionary<NSString *, UIView *> *labels = [NSMutableDictionary dictionary];
    NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:window];
    NSUInteger visited = 0;
    while (stack.count && visited++ < 8000) {
        UIView *view = stack.lastObject;
        [stack removeLastObject];
        if (view == self.attachmentEntry || view == self.replyBar) continue;
        if (view != window && (view.hidden || view.alpha < 0.05)) continue;
        NSString *text = nil;
        if ([view isKindOfClass:UILabel.class]) text = ((UILabel *)view).text;
        else if ([view isKindOfClass:UIButton.class]) text = ((UIButton *)view).currentTitle;
        if (!text.length) text = view.accessibilityLabel;
        if (text.length && [wanted containsObject:text] && view.bounds.size.width > 10) {
            CGRect rect = [view convertRect:view.bounds toView:window];
            if (CGRectGetMidY(rect) > window.bounds.size.height * 0.45 &&
                CGRectGetMidY(rect) < window.bounds.size.height &&
                CGRectGetMidX(rect) > 0 && CGRectGetMidX(rect) < window.bounds.size.width) {
                UIView *old = labels[text];
                if (!old || CGRectGetMidY(rect) > CGRectGetMidY([old convertRect:old.bounds toView:window]))
                    labels[text] = view;
            }
        }
        [stack addObjectsFromArray:view.subviews];
    }
    UIView *firstLabel = labels[@"照片"];
    UIView *secondLabel = labels[@"拍摄"];
    if (!firstLabel || !secondLabel || (!labels[@"问小微"] && !labels[@"收藏"])) {
        [self removeAttachmentEntry];
        return;
    }
    CGPoint firstCenter = [firstLabel convertPoint:CGPointMake(firstLabel.bounds.size.width / 2, firstLabel.bounds.size.height / 2) toView:window];
    CGPoint secondCenter = [secondLabel convertPoint:CGPointMake(secondLabel.bounds.size.width / 2, secondLabel.bounds.size.height / 2) toView:window];
    CGFloat columnWidth = fabs(secondCenter.x - firstCenter.x);
    if (columnWidth < 40 || columnWidth > 160) columnWidth = window.bounds.size.width / 4;
    CGFloat rowHeight = columnWidth * 1.3;

    // Entry takes slot 5 (row 2, column 1); 问小微 and 收藏 each move one column right.
    [self shiftAttachmentCellForLabel:labels[@"收藏"] expectedCenterX:firstCenter.x + columnWidth
                          columnWidth:columnWidth rowHeight:rowHeight window:window];
    [self shiftAttachmentCellForLabel:labels[@"问小微"] expectedCenterX:firstCenter.x
                          columnWidth:columnWidth rowHeight:rowHeight window:window];

    UIView *entry = [self attachmentEntryView];
    CGFloat iconSize = MIN(columnWidth - 28, 64);
    CGFloat entryY = firstCenter.y + rowHeight - (6 + iconSize + 6 + 10);
    entry.frame = CGRectMake(firstCenter.x - columnWidth / 2, entryY, columnWidth, rowHeight);
    // No name label: icon alone, vertically centered in the cell's icon area
    // (aligned with 问小微's icon), entry keeps the full row height as tap area.
    [entry viewWithTag:2].frame = CGRectMake((columnWidth - iconSize) / 2, 6, iconSize, iconSize);
    [entry viewWithTag:4].frame = entry.bounds;
    if (entry.superview != window) [window addSubview:entry];
    [window bringSubviewToFront:entry];
}

- (void)presentSettingsForUnlock:(BOOL)unlock {
    [self removeAttachmentEntry];
    if (self.replyPanelModal) return;
    UIViewController *presenter = RPTop(RPWindow().rootViewController);
    if (!presenter || [presenter isKindOfClass:RPAssistant.class] || [presenter isKindOfClass:UIAlertController.class] || [presenter isKindOfClass:RPSettings.class] ||
        [presenter.navigationController.viewControllers.firstObject isKindOfClass:RPSettings.class]) return;
    RPSettings *settings = [[RPSettings alloc] initWithStyle:UITableViewStyleInsetGrouped];
    settings.edgesForExtendedLayout=UIRectEdgeNone;
    settings.session=RPSession(self.chat);
    __weak RPProbe *weakSelf=self;
    settings.onContext=^(UIViewController *presenter) { [weakSelf readMessagesFrom:presenter]; };
    settings.latestReply=^NSString *{
        RPProbe *probe=weakSelf;
        if ([probe.inlineReplies.firstObject isKindOfClass:NSString.class]) return probe.inlineReplies.firstObject;
        NSDictionary *cached=probe.replyCache[probe.inlineSession ?: @""];
        NSArray *cachedReplies=cached[@"replies"];
        return [cachedReplies.firstObject isKindOfClass:NSString.class] ? cachedReplies.firstObject : nil;
    };
    settings.onStyleChanged=^(__unused NSString *name) {
        RPProbe *probe=weakSelf; if (!probe) return;
        probe.inlineReplies=@[];
        [probe.replyBar showReplies:@[] status:@"已切换回复风格，点「换一批」生成新建议。" busy:NO];
    };
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:settings];
    UINavigationBarAppearance *appearance=[UINavigationBarAppearance new];
    [appearance configureWithOpaqueBackground];
    appearance.backgroundColor=UIColor.systemGroupedBackgroundColor;
    nav.navigationBar.standardAppearance=appearance;
    nav.navigationBar.scrollEdgeAppearance=appearance;
    nav.navigationBar.translucent=NO;
    nav.modalPresentationStyle=UIModalPresentationFullScreen;
    if(unlock) settings.title=@"自定义服务";
    self.replyPanelModal=nav;
    [presenter presentViewController:nav animated:YES completion:nil];
}
- (void)settings { [self presentSettingsForUnlock:NO]; }
- (void)unlockChat { [self presentSettingsForUnlock:YES]; }

- (void)open {
    UIViewController *top = RPTop(RPWindow().rootViewController);
    if ([top isKindOfClass:RPAssistant.class] || [top isKindOfClass:RPMessagePreview.class] || [top isKindOfClass:UIAlertController.class] || [top isKindOfClass:RPSettings.class] ||
        [top.navigationController.viewControllers.firstObject isKindOfClass:RPSettings.class]) return;
    UIViewController *chat = RPFindChat(RPWindow());
    if (!chat) { [self settings]; return; }
    self.chat = chat;
    [self assistant:chat];
}
- (void)assistant:(UIViewController *)chat {
    if (chat.presentedViewController) return;
    NSString *session = RPSession(chat);
    NSDictionary *snapshot = [self capture:chat]; self.messageSummary = snapshot[@"summary"];
    NSString *conversation=RPReplyContext(snapshot[@"messages"],session);
    RPAssistant *assistant = [[RPAssistant alloc] initWithStyle:UITableViewStyleInsetGrouped];
    assistant.conversation = conversation;
    assistant.session = session;
    assistant.status = conversation.length ? @"请核对上下文和发言人，必要时修改，再点生成建议。" : @"未读到聊天文字，可以手动输入对方消息后生成。";
    if (!session.length) assistant.status = [assistant.status stringByAppendingString:@" 会话标识未知，本次候选仅提供复制。"];
    if (![(self.routeSession ?: @"") isEqual:(session ?: @"")]) self.routeEpoch++;
    self.routeSession = session;
    NSUInteger epoch = self.routeEpoch;
    __weak RPProbe *weakSelf = self;
    __weak UIViewController *weakChat = chat;
    __weak UITextView *weakEditor = RPComposer(chat);
    assistant.onSelect = ^(NSString *reply) {
        RPProbe *probe = weakSelf; UIViewController *expected = weakChat; UITextView *editor = weakEditor;
        if (!probe) return;
        if (!RPBoundSessionMatches(session,RPSession(expected),epoch,probe.routeEpoch) || UIApplication.sharedApplication.applicationState != UIApplicationStateActive ||
            ![probe canFill:expected editor:editor session:session]) {
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"本次不自动回填" message:@"会话标识未知、页面已变化或输入框已变化。可复制候选后手动粘贴。" preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"复制候选" style:UIAlertActionStyleDefault handler:^(__unused UIAlertAction *action) { UIPasteboard.generalPasteboard.string = reply; }]];
            [alert addAction:[UIAlertAction actionWithTitle:@"关闭" style:UIAlertActionStyleCancel handler:nil]];
            UIViewController *presenter = RPTop(RPWindow().rootViewController);
            if (presenter && ![presenter isKindOfClass:UIAlertController.class]) [presenter presentViewController:alert animated:YES completion:nil];
            return;
        }
        [probe writeDraft:expected editor:editor session:session text:reply];
    };
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:assistant];
    nav.modalInPresentation = YES;
    [chat presentViewController:nav animated:YES completion:nil];
}
- (void)readMessagesFrom:(UIViewController *)presenter {
    UIViewController *chat = RPFindChat(RPWindow()) ?: self.chat;
    if (!chat) return;
    if (!presenter && chat.presentedViewController) return;
    NSString *session = RPSession(chat);
    NSDictionary *snapshot = [self capture:chat];
    self.messageSummary = snapshot[@"summary"];
    NSString *outgoing=RPReplyContext(snapshot[@"messages"],session);
    NSMutableString *preview = [NSMutableString stringWithFormat:@"【本次将发送】\n按当前聊天内容预览；生成前消息若有变化，会重新筛选。\n\n%@\n\n【本机已读取的消息】\n会话标识：%@\n当前会话已加载并累积的支持消息，最多160条；不是完整历史。退出后台清空。\n%@\n\n", outgoing.length ? outgoing : @"暂无可用上下文",session ?: @"未识别",snapshot[@"summary"]];
    NSDateFormatter *format = [NSDateFormatter new]; format.dateFormat = @"MM-dd HH:mm:ss";
    for (NSDictionary *record in snapshot[@"messages"]) {
        if (!RPMessageHasContext(record)) continue;
        NSString *role = @"角色未知";
        BOOL group = [session hasSuffix:@"@chatroom"];
        if (session.length) role = [record[@"from"] isEqual:session] ? @"对方" : @"我";
        if (group && [record[@"from"] isEqual:session]) role = [NSString stringWithFormat:@"群成员 %@", [record[@"sender"] length] ? record[@"sender"] : @"未知"];
        NSString *stamp = [record[@"time"] unsignedLongLongValue] ? [format stringFromDate:[NSDate dateWithTimeIntervalSince1970:[record[@"time"] doubleValue]]] : @"时间未知";
        [preview appendFormat:@"[%@] %@\n%@\n\n",stamp,role,record[@"text"]];
    }
    if (![snapshot[@"messages"] count]) [preview appendString:@"尚未读取到文字消息。请关闭预览，在聊天中上下滚动加载消息后重试；如仍为空，请在聊天中继续滚动加载。"];
    RPMessagePreview *vc = [RPMessagePreview new]; vc.previewText = preview;
    if (presenter.navigationController) { [presenter.navigationController pushViewController:vc animated:YES]; return; }
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    self.replyPanelModal=nav;
    [chat presentViewController:nav animated:YES completion:nil];
}
- (void)notice:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"验证结果" message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleDefault handler:nil]];
    [self.chat presentViewController:alert animated:YES completion:nil];
}
- (BOOL)canFill:(UIViewController *)expected editor:(UITextView *)editor session:(NSString *)session {
    if (!expected || !editor || self.chat != expected || !RPVisible(expected) ||
        RPFindChat(expected.view.window) != expected ||
        RPComposer(expected) != editor || !RPEditor(editor, expected.view) ||
        expected.presentedViewController || expected.navigationController.presentedViewController) return NO;
    UIViewController *top = RPTop(expected.view.window.rootViewController);
    if ([top isKindOfClass:RPAssistant.class] || [top isKindOfClass:RPMessagePreview.class] || [top isKindOfClass:UIAlertController.class] || [top isKindOfClass:RPSettings.class] ||
        [top.navigationController.viewControllers.firstObject isKindOfClass:RPSettings.class]) return NO;
    NSString *current = RPSession(expected);
    return session.length ? [session isEqualToString:current] : !current.length;
}
- (void)writeDraft:(UIViewController *)expected editor:(UITextView *)editor session:(NSString *)session text:(NSString *)sample {
    if (![self canFill:expected editor:editor session:session]) {
        self.lastResult = @"草稿：已阻止，确认后页面或输入框发生变化";
        [self notice:self.lastResult]; return;
    }
    self.focused = editor;
    NSString *before = editor.text ?: @"";
    if (![editor becomeFirstResponder]) { self.lastResult = @"草稿：输入框无法获取焦点"; [self notice:self.lastResult]; return; }
    editor.selectedRange = NSMakeRange(before.length, 0);
    [editor insertText:sample];
    BOOL matches = [editor.text isEqualToString:[before stringByAppendingString:sample]];
    self.lastResult = matches ? @"草稿：文本回读一致；请检查是否可编辑、发送按钮及切换会话后的保留情况" : @"草稿：回读不一致，请检查输入框";
    os_log(OS_LOG_DEFAULT, "XQReplyProbe draft readback: %{public}s", matches ? "matched" : "mismatch");
    if (!matches) { [self notice:self.lastResult]; return; }
    UILabel *toast = [UILabel new];
    toast.text = @"已填入草稿";
    toast.textAlignment = NSTextAlignmentCenter;
    toast.textColor = UIColor.whiteColor;
    toast.backgroundColor = [UIColor colorWithWhite:0.15 alpha:0.9];
    toast.layer.cornerRadius = 10; toast.clipsToBounds = YES;
    UIWindow *window = expected.view.window;
    toast.frame = CGRectMake((window.bounds.size.width - 150) / 2, window.safeAreaInsets.top + 65, 150, 38);
    toast.userInteractionEnabled = NO;
    [window addSubview:toast];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [toast removeFromSuperview]; });
}

@end

__attribute__((constructor)) static void RPInitialize(void) {
    @autoreleasepool {
        dispatch_async(dispatch_get_main_queue(), ^{
            Class chatClass=NSClassFromString(@"BaseMsgContentViewController");
            if (![chatClass isSubclassOfClass:UIViewController.class] || !NSClassFromString(@"CMessageWrap")) {
                os_log_info(OS_LOG_DEFAULT, "XQReplyProbe %{public}@ skipped: WeChat runtime not recognized", RPVersion);
                return;
            }
            os_log(OS_LOG_DEFAULT, "XQReplyProbe %{public}@ constructor loaded", RPVersion);
            static RPProbe *probe;
            probe = [RPProbe new];
            [probe start];
        });
    }
}
