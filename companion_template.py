"""BeamNG.Earth - Traffic and AutoDrive fixes companion add-on.

Works both inside BeamNG.Earth's Add-ons menu (--run-addon with BNGEARTH_PARENT,
staying resident in a low-CPU wait loop while BeamNG.Earth runs so the status
badge remains 'running') and when launched directly on Windows or Linux
(launching the friendly 1-Click Install / Uninstall flow).
"""
import argparse
import base64
import hashlib
import importlib.util
import io
import json
import os
from pathlib import Path, PurePosixPath
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import uuid
import zipfile

VERSION = "__VERSION__"
BUNDLE = "__BUNDLE_ZIP_BASE64__"

_CHOICES = ("Apply fixes", "Restore original app")
_REPORT_CATEGORIES = ("autodrive", "traffic", "overtake", "routing", "other")
_ALLOWED_BUNDLE_ROOTS = ("resources", "payload", "tools")


def _is_supported_platform():
    return (
        os.name == "nt"
        or sys.platform.startswith("linux")
        or os.environ.get("BNE_ADF_ALLOW_NON_WINDOWS_TEST") == "1"
    )


def _pid_alive(pid):
    try:
        pid = int(pid or 0)
    except (TypeError, ValueError):
        return False
    if pid <= 0:
        return False
    if os.name == "nt":
        try:
            import ctypes
            k32 = ctypes.WinDLL("kernel32", use_last_error=True)
            handle = k32.OpenProcess(0x1000, False, pid)
            if not handle:
                return ctypes.get_last_error() == 5
            try:
                code = ctypes.c_uint32(0)
                if k32.GetExitCodeProcess(handle, ctypes.byref(code)):
                    return code.value == 259
                return True
            finally:
                k32.CloseHandle(handle)
        except Exception:
            return False
    proc_stat = Path(f"/proc/{pid}/stat")
    if proc_stat.exists():
        try:
            txt = proc_stat.read_text(encoding="utf-8", errors="replace")
            rparen = txt.rfind(")")
            if rparen > 0 and txt[rparen + 2:rparen + 3] == "Z":
                return False
        except OSError:
            pass
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OSError:
        return False


def _clean_host_env():
    """Build subprocess environment free of PyInstaller and BNGEARTH_PARENT overrides."""
    env = {
        k: v
        for k, v in os.environ.items()
        if not k.startswith(("_PYI_", "_MEIPASS"))
        and k not in ("PYTHONHOME", "PYTHONPATH", "TCL_LIBRARY", "TK_LIBRARY", "BNGEARTH_PARENT")
    }
    if "LD_LIBRARY_PATH_ORIG" in env:
        orig_ld = env.pop("LD_LIBRARY_PATH_ORIG")
        if orig_ld:
            env["LD_LIBRARY_PATH"] = orig_ld
        else:
            env.pop("LD_LIBRARY_PATH", None)
    elif getattr(sys, "frozen", False):
        env.pop("LD_LIBRARY_PATH", None)
    return env


def _find_posix_python():
    if not getattr(sys, "frozen", False) and sys.executable and Path(sys.executable).is_file():
        return [sys.executable, "-B"]
    env = _clean_host_env()
    for name in ("python3.12", "python3", "python"):
        cand = shutil.which(name, path=env.get("PATH"))
        if cand:
            return [cand, "-B"]
    return None


def atomic_json(path, value):
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + "." + uuid.uuid4().hex + ".tmp")
    tmp.write_text(json.dumps(value, indent=2), encoding="utf-8")
    os.replace(tmp, path)


def read_json(path, default=None):
    try:
        return json.loads(Path(path).read_text(encoding="utf-8-sig"))
    except FileNotFoundError:
        return {} if default is None else default


