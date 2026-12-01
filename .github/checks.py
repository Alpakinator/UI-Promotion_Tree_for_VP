#!/usr/bin/env python3
"""The .modinfo: what ships, its md5 values and version.

  python3 .github/checks.py               check the staged .modinfo (pre-commit hook)
  python3 .github/checks.py --rev REV     check a commit instead
  python3 .github/checks.py tag TAG       TAG is annotated and matches its commit's .modinfo version
  python3 .github/checks.py fix-md5 [DIR] [--dry-run]
                                          rewrite stale md5 values in DIR's .modinfo (default: repo root)
  python3 .github/checks.py shipped [DIR] [-z]
                                          print the .modinfo and the files it lists: what ships
  python3 .github/checks.py version [--rev REV]
                                          print the .modinfo version
"""
import hashlib
import os
import re
import subprocess
import sys

FILE_ENTRY = re.compile(rb"<File\b([^>]*)>\s*([^<]*?)\s*</File>")
MD5_ATTR = re.compile(rb'\bmd5="([0-9A-Fa-f]*)"')
MOD_VERSION = re.compile(rb'<Mod\b[^>]*\bversion="(\d+)"')
MODINFO_NAME = re.compile(r"^.+ \(v (?P<version>\d+)\)\.modinfo$")


def git(*args, input_bytes=None, check=True):
    return subprocess.run(["git", *args], input=input_bytes, capture_output=True, check=check).stdout


class GitTree:
    """Files in the index (rev None) or in a commit."""

    def __init__(self, rev=None):
        self.rev = rev
        if rev is None:
            out = git("ls-files", "-z", "--cached")
        else:
            out = git("ls-tree", "-r", "-z", "--name-only", rev)
        self.paths = sorted({p for p in out.decode("utf-8").split("\0") if p})

    def label(self):
        return "the staged files" if self.rev is None else self.rev

    def read_many(self, paths):
        if not paths:
            return []
        prefix = ":" if self.rev is None else self.rev + ":"
        data = git("cat-file", "--batch", input_bytes="".join(prefix + p + "\n" for p in paths).encode("utf-8"))
        blobs, pos = [], 0
        for _ in paths:
            end = data.index(b"\n", pos)
            header = data[pos:end].split()
            if header[-1] == b"missing":
                blobs.append(None)
                pos = end + 1
                continue
            size = int(header[2])
            blobs.append(data[end + 1:end + 1 + size])
            pos = end + 1 + size + 1
        return blobs

    def read(self, path):
        return self.read_many([path])[0]


class DirTree:
    """A plain folder (a working tree or an installed copy). Lists only its
    top-level files, which is where the .modinfo is; reads any path."""

    def __init__(self, root):
        self.root = root
        self.paths = sorted(f for f in os.listdir(root) if os.path.isfile(os.path.join(root, f)))

    def label(self):
        return self.root

    def read(self, path):
        try:
            with open(os.path.join(self.root, path), "rb") as fh:
                return fh.read()
        except FileNotFoundError:
            return None

    def read_many(self, paths):
        return [self.read(p) for p in paths]


def md5_of(data):
    return hashlib.md5(data).hexdigest().upper()


def find_modinfo(tree, problems):
    found = [p for p in tree.paths if p.endswith(".modinfo") and "/" not in p]
    if len(found) != 1:
        problems.append("expected exactly one .modinfo at the top level, found %d (%s)"
                        % (len(found), ", ".join(found) or "none"))
        return None
    return found[0]


def modinfo_entries(text):
    """(path, md5 or None) for every <File> entry."""
    entries = []
    for m in FILE_ENTRY.finditer(text):
        md5 = MD5_ATTR.search(m.group(1))
        path = m.group(2).decode("utf-8").replace("\\", "/")
        entries.append((path, md5.group(1).decode().upper() if md5 else None))
    return entries


def check_modinfo(tree, problems):
    name = find_modinfo(tree, problems)
    if not name:
        return
    text = tree.read(name)
    version = MOD_VERSION.search(text)
    named = MODINFO_NAME.match(name)
    if not version:
        problems.append('%s: no version="N" on <Mod>' % name)
    elif not named or named.group("version") != version.group(1).decode():
        problems.append("%s: the file name must end in ' (v %s).modinfo', the version on <Mod>"
                        % (name, version.group(1).decode()))
    entries = modinfo_entries(text)
    listed = {path for path, _ in entries}
    for (path, md5), data in zip(entries, tree.read_many([path for path, _ in entries])):
        if data is None:
            problems.append("%s lists %s, which is not in %s" % (name, path, tree.label()))
        elif md5 != md5_of(data):
            problems.append("%s: stale md5 for %s. Run: python3 .github/checks.py fix-md5" % (name, path))
    shipped_dirs = {p.split("/")[0] + "/" for p in listed if "/" in p}
    for path in tree.paths:
        if any(path.startswith(d) for d in shipped_dirs) and path not in listed:
            problems.append("%s is not listed in %s, so the game ignores it" % (path, name))


