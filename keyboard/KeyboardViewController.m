#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <dlfcn.h>

static NSString *const kGroupID = @"group.com.onllineshop.voicekb";
static NSString *const kPendingTextKey = @"pendingText";
static NSString *const kRecordRequestKey = @"recordRequest";
static NSString *const kHostBundleKey = @"hostBundle";
static NSString *const kStartNotification = @"com.onllineshop.voicekb.start";
static NSString *const kStopNotification = @"com.onllineshop.voicekb.stop";
static NSString *const kStartedNotification = @"com.onllineshop.voicekb.started";

static NSString *FrontmostBundle(void) {
    void *h = dlopen("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices", RTLD_LAZY);
    if (!h) return nil;
    typedef NSString *(*FrontFn)(void);
    FrontFn fn = (FrontFn)dlsym(h, "SBSCopyFrontmostApplicationDisplayIdentifier");
    if (fn) return fn();
    return nil;
}

static BOOL LaunchBundle(NSString *bundleID) {
    if (bundleID.length == 0) return NO;
    void *h = dlopen("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices", RTLD_LAZY);
    if (h) {
        typedef int (*LaunchFn)(NSString *, NSDictionary *, NSDictionary *, BOOL);
        LaunchFn fn = (LaunchFn)dlsym(h, "SBSLaunchApplicationWithIdentifierAndLaunchOptions");
        if (fn) {
            int r = fn(bundleID, nil, nil, NO);
            if (r == 0) return YES;
        }
    }
    Class wsClass = NSClassFromString(@"LSApplicationWorkspace");
    if (wsClass) {
        id ws = ((id (*)(id, SEL))objc_msgSend)(wsClass, sel_registerName("defaultWorkspace"));
        if (ws) {
            BOOL ok = ((BOOL (*)(id, SEL, id))objc_msgSend)(ws, sel_registerName("openApplicationWithBundleID:"), bundleID);
            if (ok) return YES;
        }
    }
    return NO;
}

@class KeyboardViewController;
static void KeyboardDarwinCallback(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    KeyboardViewController *vc = (__bridge KeyboardViewController *)observer;
    dispatch_async(dispatch_get_main_queue(), ^{
        [vc appStartedListening];
    });
}

@interface KeyboardViewController : UIInputViewController
@property (nonatomic, strong) UIButton *micButton;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) NSMutableArray<UIButton *> *keyButtons;
@property (nonatomic, strong) NSMutableArray<NSString *> *keyValues;
@property (nonatomic, assign) NSInteger mode;
@property (nonatomic, assign) BOOL shift;
@property (nonatomic, assign) BOOL listening;
@property (nonatomic, assign) BOOL appAck;
@property (nonatomic, strong) NSTimer *pollTimer;
@property (nonatomic, strong) NSTimer *fallbackTimer;
@property (nonatomic, copy) NSString *lastPaste;
@property (nonatomic, assign) BOOL observerInstalled;
- (void)appStartedListening;
@end

@implementation KeyboardViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithRed:0.78 green:0.80 blue:0.84 alpha:1.0];
    self.mode = 0;
    self.shift = NO;
    self.keyButtons = [NSMutableArray array];
    self.keyValues = [NSMutableArray array];

    self.micButton = [UIButton buttonWithType:UIButtonTypeCustom];
    [self.micButton setTitle:@"🎤 Голос" forState:UIControlStateNormal];
    [self.micButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    self.micButton.titleLabel.font = [UIFont boldSystemFontOfSize:19];
    self.micButton.backgroundColor = [UIColor colorWithRed:0.16 green:0.52 blue:0.96 alpha:1.0];
    self.micButton.layer.cornerRadius = 9;
    [self.micButton addTarget:self action:@selector(micTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.micButton];

    self.statusLabel = [[UILabel alloc] init];
    self.statusLabel.text = @"Нажмите 🎤 и говорите по-русски";
    self.statusLabel.textColor = [UIColor whiteColor];
    self.statusLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    self.statusLabel.textAlignment = NSTextAlignmentLeft;
    self.statusLabel.adjustsFontSizeToFitWidth = YES;
    self.statusLabel.minimumScaleFactor = 0.7;
    [self.view addSubview:self.statusLabel];

    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), (__bridge const void *)(self), KeyboardDarwinCallback, (__bridge CFStringRef)kStartedNotification, NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    self.observerInstalled = YES;

    [self rebuildKeys];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self startPolling];
    [self pollTick];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.pollTimer invalidate];
    self.pollTimer = nil;
}

