#!/usr/bin/env python3
"""
Parse desktop YAML definitions and output bash-compatible variables.

Tier model
----------
Every DE YAML defines its packages under a `tiers:` map with three tiers,
in order of inclusion: minimal -> mid -> full. Each tier is the union of
itself plus all lower tiers, so installing 'full' implies 'mid' implies
'minimal'. Tiers are mandatory; there is no flat top-level `packages:`
list anymore.

common.yaml carries the per-tier defaults that apply to every desktop
(branding, base apps, browser slot). Per-DE YAMLs can add packages to a
tier or remove ones inherited from common, via `tiers.<tier>.packages`
and `tiers.<tier>.packages_remove`.

Virtual tokens (`browser`, `widevine`, ...) inside any tier resolve to
the per-arch package name from the matching top-level map in
common.yaml (e.g. chromium on arm64/amd64/armhf, firefox on riscv64
for `browser`; libwidevinecdm0 on noble arm64/armhf for `widevine`).
A token with no mapping for the current (release, arch) pair is
silently dropped rather than passed to apt as a literal package name.

Per-DE per-tier per-arch overrides live under `tier_overrides:`, with
the same shape as the release block. Use this to drop packages that
do not exist on a particular arch (e.g. blender/inkscape on armhf).

Per-release deltas (architecture support, packages_remove for the
release as a whole, extra packages per release) keep their existing
top-level `releases:` block — the release filter is orthogonal to the
tier filter and applies after all tier merging is done.

A release block can also set `session` (overrides the DE session),
`install_recommends: true` (apt installs Recommends, which Armbian turns
off) and `packages_exclude` (packages that apt must not install).
A tier block can also set `install_recommends: true`. It then applies to
that tier and all higher tiers.

Usage
-----
  parse_desktop_yaml.py <yaml_dir> <de_name> <release> <arch> --tier <tier>
  parse_desktop_yaml.py <yaml_dir> --list <release> <arch> [--filter <available|unavailable|all>] [--status <csv>]
  parse_desktop_yaml.py <yaml_dir> --list-json <release> <arch> [--filter <available|unavailable|all>] [--status <csv>]
  parse_desktop_yaml.py <yaml_dir> --primaries <release> <arch>
  parse_desktop_yaml.py <yaml_dir> --all <release> <arch> --tier <tier>

--all prints, for every desktop, its name and its output, each followed by a
NUL byte. NUL cannot occur in the output, so a value never breaks the framing.
A desktop that does not parse is left out. One run is much faster than one
run per desktop.

Output (bash eval-friendly):
  DESKTOP_PACKAGES="pkg1 pkg2 ..."
  DESKTOP_PACKAGES_UNINSTALL="pkg1 pkg2 ..."
  DESKTOP_INSTALL_RECOMMENDS="yes|no"
  DESKTOP_PACKAGES_EXCLUDE="pkg1 pkg2 ..."
  DESKTOP_PRIMARY_PKG="xfce4"
  DESKTOP_DM="lightdm"
  DESKTOP_STATUS="supported"
  DESKTOP_AVAILABLE="yes"
  DESKTOP_DESC="..."
  DESKTOP_TIER="full"
  DESKTOP_REPO_URL="..."       (optional, for custom repos)
  DESKTOP_REPO_KEY_URL="..."   (optional)
  DESKTOP_REPO_KEYRING="..."   (optional)
  DESKTOP_REPO_SUITES_COUNT="N" (optional; number of source lines to emit)
  DESKTOP_REPO_SUITE_<n>="..."  (for n in 0..N-1)
  DESKTOP_REPO_COMPONENTS="..." (optional, space-separated; defaults to "main")
  DESKTOP_REPO_PREFS_COUNT="N" (optional; 0 when no APT pins)
  DESKTOP_REPO_PREFS_<n>_ORIGIN="..."        (for n in 0..N-1; empty when origin_host pin)
  DESKTOP_REPO_PREFS_<n>_SUITE="..."         (empty when origin_host pin)
  DESKTOP_REPO_PREFS_<n>_ORIGIN_HOST="..."   (empty when release/origin+suite pin)
  DESKTOP_REPO_PREFS_<n>_PACKAGES="..."      (space-separated; empty means "*")
  DESKTOP_REPO_PREFS_<n>_PRIORITY="1200"
"""

