# JellyTV

Browse, search and play movies and shows from your [Jellyfin](https://jellyfin.org/) server on Apple TV. JellyTV is an independent client. It plays original files directly and syncs favorites and watch progress with your account.

| Home | Shows |
| --- | --- |
| ![Home with a featured movie and a shelf of posters](Docs/home.jpg) | ![Shows with the first series in focus](Docs/shows.jpg) |

## Run in Simulator

Use Xcode 27.2 with the tvOS 27 simulator and [XcodeGen](https://github.com/yonaskolb/XcodeGen). From the repository root:

```sh
xcodegen generate
open JellyTV.xcodeproj
```

Select the **JellyTV** scheme and a tvOS simulator, then press **Run**. Xcode downloads the packages on first build. No signing account is needed in Simulator.

## Connect your library

1. Give your Jellyfin account access to a Movies or Shows library and permission to play the original files. JellyTV doesn’t use server-side transcoding.
2. Enter the server’s base URL, including any port and path prefix, without the web interface’s `/web` suffix. Use HTTPS. Only use plain HTTP on a trusted local network.
3. Choose **Use Quick Connect** and enter the code in **Quick Connect** on a signed-in Jellyfin device, or enter your Jellyfin username and password.

The app stores the session token in Keychain. **Settings → Sign Out** removes it from the device. If you use a reverse proxy, omit query strings from access logs: playback URLs contain the token.

## Build for Apple TV

Sign in to Xcode and pair your Apple TV. Create `Local.xcconfig` beside `project.yml` with your own `DEVELOPMENT_TEAM` and `PRODUCT_BUNDLE_IDENTIFIER` settings, one `NAME = value` per line. Git ignores this file. Choose your Apple TV in Xcode and run the same scheme.

For a command-line Release build, use the same file or pass those settings to `xcodebuild`:

```sh
xcodegen generate
xcodebuild -project JellyTV.xcodeproj -scheme JellyTV -resolvePackageDependencies
xcodebuild -project JellyTV.xcodeproj -scheme JellyTV -configuration Release \
  -destination 'generic/platform=tvOS' -onlyUsePackageVersionsFromResolvedFile build
```

Add `CODE_SIGNING_ALLOWED=NO` to the last command to check compilation without producing an installable app.

## License

[MIT](LICENSE) for JellyTV’s original source and demo artwork. See [third-party notices](NOTICES.md) for the player and UI dependencies.
