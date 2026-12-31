# Contributing

You need an Apple Silicon Mac and Xcode 27. Older Xcode versions aren't tested. The finished app runs on macOS 15 and newer, but Xcode 27.1 itself needs macOS 26.6 or newer. `xcode-select -p` must show a folder in Xcode, not the Command Line Tools. Some tests also need Node 24 or newer.

## Build and try

    swift build
    YAWN_DEMO=1 swift run Yawn    # the demo: your Mac and your agents' settings stay as they are
    scripts/make-app.sh           # the real app, in .build/package/Yawn.app

Of these, only `make-app.sh` downloads something: Sparkle, the framework that installs updates. It compares the download with a fixed checksum.

The real app changes your Mac once you set it up: it adds itself to your agents' settings, opens at login and installs a helper that runs as root. "Remove Yawn" in its Settings undoes that.

## Test

    scripts/swift-tests.sh                           # like swift test, but also fails if a test program crashes. Needs Node
    node --test tests/*/*.test.mjs                   # the tools in tests/
    (cd iphone && python3 -m unittest test_shortcuts)

The tests of the server, the counter and the website also need Cloudflare's developer tools, so run `npm ci` in `relay/` once:

    (cd relay && npm ci && npm test)
    node --test counter/test/*.test.mjs
    node --test website/test/website.test.mjs

To try the server on your own Mac, start it in one Terminal window. In a second one, `check.mjs` plays a Mac and an iPhone and says whether a wake request arrives:

    (cd relay && npx wrangler dev)
    node relay/check.mjs http://127.0.0.1:8787

If you change something in `scripts/`:

    scripts/make-release.sh --test && scripts/test-check-app.sh .build/package/Yawn.app
    scripts/test-sign-update.sh
    scripts/test-install.sh

GitHub runs all of these on pull requests, except the tests that need Codex.

## Folders

- `Sources/Yawn`: the app. `Sources/YawnUI`: menu bar, setup and settings.
- `Sources/YawnCore`: the rules for when the Mac stays awake, with no side effects.
- `Sources/YawnAgents`: whether an agent such as Claude Code or Codex is working. `Sources/YawnHook`: the small command they run to tell Yawn.
- `Sources/YawnPower`: keeps the Mac awake or lets it sleep. `Sources/YawnHelper`: the part of it that runs as root.
- `Sources/YawnMac`: what Yawn reads from macOS: lid, screen, battery, heat and network.
- `Sources/YawnCrash`: notices when Yawn crashes, so that a small shell script can open it again.
- `Sources/YawnLink`: the connection to the server. `relay/`: the server. Their protocol is in [docs/relay-protocol.md](docs/relay-protocol.md).
- `counter/`: a second server, which counts how many Macs use Yawn, and a page with its numbers for whoever runs it.
- `tests/`: the tests of the app, and tools for trying things on a real Mac.
- `iphone/`: the iPhone shortcut. `website/`: the website. `design/`: the logo and pictures for installing. `scripts/`: packing, installing and releasing.

## Tests you can leave out

These tools check a real Mac, and you run them by hand. You have to close the lid and wait. Some need a server of your own or your password, and one takes many nights:
`tests/battery/battery.mjs`, `tests/lid/run.mjs`, `tests/server-wake/run.mjs` and `tests/sleep-keepalive/run.mjs`.
Each says at the top what it does. Their own `*.test.mjs` files run without any of that.

`scripts/make-app.sh && tests/update/run.sh` and `tests/update/again.sh` test updates with small stand-ins for Yawn.
If a wake from the iPhone didn't work, `node tests/phone/why.mjs` says why. It only reads macOS's logs.

## Pull requests

Keep them small, one change each, with a test if it can be tested. Leave your own logs, server address, Wake Mac shortcut and pairing file out.
