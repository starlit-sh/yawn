"""Runs the finished shortcut files step by step in Python, against a pretend relay and Mac.

    python3 -m unittest -v test_shortcuts        (from this folder; no network, nothing is imported or run on the Mac)

Each step copies how Apple's own code behaves where that could be checked: numbers become text in the phone's
own digits, a missing key gives nothing, and reading a page that isn't JSON as a dictionary stops the shortcut.
What an If can't ask was measured with small test shortcuts and `shortcuts run` on a Mac, see NO_VALUE.
"""
import hashlib
import importlib.util
import json
import plistlib
import random
import re
import shutil
import subprocess
import unittest
from datetime import datetime, timezone
from pathlib import Path

HERE = Path(__file__).resolve().parent
PROTOCOL_JS = HERE.parent / "relay" / "src" / "protocol.js"
MAC_JS = HERE.parent / "relay" / "test" / "mac.js"
PROTOCOL_MD = HERE.parent / "docs" / "relay-protocol.md"
spec = importlib.util.spec_from_file_location("make_shortcuts", HERE / "make-shortcuts.py")
make = importlib.util.module_from_spec(spec)
spec.loader.exec_module(make)

K = bytes(range(32)).hex()
R = "ab" * 32
PAIRING = {"v": 1, "url": "https://relay.example", "key": K, "pass": R, "region": "weur", "lane": "main"}
VECTOR = "f94de39d212a14ab187a54c6024e4ce9b77298f277519ca025c53ba6564b220d"
NOW = datetime(2027, 1, 15, 8, 0, 0, 437000, tzinfo=timezone.utc)
AWAKE = {"awake": True, "battery": 82, "charging": True, "agents": ["claude", "codex"], "lastSleep": "agentsDone"}
ARABIC = "٠١٢٣٤٥٦٧٨٩"


def sha(s):
    return hashlib.sha256(s.encode()).hexdigest()


def proof(key, message):
    return sha(key + sha(key + message))


class Stopped(Exception):
    """Shortcuts shows its own error and gives up."""


# What Shortcuts says when an If asks for something it can't know. That happens in two cases, also through a variable:
#   "has any value" about the app that started the automation, when no app did
#   "is" or "is not" about a value straight from a dictionary. Inside a text, both are fine.
NO_VALUE = "Please choose a value for each parameter in this action"


