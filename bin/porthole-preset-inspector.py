# platform: host-agnostic
"""Read Linux artifacts as data and draft Porthole developer presets."""

import argparse
from contextlib import contextmanager
import hashlib
import json
import os
from pathlib import Path, PurePosixPath
import re
import shlex
import shutil
import subprocess
import sys
import tarfile
import tempfile
from urllib.parse import urlsplit
from uuid import uuid4


SCHEMA = 1
ELF_LIMIT = 96
ELF_SIZE_LIMIT = 384 * 1024 * 1024
METADATA_LIMIT = 1024 * 1024
TOOLKITS = {
    "gtk2": r"libgtk(?:-x11)?-2",
    "gtk3": r"libgtk-3",
    "gtk4": r"libgtk-4",
    "qt4": r"libQtGui\.so\.4|libqtgui4",
    "qt5": r"libQt5(?:Widgets|Quick|Gui)",
    "qt6": r"libQt6(?:Widgets|Quick|Gui)",
    "gecko": r"(?:^|/)libxul\.so$",
    "electron": r"(?:^|/)resources/(?:app\.asar|electron\.asar)$",
    "java": r"(?:^|/)libjvm\.so$",
    "tk": r"libtk8",
    "fltk": r"libfltk",
    "wxgtk": r"libwx_gtk",
}
GTK = {"gtk2", "gtk3", "gtk4", "gecko", "wxgtk"}
QT = {"qt4", "qt5", "qt6"}
CHECKS = {
    "launch": (set(), "Launch with an empty profile and check that an application window appears."),
    "open-save": (GTK | QT | {"electron", "jetbrains", "java", "tk", "fltk"},
                  "Exercise a document Open and Save As. Check cancel, ownership and the returned Mac path."),
    "menus": (GTK | {"electron", "jetbrains"},
              "Open a top-level menu, change the active window and check that enabled states update."),
    "dialogs": (GTK | QT | {"electron", "jetbrains", "java", "tk", "fltk"},
                "Exercise a standard alert and a custom dialog. Verify owner, default button and cancel."),
    "notifications": (set(), "Trigger a background alert and check activation and dismissal."),
    "keyboard": (set(), "Exercise native shortcuts, text navigation and selection in an editable field."),
    "finder": (set(), "Exercise file reveal and Open in Folder from the app."),
    "devices": (set(), "Check input, output and camera in a flow that uses them."),
    "accessibility": (GTK, "Check focus, labels and actions in the app's important screens."),
}
OUTCOMES = {
    "native": "runtime-verified",
    "linux": "runtime-gap",
    "adapter-required": "needs-adapter",
    "unreproduced": "unknown",
}


def required_tool(*names):
    for name in names:
        location = shutil.which(name)
        if location:
            return location
    raise ValueError("install one of: " + ", ".join(names))


def digest(stream):
    result = hashlib.sha256()
    for block in iter(lambda: stream.read(1024 * 1024), b""):
        result.update(block)
    return result.hexdigest()


def file_digest(path):
    with path.open("rb") as stream:
        return digest(stream)


def safe_relative(name):
    path = PurePosixPath(name)
    if not path.is_absolute() and path.parts and ".." not in path.parts:
        return str(path)
    return None


def literal_path(value, absolute=False):
    return (re.fullmatch(r"[A-Za-z0-9_./+-]+", value)
            and value.startswith("/") == absolute and safe_relative(value.lstrip("/")) is not None
            and not value.startswith("-") and not value.endswith("/")
            and all(part != "." for part in value.split("/")))


def read_elf(path):
    tool = required_tool("llvm-readelf", "greadelf", "readelf")
    result = subprocess.run(
        [tool, "-W", "-h", "-l", "-d", "-V", str(path)],
        env={**os.environ, "LC_ALL": "C"}, capture_output=True, text=True, errors="replace",
        timeout=30,
    )
    if result.returncode:
        return {"error": result.stderr.strip()[:300].replace(str(path), "<ELF>") or "readelf failed"}
    output = result.stdout
    machine = re.search(r"^\s*Machine:\s*(.+)$", output, re.M)
    machine = machine[1].strip() if machine else "unknown"
    architecture = {
        "Advanced Micro Devices X86-64": "x86-64",
        "Intel 80386": "x86",
        "AArch64": "aarch64",
    }.get(machine, machine)
    interpreter = re.search(r"Requesting program interpreter:\s*([^]\r\n]+)", output)
    needs = output.partition("Version needs section")[2]
    return {
        "architecture": architecture,
        "interpreter": interpreter[1] if interpreter else None,
        "needed": sorted(set(re.findall(r"Shared library: \[([^]]+)\]", output))),
        "version_requirements": sorted(set(re.findall(r"\bName:\s*(\S+)", needs))),
    }


