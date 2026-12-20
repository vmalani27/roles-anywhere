# Optional `aws_signing_helper` Patches

By default, **no patches are applied** when building `aws_signing_helper` for real AWS IAM Roles Anywhere.

The stock upstream `aws/rolesanywhere-credential-helper` is built unmodified from a pinned release tag inside a Dockerized `golang` container (no Go installation required on the host).

## Why this directory exists

If you later test against a local Roles Anywhere emulator that expects `CreateSession` ARNs in the JSON request body instead of the query string, you can drop a `*.patch` file here and run:

```bash
make verify-patch
```

The build script will automatically apply any `*.patch` files present in `patches/` using `git apply`.