import sys
import copy
import os
import re
import yaml


TIERS_IN_ORDER = ("minimal", "mid", "full")


def shell_escape(s):
    """Escape characters that are special inside double-quoted shell strings."""
    return str(s).replace('\\', '\\\\').replace('"', '\\"').replace('$', '\\$').replace('`', '\\`')


def _as_dict(node):
    """Return node if it's a mapping, else {} — tolerates None/empty/wrong-type YAML nodes."""
    return node if isinstance(node, dict) else {}


def _as_list(node):
    """Return node if it's a list, else [] — prevents `arch in 'arm64'` substring matches when 'architectures: arm64' is written instead of '[arm64]'."""
    return node if isinstance(node, list) else []


def _tiers_up_to(target):
    """Return the ordered list of tier names from minimal up to and including target."""
    if target not in TIERS_IN_ORDER:
        print(f"Error: invalid tier '{target}', must be one of {','.join(TIERS_IN_ORDER)}", file=sys.stderr)
        sys.exit(1)
    return list(TIERS_IN_ORDER[:TIERS_IN_ORDER.index(target) + 1])


# The C loader is much faster than the pure Python one: use it when present.
_YAML_LOADER = getattr(yaml, "CSafeLoader", yaml.SafeLoader)
_YAML_CACHE = {}


def _load_yaml(path):
    """Load a YAML file once per run. Callers get a copy: they change lists in place."""
    if path not in _YAML_CACHE:
        data = {}
        if os.path.exists(path):
            with open(path) as f:
                data = yaml.load(f, Loader=_YAML_LOADER)
        _YAML_CACHE[path] = data if isinstance(data, dict) else {}
    return copy.deepcopy(_YAML_CACHE[path])


def load_common(yaml_dir):
    """Load common.yaml as a dict (or empty dict if missing)."""
    return _load_yaml(os.path.join(yaml_dir, "common.yaml"))


def _merge_tier(packages, removes, source, tier):
    """Merge a tier block from a YAML source into packages/removes lists.

    Each tier block looks like:
        tiers:
          <tier>:
            packages: [...]
            packages_remove: [...]   # filter out from earlier tiers / common
    """
    tier_block = _as_dict(_as_dict(source.get("tiers")).get(tier))
    for pkg in _as_list(tier_block.get("packages")):
        if pkg not in packages:
            packages.append(pkg)
    for pkg in _as_list(tier_block.get("packages_remove")):
        if pkg in packages:
            packages.remove(pkg)
        if pkg not in removes:
            removes.append(pkg)


