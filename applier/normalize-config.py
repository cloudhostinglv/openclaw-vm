#!/usr/bin/env python3
"""normalize-config.py: bring data/openclaw.json to the shape this release expects.

Runs on the HOST with the standard library only (python3 -I):
  * firstboot.sh, after the seed config is copied;
  * applier/apply.sh, after every panel save, before the gateway restart;
  * applier/update.sh, before the gateway is recreated on a new image.

Why: the panel (ai-panel) rewrites the whole file from its own state on every save
and, up to ai-panel fb7395b, writes the OpenClaw 2026.6 shape. This script adds or
fixes only the keys listed below and leaves everything else as it is. Running it
twice changes nothing the second time. When the panel writes these keys itself the
script becomes a no-op.

  forced on every run
    - "$comment" keys removed (OpenClaw rejects unknown keys)
    - channels.discord.botToken renamed to channels.discord.token (the only key OpenClaw
      accepts for the Discord bot token)
    - tools.loopDetection: only "enabled" kept (other keys are invalid since 2026.10)
    - tools.toolsBySender: bare-array values -> {"deny": [...]}; untyped keys -> "id:<key>";
      "*" deny list includes WILDCARD_DENY; every channel allowFrom id gets
      "channel:<channel>:<id>": {} (no sender restriction), stale empty channel: keys
      for ids no longer in allowFrom are dropped
    - commands.ownerAllowFrom = every allowFrom id as "<channel>:<id>"
    - browser: base VM -> tool denied, browser.enabled false;
               browser VM -> tools.alsoAllow ["browser"], enabled/headless/noSandbox true
    - browser.extensionRelay.allowLegacyAuth false
    - agents.defaults.modelPolicy.allow contains every agents.defaults.models key
  set only when missing (the client may change them with his agent until the next panel save)
    - update.checkOnStart false (the image is updated by the panel, not from inside)
    - telemetry.enabled false
    - plugins.entries.memory-core.config.dreaming.enabled false (nightly agent run on the
      client's API key)
    - tools.elevated.enabled false, agents.defaults.sandbox.workspaceAccess "none"

Usage: normalize-config.py <openclaw.json> [--variant base|browser] [--check]
Exit codes: 0 ok, 1 usage / read / JSON error (file untouched), 2 --check found changes.
Prints changed key paths only, never values (the file may hold inline secrets).
"""

import json
import os
import sys
import tempfile

WILDCARD_DENY = [
    "group:runtime",      # exec, process, code_execution, secrets
    "write", "edit", "apply_patch",
    "group:automation",   # automations/cron, gateway, plugins, openclaw
    "group:nodes",
    "browser",
]
RUNTIME_MEMBERS = ("exec", "bash", "process", "code_execution", "secrets")
SENDER_PREFIXES =("channel:", "id:", "e164:", "username:", "name:")
ID_PREFIXES = {"telegram": ("telegram:", "tg:"), "discord": ("discord:", "user:")}


