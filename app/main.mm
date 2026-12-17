#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <objc/message.h>
#import <dlfcn.h>
#include <string.h>
#include "vosk_api.h"

static NSString *const kGroupID = @"group.com.onllineshop.voicekb";
static NSString *const kPendingTextKey = @"pendingText";
static NSString *const kRecordRequestKey = @"recordRequest";
static NSString *const kHostBundleKey = @"hostBundle";

static NSData *PCMDataFromWAV(NSData *wav) {
    if (wav.length < 44) return nil;
    const unsigned char *bytes = (const unsigned char *)wav.bytes;
    NSUInteger len = wav.length;
    for (NSUInteger i = 0; i + 8 <= len; i++) {
        if (bytes[i] == 'd' && bytes[i+1] == 'a' && bytes[i+2] == 't' && bytes[i+3] == 'a') {
            uint32_t chunkSize = 0;
            memcpy(&chunkSize, bytes + i + 4, 4);
            NSUInteger start = i + 8;
            if (start > len) return nil;
            NSUInteger avail = len - start;
            NSUInteger take = (chunkSize > 0 && chunkSize <= avail) ? chunkSize : avail;
            return [wav subdataWithRange:NSMakeRange(start, take)];
        }
    }
    return [wav subdataWithRange:NSMakeRange(44, len - 44)];
}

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

@interface VoiceViewController : UIViewController <AVAudioRecorderDelegate>
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UILabel *resultLabel;
@property (nonatomic, strong) UILabel *hintLabel;
@property (nonatomic, strong) UIButton *actionButton;
@property (nonatomic, strong) UIActivityIndicatorView *spinner;
@property (nonatomic, strong) AVAudioRecorder *recorder;
@property (nonatomic, strong) NSTimer *meterTimer;
@property (nonatomic, assign) VoskModel *model;
@property (nonatomic, assign) BOOL modelReady;
@property (nonatomic, assign) BOOL recording;
@property (nonatomic, assign) BOOL shouldAutoStart;
@property (nonatomic, assign) BOOL speechDetected;
@property (nonatomic, assign) NSInteger silenceTicks;
@property (nonatomic, assign) NSInteger totalTicks;
@property (nonatomic, copy) NSString *recordingPath;
@property (nonatomic, copy) NSString *hostBundle;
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
    self.hintLabel.text = @"Нажмите 🎤 на клавиатуре — откроется это окно.\nСкажите фразу и сделайте паузу, текст сам вернётся в приложение.";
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

    self.recordingPath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"voicekb_recording.wav"];

    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(appDidBecomeActive) name:UIApplicationDidBecomeActiveNotification object:nil];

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
    NSUserDefaults *ud = [[NSUserDefaults alloc] initWithSuiteName:kGroupID];
    [ud synchronize];
    NSString *pb = [[UIPasteboard generalPasteboard] string];
    if ([pb hasPrefix:@"VKBHOST:"]) {
        NSString *h = [pb substringFromIndex:8];
        if (h.length > 0) self.hostBundle = h;
    }
    NSString *sharedHost = [ud stringForKey:kHostBundleKey];
    if (sharedHost.length > 0) self.hostBundle = sharedHost;
    if ([[ud objectForKey:kRecordRequestKey] boolValue] && self.modelReady && !self.recording) {
        [ud setBool:NO forKey:kRecordRequestKey];
        [ud synchronize];
        [self startRecording];
    }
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
                self.statusLabel.text = @"Готово. Нажмите «Говорить» или 🎤 на клавиатуре";
                self.actionButton.enabled = YES;
                self.actionButton.alpha = 1.0;
                [self appDidBecomeActive];
            } else {
                self.statusLabel.text = @"Не удалось загрузить модель распознавания";
            }
        });
    });
}

- (void)actionTapped {
    if (self.recording) {
        [self stopRecordingAndRecognize];
    } else {
        [self startRecording];
    }
}

