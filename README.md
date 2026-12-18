# AdHush

A tweak for **Dopamine** (rootless) and **Dopamine roothide**, iOS 15.0 – 17.3.1.
It keeps your music playing while apps and games show ads. That works for Apple Music,
YouTube (background play), Spotify, YouTube Music and any other player.

## Supported iOS versions

**iOS 15.0 – 17.3.1**, on Dopamine (rootless) and Dopamine roothide.

Tested on iOS **15.6, 16.2, 16.5.1 and 17.3.1**.

Dopamine 3 also runs on newer iOS on some devices (up to 18.7.1, and 26.0 – 26.0.1 on
A12/A13). AdHush has **not been tested** there, so those versions are not supported for now.
It may work, but you install it at your own risk. Reports are welcome in the
[issues](https://github.com/stefanncm/adhush/issues).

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

3. **Volume control** (Settings → AdHush):
   - *Ad volume:* how loud ads play, 0–100% (default 0 = silent). Web ads can only
     be on or off, so they are muted below 50%.
   - *App sounds over music:* how loud game and app sounds play while your music is on,
     0–100% (default 100 = unchanged). Covers Unity, FMOD, OpenAL, `AVAudioPlayer` and
     `AVAudioEngine`. Short system sounds (`AudioServicesPlaySystemSound`) can't be changed.

   Muting comes off automatically about a second after your music stops,
   and when the ad screen closes.

Settings → **AdHush** lets you switch each part on or off and exclude apps.
Known music and video apps (YouTube, Spotify, Netflix, Twitch, TikTok, podcast apps…)
are skipped by default so they still play normally.

## Install

Requires: `ElleKit` (comes with Dopamine), `PreferenceLoader`, `AltList` (all on the default Dopamine repos).

**Easiest:** add the Sileo source `https://stefanncm.github.io/adhush/` and install AdHush from it.
You get updates automatically.

**By hand:** download from the [latest release](https://github.com/stefanncm/adhush/releases/tag/latest):

| Jailbreak | File |
|---|---|
| Dopamine (rootless) | `AdHush_<version>_rootless_iphoneos-arm64.deb` |
| Dopamine roothide   | `AdHush_<version>_roothide_iphoneos-arm64e.deb` |

Only use packages built on macOS (the release and the Sileo source are). A package
built on Linux has an old-style arm64e slice. On A12+ devices the Settings page then fails
with "The bundle AdHushPrefs.bundle couldn't be loaded … code signature invalid".

Then respring. Kill and reopen any app that was already running.

## Build

```
make package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=rootless   # Theos
make package FINALPACKAGE=1 THEOS_PACKAGE_SCHEME=roothide   # roothide/theos
```

Build on **macOS with Xcode**, or use the included GitHub Actions workflow. Linux
toolchains can only make the *old* arm64e ABI, which iOS 15 and later do not load in arm64e
processes like the Settings app on A12+ devices. The tweak itself is arm64-only on
purpose: App Store apps always run as arm64, even on A12+, so it is not affected.

## Limits

- Ad detection by class name is a heuristic. Ads that use unusual class names are
  still covered by "mute all app video while music plays" and by audio mixing.
- With "Mute all app video while music plays" on, non-ad videos in games
  (cutscenes) are also silent while your music plays. Turn it off if you prefer.
- Game sound effects and game music are not muted: they mix with your music. Use the
  game's own sound setting for those.

## License

GPL-3.0, see [LICENSE](LICENSE).