def metadata_fields(contents, desktop=False):
    fields = {}
    active = not desktop
    for line in contents.decode("utf-8", "replace").splitlines():
        if desktop and line.startswith("["):
            active = line == "[Desktop Entry]"
        delimiter = "=" if desktop else ":"
        if active and delimiter in line and not line.startswith(("#", " ", "\t")):
            key, value = line.split(delimiter, 1)
            fields.setdefault(key, value.strip())
    return fields


class ArtifactScan:
    def __init__(self):
        self.elf = []
        self.launchers = []
        self.toolkits = {}
        self.icons = set()
        self.executables = set()
        self.package = {}
        self.skipped_elf = 0

    def clue(self, value, source):
        for name, pattern in TOOLKITS.items():
            if re.search(pattern, value, re.I):
                self.toolkits.setdefault(name, set()).add(source)

    def record_file(self, name, size, stream, local_path=None):
        self.clue(name, name)
        magic = stream.read(4)
        if magic == b"\x7fELF":
            self.record_elf(name, size, stream, local_path, magic)
            return
        if name.endswith((".png", ".xpm")):
            self.icons.add(name)
            return
        if size <= METADATA_LIMIT and name.endswith(".desktop"):
            fields = metadata_fields(magic + stream.read(), desktop=True)
            if fields.get("Type") == "Application" and fields.get("Exec"):
                self.launchers.append({
                    "kind": "desktop", "path": name, "name": fields.get("Name"),
                    "command": fields["Exec"], "icon": fields.get("Icon"),
                    "hidden": fields.get("NoDisplay") == "true" or fields.get("Hidden") == "true",
                })
            return
        if size <= METADATA_LIMIT and PurePosixPath(name).name == "product-info.json":
            try:
                product = json.loads(magic + stream.read())
                for launch in product.get("launch", []):
                    if launch.get("os", "").lower() == "linux" and launch.get("arch") in ("amd64", "x86_64"):
                        self.toolkits.setdefault("jetbrains", set()).add(name)
                        self.launchers.append({
                            "kind": "vendor", "path": name, "name": product.get("name"),
                            "command": launch["launcherPath"], "icon": product.get("svgIconPath"),
                            "version": product.get("version"), "build": product.get("buildNumber"),
                            "java_executable": launch.get("javaExecutablePath"), "hidden": False,
                        })
            except (UnicodeError, ValueError, AttributeError, TypeError, KeyError):
                pass
            return


    def record_elf(self, name, size, stream, local_path, magic):
        if len(self.elf) >= ELF_LIMIT or size > ELF_SIZE_LIMIT:
            self.skipped_elf += 1
            return
        if local_path:
            elf = read_elf(local_path)
        else:
            with tempfile.NamedTemporaryFile() as item:
                item.write(magic)
                shutil.copyfileobj(stream, item)
                item.flush()
                elf = read_elf(Path(item.name))
        self.elf.append({"path": name, **elf})
        for library in elf.get("needed", []):
            self.clue(library, f"{name}: DT_NEEDED {library}")

    def resolve_icon(self, entry):
        icon = entry["icon"]
        if not isinstance(icon, str) or not icon:
            return None
        if entry["kind"] == "vendor":
            candidate = str(PurePosixPath(icon).with_suffix(".png"))
            return candidate if candidate in self.icons else None
        if icon.startswith("/"):
            return icon if icon[1:] in self.icons else None

        def rank(path):
            match = re.search(r"/(\d+)x\d+/apps/", path)
            return (int(match[1]) if match else 0, path)

        matches = [path for path in self.icons if path.startswith(("usr/share/icons/", "usr/share/pixmaps/"))
                   and PurePosixPath(path).stem == icon]
        return "/" + max(matches, key=rank) if matches else None

    def result(self, artifact):
        for launcher in self.launchers:
            launcher["icon_path"] = self.resolve_icon(launcher)
        checks = []
        for key, (toolkit_ids, instructions) in CHECKS.items():
            relevant = sorted(toolkit_ids & self.toolkits.keys())
            if key == "menus" and "jetbrains" in relevant:
                next_step = "Try the JetBrains live-menu plugin used by examples/clion.conf."
            elif key == "menus" and GTK.intersection(relevant):
                next_step = "Try MENU_PRODUCER=atspi with the exact app and verify live enabled states."
            elif key == "menus" and "electron" in relevant:
                next_step = "Check whether the app can use the Electron bridge loader or needs its own adapter."
            elif relevant:
                next_step = "Check the corresponding toolkit row in docs/native-ui-coverage.md."
            else:
                next_step = "Exercise the scenario in a disposable app profile."
            checks.append({
                "id": key, "status": "static-candidate" if relevant else "unknown",
                "toolkits": relevant, "scenario": instructions, "next_step": next_step,
            })
        return {
            "schema": SCHEMA,
            "artifact": artifact,
            "package": self.package or None,
            "launchers": sorted(self.launchers, key=lambda row: (row["hidden"], row["path"])),
            "elf": sorted(self.elf, key=lambda row: row["path"]),
            "elf_skipped": self.skipped_elf,
            "executables": sorted(self.executables),
            "toolkits": [{"id": key, "evidence": sorted(value)}
                         for key, value in sorted(self.toolkits.items())],
            "checks": checks,
        }


