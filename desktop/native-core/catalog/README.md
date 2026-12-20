# Bundled model catalog

`catalog.json` is a verbatim copy of `catalog.json` from the npm package
[`@handy-computer/models`](https://www.npmjs.com/package/@handy-computer/models)
(MIT, from [handy-computer/models](https://github.com/handy-computer/models)), version 0.5.0. Yap compiles it in as the offline fallback and refreshes
it at runtime from the package's latest 0.x release (see `src/model_manager.rs`).

To update the bundled copy, replace the file with the `catalog.json` of a newer
package release whose `schema` is still 2 and whose `transcribeCpp` version
matches the `transcribe-cpp` crate in `Cargo.toml`.
