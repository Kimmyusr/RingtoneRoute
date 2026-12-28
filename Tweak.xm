#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <Foundation/Foundation.h>
#import <substrate.h>

#define FORCE_RINGTONE_CATEGORY 0

static const float kKeyboardClickVolume = 0.25f;
static const float kLockSoundVolume = 0.65f;

static __thread BOOL t_inHook = NO;
static BOOL g_uiSessionReady = NO;
static NSRecursiveLock *g_uiSoundLock = nil;
static NSMutableDictionary<NSNumber *, AVAudioPlayer *> *g_uiPlayers = nil;

static void (*orig_AudioServicesPlaySystemSound)(SystemSoundID inSystemSoundID);
static void (*orig_AudioServicesPlaySystemSoundWithCompletion)(SystemSoundID inSystemSoundID,
                                                               void (^inCompletionBlock)(void));

static BOOL isSpringBoardProcess(void) {
    static BOOL s_isSB = NO;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier];
        s_isSB = [bid isEqualToString:@"com.apple.springboard"];
    });
    return s_isSB;
}

static BOOL hasWirelessOutput(AVAudioSession *session) {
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

static BOOL isHeadphonesOutput(AVAudioSession *session) {
    if (!session) return NO;
    for (AVAudioSessionPortDescription *desc in session.currentRoute.outputs) {
        if ([desc.portType isEqualToString:AVAudioSessionPortHeadphones]) {
            return YES;
        }
    }
    return NO;
}

static void applySpeakerOverride(AVAudioSession *session) {
    if (!session || hasWirelessOutput(session)) return;
    NSError *err = nil;
    [session overrideOutputAudioPort:AVAudioSessionPortOverrideSpeaker error:&err];
}

static BOOL applyTargetCategory(AVAudioSession *session,
                                AVAudioSessionCategoryOptions origOptions,
                                BOOL forceMixWithOthers,
                                NSError **outError) {
    if (!session) return NO;

#if FORCE_RINGTONE_CATEGORY
    if (!forceMixWithOthers) {
        NSError *rtErr = nil;
        BOOL rtOK = [session setCategory:(AVAudioSessionCategory)@"Ringtone"
                                    mode:AVAudioSessionModeDefault
                      routeSharingPolicy:AVAudioSessionRouteSharingPolicyDefault
                                 options:origOptions
                                   error:&rtErr];
        if (rtOK && !rtErr) {
            return YES;
        }
    }
#endif

    AVAudioSessionCategoryOptions opts = origOptions |
                                         AVAudioSessionCategoryOptionDefaultToSpeaker |
                                         AVAudioSessionCategoryOptionAllowBluetoothA2DP;
    if (forceMixWithOthers || isSpringBoardProcess()) {
        opts |= AVAudioSessionCategoryOptionMixWithOthers;
    }

    BOOL ok = [session setCategory:AVAudioSessionCategoryPlayAndRecord
                              mode:AVAudioSessionModeDefault
                routeSharingPolicy:AVAudioSessionRouteSharingPolicyDefault
                           options:opts
                             error:outError];
    if (ok) {
        applySpeakerOverride(session);
    }
    return ok;
}

static NSString *uiSoundPathForID(SystemSoundID soundID, float *outVolume) {
    switch (soundID) {
        case 1100: // Lock button sound
            if (outVolume) *outVolume = kLockSoundVolume;
            return @"/System/Library/Audio/UISounds/lock.caf";
        case 1104: // Legacy keyboard click / Tock
        case 1123: // Standard keyboard click
            if (outVolume) *outVolume = kKeyboardClickVolume;
            return @"/System/Library/Audio/UISounds/key_press_click.caf";
        case 1155: // Keyboard delete click
            if (outVolume) *outVolume = kKeyboardClickVolume;
            return @"/System/Library/Audio/UISounds/key_press_delete.caf";
        case 1156: // Keyboard modifier click
            if (outVolume) *outVolume = kKeyboardClickVolume;
            return @"/System/Library/Audio/UISounds/key_press_modifier.caf";
        default:
            return nil;
    }
}

static BOOL playUISoundOnSpeaker(SystemSoundID soundID) {
    float volume = kKeyboardClickVolume;
    NSString *path = uiSoundPathForID(soundID, &volume);
    if (!path) return NO;

    AVAudioSession *session = [AVAudioSession sharedInstance];
    if (!session || hasWirelessOutput(session) || !isHeadphonesOutput(session)) {
        return NO;
    }
    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
        return NO;
    }

    [g_uiSoundLock lock];
    t_inHook = YES;

    BOOL hasTargetCat = [session.category isEqualToString:AVAudioSessionCategoryPlayAndRecord] &&
                        (session.categoryOptions & AVAudioSessionCategoryOptionDefaultToSpeaker);
    if (!g_uiSessionReady || !hasTargetCat) {
        if (!hasTargetCat) {
            applyTargetCategory(session, session.categoryOptions, YES, NULL);
        }
        NSError *activeErr = nil;
        if ([session setActive:YES error:&activeErr]) {
            g_uiSessionReady = YES;
        }
        applySpeakerOverride(session);
    }

    NSNumber *key = @(soundID);
    AVAudioPlayer *player = g_uiPlayers[key];
    if (!player) {
        NSURL *url = [NSURL fileURLWithPath:path];
        NSError *playerErr = nil;
        player = [[AVAudioPlayer alloc] initWithContentsOfURL:url error:&playerErr];
        if (player && !playerErr) {
            player.volume = volume;
            [player prepareToPlay];
            g_uiPlayers[key] = player;
        } else {
            player = nil;
        }
    }

    BOOL played = NO;
    if (player) {
        player.currentTime = 0;
        played = [player play];
    }

    t_inHook = NO;
    [g_uiSoundLock unlock];
    return played;
}

