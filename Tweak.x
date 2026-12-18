// AdHush: keep your music playing while apps and games show ads.
//
// Works in two ways, inside App Store apps only:
//  1. Mix instead of interrupt: every AVAudioSession / AudioSession category the
//     app asks for is changed so that it mixes with other audio. The app (and
//     any ad SDK inside it) can no longer stop Apple Music, YouTube, Spotify...
//  2. Mute ads: video players (AVPlayer) and web media (WKWebView <video>,
//     <audio>, WebAudio) are muted while ad screens are shown and/or while
//     another app is playing audio.
//
// Built the same way for rootless and roothide: there are no hard-coded file
// paths, and settings are read through cfprefsd.

#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <WebKit/WebKit.h>
#import <objc/runtime.h>
#import <notify.h>
#import <dlfcn.h>
#import <substrate.h>
#import <stdatomic.h>

#define kPrefsDomain   @"com.adhush.prefs"
#define kPrefsChanged  "com.adhush.prefs/changed"

// ---------------------------------------------------------------- settings ---

static BOOL gActive = NO;              // tweak is running in this process
static BOOL gForceMix = YES;           // never interrupt or duck other audio
static BOOL gMuteAdScreens = YES;      // mute media while an ad screen is visible
static BOOL gMuteAdsAlways = NO;       // ...even when no music is playing
static BOOL gMuteVideoWithMusic = YES; // mute all app video while music plays
static BOOL gMuteWeb = YES;            // also mute media in web views
static float gAdVolume = 0;            // how loud ads play (0 = muted, 1 = untouched)
static float gAppVolume = 1;           // app/game sounds while music plays

static NSInteger gAdScreens = 0;       // ad view controllers on screen now
static NSHashTable *gPlayers;          // weak AVPlayers seen in this process
static NSHashTable *gWebViews;         // weak WKWebViews seen in this process
static NSHashTable *gAudioPlayers;     // weak AVAudioPlayers
static NSHashTable *gEngines;          // weak AVAudioEngines
static BOOL gApplying = NO;            // set while AdHush itself changes volume
static BOOL gOtherAudio = NO;          // last known: is another app playing?
static _Atomic float gSoundGain = 1;   // gain for low-level game audio (render thread)

// Apps that are themselves music or video players. AdHush never touches them.
static NSArray<NSString *> *KnownMediaApps(void) {
    return @[
        @"com.google.ios.youtube", @"com.google.ios.youtubemusic",
        @"com.google.ios.youtubeunplugged", @"com.google.ios.youtubekids",
        @"com.spotify.client", @"com.soundcloud.TouchApp", @"com.deezer.Deezer",
        @"com.aspiro.TIDAL", @"com.amazon.mp3.AppleMusic", @"com.amazon.mp3",
        @"com.pandora", @"com.audible.iphone", @"com.shazam.Shazam",
        @"com.netflix.Netflix", @"tv.twitch", @"com.disney.disneyplus",
        @"com.hbo.hbonow", @"com.wbd.stream", @"com.amazon.aiv.AIVApp",
        @"com.plexapp.plex", @"org.videolan.vlc-ios", @"com.firecore.infuse",
        @"com.vk.vkclient", @"ru.yandex.music", @"com.anghami.anghami",
        @"com.napster.napster", @"com.qobuz.QobuzMobile", @"fm.castbox.audiobook.radio.podcast",
        @"com.overcast.overcast-ios", @"com.bitwiz.pocketcasts", @"au.com.shiftyjelly.podcasts",
        @"com.vimeo", @"com.zhiliaoapp.musically", @"com.ss.iphone.ugc.Ame",
    ];
}

static BOOL PrefBool(NSDictionary *p, NSString *key, BOOL def) {
    id v = p[key];
    return [v respondsToSelector:@selector(boolValue)] ? [v boolValue] : def;
}

static float PrefPercent(NSDictionary *p, NSString *key, float def) {
    id v = p[key];
    float f = [v respondsToSelector:@selector(floatValue)] ? [v floatValue] / 100.f : def;
    return f < 0 ? 0 : f > 1 ? 1 : f;
}

