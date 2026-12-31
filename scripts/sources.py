import hashlib
import re
import subprocess
import sys
import tarfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from tempfile import TemporaryDirectory
from urllib.parse import quote

cache = Path(".build/sources")
dockerfile = Path("guest/Dockerfile").read_text()
alpine = re.search(r"FROM alpine:([\d.]+)@", dockerfile)[1]


def download(url, path, checksum=None):
    if not path.exists():
        path.parent.mkdir(parents=True, exist_ok=True)
        with TemporaryDirectory(dir=path.parent) as tmp:
            output = Path(tmp) / "download"
            subprocess.run(
                [
                    "curl",
                    "--http1.1",
                    "-fsL",
                    "--retry",
                    "2",
                    "--max-time",
                    "600",
                    "-o",
                    output,
                    url,
                ],
                check=True,
            )
            output.rename(path)
    if checksum:
        digest = hashlib.new({64: "sha256", 128: "sha512"}[len(checksum)])
        with path.open("rb") as stream:
            for chunk in iter(lambda: stream.read(1024 * 1024), b""):
                digest.update(chunk)
        if digest.hexdigest() != checksum:
            path.unlink()
            raise ValueError(f"Checksum mismatch for {url}")
    return path


def recipe(directory, name, commit):
    base = f"https://gitlab.alpinelinux.org/alpine/aports/-/archive/{commit}/aports-{commit}.tar.gz"
    for repo in ("main", "community"):
        try:
            return download(
                f"{base}?path={repo}%2F{name}", directory / f"{repo}.tar.gz"
            )
        except subprocess.CalledProcessError as error:
            if error.returncode != 22 or repo == "community":
                raise


def sources(package):
    name, commit = package
    if not re.fullmatch(r"[a-z0-9+_.-]+", name) or not re.fullmatch(
        r"[0-9a-f]{40}", commit
    ):
        raise ValueError(package)
    directory = cache / f"{name}-{commit}"
    archive = recipe(directory, name, commit)
    with tarfile.open(archive) as tar:
        files = {
            Path(m.name).name: tar.extractfile(m).read() for m in tar if m.isfile()
        }
    build = files["APKBUILD"].decode()
    checksums = re.findall(r'^([0-9a-f]{128}) +([^\s"]+)', build, re.MULTILINE)
    if not checksums and re.search(r"^source=.", build, re.MULTILINE):
        raise ValueError(f"Missing source checksums for {name}")
    paths = [archive]
    for checksum, filename in checksums:
        if filename in files:
            if hashlib.sha512(files[filename]).hexdigest() != checksum:
                raise ValueError(f"Checksum mismatch for {name}/{filename}")
        else:
            if Path(filename).name != filename or filename == "..":
                raise ValueError(filename)
            url = f"https://distfiles.alpinelinux.org/distfiles/v{alpine}/{quote(filename)}"
            paths.append(download(url, directory / filename, checksum))
    return paths


def collect(output):
    installed = Path(".build/guest/installed")
    packages = set()
    for record in installed.read_text().strip().split("\n\n"):
        fields = dict(
            line.split(":", 1)
            for line in record.splitlines()
            if line.startswith(("o:", "c:"))
        )
        packages.add((fields["o"], fields["c"]))
    kernel_hash, kernel = re.search(
        r"sha256:([a-f0-9]+) (https://cdn.kernel.org/\S+)", dockerfile
    ).groups()
    version = re.search(r"crun/releases/download/([\d.]+)/", dockerfile)[1]
    crun = f"https://github.com/containers/crun/releases/download/{version}/crun-{version}.tar.gz"
    crun_hash = "7ee9404fddd0def1ad6d2e9de9db0e0afb998a14919d9320447122611386b2bb"
    paths = [
        download(kernel, cache / Path(kernel).name, kernel_hash),
        download(crun, cache / Path(crun).name, crun_hash),
    ]
    with ThreadPoolExecutor(5) as pool:
        for files in pool.map(sources, sorted(packages)):
            paths.extend(files)
    output.parent.mkdir(exist_ok=True)
    with TemporaryDirectory(dir=output.parent) as tmp:
        project = Path(tmp) / "supalight.tar.gz"
        subprocess.run(
            ["git", "archive", "--prefix=supalight/", "-o", project, "HEAD"], check=True
        )
        bundle = Path(tmp) / output.name
        with tarfile.open(bundle, "w") as tar:
            tar.add(project, project.name)
            tar.add(installed, "alpine-installed")
            for path in paths:
                tar.add(path, path.relative_to(cache))
        bundle.replace(output)
    print(f"{output} includes {len(packages)} Alpine source packages")


if __name__ == "__main__":
    collect(Path(sys.argv[1]))