class Phone:
    def __init__(self, workflow, server=None, pairing=PAIRING, digits="0123456789", given=None, opened=None, device="iPhone", system="27.0.1"):
        self.actions = workflow["WFWorkflowActions"]
        self.server, self.pairing, self.digits, self.given, self.opened = server, pairing, digits, given, opened
        self.made, self.vars, self.shown, self.sent, self.steps = {}, {}, [], [], 0
        self.random = random.Random(1)
        self.device, self.system, self.asked_device, self.pages = device, system, 0, []

    def as_text(self, value):
        if value is None:
            return ""
        if isinstance(value, bool):
            return "Yes" if value else "No"
        if isinstance(value, (int, float)):
            plain = str(int(value)) if float(value).is_integer() else str(value)
            return "".join(self.digits[int(c)] if c.isdigit() else {".": "٫" if self.digits == ARABIC else "."}[c] for c in plain)
        if isinstance(value, (dict, list)):
            return json.dumps(value)
        return str(value)

    def variable(self, v):
        kind = v["Type"]
        if kind == "ActionOutput":
            if v["OutputUUID"] not in self.made:
                raise AssertionError(f"{v['OutputName']} is used before it is made")
            return self.made[v["OutputUUID"]]
        return {"Variable": lambda: self.vars.get(v["VariableName"]), "ExtensionInput": lambda: self.given,
                "TriggerOutput": lambda: self.opened}[kind]()

    def value(self, field):
        """A field as the action receives it."""
        if not isinstance(field, dict) or "WFSerializationType" not in field:
            return field
        kind, inside = field["WFSerializationType"], field["Value"]
        if kind == "WFTextTokenAttachment":
            return self.variable(inside)
        if kind == "WFDictionaryFieldValue":
            result = {}
            for item in inside["WFDictionaryFieldValueItems"]:
                raw = self.value(item["WFValue"])
                result[self.value(item["WFKey"])] = {0: self.as_text, 3: lambda x: int(self.as_text(x))}[item["WFItemType"]](raw)
            return result
        slots = inside["attachmentsByRange"]
        if inside["string"] == make.SLOT and len(slots) == 1:
            return self.variable(next(iter(slots.values())))  # a lone variable keeps its type
        units, out, at = inside["string"].encode("utf-16-le"), "", 0
        for place, v in sorted(slots.items(), key=lambda x: int(re.match(r"\{(\d+), 1\}", x[0])[1])):
            start = int(re.match(r"\{(\d+)", place)[1])
            assert units[start * 2:start * 2 + 2].decode("utf-16-le") == make.SLOT, "a variable is in the wrong place"
            out += units[at * 2:start * 2].decode("utf-16-le") + self.as_text(self.variable(v))
            at = start + 1
        return out + units[at * 2:].decode("utf-16-le")

    def sources(self, v, seen=()):
        """Where a variable's value can come from, anywhere in the shortcut: the names of actions, or "TriggerOutput"."""
        if v["Type"] == "ActionOutput":
            return {a["WFWorkflowActionIdentifier"] for a in self.actions if a["WFWorkflowActionParameters"].get("UUID") == v["OutputUUID"]}
        if v["Type"] != "Variable":
            return {v["Type"]}
        name, found = v["VariableName"], set()
        for a in self.actions if name not in seen else []:
            p = a["WFWorkflowActionParameters"]
            if a["WFWorkflowActionIdentifier"].endswith(".setvariable") and p["WFVariableName"] == name:
                found |= self.sources(p["WFInput"]["Value"], (*seen, name))
        return found

    def cant_ask(self, p):
        """Whether this If can stop the shortcut."""
        sources = self.sources(p["WFInput"]["Variable"]["Value"])
        if p["WFCondition"] == 100:
            return "TriggerOutput" in sources
        return "is.workflow.actions.getvalueforkey" in sources

    @staticmethod
    def dictionary(value):
        if isinstance(value, dict):
            return value
        if value is None:
            return None
        try:
            found = json.loads(value)
        except (TypeError, ValueError):
            found = None
        if not isinstance(found, dict):
            raise Stopped("couldn't convert to Dictionary")
        return found

    def run(self):
        skip_to, i = None, 0
        while i < len(self.actions):
            self.steps += 1
            a = self.actions[i]
            name = a["WFWorkflowActionIdentifier"].removeprefix("is.workflow.actions.")
            p = a["WFWorkflowActionParameters"]
            if name == "exit":
                return self
            if name == "conditional":
                i = self.branch(i, p)
                continue
            result = getattr(self, "do_" + name.replace(".", "_"))({k: self.value(v) for k, v in p.items()})
            if "UUID" in p:
                self.made[p["UUID"]] = result
            i += 1
        return self

    def branch(self, i, p):
        """Returns the next action to run after an If, Otherwise or End If."""
        group = p["GroupingIdentifier"]
        parts = [j for j, a in enumerate(self.actions) if a["WFWorkflowActionParameters"].get("GroupingIdentifier") == group]
        if p["WFControlFlowMode"] == 1:
            return parts[-1]  # the first half has finished
        if p["WFControlFlowMode"] == 2:
            return i + 1
        value = self.value(p["WFInput"]["Variable"])
        if self.cant_ask(p) and (value is None or p["WFCondition"] != 100):
            raise Stopped(NO_VALUE)
        wanted = self.value(p.get("WFConditionalActionString"))
        true = {4: lambda: self.as_text(value) == self.as_text(wanted), 5: lambda: self.as_text(value) != self.as_text(wanted),
                100: lambda: value is not None}[p["WFCondition"]]()
        return i + 1 if true else parts[1] + (1 if len(parts) == 3 else 0)

    def do_comment(self, p): pass
    def do_gettext(self, p): return self.as_text(p["WFTextActionText"])
    def do_setvariable(self, p): self.vars[p["WFVariableName"]] = p["WFInput"]
    def do_dictionary(self, p): return p["WFItems"]
    def do_date(self, p): return NOW
    def do_number_random(self, p): return self.random.randint(p["WFRandomNumberMinimum"], p["WFRandomNumberMaximum"])
    def do_alert(self, p): self.shown.append(("alert", self.as_text(p["WFAlertActionTitle"]), p["WFAlertActionMessage"]))
    def do_showresult(self, p): self.shown.append(("result", p["Text"]))
    def do_notification(self, p): self.shown.append(("note", self.as_text(p["WFNotificationActionTitle"]), p["WFNotificationActionBody"]))

    def do_url(self, p): return p["WFURLActionURL"]
    def do_openurl(self, p): self.pages.append((p["WFInput"], len(self.shown)))

    def do_getdevicedetails(self, p):
        if p["WFDeviceDetail"] == "System Version":
            return self.system
        assert p["WFDeviceDetail"] == "Device Model"
        self.asked_device += 1
        return self.device

    def do_hash(self, p):
        assert p["WFHashType"] == "SHA256"
        return sha(p["WFInput"])

    def do_gettimebetweendates(self, p):
        assert p["WFTimeUntilUnit"] == "Seconds" and p["WFTimeUntilFromDate"] == "1970-01-01T00:00:00Z"
        return p["WFInput"].timestamp()

    def do_text_match(self, p):
        found = re.search(p["WFMatchTextPattern"], self.as_text(p["text"]))
        return found[0] if found else None

    def do_text_replace(self, p):
        return re.sub(p["WFReplaceTextFind"], p["WFReplaceTextReplace"].replace("$", "\\"), self.as_text(p["WFInput"]))

    def do_documentpicker_open(self, p):
        assert p["WFGetFilePath"] == "yawn-pairing.json" and p["WFFileErrorIfNotFound"] is False
        assert p["WFFile"]["fileLocation"]["WFFileLocationType"] == "Shortcuts"
        return self.pairing

    def do_getvalueforkey(self, p):
        table, key = self.dictionary(p["WFInput"]), self.as_text(p["WFDictionaryKey"])
        if not key:
            raise Stopped("No Key Provided")
        return None if table is None else table.get(key)

    def do_downloadurl(self, p):
        self.sent.append(p)
        self.steps_before_sending = self.steps - 1
        return self.server(p)