static void LoadPrefs(void) {
    NSDictionary *p = [[[NSUserDefaults alloc] initWithSuiteName:kPrefsDomain] dictionaryRepresentation] ?: @{};
    NSString *bid = NSBundle.mainBundle.bundleIdentifier ?: @"";

    BOOL enabled = PrefBool(p, @"enabled", YES);
    BOOL skipKnown = PrefBool(p, @"skipKnownMediaApps", YES);
    NSArray *excluded = [p[@"excludedApps"] isKindOfClass:NSArray.class] ? p[@"excludedApps"] : @[];

    gForceMix           = PrefBool(p, @"forceMix", YES);
    gMuteAdScreens      = PrefBool(p, @"muteAdScreens", YES);
    gMuteAdsAlways      = PrefBool(p, @"muteAdsAlways", NO);
    gMuteVideoWithMusic = PrefBool(p, @"muteVideoWithMusic", YES);
    gMuteWeb            = PrefBool(p, @"muteWeb", YES);
    gAdVolume           = PrefPercent(p, @"adVolume", 0);
    gAppVolume          = PrefPercent(p, @"appVolume", 1);

    gActive = enabled
        && ![excluded containsObject:bid]
        && !(skipKnown && [KnownMediaApps() containsObject:bid]);
}

// Only third-party apps (games and App Store apps) are affected. System apps,
// SpringBoard and daemons are left alone.
static BOOL IsAppStoreApp(void) {
    NSString *path = NSBundle.mainBundle.bundlePath;
    return [path hasSuffix:@".app"]
        && [path containsString:@"/containers/Bundle/Application/"];
}

// ------------------------------------------------------------- mute logic ---

static BOOL OtherAudioPlaying(void) {
    return AVAudioSession.sharedInstance.isOtherAudioPlaying;
}

// Volume factor for video (AVPlayer) and web media: 1 = leave alone.
static float MediaScale(BOOL other) {
    if (!gActive) return 1;
    BOOL adVisible = gMuteAdScreens && gAdScreens > 0;
    if (adVisible && (gMuteAdsAlways || other)) return gAdVolume;   // an ad is showing
    if (!other) return 1;
    return gMuteVideoWithMusic ? gAdVolume : gAppVolume;           // video while music plays
}

// Volume factor for the app's other sounds (game audio, sound effects).
static float SoundScale(BOOL other) {
    return (gActive && other) ? gAppVolume : 1;
}

static char kWantedMutedKey;    // what the app itself asked for
static char kWantedVolumeKey;

static float Wanted(id obj, const void *key, float def) {
    NSNumber *n = objc_getAssociatedObject(obj, key);
    return n ? n.floatValue : def;
}

static void ApplyToPlayer(AVPlayer *player, float scale) {
    BOOL muted = Wanted(player, &kWantedMutedKey, 0) != 0 || scale <= 0.001f;
    float volume = Wanted(player, &kWantedVolumeKey, 1) * scale;
    gApplying = YES;
    if (player.isMuted != muted) player.muted = muted;
    if (fabsf(player.volume - volume) > 0.001f) player.volume = volume;
    gApplying = NO;
}

static void ApplyToAudioPlayer(AVAudioPlayer *player, float scale) {
    float volume = Wanted(player, &kWantedVolumeKey, 1) * scale;
    gApplying = YES;
    if (fabsf(player.volume - volume) > 0.001f) player.volume = volume;
    gApplying = NO;
}

static void ApplyToEngine(AVAudioEngine *engine, float scale) {
    AVAudioMixerNode *mixer = engine.mainMixerNode;
    float volume = Wanted(engine, &kWantedVolumeKey, 1) * scale;
    if (fabsf(mixer.outputVolume - volume) > 0.001f) mixer.outputVolume = volume;
}

// Web pages on iOS cannot set a video's volume, so web media is either on or muted.
static void ApplyToWebView(WKWebView *webView, BOOL mute) {
    NSString *js = [NSString stringWithFormat:@"window.__adhush&&window.__adhush.set(%@)", mute ? @"true" : @"false"];
    [webView evaluateJavaScript:js completionHandler:nil];
}

static NSArray *Snapshot(NSHashTable *table) {
    @synchronized (table) { return table.allObjects; }
}