- (void)dealloc {
    if (self.observerInstalled) {
        CFNotificationCenterRemoveObserver(CFNotificationCenterGetDarwinNotifyCenter(), (__bridge const void *)(self), (__bridge CFStringRef)kStartedNotification, NULL);
    }
}

- (void)updateMicButton {
    if (self.listening) {
        [self.micButton setTitle:@"⏹ Стоп" forState:UIControlStateNormal];
        self.micButton.backgroundColor = [UIColor colorWithRed:0.86 green:0.22 blue:0.22 alpha:1.0];
    } else {
        [self.micButton setTitle:@"🎤 Голос" forState:UIControlStateNormal];
        self.micButton.backgroundColor = [UIColor colorWithRed:0.16 green:0.52 blue:0.96 alpha:1.0];
    }
}

- (NSArray<NSArray<NSString *> *> *)rowsForMode {
    if (self.mode == 0) {
        return @[
            @[@"й",@"ц",@"у",@"к",@"е",@"н",@"г",@"ш",@"щ",@"з",@"х",@"ъ"],
            @[@"ф",@"ы",@"в",@"а",@"п",@"р",@"о",@"л",@"д",@"ж",@"э"],
            @[@"@shift",@"я",@"ч",@"с",@"м",@"и",@"т",@"ь",@"б",@"ю",@"@back"],
            @[@"@mode",@"@globe",@"@comma",@"@space",@"@dot",@"@return"]
        ];
    } else if (self.mode == 1) {
        return @[
            @[@"q",@"w",@"e",@"r",@"t",@"y",@"u",@"i",@"o",@"p"],
            @[@"a",@"s",@"d",@"f",@"g",@"h",@"j",@"k",@"l"],
            @[@"@shift",@"z",@"x",@"c",@"v",@"b",@"n",@"m",@"@back"],
            @[@"@mode",@"@globe",@"@comma",@"@space",@"@dot",@"@return"]
        ];
    }
    return @[
        @[@"1",@"2",@"3",@"4",@"5",@"6",@"7",@"8",@"9",@"0"],
        @[@"-",@"/",@":",@";",@"(",@")",@"₽",@"&",@"@",@"\""],
        @[@"@mode",@"@globe",@"@space",@"@back",@"@return"]
    ];
}

- (NSString *)titleForKey:(NSString *)key {
    if ([key isEqualToString:@"@shift"]) return @"⇧";
    if ([key isEqualToString:@"@back"]) return @"⌫";
    if ([key isEqualToString:@"@mode"]) {
        if (self.mode == 0) return @"123";
        if (self.mode == 1) return @"RU";
        return @"EN";
    }
    if ([key isEqualToString:@"@globe"]) return @"🌐";
    if ([key isEqualToString:@"@space"]) return @"Пробел";
    if ([key isEqualToString:@"@return"]) return @"↵";
    if ([key isEqualToString:@"@comma"]) return @",";
    if ([key isEqualToString:@"@dot"]) return @".";
    return self.shift ? [key uppercaseString] : key;
}

- (CGFloat)weightForKey:(NSString *)key {
    if ([key isEqualToString:@"@space"]) return 4.8;
    if ([key isEqualToString:@"@return"]) return 1.7;
    if ([key isEqualToString:@"@shift"] || [key isEqualToString:@"@back"] || [key isEqualToString:@"@mode"]) return 1.45;
    if ([key isEqualToString:@"@globe"]) return 1.25;
    return 1.0;
}

- (BOOL)isSpecialKey:(NSString *)key {
    return [key hasPrefix:@"@"];
}

