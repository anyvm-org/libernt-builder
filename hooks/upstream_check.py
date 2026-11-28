#!/usr/bin/env python3
# Print the newest LiberNT snapshot build as this builder spells VM_RELEASE,
# e.g. "nt10.0-043-2555". Empty output means "nothing detected" and is not
# an error; a non-zero exit means detection itself is broken (network
# error, HTTP error, or a payload that no longer matches the expected
# shape) and must be reported by the caller, never swallowed. A failure
# must NEVER print a plausible-but-wrong version -- the version is only
# printed after every step below has succeeded.
#
# Source of truth: the GitHub releases API for LiberNT/LiberNT.
#
# LiberNT publishes ONLY pre-releases (Debug builds), so unlike
# reactos-builder's hook this one cannot skip prerelease=true -- it would
# never see anything. Drafts are still skipped. The same repository also
# publishes payload releases that are not the OS at all (mesa-llvmpipe-*,
# icu-*, ffmpeg-*, lxgpu-sources-*), so a candidate has to clear two bars:
#   * the tag is a git-describe snapshot tag, nt<NT ver>-<base>-<n>-g<hash>
#     (e.g. nt10.0-043-2555-g8e478a22a1e); VM_RELEASE is that tag minus
#     "-g<hash>";
#   * it carries the pre-installed x86_64 disk image this builder boots:
#     LiberNT-img-<compiler>-amd64-*.zip (ReactOS-img-* in builds before
#     nt10.0-043-2358, which used the old name).
#
# KNOWN LIMIT, deliberate: the asset URL embeds the git hash twice -- in
# the tag (download path) and in the file name -- and the hash cannot be
# derived from VM_RELEASE. base-builder/watch.py builds the next
# VM_VHD_LINK by substituting into the current one and HEADs the result,
# so a new LiberNT build WILL fail that URL gate and land nothing. That is
# the designed outcome -- a loud stop beats a conf pointing at a 404 -- and
# the fix is a hand-written conf (same situation as reactos-builder before
# its asset names became derivable). The hash can even differ per arch
# within one release (nt10.0-043-2358: amd64 eeb95d0f8f7, arm64
# 349cc18ae2c), so a url-template could not express it either.
#
# stdlib only (urllib.request, json, re, sys, os) -- no external
# dependencies.

import json
import os
import re
import sys
import urllib.request

URL = "https://api.github.com/repos/LiberNT/LiberNT/releases?per_page=50"
TIMEOUT = 60
USER_AGENT = "anyvm-org-upstream-watcher/1.0"

TAG_RE = re.compile(r"^(nt\d+\.\d+-\d+-\d+)-g[0-9a-f]+$")
ASSET_RE = re.compile(r"^(LiberNT|ReactOS)-img-[^-]+-amd64-.*\.zip$")


def resolve_natural_key():
    """Return the engine's own natural_key, or fail loudly.

    watch.yml clones base-builder INTO the builder repo root, so at
    detection time it sits at "base-builder/" (relative to this hook's
    cwd, the builder repo root). A local checkout instead has it as a
    sibling, "../base-builder". Try both, in that order.

    There is deliberately NO local fallback copy: ordering must be the
    single rule the engine uses, and a hook that ranks versions
    differently from watch.py is worse than one that refuses to run.
    """
    for candidate in ("base-builder", os.path.join("..", "base-builder")):
        if not os.path.isdir(candidate):
            continue
        path = os.path.abspath(candidate)
        if path not in sys.path:
            sys.path.insert(0, path)
        try:
            import gendata
            return gendata.natural_key
        except ImportError:
            continue
    raise ImportError(
        "base-builder/gendata.py not importable from %s; expected it at "
        "./base-builder (CI) or ../base-builder (local checkout)"
        % os.getcwd())


def fetch(url):
    headers = {
        "User-Agent": USER_AGENT,
        "Accept": "application/vnd.github+json",
    }
    # Unauthenticated API calls are rate-limited to 60/hour per IP, which
    # hosted runners share. A token costs nothing to use when the workflow
    # already has one, and its absence is not an error.
    token = os.environ.get("GITHUB_TOKEN") or os.environ.get("GH_TOKEN")
    if token:
        headers["Authorization"] = "Bearer %s" % token
    req = urllib.request.Request(url, headers=headers)
    with urllib.request.urlopen(req, timeout=TIMEOUT) as resp:
        return resp.read().decode("utf-8", "replace")


def main():
    try:
        key = resolve_natural_key()
    except ImportError as e:
        sys.stderr.write("upstream_check: %s\n" % e)
        return 1
    try:
        body = fetch(URL)
    except Exception as e:
        sys.stderr.write("upstream_check: fetch of %s failed: %s\n" % (URL, e))
        return 1
    try:
        releases = json.loads(body)
    except ValueError as e:
        sys.stderr.write("upstream_check: %s did not return JSON: %s\n"
                         % (URL, e))
        return 1
    if not isinstance(releases, list):
        sys.stderr.write("upstream_check: %s returned %s, expected a list; "
                         "API shape may have changed\n"
                         % (URL, type(releases).__name__))
        return 1

    versions = []
    for rel in releases:
        if not isinstance(rel, dict) or rel.get("draft"):
            continue
        m = TAG_RE.match(rel.get("tag_name") or "")
        if not m:
            continue
        assets = rel.get("assets") or []
        if not isinstance(assets, list):
            sys.stderr.write("upstream_check: release %r has assets of type "
                             "%s, expected a list; API shape may have "
                             "changed\n"
                             % (rel.get("tag_name"), type(assets).__name__))
            return 1
        if not any(isinstance(a, dict)
                   and ASSET_RE.match(str(a.get("name") or ""))
                   for a in assets):
            continue
        versions.append(m.group(1))

    if not versions:
        sys.stderr.write(
            "upstream_check: no nt* snapshot release with an amd64 disk-image "
            "zip found in %s; API shape or LiberNT's publishing habits may "
            "have changed\n" % URL)
        return 1

    print(sorted(set(versions), key=key)[-1])
    return 0


if __name__ == "__main__":
    sys.exit(main())
