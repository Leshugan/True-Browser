#!/bin/bash
# True Browser: the whole build. Lives in the repo root.
# Started by .github/workflows/build.yml every time a file is uploaded to the repo root.
# Results (Actions -> run -> Artifacts): TrueBrowser-<ver>-arm64.apk and report.txt
set -eo pipefail
trap 'echo "FAILED at line $LINENO: $BASH_COMMAND"' ERR
REPO=$(cd "$(dirname "$0")" && pwd)
cd "$GITHUB_WORKSPACE"

echo "::group::Repo cleanup + signing key"
cd "$REPO"
git config user.name "github-actions"; git config user.email "github-actions@users.noreply.github.com"
[ -f signing/truebrowser.jks ] && [ ! -f truebrowser.jks ] && git mv signing/truebrowser.jks truebrowser.jks
if [ ! -f truebrowser.jks ]; then   # created once, every build signs with it -> installs over the previous one
  keytool -genkeypair -keystore truebrowser.jks -storepass truebrowser -keypass truebrowser -alias tb \
    -keyalg RSA -keysize 4096 -validity 10000 -dname "CN=True Browser"
  git add truebrowser.jks
fi
if [ ! -f truebrowser_ext.pem ]; then   # key of the built-in helper extension: created once, keeps its ID forever
  openssl genrsa -out truebrowser_ext.pem 2048 2>/dev/null
  git add truebrowser_ext.pem
fi
# keep only: the build script, the key, the workflow, README/LICENSE
git ls-files | grep -vE '^(truebrowser\.sh|truebrowser\.jks|truebrowser_ext\.pem|\.github/.*|README.*|LICENSE.*)$' | while read -r f; do git rm -q -- "$f"; echo "removed $f"; done || true
if ! git diff --cached --quiet; then git commit -qm "Tidy repo: build script and signing key in the root"; git push -q; fi
cp truebrowser.jks "$GITHUB_WORKSPACE/ks.jks"
cp truebrowser_ext.pem "$GITHUB_WORKSPACE/ext.pem"
cd "$GITHUB_WORKSPACE"
echo "::endgroup::"

