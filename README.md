# smixer


# THIS ENTIRE APP WAS WRITTEN WITH OPUS 5.0 IN 6 PROMPTS, CODE COMPLETE IN 2.

- can you make me an app that allows my apple silicone macbook to control each granular open app's sound volume
- it says no apps r playing audio, idc about that i want to b e able to still do it with any open apps so when they do start
- lets rename everything so the app can be called smixer
- no i want it to be com.visgotti.smixer
- also any way to host a dmg on github?
- okay now commit everything one last time, and get everything pushed to a public github repo called smixer (my gh cli is authenticated) and then do whatever you gotta do to get our v1 dmg in the releases page

A menu bar app that gives every open app its own volume slider on Apple Silicon Macs —
the per-app mixer macOS doesn't ship.

Every app you have open gets a row whether or not it is currently making a sound, so
you can set an app's volume ahead of time and have it take effect the moment it starts
playing.

## Requirements

- macOS 14.4 or later (Apple Silicon or Intel)
- Xcode command line tools

## Build and run

```sh
./build.sh          # produces dist/smixer.app
open dist/smixer.app
```

`build.sh` deletes `dist/` on every run, so copy the app somewhere stable before you
rely on it:

```sh
cp -R dist/smixer.app /Applications/
```

The first time it taps an app, macOS asks for system audio access — grant it under
**System Settings → Privacy & Security → Screen & System Audio Recording**.

## Open it at login

Login items point at a fixed path, so install to `/Applications` first (above) — a
login item aimed at `dist/` breaks the next time you build.

Then add it through **System Settings → General → Login Items & Extensions → Open at
Login → `+`**, and pick `/Applications/smixer.app`. Remove it from the same list to
stop it launching. smixer is a menu bar app (`LSUIElement`), so it starts silently
with no window and no Dock icon.

There is a scripted equivalent, but prefer the panel above: this one only works once
you have granted your terminal permission to control System Events under **System
Settings → Privacy & Security → Automation**, and fails with `error -1743` until you
do.

```sh
osascript -e 'tell application "System Events" to make login item at end \
  with properties {path:"/Applications/smixer.app", hidden:true}'

osascript -e 'tell application "System Events" to delete login item "smixer"'
```

## How it works

macOS exposes no public per-process volume control, so smixer builds one out of
Core Audio process taps (macOS 14.4+). No kernel extension, no virtual audio driver,
nothing to install into `/Library/Audio`.

1. Each app you adjust gets a **process tap** created with `CATapMutedWhenTapped`.
   That mutes the app on the real output device and routes its audio to us instead.
2. Those taps and the current output device are gathered into one **private aggregate
   device**, so a single IOProc sees every tapped app as an input stream and the
   speakers as the output.
3. The IOProc multiplies each app by its gain, sums them into the output, ramps
   gain changes across the buffer to avoid zipper noise, and clamps the result.

Apps left at 100% are **never tapped** — they keep the untouched, zero-latency system
path. An app only enters the mixer when you actually move its slider or mute it.

## Behaviour notes

- **Every open app is listed**, playing or not. Adjust a silent app and the row shows a
  clock icon: the setting is stored and applied automatically the instant that app
  opens an audio stream. Background audio sources that aren't apps (daemons, XPC
  services, command line players) appear only while they're audible or adjusted.
- **Volumes are remembered** per bundle ID, so they survive relaunching either app,
  and an adjusted app keeps its row even while it isn't running.
- **One row per app.** Chromium, Electron and Safari play through helper processes;
  those are folded into the host app's row and tapped together as one.
- **Boost to 150%** is available above unity; the output is hard-clamped so it
  distorts rather than wraps.
- **Changing volume is glitch-free.** Only adding or removing an app from the mixer
  rebuilds the aggregate device, and those rebuilds are debounced by 400 ms.
- **Following the output device.** Switching your Mac's output rebuilds the mixer
  automatically.
- **Helper processes are named for their host app.** Chromium and Electron play audio
  from nested helper `.app`s, so smixer reports the outermost bundle
  ("Brave Browser", not "Brave Browser Helper"). Safari's audio comes from a WebKit
  XPC service and is labelled "Safari (web audio)".
- **Paused apps stay listed** for two minutes so you can still adjust them.
- **Crash safety.** Taps mute the app they capture, so a stranded tap would leave an
  app silent. smixer tears down on quit and on SIGINT/SIGTERM, and sweeps stray
  aggregate devices and taps from a previous run at launch.

## When sound or the whole Mac slows down

macOS's sound service, `coreaudiod`, has a bug that tapping apps brings out. When apps that
smixer has adjusted **end at about the same time** (a test run closing its browsers, say), the
service can get stuck. It stops cleaning up after apps that end, and its memory and CPU use
grow until the Mac crawls: 38 GB and seven cores after one night. On macOS 26.3 it happened
with every way of tapping single apps that was tried. Apps left at 100% are not tapped, and
the same test never got the service stuck with those.

**smixer frees it by itself.** Once a second it looks for apps that have ended but still hold
a sound stream. When one has for five seconds, smixer changes the output device's sample rate
and changes it back. That stops the device for a moment and lets the service finish. It costs
two gaps of about a tenth of a second, so while something else is playing smixer waits up to a
minute for quiet. `SoundServiceRescue.swift` says what the service is stuck on, and this says
how often it was needed:

```sh
/usr/bin/log show --last 1d --predicate 'subsystem == "com.visgotti.smixer" && category == "rescue"'
```

**sound-guard is for what is left:** an output device that has only one sample rate, and a
service that no longer answers at all. It is a small system service that looks every 30 seconds
and restarts the sound service. It lets a stuck one wait for a quiet moment, but never past
250 MB. A restart that brings no answer is not repeated. Sound drops out for some seconds.

```sh
sudo ./guard/install.sh         # install or update it
./guard/sound-guard --check     # what does it see right now?
cat /Library/Logs/sound-guard.log
sudo ./guard/uninstall.sh
./guard/test.sh                 # its tests
```

Restarting the service by hand works too, but do it together with macOS's AirPlay helper:
the helper registers twice as often at every restart, and after about thirteen of them the
service hangs.

```sh
sudo killall AirPlayXPCHelper coreaudiod
```

## Verifying it

There's a headless self-test that exercises the whole audio path — process
enumeration, tap creation, aggregate device, and the realtime mix — and checks the
output level actually matches the requested gain:

```sh
# play something first, then:
./dist/smixer.app/Contents/MacOS/smixer --selftest 0.25 5
```

There is also an end-to-end check of the pre-set path, which plays a test tone,
adjusts it, stops it entirely, and confirms it is re-tapped at the remembered volume
when it plays again — with no further input:

```sh
./dist/smixer.app/Contents/MacOS/smixer --presettest
./dist/smixer.app/Contents/MacOS/smixer --dump        # what the HAL reports
```

A third one gets macOS's sound service stuck on purpose and shows that smixer frees it, here
three times. Run it with nothing playing, and again after a macOS update. `open` starts it, so
that it has smixer's own permission to hear other apps:

```sh
open -n -W --stdout "$PWD/dist/rescue.txt" dist/smixer.app --args --rescuetest 3
cat dist/rescue.txt
```

The unit tests need no sound at all:

```sh
swift test
```

```
  output device: WH-1000XM4 [AC-80-0A-CB-46-29:output]
  28 audio process(es) known to the HAL
    playing: Brave Browser  pid=74972  bundle=com.brave.Browser.helper
  tapping Brave Browser at 25% for 5.0s...
  peak in:  0.6612
  peak out: 0.1653 (expected ~ in x 0.25)
  OK: output tracks input at the requested gain
```

## Shipping a build

```sh
./package-dmg.sh        # produces dist/smixer-1.0.dmg
```

The image is a normal drag-to-Applications disk image: the app plus an `/Applications`
symlink to drop it on.

### Hosting it on GitHub

GitHub does host binaries, but on **Releases** rather than in the repository itself —
release assets are up to 2 GB each and do not count towards repository size. Do not
commit the `.dmg`.

```sh
gh release create v1.0 dist/smixer-1.0.dmg \
  --title "smixer 1.0" \
  --notes "Per-app volume control for macOS."
```

Replacing the asset on an existing release:

```sh
gh release upload v1.0 dist/smixer-1.0.dmg --clobber
```

Without the `gh` CLI, the same thing lives under **Releases → Draft a new release**,
where the DMG can be dragged into the attachments box.

### Gatekeeper

This matters before you send the DMG to anyone. `build.sh` signs with whatever
certificate it finds locally, and an **Apple Development** certificate is fine on your
own Mac but is not a distribution identity. Downloaded on someone else's machine the
app is quarantined and refuses to open by double-click. They can still run it with
**right-click → Open → Open**, or clear the flag:

```sh
xattr -dr com.apple.quarantine /Applications/smixer.app
```

For a DMG that just opens, the app needs a **Developer ID Application** certificate
(paid Apple Developer account) and notarization:

```sh
codesign --force --options runtime --timestamp \
  --sign "Developer ID Application: NAME (TEAMID)" dist/smixer.app
./package-dmg.sh
xcrun notarytool submit dist/smixer-1.0.dmg \
  --apple-id you@example.com --team-id TEAMID \
  --password APP_SPECIFIC_PASSWORD --wait
xcrun stapler staple dist/smixer-1.0.dmg
```

Notarization requires the hardened runtime (`--options runtime`), which is why it is
in that command. Process taps keep working under it — no extra entitlement is needed.

## Layout

| Path | Purpose |
| --- | --- |
| `Sources/smixer/MixerEngine.swift` | Taps, aggregate device, realtime mix |
| `Sources/smixer/AudioProcessMonitor.swift` | Enumerating and naming audio processes |
| `Sources/smixer/MixerModel.swift` | App state, persistence, rebuild policy |
| `Sources/smixer/MixerView.swift` | Menu bar panel |
| `Sources/smixer/SoundServiceRescue.swift` | Frees a stuck macOS sound service |
| `Sources/smixer/SelfTest.swift` | `--selftest` verification path |
| `Resources/Info.plist` | Bundle identity and the audio permission string |
| `guard/` | sound-guard, which restarts a sound service that smixer cannot free |
| `build.sh` | Builds and signs `dist/smixer.app` |
| `package-dmg.sh` | Wraps the app in a drag-to-Applications `.dmg` |