def by_hand(nonce):
    """What the Mac checks, see docs/relay-protocol.md."""
    return nonce[16:] == proof(K, "yawn1-by-hand\n" + nonce[:16])[:16]


class Relay:
    """Follows docs/relay-protocol.md, with a Mac behind it."""

    def __init__(self, body=AWAKE, error=None, page=None, change=lambda reply: reply, region="(weur)?", first=False, again=False):
        self.body, self.error, self.page, self.change, self.region = body, error, page, change, region
        self.again = again      # it already said this error last time
        self.first = first      # a new Wake Mac was made, and nobody pressed it by hand yet

    def __call__(self, p):
        assert re.fullmatch(r"https://relay\.example/send\?region=" + self.region, p["WFURL"])
        assert p["WFHTTPMethod"] == "POST" and p["WFHTTPBodyType"] == "JSON"
        # Without the last two, iOS tells the server its version and the user's languages.
        assert p["WFHTTPHeaders"] == {"Authorization": "Bearer " + R, "User-Agent": "Yawn", "Accept-Language": "*"}
        m = p["WFJSONValues"]
        assert set(m) == {"v", "type", "ts", "nonce", "lane", "proof"} and m["v"] == 1 and m["type"] == "wake"
        assert m["ts"] == int(NOW.timestamp()) and re.fullmatch("[0-9a-f]{32}", m["nonce"])
        assert m["proof"] == proof(K, f"yawn1\nwake\n{m['ts']}\n{m['nonce']}\n{m['lane']}")
        if self.page is not None:
            return self.page
        if self.error:
            return {"ok": False, "error": self.error, **({"again": True} if self.again else {})}
        told = self.body
        if self.first and by_hand(m["nonce"]):
            self.first, told = False, {**self.body, "first": True}
        body = json.dumps(told, sort_keys=True, separators=(",", ":"))
        reply = {"nonce": m["nonce"], "body": body, "proof": proof(K, f"yawn1-reply\n{m['nonce']}\n{body}")}
        return {"ok": True, "reply": self.change(reply), "t": {"received": 1, "forwarded": 2, "replied": 3}}


def press(server=None, name="Wake Mac", **phone):
    return Phone(make.SHORTCUTS[name](name), server or Relay(), **phone).run()


def own(pairing=PAIRING):
    """The Wake Mac that Yawn makes, with everything inside."""
    return make.wake_mac("Wake Mac", {k: pairing[k] for k in ("url", "key", "pass")})