class Normalizer:
    def __init__(self, cfg, variant):
        self.cfg = cfg
        self.variant = variant
        self.changes = []

    def note(self, path):
        if path not in self.changes:
            self.changes.append(path)

    def obj(self, parent, key, path):
        """parent[key] as a dict, created (or replaced if not a dict) when needed."""
        val = parent.get(key)
        if not isinstance(val, dict):
            parent[key] = {}
            self.note(path)
        return parent[key]

    def default(self, parent, key, value, path):
        if key not in parent:
            parent[key] = value
            self.note(path)

    def force(self, parent, key, value, path):
        if parent.get(key) != value:
            parent[key] = value
            self.note(path)

    def strip_comments(self, node, path=""):
        if isinstance(node, dict):
            if "$comment" in node:
                del node["$comment"]
                self.note((path + ".$comment").lstrip("."))
            for k, v in node.items():
                self.strip_comments(v, path + "." + k)
        elif isinstance(node, list):
            for v in node:
                self.strip_comments(v, path)

    def owners(self):
        """[(channel, id)] for every enabled channel's allowFrom entry."""
        out = []
        channels = self.cfg.get("channels")
        if not isinstance(channels, dict):
            return out
        for ch, conf in channels.items():
            if not isinstance(conf, dict) or conf.get("enabled") is False:
                continue
            allow = conf.get("allowFrom")
            if not isinstance(allow, list):
                continue
            for raw in allow:
                if not isinstance(raw, (str, int)) or isinstance(raw, bool):
                    continue
                sid = str(raw).strip()
                for p in ID_PREFIXES.get(ch, ()):
                    if sid.lower().startswith(p):
                        sid = sid[len(p):]
                        break
                if not sid or sid == "*" or "${" in sid or any(c.isspace() for c in sid):
                    continue
                if (ch, sid) not in out:
                    out.append((ch, sid))
        return out

    def run(self):
        cfg = self.cfg
        self.strip_comments(cfg)

        self.default(self.obj(cfg, "update", "update"), "checkOnStart", False, "update.checkOnStart")
        self.default(self.obj(cfg, "telemetry", "telemetry"), "enabled", False, "telemetry.enabled")

        # ai-panel writes channels.discord.botToken, but OpenClaw (2026.6.1 and 2026.12.10)
        # only knows channels.discord.token, and one unknown key makes the whole file
        # invalid: the gateway would not start once the client connects Discord.
        channels = cfg.get("channels")
        discord = channels.get("discord") if isinstance(channels, dict) else None
        if isinstance(discord, dict) and "botToken" in discord:
            token = discord.pop("botToken")
            if "token" not in discord:
                discord["token"] = token
            self.note("channels.discord.botToken")

        tools = self.obj(cfg, "tools", "tools")

        loop = tools.get("loopDetection")
        if isinstance(loop, dict):
            extra = [k for k in loop if k != "enabled"]
            for k in extra:
                del loop[k]
                self.note("tools.loopDetection." + k)

        tbs = self.obj(tools, "toolsBySender", "tools.toolsBySender")
        for key in list(tbs.keys()):
            val = tbs[key]
            new_key = key
            if key != "*" and not key.startswith(SENDER_PREFIXES):
                new_key = "id:" + key
            if isinstance(val, list):
                val = {"deny": val}
                self.note("tools.toolsBySender." + key)
            elif not isinstance(val, dict):
                val = {}
                self.note("tools.toolsBySender." + key)
            if new_key != key:
                del tbs[key]
                if new_key not in tbs:
                    tbs[new_key] = val
                self.note("tools.toolsBySender." + key)
            else:
                tbs[key] = val

        star = tbs.get("*")
        if not isinstance(star, dict):
            star = {}
            tbs["*"] = star
            self.note("tools.toolsBySender.*")
        deny = star.get("deny")
        if not isinstance(deny, list):
            deny = []
        # group:runtime is always added below, so its members listed one by one (the
        # panel writes exec, process, code_execution) are redundant.
        deny = [t for t in deny if t not in RUNTIME_MEMBERS]
        merged = list(deny) + [t for t in WILDCARD_DENY if t not in deny]
        self.force(star, "deny", merged, "tools.toolsBySender.*.deny")

        owners = self.owners()
        owner_keys = ["channel:%s:%s" % (ch, sid) for ch, sid in owners]
        for k in list(tbs.keys()):
            if k.startswith("channel:") and tbs[k] == {} and k not in owner_keys:
                del tbs[k]
                self.note("tools.toolsBySender." + k)
        for k in owner_keys:
            if k not in tbs:
                tbs[k] = {}
                self.note("tools.toolsBySender." + k)
        # wildcard last, so the file reads in matching order
        if list(tbs.keys())[-1] != "*":
            tbs["*"] = tbs.pop("*")

        if owners:
            commands = self.obj(cfg, "commands", "commands")
            self.force(commands, "ownerAllowFrom", ["%s:%s" % o for o in owners], "commands.ownerAllowFrom")

        self.default(self.obj(tools, "elevated", "tools.elevated"), "enabled", False, "tools.elevated.enabled")

        browser = self.obj(cfg, "browser", "browser")
        tdeny = tools.get("deny") if isinstance(tools.get("deny"), list) else []
        also = tools.get("alsoAllow") if isinstance(tools.get("alsoAllow"), list) else []
        if self.variant == "browser":
            self.force(tools, "deny", [t for t in tdeny if t != "browser"], "tools.deny")
            if "browser" not in also:
                self.force(tools, "alsoAllow", also + ["browser"], "tools.alsoAllow")
            self.force(browser, "enabled", True, "browser.enabled")
            self.force(browser, "headless", True, "browser.headless")
            # Chromium's own sandbox needs user namespaces, which cap_drop ALL removes.
            self.force(browser, "noSandbox", True, "browser.noSandbox")
        else:
            if "browser" not in tdeny:
                self.force(tools, "deny", tdeny + ["browser"], "tools.deny")
            if "browser" in also:
                rest = [t for t in also if t != "browser"]
                if rest:
                    self.force(tools, "alsoAllow", rest, "tools.alsoAllow")
                else:
                    del tools["alsoAllow"]
                    self.note("tools.alsoAllow")
            self.force(browser, "enabled", False, "browser.enabled")
        relay = self.obj(browser, "extensionRelay", "browser.extensionRelay")
        self.force(relay, "allowLegacyAuth", False, "browser.extensionRelay.allowLegacyAuth")

        plugins = self.obj(cfg, "plugins", "plugins")
        entries = self.obj(plugins, "entries", "plugins.entries")
        mem = self.obj(entries, "memory-core", "plugins.entries.memory-core")
        mcfg = self.obj(mem, "config", "plugins.entries.memory-core.config")
        dreaming = self.obj(mcfg, "dreaming", "plugins.entries.memory-core.config.dreaming")
        self.default(dreaming, "enabled", False, "plugins.entries.memory-core.config.dreaming.enabled")

        agents = self.obj(cfg, "agents", "agents")
        defaults = self.obj(agents, "defaults", "agents.defaults")
        models = defaults.get("models")
        if isinstance(models, dict) and models:
            policy = self.obj(defaults, "modelPolicy", "agents.defaults.modelPolicy")
            allow = policy.get("allow") if isinstance(policy.get("allow"), list) else []
            missing = [m for m in models if m not in allow]
            if missing or not isinstance(policy.get("allow"), list):
                self.force(policy, "allow", allow + missing, "agents.defaults.modelPolicy.allow")
        sandbox = self.obj(defaults, "sandbox", "agents.defaults.sandbox")
        self.default(sandbox, "mode", "off", "agents.defaults.sandbox.mode")
        self.default(sandbox, "workspaceAccess", "none", "agents.defaults.sandbox.workspaceAccess")
        return self.changes


