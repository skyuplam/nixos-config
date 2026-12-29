"""macOS command doubles scoped to the emulated filesystem of one case."""
import argparse
import fcntl
import json
import os
import pathlib
import plistlib
import re
import shutil
import socket
import subprocess
import stat
import sys
import time

work = pathlib.Path(os.environ["DARWIN_TEST_ROOT"])
mode = os.environ["DARWIN_TEST_CASE"]
program = pathlib.Path(sys.argv[0]).name
args = sys.argv[1:]
state_dir = os.environ.get("FIXTURE_STATE", "/var/lib/fleet-darwin")
vm_user = os.environ.get("FIXTURE_VM_USER", "fleet-vm")
vm_uid = {"vmctl-uid": 504, "relay-uid": 505}.get(mode, 550)
apfs = mode.startswith("apfs-")
key_slice = "disk3s1" if apfs else "disk1s1"
fixture_key = b"DISPOSABLE FIXTURE: OPENSSH PRIVATE KEY (not a key)\n"


def note(name, *, stream="events"):
    with (work / stream).open("a") as out:
        out.write(json.dumps([name, *args]) + "\n")


def inside(path):
    resolved = pathlib.Path(path).resolve()
    assert resolved.is_relative_to(work), (program, path)
    return resolved


if program == "id":
    if args == ["-u"]:
        print(0)
    elif args[:1] == ["-u"]:
        assert args == ["-u", vm_user]
        print(vm_uid)
    elif args[:1] == ["-Gn"]:
        print("staff admin" if mode == "admin" or args[1] == os.environ.get("FAKE_ADMIN_USER") else "staff")
elif program == "dscl":
    if args[:2] == [".", "-passwd"]:
        import base64
        assert len(args) == 4 and len(base64.b64decode(args[3], validate=True)) == 33
        # Observe independent generated passwords without logging either value.
        previous = work / "password-fingerprint"
        import hashlib
        fingerprint = hashlib.sha256(args[3].encode()).hexdigest()
        assert not previous.exists() or previous.read_text() != fingerprint
        previous.write_text(fingerprint)
        args = args[:-1]
        note("dscl")
        sys.exit(0)
    assert args == [".", "-list", "/Users", "UniqueID"]
    accounts = {"fleet-darwin-vmctl": 504, "fleet-darwin-relay": 505, vm_user: vm_uid}
    if mode == "uid-collision":
        accounts["collision-account"] = 504
    elif mode == "vm-uid-collision":
        accounts["collision-account"] = vm_uid
    elif mode == "wrong-uid":
        accounts["fleet-darwin-vmctl"] = 599
    for account, uid in accounts.items():
        print(account, uid)
elif program == "stat":
    assert args[:1] == ["-f"] and args[1] in ("%u %Lp", "%u:%Lp") and len(args) == 3
    file = pathlib.Path(args[2])
    # The fixture directory models the Darwin root. Ancestors above it are
    # actual Linux runner directories, not part of the modeled filesystem.
    permissions = stat.S_IMODE(file.stat().st_mode) if file.is_relative_to(work) else 0o755
    if mode == "node-mode" and file == work / "dev/disk1":
        permissions = 0o644
    uid = os.environ.get("FAKE_STAT_UID", "0") if str(file) == os.environ.get("FAKE_STAT_PATH") else "0"
    print(f"{uid}{' ' if args[1] == '%u %Lp' else ':'}{permissions:o}")
elif program == "ls":
    if args == ["-led", "."]:
        target = pathlib.Path.cwd()
    elif len(args) == 3 and args[:2] == ["-le", "--"]:
        target = pathlib.Path.cwd() / args[2]
    else:
        assert len(args) == 2 and args[0] == "-lde", args
        target = pathlib.Path(args[1])
    print("drwxr-xr-x root wheel")
    if mode == "acl-ancestor" and target == work / "var/lib":
        print(" 0: group:staff allow add_file")
    elif str(target) == os.environ.get("FAKE_ACL_PATH"):
        print(f" 0: group:staff {os.environ['FAKE_ACL_ACTION']} delete")