static void ApplyAll(void) {
    // When AdHush is off for this app every scale is 1, which also undoes
    // anything it turned down earlier.
    gOtherAudio = gActive && OtherAudioPlaying();
    float media = MediaScale(gOtherAudio), sound = SoundScale(gOtherAudio);
    atomic_store(&gSoundGain, sound);

    for (AVPlayer *p in Snapshot(gPlayers)) ApplyToPlayer(p, media);
    for (AVAudioPlayer *p in Snapshot(gAudioPlayers)) ApplyToAudioPlayer(p, sound);
    for (AVAudioEngine *e in Snapshot(gEngines)) ApplyToEngine(e, sound);
    if (gMuteWeb) {
        static BOOL lastWebMute = NO;
        BOOL mute = media < 0.5f;
        // Re-send every tick while muted, so newly loaded pages pick it up.
        if (mute || lastWebMute != mute)
            for (WKWebView *w in Snapshot(gWebViews)) ApplyToWebView(w, mute);
        lastWebMute = mute;
    }
}

static void Track(NSHashTable *table, id obj) {
    @synchronized (table) { [table addObject:obj]; }
}

// ------------------------------------------------------ ad screen detection ---

// Class names used by the big ad networks for their full-screen ads
// (AdMob, Unity, AppLovin/MAX, ironSource, Vungle/Liftoff, Meta, Mintegral,
// Pangle, Chartboost, AdColony, InMobi, Fyber/DT, Tapjoy, MoPub, Moloco, Yandex...).
static BOOL IsAdClassName(NSString *name) {
    static NSArray *prefixes, *infixes;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        prefixes = @[@"GAD", @"UADS", @"USRV", @"UnityAds", @"ALAppLovin", @"ALVideo",
                     @"ALInterstitial", @"ALFullscreen", @"MAAd", @"ALMAX", @"IronSource",
                     @"ISInterstitial", @"ISRewarded", @"ISDemand", @"VungleSDK", @"VNG",
                     @"VungleAd", @"Liftoff", @"FBInterstitialAd", @"FBRewardedVideoAd",
                     @"FBAdView", @"FBNativeAd", @"FBAudienceNetwork", @"MTG", @"BURewarded",
                     @"BUFullscreen", @"BUNativeExpress", @"PAG", @"CHB", @"AdColony", @"ADC",
                     @"IMInterstitial", @"IAFullscreen", @"IAVideo", @"DTB", @"TJPlacement",
                     @"Tapjoy", @"MPInterstitial", @"MPFullscreen", @"MPRewarded", @"Moloco",
                     @"BDM", @"YMA", @"SMA", @"Kidoz", @"AdMob", @"GoogleMobileAds",
                     @"AppLovinSDK", @"IASDK", @"Ogury", @"OGA", @"HyprMX", @"Mintegral",
                     @"Pangle", @"BigoAds", @"Smaato", @"SuperAwesome", @"VerveAd"];
        infixes  = @[@"Interstitial", @"RewardedVideo", @"RewardedAd", @"FullScreenAd",
                     @"FullscreenAd", @"AdViewController", @"VideoAdViewController",
                     @"AdPlayer", @"AdWebView"];
    });
    for (NSString *p in prefixes) if ([name hasPrefix:p]) return YES;
    for (NSString *i in infixes)  if ([name containsString:i]) return YES;
    return NO;
}

static char kCountedKey;

static void AdScreenChanged(void) {
    dispatch_async(dispatch_get_main_queue(), ^{ ApplyAll(); });
}

// ---------------------------------------------------------- audio session ---