- (void)rebuildKeys {
    for (UIButton *b in self.keyButtons) [b removeFromSuperview];
    [self.keyButtons removeAllObjects];
    [self.keyValues removeAllObjects];

    NSArray<NSArray<NSString *> *> *rows = [self rowsForMode];
    for (NSArray<NSString *> *row in rows) {
        for (NSString *key in row) {
            UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
            NSString *title = [self titleForKey:key];
            [b setTitle:title forState:UIControlStateNormal];
            BOOL special = [self isSpecialKey:key];
            [b setTitleColor:[UIColor blackColor] forState:UIControlStateNormal];
            b.titleLabel.font = [UIFont systemFontOfSize:special ? 17 : 24 weight:special ? UIFontWeightMedium : UIFontWeightRegular];
            b.titleLabel.adjustsFontSizeToFitWidth = YES;
            b.titleLabel.minimumScaleFactor = 0.6;
            b.backgroundColor = special ? [UIColor colorWithWhite:0.69 alpha:1.0] : [UIColor colorWithWhite:0.99 alpha:1.0];
            b.layer.cornerRadius = 6;
            b.layer.shadowColor = [UIColor blackColor].CGColor;
            b.layer.shadowOpacity = 0.25;
            b.layer.shadowOffset = CGSizeMake(0, 1);
            b.layer.shadowRadius = 0;
            b.tag = self.keyValues.count;
            [b addTarget:self action:@selector(keyTapped:) forControlEvents:UIControlEventTouchUpInside];
            [self.view addSubview:b];
            [self.keyButtons addObject:b];
            [self.keyValues addObject:key];
        }
    }
    [self.view setNeedsLayout];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat w = self.view.bounds.size.width;
    CGFloat h = self.view.bounds.size.height;
    CGFloat topH = 44.0;
    CGFloat pad = 4.0;
    CGFloat gap = 5.0;

    UIView *bar = [self.view viewWithTag:9001];
    if (!bar) {
        bar = [[UIView alloc] init];
        bar.tag = 9001;
        bar.backgroundColor = [UIColor colorWithRed:0.10 green:0.14 blue:0.22 alpha:1.0];
        bar.userInteractionEnabled = NO;
        [self.view insertSubview:bar atIndex:0];
    }
    bar.frame = CGRectMake(0, 0, w, topH);
    self.micButton.frame = CGRectMake(8, 5, 132, topH - 10);
    self.statusLabel.frame = CGRectMake(150, 0, w - 150 - 8, topH);

    NSArray<NSArray<NSString *> *> *rows = [self rowsForMode];
    NSInteger rowCount = rows.count;
    CGFloat keyTop = topH + gap;
    CGFloat rowH = (h - keyTop - gap - gap * (rowCount - 1)) / (CGFloat)rowCount;
    NSInteger idx = 0;
    for (NSInteger r = 0; r < rowCount; r++) {
        NSArray<NSString *> *row = rows[r];
        CGFloat totalWeight = 0;
        for (NSString *key in row) totalWeight += [self weightForKey:key];
        CGFloat avail = w - pad * 2 - gap * (row.count - 1);
        CGFloat x = pad;
        CGFloat y = keyTop + r * (rowH + gap);
        for (NSString *key in row) {
            if (idx < self.keyButtons.count) {
                UIButton *b = self.keyButtons[idx];
                CGFloat kw = avail * [self weightForKey:key] / totalWeight;
                b.frame = CGRectMake(x, y, kw, rowH);
                x += kw + gap;
            }
            idx++;
        }
    }
}

- (void)keyTapped:(UIButton *)sender {
    if (sender.tag < 0 || sender.tag >= self.keyValues.count) return;
    NSString *key = self.keyValues[sender.tag];
    if ([key isEqualToString:@"@shift"]) {
        self.shift = !self.shift;
        [self rebuildKeys];
    } else if ([key isEqualToString:@"@back"]) {
        [self.textDocumentProxy deleteBackward];
    } else if ([key isEqualToString:@"@mode"]) {
        self.mode = (self.mode + 1) % 3;
        self.shift = NO;
        [self rebuildKeys];
    } else if ([key isEqualToString:@"@globe"]) {
        [self advanceToNextInputMode];
    } else if ([key isEqualToString:@"@space"]) {
        [self.textDocumentProxy insertText:@" "];
    } else if ([key isEqualToString:@"@return"]) {
        [self.textDocumentProxy insertText:@"\n"];
    } else if ([key isEqualToString:@"@comma"]) {
        [self.textDocumentProxy insertText:@","];
    } else if ([key isEqualToString:@"@dot"]) {
        [self.textDocumentProxy insertText:@"."];
    } else {
        NSString *text = self.shift ? [key uppercaseString] : key;
        [self.textDocumentProxy insertText:text];
        if (self.shift) {
            self.shift = NO;
            [self rebuildKeys];
        }
    }
}

