#!/usr/bin/env python3
"""Self-check: VideoModule.stopVideoRecording hook stays in the logging block and repairs old prologues."""
import pathlib
import re
import struct
import subprocess
import tempfile
import zipfile

ROOT = pathlib.Path(__file__).resolve().parent.parent
SRC = ROOT / "scripts" / "src"

STRINGS = [
    "Lcom/android/camera/module/VideoModule;",
    "Z", "Ljava/lang/Class;", "Ljava/lang/String;", "Ljava/lang/reflect/Method;",
    "Ljava/lang/Object;", "[Ljava/lang/Class;", "[Ljava/lang/Object;",
    "LG7/b;", "LG7/b$b;",
    "stopVideoRecording", "a", "ZoomManager", "b", "c", "d", "RECORDING_STOP",
    "LL", "LLL", "ZZ", "forName", "getMethod", "invoke",
]
SID = {s: i for i, s in enumerate(STRINGS)}


def uleb(v):
    out = bytearray()
    while True:
        x = v & 0x7F
        v >>= 7
        out.append(x | (0x80 if v else 0))
        if not v:
            return bytes(out)


def build_dex(old_prologue):
    types = [
        "Lcom/android/camera/module/VideoModule;", "Z", "Ljava/lang/Class;",
        "Ljava/lang/String;", "Ljava/lang/reflect/Method;", "Ljava/lang/Object;",
        "[Ljava/lang/Class;", "[Ljava/lang/Object;", "LG7/b;", "LG7/b$b;",
    ]
    tid = {t: i for i, t in enumerate(types)}
    buf = bytearray(112)
    buf[0:8] = b"dex\n035\0"

    def add(data, align=1):
        while len(buf) % align:
            buf.append(0)
        off = len(buf)
        buf.extend(data)
        return off

    str_offs = []
    for s in STRINGS:
        str_offs.append(add(uleb(len(s)) + s.encode() + b"\0"))

    protos = [
        ("ZZ", "Z", [tid["Z"]]),
        ("LL", "Ljava/lang/Class;", [tid["Ljava/lang/String;"]]),
        ("LLL", "Ljava/lang/reflect/Method;", [tid["Ljava/lang/String;"], tid["[Ljava/lang/Class;"]]),
        ("LLL", "Ljava/lang/Object;", [tid["Ljava/lang/Object;"], tid["[Ljava/lang/Object;"]]),
    ]
    tlist_offs = []
    for _, _, params in protos:
        data = struct.pack("<I", len(params)) + b"".join(struct.pack("<H", p) for p in params)
        tlist_offs.append(add(data + (b"\0\0" if len(params) % 2 else b""), 4))

    # type_lists must be 4-byte aligned; builder above aligned each add.
    str_ids_off = add(b"".join(struct.pack("<I", o) for o in str_offs), 4)
    type_ids_off = add(b"".join(struct.pack("<I", SID[t]) for t in types), 4)
    proto_ids_off = add(b"".join(
        struct.pack("<III", SID[shorty], tid[ret], tlist_offs[i])
        for i, (shorty, ret, _) in enumerate(protos)
    ), 4)

    field_ids_off = add(struct.pack("<HHI", tid["LG7/b$b;"], tid["LG7/b;"], SID["a"]), 4)

    # stopVideoRecording must be method index 0 for class_data.
    m_stop, m_fn, m_gm, m_in = range(4)
    methods = [
        (tid["Lcom/android/camera/module/VideoModule;"], SID["stopVideoRecording"], 0),
        (tid["Ljava/lang/Class;"], SID["forName"], 1),
        (tid["Ljava/lang/Class;"], SID["getMethod"], 2),
        (tid["Ljava/lang/reflect/Method;"], SID["invoke"], 3),
    ]
    meth_ids_off = add(b"".join(struct.pack("<HHI", c, p, n) for c, n, p in methods), 4)

    clen_units = 0x100
    code = bytearray(b"\0\0" * clen_units)
    code[0:6] = bytes.fromhex("121013010900")
    if old_prologue:
        code[6:10] = bytes.fromhex("380b1c00")
        code[10:12] = bytes.fromhex("1a02")
        code[12:14] = struct.pack("<H", SID["ZoomManager"])
        code[14:16] = bytes.fromhex("7110")
        code[16:18] = struct.pack("<H", m_fn)
        code[18:20] = struct.pack("<H", 2)
    else:
        code[6:10] = bytes([0x62, 0x02]) + struct.pack("<H", 0)
    sig = bytes.fromhex("7100213400000c055257529f")
    code[0xF6:0xF6 + len(sig)] = sig
    code[0x14C:0x150] = bytes([0x1A, 0x05]) + struct.pack("<H", SID["RECORDING_STOP"])

    code_off = add(struct.pack("<HHHHII", 12, 2, 5, 0, 0, clen_units) + code, 4)
    class_data = uleb(0) + uleb(0) + uleb(1) + uleb(0) + uleb(m_stop) + uleb(1) + uleb(code_off)
    class_data_off = add(class_data)
    class_defs_off = add(struct.pack("<IIIIIIII", tid["Lcom/android/camera/module/VideoModule;"],
                                     1, 0xFFFFFFFF, 0, 0xFFFFFFFF, 0, class_data_off, 0), 4)

    struct.pack_into("<I", buf, 56, len(STRINGS)); struct.pack_into("<I", buf, 60, str_ids_off)
    struct.pack_into("<I", buf, 64, len(types)); struct.pack_into("<I", buf, 68, type_ids_off)
    struct.pack_into("<I", buf, 72, len(protos)); struct.pack_into("<I", buf, 76, proto_ids_off)
    struct.pack_into("<I", buf, 80, 1); struct.pack_into("<I", buf, 84, field_ids_off)
    struct.pack_into("<I", buf, 88, len(methods)); struct.pack_into("<I", buf, 92, meth_ids_off)
    struct.pack_into("<I", buf, 96, 1); struct.pack_into("<I", buf, 100, class_defs_off)
    return bytes(buf), code_off + 16