// Make any requested category mix with other audio instead of interrupting it.
static void AdjustCategory(NSString **category, AVAudioSessionCategoryOptions *options,
                           AVAudioSessionRouteSharingPolicy *policy) {
    if (!gActive || !gForceMix) return;
    NSString *c = *category;
    if ([c isEqualToString:AVAudioSessionCategorySoloAmbient]) {
        *category = AVAudioSessionCategoryAmbient;   // same rules, but mixes
    } else if ([c isEqualToString:AVAudioSessionCategoryPlayback] ||
               [c isEqualToString:AVAudioSessionCategoryPlayAndRecord] ||
               [c isEqualToString:AVAudioSessionCategoryMultiRoute]) {
        *options |= AVAudioSessionCategoryOptionMixWithOthers;
    }
    *options &= ~(AVAudioSessionCategoryOptionDuckOthers |
                  AVAudioSessionCategoryOptionInterruptSpokenAudioAndMixWithOthers);
    if ([*category isEqualToString:AVAudioSessionCategoryAmbient])
        *options &= ~AVAudioSessionCategoryOptionMixWithOthers;   // implied, not allowed
    if (policy && *policy != AVAudioSessionRouteSharingPolicyDefault)
        *policy = AVAudioSessionRouteSharingPolicyDefault;        // long-form forbids mixing
}

%group Main

%hook AVAudioSession

- (BOOL)setCategory:(NSString *)category error:(NSError **)error {
    AVAudioSessionCategoryOptions o = 0;
    NSString *c = category;
    AdjustCategory(&c, &o, NULL);
    if (o) return [self setCategory:c withOptions:o error:error];
    return %orig(c, error);
}

- (BOOL)setCategory:(NSString *)category withOptions:(AVAudioSessionCategoryOptions)options error:(NSError **)error {
    AdjustCategory(&category, &options, NULL);
    return %orig(category, options, error);
}

- (BOOL)setCategory:(NSString *)category mode:(NSString *)mode options:(AVAudioSessionCategoryOptions)options error:(NSError **)error {
    AdjustCategory(&category, &options, NULL);
    return %orig(category, mode, options, error);
}

- (BOOL)setCategory:(NSString *)category mode:(NSString *)mode routeSharingPolicy:(AVAudioSessionRouteSharingPolicy)policy options:(AVAudioSessionCategoryOptions)options error:(NSError **)error {
    AdjustCategory(&category, &options, &policy);
    return %orig(category, mode, policy, options, error);
}

%end

%end // group Main

// Old C API, still used by some game engines and older ad SDKs. It has been
// deprecated since iOS 7, so it is looked up at runtime instead of linked:
// if a future iOS drops it, AdHush still loads and simply skips this hook.
typedef OSStatus (*ASSetPropFn)(AudioSessionPropertyID, UInt32, const void *);
static ASSetPropFn orig_AudioSessionSetProperty;

static OSStatus hook_AudioSessionSetProperty(AudioSessionPropertyID inID, UInt32 inDataSize, const void *inData) {
    ASSetPropFn orig = orig_AudioSessionSetProperty;
    if (!gActive || !gForceMix || !inData) return orig(inID, inDataSize, inData);

    if (inID == kAudioSessionProperty_AudioCategory && inDataSize == sizeof(UInt32)) {
        UInt32 cat = *(const UInt32 *)inData;
        if (cat == kAudioSessionCategory_SoloAmbientSound) cat = kAudioSessionCategory_AmbientSound;
        OSStatus r = orig(inID, sizeof(cat), &cat);
        if (cat == kAudioSessionCategory_MediaPlayback || cat == kAudioSessionCategory_PlayAndRecord) {
            UInt32 yes = 1;
            orig(kAudioSessionProperty_OverrideCategoryMixWithOthers, sizeof(yes), &yes);
        }
        return r;
    }
    if (inID == kAudioSessionProperty_OverrideCategoryMixWithOthers && inDataSize == sizeof(UInt32)) {
        UInt32 yes = 1;
        return orig(inID, sizeof(yes), &yes);
    }
    if (inID == kAudioSessionProperty_OtherMixableAudioShouldDuck && inDataSize == sizeof(UInt32)) {
        UInt32 no = 0;
        return orig(inID, sizeof(no), &no);
    }
    return orig(inID, inDataSize, inData);
}

// Game engines (Unity, FMOD, OpenAL, ...) feed sound straight into the RemoteIO
// output unit through a render callback. Wrap that callback and scale the
// samples it produces by gSoundGain. Runs on the real-time audio thread: no
// locks, no Objective-C, no allocation.
typedef struct {
    AURenderCallback proc;
    void *refCon;
    AudioUnit unit;
    _Atomic int kind;   // 0 = unknown yet, 1 = float32, 2 = int16, 3 = int32, -1 = leave alone
} AHRender;