def _resolve_virtual_token(packages, common, release, arch, token):
    """Substitute a virtual token (`browser`, `widevine`, ...) with the right
    package per release+arch.

    Each virtual-token map in common.yaml has two layers:

      <token>:
        amd64: pkg-default    # default fallback for any release on this arch
        ...
        <release>:
          amd64: pkg-override # per-release per-arch override
          riscv64: other-pkg

    Lookup order:
      1. <token>.<release>.<arch>  (most specific)
      2. <token>.<arch>             (per-arch fallback)
      3. drop the token altogether (silently — install proceeds without
         the optional component rather than failing on a literal token
         name that no apt repo knows about)

    The per-release layer is needed because the same arch can resolve
    differently across releases — e.g. Debian has 'firefox-esr' but no
    'firefox'; Ubuntu's 'chromium' is a snap-shim that requires snapd;
    'chromium' isn't built for riscv64 in Debian or Ubuntu. The same
    mechanism lets a token like 'widevine' map only on the release+arch
    combinations where apt.armbian.com actually hosts the .deb.
    """
    token_map = _as_dict(common.get(token))
    if token not in packages:
        return
    # Try per-release per-arch first (<token>.<release> is a dict of arch->pkg).
    release_map = _as_dict(token_map.get(release))
    pkg = release_map.get(arch) if release_map else None
    # Fall back to top-level per-arch if no per-release entry exists. Only
    # consider top-level keys that are arch names — skip release-name keys
    # by checking that the value is a string, not a dict.
    if not pkg:
        candidate = token_map.get(arch)
        if isinstance(candidate, str):
            pkg = candidate
    if not pkg:
        # No mapping for this combo — silently drop the token rather than
        # passing the literal string to apt and breaking the install. The
        # dialog layer can warn the user separately if it cares.
        packages.remove(token)
        return
    idx = packages.index(token)
    packages[idx] = pkg


def _apply_tier_overrides(packages, source, tier, release, arch):
    """Apply tier_overrides from a YAML source.

    Schema:

      tier_overrides:
        <tier>:
          architectures:
            <arch>:
              packages: [...]          # add on this arch in any release
              packages_remove: [...]   # remove on this arch in any release
          releases:
            <release>:
              architectures:
                <arch>:
                  packages: [...]          # add on this release+arch combo
                  packages_remove: [...]   # remove on this release+arch combo

    Both layers are applied. Use the per-arch layer for permanent
    arch-wide additions/holes (e.g. google-chrome-stable always on
    amd64, blender always missing on armhf), and the per-release-per-
    arch layer for transient differences (e.g. loupe missing on
    bookworm because GNOME 43 didn't have it).
    """
    tier_block = _as_dict(_as_dict(source.get("tier_overrides")).get(tier))

    # Per-arch (any release) layer.
    archs = _as_dict(tier_block.get("architectures"))
    arch_block = _as_dict(archs.get(arch))
    for pkg in _as_list(arch_block.get("packages")):
        if pkg not in packages:
            packages.append(pkg)
    for pkg in _as_list(arch_block.get("packages_remove")):
        if pkg in packages:
            packages.remove(pkg)

    # Per-release-per-arch layer.
    releases = _as_dict(tier_block.get("releases"))
    release_block = _as_dict(releases.get(release))
    release_archs = _as_dict(release_block.get("architectures"))
    release_arch_block = _as_dict(release_archs.get(arch))
    for pkg in _as_list(release_arch_block.get("packages")):
        if pkg not in packages:
            packages.append(pkg)
    for pkg in _as_list(release_arch_block.get("packages_remove")):
        if pkg in packages:
            packages.remove(pkg)


def _gather_de_pkgs_at_tier(de_data, tier):
    """Collect just the DE-specific packages declared at a tier level (no common, no release).

    Used to identify the primary package — it has to come from the DE's own
    declarations, not from common.yaml (otherwise every DE would share the
    same primary).
    """
    de_pkgs = []
    de_removes = []
    for t in _tiers_up_to(tier):
        _merge_tier(de_pkgs, de_removes, de_data, t)
    return de_pkgs


