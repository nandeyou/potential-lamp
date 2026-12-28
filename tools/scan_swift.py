#!/usr/bin/env python3
"""轻量 Swift 静态结构扫描（无 Swift 编译器时的兜底）：只检查括号/引号/注释是否平衡。

用法: python tools/scan_swift.py <目录或文件> [更多路径...]
不检查类型与语义；退出码非 0 表示至少一个文件不平衡。
"""
import sys
from pathlib import Path

OPENERS = {"(": ")", "[": "]", "{": "}"}


class Frame:
    __slots__ = ("kind", "opener", "hashes", "multiline")

    def __init__(self, kind, opener=None, hashes=0, multiline=False):
        self.kind = kind          # 'code' | 'string'
        self.opener = opener      # 'top' | '(' | '[' | '{' | 'interp'
        self.hashes = hashes
        self.multiline = multiline


def scan(text: str):
    frames = [Frame("code", "top")]
    line = 1
    i = 0
    n = len(text)
    block_depth = 0

    while i < n:
        ch = text[i]
        top = frames[-1]

        if block_depth > 0:
            if text.startswith("/*", i):
                block_depth += 1
                i += 2
                continue
            if text.startswith("*/", i):
                block_depth -= 1
                i += 2
                continue
            if ch == "\n":
                line += 1
            i += 1
            continue

        if top.kind == "string":
            if ch == "\n":
                line += 1
                if not top.multiline:
                    return f"line {line}: newline inside single-line string literal"
                i += 1
                continue
            if ch == "\\":
                j = i + 1
                hashes = 0
                while j < n and text[j] == "#" and hashes < top.hashes:
                    hashes += 1
                    j += 1
                if hashes == top.hashes and j < n and text[j] == "(":
                    frames.append(Frame("code", "interp"))
                    i = j + 1
                    continue
                i += 2
                continue
            if top.multiline:
                close = '"""' + "#" * top.hashes
                if text.startswith(close, i):
                    frames.pop()
                    i += len(close)
                    continue
                i += 1
                continue
            if ch == '"' and top.hashes == 0:
                frames.pop()
                i += 1
                continue
            if ch == '"':
                # raw single-line string closes with `"` + hashes
                close = '"' + "#" * top.hashes
                if text.startswith(close, i):
                    frames.pop()
                    i += len(close)
                    continue
            i += 1
            continue

        # code frame
        if ch == "\n":
            line += 1
            i += 1
            continue
        if text.startswith("//", i):
            j = text.find("\n", i)
            i = n if j == -1 else j
            continue
        if text.startswith("/*", i):
            block_depth = 1
            i += 2
            continue
        if ch == "#":
            j = i
            while j < n and text[j] == "#":
                j += 1
            if j < n and text[j] == '"':
                hashes = j - i
                if text.startswith('"""', j):
                    frames.append(Frame("string", hashes=hashes, multiline=True))
                    i = j + 3
                else:
                    frames.append(Frame("string", hashes=hashes, multiline=False))
                    i = j + 1
                continue
            i += 1
            continue
        if ch == '"':
            if text.startswith('"""', i):
                frames.append(Frame("string", hashes=0, multiline=True))
                i += 3
            else:
                frames.append(Frame("string", hashes=0, multiline=False))
                i += 1
            continue
        if ch in OPENERS:
            frames.append(Frame("code", ch))
            i += 1
            continue
        if ch in ")]}":
            if top.opener == "top" or top.opener == "interp":
                if top.opener == "interp" and ch == ")":
                    frames.pop()
                    i += 1
                    continue
                return f"line {line}: unexpected '{ch}' (top frame opener={top.opener})"
            expected = OPENERS[top.opener]
            if ch != expected:
                return f"line {line}: mismatched '{ch}', expected '{expected}'"
            frames.pop()
            i += 1
            continue
        i += 1

    if block_depth > 0:
        return "unterminated block comment"
    if len(frames) > 1:
        desc = ", ".join(f"{f.kind}:{f.opener or 'string'}" for f in frames[1:][-8:])
        return f"unclosed frames: {desc}"
    return None


def main(argv):
    paths = [Path(a) for a in argv[1:]]
    files = []
    for p in paths:
        if p.is_dir():
            files.extend(sorted(p.rglob("*.swift")))
        elif p.suffix == ".swift" and p.exists():
            files.append(p)
    failures = 0
    for f in files:
        try:
            text = f.read_text(encoding="utf-8")
        except Exception as exc:  # noqa: BLE001
            print(f"READ-FAIL {f}: {exc}")
            failures += 1
            continue
        result = scan(text)
        if result:
            print(f"FAIL {f}: {result}")
            failures += 1
    print(f"scanned {len(files)} swift files, failures {failures}")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
