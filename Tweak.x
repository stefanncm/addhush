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

#define kPrefsDomain   @"com.adhush.prefs"
#define kPrefsChanged  "com.adhush.prefs/changed"

// ---------------------------------------------------------------- settings ---

static BOOL gActive = NO;              // tweak is running in this process
static BOOL gForceMix = YES;           // never interrupt or duck other audio
static BOOL gMuteAdScreens = YES;      // mute media while an ad screen is visible
static BOOL gMuteAdsAlways = NO;       // ...even when no music is playing
static BOOL gMuteVideoWithMusic = YES; // mute all app video while music plays
static BOOL gMuteWeb = YES;            // also mute media in web views

static NSInteger gAdScreens = 0;       // ad view controllers on screen now
static NSHashTable *gPlayers;          // weak AVPlayers seen in this process
static NSHashTable *gWebViews;         // weak WKWebViews seen in this process
static BOOL gApplying = NO;            // set while AdHush itself changes mute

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

static BOOL ShouldMuteMedia(void) {
    if (!gActive) return NO;
    BOOL adVisible = gMuteAdScreens && gAdScreens > 0;
    if (adVisible && gMuteAdsAlways) return YES;
    if (!adVisible && !gMuteVideoWithMusic) return NO;
    return OtherAudioPlaying();   // IPC call, so only made when it matters
}

static char kWantedMutedKey;   // what the app itself asked for

static void ApplyToPlayer(AVPlayer *player, BOOL mute) {
    NSNumber *wanted = objc_getAssociatedObject(player, &kWantedMutedKey);
    BOOL target = mute || wanted.boolValue;
    if (player.isMuted != target) {
        gApplying = YES;
        player.muted = target;
        gApplying = NO;
    }
}

static void ApplyToWebView(WKWebView *webView, BOOL mute) {
    NSString *js = [NSString stringWithFormat:@"window.__adhush&&window.__adhush.set(%@)", mute ? @"true" : @"false"];
    [webView evaluateJavaScript:js completionHandler:nil];
}

static void ApplyAll(void) {
    if (!gActive) return;
    BOOL mute = ShouldMuteMedia();
    NSArray *players, *webViews;
    @synchronized (gPlayers)  { players  = gPlayers.allObjects; }
    @synchronized (gWebViews) { webViews = gWebViews.allObjects; }
    for (AVPlayer *p in players) ApplyToPlayer(p, mute);
    if (gMuteWeb) {
        static BOOL lastWebMute = NO;
        // Re-send every tick while muted, so newly loaded pages pick it up.
        if (mute || lastWebMute != mute)
            for (WKWebView *w in webViews) ApplyToWebView(w, mute);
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

static void HookLegacyAudioSession(void) {
    void *sym = dlsym(RTLD_DEFAULT, "AudioSessionSetProperty");
    if (sym) MSHookFunction(sym, (void *)hook_AudioSessionSetProperty, (void **)&orig_AudioSessionSetProperty);
}

%group Media

// -------------------------------------------------------------- AVPlayer ---

%hook AVPlayer

- (void)setMuted:(BOOL)muted {
    if (!gApplying) {
        objc_setAssociatedObject(self, &kWantedMutedKey, @(muted), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        if (!muted && ShouldMuteMedia()) muted = YES;
    }
    %orig(muted);
}

- (void)play {
    if (gActive) { Track(gPlayers, self); ApplyToPlayer(self, ShouldMuteMedia()); }
    %orig;
}

- (void)setRate:(float)rate {
    if (gActive && rate != 0) { Track(gPlayers, self); ApplyToPlayer(self, ShouldMuteMedia()); }
    %orig;
}

- (void)playImmediatelyAtRate:(float)rate {
    if (gActive) { Track(gPlayers, self); ApplyToPlayer(self, ShouldMuteMedia()); }
    %orig;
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
                if (gActive && (gPlayers.count || gWebViews.count)) ApplyAll();
            }];
        }];
    }
}
