<div align="center">

<img src="Assets/logo.png" width="96" alt="Eva">

# Eva

**Tell your Mac what to do.**

Eva lives in the notch. Ask for something out loud or in writing, and it reads the screen, plans the steps, then clicks and types for you.

[Website](https://eva.sumeetgond.me)

</div>

Eva is in early development, so expect rough edges.

**If Eva is useful to you, please star the repository.** A star helps other people find it and tells me the work is worth continuing.

## What it does

- **Say it your way.** Speak or type what you want. There are no commands to learn.
- **Change your mind midway.** Add a detail or correct Eva while it works.
- **Risky clicks wait for you.** Before an action such as Send or Delete, Eva stops and asks.
- **Esc stops everything.** Press it at any moment and Eva lets go.
- **Light on the screen.** Eva mostly reads the list of controls that macOS Accessibility provides, and takes a still screenshot only when that isn't enough.

## Requirements

- macOS 14 or later on Apple Silicon
- Swift 6 (Xcode or the Command Line Tools)
- An Anthropic API key. Eva is built and tested with Claude Haiku 5.5. Other providers are in the code but less tested.

## Build and run

```sh
git clone https://github.com/Sumeet138/eva.git
cd eva
scripts/build-app.sh
open build/Eva.app
```

macOS asks for Accessibility, Screen Recording, Microphone and Speech Recognition access. Builds are signed ad hoc by default, so macOS asks again after each rebuild. Set `SIGN_IDENTITY` to your own signing identity to avoid that.

Save your API key and check it:

```sh
build/Eva.app/Contents/MacOS/eva set-api-key
build/Eva.app/Contents/MacOS/eva test-api
```

Run one task from the terminal:

```sh
build/Eva.app/Contents/MacOS/eva run "Open Calculator and compute 25 times 4"
```

`eva --help` lists every command.

## Settings being tested

These are off by default. Turn one on in `~/Library/Application Support/Eva-Computer/config.json`, then restart Eva.

| Setting | What it does |
| --- | --- |
| `prefer_desktop_apps` | "Open WhatsApp" opens the installed app before the website. Say "in the browser" for the website. `launch_preferences` sets one name to `"app"` or `"web"`. |
| `takeover_enabled` | Moving the mouse or typing pauses Eva, and two presses of Esc within a second stop the task. Not yet tested against live input. |

## Benchmarks

`scripts/bench.py` measures Eva from outside. `power` samples battery use. `task` opens a test window (`EvaFixture`), runs a request against it and reads the window's own record to decide whether it worked and how long it took. Results are appended to `bench/scorecard.jsonl`.

First results, with Claude Haiku 5.5 on an Apple Silicon MacBook in December 2026: about 2 seconds from a request to the first click, about 3 seconds for a simple task, and about 0.5% of one processor core while idle.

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

Issues, ideas and pull requests are welcome. If you hit a bug, open an issue and say what you asked Eva to do, which app it was in and what happened. Starring the repository is the quickest way to support the project.

## Author

Made by [Sumeet Gond](https://sumeetgond.me). Artwork and font credits are in [Assets/CREDITS.md](Assets/CREDITS.md).
