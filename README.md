# Siphon

Siphon is an iOS app for a self-hosted [MeTube](https://github.com/alexta69/metube)
server (a web front end for yt-dlp). Share a video from YouTube, Safari or any
other app, pick Video or Audio and a quality, and Siphon queues it on the
server. The app shows the server's queue and history with live progress, and
lets you save finished files to the phone (Files app or Photos), stream them,
share them, or remove them from the server.

SwiftUI, iOS 18+, Swift 6 with strict concurrency, and no third-party
dependencies.

## Create a clip in Siphon 1.1

Open a finished video and tap **Create Clip**. For the widest playback
support choose **iOS Compatible** when downloading. If you share a YouTube
link with a start time, the editor remembers that position on this device.
Trim the selection, preview it on repeat, and choose a format.

| Format | Output |
| --- | --- |
| Video | MP4 with the original sound when present |
| Silent MP4 | Muted video for sharing as a reaction. The receiving app controls looping. |
| GIF | Animated GIF that loops indefinitely, up to 30 seconds |
| Audio | M4A from the selected audio track |

Clips can be up to five minutes long, with a shorter limit for GIFs. Keep
the original framing or center-crop to square, portrait or landscape.
For visual exports, add timed text, import available WebVTT subtitles from
the server, or generate editable captions with on-device speech recognition
where the device and language support it. Caption times refer to the full
video. Text is burned into the exported frames. The original file is unchanged.

Saved videos can be edited locally. For videos still on the server, the
editor streams the preview and requests a cut from the optional
[clip service](clip-server/README.md) behind the same Siphon sign-in.
The server needs the completed MeTube download. Only the selection is
returned for export. If the service is unavailable, use **Save to phone**
and reopen **Create Clip**. Subtitle import requires a matching server-side
WebVTT file. Siphon does not fetch captions directly from YouTube.

## How it fits together

```
iPhone (Siphon app + Share Extension)
   │  HTTPS, Authorization: Bearer <Zitadel ID token>
   ▼
https://siphon.vidur.xyz  ── oauth2-proxy (needs the "siphon" role) ──▶ MeTube 2026.12.14 on Centerpoint
   ▲
   └── sign-in: OIDC Authorization Code + PKCE against https://z.vidur.xyz (Zitadel)
```

- **Sign-in.** The app signs in with `ASWebAuthenticationSession`, using
  Authorization Code + PKCE (S256) against Zitadel and the scopes
  `openid profile email offline_access`. It is a public client with no secret.
  Redirects go to `xyz.vidur.siphon://oauth/callback` and
  `xyz.vidur.siphon://oauth/logout`.
- **Tokens.** The ID token, refresh token and expiry are stored in the
  Keychain under the shared access group
  `$(AppIdentifierPrefix)xyz.vidur.siphon.shared`, so the Share Extension uses
  the same session. A token is refreshed shortly before it expires. On a
  401, a 403 or a redirect to the sign-in page, Siphon refreshes the token and
  retries once. The app and the extension can both refresh, and each re-reads
  the Keychain first and accepts a newer token that the other one saved.
- **Requests.** Every request carries the bearer token: API calls,
  "Save to phone" downloads, and AVPlayer streaming. API calls send
  `Accept: application/json` and never follow redirects. A 403 that comes
  back with a fresh token means the account lacks the `siphon` role, and the
  app shows "Ask Vidur for access".
- **Shared queue.** MeTube has one queue for everyone using the server. Siphon
  shows all of it.

The [Siphon MCP server](server/README.md) provides separately authorized video
submission, per-user job status and temporary clip exports over Streamable HTTP.

### Opt in to MeTube-native OIDC

For a build targeting a native-auth MeTube deployment, set
`SIPHON_OIDC_API_AUDIENCE` in `Local.xcconfig` to the MeTube Zitadel project ID
and set `SIPHON_DEFAULT_SERVER_URL` to the deployment's HTTPS base URL,
including its path prefix if configured. Regenerate with XcodeGen and sign in
again after installing the build. If Settings has a server override, clear it
or set it to that same base URL.

The app and Share Extension request the Zitadel project audience and project
roles scopes. MeTube receives the access token as a bearer on the existing
paths. The ID token is used for profile information and logout in native mode.
A 401 triggers one refresh and retry, and a 403 shows the access-denied state.
The optional server-side clip routes need the same native authorization.

Leaving the audience empty keeps the existing OAuth2 Proxy ID-token flow.
[Zitadel scopes](https://zitadel.com/docs/apis/openidoauth/scopes)

### Code layout

| Path | What |
| --- | --- |
| `Shared/Core` | Used by both targets: settings (App Group `UserDefaults`), URL cleaning, the MeTube client and models, OIDC (PKCE, discovery, token refresh, Keychain storage). |
| `Shared/UI` | The add form (`AddDownloadView`), shared by the Share Extension and the app's "+" sheet. |
| `Siphon` | The app: sign-in, queue, item actions, player, settings, background downloads. |
| `SiphonShare` | The Share Extension. It accepts one web URL, or text that contains one. |
| `SiphonTests` | Unit tests (Swift Testing). |
| `project.yml` | XcodeGen spec. The `.xcodeproj` is generated and not committed. |
| `Config.xcconfig` | Build settings (team, bundle prefix, server, OIDC). It includes an optional `Local.xcconfig`. |
| `scripts/release.sh`, `ExportOptions.plist` | Local archive checks and manual signed IPA verification. |
| `artwork/AppIcon.svg` | Source for the app icon. Run `scripts/render-icon.sh` to regenerate the PNG. |

### Design notes

- **Save to phone** uses a background `URLSession`
  (`URLSessionConfiguration.background`), so downloads continue while the app
  is suspended. `application(_:handleEventsForBackgroundURLSession:)` is wired
  through `UIApplicationDelegateAdaptor`. Files go to the app's Documents
  directory, which the Files app shows as **On My iPhone › Siphon**
  (`UIFileSharingEnabled`, `LSSupportsOpeningDocumentsInPlace`).
- **Shared settings** live in the App Group `group.xyz.vidur.siphon`. These are
  the server URL and the last-used type, format and quality. If the suite
  can't be opened, each target falls back to its own defaults. The
  extension still has the default server URL from its Info.plist
  (`SiphonDefaultServerURL`).
- **Shared links are cleaned.** For YouTube links, Siphon drops the `t`, `si`
  and `feature` parameters and the fragment, and keeps `v` and `list`. The app and extension
  keep up to 128 recent timestamp hints in the App Group. A `t=` sent to
  MeTube would change the download itself. Links from other sites are sent unchanged.
- **Polling.** `/history` is fetched every 2 s while something is active on
  the server and every 10 s otherwise, and only while the app is in the
  foreground.
- **Auto-save** (off by default) works only while the app is open. It fetches
  items that finished after you turned it on.

## Getting Siphon

### TestFlight (recommended)

1. Ask Vidur for **TestFlight access** and for the **Siphon role** on your
   Centerpoint (Zitadel) account.
2. Install TestFlight, accept the invite, and install Siphon.
3. Open Siphon and tap **Sign in with Centerpoint**.

If you see "Your account doesn't have Siphon access", your account still needs
the role. Ask Vidur for access, then tap **Try Again**.

### Build it yourself (Developer Mode)

Prerequisites: a Mac with Xcode 27, [mise](https://mise.jdx.dev) (or
`brew install xcodegen`), an iPhone running iOS 18 or later, and the Siphon
OIDC client ID (ask Vidur).

1. On the iPhone, turn on **Settings › Privacy & Security › Developer Mode**
   and restart when asked. The option appears after the phone has been
   connected to Xcode once.
2. Copy `Local.xcconfig.example` to `Local.xcconfig` and set
   `SIPHON_OIDC_CLIENT_ID`. If you build with your own Apple account, also set
   `DEVELOPMENT_TEAM`, and set `SIPHON_BUNDLE_PREFIX` to something unique to
   you. Free accounts cannot reuse `xyz.vidur`.
3. Generate the project and open it:
   ```sh
   mise install          # installs xcodegen from mise.toml
   mise exec -- xcodegen generate
   open Siphon.xcodeproj
   ```
4. Select your iPhone and the **Siphon** scheme, then press Run. The first
   time, trust the developer certificate under **Settings › General › VPN &
   Device Management**.

Signing notes:

- A **free Apple ID** (Personal Team) build expires after **7 days**, and you
  can have at most **3** sideloaded apps at once. A paid account's builds last
  **1 year**.
- If signing fails on App Groups or Keychain Sharing, set
  `SIPHON_APP_ENTITLEMENTS =` and `SIPHON_SHARE_ENTITLEMENTS =` (both empty)
  in `Local.xcconfig`. The extension then keeps working with the built-in
  server URL, but it can't see the app's sign-in, so you can't share to
  Siphon.
- The OIDC redirect scheme stays `xyz.vidur.siphon` whatever the bundle
  prefix, because that is the URI registered in Zitadel.

## Using it

- **From the share sheet:** in YouTube, tap **Share › More › Siphon**. In
  Safari, use the share button. The first time, Siphon may be under **More**;
  tap **Edit** there to add it to your favourites. Choose Video or Audio, a
  format and a quality, then tap **Download**. The sheet closes after the
  server accepts the link. Siphon remembers your last choice.
- **In the app:** tap **+** to add a link. Siphon fills in a link from the
  clipboard if there is one. Swipe left on an active download to cancel it.
  Tap a finished item to **Play**, **Save to phone**, **Save to Photos**
  (MP4/MOV video), **Share…**, or **Remove from server**. Removing offers
  "Remove from list" or "Delete file too". A phone icon marks items that are
  already saved on the phone.
- **Video formats:** *iOS Compatible* (the default) produces H.264/AAC MP4
  that Photos can import. *MP4* and *Auto* may give VP9 or AV1, which Photos
  may reject.
- **Settings:** account and sign-out, default options, auto-save, storage
  used on the phone with **Clear local files**, and under *Server (advanced)*
  the server URL with **Test connection**, which shows the MeTube and yt-dlp
  versions.

## Development

```sh
mise exec -- xcodegen generate
xcodebuild test -project Siphon.xcodeproj -scheme Siphon \
  -destination 'platform=iOS Simulator,name=iPhone 17' CODE_SIGNING_ALLOWED=NO
```

The tests cover URL extraction and cleaning, `/history` decoding (nulls,
integers sent as floats, numbers sent as strings, unknown keys, broken items),
`/download/` URL encoding, request encoding, PKCE (including the RFC 7636
test vector), the OIDC request and callback helpers, token expiry and refresh
(including races with the other process), and classification of
401/403/redirect responses.

`SIPHON_*` build settings (in `Config.xcconfig`, which `Local.xcconfig` overrides):

| Setting | Default | Purpose |
| --- | --- | --- |
| `DEVELOPMENT_TEAM` | `2J2LYH5QBS` | Signing team |
| `SIPHON_BUNDLE_PREFIX` | `xyz.vidur` | Bundle IDs `<prefix>.siphon` / `<prefix>.siphon.share`, the App Group and the keychain group |
| `SIPHON_DEFAULT_SERVER_URL` | `https://siphon.vidur.xyz` | Server used unless one is set in Settings |
| `SIPHON_OIDC_ISSUER` | `https://z.vidur.xyz` | OIDC issuer (discovery at `/.well-known/openid-configuration`) |
| `SIPHON_OIDC_CLIENT_ID` | *(empty)* | Zitadel client ID. If empty, Siphon sends requests without a token. |
| `SIPHON_URL_SCHEME` | `xyz.vidur.siphon` | OIDC redirect scheme |

In xcconfig files, `//` starts a comment, so URLs are written as
`https:/$()/host`.

## Continuous delivery

### GitHub Actions

[The iOS workflow](.github/workflows/ios.yml) keeps the **test** check
(displayed as **iOS / test**) on pull requests and pushes to `main`.
One `xcode-27` job generates the project and runs `xcodebuild test`, which
builds Siphon and runs its unit tests on iPhone 17 with iOS 27.2 and Xcode
27.2. New PR commits cancel older runs. Changes confined to `server/`,
`.github/workflows/siphon-mcp.yml`, `artwork/` or the root README skip iOS.
The separate Linux MCP workflow stays on GitHub.

No check rename is needed. If making `test` mandatory for every PR, move
filtering inside the workflow first so skipped workflows don't leave a
required check pending. GitHub queues never spill over to Xcode Cloud.

### Xcode Cloud setup and cutover

Check the existing Siphon workflow in Xcode or App Store Connect before
enabling another one. Its settings are outside Git. **Validate delivery
before merging** because the new GitHub workflow never uploads, regardless
of the old `SIPHON_TESTFLIGHT` variable.

1. In Xcode, open the locally generated `Siphon.xcodeproj` (see Development).
   Under Product → Xcode Cloud, select Siphon, connect `gpdl49/siphon-ios`
   and confirm the shared `Siphon` scheme and the project path at repo root.
   Check the App Store Connect record for `xyz.vidur.siphon`, team
   `2J2LYH5QBS`. Enable automatic signing for the app and
   `xyz.vidur.siphon.share`. Both need App Group `group.xyz.vidur.siphon`
   and Keychain Sharing for `$(AppIdentifierPrefix)xyz.vidur.siphon.shared`.
2. Select Xcode 27.2 and compatible macOS. Set the workflow environment
   variable `SIPHON_OIDC_CLIENT_ID` to the public Zitadel client ID.
   [The post-clone script](ci_scripts/ci_post_clone.sh) installs mise if
   needed, generates the project using the XcodeGen pin in `mise.toml` and
   writes the client ID and `CI_BUILD_NUMBER` to ignored `Local.xcconfig`.
   Check that the next Cloud build number exceeds the latest TestFlight
   build for this version. [Adjust it if necessary](https://developer.apple.com/documentation/xcode/setting-the-next-build-number-for-xcode-cloud-builds/).
3. Configure one **Archive** action for iOS, scheme `Siphon`, Release,
   distribution **TestFlight and App Store**. Use Cloud signing. Add a
   TestFlight internal testing post-action for the intended group. For
   production, select the processed build on the App Store version in
   App Store Connect, complete metadata, submit for review and choose release
   timing. No GitHub API key is needed by Cloud.
4. Run a manual Cloud build from this change first. Confirm post-clone
   generation, signing, matching app and extension build numbers, TestFlight
   processing, sign-in and sharing. Then set **Branch Changes** on `main`
   only, restricted to changes in `Siphon/`, `SiphonShare/`, `Shared/`,
   `ci_scripts/`, `project.yml`, `Config.xcconfig` or `mise.toml`. Disable
   duplicate push and PR triggers. Cloud starts independently of GitHub
   checks, so confirm **test** passed before merging.
5. Leave Test actions off this delivery workflow. Use a separate scheduled
   Cloud workflow for extra destinations or UI tests within the shared
   25 compute hours per month. Unused hours expire monthly.

### Manual signed IPA verification

Until Cloud has an equivalent check of the exported distribution signature
and shared entitlements, use **Actions → iOS → Run workflow** on `main`
only. This exports a signed IPA locally on the runner, checks its SDK,
team, bundle ID, build number and both targets' entitlements, and never
uploads it. It needs GitHub secrets `ASC_KEY_ID`, `ASC_ISSUER_ID` and
`ASC_KEY_P8`, variable `SIPHON_OIDC_CLIENT_ID` and optionally `APPLE_TEAM_ID`.
For local unsigned plist checks after project generation, run
`scripts/release.sh archive verify-unsigned "$PWD/build/Siphon.xcarchive" 1`.

## Troubleshooting

- **"Open Siphon to sign in" in the share sheet.** Open the app and sign in.
  The extension reads the app's session from the shared keychain. If the
  message stays after you sign in, the build is missing the keychain-sharing
  entitlement.
- **"Your account doesn't have Siphon access."** Your Zitadel account needs
  the `siphon` role. Ask Vidur, then tap **Try Again**, which refreshes the
  token so it carries the new role.
- **Sign-in keeps coming back.** The refresh token expired or was revoked, so
  sign in again. Check that the Zitadel app allows refresh tokens
  (`offline_access`) and puts the ID token audience and role claims where
  oauth2-proxy expects them.
- **Siphon doesn't appear in the share sheet.** Scroll the app row to
  **More**, enable Siphon, and reinstall if needed. Siphon shows up only for
  shares that contain a web link or text.
- **"Test connection" fails.** Check the server URL under *Server (advanced)*.
  An "unexpected redirect" usually means the URL is wrong, for example `http`
  instead of `https`, or a missing path prefix.
- **Save to Photos fails.** Photos accepts H.264/HEVC MP4 or MOV. Re-download
  with the *iOS Compatible* format. Allow "Add Photos Only" for Siphon under
  **Settings › Privacy & Security › Photos**.
- **A saved file isn't in Files.** Look under **On My iPhone › Siphon**. Files
  sit directly in that folder, and subfolders from the server are not kept.
- **Downloads stop when the app is closed.** "Save to phone" uses a background
  session, so transfers carry on and finish later. Force-quitting the app from
  the app switcher cancels them; that is how iOS works.
