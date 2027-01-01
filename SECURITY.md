# Security

## Report a problem

Please don't open a public issue. Use "Report a vulnerability" in this repository's Security tab, so it stays private.

Say which versions of Yawn and macOS you have, and how to make it happen. Leave out your key: don't attach Wake Mac, a screenshot of its steps, `yawn-pairing.json`, or files from `~/Library/Application Support/Yawn`.

What counts: anything that lets somebody else wake or control your Mac, get your key, misuse the part of Yawn that runs as root, or get a changed Yawn installed. Only the newest version gets fixes.

## Known limits

Yawn isn't notarized by Apple and has no Apple certificate. You don't need to report what follows from that:

- Yawn's helper runs as root and only recognises Yawn by its name and its place in Applications. A bad program that already runs as you could replace Yawn before you type your password, and so get root. Later it could tell the helper to keep the Mac awake, turn normal sleep back on, put the Mac to sleep, wake it at a set time, or keep one internet connection of that program open while the Mac sleeps. The server at the other end could then wake the Mac. The helper runs nothing for it.
- Yawn installs its own updates without asking. It only takes updates signed with the key of the person who publishes Yawn, so you have to trust that person. An update can't replace the helper without your password. To turn updates off, use "Update Yawn automatically" in Settings.

If you close your Mac while Yawn keeps it awake, it may not lock right away. To be sure, lock it yourself first.

## Don't share Wake Mac

The key to your Mac is inside the shortcut. Anyone who has the shortcut, a link to it or a picture of the key can:

- wake your Mac and keep it awake, on battery down to your limit
- see the battery, whether it's charging, which agents work and why it last slept
- pose as your Mac, so that your own wake requests don't reach it

They can't unlock your Mac, open or run anything on it, or read your files or chats.

If setup sends Wake Mac with AirDrop, pick your own iPhone. Whoever accepts it has the key.

If someone else might have it, go to Settings > iPhone > "Lost your iPhone?" in Yawn, then click "Replace it". The old one stops working right away. Delete it and add the new one. This also disconnects your cloud agents, so connect them again. If you lost the iPhone, remove it from your Apple Account first.

## Agents that can wake your Mac

If you connect Duet, Dots or Grok Bot in setup or Settings, each gets a key of its own. It can only wake your Mac, up to 4 times an hour and 12 times a day, for 15 minutes each. If it asks again while your Mac is still awake, those 15 minutes are added at the end. So one agent can keep it awake for at most 3 hours in 24 hours. The limits for battery and heat still count. If the battery is too low, a request only wakes your Mac for a moment. Those don't count as wakes, but there can also only be 4 in an hour and 12 in a day. "Remove" in Settings works at once.

- These agents can't sign a wake request like your iPhone does. Their connector sends their key each time, and the server sees it while passing it on. It doesn't save it. **A hacked server could keep such a key and wake your Mac with it, within these limits, until you remove the agent.** By itself, it couldn't do anything else on your Mac.
- Anyone who gets hold of an agent's key can do the same.
- You connect Duet at Claude and Dots at ChatGPT, so your other chats there can wake your Mac too.
- Some agents can also use your Mac through their maker's own app, for example Claude's or ChatGPT's. Such an agent can wake your Mac when nobody is there and then use that access. So can someone who tricks it. A hacked server could try that too, because the agent reads the server's answers. Yawn itself only wakes your Mac.
- Turning off "Let my iPhone wake this Mac" doesn't stop these agents. "Remove" does.
- Only click "Allow" if you just connected Wake Mac yourself, with the address that Yawn opened or copied. Another connector could take the key for itself.

## What the server sees

Yawn's server is only for waking your Mac. It never gets your iPhone's key, so it can't make up a wake request from your iPhone.

- It sees your internet address, when your Mac is connected, when you wake it, and your Mac's answer. If the automation is on, Wake Mac also asks the server each time you open Claude, ChatGPT or another app in its list, even if your Mac is awake. The server isn't told which app it was, or whether you tapped Wake Mac instead. The answer says: whether it stays awake, the battery, whether it's charging, which agents work, why it last slept, whether this was the first press of a new Wake Mac, and whether an earlier answer already said that it can't stay awake.
- It stores when your latest wakes came and the random number of each, and deletes all of this an hour after the last one. While your Mac can't be reached, it also stores that your iPhone was told so, and deletes that a week after your iPhone last asked. The server runs at Cloudflare, which can restore deleted data for up to 30 days.
- If you added agents, it also sees when each of them wakes your Mac, and gets hashes of their keys from Yawn. It forgets those as soon as your Mac's connection ends. The agent's maker can send more along: ChatGPT, for example, a rough location, your language, and anonymous IDs of you and the chat. The server doesn't use or save that.
- Yawn's server doesn't save your internet address. But Cloudflare keeps samples of the requests for up to 31 days, and the person who runs the server can look through them, also by internet address.
- A hacked server could hold back a wake request, deliver it later, or disturb your Mac's sleep.

It never gets your chats, code or passwords. The details are in [docs/relay-protocol.md](docs/relay-protocol.md).

## What else Yawn sends

- Once a day, Yawn sends its version to `count.getyawn.dev`, a second server that counts how many Macs use Yawn. The first message also says that it's the first. Nothing else is in it. To turn this off, use "Count this Mac" in Settings. That server also runs at Cloudflare, which keeps the same samples as above.
- Yawn asks GitHub for new versions, unless you turned updates off. GitHub sees your internet address then.

## Your chats

Your agents tell Yawn what they're doing by running [a small program of Yawn's](Sources/YawnHook/main.swift). What they hand it can contain prompts, commands and answers. It saves none of that text and sends nothing. On your Mac it saves what happened and when, with IDs and process numbers. If Claude Code uses subagents, it also saves the path of the chat's folder, and the name of your project is in that path.

Yawn doesn't open Claude Code's chat files. Of a chat, it only opens the small status file of each subagent, to see whether that subagent was stopped, is finished, or works in the background.