def drain(stream):
    while stream.read(1024 * 1024):
        pass


@contextmanager
def deb_member(path, ar, member):
    # Stream fixed ar members. Always reap both tools, including on a parse error.
    with subprocess.Popen([ar, "p", str(path), member], stdout=subprocess.PIPE) as archive:
        if member.endswith(".zst"):
            with subprocess.Popen([required_tool("zstd"), "-dc"], stdin=archive.stdout,
                                  stdout=subprocess.PIPE) as decoded:
                archive.stdout.close()
                yield decoded.stdout
                drain(decoded.stdout)
                if decoded.wait():
                    raise ValueError(f"unable to decompress Debian member {member}")
        else:
            yield archive.stdout
            drain(archive.stdout)
        if archive.wait():
            raise ValueError(f"unable to read Debian member {member}")


def scan_deb(path, scan):
    ar = required_tool("llvm-ar", "ar")
    members = subprocess.check_output([ar, "t", str(path)], text=True).splitlines()
    if "debian-binary" not in members:
        raise ValueError("missing Debian package version marker")
    for kind in ("control", "data"):
        candidates = [name for name in members
                      if re.fullmatch(rf"{kind}\.tar(?:\.(?:gz|xz|bz2|zst))?", name)]
        if len(candidates) != 1:
            raise ValueError(f"expected one supported {kind}.tar member")
        with deb_member(path, ar, candidates[0]) as stream:
            with tarfile.open(fileobj=stream, mode="r|*") as archive:
                for item in archive:
                    name = safe_relative(item.name)
                    if not item.isfile() or not name:
                        continue
                    if kind == "data":
                        scan.record_file(name, item.size, archive.extractfile(item))
                    elif name == "control" and item.size <= METADATA_LIMIT:
                        fields = metadata_fields(archive.extractfile(item).read())
                        scan.package = {key.lower(): fields[key] for key in (
                            "Package", "Version", "Architecture", "Depends", "Pre-Depends"
                        ) if key in fields}
                        for key in ("Depends", "Pre-Depends"):
                            for part in re.split(r"[,|]", fields.get(key, "")):
                                scan.clue(part, f"control {key}: {part.strip()}")
    if not scan.package.get("package"):
        raise ValueError("missing Debian control package metadata")


def raise_walk_error(error):
    raise error