def main():
    with tempfile.TemporaryDirectory(prefix="garnet-hook-") as td:
        tmp = pathlib.Path(td)
        driver = tmp / "driver.c"
        driver.write_text(
            '#include "patcher.h"\n'
            "#include <stdio.h>\n"
            "#include <string.h>\n"
            "int main(int argc, char **argv) {\n"
            "  if (argc >= 4 && strcmp(argv[1], \"apk\") == 0) return cmd_patch_apk(argv[2], argv[3], 0);\n"
            "  size_t sz = 0; int hooked = 0;\n"
            "  uint8_t *b = read_file_all(argv[1], &sz);\n"
            "  if (!b) return 2;\n"
            "  int e = apply_video_flip_patches(b, sz, &hooked);\n"
            "  if (write_file_all(argv[2], b, sz)) return 3;\n"
            "  printf(\"%d %d\\n\", e, hooked); return 0;\n"
            "}\n"
        )
        srcs = [str(p) for p in sorted(SRC.glob("*.c")) if p.name != "main.c"]
        exe = tmp / "driver"
        subprocess.check_call(["cc", "-O0", "-fno-builtin", f"-I{SRC}", *srcs, str(driver), "-o", str(exe)])

        def run(data):
            inp, out = tmp / "in.dex", tmp / "out.dex"
            inp.write_bytes(data)
            r = subprocess.check_output([str(exe), str(inp), str(out)], text=True).strip()
            return out.read_bytes(), r

        def check(data, base, old):
            patched, status = run(data)
            assert patched[:base] == data[:base], "DEX tables modified"
            if old:
                assert patched[base:base + 6] == data[base:base + 6]
                assert patched[base + 6:base + 10] == bytes([0x62, 0x02, 0x00, 0x00]), "old prologue not repaired"
                assert patched[base + 10:base + 98] == b"\0" * 88, "old prologue tail not cleared"
            else:
                assert patched[base:base + 0xF6] == data[base:base + 0xF6], "stock prologue modified"
            assert patched[base + 0xF6:base + 0xFA] == bytes.fromhex("380b2b00"), "hook branch/register mismatch"
            assert patched[base + 0xFA + 52:base + 0x14C] == b"\0" * (0x14C - 0xFA - 52), "hook block padding wrong"
            assert patched[base + 0x14C:] == data[base + 0x14C:], "hook overwrote data past RECORDING_STOP"
            assert status.endswith(" 1"), f"hook not reported: {status}"
            again, status2 = run(patched)
            assert again == patched and status2 == "0 0", f"patch not idempotent: {status2}"

        stock, base = build_dex(False)
        check(stock, base, old=False)
        old, base = build_dex(True)
        check(old, base, old=True)

        # Upgrading over an already module-patched APK must re-patch, not fall back to SKIP.
        hdr = (SRC / "zoom_smoother_dex.h").read_text()
        first32 = bytes(int(x, 16) for x in re.findall(r"0x[0-9A-Fa-f]{2}", hdr.split("};", 1)[0])[:32])
        marker_len = int(re.search(r"ZOOM_SMOOTHER_DEX_LEN\s*=\s*(\d+)", hdr).group(1))
        marker = first32 + b"\0" * (marker_len - len(first32))

        def run_apk(with_marker):
            src_apk, dst_apk = tmp / "in.apk", tmp / "out.apk"
            dst_apk.unlink(missing_ok=True)
            with zipfile.ZipFile(src_apk, "w", compression=zipfile.ZIP_STORED) as zf:
                zf.writestr("classes2.dex", old)
                if with_marker:
                    zf.writestr("classes99.dex", marker)
            r = subprocess.run([str(exe), "apk", str(src_apk), str(dst_apk)], capture_output=True, text=True)
            return r.returncode, dst_apk

        rc, out = run_apk(True)
        assert rc == 0 and out.exists(), f"already-patched APK rejected: rc={rc}"
        with zipfile.ZipFile(out) as zf:
            patched = zf.read("classes2.dex")
        assert patched[base + 6:base + 10] == bytes([0x62, 0x02, 0x00, 0x00]), "APK prologue not repaired"
        assert patched[base + 0xF6:base + 0xFA] == bytes.fromhex("380b2b00"), "APK hook not applied"
        rc, _ = run_apk(False)
        assert rc == 3, f"incompatible APK must still be rejected, got rc={rc}"
    print("[OK] VideoModule stopVideoRecording hook self-check passed")


if __name__ == "__main__":
    main()