class WakeTests(unittest.TestCase):
    press = staticmethod(press)

    def test_success_shows_one_short_status(self):
        self.assertEqual(self.press().shown, [("alert", "Your Mac is awake", "Battery 82%, plugged in. Claude Code and Codex are working.")])

    def test_every_status(self):
        for agents, words in [([], "No agents are working."), (["claude"], "Claude Code is working."), (["codex"], "Codex is working."),
                              (["opencode"], "OpenCode is working."), (["antigravity"], "Antigravity is working."),
                              (["antigravity", "opencode"], "Antigravity and OpenCode are working."), (["grok"], "Grok Build is working."),
                              (["antigravity", "grok"], "Antigravity and Grok Build are working."), (["grok", "opencode"], "Grok Build and OpenCode are working."),
                              (["antigravity", "grok", "opencode"], "Antigravity, Grok Build and OpenCode are working.")]:
            for reason in ["agentsDone", "batteryFloor", "heat", "turnedOff", "yawnFailed", "choseSleep", None]:
                body = {"awake": True, "battery": 7, "charging": False, "agents": agents}
                if reason:
                    body["lastSleep"] = reason
                (_, title, shown), = self.press(Relay(body)).shown
                self.assertEqual(title, "Your Mac is awake")
                self.assertEqual(shown, f"Battery 7%. {words}{make.STATUS.get(f'slept={reason}', '')}")

    def test_an_agent_without_words_is_not_shown(self):
        """A later Yawn may know more agents than this Wake Mac. None of the sentences would be true then."""
        for agents in (["another"], ["opencode", "another"]):
            self.assertEqual(self.press(Relay({**AWAKE, "agents": agents})).shown, [("alert", "Your Mac is awake", "Battery 82%, plugged in. ")])

    def test_an_unknown_reason_is_not_shown(self):
        self.assertEqual(self.press(Relay({**AWAKE, "lastSleep": "somethingNew"})).shown,
                         [("alert", "Your Mac is awake", "Battery 82%, plugged in. Claude Code and Codex are working.")])

    def test_not_staying_awake_says_what_to_do(self):
        self.assertEqual(self.press(Relay({**AWAKE, "awake": False, "battery": 8, "charging": False})).shown,
                         [("alert", "Your Mac is going back to sleep", "Battery 8%. " + make.CANT_STAY)])

    def test_little_happens_before_the_request(self):
        for phone, most in ((press(), 30), (press(opened="Claude"), 34), (own_press(), 37), (own_press(opened="Claude"), 26)):
            self.assertLessEqual(phone.steps_before_sending, most)

    def test_arabic_digits_still_give_a_valid_proof(self):
        phone = self.press(digits=ARABIC)  # the pretend relay checks the proof and the time
        self.assertEqual(phone.shown[0][1], "Your Mac is awake")

    def test_every_kind_of_digit_gives_the_right_time(self):
        for zero in (0x660, 0x6F0, 0x966, 0x9E6, 0xA66, 0xAE6, 0xB66, 0xBE6, 0xC66, 0xCE6, 0xD66, 0xE50, 0xED0, 0xF20, 0x1040,
                     0x17E0, 0x1C50, 0xABF0):
            phone = self.press(digits="".join(chr(zero + n) for n in range(10)))
            self.assertEqual(phone.shown[0][1], "Your Mac is awake", chr(zero))

    def test_secrets_never_in_the_address_and_key_never_sent(self):
        sent = self.press().sent[0]
        self.assertNotIn(R, sent["WFURL"])
        self.assertNotIn(K, repr(sent))

    def test_every_error_is_a_plain_sentence(self):
        for code, words in make.ERRORS.items():
            self.assertEqual(self.press(Relay(error=code)).shown, [("alert", "Couldn't wake your Mac", words)])

    def test_a_mac_that_restarted_is_one_of_the_reasons(self):
        """Yawn only opens once somebody logs in."""
        for error, says in (("mac_not_connected", True), ("mac_timeout", False)):
            self.assertEqual("After a restart, log in first." in self.press(Relay(error=error)).shown[0][2], says)

    def test_a_vpn_or_cable_is_named_whatever_the_server_says(self):
        """Both keep a sleeping Mac out of reach, and the server can't tell which trouble it is."""
        self.assertIn("on Wi-Fi without a VPN or network cable", self.press(Relay(error="mac_not_connected")).shown[0][2])
        self.assertIn("a VPN or a network cable", self.press(Relay(error="mac_timeout")).shown[0][2])

    def test_whoever_answers_ios_too_late_is_told_to_press_again(self):
        """iOS asks whether Wake Mac may connect after the time was read. The clock is fine then."""
        shown = self.press(Relay(error="stale")).shown[0][2]
        self.assertTrue(shown.startswith("That took too long. Press Wake Mac again."))
        self.assertIn("Set Automatically", shown)

    def test_every_region_of_the_server_works(self):
        for region in ["", *make.REGIONS]:
            seen = []
            self.press(lambda p: seen.append(p["WFURL"]) or {"ok": False, "error": "stale"}, pairing={**PAIRING, "region": region})
            self.assertEqual(seen, ["https://relay.example/send?region=" + region])
        if PROTOCOL_JS.exists():
            line = re.search(r"REGIONS = (\[.*?\])", PROTOCOL_JS.read_text())[1]
            self.assertEqual(json.loads(line), make.REGIONS)

    def test_server_not_answering(self):
        for server in (Relay(error="unavailable"), Relay(page="<!DOCTYPE html><html>error code: 1101</html>"), Relay(page=""),
                       Relay(page="error code: 1015"), Relay(page='{"broken')):
            self.assertEqual(self.press(server).shown[0][2], make.NO_SERVER)

    def test_forged_replies_are_refused(self):
        changes = [lambda r: {**r, "body": r["body"].replace("82", "99")}, lambda r: {**r, "proof": "0" * 64},
                   lambda r: {**r, "proof": proof(R, f"yawn1-reply\n{r['nonce']}\n{r['body']}")},
                   lambda r: {**r, "proof": proof(K, f"yawn1-reply\n{'0' * 32}\n{r['body']}")},  # an old reply
                   lambda r: {"nonce": r["nonce"]}]
        for change in changes:
            self.assertEqual(self.press(Relay(change=change)).shown[0][2], make.BAD_REPLY)

    def test_missing_or_bad_pairing_sends_nothing(self):
        bad = [None, {}, {**PAIRING, "url": "http://relay.example"}, {**PAIRING, "url": "https://relay.example/x?y="},
               {**PAIRING, "key": K[:-1]}, {**PAIRING, "pass": R.upper()}, {**PAIRING, "region": "moon"}, {**PAIRING, "region": "apac-"}, {**PAIRING, "lane": "A b"}]
        for pairing in bad:
            phone = self.press(pairing=pairing)
            self.assertEqual((phone.sent, phone.shown[0][2]), ([], make.NOT_PAIRED))

    def test_nonces_differ(self):
        workflow, seen = own(), set()
        for seed in range(50):
            phone = Phone(workflow, Relay())
            phone.random.seed(seed)
            seen.add(phone.run().sent[0]["WFJSONValues"]["nonce"])
        self.assertEqual(len(seen), 50)


