# Yawn
<img src="design/readme/yawn.gif" width="100%" alt="Yawn wakes up when Claude is opened on an iPhone, stays awake with the lid closed while Claude Code and Codex work, and goes back to sleep when they're done">

<a href="#install"><img src="design/readme/install.svg" height="40" alt="Install"></a>&nbsp; <a href="https://github.com/starlit-sh/yawn/releases/latest"><img src="design/readme/release.svg" height="40" alt="Latest release"></a>&nbsp; <a href="https://getyawn.dev"><img src="design/readme/website.svg" height="40" alt="Website"></a>

## What is Yawn?
Yawn is a Mac app that wakes up your closed MacBook when you open Claude or ChatGPT on your iPhone, so you can keep vibe coding.

It also:
- keeps your MacBook awake while agents are working, even with the lid closed
- puts your closed MacBook to sleep once your agents are done
- lets you wake it up by pressing a button on your iPhone

## Requirements
- a MacBook with an M1 chip or newer, and macOS 15 or newer
- Codex or Claude Code (Antigravity support is planned)

To wake up your Mac from your iPhone:
- your iPhone and MacBook must be signed in to the same Apple Account
- your Mac needs to be on Wi-Fi, without a VPN or a network cable. Your iPhone can be anywhere

Waking up your Mac by opening Claude/ChatGPT requires iOS 27 and macOS 27 or newer.

To keep vibe coding from your iPhone, turn on Remote Control in Claude or ChatGPT. The setup shows you how.

## Install
1. Download the Yawn zip from [releases](https://github.com/starlit-sh/yawn/releases/latest), open it, and move Yawn to your Applications folder
2. Open Yawn. macOS will block it the first time because I don't have a paid developer account
3. Go to **System Settings > Privacy & Security > Open Anyway**, then the app will guide you through setup

You can also paste this into your terminal if you want to skip changing your settings:

```bash
curl -fsSL https://getyawn.dev/install | bash
```

<sub>If Terminal says "Possible malware, Paste blocked", click "Paste Anyway".</sub>

## How does Yawn work?

### Waking up

After pressing the Wake Mac shortcut on your iPhone or opening the Claude/ChatGPT app, your iPhone notifies Yawn's server, which tells the MacBook to wake up.

Yawn is able to wake up your MacBook because while a MacBook is asleep, its Wi-Fi chip is still on. Yawn keeps the connection to its server open, so your iPhone can wake up your MacBook at any time.

### Staying awake

Yawn is notified by Claude Code/Codex when agents start working, when they're done, and when your attention is needed. Yawn does not [send or save](Sources/YawnHook/main.swift) your chats or code.

Closing a MacBook's lid normally forces it to sleep. Yawn needs your password to install a small helper with admin access, which lets your agents keep working when your MacBook is closed.

### Sleeping

When all agents are done, Yawn waits 5 minutes in case you want to work on anything, then your closed MacBook goes to sleep.

## Heat and battery
Yawn lets your Mac sleep even if agents are working when it gets very hot, or when it's unplugged and at 20% battery. You can change these values in Settings.

Don't put your Mac in a bag while working as your Mac can get extremely hot.

## Telemetry
Once a day, Yawn sends its version number so I can see how many people use it. The first time, it also says that it's a new install.

You can turn this off in Settings with "Count this Mac".

## Yawn's server
Yawn has a server that is used so that your iPhone can wake up your Mac. All of the server's code is [in the repo](relay), and everything else works without it.

**Your chats, code, and files are never sent to the server.**
### What's sent to Yawn's server?
Your iPhone sends:
  - that you want your Mac to wake up
  - the time, a random number, an access token, and proof that it has the key

Your MacBook sends:
  - its battery and if it's charging
  - which agents are working
  - why it last slept, and if it has to go right back to sleep

[How all of this works](docs/relay-protocol.md)
### Server safety
The server can only pass on your iPhone's message. Keeping your Mac awake needs a key, which the server does not have or store.

## Your own server
If you don't want to use my server, you can run your own. It's free, and you need a Cloudflare account and a GitHub account.

1. Press the button below and follow Cloudflare's steps
2. Copy the address of your new server
3. In Yawn, go to Settings > "Use your own server…" and paste it
4. Add Wake Mac to your iPhone again

[![Deploy to Cloudflare](https://deploy.workers.cloudflare.com/button)](https://deploy.workers.cloudflare.com/?url=https://github.com/starlit-sh/yawn/tree/main/relay)

## Removing Yawn
Go to Settings > "Remove Yawn…", then delete the Wake Mac shortcut on your iPhone.

---

Made by [starlit.sh](https://starlit.sh)