def fix_md5(root, dry_run):
    tree = DirTree(root)
    problems = []
    name = find_modinfo(tree, problems)
    if not name:
        sys.exit("\n".join(problems))
    path = os.path.join(root, name)
    with open(path, "rb") as fh:
        text = fh.read()
    changed = []

    def refresh(m):
        rel = m.group(2).decode("utf-8").replace("\\", "/")
        data = tree.read(rel)
        if data is None:
            return m.group(0)
        actual = md5_of(data).encode()
        attrs = m.group(1)
        md5 = MD5_ATTR.search(attrs)
        if md5 and md5.group(1).upper() == actual:
            return m.group(0)
        changed.append(rel)
        if md5:
            attrs = attrs[:md5.start(1)] + actual + attrs[md5.end(1):]
        else:
            attrs = b' md5="' + actual + b'"' + attrs
        return m.group(0).replace(m.group(1), attrs, 1)

    new_text = FILE_ENTRY.sub(refresh, text)
    for rel in changed:
        print("%s md5: %s" % ("would refresh" if dry_run else "refreshed", rel), file=sys.stderr)
    if changed and not dry_run:
        with open(path, "wb") as fh:
            fh.write(new_text)


def shipped(tree):
    problems = []
    name = find_modinfo(tree, problems)
    if not name:
        sys.exit("\n".join(problems))
    return [name] + [path for path, _ in modinfo_entries(tree.read(name))]


def check_tag(tag, problems):
    if git("cat-file", "-t", "refs/tags/" + tag, check=False).strip() != b"tag":
        problems.append("%s is missing or not an annotated tag; make it with devtools/tag-release NOTES.md" % tag)
        return None
    commit = git("rev-parse", "refs/tags/%s^{commit}" % tag).decode().strip()
    tree = GitTree(commit)
    name = find_modinfo(tree, problems)
    version = name and MOD_VERSION.search(tree.read(name))
    if version and "v" + version.group(1).decode() != tag:
        problems.append('tag %s is on a commit whose .modinfo says version="%s"' % (tag, version.group(1).decode()))
    return commit


def report(problems, what):
    if problems:
        print("%d problem(s) in %s:" % (len(problems), what), file=sys.stderr)
        for p in problems:
            print("  " + p, file=sys.stderr)
        return 1
    return 0


def main(argv):
    def option(name):
        if name in argv:
            i = argv.index(name)
            value = argv[i + 1]
            del argv[i:i + 2]
            return value
        return None

    def flag(name):
        if name in argv:
            argv.remove(name)
            return True
        return False

    top = git("rev-parse", "--show-toplevel", check=False).decode().strip()
    command = argv.pop(0) if argv and not argv[0].startswith("-") else "check"
    if command == "fix-md5":
        dry = flag("--dry-run")
        fix_md5(argv[0] if argv else top, dry)
        return 0
    if command == "shipped":
        nul = flag("-z")
        tree = DirTree(argv[0]) if argv else GitTree()
        sys.stdout.write(("\0" if nul else "\n").join(shipped(tree)) + ("\0" if nul else "\n"))
        return 0
    if command == "version":
        problems = []
        tree = GitTree(option("--rev"))
        name = find_modinfo(tree, problems)
        version = name and MOD_VERSION.search(tree.read(name))
        if not version:
            sys.exit("\n".join(problems) or "no version on <Mod> in " + str(name))
        print(version.group(1).decode())
        return 0
    os.chdir(top)
    problems = []
    if command == "tag":
        tag = argv[0]
        commit = check_tag(tag, problems)
        if commit:
            check_modinfo(GitTree(commit), problems)
        return report(problems, "tag " + tag)
    if command != "check":
        print(__doc__, file=sys.stderr)
        return 2
    rev = option("--rev")
    tree = GitTree(git("rev-parse", rev + "^{commit}").decode().strip() if rev else None)
    check_modinfo(tree, problems)
    return report(problems, tree.label())


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