def parse_desktop(yaml_dir, de_name, release, arch, tier):
    """Parse a single desktop definition at the requested tier."""
    yaml_file = os.path.join(yaml_dir, f"{de_name}.yaml")

    # Reject path traversal: de_name comes from CLI input on a tool that may run
    # as root, so confine the resolved file to yaml_dir.
    abs_yaml_dir = os.path.realpath(yaml_dir)
    abs_yaml_file = os.path.realpath(yaml_file)
    if os.path.commonpath([abs_yaml_dir, abs_yaml_file]) != abs_yaml_dir:
        print(f"Error: invalid desktop name '{de_name}'", file=sys.stderr)
        sys.exit(1)

    if not os.path.exists(yaml_file):
        print(f"Error: no definition for '{de_name}'", file=sys.stderr)
        sys.exit(1)

    de_data = _load_yaml(yaml_file)
    if not de_data:
        print(f"Error: invalid YAML in '{de_name}'", file=sys.stderr)
        sys.exit(1)

    common = load_common(yaml_dir)

    # 1. Walk tiers from minimal -> target. At each step, merge the
    #    tier's packages from common and the DE, then apply both
    #    common and per-DE tier_overrides for that tier. Walking
    #    tier_overrides in the same loop as packages means a hole
    #    declared at the mid tier (e.g. 'loupe' missing on bookworm)
    #    is honoured for ALL tiers >= mid, including full.
    packages = []
    removes = []
    for t in _tiers_up_to(tier):
        _merge_tier(packages, removes, common, t)
        _merge_tier(packages, removes, de_data, t)
        _apply_tier_overrides(packages, common, t, release, arch)
        _apply_tier_overrides(packages, de_data, t, release, arch)

    # 2. Resolve virtual tokens (browser, widevine) per release+arch.
    _resolve_virtual_token(packages, common, release, arch, "browser")
    _resolve_virtual_token(packages, common, release, arch, "widevine")

    # 4. Apply the orthogonal release block — packages_remove + packages
    #    declared per release. The release block is independent of tier.
    #    Common.yaml goes first so a per-DE release block can still
    #    remove what common added (symmetric with how tier_overrides
    #    works above).
    common_releases = _as_dict(common.get("releases"))
    common_release_data = _as_dict(common_releases.get(release))
    for pkg in _as_list(common_release_data.get("packages_remove")):
        if pkg in packages:
            packages.remove(pkg)
    for pkg in _as_list(common_release_data.get("packages")):
        if pkg not in packages:
            packages.append(pkg)

    releases = _as_dict(de_data.get("releases"))
    release_data = _as_dict(releases.get(release))
    supported_archs = _as_list(release_data.get("architectures"))
    is_available = arch in supported_archs and release in releases

    for pkg in _as_list(release_data.get("packages_remove")):
        if pkg in packages:
            packages.remove(pkg)
    for pkg in _as_list(release_data.get("packages")):
        if pkg not in packages:
            packages.append(pkg)

    # 5. packages_uninstall is collected from minimal-tier (common + DE) +
    #    release-level packages_uninstall. The remove path uses this to purge
    #    packages that get pulled in transitively but we don't want.
    uninstall = []
    for src in (common, de_data):
        tier_block = _as_dict(_as_dict(src.get("tiers")).get("minimal"))
        for pkg in _as_list(tier_block.get("packages_uninstall")):
            if pkg not in uninstall:
                uninstall.append(pkg)
    for pkg in _as_list(release_data.get("packages_uninstall")):
        if pkg not in uninstall:
            uninstall.append(pkg)

    # 6. Primary package: first DE-specific package (not from common) that
    #    survived all the filters. Used by `module_desktops status` to detect
    #    whether the desktop is currently installed.
    de_pkgs_at_tier = _gather_de_pkgs_at_tier(de_data, tier)
    # filter against the same release_remove that applied to the main set
    release_removes = set(_as_list(release_data.get("packages_remove")))
    # also against tier_overrides for this arch
    overrides = _as_dict(_as_dict(_as_dict(de_data.get("tier_overrides")).get(tier)).get("architectures"))
    arch_block = _as_dict(overrides.get(arch))
    arch_removes = set(_as_list(arch_block.get("packages_remove")))
    effective_de_pkgs = [p for p in de_pkgs_at_tier
                         if p not in release_removes and p not in arch_removes]
    primary_pkg = effective_de_pkgs[0] if effective_de_pkgs else ""

    # output bash variables (shell-escaped)
    print(f'DESKTOP_PACKAGES="{shell_escape(" ".join(packages))}"')
    print(f'DESKTOP_PACKAGES_UNINSTALL="{shell_escape(" ".join(uninstall))}"')
    print(f'DESKTOP_PRIMARY_PKG="{shell_escape(primary_pkg)}"')
    print(f'DESKTOP_DM="{shell_escape(de_data.get("display_manager", "lightdm"))}"')
    # Session file (without .desktop) for autologin; empty = DM default.
    # A release block can set its own session (another stack on that release).
    session = release_data.get("session") or de_data.get("session") or ""
    print(f'DESKTOP_SESSION="{shell_escape(session)}"')
    # A release block can ask apt to install Recommends (Armbian turns them
    # off) and to keep packages out that Recommends would pull in.
    # A tier block can ask the same; it applies to all higher tiers too.
    de_tiers = _as_dict(de_data.get("tiers"))
    install_recommends = bool(release_data.get("install_recommends")) or any(
        _as_dict(de_tiers.get(t)).get("install_recommends") for t in _tiers_up_to(tier))
    print(f'DESKTOP_INSTALL_RECOMMENDS="{"yes" if install_recommends else "no"}"')
    print(f'DESKTOP_PACKAGES_EXCLUDE="{shell_escape(" ".join(_as_list(release_data.get("packages_exclude"))))}"')
    print(f'DESKTOP_STATUS="{shell_escape(de_data.get("status", "unsupported"))}"')
    print(f'DESKTOP_AVAILABLE="{"yes" if is_available else "no"}"')
    print(f'DESKTOP_DESC="{shell_escape(de_data.get("description", de_name))}"')
    print(f'DESKTOP_TIER="{shell_escape(tier)}"')

    # repo info
    repo = _as_dict(de_data.get("repo"))
    if repo:
        print(f'DESKTOP_REPO_URL="{shell_escape(repo.get("url", ""))}"')
        print(f'DESKTOP_REPO_KEY_URL="{shell_escape(repo.get("key_url", ""))}"')
        print(f'DESKTOP_REPO_KEYRING="{shell_escape(repo.get("keyring", ""))}"')

        # suite and components feed one or more `deb [...] <url> <suite>
        # <components>` lines. Resolution order: per-release override →
        # repo default → the release codename (for suite) or `main` (for
        # components). `repo.suite` / `releases.<r>.repo_suite` may be a
        # string (one source line) or a list of strings (many source
        # lines sharing url/keyring/components). Both suite and component
        # entries are regex-validated so nothing shell-weird reaches the
        # source file; invalid entries fall back to the defaults with a
        # warning.
        _SUITE_RE = re.compile(r"^[A-Za-z0-9._/-]+$")
        _COMPONENT_RE = re.compile(r"^[A-Za-z0-9._-]+$")

        raw_suites_src = release_data.get("repo_suite", repo.get("suite"))
        if raw_suites_src is None:
            raw_suites = [release]
        elif isinstance(raw_suites_src, list):
            raw_suites = raw_suites_src
        else:
            raw_suites = [raw_suites_src]

        suites = []
        for s in raw_suites:
            s = str(s).strip()
            if s and _SUITE_RE.match(s):
                suites.append(s)
            else:
                print(
                    f"Warning: ignoring invalid repo suite {s!r} for {de_name}",
                    file=sys.stderr,
                )
        if not suites:
            suites = [release]

        raw_components = (
            _as_list(release_data.get("repo_components"))
            or _as_list(repo.get("components"))
            or ["main"]
        )
        components = []
        for c in raw_components:
            c = str(c).strip()
            if c and _COMPONENT_RE.match(c):
                components.append(c)
            else:
                print(
                    f"Warning: ignoring invalid repo component {c!r} for {de_name}",
                    file=sys.stderr,
                )
        if not components:
            components = ["main"]

        print(f'DESKTOP_REPO_SUITES_COUNT="{len(suites)}"')
        for i, s in enumerate(suites):
            print(f'DESKTOP_REPO_SUITE_{i}="{shell_escape(s)}"')
        print(f'DESKTOP_REPO_COMPONENTS="{shell_escape(" ".join(components))}"')

        # Optional APT pin preferences written to /etc/apt/preferences.d/<de>.
        # Each entry must be a mapping with priority and exactly one of:
        #   - origin + suite       → renders `Pin: release o=<origin>, n=<suite>`
        #   - origin_host          → renders `Pin: origin <host>` (matches archive
        #                            hostname; useful when the Suite field is
        #                            unstable or the upstream archive carries
        #                            its own non-standard Suite values)
        # The optional `packages` list narrows the stanza to specific package
        # names (apt globs allowed, e.g. "libdrm*"); when omitted, the stanza
        # applies to every package (`Package: *`). Priority is a positive
        # integer (apt treats >1000 as "allow downgrades").
        _PKG_RE = re.compile(r"^[A-Za-z0-9._:+*-]+$")
        _HOST_RE = re.compile(r"^[A-Za-z0-9._-]+$")
        prefs = _as_list(repo.get("preferences"))
        valid_prefs = []
        for p in prefs:
            p = _as_dict(p)
            origin = str(p.get("origin", "")).strip()
            suite = str(p.get("suite", "")).strip()
            origin_host = str(p.get("origin_host", "")).strip()
            raw_packages = p.get("packages")
            priority = p.get("priority")

            # isinstance(True, int) is True because bool subclasses int, so
            # reject bools explicitly — `priority: true` would otherwise
            # render `Pin-Priority: True` which apt refuses.
            priority_ok = (
                not isinstance(priority, bool)
                and isinstance(priority, int)
                and priority > 0
            )
            uses_release_pin = bool(origin and suite)
            uses_host_pin = bool(origin_host) and _HOST_RE.match(origin_host) is not None
            # Exactly one of the two pin styles must be present. Mixing them
            # would produce two Pin: lines, which apt rejects.
            pin_style_ok = uses_release_pin ^ uses_host_pin

            if not priority_ok or not pin_style_ok:
                print(
                    f"Warning: ignoring malformed repo.preferences entry for {de_name}: {p!r}",
                    file=sys.stderr,
                )
                continue

            packages = []
            if raw_packages is not None:
                for pkg in _as_list(raw_packages):
                    pkg = str(pkg).strip()
                    if pkg and _PKG_RE.match(pkg):
                        packages.append(pkg)
                    else:
                        print(
                            f"Warning: ignoring invalid package name {pkg!r} in repo.preferences for {de_name}",
                            file=sys.stderr,
                        )
                # `packages:` was provided but every entry failed validation
                # (or the list was empty to begin with). Falling through to
                # the renderer would emit `Package: *`, silently widening
                # the pin to every package — opposite of the user's intent
                # of narrowing scope. Drop the whole entry with a warning so
                # the misconfiguration surfaces.
                if not packages:
                    print(
                        f"Warning: ignoring repo.preferences entry for {de_name}: packages={raw_packages!r} produced no valid names",
                        file=sys.stderr,
                    )
                    continue

            valid_prefs.append(
                (
                    origin if uses_release_pin else "",
                    suite if uses_release_pin else "",
                    origin_host if uses_host_pin else "",
                    " ".join(packages),
                    priority,
                )
            )
        print(f'DESKTOP_REPO_PREFS_COUNT="{len(valid_prefs)}"')
        for i, (origin, suite, origin_host, packages, priority) in enumerate(valid_prefs):
            print(f'DESKTOP_REPO_PREFS_{i}_ORIGIN="{shell_escape(origin)}"')
            print(f'DESKTOP_REPO_PREFS_{i}_SUITE="{shell_escape(suite)}"')
            print(f'DESKTOP_REPO_PREFS_{i}_ORIGIN_HOST="{shell_escape(origin_host)}"')
            print(f'DESKTOP_REPO_PREFS_{i}_PACKAGES="{shell_escape(packages)}"')
            print(f'DESKTOP_REPO_PREFS_{i}_PRIORITY="{priority}"')


