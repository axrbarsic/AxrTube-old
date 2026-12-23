#!/usr/bin/env python3
"""Сколько строк Swift написано до AxrTube. Считает по истории git, автор задаётся в NOTICE.

Запуск: python3 Tools/origin_report.py [число файлов в списке]
"""
import collections
import concurrent.futures
import pathlib
import re
import subprocess
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent


def git(*args):
    return subprocess.run(["git", *args], cwd=ROOT, capture_output=True, text=True, errors="replace").stdout


def count(path, author):
    result, current = collections.Counter(), ""
    for line in git("blame", "-w", "-M", "-C", "--line-porcelain", "HEAD", "--", path).split("\n"):
        if line.startswith("author "):
            current = line[7:]
        elif line.startswith("\t") and re.search(r"\w", line):
            result["old" if current == author else "own"] += 1
    return path, result


def module(path):
    parts = path.split("/")
    return parts[2] if path.startswith("AxrTube/Sources/") else "/".join(parts[:2])


def main():
    notice = (ROOT / "NOTICE").read_text()
    match = re.search(r"Portions Copyright \(C\) ([^,]+),", notice)
    if not match:
        print("В NOTICE нет прежнего автора: считать нечего")
        return
    files = [f for f in git("ls-files", "*.swift").split("\n") if f]
    modules, rows = collections.defaultdict(collections.Counter), []
    with concurrent.futures.ThreadPoolExecutor(6) as pool:
        for path, result in pool.map(lambda f: count(f, match[1]), files):
            modules[module(path)] += result
            modules["ВСЕГО"] += result
            rows.append((result["old"], sum(result.values()), path))
    for name, result in sorted(modules.items(), key=lambda item: -item[1]["old"]):
        total = max(1, sum(result.values()))
        print(f"{result['old']:6} из {total:6}  {100 * result['old'] // total:3}%  {name}")
    for old, total, path in sorted(rows, reverse=True)[: int(sys.argv[1]) if len(sys.argv) > 1 else 0]:
        print(f"{old:6} из {total:6}  {path}")


if __name__ == "__main__":
    main()
