<div align="center">

<img src="Assets/logo.png" width="96" alt="Eva">

# Eva

**Tell your Mac what to do.**

Eva is an open-source assistant in your MacBook's notch that turns a spoken or typed request into real clicks and typing in the apps you already use.

[![CI](https://github.com/Sumeet138/eva/actions/workflows/ci.yml/badge.svg)](https://github.com/Sumeet138/eva/actions/workflows/ci.yml)
[![License: AGPL v3 or later](https://img.shields.io/badge/License-AGPL_v3_or_later-blue.svg)](LICENSE)
[![PRs welcome](https://img.shields.io/badge/PRs-welcome-brightgreen.svg)](CONTRIBUTING.md)

[Website](https://eva.sumeetgond.me) · [Quick Start](#quick-start) · [Contributing](#contributing) · [Report a bug](https://github.com/Sumeet138/eva/issues/new/choose)

</div>

Eva is in early development, so expect rough edges.

**If Eva is useful to you, please star the repository.** A star helps other people find it and tells me the work is worth continuing.

## What it does

- **Say it your way.** Speak or type what you want. There are no commands to learn.
- **Change your mind midway.** Add a detail or correct Eva while it works.
- **Your apps first.** "Open WhatsApp" opens the app you installed. Say "in the browser" for the website.
- **Risky clicks wait for you.** Before an action such as Send or Delete, Eva stops and asks.
- **Esc stops everything.** Press it at any moment and Eva lets go.
- **Light on the screen.** Eva mostly reads the list of controls that macOS Accessibility provides, and takes a still screenshot only when that isn't enough.

## Quick Start

You need:

- macOS 14 or later on Apple Silicon
- Xcode 26 or its Command Line Tools (the notch uses the macOS 26 SDK)
- An [Anthropic API key](https://console.anthropic.com/). Eva is built and tested with Claude Haiku 5.5. Other providers are in the code but less tested.

**1. Build Eva**

```sh
git clone https://github.com/Sumeet138/eva.git
cd eva
scripts/build-app.sh
```

**2. Save your API key and check it**

```sh
build/Eva.app/Contents/MacOS/eva set-api-key
build/Eva.app/Contents/MacOS/eva test-api
```

The key is saved on your Mac in `~/Library/Application Support/Eva-Computer/config.json`. Never commit or share that file.

**3. Open Eva**

```sh
open build/Eva.app
```

macOS asks for Accessibility, Screen Recording, Microphone and Speech Recognition access. Then ask for something, such as "Open Calculator and compute 25 times 4".

You can also run one task from the terminal:

```sh
build/Eva.app/Contents/MacOS/eva run "Open Calculator and compute 25 times 4"
```

`build/Eva.app/Contents/MacOS/eva --help` lists every command.

> [!TIP]
> Builds are signed ad hoc by default, so macOS asks for access again after each rebuild. Set `SIGN_IDENTITY` to your own signing identity to avoid that.

## Settings being tested

This is off by default. Turn it on in `~/Library/Application Support/Eva-Computer/config.json`, then restart Eva.

| Setting | What it does |
| --- | --- |
| `takeover_enabled` | Moving the mouse or typing pauses Eva, and two presses of Esc within a second stop the task. |

To keep one name on the website or in the app, add it to `launch_preferences` in the same file, for example `{"whatsapp": "web"}`.

## Code

| Module | Purpose |
| --- | --- |
| `EvaCore` | Settings, memory, traces and shared types |
| `EvaAccessibility` | Reads and operates the controls on screen |
| `EvaDesktop` | Mouse, keyboard, screenshots and apps |
| `EvaProviders` | Connections to AI models |
| `EvaVoice` | Microphone and speech recognition |
| `EvaAgent` | Plans, acts, checks and asks |
| `EvaApp` | The notch, windows, command line and updates |

Eva uses only Apple's frameworks and has no third-party packages. Run the tests with `swift test`.

## Contributing

**Eva is built in the open, and your help is welcome.** You don't need to write code to take part:

- **Found a bug?** [Open a bug report](https://github.com/Sumeet138/eva/issues/new?template=bug_report.yml).
- **Have an idea?** [Request a feature](https://github.com/Sumeet138/eva/issues/new?template=feature_request.yml).
- **Want to code?** Fork the repository and open a pull request. [CONTRIBUTING.md](CONTRIBUTING.md) takes you from fork to pull request.

Found a security problem? Please report it privately, as described in [SECURITY.md](SECURITY.md).

## License and attribution

[![License: AGPL v3 or later](https://img.shields.io/badge/License-AGPL_v3_or_later-blue.svg)](LICENSE)

Copyright (C) 2026 Sumeet Gond ([Sumeet138](https://github.com/Sumeet138))

Eva is free software under the [GNU Affero General Public License](LICENSE), version 3 or, at your option, any later version. It comes with no warranty.

In short, and without replacing the license text:

- You may use, study, change and share Eva, including commercially.
- If you share Eva or a modified version, keep the copyright and license notices, and offer the complete source code under the same license.
- If people use your modified version over a network, offer them its source code too.

### Credits

Eva builds on work by other people. These parts keep their own licenses and are not covered by Eva's AGPL license:

| Part | Credit | License |
| --- | --- | --- |
| Mascot, logo and app icon | Adapted from ["EVE Robot from WALL-E"](https://sketchfab.com/3d-models/eve-robot-from-wall-e-4aae75ef59b143929a4f6acfeccdfce4) by [BIBON](https://sketchfab.com/bibonka). Only the head is used, converted to voxels. | [CC BY 4.0](https://creativecommons.org/licenses/by/4.0/) |
| Chess rules | Ported from [cozy-chess](https://github.com/analog-hors/cozy-chess) by analog-hors | MIT |
| Inter typeface | [The Inter Project Authors](https://github.com/rsms/inter) | [SIL OFL 1.1](Assets/fonts/Inter-LICENSE.txt) |

EVE and WALL-E are characters owned by Disney/Pixar. Eva is an independent project and is not affiliated with or endorsed by them.

Full details are in [Assets/CREDITS.md](Assets/CREDITS.md).

Made by [Sumeet Gond](https://sumeetgond.me).
