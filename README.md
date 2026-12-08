<p align="center">
  <img src="public/logo-source.svg" width="112" alt="Nearside logo">
</p>

<h1 align="center">Nearside</h1>

<p align="center">
  An end-to-end encrypted messenger for Android and iOS.<br>
  1:1 chats and groups, with photos, video, voice notes and calls.<br>
  The keys live on the device. The server holds nothing it could read.
</p>

<p align="center">
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-GPLv3-blue.svg" alt="License: GPL v3"></a>
  <img src="https://img.shields.io/badge/platform-Android%20%7C%20iOS-lightgrey" alt="Platform">
  <a href="https://github.com/PanzerPeter/Nearside/actions/workflows/test.yml"><img src="https://github.com/PanzerPeter/Nearside/actions/workflows/test.yml/badge.svg" alt="CI"></a>
</p>

## Why Nearside

![A message is sealed on the sender's phone, stored sealed on the server, and opened on the recipient's phone](assets/message-flow.svg)

**The server holds no message bodies.** Not encrypted at rest: absent. There is
no message column, so search and previews run on a local copy of what this
device decrypted. A conversation is not searchable on a phone that never
loaded it.

**Nobody can look you up.** No directory, no phone number, no search by name.
You connect by scanning a QR code or reading out an eight-character code, and
the scan verifies the contact at the same time.

**Privacy is not a paid tier.** Revenue comes from optional theme packs and
donations. There is no advertising SDK, and a CI test fails if one is added.

**The claims can be checked.** The code is public, the in-app transparency
screen reads the live schema, and two tests enforce the core promises:
`no-plaintext.test.ts` (no message body in an insert payload) and
`no-ads.test.ts` (no ad SDK in the build).

**It is not a Signal replacement**, and the app says so. Metadata is not
encrypted. If you are at serious risk, use Signal.

## Features

| Area | What you get |
| --- | --- |
| **Chats** | Typing indicators, read receipts, replies, reactions, edits, deletion, forwarding, drafts, per-chat mute. A note-to-self vault only you can read. |
| **Disappearing messages** | 5 minutes to a week, set per conversation rather than per person, so one side cannot quietly keep what the other believes is gone. |
| **Sealed exchange** | Ask a question with your own answer attached. Neither side sees the other's answer until both exist, enforced by the database. |
| **In this conversation** | Dates people mentioned and links they sent, each jumping back to its message. Built on the device. |
| **Groups** | One key per room, every message signed; a bad signature shows a warning instead of vanishing. Late joiners read from the moment they joined. `@` mentions complete on the device. |
| **Media** | Photos re-encoded to WebP, which drops EXIF and location. Animated images and video keep their format, with metadata stripped in place. Voice notes up to two minutes. |
| **Stickers** | A personal library, labels encrypted. Every send is a fresh encrypted upload, so the server never learns who sent which sticker to whom. |
| **Calls** | Peer-to-peer voice and video. Encrypted signalling, no call log on the server. A locked phone rings full screen and answers straight into connecting. |
| **Trust and safety** | Safety numbers, verified badge, composer blocked on a key change. Blocking enforced by the database. App lock. Recovery and lock screens stay out of screenshots, and the app is excluded from Android backups. |
| **Everyday** | Up to five accounts per phone. Eight languages. Nine themes, three free. Tablet split view. Built-in QR scanner without Google Play Services. Offline outbox that retries without duplicates. Screen reader support. |

## Encryption

![A twelve-word phrase gives a seed in the Keystore; the seed derives a box key, a signing key and a vault key](assets/key-derivation.svg)

All primitives come from libsodium. `src/lib/sealed-body.ts` is the only place
a message is sealed or opened, and there is no plaintext fallback: sending
throws when a peer has no published key, since a silent downgrade would be
invisible to the sender.

Losing the recovery phrase means losing the history. There is no reset.

[SECURITY.md](SECURITY.md) has the primitives, the threat model and how to
report a vulnerability. [DESIGN.md](DESIGN.md) has the reasoning behind each
decision.

## Where the protection stops

The app shows this list on its own screen too.

| Limit | Detail |
| --- | --- |
| Metadata | The server knows who talks to whom, when, and last-seen times while Online status is on. Names, bios, avatars, group names, reactions and nicknames are encrypted. |
| No forward secrecy | Messages are sealed between long-lived identity keys, so a seed obtained later opens recorded traffic. |
| Rooted phones | A rooted or jailbroken phone can reach the seed. |
| View-once | Deleted from the server after opening, but a modified app or a camera can keep it. |
| Video timestamps | A video keeps its capture time, which is structural. Location and device details are removed. |
| Call addresses | A direct call shows each phone the other's IP. *Always relay calls* hides yours; the TURN relay then sees two addresses, not content. |
| Group removal | Does not take back what someone already has, and the room key is not rotated. Newcomers are kept from older messages by the server, not the cryptography. |
| Blocking in groups | Blocking covers 1:1 chats. In a shared group, their messages still arrive, folded away. |
| Reports | Attaching messages to a report sends them in readable form. The app asks every time. |

