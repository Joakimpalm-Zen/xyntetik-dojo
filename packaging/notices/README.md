# Release notices

`THIRD-PARTY-NOTICES` covers every pin, including transitive dependencies and packages used on only one platform. Identical texts appear once under all corresponding names. The app carries this file in Contents/Resources. The Ubuntu package includes it at the end of its copyright file. Use the same verified file in share/doc when building the planned command-line archive.

When updating dependencies, review the upstream license and notice files at the exact locked revisions. Add the source and revision to `catalog.json`, with each upstream filename mapped to the corresponding text in this repository. A new source or revision without a reviewed license stops the build. Run `python3 tools/notices.py --write --checkouts .build/checkouts` after the Swift build, then commit the lock, any new texts, the catalog and the generated file together. The check compares the upstream files after normalizing surrounding whitespace.

The Swift runtime license is from the Linux toolchain's `usr/share/swift/LICENSE.txt`. Swift Argument Parser carries the same text. Swift Crypto vendors BoringSSL libcrypto. Its [upstream license at the pinned revision](https://github.com/google/boringssl/blob/0226f30467f540a3f62ef48d453f93927da199b6/LICENSE) uses the Apache text in the root LICENSE for compiled libraries. Check the BoringSSL commit in Swift Crypto's Package.swift on upgrades.

A second Swift package uses the same catalog keys. For Cargo packages the key is the locked source followed by `/name@version#checksum`. A git source already contains its revision. Workspace packages without an external source do not need catalog entries. Review any new vendored components as part of the parent package review.

Run `python3 tools/notices.py` to compare the checked-in file to the locks. The release workflow also checks the actual package with `python3 tools/notices.py --deb FILE` before publishing.
