<p align="center">
  <img src="Resources/Assets.xcassets/AppIcon.appiconset/icon_256x256.png" width="128" alt="Claude Awake icon">
</p>

# Claude Awake

A macOS menu bar app (Swift / AppKit) that keeps your Mac from sleeping while Claude Code, the
ChatGPT app (which includes Codex) or Codex CLI is working, then restores normal sleep as soon as
the task is done.

Start a long task, close the lid if you like: your Mac stays awake just as long as needed.

> Unofficial personal project: it is neither affiliated with nor endorsed by Anthropic or OpenAI.
> "Claude", "ChatGPT" and "Codex" are trademarks of their respective owners.

## Installation

Requires macOS 13 or later (Apple Silicon and Intel).

### Download

1. Download `Claude-Awake-x.y.z.zip` from the [latest release](https://github.com/swannwlme/Claude-Awake/releases/latest) and unzip it.
2. Move **Claude Awake.app** to your Applications folder **before** opening it (the hooks record the app's location).
3. Open it. The app is not notarized by Apple, so macOS blocks it the first time: go to
   **System Settings → Privacy & Security**, scroll down and click **Open Anyway**.
   On macOS 13 or 14, right-click the app and choose **Open** instead.

It is a menu bar app: look for its icon at the top of the screen, there is no window or Dock icon.

### Build from source

Requires [Xcode](https://developer.apple.com/xcode/) and
[XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).

```bash
git clone https://github.com/swannwlme/Claude-Awake.git
cd Claude-Awake
./build.sh
ditto "build/Claude Awake.app" "/Applications/Claude Awake.app"
open "/Applications/Claude Awake.app"
```

On first launch:

1. the app adds itself to your login items (can be turned off in its menu);
2. it installs its Claude Code hooks: restart any session already open;
3. it offers to enable closed-lid mode (administrator password, optional).

> ⚠️ A Mac working with its lid closed gets warmer: don't put it in a bag.

## How it works

### Claude Code

- At launch, the app adds its hooks to `~/.claude/settings.json` (your existing settings and hooks
  are kept; a copy is saved to `settings.json.claude-awake-backup`).
- The hooks call the app's executable with `--claude-awake-hook`:
  - `UserPromptSubmit`, `PreToolUse`, `PostToolUse` → the session is marked as working;
  - `Stop`, `SessionEnd` → the session is removed.
- An interrupted task (Esc / Stop) does not fire the `Stop` hook, so the app also reads the
  `busy`/`idle` state published in `~/.claude/sessions/<pid>.json` or, failing that, the end of the
  transcript.
- Each active session is a file in `~/Library/Application Support/Claude Awake/sessions/`.
  The Mac stays awake as long as at least one remains.

### ChatGPT and Codex

- The app reads (without modifying anything) the logs in `~/.codex/sessions/**/rollout-*.jsonl`:
  `task_started` → working; `task_complete` or `turn_aborted` (interruption) → done.
- A task left open by a crash is discarded if no `codex` process holds its log.
- Limitation: regular ChatGPT conversations and cloud tasks run on OpenAI's servers without a local
  log, so they are not detected.

### Sleep

- Lid open: IOKit `PreventUserIdleSystemSleep` assertion (the display can turn off).
- Lid closed: `pmset -a disablesleep 1`, through a sudoers rule limited to
  `pmset -a disablesleep 0|1`, installed once with your administrator password
  (`/etc/sudoers.d/claude-awake`).

## Safeguards

- **Battery**: sleep is restored below 20% on battery (protection resumes at 25% or on AC power).
- **Temperature**: sleep is restored if the thermal state becomes "serious" or "critical".
- **Claude crash**: each session records the PID of the `claude` process; a session whose process is
  gone is purged, as is a session silent for 2 hours.
- **App crash**: the kernel releases the IOKit assertion; a detached watchdog process restores
  `disablesleep 0` if the app dies; a persistent marker also restores it on the next launch;
  SIGTERM/SIGINT/SIGHUP and uncaught exceptions are handled.
- When sleep is restored while the lid is closed (without an external display), the Mac is put to
  sleep immediately.

## Development and releases

Work happens on `develop`; `main` only receives pull requests.

1. To ship a new version, bump `MARKETING_VERSION` (and `CURRENT_PROJECT_VERSION`) in `project.yml`.
2. Open a pull request from `develop` to `main`: GitHub Actions builds the app and fails if the app
   changed without a version bump. The built app is attached to the run as an artifact.
3. Merge it: the workflow builds the release and publishes it on the
   [releases page](https://github.com/swannwlme/Claude-Awake/releases).

## Diagnostics

`"Claude Awake.app/Contents/MacOS/Claude Awake" --claude-awake-status` prints the detected tasks.

## Uninstall

1. Menu **Advanced → Remove Claude Code hooks** and **Remove closed-lid permission…**
2. Uncheck **Launch at login**, quit the app and delete it.

## License

[MIT](LICENSE)
