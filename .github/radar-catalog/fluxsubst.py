"""Flux postBuild substitution, as kustomize-controller applies it.

kustomize-controller runs drone/envsubst over the built manifests. Without the
StrictPostBuildSubstitutions feature gate (off by default, and off on NKP), a
variable that is not set becomes an empty string. An unquoted empty value then
parses as YAML null, which the API server rejects for string fields.
"""

import re

# Variables NKP sets on a catalog application's Kustomization, from the
# catalog's docs/source/concepts/substitution-variables.mdx. Each profile is the
# smallest set an NKP version guarantees for a workspace deployment.
NKP_PROFILES = {
    "nkp-2.18": {
        "releaseName": "radar",
        "releaseNamespace": "kommander-workspace",
        "workspaceNamespace": "kommander-workspace",
        "appName": "radar",
    },
    "nkp-2.19": {
        "releaseName": "radar",
        "releaseNamespace": "kommander-workspace",
        "workspaceNamespace": "kommander-workspace",
        "appName": "radar",
        "clusterName": "workload-1",
        "workspaceName": "workspace-1",
    },
}

_VAR = re.compile(r"\$\{([A-Za-z_][A-Za-z0-9_]*)(?:(:?[-=+])([^}]*))?\}")


class SubstitutionError(ValueError):
    pass


def substitute(text: str, variables: dict[str, str]) -> str:
    """Replaces ${var}, ${var:=default}, ${var:-default}, ${var=default},
    ${var-default}, ${var:+alt} and ${var+alt} the way envsubst does."""

    def repl(match: re.Match) -> str:
        name, op, arg = match.group(1), match.group(2), match.group(3)
        is_set = name in variables
        value = variables.get(name, "")
        if op is None:
            return value
        if op in (":-", ":="):
            return value if value else arg
        if op in ("-", "="):
            return value if is_set else arg
        if op == ":+":
            return arg if value else ""
        if op == "+":
            return arg if is_set else ""
        raise SubstitutionError(f"unsupported substitution {match.group(0)}")

    return _VAR.sub(repl, text)


def references(text: str) -> set[str]:
    return {m.group(1) for m in _VAR.finditer(text)}
