# AdHush

A tweak for **Dopamine (rootless)** and **Dopamine roothide** on iOS 15.0 – 16.6.1.
It keeps your music playing while apps and games show ads. That works for Apple Music,
YouTube (background play), Spotify, YouTube Music and any other player.

## What it does

AdHush works only inside App Store apps and games. System apps and SpringBoard are never touched.

1. **Never interrupt other audio.** Ads (and the app itself) usually switch the audio
   session to a non-mixing category. That pauses your music and gives the
   lock-screen controls to the ad. AdHush rewrites every category request
   (`AVAudioSession`, plus the old `AudioSession` C API used by some engines)
   so that the app *mixes* with your music. It also removes "duck others", so your
   music is not turned down either.
2. **Mute ads.**
   - *Ad screens:* full-screen ads from the big networks (AdMob, Unity Ads,
     AppLovin/MAX, ironSource, Meta, Vungle/Liftoff, Mintegral, Pangle, Chartboost,
     AdColony, InMobi, Fyber, Tapjoy, Moloco, Yandex and others) are detected by
     their view-controller class names. Their video is muted while they are on screen.
   - *Video while music plays:* every `AVPlayer` video in the app is muted while
     another app is playing audio. This catches ads the name check misses.
   - *Web ads:* HTML5 ads in `WKWebView` (including iframes) get `<video>`, `<audio>`
     and WebAudio muted the same way.

   Muting comes off automatically about a second after your music stops,
   and when the ad screen closes.

Settings → **AdHush** lets you switch each part on or off and exclude apps.
Known music and video apps (YouTube, Spotify, Netflix, Twitch, TikTok, podcast apps…)
are skipped by default so they still play normally.

## Install

Requires: `ElleKit` (comes with Dopamine), `PreferenceLoader`, `AltList` (all on the default Dopamine repos).

| Jailbreak | Package |
|---|---|
| Dopamine (rootless) | `prebuilt/com.adhush.tweak_1.0.0_iphoneos-arm64.deb` |
| Dopamine roothide   | `prebuilt/com.adhush.tweak_1.0.0_iphoneos-arm64e.deb` |

Open the .deb in Sileo/Zebra, then respring. Kill and reopen any app that was already running.

## Build

```
make package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=rootless   # Theos
make package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=roothide   # roothide/theos
```

Build on **macOS with Xcode**, or use the included GitHub Actions workflow. Linux
toolchains can only make the *old* arm64e ABI, which iOS 15/16 does not load in arm64e
processes like the Settings app on A12+ devices. The tweak itself is arm64-only on
purpose: App Store apps always run as arm64, even on A12+, so it is not affected.

## Limits

- Ad detection by class name is a heuristic. Ads that use unusual class names are
  still covered by "mute all app video while music plays" and by audio mixing.
- With "Mute all app video while music plays" on, non-ad videos in games
  (cutscenes) are also silent while your music plays. Turn it off if you prefer.
- Game sound effects and game music are not muted: they mix with your music. Use the
  game's own sound setting for those.
