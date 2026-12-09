import argparse
import os
from pathlib import Path
import runpy
import selectors
import signal
import subprocess
import tempfile
import time


PROMPT = b"root@linux:~# "


class Guest:
    def __init__(self, args):
        self.process = subprocess.Popen(
            args, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT, start_new_session=True,
        )
        self.selector = selectors.DefaultSelector()
        self.selector.register(self.process.stdout, selectors.EVENT_READ)
        self.pending = bytearray()

    def __enter__(self):
        return self

    def __exit__(self, kind, value, traceback):
        if self.process.poll() is None:
            os.killpg(self.process.pid, signal.SIGTERM)
            try:
                self.process.wait(3)
            except subprocess.TimeoutExpired:
                os.killpg(self.process.pid, signal.SIGKILL)
                self.process.wait()
        self.selector.close()
        self.process.stdin.close()
        self.process.stdout.close()

    def expect(self, marker, timeout=35):
        deadline = time.monotonic() + timeout
        while (position := self.pending.find(marker)) < 0:
            events = self.selector.select(max(0, deadline - time.monotonic()))
            if not events:
                raise AssertionError(f"timed out waiting for {marker!r}: {self.pending[-4096:]!r}")
            chunk = os.read(self.process.stdout.fileno(), 4096)
            if not chunk:
                raise AssertionError(f"QEMU exited waiting for {marker!r}: {self.pending[-4096:]!r}")
            self.pending.extend(chunk)
        result = bytes(self.pending[:position])
        del self.pending[:position + len(marker)]
        return result.replace(b"\r", b"")

    def send(self, command):
        self.process.stdin.write(command.encode() + b"\n")
        self.process.stdin.flush()

    def command(self, command, *expected):
        self.send(command)
        transcript = self.expect(PROMPT)
        output = transcript.partition(b"\n")[2]
        if b"trap " in output or any(fragment not in output for fragment in expected):
            raise AssertionError(f"{command!r}: expected {expected!r}, got {transcript!r}")
        return output

    def checked(self, command, *expected):
        return self.command(f"{command} && echo TEST-PASS", *expected, b"\nTEST-PASS\n" if expected else b"TEST-PASS\n")

    def shutdown(self):
        self.send("shutdown")
        if self.process.wait(10) != 0:
            raise AssertionError("QEMU did not shut down cleanly")


def exercise(guest, external, disk):
    guest.command("pwd", b"/usr/root\n")
    guest.checked("mkdir -p /tmp/port/sub")
    guest.checked("echo Hello > /tmp/port/one")
    guest.checked("echo Hello >> /tmp/port/one")
    guest.checked("cp /tmp/port/one /tmp/port/two")
    guest.checked("cmp /tmp/port/one /tmp/port/two")
    guest.command("cat /tmp/port/two | grep -Fi hello | uniq -c", b"2 Hello\n")
    guest.command("/usr/bin/grep -Fn Hello /tmp/port/two", b"1:Hello\n2:Hello\n")
    guest.command("head -n 1 /tmp/port/two | wc -lc", b"1 6 ")
    guest.command("tail -n 1 /tmp/port/two", b"Hello\n")
    guest.command("paste /tmp/port/one /tmp/port/two", b"Hello\tHello\n")
    guest.checked("dd if=/tmp/port/one of=/tmp/port/byte bs=1 count=1")
    guest.command("wc -c /tmp/port/byte", b"1 /tmp/port/byte\n")
    guest.command("basename /tmp/port/one", b"one\n")
    if not external:
        guest.command("basen\t /tmp/port/one", b"one\n")
        guest.checked("ln -s /tmp/port/sub /tmp/port/dir-link")
        guest.command("cd /tmp/port/dir-link; pwd; cd", b"/tmp/port/sub\n")
    guest.checked("ln -s absent /tmp/port/link")
    guest.checked("mv /tmp/port/link /tmp/port/moved")
    guest.command("readlink /tmp/port/moved", b"absent\n")
    guest.command("ls -lai /tmp/port", b"moved -> absent")
    guest.checked("chown 100:7 /tmp/port/two")
    guest.checked("chgrp 8 /tmp/port/two")
    guest.command("stat /tmp/port/two", b"uid=100 gid=8")
    guest.command("file /bin/sh", b"ZMAGIC a.out executable")
    guest.command("df", b"Free-inodes", b"/dev/ram")
    guest.command("false || echo \"status=$?\"", b"status=1\n")
    globbed = guest.command("echo /tmp/port/t?o '/tmp/port/*'", b"/tmp/port/two /tmp/port/*\n")
    if globbed != b"/tmp/port/two /tmp/port/*\n":
        raise AssertionError(f"unexpected wildcard output {globbed!r}")
    guest.checked("echo '#!/bin/sh' > /tmp/probe")
    guest.checked("echo 'echo shebang-ok' >> /tmp/probe")
    guest.checked("chmod 755 /tmp/probe")
    guest.command("/tmp/probe", b"shebang-ok\n")
    if disk:
        guest.checked("chmod 777 /tmp/port/sub")
        guest.checked("chmod 640 /tmp/port/one")
        guest.checked("chgrp 77 /tmp/port/one")
        guest.checked("chmod 600 /tmp/port/two")
        guest.checked("ln -s /one /tmp/port/inside")
        guest.checked("mount /dev/fd0 /mnt")
        guest.checked("/mnt/bin/sh", b"Terminal job control passed\n", b"ABI probe passed\n")
        guest.command("stat /tmp/port/sub/owned", b"uid=1000 gid=42")
        guest.checked("echo retained > /mnt/note")
        guest.checked("umount /dev/fd0")
        if not external:
            guest.checked("mount -r /dev/fd0 /mnt")
            guest.command("echo denied > /mnt/note", b"Read-only filesystem\n")
            guest.command("cat /mnt/note", b"retained\n")
            guest.checked("umount /dev/fd0")
    guest.checked("rm -r /tmp/port")
    guest.command("ls /tmp", b"probe\n")
    guest.shutdown()


