#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <CoreFoundation/CoreFoundation.h>
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <dlfcn.h>
#import <objc/message.h>
#import <objc/runtime.h>
#import <substrate.h>
#import <unistd.h>

static CFStringRef const kPrefsDomain = CFSTR("com.perseverance.ringtoneroute");
static NSString *const kPrefsPath = @"/var/mobile/Library/Preferences/com.perseverance.ringtoneroute.plist";
static CFStringRef const kPrefsNotification = CFSTR("com.perseverance.ringtoneroute/ReloadPrefs");

// Live-configurable settings
static volatile BOOL g_enabled = YES;
static volatile BOOL g_wirelessBypass = YES;
static volatile BOOL g_routeAppAudio = YES;
static volatile BOOL g_useSystemController = YES;
static volatile BOOL g_useRingtoneFallback = YES;
static volatile BOOL g_mixWithOthers = YES;
static volatile BOOL g_enableKeyboardClicks = YES;
static volatile BOOL g_enableLockSound = YES;
static volatile BOOL g_enableLogging = NO;
static volatile float g_keyboardVolume = 0.40f;
static volatile float g_lockVolume = 0.75f;

// Runtime state
static __thread BOOL t_inHook = NO;
static volatile BOOL g_cachedHasWireless = NO;
static BOOL g_uiSessionReady = NO;
static CFAbsoluteTime g_lastKeySoundTime = 0;
static CFAbsoluteTime g_lastLockSoundTime = 0;
static CFAbsoluteTime g_lastEnforceTime = 0;
static CFAbsoluteTime g_lastUIRouteAttemptTime = 0;
static NSLock *g_stateLock = nil;
static dispatch_queue_t g_uiSoundQueue = nil;
static NSMutableDictionary<NSNumber *, AVAudioPlayer *> *g_uiPlayers = nil;

#define RRLog(fmt, ...) do { \
    if (g_enableLogging) { \
        NSLog(@"[RingtoneRoute] " fmt, ##__VA_ARGS__); \
    } \
} while (0)

typedef void (*AudioServicesPlaySystemSoundWithOptions_t)(SystemSoundID, CFDictionaryRef, void (^)(void));
static void (*orig_AudioServicesPlaySystemSound)(SystemSoundID);
static void (*orig_AudioServicesPlaySystemSoundWithCompletion)(SystemSoundID, void (^)(void));
static void (*orig_AudioServicesPlayAlertSound)(SystemSoundID);
static void (*orig_AudioServicesPlayAlertSoundWithCompletion)(SystemSoundID, void (^)(void));
static AudioServicesPlaySystemSoundWithOptions_t orig_AudioServicesPlaySystemSoundWithOptions = NULL;

static NSString *processIDString(void) {
    static NSString *s_bid = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        s_bid = [[NSBundle mainBundle] bundleIdentifier] ?: [[NSProcessInfo processInfo] processName];
    });
    return s_bid;
}

static BOOL isSpringBoardProcess(void) {
    static BOOL s_isSB = NO;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        s_isSB = [processIDString() isEqualToString:@"com.apple.springboard"];
    });
    return s_isSB;
}

static void markEnforceTime(void) {
    [g_stateLock lock];
    g_lastEnforceTime = CFAbsoluteTimeGetCurrent();
    [g_stateLock unlock];
}

static BOOL isEnforceThrottled(double cooldownSec) {
    [g_stateLock lock];
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    BOOL throttled = (now - g_lastEnforceTime) < cooldownSec;
    [g_stateLock unlock];
    return throttled;
}

static id readPrefObject(NSString *key, NSDictionary *fallbackDict) {
    CFTypeRef cfVal = CFPreferencesCopyAppValue((__bridge CFStringRef)key, kPrefsDomain);
    if (cfVal) {
        return CFBridgingRelease(cfVal);
    }
    return fallbackDict[key];
}

static BOOL readPrefBool(NSString *key, NSDictionary *fallbackDict, BOOL defaultValue) {
    id val = readPrefObject(key, fallbackDict);
    if ([val respondsToSelector:@selector(boolValue)]) {
        return [val boolValue];
    }
    return defaultValue;
}