def scan_tree(path, scan):
    fingerprint = hashlib.sha256()
    for parent, directories, files in os.walk(path, onerror=raise_walk_error):
        directories.sort()
        for entry in sorted(files + [name for name in directories if (Path(parent) / name).is_symlink()]):
            member = Path(parent) / entry
            name = member.relative_to(path).as_posix()
            if member.is_symlink():
                content = ["link", os.readlink(member)]
                try:
                    target = member.resolve(strict=True)
                    target.relative_to(path)
                    if target.is_file() and target.stat().st_mode & 0o111:
                        scan.executables.add(name)
                except (OSError, RuntimeError, ValueError):
                    pass
            elif member.is_file():
                info = member.stat()
                if info.st_mode & 0o111:
                    scan.executables.add(name)
                content = ["file", info.st_mode & 0o7777, file_digest(member)]
                with member.open("rb") as stream:
                    scan.record_file(name, info.st_size, stream, member)
            else:
                continue
            fingerprint.update(json.dumps([name, content], separators=(",", ":")).encode("ascii") + b"\n")
    return fingerprint.hexdigest()


def inspect(args):
    path = args.artifact.resolve(strict=True)
    scan = ArtifactScan()
    if path.is_dir():
        kind = "tree"
        sha256 = scan_tree(path, scan)
    elif path.is_file():
        with path.open("rb") as stream:
            magic = stream.read(8)
        if magic == b"!<arch>\n":
            kind = "deb"
            scan_deb(path, scan)
        elif magic.startswith(b"\x7fELF"):
            kind = "elf"
            with path.open("rb") as stream:
                scan.record_file(path.name, path.stat().st_size, stream, path)
        else:
            raise ValueError("expected an ELF, Debian package, or extracted Linux application directory")
        sha256 = file_digest(path)
    else:
        raise ValueError("expected a regular file or directory")
    write_json(scan.result({"kind": kind, "name": path.name, "sha256": sha256}), args.report)


def read_report(path):
    report = json.loads(path.read_text(encoding="utf-8"))
    if report.get("schema") != SCHEMA:
        raise ValueError("unsupported inspection report schema")
    return report


def write_json(data, path=None):
    result = json.dumps(data, indent=2, sort_keys=True) + "\n"
    if path:
        with path.open("x", encoding="utf-8") as stream:
            stream.write(result)
    else:
        sys.stdout.write(result)


def launcher_command(entry):
    if entry["kind"] == "vendor":
        return entry["command"]
    try:
        parts = shlex.split(entry["command"])
    except ValueError:
        return None
    if parts and all(part in ("%f", "%F", "%u", "%U") for part in parts[1:]):
        return parts[0]
    return None


def https_url(value):
    # The generator inserts this inside a Dockerfile shell single-quoted argument.
    if not re.fullmatch(r"https://[A-Za-z0-9._~:/?&=%+,-]+", value):
        return False
    parsed = urlsplit(value)
    return bool(parsed.hostname and not parsed.username and not parsed.fragment)