def list_primaries(yaml_dir, release, arch):
    """Print '<name>\\t<primary_pkg>' for every desktop, applying release overrides.

    Used by `module_desktops installed` to detect whether any desktop is
    currently installed without spawning one Python process per desktop.
    The primary package is computed at the minimal tier — that is enough
    to identify "any tier of this DE is installed".
    """
    common = load_common(yaml_dir)
    for fname in sorted(os.listdir(yaml_dir)):
        if not fname.endswith(".yaml") or fname == "common.yaml":
            continue
        fpath = os.path.join(yaml_dir, fname)
        if not os.path.isfile(fpath):
            continue
        de_data = _load_yaml(fpath)
        if not de_data:
            continue

        de_pkgs = _gather_de_pkgs_at_tier(de_data, "minimal")
        release_data = _as_dict(_as_dict(de_data.get("releases")).get(release))
        release_removes = set(_as_list(release_data.get("packages_remove")))
        # release-block additions COULD contribute the primary if the DE has
        # an empty minimal tier (no DEs do today, but be tolerant)
        for pkg in _as_list(release_data.get("packages")):
            if pkg not in de_pkgs:
                de_pkgs.append(pkg)
        effective = [p for p in de_pkgs if p not in release_removes]
        if effective:
            name = fname[:-len(".yaml")]
            print(f"{name}\t{effective[0]}")


