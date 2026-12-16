#!/usr/bin/env python3
"""Builds a Radar catalog folder the way NKP deploys it, for each NKP version's
set of variables, and checks nothing comes out empty or null. An empty
clusterName on NKP 2.18 is how Radar 1.22.2 broke there.

NKP applies the folder's kustomization with its variables substituted. That
creates the inner Flux Kustomization, which builds helmrelease/ and substitutes
only the variables listed in its own spec.postBuild.substitute.

Usage: check_substitution.py VERSION_DIR
"""

import os
import subprocess
import sys

import yaml

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from fluxsubst import NKP_PROFILES, SubstitutionError, substitute  # noqa: E402

errors: list[str] = []


def fail(msg: str) -> None:
    errors.append(msg)
    print(f"::error::{msg}", file=sys.stderr)


def build(path: str) -> str:
    return subprocess.run(["kustomize", "build", path], check=True, capture_output=True, text=True).stdout


def docs(text: str, where: str) -> list[dict]:
    try:
        return [d for d in yaml.safe_load_all(text) if d is not None]
    except yaml.YAMLError as e:
        fail(f"{where}: not valid YAML after substitution: {e}")
        return []


def check_names(objs: list[dict], where: str) -> None:
    for o in objs:
        meta = o.get("metadata") or {}
        for field in ("name", "namespace"):
            if field in meta and not (isinstance(meta[field], str) and meta[field]):
                fail(f"{where}: {o.get('kind')} metadata.{field} is {meta[field]!r}")


def check_substitute_map(k: dict, where: str) -> dict[str, str]:
    sub = ((k.get("spec") or {}).get("postBuild") or {}).get("substitute") or {}
    for key, value in sub.items():
        if not isinstance(value, str):
            fail(f"{where}: postBuild.substitute.{key} is {value!r}; Flux only accepts strings")
    return {k2: v for k2, v in sub.items() if isinstance(v, str)}


def check_embedded_yaml(objs: list[dict], where: str) -> dict | None:
    """ConfigMaps carrying a values file must still parse once substituted."""
    values = None
    for o in objs:
        if o.get("kind") != "ConfigMap":
            continue
        for key, data in (o.get("data") or {}).items():
            if not key.endswith((".yaml", ".yml")):
                continue
            try:
                parsed = yaml.safe_load(data)
            except yaml.YAMLError as e:
                fail(f"{where}: ConfigMap {o['metadata']['name']} {key} is not valid YAML: {e}")
                continue
            if key == "values.yaml":
                values = parsed
    return values


def find_nulls(node, path: str, where: str) -> None:
    """A substituted value that came out empty and unquoted parses as null."""
    if isinstance(node, dict):
        for k, v in node.items():
            find_nulls(v, f"{path}.{k}", where)
    elif isinstance(node, list):
        for i, v in enumerate(node):
            find_nulls(v, f"{path}[{i}]", where)
    elif node is None:
        fail(f"{where}: {path} is null")


def main() -> int:
    version_dir = sys.argv[1]
    outer_raw = build(version_dir)
    inner_raw = build(os.path.join(version_dir, "helmrelease"))
    outer_refs = {"releaseName", "releaseNamespace"}

    for profile, nkp_vars in NKP_PROFILES.items():
        errors_before = len(errors)
        try:
            outer = substitute(outer_raw, nkp_vars)
        except SubstitutionError as e:
            fail(f"{profile} outer: {e}")
            continue
        outer_objs = docs(outer, f"{profile} outer")
        check_names(outer_objs, f"{profile} outer")
        kustomizations = [o for o in outer_objs if o.get("kind") == "Kustomization"]
        if len(kustomizations) != 1:
            fail(f"{profile} outer: expected one Flux Kustomization, found {len(kustomizations)}")
            continue
        inner_vars = check_substitute_map(kustomizations[0], f"{profile} outer")
        missing = outer_refs - inner_vars.keys()
        if missing:
            fail(f"{profile} outer: postBuild.substitute lacks {sorted(missing)}")

        try:
            inner = substitute(inner_raw, inner_vars)
        except SubstitutionError as e:
            fail(f"{profile} inner: {e}")
            continue
        inner_objs = docs(inner, f"{profile} inner")
        check_names(inner_objs, f"{profile} inner")
        for o in inner_objs:
            if "spec" not in o:
                continue
            find_nulls(o["spec"], f"{o.get('kind')} {o.get('metadata', {}).get('name')} spec", f"{profile} inner")
        values = check_embedded_yaml(inner_objs, f"{profile} inner")
        if values is None:
            fail(f"{profile} inner: no ConfigMap with values.yaml")
            continue
        find_nulls(values, "values", f"{profile} inner")
        if len(errors) == errors_before:
            print(f"{profile}: the manifests NKP applies build with no empty or null values")

    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