def unpack_bundle_tree(folder):
    folder = Path(folder)
    stamp_path = folder / ".bundle_sha256"
    bundle_sha = hashlib.sha256(BUNDLE.encode("ascii")).hexdigest()
    if (
        stamp_path.is_file()
        and (folder / "resources" / "patch_server.py").is_file()
        and stamp_path.read_text(encoding="utf-8", errors="replace").strip() == bundle_sha
    ):
        return folder

    folder.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(io.BytesIO(base64.b64decode(BUNDLE))) as archive:
        for member in archive.infolist():
            rel = PurePosixPath(member.filename)
            if rel.is_absolute() or ".." in rel.parts or not rel.parts:
                raise RuntimeError("Invalid entry in embedded bundle")
            if rel.parts[0] not in _ALLOWED_BUNDLE_ROOTS:
                raise RuntimeError("Unexpected top-level folder in embedded bundle")
            if member.is_dir():
                (folder / rel).mkdir(parents=True, exist_ok=True)
            else:
                dest = folder / rel
                dest.parent.mkdir(parents=True, exist_ok=True)
                tmp = dest.with_name(f"{dest.name}.{uuid.uuid4().hex[:8]}.tmp")
                tmp.write_bytes(archive.read(member.filename))
                os.replace(tmp, dest)
    tmp_stamp = stamp_path.with_name(f".bundle_sha256.{uuid.uuid4().hex[:8]}.tmp")
    tmp_stamp.write_text(bundle_sha + "\n", encoding="utf-8")
    os.replace(tmp_stamp, stamp_path)
    return folder