static float readPrefFloat(NSString *key, NSDictionary *fallbackDict, float defaultValue) {
    id val = readPrefObject(key, fallbackDict);
    if ([val respondsToSelector:@selector(floatValue)]) {
        float f = [val floatValue];
        if (f < 0.0f) f = 0.0f;
        if (f > 1.0f) f = 1.0f;
        return f;
    }
    return defaultValue;
}

static void loadPreferences(void) {
    CFPreferencesAppSynchronize(kPrefsDomain);
    NSDictionary *fileDict = [NSDictionary dictionaryWithContentsOfFile:kPrefsPath];

    g_enabled = readPrefBool(@"enabled", fileDict, YES);
    g_wirelessBypass = readPrefBool(@"wirelessBypass", fileDict, YES);
    g_routeAppAudio = readPrefBool(@"routeAppAudio", fileDict, YES);
    g_useSystemController = readPrefBool(@"useSystemController", fileDict, YES);
    g_useRingtoneFallback = readPrefBool(@"useRingtoneFallback", fileDict, YES);
    g_mixWithOthers = readPrefBool(@"mixWithOthers", fileDict, YES);
    g_enableKeyboardClicks = readPrefBool(@"enableKeyboardClicks", fileDict, YES);
    g_enableLockSound = readPrefBool(@"enableLockSound", fileDict, YES);
    g_enableLogging = readPrefBool(@"enableLogging", fileDict, NO);
    g_keyboardVolume = readPrefFloat(@"keyboardVolume", fileDict, 0.40f);
    g_lockVolume = readPrefFloat(@"lockVolume", fileDict, 0.75f);

    if (g_uiSoundQueue) {
        float keyVol = g_keyboardVolume;
        float lockVol = g_lockVolume;
        dispatch_async(g_uiSoundQueue, ^{
            g_uiSessionReady = NO;
            g_lastUIRouteAttemptTime = 0;
            for (NSNumber *sid in g_uiPlayers) {
                AVAudioPlayer *p = g_uiPlayers[sid];
                p.volume = (sid.unsignedIntValue == 1100) ? lockVol : keyVol;
            }
        });
    }

    RRLog("[%@] Prefs loaded: enabled=%d app=%d keys=%d(%.2f) lock=%d(%.2f) log=%d",
          processIDString(), g_enabled, g_routeAppAudio,
          g_enableKeyboardClicks, g_keyboardVolume,
          g_enableLockSound, g_lockVolume, g_enableLogging);
}

static void prefsChangedCallback(CFNotificationCenterRef center,
                                 void *observer,
                                 CFStringRef name,
                                 const void *object,
                                 CFDictionaryRef userInfo) {
    loadPreferences();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)),
                   dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        loadPreferences();
    });
}

static NSString *routeSummary(AVAudioSession *session) {
    if (!session) return @"(nil)";
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    for (AVAudioSessionPortDescription *desc in session.currentRoute.outputs) {
        [parts addObject:[NSString stringWithFormat:@"%@(%@)", desc.portType ?: @"?", desc.portName ?: @"?"]];
    }
    return parts.count ? [parts componentsJoinedByString:@", "] : @"(none)";
}

static BOOL queryWirelessOutput(AVAudioSession *session) {
    if (!session) return NO;
    for (AVAudioSessionPortDescription *desc in session.currentRoute.outputs) {
        NSString *type = desc.portType;
        if ([type isEqualToString:AVAudioSessionPortBluetoothA2DP] ||
            [type isEqualToString:AVAudioSessionPortBluetoothHFP] ||
            [type isEqualToString:AVAudioSessionPortBluetoothLE] ||
            [type isEqualToString:AVAudioSessionPortAirPlay]) {
            return YES;
        }
    }
    return NO;
}

static BOOL shouldBypassForWireless(AVAudioSession *session) {
    if (!g_wirelessBypass) return NO;
    BOOL wireless = queryWirelessOutput(session);
    g_cachedHasWireless = wireless;
    return wireless;
}

