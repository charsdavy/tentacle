#!/usr/bin/env python3
"""Keep the Products group visible in Xcode's Project Navigator after `xcodegen generate`."""

from __future__ import annotations

import pathlib
import re
import sys

PBXPROJ = pathlib.Path(__file__).resolve().parent.parent / "Tentacle.xcodeproj" / "project.pbxproj"


def patch_pbxproj(text: str) -> str:
    main_group_match = re.search(r"mainGroup\s*=\s*([0-9A-F]{24})\s*;", text)
    if not main_group_match:
        raise RuntimeError("Could not find mainGroup in project.pbxproj")
    main_group_id = main_group_match.group(1)

    # Xcode 13+ hides whichever PBXGroup is referenced by productRefGroup.
    # Pointing productRefGroup to mainGroup keeps a valid group reference while
    # allowing the Products group (and its .app references) to show in Navigator.
    text, count = re.subn(
        r"(productRefGroup\s*=\s*)[0-9A-F]{24}(\s*/\*[^*]*\*/)?\s*;",
        rf"\g<1>{main_group_id};",
        text,
        count=1,
    )
    if count == 0:
        raise RuntimeError("Could not find productRefGroup in project.pbxproj")

    # Label the iOS and macOS product references clearly in the Products group
    # while keeping `path = Tentacle.app` unchanged for actual build outputs.
    target_products: list[tuple[str, str]] = []
    for target_name in ("Tentacle-iOS", "Tentacle-macOS"):
        pattern = re.compile(
            rf'name\s*=\s*"{re.escape(target_name)}";[\s\S]*?productReference\s*=\s*([0-9A-F]{{24}})\s*/\*[^*]*\*/;',
        )
        m = pattern.search(text)
        if m:
            target_products.append((m.group(1), f"{target_name}.app"))

    for ref_id, display_name in target_products:
        ref_pattern = re.compile(
            rf"({ref_id}\s*/\*[^*]*\*/\s*=\s*\{{isa = PBXFileReference; (?:explicitFileType = wrapper\.application; )?includeInIndex = 0; (?:lastKnownFileType = wrapper\.application; )?)(?:name = [^;]+; )?path = [^;]+; (sourceTree = BUILT_PRODUCTS_DIR;\s*\}};)"
        )
        text = ref_pattern.sub(
            rf'\g<1>name = "{display_name}"; path = Tentacle.app; \g<2>',
            text,
            count=1,
        )

    return text


def main() -> int:
    original = PBXPROJ.read_text(encoding="utf-8")
    updated = patch_pbxproj(original)
    if updated != original:
        PBXPROJ.write_text(updated, encoding="utf-8")
    return 0


if __name__ == "__main__":
    sys.exit(main())
