#!/usr/bin/env python3
"""Every text on screen has its Vietnamese. Run from anywhere: python3 tools/check_texts.py

Fails when L("…") / Lf("…") or a SwiftUI literal (Text, Button, Label, Toggle…) has no entry in vi.lproj, when a translation has
other placeholders than its English text, or when a built-in style has no Vietnamese name.
"""
import json, os, re, sys

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "DoubleClips")
STRING = r'"((?:[^"\\\n]|\\.)*)"'
PLACEHOLDER = r'%(?:\d+\$)?[\d.]*(?:@|lld|ld|[sdf%])'
CALL = re.compile(r'(?<![\w.])(L|Lf|Text|Button|Label|Toggle|Picker|Section|TextField|SecureField|Menu|Stepper|LabeledContent)\(\s*' + STRING
                  + r'|\.(navigationTitle|alert|confirmationDialog|accessibilityLabel)\(\s*' + STRING)
# Names that are the same in every language.
SAME = {"OpenEditz", "DoubleClips", "VanVatDrive", "Mbps", "fps", "#RRGGBB"}


def plain(s):
    s = re.sub(r'\\u\{([0-9a-fA-F]+)\}', lambda m: chr(int(m[1], 16)), s)
    return s.replace('\\"', '"').replace('\\n', '\n').replace('\\\\', '\\')


def literal(code, i):
    """The string that opens at code[i], its \\(values) as %, and where it ends."""
    out, j = "", i + 1
    while code[j] != '"':
        if code.startswith("\\(", j):
            k, depth = j + 2, 1
            while depth:
                if code[k] == '"':
                    k = literal(code, k)[1]
                    continue
                depth += (code[k] == "(") - (code[k] == ")")
                k += 1
            out, j = out + "\0", k
        else:
            n = 2 if code[j] == "\\" else 1
            out, j = out + code[j:j + n], j + n
    return out, j + 1


def files(folder, end):
    for d, _, names in os.walk(folder):
        for n in sorted(names):
            if n.endswith(end):
                yield os.path.join(d, n)


def main():
    table = open(os.path.join(ROOT, "vi.lproj", "Localizable.strings"), encoding="utf-8").read()
    vi = {plain(k): plain(v) for k, v in re.findall(r'^' + STRING + r'\s*=\s*' + STRING + r'\s*;', table, re.M)}
    shape = lambda s: re.sub(PLACEHOLDER.replace("|%]", "]").replace("[sdf%]", "[sdf]"), "\0", s).replace("%%", "%")
    shapes = {shape(k) for k in vi}
    bad = []
    for path in files(ROOT, ".swift"):
        code = open(path, encoding="utf-8").read()
        code = re.sub(r'/\*.*?\*/', '', code, flags=re.S)
        code = re.sub(r'(?m)^\s*//.*$', '', code)
        for m in CALL.finditer(code):
            raw = m[2] if m[1] else m[4]
            if code[m.end():m.end() + 1] == '"':   # a """ block
                continue
            if "\\(" in raw:   # a text with values: looked up by its %@ form
                text = plain(literal(code, code.index('"', m.start()))[0])
                if re.search(r'[A-Za-z]{3}', text) and shape(text) not in shapes and text.strip("@\0 ") not in SAME:
                    bad.append(f"{os.path.basename(path)}: no Vietnamese for {text!r}")
                continue
            key = plain(raw)
            if key in vi or key in SAME or not re.search(r'[A-Za-z]{3}', re.sub(PLACEHOLDER, '', key)):
                continue
            bad.append(f"{os.path.basename(path)}: no Vietnamese for {key!r}")
    for k, v in vi.items():
        kind = lambda s: sorted(re.sub(r'^%\d+\$', '%', p) for p in re.findall(PLACEHOLDER, s))
        if '%' in k and kind(k) != kind(v):
            bad.append(f"other placeholders: {k!r}")
    styles = 0
    for path in files(os.path.join(ROOT, "animations"), ".json"):
        styles += 1
        if not json.load(open(path, encoding="utf-8")).get("names", {}).get("vi"):
            bad.append(f"{os.path.basename(path)}: no Vietnamese name")
    if not styles:
        bad.append("no built-in styles found")
    print("\n".join(dict.fromkeys(bad)) or f"ok: {len(vi)} texts, {styles} styles")
    return 1 if bad else 0


if __name__ == "__main__":
    sys.exit(main())