static BOOL isSpeakerOutput(AVAudioSession *session) {
    if (!session) return NO;
    for (AVAudioSessionPortDescription *desc in session.currentRoute.outputs) {
        if ([desc.portType isEqualToString:AVAudioSessionPortBuiltInSpeaker]) {
            return YES;
        }
    }
    return NO;
}

static BOOL forceSpeakerViaSystemController(const char *reason) {
    if (!g_useSystemController) return NO;
    @try {
        static dispatch_once_t dlOnce;
        dispatch_once(&dlOnce, ^{
            dlopen("/System/Library/PrivateFrameworks/Celestial.framework/Celestial", RTLD_LAZY);
        });

        Class sysCls = NSClassFromString(@"AVSystemController");
        SEL sharedSel = NSSelectorFromString(@"sharedAVSystemController");
        if (!sysCls || ![sysCls respondsToSelector:sharedSel]) return NO;

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
        id ctrl = [sysCls performSelector:sharedSel];
#pragma clang diagnostic pop
        if (!ctrl) return NO;

        SEL pickSel = NSSelectorFromString(@"pickableRoutesForCategory:");
        if (![ctrl respondsToSelector:pickSel]) return NO;

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
        NSArray *routes = [ctrl performSelector:pickSel withObject:@"Audio/Video"];
        if (![routes isKindOfClass:[NSArray class]] || routes.count == 0) {
            routes = [ctrl performSelector:pickSel withObject:@"PlayAndRecord"];
        }
#pragma clang diagnostic pop
        if (![routes isKindOfClass:[NSArray class]]) return NO;

        NSDictionary *speakerRoute = nil;
        for (id item in routes) {
            if (![item isKindOfClass:[NSDictionary class]]) continue;
            NSDictionary *dict = (NSDictionary *)item;
            NSString *name = dict[@"AVAudioRouteName"] ?: dict[@"RouteName"] ?: @"";
            NSString *desc = dict[@"RouteDescription"] ?: @"";
            if ([name isEqualToString:@"Speaker"] ||
                [desc rangeOfString:@"Speaker" options:NSCaseInsensitiveSearch].location != NSNotFound) {
                speakerRoute = dict;
                break;
            }
        }
        if (!speakerRoute) return NO;

        SEL setAttrSel = NSSelectorFromString(@"setAttribute:forKey:error:");
        if (![ctrl respondsToSelector:setAttrSel]) return NO;

        NSError *__autoreleasing err = nil;
        BOOL (*msgSendSetAttr)(id, SEL, id, id, NSError *__autoreleasing *) =
            (BOOL (*)(id, SEL, id, id, NSError *__autoreleasing *))objc_msgSend;
        BOOL ok = msgSendSetAttr(ctrl, setAttrSel, speakerRoute, @"AVSystemController_PickedRouteAttribute", &err);
        RRLog("[%@][%s] AVSystemController->Speaker ok=%d err=%@", processIDString(), reason, ok, err);
        return ok;
    } @catch (NSException *ex) {
        RRLog("[%@][%s] AVSystemController ex=%@", processIDString(), reason, ex);
        return NO;
    }
}

static BOOL forceRingtoneCategory(AVAudioSession *session,
                                  BOOL mixWithOthers,
                                  BOOL activateNow,
                                  const char *reason) {
    if (!g_useRingtoneFallback || !session || shouldBypassForWireless(session)) return NO;
    markEnforceTime();
    NSError *rtErr = nil;
    AVAudioSessionCategoryOptions opts = (g_mixWithOthers && mixWithOthers)
        ? AVAudioSessionCategoryOptionMixWithOthers : 0;
    BOOL ok = [session setCategory:(AVAudioSessionCategory)@"Ringtone"
                       withOptions:opts
                             error:&rtErr];
    if (!ok && opts != 0) {
        rtErr = nil;
        ok = [session setCategory:(AVAudioSessionCategory)@"Ringtone"
                      withOptions:0
                            error:&rtErr];
    }
    if (ok && activateNow) {
        [session setActive:YES error:NULL];
    }
    RRLog("[%@][%s] fallback Ringtone ok=%d err=%@ route=[%@]",
          processIDString(), reason, ok, rtErr, routeSummary(session));
    return ok;
}

