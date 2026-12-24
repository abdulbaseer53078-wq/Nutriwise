# Kinesis: architecture and roadmap

Status: **the M0–M10 roadmap is agreed, each milestone needs approval to start, and the M1 implementation is complete.** Features first planned for M1 but not built are deferred to later milestones ([M1 below](#m1-reliable-diary-implementation-complete)). As of 24 December 2026 the 467 mobile tests pass locally, the changes are not yet committed and GitHub CI has not validated this version. Android, iOS and HONOR 400 verification is pending for M10 (iOS also needs an iPhone). Describes commit `0a96aa7` plus the M1 work. Anything not listed as implemented is planned. Setup and run steps are in the [README](../README.md) and are not repeated here.

## 1. Scope

A personal nutrition tracker for healthy adults aged 18+, India first. It tracks estimated intake. It does not measure nutritional status, diagnose, or prescribe. Diabetes features and medical devices are outside the initial release.

## 2. Current state

| Area | Implemented | Incomplete or missing |
|---|---|---|
| Backend | `GET /api/v1/health`, `GET /api/v1/foods`, USDA importer | Auth, rate limiting, deployment, HTTPS, logging and monitoring |
| Database | `food`, `food_nutrient` (migration `0001`); 8,291 USDA foods loaded on the development PC | Serving sizes, recipes, data-release version, users |
| Mobile | Today's diary (follows the date), search, portion in grams, quick entry, edit, delete, totals, lists of unreadable entries, input checks | Past days, meals, undo, profile, targets, reports, offline search |
| Local storage | Encrypted SQLite (SQLite3MultipleCiphers), key in secure storage; diary schema version 2; versioned migrations with verified backups; missing-diary protection | Backup restore, export |
| Tests | 5 backend (need PostgreSQL); 467 mobile, on the development PC with real SQLite, temporary databases and a stand-in for secure storage | No on-device or integration tests; Android and iOS builds never run |
| CI | Migrations and pytest; format, analyze and Flutter tests | No APK or iOS build; has not validated the M1 changes, which are not yet committed (24 December 2026) |
| Docs | README, this document, [M1 plan](M1_IMPLEMENTATION_PLAN.md) | |

Open gaps in the code:

1. A diary entry stores only name, grams and nutrients. It does not record the food, source or data release, so it cannot be traced or corrected.
2. Release builds are signed with debug keys. The default API address is plain HTTP, and Dart's HTTP client will send it in clear text.
3. Re-importing food data updates and adds foods but never removes withdrawn ones.
4. Repeated food names appear in search with no way to tell them apart.
5. Android backup is off, but iOS device backup of the diary file and Keychain behaviour have not been checked.
6. Backend tests write to the development database (and clean up after themselves).

## 3. Architecture

```
Phone (Flutter)                                   Server
+------------------------------------+   HTTPS   +---------------------------+
| UI                                 |           | FastAPI modular monolith  |
| Diary, profile, targets, reports   |<--------->|  foods | accounts | sync  |
| Encrypted SQLite (source of truth) |           +-------------+-------------+
| On-device food model (later)       |                         |
| Health Connect / HealthKit (later) |                    PostgreSQL
+------------------------------------+                         ^
                                        offline importers: USDA, approved Indian data
```

### Principles

- **The phone is the source of truth** for personal data. The app works without an account. Sync is opt-in.
- **Personal calculations run on the phone**: totals, targets and reports. They work offline and health data stays local.
- **Unknown is not zero.** A missing nutrient stays missing, and totals show how complete they are.
- **History does not change silently.** An entry keeps a snapshot of its nutrients plus where they came from.
- **Modules, not services.** One backend process and one database. A module or folder is created when its first feature is built.

### Components

| Component | Responsibility |
|---|---|
| Mobile UI | Input, correction, display, accessibility |
| Local store | Profile, diary, custom foods, recipes, targets, sync queue |
| Nutrition calculator | Scaling, recipe totals, daily and period totals, completeness |
| `foods` (server) | Search, food detail, servings, data releases |
| `accounts` (server, later) | Sign-in, tokens, account deletion |
| `sync` (server, later) | Accept changes, return changes since a revision |
| Importers | Load licensed datasets with provenance; run by an operator, not an API |

### Data flows

- **Search and log:** app sends the query → `foods` returns per-100 g values → user chooses a portion → app scales and saves a snapshot locally.
- **Quick entry:** user types values → saved locally. No network.
- **Targets:** profile + versioned reference tables shipped with the app → targets computed and stored with the table version.
- **Reports:** computed from local entries; days with nothing logged are shown as not logged, not as zero intake.
- **Sync (later):** local change → queue → server applies idempotently → other devices pull by revision.
- **Photo (later):** camera → on-device model → ranked candidates → user confirms food and portion → normal log flow. Photos are not uploaded or kept by default.
- **Health platforms (later):** read with per-type consent on the device; shown next to intake, not merged into it.

### Technology

Already in use: Flutter, `http`, `sqlite3`, `flutter_secure_storage`, `crypto`, FastAPI, SQLAlchemy, Alembic, PostgreSQL 18, Docker Compose, GitHub Actions. New dependencies (state management, charts, ML runtime, token library, Redis, task queue) are chosen only in the milestone that needs them, with approval. Nothing currently justifies Redis or a task queue.

## 4. Domain and database model

### Server (PostgreSQL)

| Table | Key fields | When |
|---|---|---|
| `food` | `source`, `source_id`, `name` (exists); add `kind`, `release_id`, `retired_at` | M3 |
| `food_nutrient` | `food_id`, `nutrient`, `amount` per 100 g (exists) | done |
| `data_release` | source, version, licence, import date | M3 |
| `serving` | `food_id`, label, grams | M3 |
| `recipe_ingredient` | recipe food, ingredient food, grams, yield and retention assumptions | M3 |
| `user`, `refresh_token` | identity, hashed credentials or provider id | M5 |
| `sync_record` | user, record UUID, type, payload, revision, deleted flag | M5 |
| `audit_log` | account and data actions, no health values | M5 |

### Device (encrypted SQLite)

| Table | Key fields | When |
|---|---|---|
| `entry` | Version 1: `id`, `day`, `name`, `grams`, `nutrients`. Version 2 adds 17 columns, below | Versions 1 and 2 implemented; several version 2 columns not filled yet (M3, M4, M5) |
| `custom_food`, `favorite` | user-defined foods and shortcuts | M3, in a migration step after version 2 |
| `profile` | age, sex used by the reference tables, height, weight history, activity, goal | M2 |
| `preference` | diet pattern, allergies, dislikes | M2 |
| `target` | nutrient, value or range, reference version, calculated or user-set | M2 |

#### Schema version 2 (implemented)

An additive migration: `entry` is not rebuilt, `day` keeps its name, `id INTEGER PRIMARY KEY` stays the only identifier, and no table is added.

- **Added, `TEXT NOT NULL DEFAULT 'unspecified'`:** `meal`.
- **Added, nullable with default NULL:** `logged_at`, `utc_offset_min` (INTEGER), `origin`, `serving_label`, `serving_qty` (REAL), `serving_grams` (REAL), `per_100g`, `food_source`, `food_source_id`, `food_dataset`, `food_release`, `food_name`, `original`, `created_at`, `updated_at`, `deleted_at`. Those without a type here are TEXT.
- **Index:** `CREATE INDEX entry_day ON entry (day) WHERE deleted_at IS NULL`.
- **Legacy rows:** every value and storage type is preserved, and malformed values are neither rejected nor rewritten. `origin` and `per_100g` stay NULL; nothing is guessed.
- **Not in version 2:** UUIDs or sync identifiers (M5), `custom_food` and `favorite` tables.

**What the app writes today:** `origin` (`food` or `manual`), `logged_at`, `created_at`, `updated_at` (UTC) and `utc_offset_min`; an edit also sets `original` the first time and moves `updated_at`. It does not write `per_100g`, serving or food-source fields. Reads skip deleted rows; a row it cannot read is shown as "Needs attention" and left out of totals, as is a row whose `day` is not a date. Entry handling, validation and [known limitations](M1_IMPLEMENTATION_PLAN.md#known-limitations) are in the [M1 plan, section 4](M1_IMPLEMENTATION_PLAN.md#entry-behaviour-with-version-2-implemented).

Details and migration contract: [M1 plan](M1_IMPLEMENTATION_PLAN.md#3-schema-version-2-and-server-schema).

## 5. API modules

REST under `/api/v1`, described by OpenAPI. Lists use `limit` and `offset` as `foods` does today.

| Module | Endpoints | When |
|---|---|---|
| health | `GET /health` | done |
| foods | `GET /foods` (done), `GET /foods/{id}` | M3 |
| accounts | register or provider sign-in, refresh, sign-out | M5 |
| sync | `POST /sync/changes`, `GET /sync/changes?since=` | M5 |
| data | export (server-held data), delete data, delete account | M6 |

Error responses need one agreed shape before `accounts` is built (M5). Today they are FastAPI's defaults.

## 6. Product modules

| # | Module | Today | Milestone |
|---|---|---|---|
| 1 | Authentication and accounts | none | M5 |
| 2 | Onboarding and profile | none | M2 |
| 3 | Diet preferences, allergies, goals | none | M2 |
| 4 | Food database, Indian foods and recipes | USDA only | M3 |
| 5 | Logging: search, quick entry, photo | search, quick entry, edit, delete | M1, M3, M8 |
| 6 | Portions and calculation | grams only | M1, M3, M8 |
| 7 | Calories and macros | daily totals | M1, M4 |
| 8 | Vitamins, minerals, fibre, sugar, sodium | daily totals | M4 |
| 9 | Personal reference targets | none | M2 |
| 10 | Daily, weekly, monthly reports | today only | M4 |
| 11 | Dashboard and progress | list only | M4 |
| 12 | Offline and sync | offline diary; search needs network | M1, M3, M5 |
| 13 | Privacy, security, data management | local encryption | M5–M7, verified in M10 |
| 14 | AI and health devices | none | M8, M9 |

## 7. Nutrition accuracy and safety

- **References:** ICMR-NIN is the primary source for Indian adults. The 2020 requirements are the latest set confirmed so far; NIN also lists a 2024 report that has not been read. Record which edition each target came from.
- **Energy and macro targets:** the equation, activity factors and goal adjustments must be chosen by a dietitian, with lower limits so the app never suggests an unsafe deficit.
- **Wording:** "estimated intake", "reference value". Never "deficient", "you have", or "you should take". Show upper limits as information, not alarms.
- **Uncertainty:** label each entry's method (measured by user, serving estimate, photo estimate). Photo portions are shown as a range and are always editable.
- **Allergies:** current data has no reliable allergen information. The app may remind, but must not claim a food is safe.
- **Excluded users:** under 18 are blocked at onboarding. State that targets do not apply in pregnancy, lactation or medical conditions, and ask users to consult a professional.

### Dietitian review is required for

Target formulas and limits; reference tables as encoded; recipe yields and nutrient retention; default serving sizes; all goal and report wording; allergy and exclusion handling.

### Licensing checks are required for

| Data | Position |
|---|---|
| USDA FoodData Central | Public domain (CC0). In use |
| IFCT 2017 | Appears to need written NIN permission for use in an app; confirm from the notice itself |
| ICMR-NIN reference values | Reuse terms not checked; values and reuse/licensing review required before M2 |
| Indian Nutrient Databank | No licence found |
| Open Food Facts | ODbL: attribution and share-alike; keep in separate tables |
| Photo model and training images | Check each dataset and model licence for commercial use |

This is engineering research, not legal advice.

## 8. Security and privacy

- **Device:** keep the diary encrypted; never create a new key over an existing database; no health values in logs; decide backup and recovery deliberately.
- **Secure storage (implemented):** `resetOnError: false`, `migrateOnAlgorithmChange: false`, `migrateWithBackup: false`. A reset erases what is stored, and either migration option can delete the diary key when storage or its cipher fails; without the key the diary cannot be read. A storage error must only fail.
- **Diary file (implemented):** a missing or empty diary on an existing installation is refused, never replaced. Schema changes run in one transaction, after a verified backup, under one write lock held from before the backup until commit, and are checked before commit. Migration backups are retained indefinitely for now, with the policy to be revisited at M6. The app never restores or deletes them automatically. Design and limits: [M1 plan, section 4](M1_IMPLEMENTATION_PLAN.md#4-migration-and-backup-design).
- **Not yet verified:** real Android and iOS secure storage, filesystems and database lock behaviour, recovery after a killed process, and power loss.
- **Transport:** HTTPS only in release builds.
- **Server:** input validation, rate limiting, secrets from the environment (the development password in the repository must never reach production), short-lived access tokens with rotating refresh tokens, per-user authorisation on every query, encrypted database and backups.
- **Data rights:** export, in-app account deletion, consent per purpose, data minimisation. Check India's Digital Personal Data Protection Act and Rules and both app stores' health-data policies with a lawyer before release.
- **Supply chain:** pinned dependencies and lockfiles (in place); add dependency alerts.

## 9. Roadmap

Milestones run in this order, and each needs explicit approval to start.

**Device testing comes last (agreed decision).** The system is built, integrated and passes its automated checks first (M1-M9). It is installed and tested on the HONOR 400 in M10. Until then, "done" means automated evidence only; anything that needs a real phone is listed under M10.

Licence requests and finding a dietitian have long lead times: start them now, in parallel, though the dependent work comes later.

### M0. Project skeleton (complete)
Skeleton, CI, USDA food search and an encrypted diary for today.

### M1. Reliable diary (implementation complete)

Implemented: key protection, missing-diary protection, versioned migrations, verified backups, the version 2 schema, new-entry origin and timestamps, editing entries, confirmed deletion, handling of unreadable entries and dates, date refresh, and nutrition input checks.

- **Objective of this checkpoint:** a diary that can be trusted and corrected. Tracing an entry to its source moves to M3.
- **Dependencies:** M0.
- **Testing:** automated tests on the development PC: migration from earlier schemas keeps every entry; editing, deletion, calculation and date tests.
- **Deferred:** food provenance, servings, custom foods, favourites and recents to M3; replacing a wrong food, offline food search and the isolated backend test database to M3; meals and past days to M4; soft deletion and deletion synchronization to M5; the undo and restore interface to M6. [Full list](M1_IMPLEMENTATION_PLAN.md#scope-of-this-checkpoint).
- **Device verification:** Android, iOS and HONOR 400 verification is pending M10.

### M2. Profiles, preferences and targets
- **Objective:** personal reference values, clearly labelled.
- **Features:** onboarding with 18+ check and notices, profile, diet pattern, allergies, goals, targets with manual override.
- **Backend:** none.
- **Mobile:** onboarding, settings, target calculator.
- **Database:** `profile`, `preference`, `target` (device).
- **Dependencies:** M1; dietitian sign-off; the ICMR–NIN reference-value review and the data reuse/licensing review, both completed before M2 begins.
- **Testing:** table-driven cases approved by the dietitian; boundary ages, weights and exclusions.
- **Done when:** every target shows its reference and edition and matches the approved cases.

### M3. Indian foods and recipes
- **Deferred from M1:** food provenance (data releases, food identity on entries, food detail, retiring withdrawn foods, source labels in search), servings, custom foods, favourites and recents. Includes the check that each searched entry names its source and release.
- **Also deferred from M1:** replacing a wrong food in an existing entry, and offline food search: foods stay searchable on the phone without a network, as it is the source of truth.
- **Before backend work:** An isolated backend test database must exist before M3 introduces any backend integration test or development write. Backend tests write to the development database today.
- **Objective:** everyday Indian meals can be found and logged.
- **Features:** Indian ingredients and dishes, household measures (katori, roti, spoon), regional and alternate names, user recipes.
- **Backend:** importer per approved source, aliases, recipe calculation, search ranking.
- **Mobile:** serving picker, recipe builder.
- **Database:** `recipe_ingredient`, aliases, more `serving` rows.
- **Dependencies:** M1; M2 for diet and allergy preferences; broader Indian food database review before M3 starts; written permission or another licensed source.
- **Testing:** import totals against source; recipe maths; a fixed list of common searches with expected results.
- **Done when:** an agreed list of common dishes is found, and a dietitian has checked a sample.

### M4. Dashboard, history and reports
- **Deferred from M1:** meals and past days, including changing an entry's date. Includes the check that a user can log and correct any recent day.
- **Objective:** show intake against targets honestly.
- **Features:** dashboard, history, daily, weekly and monthly views, macro and micronutrient progress, fibre, sugar, sodium, weight trend, completeness indicators.
- **Backend:** none.
- **Mobile:** aggregation queries and charts.
- **Database:** indexes on entry date.
- **Dependencies:** M1, M2; M3 so reports are exercised with Indian foods and recipes.
- **Testing:** aggregation with missing data and unlogged days; accessibility checks; query timing with two years of generated entries.
- **Done when:** figures match hand-calculated fixtures and no unknown value is shown as zero.

### M5. Backend, accounts and optional sync
- **Deferred from M1:** soft deletion of entries and synchronization of deletions.
- **Objective:** a safely hosted service, optional accounts, and no diary loss for users who opt in.
- **Features:** sign-up, sign-in, sign-out; opt-in sync; second device.
- **Backend:** `accounts` and `sync`, rate limiting, error format, container image, deployment, backups, monitoring.
- **Mobile:** optional sign-in screens, token storage, change queue, retries, conflict handling.
- **Database:** `user`, `refresh_token`, `audit_log`, `sync_record`; sync metadata on device.
- **Dependencies:** M1-M4, so synced record types are settled; hosting, sign-in and sync-encryption decisions.
- **Testing:** auth and authorisation tests, abuse limits, restore from backup; offline edits from two simulated devices, repeated and interrupted uploads, deletion propagation, clock skew.
- **Done when:** the app works with and without an account, two simulated devices converge after any tested interruption, and a restore has been rehearsed.

### M6. Export, deletion, privacy and security
- **Deferred from M1:** the interface for undo and for restoring an entry's original version, built on M5's soft deletion.
- **Objective:** users control their data, and the system is hardened.
- **Features:** export, delete everything, in-app account deletion, consent, privacy notice. Revisit how long migration backups are retained.
- **Backend:** `data` module, deletion across server and backups policy, security review, dependency alerts.
- **Mobile:** export and delete screens; release builds refuse plain HTTP; defined device backup behaviour.
- **Database:** deletion cascades, using the tombstones from M5.
- **Dependencies:** M5.
- **Testing:** export completeness, deleted data does not return through sync, authorisation between users, no health values in logs.
- **Done when:** tests prove export and deletion are complete, and no high-severity security finding is open.

### M7. Integration, automated testing and release readiness
- **Objective:** the whole system works together and passes every automated check.
- **Features:** help and attribution screens; app icon and description.
- **Backend:** end-to-end tests against the deployed image, load test.
- **Mobile:** integration tests of the main journeys, accessibility pass, crash reporting with no health data, real release signing, APK build in CI (with the NDK and CMake there), iOS build on a macOS runner.
- **Database:** upgrade tests from every earlier schema version.
- **Dependencies:** M1-M6; approval for any new CI tooling and signing keys.
- **Testing:** full suite in CI from a clean checkout.
- **Done when:** CI is green, builds a signed APK, and no high-severity defect is open. This does not show that the app works on a phone.

### M8. Photo food recognition
- **Objective:** faster logging, never automatic logging.
- **Features:** photo, ranked candidates, user confirms food and portion.
- **Backend:** none, unless model distribution needs it.
- **Mobile:** camera, on-device model, correction screen.
- **Database:** estimate method and confidence on `entry`.
- **Dependencies:** M3, M7; licensed Indian food images; model and runtime choice.
- **Testing:** accuracy and portion error on a held-out Indian meal set, run off-device; low-confidence fallback.
- **Done when:** agreed offline accuracy is met and low confidence falls back to search. Speed and memory are judged in M10.

### M9. Health platforms and wearables
- **Objective:** show activity next to intake.
- **Features:** Health Connect and HealthKit import with per-type consent.
- **Backend:** none by default.
- **Mobile:** platform integrations.
- **Database:** device-side activity records.
- **Dependencies:** M7; a stable core, so no integration starts earlier; store approval for health permissions.
- **Testing:** with simulated platform data: permission denial and withdrawal, duplicate sources.
- **Done when:** automated tests show the app is fully usable with every permission refused. Health Connect availability on the HONOR 400 is checked in M10; HealthKit needs an iPhone and is not covered by it.

### M10. HONOR 400 testing, then beta preparation
- **Objective:** the finished system works on a real phone.
- **Features:** none new; fixes for what testing finds.
- **Backend:** a test environment the phone can reach.
- **Mobile:** install the release build.
- **Database:** verify upgrade from each beta build.
- **Dependencies:** M7 passed, and M8 and M9 complete; phone detected by `adb` (it was not on 22 December 2026); approval for any further SDK downloads (a local build will probably need the NDK and CMake).
- **Testing:** all main journeys; entries survive restart; the diary file is not readable as SQLite; secure key storage; offline use; camera speed and memory; health permissions; battery and accessibility; the diary migration criteria below.
- **Diary migration (version 1 to 2), on the HONOR 400. None of this has been measured yet:**
  - test diaries of 1,000, 20,000 and 50,000 entries, at least five runs per size, reporting the median and the worst result;
  - migration time and normal-open time;
  - peak memory during migration;
  - force-stop during migration, then reopen and recover;
  - behaviour with little free storage;
  - storage used by backups.
- **Provisional target at 20,000 entries:** migration under 10 seconds and under 150 MB of additional peak memory on the HONOR 400. Not yet measured.
- **Done when:** no high-severity defect is open on the device, automated checks still pass after fixes, and legal, dietitian and trademark sign-offs (Amazon has a product called Kinesis) are recorded. Then prepare the closed beta: store account, privacy and health-data declarations, tester plan.

CGM and diabetes features are a separate later phase needing clinical and regulatory review.

## 10. Risks

| Risk | Effect | Response |
|---|---|---|
| No licensed Indian data | Product not useful in India | Request early; decide a fallback before M3 |
| A schema change corrupts or loses entries | Lost diaries | Migration framework with verified backup (in place); exact expected values for every added column |
| Lost phone or uninstall before sync | Lost diary | No real user data before the M10 beta; export (M6) and optional sync (M5) by then |
| Lost encryption key | Diary unreadable | Never overwrite; design recovery with sync |
| Incomplete micronutrients | Misleading totals | Completeness shown everywhere |
| Recipe and portion variation | Large estimation error | Ranges, editing, dietitian review |
| Sync conflicts and deletions | Wrong or returning data | UUIDs, revisions, tombstones, idempotent writes |
| Server sync and end-to-end privacy trade-off | Server can read health data unless encrypted per user | Decide before M5 |
| Regex search, offset paging | Slows as data grows | Trigram index when measured |
| Photo accuracy on mixed Indian meals | Loss of trust | Keep manual flow primary |
| Device testing only at M10 | Native build, encryption, key storage, camera or performance faults surface late and may force rework | Accepted by decision; keep platform code thin and build the APK in CI |

### Development environment gaps

- The phone is not detected over USB (not needed until M10).
- NDK and CMake are not installed locally; a device build in M10 will probably need them.
- No macOS machine or runner for iOS.
- No hosting, domain or store accounts.
- The GitHub repository has not yet been renamed to Kinesis.

## 11. Decisions needing approval

| # | Question | Recommendation |
|---|---|---|
| 1 | Local-first with optional account? | Yes |
| 2 | Sync readable by the server, or end-to-end encrypted? | Decide before M5; end-to-end protects more but complicates recovery |
| 3 | Sign-in method (email, phone OTP, Google and Apple) | Provider sign-in, to avoid storing passwords |
| 4 | Hosting and data region | A region in India |
| 5 | Indian data source, and the fallback if NIN declines | Ask NIN now; needed by M3 |
| 6 | Who reviews nutrition content | Engage a dietitian before M2 |
| 7 | iOS in the first release? | Android beta first, after HONOR 400 testing in M10 |
| 8 | Offline food search | Cache used foods with M3; decide on a bundled set after M3 |
| 9 | Free, paid or ads; this affects data licences | Decide before requesting licences |
| 10 | App ID `com.kinesis.kinesis` | Change to a domain you own before first release |
| 11 | Interface languages | English first; keep text ready for translation |