def draft_preset(args):
    report = read_report(args.input)
    package = report.get("package") or {}
    launchers = [item for item in report["launchers"] if not item["hidden"]]
    launcher = launchers[0] if len(launchers) == 1 else None
    pkg = package.get("package", "")
    name = args.name or (launcher or {}).get("name") or pkg
    slug = args.slug or pkg
    app_bin = args.app_bin
    tarball_bin = args.tarball_bin
    if launcher:
        command = launcher_command(launcher)
        if launcher["kind"] == "desktop":
            app_bin = app_bin or command
        else:
            tarball_bin = tarball_bin or command
            app_bin = app_bin or slug

    missing = []
    if not name or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9 .+_()-]{0,79}", name):
        missing.append("--name needs a plain display name safe for the generator templates")
    username = slug.replace("-", "_")
    if not re.fullmatch(r"[a-z][a-z0-9-]{0,30}", slug) or username == "root":
        missing.append("--slug needs a lowercase app ID starting with a letter")
    elif slug in {"bin", "porthole", "porthole-recover-watch"}:
        missing.append("--slug collides with a Porthole bundle path")
    if (not app_bin or not literal_path(app_bin, absolute=app_bin.startswith("/"))
            or ("/" in app_bin and not app_bin.startswith("/"))):
        missing.append("--app-bin needs a literal executable name or absolute Linux path")
    if not args.profile or not literal_path(args.profile):
        missing.append("--profile needs a reviewed path relative to the guest user's home")
    if not args.port or not 1024 <= args.port <= 65535:
        missing.append("--port needs a chosen port from 1024 through 65535")
    if not args.lifecycle:
        missing.append("--lifecycle must be chosen")
    if not args.update:
        missing.append("--update must be chosen")

    packages = []
    if args.source == "distro-apt":
        if not re.fullmatch(r"[a-z0-9][a-z0-9+.-]+", pkg):
            missing.append("distro-apt requires valid Debian package metadata")
        elif args.update == "pin":
            version = package.get("version", "")
            if re.fullmatch(r"[0-9A-Za-z.+:~\-]+", version):
                packages.append(f"{pkg}={version}")
            else:
                missing.append("pin requires a valid Debian package version")
        else:
            packages.append(pkg)
    elif args.source == "tarball":
        if args.update == "pin":
            missing.append("the current generator supports pin for apt packages only")
        if not args.tarball_url or not https_url(args.tarball_url):
            missing.append("--tarball-url needs a reviewed HTTPS URL")
        if not tarball_bin or not literal_path(tarball_bin):
            missing.append("--tarball-bin needs a launcher path relative to the vendor tree")
        elif (report["artifact"]["kind"] == "tree"
              and tarball_bin not in report["executables"]):
            missing.append("--tarball-bin must identify an executable in the inspected tree")
        if app_bin and "/" in app_bin:
            missing.append("a tarball --app-bin must name its PATH symlink")
    else:
        missing.append("--source needs a reviewed distro-apt or tarball source")
    if any(not re.fullmatch(r"[a-z0-9][a-z0-9+.-]+", dep) for dep in args.extra_package):
        missing.append("--extra-package accepts plain Debian package names")
    if report["artifact"]["kind"] == "elf":
        launch_paths = {report["artifact"]["name"]}
    elif args.source == "tarball":
        launch_paths = {tarball_bin, (launcher or {}).get("java_executable")}
    else:
        command = (app_bin or "").lstrip("/")
        launch_paths = {command, f"usr/bin/{command}"}
    selected_elf = [elf for elf in report["elf"] if elf["path"] in launch_paths]
    dynamic_elf = [elf for elf in report["elf"] if elf.get("interpreter")]
    architectures = {elf["architecture"] for elf in (selected_elf or dynamic_elf or report["elf"])
                     if elf.get("architecture")}

    x86 = {"x86-64", "x86"}
    incompatible_launch = selected_elf and bool(architectures - x86)
    if ((package.get("architecture") not in (None, "amd64", "all")) or incompatible_launch
            or (architectures and not architectures & x86)):
        missing.append("the inspected launch binaries need a compatible Linux x86 build")

    icon = (launcher or {}).get("icon_path")
    if icon and args.source == "tarball" and launcher["kind"] == "vendor":
        icon = f"/opt/{slug}/{icon}"
    icon = icon if icon and literal_path(icon, absolute=True) else ""
    values = {
        "APP": name, "PORT": args.port, "APP_BIN": app_bin, "USER": username or None,
        "DATADIR": f"/home/{username}/{args.profile}" if username and args.profile else None,
        "LIFECYCLE": args.lifecycle, "APT_PKGS": " ".join(packages),
        "EXTRA_PKGS": " ".join(args.extra_package),
        "UPDATE": args.update, "ICON_GLOB": icon,
    }
    if args.source == "tarball":
        values.update(TARBALL_URL=args.tarball_url, TARBALL_BIN=tarball_bin)
    args.out.mkdir(parents=True, exist_ok=False)
    conf = f"{slug}.conf" if not missing else None
    write_json({
        "schema": SCHEMA, "artifact": report["artifact"], "source": args.source,
        "preset": conf, "values": values, "decisions_needed": missing,
        "launchers": report["launchers"], "checks": report["checks"],
    }, args.out / "draft.json")
    if conf:
        assignments = "".join(f"{key}={shlex.quote(str(value))}\n" for key, value in values.items())
        (args.out / conf).write_text(
            "# Draft from porthole inspect. Review before materializing.\n" + assignments,
            encoding="utf-8",
        )
    print(args.out / (conf or "draft.json"))


AUTOMATED_SCENARIOS = {"launch", "menus"}


def remove_probe_container(docker, name):
    try:
        cleanup = subprocess.run([docker, "rm", "-fv", name], capture_output=True, timeout=15)
    except (OSError, subprocess.TimeoutExpired):
        return False
    return not cleanup.returncode or b"No such container" in cleanup.stderr