_VALID_STATUSES = {"supported", "community", "unsupported"}


def list_desktops(yaml_dir, release, arch, fmt="tsv", avail_filter="available", status_keep=None):
    """List desktops with availability + editorial status.

    Two independent axes are emitted per entry:
      - "status"    : editorial label from the DE's YAML (supported / community / unsupported).
      - "available" : computed bool — does the YAML declare this release+arch combo?

    avail_filter selects on the computed `available` axis only:
      - "available"   : only DEs whose YAML declares this release+arch (default)
      - "unavailable" : only DEs that do NOT declare this release+arch
      - "all"         : every DE, regardless of release+arch availability

    status_keep selects on the editorial `status` axis. It is either None
    (no filtering, keep all) or an iterable of status values to KEEP
    (e.g. ("supported","community") drops status=unsupported).
    """
    import json as jsonlib

    entries = []
    for fname in sorted(os.listdir(yaml_dir)):
        if not fname.endswith(".yaml") or fname == "common.yaml":
            continue
        fpath = os.path.join(yaml_dir, fname)
        if not os.path.isfile(fpath):
            continue  # skip directories like 'foo.yaml/' that would IsADirectoryError on open()
        de_data = _load_yaml(fpath)
        if not de_data:
            continue
        name = fname.replace(".yaml", "")
        status = de_data.get("status", "unsupported")
        desc = de_data.get("description", name)
        dm = de_data.get("display_manager", "lightdm")
        releases = _as_dict(de_data.get("releases"))
        release_data = _as_dict(releases.get(release))
        archs = _as_list(release_data.get("architectures"))
        available = arch in archs and release in releases

        entries.append({
            "name": name,
            "description": desc,
            "display_manager": dm,
            "status": status,
            "available": available,
            "architectures": archs,
        })

    if avail_filter == "available":
        entries = [e for e in entries if e["available"]]
    elif avail_filter == "unavailable":
        entries = [e for e in entries if not e["available"]]
    elif avail_filter != "all":
        print(f"Error: invalid --filter '{avail_filter}', must be available|unavailable|all", file=sys.stderr)
        sys.exit(1)

    if status_keep is not None:
        keep = set(status_keep)
        bad = keep - _VALID_STATUSES
        if bad:
            print(
                f"Error: invalid --status value(s) {sorted(bad)}, must be in "
                f"{sorted(_VALID_STATUSES)}",
                file=sys.stderr,
            )
            sys.exit(1)
        entries = [e for e in entries if e["status"] in keep]

    if fmt == "json":
        print(jsonlib.dumps(entries, indent=2))
    else:
        for e in entries:
            arch_str = " ".join(e["architectures"]) if e["architectures"] else "-"
            print(f"{e['name']}\t{e['status']}\t{'yes' if e['available'] else 'no'}\t{arch_str}")


