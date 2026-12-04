# Contributing

Bug reports are useful, especially from Macs and displays we haven't tried. For larger changes, open an issue first so we can agree on the approach.

## Build and test

You need an Apple silicon Mac with macOS 15 or later and the command line tools (`xcode-select --install`). The tests also need Node.js.

```bash
native/screen/build.sh
node test/native-screen.mjs
```

The tests run on made-up pictures and need no permission. To install your build, run `native/signing.sh setup` once, so that macOS remembers the Screen Recording permission between builds. Then build again and copy `native/screen/build/MetalHDR.app` to Applications.

`native/install.sh` does all of that, and also installs the experimental Helper and Player.

Debug builds (`METALHDR_DEBUG=1 native/install.sh`) add HDR screenshots for `node test/native-screen.mjs --live`. Other programs on your Mac can use that command, so go back to a normal build afterwards.

By contributing, you agree to license your work under the [MIT License](LICENSE).
