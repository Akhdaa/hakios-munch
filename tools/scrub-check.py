"""Privacy checks for incoming Git changes and unpacked or zipped kits."""
import argparse
import hashlib
import os
from pathlib import Path
import re
import subprocess
import sys
import zipfile

RULES = {
    "email": rb"[A-Z0-9._%+-]{1,64}@[A-Z0-9.-]+\.[A-Z]{2,}",
    "MAC": rb"(?<![0-9A-F])(?:[0-9A-F]{2}:){5}[0-9A-F]{2}(?![0-9A-F])",
    "subscriber ID": rb"(?<!\d)(?:\d{15}|\d{19,20})(?!\d)",
    "serial": rb"\b(?:MCH0[A-Z0-9]+|(?-i:(?=[A-Z0-9]{0,11}[0-9])(?=[A-Z0-9]{0,11}[A-Z])[A-Z0-9]{10,12}))\b",
    "device serial": rb"\b(?:xnu[-_]?(?=[0-9a-f]*\d)[0-9a-f]{6,32}\b|(?:fastboot(?:\.exe)?\s+-s\s+|serial(?:\s+number|no)?[ \t]*:[ \t]*)(?=[a-z0-9.-]*\d)[a-z0-9.-]{6,32}\b)",
    "assignment": rb"""\b(?:psk|password|ssid|apps_token|wifi_mac|dt_serial|serial(?:no|[-_ ]number)?|ANDROID_SERIAL)[ \t]*=(?!=)[ \t]*(?:"[^"\r\n]+"|'[^'\r\n]+'|[^\s"'\x00]+)""",
}
PATTERN = re.compile(b"|".join(b"(?P<r%d>" % i + pattern + b")"
                               for i, pattern in enumerate(RULES.values())), re.I)
# the kit's placeholder identity, and words that only look like a serial
DEFAULTS = {b"MCH0REDMIK40S", b"MCH0REDMIK40SMLB00", b"02:11:22:33:44:55", b"SHA256SUMS"}
MAGIC = b"\xd0\x0d\xfe\xed"
ALLOW_FILE = Path(__file__).with_name("scrub-allow.tsv")
ALLOW = set()
for entry in ALLOW_FILE.read_text().splitlines():
    if entry and not entry.startswith("#"):
        path, digest, _reason = entry.split("\t", 2)
        ALLOW.add((path, digest))

def git(*args):
    return subprocess.check_output(["git", *args])

def allowed(path, value):
    digest = hashlib.sha256(value).hexdigest()
    return (path, digest) in ALLOW

def lines(path, data, first=1):
    hit = False
    for number, line in enumerate(data.split(b"\n"), first):
        line = line.rstrip(b"\r")
        if path == "tools/scrub-allow.tsv":
            # Only the reason is free text: the path names a repository file (some file names look
            # like a serial) and a SHA-256 digest can itself contain a run of decimal digits.
            line = line.split(b"\t", 2)[2] if line.count(b"\t") >= 2 else line
        for match in PATTERN.finditer(line):
            rule = list(RULES)[int(match.lastgroup[1:])]
            value = match.group()
            if rule == "assignment":
                key, literal = value.split(b"=", 1)
                key = key.lower()
                literal = literal.strip(b" \t\"'")
                if key.strip() == b"wifi_mac" and literal == b"02:11:22:33:44:55":
                    continue
                if b"serial" in key and literal in (b"MCH0REDMIK40S", b"MCH0REDMIK40SMLB00"):
                    continue
            if value in DEFAULTS or (rule == "email" and
                    (value.lower().startswith(b"noreply@") or
                     value.lower().endswith(b"@users.noreply.github.com"))):
                continue
            if allowed(path, line):
                continue
            print(f"{path}:{number}: {rule}")
            hit = True
    return hit

def blob(path, data, added=None):
    is_tree = path.lower().endswith((".dtb", ".fdt")) or data.startswith(MAGIC)
    if (is_tree or b"\0" in data) and allowed(path, data):
        return False
    if is_tree:
        print(f"{path}:1: binary device tree")
        return True
    if added is None:
        return lines(path, data)
    hit = False
    for number, line in added:
        hit |= lines(path, line, number)
    return hit

def additions(old, new):
    diff = git("diff", "--no-ext-diff", "--no-textconv", "--text", "-U0", old, new)
    number = 0
    for line in diff.split(b"\n"):
        if line.startswith(b"@@ "):
            number = int(re.match(rb"@@ -[\d,]+ \+(\d+)", line)[1])
        elif number and line.startswith(b"+"):
            yield number, line[1:]
            number += 1

def changes(*args):
    records = git(*args, "--raw", "--no-abbrev", "--no-renames", "--diff-filter=AMT",
                  "-z", "--").split(b"\0")
    hit = False
    for header, filename in zip(records[::2], records[1::2]):
        _, mode, old, new, _ = header.split()
        if mode == b"160000":
            continue
        data = git("cat-file", "blob", new)
        changed = None if not old.strip(b"0") or b"\0" in data else additions(old, new)
        hit |= blob(os.fsdecode(filename), data, changed)
    return hit

def revision_range(spec):
    hit = False
    for commit in git("rev-list", "--topo-order", "--reverse", "--end-of-options", spec, "--").splitlines():
        parents = git("rev-list", "--parents", "-1", commit).split()[1:]
        if parents:
            hit |= changes("diff", parents[0], commit)
        else:
            hit |= changes("diff-tree", "-r", "--no-commit-id", "--root", commit)
    return hit

def logical_path(name):
    parts = name.split("/")
    if parts[0].startswith("munch-kit-"):
        parts = parts[1:]
    if parts[:1] == ["source"]:
        parts = parts[1:]
    return "/".join(parts)

def scan_tree(root):
    hit = False
    if root.is_file():
        with zipfile.ZipFile(root) as archive:
            for entry in archive.infolist():
                if not entry.is_dir():
                    hit |= blob(logical_path(entry.filename), archive.read(entry))
        return hit
    if not root.is_dir():
        raise ValueError("expected a directory or zip")
    def fail(error):
        raise error
    for folder, dirs, files in os.walk(root, onerror=fail):
        dirs[:] = sorted(name for name in dirs if name != ".git")
        for name in sorted(files):
            file = Path(folder, name)
            if name == ".git":
                continue
            data = os.fsencode(os.readlink(file)) if file.is_symlink() else file.read_bytes()
            hit |= blob(logical_path(file.relative_to(root).as_posix()), data)
    return hit

def main():
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--staged", action="store_true")
    group.add_argument("--range")
    group.add_argument("--tree", type=Path)
    args = parser.parse_args()
    if args.tree:
        return scan_tree(args.tree)
    if args.staged:
        return changes("diff", "--cached")
    return revision_range(args.range)

if __name__ == "__main__":
    try:
        sys.exit(int(main()))
    except (OSError, ValueError, subprocess.CalledProcessError, zipfile.BadZipFile) as error:
        sys.exit(str(error))