def run_guest_probe(args, report):
    if args.scenario not in AUTOMATED_SCENARIOS:
        raise ValueError("automated guest probes currently cover launch and menus")
    if args.observe or args.base or args.viewer or args.evidence or args.scope != "app":
        raise ValueError("use --image separately from manual observation options")
    if not args.app_bin or not literal_path(args.app_bin, absolute=args.app_bin.startswith("/")):
        raise ValueError("--image requires a reviewed --app-bin")
    if "/" in args.app_bin and not args.app_bin.startswith("/"):
        raise ValueError("--app-bin must use an absolute path or an executable name on PATH")
    if args.menu_label and args.scenario != "menus":
        raise ValueError("--menu-label requires the menus scenario")
    if not args.report or not args.report.parent.is_dir():
        raise ValueError("--image requires --report in an existing directory")
    if args.report.exists() or args.report.is_symlink():
        raise FileExistsError(f"report already exists: {args.report}")
    if not 2 <= args.timeout <= 120:
        raise ValueError("--timeout must be 2 through 120 seconds")

    docker = required_tool("docker")
    image = subprocess.check_output(
        [docker, "image", "inspect", "--format", "{{.Id}}", "--", args.image],
        text=True, timeout=15,
    ).strip()
    if not re.fullmatch(r"sha256:[0-9a-f]{64}", image):
        raise ValueError("Docker did not resolve the requested local image to a single image ID")

    package = report.get("package") or {}
    identity = [package["package"], package["version"]] if package.get("package") and package.get("version") else None
    config = {
        "scenario": args.scenario, "command": [args.app_bin, *args.app_arg],
        "menu_label": args.menu_label, "timeout": args.timeout, "package": identity,
    }
    script = Path(__file__).with_name("porthole-guest-probe.py").read_text(encoding="utf-8")
    name = "porthole-probe-" + uuid4().hex
    command = [
        docker, "run", "--rm", "--name", name, "--pull", "never", "--network", "none",
        "--read-only", "--cap-drop", "ALL", "--security-opt", "no-new-privileges",
        "--user", "1000:1000", "--tmpfs", "/tmp:exec,mode=1777", "--tmpfs", "/run:mode=1777",
        "--no-healthcheck", "--workdir", "/tmp",
        "--env", "HOME=/tmp/porthole-probe-home", "--env", "DISPLAY=:199",
        "--env", "XDG_CONFIG_HOME=/tmp/porthole-probe-home/config",
        "--env", "XDG_DATA_HOME=/tmp/porthole-probe-home/data",
        "--env", "XDG_CACHE_HOME=/tmp/porthole-probe-home/cache",
        "--env", "XDG_STATE_HOME=/tmp/porthole-probe-home/state",
        "--env", "XDG_RUNTIME_DIR=/tmp/porthole-probe-home/runtime",
        "-i", "--entrypoint", "/usr/bin/dbus-run-session",
        image, "--", "/usr/bin/python3", "-", json.dumps(config),
    ]
    try:
        result = subprocess.run(command, input=script, text=True, errors="replace",
                                capture_output=True, timeout=args.timeout + 15)
    except subprocess.TimeoutExpired:
        evidence = {"reason": "Docker exceeded the probe deadline"}
        if not remove_probe_container(docker, name):
            evidence["cleanup"] = f"could not confirm removal of {name}"
        result_data = {"outcome": "unreproduced", "evidence": evidence}
    except KeyboardInterrupt:
        if not remove_probe_container(docker, name):
            print(f"porthole probe: could not confirm removal of {name}", file=sys.stderr)
        raise
    else:
        if result.returncode:
            reason = result.stderr.strip().splitlines()[-1:] or [f"Docker exited with {result.returncode}"]
            result_data = {"outcome": "unreproduced", "evidence": {"reason": reason[0][:300]}}
        else:
            prefix = "PORTHOLE_PROBE_RESULT "
            records = [line[len(prefix):] for line in result.stdout.splitlines() if line.startswith(prefix)]
            if len(records) == 1:
                try:
                    result_data = json.loads(records[0])
                except ValueError:
                    result_data = None
            else:
                result_data = None
            if (not isinstance(result_data, dict)
                    or result_data.get("outcome") not in ("observed", "unreproduced", "identity-mismatch")
                    or not isinstance(result_data.get("evidence"), dict)):
                result_data = {"outcome": "unreproduced",
                               "evidence": {"reason": "guest probe did not return a valid result record"}}
    return {"scope": "guest", "image": image, "executable": args.app_bin,
            "menu_label": args.menu_label, "outcome": result_data["outcome"],
            "evidence": result_data["evidence"]}


