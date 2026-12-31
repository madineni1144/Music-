# iOS beta: what the owner sets up once

The beta is signed and uploaded by `.github/workflows/ios-beta.yml`. Enter secrets in GitHub only, never in chat.

1. **Apple Developer Program** membership (paid, yearly).
2. **App ID** `xyz.madineni.music.performance` with *Sign in with Apple* enabled.
3. **App Store Connect app record** for that bundle ID (needed for TestFlight).
4. **App Store Connect API key** with the Admin role (needed for cloud signing). Download the `.p8` once.
5. **GitHub**, repository Settings, Environments, new environment `beta`; add yourself as required reviewer
   and limit it to tags `ios-beta-*` and `ios-adhoc-*`. In it add:
   - secrets `APPLE_TEAM_ID`, `ASC_KEY_ID`, `ASC_ISSUER_ID`, `ASC_KEY_P8` (the whole file)
   - variable `STAGING_SERVER_URL` (HTTPS; the live server is refused)
6. **Staging backend** from the backend repository's `docs/STAGING_RUNBOOK.md`, with
   `MUSICAPP_APPLE_CLIENT_IDS=xyz.madineni.music.performance` if Sign in with Apple is to work.

## TestFlight (recommended)
Push a tag `ios-beta-1` on the release commit and approve the run. In App Store Connect, TestFlight,
create an *internal* group and add testers (they must be App Store Connect users). Answer the export
compliance question when asked. Internal testing needs no Apple review and has no public link; testers
get an email invitation. The upload is marked internal-only, so it cannot go to external testers or the App Store.

## IPA file (alternative)
Register each iPhone's UDID in the developer account, make this repository private, then push `ios-adhoc-1`.
Download the `MadineniMusic-Beta` artifact from the run and install it with Apple Configurator on a Mac.
Actions minutes for private repositories are billed, and macOS costs more, so billing must work first.

## Notes
- Cloud build machines can create a new development certificate on each run. If Apple reports a
  certificate limit, revoke old certificates created by the API key.
- Testers can still type another server address in the app. Give them only the staging one.
