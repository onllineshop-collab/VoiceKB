#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <objc/message.h>
#import <dlfcn.h>
#include <string.h>
#include <math.h>
#include "vosk_api.h"

static NSString *const kGroupID = @"group.com.onllineshop.voicekb";
static NSString *const kPendingTextKey = @"pendingText";
static NSString *const kRecordRequestKey = @"recordRequest";
static NSString *const kHostBundleKey = @"hostBundle";
static NSString *const kStartNotification = @"com.onllineshop.voicekb.start";
static NSString *const kStopNotification = @"com.onllineshop.voicekb.stop";
static NSString *const kStartedNotification = @"com.onllineshop.voicekb.started";

static NSString *CapitalizeFirst(NSString *s) {
    if (s.length == 0) return s;
    return [s stringByReplacingCharactersInRange:NSMakeRange(0, 1) withString:[[s substringToIndex:1] uppercaseString]];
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

@class VoiceViewController;
static void DarwinCallback(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    VoiceViewController *vc = (__bridge VoiceViewController *)observer;
    NSString *n = (__bridge NSString *)name;
    dispatch_async(dispatch_get_main_queue(), ^{
        if ([n isEqualToString:kStartNotification]) {
            [vc beginListening];
        } else if ([n isEqualToString:kStopNotification]) {
            [vc stopListeningAndRecognize];
        }
    });
}

@interface VoiceViewController : UIViewController
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UILabel *resultLabel;
@property (nonatomic, strong) UILabel *hintLabel;
@property (nonatomic, strong) UIButton *actionButton;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@property (nonatomic, assign) VoskModel *model;
@property (nonatomic, assign) BOOL modelReady;
@property (nonatomic, assign) BOOL recognizing;
@property (nonatomic, assign) BOOL listening;
@property (nonatomic, assign) BOOL engineRunning;
@property (nonatomic, assign) BOOL appActive;
@property (nonatomic, assign) BOOL speechDetected;
@property (nonatomic, assign) BOOL stopScheduled;
@property (nonatomic, assign) NSInteger silenceFrames;
@property (nonatomic, assign) NSInteger totalFrames;
@property (nonatomic, strong) AVAudioEngine *engine;
@property (nonatomic, strong) AVAudioConverter *converter;
@property (nonatomic, strong) AVAudioFormat *outFormat;
@property (nonatomic, strong) NSMutableData *captureData;
@property (nonatomic, copy) NSString *hostBundle;
@property (nonatomic, assign) BOOL observersInstalled;
- (void)beginListening;
- (void)stopListeningAndRecognize;
@end

@implementation VoiceViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithRed:0.07 green:0.10 blue:0.16 alpha:1.0];

    self.titleLabel = [[UILabel alloc] init];
    self.titleLabel.text = @"Голосовая клавиатура";
    self.titleLabel.textColor = [UIColor whiteColor];
    self.titleLabel.font = [UIFont boldSystemFontOfSize:30];
    self.titleLabel.textAlignment = NSTextAlignmentCenter;
    [self.view addSubview:self.titleLabel];

    self.statusLabel = [[UILabel alloc] init];
    self.statusLabel.text = @"Загрузка русской модели...";
    self.statusLabel.textColor = [UIColor colorWithRed:0.75 green:0.85 blue:1.0 alpha:1.0];
    self.statusLabel.font = [UIFont systemFontOfSize:22 weight:UIFontWeightMedium];
    self.statusLabel.textAlignment = NSTextAlignmentCenter;
    self.statusLabel.numberOfLines = 0;
    [self.view addSubview:self.statusLabel];

    self.resultLabel = [[UILabel alloc] init];
    self.resultLabel.text = @"";
    self.resultLabel.textColor = [UIColor whiteColor];
    self.resultLabel.font = [UIFont systemFontOfSize:26 weight:UIFontWeightRegular];
    self.resultLabel.textAlignment = NSTextAlignmentCenter;
    self.resultLabel.numberOfLines = 0;
    [self.view addSubview:self.resultLabel];

    self.hintLabel = [[UILabel alloc] init];
    self.hintLabel.text = @"Нажмите 🎤 на клавиатуре и говорите.\nПосле первого запуска приложение остаётся в фоне — дальше голосовой ввод работает прямо с клавиатуры.";
    self.hintLabel.textColor = [UIColor colorWithWhite:0.7 alpha:1.0];
    self.hintLabel.font = [UIFont systemFontOfSize:16];
    self.hintLabel.textAlignment = NSTextAlignmentCenter;
    self.hintLabel.numberOfLines = 0;
    [self.view addSubview:self.hintLabel];

    self.actionButton = [UIButton buttonWithType:UIButtonTypeCustom];
    [self.actionButton setTitle:@"🎤 Говорить" forState:UIControlStateNormal];
    [self.actionButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    self.actionButton.titleLabel.font = [UIFont boldSystemFontOfSize:28];
    self.actionButton.backgroundColor = [UIColor colorWithRed:0.16 green:0.52 blue:0.96 alpha:1.0];
    self.actionButton.layer.cornerRadius = 18;
    [self.actionButton addTarget:self action:@selector(actionTapped) forControlEvents:UIControlEventTouchUpInside];
    self.actionButton.enabled = NO;
    self.actionButton.alpha = 0.5;
    [self.view addSubview:self.actionButton];

    self.spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleWhiteLarge];
    self.spinner.hidesWhenStopped = YES;
    [self.view addSubview:self.spinner];
    [self.spinner startAnimating];

    self.captureData = [NSMutableData data];
    self.appActive = YES;

    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(appDidBecomeActive) name:UIApplicationDidBecomeActiveNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(appDidEnterBackground) name:UIApplicationDidEnterBackgroundNotification object:nil];

    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), (__bridge const void *)(self), DarwinCallback, (__bridge CFStringRef)kStartNotification, NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(), (__bridge const void *)(self), DarwinCallback, (__bridge CFStringRef)kStopNotification, NULL, CFNotificationSuspensionBehaviorDeliverImmediately);
    self.observersInstalled = YES;

    [self loadModel];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat w = self.view.bounds.size.width;
    CGFloat h = self.view.bounds.size.height;
    CGFloat pad = 28;
    self.titleLabel.frame = CGRectMake(pad, 70, w - pad*2, 40);
    self.statusLabel.frame = CGRectMake(pad, 125, w - pad*2, 70);
    self.resultLabel.frame = CGRectMake(pad, 205, w - pad*2, h - 430);
    self.hintLabel.frame = CGRectMake(pad, h - 215, w - pad*2, 70);
    self.actionButton.frame = CGRectMake(pad, h - 130, w - pad*2, 82);
    self.spinner.center = self.statusLabel.center;
}