static void hooked_AudioServicesPlaySystemSound(SystemSoundID inSystemSoundID) {
    if (!t_inHook && playUISoundOnSpeaker(inSystemSoundID)) {
        return;
    }
    if (orig_AudioServicesPlaySystemSound) {
        orig_AudioServicesPlaySystemSound(inSystemSoundID);
    }
}

static void hooked_AudioServicesPlaySystemSoundWithCompletion(SystemSoundID inSystemSoundID,
                                                              void (^inCompletionBlock)(void)) {
    if (!t_inHook && playUISoundOnSpeaker(inSystemSoundID)) {
        if (inCompletionBlock) {
            inCompletionBlock();
        }
        return;
    }
    if (orig_AudioServicesPlaySystemSoundWithCompletion) {
        orig_AudioServicesPlaySystemSoundWithCompletion(inSystemSoundID, inCompletionBlock);
    }
}

static void handleRouteChange(NSNotification *note) {
    [g_uiSoundLock lock];
    g_uiSessionReady = NO;
    [g_uiSoundLock unlock];

    if (t_inHook) return;

    AVAudioSession *session = (AVAudioSession *)note.object;
    if (![session isKindOfClass:[AVAudioSession class]]) {
        session = [AVAudioSession sharedInstance];
    }
    if (!session || hasWirelessOutput(session) || !isHeadphonesOutput(session)) {
        return;
    }

    NSNumber *reasonNum = note.userInfo[AVAudioSessionRouteChangeReasonKey];
    if (reasonNum && reasonNum.unsignedIntegerValue == AVAudioSessionRouteChangeReasonOverride) {
        return;
    }

    if ([session.category isEqualToString:@"Ringtone"]) {
        return;
    }

    t_inHook = YES;
    if (![session.category isEqualToString:AVAudioSessionCategoryPlayAndRecord] ||
        !(session.categoryOptions & AVAudioSessionCategoryOptionDefaultToSpeaker)) {
        applyTargetCategory(session, session.categoryOptions, isSpringBoardProcess(), NULL);
    } else {
        applySpeakerOverride(session);
    }
    t_inHook = NO;
}

static void handleInterruption(NSNotification *note) {
    [g_uiSoundLock lock];
    g_uiSessionReady = NO;
    [g_uiSoundLock unlock];
}

%hook AVAudioSession

- (BOOL)setCategory:(AVAudioSessionCategory)category error:(NSError **)outError {
    if (t_inHook || hasWirelessOutput(self) || [category isEqualToString:@"Ringtone"]) {
        return %orig;
    }
    t_inHook = YES;
    BOOL ok = applyTargetCategory(self, 0, NO, outError);
    t_inHook = NO;
    return ok;
}