def is_marked(phone):
    return by_hand(phone.sent[0]["WFJSONValues"]["nonce"])


class AutomationTests(unittest.TestCase):
    """The same shortcut, started by opening Claude or ChatGPT, or by a home-made automation that passes some text."""
    press = staticmethod(press)

    def quiet_runs(self, server=None):
        return [self.press(server, opened="Claude"), self.press(server, opened="ChatGPT"), self.press(server, given="opened")]

    def test_opened_wakes_quietly(self):
        for phone in self.quiet_runs():
            self.assertEqual((len(phone.sent), phone.shown), (1, []))

    def test_a_mac_that_cannot_stay_awake_is_one_notification(self):
        """The Mac remembers that it said so. Whoever presses the button always hears it."""
        low = {**AWAKE, "awake": False, "battery": 8, "charging": False}
        words = ("Your Mac is going back to sleep", "Battery 8%. " + make.CANT_STAY)
        for run in (self.press, lambda server, **start: own_press(server, **start)):
            for start in ({"opened": "Claude"}, {"opened": "ChatGPT"}, {"given": "opened"}):
                self.assertEqual(run(Relay(low), **start).shown, [("note", *words)])
                self.assertEqual(run(Relay({**low, "again": True}), **start).shown, [])
            for body in (low, {**low, "again": True}):
                self.assertEqual(run(Relay(body)).shown, [("alert", *words)])

    def test_ios_asks_only_once_whether_it_may_show_notifications(self):
        """It asks before the first notification of each action, and remembers the answer for that action only."""
        for workflow in (make.SHORTCUTS["Wake Mac"]("Wake Mac"), own()):
            kinds = [a["WFWorkflowActionIdentifier"] for a in workflow["WFWorkflowActions"]]
            self.assertEqual(kinds.count("is.workflow.actions.notification"), 1)

    def test_quiet_failure_is_one_notification(self):
        for code, words in make.ERRORS.items():
            if code != "rate_limited":
                for phone in self.quiet_runs(Relay(error=code)):
                    self.assertEqual(phone.shown, [("note", "Couldn't wake your Mac", words)])
        self.assertEqual(press(opened="Claude", pairing=None).shown, [("note", "Couldn't wake your Mac", make.NOT_PAIRED)])

    def test_the_same_trouble_again_is_not_said_again(self):
        """Neither the shortcut nor a Mac that is off can remember that. The server does."""
        for error in ("mac_not_connected", "mac_timeout"):
            for phone in self.quiet_runs(Relay(error=error, again=True)):
                self.assertEqual((len(phone.sent), phone.shown), (1, []))
            self.assertEqual(self.press(Relay(error=error, again=True)).shown, [("alert", "Couldn't wake your Mac", make.ERRORS[error])])

    def test_opening_the_app_often_stays_quiet(self):
        for phone in self.quiet_runs(Relay(error="rate_limited")):
            self.assertEqual(phone.shown, [])

    def test_it_does_nothing_on_a_mac(self):
        for mac in ("Mac", "MacBook Air", "MacBook Pro", "iMac", "Mac mini", "Mac15,1"):
            for start in ({"opened": "Claude"}, {"opened": "ChatGPT"}, {"given": "opened"}):
                for server in (Relay(), Relay(error="mac_timeout")):
                    phone = self.press(server, device=mac, **start)
                    self.assertEqual((phone.sent, phone.shown, phone.pages, phone.asked_device), ([], [], [], 1))
        for device in ("iPhone", "iPad", "iPhone18,1", None):      # if it's unclear, waking is right
            self.assertEqual(len(self.press(opened="Claude", device=device).sent), 1)


def own_press(server=None, pairing=PAIRING, **phone):
    return Phone(own(pairing), server or Relay(region=""), pairing=None, **phone).run()     # there is no file


def first_press(body=AWAKE, **phone):
    return own_press(Relay(body, first=True), **phone)


