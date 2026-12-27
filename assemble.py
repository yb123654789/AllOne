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
if hashlib.sha256(a).hexdigest() != "5529c558a1a697d508ce4396cad4abe54593ae224292fd9e653a29eeb84b156d":
    raise ValueError("intermediate APK")
data = json.loads(zlib.decompress(b64decode(checked("release-parts.txt", "5dd709eac8721eb42263a6040c5e380a82949c28cc335ef0b271009877383548"))))
apk = "AllOne-v2.1.0.apk"
with (dest / apk).open("xb") as output:
    for header, start, end in data["parts"]:
        output.write(b64decode(header,validate=True))
        output.write(a[start:end])
files = {
    apk: "f73da9820477e98e441c02385d200ff98c5285fe4d867ad6a1bd6eb46b927c46",
    "AllOne_Setup_v2.1.0.exe": "f07e801501bedd9414244657b8cc46a6a40a0f6d8ef49fe453952dac7a5cd955",
    "AllOne-v2.1.0-Windows.zip": "3c0ee92f7aede4ec1bdd4eaebca17a620b1fc8dfbf2b8f92414cc6ac56f4e1fa",
}
for name, expected in files.items():
    if name != apk:
        shutil.copyfile(Path("stage")/name, dest/name)
    checked(dest/name, expected)
    sig = name+".sig"
    (dest/sig).write_text(data["sigs"][sig],encoding="ascii")
(dest/"SHA256SUMS.txt").write_bytes("".join(f"{h}  {name}\r\n" for name,h in files.items()).encode("ascii"))
