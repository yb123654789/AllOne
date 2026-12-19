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
if hashlib.sha256(a).hexdigest() != "46b86153a9a440ee94519c2d10d65c9944961cc44ea638822f4172961d5927c5":
    raise ValueError("intermediate APK")
data = json.loads(zlib.decompress(b64decode(checked("release-parts.txt", "441cf6de12c127f0b8f82b1f8e53cabe7558553619d9a372aa2164eb9dbfd8f9"))))
apk = "AllOne-v2.0.1.apk"
with (dest / apk).open("xb") as output:
    for header, start, end in data["parts"]:
        output.write(b64decode(header,validate=True))
        output.write(a[start:end])
files = {
    apk: "f2f73efe6027a02e31ef24ebf740de2c1210b39e9b31e988bb29cc4b5bf0ec76",
    "AllOne_Setup_v2.0.1.exe": "6d0223c789d74dc8b3ba3cab5f0555da1922131d666dcb7dd0bdded9232c016e",
    "AllOne-v2.0.1-Windows.zip": "3bc57faa2742b89d8e5dffa76b9229f14154094c51f0594a982138b26424d26c",
}
for name, expected in files.items():
    if name != apk:
        shutil.copyfile(Path("stage")/name, dest/name)
    checked(dest/name, expected)
    sig = name+".sig"
    (dest/sig).write_text(data["sigs"][sig],encoding="ascii")
(dest/"SHA256SUMS.txt").write_bytes("".join(f"{h}  {name}\r\n" for name,h in files.items()).encode("ascii"))
