# Zig toolchain checksum provenance

`zig-0.16.0.sha256` pins the upstream SHA-256 for the compiler archive used by
the Linux setup steps in `.github/workflows/ci.yml` and
`.github/workflows/release.yml`.

- Official metadata: https://ziglang.org/download/index.json
- Metadata entry: `["0.16.0"]["x86_64-linux"]`
- Archive: https://ziglang.org/download/0.16.0/zig-x86_64-linux-0.16.0.tar.xz
- Published archive size: 55,478,392 bytes
- SHA-256: `70e49664a74374b48b51e6f3fdfbf437f6395d42509050588bd49abe52ba3d00`
- Metadata reviewed: 2026-12-08
- Archive independently downloaded on 2026-12-08: its computed SHA-256 and size
  match the official metadata above.

Both Linux workflows run an x86_64 host compiler. The release workflow also
cross-compiles an aarch64 target using that same compiler; the aarch64 compiler
archive has a different checksum and is not the archive used by these steps.

This commit supplies the missing trusted digest for the Daybreak finding
`acf_8e935062b8c9e01a2729c1539226775f`. It does not yet authenticate the workflow
downloads: the Linux setup steps still need to download to a file, verify this
pinned checksum before extraction or execution, and extract without `sudo`.
The checksum file can be checked with `sha256sum -c` from the directory
containing the downloaded archive.
