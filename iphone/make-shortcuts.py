#!/usr/bin/env python3
"""Builds the iPhone side of Yawn, which is only Apple Shortcuts. See ../docs/relay-protocol.md.

    python3 make-shortcuts.py            writes unsigned files to build/
    python3 make-shortcuts.py --sign     also signs them, which a phone needs before it can add them
    python3 make-shortcuts.py --template FILE

    Wake Mac             the button. On iOS 27 it also runs by itself when one of APPS is opened
    Yawn Phone Check     tests the steps on a real iPhone, without a server or a Mac

No address or key is built into those two: they are read from yawn-pairing.json when the shortcut runs.

The template is a Wake Mac that has them inside, but with other words in their place. It comes with the app.
Sources/YawnLink/OwnShortcut.swift puts the real ones in, and macOS signs the result on the user's own Mac.
"""
import plistlib
import subprocess
import sys
import uuid
from pathlib import Path

HERE = Path(__file__).resolve().parent
SLOT = "\ufffc"  # stands for a variable inside a text

# What the app replaces. A text with variables counts where they are, so whatever stands before one, the key and the pass,
# must be as long as the real thing. The others may have any length.
PLACES = {"url": "https://yawn-server.invalid", "key": "yawn-key-".ljust(64, "x"), "pass": "yawn-pass-".ljust(64, "x")}

# After the first press, Wake Mac opens this list instead of a pop-up. The switch for its automation is there. The address isn't
# in Apple's guide, but iOS uses it itself, for its notification about automations after a restart.
AUTOMATIONS = "shortcuts://automations"

# --- What the phone says. One place, so the words are easy to change. ---

NOT_PAIRED = ("This iPhone isn't connected to your Mac yet. Finish setting up Yawn on your Mac. Then check that both use the "
              "same Apple Account and that iCloud Drive is on in this iPhone's Settings.")
BAD_CLOCK = "This iPhone's clock is wrong. Turn on Set Automatically in Settings > General > Date & Time, then try again."
# The time is read before iOS asks whether Wake Mac may connect. After a minute without an answer the server says "stale" too.
TOO_LATE = ("That took too long. Press Wake Mac again. If that doesn't help, this iPhone's clock is wrong. Turn on Set Automatically "
            "in Settings > General > Date & Time.")
NO_SERVER = "Yawn's server isn't answering right now. Try again in a minute."
BAD_REPLY = ("An answer came back, but it may not be from your Mac, so it was ignored. Your Mac may still be asleep. "
             "Try again in a minute.")
ON_A_MAC = "Open the Shortcuts app on your iPhone and tap Wake Mac there."
TOO_MANY = "Too many tries in a short time. Wait a minute, then try again. After very many tries it can take up to an hour."

ERRORS = {
    "mac_timeout": "Your Mac didn't answer. Press Wake Mac once more. If that doesn't help, it may have no internet, "
                   "use a VPN or a network cable, have an empty battery, or have been closed for days without power.",
    "mac_not_connected": "Your Mac can't be reached. Check that:\n• It's turned on, charged and on Wi-Fi without a VPN or network cable\n"
                         "• Yawn is open on it. After a restart, log in first.\n• \"Let my iPhone wake this Mac\" is on in Yawn's settings\n"
                         "• You use the newest Wake Mac, if you have two",
    "rate_limited": TOO_MANY,
    "stale": TOO_LATE,
    "replayed": "That didn't go through. Press Wake Mac again.",
    "unauthorized": NOT_PAIRED,
    "bad_request": "This Wake Mac is out of date. Delete it and add the newest one.",
}

