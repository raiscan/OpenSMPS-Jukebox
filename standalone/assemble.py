# SPDX-License-Identifier: MIT
"""Assemble the independent Z80 driver and the matching 68000 program."""

from argparse import ArgumentParser
from pathlib import Path
import platform
import shutil
from subprocess import CalledProcessError, run
import tempfile

from .package import MusicError


ROOT = Path(__file__).resolve().parents[1]


def tools_dir():
    system = platform.system()
    machine = platform.machine().lower()
    if system == "Darwin":
        system = "Mac"
        if machine == "arm64":
            machine = "arm"
    elif system.endswith("BSD"):
        system = "BSD"
    if machine in ("amd64", "x64"):
        machine = "x86_64"
    if machine in ("i386", "i686"):
        machine = "x86"
    return ROOT / "build_tools" / f"{system}-{machine}"


def assemble(driver=True, tools=None):
    tools = (tools or tools_dir()).resolve()
    windows = platform.system() == "Windows"
    assembler = tools / ("asw.exe" if windows else "asl")
    converter = tools / ("p2bin.exe" if windows else "p2bin")
    if not assembler.is_file() or not converter.is_file():
        raise MusicError(f"No AS tools in {tools}. Supply --tools DIR")
    with tempfile.TemporaryDirectory(prefix="opensmps-") as tmp:
        work = Path(tmp)
        if driver:
            src = Path("driver/opensmps.asm")
            (work / "driver").mkdir()
            shutil.copyfile(ROOT / "standalone" / src, work / src)
            flags = ["-i", "driver"]
        else:
            (work / "Jukebox").mkdir()
            for name in ("jukebox.asm", "font.bin", "icons.bin"):
                shutil.copyfile(ROOT / "Jukebox" / name, work / "Jukebox" / name)
            src = Path("Jukebox/jukebox.asm")
            flags = ["-D", "OPENSMPS=1", "-i", "."]
        run([assembler, "-xx", "-n", "-q", "-A", "-U", *flags, src], cwd=work, check=True)
        run([converter, "-p=00" if driver else "-p=FF", src.with_suffix(".p"), "out.bin"],
            cwd=work, check=True)
        return (work / "out.bin").read_bytes()


def main():
    parser = ArgumentParser(description="Assemble OpenSMPS for the Mega Drive Z80.")
    parser.add_argument("output", type=Path, help="New file for the Z80 program")
    parser.add_argument("--tools", type=Path, help="Directory containing AS and p2bin")
    args = parser.parse_args()
    try:
        code = assemble(tools=args.tools)
        if not 0 < len(code) <= 8192 or any(code[0x1FF0:]):
            raise MusicError("Driver exceeds 8 KiB or overlaps the mailbox")
        with args.output.open("xb") as output:
            output.write(code)
        print(f"Wrote {len(code)} bytes to {args.output}")
    except (CalledProcessError, MusicError, OSError) as exc:
        parser.error(str(exc))


if __name__ == "__main__":
    main()
