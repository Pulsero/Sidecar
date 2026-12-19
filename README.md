# Sidecar

GitHub Actions builds a universal macOS app for Apple Silicon and Intel on pushes
to `main` and pull requests targeting `main`. Each successful run provides a
`Sidecar-macOS` artifact containing the tested `Sidecar.zip`.

To publish a release, push a version tag matching the app version, for example
`git tag v1.1 && git push origin v1.1`. The workflow builds the tagged commit,
runs the app's self-check, and attaches `Sidecar.zip` to the GitHub Release.