def write_atomic(path, text):
    st = os.stat(path)
    d = os.path.dirname(os.path.abspath(path))
    fd, tmp = tempfile.mkstemp(prefix=".openclaw.json.", dir=d)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(text)
        os.chmod(tmp, 0o600)
        try:
            os.chown(tmp, st.st_uid, st.st_gid)
        except PermissionError:
            pass
        os.replace(tmp, path)
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def main(argv):
    args = [a for a in argv[1:]]
    check = "--check" in args
    if check:
        args.remove("--check")
    variant = os.environ.get("OPENCLAW_VARIANT", "base")
    if "--variant" in args:
        i = args.index("--variant")
        if i + 1 >= len(args):
            print("usage: normalize-config.py <openclaw.json> [--variant base|browser] [--check]", file=sys.stderr)
            return 1
        variant = args[i + 1]
        del args[i:i + 2]
    if len(args) != 1 or variant not in ("base", "browser"):
        print("usage: normalize-config.py <openclaw.json> [--variant base|browser] [--check]", file=sys.stderr)
        return 1
    path = args[0]
    try:
        with open(path, encoding="utf-8") as f:
            cfg = json.load(f)
    except (OSError, ValueError) as e:
        print("normalize-config: cannot read %s: %s" % (path, e.__class__.__name__), file=sys.stderr)
        return 1
    if not isinstance(cfg, dict):
        print("normalize-config: %s is not a JSON object" % path, file=sys.stderr)
        return 1
    changes = Normalizer(cfg, variant).run()
    if not changes:
        print("normalize-config: %s already in shape (variant %s)" % (path, variant))
        return 0
    print("normalize-config: %s (variant %s) %s: %s" % (
        path, variant, "needs" if check else "changed", ", ".join(changes)))
    if check:
        return 2
    write_atomic(path, json.dumps(cfg, indent=2, ensure_ascii=False) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