def unpack(folder):
    folder = unpack_bundle_tree(folder)
    patch_mod_path = folder / "resources" / "patch_server.py"
    spec = importlib.util.spec_from_file_location("_earth_adf_patch", patch_mod_path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def find_target():
    if getattr(sys, "frozen", False):
        appimage = os.environ.get("APPIMAGE", "").strip()
        if appimage and Path(appimage).exists():
            return Path(appimage).resolve()
        return Path(sys.executable).resolve()
    import apppaths
    cand = Path(apppaths.__file__).resolve().parent
    if (cand / "server" / "earthd.py").is_file():
        return cand
    if (cand.parent / "server" / "earthd.py").is_file():
        return cand.parent
    raise RuntimeError(
        "Could not find the source BeamNG.Earth installation. Start this add-on from BeamNG.Earth."
    )


def start_deferred(receipt_path, helper):
    helper_path = Path(helper)
    env = _clean_host_env()
    env.pop("BNGEARTH_PARENT", None)
    if os.name == "nt":
        ps1 = helper_path if helper_path.suffix.lower() == ".ps1" else (helper_path.parent / "deferred.ps1")
        command = "& '{}' -Receipt '{}'".format(
            str(ps1).replace("'", "''"),
            str(receipt_path).replace("'", "''"),
        )
        encoded = base64.b64encode(command.encode("utf-16le")).decode("ascii")
        tramp = subprocess.Popen(
            [
                os.environ.get("COMSPEC") or "cmd.exe",
                "/d",
                "/c",
                "start",
                "",
                "/b",
                "powershell.exe",
                "-NoProfile",
                "-NonInteractive",
                "-WindowStyle",
                "Hidden",
                "-ExecutionPolicy",
                "Bypass",
                "-EncodedCommand",
                encoded,
            ],
            cwd=tempfile.gettempdir(),
            env=env,
            creationflags=0x08000000 | 0x00000200,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        tramp.wait(timeout=5)
        return

    posix_helper = (
        helper_path
        if helper_path.name == "deferred_posix.py"
        else (helper_path.parent / "deferred_posix.py")
    )
    py_cmd = _find_posix_python()
    if py_cmd is None:
        raise RuntimeError("Python 3 is required on Linux to finalize the background swap.")
    subprocess.Popen(
        [*py_cmd, str(posix_helper), "--receipt", str(receipt_path)],
        cwd=tempfile.gettempdir(),
        env=env,
        start_new_session=True,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )


def _load_options_dict(folder, options_arg=None):
    if options_arg:
        cand = Path(options_arg)
        if cand.is_file():
            return read_json(cand, {}), cand
        return json.loads(options_arg), Path(folder) / "options.json"
    options_path = Path(folder) / "options.json"
    return read_json(options_path, {}), options_path


def setup(folder, script, target, parent_pid=0, notify=False, defer=True, options_arg=None):
    """Add-ons menu Start entry point (also exercised by integration tests)."""
    folder = Path(folder).resolve()
    script = Path(script).resolve()
    target = Path(target).resolve()

    installed_path = folder / "installed.json"
    installed = read_json(installed_path, {})
    if installed.get("file") != script.name or not script.is_file():
        raise RuntimeError("Install this add-on through BeamNG.Earth's Add-ons menu first, then click Start.")

    values, options_path = _load_options_dict(folder, options_arg=options_arg)
    apply_fixes = values.get("applyAutodriveFixes", True)
    enable_reporter = values.get("enableOneHotkeyReport", True)
    notify_fixed = values.get("notifyFixedReports", True)
    notify_updates = values.get("notifyAddonUpdates", True)
    report_cat = values.get("reportCategory", "autodrive")
    action = values.get("serverAction", "Apply fixes")

    if (
        type(apply_fixes) is not bool
        or type(enable_reporter) is not bool
        or type(notify_fixed) is not bool
        or type(notify_updates) is not bool
        or report_cat not in _REPORT_CATEGORIES
        or action not in _CHOICES
    ):
        raise RuntimeError("Saved add-on options are invalid. Click Reset on the Options tab and retry Start.")

    operation = "restore" if (action == "Restore original app" or (not apply_fixes and not enable_reporter)) else "install"
    control_path = folder / "control.json"
    status_path = folder / "patch-status.json"
    control = {
        "enabled": operation == "install",
        "modPath": str(script),
        "installedPath": str(installed_path),
        "optionsPath": str(options_path),
        "requestToken": uuid.uuid4().hex,
    }
    atomic_json(control_path, control)

    work = folder / f"_patch_{VERSION}"
    patcher = unpack(work)
    record = patcher.prepare(
        target,
        control_path,
        status_path,
        work / "payload",
        operation=operation,
        token=control["requestToken"],
        server_pid=parent_pid,
        apply_fixes=apply_fixes,
        enable_reporter=enable_reporter,
    )
    sync_fn = getattr(patcher, "sync_discovered_user_mods", None)
    if callable(sync_fn):
        try:
            sync_fn(
                work / "payload",
                folder,
                operation=operation,
                apply_fixes=apply_fixes,
                enable_reporter=enable_reporter,
                patch_tier=record.get("patchTier", getattr(patcher, "TIER_FULL_SOLVER", "full_solver")),
                target=target,
            )
        except Exception:
            pass
    if record["state"] == "pending":
        record.update(notify=bool(notify), companionPid=0)
        atomic_json(record["sidecar"], record)
        atomic_json(status_path, record)
        if defer:
            helper_file = (
                work / "resources" / "deferred.ps1"
                if os.name == "nt"
                else work / "resources" / "deferred_posix.py"
            )
            start_deferred(status_path, helper_file)
        print(
            "Traffic and AutoDrive fixes active in user mod folder and staged cleanly for next BeamNG.Earth launch.",
            flush=True,
        )
    else:
        print(record["message"], flush=True)
    return record


def _hold_resident_for_parent(parent_pid, addon_folder):
    """Stay alive with near-zero CPU while BeamNG.Earth (parent_pid) runs so Runner.running() stays True."""
    stop_event = threading.Event()

    def _on_signal(_signum, _frame):
        stop_event.set()

    for sig_name in ("SIGTERM", "SIGINT", "SIGBREAK"):
        sig = getattr(signal, sig_name, None)
        if sig is not None:
            try:
                signal.signal(sig, _on_signal)
            except (OSError, ValueError):
                pass

    addon_folder = Path(addon_folder).resolve()
    work = addon_folder / f"_patch_{VERSION}"
    patcher = None
    seen_mtimes = {}
    try:
        patcher = unpack(work)
    except Exception:
        patcher = None

    try:
        os.chdir(tempfile.gettempdir())
    except OSError:
        pass

    watch_ppid = os.getppid() if (os.name == "nt" and getattr(sys, "frozen", False)) else 0
    tick = 0
    while not stop_event.is_set():
        if not _pid_alive(parent_pid) or (watch_ppid and watch_ppid != parent_pid and not _pid_alive(watch_ppid)):
            break
        if patcher is not None and (tick % 4 == 0):
            try:
                opts, _ = _load_options_dict(addon_folder)
                if opts.get("serverAction", "Apply fixes") == "Apply fixes":
                    apply_fixes = bool(opts.get("applyAutodriveFixes", True))
                    enable_rep = bool(opts.get("enableOneHotkeyReport", True))
                    if apply_fixes or enable_rep:
                        needs_resync = False
                        for udir in patcher.discover_user_dirs():
                            gps_p = Path(udir) / "mods" / "unpacked" / "beamng_earth" / "lua/ge/extensions/beamngEarth/gps.lua"
                            if gps_p.is_file():
                                st = gps_p.stat()
                                sig_t = (st.st_mtime_ns, st.st_size)
                                key = str(gps_p)
                                if seen_mtimes.get(key) != sig_t:
                                    if not patcher._has_taf_marker(gps_p.read_bytes()):
                                        needs_resync = True
                                    seen_mtimes[key] = sig_t
                        if needs_resync:
                            patcher.sync_discovered_user_mods(
                                work / "payload",
                                addon_folder,
                                operation="install",
                                apply_fixes=apply_fixes,
                                enable_reporter=enable_rep,
                            )
                            for udir in patcher.discover_user_dirs():
                                gps_p = Path(udir) / "mods" / "unpacked" / "beamng_earth" / "lua/ge/extensions/beamngEarth/gps.lua"
                                if gps_p.is_file():
                                    st = gps_p.stat()
                                    seen_mtimes[str(gps_p)] = (st.st_mtime_ns, st.st_size)
            except Exception:
                pass
        tick += 1
        stop_event.wait(0.5)
    return 0


def _default_standalone_state_dir():
    override = os.environ.get("BNE_ADF_STATE_DIR")
    if override:
        return Path(override)
    if os.name == "nt":
        base = Path(os.environ.get("LOCALAPPDATA") or (Path.home() / "AppData" / "Local"))
    else:
        base = Path(os.environ.get("XDG_STATE_HOME") or (Path.home() / ".local" / "state"))
    return base / "BeamNG-Earth-Autodrive-Fixes"


def run_standalone(argv=None, runtime_dir=None):
    """Run the friendly 1-Click Install / Uninstall flow when launched outside BeamNG.Earth."""
    base_state = _default_standalone_state_dir()
    work = Path(runtime_dir) if runtime_dir else (Path(base_state) / f"_standalone_bundle_{VERSION}")
    unpack_bundle_tree(work)
    easy_setup_path = work / "tools" / "easy_setup.py"
    if not easy_setup_path.is_file():
        raise RuntimeError("Embedded installer is missing tools/easy_setup.py")
    spec = importlib.util.spec_from_file_location("_earth_adf_easy_setup", easy_setup_path)
    easy_mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(easy_mod)
    return easy_mod.main(list(argv) if argv is not None else [])


def main(argv=None):
    raw_argv = list(sys.argv[1:] if argv is None else argv)
    if not _is_supported_platform():
        print("This companion add-on supports Windows 10/11 and Linux x86_64.", file=sys.stderr)
        return 1

    parent = int(os.environ.get("BNGEARTH_PARENT", "0") or "0")
    parser = argparse.ArgumentParser(add_help=False)
    parser.add_argument("--options", default=None)
    parser.add_argument("--runtime-dir", default=None)
    known, remaining = parser.parse_known_args(raw_argv)

    script = Path(__file__).resolve()
    has_addon_install = (script.parent / "installed.json").is_file()
    if parent > 0 or (known.options is not None and has_addon_install):
        force_popup = (
            os.environ.get("BNE_ADF_FORCE_POPUP") == "1"
            or os.environ.get("BNE_FORCE_POPUP") == "1"
        )
        eff_notify = force_popup if parent > 0 else (os.environ.get("BNE_ADF_TEST_NO_PROMPT") != "1")
        try:
            record = setup(
                script.parent,
                script,
                find_target(),
                parent_pid=parent,
                notify=eff_notify,
                options_arg=known.options,
            )
            should_hold = (
                parent > 0
                and os.environ.get("BNE_COMPANION_NO_HOLD") != "1"
                and (
                    record.get("operation") == "install"
                    or record.get("state") == "installed"
                )
            )
            if should_hold:
                return _hold_resident_for_parent(parent, script.parent)
            return 0
        except Exception as error:
            try:
                atomic_json(
                    script.parent / "patch-status.json",
                    {"state": "error", "message": str(error), "version": VERSION},
                )
            except OSError:
                pass
            print(error, file=sys.stderr, flush=True)
            return 1

    return run_standalone(remaining, runtime_dir=known.runtime_dir)


if __name__ == "__main__":
    raise SystemExit(main())
