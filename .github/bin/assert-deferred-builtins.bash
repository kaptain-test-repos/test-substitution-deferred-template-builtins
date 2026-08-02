#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Copyright (c) 2025-2026 Kaptain contributors (Fred Cooke)
#
# postPackageTests hook: assert builtinMode: template did what it claims.
#
# First checks the two source files still describe the same set of built-ins,
# reading them pre-substitution from the configmap source dir. Then extracts the
# packaged manifests zip (the artefact a consumer actually imports, not the
# working tree) and checks the two ConfigMap keys:
#
#   originals.yaml - every Original* built-in fully substituted
#   builtins.yaml  - every plain built-in still an unresolved token
#
# Then checks the manifests contract declares those plain names as required, so
# a consumer is told what it has to supply.

set -euo pipefail

OUTPUT_SUB_PATH="${OUTPUT_SUB_PATH:?OUTPUT_SUB_PATH is required}"
MANIFESTS_ZIP_SUB_PATH="${MANIFESTS_ZIP_SUB_PATH:?MANIFESTS_ZIP_SUB_PATH is required}"
MANIFESTS_ZIP_FILE_NAME="${MANIFESTS_ZIP_FILE_NAME:?MANIFESTS_ZIP_FILE_NAME is required}"
KUBERNETES_CONFIGMAP_SUB_PATH="${KUBERNETES_CONFIGMAP_SUB_PATH:?KUBERNETES_CONFIGMAP_SUB_PATH is required}"
MANIFESTS_CONFIG_SUB_PATH="${MANIFESTS_CONFIG_SUB_PATH:?MANIFESTS_CONFIG_SUB_PATH is required}"

WORK_DIR="${OUTPUT_SUB_PATH}/deferred-builtins-check"
CONTRACT="${OUTPUT_SUB_PATH}/manifests/contract/contract.yaml"

errors=0
fail() {
  echo "FAIL: $*" >&2
  errors=$((errors + 1))
}

# List the top-level keys of a source file, one per line, in sorted order.
source_keys() {
  grep -E '^[A-Za-z][A-Za-z0-9]*:' "$1" | sed 's/:.*//' | sort
}

# --- The two source files must describe the same set ------------------------
# Read pre-substitution from the source dir, so a drifted pair fails here with
# a precise diff rather than surviving as a silently narrower test.
rm -rf "${WORK_DIR}"
mkdir -p "${WORK_DIR}"
SOURCE_ORIGINALS="${KUBERNETES_CONFIGMAP_SUB_PATH}/originals.yaml"
SOURCE_BUILTINS="${KUBERNETES_CONFIGMAP_SUB_PATH}/builtins.yaml"

for source_file in "${SOURCE_ORIGINALS}" "${SOURCE_BUILTINS}"; do
  if [[ ! -f "${source_file}" ]]; then
    echo "FAIL: source file not found: ${source_file}" >&2
    exit 1
  fi
done

# Every key in originals.yaml must carry the prefix, or stripping it below
# would quietly compare a typo against itself.
unprefixed=$(source_keys "${SOURCE_ORIGINALS}" | grep -v '^Original' || true)
if [[ -n "${unprefixed}" ]]; then
  fail "originals.yaml has key(s) without the Original prefix:"
  printf '%s\n' "${unprefixed}" | sed 's/^/  /' >&2
fi

source_keys "${SOURCE_ORIGINALS}" | sed 's/^Original//' > "${WORK_DIR}/originals.keys"
source_keys "${SOURCE_BUILTINS}" > "${WORK_DIR}/builtins.keys"

only_originals=$(comm -23 "${WORK_DIR}/originals.keys" "${WORK_DIR}/builtins.keys")
only_builtins=$(comm -13 "${WORK_DIR}/originals.keys" "${WORK_DIR}/builtins.keys")

if [[ -n "${only_originals}" || -n "${only_builtins}" ]]; then
  fail "originals.yaml and builtins.yaml describe different built-ins"
  if [[ -n "${only_originals}" ]]; then
    echo "  In originals.yaml only - add these to builtins.yaml:" >&2
    printf '%s\n' "${only_originals}" | sed 's/^/    /' >&2
  fi
  if [[ -n "${only_builtins}" ]]; then
    echo "  In builtins.yaml only - add these to originals.yaml with the Original prefix:" >&2
    printf '%s\n' "${only_builtins}" | sed 's/^/    /' >&2
  fi
fi

if [[ "${errors}" -gt 0 ]]; then
  echo "FAILED: the two source files must stay in lockstep - same built-ins, one set prefixed" >&2
  exit 1
fi
echo "Source files agree: $(grep -c '' "${WORK_DIR}/builtins.keys") built-ins in both"

# --- Every token available for substitution must be covered -----------------
# The tokens dir is the definitive set of what this build could substitute, so
# in template mode it is exactly the Original* set. Comparing against it is what
# catches a built-in added upstream that neither source file lists, which would
# otherwise go untested rather than failing.
find "${MANIFESTS_CONFIG_SUB_PATH}" -type f \
  | sed "s|^${MANIFESTS_CONFIG_SUB_PATH}/||" | sort > "${WORK_DIR}/tokens.available"
source_keys "${SOURCE_ORIGINALS}" > "${WORK_DIR}/tokens.covered"

uncovered=$(comm -23 "${WORK_DIR}/tokens.available" "${WORK_DIR}/tokens.covered")
unavailable=$(comm -13 "${WORK_DIR}/tokens.available" "${WORK_DIR}/tokens.covered")