class OwnWakeTests(WakeTests):
    """Everything that is true for the shared one is true for the one that Yawn makes."""
    press = staticmethod(own_press)
    PAGE = "shortcuts://automations"
    OLDER = ("26.4", "26", "20.0", "18.7.1", "17.0", "9.3.5")
    NEWER = ("27.0.1", "27", "28.0", "30.1", "100.1", "260.1", "", None, "unknown", "iOS 26.4", "٢٧٫٠")     # also whatever is unclear
    test_missing_or_bad_pairing_sends_nothing = test_every_region_of_the_server_works = None

    def test_it_never_looks_for_a_file(self):
        self.assertNotIn("documentpicker", repr(own()))
        self.assertNotIn("yawn-pairing", repr(own()))

    def test_only_the_first_press_opens_the_automations(self):
        for body in (AWAKE, {"awake": True}, {**AWAKE, "lastSleep": "heat"}):
            mac = Relay(body, first=True)
            phone = own_press(mac)
            self.assertEqual((len(phone.sent), phone.shown, phone.pages), (1, [], [(self.PAGE, 0)]))
            for _ in range(2):
                phone = own_press(mac)
                self.assertEqual((phone.pages, phone.shown), ([], own_press(Relay(body)).shown))
                self.assertEqual(phone.shown[0][1], "Your Mac is awake")

    def test_only_a_clearly_older_ios_skips_the_switch(self):
        """What the iPhone does and what it tells the Mac always fit together."""
        for system in (*self.NEWER, *self.OLDER):
            is_new, phone = system in self.NEWER, first_press(system=system)
            self.assertEqual((phone.pages, is_marked(phone)), ([(self.PAGE, 0)] if is_new else [], is_new), system)
            self.assertEqual(len(phone.shown), 0 if is_new else 1, system)

    def test_before_ios_27_there_is_a_pop_up_and_no_list(self):
        """There, the list would be empty. Without a mark, setup on the Mac doesn't ask for the switch either."""
        for system in self.OLDER:
            mac = Relay(first=True)
            phone = own_press(mac, system=system)
            self.assertEqual((phone.shown, phone.pages, mac.first), (self.press().shown, [], True))
            self.assertRegex(phone.sent[0]["WFJSONValues"]["nonce"], "^[0-9a-f]{32}$")
            self.assertEqual(own_press(mac, system=system, opened="Claude").shown, [])
            phone = own_press(Relay(error="mac_timeout"), system=system)
            self.assertEqual((phone.shown[0][1], phone.pages), ("Couldn't wake your Mac", []))

    def test_the_first_press_still_says_that_the_mac_cannot_stay_awake(self):
        phone = first_press({**AWAKE, "awake": False, "battery": 8, "charging": False})
        self.assertEqual(phone.shown, [("alert", "Your Mac is going back to sleep", "Battery 8%. " + make.CANT_STAY)])
        self.assertEqual(phone.pages, [(self.PAGE, 1)])       # after OK, because the press arrived

    def test_a_press_that_never_arrived_is_not_the_first(self):
        for error in ("mac_not_connected", "mac_timeout"):
            mac = Relay(error=error, first=True)
            phone = own_press(mac)
            self.assertEqual((phone.shown, phone.pages), ([("alert", "Couldn't wake your Mac", make.ERRORS[error])], []))
            mac.error = None
            self.assertEqual(own_press(mac).pages, [(self.PAGE, 0)])

    def test_a_forged_answer_opens_nothing(self):
        phone = own_press(Relay({**AWAKE, "first": True}, change=lambda r: {**r, "proof": "0" * 64}))
        self.assertEqual((phone.shown, phone.pages), ([("alert", "Couldn't wake your Mac", make.BAD_REPLY)], []))

    def test_an_answer_with_the_key_shows_no_words_of_its_own(self):
        """Somebody with a copy of Wake Mac can answer in the Mac's place."""
        for words, battery in (('Call 555 0100. "awake":false', ""), ('Call "awake":false\nme', ""),
                               ('Call "awake":false\n"battery":5550100 me', "555")):
            def answer(reply):
                return {**reply, "body": words, "proof": proof(K, f"yawn1-reply\n{reply['nonce']}\n{words}")}
            self.assertEqual(self.press(Relay(change=answer), opened="Claude").shown,
                             [("note", "Your Mac is going back to sleep", f"Battery {battery}%. " + make.CANT_STAY)])

    def test_the_automation_never_uses_up_the_first_press(self):
        for start in ({"opened": "Claude"}, {"opened": "ChatGPT"}, {"given": "opened"}):
            for awake in (True, False):
                mac = Relay({**AWAKE, "awake": awake}, first=True)
                phone = own_press(mac, **start)
                self.assertEqual((len(phone.sent), len(phone.shown), phone.pages, mac.first), (1, 0 if awake else 1, [], True))
                self.assertEqual(len(own_press(mac).pages), 1)

    def test_only_a_press_by_hand_is_marked(self):
        for digits in ("0123456789", ARABIC):
            self.assertTrue(is_marked(own_press(digits=digits)))
        self.assertTrue(is_marked(own_press(Relay(error="mac_timeout"))))
        for start in ({"opened": "Claude"}, {"opened": "ChatGPT"}, {"given": "opened"}):
            self.assertFalse(is_marked(own_press(**start)))
        self.assertFalse(is_marked(press()))       # the one for the code
        self.assertEqual(press(Relay(first=True)).pages, [])

    def test_the_nonce_is_always_complete_and_new(self):
        """Whichever way the shortcut went. The pretend iPhone gives a variable without a value as empty text."""
        for start in ({}, {"system": "26.4"}, {"opened": "Claude"}, {"given": "opened"}):
            seen = set()
            for seed in range(20):
                phone = Phone(own(), Relay(region=""), pairing=None, **start)
                phone.random.seed(seed)
                nonce = phone.run().sent[0]["WFJSONValues"]["nonce"]
                self.assertRegex(nonce, "^[0-9a-f]{32}$")
                seen |= {nonce, nonce[:16]}
            self.assertEqual(len(seen), 40)

    def test_only_the_mac_can_tell_who_ran_it(self):
        """Somebody who tries the time and every number that the shortcut can choose from doesn't get this nonce without the key."""
        for start in ({}, {"opened": "Claude"}):
            nonce = own_press(**start).sent[0]["WFJSONValues"]["nonce"]
            tried = f"{int(NOW.timestamp())}-{random.Random(1).randint(0, 999999999)}"
            self.assertNotEqual(nonce[:16], sha(tried)[:16])
            self.assertEqual(nonce[:16], sha(K + tried)[:16])

    def test_a_press_on_a_mac_says_where_to_press(self):
        for system in ("27.0", "26.1", "15.7"):
            for mac in ("Mac", "MacBook Pro", "iMac"):
                server = Relay(first=True)
                phone = own_press(server, device=mac, system=system)
                self.assertEqual((phone.sent, phone.shown, phone.pages, server.first), ([], [("alert", "Wake Mac", make.ON_A_MAC)], [], True))


