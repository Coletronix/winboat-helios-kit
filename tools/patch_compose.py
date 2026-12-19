#!/usr/bin/env python3
"""Add or remove the Helios GPU + Looking Glass settings in WinBoat's compose file.

The WinBoat app writes ~/.winboat/docker-compose.yml and keeps reading it, so
this only changes the parts Helios needs and leaves everything else alone.
Called by install.sh. It uses the system PyYAML when there is one; otherwise
install.sh fetches PyYAML's pure-Python source and points WINBOAT_HELIOS_PYLIB at it.
"""
import argparse
import json
import os
import sys

if os.environ.get("WINBOAT_HELIOS_PYLIB"):
    sys.path.insert(0, os.environ["WINBOAT_HELIOS_PYLIB"])
import yaml  # noqa: E402

MARK = "WINBOAT_HELIOS_KIT"

LG_ARGS = (
    "-object memory-backend-file,id=lgmem,mem-path={shm},size=128M,share=on "
    "-device ivshmem-plain,id=lgshm,memdev=lgmem,bus=pcie.0,addr=0x10 "
    "-spice addr=0.0.0.0,port=5930,disable-ticketing=on "
    "-device virtio-serial-pci,id=lgvser -chardev spicevmc,id=vdagent,name=vdagent "
    "-device virtserialport,chardev=vdagent,name=com.redhat.spice.0 "
    "-audiodev spice,id=lgaudio -device ich9-intel-hda,id=lgsound -device hda-duplex,audiodev=lgaudio"
)

NVIDIA_ENV = {
    "NVIDIA_DRIVER_CAPABILITIES": "graphics",
    "__NV_PRIME_RENDER_OFFLOAD": "1",
    "__EGL_VENDOR_LIBRARY_FILENAMES": "/usr/share/glvnd/egl_vendor.d/10_nvidia.json",
    "__GLX_VENDOR_LIBRARY_NAME": "nvidia",
    "__VK_LAYER_NV_optimus": "NVIDIA_only",
    "GBM_BACKEND": "nvidia-drm",
    "__GL_SHADER_DISK_CACHE": "1",
    "__GL_SHADER_DISK_CACHE_PATH": "/storage/nvcache",
    "__GL_SHADER_DISK_CACHE_SIZE": "10737418240",
    "__GL_SHADER_DISK_CACHE_SKIP_CLEANUP": "1",
    # NVIDIA caps DEVICE_LOCAL|HOST_VISIBLE memory at ~1.28GB per process.
    "VKR_HIDE_DEVICE_LOCAL_HOST_VISIBLE": "1",
}
MESA_ENV = {
    "MESA_SHADER_CACHE_DIR": "/storage/helios-shader-cache",
    "MESA_SHADER_CACHE_MAX_SIZE": "10G",
    "VKR_HIDE_DEVICE_LOCAL_HOST_VISIBLE": "0",
    # Integrated GPUs (all memory device-local and host-visible, e.g. non-LLC Intel):
    # report them like a discrete GPU so shared images get device-local memory.
    # No effect when the GPU has a device-local-only memory type.
    "VKR_UMA_SPLIT_HOST_VISIBLE": "1",
}
VENDOR_SELECT = {"amd": "radeon_icd*", "intel": "intel_icd*"}

HELIOS_KEYS = ["HELIOS", "HELIOS_BOOTSTRAP", "RENDERNODE", "HELIOS_HOSTMEM", "HELIOS_BLOB_LIMIT",
               "VKR_DEVICE_MEMORY_LIMIT_BYTES", "override_vram_size", "VK_LOADER_DRIVERS_SELECT", MARK]
ALL_KEYS = set(HELIOS_KEYS) | set(NVIDIA_ENV) | set(MESA_ENV)


class _Loader(yaml.SafeLoader):
    """YAML 1.2 booleans like Docker Compose: only true/false, so `restart: no` stays "no"."""


_Loader.yaml_implicit_resolvers = {
    ch: [(tag, rx) for tag, rx in resolvers if tag != "tag:yaml.org,2002:bool"]
    for ch, resolvers in yaml.SafeLoader.yaml_implicit_resolvers.items()
}
for _ch in "tTfF":
    _Loader.add_implicit_resolver(
        "tag:yaml.org,2002:bool",
        __import__("re").compile(r"^(?:true|True|TRUE|false|False|FALSE)$"), [_ch])


def load(path):
    with open(path) as f:
        return yaml.load(f, Loader=_Loader)


def save(path, data):
    # The compose file holds WinBoat's Windows password: keep its permissions (0600 if new).
    tmp = path + ".helios-tmp"
    try:
        mode = os.stat(path).st_mode & 0o777
    except OSError:
        mode = 0o600
    if os.path.exists(tmp):
        os.unlink(tmp)
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, mode)
    with os.fdopen(fd, "w") as f:
        yaml.safe_dump(data, f, sort_keys=False, default_flow_style=False, width=100000)
    os.chmod(tmp, mode)  # os.open's mode is filtered by the umask
    os.replace(tmp, path)