def probe(args):
    report = read_report(args.input)
    check = next((item for item in report["checks"] if item["id"] == args.scenario), None)
    if check is None and args.scenario == "launch":
        check = {"id": "launch", "status": "unknown", "toolkits": [], "scenario": CHECKS["launch"][1]}
        report["checks"].insert(0, check)
    if check is None:
        raise ValueError(f"inspection report has no {args.scenario} scenario")
    if args.image:
        observation = run_guest_probe(args, report)
        check.setdefault("observations", []).append(observation)
        write_json(report, args.report)
        if args.require_observed and observation["outcome"] != "observed":
            raise ValueError(f"guest probe did not observe {args.scenario}; see {args.report}")
        return
    if args.app_bin or args.app_arg or args.menu_label or args.require_observed or args.timeout != 45:
        raise ValueError("guest probe options require --image")
    if not args.observe:
        print(check["scenario"])
        return
    if not all(value and value.strip() for value in (args.base, args.viewer, args.evidence)) or not args.report:
        raise ValueError("an observation requires --base, --viewer, --evidence and a new --report file")
    if args.scope == "app":
        check["status"] = OUTCOMES[args.observe]
    check.setdefault("observations", []).append({
        "scope": args.scope, "outcome": args.observe, "base": args.base,
        "viewer": args.viewer, "evidence": args.evidence,
    })
    write_json(report, args.report)


def main():
    parser = argparse.ArgumentParser(prog="porthole")
    commands = parser.add_subparsers(dest="command", required=True)
    inspection = commands.add_parser("inspect", help="report static evidence from a Linux artifact")
    inspection.add_argument("artifact", type=Path)
    inspection.add_argument("--report", type=Path, help="new output path (default: stdout)")
    inspection.set_defaults(run=inspect)

    draft = commands.add_parser("draft-preset", help="write a reviewable preset draft")
    draft.add_argument("input", type=Path)
    draft.add_argument("--out", required=True, type=Path, help="new output directory")
    draft.add_argument("--slug")
    draft.add_argument("--name")
    draft.add_argument("--app-bin")
    draft.add_argument("--source", choices=("distro-apt", "tarball"))
    draft.add_argument("--tarball-url")
    draft.add_argument("--tarball-bin")
    draft.add_argument("--extra-package", action="append", default=[])
    draft.add_argument("--profile", help="Linux profile directory relative to guest home")
    draft.add_argument("--port", type=int)
    draft.add_argument("--lifecycle", choices=("ondemand", "stayup"))
    draft.add_argument("--update", choices=("pin", "float"))
    draft.set_defaults(run=draft_preset)

    observed = commands.add_parser("probe", help="show a named runtime check or record its observed result")
    observed.add_argument("input", type=Path)
    observed.add_argument("--scenario", required=True, choices=CHECKS)
    observed.add_argument("--observe", choices=OUTCOMES)
    observed.add_argument("--scope", choices=("app", "toolkit"), default="app",
                          help="use toolkit for a fixture that did not exercise the app itself")
    observed.add_argument("--image", help="run an automated guest probe in this local Docker image")
    observed.add_argument("--app-bin", help="reviewed guest executable for --image")
    observed.add_argument("--app-arg", default=[], action="append", help="repeat for each guest argument")
    observed.add_argument("--menu-label", help="open this top-level menu instead of the first enabled submenu")
    observed.add_argument("--require-observed", action="store_true",
                          help="fail after saving the report if the automated check was not observed")
    observed.add_argument("--timeout", type=int, default=45, help="guest observation deadline in seconds")
    observed.add_argument("--base")
    observed.add_argument("--viewer")
    observed.add_argument("--evidence")
    observed.add_argument("--report", type=Path)
    observed.set_defaults(run=probe)
    args = parser.parse_args()
    try:
        args.run(args)
    except (OSError, ValueError, KeyError, TypeError, AttributeError, tarfile.TarError,
            subprocess.SubprocessError) as error:
        parser.exit(1, f"porthole {args.command}: {error}\n")


if __name__ == "__main__":
    main()
