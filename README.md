<p align="center">
  <img src="assets/logo.png" width="96" alt="Baymac" />
</p>

<h1 align="center">Baymac</h1>

<p align="center">Let your AI agents use your Mac and your Android phone the way you do.</p>

Baymac is a macOS menu bar app that runs an MCP server on your Mac. Any agent that speaks MCP (Claude Code, Codex, Cursor, VS Code, Claude.ai, ChatGPT) can read what's on screen, click, type, scroll and take screenshots, in any app. It reads each window's accessibility tree, so agents see buttons and text fields by name instead of guessing from pixels, and it falls back to screenshots when they need to look. The download is about **1 MB**: native Swift, no dependencies.

[Website](https://rabeeh-ta.github.io/baymac/) · [How it works](https://rabeeh-ta.github.io/baymac/how-it-works.html) · **[Download Baymac.dmg](https://github.com/rabeeh-ta/baymac/releases/latest/download/Baymac.dmg)** · macOS 11+, Apple silicon and Intel

**On Android:** [Download Baymac.apk](https://github.com/rabeeh-ta/baymac/releases/latest/download/Baymac.apk) · Android 11+, 64-bit ARM · [About the Android app](#android)

## Use it

1. Open the DMG and double-click Baymac. It moves itself to Applications.
2. Follow the setup guide: allow **Accessibility** (read and control apps) and, optionally, **Screen Recording** (screenshots).
3. Click the robot in the menu bar, choose **Settings → Connect** and copy the setup for your agent.

For Claude Code that's one command:

```sh
claude mcp add --scope user --transport http baymac http://127.0.0.1:47823/mcp \
  --header "Authorization: Bearer <your token>"
```

The menu bar shows whether Baymac is on, which agents are connected and what they did recently. The robot glances sideways while an agent is acting, and a blue **Baymac** pointer glides to each spot an agent clicks, drags or scrolls, so you can tell its clicks from yours. Agents' screenshots leave it out; turn it off in Settings › General.

## Share the Mac

You and your agents can use the Mac at the same time.

- **Agents work in the background.** When an agent names an app, Baymac shows it that app's window alone, even behind yours, and sends its clicks, typing, scrolls and drags straight to that window. Your pointer stays put, your keyboard keeps typing into your app, and your app stays in front. Apps open in the background too.
- **Agents take turns.** Some things need the one shared pointer and keyboard: the menu bar, the Dock, system shortcuts, hover menus, drags between apps, and the few apps that ignore background input. For those, Baymac waits until you pause, then puts your pointer back where you left it. If two agents want the same app, the second waits for the first. An agent that waits too long is told who's busy, and that nothing was done.
- **Agents can talk.** An agent can speak to you in a natural system voice with captions, play audio it sends (its own text-to-speech, streamed in pieces), and point things out on screen without clicking them. Ask one to walk you through an app, and it explains each step out loud as it goes. **Stop Talking** in the menu silences it.

Turn any of these off in Settings › General. Background input relies on private macOS interfaces, after the approach of [Cua Driver](https://github.com/trycua/cua) and [kwwk-computer-use-core](https://github.com/EYHN/kwwk-computer-use-core) (both MIT). If a macOS update removes those, Baymac uses the public equivalents, which some apps ignore; `delivery: "foreground"` always works.

## Fewer steps for agents

- **Click by name.** `click` with `name: "Save"` finds the button and presses it. If several fit, it lists them and clicks nothing.
- **See what changed.** After a click, key press or new value, Baymac waits for the app to settle and says what appeared, went away or changed. `then: "screenshot"` adds a picture.
- **Wait for the right moment.** `wait_for` returns as soon as text appears, text goes away, or the page stops changing.
- **Pick a window.** Pass a `window` id from `list_apps` when an app has several.
- **Save screenshots.** `screenshot` with `save_to` writes the full-size picture to a file.

## Reach it from elsewhere

- **This Mac**: `http://127.0.0.1:47823/mcp`, the default.
- **Your network**: turn on *Let devices on my network connect* in Settings › Connect.
- **Anywhere**: turn on **Settings → Remote Access**. Baymac starts a free Cloudflare quick tunnel and gives you a public `https://…trycloudflare.com/mcp` address, or uses your own Cloudflare tunnel and hostname. That's what Claude.ai and ChatGPT need.

Every request needs the token. Anyone with the address and token can control your Mac, so treat the token like a password; **New Token…** in Settings revokes the old one.

## Tools

| | |
|---|---|
| See | `get_ui_state`, `find_elements`, `get_element`, `screenshot`, `zoom`, `list_apps`, `wait_for` |
| Act | `click`, `type_text`, `press_key`, `set_value`, `perform_action`, `scroll`, `drag`, `mouse_move` |
| Talk and show | `say`, `play_audio`, `stop_audio`, `list_voices`, `point_at` |
| Apps and system | `open_app`, `open_url`, `read_clipboard`, `write_clipboard`, `wait`, `batch` |
| Optional | `run_shell`, `run_applescript` (turn off in Settings › General) |

<details>
<summary>macOS says it can't verify Baymac</summary>

Baymac isn't notarized yet. Click **Done**, open **System Settings → Privacy & Security**, scroll to **Security** and click **Open Anyway** next to Baymac. You only do this once. If the button is missing, double-click Baymac in the DMG again first.

</details>

<details>
<summary>Privacy</summary>

Baymac has no account and no analytics. The only request it makes on its own is a check of this repo's GitHub releases every six hours, so it can install updates. It answers only requests that carry your token, and it listens only on this Mac until you allow your network or turn on Remote Access. Remote Access sends traffic through Cloudflare. Baymac downloads Cloudflare's `cloudflared` the first time you use it and checks that Cloudflare signed it.

</details>

## Android

Baymac for Android turns your phone into an MCP server that agents can reach from anywhere. It works through Android's accessibility service, so it needs no computer, cable, root or USB debugging.

1. Open `Baymac.apk` on the phone. If **Screen control** is greyed out, open **Settings → Apps → Baymac → ⋮ → Allow restricted settings**.
2. Tap **Allow control**, turn Baymac on in Accessibility, go back and tap **Turn on**.
3. Tap **Copy credentials** and give them to your agent.

It uses a free Cloudflare quick tunnel, or your own tunnel and hostname (**Settings → My tunnel**). **Logs** shows which agents are connected and what each one did. Every request needs the token, and anyone who has it can use your phone, so treat it like a password. Baymac can't enter your PIN, and shell commands are off until you allow them. Other apps can see that an accessibility service is on, and some forbid automation.

| | |
|---|---|
| See | `get_ui_state`, `find_elements`, `screenshot`, `wait_for`, `phone_status` |
| Act | `click`, `type_text`, `press_key`, `scroll`, `drag`, `gesture`, `perform_action`, `wake_screen`, `batch` |
| Apps | `list_apps`, `open_app`, `open_url`, `send_intent` |
| Notifications, clipboard, files | `list_notifications`, `act_on_notification`, `read_clipboard`, `write_clipboard`, `list_files`, `read_file`, `write_file`, `delete_file` |
| Optional | `run_shell` |

The code is in [`android/`](android): Kotlin with no libraries. The APK includes Cloudflare's [cloudflared](https://github.com/cloudflare/cloudflared) (Apache 2.0), built from its source. To build it, run `./android/build-cloudflared.sh` (needs Go and the Android NDK), then `cd android && ./gradlew assembleDebug`. Releases sign with the `BAYMAC_ANDROID_KEYSTORE` and `BAYMAC_ANDROID_KEYSTORE_PASSWORD` secrets.

## Build

```sh
./build.sh --run              # build and open
./package-dmg.sh              # universal build → dist/Baymac.dmg
./make-signing-certificate.sh # one-time: create the Baymac Self-Signed certificate
```

Needs Apple's Command Line Tools (and Python 3.10+ for the DMG). Builds sign with the **Baymac Self-Signed** certificate when it's in your keychain, so macOS keeps Baymac's permissions across rebuilds and updates; set `BAYMAC_SIGN_IDENTITY` to use a different identity. Pushes to `master` that change the app build the DMG and publish a GitHub release, which installed copies pick up and install as an update. The release workflow signs with the `BAYMAC_SIGNING_CERTIFICATE` and `BAYMAC_SIGNING_CERTIFICATE_PASSWORD` secrets and fails without them; `make-signing-certificate.sh` prints the commands to set them.

## Website

The [Baymac site](https://rabeeh-ta.github.io/baymac/) lives in `baymac-codex/`. Preview it locally with `python3 -m http.server 4317 --bind 127.0.0.1 --directory baymac-codex`. Changes to the site on `master` deploy to GitHub Pages automatically. Website-only changes skip the app release. Download buttons always point to the latest GitHub release, and the site reads stars and build details from the public GitHub API. The Pages workflow also saves a public snapshot after each release for visitors who hit API rate limits.

## License

[MIT](LICENSE)