- (void)appDidBecomeActive {
    self.appActive = YES;
    NSUserDefaults *ud = [[NSUserDefaults alloc] initWithSuiteName:kGroupID];
    [ud synchronize];
    NSString *pb = [[UIPasteboard generalPasteboard] string];
    if ([pb hasPrefix:@"VKBHOST:"]) {
        NSString *h = [pb substringFromIndex:8];
        if (h.length > 0) self.hostBundle = h;
    }
    NSString *sharedHost = [ud stringForKey:kHostBundleKey];
    if (sharedHost.length > 0) self.hostBundle = sharedHost;
    if (self.modelReady) {
        [self ensureAudioEngine];
        if ([[ud objectForKey:kRecordRequestKey] boolValue] && !self.listening && !self.recognizing) {
            [ud setBool:NO forKey:kRecordRequestKey];
            [ud synchronize];
            [self beginListening];
        }
    }
}

- (void)appDidEnterBackground {
    self.appActive = NO;
    // Audio engine keeps running in the background (UIBackgroundModes: audio).
}

- (void)loadModel {
    NSString *path = [[NSBundle mainBundle] pathForResource:@"vosk-model-small-ru-0.22" ofType:nil];
    if (!path) {
        path = [[[NSBundle mainBundle] resourcePath] stringByAppendingPathComponent:@"vosk-model-small-ru-0.22"];
    }
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        VoskModel *m = NULL;
        if ([[NSFileManager defaultManager] fileExistsAtPath:path]) {
            m = vosk_model_new(path.UTF8String);
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self.model = m;
            self.modelReady = (m != NULL);
            [self.spinner stopAnimating];
            if (self.modelReady) {
                self.statusLabel.text = @"Готово. Голосовой ввод работает с клавиатуры";
                self.actionButton.enabled = YES;
                self.actionButton.alpha = 1.0;
                [self ensureAudioEngine];
                [self appDidBecomeActive];
            } else {
                self.statusLabel.text = @"Не удалось загрузить модель распознавания";
            }
        });
    });
}

