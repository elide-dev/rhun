# Rhun work list

- [x] Record the existing Cosmopolitan builder, signed installer and Elide integration as a baseline.
- [ ] Package Rust binaries with a Cargo subcommand and exercise a real installation.
- [ ] Provide a reusable GitHub Action for installer builds and validate its inputs.
- [ ] Provide Bazel rules for installer builds and verify their outputs.
- [ ] Restrict dry-run plans with a kernel sandbox where supported and make strict enforcement selectable.
- [ ] Accept streamed installer bytes in a temporary workspace, verify before launch and clean up on exit.
- [ ] Let users try an installation inside a disposable Docker container.
- [ ] Add build-configured OTLP reporting with explicit privacy controls, bounded data and failure consent.
- [ ] Exercise the features together, document trust boundaries and update the adoption guide.