static int SampleKind(AudioUnit unit) {
    AudioStreamBasicDescription f = {0};
    UInt32 size = sizeof(f);
    if (AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &f, &size) != noErr) return -1;
    if (f.mFormatID != kAudioFormatLinearPCM) return -1;
    if ((f.mFormatFlags & kAudioFormatFlagIsFloat) && f.mBitsPerChannel == 32) return 1;
    if (f.mFormatFlags & kAudioFormatFlagIsFloat) return -1;
    if ((f.mFormatFlags & kAudioFormatFlagIsSignedInteger) && f.mBitsPerChannel == 16) return 2;
    if ((f.mFormatFlags & kAudioFormatFlagIsSignedInteger) && f.mBitsPerChannel == 32) return 3;
    return -1;
}

static OSStatus AHRenderCallback(void *refCon, AudioUnitRenderActionFlags *flags, const AudioTimeStamp *ts,
                                 UInt32 bus, UInt32 frames, AudioBufferList *io) {
    AHRender *r = refCon;
    OSStatus st = r->proc(r->refCon, flags, ts, bus, frames, io);
    float g = atomic_load(&gSoundGain);
    if (st != noErr || !io || g > 0.999f) return st;

    int kind = atomic_load(&r->kind);
    if (kind == 0) { kind = SampleKind(r->unit); atomic_store(&r->kind, kind); }
    for (UInt32 b = 0; b < io->mNumberBuffers; b++) {
        void *d = io->mBuffers[b].mData;
        UInt32 n = io->mBuffers[b].mDataByteSize;
        if (!d) continue;
        if (kind == 1)      { float *s = d;   for (UInt32 i = 0; i < n / 4; i++) s[i] *= g; }
        else if (kind == 2) { SInt16 *s = d;  for (UInt32 i = 0; i < n / 2; i++) s[i] = (SInt16)(s[i] * g); }
        else if (kind == 3) { SInt32 *s = d;  for (UInt32 i = 0; i < n / 4; i++) s[i] = (SInt32)(s[i] * g); }
    }
    return st;
}

typedef OSStatus (*AUSetPropFn)(AudioUnit, AudioUnitPropertyID, AudioUnitScope, AudioUnitElement, const void *, UInt32);
static AUSetPropFn orig_AudioUnitSetProperty;

static BOOL IsOutputUnit(AudioUnit unit) {
    AudioComponentDescription d = {0};
    if (AudioComponentGetDescription(AudioComponentInstanceGetComponent(unit), &d) != noErr) return NO;
    return d.componentType == kAudioUnitType_Output &&
           (d.componentSubType == kAudioUnitSubType_RemoteIO || d.componentSubType == kAudioUnitSubType_VoiceProcessingIO);
}

static OSStatus hook_AudioUnitSetProperty(AudioUnit unit, AudioUnitPropertyID prop, AudioUnitScope scope,
                                          AudioUnitElement elem, const void *data, UInt32 size) {
    if (gActive && prop == kAudioUnitProperty_SetRenderCallback && scope == kAudioUnitScope_Input && elem == 0 &&
        data && size == sizeof(AURenderCallbackStruct) && ((const AURenderCallbackStruct *)data)->inputProc &&
        ((const AURenderCallbackStruct *)data)->inputProc != AHRenderCallback && IsOutputUnit(unit)) {
        const AURenderCallbackStruct *cb = data;
        AHRender *r = calloc(1, sizeof(AHRender));   // lives as long as the unit; tiny and rare
        r->proc = cb->inputProc; r->refCon = cb->inputProcRefCon; r->unit = unit;
        AURenderCallbackStruct wrapped = { AHRenderCallback, r };
        return orig_AudioUnitSetProperty(unit, prop, scope, elem, &wrapped, sizeof(wrapped));
    }
    return orig_AudioUnitSetProperty(unit, prop, scope, elem, data, size);
}