def parse_all(yaml_dir, release, arch, tier):
    """Run parse_desktop for every desktop; skip the ones that fail."""
    import contextlib
    import io

    for fname in sorted(os.listdir(yaml_dir)):
        if not fname.endswith(".yaml") or fname == "common.yaml":
            continue
        name = fname[:-len(".yaml")]
        buf = io.StringIO()
        try:
            with contextlib.redirect_stdout(buf), contextlib.redirect_stderr(io.StringIO()):
                parse_desktop(yaml_dir, name, release, arch, tier)
        except (SystemExit, Exception):
            continue
        sys.stdout.write(f"{name}\0{buf.getvalue()}\0")


def _usage():
    prog = sys.argv[0]
    print(f"Usage: {prog} <yaml_dir> <de_name> <release> <arch> --tier <minimal|mid|full>", file=sys.stderr)
    print(f"       {prog} <yaml_dir> --list <release> <arch> [--filter <available|unavailable|all>] [--status <csv>]", file=sys.stderr)
    print(f"       {prog} <yaml_dir> --list-json <release> <arch> [--filter <available|unavailable|all>] [--status <csv>]", file=sys.stderr)
    print(f"       {prog} <yaml_dir> --primaries <release> <arch>", file=sys.stderr)
    print(f"       {prog} <yaml_dir> --all <release> <arch> --tier <minimal|mid|full>", file=sys.stderr)
    sys.exit(1)