- (void)ensureAudioEngine {
    if (self.engineRunning) return;
    AVAudioSession *session = [AVAudioSession sharedInstance];
    AVAudioSessionRecordPermission perm = [session recordPermission];
    if (perm == AVAudioSessionRecordPermissionDenied) {
        self.statusLabel.text = @"Разрешите доступ к микрофону в Настройках";
        return;
    }
    if (perm == AVAudioSessionRecordPermissionUndetermined) {
        [session requestRecordPermission:^(BOOL granted) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (granted) [self ensureAudioEngine];
                else self.statusLabel.text = @"Нет доступа к микрофону";
            });
        }];
        return;
    }
    NSError *err = nil;
    [session setCategory:AVAudioSessionCategoryPlayAndRecord withOptions:AVAudioSessionCategoryOptionDefaultToSpeaker | AVAudioSessionCategoryOptionAllowBluetooth error:&err];
    [session setMode:AVAudioSessionModeDefault error:&err];
    [session setActive:YES error:&err];
    self.engine = [[AVAudioEngine alloc] init];
    AVAudioInputNode *input = [self.engine inputNode];
    AVAudioFormat *inFormat = [input inputFormatForBus:0];
    self.outFormat = [[AVAudioFormat alloc] initWithCommonFormat:AVAudioPCMFormatInt16 sampleRate:16000.0 channels:1 interleaved:YES];
    self.converter = [[AVAudioConverter alloc] initFromFormat:inFormat toFormat:self.outFormat];
    if (!self.converter) {
        self.statusLabel.text = @"Ошибка аудио-конвертера";
        return;
    }
    __weak typeof(self) weakSelf = self;
    [input installTapOnBus:0 bufferSize:1024 format:inFormat block:^(AVAudioPCMBuffer *buffer, AVAudioTime *when) {
        [weakSelf processBuffer:buffer];
    }];
    [self.engine prepare];
    if (![self.engine startAndReturnError:&err]) {
        self.statusLabel.text = [NSString stringWithFormat:@"Ошибка микрофона: %@", err.localizedDescription ?: @"unknown"];
        return;
    }
    self.engineRunning = YES;
}

- (void)processBuffer:(AVAudioPCMBuffer *)buffer {
    if (!self.converter || !self.outFormat || !buffer || buffer.frameLength == 0) return;
    double ratio = 16000.0 / buffer.format.sampleRate;
    AVAudioFrameCount cap = (AVAudioFrameCount)((double)buffer.frameLength * ratio + 128.0);
    AVAudioPCMBuffer *out = [[AVAudioPCMBuffer alloc] initWithPCMFormat:self.outFormat frameCapacity:cap];
    __block BOOL provided = NO;
    NSError *err = nil;
    AVAudioConverterOutputStatus st = [self.converter convertToBuffer:out error:&err withInputFromBlock:^AVAudioBuffer *(AVAudioPacketCount inNumberOfPackets, AVAudioConverterInputStatus *outStatus) {
        if (provided) {
            *outStatus = AVAudioConverterInputStatus_NoDataNow;
            return nil;
        }
        provided = YES;
        *outStatus = AVAudioConverterInputStatus_HaveData;
        return buffer;
    }];
    if (st == AVAudioConverterOutputStatus_Error || out.frameLength == 0) return;
    int16_t *samples = out.int16ChannelData[0];
    AVAudioFrameCount n = out.frameLength;
    double sum = 0;
    for (AVAudioFrameCount i = 0; i < n; i++) {
        double v = samples[i] / 32768.0;
        sum += v * v;
    }
    double rms = sqrt(sum / (double)n);
    double db = 20.0 * log10(rms + 1e-9);
    BOOL shouldStop = NO;
    @synchronized(self) {
        if (!self.listening) return;
        [self.captureData appendBytes:samples length:(NSUInteger)n * sizeof(int16_t)];
        self.totalFrames += (NSInteger)n;
        if (db > -32.0) {
            self.speechDetected = YES;
            self.silenceFrames = 0;
        } else if (self.speechDetected) {
            self.silenceFrames += (NSInteger)n;
        }
        if (!self.stopScheduled) {
            if (self.totalFrames >= 30 * 16000 || (self.speechDetected && self.silenceFrames >= (NSInteger)(1.2 * 16000)) || (!self.speechDetected && self.totalFrames >= 6 * 16000)) {
                self.stopScheduled = YES;
                shouldStop = YES;
            }
        }
    }
    if (shouldStop) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self stopListeningAndRecognize];
        });
    }
}

- (void)actionTapped {
    if (self.listening) [self stopListeningAndRecognize];
    else [self beginListening];
}

- (void)beginListening {
    if (!self.modelReady || self.recognizing || self.listening) return;
    [self ensureAudioEngine];
    if (!self.engineRunning) return;
    @synchronized(self) {
        self.captureData = [NSMutableData data];
        self.listening = YES;
        self.stopScheduled = NO;
        self.speechDetected = NO;
        self.silenceFrames = 0;
        self.totalFrames = 0;
    }
    self.statusLabel.text = @"Говорите...";
    [self.actionButton setTitle:@"⏹ Стоп" forState:UIControlStateNormal];
    self.actionButton.backgroundColor = [UIColor colorWithRed:0.86 green:0.22 blue:0.22 alpha:1.0];
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), (__bridge CFStringRef)kStartedNotification, NULL, NULL, YES);
}

