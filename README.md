# Test Substitution Deferred Template Builtins

E2E test repo for `spec.global.tokens.builtinMode: template` in
[`kube-kaptain/buildon-github-actions`](https://github.com/kube-kaptain/buildon-github-actions).

Built as `kubernetes-app-manifests-only`, one of the three kinds the mode is
valid for. The kind is incidental; the deferral is the point.


## Purpose Of Builtin Mode

`builtinMode: template` stops a build substituting its own identity into its
manifests. Every built-in token is left unresolved for the consuming build to
supply, and this build's own values are published under an `Original` prefix
instead. So `${ProjectName}` belongs to whoever imports these manifests, and
`${OriginalProjectName}` is this project.


## Test Methodology

`src/configmap/` holds the same list of built-ins twice:

- **`originals.yaml`** - `OriginalProjectName: ${OriginalProjectName}` and so
  on. Every value must be fully substituted in the packaged manifests.
- **`builtins.yaml`** - the same list without the prefix. Every value must
  still be an unresolved token.

The two lists are match checked, so drift fails the build rather than quietly
shrinking the test.

The `postPackageTests` hook runs `.github/bin/assert-deferred-builtins.bash`,
which:

1. Reads both files pre-substitution from the source dir and asserts they
   declare the same built-ins, one set prefixed, naming any that differ.
2. Asserts that set is exactly the set of tokens the build had available to
   substitute, so a built-in added upstream fails here rather than going
   untested. The failure names what to add and what to remove.
3. Refuses to run unless `TOKEN_BUILTIN_MODE` is `template`, so it cannot pass
   vacuously on a standard build.
4. Extracts the packaged manifests zip, which is the artefact a consumer
   imports, rather than checking the working tree.
5. Asserts `originals.yaml` has no `${` left, carries as many keys as the
   source declared, and has no key resolved to an empty value.
   `OriginalTargetNamespace` is exempt, since an empty namespace is a
   legitimate result of `targetIncludeNamespace: false`.
6. Asserts every key in `builtins.yaml` still reads exactly `${TheSameKey}`.
7. Asserts the manifests contract lists the deferred names in
   `config.required`, and lists no `Original*` name there, since those
   resolved.

No workload is generated (`workload.type: none`). This project exists to
exercise token substitution, so it carries no image dependency.