- (void)micTapped {
    if (self.listening) {
        CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), (__bridge CFStringRef)kStopNotification, NULL, NULL, YES);
        self.listening = NO;
        self.appAck = NO;
        [self.fallbackTimer invalidate];
        self.fallbackTimer = nil;
        self.statusLabel.text = @"Распознаю...";
        [self updateMicButton];
        return;
    }

    NSUserDefaults *ud = [[NSUserDefaults alloc] initWithSuiteName:kGroupID];
    [ud synchronize];
    NSString *host = FrontmostBundle();
    if (host.length > 0) {
        [ud setObject:host forKey:kHostBundleKey];
        [ud synchronize];
        [[UIPasteboard generalPasteboard] setString:[@"VKBHOST:" stringByAppendingString:host]];
    }
    self.lastPaste = nil;
    self.listening = YES;
    self.appAck = NO;
    self.statusLabel.text = @"Слушаю...";
    [self updateMicButton];
    [self startPolling];
    [self.fallbackTimer invalidate];
    self.fallbackTimer = [NSTimer scheduledTimerWithTimeInterval:1.0 target:self selector:@selector(fallbackFire) userInfo:nil repeats:NO];
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), (__bridge CFStringRef)kStartNotification, NULL, NULL, YES);
}

- (void)appStartedListening {
    if (!self.listening) return;
    self.appAck = YES;
    [self.fallbackTimer invalidate];
    self.fallbackTimer = nil;
    self.statusLabel.text = @"Слушаю...";
    [self updateMicButton];
}

- (void)fallbackFire {
    self.fallbackTimer = nil;
    if (self.listening && !self.appAck) {
        self.statusLabel.text = @"Открываю...";
        [self openContainingApp];
    }
}

- (void)openContainingApp {
    NSURL *url = [NSURL URLWithString:@"voicekb://record"];
    __block BOOL opened = NO;
    if (self.extensionContext) {
        [self.extensionContext openURL:url completionHandler:^(BOOL success) {
            opened = success;
        }];
    }
    UIResponder *responder = self;
    while (responder) {
        if ([responder respondsToSelector:@selector(openURL:)]) {
            [responder performSelector:@selector(openURL:) withObject:url];
            opened = YES;
            break;
        }
        responder = [responder nextResponder];
    }
    if (!opened) {
        if (!LaunchBundle(@"com.onllineshop.voicekb")) {
            self.statusLabel.text = @"Откройте приложение «Голосовая клавиатура»";
        }
    }
}

- (void)startPolling {
    if (self.pollTimer) return;
    self.pollTimer = [NSTimer scheduledTimerWithTimeInterval:0.25 target:self selector:@selector(pollTick) userInfo:nil repeats:YES];
}

- (void)pollTick {
    NSUserDefaults *ud = [[NSUserDefaults alloc] initWithSuiteName:kGroupID];
    [ud synchronize];
    NSString *text = [ud stringForKey:kPendingTextKey];
    if (text.length > 0) {
        [self.textDocumentProxy insertText:text];
        [ud setObject:@"" forKey:kPendingTextKey];
        [ud setBool:NO forKey:kRecordRequestKey];
        [ud synchronize];
        self.listening = NO;
        self.appAck = NO;
        [self updateMicButton];
        self.statusLabel.text = @"Текст вставлен ✓";
        self.lastPaste = nil;
        return;
    }
    NSString *pb = [[UIPasteboard generalPasteboard] string];
    if ([pb hasPrefix:@"VKB:"]) {
        NSString *pText = [pb substringFromIndex:4];
        if (pText.length > 0 && ![pText isEqualToString:self.lastPaste]) {
            self.lastPaste = pText;
            [self.textDocumentProxy insertText:pText];
            self.listening = NO;
            self.appAck = NO;
            [self updateMicButton];
            self.statusLabel.text = @"Текст вставлен ✓";
        }
        return;
    }
    if ([pb isEqualToString:@"VKBEMPTY"]) {
        if (self.listening) {
            self.listening = NO;
            self.appAck = NO;
            [self updateMicButton];
            self.statusLabel.text = @"Не расслышал, попробуйте ещё";
        }
    }
}

@end