def svc(data):
    try:
        return data["services"]["windows"]
    except (KeyError, TypeError):
        sys.exit("error: this does not look like a WinBoat compose file (no services.windows)")


def env_of(s):
    env = s.get("environment")
    if isinstance(env, list):  # "KEY=value" list form -> map
        # A bare "KEY" passes the host's value through; in map form that is "KEY: null".
        env = dict(e.split("=", 1) if "=" in e else (e, None) for e in env)
    if env is None:
        env = {}
    s["environment"] = env
    return env


def csv_add(value, item):
    parts = [p.strip() for p in str(value or "").split(",") if p.strip()]
    if item not in parts:
        parts.append(item)
    return ",".join(parts)


def csv_remove(value, item):
    return ",".join(p.strip() for p in str(value or "").split(",") if p.strip() and p.strip() != item)


def is_shm_volume(v, shm):
    if isinstance(v, dict):
        return v.get("source") == shm
    return isinstance(v, str) and v.startswith(shm + ":")


def mark_of(env):
    try:
        m = json.loads(env.get(MARK) or "{}")
        return m if isinstance(m, dict) else {}
    except ValueError:
        return {}


def strip_lg_args(args, mark, shm):
    """Remove the Looking Glass QEMU arguments: exactly what apply() recorded, else today's string."""
    for lg in (mark.get("lg_args"), LG_ARGS.format(shm=mark.get("shm") or shm), LG_ARGS.format(shm=shm)):
        if lg and lg in args:
            args = args.replace(lg, "")
    return " ".join(args.split())


def drop_nvidia_reservation(s):
    """Remove deploy.resources.reservations.devices, pruning the parents it leaves empty."""
    dep = s.get("deploy")
    if not isinstance(dep, dict):
        if "deploy" in s and dep is None:
            del s["deploy"]
        return
    res = dep.get("resources")
    rsv = res.get("reservations") if isinstance(res, dict) else None
    if isinstance(rsv, dict):
        rsv.pop("devices", None)
        if not rsv:
            del res["reservations"]
    if isinstance(res, dict) and not res:
        del dep["resources"]
    if not dep:
        del s["deploy"]