def exercise_persistent_root(command, root, swap):
    page_size = 4096
    pages = 16384
    with swap.open("wb") as image:
        image.truncate(pages * page_size)
        image.write(bytes([0xfe]) + bytes([0xff]) * (pages // 8 - 1))
        image.seek(page_size - len(b"SWAP-SPACE"))
        image.write(b"SWAP-SPACE")
    boot = command + [f"ROOT_DISK={root}"]
    with Guest(boot + [f"SWAP_DISK={swap}", "QEMU_MEMORY=88M"]) as guest:
        startup = guest.expect(PROMPT)
        if f"swap enabled ({pages - 1} pages)".encode() not in startup:
            raise AssertionError(f"swap was not enabled: {startup[-4096:]!r}")
        guest.checked("echo raw-write > /dev/fd0")
        guest.checked("dd if=/dev/fd0 of=/tmp/raw bs=10 count=1")
        guest.command("cat /tmp/raw", b"raw-write\n")
        guest.checked("mount /dev/fd0 /mnt")
        guest.send("/mnt/bin/sh swap && echo TEST-PASS")
        output = guest.expect(PROMPT, timeout=90)
        if b"Swap probe passed\nTEST-PASS\n" not in output or b"trap " in output:
            raise AssertionError(f"swap probe failed: {output[-4096:]!r}; boot: {startup[-4096:]!r}")
        guest.checked("umount /dev/fd0")
        guest.checked("echo persistent-root > /tmp/ata-root")
        guest.shutdown()
    with swap.open("rb") as image:
        image.seek(page_size)
        if not any(image.read(page_size)):
            raise AssertionError("memory probe did not write a swap page")
    with Guest(boot) as guest:
        guest.expect(PROMPT)
        guest.command("cat /tmp/ata-root", b"persistent-root\n")
        guest.shutdown()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--reference", type=Path)
    parser.add_argument("make")
    args = parser.parse_args()
    reference = args.reference.resolve() if args.reference else None
    with tempfile.TemporaryDirectory(prefix="linux012-zig-") as directory:
        work = Path(directory)
        root = work / "root.img"
        data = work / "data.img"
        disks = ["ROOT_DISK=", "ROOT_IMAGE=", "DATA_DISK=", "SWAP_DISK="]
        command = [args.make, "--no-print-directory", "run", *disks]
        if reference:
            subprocess.run([args.make, "-C", reference, f"BUILD_DIR={work}", f"ROOT_IMAGE={root}", str(root)], check=True)
            probe_object = work / "probe.o"
            probe_binary = work / "probe.bin"
            probe_source = Path(__file__).with_name("abi_probe.s")
            subprocess.run(["as", "--32", "-o", probe_object, probe_source], check=True)
            subprocess.run(["objcopy", "-O", "binary", "-j", ".text", probe_object, probe_binary], check=True)
            make_disk = runpy.run_path(str(reference / "tools/mkroot.py"))["make_disk"]
            data.write_bytes(make_disk(probe_binary.read_bytes(), ("probe",)))
            command += [f"DATA_DISK={data}"]
        with Guest(command) as guest:
            guest.expect(PROMPT)
            exercise(guest, False, reference is not None)
        print("Zig root image passed", flush=True)
        if reference:
            with Guest(command + [f"ROOT_IMAGE={root}"]) as guest:
                guest.expect(PROMPT)
                with data.open("rb") as image:
                    image.seek(508)
                    if image.read(8) != b"\0\0ABCD\0\0":
                        raise AssertionError("unaligned block write was not persisted")
                guest.checked("mount /dev/fd0 /mnt")
                guest.command("cat /mnt/note", b"retained\n")
                guest.checked("umount /dev/fd0")
                exercise(guest, True, True)
            print("C reference root image passed", flush=True)
            exercise_persistent_root(command, root, work / "swap.img")
            print("ATA root persistence and paging through swap passed", flush=True)


if __name__ == "__main__":
    main()