- (void)stopListeningAndRecognize {
    NSData *pcm = nil;
    @synchronized(self) {
        if (!self.listening) return;
        self.listening = NO;
        pcm = [self.captureData copy];
    }
    self.recognizing = YES;
    self.statusLabel.text = @"Распознаю...";
    [self.actionButton setTitle:@"🎤 Говорить" forState:UIControlStateNormal];
    self.actionButton.backgroundColor = [UIColor colorWithRed:0.16 green:0.52 blue:0.96 alpha:1.0];
    [self.spinner startAnimating];

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSString *text = @"";
        @autoreleasepool {
            if (pcm.length > 0 && self.model) {
                VoskRecognizer *rec = vosk_recognizer_new(self.model, 16000.0f);
                const char *bytes = (const char *)pcm.bytes;
                NSUInteger len = pcm.length;
                NSUInteger off = 0;
                while (off < len) {
                    NSUInteger n = MIN((NSUInteger)4000, len - off);
                    vosk_recognizer_accept_waveform(rec, bytes + off, (int)n);
                    off += n;
                }
                const char *res = vosk_recognizer_final_result(rec);
                if (res) {
                    NSString *json = [NSString stringWithUTF8String:res];
                    NSData *jd = [json dataUsingEncoding:NSUTF8StringEncoding];
                    if (jd) {
                        NSDictionary *d = [NSJSONSerialization JSONObjectWithData:jd options:0 error:nil];
                        if ([d isKindOfClass:[NSDictionary class]] && [d[@"text"] isKindOfClass:[NSString class]]) {
                            text = CapitalizeFirst([(NSString *)d[@"text"] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]);
                        }
                    }
                }
                vosk_recognizer_free(rec);
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            self.recognizing = NO;
            [self.spinner stopAnimating];
            if (text.length == 0) {
                self.statusLabel.text = @"Не удалось распознать речь";
                self.resultLabel.text = @"";
                [[UIPasteboard generalPasteboard] setString:@"VKBEMPTY"];
                return;
            }
            self.statusLabel.text = @"Готово! Текст отправлен в приложение";
            self.resultLabel.text = text;
            [[UIPasteboard generalPasteboard] setString:[@"VKB:" stringByAppendingString:text]];
            NSUserDefaults *ud = [[NSUserDefaults alloc] initWithSuiteName:kGroupID];
            [ud setObject:text forKey:kPendingTextKey];
            [ud synchronize];
            if (self.appActive && self.hostBundle.length > 0 && ![self.hostBundle isEqualToString:[[NSBundle mainBundle] bundleIdentifier]]) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    LaunchBundle(self.hostBundle);
                });
            }
        });
    });
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    if (self.observersInstalled) {
        CFNotificationCenterRemoveObserver(CFNotificationCenterGetDarwinNotifyCenter(), (__bridge const void *)(self), (__bridge CFStringRef)kStartNotification, NULL);
        CFNotificationCenterRemoveObserver(CFNotificationCenterGetDarwinNotifyCenter(), (__bridge const void *)(self), (__bridge CFStringRef)kStopNotification, NULL);
    }
    if (self.engineRunning) {
        [self.engine.inputNode removeTapOnBus:0];
        [self.engine stop];
    }
    if (self.model) vosk_model_free(self.model);
}

@end

@interface VoiceAppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@property (nonatomic, strong) VoiceViewController *vc;
@end

@implementation VoiceAppDelegate

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];
    self.vc = [[VoiceViewController alloc] init];
    self.window.rootViewController = self.vc;
    [self.window makeKeyAndVisible];
    return YES;
}

- (BOOL)application:(UIApplication *)application openURL:(NSURL *)url options:(NSDictionary<UIApplicationOpenURLOptionsKey,id> *)options {
    if ([[url scheme] isEqualToString:@"voicekb"]) {
        NSUserDefaults *ud = [[NSUserDefaults alloc] initWithSuiteName:kGroupID];
        [ud synchronize];
        NSString *pb = [[UIPasteboard generalPasteboard] string];
        if ([pb hasPrefix:@"VKBHOST:"]) {
            NSString *h = [pb substringFromIndex:8];
            if (h.length > 0) self.vc.hostBundle = h;
        }
        [ud setBool:YES forKey:kRecordRequestKey];
        [ud synchronize];
        [self.vc appDidBecomeActive];
        return YES;
    }
    return NO;
}

@end

extern "C" int VoiceKB_main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([VoiceAppDelegate class]));
    }
}
