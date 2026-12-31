# Yawn
<img src="design/readme/yawn.gif" width="100%" alt="Claude is opened on an iPhone and Yawn wakes a closed MacBook, where Claude turns a plain readme into a colorful one. Later that night a bug report comes in, a Dot wakes the sleeping Mac with Yawn, repairs a website, and the Mac goes back to sleep. At the end Grok Bot and Duet take its place one after the other: they can wake your Mac too. The lid stays closed the whole time.">

<a href="#install"><picture><source media="(prefers-color-scheme: dark)" srcset="design/readme/install-dark.svg"><img src="design/readme/install-light.svg" height="36" alt="Install"></picture></a>&nbsp; <a href="https://github.com/starlit-sh/yawn/releases/latest"><picture><source media="(prefers-color-scheme: dark)" srcset="design/readme/release-dark.svg"><img src="design/readme/release-light.svg" height="36" alt="Latest release"></picture></a>&nbsp; <a href="https://getyawn.dev"><picture><source media="(prefers-color-scheme: dark)" srcset="design/readme/website-dark.svg"><img src="design/readme/website-light.svg" height="36" alt="Website"></picture></a>

Most apps that keep your Mac awake can't wake it up once it's asleep. Yawn lets you and your cloud agents wake it at any time, even with the lid closed, so you can keep using it remotely.

## <img src="design/readme/icon-what-is-yawn.svg" height="48" align="absmiddle" alt="">&nbsp;&nbsp;What is Yawn?
Yawn is a Mac app that wakes up your closed MacBook when you open Claude or ChatGPT on your iPhone, so you can keep vibe coding.

It also:
- keeps your MacBook awake while agents are working, even with the lid closed
- puts your closed MacBook to sleep once your agents are done
- lets you wake it up by pressing a button on your iPhone

## <img src="design/readme/icon-install.svg" height="48" align="absmiddle" alt="">&nbsp;&nbsp;Install
1. Download the Yawn zip from [releases](https://github.com/starlit-sh/yawn/releases/latest), open it, and move Yawn to your Applications folder
2. Open Yawn. macOS will block it the first time because I don't have a paid developer account
3. Go to **System Settings > Privacy & Security > Open Anyway**, then the app will guide you through setup

You can also paste this into your terminal if you want to skip changing your settings:

```bash
curl -fsSL https://getyawn.dev/install | bash
```

<sub>If Terminal says "Possible malware, Paste blocked", click "Paste Anyway".</sub>

Yawn installs its own updates. You can turn this off in Settings with "Update Yawn automatically".

## <img src="design/readme/icon-requirements.svg" height="48" align="absmiddle" alt="">&nbsp;&nbsp;Requirements
- a MacBook with an M1 chip or newer, and macOS 15 or newer
- Claude Code, Codex, Grok Build, Antigravity or OpenCode. Apps that run them, like T3 Code and Orca, work too
- if you want a cloud agent to wake up your Mac: Dots, Duet, or Grok Bot

To wake up your Mac from your iPhone:
- your iPhone and MacBook must be signed in to the same Apple Account
- your Mac needs to be on Wi-Fi, without a VPN or a network cable (for cloud agents too). Your iPhone can be anywhere

Waking up your Mac by opening Claude/ChatGPT requires iOS 27 and macOS 27 or newer.

To keep vibe coding from your iPhone, turn on Remote Control in Claude or ChatGPT. The setup shows you how.

## <img src="design/readme/icon-how-it-works.svg" height="48" align="absmiddle" alt="">&nbsp;&nbsp;How does Yawn work?
### Waking up

After pressing the Wake Mac shortcut on your iPhone or opening the Claude/ChatGPT app, your iPhone notifies Yawn's server, which tells the MacBook to wake up.

Yawn is able to wake up your MacBook because while a MacBook is asleep, its Wi-Fi chip is still on. Yawn keeps the connection to its server open, so your iPhone can wake up your MacBook at any time.

### Staying awake

Yawn is notified by your agents when they start working and when they're done. Most of them also tell it when your attention is needed. Yawn does not [send or save](Sources/YawnHook/main.swift) your chats or code.

Closing a MacBook's lid normally forces it to sleep. Yawn needs your password to install a small helper with admin access, which lets your agents keep working when your MacBook is closed.

### Sleeping

When all agents are done, Yawn waits 5 minutes in case you want to work on anything, then your closed MacBook goes to sleep.

## <img src="design/readme/icon-heat-and-battery.svg" height="48" align="absmiddle" alt="">&nbsp;&nbsp;Heat and battery
Yawn lets your Mac sleep even if agents are working when it gets very hot, or when it's unplugged and at 20% battery. You can change these values in Settings.

Don't put your Mac in a bag while working as your Mac can get extremely hot. If you've connected a cloud agent, remember that it can wake your Mac in there too.

## <img src="design/readme/icon-server.svg" height="48" align="absmiddle" alt="">&nbsp;&nbsp;Yawn's server
Yawn has a server that is used so that your iPhone and cloud agents can wake up your Mac. All of the server's code is [in the repo](relay), and everything else works without it.

**Your chats, code, and files are never sent to the server.**

<details>
<summary><a name="whats-sent-to-yawns-server"></a><b>What's sent to Yawn's server?</b></summary>

Your iPhone sends:
  - that you want your Mac to wake up
  - the time, a random number, an access token, and proof that it has the key

Your MacBook sends:
  - its battery and if it's charging
  - which agents are working
  - why it last slept, and if it has to go right back to sleep
  - a hash of each cloud agent's key, and when it can wake your Mac again

When a cloud agent wakes your Mac, Yawn's connector sends:
  - that you want your Mac to wake up
  - a key that can only wake up your Mac

[How all of this works](docs/relay-protocol.md)

</details>

<details>
<summary><a name="server-safety"></a><b>Server safety</b></summary>

The server can only:
  - pass on your iPhone's message to wake up your Mac
  - wake up your Mac with a cloud agent's key, if you've connected one. It doesn't save the key

It can't do anything else on your Mac.

</details>

## <img src="design/readme/icon-your-own-server.svg" height="48" align="absmiddle" alt="">&nbsp;&nbsp;Your own server
If you don't want to use my server, you can run your own. It's free, and you just need a Cloudflare account and a GitHub account.

1. Press the button below and follow Cloudflare's steps
2. Copy the address of your new server
3. In Yawn, go to Settings > iPhone > "Use your own server…" and paste it
4. Add Wake Mac to your iPhone again

[![Deploy to Cloudflare](https://deploy.workers.cloudflare.com/button)](https://deploy.workers.cloudflare.com/?url=https://github.com/starlit-sh/yawn/tree/main/relay)

To update your server, download [this repo](https://github.com/starlit-sh/yawn/archive/refs/heads/main.zip) and upload everything in its relay folder to your server's repo on GitHub.

## <img src="design/readme/icon-telemetry.svg" height="48" align="absmiddle" alt="">&nbsp;&nbsp;Telemetry
Once a day, Yawn sends its version number so I can see how many people use it. The first time, it also says that it's a new install.

You can turn this off in Settings with "Count this Mac".

## <img src="design/readme/icon-removing-yawn.svg" height="48" align="absmiddle" alt="">&nbsp;&nbsp;Removing Yawn
Go to Settings > Yawn > "Remove Yawn…", then delete the Wake Mac shortcut on your iPhone.

---

Made by [starlit.sh](https://starlit.sh)