if __name__ == "__main__":
    if len(sys.argv) < 4:
        _usage()

    yaml_dir = sys.argv[1]

    if sys.argv[2] in ("--list", "--list-json"):
        if len(sys.argv) < 5:
            _usage()
        fmt = "json" if sys.argv[2] == "--list-json" else "tsv"
        avail_filter = "available"
        status_keep = None
        # Optional flag pairs (order-independent): --filter <v>, --status <csv>.
        extra = sys.argv[5:]
        if len(extra) % 2 != 0:
            _usage()
        it = iter(extra)
        for flag in it:
            try:
                value = next(it)
            except StopIteration:
                _usage()
            if flag == "--filter":
                avail_filter = value
            elif flag == "--status":
                # comma-separated list; empty entries dropped.
                status_keep = [s.strip() for s in value.split(",") if s.strip()]
                if not status_keep:
                    _usage()
            else:
                _usage()
        list_desktops(yaml_dir, sys.argv[3], sys.argv[4], fmt=fmt,
                      avail_filter=avail_filter, status_keep=status_keep)
    elif sys.argv[2] == "--primaries":
        if len(sys.argv) < 5:
            _usage()
        list_primaries(yaml_dir, sys.argv[3], sys.argv[4])
    elif sys.argv[2] == "--all":
        if len(sys.argv) != 7 or sys.argv[5] != "--tier":
            _usage()
        _tiers_up_to(sys.argv[6])  # exits on an invalid tier
        parse_all(yaml_dir, sys.argv[3], sys.argv[4], sys.argv[6])
    else:
        # parse_desktop: yaml_dir de_name release arch --tier <tier>
        # The --tier flag is mandatory in the new schema.
        if len(sys.argv) != 7 or sys.argv[5] != "--tier":
            _usage()
        parse_desktop(yaml_dir, sys.argv[2], sys.argv[3], sys.argv[4], sys.argv[6])
