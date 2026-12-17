---
name: release-lean-rs
description: Prepare, verify, publish or recover a release of the six lean-rs-host prover and worker crates.
---

# Release lean-rs-host

Release the six host and worker crates in the root `Cargo.toml`. The profiler stays unpublished. Use the host
repository's own version, changelog, tag and CI. Binding crates come from crates.io and follow their own release
schedule. Keep the binding version requirements unchanged when a host-only change needs no new binding features.

Use CI to publish. Keep release checks on clean sources. Never use `--allow-dirty` to release or publish a version just
to test another crate. Use the fallback under **Recover a partial upload** only if CI is down.

## Prepare

1. Choose one `X.Y.Z` for `lean-rs-host-contract`, `lean-rs-host-native`, `lean-rs-host`, `lean-rs-worker-protocol`,
   `lean-rs-worker-parent` and `lean-rs-worker-child`. While the crates are 0.x, breaking changes bump the minor
   version. Other changes, including packaged README changes, bump the patch.
2. Set `[workspace.package].version` and the versions of internal path dependencies in `Cargo.toml`. Review the
   requirements in README examples. Move the release notes in `CHANGELOG.md` under `## [X.Y.Z]`.
3. Confirm the required bindings are published. The first independent host release, 0.17.0, needs the 0.17 bindings. If
   a binding candidate is still unpublished, follow **Rehearse a binding change** below first.
4. Check the binding requirements in the root, `fixtures/metadata-qualification/app/Cargo.toml` and
   `templates/shipped-lean-crate/Cargo.toml`. Refresh and review the root and fixture lockfiles against crates.io.

   ```sh
   cargo metadata --format-version 1 >/dev/null
   cargo metadata --manifest-path fixtures/metadata-qualification/app/Cargo.toml --format-version 1 >/dev/null
   ```

   Check the resolved sources. All binding dependencies must use registry packages. Require one
   `lean-rs-runtime` and one owner of the `leanshared` link, `lean-rs-sys`. The contract, worker parent and
   protocol must remain free of a Lean link.
5. Update the affected public API baselines under `docs/api-review/` as `AGENTS.md` describes. Commit fixture changes,
   including the fixture lockfile, before running the worker qualifier. It checks scalar sources against `HEAD` and
   requires tracked qualification inputs.
6. Follow `AGENTS.md` and run `scripts/prerelease.sh` on the clean release commit. Verify the worker's negative
   controls, typed requests and remaining tests on the same shims. Then check the archives and rehearse the six uploads.

   ```sh
   python3 -B scripts/check_package_docsrs.py
   scripts/publish-workspace.sh --dry-run
   ```

   Check that the packaged worker builds against one runtime. Review the bundled shims and the docs.rs results.
   Both commands create and remove a fresh Cargo home under `target/` for package verification, so a second run
   at the same version cannot reuse an earlier unpacked candidate.

## Rehearse a binding change

Before pushing or tagging changes that span repositories, test the affected operations on matched local sources. For
unpublished bindings compatible with the requested versions, run from this host checkout.

```sh
python3 -B scripts/with_bindings.py ../lean-rs -- cargo build --locked
```

The helper requires the same interop shim sources in both repositories and supplies the five binding archives through a
temporary registry for one command. Repeat with the affected test command. Exercise the worker through the qualification
procedure in `AGENTS.md` if its behavior changed. Keep binding dependencies versioned throughout. Leave temporary
registry configuration and local paths out of commits.

Once the agreed checks pass, release the bindings from their repository first. Recheck the host using published versions
with the normal registry and lockfiles. Host CI and release workflows run without the local wrapper. The live publish
script refuses a rehearsal registry selected by `LEAN_RS_BINDING_REGISTRY`.

For another affected consumer, set `sdk` to this host checkout's absolute path. Pass
`--config "patch.crates-io.lean-rs-host.path='$sdk/crates/lean-rs-host'"` to Cargo from the consumer checkout. Repeat
for each affected host and worker crate. Verify the sources with `cargo metadata` and run the operation that changed.
Keep trial overrides and lockfiles out of commits.

## Tag and watch

Use this repository's Release workflow with `dry_run: true` on the proposed release commit. Check the API diff, package
verification and results on both platforms. A dry run uploads nothing. Keep the scoped `CARGO_REGISTRY_TOKEN` in the
repository's Actions secrets.

Report the repository, proposed tag, commit and gate results. Get explicit human confirmation before pushing the tag.
With the checked commit on `main`, verify that `HEAD` names that commit. Replace `X.Y.Z` with the release version.

```sh
git tag -s vX.Y.Z -m "lean-rs-host vX.Y.Z"
git push origin vX.Y.Z
gh run list --workflow release.yml
```

Use `git tag -a` where signing is unavailable. Follow the matching run with `gh run watch "$run_id"`. The tag must match
the workspace version and the heading in `CHANGELOG.md`. Check that the workflow publishes every crate and creates the
GitHub Release. Check each version on crates.io and docs.rs. A docs.rs failure that requires changed contents needs a
new version. Report the results and restore the `## [Unreleased]` heading.

## Recover a partial upload

Check crates.io after an index timeout. The upload may have succeeded. Retry the failed job on the same commit.
`scripts/publish-workspace.sh` skips crate versions already published and resumes in dependency order.

For a publish-only recovery, use the workflow on the original tag. Check the dry run before setting `dry_run=false`.
Recovery relies on the original verification results.

```sh
gh workflow run release-recover.yml --ref vX.Y.Z -f version=X.Y.Z -f dry_run=true
```

If any crate reached crates.io, keep the tag and release commit fixed. Ship changed contents under a new version. If
every upload failed and the GitHub Release is absent, correct the cause and repeat the dry run and both platform checks.
Get confirmation before replacing an unpublished tag. Record both commits and the passing run.

If CI is down, the fallback after the same checks pass locally is `scripts/publish-workspace.sh` from a clean checkout
of the approved commit with a token configured by `cargo login`. It creates no tag or GitHub Release. Record the checks
and upload results before creating the release.