def apply(a):
    data = load(a.compose)
    s = svc(data)
    env = env_of(s)

    mark = mark_of(env)
    if MARK not in env:
        mark = {"image": s.get("image", "")}
    s["image"] = a.image

    for k in list(env):
        if k in ALL_KEYS and k != MARK:
            del env[k]
    gib = max(4, -(-a.vram_mib // 1024) + 2)
    env.update({
        "HELIOS": "Y",
        "HELIOS_BOOTSTRAP": a.bootstrap,
        "RENDERNODE": a.render_node,
        "HELIOS_HOSTMEM": f"{gib}G",
        "HELIOS_BLOB_LIMIT": f"{gib}G",
        "VKR_DEVICE_MEMORY_LIMIT_BYTES": str(a.vram_mib * 1024 * 1024),
        "override_vram_size": str(a.vram_mib),
    })
    if a.vendor == "nvidia":
        env.update(NVIDIA_ENV)
    else:
        env.update(MESA_ENV)
        env["VK_LOADER_DRIVERS_SELECT"] = VENDOR_SELECT[a.vendor]

    env["HOST_PORTS"] = csv_add(env.get("HOST_PORTS"), "5930")
    args = strip_lg_args(str(env.get("ARGUMENTS") or ""), mark, a.shm)
    lg = LG_ARGS.format(shm=a.shm)
    if "id=lgmem" in args:
        print("warning: ARGUMENTS already has a Looking Glass memory device the kit did not add; leaving it",
              file=sys.stderr)
    else:
        args = (args + " " + lg).strip()
        mark["lg_args"] = lg
    env["ARGUMENTS"] = args
    old_shm = mark.get("shm")
    mark["shm"] = a.shm
    # QEMU runs with -rtc base=localtime, but the container's local time is UTC, so
    # Windows (which reads the clock as local time) boots hours off until a time sync
    # steps it back. Give the container the host's time zone unless one is set.
    if a.tz and (env.get("TZ") in (None, "") or env.get("TZ") == mark.get("tz")):
        env["TZ"] = a.tz
        mark["tz"] = a.tz
    env[MARK] = json.dumps(mark)

    ports = s.setdefault("ports", []) or []
    s["ports"] = [p for p in ports if not str(p).endswith(":5930/tcp")]
    s["ports"].append(f"127.0.0.1:{a.spice_port}:5930/tcp")

    vols = s.setdefault("volumes", []) or []
    s["volumes"] = [v for v in vols if not is_shm_volume(v, a.shm) and not (old_shm and is_shm_volume(v, old_shm))]
    s["volumes"].append({"type": "bind", "source": a.shm, "target": a.shm,
                         "bind": {"create_host_path": False}})

    devs = [d for d in (s.get("devices") or [])
            if not (str(d).startswith("/dev/dri/") or str(d).startswith("nvidia.com/gpu="))]
    devs.append(a.render_node)
    if a.vendor == "nvidia" and a.nvidia_cdi:
        devs.append(a.nvidia_cdi)
    s["devices"] = devs
    # A reservation from an earlier run (e.g. NVIDIA runtime, now CDI or another GPU) must go.
    drop_nvidia_reservation(s)
    if a.vendor == "nvidia" and not a.nvidia_cdi and a.nvidia_uuid:
        s["deploy"] = s.get("deploy") or {}
        res = s["deploy"]["resources"] = s["deploy"].get("resources") or {}
        rsv = res["reservations"] = res.get("reservations") or {}
        rsv["devices"] = [{"driver": "nvidia", "device_ids": [a.nvidia_uuid], "capabilities": ["gpu"]}]

    s.setdefault("stop_grace_period", "120s")
    save(a.compose, data)


def set_bootstrap(a):
    data = load(a.compose)
    env = env_of(svc(data))
    if env.get("HELIOS") != "Y":
        sys.exit("error: Helios is not enabled in this compose file")
    env["HELIOS_BOOTSTRAP"] = a.value
    save(a.compose, data)


def remove(a):
    data = load(a.compose)
    s = svc(data)
    env = env_of(s)
    if MARK not in env:
        sys.exit("error: this compose file was not changed by the Helios kit")
    mark = mark_of(env)
    old_image = mark.get("image") or "ghcr.io/dockur/windows:6.03"
    shm = mark.get("shm") or a.shm
    s["image"] = old_image
    for k in list(env):
        if k in ALL_KEYS:
            del env[k]
    if mark.get("tz") and env.get("TZ") == mark["tz"]:
        del env["TZ"]
    env["HOST_PORTS"] = csv_remove(env.get("HOST_PORTS"), "5930")
    env["ARGUMENTS"] = strip_lg_args(str(env.get("ARGUMENTS") or ""), mark, a.shm)
    if "id=lgmem" in env["ARGUMENTS"] or "-spice " in env["ARGUMENTS"]:
        # The stock image has no SPICE, so leftover Looking Glass arguments would stop QEMU.
        print("warning: ARGUMENTS still has Looking Glass/SPICE options the kit could not match; "
              "remove them by hand before starting WinBoat: " + env["ARGUMENTS"], file=sys.stderr)
    s["ports"] = [p for p in (s.get("ports") or []) if not str(p).endswith(":5930/tcp")]
    s["volumes"] = [v for v in (s.get("volumes") or []) if not is_shm_volume(v, shm) and not is_shm_volume(v, a.shm)]
    s["devices"] = [d for d in (s.get("devices") or [])
                    if not (str(d).startswith("/dev/dri/") or str(d).startswith("nvidia.com/gpu="))]
    drop_nvidia_reservation(s)
    save(a.compose, data)
    print(old_image)


def show(a):
    data = load(a.compose)
    s = svc(data)
    env = env_of(s)
    print(json.dumps({
        "image": s.get("image"),
        "container_name": s.get("container_name", "WinBoat"),
        "kit": MARK in env,
        "helios": env.get("HELIOS"),
        "bootstrap": env.get("HELIOS_BOOTSTRAP"),
        "render_node": env.get("RENDERNODE"),
        "vram_mib": env.get("override_vram_size"),
        "username": env.get("USERNAME"),
        "password": str(env.get("PASSWORD") or ""),
        "storage": vol_source(s, "/storage"),
        # WinBoat's home-folder share, \\host.lan\Data in Windows (absent if sharing is off).
        "shared": vol_source(s, "/shared"),
    }))


def vol_source(s, target):
    for v in s.get("volumes") or []:
        if isinstance(v, dict) and v.get("target") == target:
            return v.get("source")
        if isinstance(v, str):
            parts = v.split(":")
            if len(parts) >= 2 and parts[1] == target:
                return os.path.expanduser(os.path.expandvars(parts[0]))
    return None


def main():
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="cmd", required=True)
    ap = sub.add_parser("apply")
    ap.add_argument("--compose", required=True)
    ap.add_argument("--image", required=True)
    ap.add_argument("--vendor", choices=["amd", "intel", "nvidia"], required=True)
    ap.add_argument("--render-node", required=True)
    ap.add_argument("--vram-mib", type=int, required=True)
    ap.add_argument("--bootstrap", choices=["Y", "N"], default="Y")
    ap.add_argument("--nvidia-cdi", default="")
    ap.add_argument("--nvidia-uuid", default="")
    ap.add_argument("--shm", default="/dev/shm/looking-glass")
    ap.add_argument("--spice-port", type=int, default=5930)
    ap.add_argument("--tz", default="", help="time zone for the container (e.g. Europe/Berlin)")
    bp = sub.add_parser("set-bootstrap")
    bp.add_argument("--compose", required=True)
    bp.add_argument("--value", choices=["Y", "N"], required=True)
    rp = sub.add_parser("remove")
    rp.add_argument("--compose", required=True)
    rp.add_argument("--shm", default="/dev/shm/looking-glass")
    sp = sub.add_parser("show")
    sp.add_argument("--compose", required=True)
    a = p.parse_args()
    {"apply": apply, "set-bootstrap": set_bootstrap, "remove": remove, "show": show}[a.cmd](a)


if __name__ == "__main__":
    main()
