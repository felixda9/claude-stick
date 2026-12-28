"""Write pi/layouts.json: which keys type which character, for each keyboard layout.
Read straight from the layout files that come with Windows, so run it on 64-bit Windows."""
import ctypes as C
import json
import os

LAYOUTS = {"us": "kbdus", "us-intl": "kbdusx", "uk": "kbduk", "fr": "kbdfr", "fr-ca": "kbdca", "ca-multi": "kbdcan", "fr-be": "kbdbe",
           "fr-ch": "kbdsf", "de-ch": "kbdsg", "de": "kbdgr", "es": "kbdsp", "es-latam": "kbdla", "it": "kbdit", "pt": "kbdpo",
           "pt-br": "kbdbr", "nl": "kbdne", "sv": "kbdsw", "no": "kbdno", "da": "kbdda", "fi": "kbdfi", "pl": "kbdpl1"}
# Windows layout ids, so the helper can say which one the computer uses
IDS = {"00000409": "us", "00020409": "us-intl", "00000809": "uk", "0000040c": "fr", "00001009": "fr-ca", "00011009": "ca-multi",
       "0000080c": "fr-be", "00000813": "fr-be", "0000100c": "fr-ch", "00000807": "de-ch", "00000407": "de", "0000040a": "es",
       "0000080a": "es-latam", "00000410": "it", "00000816": "pt", "00000416": "pt-br", "00000413": "nl", "0000041d": "sv",
       "00000414": "no", "00000406": "da", "0000040b": "fi", "00000415": "pl"}

# PC scan code -> USB key code
HID = {}
for start, codes in ((0x02, list(range(30, 40)) + [45, 46]), (0x10, [20, 26, 8, 21, 23, 28, 24, 12, 18, 19, 47, 48]),
                     (0x1E, [4, 22, 7, 9, 10, 11, 13, 14, 15, 51, 52, 53]), (0x2B, [49, 29, 27, 6, 25, 5, 17, 16, 54, 55, 56]),
                     (0x39, [44]), (0x56, [100]), (0x73, [135]), (0x7E, [133])):
    HID.update({start + i: c for i, c in enumerate(codes)})
SHIFT, CTRL, ALT = 1, 2, 4
USB = {0: 0, SHIFT: 2, CTRL | ALT: 64, SHIFT | CTRL | ALT: 66}  # AltGr is the right Alt key
DEAD, LIGATURE, NONE = 0xF001, 0xF002, 0xF000


class ToBit(C.Structure): _fields_ = [("vk", C.c_ubyte), ("bits", C.c_ubyte)]
class Modifiers(C.Structure): _fields_ = [("map", C.POINTER(ToBit)), ("max", C.c_ushort), ("num", C.c_ubyte * 64)]
class CharTable(C.Structure): _fields_ = [("rows", C.c_void_p), ("n", C.c_ubyte), ("size", C.c_ubyte)]
class DeadKey(C.Structure): _fields_ = [("both", C.c_uint32), ("char", C.c_ushort), ("flags", C.c_ushort)]
class Tables(C.Structure):
    _fields_ = [("mods", C.POINTER(Modifiers)), ("chars", C.POINTER(CharTable)), ("dead", C.POINTER(DeadKey)), ("names", C.c_void_p),
                ("names_ext", C.c_void_p), ("names_dead", C.c_void_p), ("vsc", C.POINTER(C.c_ushort)), ("vsc_n", C.c_ubyte)]


def read(name):
    dll = C.WinDLL(os.path.join(os.environ["SystemRoot"], "System32", name + ".dll"))
    dll.KbdLayerDescriptor.restype = C.POINTER(Tables)
    t = dll.KbdLayerDescriptor().contents
    key = {}
    for sc in range(t.vsc_n):
        if sc in HID:
            key.setdefault(t.vsc[sc] & 0xFF, HID[sc])
    m = t.mods.contents
    column = {m.num[bits]: usb for bits, usb in USB.items() if bits <= m.max and m.num[bits] != 15}
    direct, dead = {}, {}

    def better(table, ch, how):
        if ch not in table or bin(how[0]).count("1") < bin(table[ch][0]).count("1"):
            table[ch] = how

    i = 0
    while t.chars[i].rows:
        c, at, last = t.chars[i], t.chars[i].rows, None
        while C.c_ubyte.from_address(at).value:
            vk = C.c_ubyte.from_address(at).value
            row = (C.c_ushort * c.n).from_address(at + 2)
            hid = last if vk == 0xFF else key.get(vk)   # 0xFF: the row above has dead keys, listed here
            for n, ch in enumerate(row):
                if hid is None or n not in column or ch in (NONE, LIGATURE):
                    continue
                if vk == 0xFF:
                    better(dead, chr(ch), [column[n], hid])
                elif ch != DEAD and (ch >= 32 and ch != 127):
                    better(direct, chr(ch), [column[n], hid])
            last, at = hid, at + c.size
        i += 1
    direct[" "] = [0, 44]
    out = {ch: [how] for ch, how in direct.items()}
    i = 0
    while t.dead and t.dead[i].both:
        d, i = t.dead[i], i + 1
        accent, base, ch = chr(d.both >> 16), chr(d.both & 0xFFFF), chr(d.char)
        if ch not in out and not d.flags & 1 and accent in dead and base in direct:
            out[ch] = [dead[accent], direct[base]]
    return out


if __name__ == "__main__":
    here = os.path.dirname(os.path.abspath(__file__))
    layouts = {name: read(dll) for name, dll in LAYOUTS.items()}
    with open(os.path.join(here, "..", "pi", "layouts.json"), "w", encoding="utf-8", newline="\n") as f:
        f.write('{"ids": %s,\n "layouts": {\n' % json.dumps(IDS))
        f.write(",\n".join('  "%s": %s' % (n, json.dumps(k, ensure_ascii=False, separators=(",", ":"), sort_keys=True)) for n, k in layouts.items()))
        f.write("\n}}\n")
    ascii_ = [chr(c) for c in range(32, 127)]
    for n, k in layouts.items():
        print("%-9s %3d characters, missing from ASCII: %s" % (n, len(k), "".join(c for c in ascii_ if c not in k) or "none"))