- (void)startRecording {
    if (!self.modelReady || self.recording) return;
    AVAudioSession *session = [AVAudioSession sharedInstance];
    AVAudioSessionRecordPermission perm = [session recordPermission];
    if (perm == AVAudioSessionRecordPermissionDenied) {
        self.statusLabel.text = @"Разрешите доступ к микрофону в Настройках";
        return;
    }
    if (perm == AVAudioSessionRecordPermissionUndetermined) {
        [session requestRecordPermission:^(BOOL granted) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (granted) [self startRecording];
                else self.statusLabel.text = @"Нет доступа к микрофону";
            });
        }];
        return;
    }
    NSError *err = nil;
    [session setCategory:AVAudioSessionCategoryPlayAndRecord withOptions:AVAudioSessionCategoryOptionDefaultToSpeaker error:&err];
    [session setActive:YES error:&err];
    [[NSFileManager defaultManager] removeItemAtPath:self.recordingPath error:nil];
    NSDictionary *settings = @{
        AVFormatIDKey: @(kAudioFormatLinearPCM),
        AVSampleRateKey: @16000.0,
        AVNumberOfChannelsKey: @1,
        AVLinearPCMBitDepthKey: @16,
        AVLinearPCMIsFloatKey: @NO,
        AVLinearPCMIsBigEndianKey: @NO,
        AVLinearPCMIsNonInterleaved: @NO
    };
    self.recorder = [[AVAudioRecorder alloc] initWithURL:[NSURL fileURLWithPath:self.recordingPath] settings:settings error:&err];
    if (!self.recorder || err) {
        self.statusLabel.text = [NSString stringWithFormat:@"Ошибка записи: %@", err.localizedDescription ?: @"unknown"];
        return;
    }
    self.recorder.delegate = self;
    self.recorder.meteringEnabled = YES;
    [self.recorder prepareToRecord];
    [self.recorder record];
    self.recording = YES;
    self.speechDetected = NO;
    self.silenceTicks = 0;
    self.totalTicks = 0;
    self.resultLabel.text = @"";
    self.statusLabel.text = @"Говорите...";
    [self.actionButton setTitle:@"⏹ Стоп" forState:UIControlStateNormal];
    self.actionButton.backgroundColor = [UIColor colorWithRed:0.86 green:0.22 blue:0.22 alpha:1.0];
    self.meterTimer = [NSTimer scheduledTimerWithTimeInterval:0.1 target:self selector:@selector(meterTick) userInfo:nil repeats:YES];
}

- (void)meterTick {
    if (!self.recording) return;
    [self.recorder updateMeters];
    float power = [self.recorder averagePowerForChannel:0];
    self.totalTicks++;
    if (self.totalTicks > 3) {
        if (power > -32.0f) {
            self.speechDetected = YES;
            self.silenceTicks = 0;
        } else if (self.speechDetected && power < -38.0f) {
            self.silenceTicks++;
        }
    }
    if (self.totalTicks >= 300 || (self.speechDetected && self.silenceTicks >= 12) || (!self.speechDetected && self.totalTicks >= 60)) {
        [self stopRecordingAndRecognize];
    }
}

- (void)stopRecordingAndRecognize {
    if (!self.recording) return;
    self.recording = NO;
    [self.meterTimer invalidate];
    self.meterTimer = nil;
    [self.recorder stop];
    self.recorder = nil;
    self.statusLabel.text = @"Распознаю...";
    [self.actionButton setTitle:@"🎤 Говорить" forState:UIControlStateNormal];
    self.actionButton.backgroundColor = [UIColor colorWithRed:0.16 green:0.52 blue:0.96 alpha:1.0];
    self.actionButton.enabled = NO;
    self.actionButton.alpha = 0.5;
    [self.spinner startAnimating];

    NSString *path = [self.recordingPath copy];
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSString *text = @"";
        @autoreleasepool {
            NSData *wav = [NSData dataWithContentsOfFile:path];
            NSData *pcm = PCMDataFromWAV(wav);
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
            [self.spinner stopAnimating];
            self.actionButton.enabled = YES;
            self.actionButton.alpha = 1.0;
            if (text.length == 0) {
                self.statusLabel.text = @"Не удалось распознать речь";
                self.resultLabel.text = @"";
                return;
            }
            self.statusLabel.text = @"Готово! Текст отправлен в приложение";
            self.resultLabel.text = text;
            NSUserDefaults *ud = [[NSUserDefaults alloc] initWithSuiteName:kGroupID];
            [ud setObject:text forKey:kPendingTextKey];
            [ud setBool:NO forKey:kRecordRequestKey];
            [ud synchronize];
            if (![[ud stringForKey:kPendingTextKey] isEqualToString:text]) {
                [[UIPasteboard generalPasteboard] setString:[@"VKB:" stringByAppendingString:text]];
            }
            NSString *host = self.hostBundle;
            if (host.length == 0) host = [ud stringForKey:kHostBundleKey];
            if (host.length > 0 && ![host isEqualToString:[[NSBundle mainBundle] bundleIdentifier]]) {
                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.9 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                    LaunchBundle(host);
                });
            }
        });
    });
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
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
    NSURL *url = launchOptions[UIApplicationLaunchOptionsURLKey];
    if (url) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            self.vc.shouldAutoStart = YES;
        });
    }
    return YES;
}

- (BOOL)application:(UIApplication *)application openURL:(NSURL *)url options:(NSDictionary<UIApplicationOpenURLOptionsKey,id> *)options {
    if ([[url scheme] isEqualToString:@"voicekb"]) {
        NSUserDefaults *ud = [[NSUserDefaults alloc] initWithSuiteName:kGroupID];
        [ud synchronize];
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
