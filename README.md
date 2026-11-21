# whispermax

a local-first macos dictation app built because i got annoyed enough to make my own.

<p>
  <a href="https://github.com/rittikbasu/whispermax/releases/latest/download/whispermax-macos.dmg">
    <img alt="download whispermax for macos" src="docs/assets/download-macos.svg">
  </a>
</p>

## why i built it

i type a lot.

for a while, people around me kept telling me to try dictation apps instead of doing everything with my keyboard. so i did.

i ended up using one with its local `ultra v3 turbo` model and honestly the experience was great at first. it was fast, the transcription quality was good, and it felt like i could get used to this.

then after using it a bit more, i hit a paywall.

that really pissed me off because i was not using some expensive cloud model. i was using a local model on my own machine. after digging into it, that “special” model turned out to basically be whisper large v3 turbo.

so i built my own version.

whispermax is my attempt at the sharper version of this product:

- one really good local transcription path
- no subscription
- no cloud dependency in the core workflow
- no weird mode soup
- no unnecessary ai fluff
- just press a shortcut, talk, and get text back

## what it does

- records locally on macos with a global hotkey
- transcribes English on-device with Fluid Speech Pro on Apple's Neural Engine
- inserts text into the focused app
- falls back to clipboard when insertion cannot be trusted
- keeps a simple local transcript history
- includes a local dictionary that preserves preferred capitalization for recognized terms
- stays lightweight and focused instead of trying to be an everything app

## why whispermax exists

most dictation apps are trying to become giant ai workspaces.

i did not want that.

i wanted something that feels like a native mac utility:

- fast to start
- calm ui
- private by default
- reliable enough to use every day

that is the whole point of this app.

## install

WhisperMax requires **macOS 26 or later on Apple silicon**.

Download the latest DMG, open it, drag `whispermax.app` into `Applications`, and open it.

The ZIP is also available on the release page. If your installed version offers **Check for updates…**, use it from Settings. For v0.1.0 and older, or if your copy cannot update in place, quit it and replace `whispermax.app` in Applications with the new app. Leave Application Support alone: the release uses the same history, dictionary, preferences and onboarding data.

The Fluid Speech Pro Trial uses its own storage and preferences. If you have never used the release, quit the trial before opening the release so it can import its saved data once. If you have used both, WhisperMax keeps the release data and leaves the trial as a separate copy.

### build from source

#### requirements

- macOS 26 or later on Apple silicon
- Xcode 26 or later
- [xcodegen](https://github.com/yonaskolb/XcodeGen)

#### quickstart

1. clone the repo:

   ```bash
   git clone https://github.com/rittikbasu/whispermax.git
   cd whispermax
   ```

2. generate the xcode project:

   ```bash
   xcodegen generate
   ```

3. open the project in xcode and run it, or use the local dev script:

   ```bash
   ./Scripts/build-debug.sh
   ```

The dev script installs the isolated Debug app as `~/Applications/whispermax-fluid-speech-pro-trial.app`. Debug uses its own permissions, preferences and storage, and does not start Sparkle.

`./Scripts/package-release.sh` builds an unsigned local ZIP under `dist/local/`. A distributable ZIP requires `./Scripts/package-release.sh --release <notarized Developer ID signed whispermax.app>`. The signed app must have Hardened Runtime, the Audio Input and Apple Events entitlements, and a stapled notarization ticket. Use the same `--release` flag with `package-dmg.sh` for the distributable DMG. After packaging, `./Scripts/generate-appcast.sh --release` signs the ZIP for Sparkle and writes a candidate to `dist/release/appcast.xml`. Review that file as part of publishing; the scripts never replace `docs/appcast.xml` or upload anything.

## first run

on first launch, whispermax walks you through three things:

1. download and prepare the approximately 652 MB Fluid Speech Pro model
2. permissions
3. hotkey setup

After an update, WhisperMax may need to download the new model. It can reuse a working Fluid Speech Pro trial pack in place. It leaves any old Whisper model on disk. Core ML prepares the model locally; the initial download needs an internet connection, and dictation works offline after setup.

[Fluid Speech Pro Core ML](https://huggingface.co/FluidVoice-Labs/fluid-speech-pro-coreml) is by [FluidVoice Labs](https://huggingface.co/FluidVoice-Labs) and is used under [Creative Commons Attribution 4.0 International (CC BY 4.0)](https://creativecommons.org/licenses/by/4.0/). WhisperMax downloads the upstream model files without modifying them.

## how it works

- Fluid Speech Pro performs local speech recognition on the Neural Engine through Core ML
- the audio and transcript stay on your Mac
- insertion tries the most reliable path for the current app surface
- browser-family apps use a paste-first path
- native text fields use a stricter direct insertion path when possible
- when whispermax cannot confidently insert text, it falls back to **copied to clipboard** instead of pretending it pasted successfully

## privacy

whispermax is designed to keep the core workflow local:

- audio is recorded locally
- transcription is local
- word dictionary is local
- transcript history is local
- WhisperMax keeps up to 20 recent recordings locally unless history retention is set to **Never**

the core product does **not** depend on a subscription or a cloud api.

## current state

this is an early public release.

it is already usable, but there are still rough edges i want to keep improving, especially around:

- cross-app insertion edge cases
- release/distribution polish
- automatic updates

## contributing

open a pr if you want.

bug fixes, insertion reliability improvements, performance work, ui polish, and better local-first workflows are all welcome.