# Keys are made from the Mac's reply by the steps in `show_status`.
STATUS = {
    "awake=true": "Your Mac is awake",
    "awake=false": "Your Mac is going back to sleep",
    "charging=true": ", plugged in",
    "charging=false": "",
    "agents=": "No agents are working.",
    'agents="claude"': "Claude Code is working.",
    'agents="codex"': "Codex is working.",
    'agents="claude","codex"': "Claude Code and Codex are working.",
    'agents="codex","claude"': "Claude Code and Codex are working.",
    # The Mac only sends these three without the others, because an older Wake Mac has no words for them.
    'agents="opencode"': "OpenCode is working.",
    'agents="antigravity"': "Antigravity is working.",
    'agents="grok"': "Grok Build is working.",
    'agents="antigravity","opencode"': "Antigravity and OpenCode are working.",
    'agents="antigravity","grok"': "Antigravity and Grok Build are working.",
    'agents="grok","opencode"': "Grok Build and OpenCode are working.",
    'agents="antigravity","grok","opencode"': "Antigravity, Grok Build and OpenCode are working.",
    # Only the reasons that may have cut an agent off. The others would just be noise.
    "slept=batteryFloor": " It last slept because the battery was low.",
    "slept=heat": " It last slept because it got too hot.",
    "slept=yawnFailed": " Yawn couldn't keep it awake last time.",
}
CANT_STAY = "If the battery is low, charge your Mac. If it's hot, let it cool down. Then try again."

# The places in relay/src/protocol.js. A test checks that they are the same.
REGIONS = ["wnam", "enam", "sam", "weur", "eeur", "apac", "apac-ne", "apac-se", "oc", "afr", "me"]

# The other digits an iPhone's language can bring along, by their zero: Arabic, Persian, Hindi, Bengali, Punjabi, Gujarati,
# Odia, Tamil, Telugu, Kannada, Malayalam, Thai, Lao, Tibetan, Burmese, Khmer, Santali and Manipuri. Nine more follow each zero.
ZEROS = "٠۰०০੦૦୦௦౦೦൦๐໐༠၀០᱐꯰"
DIGITS = ["".join(chr(ord(zero) + digit) for zero in ZEROS) for digit in range(10)]

# Opening one of these wakes the Mac. Everybody gets all of them: one that isn't on the iPhone stays in the list and does
# nothing until it is installed. Each needs its name and its maker's team. In macOS's Shortcuts, an app that is missing is
# replaced by another one of the same team if at most 5 letters of the name differ. So "Grok Build" would become
# "Grok Bot", and "T3 Code" would become "T3 Chat". The iPhone shows the real name of an app that it has.
APPS = [
    ("Claude", "com.anthropic.claude", "Q6L2SF6YDW"),
    ("ChatGPT", "com.openai.chat", "2DC432GLL2"),
    ("T3 Code for iPhone", "com.t3tools.t3code", "ARK85ZXQ4Z"),
    ("Orca", "com.stably.orca.mobile", "6CX3WHS9HZ"),
    ("OpenCode", "ai.opencode.mobilecode", "5NZ4Q7NXJ4"),
    ("Google Antigravity", "com.google.Antigravity", "EQHXZ8M8AV"),
    ("Grok Build for iPhone", "co.anysphere.cursor", "N66CZ3Y3BX"),
]

# --- Variables, and how Shortcuts writes them down ---

SHORTCUT_INPUT = {"Type": "ExtensionInput"}
OPENED_APP = {"Type": "TriggerOutput", "TriggerIdentifier": "WFAppInFocusTrigger"}


def named(name):
    return {"Type": "Variable", "VariableName": name}


def alone(variable):
    return {"Value": variable, "WFSerializationType": "WFTextTokenAttachment"}