elif program == "lockf":
    assert args[:3] == ["-k", "-t", "40"]
    fd = os.open(inside(args[3]), os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    deadline = time.monotonic() + float(os.environ.get("FIXTURE_LOCK_WAIT", "5"))
    while True:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            break
        except BlockingIOError:
            if time.monotonic() >= deadline:
                print("fixture lockf: lock is held", file=sys.stderr)
                sys.exit(75)
            time.sleep(0.01)
    # The lock keeper owns the descriptor while its command runs. Inherit
    # the standard streams, but not the private lock descriptor.
    sys.exit(subprocess.run(args[4:], check=False).returncode)
elif program == "cp":
    assert len(args) == 3 and args[0] in {"--", "-R", "-cR"}
    if args[0] == "--":
        source = pathlib.Path(args[1]).resolve()
        dest = inside(args[2])
        assert source.is_relative_to(work) or source.is_relative_to(pathlib.Path("/nix/store"))
        assert source.is_file() and not pathlib.Path(args[1]).is_symlink()
        shutil.copyfile(source, dest)
        sys.exit(0)
    if args[0] == "-cR":
        note("clone")
        source, dest = map(inside, args[1:])
    else:
        source = pathlib.Path(os.environ["FIXTURE_RT_TREE"])
        assert args[1] == str(source) + "/."
        dest = inside(args[2])
    if source.is_dir():
        shutil.copytree(source, dest, symlinks=True, dirs_exist_ok=args[0] == "-R")
        if args[0] == "-R":
            # The store directories are immutable. Let the unprivileged Linux
            # fixture remove its copied directories as Darwin root would.
            for path, _, _ in os.walk(dest):
                d = inside(path)
                d.chmod(d.stat().st_mode | stat.S_IWUSR)
    else:
        shutil.copy2(source, dest, follow_symlinks=False)
elif program == "chown":
    note("chown", stream="ownership-events")
    for arg in args[2 if args[0] == "-R" else 1:]:
        inside(arg)
elif program == "install":
    note("install", stream="install-events")
    options = argparse.ArgumentParser()
    options.add_argument("-d", action="store_true")
    options.add_argument("-m", required=True, type=lambda s: int(s, 8))
    options.add_argument("-o", required=True)
    options.add_argument("-g", required=True)
    options.add_argument("paths", nargs="+")
    opt = options.parse_args(args)
    if opt.d:
        for path in opt.paths:
            dest = inside(path)
            dest.mkdir(parents=True, exist_ok=True)
            dest.chmod(opt.m)
    else:
        assert len(opt.paths) == 2
        dest = inside(opt.paths[-1])
        shutil.copyfile(opt.paths[0], dest)
        dest.chmod(opt.m)
elif program == "hdiutil":
    assert args[0] == "create" and "-srcfolder" in args
    source = inside(args[args.index("-srcfolder") + 1])
    dest = inside(args[args.index("-o") + 1] + ".cdr")
    volume = args[args.index("-volname") + 1]
    if volume == "FLEETRT":
        dest.write_bytes(b"fixture-runtime-image\0" + (source / "bin/bun").read_bytes())
    else:
        assert volume == "FLEETKEY"
        assert (source / "boot_id").is_file() and (source / "ssh_host_ed25519_key.pub").is_file()
        dest.touch()
elif program == "launchctl":
    note("launchctl")
    running = work / "launchctl-running"
    if args[0] == "bootstrap":
        plist = plistlib.loads(inside(args[2]).read_bytes())
        assert plist["UserName"] == vm_user
        assert plist["ProgramArguments"] == [f"{state_dir}/run/launch-vm.sh"]
        installed = inside(work / plist["ProgramArguments"][0].lstrip("/"))
        assert installed.read_bytes() == inside(work / "launch-vm").read_bytes()
        assert os.access(installed, os.X_OK)
        assert plist["KeepAlive"] is False and plist["RunAtLoad"] is False
        assert type(plist["ExitTimeOut"]) is int and plist["ExitTimeOut"] == 10
    if args[0] == "kickstart" and mode != "exit-during-boot":
        running.touch()
        sock_path = work / state_dir.lstrip("/") / "tart-home/vms/fleet-darwin-run/vsock-2222.sock"
        with socket.socket(socket.AF_UNIX) as server:
            server.bind(str(sock_path))
    if args[0] == "bootout":
        running.unlink(missing_ok=True)
    if args[0] == "print":
        if running.exists():
            print("state = running")
        else:
            sys.exit(1)
elif program == "sudo":
    note("sudo")
    if mode == "wrappers":
        sys.exit(0)  # Only record; never invoke an elevated helper.
    assert args[:3] == ["-n", "-u", vm_user]
    assert pathlib.Path(args[3]).name == "vsock-connect"
    assert args[4:6] == ["--banner", "1500"]
    assert inside(args[6]).is_socket()
    print("SSH-2.0-Fixture")
elif program == "net-sink-exec":
    note("net-sink-exec")
    inside(args[0])
    os.execv(args[0], args)
elif program == "tart":
    note("tart")
    args = [os.environ[v] for v in ("HOME", "TART_HOME", "TART_NO_AUTO_PRUNE")]
    note("tart-env")
elif program == "chmod":
    if args[:2] == ["-R", "-N"]:
        assert len(args) == 3
        inside(args[2])
        note("strip-acl")
    else:
        for path in args[(2 if args[0] == "-R" else 1):]:
            inside(path)
        os.execv(os.environ["REAL_CHMOD"], ["chmod", *args])
elif program == "mv":
    source, dest = map(inside, args[-2:])
    if mode == "failed-install" and source.name.startswith(".fleet-darwin-base.") and dest.name == "fleet-darwin-base":
        sys.exit(1)
    os.execv(os.environ["REAL_MV"], ["mv", *args])
elif program == "dseditgroup":
    assert args == ["-o", "read", "com.apple.access_ssh"]
    sys.exit(1)
elif program == "visudo":
    assert len(args) == 2 and args[0] == "-cf" and pathlib.Path(args[1]).is_file()
    note("visudo")
    sys.exit(1 if mode == "reject-sudoers" else 0)
elif program == "vsock-connect":
    assert len(args) == 1 and inside(args[0]).is_socket()
    note("vsock-connect")
elif program == "vsock-sshd-bridge":
    disk = work / "dev/rdisk1"
    if not disk.exists():
        disk = work / "dev/disk1"
    assert disk.read_bytes() == bytes(disk.stat().st_size), "bridge must not start before the disk has been wiped"
    assert not (work / "key-mount").exists()
    note("bridge")
elif program == "diskutil":
    if args == ["list", "-plist"]:
        partitions = [{"DeviceIdentifier": "disk2", "Partitions": [
            {"VolumeName": "FLEETRT", "DeviceIdentifier": "disk2s1"},
        ]}]
        if apfs:
            partitions.append({"DeviceIdentifier": "disk1", "Partitions": [
                {"Content": "Apple_APFS", "DeviceIdentifier": "disk1s2"},
            ]})
            volumes = [{"VolumeName": "FLEETKEY", "DeviceIdentifier": "disk3s1"}]
            stores = [{"DeviceIdentifier": "disk1s2"}]
            if mode == "apfs-no-store":
                stores = []
            elif mode == "apfs-two-stores":
                partitions.append({"DeviceIdentifier": "disk4", "Partitions": [
                    {"Content": "Apple_APFS", "DeviceIdentifier": "disk4s2"},
                ]})
                stores.append({"DeviceIdentifier": "disk4s2"})
            elif mode == "apfs-two-volumes":
                volumes.append({"VolumeName": "FLEETKEY", "DeviceIdentifier": "disk3s2"})
            partitions.append({"DeviceIdentifier": "disk3", "APFSVolumes": volumes, "APFSPhysicalStores": stores})
        else:
            partitions.append({"DeviceIdentifier": "disk1", "Partitions": [
                {"VolumeName": "FLEETKEY", "DeviceIdentifier": "disk1s1"},
            ]})
        print(json.dumps({"AllDisksAndPartitions": partitions}))
    else:
        note("diskutil")
        raise SystemExit(f"unexpected diskutil args: {args}")
elif program == "plutil":
    assert args == ["-convert", "json", "-o", "-", "-"]
    sys.stdout.write(sys.stdin.read())
elif program == "mount":
    key = work / "key-mount"
    runtime = work / "runtime-mount"
    if not args:
        if key.exists():
            print(f"/dev/{key_slice} on {key.read_text()} (apfs, read-only)")
        if runtime.exists() and mode != "missing-runtime":
            flags = "read-write" if mode == "writable-runtime" else "read-only"
            print(f"/dev/disk2s1 on {runtime.read_text()} (apfs, {flags})")
    else:
        assert len(args) == 6 and args[:4] == ["-t", "apfs", "-o", "rdonly,nobrowse"], args
        device, target = map(inside, args[4:])
        assert target.is_dir()
        note("mount")
        if device == work / "dev" / key_slice:
            # The disk double holds dummy bytes (not a private key). No SSH daemon uses them.
            (target / "ssh_host_ed25519_key").write_bytes(fixture_key)
            (target / "ssh_host_ed25519_key.pub").write_text("fixture public key\n")
            (target / "boot_id").write_text("fixture boot ID\n")
            key.write_text(str(target))
        else:
            assert device == work / "dev/disk2s1"
            runtime.write_text(str(target))
elif program == "umount":
    assert len(args) == 2 and args[0] == "-f", args
    target = inside(args[1])
    note("umount")
    for volume, device in (("key-mount", key_slice), ("runtime-mount", "disk2s1")):
        mounted = work / volume
        if not mounted.exists():
            continue
        point = inside(mounted.read_text())
        if target not in (point, work / "dev" / device):
            continue
        if volume == "key-mount":
            if mode == "unmount-key":
                sys.exit(1)
            for name in ("ssh_host_ed25519_key", "ssh_host_ed25519_key.pub", "boot_id"):
                (point / name).unlink(missing_ok=True)
            # Simulate the mount table still showing FLEETKEY despite a successful umount.
            if mode == "key-stays-mounted":
                sys.exit(0)
        mounted.unlink()
        break
    else:
        assert target.parent == work / "dev" and re.fullmatch(r"disk[0-9]+(?:s[0-9]+)*", target.name), args
elif program == "ifconfig":
    print("inet 127.0.0.1\ninet 169.254.10.11\ninet6 ::1\ninet6 fe80::1%lo0")
    if mode == "external-ipv4":
        print("inet 192.168.1.10")
    elif mode == "external-ipv6":
        print("inet6 2001:db8::1")
elif program == "netstat":
    assert args == ["-rn"], args
    sys.stdout.write((work / "routes").read_text())
elif program == "sync":
    assert not args  # A fixture needn't flush the host's buffers.
else:
    raise SystemExit("unexpected macOS command: " + program)
