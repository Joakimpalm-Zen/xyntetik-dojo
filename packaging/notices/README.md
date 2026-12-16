# Release notices

`THIRD-PARTY-NOTICES` covers the Swift pins and the union of Rust dependencies linked on the release targets, including transitive dependencies. Identical texts appear once under all corresponding names. The app carries this file in Contents/Resources. The Ubuntu package includes it at the end of its copyright file. Use the same verified file in share/doc when building the planned command-line archive.

When updating Swift dependencies, review the upstream license and notice files at the exact locked revisions. Add the source and revision to `catalog.json`, with each upstream filename mapped to the corresponding text in this repository. A new source or revision without a reviewed license stops the build. Run `python3 tools/notices.py --write --checkouts .build/checkouts` after the Swift build, then commit the lock, any new texts, the catalog and the generated file together. The check compares the upstream files after normalizing surrounding whitespace.

The Swift runtime license is from the Linux toolchain's `usr/share/swift/LICENSE.txt`. Swift Argument Parser carries the same text. Swift Crypto vendors BoringSSL libcrypto. Its [upstream license at the pinned revision](https://github.com/google/boringssl/blob/0226f30467f540a3f62ef48d453f93927da199b6/LICENSE) uses the Apache text in the root LICENSE for compiled libraries. Check the BoringSSL commit in Swift Crypto's Package.swift on upgrades.

A second Swift package uses the same catalog keys. Run `python3 tools/notices.py` to compare the checked-in file to the locks. The release workflow also checks the actual package with `python3 tools/notices.py --deb FILE` before publishing.

## Cargo review

The [policy](cargo-licenses.json) lists accepted grants and the explicit choice for each disjunction. Every part of an AND applies. The generator understands the forms in this lock, including the older slash spelling of OR. It stops on a new choice, an unsupported form, a missing grant or text, or a source other than a checksum-pinned crates.io archive. A choice applies only to the exact expression. The notices retain alternate texts and nested attributions too.

Cargo resolves each program on x86_64 Linux, arm64 Linux and arm64 macOS. For each target, `cargo tree --locked --offline` with `-e normal,no-proc-macro` gives the linked set. A second pass with `-e normal,build` also includes the build tools. Both passes use the default features of the release builds. The generator prints each omitted registry pin and whether it is build-only or absent from every release build. A failure on any target stops the check. A linked crate still needs a reviewed license and text even if it ships on just one target.

The toolchain supplies the Rust standard library notice in `share/doc/rust/COPYRIGHT-library.html` under `rustc --print sysroot`. The catalog carries the full notice with whitespace normalized like the other texts. Each program record names the compiler version and the notice digest. Identical notices appear once in the distribution.

### Items for release review

| Selected terms | Crates | Review |
| --- | --- | --- |
| MPL-2.0 | option-ext 0.2.0 | File-level copyleft. The notices link to the [exact unmodified source](https://crates.io/api/v1/crates/option-ext/0.2.0/download). Check source availability before distributing binaries and supply any changes under [MPL sections 3.1 and 3.2](https://www.mozilla.org/en-US/MPL/2.0/#distribution-of-executable-form). Removing the MPL entry from the policy blocks this pin. |
| MIT | r-efi 7.2.0 | The archive contains the full MIT grant and credits in AUTHORS. MIT is selected from the three alternatives, which include LGPL-2.1-or-later. |
| BSL-1.0 | clipboard-win 5.5.0 and error-code 3.4.0 | Boost Software License. The clipboard archive omits LICENSE. Its [upstream file at the recorded revision](https://github.com/DoumanAsh/clipboard-win/blob/a71229f8eab05000491982a0e6b4b3e66b3e0c6c/LICENSE) matches error-code’s file byte for byte. Only this exact archive may use that pinned copy. |
| Apache-2.0 AND ISC | ring 0.17.14 | Carry both, including BoringSSL and the nested fiat and once_cell notices. |
| Unicode-3.0 | ICU4X and related data and support crates, plus unicode-ident | Carry the data permissions. unicode-ident also requires a code license, here MIT. regex-syntax carries a separate Unicode data notice. |
| CDLA-Permissive-2.0 | webpki-roots 1.0.12 | Carry the [data agreement](https://cdla.dev/permissive-2-0/) with the root certificates. |

This review list also covers historical pins outside the current release targets. The other selections are MIT, Apache-2.0, ISC and BSD-3-Clause. Review the catalog diff, including embedded third-party notices, whenever dependencies change. The text checks catch omissions and substitutions. They cannot establish legal compliance or find every license embedded in source comments.

### Updating the catalog

Run from the repository root with Python 3.11 or later and the Rust version pinned in CI. Fetch for each program so all platform-specific dependencies are available.

```sh
for manifest in */Cargo.toml; do cargo fetch --locked --manifest-path "$manifest"; done
python3 tools/notices.py --update-crates
git diff -- packaging/notices
git status --short packaging/notices
python3 tools/notices.py --write
python3 tools/notices.py --check-crates
```

The updater reads the archives in Cargo’s registry cache without unpacking them onto disk. It compares each SHA-256 with the lock, reads the manifest and collects license and notice files recursively. It normalizes line endings and trailing whitespace. The [catalog](cargo.json) records the source, version, checksum, declared expression, selection and file digests. Programs share the catalog. Check new texts and remove obsolete records and unreferenced texts when updating a lock. Commit the lock, target record, catalog, texts and generated notices together.

Each top-level component with a Cargo manifest or lock needs both. The filename in `cargo-targets/` is the SHA-256 of the manifest bytes, a zero byte and the lock bytes. The record contains the registry pins per target. Local package names and paths are excluded. Ordinary packaging verifies the checked-in selections and text digests offline without Cargo. The Linux Cargo job also resolves every target again, compares the library notice with the toolchain and checks each linked pin against its archive.

To review a separate program, pass `--cargo-lock PATH` with `--check-crates` or `--update-crates`. Repeat the option for multiple programs. Cargo needs the corresponding project and manifest. Only the programs present in the checkout contribute to the generated distribution file.