def text(*parts):
    """Joins plain strings and variables into one text."""
    string, slots = "", {}
    for part in parts:
        if isinstance(part, str):
            string += part
        else:
            slots["{%d, 1}" % (len(string.encode("utf-16-le")) // 2)] = part
            string += SLOT
    return {"Value": {"string": string, "attachmentsByRange": slots}, "WFSerializationType": "WFTextTokenString"}


TEXT, NUMBER = 0, 3


def fields(*rows):
    items = [{"WFItemType": kind, "WFKey": text(key), "WFValue": value if isinstance(value, dict) else text(value)}
             for key, value, kind in rows]
    return {"Value": {"WFDictionaryFieldValueItems": items}, "WFSerializationType": "WFDictionaryFieldValue"}


class Shortcut:
    """Adds actions one by one. Each method that makes something returns it as a variable."""

    def __init__(self, name):
        self.name, self.actions, self.count = name, [], 0

    def new_id(self):
        self.count += 1
        return str(uuid.uuid5(uuid.NAMESPACE_URL, f"yawn/{self.name}/{self.count}")).upper()

    def add(self, identifier, **parameters):
        self.actions.append({"WFWorkflowActionIdentifier": "is.workflow.actions." + identifier,
                             "WFWorkflowActionParameters": parameters})

    def make(self, output, identifier, **parameters):
        uid = self.new_id()
        self.add(identifier, UUID=uid, CustomOutputName=output, **parameters)
        return {"Type": "ActionOutput", "OutputUUID": uid, "OutputName": output}

    def note(self, words):
        self.add("comment", WFCommentActionText=words)

    def set(self, name, value):
        self.add("setvariable", WFVariableName=name, WFInput=alone(value))

    def set_text(self, name, *parts):
        self.set(name, self.write(name, *parts))

    def write(self, output, *parts):
        return self.make(output, "gettext", WFTextActionText=text(*parts))

    def sha256(self, output, *parts):
        return self.make(output, "hash", WFHashType="SHA256", WFInput=alone(self.write(output + " text", *parts)))

    def proof(self, output, key, *message):
        return self.sha256(output, key, self.sha256("Inner hash", key, *message))

    def match(self, output, value, pattern):
        return self.make(output, "text.match", text=text(value), WFMatchTextPattern=pattern, WFMatchTextCaseSensitive=True)

    def replace(self, output, value, pattern, new):
        return self.make(output, "text.replace", WFInput=text(value), WFReplaceTextFind=pattern, WFReplaceTextReplace=new,
                         WFReplaceTextRegularExpression=True, WFReplaceTextCaseSensitive=True)

    def lookup(self, output, dictionary, *key):
        return self.make(output, "getvalueforkey", WFGetDictionaryValueType="Value", WFInput=alone(dictionary),
                         WFDictionaryKey=text(*key))

    def dictionary(self, output, table):
        return self.make(output, "dictionary", WFItems=fields(*((k, v, TEXT) for k, v in table.items())))

    def when(self, variable, test, *value):
        return Condition(self, variable, test, value)

    def workflow(self, opens=()):
        result = {
            "WFWorkflowClientVersion": "5037.0.19",
            "WFWorkflowMinimumClientVersion": 900,
            "WFWorkflowMinimumClientVersionString": "900",
            "WFWorkflowIcon": {"WFWorkflowIconStartColor": 4274264319, "WFWorkflowIconGlyphNumber": 59511},
            "WFWorkflowTypes": [],
            "WFQuickActionSurfaces": [],
            "WFWorkflowInputContentItemClasses": ["WFStringContentItem"],
            "WFWorkflowOutputContentItemClasses": [],
            "WFWorkflowHasShortcutInputVariables": any("ExtensionInput" in repr(a) for a in self.actions),
            "WFWorkflowHasOutputFallback": False,
            "WFWorkflowImportQuestions": [],
            "WFWorkflowActions": self.actions,
        }
        if opens:
            # Only "opened". Closing must send nothing, so there is no reason to run at all then.
            result["WFWorkflowTriggers"] = [{
                "WFTriggerIdentifier": "WFAppInFocusTrigger",
                "WFTriggerUUID": self.new_id(),
                "WFTriggerSerializedParameters": {
                    "WFAppState": "opened",
                    "WFSelectedApps": [{"Name": n, "BundleIdentifier": b, "TeamIdentifier": t} for n, b, t in opens],
                },
            }]
        return result


class Condition:
    """An If block:  with s.when(x, "is", "yes"): ...   Add `.otherwise()` inside it for the other half."""
    CODES = {"is": 4, "is not": 5, "has value": 100}

    def __init__(self, shortcut, variable, test, value):
        self.s, self.group = shortcut, shortcut.new_id()
        self.start = {"WFCondition": self.CODES[test], "WFInput": {"Type": "Variable", "Variable": alone(variable)}}
        if value:
            self.start["WFConditionalActionString"] = text(*value)

    def part(self, mode, **more):
        self.s.add("conditional", GroupingIdentifier=self.group, WFControlFlowMode=mode, **more)

    def __enter__(self):
        self.part(0, **self.start)
        return self

    def otherwise(self):
        self.part(1)

    def __exit__(self, *_):
        self.part(2, UUID=self.s.new_id())


# --- The steps ---

def pairing_file(s):
    """The file itself, or nothing when it isn't there. The Shortcuts folder is the one in iCloud Drive."""
    return s.make("Pairing file", "documentpicker.open", WFGetFilePath="yawn-pairing.json", WFFileErrorIfNotFound=False,
                  WFFile={"displayName": "Shortcuts", "filename": "Shortcuts",
                          "fileLocation": {"WFFileLocationType": "Shortcuts", "relativeSubpath": ""}})


def read_time(s, now):
    """Sets Time to Unix time in whole seconds, in Western digits whatever region the phone is set to."""
    seconds = s.make("Seconds", "gettimebetweendates", WFTimeUntilFromDate=text("1970-01-01T00:00:00Z"),
                     WFInput=text(now), WFTimeUntilUnit="Seconds")
    s.set("Time", s.match("Western time", seconds, "^[0-9]{10}"))
    with s.when(named("Time"), "has value") as block:
        block.otherwise()
        fixed = seconds
        for digit, others in enumerate(DIGITS):
            fixed = s.replace("Digits", fixed, f"[{others}]", str(digit))
        s.set("Time", s.match("Fixed time", fixed, "^[0-9]{10}"))


def make_nonce(s, key):
    """32 hex characters, new every time. The time and one number are enough for that. With the key in it, only the Mac can tell
    whether `mark_press` changed it."""
    number = s.make("Random", "number.random", WFRandomNumberMinimum=0, WFRandomNumberMaximum=999999999)
    return s.match("Nonce", s.sha256("Random hash", key, named("Time"), "-", number), "^[0-9a-f]{32}")


def mark_press(s, key, nonce):
    """The same first half, but the second one tells the Mac that this was a press by hand, so that setup doesn't take it for
    the automation. Only someone with the key can make that."""
    half = s.match("First half", nonce, "^[0-9a-f]{16}")
    return s.match("Marked", s.write("Halves", half, s.proof("By hand", key, "yawn1-by-hand\n", half)), "^[0-9a-f]{32}")


def show_status(s, body, first=None):
    """`first` has a value after the first press. Then good news needs no pop-up, because the list of automations opens, and setup
    on the Mac shows that the press arrived. If the Mac can't stay awake, that is said all the same."""
    # The defaults after the real reply are only reached when the Mac left something out.
    plain = s.replace("Reply without spaces", body, r"\s+", "")
    full = s.write("Reply with defaults", plain, '"awake":true"battery":?"charging":false"agents":[]"lastSleep":"unknown"')
    words = s.dictionary("Words", STATUS)

    def say(name, pattern):
        return s.lookup(name.title(), words, s.replace(name, full, f"^.*?{pattern}.*$", f"{name}=$1"))

    awake = s.write("Awake text", say("awake", '"awake":(true|false)'))   # only a text can be compared, see `send_wake`
    battery = s.replace("Battery", full, r'^.*?"battery":([0-9?]+).*$', "$1")
    charging = say("charging", '"charging":(true|false)')
    s.set("Rest", s.write("Working", say("agents", r'"agents":\[([^\]]*)\]'), say("slept", '"lastSleep":"([A-Za-z]+)"')))
    s.set_text("Pop-up", "yes")
    if first:
        with s.when(first, "has value"):
            s.set_text("Pop-up", "no")
    with s.when(awake, "is", STATUS["awake=false"]):
        s.set_text("Rest", CANT_STAY)
        s.set_text("Pop-up", "yes")
    with s.when(named("Pop-up"), "is", "yes"):
        s.add("alert", WFAlertActionTitle=text(awake), WFAlertActionCancelButtonShown=False,
              WFAlertActionMessage=text("Battery ", battery, "%", charging, ". ", named("Rest")))


def wake_mac(name, inside=None):
    """Whatever can wait comes after the request, because every step before it keeps the Mac asleep a little longer.
    `inside` holds url, key and pass. With them nothing is read from iCloud Drive."""
    s = Shortcut(name)
    s.note("Press it to wake your Mac. If its automation is on, opening Claude, ChatGPT or another app in its list wakes your Mac too.\n\n" +
           ("The key to your Mac is in here, so don't share this shortcut.\n\n" if inside else
            "It reads yawn-pairing.json, which Yawn on your Mac saved in the Shortcuts folder in iCloud Drive.\n\n") +
           "If it has no automation, you can make one yourself: have it run Wake Mac with any text as input, "
           "and it stays quiet.")
    # Both are empty when someone presses the button. Asking for the app itself then stops the shortcut with an error,
    # because no app was opened. Inside a text it's just empty.
    started = s.write("Started by", "Started by:", OPENED_APP, SHORTCUT_INPUT)
    model = lambda: s.make("Model", "getdevicedetails", WFDeviceDetail="Device Model")
    if inside:
        read_time(s, s.make("Now", "date", WFDateActionMode="Current Date"))
        # Always set, so that it's complete whichever way the next steps go.
        s.set("Nonce", make_nonce(s, inside["key"]))
    with s.when(started, "is not", "Started by:") as automatic:
        # Opening Claude on a Mac starts the automation there too, and must not look like the iPhone.
        with s.when(s.match("On a Mac", model(), "Mac"), "has value"):
            s.add("exit")
        if inside:
            automatic.otherwise()
            # Before iOS 27 a shortcut can't bring an automation along, and the list would be empty. Whatever isn't clearly an
            # older iOS counts as new, because without the switch nobody would hear of the automation.
            device = model()
            special = s.make("Mac or old iOS", "text.match", WFMatchTextPattern=r"Mac|^iOS (9|1[0-9]|2[0-6])(\.| )", WFMatchTextCaseSensitive=True,
                             text=text("iOS ", s.make("System", "getdevicedetails", WFDeviceDetail="System Version"), " ", device))
            with s.when(special, "has value") as is_special:
                # Setup waits for the first press from the iPhone, but was just in Shortcuts on the Mac.
                with s.when(s.match("On a Mac", device, "Mac"), "has value"):
                    s.add("alert", WFAlertActionTitle=name, WFAlertActionMessage=ON_A_MAC, WFAlertActionCancelButtonShown=False)
                    s.add("exit")
                # Without a mark, setup is done after this press, and the Mac never asks for the list.
                is_special.otherwise()
                s.set("Nonce", mark_press(s, inside["key"], named("Nonce")))

    if inside:
        send_if_timed(s, started, inside["url"], inside["key"], inside["pass"], "", "main", named("Nonce"))
    else:
        pairing = pairing_file(s)
        with s.when(pairing, "has value") as has_file:
            url, key, relay_pass, region, lane = (s.lookup(k, pairing, k) for k in ("url", "key", "pass", "region", "lane"))
            good = s.match("Good pairing", s.write("All of it", url, "\n", key, "\n", relay_pass, "\n", region, "\n", lane),
                           r"^https://[A-Za-z0-9.:-]+\n[0-9a-f]{64}\n[0-9a-f]{64}\n(%s)?\n[a-z0-9-]{1,32}$" % "|".join(REGIONS))
            with s.when(good, "has value") as is_good:
                read_time(s, s.make("Now", "date", WFDateActionMode="Current Date"))
                send_if_timed(s, started, url, key, relay_pass, region, lane)
                is_good.otherwise()
                s.set_text("Problem", NOT_PAIRED)
            has_file.otherwise()
            s.set_text("Problem", NOT_PAIRED)

    s.set_text("Notify", "no")
    s.set_text("Quiet", "no")
    with s.when(started, "is not", "Started by:"):
        s.set_text("Quiet", "yes")
    with s.when(named("Problem"), "is", "none") as worked:
        with s.when(named("Quiet"), "is", "no"):
            # Only the Mac remembers whether this one was pressed before. It never says so to a press without the mark.
            first = s.match("First press", named("Reply body"), '"first":true') if inside else None
            show_status(s, named("Reply body"), first)
            if inside:
                # The very last step, so nothing of this shortcut is left on the screen when the list opens.
                with s.when(first, "has value"):
                    s.add("openurl", WFInput=alone(s.make("Automations", "url", WFURLActionURL=AUTOMATIONS)))
        worked.otherwise()
        with s.when(named("Quiet"), "is", "no") as pressed:
            s.add("alert", WFAlertActionTitle="Couldn't wake your Mac", WFAlertActionMessage=text(named("Problem")),
                  WFAlertActionCancelButtonShown=False)
            pressed.otherwise()
            # Opening the app often is normal, and the Mac was just told to wake, so that one stays quiet.
            with s.when(named("Problem"), "is not", TOO_MANY):
                s.set_text("Title", "Couldn't wake your Mac")
                s.set_text("News", named("Problem"))
                s.set_text("Notify", "yes")
    with s.when(named("Quiet"), "is", "yes"):
        with s.when(named("Problem"), "is", "none"):
            # Nothing is said about a Mac that is awake. One that can't stay awake says itself whether that is news.
            news = s.match("Can't stay", named("Reply body"), r'^(?!.*"again":true).*"awake":false')
            with s.when(news, "has value"):
                # Only the number, or nothing. Somebody with a copy of the key could answer with words of their own.
                battery = s.match("Battery now", s.match("Up to the battery", named("Reply body"), r'^[\s\S]*?"battery":[0-9]{1,3}'), "[0-9]{1,3}$")
                s.set_text("Title", STATUS["awake=false"])
                s.set_text("News", "Battery ", battery, "%. ", CANT_STAY)
                s.set_text("Notify", "yes")
    # The only one, because iOS asks for each notification action on its own whether it may show something.
    with s.when(named("Notify"), "is", "yes"):
        s.add("notification", WFNotificationActionTitle=text(named("Title")), WFNotificationActionSound=False,
              WFNotificationActionBody=text(named("News")))
    return s.workflow(opens=APPS)


def send_if_timed(s, *address):
    with s.when(named("Time"), "has value") as has_time:
        send_wake(s, *address)
        has_time.otherwise()
        s.set_text("Problem", BAD_CLOCK)


def send_wake(s, started, url, key, relay_pass, region, lane, nonce=None):
    """Sets Problem to "none" and Reply body to the Mac's answer, or Problem to what went wrong."""
    time, nonce = named("Time"), nonce or make_nonce(s, key)
    proof = s.proof("Proof", key, "yawn1\nwake\n", time, "\n", nonce, "\n", lane)
    answer = s.make("Answer", "downloadurl", WFURL=text(url, "/send?region=", region), WFHTTPMethod="POST",
                    # iOS would fill the last two in with its version and the user's languages.
                    WFHTTPHeaders=fields(("Authorization", text("Bearer ", relay_pass), TEXT), ("User-Agent", "Yawn", TEXT),
                                         ("Accept-Language", "*", TEXT)), ShowHeaders=True,
                    WFHTTPBodyType="JSON",
                    WFJSONValues=fields(("v", "1", NUMBER), ("type", "wake", TEXT), ("ts", text(time), NUMBER),
                                        ("nonce", text(nonce), TEXT), ("lane", text(lane), TEXT), ("proof", text(proof), TEXT)))
    s.set_text("Problem", NO_SERVER)
    # An error page isn't JSON, and reading it as a dictionary would stop the shortcut.
    with s.when(s.match("Is JSON", s.write("Answer text", answer), r'^\s*\{[\s\S]*"ok"'), "has value"):
        reply = s.lookup("Reply", answer, "reply")
        with s.when(reply, "has value") as answered:
            s.set_text("Problem", BAD_REPLY)
            body = s.lookup("Body", reply, "body")
            theirs = s.lookup("Their proof", reply, "proof")
            ours = s.proof("Expected proof", key, "yawn1-reply\n", nonce, "\n", body)
            with s.when(ours, "is", theirs):
                s.set("Reply body", body)
                s.set_text("Problem", "none")
            answered.otherwise()
            reason = s.lookup("Reason", s.dictionary("Reasons", {"error=" + k: v for k, v in ERRORS.items()}),
                              "error=", s.lookup("Error", answer, "error"))
            # The server says when it is the same trouble as last time. The automation has said that already, so it is as quiet as
            # after too many tries. Whoever presses the button always hears why.
            again = s.lookup("Again", answer, "again")
            with s.when(reason, "has value"):
                # As text, like everywhere else. If one value a variable can get comes straight from a dictionary, Shortcuts
                # doesn't know its kind, and every "is" with that variable stops with an error.
                s.set_text("Problem", reason)
            with s.when(again, "has value"):
                with s.when(started, "is not", "Started by:"):
                    s.set_text("Problem", TOO_MANY)


def phone_check(name):
    """Shows what this iPhone gets for the protocol's test vector. Uses no real key and no network."""
    s = Shortcut(name)
    key = s.write("Test key", "".join(f"{n:02x}" for n in range(32)))
    test = s.proof("Test proof", key, "yawn1\nwake\n1800000000\n00112233445566778899aabbccddeeff\nmain")
    s.set_text("Proof result", "WRONG")
    with s.when(test, "is", "f94de39d212a14ab187a54c6024e4ce9b77298f277519ca025c53ba6564b220d"):
        s.set_text("Proof result", "right")
    read_time(s, s.make("Now", "date", WFDateActionMode="Current Date"))
    results = [("Time", named("Time"), "right", "WRONG"), ("Random code", make_nonce(s, key), "right", "WRONG"),
               ("File from your Mac", pairing_file(s), "found", "not found")]
    lines = ["Proof: ", named("Proof result")]
    for label, value, good, bad in results:
        s.set_text(label + " result", bad)
        with s.when(value, "has value"):
            s.set_text(label + " result", good)
        lines += [f"\n{label}: ", named(label + " result")]
    s.add("showresult", Text=text(*lines))
    return s.workflow()


SHORTCUTS = {
    "Wake Mac": wake_mac,
    "Yawn Phone Check": phone_check,
}


def template():
    """As XML, so the app only has to replace text."""
    return plistlib.dumps(wake_mac("Wake Mac", PLACES), fmt=plistlib.FMT_XML)


def main():
    if sys.argv[1:2] == ["--template"]:
        Path(sys.argv[2]).write_bytes(template())
        return
    (HERE / "build").mkdir(exist_ok=True)
    for name, make in SHORTCUTS.items():
        unsigned = HERE / "build" / f"{name}.unsigned.shortcut"
        unsigned.write_bytes(plistlib.dumps(make(name), fmt=plistlib.FMT_BINARY))
        print("Wrote", unsigned.relative_to(HERE))
        if "--sign" in sys.argv[1:]:
            signed = HERE / f"{name}.shortcut"
            subprocess.run(["shortcuts", "sign", "--mode", "anyone", "--input", unsigned, "--output", signed], check=True)
            print("Signed", signed.relative_to(HERE))


if __name__ == "__main__":
    main()