- (BOOL)setCategory:(AVAudioSessionCategory)category
        withOptions:(AVAudioSessionCategoryOptions)options
              error:(NSError **)outError {
    if (t_inHook || hasWirelessOutput(self) || [category isEqualToString:@"Ringtone"]) {
        return %orig;
    }
    t_inHook = YES;
    BOOL ok = applyTargetCategory(self, options, NO, outError);
    t_inHook = NO;
    return ok;
}

- (BOOL)setCategory:(AVAudioSessionCategory)category
               mode:(AVAudioSessionMode)mode
            options:(AVAudioSessionCategoryOptions)options
              error:(NSError **)outError {
    if (t_inHook || hasWirelessOutput(self) || [category isEqualToString:@"Ringtone"]) {
        return %orig;
    }
    t_inHook = YES;
    BOOL ok = applyTargetCategory(self, options, NO, outError);
    t_inHook = NO;
    return ok;
}

- (BOOL)setCategory:(AVAudioSessionCategory)category
               mode:(AVAudioSessionMode)mode
 routeSharingPolicy:(AVAudioSessionRouteSharingPolicy)policy
            options:(AVAudioSessionCategoryOptions)options
              error:(NSError **)outError {
    if (t_inHook || hasWirelessOutput(self) || [category isEqualToString:@"Ringtone"]) {
        return %orig;
    }
    t_inHook = YES;
    BOOL ok = applyTargetCategory(self, options, NO, outError);
    t_inHook = NO;
    return ok;
}

- (BOOL)setActive:(BOOL)active error:(NSError **)outError {
    if (t_inHook || !active || hasWirelessOutput(self) || [self.category isEqualToString:@"Ringtone"]) {
        return %orig;
    }
    t_inHook = YES;
    if (![self.category isEqualToString:AVAudioSessionCategoryPlayAndRecord] ||
        !(self.categoryOptions & AVAudioSessionCategoryOptionDefaultToSpeaker)) {
        applyTargetCategory(self, self.categoryOptions, isSpringBoardProcess(), NULL);
    }
    BOOL ok = %orig;
    if (ok) {
        applySpeakerOverride(self);
    }
    t_inHook = NO;
    return ok;
}

- (BOOL)setActive:(BOOL)active
      withOptions:(AVAudioSessionSetActiveOptions)options
            error:(NSError **)outError {
    if (t_inHook || !active || hasWirelessOutput(self) || [self.category isEqualToString:@"Ringtone"]) {
        return %orig;
    }
    t_inHook = YES;
    if (![self.category isEqualToString:AVAudioSessionCategoryPlayAndRecord] ||
        !(self.categoryOptions & AVAudioSessionCategoryOptionDefaultToSpeaker)) {
        applyTargetCategory(self, self.categoryOptions, isSpringBoardProcess(), NULL);
    }
    BOOL ok = %orig;
    if (ok) {
        applySpeakerOverride(self);
    }
    t_inHook = NO;
    return ok;
}

- (BOOL)overrideOutputAudioPort:(AVAudioSessionPortOverride)portOverride
                          error:(NSError **)outError {
    if (t_inHook || hasWirelessOutput(self) || [self.category isEqualToString:@"Ringtone"]) {
        return %orig;
    }
    t_inHook = YES;
    BOOL ok = %orig(AVAudioSessionPortOverrideSpeaker, outError);
    t_inHook = NO;
    return ok;
}

%end

%ctor {
    g_uiSoundLock = [[NSRecursiveLock alloc] init];
    g_uiPlayers = [[NSMutableDictionary alloc] init];

    MSHookFunction((void *)AudioServicesPlaySystemSound,
                   (void *)hooked_AudioServicesPlaySystemSound,
                   (void **)&orig_AudioServicesPlaySystemSound);
    MSHookFunction((void *)AudioServicesPlaySystemSoundWithCompletion,
                   (void *)hooked_AudioServicesPlaySystemSoundWithCompletion,
                   (void **)&orig_AudioServicesPlaySystemSoundWithCompletion);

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
