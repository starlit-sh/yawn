# Relay protocol, version 1

This is how your iPhone wakes your closed MacBook. "Relay" means Yawn's server, or your own if you set one up.

1. As long as Yawn is open and the iPhone or an agent is set up to wake it, your Mac keeps a connection to the relay.
2. Wake Mac, the shortcut on your iPhone, sends the relay a `wake` message.
3. The relay passes it on over that connection, and this wakes the Mac.
4. The Mac checks that the message was made with your key. Then it answers, for example with its battery and which agents are working.

Agents (Claude, ChatGPT, Grok Bot) can wake the Mac too, if you allow it in Yawn. They can't sign a message like the iPhone does, so they work differently, see [Agents](#agents). Everything before that section is about the iPhone.

If you only want to know what the server sees, read [What the server stores and sees](#what-the-server-stores-and-sees) and [What a stranger could do](#what-a-stranger-could-do). The rest describes every message.

## Secrets

| Name | Who has it | What it does |
|---|---|---|
| `K`, wake key | iPhone and Mac, and anyone who can read the shortcut or the pairing file | Proves that a message is genuine. Never sent to the relay. |
| `R`, relay pass ("access token" in the README) | the same, and the relay | Lets the relay refuse junk before it can wake the Mac. |

Both are 32 random bytes, written as 64 lowercase hex characters and always used as that text.
Each Mac makes its own `K` and `R`. One relay serves many Macs. It turns `R` into a private name, `sha256hex("yawn-id\n" + R)`, and each name gets its own Durable Object, a separate small part of the server with its own storage, called "object" below. `R` itself is never stored, and there is no sign-up.
Without its `R`, nobody can connect to another Mac's object as the Mac or send it a wake from the iPhone. An agent reaches it with a key of its own, see [Agents](#agents).

## How the iPhone gets them

Normally the Mac app makes Wake Mac itself, with the server's address, `K` and `R` inside, and opens it in Shortcuts on the Mac. The user adds it there. iCloud then brings it to every device that has the same Apple Account and iCloud Sync turned on in Shortcuts. Apple could read it in iCloud, unless Advanced Data Protection is on. Anyone the user shares this shortcut with has both secrets. A change of the server or the secrets needs a new shortcut.

macOS signs the shortcut with `shortcuts sign --mode people-who-know-me`, which works on the Mac alone. The other mode, `anyone`, would send the shortcut to Apple. The file is deleted as soon as the shortcut was added or setup ends.

If iCloud doesn't bring it, setup makes the same shortcut again and opens macOS's AirDrop window with it, where the user picks the iPhone. So it goes straight to that device, with both secrets inside, and the file on the Mac is deleted once that window is closed. If the file was sent, it can stay about 90 seconds longer, because macOS may still be reading it.

If Yawn was built with an iCloud link in `Config.shortcut`, there is one more way: setup shows a QR code for a shared Wake Mac. That shortcut has no secrets inside and reads the pairing file.

## Pairing file

Only for the shared Wake Mac. The Mac app writes `yawn-pairing.json` to the Shortcuts folder in iCloud Drive, and the shortcut reads it from there:

    {"v":1,"url":"https://<relay>","key":"<K>","pass":"<R>","region":"","lane":"main"}

Both secrets are readable in it. iCloud Drive brings it to every device with the same Apple Account, and Apple could read it too, unless Advanced Data Protection is on.

## Proof

`sha256hex(s)` is the lowercase hex SHA-256 of the UTF-8 text `s`; `+` joins text.

    proof(K, m) = sha256hex(K + sha256hex(K + m))

A nested hash is used instead of HMAC because Apple Shortcuts can hash text but has no HMAC action.
The Mac compares proofs in constant time.

- Request text: `yawn1\n<type>\n<ts>\n<nonce>\n<lane>`
- Reply text: `yawn1-reply\n<nonce>\n<body>`, where `body` is the exact reply string

`ts` is Unix time in whole seconds. `nonce` is 32 lowercase hex characters, new for every message.
`lane` matches `[a-z0-9-]{1,32}` and allows several separate connections of one Mac. The app always uses `main`.

A press by hand is marked in its nonce, so that setup can tell it from the automation: `nonce = h + first 16 characters of proof(K, "yawn1-by-hand\n" + h)`, where `h` is 16 random hex characters. Only a Wake Mac made by the Mac app does this, unless the iPhone's iOS is clearly older than 27. In every other nonce all 32 characters are random: when the automation ran the shortcut, on an older iOS, and in the shared Wake Mac. A nonce without the mark wakes the Mac just the same.

During setup, only the first marked press opens the iPhone's list of automations, see "The Mac's answer". If the first press has no mark, the iPhone has no such automation, and setup is done.

The Mac stays awake for longer after a tap than after opening an app. Once a mark has arrived, every wake without one counts as opening an app, and until then as a tap. If the Mac has an older macOS than 27, every wake counts as a tap, because Wake Mac brings no automation along there.

The proof covers the nonce, so nobody can change the mark on the way. The random characters come from a hash with `K` in it. So without `K`, nobody can make the mark or tell whether a nonce has it. When a Wake Mac made by the Mac app runs on a Mac, it sends nothing.

## HTTP

Every endpoint except `GET /` and those for agents needs `Authorization: Bearer <R>`. Secrets never go in a path or query string.
`region` is optional: one of Cloudflare's location hints (`wnam`, `enam`, `sam`, `weur`, `eeur`, `apac`, `apac-ne`, `apac-se`, `oc`, `afr`, `me`). If it is left out or empty, the object is placed near the device that connects first. The same Mac has a different object in each region, and another one without a region. So the iPhone and the Mac must use the same `region`.

- `GET /`: plain text, so people can see the relay is up. The first line is always `Yawn relay`.
- `GET /mac?lane=&region=`: WebSocket upgrade for the Mac. A new connection on a lane replaces the old one, which is closed with code 4000.
- `POST /send?region=`: body `{"v":1,"type","ts","nonce","lane","proof"}`, at most 1 KB.
- `POST /rounds`, `GET /rounds`: timed test wakes and their results. `GET /time?region=`: `{"now":<ms>}`, the object's clock. All three only work if `TEST_MODE` is `"1"`. It is off unless a deploy turns it on, and the public server (`scripts/wake-server.jsonc`) ignores it.

`type` is always `wake`. Anything else is refused, by the relay and by the Mac.
The relay refuses a `ts` more than 60 s off, a repeated `nonce`, and more than 6 messages a minute or 60 an hour. If the Mac isn't connected, a message doesn't count towards these limits, and nothing is saved except what "Told once" below describes.
It then forwards the message to the Mac and waits up to 20 s for the reply before it answers the iPhone.

A connection can die without the relay noticing. So if the Mac connects while a request is waiting, the relay sends that request again on the new connection, exactly as before, `forwarded` included. This doesn't make the wait longer and doesn't count towards the limits. The first reply with the right nonce is the answer, on either connection.

If the Mac isn't connected when a request arrives, it may be making a new connection at that moment. So the request waits up to 5 s. If the Mac connects in that time, the relay checks the request again, counts it, and sends it with a new `forwarded`. The Mac's answer still has to come within 20 s after the request arrived. If the Mac doesn't connect, the answer is `mac_not_connected`, and the request is never sent.

A waiting request is only kept with its open connection, not in the object's storage. It is gone once it is answered or its time is over. If the iPhone hangs up, the relay still waits, so that a Mac that is just reconnecting gets the wake.

Success:

    {"ok":true,"reply":{"nonce","body","proof"},"t":{"received":<ms>,"forwarded":<ms>,"replied":<ms>}}

Failure: `{"ok":false,"error":"<code>","t":{...}}`, where `t` can be missing. The codes are:

- `unauthorized`, `bad_request`, `stale`, `replayed`, `rate_limited`, `mac_not_connected` and `mac_timeout`
- `not_found` (404): no such address, or test mode is off
- `too_big` (413): over 32 KB. A message over 1 KB is a `bad_request`.
- `unavailable` (503): the object didn't answer, try again later

Before a request reaches a Mac's object, the relay refuses it with `unauthorized` if it has no pass. Such a request doesn't count towards any limit, because any web page can make a browser send one. The relay also refuses more than 60 wake requests and 60 other requests a minute from one internet address (an IPv6 /64 counts as one), more than 600 requests from one IPv6 /48, and more than 30 with one pass, new connections included. Whatever is over one of these limits gets `rate_limited`. Cloudflare counts them roughly, and separately in each of its locations.

### Told once

A Mac that is off should only be reported once, and not each time Claude or another of its apps is opened. So `mac_not_connected` and `mac_timeout` also have `"again":true` if the iPhone was already told one of the two. Wake Mac's automation then shows nothing. A press by hand always shows the reason. It also counts as told, because the relay doesn't know whether the user or the automation sent the request.

The iPhone is told again after one of these:

- The Mac has answered a wake since then. For a Mac on bad Wi-Fi there is an exception: less than 10 minutes after the iPhone was last told, a failure still has `again`.
- The Mac was connected for at least 10 minutes since then, counted up to its last `yawn-ping`. A shorter connection isn't enough, because a closed Mac in a bag may find a network for a few seconds.

The Mac's own answer (see below) can also have `"again":true`. It means that `awake` is false and that an earlier answer already said so. Once an answer says that the Mac stays awake, the lid is opened or the limit is over, the next such answer comes without it. The automation shows a notification for the first such answer and nothing for the others. A press by hand always shows it, and also counts as told. The Mac remembers this.

For this the relay keeps the lane, when the iPhone was told, when it last asked (accurate to a day), and whether the Mac has answered or was back since. It only does so for the latest lane. Once the Mac has answered a wake, this is deleted with everything else an hour after the last wake. Otherwise it is deleted at the latest a week after the iPhone last asked, even if the Mac was back in between.

## WebSocket messages, JSON text

Relay to Mac:
- `{"t":"msg","type","ts","nonce","lane","proof","forwarded":<ms>}`
- `{"t":"poke","id":"<text>","forwarded":<ms>}`: a timed test wake. Test mode only.

Mac to relay:
- `{"t":"reply","nonce","body","proof"}`
- `{"t":"ack","id":"<text>"}`: the answer to a poke. Test mode only.
- the exact text `yawn-ping`: answered with `yawn-pong` without waking the object

The messages about agents are in [Agents](#agents). The relay never sends anything without a request, because any packet can wake the Mac.

## The Mac's checks

The Mac ignores a message unless the type is allowed, the proof matches, `ts` is within 60 s and the nonce is new.
Right after the Mac wakes, its clock may be wrong for a moment. So it compares `ts` with `forwarded` as well as with its own clock, and accepts the message if either is within 60 s.
`forwarded` comes from the relay and could be false, so the Mac also keeps the newest `ts` it has accepted. It refuses any message that is 60 s or more older than that, and any nonce it has already seen within that minute. Both are saved, so they survive a restart of the app. Right after pairing, or if the saved values were lost, there is no newest `ts` yet, so the Mac starts with the time of its own clock. If that clock is more than a minute fast then, the Mac ignores every press until it is right.
The relay may send the same message twice. For a minute, the Mac gives an exact repeat the same answer again, without counting it as another wake. After that it ignores the repeat. One weakness remains: a dishonest relay can hold back a genuine wake and deliver it hours later, if the Mac has accepted nothing newer since.
The Mac may send at most 20 messages a minute. The relay closes a connection that sends more (code 4008). It also counts all messages on one connection that answer no waiting wake request, no matter how long that takes. After more than 60 of them, it cuts off every connection of that Mac at once, without a closing message. Each answer starts this count again. `yawn-ping` doesn't count. An answer to an agent doesn't count towards the 20 a minute, but one that comes too late counts towards the 60. If the relay refuses a connection, the Mac tries again and waits longer each time, up to about 5 minutes.

Anything that arrives can wake a closed Mac for a moment, but only a genuine `wake` makes Yawn keep it awake. After more than 100 useless arrivals in an hour, the Mac stays away from the relay for 5 to 6 minutes. A connection that the relay closes counts too, and so does a `yawn-pong` that comes while the Mac sleeps.

## The Mac's answer

A `wake` keeps the Mac awake for 15 minutes after a tap and 5 minutes after opening an app, or for as long as the user chose in Settings. If the Mac is awake already, that time starts again.
`body` is a JSON string with only: `awake` (bool, false if a limit like a low battery sends the Mac back to sleep), `battery` (0-100), `charging` (bool), `agents` (list of `claude`, `codex`, or `antigravity`, `grok`, `opencode` and `grokBot` if neither of those two is working), `lastSleep` (`agentsDone`, `batteryFloor`, `heat`, `turnedOff`, `yawnFailed`, `choseSleep`, or left out when unknown), `first` and `again`. More reasons may be added, so ignore one you don't know.
`again` is explained in "Told once".
`first` (true) is only in one answer: the one to the first marked press while setup waits for it. The shortcut then opens the iPhone's list of automations, where the switch is, instead of the pop-up. Later answers leave it out, but if the relay repeats that request, the Mac repeats that answer. The Mac remembers that `first` was sent until it makes a new Wake Mac. If this answer gets lost, setup on the Mac explains how to get to the list as soon as the next press arrives. The relay can read `first`, so it learns that someone has just set up an iPhone with iOS 27 or newer.

## Agents

An agent's platform (Claude, ChatGPT or Grok Bot) uses the relay as a connector (MCP) with one tool, "Wake Mac". The address to add is `https://<relay>/mcp`. No message about an agent can do anything but wake.

### The key

Each agent has a key of its own. Yawn makes it, and only after a click on "Allow". `id` is the Mac's private name, `hash(prefix, x) = sha256hex(prefix + "\n" + x)`.

| | Form |
|---|---|
| Key | `yawn1.<id>.<secret>` |
| Refresh token, with the same secret | `yawn1r.<id>.<secret>` |
| One-time code | `yawn1c.<id>.<64 random hex>` |

    secret = hash("yawn-agent-key", code + "\n" + salt)

The code and the salt each have 32 random bytes. The browser brings the code to the platform, and the relay gets the salt from the Mac. Only both together give the key. The Mac keeps `hash("yawn-agent", key)` and forgets the rest. The key has no `K` or `R` in it.

### The sign-in

It follows OAuth 2.1 with PKCE (S256), except that refreshing gives back the same tokens. OAuth 2.1 and MCP ask for a new refresh token each time, but only the Mac can make keys, and it may be asleep. So a stolen token works until the agent is removed in Yawn. `GET /.well-known/oauth-protected-resource/mcp` and `GET /.well-known/oauth-authorization-server` say where everything is. `"yawn_agents":1` in the second one tells Yawn that this server can do it.

The address of the connector may end with a ticket, 32 random hex characters: `https://<relay>/mcp/<ticket>`. `"yawn_ticket":1` says that a server can do that. The relay gives the ticket no meaning and saves it nowhere. It only passes it on as `&ticket=` at the end of the link in step 1, if the platform names the address as `resource`, as OAuth says it should.

1. The platform opens `GET /authorize` in the browser. The page opens Yawn by itself, and has one link in case it didn't: `sh.starlit.yawn://agent?v=1&server=&return=&client=&challenge=&state=`.
2. Yawn asks on the Mac. The question would look the same for a stranger's connector, so a link without the ticket that Yawn made for this sign-in only brings Yawn to the front, without a question. If the relay doesn't know tickets, Yawn asks for each link. It only does so for 10 minutes after a click on "Connect" next to an agent in Settings, or on "Connect" or "Next" in setup, and only for that agent. "Open it again" gives another 10 minutes. For 20 minutes after the click, a new link for an agent that the user left only brings Yawn to the front, without a question. If the 10 minutes ran out, that goes on for an hour. After "Allow" it sends the relay the hashes of the new key and the code, and opens the platform's return address with the code.
3. The platform swaps the code for the key at `POST /token`. The code works once, for 2 minutes. A wrong PKCE proof, client or return address ends it. The platform may leave the return address out here, as OAuth 2.1 does.

`return` has to be exactly one of these, letter by letter. The relay and Yawn both check it. The relay never opens an address from a request.

- Claude: `https://claude.ai/api/mcp/auth_callback`
- ChatGPT: `https://chatgpt.com/connector_platform_oauth_redirect`, or `https://chatgpt.com/connector/oauth/<id>`. The id is different for each connector: 1 to 64 letters, digits, `_` and `-`. ChatGPT's guide says that it uses the first one for a relay like this one, which names itself in each answer (`iss`), but one maker of such a server got the second one.
- Grok Bot: `https://www.cursor.com/agents/mcp/oauth/callback`, `https://www.cursor.com/bot/mcp/oauth/callback`, `https://grok.com/connectors-oauth-exchange-code/`. Cursor's other agents use the same ones, so Yawn can't tell them apart. Its two addresses on the computer itself are refused, because any program on the Mac could wait there.

`POST /register` is for platforms that introduce themselves first. It saves nothing and always gives the same three names. The key has no end date, but the answer says 30 days, because platforms expect to renew. `POST /token` then gives the same key again, unless the Mac's list is there without it.

### A wake

The platform sends `tools/call` for `wake_mac` to `POST /mcp` with `Authorization: Bearer <key>`. The relay compares the key's hash with the Mac's list and passes the key on. The Mac checks it again and counts: 4 wakes an hour and 12 a day for each agent, 15 minutes each. Another call within a minute is the same wake. While the Mac is still held awake, so is a call within 5 minutes, or with at least 15 minutes left. Any other call during that time counts, and its 15 minutes begin when the time before is over. So at most 30 minutes are left after a call, and the calls of one agent never add up to more than 3 hours in any 24 hours. A wake that a low battery refused uses up none of these wakes, but there can also only be 4 of those in an hour and 12 in a day. The relay waits up to 45 s for the Mac. The agent hears "The Mac is awake.", "The Mac couldn't be woken.", "The Mac hasn't answered yet. Wait a minute, then try again." or "Too many wakes. Try again later.", and nothing else about the Mac. The tool's description and the field `instructions` tell the agent when to use it: if a task needs the Mac and the Mac doesn't answer. A key that isn't on the list gets 401. If the Mac isn't connected, the relay can't know that, so it says "couldn't be woken".

The relay speaks MCP `2026-07-28` and the older `2025-11-25`, `2025-06-18` and `2025-03-26`. It answers questions such as "which tools do you have?" by itself.

### Messages on the Mac's connection

Mac to relay:
- `{"t":"agents","v":1,"keys":[{"h","rest"}],"code":{"h","salt","challenge","client","return","left"}}`: at most 8 keys. `h` is a hash, `rest` how many seconds this agent has to wait, `left` how many seconds the code still counts. `code` is only there during a sign-in. Each list replaces the one before. If anything in it is wrong, the relay ignores all of it.
- `{"t":"agent-reply","nonce","result"}`: `awake`, `no`, `limit` or `unknown`

Relay to Mac, only after a list:
- `{"t":"agents-ok","code":"<h>"}`: a list with a code has arrived
- `{"t":"agent-added","code":"<h>"}`: the platform has swapped the code
- `{"t":"agent-wake","key","nonce"}`: a wake

If the Mac connects again while a wake waits, the relay sends that wake again once the new list has arrived. A Yawn that has no agents sends no list and gets none of this.

### Limits

In a minute, 20 wakes with one key, 20 requests to swap one code or renew one key, 300 of all these from one internet address, and 60 sign-in pages. They are separate from the iPhone's limits in both directions. The limit per address is high because everybody's agents come from a few addresses of their makers.

## What the server stores and sees

- **Stored**, under the Mac's private name: when its latest wakes came, at most 60, and their nonces. This is deleted an hour after the last wake. While the Mac can't be reached, the relay also stores that the iPhone was told so, see "Told once". That is deleted a week after the iPhone last asked. Cloudflare keeps a history of such storage for up to 30 days, so it may still be possible to restore it.
  Nothing about agents is stored.
- **Kept with the Mac's open connection**: since when it is open, when the last `yawn-ping` came, and how many messages in a row answered no waiting wake request. With agents also the hashes of their keys and until when each has to wait, and during a sign-in what the Mac sent as `code`. All of this is gone once it closes.
- **Seen in passing**, but not stored or logged by Yawn: the pass, the internet address, whether the Mac is connected, the wake, and the Mac's answer in readable form. An object never gets the pass or the address. **When an agent wakes the Mac or signs in, the relay also sees its key.** It keeps no copy. The platform can send more along in `_meta`. For ChatGPT, [OpenAI's guide](https://developers.openai.com/plugins/reference) names a rough location, the language, the program, and anonymized IDs of the user, the chat and the organization. The relay doesn't use any of that. While a wake waits for its answer, at most 20 s (45 s for an agent), the relay keeps it, but not in storage.
- **In test mode** it also stores the planned wakes and when connections opened and closed, for a day.
- Cloudflare carries the traffic and sees what any host sees. For a domain of one's own, like Yawn's, it also [keeps samples of the requests](https://developers.cloudflare.com/waf/analytics/security-analytics/) for up to 31 days. The person who runs the server can look through those, also by internet address, and gets totals such as the number of requests. They could also watch requests live or change the code. That's why `K` never goes there. An agent's key is never in an address, so it isn't in what these samples show of a request's address. The address of the sign-in page is, with `state` and the PKCE challenge. A ticket is in the address of the sign-in page, which the user's own browser opens, and in the address of every later request from that agent. So these samples can show which internet address connected an agent, and when that agent asked for something.

## What a stranger could do

- With both secrets, which are in the shortcut or in the pairing file in iCloud Drive: wake the Mac, keep it awake by sending wakes again and again (on battery down to the limit), and read its answers. They can also pose as the Mac, so that real wakes don't arrive and the iPhone gets a false answer. No message runs, opens, reads or unlocks anything. New secrets shut out a person with an old copy, but not one who can still open that Apple Account's shortcuts and iCloud Drive. A person who can change the shortcut or the file can also send the iPhone to another server.
- With only the pass: pose as the Mac and catch a `wake`, or use up the limits so that real ones are refused. They can also make the automation report an unreachable Mac once more, or not at all, and briefly disturb the Mac's sleep with junk and by taking over its connection. The limits above and the Mac's own break slow this down, and new secrets end it.
- As a dishonest relay: the same without limits, and also read the answers.
- With only the pass, or as a dishonest relay, nobody can make up a `wake` from the iPhone or change one, because each needs its own proof made with `K`. An old one only works again if the Mac's clock is also set back by more than an hour.
- Without any secret, but with the same internet address as the iPhone, as in a café, a dormitory or some mobile networks: send so many requests that wakes from there are refused with `rate_limited`, or that a Mac there can't connect again. A Mac that is connected stays connected. This ends about a minute after they stop. They can't wake or read anything.

With agents, also:

- As a dishonest or hacked relay: keep each agent's key that passes through, and wake the Mac with it. The Mac's limits still count, and "Remove" in Yawn ends it at once. A key that was never used since then stays unknown to it. It can also tell an agent something false, in its answers or in the tool's description. An agent that can use the Mac in another way might act on that. "Remove" in Yawn doesn't stop this, but removing Wake Mac at the platform does.
- With an agent's key: wake the Mac with it, within the same limits. Nothing tells a copied wake from a real one, because the platforms can't sign.
- With only the pass: pose as the Mac and tell the relay that it has no agents. The platforms then drop their keys, and the agents have to be added again. The pass doesn't give anybody a key.
- With only the Mac's private name, which is in the one-time code and so in the browser's history, and in the key of an agent that was removed: see whether the Mac is connected now. None of this reaches the Mac.
- With a website that gets you to click "Allow" while you are adding an agent: nothing without the ticket. If the relay doesn't know tickets, the code still only goes to the platform's own address, in your browser. Whether somebody else's account there could get the key depends on the platform checking `state`. We can't see whether it does. So only click "Allow" if you just connected that agent.
- With a connector of their own that you add at the platform while Yawn waits for that agent: nothing without the ticket either. If the relay doesn't know tickets, its sign-in can lead to Yawn's question too. The platform then gives the code and the PKCE proof to that connector, and it can swap them here for the key. `state` doesn't help, because it is your own account. Only a platform that compares `iss` with the server it asked (RFC 9207) notices it. So only add Wake Mac with the address that Yawn gives you.
- By getting an agent to read a trap: make it wake the Mac, within the limits.

## Test vector

    K    = 000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f
    m    = yawn1\nwake\n1800000000\n00112233445566778899aabbccddeeff\nmain
    proof = f94de39d212a14ab187a54c6024e4ce9b77298f277519ca025c53ba6564b220d

A nonce with the mark of a press by hand, with the same `K`: `001122334455667719f78713f088aa88`