echo "::group::Download latest Titanium (arm64)"
gh release view -R jqssun/android-titanium-browser --json tagName,assets > rel.json
TAG=$(jq -r .tagName rel.json); VER=${TAG#v}
NAME=$(jq -r '.assets[].name' rel.json | grep -i arm64 | grep -i '\.apk$' | head -1)
gh release download "$TAG" -R jqssun/android-titanium-browser -p "$NAME" -O app.apk
BT=$ANDROID_HOME/build-tools/$(ls $ANDROID_HOME/build-tools | sort -V | tail -1)
curl -fsSL -o apktool.jar https://github.com/iBotPeaches/Apktool/releases/download/v2.12.1/apktool_2.12.1.jar \
  || curl -fsSL -o apktool.jar https://github.com/iBotPeaches/Apktool/releases/download/v2.10.0/apktool_2.10.0.jar
echo "::endgroup::"

mkdir -p tb out
cat > tb/axml.py <<'PYEOF'
"""Minimal reader/writer for Android binary XML (AXML) files.

Supports what layouts and manifests in a compiled APK use: string pool
(UTF-8 or UTF-16, no styles), resource map, namespaces, elements, CDATA.
"""
import struct

RES_STRING_POOL = 0x0001
RES_XML = 0x0003
XML_START_NS = 0x0100
XML_END_NS = 0x0101
XML_START_EL = 0x0102
XML_END_EL = 0x0103
XML_CDATA = 0x0104
XML_RES_MAP = 0x0180
NONE = 0xFFFFFFFF

T_REFERENCE = 0x01
T_STRING = 0x03
T_FLOAT = 0x04
T_INT_DEC = 0x10
T_INT_HEX = 0x11

ANDROID_NS = "http://schemas.android.com/apk/res/android"
ATTR = {  # android attribute resource ids
    "id": 0x010100D0,
    "layout_gravity": 0x010100B3,
    "layout_width": 0x010100F4,
    "layout_height": 0x010100F5,
    "layout_margin": 0x010100F6,
    "layout_weight": 0x01010181,
    "key": 0x010101E8,
    "title": 0x010101E1,
    "summary": 0x010101E9,
    "order": 0x010101EA,
    "defaultValue": 0x010101ED,
    "fragment": 0x010102E3,
    "singleLine": 0x0101015D,
    "maxLines": 0x01010153,
    "ellipsize": 0x010100AB,
    "textSize": 0x01010095,
    "requiresFadingEdge": 0x010103A5,
    "layout_marginTop": 0x010100F8,
    "layout_marginBottom": 0x010100FA,
    "rotation": 0x01010326,
    "scaleX": 0x01010324,
    "src": 0x01010119,
    "visibility": 0x010100DC,
    "onClick": 0x0101026F,
    "contentDescription": 0x01010273,
    "tooltipText": 0x01010534,
    "fillViewport": 0x0101017A,
    "background": 0x010100D4,
    "layout_marginStart": 0x010103B5,
    "layoutDirection": 0x010103B2,
    "gravity": 0x010100AF,
}


class Attr:
    def __init__(self, ns, name, raw, dtype, data):
        self.ns, self.name, self.raw, self.dtype, self.data = ns, name, raw, dtype, data


class Node:
    def __init__(self, kind, line, comment):
        self.kind, self.line, self.comment = kind, line, comment
        self.ns = self.name = NONE
        self.attrs = []
        self.prefix = self.uri = NONE
        self.cdata = NONE
        self.ctype = (0, 0)


def _read_pool(buf, off):
    (t, hsz, size, count, scount, flags, sstart, _) = struct.unpack_from("<HHIIIIII", buf, off)
    if scount:
        raise ValueError("string pool styles are not supported")
    utf8 = bool(flags & 0x100)
    offs = struct.unpack_from("<%dI" % count, buf, off + hsz)
    base = off + sstart
    out = []
    for o in offs:
        p = base + o
        if utf8:
            n = buf[p]; p += 1
            if n & 0x80:
                p += 1
            n = buf[p]; p += 1
            if n & 0x80:
                n = ((n & 0x7F) << 8) | buf[p]; p += 1
            out.append(buf[p:p + n].decode("utf-8", "surrogatepass"))
        else:
            n, = struct.unpack_from("<H", buf, p); p += 2
            if n & 0x8000:
                n2, = struct.unpack_from("<H", buf, p); p += 2
                n = ((n & 0x7FFF) << 16) | n2
            out.append(buf[p:p + 2 * n].decode("utf-16-le", "surrogatepass"))
    return out, utf8, size


def _write_pool(strings, utf8):
    data = bytearray()
    offs = []
    for s in strings:
        offs.append(len(data))
        if utf8:
            b = s.encode("utf-8", "surrogatepass")
            u16 = len(s.encode("utf-16-le", "surrogatepass")) // 2
            for n in (u16, len(b)):
                if n > 0x7F:
                    data += bytes([0x80 | (n >> 8), n & 0xFF])
                else:
                    data += bytes([n])
            data += b + b"\x00"
        else:
            b = s.encode("utf-16-le", "surrogatepass")
            n = len(b) // 2
            if n > 0x7FFF:
                data += struct.pack("<HH", 0x8000 | (n >> 16), n & 0xFFFF)
            else:
                data += struct.pack("<H", n)
            data += b + b"\x00\x00"
    while len(data) % 4:
        data += b"\x00"
    hsz = 28
    sstart = hsz + 4 * len(strings)
    size = sstart + len(data)
    head = struct.pack("<HHIIIIII", RES_STRING_POOL, hsz, size, len(strings), 0,
                       0x100 if utf8 else 0, sstart, 0)
    return head + struct.pack("<%dI" % len(offs), *offs) + bytes(data)


class AXML:
    def __init__(self, data):
        buf = bytes(data)
        t, hsz, total = struct.unpack_from("<HHI", buf, 0)
        if t != RES_XML:
            raise ValueError("not a binary XML file")
        off = hsz
        self.strings, self.utf8, self.resmap, self.nodes = [], True, [], []
        while off < total:
            ct, chs, csz = struct.unpack_from("<HHI", buf, off)
            if ct == RES_STRING_POOL:
                self.strings, self.utf8, _ = _read_pool(buf, off)
            elif ct == XML_RES_MAP:
                n = (csz - chs) // 4
                self.resmap = list(struct.unpack_from("<%dI" % n, buf, off + chs))
            elif XML_START_NS <= ct <= XML_CDATA:
                line, comment = struct.unpack_from("<II", buf, off + 8)
                nd = Node(ct, line, comment)
                e = off + chs
                if ct in (XML_START_NS, XML_END_NS):
                    nd.prefix, nd.uri = struct.unpack_from("<II", buf, e)
                elif ct == XML_START_EL:
                    nd.ns, nd.name, astart, asize, acount = struct.unpack_from("<IIHHH", buf, e)
                    a = e + astart
                    for _ in range(acount):
                        ns, name, raw, _s, _r, dt, d = struct.unpack_from("<IIIHBBI", buf, a)
                        nd.attrs.append(Attr(ns, name, raw, dt, d))
                        a += asize
                elif ct == XML_END_EL:
                    nd.ns, nd.name = struct.unpack_from("<II", buf, e)
                else:
                    nd.cdata, _s, _r, dt, d = struct.unpack_from("<IHBBI", buf, e)
                    nd.ctype = (dt, d)
                self.nodes.append(nd)
            off += csz

    # ---------- strings ----------
    def s(self, i):
        return None if i == NONE else self.strings[i]

    def _shift(self, pos):
        def f(i):
            return i + 1 if i != NONE and i >= pos else i
        for nd in self.nodes:
            nd.comment = f(nd.comment)
            nd.ns, nd.name, nd.prefix, nd.uri, nd.cdata = map(f, (nd.ns, nd.name, nd.prefix, nd.uri, nd.cdata))
            if nd.ctype[0] == T_STRING:
                nd.ctype = (T_STRING, f(nd.ctype[1]))
            for a in nd.attrs:
                a.ns, a.name, a.raw = f(a.ns), f(a.name), f(a.raw)
                if a.dtype == T_STRING:
                    a.data = f(a.data)

    def attr_name(self, name):
        """String index for android:<name>, inserted into the resource-mapped area if missing."""
        rid = ATTR[name]
        if rid in self.resmap:
            return self.resmap.index(rid)
        pos = len(self.resmap)
        self._shift(pos)
        self.strings.insert(pos, name)
        self.resmap.append(rid)
        return pos

    def string_index(self, value):
        if value in self.strings[len(self.resmap):]:
            return self.strings.index(value, len(self.resmap))
        self.strings.append(value)
        return len(self.strings) - 1

    def android_ns(self):
        if ANDROID_NS in self.strings:
            return self.strings.index(ANDROID_NS)
        self.strings.append(ANDROID_NS)
        return len(self.strings) - 1

    # ---------- elements ----------
    def elements(self):
        """Yield (node, parent_node) for every start element."""
        stack = []
        for nd in self.nodes:
            if nd.kind == XML_START_EL:
                yield nd, (stack[-1] if stack else None)
                stack.append(nd)
            elif nd.kind == XML_END_EL:
                stack.pop()

    def tag(self, nd):
        return self.s(nd.name)

    def attr_res(self, a):
        return self.resmap[a.name] if a.name < len(self.resmap) else None

    def get(self, nd, name):
        rid = ATTR.get(name)
        for a in nd.attrs:
            if rid is not None and self.attr_res(a) == rid:
                return a
            if rid is None and self.s(a.name) == name and a.ns == NONE:
                return a
        return None

    def set(self, nd, name, dtype, data):
        a = self.get(nd, name)
        if a is None:
            nm = self.attr_name(name)  # may insert a string: resolve namespace after it
            a = Attr(self.android_ns(), nm, NONE, dtype, data)
            nd.attrs.append(a)
        a.raw, a.dtype, a.data = NONE, dtype, data

    def rename_attr(self, nd, old, new):
        a = self.get(nd, old)
        if a is None:
            return False
        a.name = self.attr_name(new)
        return True

    # ---------- tree editing ----------
    def span(self, nd):
        """(first, last) node indices of an element including its children."""
        i = next(k for k, n in enumerate(self.nodes) if n is nd)
        depth = 0
        for j in range(i, len(self.nodes)):
            k = self.nodes[j].kind
            if k == XML_START_EL:
                depth += 1
            elif k == XML_END_EL:
                depth -= 1
                if depth == 0:
                    return i, j
        raise ValueError("unbalanced element")

    def move_after_start(self, nd, parent):
        """Move element nd (with children) to be the first child of parent."""
        i, j = self.span(nd)
        block = self.nodes[i:j + 1]
        del self.nodes[i:j + 1]
        p = next(k for k, n in enumerate(self.nodes) if n is parent)
        self.nodes[p + 1:p + 1] = block

    def wrap(self, nd, tag, attrs):
        """Put element nd inside a new element <tag attrs...>; returns the new element."""
        i, j = self.span(nd)
        w = Node(XML_START_EL, self.nodes[i].line, NONE)
        w.ns, w.name = NONE, self.string_index(tag)
        e = Node(XML_END_EL, self.nodes[i].line, NONE)
        e.ns, e.name = NONE, w.name
        self.nodes.insert(j + 1, e)
        self.nodes.insert(i, w)
        for name, dtype, data in attrs:
            self.set(w, name, dtype, data)
        return w

    def clone_first_child(self, src, parent):
        """Copy element src (no children) and insert the copy as the first child of parent."""
        i, _ = self.span(src)
        s = self.nodes[i]
        n = Node(XML_START_EL, s.line, NONE)
        n.ns, n.name = s.ns, s.name
        n.attrs = [Attr(a.ns, a.name, a.raw, a.dtype, a.data) for a in s.attrs]
        e = Node(XML_END_EL, s.line, NONE)
        e.ns, e.name = s.ns, s.name
        k = next(k for k, x in enumerate(self.nodes) if x is parent)
        self.nodes[k + 1:k + 1] = [n, e]
        return n

    def retag(self, nd, tag):
        _, j = self.span(nd)
        nd.ns = self.nodes[j].ns = NONE
        nd.name = self.nodes[j].name = self.string_index(tag)

    def drop(self, nd, name):
        rid = ATTR[name]
        nd.attrs = [a for a in nd.attrs if self.attr_res(a) != rid]

    def set_str(self, nd, name, value):
        self.set(nd, name, T_STRING, 0)
        a = self.get(nd, name)
        a.data = a.raw = self.string_index(value)

    def move_after(self, nd, sibling):
        """Move element nd (with children) right after element sibling."""
        i, j = self.span(nd)
        block = self.nodes[i:j + 1]
        del self.nodes[i:j + 1]
        _, e = self.span(sibling)
        self.nodes[e + 1:e + 1] = block

    # ---------- write ----------
    def tobytes(self):
        for nd in self.nodes:
            if nd.kind == XML_START_EL:
                def key(a):
                    r = self.attr_res(a)
                    return (0, r) if r is not None else (1, 0)
                nd.attrs.sort(key=key)
        out = bytearray()
        out += _write_pool(self.strings, self.utf8)
        out += struct.pack("<HHI", XML_RES_MAP, 8, 8 + 4 * len(self.resmap))
        out += struct.pack("<%dI" % len(self.resmap), *self.resmap)
        for nd in self.nodes:
            if nd.kind in (XML_START_NS, XML_END_NS):
                body = struct.pack("<II", nd.prefix, nd.uri)
            elif nd.kind == XML_START_EL:
                idx = {"id": 0, "class": 0, "style": 0}
                for i, a in enumerate(nd.attrs, 1):
                    if self.attr_res(a) == ATTR["id"]:
                        idx["id"] = i
                    elif a.ns == NONE and self.s(a.name) in ("class", "style"):
                        idx[self.s(a.name)] = i
                body = struct.pack("<IIHHHHHH", nd.ns, nd.name, 20, 20, len(nd.attrs),
                                   idx["id"], idx["class"], idx["style"])
                for a in nd.attrs:
                    body += struct.pack("<IIIHBBI", a.ns, a.name, a.raw, 8, 0, a.dtype, a.data)
            elif nd.kind == XML_END_EL:
                body = struct.pack("<II", nd.ns, nd.name)
            else:
                body = struct.pack("<IHBBI", nd.cdata, 8, 0, nd.ctype[0], nd.ctype[1])
            out += struct.pack("<HHIII", nd.kind, 16, 16 + len(body), nd.line, nd.comment) + body
        return struct.pack("<HHI", RES_XML, 8, 8 + len(out)) + bytes(out)
PYEOF
cat > tb/patch_apk.py <<'PYEOF'
#!/usr/bin/env python3
"""True Browser: edits the original Titanium APK in place (no apktool rebuild).

Usage: patch_apk.py <in.apk> <public.xml> <out.apk> [--no-layout] [--no-rename]

Only the few compiled XML files that need changes are rewritten; every other
entry (code, native libs, resources.arsc) is copied byte-for-byte.
  1. Tab grid anchored to the bottom, rows grow upwards
     (recycler rotated 180 + RTL, each card rotated back).
  2. Tab switcher toolbar moved to the bottom.
  3. Package renamed to leshugan.truebrowser.
"""
import os, re, struct, sys, zipfile
from axml import AXML, T_FLOAT, T_INT_DEC, T_INT_HEX, T_REFERENCE, T_STRING, NONE

SRC, PUBLIC, DST = sys.argv[1:4]
OPTS = set(sys.argv[4:])
REPLACE = dict(o[10:].split("=", 1) for o in OPTS if o.startswith("--replace="))
OLD_PKG = "io.github.jqssun.helium"
NEW_PKG = "leshugan.truebrowser"
APP_NAME = "True Browser"
ROT180 = struct.unpack("<I", struct.pack("<f", 180.0))[0]
ONE_F = struct.unpack("<I", struct.pack("<f", 1.0))[0]
MATCH_PARENT, WRAP_CONTENT, GRAVITY_BOTTOM = 0xFFFFFFFF, 0xFFFFFFFE, 0x50
RTL, LTR = 1, 0
T_BOOLEAN, TRUE = 0x12, 0xFFFFFFFF


def die(msg):
    print("ERROR:", msg)
    sys.exit(1)


pub = open(PUBLIC, encoding="utf-8").read()


def res_id(typ, name):
    m = re.search(r'type="%s" name="%s" id="(0x[0-9a-f]+)"' % (typ, name), pub)
    if not m:
        die("no id for %s/%s" % (typ, name))
    return int(m.group(1), 16)


ID_TLRV = res_id("id", "tab_list_recycler_view")
ID_HPHC = res_id("id", "hub_pane_host_container")
ID_HMC = res_id("id", "hub_main_container")
ID_TAC = res_id("id", "toolbar_action_container")
ID_SB = res_id("id", "search_box")
ID_TT = res_id("id", "tab_title")
ID_SNACK = res_id("id", "pane_host_view_snackbar_container")
ID_CARD = res_id("id", "card_view")
ID_LOUPE = res_id("id", "search_loupe")
ID_TAB = res_id("id", "toolbar_action_button")
ID_PSC = res_id("id", "pane_switcher_card")
ID_PS = res_id("id", "pane_switcher")
GRAVITY_CENTER = 0x11
GRAVITY_BOTTOM_CENTER = 0x51
GRAVITY_START_CV = 0x00800013
T_DIMENSION, DP8, DP16, DP48, DP64, DP72 = 0x05, (8 << 8) | 1, (16 << 8) | 1, (48 << 8) | 1, (64 << 8) | 1, (72 << 8) | 1
DPM8 = ((-8 << 8) | 1) & 0xFFFFFFFF  # minus 8dp
SP13 = (13 << 8) | 2
T_BOOL = 0x12
ID_MBC = res_id("id", "menu_button_container")
_m = re.search(r'type="id" name="location_bar_status_icon" id="(0x[0-9a-f]+)"', pub)
ID_STATUS = int(_m.group(1), 16) if _m else None
STATUS_FROM = os.environ.get("TB_STATUS_TAG", "")
# extensions button on the browser toolbar: hidden (gone and zero size, so the code cannot bring it back)
EXT_IDS = {int(m.group(2), 16): m.group(1) for m in re.finditer(
    r'type="id" name="(extensions_menu_button)" id="(0x[0-9a-f]+)"', pub)}
print("extensions button ids:", sorted(EXT_IDS.values()))
# tab switcher: the thin line that marked the bottom of the (formerly top) toolbar
HUB_LINE_IDS = {int(m.group(2), 16): m.group(1) for m in re.finditer(
    r'type="id" name="([^"]*(?:hairline|shadow)[^"]*)" id="(0x[0-9a-f]+)"', pub)}



def el_id(x, nd):
    a = x.get(nd, "id")
    return a.data if a is not None else None


def pref_key(x, nd):
    a = x.get(nd, "key")
    if a is None or a.raw in (None, -1, 0xFFFFFFFF):
        return None
    return x.s(a.raw)


def patch_layouts(zin):
    changed = {}
    found = {"recycler": 0, "card": 0, "hub": 0}
    ntp = {"bottom": 0, "tiles": 0}
    found_ext = []
    hub_lines = []
    # the picture of the "inactive tabs" card: reused for the square in the toolbar
    ICON_REF = LOUPE_REF = None
    ID_START = res_id("id", "start_image")
    for info in zin.infolist():
        n = info.filename
        if not (n.startswith("res/") and n.endswith(".xml")):
            continue
        d = zin.read(n)
        if d[:2] != b"\x03\x00" or not any(k.encode() in d or k.encode("utf-16le") in d for k in ("ArchivedTabsCardView", "HubToolbarView")):
            continue
        try:
            xa = AXML(d)
        except Exception:
            continue
        for nd, _ in xa.elements():
            if el_id(xa, nd) == ID_START and xa.get(nd, "src") is not None:
                ICON_REF = xa.get(nd, "src").data
            if el_id(xa, nd) == ID_LOUPE and xa.get(nd, "src") is not None:
                LOUPE_REF = xa.get(nd, "src").data
    print("inactive tabs icon:", hex(ICON_REF) if ICON_REF else None)
    if not ICON_REF or not LOUPE_REF:
        die("inactive tabs card or search loupe picture not found")
    if "--no-toolbar" not in OPTS:
        found["toolbar"] = 0
    for info in zin.infolist():
        n = info.filename
        if not (n.startswith("res/") and n.endswith(".xml")):
            continue
        data = zin.read(n)
        if data[:2] != b"\x03\x00":
            continue
        try:
            x = AXML(data)
        except Exception:
            continue
        els = list(x.elements())
        if not els:
            continue
        root = els[0][0]
        tag = x.tag(root) or ""
        mod = False
        if tag == "org.chromium.chrome.browser.tasks.tab_management.TabListRecyclerView" and el_id(x, root) == ID_TLRV:
            x.set(root, "rotation", T_FLOAT, ROT180)
            x.set(root, "layoutDirection", T_INT_DEC, RTL)
            found["recycler"] += 1; mod = True
        elif tag.endswith("TabGridView"):
            x.set(root, "rotation", T_FLOAT, ROT180)
            x.set(root, "layoutDirection", T_INT_DEC, LTR)
            found["card"] += 1; mod = True
        elif tag == "PreferenceScreen" and {"tabs", "about_chrome"} <= {pref_key(x, nd) for nd, _ in els}:
            # settings: new item "Вид вкладок" (number of columns of the tab grid) right before "Вкладки"
            tabs_el = next(nd for nd, _ in els if pref_key(x, nd) == "tabs")
            new = x.clone_first_child(tabs_el, root)
            x.drop(new, "fragment")
            x.set_str(new, "key", "tb_tab_columns")
            x.set_str(new, "title", "Вид вкладок")
            x.set_str(new, "summary", "Колонок в сетке: %s")
            x.set(new, "order", T_INT_DEC, 19)
            x.retag(new, "tb.ColumnsPreference")
            print("settings: item 'Вид вкладок' added in %s" % n); mod = True
        elif tag == "merge" and any(el_id(x, nd) == ID_TT for nd, _ in els) and any(el_id(x, nd) == ID_CARD for nd, _ in els):
            # tab card: the title may take two lines (font a little smaller, centred in the same header)
            for nd, _ in els:
                if el_id(x, nd) == ID_TT:
                    x.set(nd, "singleLine", T_BOOL, 0)
                    x.set(nd, "maxLines", T_INT_DEC, 2)
                    x.set(nd, "ellipsize", T_INT_HEX, 3)
                    x.set(nd, "textSize", T_DIMENSION, SP13)
                    x.set(nd, "requiresFadingEdge", T_INT_HEX, 0)
            print("tab card title: two lines in %s" % n); mod = True
        elif tag.endswith(".HubPaneHostView") and any(el_id(x, nd) == ID_SNACK for nd, _ in els):
            # the "undo close" bar of the tab switcher sits above the toolbar buttons (the pane reaches 8dp under them)
            for nd, _ in els:
                if el_id(x, nd) == ID_SNACK:
                    x.set(nd, "layout_marginBottom", T_DIMENSION, DP64)
            print("tab switcher undo bar raised in %s" % n); mod = True
        elif tag.endswith(".ArchivedTabsCardView"):
            # the "inactive tabs" strip is not shown in the list: its place is the square in the toolbar
            x.set(root, "visibility", T_INT_DEC, 2)
            x.set(root, "layout_height", T_DIMENSION, 0)
            x.drop(root, "layout_margin")
            print("inactive tabs strip hidden: %s" % n); mod = True
        elif re.search(r"\.tab_management\.\w*(Message|Card)\w*View$", tag) or re.search(r"\.tab_ui\.\w*(Message|Card)\w*View$", tag):
            # other cards in the (upside-down) tab grid: notices like "inactive tabs" - turned back too
            x.set(root, "rotation", T_FLOAT, ROT180)
            x.set(root, "layoutDirection", T_INT_DEC, LTR)
            print("tab grid card turned upright: %s (%s)" % (n, tag)); mod = True
        elif any(el_id(x, nd) == ID_HPHC for nd, _ in els):
            c = i = 0
            for nd, parent in els:
                if el_id(x, nd) == ID_HPHC and x.rename_attr(nd, "layout_marginTop", "layout_marginBottom"):
                    # the tab list has its own empty strip at the bottom (~60dp): the pane goes 8dp lower than the toolbar's top edge
                    # so the last row of tabs ends right above the buttons
                    x.set(nd, "layout_marginBottom", T_DIMENSION, DPM8)
                    c += 1
                if x.tag(nd) == "include" and parent is not None and el_id(x, parent) == ID_HMC:
                    x.set(nd, "layout_width", T_INT_DEC, MATCH_PARENT)
                    x.set(nd, "layout_height", T_INT_DEC, WRAP_CONTENT)
                    x.set(nd, "layout_gravity", T_INT_HEX, GRAVITY_BOTTOM)
                    i += 1
            if c != 1 or i != 1:
                die("hub layout %s: container=%d toolbar include=%d" % (n, c, i))
            found["hub"] += 1; mod = True
        if "--no-toolbar" not in OPTS and any(el_id(x, nd) == ID_TAC for nd, _ in els):
            # tab switcher toolbar: put "+" right after the tabs/groups switcher
            byid = {el_id(x, nd): (nd, par) for nd, par in els if el_id(x, nd) is not None}
            if ID_TAB not in byid:
                die("toolbar %s: no action button" % n)
            btn, btn_parent = byid[ID_TAB]
            if ID_PSC in byid:  # switcher in a card: card goes first into the "+" row, row centered
                card = byid[ID_PSC][0]
                # the code casts the card's layout params to FrameLayout ones: keep a FrameLayout parent
                holder = x.wrap(card, "FrameLayout", [("layout_width", T_INT_DEC, WRAP_CONTENT),
                                                      ("layout_height", T_INT_DEC, MATCH_PARENT)])
                x.move_after_start(holder, btn_parent)
                x.set(btn_parent, "layout_gravity", T_INT_HEX, GRAVITY_CENTER)
                print("toolbar %s: card (in its own frame) moved before +" % n)
            elif ID_PS in byid:  # plain switcher in one row: "+" goes after it
                x.move_after(btn, byid[ID_PS][0])
                print("toolbar %s: + moved after switcher" % n)
            else:
                die("toolbar %s: no switcher" % n)
            # "close all tabs" button on the left: a copy of the menu button, sized like "+",
            # on the switcher's rounded background; the double cross is drawn by tb.CloseAllButton
            menu = next((nd for nd, par in els if par is not None and el_id(x, par) == ID_MBC
                         and (x.tag(nd) or "").endswith("ImageButton")), None)
            if menu is None:
                die("toolbar %s: no menu button to copy" % n)
            tac = byid[ID_TAC][0]
            b = x.clone_first_child(menu, tac)
            for a in ("id", "tooltipText", "visibility", "src", "layout_marginStart"):
                x.drop(b, a)
            # fixed 48dp touch target; the rounded backing is drawn by the button itself
            x.drop(b, "background")
            x.set(b, "layout_width", T_DIMENSION, DP48)
            x.set(b, "layout_height", T_DIMENSION, DP48)
            x.set(b, "layout_marginStart", T_DIMENSION, DP16)
            x.set(b, "layout_gravity", T_INT_HEX, GRAVITY_START_CV)
            x.retag(b, "tb.CloseAllButton")
            x.set_str(b, "contentDescription", "Закрыть все вкладки")
            print("toolbar %s: close-all button added" % n)
            # square with the number of inactive tabs, right of the close-all button (shown by the code only when there are some)
            ib = x.clone_first_child(menu, tac)
            for a_ in ("id", "tooltipText", "visibility", "src", "layout_marginStart", "background"):
                x.drop(ib, a_)
            x.set(ib, "layout_width", T_DIMENSION, DP48)
            x.set(ib, "layout_height", T_DIMENSION, DP48)
            x.set(ib, "layout_marginStart", T_DIMENSION, DP72)
            x.set(ib, "layout_gravity", T_INT_HEX, GRAVITY_START_CV)
            x.set(ib, "visibility", T_INT_DEC, 2)
            x.retag(ib, "tb.InactiveButton")
            x.set(ib, "src", T_REFERENCE, ICON_REF)
            x.set_str(ib, "contentDescription", "Неактивные вкладки")
            print("toolbar %s: inactive tabs square added" % n)
            # loupe right of "+": shows the search field at the top
            sl = x.clone_first_child(menu, tac)
            for a_ in ("id", "tooltipText", "visibility", "src", "layout_marginStart", "background"):
                x.drop(sl, a_)
            x.set(sl, "layout_width", T_DIMENSION, DP48)
            x.set(sl, "layout_height", T_DIMENSION, DP48)
            x.set(sl, "layout_marginStart", T_DIMENSION, DP8)
            x.set(sl, "layout_gravity", T_INT_HEX, GRAVITY_CENTER)
            x.retag(sl, "tb.SearchButton")
            x.set(sl, "src", T_REFERENCE, LOUPE_REF)
            x.set_str(sl, "contentDescription", "Поиск по вкладкам")
            x.move_after(sl, btn)
            # the search field is moved to the top and shown by the code (tb.SearchBox)
            if ID_SB not in byid:
                die("toolbar %s: no search field" % n)
            x.retag(byid[ID_SB][0], "tb.SearchBox")
            print("toolbar %s: loupe added, search field is tb.SearchBox" % n)
            found["toolbar"] += 1; mod = True
        if tag.endswith("ntp.NewTabPageLayout"):
            # home page content sits at the bottom (the code makes the page as tall as the screen)
            x.set(root, "gravity", T_INT_HEX, GRAVITY_BOTTOM_CENTER)
            ntp["bottom"] += 1; mod = True
        for nd, _ in els:
            if el_id(x, nd) in EXT_IDS:
                x.set(nd, "visibility", T_INT_DEC, 2)
                x.set(nd, "layout_width", T_DIMENSION, 0)
                x.set(nd, "layout_height", T_DIMENSION, 0)
                found_ext.append("%s in %s" % (EXT_IDS[el_id(x, nd)], n)); mod = True
        for nd, _ in els:
            if ID_STATUS is not None and STATUS_FROM and el_id(x, nd) == ID_STATUS and x.tag(nd) == STATUS_FROM:
                # address bar icon: drawn round when it shows a site / search engine picture
                x.retag(nd, "tb.RoundIcon")
                print("status icon made round in %s" % n); mod = True
        if any(x.tag(nd) and ("hub." in x.tag(nd) or el_id(x, nd) in (ID_HPHC, ID_HMC)) for nd, _ in els):
            for nd, _ in els:
                if el_id(x, nd) in HUB_LINE_IDS:
                    x.set(nd, "visibility", T_INT_DEC, 2)
                    x.set(nd, "layout_height", T_DIMENSION, 0)
                    hub_lines.append("%s in %s" % (HUB_LINE_IDS[el_id(x, nd)], n)); mod = True
        tiles_row = next((nd for nd, _ in els if (x.tag(nd) or "").endswith("MostVisitedTilesLayout")), None)
        if tiles_row is not None:
            # home page speed dial right to left: the row fills the width and lays tiles out from the right
            # (no mirroring: a mirrored row showed reversed text while a tile is held)
            x.set(root, "fillViewport", T_BOOLEAN, TRUE)
            x.set(tiles_row, "layoutDirection", T_INT_DEC, RTL)
            ntp["tiles"] += 1; mod = True
            print("tiles row right to left: %s" % n)
        if mod:
            out = x.tobytes()
            AXML(out)  # sanity re-parse
            changed[n] = out
            print("patched %s (%s)" % (n, tag))
    print("found:", found, "home page:", ntp)
    print("extensions button hidden:", found_ext)
    print("tab switcher lines hidden:", hub_lines)
    if not all(found.values()):
        die("not all layouts found")
    return changed


# ---------- chrome://extensions page (inside resources.pak) ----------
PAK_EDITS = [
    # developer buttons wrap onto several rows instead of being cut off
    ('#buttonStrip cr-button{margin-inline-end:16px}',
     '#buttonStrip cr-button{margin-inline-end:16px}'
     '#devDrawer[expanded]{height:auto}'
     '#buttonStrip{position:static;display:flex;flex-wrap:wrap;gap:8px;box-sizing:border-box;'
     'width:auto;margin-inline-start:16px;margin-inline-end:16px}'
     '#buttonStrip cr-button{margin-inline-end:0}'
     '#devDrawer:not([expanded]) #buttonStrip{display:none}'),
    # "install from CRX" button
    ('<cr-button ?hidden="${!this.canLoadUnpacked_()}" id="loadUnpacked"',
     '<cr-button id="tbInstallCrx" @click="${this.onTbInstallCrxClick_}">'
     'Установить из CRX</cr-button>\n'
     '    <cr-button ?hidden="${!this.canLoadUnpacked_()}" id="loadUnpacked"'),
    # opens the built-in helper's page (file picker); the helper hands the CRX to the browser's own installer
    ('onUpdateNowClick_(){',
     'onTbInstallCrxClick_(){window.open("chrome-extension://%s/install.html","_blank")}' % os.environ["TB_EXT_ID"] +
     'onUpdateNowClick_(){'),
]


def pak_entries(data):
    ver = struct.unpack_from("<I", data, 0)[0]
    if ver != 5:
        raise ValueError("pak version %d" % ver)
    _, enc, cnt, na = struct.unpack_from("<IIHH", data, 0)
    ents = [struct.unpack_from("<HI", data, 12 + 6 * k) for k in range(cnt + 1)]
    aoff = 12 + 6 * (cnt + 1)
    aliases = data[aoff:aoff + 4 * na]
    return enc, ents, aliases


def patch_paks(zin):
    import gzip
    changed = {}
    for n in zin.namelist():
        if not n.startswith("assets/resources.pak"):
            continue
        data = zin.read(n)
        enc, ents, aliases = pak_entries(data)
        cnt = len(ents) - 1
        blobs = [data[ents[k][1]:ents[k + 1][1]] for k in range(cnt)]
        hit = False
        for k, b in enumerate(blobs):
            if b[:2] != b"\x1f\x8b":
                continue
            t = gzip.decompress(b)
            if b'id="loadUnpacked"' not in t or b"onUpdateNowClick_(){" not in t:
                continue
            s = t.decode("utf-8")
            for old, new in PAK_EDITS:
                if s.count(old) != 1:
                    die("extensions page: anchor not found: %s" % old[:40])
                s = s.replace(old, new)
            blobs[k] = gzip.compress(s.encode("utf-8"), 9, mtime=0)
            hit = True
            print("extensions page patched: %s id=%d" % (n, ents[k][0]))
        if not hit:
            continue
        head = 12 + 6 * (cnt + 1) + len(aliases)
        out = bytearray(struct.pack("<IIHH", 5, enc, cnt, len(aliases) // 4))
        off = head
        table = bytearray()
        for k in range(cnt):
            table += struct.pack("<HI", ents[k][0], off)
            off += len(blobs[k])
        table += struct.pack("<HI", ents[cnt][0], off)
        out += table + aliases
        for b in blobs:
            out += b
        changed[n] = bytes(out)
    if not changed:
        die("extensions page not found in resources.pak")
    return changed


def patch_manifest(zin):
    x = AXML(zin.read("AndroidManifest.xml"))
    cnt = 0
    for i, s in enumerate(x.strings):
        if s == OLD_PKG or s.startswith(OLD_PKG + "."):
            x.strings[i] = NEW_PKG + s[len(OLD_PKG):]
            cnt += 1
    print("manifest strings renamed:", cnt)
    # app name: application/activity labels pointing to the app-name string -> literal "True Browser"
    els = list(x.elements())
    app = next(nd for nd, _ in els if x.tag(nd) == "application")
    lab = next((a for a in app.attrs if x.attr_res(a) == 0x01010001), None)
    if lab is not None and lab.dtype == T_REFERENCE:
        ref = lab.data
        idx = x.string_index(APP_NAME)
        n = 0
        for nd, _ in els:
            for a in nd.attrs:
                if x.attr_res(a) == 0x01010001 and a.dtype == T_REFERENCE and a.data == ref:
                    a.raw, a.dtype, a.data = idx, T_STRING, idx
                    n += 1
        print("app name labels replaced:", n)
    else:
        print("WARNING: application label is not a reference:", lab and (lab.dtype, lab.data))
    out = x.tobytes()
    AXML(out)
    return {"AndroidManifest.xml": out}


with zipfile.ZipFile(SRC) as zin:
    changed = {}
    if "--no-layout" not in OPTS:
        changed.update(patch_layouts(zin))
    if "--no-rename" not in OPTS:
        changed.update(patch_manifest(zin))
    changed.update(patch_paks(zin))
    names = set(zin.namelist())
    with zipfile.ZipFile(DST, "w", allowZip64=True) as zout:
        for info in zin.infolist():
            n = info.filename
            if n.startswith("META-INF/") and n.upper().endswith((".SF", ".RSA", ".EC", ".DSA", "MANIFEST.MF")):
                continue  # old signature
            data = changed.get(n)
            if data is None and n in REPLACE:
                data = open(REPLACE[n], "rb").read(); print("replaced", n)
            if data is None:
                data = zin.read(n)
            zi = zipfile.ZipInfo(n, date_time=info.date_time)
            zi.compress_type = info.compress_type
            zi.external_attr = info.external_attr
            zout.writestr(zi, data)
        for n, path in REPLACE.items():  # new entries (extra code file)
            if n not in names:
                zi = zipfile.ZipInfo(n, date_time=(2020, 1, 1, 0, 0, 0))
                zi.compress_type = zipfile.ZIP_STORED if n.endswith(".crx") else zipfile.ZIP_DEFLATED
                zout.writestr(zi, open(path, "rb").read())
                print("added", n)
print("written", DST)
PYEOF

java -Xmx6g -jar apktool.jar d -s -f -o dec app.apk > decode.log 2>&1 || (tail -50 decode.log; exit 1)
cp dec/res/values/public.xml public.xml && rm -rf dec

echo "::group::Home page code (no search box, page as tall as the screen)"
java -Xmx8g -jar apktool.jar d -r -f -o code app.apk > code.log 2>&1 || (tail -50 code.log; exit 1)
F=$(ls code/smali*/org/chromium/chrome/browser/ntp/NewTabPageLayout.smali)
C=$(ls code/smali*/org/chromium/chrome/browser/ChromeTabbedActivity.smali)
KEEP="${F%%/org/*}"
CLOSE_ID=$(grep -oE 'type="id" name="close_all_tabs_menu_id" id="0x7f[0-9a-f]+"' public.xml | grep -oE '0x7f[0-9a-f]+')
python3 - "$F" <<'SMEOF'
import sys
f = sys.argv[1]; s = open(f).read()
anchor = "    invoke-super {p0, p1, p2}, Landroid/widget/LinearLayout;->onMeasure(II)V"
m = s.index(".method public final onMeasure(II)V"); e = s.index(".end method", m)
assert s[m:e].count(anchor) == 1, "onMeasure anchor not found"
import glob, re as _re
def _cls(name):
    g = glob.glob("code/smali*/%s.smali" % name)
    return open(g[0]).read() if g else ""
_lay = "Lorg/chromium/chrome/browser/ntp/NewTabPageLayout;"
_h = _re.search(r"\.field public (?:synthetic )?(\w+):(L[a-z0-9]+;)", s)          # page holder field
assert _h, "home page holder field not found"
HF, HT = _h.group(1), _h.group(2)
_p = _re.search(r"\.field public (?:synthetic )?(\w+):(L[a-z0-9]+;)", _cls(HT[1:-1]))  # page controller inside the holder
assert _p, "home page controller field not found"
PF, PT = _p.group(1), _p.group(2)
SF = ST = None
for _f, _t in _re.findall(r"\.field public (?:synthetic )?(\w+):(L[a-z0-9]+;)", _cls(PT[1:-1])):
    _i = _cls(_t[1:-1])      # the search box object: an interface with a()View and a Rect/Point/View method
    if ".class public interface abstract" in _i and ".method public abstract a()Landroid/view/View;" in _i \
       and "Landroid/graphics/Rect;Landroid/graphics/Point;Landroid/view/View;" in _i:
        SF, ST = _f, _t; break
assert SF, "home page search box field not found"
print("search box path:", HF, HT, PF, PT, SF, ST)
inj = """    # True Browser: hide the search box
    iget-object v0, p0, @LAY@->@HF@:@HT@
    if-eqz v0, :tb_search_done
    iget-object v0, v0, @HT@->@PF@:@PT@
    iget-object v0, v0, @PT@->@SF@:@ST@
    if-eqz v0, :tb_search_done
    invoke-interface {v0}, @ST@->a()Landroid/view/View;
    move-result-object v0
    if-eqz v0, :tb_search_done
    const/16 v1, 0x8
    invoke-virtual {v0, v1}, Landroid/view/View;->setVisibility(I)V
    :tb_search_done
    # True Browser: page as tall as the scrolling list that holds it, so content (gravity bottom) sits at the bottom
    invoke-virtual {p0}, Landroid/view/View;->getParent()Landroid/view/ViewParent;
    move-result-object v0
    :tb_walk
    instance-of v1, v0, Landroidx/recyclerview/widget/RecyclerView;
    if-nez v1, :tb_found
    instance-of v1, v0, Landroid/widget/ScrollView;
    if-nez v1, :tb_found
    instance-of v1, v0, Landroid/view/View;
    if-eqz v1, :tb_height_done
    check-cast v0, Landroid/view/View;
    invoke-virtual {v0}, Landroid/view/View;->getParent()Landroid/view/ViewParent;
    move-result-object v0
    goto :tb_walk
    :tb_found
    check-cast v0, Landroid/view/View;
    invoke-virtual {v0}, Landroid/view/View;->getHeight()I
    move-result v1
    if-gtz v1, :tb_have_height
    invoke-virtual {v0}, Landroid/view/View;->getMeasuredHeight()I
    move-result v1
    if-lez v1, :tb_height_done
    :tb_have_height
    invoke-virtual {v0}, Landroid/view/View;->getPaddingTop()I
    move-result v2
    sub-int/2addr v1, v2
    invoke-virtual {v0}, Landroid/view/View;->getPaddingBottom()I
    move-result v2
    sub-int/2addr v1, v2
    invoke-virtual {p0}, Landroid/view/View;->getMinimumHeight()I
    move-result v2
    if-eq v1, v2, :tb_height_done
    invoke-virtual {p0, v1}, Landroid/view/View;->setMinimumHeight(I)V
    :tb_height_done
"""
inj = inj.replace("@LAY@", _lay).replace("@HF@", HF).replace("@HT@", HT).replace("@PF@", PF).replace("@PT@", PT).replace("@SF@", SF).replace("@ST@", ST)
i = s.index(anchor, m)
s = s[:i] + inj + s[i:]
open(f, "w").write(s)
print("NewTabPageLayout.onMeasure patched")
SMEOF
{ # data for the address bar on the home page (read by Claude)
  N=$(grep -rl 'Ld3a;' code/smali* | xargs grep -l '^\.field .* G:Ld3a;' 2>/dev/null | head -1)
  echo "=== HOME PAGE object: $N"
  [ -n "$N" ] && { sed -n '1,12p' "$N"; grep -n '^\.method' "$N"; }
  echo "=== its boolean methods"
  [ -n "$N" ] && awk '/^\.method .*\)Z$/{f=1} f{print} f&&/^\.end method/{f=0}' "$N" | grep -v '^\s*\.line\|^\s*$' | head -260
  for T in $(ls code/smali*/org/chromium/chrome/browser/toolbar/top/ToolbarPhone.smali 2>/dev/null); do
    echo "=== ToolbarPhone: boolean calls on interfaces (with context)"
    grep -n -B6 -A3 -E 'invoke-interface \{[^}]*\}, L[a-z0-9]+;->[a-zA-Z0-9]+\(\)Z' "$T" | grep -v '\.line\|^\S*-\s*$' | head -200
  done
} > closeall.txt 2>&1 || true
# the main code file is full (65536 limit): all new code goes into a new, extra code file
CD=code/smali_classes$(( $(unzip -Z1 app.apk | grep -cE '^classes[0-9]*\.dex$') + 1 ))
KEEP="$KEEP $CD"
mkdir -p $CD/tb
cat > $CD/tb/CloseAllItem.smali <<SMEOF
.class public Ltb/CloseAllItem;
.super Ljava/lang/Object;
.implements Landroid/view/MenuItem;

.method public constructor <init>()V
    .locals 0
    invoke-direct {p0}, Ljava/lang/Object;-><init>()V
    return-void
.end method

.method public getItemId()I
    .locals 1
    const v0, $CLOSE_ID
    return v0
.end method

.method public getGroupId()I
    .locals 1
    const/4 v0, 0x0
    return v0
.end method

.method public getOrder()I
    .locals 1
    const/4 v0, 0x0
    return v0
.end method

.method public isCheckable()Z
    .locals 1
    const/4 v0, 0x0
    return v0
.end method

.method public isChecked()Z
    .locals 1
    const/4 v0, 0x0
    return v0
.end method

.method public isEnabled()Z
    .locals 1
    const/4 v0, 0x1
    return v0
.end method

.method public isVisible()Z
    .locals 1
    const/4 v0, 0x1
    return v0
.end method

.method public hasSubMenu()Z
    .locals 1
    const/4 v0, 0x0
    return v0
.end method

.method public getTitle()Ljava/lang/CharSequence;
    .locals 1
    const/4 v0, 0x0
    return-object v0
.end method

.method public getIntent()Landroid/content/Intent;
    .locals 1
    const/4 v0, 0x0
    return-object v0
.end method
SMEOF
# the menu action handler of the activity, e.g. R2(IZLandroid/os/Bundle;Lpo9;)Z
ACTION=$(awk -v id="$CLOSE_ID" '/^\.method/{h=$0} $0 ~ ("const v[0-9]+, " id "$"){print h; exit}' "$C" | awk '{print $NF}')
case "$ACTION" in *"(IZLandroid/os/Bundle;"*")Z") ;; *) echo "close-all: unexpected handler '$ACTION'"; exit 1;; esac
echo "close-all: handler $ACTION"
# crash catcher: on a crash the error text goes to the clipboard (paste it to Claude)
cat > $CD/tb/Crash.smali <<'SMEOF'
.class public Ltb/Crash;
.super Ljava/lang/Object;
.implements Ljava/lang/Thread$UncaughtExceptionHandler;

.field private final prev:Ljava/lang/Thread$UncaughtExceptionHandler;

.method public constructor <init>(Ljava/lang/Thread$UncaughtExceptionHandler;)V
    .locals 0
    invoke-direct {p0}, Ljava/lang/Object;-><init>()V
    iput-object p1, p0, Ltb/Crash;->prev:Ljava/lang/Thread$UncaughtExceptionHandler;
    return-void
.end method

.method public static install()V
    .locals 2
    invoke-static {}, Ljava/lang/Thread;->getDefaultUncaughtExceptionHandler()Ljava/lang/Thread$UncaughtExceptionHandler;
    move-result-object v0
    instance-of v1, v0, Ltb/Crash;
    if-nez v1, :done
    new-instance v1, Ltb/Crash;
    invoke-direct {v1, v0}, Ltb/Crash;-><init>(Ljava/lang/Thread$UncaughtExceptionHandler;)V
    invoke-static {v1}, Ljava/lang/Thread;->setDefaultUncaughtExceptionHandler(Ljava/lang/Thread$UncaughtExceptionHandler;)V
    :done
    return-void
.end method

.method public uncaughtException(Ljava/lang/Thread;Ljava/lang/Throwable;)V
    .locals 4
    :try_start
    const-string v0, "android.app.ActivityThread"
    invoke-static {v0}, Ljava/lang/Class;->forName(Ljava/lang/String;)Ljava/lang/Class;
    move-result-object v0
    const-string v1, "currentApplication"
    const/4 v2, 0x0
    new-array v3, v2, [Ljava/lang/Class;
    invoke-virtual {v0, v1, v3}, Ljava/lang/Class;->getMethod(Ljava/lang/String;[Ljava/lang/Class;)Ljava/lang/reflect/Method;
    move-result-object v0
    const/4 v1, 0x0
    new-array v3, v2, [Ljava/lang/Object;
    invoke-virtual {v0, v1, v3}, Ljava/lang/reflect/Method;->invoke(Ljava/lang/Object;[Ljava/lang/Object;)Ljava/lang/Object;
    move-result-object v0
    check-cast v0, Landroid/content/Context;
    const-string v1, "clipboard"
    invoke-virtual {v0, v1}, Landroid/content/Context;->getSystemService(Ljava/lang/String;)Ljava/lang/Object;
    move-result-object v0
    check-cast v0, Landroid/content/ClipboardManager;
    invoke-static {p2}, Landroid/util/Log;->getStackTraceString(Ljava/lang/Throwable;)Ljava/lang/String;
    move-result-object v1
    const-string v3, "True Browser crash"
    invoke-static {v3, v1}, Landroid/content/ClipData;->newPlainText(Ljava/lang/CharSequence;Ljava/lang/CharSequence;)Landroid/content/ClipData;
    move-result-object v1
    invoke-virtual {v0, v1}, Landroid/content/ClipboardManager;->setPrimaryClip(Landroid/content/ClipData;)V
    :try_end
    .catch Ljava/lang/Throwable; {:try_start .. :try_end} :after
    :after
    iget-object v0, p0, Ltb/Crash;->prev:Ljava/lang/Thread$UncaughtExceptionHandler;
    if-eqz v0, :end
    invoke-interface {v0, p1, p2}, Ljava/lang/Thread$UncaughtExceptionHandler;->uncaughtException(Ljava/lang/Thread;Ljava/lang/Throwable;)V
    :end
    return-void
.end method
SMEOF
# the button is its own small class (in the extra code file): it finds the activity and runs the menu action
SUPER=Landroid/widget/ImageButton
CIB=$(ls code/smali*/org/chromium/ui/widget/ChromeImageButton.smali 2>/dev/null | head -1 || true)
if [ -n "$CIB" ] && ! grep -q '^\.class.* final ' "$CIB" \
   && grep -q 'constructor <init>(Landroid/content/Context;Landroid/util/AttributeSet;)V' "$CIB"; then
  SUPER=Lorg/chromium/ui/widget/ChromeImageButton
fi
cat > $CD/tb/CloseAllButton.smali <<SMEOF
.class public Ltb/CloseAllButton;
.super $SUPER;
.implements Landroid/view/View\$OnClickListener;

.method public constructor <init>(Landroid/content/Context;Landroid/util/AttributeSet;)V
    .locals 0
    invoke-direct {p0, p1, p2}, $SUPER;-><init>(Landroid/content/Context;Landroid/util/AttributeSet;)V
    invoke-virtual {p0, p0}, Landroid/view/View;->setOnClickListener(Landroid/view/View\$OnClickListener;)V
    return-void
.end method

.method public onClick(Landroid/view/View;)V
    .locals 4
    :click_try
    invoke-virtual {p0}, Landroid/view/View;->getContext()Landroid/content/Context;
    move-result-object v0
    :walk
    instance-of v1, v0, Landroid/app/Activity;
    if-nez v1, :found
    instance-of v1, v0, Landroid/content/ContextWrapper;
    if-eqz v1, :done
    check-cast v0, Landroid/content/ContextWrapper;
    invoke-virtual {v0}, Landroid/content/ContextWrapper;->getBaseContext()Landroid/content/Context;
    move-result-object v0
    goto :walk
    :found
    instance-of v1, v0, Lorg/chromium/chrome/browser/ChromeTabbedActivity;
    if-eqz v1, :done
    check-cast v0, Lorg/chromium/chrome/browser/ChromeTabbedActivity;
    const v1, $CLOSE_ID
    const/4 v2, 0x1
    const/4 v3, 0x0
    invoke-virtual {v0, v1, v2, v3, v3}, Lorg/chromium/chrome/browser/ChromeTabbedActivity;->$ACTION
    :done
    :click_end
    .catch Ljava/lang/Throwable; {:click_try .. :click_end} :click_fail
    return-void
    :click_fail
    return-void
.end method

.method static constructor <clinit>()V
    .locals 0
    invoke-static {}, Ltb/Crash;->install()V
    return-void
.end method

# draws the 'close all tabs' icon (two stacked tabs, the front one crossed) on a rounded tonal square
.method protected onDraw(Landroid/graphics/Canvas;)V
    .locals 11
    invoke-super {p0, p1}, $SUPER;->onDraw(Landroid/graphics/Canvas;)V
    :draw_try
    invoke-virtual {p1}, Landroid/graphics/Canvas;->save()I
    move-result v10
    new-instance v0, Landroid/graphics/Paint;
    const/4 v1, 0x1
    invoke-direct {v0, v1}, Landroid/graphics/Paint;-><init>(I)V
    invoke-virtual {p0}, Landroid/widget/ImageView;->getImageTintList()Landroid/content/res/ColorStateList;
    move-result-object v1
    const v2, -0x1f2f38
    if-eqz v1, :tint_done
    invoke-virtual {p0}, Landroid/view/View;->getDrawableState()[I
    move-result-object v3
    invoke-virtual {v1, v3, v2}, Landroid/content/res/ColorStateList;->getColorForState([II)I
    move-result v2
    :tint_done
    invoke-virtual {v0, v2}, Landroid/graphics/Paint;->setColor(I)V
    move-object v4, p1
    move-object v9, v0
    invoke-virtual {p0}, Landroid/view/View;->getWidth()I
    move-result v1
    int-to-float v5, v1
    invoke-virtual {p0}, Landroid/view/View;->getHeight()I
    move-result v1
    int-to-float v6, v1
    invoke-static {v5, v6}, Ljava/lang/Math;->min(FF)F
    move-result v7
    const v1, 0x3f000000
    mul-float/2addr v5, v1
    mul-float/2addr v6, v1
    invoke-virtual {v4, v5, v6}, Landroid/graphics/Canvas;->translate(FF)V
    const v1, 0x3f570a3d
    mul-float/2addr v7, v1
    const/16 v1, 0x1c
    invoke-virtual {v0, v1}, Landroid/graphics/Paint;->setAlpha(I)V
    const v1, 0x3f000000
    mul-float v8, v7, v1
    neg-float v5, v8
    new-instance v3, Landroid/graphics/RectF;
    invoke-direct {v3, v5, v5, v8, v8}, Landroid/graphics/RectF;-><init>(FFFF)V
    const v1, 0x3e8f5c29
    mul-float v6, v7, v1
    invoke-virtual {v4, v3, v6, v6, v9}, Landroid/graphics/Canvas;->drawRoundRect(Landroid/graphics/RectF;FFLandroid/graphics/Paint;)V
    invoke-virtual {p0}, Landroid/view/View;->getResources()Landroid/content/res/Resources;
    move-result-object v1
    invoke-virtual {v1}, Landroid/content/res/Resources;->getDisplayMetrics()Landroid/util/DisplayMetrics;
    move-result-object v1
    iget v1, v1, Landroid/util/DisplayMetrics;->density:F
    const v2, 0x3f4ccccd
    mul-float/2addr v1, v2
    invoke-virtual {v4, v1, v1}, Landroid/graphics/Canvas;->scale(FF)V
    const/16 v1, 0xff
    invoke-virtual {v0, v1}, Landroid/graphics/Paint;->setAlpha(I)V
    sget-object v1, Landroid/graphics/Paint\$Style;->STROKE:Landroid/graphics/Paint\$Style;
    invoke-virtual {v0, v1}, Landroid/graphics/Paint;->setStyle(Landroid/graphics/Paint\$Style;)V
    sget-object v1, Landroid/graphics/Paint\$Cap;->ROUND:Landroid/graphics/Paint\$Cap;
    invoke-virtual {v0, v1}, Landroid/graphics/Paint;->setStrokeCap(Landroid/graphics/Paint\$Cap;)V
    sget-object v1, Landroid/graphics/Paint\$Join;->ROUND:Landroid/graphics/Paint\$Join;
    invoke-virtual {v0, v1}, Landroid/graphics/Paint;->setStrokeJoin(Landroid/graphics/Paint\$Join;)V
    const v1, 0x40000000
    invoke-virtual {v0, v1}, Landroid/graphics/Paint;->setStrokeWidth(F)V
    const v5, 0xc1480000
    const v6, 0xc0e00000
    const v7, 0x40e00000
    const v8, 0x41480000
    invoke-virtual {v3, v5, v6, v7, v8}, Landroid/graphics/RectF;->set(FFFF)V
    const v1, 0x40800000
    invoke-virtual {v4, v3, v1, v1, v9}, Landroid/graphics/Canvas;->drawRoundRect(Landroid/graphics/RectF;FFLandroid/graphics/Paint;)V
    new-instance v2, Landroid/graphics/Path;
    invoke-direct {v2}, Landroid/graphics/Path;-><init>()V
    const v5, 0xc0e00000
    const v6, 0xc1180000
    invoke-virtual {v2, v5, v6}, Landroid/graphics/Path;->moveTo(FF)V
    const v6, 0xc1480000
    invoke-virtual {v2, v5, v6}, Landroid/graphics/Path;->lineTo(FF)V
    const v5, 0x41480000
    invoke-virtual {v2, v5, v6}, Landroid/graphics/Path;->lineTo(FF)V
    const v6, 0x40e00000
    invoke-virtual {v2, v5, v6}, Landroid/graphics/Path;->lineTo(FF)V
    const v5, 0x41180000
    invoke-virtual {v2, v5, v6}, Landroid/graphics/Path;->lineTo(FF)V
    invoke-virtual {v4, v2, v9}, Landroid/graphics/Canvas;->drawPath(Landroid/graphics/Path;Landroid/graphics/Paint;)V
    const v5, 0xc0c80000
    const v6, 0xbf400000
    const v7, 0x3f400000
    const v8, 0x40c80000
    invoke-virtual/range {v4 .. v9}, Landroid/graphics/Canvas;->drawLine(FFFFLandroid/graphics/Paint;)V
    const v5, 0x3f400000
    const v6, 0xbf400000
    const v7, 0xc0c80000
    const v8, 0x40c80000
    invoke-virtual/range {v4 .. v9}, Landroid/graphics/Canvas;->drawLine(FFFFLandroid/graphics/Paint;)V
    invoke-virtual {p1, v10}, Landroid/graphics/Canvas;->restoreToCount(I)V
    :draw_end
    .catch Ljava/lang/Throwable; {:draw_try .. :draw_end} :draw_fail
    return-void
    :draw_fail
    return-void
.end method
SMEOF
echo "close-all: id $CLOSE_ID, button based on $SUPER, code in $CD"

# inactive tabs: the number and the "open" action are taken from the (hidden) strip and shown on a square in the toolbar
cat > $CD/tb/Inactive.smali <<SMEOF
.class public Ltb/Inactive;
.super Ljava/lang/Object;

.field public static count:I
.field public static click:Ljava/lang/Runnable;
.field public static btn:Ltb/InactiveButton;

.method public static setCount(I)V
    .locals 1
    sput p0, Ltb/Inactive;->count:I
    sget-object v0, Ltb/Inactive;->btn:Ltb/InactiveButton;
    if-eqz v0, :done
    :s_try
    invoke-virtual {v0}, Ltb/InactiveButton;->update()V
    :s_end
    .catch Ljava/lang/Throwable; {:s_try .. :s_end} :done
    :done
    return-void
.end method

.method public static setClick(Ljava/lang/Runnable;)V
    .locals 0
    sput-object p0, Ltb/Inactive;->click:Ljava/lang/Runnable;
    return-void
.end method
SMEOF
cat > $CD/tb/InactiveButton.smali <<SMEOF
.class public Ltb/InactiveButton;
.super $SUPER;
.implements Landroid/view/View\$OnClickListener;

.method public constructor <init>(Landroid/content/Context;Landroid/util/AttributeSet;)V
    .locals 0
    invoke-direct {p0, p1, p2}, $SUPER;-><init>(Landroid/content/Context;Landroid/util/AttributeSet;)V
    invoke-virtual {p0, p0}, Landroid/view/View;->setOnClickListener(Landroid/view/View\$OnClickListener;)V
    sput-object p0, Ltb/Inactive;->btn:Ltb/InactiveButton;
    invoke-virtual {p0}, Ltb/InactiveButton;->update()V
    return-void
.end method

.method public update()V
    .locals 2
    sget v0, Ltb/Inactive;->count:I
    if-lez v0, :hide
    const/4 v1, 0x0
    goto :set
    :hide
    const/16 v1, 0x8
    :set
    invoke-virtual {p0, v1}, Landroid/view/View;->setVisibility(I)V
    invoke-virtual {p0}, Landroid/view/View;->invalidate()V
    return-void
.end method

.method public onClick(Landroid/view/View;)V
    .locals 1
    :c_try
    sget-object v0, Ltb/Inactive;->click:Ljava/lang/Runnable;
    if-eqz v0, :c_done
    invoke-interface {v0}, Ljava/lang/Runnable;->run()V
    :c_done
    :c_end
    .catch Ljava/lang/Throwable; {:c_try .. :c_end} :c_fail
    return-void
    :c_fail
    return-void
.end method

# exactly in the middle between the close-all button and the switcher row (they move when the row changes width)
.method public align()V
    .locals 8
    :a_try
    invoke-virtual {p0}, Landroid/view/View;->getParent()Landroid/view/ViewParent;
    move-result-object v0
    instance-of v1, v0, Landroid/widget/FrameLayout;
    if-eqz v1, :a_done
    check-cast v0, Landroid/view/ViewGroup;
    invoke-virtual {v0}, Landroid/view/ViewGroup;->getChildCount()I
    move-result v1
    const/4 v2, 0x0
    const/4 v3, 0x0
    const/4 v4, 0x0
    :a_loop
    if-ge v2, v1, :a_found
    invoke-virtual {v0, v2}, Landroid/view/ViewGroup;->getChildAt(I)Landroid/view/View;
    move-result-object v5
    instance-of v6, v5, Ltb/CloseAllButton;
    if-eqz v6, :a_notclose
    move-object v3, v5
    goto :a_next
    :a_notclose
    if-nez v4, :a_next
    instance-of v6, v5, Landroid/widget/LinearLayout;
    if-eqz v6, :a_next
    move-object v4, v5
    :a_next
    add-int/lit8 v2, v2, 0x1
    goto :a_loop
    :a_found
    if-eqz v3, :a_done
    if-eqz v4, :a_done
    invoke-virtual {v3}, Landroid/view/View;->getRight()I
    move-result v1
    int-to-float v1, v1
    invoke-virtual {v3}, Landroid/view/View;->getWidth()I
    move-result v2
    int-to-float v2, v2
    const v5, 0x3daaaaab
    mul-float/2addr v2, v5
    sub-float/2addr v1, v2
    invoke-virtual {v4}, Landroid/view/View;->getLeft()I
    move-result v2
    int-to-float v2, v2
    add-float/2addr v1, v2
    const/high16 v2, 0x40000000
    div-float/2addr v1, v2
    invoke-virtual {p0}, Landroid/view/View;->getLeft()I
    move-result v5
    invoke-virtual {p0}, Landroid/view/View;->getWidth()I
    move-result v6
    int-to-float v5, v5
    int-to-float v6, v6
    div-float/2addr v6, v2
    add-float/2addr v5, v6
    sub-float/2addr v1, v5
    invoke-virtual {p0}, Landroid/view/View;->getTranslationX()F
    move-result v5
    sub-float v6, v1, v5
    invoke-static {v6}, Ljava/lang/Math;->abs(F)F
    move-result v6
    const/high16 v7, 0x3f000000
    cmpg-float v6, v6, v7
    if-ltz v6, :a_done
    invoke-virtual {p0, v1}, Landroid/view/View;->setTranslationX(F)V
    :a_done
    :a_end
    .catch Ljava/lang/Throwable; {:a_try .. :a_end} :a_fail
    return-void
    :a_fail
    return-void
.end method

# the picture comes from the layout; on top: a faint rounded square behind it and the number in a circle in the corner
.method protected onDraw(Landroid/graphics/Canvas;)V
    .locals 12
    invoke-virtual {p0}, Ltb/InactiveButton;->align()V
    invoke-super {p0, p1}, $SUPER;->onDraw(Landroid/graphics/Canvas;)V
    :d_try
    sget v11, Ltb/Inactive;->count:I
    if-lez v11, :d_done
    new-instance v0, Landroid/graphics/Paint;
    const/4 v1, 0x1
    invoke-direct {v0, v1}, Landroid/graphics/Paint;-><init>(I)V
    invoke-virtual {p0}, Landroid/widget/ImageView;->getImageTintList()Landroid/content/res/ColorStateList;
    move-result-object v1
    const v2, -0x1f2f38
    if-eqz v1, :t_done
    invoke-virtual {p0}, Landroid/view/View;->getDrawableState()[I
    move-result-object v3
    invoke-virtual {v1, v3, v2}, Landroid/content/res/ColorStateList;->getColorForState([II)I
    move-result v2
    :t_done
    invoke-virtual {p0}, Landroid/view/View;->getResources()Landroid/content/res/Resources;
    move-result-object v1
    invoke-virtual {v1}, Landroid/content/res/Resources;->getDisplayMetrics()Landroid/util/DisplayMetrics;
    move-result-object v1
    iget v10, v1, Landroid/util/DisplayMetrics;->density:F
    invoke-virtual {p0}, Landroid/view/View;->getWidth()I
    move-result v5
    int-to-float v5, v5
    invoke-virtual {p0}, Landroid/view/View;->getHeight()I
    move-result v6
    int-to-float v6, v6
    invoke-static {v5, v6}, Ljava/lang/Math;->min(FF)F
    move-result v7
    const v1, 0x3f570a3d
    mul-float/2addr v7, v1
    const v1, 0x3f000000
    mul-float v8, v5, v1
    mul-float v9, v6, v1
    mul-float/2addr v7, v1
    sub-float v4, v8, v7
    sub-float v3, v9, v7
    add-float v6, v8, v7
    add-float v1, v9, v7
    new-instance v8, Landroid/graphics/RectF;
    invoke-direct {v8, v4, v3, v6, v1}, Landroid/graphics/RectF;-><init>(FFFF)V
    const v1, 0x3f0f5c29
    mul-float/2addr v7, v1
    invoke-virtual {v0, v2}, Landroid/graphics/Paint;->setColor(I)V
    const/16 v1, 0x1c
    invoke-virtual {v0, v1}, Landroid/graphics/Paint;->setAlpha(I)V
    invoke-virtual {p1, v8, v7, v7, v0}, Landroid/graphics/Canvas;->drawRoundRect(Landroid/graphics/RectF;FFLandroid/graphics/Paint;)V
    const/16 v1, 0xff
    invoke-virtual {v0, v2}, Landroid/graphics/Paint;->setColor(I)V
    invoke-virtual {v0, v1}, Landroid/graphics/Paint;->setAlpha(I)V
    const/high16 v1, 0x41100000
    mul-float v7, v1, v10
    const/high16 v1, 0x40000000
    mul-float/2addr v1, v10
    sub-float v8, v5, v7
    sub-float/2addr v8, v1
    add-float v9, v7, v1
    invoke-virtual {p1, v8, v9, v7, v0}, Landroid/graphics/Canvas;->drawCircle(FFFLandroid/graphics/Paint;)V
    invoke-static {v2}, Landroid/graphics/Color;->luminance(I)F
    move-result v1
    const/high16 v3, 0x3f000000
    const/4 v4, -0x1
    cmpg-float v1, v1, v3
    if-ltz v1, :txt_color
    const/high16 v4, -0x1000000
    :txt_color
    invoke-virtual {v0, v4}, Landroid/graphics/Paint;->setColor(I)V
    sget-object v1, Landroid/graphics/Paint\$Align;->CENTER:Landroid/graphics/Paint\$Align;
    invoke-virtual {v0, v1}, Landroid/graphics/Paint;->setTextAlign(Landroid/graphics/Paint\$Align;)V
    sget-object v1, Landroid/graphics/Typeface;->DEFAULT_BOLD:Landroid/graphics/Typeface;
    invoke-virtual {v0, v1}, Landroid/graphics/Paint;->setTypeface(Landroid/graphics/Typeface;)Landroid/graphics/Typeface;
    const/high16 v1, 0x41300000
    mul-float/2addr v1, v10
    invoke-virtual {v0, v1}, Landroid/graphics/Paint;->setTextSize(F)V
    const v3, 0x3eb33333
    mul-float/2addr v1, v3
    add-float/2addr v9, v1
    invoke-static {v11}, Ljava/lang/Integer;->toString(I)Ljava/lang/String;
    move-result-object v4
    invoke-virtual {p1, v4, v8, v9, v0}, Landroid/graphics/Canvas;->drawText(Ljava/lang/String;FFLandroid/graphics/Paint;)V
    :d_done
    :d_end
    .catch Ljava/lang/Throwable; {:d_try .. :d_end} :d_fail
    return-void
    :d_fail
    return-void
.end method
SMEOF

# tab switcher: the list starts right below the status bar (the old top toolbar no longer exists)
python3 - code <<'TMEOF'
import glob, re
S = r"\s+(?:\.line \d+\s+)*"
pat = re.compile(r"iget (\w+), p0, (L\w+;)->(\w+):I" + S + r"iget (\w+), p0, \2->(\w+):I" + S + r"add-int/2addr \1, \4")
done = 0; dirs = set()
for f in glob.glob("code/smali*/*.smali"):
    t = open(f).read()
    k = t.find("Landroid/widget/FrameLayout$LayoutParams;->topMargin:I")
    if k < 0 or "ChromeTabbedActivity" not in t: continue
    lo = max(0, k - 2500)
    seg = t[lo:k]
    ms = list(pat.finditer(seg))
    if not ms: continue
    mm = ms[-1]
    first = re.match(r"iget (\w+), p0, L\w+;->\w+:I", seg[mm.start():]).group(0)
    seg2 = seg[:mm.start()] + "const/4 %s, 0x0" % mm.group(1) + seg[mm.start() + len(first):]
    open(f, "w").write(t[:lo] + seg2 + t[k:]); done += 1; dirs.add(f.split("/")[1])
assert done == 1, "tab list top margin code not found: %d" % done
open("top_dirs.txt", "w").write(" ".join("code/" + d for d in sorted(dirs)))
print("tab list top margin: toolbar height removed")
TMEOF
KEEP="$KEEP $(cat top_dirs.txt)"

# tab grid columns: setting "Вид вкладок" (2..10, default 2) and the card detail by the number of columns
python3 - code "$CD" public.xml <<'COLEOF'
import glob, os, re, sys
code, CD, pub = sys.argv[1:4]
def rid(name):
    m = re.search(r'type="id" name="%s" id="(0x[0-9a-f]+)"' % name, open(pub).read())
    assert m, "id %s not found" % name
    return m.group(1)
TT, FAV, ACT = rid("tab_title"), rid("tab_favicon"), rid("action_button")
def rd(pattern):
    f = glob.glob(code + "/smali*/" + pattern)
    assert len(f) == 1, pattern
    return f[0], open(f[0]).read()
_, lp = rd("androidx/preference/ListPreference.smali")
fld = re.findall(r"\.field public (\w+):\[Ljava/lang/CharSequence;", lp)
ENT, VAL = fld[0], fld[1]
VALF = re.search(r"\.field public (\w+):Ljava/lang/String;", lp).group(1)        # the chosen value
SETF = re.search(r"\.field public (\w+):Z", lp).group(1)                          # "value is set"
_, pf = rd("androidx/preference/Preference.smali")
ml = re.search(r"iget-object (\w+), p0, Landroidx/preference/Preference;->(\w+):(L\w+;)\s+(?:\.line \d+\s+)*if-\w+ \1, :\w+\s+(?:\.line \d+\s+)*invoke-interface \{\1, p0, p1\}, \3->(\w+)\(Landroidx/preference/Preference;Ljava/lang/Object;\)Z", pf)
assert ml, "preference change listener not found"
LF, LI, LM = ml.group(2), ml.group(3), ml.group(4)
gpath, g = rd("androidx/recyclerview/widget/GridLayoutManager.smali")
rv = re.search(r"iget-object \w+, p0, L(\w+);->(\w+):Landroidx/recyclerview/widget/RecyclerView;", g)
assert rv, "layout manager's recycler view field not found"
LMC = rv.group(1)
_, rvs = rd("androidx/recyclerview/widget/RecyclerView.smali")
RVF = re.search(r"\.field public (\w+):L%s;" % LMC, rvs).group(1)
m = re.search(r"\.method public final (\w+)\(I\)V\s+\.locals (\d+)\s+(?:\.line \d+\s+)*iget v0, p0, Landroidx/recyclerview/widget/GridLayoutManager;->F:I\s+(?:\.line \d+\s+)*if-eq p1, v0, :cond_\w+", g)
assert m and int(m.group(2)) >= 1, "span count setter not found"
SPAN = m.group(1)
names = ["2 (по умолчанию)"] + [str(i) for i in range(3, 11)]
vals = [str(i) for i in range(2, 11)]
put = ""
for i in range(9):
    put += '    const/16 v3, %d\n    const-string v4, "%s"\n    aput-object v4, v1, v3\n    const-string v4, "%s"\n    aput-object v4, v2, v3\n' % (i, names[i], vals[i])
open(CD + "/tb/ColumnsPreference.smali", "w").write(""".class public Ltb/ColumnsPreference;
.super Lorg/chromium/components/browser_ui/settings/ChromeBaseListPreference;
.implements %(LI)s

.field public tbctx:Landroid/content/Context;

.method public constructor <init>(Landroid/content/Context;Landroid/util/AttributeSet;)V
    .locals 5
    invoke-direct {p0, p1, p2}, Lorg/chromium/components/browser_ui/settings/ChromeBaseListPreference;-><init>(Landroid/content/Context;Landroid/util/AttributeSet;)V
    iput-object p1, p0, Ltb/ColumnsPreference;->tbctx:Landroid/content/Context;
    const/16 v0, 0x9
    new-array v1, v0, [Ljava/lang/CharSequence;
    new-array v2, v0, [Ljava/lang/CharSequence;
%(put)s    iput-object v1, p0, Landroidx/preference/ListPreference;->%(ENT)s:[Ljava/lang/CharSequence;
    iput-object v2, p0, Landroidx/preference/ListPreference;->%(VAL)s:[Ljava/lang/CharSequence;
    invoke-static {p1}, Ltb/Cols;->load(Landroid/content/Context;)Ljava/lang/String;
    move-result-object v0
    iput-object v0, p0, Landroidx/preference/ListPreference;->%(VALF)s:Ljava/lang/String;
    const/4 v0, 0x1
    iput-boolean v0, p0, Landroidx/preference/ListPreference;->%(SETF)s:Z
    iput-object p0, p0, Landroidx/preference/Preference;->%(LF)s:%(LI)s
    return-void
.end method

# a new value is chosen in the dialog: keep it in our own storage
.method public %(LM)s(Landroidx/preference/Preference;Ljava/lang/Object;)Z
    .locals 2
    :s_try
    check-cast p2, Ljava/lang/String;
    iget-object v0, p0, Ltb/ColumnsPreference;->tbctx:Landroid/content/Context;
    invoke-static {v0, p2}, Ltb/Cols;->save(Landroid/content/Context;Ljava/lang/String;)V
    :s_end
    .catch Ljava/lang/Throwable; {:s_try .. :s_end} :s_fail
    :s_fail
    const/4 v0, 0x1
    return v0
.end method
""" % dict(LI=LI, put=put, ENT=ENT, VAL=VAL, VALF=VALF, SETF=SETF, LF=LF, LM=LM))
open(CD + "/tb/Cols.smali", "w").write(""".class public Ltb/Cols;
.super Ljava/lang/Object;

.method public static prefs(Landroid/content/Context;)Landroid/content/SharedPreferences;
    .locals 2
    const-string v0, "tb_tabs_view"
    const/4 v1, 0x0
    invoke-virtual {p0, v0, v1}, Landroid/content/Context;->getSharedPreferences(Ljava/lang/String;I)Landroid/content/SharedPreferences;
    move-result-object v0
    return-object v0
.end method

.method public static load(Landroid/content/Context;)Ljava/lang/String;
    .locals 3
    invoke-static {p0}, Ltb/Cols;->prefs(Landroid/content/Context;)Landroid/content/SharedPreferences;
    move-result-object v0
    const-string v1, "columns"
    const-string v2, "2"
    invoke-interface {v0, v1, v2}, Landroid/content/SharedPreferences;->getString(Ljava/lang/String;Ljava/lang/String;)Ljava/lang/String;
    move-result-object v0
    return-object v0
.end method

.method public static save(Landroid/content/Context;Ljava/lang/String;)V
    .locals 3
    invoke-static {p0}, Ltb/Cols;->prefs(Landroid/content/Context;)Landroid/content/SharedPreferences;
    move-result-object v0
    invoke-interface {v0}, Landroid/content/SharedPreferences;->edit()Landroid/content/SharedPreferences$Editor;
    move-result-object v0
    const-string v1, "columns"
    invoke-interface {v0, v1, p1}, Landroid/content/SharedPreferences$Editor;->putString(Ljava/lang/String;Ljava/lang/String;)Landroid/content/SharedPreferences$Editor;
    move-result-object v0
    invoke-interface {v0}, Landroid/content/SharedPreferences$Editor;->commit()Z
    return-void
.end method

# number of columns (2..10)
.method public static count(Landroid/content/Context;)I
    .locals 3
    :c_try
    invoke-static {p0}, Ltb/Cols;->load(Landroid/content/Context;)Ljava/lang/String;
    move-result-object v0
    invoke-static {v0}, Ljava/lang/Integer;->parseInt(Ljava/lang/String;)I
    move-result v0
    const/4 v1, 0x2
    if-ge v0, v1, :c_lo
    move v0, v1
    :c_lo
    const/16 v1, 0xa
    if-le v0, v1, :c_ok
    move v0, v1
    :c_ok
    return v0
    :c_end
    .catch Ljava/lang/Throwable; {:c_try .. :c_end} :c_fail
    :c_fail
    const/4 v0, 0x2
    return v0
.end method

# span count of the tab grid: the setting instead of the computed value (only for the tab list)
.method public static span(Landroid/view/View;I)I
    .locals 2
    if-nez p0, :s_view
    return p1
    :s_view
    instance-of v0, p0, Lorg/chromium/chrome/browser/tasks/tab_management/TabListRecyclerView;
    if-nez v0, :s_tab
    return p1
    :s_tab
    invoke-virtual {p0}, Landroid/view/View;->getContext()Landroid/content/Context;
    move-result-object v0
    invoke-static {v0}, Ltb/Cols;->count(Landroid/content/Context;)I
    move-result v0
    return v0
.end method

# the tab list asks for its columns on every layout (the grid was created before the setting could be read)
.method public static apply(Landroid/view/View;)V
    .locals 3
    :a_try
    check-cast p0, Landroidx/recyclerview/widget/RecyclerView;
    iget-object v0, p0, Landroidx/recyclerview/widget/RecyclerView;->%(RVF)s:L%(LMC)s;
    instance-of v1, v0, Landroidx/recyclerview/widget/GridLayoutManager;
    if-eqz v1, :a_done
    check-cast v0, Landroidx/recyclerview/widget/GridLayoutManager;
    invoke-virtual {p0}, Landroid/view/View;->getContext()Landroid/content/Context;
    move-result-object v1
    invoke-static {v1}, Ltb/Cols;->count(Landroid/content/Context;)I
    move-result v1
    invoke-virtual {v0, v1}, Landroidx/recyclerview/widget/GridLayoutManager;->%(SPAN)s(I)V
    :a_done
    :a_end
    .catch Ljava/lang/Throwable; {:a_try .. :a_end} :a_fail
    return-void
    :a_fail
    return-void
.end method

# card detail: 2-4 columns: all; 5-7: no title (header shrinks to the icons row); 8-10: preview only; the title breaks the line as late as possible
.method public static detail(Landroid/view/View;)V
    .locals 12
    :d_try
    invoke-virtual {p0}, Landroid/view/View;->getContext()Landroid/content/Context;
    move-result-object v0
    invoke-static {v0}, Ltb/Cols;->count(Landroid/content/Context;)I
    move-result v0
    const/4 v5, 0x0
    const/4 v6, 0x0
    const/4 v7, 0x0
    const/4 v1, 0x5
    if-lt v0, v1, :d_set
    const/4 v5, 0x4
    const/16 v1, 0x8
    if-lt v0, v1, :d_set
    const/16 v6, 0x8
    const/16 v7, 0x8
    :d_set
    const v1, %(TT)s
    invoke-virtual {p0, v1}, Landroid/view/View;->findViewById(I)Landroid/view/View;
    move-result-object v2
    if-eqz v2, :d_t
    invoke-virtual {v2, v5}, Landroid/view/View;->setVisibility(I)V
    instance-of v3, v2, Landroid/widget/TextView;
    if-eqz v3, :d_h
    move-object v3, v2
    check-cast v3, Landroid/widget/TextView;
    const/4 v4, 0x0
    invoke-virtual {v3, v4}, Landroid/widget/TextView;->setBreakStrategy(I)V
    :d_h
    invoke-virtual {v2}, Landroid/view/View;->getLayoutParams()Landroid/view/ViewGroup$LayoutParams;
    move-result-object v3
    if-eqz v3, :d_t
    invoke-virtual {v2, v1}, Landroid/view/View;->getTag(I)Ljava/lang/Object;
    move-result-object v4
    if-nez v4, :d_have
    iget v4, v3, Landroid/view/ViewGroup$LayoutParams;->height:I
    invoke-static {v4}, Ljava/lang/Integer;->valueOf(I)Ljava/lang/Integer;
    move-result-object v4
    invoke-virtual {v2, v1, v4}, Landroid/view/View;->setTag(ILjava/lang/Object;)V
    :d_have
    check-cast v4, Ljava/lang/Integer;
    invoke-virtual {v4}, Ljava/lang/Integer;->intValue()I
    move-result v4
    const/4 v8, 0x5
    if-lt v0, v8, :d_hset
    const/16 v8, 0x8
    if-lt v0, v8, :d_row
    const/4 v4, 0x1
    goto :d_hset
    :d_row
    invoke-virtual {p0}, Landroid/view/View;->getResources()Landroid/content/res/Resources;
    move-result-object v8
    invoke-virtual {v8}, Landroid/content/res/Resources;->getDisplayMetrics()Landroid/util/DisplayMetrics;
    move-result-object v8
    iget v8, v8, Landroid/util/DisplayMetrics;->density:F
    const/high16 v9, 0x41c00000
    mul-float/2addr v8, v9
    float-to-int v4, v8
    :d_hset
    iget v8, v3, Landroid/view/ViewGroup$LayoutParams;->height:I
    if-eq v8, v4, :d_t
    iput v4, v3, Landroid/view/ViewGroup$LayoutParams;->height:I
    invoke-virtual {v2, v3}, Landroid/view/View;->setLayoutParams(Landroid/view/ViewGroup$LayoutParams;)V
    :d_t
    const v1, %(FAV)s
    invoke-virtual {p0, v1}, Landroid/view/View;->findViewById(I)Landroid/view/View;
    move-result-object v2
    if-eqz v2, :d_f
    invoke-virtual {v2, v6}, Landroid/view/View;->setVisibility(I)V
    :d_f
    const v1, %(ACT)s
    invoke-virtual {p0, v1}, Landroid/view/View;->findViewById(I)Landroid/view/View;
    move-result-object v2
    if-eqz v2, :d_a
    invoke-virtual {v2, v7}, Landroid/view/View;->setVisibility(I)V
    :d_a
    :d_end
    .catch Ljava/lang/Throwable; {:d_try .. :d_end} :d_fail
    return-void
    :d_fail
    return-void
.end method
""" % dict(TT=TT, FAV=FAV, ACT=ACT, RVF=RVF, LMC=LMC, SPAN=SPAN))

# hook 1: the span count setter of the grid layout manager
hook = "\n    iget-object v0, p0, L%s;->%s:Landroidx/recyclerview/widget/RecyclerView;\n    invoke-static {v0, p1}, Ltb/Cols;->span(Landroid/view/View;I)I\n    move-result p1\n" % (rv.group(1), rv.group(2))
li = g.index("\n", g.index(".locals", m.start()))
g = g[:li] + hook + g[li:]
open(gpath, "w").write(g)
# hook 2: every time a tab card is attached; the card is nearly square
tf, t = rd("org/chromium/chrome/browser/tasks/tab_management/TabGridView.smali")
mm = t.index(".method public final onAttachedToWindow()V")
li = t.index("\n", t.index(".locals", mm))
t = t[:li] + "\n    invoke-static {p0}, Ltb/Cols;->detail(Landroid/view/View;)V" + t[li:]
sup = re.search(r"^\.super (L[\w/$]+;)", t, re.M).group(1)
assert ".method public final onMeasure(II)V" not in t, "TabGridView already measures itself"
t = t.rstrip("\n") + """

.method public final onMeasure(II)V
    .locals 3
    invoke-static {p1}, Landroid/view/View$MeasureSpec;->getSize(I)I
    move-result v0
    if-lez v0, :m_super
    int-to-float v0, v0
    const v1, 0x3f8a3d71
    mul-float/2addr v0, v1
    float-to-int v0, v0
    const/high16 v1, 0x40000000
    invoke-static {v0, v1}, Landroid/view/View$MeasureSpec;->makeMeasureSpec(II)I
    move-result p2
    :m_super
    invoke-super {p0, p1, p2}, %s->onMeasure(II)V
    return-void
.end method
""" % sup
open(tf, "w").write(t)
# hook 3: the tab list applies the columns on every layout
lf, lt = rd("org/chromium/chrome/browser/tasks/tab_management/TabListRecyclerView.smali")
mm = lt.index(".method public final onLayout(ZIIII)V")
li = lt.index("\n", lt.index(".locals", mm))
lt = lt[:li] + "\n    invoke-static {p0}, Ltb/Cols;->apply(Landroid/view/View;)V" + lt[li:]
open(lf, "w").write(lt)
# the main code file has no room for new method references: these classes move to the extra code file
dirs = set()
for f in (gpath, tf, lf):
    dirs.add(f.split("/")[1])
    rel = f.split("/", 2)[2]
    dst = os.path.join(CD, rel); os.makedirs(os.path.dirname(dst), exist_ok=True)
    os.rename(f, dst)
open("cols_dirs.txt", "w").write(" ".join("code/" + d for d in sorted(dirs)))
print("tab columns: hooks in grid manager, card and tab list")
COLEOF
KEEP="$KEEP $(cat cols_dirs.txt)"

# tab card footer (2 columns): site and "how long ago" in a small plate at the bottom of the card
python3 - code "$CD" public.xml <<'INFOEOF'
import glob, os, re, sys
code, CD, pub = sys.argv[1:4]
TT = re.search(r'type="id" name="tab_title" id="(0x[0-9a-f]+)"', open(pub).read()).group(1)
gf = glob.glob(code + "/smali*/org/chromium/url/GURL.smali"); assert len(gf) == 1, "GURL not found"
SPECF = re.search(r"\.field public (\w+):Ljava/lang/String;", open(gf[0]).read()).group(1)
# the tab's timestamp getter: the one stored into the saved tab state
TSM = None
for f in glob.glob(code + "/smali*/*.smali"):
    t = open(f).read()
    if "Lorg/chromium/chrome/browser/tab/TabState;->" not in t: continue
    m = re.search(r"Lorg/chromium/chrome/browser/tab/Tab;->(\w+)\(\)J", t)
    if m and t.count("TabState;->") > 6:
        TSM = m.group(1); break
assert TSM, "tab timestamp getter not found"
INFO = r""".class public Ltb/Info;
.super Ljava/lang/Object;

.field public static map:Ljava/util/HashMap;

# every card model creation: remember site and time of the tab under its title
.method public static note(Lorg/chromium/chrome/browser/tab/Tab;)V
    .locals 8
    :n_try
    if-nez p0, :n_ok
    return-void
    :n_ok
    sget-object v0, Ltb/Info;->map:Ljava/util/HashMap;
    if-nez v0, :n_have
    new-instance v0, Ljava/util/HashMap;
    invoke-direct {v0}, Ljava/util/HashMap;-><init>()V
    sput-object v0, Ltb/Info;->map:Ljava/util/HashMap;
    :n_have
    invoke-interface {p0}, Lorg/chromium/chrome/browser/tab/Tab;->getUrl()Lorg/chromium/url/GURL;
    move-result-object v1
    iget-object v1, v1, Lorg/chromium/url/GURL;->__SPEC__:Ljava/lang/String;
    invoke-static {v1}, Landroid/net/Uri;->parse(Ljava/lang/String;)Landroid/net/Uri;
    move-result-object v2
    invoke-virtual {v2}, Landroid/net/Uri;->getHost()Ljava/lang/String;
    move-result-object v2
    if-nez v2, :n_host
    move-object v2, v1
    :n_host
    const-string v3, "www."
    invoke-virtual {v2, v3}, Ljava/lang/String;->startsWith(Ljava/lang/String;)Z
    move-result v3
    if-eqz v3, :n_nowww
    const/4 v3, 0x4
    invoke-virtual {v2, v3}, Ljava/lang/String;->substring(I)Ljava/lang/String;
    move-result-object v2
    :n_nowww
    invoke-interface {p0}, Lorg/chromium/chrome/browser/tab/Tab;->getTitle()Ljava/lang/String;
    move-result-object v3
    invoke-interface {p0}, Lorg/chromium/chrome/browser/tab/Tab;->__TS__()J
    move-result-wide v4
    new-instance v6, Ljava/lang/StringBuilder;
    invoke-direct {v6}, Ljava/lang/StringBuilder;-><init>()V
    invoke-virtual {v6, v2}, Ljava/lang/StringBuilder;->append(Ljava/lang/String;)Ljava/lang/StringBuilder;
    const-string v7, "|"
    invoke-virtual {v6, v7}, Ljava/lang/StringBuilder;->append(Ljava/lang/String;)Ljava/lang/StringBuilder;
    invoke-virtual {v6, v4, v5}, Ljava/lang/StringBuilder;->append(J)Ljava/lang/StringBuilder;
    invoke-virtual {v6}, Ljava/lang/StringBuilder;->toString()Ljava/lang/String;
    move-result-object v6
    if-eqz v3, :n_nt
    invoke-virtual {v0, v3, v6}, Ljava/util/HashMap;->put(Ljava/lang/Object;Ljava/lang/Object;)Ljava/lang/Object;
    :n_nt
    invoke-virtual {v0, v2, v6}, Ljava/util/HashMap;->put(Ljava/lang/Object;Ljava/lang/Object;)Ljava/lang/Object;
    :n_end
    .catch Ljava/lang/Throwable; {:n_try .. :n_end} :n_fail
    return-void
    :n_fail
    return-void
.end method

.method public static rel(J)Ljava/lang/String;
    .locals 5
    const-wide/32 v0, 0xea60
    cmp-long v2, p0, v0
    if-gez v2, :r_min
    const-string v0, "сейчас"
    return-object v0
    :r_min
    div-long/2addr p0, v0
    const-wide/16 v0, 0x3c
    cmp-long v2, p0, v0
    if-gez v2, :r_hour
    long-to-int v2, p0
    const-string v3, " мин"
    goto :r_fmt
    :r_hour
    div-long/2addr p0, v0
    const-wide/16 v0, 0x18
    cmp-long v2, p0, v0
    if-gez v2, :r_day
    long-to-int v2, p0
    const-string v3, " ч"
    goto :r_fmt
    :r_day
    div-long/2addr p0, v0
    long-to-int v2, p0
    const-string v3, " дн"
    :r_fmt
    invoke-static {v2}, Ljava/lang/Integer;->toString(I)Ljava/lang/String;
    move-result-object v4
    invoke-virtual {v4, v3}, Ljava/lang/String;->concat(Ljava/lang/String;)Ljava/lang/String;
    move-result-object v4
    return-object v4
.end method

# drawn on top of the card (2 columns only): "site · time ago"
.method public static draw(Landroid/view/View;Landroid/graphics/Canvas;)V
    .locals 15
    :d_try
    sget-object v0, Ltb/Info;->map:Ljava/util/HashMap;
    if-eqz v0, :d_done
    invoke-virtual {p0}, Landroid/view/View;->getContext()Landroid/content/Context;
    move-result-object v1
    invoke-static {v1}, Ltb/Cols;->count(Landroid/content/Context;)I
    move-result v2
    const/4 v3, 0x2
    if-ne v2, v3, :d_done
    const v3, __TT__
    invoke-virtual {p0, v3}, Landroid/view/View;->findViewById(I)Landroid/view/View;
    move-result-object v3
    instance-of v4, v3, Landroid/widget/TextView;
    if-eqz v4, :d_done
    check-cast v3, Landroid/widget/TextView;
    invoke-virtual {v3}, Landroid/widget/TextView;->getText()Ljava/lang/CharSequence;
    move-result-object v3
    if-eqz v3, :d_done
    invoke-virtual {v3}, Ljava/lang/Object;->toString()Ljava/lang/String;
    move-result-object v3
    invoke-virtual {v0, v3}, Ljava/util/HashMap;->get(Ljava/lang/Object;)Ljava/lang/Object;
    move-result-object v3
    if-eqz v3, :d_done
    check-cast v3, Ljava/lang/String;
    const/16 v4, 0x7c
    invoke-virtual {v3, v4}, Ljava/lang/String;->indexOf(I)I
    move-result v4
    const/4 v5, 0x0
    invoke-virtual {v3, v5, v4}, Ljava/lang/String;->substring(II)Ljava/lang/String;
    move-result-object v6
    add-int/lit8 v4, v4, 0x1
    invoke-virtual {v3, v4}, Ljava/lang/String;->substring(I)Ljava/lang/String;
    move-result-object v7
    invoke-static {v7}, Ljava/lang/Long;->parseLong(Ljava/lang/String;)J
    move-result-wide v7
    const-wide/16 v9, 0x0
    cmp-long v11, v7, v9
    if-lez v11, :d_text
    invoke-static {}, Ljava/lang/System;->currentTimeMillis()J
    move-result-wide v9
    sub-long/2addr v9, v7
    invoke-static {v9, v10}, Ltb/Info;->rel(J)Ljava/lang/String;
    move-result-object v7
    new-instance v8, Ljava/lang/StringBuilder;
    invoke-direct {v8}, Ljava/lang/StringBuilder;-><init>()V
    invoke-virtual {v8, v6}, Ljava/lang/StringBuilder;->append(Ljava/lang/String;)Ljava/lang/StringBuilder;
    const-string v9, " · "
    invoke-virtual {v8, v9}, Ljava/lang/StringBuilder;->append(Ljava/lang/String;)Ljava/lang/StringBuilder;
    invoke-virtual {v8, v7}, Ljava/lang/StringBuilder;->append(Ljava/lang/String;)Ljava/lang/StringBuilder;
    invoke-virtual {v8}, Ljava/lang/StringBuilder;->toString()Ljava/lang/String;
    move-result-object v6
    :d_text
    move-object/from16 v9, p1
    invoke-virtual {p0}, Landroid/view/View;->getResources()Landroid/content/res/Resources;
    move-result-object v1
    invoke-virtual {v1}, Landroid/content/res/Resources;->getDisplayMetrics()Landroid/util/DisplayMetrics;
    move-result-object v1
    iget v10, v1, Landroid/util/DisplayMetrics;->density:F
    new-instance v0, Landroid/graphics/Paint;
    const/4 v1, 0x1
    invoke-direct {v0, v1}, Landroid/graphics/Paint;-><init>(I)V
    const/high16 v1, 0x41200000
    mul-float/2addr v1, v10
    invoke-virtual {v0, v1}, Landroid/graphics/Paint;->setTextSize(F)V
    invoke-virtual {v0, v6}, Landroid/graphics/Paint;->measureText(Ljava/lang/String;)F
    move-result v1
    const/high16 v2, 0x41000000
    mul-float v4, v2, v10
    invoke-virtual {p0}, Landroid/view/View;->getHeight()I
    move-result v5
    int-to-float v5, v5
    sub-float v11, v5, v4
    const/high16 v2, 0x41a00000
    mul-float/2addr v2, v10
    sub-float v12, v11, v2
    const/high16 v2, 0x40c00000
    mul-float v13, v2, v10
    add-float v14, v4, v1
    add-float/2addr v14, v13
    add-float/2addr v14, v13
    new-instance v5, Landroid/graphics/RectF;
    invoke-direct {v5, v4, v12, v14, v11}, Landroid/graphics/RectF;-><init>(FFFF)V
    const/high16 v2, 0x41200000
    mul-float/2addr v2, v10
    const v3, -0x4d000000
    invoke-virtual {v0, v3}, Landroid/graphics/Paint;->setColor(I)V
    invoke-virtual {v9, v5, v2, v2, v0}, Landroid/graphics/Canvas;->drawRoundRect(Landroid/graphics/RectF;FFLandroid/graphics/Paint;)V
    const/4 v3, -0x1
    invoke-virtual {v0, v3}, Landroid/graphics/Paint;->setColor(I)V
    add-float v1, v4, v13
    const/high16 v2, 0x40d00000
    mul-float/2addr v2, v10
    sub-float v2, v11, v2
    invoke-virtual {v9, v6, v1, v2, v0}, Landroid/graphics/Canvas;->drawText(Ljava/lang/String;FFLandroid/graphics/Paint;)V
    :d_done
    :d_end
    .catch Ljava/lang/Throwable; {:d_try .. :d_end} :d_fail
    return-void
    :d_fail
    return-void
.end method
"""
open(CD + "/tb/Info.smali", "w").write(INFO.replace("__SPEC__", SPECF).replace("__TS__", TSM).replace("__TT__", TT))
# hook 1: model creation of a card (title/favicon/...) remembers site and time
cands = []
for f in glob.glob(code + "/smali*/*.smali"):
    t = open(f).read()
    m = re.search(r"\.method (public|private|protected)( static)?( final)? (\w+)\(Lorg/chromium/ui/modelutil/PropertyModel;ILorg/chromium/chrome/browser/tab/Tab;ZZ\)V", t)
    if m: cands.append((f, t, m))
assert len(cands) == 1, "card model creation not found: %d" % len(cands)
f, t, m = cands[0]
reg = "p2" if m.group(2) else "p3"
li = t.index("\n", t.index(".locals", m.start()))
t = t[:li] + "\n    invoke-static {%s}, Ltb/Info;->note(Lorg/chromium/chrome/browser/tab/Tab;)V" % reg + t[li:]
open(f, "w").write(t)
dirs = {f.split("/")[1]}
rel = f.split("/", 2)[2]; dst = os.path.join(CD, rel); os.makedirs(os.path.dirname(dst), exist_ok=True); os.rename(f, dst)
# hook 2: the card draws the plate over itself
tf = glob.glob(code + "/smali*/org/chromium/chrome/browser/tasks/tab_management/TabGridView.smali")
if not tf:
    tf = glob.glob(CD + "/org/chromium/chrome/browser/tasks/tab_management/TabGridView.smali")
assert len(tf) == 1, "TabGridView not found"
tt = open(tf[0]).read()
sup = re.search(r"^\.super (L[\w/$]+;)", tt, re.M).group(1)
assert "dispatchDraw" not in tt, "TabGridView already draws itself"
tt = tt.rstrip("\n") + """

.method protected dispatchDraw(Landroid/graphics/Canvas;)V
    .locals 0
    invoke-super {p0, p1}, %s->dispatchDraw(Landroid/graphics/Canvas;)V
    invoke-static {p0, p1}, Ltb/Info;->draw(Landroid/view/View;Landroid/graphics/Canvas;)V
    return-void
.end method
""" % sup
open(tf[0], "w").write(tt)
open("info_dirs.txt", "w").write(" ".join("code/" + d for d in sorted(dirs)))
print("tab card footer: model hook in", f)
INFOEOF
KEEP="$KEEP $(cat info_dirs.txt)"

# search: the loupe button shows the search field (at the top, semi-transparent) and opens the search in it
cat > $CD/tb/Search.smali <<SMEOF
.class public Ltb/Search;
.super Ljava/lang/Object;

.field public static open:Z
.field public static box:Ltb/SearchBox;

.method public static toggle()V
    .locals 3
    sget-boolean v0, Ltb/Search;->open:Z
    const/4 v1, 0x1
    xor-int/2addr v0, v1
    sput-boolean v0, Ltb/Search;->open:Z
    sget-object v1, Ltb/Search;->box:Ltb/SearchBox;
    if-eqz v1, :done
    if-eqz v0, :hide
    invoke-virtual {v1}, Ltb/SearchBox;->attachTop()V
    const/4 v2, 0x0
    invoke-virtual {v1, v2}, Ltb/SearchBox;->setVisibility(I)V
    invoke-virtual {v1}, Ltb/SearchBox;->arm()V
    invoke-virtual {v1}, Landroid/view/View;->performClick()Z
    goto :done
    :hide
    const/16 v2, 0x8
    invoke-virtual {v1, v2}, Ltb/SearchBox;->setVisibility(I)V
    :done
    return-void
.end method
SMEOF
cat > $CD/tb/SearchBox.smali <<SMEOF
.class public Ltb/SearchBox;
.super Landroid/widget/LinearLayout;
.implements Ljava/lang/Runnable;

.field public seen:Z
.field public ticks:I

.method public constructor <init>(Landroid/content/Context;Landroid/util/AttributeSet;)V
    .locals 1
    invoke-direct {p0, p1, p2}, Landroid/widget/LinearLayout;-><init>(Landroid/content/Context;Landroid/util/AttributeSet;)V
    sput-object p0, Ltb/Search;->box:Ltb/SearchBox;
    const/high16 v0, 0x3f800000
    invoke-virtual {p0, v0}, Ltb/SearchBox;->setAlpha(F)V
    return-void
.end method

# hidden until the loupe is pressed, whatever the code asks
.method public setVisibility(I)V
    .locals 1
    sget-boolean v0, Ltb/Search;->open:Z
    if-nez v0, :go
    const/16 p1, 0x8
    :go
    invoke-super {p0, p1}, Landroid/widget/LinearLayout;->setVisibility(I)V
    return-void
.end method

# the field leaves the toolbar and sits at the top of the screen (below the status bar), over the tabs
.method public attachTop()V
    .locals 9
    :t_try
    invoke-virtual {p0}, Landroid/view/View;->getResources()Landroid/content/res/Resources;
    move-result-object v0
    invoke-virtual {v0}, Landroid/content/res/Resources;->getDisplayMetrics()Landroid/util/DisplayMetrics;
    move-result-object v0
    iget v1, v0, Landroid/util/DisplayMetrics;->density:F
    iget v0, v0, Landroid/util/DisplayMetrics;->heightPixels:I
    int-to-float v0, v0
    const v2, 0x3f333333
    mul-float/2addr v0, v2
    invoke-virtual {p0}, Landroid/view/View;->getParent()Landroid/view/ViewParent;
    move-result-object v2
    const/4 v3, 0x0
    const/4 v4, 0x0
    :t_loop
    const/4 v5, 0x6
    if-ge v4, v5, :t_found
    instance-of v5, v2, Landroid/widget/FrameLayout;
    if-eqz v5, :t_next
    move-object v5, v2
    check-cast v5, Landroid/view/View;
    invoke-virtual {v5}, Landroid/view/View;->getHeight()I
    move-result v6
    int-to-float v6, v6
    cmpl-float v6, v6, v0
    if-ltz v6, :t_next
    move-object v3, v5
    goto :t_found
    :t_next
    instance-of v5, v2, Landroid/view/View;
    if-eqz v5, :t_found
    check-cast v2, Landroid/view/View;
    invoke-virtual {v2}, Landroid/view/View;->getParent()Landroid/view/ViewParent;
    move-result-object v2
    add-int/lit8 v4, v4, 0x1
    goto :t_loop
    :t_found
    if-eqz v3, :t_done
    check-cast v3, Landroid/view/ViewGroup;
    invoke-virtual {p0}, Landroid/view/View;->getParent()Landroid/view/ViewParent;
    move-result-object v5
    if-ne v5, v3, :t_move
    goto :t_done
    :t_move
    instance-of v6, v5, Landroid/view/ViewGroup;
    if-eqz v6, :t_done
    check-cast v5, Landroid/view/ViewGroup;
    invoke-virtual {v5, p0}, Landroid/view/ViewGroup;->removeView(Landroid/view/View;)V
    const/high16 v6, 0x41400000
    mul-float/2addr v6, v1
    float-to-int v6, v6
    const/4 v7, 0x0
    invoke-virtual {p0}, Landroid/view/View;->getRootWindowInsets()Landroid/view/WindowInsets;
    move-result-object v8
    if-eqz v8, :t_noinset
    invoke-static {}, Landroid/view/WindowInsets\$Type;->statusBars()I
    move-result v7
    invoke-virtual {v8, v7}, Landroid/view/WindowInsets;->getInsets(I)Landroid/graphics/Insets;
    move-result-object v8
    iget v7, v8, Landroid/graphics/Insets;->top:I
    :t_noinset
    new-instance v8, Landroid/widget/FrameLayout\$LayoutParams;
    const/4 v5, -0x1
    const/4 v0, -0x2
    const/16 v2, 0x30
    invoke-direct {v8, v5, v0, v2}, Landroid/widget/FrameLayout\$LayoutParams;-><init>(III)V
    add-int/2addr v7, v6
    invoke-virtual {v8, v6, v7, v6, v6}, Landroid/widget/FrameLayout\$LayoutParams;->setMargins(IIII)V
    invoke-virtual {v3, p0, v8}, Landroid/view/ViewGroup;->addView(Landroid/view/View;Landroid/view/ViewGroup\$LayoutParams;)V
    :t_done
    :t_end
    .catch Ljava/lang/Throwable; {:t_try .. :t_end} :t_fail
    return-void
    :t_fail
    return-void
.end method

# the field goes away by itself when the search is left: the keyboard was shown and is gone, or it never came
.method public arm()V
    .locals 3
    const/4 v0, 0x0
    iput-boolean v0, p0, Ltb/SearchBox;->seen:Z
    iput v0, p0, Ltb/SearchBox;->ticks:I
    invoke-virtual {p0, p0}, Landroid/view/View;->removeCallbacks(Ljava/lang/Runnable;)Z
    const-wide/16 v1, 0x1f4
    invoke-virtual {p0, p0, v1, v2}, Landroid/view/View;->postDelayed(Ljava/lang/Runnable;J)Z
    return-void
.end method

.method public run()V
    .locals 5
    :r_try
    sget-boolean v0, Ltb/Search;->open:Z
    if-eqz v0, :r_done
    invoke-virtual {p0}, Landroid/view/View;->getRootWindowInsets()Landroid/view/WindowInsets;
    move-result-object v0
    const/4 v1, 0x0
    if-eqz v0, :r_ime
    invoke-static {}, Landroid/view/WindowInsets\$Type;->ime()I
    move-result v2
    invoke-virtual {v0, v2}, Landroid/view/WindowInsets;->isVisible(I)Z
    move-result v1
    :r_ime
    if-eqz v1, :r_noime
    const/4 v2, 0x1
    iput-boolean v2, p0, Ltb/SearchBox;->seen:Z
    const/4 v2, 0x0
    iput v2, p0, Ltb/SearchBox;->ticks:I
    goto :r_again
    :r_noime
    iget v2, p0, Ltb/SearchBox;->ticks:I
    add-int/lit8 v2, v2, 0x1
    iput v2, p0, Ltb/SearchBox;->ticks:I
    iget-boolean v3, p0, Ltb/SearchBox;->seen:Z
    if-eqz v3, :r_unseen
    const/4 v3, 0x2
    if-ge v2, v3, :r_close
    goto :r_again
    :r_unseen
    const/4 v3, 0x6
    if-ge v2, v3, :r_close
    :r_again
    const-wide/16 v3, 0x1f4
    invoke-virtual {p0, p0, v3, v4}, Landroid/view/View;->postDelayed(Ljava/lang/Runnable;J)Z
    goto :r_done
    :r_close
    const/4 v0, 0x0
    sput-boolean v0, Ltb/Search;->open:Z
    const/16 v0, 0x8
    invoke-virtual {p0, v0}, Ltb/SearchBox;->setVisibility(I)V
    :r_done
    :r_end
    .catch Ljava/lang/Throwable; {:r_try .. :r_end} :r_fail
    return-void
    :r_fail
    return-void
.end method

# semi-transparent: tabs are visible under the field
.method public setAlpha(F)V
    .locals 1
    const v0, 0x3f4ccccd
    mul-float/2addr p1, v0
    invoke-super {p0, p1}, Landroid/widget/LinearLayout;->setAlpha(F)V
    return-void
.end method

# the tab switcher went away: next time the field is hidden again
.method public onVisibilityAggregated(Z)V
    .locals 1
    invoke-super {p0, p1}, Landroid/widget/LinearLayout;->onVisibilityAggregated(Z)V
    if-nez p1, :done
    invoke-virtual {p0}, Landroid/view/View;->getVisibility()I
    move-result v0
    if-nez v0, :done
    const/4 v0, 0x0
    sput-boolean v0, Ltb/Search;->open:Z
    :done
    return-void
.end method
SMEOF
cat > $CD/tb/SearchButton.smali <<SMEOF
.class public Ltb/SearchButton;
.super $SUPER;
.implements Landroid/view/View\$OnClickListener;

.method public constructor <init>(Landroid/content/Context;Landroid/util/AttributeSet;)V
    .locals 0
    invoke-direct {p0, p1, p2}, $SUPER;-><init>(Landroid/content/Context;Landroid/util/AttributeSet;)V
    invoke-virtual {p0, p0}, Landroid/view/View;->setOnClickListener(Landroid/view/View\$OnClickListener;)V
    return-void
.end method

.method public onClick(Landroid/view/View;)V
    .locals 0
    :c_try
    invoke-static {}, Ltb/Search;->toggle()V
    :c_end
    .catch Ljava/lang/Throwable; {:c_try .. :c_end} :c_fail
    return-void
    :c_fail
    return-void
.end method

# a faint rounded square behind the picture, like on the other buttons
.method protected onDraw(Landroid/graphics/Canvas;)V
    .locals 12
    invoke-super {p0, p1}, $SUPER;->onDraw(Landroid/graphics/Canvas;)V
    :d_try
    new-instance v0, Landroid/graphics/Paint;
    const/4 v1, 0x1
    invoke-direct {v0, v1}, Landroid/graphics/Paint;-><init>(I)V
    invoke-virtual {p0}, Landroid/widget/ImageView;->getImageTintList()Landroid/content/res/ColorStateList;
    move-result-object v1
    const v2, -0x1f2f38
    if-eqz v1, :t_done
    invoke-virtual {p0}, Landroid/view/View;->getDrawableState()[I
    move-result-object v3
    invoke-virtual {v1, v3, v2}, Landroid/content/res/ColorStateList;->getColorForState([II)I
    move-result v2
    :t_done
    invoke-virtual {p0}, Landroid/view/View;->getWidth()I
    move-result v5
    int-to-float v5, v5
    invoke-virtual {p0}, Landroid/view/View;->getHeight()I
    move-result v6
    int-to-float v6, v6
    invoke-static {v5, v6}, Ljava/lang/Math;->min(FF)F
    move-result v7
    const v1, 0x3f570a3d
    mul-float/2addr v7, v1
    const v1, 0x3f000000
    mul-float v8, v5, v1
    mul-float v9, v6, v1
    mul-float/2addr v7, v1
    sub-float v4, v8, v7
    sub-float v3, v9, v7
    add-float v6, v8, v7
    add-float v1, v9, v7
    new-instance v8, Landroid/graphics/RectF;
    invoke-direct {v8, v4, v3, v6, v1}, Landroid/graphics/RectF;-><init>(FFFF)V
    const v1, 0x3f0f5c29
    mul-float/2addr v7, v1
    invoke-virtual {v0, v2}, Landroid/graphics/Paint;->setColor(I)V
    const/16 v1, 0x1c
    invoke-virtual {v0, v1}, Landroid/graphics/Paint;->setAlpha(I)V
    invoke-virtual {p1, v8, v7, v7, v0}, Landroid/graphics/Canvas;->drawRoundRect(Landroid/graphics/RectF;FFLandroid/graphics/Paint;)V
    :d_end
    .catch Ljava/lang/Throwable; {:d_try .. :d_end} :d_fail
    return-void
    :d_fail
    return-void
.end method
SMEOF

# hooks: the strip's binder passes the number and the click action on; every place that sets the number does too
python3 - code "$CD" <<'INEOF'
import glob, os, re, sys
CDIR = sys.argv[2]
S = r"\s+(?:\.line \d+\s+)*"
files = glob.glob("code/smali*/*.smali")
texts = {}
def txt(f):
    if f not in texts: texts[f] = open(f).read()
    return texts[f]
binder = [f for f in files if "ArchivedTabsCardView;->t:Landroid/widget/TextView;" in txt(f) and "setOnClickListener" in txt(f)]
assert len(binder) == 1, "inactive tabs binder not found: %s" % binder
bf = binder[0]; s = txt(bf)
K = re.search(r"sget-object p0, L(\w+);->a:L\w+;", s).group(1)
s, n1 = re.subn(r"(invoke-virtual \{p1, p0\}, Lorg/chromium/ui/modelutil/PropertyModel;->\w+\(L\w+;\)I" + S + r"move-result p0" + S + r")(invoke-virtual \{p2\}, Landroid/view/View;->getResources\(\))",
                r"\1invoke-static {p0}, Ltb/Inactive;->setCount(I)V\n    \2", s)
s, n2 = re.subn(r"(check-cast p0, Ljava/lang/Runnable;)(" + S + r")(invoke-virtual \{p2\}, Ljava/lang/Object;->getClass\(\))",
                r"\1\n    invoke-static {p0}, Ltb/Inactive;->setClick(Ljava/lang/Runnable;)V\2\3", s)
assert n1 == 1 and n2 == 1, "inactive tabs binder layout unexpected: %d %d" % (n1, n2)
open(bf, "w").write(s)
dirs = {bf.split("/")[1]}; cnt = 0
pat = re.compile(r"(sget-object (\w+), L%s;->a:L\w+;" % K + S + r"invoke-virtual \{\w+, \2, (\w+)\}, Lorg/chromium/ui/modelutil/PropertyModel;->q\(L\w+;I\)V)")
for f in files:
    t = txt(f) if f != bf else s
    if ("L%s;->a:" % K) not in t or "->q(" not in t: continue
    t2, k = pat.subn(r"\1\n    invoke-static {\3}, Ltb/Inactive;->setCount(I)V", t)
    if k:
        open(f, "w").write(t2); cnt += k; dirs.add(f.split("/")[1])
assert cnt >= 2, "places that set the inactive tabs number not found: %d" % cnt
print("inactive tabs: binder %s, number set in %d places" % (bf, cnt))
# the main code file has no room for new method references: the changed classes move to the extra code file
moved = [f for f in files if "Ltb/Inactive;" in open(f).read()]
for f in moved:
    os.rename(f, os.path.join(CDIR, os.path.basename(f)))
print("moved to the extra code file:", [os.path.basename(f) for f in moved])
open("inact_dirs.txt", "w").write(" ".join("code/" + d for d in sorted(dirs)))
INEOF
KEEP="$KEEP $(cat inact_dirs.txt)"

# tab switcher toolbar: the code that gives the switcher card FrameLayout params skips itself when the card sits in something else - no start-up crash
python3 - code <<'HBEOF'
import glob, re
S = r"\s+(?:\.line \d+\s+)*"
hv = glob.glob("code/smali*/org/chromium/chrome/browser/hub/HubToolbarView.smali")
assert len(hv) == 1, "HubToolbarView not found"
dirs = {hv[0].split("/")[1]}
pat = re.compile(r"(iget-object (\w+), (\w+), Lorg/chromium/chrome/browser/hub/HubToolbarView;->(\w+):Landroid/widget/FrameLayout;" + S +
                 r"invoke-virtual \{\2\}, Landroid/view/View;->getLayoutParams\(\)Landroid/view/ViewGroup\$LayoutParams;" + S +
                 r"move-result-object (\w+)" + S + r")check-cast \5, Landroid/widget/FrameLayout\$LayoutParams;"
                 r"((?:(?!check-cast|\.end method).)*?)(invoke-virtual \{\w+, \5\}, Landroid/view/View;->setLayoutParams\(Landroid/view/ViewGroup\$LayoutParams;\)V)", re.S)
cnt = 0
for f in glob.glob("code/smali*/*.smali"):
    x = open(f).read()
    if "HubToolbarView;->" not in x or "check-cast" not in x: continue
    def fix(mm):
        global cnt
        rest = mm.group(6)
        tmp = re.search(r"const (\w+), 0x[0-9a-f]+", rest)
        assert tmp, "no free register for the layout params guard"
        cnt += 1
        return (mm.group(1) + "instance-of %s, %s, Landroid/widget/FrameLayout$LayoutParams;\n    if-eqz %s, :tb_fl_skip\n    check-cast %s, Landroid/widget/FrameLayout$LayoutParams;"
                % (tmp.group(1), mm.group(5), tmp.group(1), mm.group(5)) + rest + mm.group(7) + "\n    :tb_fl_skip")
    y = pat.sub(fix, x)
    if y != x:
        open(f, "w").write(y); dirs.add(f.split("/")[1])
assert cnt >= 1, "switcher card layout params code not found"
print("hub toolbar: layout params guard in", cnt, "place(s)")
open("hub_dirs.txt", "w").write(" ".join("code/" + d for d in sorted(dirs)))
HBEOF
KEEP="$KEEP $(cat hub_dirs.txt)"
# address bar icon: the search engine / site picture is drawn inside a circle
TB_STATUS_TAG=$(python3 - <<'STEOF'
import re, sys, zipfile
sys.path.insert(0, "tb")
from axml import AXML
pub = open("public.xml", encoding="utf-8").read()
m = re.search(r'type="id" name="location_bar_status_icon" id="(0x[0-9a-f]+)"', pub)
tags = set()
if m:
    rid = int(m.group(1), 16)
    z = zipfile.ZipFile("app.apk")
    for n in z.namelist():
        if not (n.startswith("res/") and n.endswith(".xml")): continue
        d = z.read(n)
        if d[:2] != b"\x03\x00": continue
        try: x = AXML(d)
        except Exception: continue
        for nd, _ in x.elements():
            a = x.get(nd, "id")
            if a is not None and a.data == rid: tags.add(x.tag(nd))
print(tags.pop() if len(tags) == 1 else "")
STEOF
)
export TB_STATUS_TAG
echo "status icon class: '$TB_STATUS_TAG'"
if [ -n "$TB_STATUS_TAG" ]; then
  case "$TB_STATUS_TAG" in *.*) RSUP=L$(echo "$TB_STATUS_TAG" | tr . /);; *) RSUP=Landroid/widget/$TB_STATUS_TAG;; esac
  RF=$(ls code/smali*/${RSUP#L}.smali 2>/dev/null | head -1 || true)
  if [ -n "$RF" ] && grep -q '^\.class.* final ' "$RF"; then echo "status icon class is final, not changed"; TB_STATUS_TAG=""; export TB_STATUS_TAG; fi
fi
if [ -n "$TB_STATUS_TAG" ]; then
  cat > $CD/tb/RoundIcon.smali <<SMEOF
.class public Ltb/RoundIcon;
.super $RSUP;

.method public constructor <init>(Landroid/content/Context;Landroid/util/AttributeSet;)V
    .locals 0
    invoke-direct {p0, p1, p2}, $RSUP;-><init>(Landroid/content/Context;Landroid/util/AttributeSet;)V
    return-void
.end method

# pictures (search engine logo, site icon) are clipped to a circle; vector icons are drawn as they are
.method protected onDraw(Landroid/graphics/Canvas;)V
    .locals 8
    invoke-virtual {p0}, Landroid/widget/ImageView;->getDrawable()Landroid/graphics/drawable/Drawable;
    move-result-object v0
    instance-of v0, v0, Landroid/graphics/drawable/BitmapDrawable;
    if-eqz v0, :plain
    :clip_try
    invoke-virtual {p1}, Landroid/graphics/Canvas;->save()I
    move-result v7
    invoke-virtual {p0}, Landroid/view/View;->getWidth()I
    move-result v1
    invoke-virtual {p0}, Landroid/view/View;->getPaddingLeft()I
    move-result v2
    sub-int/2addr v1, v2
    invoke-virtual {p0}, Landroid/view/View;->getPaddingRight()I
    move-result v3
    sub-int/2addr v1, v3
    invoke-virtual {p0}, Landroid/view/View;->getHeight()I
    move-result v4
    invoke-virtual {p0}, Landroid/view/View;->getPaddingTop()I
    move-result v5
    sub-int/2addr v4, v5
    invoke-virtual {p0}, Landroid/view/View;->getPaddingBottom()I
    move-result v6
    sub-int/2addr v4, v6
    invoke-static {v1, v4}, Ljava/lang/Math;->min(II)I
    move-result v6
    int-to-float v6, v6
    const/high16 v0, 0x3f000000
    mul-float/2addr v6, v0
    int-to-float v1, v1
    mul-float/2addr v1, v0
    int-to-float v2, v2
    add-float/2addr v1, v2
    int-to-float v4, v4
    mul-float/2addr v4, v0
    int-to-float v5, v5
    add-float/2addr v4, v5
    new-instance v0, Landroid/graphics/Path;
    invoke-direct {v0}, Landroid/graphics/Path;-><init>()V
    sget-object v2, Landroid/graphics/Path\$Direction;->CW:Landroid/graphics/Path\$Direction;
    invoke-virtual {v0, v1, v4, v6, v2}, Landroid/graphics/Path;->addCircle(FFFLandroid/graphics/Path\$Direction;)V
    invoke-virtual {p1, v0}, Landroid/graphics/Canvas;->clipPath(Landroid/graphics/Path;)Z
    invoke-super {p0, p1}, $RSUP;->onDraw(Landroid/graphics/Canvas;)V
    invoke-virtual {p1, v7}, Landroid/graphics/Canvas;->restoreToCount(I)V
    :clip_end
    .catch Ljava/lang/Throwable; {:clip_try .. :clip_end} :plain
    return-void
    :plain
    invoke-super {p0, p1}, $RSUP;->onDraw(Landroid/graphics/Canvas;)V
    return-void
.end method
SMEOF
fi
# extension files (.crx): no "this type of file can harm your device" question - answered "save" at once
# (the helper's own window already asked Save / Cancel / Install)
DGB=$(ls code/smali*/org/chromium/chrome/browser/download/DangerousDownloadDialogBridge.smali | head -1)
python3 - "$DGB" <<'DGEOF'
import glob, re, sys
f = sys.argv[1]; s = open(f).read()
sig = ".method public final showDialog(Lorg/chromium/ui/base/WindowAndroid;Ljava/lang/String;Ljava/lang/String;JLjava/lang/String;IZ)V"
m = s.index(sig); e = s.index(".end method", m)
body = re.sub(r"(?m)^\s*\.line .*$", "", s[m:e])
# the answer object: new-instance X, then const 0, <init>(B)V, then three fields set (bridge, p2, window) - registers vary by version
cb = re.search(r"new-instance (\w+), (L\w+;)\s+const/4 (\w+), 0x0\s+invoke-direct \{\1, \3\}, \2-><init>\(B\)V\s+"
               r"iput-object (\w+), \1, \2->(\w+):(L[^;]+;)\s+iput-object p2, \1, \2->(\w+):(L[^;]+;)\s+"
               r"iput-object (\w+), \1, \2->(\w+):(L[^;]+;)", body)
assert cb, "dangerous-file dialog answer not found"
L = cb.group(2)
# what the answer takes: a number (1 = keep) in newer versions, yes/no in older ones
cf = glob.glob("code/smali*/%s.smali" % L[1:-1])[0]; cs = open(cf).read()
if "check-cast p1, Ljava/lang/Integer;" in cs:
    yes = "    const/4 v0, 0x1\n    invoke-static {v0}, Ljava/lang/Integer;->valueOf(I)Ljava/lang/Integer;\n    move-result-object v0\n"
else:
    yes = "    sget-object v0, Ljava/lang/Boolean;->TRUE:Ljava/lang/Boolean;\n"
inj = f"""    # True Browser: .crx -> answered "save" without asking
    if-eqz p3, :tb_ask
    invoke-virtual {{p3}}, Ljava/lang/String;->toLowerCase()Ljava/lang/String;
    move-result-object v0
    const-string/jumbo v1, ".crx"
    invoke-virtual {{v0, v1}}, Ljava/lang/String;->endsWith(Ljava/lang/String;)Z
    move-result v0
    if-eqz v0, :tb_ask
    new-instance v2, {L}
    const/4 v0, 0x0
    invoke-direct {{v2, v0}}, {L}-><init>(B)V
    iput-object p0, v2, {L}->{cb.group(5)}:{cb.group(6)}
    iput-object p2, v2, {L}->{cb.group(7)}:{cb.group(8)}
    iput-object p1, v2, {L}->{cb.group(10)}:{cb.group(11)}
{yes}    invoke-interface {{v2, v0}}, Lorg/chromium/base/Callback;->onResult(Ljava/lang/Object;)V
    return-void
    :tb_ask
"""
li = s.index(".locals", m); le = s.index("\n", li) + 1
n = int(s[li:le].split()[1])
assert n >= 3, "not enough registers in showDialog"
s = s[:le] + inj + s[le:]
open(f, "w").write(s)
print("dangerous-file dialog: auto 'save' for .crx via", L, "answer is", "number" if "Integer" in yes else "yes/no")
DGEOF
# settings: the "Sign in" entry is shown even though sign-in is switched off in this build
SIP=$(ls code/smali*/org/chromium/chrome/browser/sync/settings/SignInPreference.smali | head -1)
python3 - "$SIP" <<'SIEOF'
import re, sys
f = sys.argv[1]; s = open(f).read()
m = s.rindex(".method ", 0, s.index('"signin.allowed"')); e = s.index(".end method", m)
body = s[m:e]
k = body.index('"signin.allowed"')
mm = re.compile(r"if-nez (\w+), (:cond_\w+)").search(body, k)
assert mm, "sign-in switch not found"
body = body[:mm.start()] + "goto %s  # True Browser: always show the Sign in entry" % mm.group(2) + body[mm.end():]
s = s[:m] + body + s[e:]
open(f, "w").write(s)
print("settings: Sign in entry always shown")
SIEOF
# "Sign in" opens the Google sign-in page in a new browser tab (web sign-in, like on a PC)
python3 - "$SIP" "$CD" <<'SWEOF'
import os, re, sys
f, cd = sys.argv[1], sys.argv[2]; s = open(f).read()
m = s.rindex(".method ", 0, s.index('"signin.allowed"')); e = s.index(".end method", m); body = s[m:e]
sets = list(re.finditer(r"iput-object (\w+), p0, Landroidx/preference/Preference;->(\w+):(L\w+;)", body))
assert sets, "sign-in click handler not found"
last = sets[-1]; field, iface = last.group(2), last.group(3)
for root, _, fs in os.walk("code"):
    for x in fs:
        if x == iface[1:-1].split("/")[-1] + ".smali" and root.count(os.sep) == 1:
            ifile = os.path.join(root, x)
assert ifile, "click listener interface not found: " + iface
ctxf = re.search(r"Landroidx/preference/Preference;->(\w+):Landroid/content/Context;", body)
assert ctxf, "preference context field not found"
im = re.search(r"\.method public abstract (\w+)\(Landroidx/preference/Preference;\)Z", open(ifile).read())
assert im, "click listener method not found"
r = last.group(1)
# made by name (no new method in the full main code file)
inj = ("    :tb_si_try\n"
       "    const-string/jumbo %s, \"tb.SignIn\"\n"
       "    invoke-static {%s}, Ljava/lang/Class;->forName(Ljava/lang/String;)Ljava/lang/Class;\n"
       "    move-result-object %s\n"
       "    invoke-virtual {%s}, Ljava/lang/Class;->newInstance()Ljava/lang/Object;\n"
       "    move-result-object %s\n"
       "    check-cast %s, %s\n"
       "    iput-object %s, p0, Landroidx/preference/Preference;->%s:%s\n"
       "    :tb_si_end\n"
       "    .catch Ljava/lang/Throwable; {:tb_si_try .. :tb_si_end} :tb_si_fail\n"
       "    :tb_si_fail\n") % (r, r, r, r, r, r, iface, r, field, iface)
pos = m + last.end()
s = s[:pos] + "\n    # True Browser: Sign in -> Google sign-in page in a tab\n" + inj + s[pos:]
open(f, "w").write(s)
os.makedirs(os.path.join(cd, "tb"), exist_ok=True)
open(os.path.join(cd, "tb", "SignIn.smali"), "w").write(""".class public Ltb/SignIn;
.super Ljava/lang/Object;
.implements %s

.method public constructor <init>()V
    .locals 0
    invoke-direct {p0}, Ljava/lang/Object;-><init>()V
    return-void
.end method

.method public %s(Landroidx/preference/Preference;)Z
    .locals 4
    :try_start
    iget-object v0, p1, Landroidx/preference/Preference;->%s:Landroid/content/Context;
    new-instance v1, Landroid/content/Intent;
    const-string v2, "android.intent.action.VIEW"
    const-string v3, "https://accounts.google.com/ServiceLogin?continue=https%%3A%%2F%%2Fmyaccount.google.com%%2F"
    invoke-static {v3}, Landroid/net/Uri;->parse(Ljava/lang/String;)Landroid/net/Uri;
    move-result-object v3
    invoke-direct {v1, v2, v3}, Landroid/content/Intent;-><init>(Ljava/lang/String;Landroid/net/Uri;)V
    invoke-virtual {v0}, Landroid/content/Context;->getPackageName()Ljava/lang/String;
    move-result-object v2
    invoke-virtual {v1, v2}, Landroid/content/Intent;->setPackage(Ljava/lang/String;)Landroid/content/Intent;
    const-string v2, "com.android.browser.application_id"
    invoke-virtual {v0}, Landroid/content/Context;->getPackageName()Ljava/lang/String;
    move-result-object v3
    invoke-virtual {v1, v2, v3}, Landroid/content/Intent;->putExtra(Ljava/lang/String;Ljava/lang/String;)Landroid/content/Intent;
    const v2, 0x10000000
    invoke-virtual {v1, v2}, Landroid/content/Intent;->addFlags(I)Landroid/content/Intent;
    invoke-virtual {v0, v1}, Landroid/content/Context;->startActivity(Landroid/content/Intent;)V
    :try_end
    .catch Ljava/lang/Throwable; {:try_start .. :try_end} :done
    :done
    const/4 v0, 0x1
    return v0
.end method
""" % (iface, im.group(1), ctxf.group(1)))
print("settings: Sign in opens the Google sign-in page; listener", iface, im.group(1))
SWEOF
# extension files (.crx): no "where to save" dialog - the download goes straight on, so the browser's
# own "add extension" prompt comes up at once (same as pressing Cancel in that dialog)
DDB=$(ls code/smali*/org/chromium/chrome/browser/download/DownloadDialogBridge.smali | head -1)
python3 - "$DDB" <<'DDEOF'
import re, sys
f = sys.argv[1]; s = open(f).read()
m = s.index(".method public final showDialog(Lorg/chromium/ui/base/WindowAndroid;JIILjava/lang/String;Lorg/chromium/chrome/browser/profiles/Profile;)V")
e = s.index(".end method", m); body = re.sub(r"(?m)^\s*\.line .*$", "", s[m:e])
c = re.search(r"const/16 (\w+), (0x[0-9a-f]+)\s+invoke-static \{\1, (\w+), (\w+)\}, (LJ/N;->\w+\(IJ\)V)", body)
w = re.search(r"invoke-static \{p1\}, (L\w+;->\w+\(Lorg/chromium/ui/base/WindowAndroid;\)V)", body)
assert c and w, "download dialog cancel path not found"
cls = "Lorg/chromium/chrome/browser/download/DownloadDialogBridge;"
inj = f"""    # True Browser: .crx -> no dialog
    if-eqz p6, :tb_dialog
    invoke-virtual {{p6}}, Ljava/lang/String;->toLowerCase()Ljava/lang/String;
    move-result-object v0
    const-string/jumbo v1, ".crx"
    invoke-virtual {{v0, v1}}, Ljava/lang/String;->endsWith(Ljava/lang/String;)Z
    move-result v0
    if-eqz v0, :tb_dialog
    iput-object p1, p0, {cls}->c:Lorg/chromium/ui/base/WindowAndroid;
    iget-wide v0, p0, {cls}->a:J
    const-wide/16 v2, 0x0
    cmp-long v2, v0, v2
    if-eqz v2, :tb_no_native
    const/16 v2, {c.group(2)}
    invoke-static {{v2, v0, v1}}, {c.group(5)}
    :tb_no_native
    invoke-static {{p1}}, {w.group(1)}
    invoke-virtual {{p0}}, {cls}->b()V
    return-void
    :tb_dialog
"""
li = s.index(".locals", m); le = s.index("\n", li) + 1
n = int(s[li:le].split()[1])
s = s[:li] + ".locals %d\n" % max(n, 4) + inj + s[le:]
open(f, "w").write(s)
print("download dialog: skipped for .crx via", c.group(5), c.group(2))
DDEOF
KEEP="$KEEP $(dirname "$(dirname "$(dirname "$(dirname "$(dirname "$(dirname "$DDB")")")")")")"
# the toolbar asks the home page "is the address bar shown inside the page?" (method k() of the
# home-page interface used by ToolbarPhone) -> always "no", so the toolbar shows its own address bar
TPH=$(ls code/smali*/org/chromium/chrome/browser/toolbar/top/ToolbarPhone.smali | head -1)
IFACE=$(grep -oE 'invoke-interface \{[^}]*\}, L[a-z0-9]+;->k\(\)Z' "$TPH" | head -1 | grep -oE 'L[a-z0-9]+;' )
{ echo "=== home page interface used by the toolbar: $IFACE"
  for f in $(grep -rl "^\.implements $IFACE" code/smali*); do
    echo ">> $f"
    awk '/^\.method .* [a-z]\(\)Z$/{f=1} f{print} f&&/^\.end method/{f=0}' "$f" | grep -v '^\s*\.line\|^\s*$' | head -120
  done
} > ntp_iface.txt 2>&1 || true
{ # data for the "dangerous file" download dialog answer (read by Claude)
  B=$(ls code/smali*/org/chromium/chrome/browser/download/DangerousDownloadDialogBridge.smali | head -1)
  for c in $(grep -oE 'new-instance \w+, L\w+;' "$B" | grep -oE 'L\w+;' | sort -u | tr -d 'L;'); do
    f=$(ls code/smali*/$c.smali 2>/dev/null | head -1); [ -n "$f" ] || continue
    echo "################ $f ($(wc -l < "$f") lines)"
    grep -v '^\s*\.line\|^\s*$' "$f" | head -250
  done
} >> ntp_iface.txt 2>&1 || true
{ # data for skipping the download dialog for extension files (read by Claude)
  for f in $(ls code/smali*/org/chromium/chrome/browser/download/DownloadDialogBridge.smali \
                code/smali*/org/chromium/chrome/browser/download/dialogs/*.smali 2>/dev/null | head -12); do
    echo "################ $f ($(wc -l < "$f") lines)"
    grep -v '^\s*\.line\|^\s*$' "$f" | head -400
  done
  echo "=== callers of DownloadDialogBridge"
  grep -rln 'Lorg/chromium/chrome/browser/download/DownloadDialogBridge;' code/smali* | head -10
} >> ntp_iface.txt 2>&1 || true
python3 - "$IFACE" code <<'IFEOF'
import glob, os, re, sys
iface, root = sys.argv[1], sys.argv[2]
# the toolbar asks the home page "is the address bar inside the page?"; that answer is one check (c() in the page's
# state object) read through a method of the class implementing the page interface -> found by its shape, not by name
shape = re.compile(r"iget-object p0, p0, L\w+;->\w+:(L\w+;)\s+invoke-virtual \{p0\}, \1->\w+\(\)(L\w+;)\s+move-result-object p0\s+"
                   r"if-eqz p0, :cond_0\s+iget-object p0, p0, \2->\w+:(L\w+;)\s+invoke-virtual \{p0\}, \3->(\w+)\(\)Z")
n = 0; dirs = set()
for d, _, fs in os.walk(root):
    for f in fs:
        if not f.endswith(".smali"): continue
        s = open(os.path.join(d, f)).read()
        if (".implements %s\n" % iface) not in s: continue
        body = re.sub(r"(?m)^\s*\.line .*$", "", s)
        for m in shape.finditer(body):
            T, name = m.group(3), m.group(4)
            g = glob.glob(os.path.join(root, "smali*", T[1:-1] + ".smali"))
            if not g: continue
            path = g[0]; t = open(path).read()
            sig = ".method public final %s()Z\n" % name
            i = t.find(sig)
            if i < 0 or "# True Browser: the address bar is never inside the home page" in t: continue
            li = t.index(".locals", i); j = t.index("\n", li) + 1
            assert int(t[li:j].split()[1]) >= 1, "no free register in the page check"
            t = t[:j] + "    # True Browser: the address bar is never inside the home page\n    const/4 v0, 0x0\n    return v0\n" + t[j:]
            open(path, "w").write(t); n += 1; dirs.add(path.split(os.sep)[1])
assert n, "home page address bar check not found"
print("home page 'address bar inside page' check forced to no:", n, sorted(dirs))
open("ntp_dirs2.txt", "w").write(" ".join("code/" + x for x in sorted(dirs)))
IFEOF
KEEP="$KEEP $(cat ntp_dirs2.txt)"
# bottom address bar also on the home page: the position decision ignores "home page is showing"
TP=$(grep -rl 'cr_ToolbarPosition' code/smali* | head -1)
python3 - "$TP" <<'TPEOF'
import sys
f = sys.argv[1]; s = open(f).read()
h = ".method public static a(ZZZZZZZZI)I\n    .locals 2\n"
assert s.count(h) == 1, "toolbar position method not found"
s = s.replace(h, h + "    # True Browser: home page does not force the toolbar to the top\n    const/4 p1, 0x0\n")
open(f, "w").write(s)
print("toolbar position patched in", f)
TPEOF
KEEP="$KEEP $(dirname "$TP")"
# home page: no tiles of visited sites - the list handed to the page is always empty
MVB=$(ls code/smali*/org/chromium/chrome/browser/suggestions/mostvisited/MostVisitedSitesBridge.smali | head -1)
python3 - "$MVB" <<'MVEOF'
import sys
f = sys.argv[1]; s = open(f).read()
m = s.index(".method public final onURLsAvailable(ZLjava/util/List;)V"); e = s.index(".end method", m)
li = s.index(".locals", m); le = s.index("\n", li) + 1
assert int(s[li:le].split()[1]) >= 1 and le < e, "onURLsAvailable layout unexpected"
inj = ("    # True Browser: no visited-site tiles on the home page\n"
       "    new-instance v0, Ljava/util/ArrayList;\n"
       "    invoke-direct {v0}, Ljava/util/ArrayList;-><init>()V\n"
       "    move-object p2, v0\n")
s = s[:le] + inj + s[le:]
open(f, "w").write(s)
print("home page tiles: list always empty")
MVEOF
KEEP="$KEEP ${MVB%%/org/*}"
for d in code/smali*; do case " $KEEP " in *" $d "*) ;; *) rm -rf "$d";; esac; done
java -Xmx8g -jar apktool.jar b -o code.apk code > codebuild.log 2>&1 || (tail -50 codebuild.log; exit 1)
REPL=()
for d in $(echo $KEEP | tr ' ' '\n' | sort -u); do
  X=${d#code/}; X=${X/smali_/}; [ "$X" = smali ] && X=classes; X=$X.dex
  unzip -o -q code.apk "$X" -d newdex
  REPL+=("--replace=$X=newdex/$X")
  echo "rebuilt $X ($(du -h newdex/$X | cut -f1))"
done
echo "::endgroup::"

echo "::group::Built-in helper extension (install from CRX)"
mkdir -p ext
cat > ext/manifest.json <<'EXEOF'
{
  "manifest_version": 3,
  "name": "True Browser",
  "version": "1.0.4",
  "description": "Встроенный помощник True Browser: установка расширений из файлов CRX и сразу при их скачивании.",
  "permissions": ["downloads", "storage"],
  "host_permissions": ["<all_urls>"],
  "background": { "service_worker": "bg.js" }
}
EXEOF
cat > ext/bg.js <<'EXEOF'
"use strict";
// A .crx that a site hands out as an ordinary file: stop that download and ask Save / Cancel / Install.
const CRX = "application/x-chrome-extension";
const handled = new Set();
function isCrx(item) {
  const name = (item.filename || "").toLowerCase();
  let path = "";
  try { path = new URL(item.finalUrl || item.url).pathname.toLowerCase(); } catch {}
  return name.endsWith(".crx") || path.endsWith(".crx");
}
async function take(item) {
  if (handled.has(item.id) || item.byExtensionId === chrome.runtime.id) return;
  if (item.mime === CRX || !isCrx(item)) return;
  const url = item.finalUrl || item.url;
  if (!/^https?:/i.test(url)) return;
  handled.add(item.id);
  try { await chrome.downloads.cancel(item.id); } catch {}
  try { await chrome.downloads.erase({ id: item.id }); } catch {}
  chrome.tabs.create({ url: chrome.runtime.getURL("install.html") + "#u=" + encodeURIComponent(url), active: true });
}
chrome.downloads.onDeterminingFilename.addListener((item, suggest) => {
  if (item.byExtensionId === chrome.runtime.id) {
    // our own downloads get the extension's real name instead of a random one
    chrome.storage.session.get("names").then(({ names = {} }) => {
      const name = item.mime === CRX ? null : names[item.url];
      if (name) suggest({ filename: name, conflictAction: "uniquify" }); else suggest();
    }).catch(() => suggest());
    return true;
  }
  suggest();
  take(item);
});
chrome.downloads.onCreated.addListener((item) => { take(item); });
// our install hand-overs: the browser deletes the file after installing; drop the list entry too
chrome.downloads.onChanged.addListener(async (d) => {
  if (!d.state || d.state.current === "in_progress") return;
  const [item] = await chrome.downloads.search({ id: d.id });
  if (item && item.byExtensionId === chrome.runtime.id && item.mime === CRX) {
    setTimeout(() => chrome.downloads.erase({ id: d.id }).catch(() => {}), 60000);
  }
});
EXEOF
cat > ext/install.html <<'EXEOF'
<!DOCTYPE html>
<html lang="ru">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>Установка расширения</title>
<style>
:root { color-scheme: light dark; --bg:#EEF1F4; --card:#FFFFFF; --fg:#1b1d21; --muted:#5f6670; --accent:#2F80ED; --on:#fff; }
@media (prefers-color-scheme: dark) { :root { --bg:#1d1715; --card:#2a2220; --fg:#f0e4de; --muted:#b9aaa3; --accent:#ffb59d; --on:#3a1a10; } }
html, body { margin:0; height:100%; background:var(--bg); color:var(--fg); font:16px/1.45 system-ui, sans-serif; }
main { min-height:100%; box-sizing:border-box; display:flex; flex-direction:column; justify-content:flex-end; gap:12px; padding:24px 16px 40px; }
.card { background:var(--card); border-radius:24px; padding:20px; }
h1 { font-size:20px; margin:0 0 6px; word-break:break-word; }
#status { color:var(--muted); margin:0; word-break:break-word; }
.row { display:flex; gap:8px; }
button { flex:1; border:0; border-radius:20px; padding:16px 8px; font:600 16px system-ui, sans-serif; background:var(--card); color:var(--accent); }
button.main { background:var(--accent); color:var(--on); }
[hidden] { display:none !important; }
</style>
</head>
<body>
<main>
  <div class="card">
    <h1 id="title">Установка расширения</h1>
    <p id="status">Выберите файл CRX — браузер покажет своё окно установки.</p>
  </div>
  <div class="row" id="choice" hidden>
    <button id="save">Сохранить</button>
    <button id="cancel">Отмена</button>
    <button id="install" class="main">Установить</button>
  </div>
  <button id="pick" class="main">Выбрать файл CRX</button>
  <input id="file" type="file" hidden>
</main>
<script src="install.js"></script>
</body>
</html>
EXEOF
cat > ext/install.js <<'EXEOF'
"use strict";
const CRX = "application/x-chrome-extension";
const $ = (id) => document.getElementById(id);
const status = $("status"), title = $("title"), pick = $("pick"), file = $("file"), choice = $("choice");

function closeTab(delay) {
  setTimeout(() => chrome.tabs.getCurrent((t) => t && chrome.tabs.remove(t.id)), delay || 0);
}
function safeName(name) {
  return (name || "extension").replace(/[\\/:*?"<>|\u0000-\u001f]+/g, " ").replace(/\s+/g, " ").trim().slice(0, 80) || "extension";
}
function isCrx(b) { return b.length > 16 && b[0] === 0x43 && b[1] === 0x72 && b[2] === 0x32 && b[3] === 0x34; }

// reads the extension's name from the manifest inside the CRX (zip after the CRX header)
async function readZipFile(zip, wanted) {
  const dv = new DataView(zip.buffer, zip.byteOffset, zip.byteLength);
  let eocd = -1;
  for (let i = zip.length - 22; i >= Math.max(0, zip.length - 65557); i--) if (dv.getUint32(i, true) === 0x06054b50) { eocd = i; break; }
  if (eocd < 0) return null;
  let p = dv.getUint32(eocd + 16, true);
  const n = dv.getUint16(eocd + 10, true);
  for (let k = 0; k < n; k++) {
    const method = dv.getUint16(p + 10, true), csize = dv.getUint32(p + 20, true);
    const nl = dv.getUint16(p + 28, true), el = dv.getUint16(p + 30, true), cl = dv.getUint16(p + 32, true);
    const lho = dv.getUint32(p + 42, true);
    const name = new TextDecoder().decode(zip.subarray(p + 46, p + 46 + nl));
    if (name.toLowerCase() === wanted.toLowerCase()) {
      const start = lho + 30 + dv.getUint16(lho + 26, true) + dv.getUint16(lho + 28, true);
      const raw = zip.subarray(start, start + csize);
      if (method === 0) return new TextDecoder().decode(raw);
      const out = await new Response(new Blob([raw]).stream().pipeThrough(new DecompressionStream("deflate-raw"))).arrayBuffer();
      return new TextDecoder().decode(out);
    }
    p += 46 + nl + el + cl;
  }
  return null;
}
async function extName(bytes) {
  try {
    const dv = new DataView(bytes.buffer, bytes.byteOffset, bytes.byteLength);
    const zip = bytes.subarray(12 + dv.getUint32(8, true));
    const man = JSON.parse((await readZipFile(zip, "manifest.json")).replace(/^﻿/, ""));
    let name = man.name || "";
    const m = /^__MSG_(.+)__$/.exec(name);
    if (m) {
      const langs = [navigator.language.replace("-", "_"), navigator.language.split("-")[0], man.default_locale || "en"];
      for (const l of langs) {
        const t = await readZipFile(zip, "_locales/" + l + "/messages.json");
        if (!t) continue;
        const msgs = JSON.parse(t.replace(/^﻿/, ""));
        const key = Object.keys(msgs).find((k) => k.toLowerCase() === m[1].toLowerCase());
        if (key) { name = msgs[key].message; break; }
      }
    }
    return name && !/^__MSG_/.test(name) ? name : null;
  } catch { return null; }
}

async function remember(url, name) {
  const { names = {} } = await chrome.storage.session.get("names");
  names[url] = name;
  await chrome.storage.session.set({ names });
}

// The browser installs an extension when a CRX is downloaded by an extension:
// the file is handed over as such a download and the browser shows its own install prompt.
async function install(bytes, name) {
  const url = URL.createObjectURL(new Blob([bytes], { type: CRX }));
  const id = await chrome.downloads.download({ url, conflictAction: "uniquify" });
  status.textContent = "Подтвердите установку в окне браузера.";
  chrome.downloads.onChanged.addListener(function onChanged(d) {
    if (d.id !== id) return;
    if (d.danger && d.danger.current && d.danger.current !== "safe" && d.danger.current !== "accepted") {
      chrome.downloads.acceptDanger(id).catch(() => {});
    }
    if (d.state && d.state.current !== "in_progress") {
      chrome.downloads.onChanged.removeListener(onChanged);
      setTimeout(() => URL.revokeObjectURL(url), 60000);
      if (d.state.current === "interrupted") status.textContent = "Установка прервана.";
      else closeTab(1500);
    }
  });
}

function fail(e) {
  status.textContent = "Не получилось: " + (e && e.message ? e.message : e);
  pick.hidden = false; choice.hidden = true;
}

// a chosen file: straight to installing
pick.addEventListener("click", () => file.click());
file.addEventListener("change", async () => {
  const f = file.files && file.files[0];
  if (!f) return;
  pick.hidden = true;
  try {
    const bytes = new Uint8Array(await f.arrayBuffer());
    if (!isCrx(bytes)) throw new Error("это не файл расширения CRX");
    const name = (await extName(bytes)) || f.name.replace(/\.crx$/i, "");
    title.textContent = name;
    await install(bytes, name);
  } catch (e) { fail(e); }
});

// a file from a site: Save / Cancel / Install
const m = /^#u=(.+)$/.exec(location.hash);
if (m) {
  const src = decodeURIComponent(m[1]);
  const base = decodeURIComponent((src.split(/[?#]/)[0].split("/").pop() || "extension").replace(/\.crx$/i, ""));
  pick.hidden = true;
  title.textContent = base;
  status.textContent = "Загружаю сведения о расширении…";
  let bytes = null, name = base;
  fetch(src, { credentials: "include" })
    .then((r) => { if (!r.ok) throw new Error("ошибка загрузки " + r.status); return r.arrayBuffer(); })
    .then(async (b) => {
      bytes = new Uint8Array(b);
      if (!isCrx(bytes)) throw new Error("это не файл расширения CRX");
      name = (await extName(bytes)) || base;
      title.textContent = name;
      status.textContent = "Расширение для браузера. Установить его или сохранить файл?";
      choice.hidden = false;
    })
    .catch(fail);
  $("cancel").addEventListener("click", () => closeTab());
  $("install").addEventListener("click", () => { choice.hidden = true; install(bytes, name).catch(fail); });
  $("save").addEventListener("click", async () => {
    choice.hidden = true;
    const url = URL.createObjectURL(new Blob([bytes], { type: "application/octet-stream" }));
    await remember(url, safeName(name) + ".crx");
    await chrome.downloads.download({ url, conflictAction: "uniquify" });
    status.textContent = "Файл сохранён в загрузки.";
    closeTab(1500);
  });
}
EXEOF
python3 - <<'PKEOF'
import hashlib, io, json, os, struct, subprocess, zipfile
def varint(n):
    out = b""
    while True:
        b = n & 0x7F; n >>= 7
        if n: out += bytes([b | 0x80])
        else: return out + bytes([b])
def field(num, data):
    return varint((num << 3) | 2) + varint(len(data)) + data
zbuf = io.BytesIO()
with zipfile.ZipFile(zbuf, "w", zipfile.ZIP_DEFLATED) as z:
    for n in sorted(os.listdir("ext")):
        zi = zipfile.ZipInfo(n, date_time=(2020, 1, 1, 0, 0, 0)); zi.compress_type = zipfile.ZIP_DEFLATED
        z.writestr(zi, open(os.path.join("ext", n), "rb").read())
zbytes = zbuf.getvalue()
pub = subprocess.run(["openssl", "rsa", "-in", "ext.pem", "-pubout", "-outform", "DER"], capture_output=True, check=True).stdout
crx_id = hashlib.sha256(pub).digest()[:16]
ext_id = "".join("abcdefghijklmnop"[int(c, 16)] for c in crx_id.hex())
signed_data = field(1, crx_id)
msg = b"CRX3 SignedData\x00" + struct.pack("<I", len(signed_data)) + signed_data + zbytes
open("ext.msg", "wb").write(msg)
sig = subprocess.run(["openssl", "dgst", "-sha256", "-sign", "ext.pem", "ext.msg"], capture_output=True, check=True).stdout
header = field(2, field(1, pub) + field(2, sig)) + field(10000, signed_data)
open("truebrowser.crx", "wb").write(b"Cr24" + struct.pack("<II", 3, len(header)) + header + zbytes)
version = json.load(open("ext/manifest.json"))["version"]
bundled = json.loads(zipfile.ZipFile("app.apk").read("assets/extensions/bundled.json"))
bundled[ext_id] = {"external_crx": "truebrowser.crx", "external_version": version}
open("bundled.json", "w").write(json.dumps(bundled, indent=2))
open("ext_id.txt", "w").write(ext_id)
print("helper extension", ext_id, "version", version, "crx", len(b"Cr24") + 8 + len(header) + len(zbytes), "bytes")
PKEOF
TB_EXT_ID=$(cat ext_id.txt); export TB_EXT_ID
REPL+=("--replace=assets/extensions/bundled.json=bundled.json" "--replace=assets/extensions/truebrowser.crx=truebrowser.crx")
echo "::endgroup::"

echo "::group::Patch, align, sign"
python3 tb/patch_apk.py app.apk public.xml p.apk "${REPL[@]}" | tee patch.log
for f in $(grep -oE '^patched [^ ]+' patch.log | cut -d' ' -f2); do
  echo "----- $f"; $BT/aapt2 dump xmltree --file "$f" p.apk | head -80
done > xmltree.log
$BT/zipalign -P 16 -f 4 p.apk a.apk
OUT="out/TrueBrowser-$VER-arm64.apk"
$BT/apksigner sign --ks ks.jks --ks-pass pass:truebrowser --out "$OUT" a.apk
rm -f p.apk a.apk
echo "Built $OUT ($(du -h "$OUT" | cut -f1))"
echo "::endgroup::"

echo "::group::Report for Claude"
set +eo pipefail
R=report.txt
echo "$TAG" > $R; cat patch.log xmltree.log >> $R
echo "=== code: $KEEP" >> $R

grep -n -A45 'True Browser: hide' "$F" | grep -v '\.line' >> $R
tail -20 codebuild.log >> $R
echo "=== signature and alignment of $OUT" >> $R
$BT/apksigner verify --verbose --print-certs "$OUT" >> $R 2>&1
$BT/zipalign -c -P 16 -v 4 "$OUT" 2>&1 | tail -4 >> $R
cat closeall.txt >> $R
cat ntp_iface.txt >> $R
wc -c $R
echo "::endgroup::"
