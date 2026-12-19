from pathlib import Path
from base64 import b64decode
import hashlib, zlib, json, shutil

def checked(path, digest):
    data = Path(path).read_bytes()
    if hashlib.sha256(data).hexdigest() != digest:
        raise ValueError(path)
    return data

dest = Path("publish")
dest.mkdir()
a = Path("stage/apk.part00").read_bytes() + Path("stage/apk.part01").read_bytes()
if hashlib.sha256(a).hexdigest() != "b1e97ff19a110ad8924481c8f813ed4472f4291d15895cda8447298e8d6aefae":
    raise ValueError("intermediate APK")
data = json.loads(zlib.decompress(b64decode(checked("release-parts.txt", "fe54d2a3a4e56526b99a221b3dd29d5b9c54be0d2d4c1a019cd2c55c60d87a43"))))
apk = "AllOne-v2.0.0.apk"
with (dest / apk).open("xb") as output:
    for header, start, end in data["parts"]:
        output.write(b64decode(header,validate=True))
        output.write(a[start:end])
files = {
    apk: "22c544488fb7cb7be51190ec65a06a6b0ae9c78d7ad9058dbd4d5d0c63b1cac7",
    "AllOne_Setup_v2.0.0.exe": "3c489440d8cd2ac1a71ffa6c990ad3c78a86abd753ad2ef3457455fbf3aec110",
    "AllOne-v2.0.0-Windows.zip": "021340f548a60497fe267a7ae396dd74ad06099226a6ff83a7d7e7e60147fb49",
}
for name, expected in files.items():
    if name != apk:
        shutil.copyfile(Path("stage")/name, dest/name)
    checked(dest/name, expected)
    sig = name+".sig"
    (dest/sig).write_text(data["sigs"][sig],encoding="ascii")
(dest/"SHA256SUMS.txt").write_bytes("".join(f"{h}  {name}\r\n" for name,h in files.items()).encode("ascii"))