class OwnAutomationTests(AutomationTests):
    press = staticmethod(own_press)


EVERY = {**make.SHORTCUTS, "own": lambda name: own()}


class IfTests(unittest.TestCase):
    """The pretend iPhone must stop where a real one does, or mistakes like these go unnoticed."""

    def run_if(self, build, test, *value, **phone):
        s = make.Shortcut("test")
        with s.when(build(s), test, *value) as block:
            s.add("showresult", Text="yes")
            block.otherwise()
            s.add("showresult", Text="no")
        return Phone(s.workflow(), **phone).run().shown[0][1]

    def stops(self, *arguments, **phone):
        with self.assertRaisesRegex(Stopped, NO_VALUE):
            self.run_if(*arguments, **phone)

    @staticmethod
    def kept(*values):
        """A variable that gets each of these values, one after the other."""
        def build(s):
            for value in values:
                s.set("Kept", value(s))
            return make.named("Kept")
        return build

    def test_asking_for_the_app_when_none_was_opened(self):
        app = lambda s: make.OPENED_APP
        for build in (app, self.kept(app)):
            self.stops(build, "has value")
            self.assertEqual(self.run_if(build, "has value", opened="Claude"), "yes")
        self.assertEqual(self.run_if(lambda s: s.write("Text", "By:", make.OPENED_APP), "is", "By:"), "yes")

    def test_comparing_a_value_from_a_dictionary(self):
        found = lambda s: s.lookup("Found", s.dictionary("Table", {"a": "1"}), "a")
        plain = lambda s: s.write("Plain", "1")
        def copied(s):
            s.set("First", found(s))
            return make.named("First")
        for build in (found, self.kept(found), self.kept(found, plain), self.kept(plain, found), self.kept(copied)):
            for test in ("is", "is not"):
                self.stops(build, test, "1")
            self.assertEqual(self.run_if(build, "has value"), "yes")
        self.assertEqual(self.run_if(lambda s: s.write("Text", found(s)), "is", "1"), "yes")

    def test_no_shortcut_asks_either(self):
        for name, build in EVERY.items():     # also the parts that no other test reaches
            phone = Phone(build(name))
            ifs = [a["WFWorkflowActionParameters"] for a in phone.actions if a["WFWorkflowActionIdentifier"].endswith(".conditional")]
            wrong = [self.describe(p) for p in ifs if p["WFControlFlowMode"] == 0 and phone.cant_ask(p)]
            self.assertEqual(wrong, [], name)

    @staticmethod
    def describe(p):
        v = p["WFInput"]["Variable"]["Value"]
        return v.get("VariableName") or v.get("OutputName") or v["Type"]