static void HookLegacyAudioSession(void) {
    void *sym = dlsym(RTLD_DEFAULT, "AudioSessionSetProperty");
    if (sym) MSHookFunction(sym, (void *)hook_AudioSessionSetProperty, (void **)&orig_AudioSessionSetProperty);
    MSHookFunction((void *)AudioUnitSetProperty, (void *)hook_AudioUnitSetProperty, (void **)&orig_AudioUnitSetProperty);
}

%group Media

// -------------------------------------------------------------- AVPlayer ---

%hook AVPlayer

- (void)setMuted:(BOOL)muted {
    if (!gApplying) {
        objc_setAssociatedObject(self, &kWantedMutedKey, @(muted), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (gActive) { %orig(muted || MediaScale(gOtherAudio) <= 0.001f); return; }
    }
    %orig(muted);
}

- (void)setVolume:(float)volume {
    if (!gApplying) {
        objc_setAssociatedObject(self, &kWantedVolumeKey, @(volume), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (gActive) { %orig(volume * MediaScale(gOtherAudio)); return; }
    }
    %orig(volume);
}

- (void)play {
    if (gActive) { Track(gPlayers, self); gOtherAudio = OtherAudioPlaying(); ApplyToPlayer(self, MediaScale(gOtherAudio)); }
    %orig;
}

- (void)setRate:(float)rate {
    if (gActive && rate != 0) { Track(gPlayers, self); ApplyToPlayer(self, MediaScale(gOtherAudio)); }
    %orig;
}

- (void)playImmediatelyAtRate:(float)rate {
    if (gActive) { Track(gPlayers, self); ApplyToPlayer(self, MediaScale(gOtherAudio)); }
    %orig;
}

%end

// ---------------------------------------------- game and app sound effects ---

%hook AVAudioPlayer

- (void)setVolume:(float)volume {
    if (!gApplying) {
        objc_setAssociatedObject(self, &kWantedVolumeKey, @(volume), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (gActive) { %orig(volume * SoundScale(gOtherAudio)); return; }
    }
    %orig(volume);
}

- (void)setVolume:(float)volume fadeDuration:(NSTimeInterval)duration {
    objc_setAssociatedObject(self, &kWantedVolumeKey, @(volume), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    %orig(gActive ? volume * SoundScale(gOtherAudio) : volume, duration);
}

- (BOOL)play {
    if (gActive) { Track(gAudioPlayers, self); ApplyToAudioPlayer(self, SoundScale(gOtherAudio)); }
    return %orig;
}

- (BOOL)playAtTime:(NSTimeInterval)time {
    if (gActive) { Track(gAudioPlayers, self); ApplyToAudioPlayer(self, SoundScale(gOtherAudio)); }
    return %orig;
}

%end

%hook AVAudioEngine

- (BOOL)startAndReturnError:(NSError **)error {
    if (gActive) {
        if (!objc_getAssociatedObject(self, &kWantedVolumeKey))
            objc_setAssociatedObject(self, &kWantedVolumeKey, @(self.mainMixerNode.outputVolume), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        Track(gEngines, self);
        ApplyToEngine(self, SoundScale(gOtherAudio));
    }
    return %orig;
}

%end


// ------------------------------------------------------------- WKWebView ---

// Runs in every frame (ads usually live in iframes). Keeps <video>/<audio>
// muted and WebAudio suspended while AdHush says so; the page still sees
// the muted value it set itself.
static NSString *const kWebScript = @"(function(){"
"if(window.__adhush)return;"
"var H={muted:false,ctxs:[]};window.__adhush=H;"
"var P=window.HTMLMediaElement&&HTMLMediaElement.prototype;if(!P)return;"
"var d=Object.getOwnPropertyDescriptor(P,'muted');"
"function ap(e){try{d.set.call(e,H.muted?true:(e.__adhW!==undefined?e.__adhW:d.get.call(e)));}catch(x){}}"
"Object.defineProperty(P,'muted',{configurable:true,enumerable:d.enumerable,"
" get:function(){return this.__adhW!==undefined?this.__adhW:d.get.call(this);},"
" set:function(v){this.__adhW=!!v;d.set.call(this,H.muted?true:!!v);}});"
"var op=P.play;P.play=function(){if(H.muted&&this.__adhW===undefined)this.__adhW=d.get.call(this);ap(this);return op.apply(this,arguments);};"
"document.addEventListener('play',function(e){if(e.target instanceof HTMLMediaElement){if(H.muted&&e.target.__adhW===undefined)e.target.__adhW=d.get.call(e.target);ap(e.target);}},true);"
"var AC=window.AudioContext||window.webkitAudioContext,rs;"
"if(AC){rs=AC.prototype.resume;"
" AC.prototype.resume=function(){if(H.muted)return Promise.resolve();return rs.apply(this,arguments);};"
" var W=class extends AC{constructor(){super(...arguments);H.ctxs.push(this);if(H.muted)try{this.suspend();}catch(x){}}};"
" if(window.AudioContext)window.AudioContext=W;if(window.webkitAudioContext)window.webkitAudioContext=W;}"
"H.set=function(m){m=!!m;var ch=m!==H.muted;H.muted=m;"
" document.querySelectorAll('video,audio').forEach(function(e){if(m&&e.__adhW===undefined)e.__adhW=d.get.call(e);ap(e);});"
" if(ch)H.ctxs.forEach(function(c){try{m?c.suspend():rs.call(c);}catch(x){}});"
" for(var i=0;i<window.frames.length;i++)try{window.frames[i].postMessage({__adhush:m},'*');}catch(x){}};"
"window.addEventListener('message',function(e){if(e.data&&typeof e.data==='object'&&'__adhush' in e.data)H.set(e.data.__adhush);});"
"})();";

%hook WKWebView

- (instancetype)initWithFrame:(CGRect)frame configuration:(WKWebViewConfiguration *)configuration {
    if (gActive && gMuteWeb && configuration) {
        WKUserScript *s = [[WKUserScript alloc] initWithSource:kWebScript
                                                 injectionTime:WKUserScriptInjectionTimeAtDocumentStart
                                              forMainFrameOnly:NO];
        [configuration.userContentController addUserScript:s];
    }
    WKWebView *w = %orig;
    if (w && gActive && gMuteWeb) Track(gWebViews, w);
    return w;
}

%end

// ------------------------------------------------------ ad view controllers ---

%hook UIViewController

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    if (gActive && !objc_getAssociatedObject(self, &kCountedKey) &&
        IsAdClassName(NSStringFromClass(self.class))) {
        objc_setAssociatedObject(self, &kCountedKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        gAdScreens++;
        AdScreenChanged();
    }
}

- (void)viewDidDisappear:(BOOL)animated {
    %orig;
    if (objc_getAssociatedObject(self, &kCountedKey)) {
        objc_setAssociatedObject(self, &kCountedKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (gAdScreens > 0) gAdScreens--;
        AdScreenChanged();
    }
}

%end

%end // group Media

// ------------------------------------------------------------------ setup ---

%ctor {
    @autoreleasepool {
        if (!IsAppStoreApp()) return;

        gPlayers  = [NSHashTable weakObjectsHashTable];
        gWebViews = [NSHashTable weakObjectsHashTable];
        gAudioPlayers = [NSHashTable weakObjectsHashTable];
        gEngines  = [NSHashTable weakObjectsHashTable];
        LoadPrefs();

        int token;
        notify_register_dispatch(kPrefsChanged, &token, dispatch_get_main_queue(), ^(int t) {
            LoadPrefs();
            ApplyAll();
        });

        %init(Main);
        %init(Media);
        HookLegacyAudioSession();

        // An app that never sets a category gets SoloAmbient, which stops other
        // audio as soon as it plays a sound. Switch it to a mixing category.
        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidFinishLaunchingNotification
                                                          object:nil queue:NSOperationQueue.mainQueue
                                                      usingBlock:^(NSNotification *n) {
            AVAudioSession *s = AVAudioSession.sharedInstance;
            if (gActive && gForceMix && [s.category isEqualToString:AVAudioSessionCategorySoloAmbient])
                [s setCategory:AVAudioSessionCategoryAmbient error:nil];

            // Music can start or stop at any time: check about once a second
            // whether the mute state of players and web views should change.
            [NSTimer scheduledTimerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *t) {
                ApplyAll();   // one quick check a second; also resets gain when disabled
            }];
        }];
    }
}
