"""Import the installed runtime dependency closure during the image build."""

import importlib
import importlib.metadata as metadata
import tomllib
from pathlib import Path

from packaging.requirements import Requirement
from packaging.utils import canonicalize_name


def main():
    project = tomllib.loads(Path("pyproject.toml").read_text())
    pending = [Requirement(value) for value in project["project"]["dependencies"]]
    seen = set()
    providers = metadata.packages_distributions()
    imported = set()
    while pending:
        requirement = pending.pop()
        name = canonicalize_name(requirement.name)
        key = (name, frozenset(requirement.extras))
        if key in seen:
            continue
        seen.add(key)
        distribution = metadata.distribution(requirement.name)
        modules = {
            module
            for module, packages in providers.items()
            if any(canonicalize_name(package) == name for package in packages)
        }
        if not modules:
            raise RuntimeError(f"No importable module for runtime dependency {name}")
        for module in modules - imported:
            importlib.import_module(module)
            imported.add(module)
        for value in distribution.requires or ():
            dependency = Requirement(value)
            if dependency.marker and not any(
                dependency.marker.evaluate({"extra": extra})
                for extra in ("", *requirement.extras)
            ):
                continue
            pending.append(dependency)
    # Readability imports the old lxml namespace at extraction time as well.
    from lxml.html.clean import Cleaner  # noqa: F401

    print(f"Imported {len({name for name, _ in seen})} runtime distributions")


if __name__ == "__main__":
    main()