static BOOL enforceSpeakerRoute(AVAudioSession *session,
                                BOOL mixWithOthers,
                                BOOL activateNow,
                                const char *reason,
                                NSError **outError) {
    if (!g_enabled || !session || shouldBypassForWireless(session)) return NO;

    markEnforceTime();

    BOOL mix = g_mixWithOthers && (mixWithOthers || isSpringBoardProcess());
    AVAudioSessionCategoryOptions opts = AVAudioSessionCategoryOptionDefaultToSpeaker |
                                         (mix ? AVAudioSessionCategoryOptionMixWithOthers : 0);

    NSError *catErr = nil;
    BOOL catOK = [session setCategory:AVAudioSessionCategoryPlayAndRecord
                          withOptions:opts
                                error:&catErr];
    if (!catOK) {
        catErr = nil;
        catOK = [session setCategory:AVAudioSessionCategoryPlayAndRecord error:&catErr];
    }

    [session overrideOutputAudioPort:AVAudioSessionPortOverrideSpeaker error:NULL];

    BOOL actOK = YES;
    NSError *actErr = nil;
    if (activateNow) {
        actOK = [session setActive:YES error:&actErr];
        [session overrideOutputAudioPort:AVAudioSessionPortOverrideSpeaker error:NULL];
    }

    if (!isSpeakerOutput(session)) {
        forceSpeakerViaSystemController(reason);
        [session overrideOutputAudioPort:AVAudioSessionPortOverrideSpeaker error:NULL];
    }

    if (activateNow && !isSpeakerOutput(session) && !shouldBypassForWireless(session)) {
        forceRingtoneCategory(session, mix, NO, reason);
    }

    RRLog("[%@][%s] catOK=%d actOK=%d err=%@ route=[%@]",
          processIDString(), reason, catOK, actOK, catErr ?: actErr, routeSummary(session));

    if (outError) {
        *outError = (catOK && actOK) ? nil : (catErr ?: actErr);
    }
    return (catOK && actOK);
}

static NSString *uiSoundPathForID(SystemSoundID soundID, float *outVolume) {
    switch (soundID) {
        case 1100:
            if (!g_enableLockSound) return nil;
            if (outVolume) *outVolume = g_lockVolume;
            return @"/System/Library/Audio/UISounds/lock.caf";
        case 1104:
        case 1123:
            if (!g_enableKeyboardClicks) return nil;
            if (outVolume) *outVolume = g_keyboardVolume;
            return @"/System/Library/Audio/UISounds/key_press_click.caf";
        case 1155:
            if (!g_enableKeyboardClicks) return nil;
            if (outVolume) *outVolume = g_keyboardVolume;
            return @"/System/Library/Audio/UISounds/key_press_delete.caf";
        case 1156:
            if (!g_enableKeyboardClicks) return nil;
            if (outVolume) *outVolume = g_keyboardVolume;
            return @"/System/Library/Audio/UISounds/key_press_modifier.caf";
        default:
            return nil;
    }
}