class FileTests(unittest.TestCase):
    def test_phone_check(self):
        for digits in ("0123456789", ARABIC):
            (_, shown), = press(name="Yawn Phone Check", digits=digits).shown
            self.assertRegex(shown, "^Proof: right\nTime: right\nRandom code: right\nFile from your Mac: found$")

    def test_the_mark_is_the_one_in_the_protocol(self):
        self.assertEqual(proof(K, "yawn1-by-hand\n0011223344556677")[:16], "19f78713f088aa88")
        if PROTOCOL_MD.exists():
            self.assertIn("001122334455667719f78713f088aa88", PROTOCOL_MD.read_text())

    def test_proof_actions_give_the_test_vector(self):
        s = make.Shortcut("test")
        out = s.proof("p", s.write("k", K), "yawn1\nwake\n", s.write("t", "1800000000"), "\n",
                      s.write("n", "00112233445566778899aabbccddeeff"), "\n", s.write("l", "main"))
        phone = Phone(s.workflow()).run()
        self.assertEqual(phone.made[out["OutputUUID"]], VECTOR)

    def test_blocks_ids_and_trigger(self):
        for name, build in EVERY.items():
            workflow = plistlib.loads(plistlib.dumps(build(name), fmt=plistlib.FMT_BINARY))
            self.assertEqual(workflow, build(name))
            open_blocks, ids = [], []
            for a in workflow["WFWorkflowActions"]:
                p = a["WFWorkflowActionParameters"]
                ids += [p["UUID"]] if "UUID" in p else []
                if a["WFWorkflowActionIdentifier"].endswith(".conditional"):
                    mode, group = p["WFControlFlowMode"], p["GroupingIdentifier"]
                    if mode == 0:
                        open_blocks.append(group)
                    self.assertEqual(open_blocks[-1], group)
                    if mode == 2:
                        open_blocks.pop()
            self.assertEqual((open_blocks, len(ids)), ([], len(set(ids))))
            self.assertEqual("WFWorkflowTriggers" in workflow, name != "Yawn Phone Check")
            self.assertEqual("relay.example" in repr(workflow), name == "own")

    def test_there_is_one_button_and_it_starts_when_the_apps_open(self):
        self.assertEqual(list(make.SHORTCUTS), ["Wake Mac", "Yawn Phone Check"])
        for workflow in (make.wake_mac("Wake Mac"), own()):
            trigger, = workflow["WFWorkflowTriggers"]
            settings = trigger["WFTriggerSerializedParameters"]
            self.assertEqual(settings["WFAppState"], "opened")  # closing an app must never wake the Mac
            apps = [(a["Name"], a["BundleIdentifier"], a["TeamIdentifier"]) for a in settings["WFSelectedApps"]]
            self.assertEqual(apps, make.APPS)
            self.assertEqual([bundle for _, bundle, _ in apps], [
                "com.anthropic.claude", "com.openai.chat", "com.t3tools.t3code", "com.stably.orca.mobile",
                "ai.opencode.mobilecode", "com.google.Antigravity", "co.anysphere.cursor"])

    def test_the_picture_in_setup_says_how_many_apps(self):
        scene = (HERE.parent / "Sources/YawnUI/SetupScene.swift").read_text()
        self.assertEqual(re.findall(r'"When any of (\d+)"', scene), [str(len(make.APPS))])

    def test_no_other_app_takes_the_place_of_a_missing_one(self):
        """Shortcuts replaces a missing app by one of the same team if at most 5 letters of the name differ. Without a
        team it takes any app."""
        def differ(a, b):
            row = list(range(len(b) + 1))
            for i, x in enumerate(a, 1):
                last, row = row, [i]
                for j, y in enumerate(b, 1):
                    row.append(min(last[j] + 1, row[-1] + 1, last[j - 1] + (x != y)))
            return row[-1]
        self.assertEqual((differ("Grok Build", "Grok Bot"), differ("T3 Code", "T3 Chat")), (4, 3))
        near = {"ARK85ZXQ4Z": ["T3 Chat"], "N66CZ3Y3BX": ["Grok", "Grok Bot", "X"],
                "EQHXZ8M8AV": ["Google", "Google Chat", "Google Chrome", "Google Gemini", "Google One", "Gemini", "Chrome"],
                "2DC432GLL2": ["ChatGPT Atlas", "Codex", "Sora"]}
        for name, _, team in make.APPS:
            self.assertRegex(team, "^[A-Z0-9]{10}$")
            for other in near.get(team, []) + [n for n, _, t in make.APPS if t == team and n != name]:
                self.assertGreater(differ(name, other), 5, f"{name} and {other}")

    def test_the_template_only_needs_other_words(self):
        """The app replaces text and knows nothing about shortcuts."""
        template = make.template().decode()
        self.assertEqual({k: len(make.PLACES[k]) for k in ("key", "pass")}, {"key": 64, "pass": 64})
        for url in ("https://a.example", "https://relay.example", "https://a-very-long-name.for-a-server.of-ones-own.example:8443"):
            text = template
            for place, real in [(make.PLACES["url"], url), (make.PLACES["key"], K), (make.PLACES["pass"], R)]:
                self.assertEqual(text.count(place), {K: 7}.get(real, 1), place)
                text = text.replace(place, real)
            self.assertNotIn("yawn-", text)
            made = plistlib.loads(text.encode())
            self.assertEqual(made, make.wake_mac("Wake Mac", {"url": url, "key": K, "pass": R}))
            seen = []
            Phone(made, lambda p: seen.append(p["WFURL"]) or {"ok": False, "error": "stale"}, pairing=None).run()
            self.assertEqual(seen, [url + "/send?region="])

    @unittest.skipUnless(shutil.which("node") and PROTOCOL_JS.exists(), "needs node and relay/src/protocol.js")
    def test_the_real_relay_code_accepts_it(self):
        message = press().sent[0]["WFJSONValues"]
        code = f"""const p = await import({json.dumps(PROTOCOL_JS.as_uri())}), mac = await import({json.dumps(MAC_JS.as_uri())});
            const m = p.parseRequest({json.dumps(json.dumps(message))}), now = {NOW.timestamp() * 1000};
            const state = {{ newest: 0, seen: new Map() }}, key = {json.dumps(K)};
            console.log(await mac.macAccepts(m, key, state, now, now), await mac.macAccepts(m, key, state, now, now));"""
        out = subprocess.run(["node", "--input-type=module", "-e", code], capture_output=True, text=True, check=True).stdout
        self.assertEqual(out.split(), ["true", "false"])  # accepted once, refused the second time


if __name__ == "__main__":
    unittest.main()