if [[ -n "${uncovered}" || -n "${unavailable}" ]]; then
  fail "the tokens available for substitution do not match originals.yaml"
  if [[ -n "${uncovered}" ]]; then
    echo "  Substitutable but not listed - add to originals.yaml, and without the prefix to builtins.yaml:" >&2
    printf '%s\n' "${uncovered}" | sed 's/^/    /' >&2
  fi
  if [[ -n "${unavailable}" ]]; then
    echo "  Listed but not substitutable - this build kind does not emit them, remove from both files:" >&2
    printf '%s\n' "${unavailable}" | sed 's/^/    /' >&2
    echo "    (drop the Original prefix to get the builtins.yaml key to remove)" >&2
  fi
  echo "FAILED: this project exists to cover every built-in, so the sets must be equal" >&2
  exit 1
fi
echo "Coverage complete: all $(grep -c '' "${WORK_DIR}/tokens.available") substitutable tokens are listed"

# --- The build must actually be in template mode ---------------------------
# Without this the whole file passes vacuously on a standard build.
if [[ "${TOKEN_BUILTIN_MODE:-}" != "template" ]]; then
  echo "FAIL: TOKEN_BUILTIN_MODE is '${TOKEN_BUILTIN_MODE:-<unset>}', expected 'template'" >&2
  echo "This hook only proves anything when the deferral is switched on." >&2
  exit 1
fi

# --- Extract the packaged artefact -----------------------------------------
mkdir -p "${WORK_DIR}/extracted"
unzip -q "${MANIFESTS_ZIP_SUB_PATH}/${MANIFESTS_ZIP_FILE_NAME}" -d "${WORK_DIR}/extracted"

# Locate by data key rather than filename - the zip holds several ConfigMaps
# and the generated one's filename is not this repo's to choose.
CONFIGMAP=""
while IFS= read -r candidate; do
  if [[ "$(yq eval 'select(.kind == "ConfigMap") | .data | has("originals.yaml")' "${candidate}")" == "true" ]]; then
    CONFIGMAP="${candidate}"
    break
  fi
done < <(find "${WORK_DIR}/extracted" -name '*.yaml' -type f | sort)

if [[ -z "${CONFIGMAP}" ]]; then
  echo "FAIL: no ConfigMap in the packaged zip carries an originals.yaml key" >&2
  find "${WORK_DIR}/extracted" -type f >&2
  exit 1
fi
echo "Checking ${CONFIGMAP}"

# Pull the two keys out as plain text. yq keeps the block scalars intact.
yq eval '.data."originals.yaml"' "${CONFIGMAP}" > "${WORK_DIR}/originals.yaml"
yq eval '.data."builtins.yaml"' "${CONFIGMAP}" > "${WORK_DIR}/builtins.yaml"

# --- originals.yaml: every value must be fully substituted ------------------
# The packaged copy must carry every key the source declared - a generator that
# dropped some would otherwise pass on a shrunken set.
expected_count=$(grep -c '' "${WORK_DIR}/builtins.keys")
original_count=$(grep -cE '^Original[A-Za-z0-9]*:' "${WORK_DIR}/originals.yaml" || true)
if [[ "${original_count}" -ne "${expected_count}" ]]; then
  fail "originals.yaml has ${original_count} Original* keys, source declares ${expected_count}"
fi

# Inspect the value side of each key, never the whole file: the source carries
# comments that mention ${...} as illustration and those are not failures.
# TargetNamespace is legitimately empty; every other value must be non-empty,
# or a built-in resolved to nothing and the substitution silently ate it.
while IFS= read -r line; do
  key="${line%%:*}"
  value="${line#*: }"
  [[ "${line}" == "${key}:" ]] && value=""

  # shellcheck disable=SC2016 # a literal ${ is exactly what we are hunting for
  if [[ "${value}" == *'${'* ]]; then
    fail "${key} was not substituted, still reads '${value}'"
    continue
  fi
  [[ "${key}" == "OriginalTargetNamespace" ]] && continue
  if [[ -z "${value}" ]]; then
    fail "${key} substituted to an empty value"
  fi
done < <(grep -E '^Original[A-Za-z0-9]*:' "${WORK_DIR}/originals.yaml")

# --- builtins.yaml: everything must still be a token -----------------------
builtin_count=0
while IFS= read -r line; do
  key="${line%%:*}"
  value="${line#*: }"
  [[ "${line}" == "${key}:" ]] && value=""
  builtin_count=$((builtin_count + 1))

  expected="\${${key}}"
  if [[ "${value}" != "${expected}" ]]; then
    fail "${key} should still be '${expected}' but is '${value:-<empty>}'"
  fi
done < <(grep -E '^[A-Z][A-Za-z0-9]*:' "${WORK_DIR}/builtins.yaml")

if [[ "${builtin_count}" -ne "${expected_count}" ]]; then
  fail "builtins.yaml has ${builtin_count} keys, source declares ${expected_count}"
fi

# --- The contract must declare them as the consumer's problem --------------
if [[ ! -f "${CONTRACT}" ]]; then
  fail "no contract at ${CONTRACT}"
else
  required=$(yq eval '.config.required[]' "${CONTRACT}" 2>/dev/null || true)
  for token in ProjectName Version DockerTag GitBranch RepositoryName; do
    if ! printf '%s\n' "${required}" | grep -qx "${token}"; then
      fail "contract does not list ${token} as a required token"
    fi
  done

  # The Original* set resolved here, so none of them may appear as required.
  if printf '%s\n' "${required}" | grep -q '^Original'; then
    fail "contract lists Original* tokens as required - those should be resolved"
  fi
fi

if [[ "${errors}" -gt 0 ]]; then
  echo "FAILED: ${errors} assertion(s) in postPackageTests" >&2
  exit 1
fi

echo "PASSED: built-ins deferred, Original* substituted, contract declares the required set"
