"""Check the local documentation tree reachable from each Tentacle README."""

import re
from pathlib import Path
from urllib.parse import unquote, urlsplit

ROOT = Path(__file__).resolve().parents[1]
HOME = Path("README.md")
LANGUAGES = {"": "English", ".zh-Hans": "简体中文", ".ja": "日本語"}
LINK = re.compile(r"""\[([^\]]*)\]\(([^\s)]+)\)|(?:src|href)=["']([^"']+)["']""")
errors = []


def localized(page, suffix):
    return page.with_suffix(suffix + ".md")


def check_page(base, suffix):
    page = localized(base, suffix)
    targets = set()
    if not (ROOT / page).is_file():
        errors.append(f"Missing page: {page}")
        return targets

    switches = {(name, localized(base, key)) for key, name in LANGUAGES.items()
                if key != suffix}
    lines = (ROOT / page).read_text(encoding="utf-8").splitlines()
    nav = next((i for i, line in enumerate(lines, 1)
                if f"**{LANGUAGES[suffix]}**" in line), None)
    fenced = False
    for number, line in enumerate(lines, 1):
        if line.lstrip().startswith(("```", "~~~")):
            fenced = not fenced
            continue
        if fenced:
            continue
        for label, link, attr in LINK.findall(line):
            url = urlsplit(link or attr)
            if url.scheme or url.netloc or not url.path:
                continue
            path = (ROOT / page.parent / unquote(url.path)).resolve()
            if not path.is_relative_to(ROOT) or not path.is_file():
                errors.append(f"{page}:{number}: broken local link {url.path}")
                continue
            target = path.relative_to(ROOT)
            if number == nav and (label, target) in switches:
                switches.remove((label, target))
                continue
            if target.suffix == ".md":
                target = Path(re.sub(r"\.(ja|zh-Hans)\.md$", ".md", str(target)))
                expected = localized(target, suffix)
                if path != ROOT / expected:
                    errors.append(f"{page}:{number}: expected {expected}, got {url.path}")
            targets.add(target)

    for label, target in sorted(switches):
        errors.append(f"{page}: missing {label} switch to {target}")
    if base != HOME and HOME not in targets:
        errors.append(f"{page}: missing link back to {localized(HOME, suffix)}")
    return targets


def main():
    pending = {HOME}
    checked = set()
    while pending:
        base = pending.pop()
        checked.add(base)
        expected = check_page(base, "")
        for suffix in (".zh-Hans", ".ja"):
            targets = check_page(base, suffix)
            for path in sorted(targets ^ expected):
                errors.append(f"{localized(base, suffix)}: links differ from {base} for {path}")
        pending.update(p for p in expected if p.suffix == ".md" and p not in checked)

    if errors:
        raise SystemExit("\n".join(errors))
    print(f"Checked {len(checked) * len(LANGUAGES)} pages in {len(checked)} groups.")


if __name__ == "__main__":
    main()