## Getting started

Requirements: Node 24 (the Capacitor 9 CLI refuses older) and a Supabase project.

```bash
npm install
cp .env.example .env      # set VITE_SUPABASE_URL and VITE_SUPABASE_ANON_KEY
npm run dev
```

Server setup (schema, storage buckets, `pg_cron`, auth redirect URLs and the
edge functions) is in [supabase/README.md](supabase/README.md). Read it before
touching a live project: migrations are not applied in numeric order, and
`npm run db:verify` is the dry run.

### Platforms

| Platform | Status | Build |
| --- | --- | --- |
| Android | Mature target | SDK 36, JDK 21: `npm run android:sync`, then `./gradlew assembleDebug` in `android/` |
| F-Droid | No push, no theme packs, no closed-source libraries | `scripts/fdroid-prebuild.sh` |
| iOS | Compiles in CI, untested on a real iPhone | macOS, Xcode 15+, CocoaPods. [Sideloading](docs/IOS-SIDELOAD.md) |
| Browser, desktop | Development only: no secure key storage, no local database | `npm run dev`, [Electron](commands.md) |

[docs/BUILDING.md](docs/BUILDING.md) covers signing, the R8 keep rules (a
missing one is a runtime crash, not a build error) and the iOS project.

### Commands

| Command | Purpose |
| --- | --- |
| `npm run dev` / `build` / `preview` | Dev server, production build, preview |
| `npm run test` / `typecheck` / `lint` | Vitest, TypeScript on both configs, ESLint |
| `npm run db:verify` | Replay migrations against `schema.sql` in Docker and diff |
| `npm run db:audit -- '<url>'` | Diff the live database against `schema.sql`, read-only |
| `npm run android:sync` / `ios:sync` | Build the web app into `android/` or `ios/` |
| `npm run electron:install` / `start` / `pack` | Desktop shell |

## Project layout

```
src/
  components/   UI; settings/ holds one file per settings page
  hooks/        useChatThread (the conversation hub), useCall (calls, app-wide)
  lib/          Testable logic: crypto/, sealed-body.ts, message-queries.ts,
                localdb.ts (local SQLite copy), connection.ts, rooms.ts
  lib/call/     Peer connection, encrypted signalling, call state as pure functions
  locales/      Translations, each typed against en so a missing string fails typecheck
supabase/       schema.sql, migrations/, storage/, functions/, verify/
android/        Capacitor shell
ios/            Capacitor shell
electron/       Desktop shell
docs/           Building, appearance, sideloading
```

Themes, motion and elevation are documented in
[docs/APPEARANCE.md](docs/APPEARANCE.md).

## Testing

```bash
npm run test                                  # whole suite
npx vitest run src/lib/outbox.test.ts         # one file
npx vitest run -t 'never puts a message body' # one test by name
```

Vitest runs in Node over `src/**/*.test.ts`, with no DOM by design: logic that
needs a test moves out of components into `src/lib/`. Some tests guard a
decision rather than a function: `no-plaintext` and `no-ads` keep the store
listing true, `elevation` blocks banned shadow classes, and `version` fails
when the six copies of the version number drift.

## Contributing

Issues and pull requests are welcome. For anything large, open an issue first;
this is a solo project, so reviews can be slow.

Before opening a PR:

- `npm run typecheck`, `npm run lint` and `npm run test` pass.
- `BOX_CONTEXT`, `SIGN_CONTEXT` and `VAULT_CONTEXT` in `src/lib/crypto/keys.ts`
  are untouched. Changing one invalidates every existing user's keys.
- A schema change is a new migration **and** the same edit in `schema.sql`.
  `npm run db:verify` fails if only one is made.
- A new per-account cache is cleared in `releaseAccount()`, or it leaks into
  the next account.
- Realtime code keys on the `generation` counter from `lib/connection.ts`
  instead of adding its own reconnect logic.
- Layout uses `--safe-top` / `--safe-bottom`, never `env()` directly.
- A user-visible change has a [CHANGELOG.md](CHANGELOG.md) entry.

Report bugs through the [issue form](.github/ISSUE_TEMPLATE/bug_report.yml). It
asks for the platform and network conditions, because several bugs only show
up on reconnect. Never paste a recovery phrase, key or token into an issue.
Security problems go to a private security advisory; [SECURITY.md](SECURITY.md)
says what is in scope.

## License

[GNU General Public License v3.0](LICENSE). The copyleft is deliberate: a
closed fork would be one whose cryptography nobody can check.