static SystemSoundID soundIDForKeyboardKey(id key) {
    if (!key) return 1123;
    @try {
        SEL nameSel = NSSelectorFromString(@"name");
        if ([key respondsToSelector:nameSel]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
            id nameObj = [key performSelector:nameSel];
#pragma clang diagnostic pop
            if ([nameObj isKindOfClass:[NSString class]]) {
                NSString *name = (NSString *)nameObj;
                if ([name rangeOfString:@"Delete" options:NSCaseInsensitiveSearch].location != NSNotFound) {
                    return 1155;
                }
                if ([name rangeOfString:@"Shift" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                    [name rangeOfString:@"More" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                    [name rangeOfString:@"International" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                    [name rangeOfString:@"Return" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                    [name rangeOfString:@"Space" options:NSCaseInsensitiveSearch].location != NSNotFound) {
                    return 1156;
                }
            }
        }
    } @catch (NSException *ex) {
    }
    return 1123;
}

static AVAudioPlayer *playerForSoundIDOnQueue(SystemSoundID soundID, NSString *path, float volume) {
    NSNumber *key = @(soundID);
    AVAudioPlayer *player = g_uiPlayers[key];
    if (!player) {
        if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
            return nil;
        }
        NSError *err = nil;
        player = [[AVAudioPlayer alloc] initWithContentsOfURL:[NSURL fileURLWithPath:path] error:&err];
        if (player && !err) {
            player.volume = volume;
            [player prepareToPlay];
            g_uiPlayers[key] = player;
        } else {
            RRLog("[%@] initPlayer id=%u err=%@", processIDString(), (unsigned int)soundID, err);
            player = nil;
        }
    } else {
        player.volume = volume;
    }
    return player;
}

static BOOL playUISoundOnSpeaker(SystemSoundID soundID, const char *source) {
    if (!g_enabled) return NO;
    if (g_wirelessBypass && g_cachedHasWireless) return NO;

    float volume = g_keyboardVolume;
    NSString *path = uiSoundPathForID(soundID, &volume);
    if (!path) return NO;

    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    [g_stateLock lock];
    if (soundID == 1100) {
        if (now - g_lastLockSoundTime < 0.45) {
            [g_stateLock unlock];
            return YES;
        }
        g_lastLockSoundTime = now;
    } else {
        if (now - g_lastKeySoundTime < 0.035) {
            [g_stateLock unlock];
            return YES;
        }
        g_lastKeySoundTime = now;
    }
    [g_stateLock unlock];

    double maxDelay = (soundID == 1100) ? 0.45 : 0.10;
    dispatch_async(g_uiSoundQueue, ^{
        CFAbsoluteTime execNow = CFAbsoluteTimeGetCurrent();
        if (execNow - now > maxDelay) {
            return;
        }

        AVAudioSession *session = [AVAudioSession sharedInstance];
        if (!session || shouldBypassForWireless(session)) {
            return;
        }

        t_inHook = YES;
        if (!g_uiSessionReady && (execNow - g_lastUIRouteAttemptTime > 2.0)) {
            g_lastUIRouteAttemptTime = execNow;
            if (isSpeakerOutput(session) &&
                ([session.category isEqualToString:AVAudioSessionCategoryPlayAndRecord] ||
                 [session.category isEqualToString:@"Ringtone"])) {
                g_uiSessionReady = YES;
            } else if (enforceSpeakerRoute(session, g_mixWithOthers, YES, source, NULL)) {
                g_uiSessionReady = YES;
            }
        }

        AVAudioPlayer *player = playerForSoundIDOnQueue(soundID, path, volume);
        if (player) {
            player.currentTime = 0;
            [player play];
        }
        t_inHook = NO;
    });

    return YES;
}

static void hooked_AudioServicesPlaySystemSound(SystemSoundID sid) {
    if (!t_inHook && playUISoundOnSpeaker(sid, "PlaySys")) return;
    if (orig_AudioServicesPlaySystemSound) orig_AudioServicesPlaySystemSound(sid);
}

static void hooked_AudioServicesPlaySystemSoundWithCompletion(SystemSoundID sid, void (^cb)(void)) {
    if (!t_inHook && playUISoundOnSpeaker(sid, "PlaySysComp")) {
        if (cb) cb();
        return;
    }
    if (orig_AudioServicesPlaySystemSoundWithCompletion) orig_AudioServicesPlaySystemSoundWithCompletion(sid, cb);
}

static void hooked_AudioServicesPlayAlertSound(SystemSoundID sid) {
    if (!t_inHook && playUISoundOnSpeaker(sid, "PlayAlert")) return;
    if (orig_AudioServicesPlayAlertSound) orig_AudioServicesPlayAlertSound(sid);
}

static void hooked_AudioServicesPlayAlertSoundWithCompletion(SystemSoundID sid, void (^cb)(void)) {
    if (!t_inHook && playUISoundOnSpeaker(sid, "PlayAlertComp")) {
        if (cb) cb();
        return;
    }
    if (orig_AudioServicesPlayAlertSoundWithCompletion) orig_AudioServicesPlayAlertSoundWithCompletion(sid, cb);
}

static void hooked_AudioServicesPlaySystemSoundWithOptions(SystemSoundID sid, CFDictionaryRef opts, void (^cb)(void)) {
    if (!t_inHook && playUISoundOnSpeaker(sid, "PlaySysOpts")) {
        if (cb) cb();
        return;
    }
    if (orig_AudioServicesPlaySystemSoundWithOptions) orig_AudioServicesPlaySystemSoundWithOptions(sid, opts, cb);
}

static void handleRouteChange(NSNotification *note) {
    NSNumber *reasonNum = note.userInfo[AVAudioSessionRouteChangeReasonKey];
    NSUInteger reason = reasonNum ? reasonNum.unsignedIntegerValue : AVAudioSessionRouteChangeReasonUnknown;

    dispatch_async(g_uiSoundQueue, ^{
        g_uiSessionReady = NO;
        g_lastUIRouteAttemptTime = 0;

        AVAudioSession *session = (AVAudioSession *)note.object;
        if (![session isKindOfClass:[AVAudioSession class]]) {
            session = [AVAudioSession sharedInstance];
        }
        g_cachedHasWireless = queryWirelessOutput(session);

        if (reason == AVAudioSessionRouteChangeReasonOverride ||
            reason == AVAudioSessionRouteChangeReasonCategoryChange ||
            reason == AVAudioSessionRouteChangeReasonNoSuitableRouteForCategory ||
            isEnforceThrottled(0.75)) {
            return;
        }

        if (!g_enabled || !g_routeAppAudio || t_inHook || !session ||
            shouldBypassForWireless(session) || isSpeakerOutput(session)) {
            return;
        }
        if ([session.category isEqualToString:@"Ringtone"]) {
            return;
        }

        t_inHook = YES;
        enforceSpeakerRoute(session, isSpringBoardProcess(), NO, "routeChange", NULL);
        t_inHook = NO;
    });
}

static void handleInterruption(NSNotification *note) {
    dispatch_async(g_uiSoundQueue, ^{
        g_uiSessionReady = NO;
        g_lastUIRouteAttemptTime = 0;
    });
}

%hook AVAudioSession

- (BOOL)setCategory:(AVAudioSessionCategory)category error:(NSError **)outError {
    if (!g_enabled || !g_routeAppAudio || t_inHook || shouldBypassForWireless(self) || [category isEqualToString:@"Ringtone"]) return %orig;
    t_inHook = YES;
    BOOL ok = enforceSpeakerRoute(self, NO, NO, "setCat1", outError);
    t_inHook = NO;
    return ok;
}

- (BOOL)setCategory:(AVAudioSessionCategory)category
        withOptions:(AVAudioSessionCategoryOptions)options
              error:(NSError **)outError {
    if (!g_enabled || !g_routeAppAudio || t_inHook || shouldBypassForWireless(self) || [category isEqualToString:@"Ringtone"]) return %orig;
    t_inHook = YES;
    BOOL mix = (options & AVAudioSessionCategoryOptionMixWithOthers) != 0;
    BOOL ok = enforceSpeakerRoute(self, mix, NO, "setCat2", outError);
    t_inHook = NO;
    return ok;
}

- (BOOL)setCategory:(AVAudioSessionCategory)category
               mode:(AVAudioSessionMode)mode
            options:(AVAudioSessionCategoryOptions)options
              error:(NSError **)outError {
    if (!g_enabled || !g_routeAppAudio || t_inHook || shouldBypassForWireless(self) || [category isEqualToString:@"Ringtone"]) return %orig;
    t_inHook = YES;
    BOOL mix = (options & AVAudioSessionCategoryOptionMixWithOthers) != 0;
    BOOL ok = enforceSpeakerRoute(self, mix, NO, "setCat3", outError);
    t_inHook = NO;
    return ok;
}

- (BOOL)setCategory:(AVAudioSessionCategory)category
               mode:(AVAudioSessionMode)mode
 routeSharingPolicy:(AVAudioSessionRouteSharingPolicy)policy
            options:(AVAudioSessionCategoryOptions)options
              error:(NSError **)outError {
    if (!g_enabled || !g_routeAppAudio || t_inHook || shouldBypassForWireless(self) || [category isEqualToString:@"Ringtone"]) return %orig;
    t_inHook = YES;
    BOOL mix = (options & AVAudioSessionCategoryOptionMixWithOthers) != 0;
    BOOL ok = enforceSpeakerRoute(self, mix, NO, "setCat4", outError);
    t_inHook = NO;
    return ok;
}

- (BOOL)setMode:(AVAudioSessionMode)mode error:(NSError **)outError {
    if (!g_enabled || !g_routeAppAudio || t_inHook || shouldBypassForWireless(self)) return %orig;
    t_inHook = YES;
    BOOL ok = %orig;
    [self overrideOutputAudioPort:AVAudioSessionPortOverrideSpeaker error:NULL];
    t_inHook = NO;
    return ok;
}

- (BOOL)setActive:(BOOL)active error:(NSError **)outError {
    if (!g_enabled || !g_routeAppAudio || t_inHook || !active || shouldBypassForWireless(self)) return %orig;
    t_inHook = YES;
    enforceSpeakerRoute(self, isSpringBoardProcess(), NO, "setActive1-pre", NULL);
    BOOL ok = %orig;
    if (ok) {
        markEnforceTime();
        [self overrideOutputAudioPort:AVAudioSessionPortOverrideSpeaker error:NULL];
        if (!isSpeakerOutput(self)) {
            forceSpeakerViaSystemController("setActive1-post");
            [self overrideOutputAudioPort:AVAudioSessionPortOverrideSpeaker error:NULL];
        }
        if (!isSpeakerOutput(self) && !shouldBypassForWireless(self)) {
            forceRingtoneCategory(self, isSpringBoardProcess(), NO, "setActive1-rt");
        }
    }
    t_inHook = NO;
    return ok;
}

- (BOOL)setActive:(BOOL)active
      withOptions:(AVAudioSessionSetActiveOptions)options
            error:(NSError **)outError {
    if (!g_enabled || !g_routeAppAudio || t_inHook || !active || shouldBypassForWireless(self)) return %orig;
    t_inHook = YES;
    enforceSpeakerRoute(self, isSpringBoardProcess(), NO, "setActive2-pre", NULL);
    BOOL ok = %orig;
    if (ok) {
        markEnforceTime();
        [self overrideOutputAudioPort:AVAudioSessionPortOverrideSpeaker error:NULL];
        if (!isSpeakerOutput(self)) {
            forceSpeakerViaSystemController("setActive2-post");
            [self overrideOutputAudioPort:AVAudioSessionPortOverrideSpeaker error:NULL];
        }
        if (!isSpeakerOutput(self) && !shouldBypassForWireless(self)) {
            forceRingtoneCategory(self, isSpringBoardProcess(), NO, "setActive2-rt");
        }
    }
    t_inHook = NO;
    return ok;
}

- (BOOL)overrideOutputAudioPort:(AVAudioSessionPortOverride)portOverride
                          error:(NSError **)outError {
    if (!g_enabled || !g_routeAppAudio || t_inHook || shouldBypassForWireless(self)) return %orig;
    t_inHook = YES;
    markEnforceTime();
    BOOL ok = %orig(AVAudioSessionPortOverrideSpeaker, outError);
    t_inHook = NO;
    return ok;
}

%end

%hook UIDevice

- (void)playInputClick {
    if (!t_inHook && playUISoundOnSpeaker(1123, "UIDevice.playInputClick")) {
        return;
    }
    %orig;
}

%end

%hook UIKeyboardImpl

- (void)playKeyClickSoundOnDownForKey:(id)key {
    if (!t_inHook && playUISoundOnSpeaker(soundIDForKeyboardKey(key), "UIKeyboardImpl.onDown")) {
        return;
    }
    %orig;
}

- (void)playKeyClickSoundForKey:(id)key {
    if (!t_inHook && playUISoundOnSpeaker(soundIDForKeyboardKey(key), "UIKeyboardImpl.forKey")) {
        return;
    }
    %orig;
}

%end

%hook SBLockScreenManager

- (void)lockUIFromSource:(int)source withOptions:(id)options {
    BOOL wasLocked = NO;
    SEL isLockedSel = NSSelectorFromString(@"isUILocked");
    if ([(id)self respondsToSelector:isLockedSel]) {
        wasLocked = ((BOOL (*)(id, SEL))objc_msgSend)((id)self, isLockedSel);
    }
    if (!t_inHook && !wasLocked) {
        playUISoundOnSpeaker(1100, "SBLockScreenManager.lock2");
    }
    %orig;
}

- (void)lockUIFromSource:(int)source withOptions:(id)options completion:(id)completion {
    BOOL wasLocked = NO;
    SEL isLockedSel = NSSelectorFromString(@"isUILocked");
    if ([(id)self respondsToSelector:isLockedSel]) {
        wasLocked = ((BOOL (*)(id, SEL))objc_msgSend)((id)self, isLockedSel);
    }
    if (!t_inHook && !wasLocked) {
        playUISoundOnSpeaker(1100, "SBLockScreenManager.lock3");
    }
    %orig;
}

%end

%ctor {
    g_stateLock = [[NSLock alloc] init];
    g_uiPlayers = [[NSMutableDictionary alloc] init];
    dispatch_queue_attr_t qAttr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL,
                                                                         QOS_CLASS_USER_INTERACTIVE,
                                                                         0);
    g_uiSoundQueue = dispatch_queue_create("com.perseverance.ringtoneroute.uisound", qAttr);

    loadPreferences();

    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                    NULL,
                                    prefsChangedCallback,
                                    kPrefsNotification,
                                    NULL,
                                    CFNotificationSuspensionBehaviorDeliverImmediately);

    RRLog("v0.4.1 LOADED in %@ (pid=%d)", processIDString(), getpid());

    MSHookFunction((void *)AudioServicesPlaySystemSound,
                   (void *)hooked_AudioServicesPlaySystemSound,
                   (void **)&orig_AudioServicesPlaySystemSound);
    MSHookFunction((void *)AudioServicesPlaySystemSoundWithCompletion,
                   (void *)hooked_AudioServicesPlaySystemSoundWithCompletion,
                   (void **)&orig_AudioServicesPlaySystemSoundWithCompletion);
    MSHookFunction((void *)AudioServicesPlayAlertSound,
                   (void *)hooked_AudioServicesPlayAlertSound,
                   (void **)&orig_AudioServicesPlayAlertSound);
    MSHookFunction((void *)AudioServicesPlayAlertSoundWithCompletion,
                   (void *)hooked_AudioServicesPlayAlertSoundWithCompletion,
                   (void **)&orig_AudioServicesPlayAlertSoundWithCompletion);

    void *optsSym = dlsym(RTLD_DEFAULT, "AudioServicesPlaySystemSoundWithOptions");
    if (optsSym) {
        MSHookFunction(optsSym,
                       (void *)hooked_AudioServicesPlaySystemSoundWithOptions,
                       (void **)&orig_AudioServicesPlaySystemSoundWithOptions);
    }

    if (isSpringBoardProcess() && g_enableLockSound) {
        dispatch_async(g_uiSoundQueue, ^{
            playerForSoundIDOnQueue(1100, @"/System/Library/Audio/UISounds/lock.caf", g_lockVolume);
        });
    }

    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserverForName:AVAudioSessionRouteChangeNotification
                    object:nil
                     queue:nil
                usingBlock:^(NSNotification *note) {
        handleRouteChange(note);
    }];
    [nc addObserverForName:AVAudioSessionInterruptionNotification
                    object:nil
                     queue:nil
                usingBlock:^(NSNotification *note) {
        handleInterruption(note);
    }];
}
