# BetterCam

An iPhone camera app that can switch between the front and back cameras while recording, saving one continuous video.

- iOS 26 or later
- Built by GitHub Actions; each run publishes a release with an unsigned `BetterCam.ipa`, test screenshots and logs
- Sign the IPA with your own Apple ID using a sideloading tool

To build it yourself on a Mac: `brew install xcodegen && xcodegen generate`, then open `BetterCam.xcodeproj`.
