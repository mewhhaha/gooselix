#!/usr/bin/env python3
"""Install the pinned Linux build tools locally without changing the user's PATH."""
import hashlib
from pathlib import Path
import platform
import subprocess
import tempfile


TOOLS = Path(__file__).resolve().parents[1] / ".tools"
GOOSE = "v2026.6-35"
WTIME = "v0.18.59"


def install(repo, tag, asset, expected, binary):
    dest = TOOLS / asset
    if not (dest / binary).is_file():
        url = f"https://github.com/mewhhaha/{repo}/releases/download/{tag}/{asset}.tar.gz"
        with tempfile.TemporaryDirectory(dir=TOOLS) as temp:
            archive = Path(temp) / "download.tar.gz"
            root = Path(temp) / "extract"
            root.mkdir()
            print(f"Downloading {url}", flush=True)
            subprocess.run(["curl", "--fail", "--silent", "--show-error", "--location",
                            "--proto", "=https", "--retry", "3", "-o", archive, url],
                           check=True)
            digest = hashlib.sha256(archive.read_bytes()).hexdigest()
            if digest != expected:
                raise SystemExit(f"SHA256 mismatch for {asset}\nreceived {digest}")
            subprocess.run(["tar", "-xzf", archive, "-C", root], check=True)
            if not (root / binary).is_file():
                raise SystemExit(f"Missing {binary} in {asset}")
            root.rename(dest)
    link = TOOLS / "bin" / Path(binary).name
    if link.is_symlink():
        link.unlink()
    link.symlink_to(Path("..") / asset / binary)
    print(link.relative_to(TOOLS.parent), tag)


def main():
    if platform.system() != "Linux" or platform.machine() != "x86_64":
        raise SystemExit("The pinned goosew release is for Linux x86_64. "
                         "Use make with a compatible local goosew and wtime-aot, "
                         "or cross-compile from x86_64 with make ARCH=aarch64.")
    (TOOLS / "bin").mkdir(parents=True, exist_ok=True)
    asset = f"goose-to-wasm-{GOOSE}-linux-x64"
    install("goose-to-wasm", GOOSE, asset,
            "3031d5fd6b13976c18bf4c27ea1fca973a9f5c173fd15617305a548939081695",
            asset + "/bin/goosew")
    install("wtime", WTIME, f"wtime-aot-{WTIME}-x86_64-unknown-linux-gnu",
            "c3d6761af1bf893e35b3472561c90de052fa955bb7d544d31615cef5c7e2bdec",
            "wtime-aot")


if __name__ == "__main__":
    main()
