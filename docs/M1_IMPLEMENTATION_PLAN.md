# M1: Reliable nutrition diary, implementation plan

Status: **implementation complete** for this checkpoint: key protection, missing-diary protection, migrations and backups (tasks 1 and 2), schema version 2 (task 3), and editing, confirmed deletion, malformed entries and dates, date refresh and nutrition validation (section 4). The rest of the original plan is deliberately deferred to later milestones ([scope](#scope-of-this-checkpoint)). As of 24 December 2026 the 467 mobile tests pass locally, the changes are not yet committed and GitHub CI has not validated this version. Android, iOS and HONOR 400 verification is pending for M10 (iOS also needs an iPhone). Based on commit `0a96aa7` plus this work. Scope and milestone order come from [ARCHITECTURE.md](ARCHITECTURE.md).

## Scope of this checkpoint

Sections 2 to 12 also describe the original, wider M1 design. Where they plan something deferred below, it belongs to the milestone named here.

### Implemented in M1

Key and missing-diary protection; versioned migrations with verified backups; schema version 2; new-entry origin and timestamps; editing; confirmed deletion; unreadable entries and malformed dates; date refresh; nutrition input, server and rescaling checks. Details are in sections 3 and 4.

### Deferred to later milestones

| Feature | Milestone | Original tasks |
|---|---|---|
| Food provenance: data releases, identity kept through to the entry, food detail, retiring withdrawn foods, source labels in search | M3 | 5, 6, part of 9 |
| Servings, custom foods, favourites and recents | M3 | part of 9, 10 |
| Meals and past days, including changing an entry's date | M4 | rest of 8 |
| Replacing a wrong food in an existing entry | M3 | section 6 |
| Offline food search | M3 | section 6 and the original M1 mobile scope |
| Isolated backend test database, before any M3 backend integration test or development write | M3 | 4 |
| Soft deletion and deletion synchronization | M5 | part of 7 |
| Undo and restore interface, built on M5's soft deletion | M6 | rest of 7 |

Each still needs its milestone's approval to start.

### Device verification, pending M10

Nothing has been verified on Android, iOS or the HONOR 400. That verification is pending for M10; iOS also needs an iPhone.

## 1. Current implementation findings

### How an entry travels

```
Search:  SearchScreen -> searchFoods() -> GET /api/v1/foods
         -> Food(name, per100g)                  id, source, source_id are dropped here
         -> PortionDialog(grams) -> scale(per100g, grams) -> Diary.add(now, name, grams, nutrients)
Edit:    EditEntryDialog -> Diary.update(id, changed fields only)
Quick:   QuickEntryDialog -> Diary.add(now, name, null, typed values)
Totals:  DiaryScreen.build -> Diary.entries(today) -> totals() -> amount() for display
```

There are no repository or service classes. Widgets call `Diary` and `searchFoods` directly. The server router queries the database directly.

### What works and should be kept

- Entries store a **snapshot** of consumed nutrients, so re-importing food data does not change history.
- A missing nutrient is absent, not zero, and totals count how many entries had a value.
- The file is encrypted, `Diary.open` fails if SQLite lacks encryption, and a new key is never created over an existing file.
- SQL uses bound parameters. The one interpolated value, the key, is validated as 64 hex characters.

### Problems found

Findings from the review of `0a96aa7`, with their status now.

| # | Finding | Where | Severity | Status |
|---|---|---|---|---|
| F1 | `flutter_secure_storage` 11.2.0 defaults to `resetOnError: true` on Android, which its own documentation says permanently erases stored data on error. The app used the defaults | `main.dart` | **Critical** | Fixed |
| F2 | No schema version. `CREATE TABLE IF NOT EXISTS` cannot change an existing table | `diary.dart` | High | Fixed |
| F3 | No food identity, source or release on an entry; the client discards them | `api.dart`, `diary.dart` | High | Open |
| F4 | No time, meal, created or modified timestamps; integer IDs unsuitable for later sync | `diary.dart` | High | Timestamps added; meal and sync ID open |
| F5 | One malformed `nutrients` value throws inside `build`, so the whole day screen fails | `diary.dart`, `screens.dart` | Medium | Fixed |
| F6 | Database writes in the UI have no error handling; a failed save or delete surfaces as an unhandled exception | `screens.dart` | Medium | Fixed |
| F7 | Delete is immediate and permanent, with no confirmation or undo | `screens.dart` | Medium | Confirmation added; undo open |
| F8 | "Today" is read when the screen rebuilds and again when saving; the screen does not refresh at midnight or on resume | `screens.dart` | Low | Fixed |
| F9 | A portion under 0.5 g is displayed as "0 g" | `screens.dart` | Low | Fixed |
| F10 | Key present but file missing silently created an empty diary | `main.dart` | Low | Fixed: refused when anything shows an earlier installation |
| F11 | The server upserts food values in place, keeps no release, and assigns database IDs that change if rebuilt | `import_usda.py` | Medium | Open |
| F12 | The importer does not record which source nutrient ID was used (for example the energy fallback) | `import_usda.py` | Low | Open |
| F13 | Search shows only the first 20 results and cannot distinguish repeated names | `screens.dart`, `foods.py` | Low | Open |

On iOS the package default keeps the key available when unlocked and not synchronised. The diary file sits in Application Support, which iOS backs up. Restore behaviour has not been tested.

The app has never run on a device, so there are **no known real installations**. Version 0 data is still treated as data that must survive.

## 2. Existing schemas

### Device (encrypted SQLite, `diary.db`, `user_version` 1)

Version 0 is the original diary, written before versioning. It has the same table, so upgrading to version 1 changes only the version number. A new installation starts empty and runs the same step, which creates the table. Version 2 is the next step, at the end of this section.

```sql
CREATE TABLE entry (
  id INTEGER PRIMARY KEY,
  day TEXT NOT NULL,            -- local date YYYY-MM-DD
  name TEXT NOT NULL,
  grams REAL,                   -- NULL for quick entry
  nutrients TEXT NOT NULL       -- JSON, consumed amounts, e.g. {"protein_g": 2.7}
);
```

### Server (PostgreSQL, migration `0001`)

- `food(id, source, source_id, name)`, unique on `(source, source_id)`
- `food_nutrient(food_id, nutrient, amount)`, amounts per 100 g, cascade delete

Nutrient keys carry their unit as a suffix (`_kcal`, `_g`, `_mg`, `_ug`). There are 28 keys.

## 3. Schema version 2 and server schema

### Device, `user_version` 2 (implemented)

An **additive** migration. `entry` is not rebuilt, `day` keeps its name, and `id INTEGER PRIMARY KEY` stays the only identifier. The five columns of version 1 are preserved: `id`, `day`, `name`, `grams`, `nutrients`. Exactly 17 columns and one index are added:

```sql
CREATE TABLE entry (
  id INTEGER PRIMARY KEY,
  day TEXT NOT NULL,
  name TEXT NOT NULL,
  grams REAL,
  nutrients TEXT NOT NULL,
  meal TEXT NOT NULL DEFAULT 'unspecified',
  logged_at TEXT,
  utc_offset_min INTEGER,
  origin TEXT,
  serving_label TEXT,
  serving_qty REAL,
  serving_grams REAL,
  per_100g TEXT,
  food_source TEXT,
  food_source_id TEXT,
  food_dataset TEXT,
  food_release TEXT,
  food_name TEXT,
  original TEXT,
  created_at TEXT,
  updated_at TEXT,
  deleted_at TEXT
);
CREATE INDEX entry_day ON entry (day) WHERE deleted_at IS NULL;
```

Version 2 creates these columns. Which of them the app fills today is listed in section 4; the rest are reserved for later tasks.

| Added column | Type | Default | Meant to hold |
|---|---|---|---|
| `meal` | TEXT, NOT NULL | `'unspecified'` | Meal |
| `logged_at` | TEXT | NULL | Time of logging, UTC |
| `utc_offset_min` | INTEGER | NULL | Offset from UTC at that time |
| `origin` | TEXT | NULL | How the entry was made |
| `serving_label` | TEXT | NULL | Chosen serving |
| `serving_qty` | REAL | NULL | Number of servings |
| `serving_grams` | REAL | NULL | Grams in one serving |
| `per_100g` | TEXT | NULL | Basis for re-portioning |
| `food_source` | TEXT | NULL | Where the food came from |
| `food_source_id` | TEXT | NULL | The source's own ID, never the server's database ID |
| `food_dataset` | TEXT | NULL | Dataset |
| `food_release` | TEXT | NULL | Release |
| `food_name` | TEXT | NULL | The food's name in the source |
| `original` | TEXT | NULL | First saved version, set on the first edit |
| `created_at` | TEXT | NULL | Creation time |
| `updated_at` | TEXT | NULL | Last change |
| `deleted_at` | TEXT | NULL | Soft deletion |

Rules:

- **Legacy values are preserved** with their storage types, including empty names, zero or negative portions and unreadable nutrient JSON. The migration neither rejects nor rewrites them.
- **Nothing is guessed.** Legacy rows get `meal = 'unspecified'` and NULL in the other 16 columns, including `origin` and `per_100g`. Editing rescales a legacy entry from its own stored portion and amounts.
- **No `CHECK` constraints**, foreign keys or unique constraints are added. New input is validated in the app. `origin` is written as `food` or `manual`; the allowed values of `meal` are settled when it is first written.
- **No UUID or sync identifier** in version 2; they are deferred to M5. Until deletion becomes soft (M5), SQLite can reuse the highest `id`.
- **No custom-food or favourite tables** in this migration. They come in M3, in a later step whose design is not yet approved. Recent foods are derived from `entry`.

### Server, migration `0002`

- `data_release(id, source, dataset, version, licence, imported_at)`, unique on `(source, dataset, version)`
- `food.release_id` (nullable until re-imported), `food.retired_at`
- `serving(id, food_id, seq, label, grams CHECK (grams > 0))`

The downloaded USDA files contain serving weights: 7,533 of 7,793 SR Legacy foods and 116 of 498 Foundation foods have at least one. Grams entry stays available for all.

**Retirement must be per dataset.** Foundation and SR Legacy are separate files; retiring "everything not in this import" across the whole source would retire the other dataset.

## 4. Migration and backup design

Implemented in [diary.dart](../mobile/lib/diary.dart), [migration.dart](../mobile/lib/migration.dart), [migration_db.dart](../mobile/lib/migration_db.dart) and [main.dart](../mobile/lib/main.dart). The version 2 step is at the end of this section.

### Installation detection (implemented)

An installation counts as existing if the secure-storage marker `diary_installed` is set or any file name starting `diary.` is present (the diary, a journal, a backup or the `diary.installed` marker).

- **Existing:** `diary.db` must be present and not empty, the key must be readable and the file must hold the diary table. Otherwise the app refuses and changes nothing.
- **New:** a stored key is reused, or 32 random bytes are generated, saved and read back. A key alone does not make an installation existing, because it is saved before the diary.
- **First run:** the diary is built as `new-diary.tmp` and then renamed. Leftovers of an interrupted first run are deleted; they never held entries. Both markers are written after the diary opens.
- **Refusals** show one retry screen. Only the error's type is logged.

On iOS, Keychain items can outlive an uninstall, so a reinstall may be refused because the marker survived. This is untested and has no in-app way out.

### Opening order (implemented)

1. Check the key's format and that the steps are numbered without gaps.
2. Open, confirm SQLite has encryption support and set the key.
3. Refuse a version newer than the app knows.
4. Run `PRAGMA integrity_check`.
5. Require the exact schema of the file's version. An empty version 0 file with a `.v0.bak` beside it is refused.
6. If steps are missing and the diary has a schema, back it up. A new, empty diary needs no backup.
7. Check the contracts, run the missing steps and commit.

### Locking and transaction (implemented)

If steps are missing, `BEGIN IMMEDIATE` runs before step 4, so the checks, the backup, its verification, every step and the commit are one transaction. It takes SQLite's write lock, which protects the whole interval: no other connection can insert, update or delete until the commit or rollback. Other connections can still read for most of it, but in `delete` journal mode they may be blocked briefly during the commit. The app sets no busy timeout, so failing to get the lock refuses the opening at once. A connection still reading at commit time makes the commit fail, and everything rolls back. Every failure closes the connection, which rolls back and releases the lock.

`VACUUM INTO` creates the backup, a logical copy, from a second, read-only connection, because `VACUUM` cannot run inside a transaction. The locked connection then compares the backup with the logical contents of the diary database. The app must never open and close the diary file through ordinary file access while the lock is held: on Android and iOS, closing any handle to a file drops the process's locks on it.

The journal mode is the SQLite default, a rollback journal (`delete`); a test checks it. The same design includes records that are only in a WAL, which is tested too.

### Backups (implemented)

- A backup is a **logical copy** written by SQLite, encrypted with the same key, then flushed to storage. It is not byte for byte: free pages and deleted data are left out. No plaintext copy is written.
- **Verification** compares the backup with the diary database row by row: version, application ID, encoding, every schema object and every row with its storage types, bytes and row numbers. The copy must open read-only with the same key and pass `integrity_check`. A diary with virtual tables is refused. SQLite does not promise to keep the hidden row numbers of a table without an integer primary key; if it changed them, the backup would be refused.
- **Temporary name:** `diary.db.backup-tmp`, then `.backup-tmp.1` and so on.
- **Final name:** `diary.db.v<version>.bak`, then `.bak.1` and so on.
- **A name is taken** if the file or its `-wal`, `-shm` or `-journal` exists. Nothing at a taken name is overwritten or deleted.
- An earlier backup at a taken final name is reused if it matches exactly.
- The copy is verified under the temporary name, renamed, and verified again under its final name. Any failure stops the migration.

### Data checks around a step (implemented)

A step changes the only copy of the old rows, so each table is reduced to one SHA-256 digest before the step and compared after it ([verification.dart](../mobile/lib/verification.dart), using the `crypto` package).

- **Input, in order:** table name; each column name, or a marker for the hidden row number; then per row a marker and each value; then the row count.
- **Framing:** every item is a one-byte tag, an 8-byte length and the bytes. Tags separate `NULL`, integer, real, text and blob. Integers and reals are 8 bytes; text and blobs are their stored bytes.
- A renamed or copied table is hashed under the names it came from, so only its data decides the result.
- **Order:** the hidden row number, an integer primary key, or the primary key of a table without row numbers. A comparison of columns that include none of these is refused, because ordering it would mean sorting every row in memory. A rewritten table must therefore keep such a key.
- SHA-256 is collision-resistant: finding two different inputs with one digest is computationally infeasible, not mathematically impossible.

### Memory

Rows are read one at a time, but each value is held whole, in SQLite and again in the app; the `sqlite3` package offers no chunked read of a value. Memory therefore grows with the largest row. On the development PC (debug test build, peak resident memory above the starting level):

| One blob | Backup comparison, two copies open | Fingerprint |
|---|---|---|
| 20 MB | 79 MB | 51 MB |
| 50 MB | 200 MB | 111 MB |

With 20,000 ordinary entries (28 nutrients each), a migration step that changes nothing, including backup and all checks, took 2.5 to 2.7 s and added 25 to 27 MB (five runs). Nothing has been measured on a phone.

### Migration contracts (implemented)

Each step gives the complete schema of its target version, the schema objects it may change, a `NewTable` (empty, or copied from an existing table) for each table it creates, and a `TableChange` for each table it rewrites (where every old column goes, a condition for every new column, unique columns). Contracts are checked against the declared schemas before the transaction starts.

A step reaches the database only through `MigrationDb.execute`:

- one `CREATE`, `ALTER`, `DROP`, `INSERT`, `UPDATE` or `DELETE` statement at a time;
- SQL containing the word `pragma`, `sqlite3mc` or a NUL character is refused;
- any failed statement fails the step, even if the step catches the error;
- it stops working when the step returns.

The step type rejects `async` and generator functions, and the runner refuses a step that leaves a callback, microtask or timer behind. After each step the runner refuses temporary objects, a changed header, a dropped table, an undeclared schema or data change, lost or altered records, rows in a table declared empty, a new value failing its condition and empty or duplicate identifiers. Before commit it runs `integrity_check` and `foreign_key_check`. Only the runner commits.

### Recovery and limitations

- A failed step rolls the whole transaction back and leaves the old version; the next launch tries again.
- After an interruption SQLite's journal discards the unfinished transaction.
- **Retention:** migration backups are retained indefinitely for now. The retention policy will be revisited at M6.
- **Recovery by the app** is limited to rolling back a failed migration, SQLite's journal recovery and retrying at the next launch. The app never restores or deletes a backup, and has no restore feature. A diary that keeps failing to migrate cannot be opened from the app.
- **Manual recovery** from a backup file has no written or tested procedure, and app-private storage may put the file out of a user's reach.
- **Another writer** is shut out for the whole migration (above). Something else creating files at backup names at the same moment is not guarded against. Tests use second connections in one process on Windows. A temporary audit probe, not part of the test suite, also saw writes from a second Windows process refused. **Lock behaviour on Android and iOS is not verified.**
- **WAL:** the app does not set the journal mode. Comparing with a backup in WAL mode, such as one made by an earlier build, can create `-wal` and `-shm` files beside it.
- **Sidecars** beside `diary.db` itself are left to SQLite. A folder at a backup name blocks the migration.
- **Not verified:** recovery after the process is killed (tests copy the files of an open transaction instead), power loss, and real Android or iOS filesystems.
- **Guards cover programming mistakes, not hostile code.** Work scheduled through `Zone.root`, a port or an outside completer is not seen, though it cannot write through the closed interface.
- **Weak contracts can pass incomplete data.** Conditions are trusted. With one that allows an empty value, a lazy iterable that is never consumed, the step's own `try/catch`, or `UPDATE OR IGNORE` can commit a half-filled column.
- Row numbers are not compared for a rewritten table unless a column keeps them.

### Version 2 step (implemented)

| Part | Declaration |
|---|---|
| `apply` | 17 `ALTER TABLE entry ADD COLUMN` statements, then `CREATE INDEX` |
| `schema` | The `entry` table and index of section 3. The declared text must match what SQLite stores: the version 1 statement with each new column appended, on one line |
| `changes` | `table entry`, `index entry_day` |
| `tables`, `entry`, kept | `id`, `day`, `name`, `grams`, `nutrients`, each to its own name |
| `tables`, `entry`, added | `meal IS 'unspecified'`; `<column> IS NULL` for each of the other 16 |
| `creates` | None |

There is no `INSERT`, `UPDATE` or table copy, so no old cell is rewritten. Tests cover upgrades from versions 0 and 1, a new installation and refusal of an incomplete or data-changing step.

- **From version 1:** `.v1.bak`, then this step.
- **From version 0:** `.v0.bak`, then both steps in one transaction.
- **New installation:** both steps on an empty file, no backup.

### Entry behaviour with version 2 (implemented)

A new entry, from the food search or quick entry, stores:

- `origin`: `food` (picked in the search) or `manual` (numbers typed by the user).
- `logged_at`, `created_at` and `updated_at`: the same moment, in UTC as `2026-01-02T03:04:05.006Z`.
- `utc_offset_min`: the device's offset from UTC at that moment, in minutes.
- `meal`: the default, `unspecified`. Every other new column stays NULL, **including `per_100g`, the serving columns and the food source, dataset and release**. None of that provenance is implemented.

**Creation checks.** `Diary.add` throws, storing nothing, if the portion is negative or not finite, if a nutrient amount is, or if a nutrient is not supported (below). Zero is kept and a missing nutrient stays missing. A failed save keeps the dialog open with a message.

**Editing.** Tapping a readable entry edits its name, its grams (if a portion was recorded), calories, protein, carbohydrate and fat. Only fields the user changed are checked and saved; a blank nutrient becomes unknown.

- New grams (0.1 to 5000) rescale every amount the user did not type, in proportion to the old portion. The edit is refused if calories would then exceed 10,000 kcal, or protein, carbohydrate or fat 1,000 g, or if any amount would not be finite. Other nutrients have no limit.
- A recorded portion of 0 g cannot be rescaled from: the grams change, the amounts stay, and the form says so.
- The first edit copies `name`, `grams` and `nutrients` to `original`. Every edit sets `updated_at`; `created_at` and `logged_at` are left alone.
- A refused or failed edit changes nothing. Deleted or unreadable entries cannot be edited. Nothing in the app shows or restores `original`.

**Deletion.** Delete removes the row, and only after a confirmation, for every entry. A failed delete leaves the row and shows a message. There is no undo.

**Reading.** Only rows with `deleted_at IS NULL` are read. No feature sets `deleted_at`.

**Unreadable entries.** A row is read without changing it. It is unreadable if:

- `name` is not text, or not valid UTF-8 (an empty name is readable and shown as "No name");
- `grams` is neither NULL nor a finite number of zero or more (NULL means no portion was recorded);
- `nutrients` is not a JSON object whose keys end in `_kcal`, `_g`, `_mg` or `_ug` and whose values are finite numbers of zero or more (`{}` means unknown).

Such an entry is marked "Needs attention" with what cannot be read, shows no amounts and is left out of all totals; the screen says how many are left out. It can be deleted after a confirmation. It cannot be repaired in the app.

**Malformed dates.** A `day` that is not the text of a real `YYYY-MM-DD` date belongs to no day. The day screen says how many such entries there are and links to a list showing each with its stored date (text, or bytes in hex). They are in no total, cannot be edited, and can be deleted after a confirmation.

**Date refresh.** The day screen shows the device's current local date. It moves on at the next midnight while the app is in front, and on returning to the app. Flutter reports no clock or time-zone change, so one made while the app stays in front shows at the next rebuild or midnight timer.

**Input.** A decimal point is accepted as usual. A comma is a decimal mark only before one or two digits (`1,5`, `1,50`); `1,500`, two commas or mixed separators are refused with a message, never guessed. `-0` is read as `0`.

**Supported nutrients.** The 28 keys of the backend's USDA importer, listed as `nutrientKeys` in [nutrition.dart](../mobile/lib/nutrition.dart); a test compares the two. Search results keep only these, each checked separately: a negative, non-finite or non-numeric value is unknown, never zero, and the food stays usable. Reading stored entries accepts any name with a known unit suffix, so an older entry is not hidden for holding another nutrient.

**Totals.** Per nutrient, over the readable entries of the day, with "Incomplete: known for x of y entries" when some lack it. A sum too large for a number shows as "Unavailable: numeric overflow". Portions show as whole grams from 10 g, with up to one decimal below that and as "<0.1 g" under 0.1 g; the stored value is unchanged. A very large portion shows in exponent form from 10^21.

### Known limitations

- A new entry has no upper limit on its amounts: a server sending huge but finite values can save more than 10,000 kcal. Limits apply to typed and rescaled values.
- A search response with a literal `NaN` or `Infinity`, or a food name that is not text, fails the whole search.
- Nothing has been verified on a phone, emulator, Android or iOS, including secure storage, file locking, keyboards and date changes.

### Server (deferred to M3)

Alembic `0002` only adds tables and nullable columns. Re-importing fills `release_id` and servings. Downgrade is used in development only.

### Encryption key (implemented)

- `resetOnError: false`, `migrateOnAlgorithmChange: false` and `migrateWithBackup: false`. In `flutter_secure_storage` 11.2.0, a reset erases stored data, and either migration option can delete the diary key when storage or its cipher fails. With all three off, such an error only fails and leaves what is stored untouched; do not turn automatic reset or migration on.
- A read or write error shows the retry screen. It never replaces the key of an existing diary.
- Losing the key still means losing the diary until export (M6) or sync (M5) exists. There is no recovery path in M1.

## 5. Data provenance strategy (deferred to M3)

1. A new entry is **self-contained**: name, consumed nutrients, per-100 g basis, serving and origin are copied at save time. Display and totals never ask the server. Migrated entries keep only what version 1 held.
2. Database updates affect **new** entries only. Re-portioning an old entry uses its own stored basis.
3. The search API adds `dataset` and `release` to each food, and `GET /api/v1/foods/{id}` returns servings. The app accepts responses without them.
4. The importer takes the release version as an explicit argument and records it. Recording the chosen source nutrient ID (F12) is deferred until a second source needs it.
5. The entry screen shows source and release, or "Entered by you", or "Recorded before sources were tracked".
6. Portions are labelled "weighed or typed grams" or "serving estimate". All totals are labelled estimates.

## 6. Editing and deletion design (partly implemented)

This is the target design. What works today is in section 4. Changing meal or date and history are deferred to M4; replacing the food to M3; soft deletion and deletion synchronization to M5; the undo and restore interface, built on that soft deletion, to M6.

| Action | Behaviour | Effect on totals |
|---|---|---|
| Change grams or serving | Recompute from the entry's `per_100g`. Until then, and for legacy entries, amounts rescale from the stored portion (section 4) | That day changes |
| Change meal | Field update | Day total unchanged; meal subtotals change |
| Change date | Date picker, no future dates | Leaves one day, joins the other |
| Correct nutrient values | Edit consumed values; rewrite `per_100g` from them so later portion changes keep the correction; blank means unknown, `0` means zero | That day changes; completeness may change |
| Replace the wrong food | Pick from search; keep ID, date and meal; new snapshot | That day changes |
| Delete | Set `deleted_at`; show Undo | Removed; Undo restores it |

- Before the first change, the current row is saved to `original`, so the user can restore it. Full edit history is not kept.
- History: previous and next day buttons plus a date picker. An empty day reads "Nothing logged", never "0 kcal".
- Editing a custom food or favourite never changes past entries.
- Save and delete failures show a message and keep the form (F6). A bad row is listed with a delete option (F5).
- The screen reloads on resume and after midnight; a new entry goes to the day being viewed (F8).
- Controls have labels and work with screen readers.

Deleted rows stay in the encrypted file until purged (decision 4).

## 7. Nutrition calculation rules

The target rules for M1. Already implemented: unrounded storage, grams-based scaling, counting of unknown values, input limits and comma or point decimals, and editing with rescaling from the stored portion. Servings, and a stored per-100 g basis, are deferred to M3.

1. Stored amounts are unrounded doubles; round only for display.
2. `consumed = per_100g * grams / 100`. `grams = serving_grams * serving_qty` for servings.
3. A day total is the sum over non-deleted entries of that `day`, per nutrient.
4. A missing nutrient is skipped and counted as unknown. A known zero counts as known.
5. Energy comes from the source or the user. It is not derived from macros.
6. No unit conversion happens between keys. A new source must convert to the key's unit at import. Household measures are serving weights, never volume-to-weight guesses.
7. Accepted input: finite and non-negative; portion 0.1 to 5000 g; serving quantity above 0; quick entry up to 10,000 kcal and 1,000 g per macro. Point decimals, or a comma before one or two digits.
8. `day` is fixed when saved. Travelling or changing time zone does not move entries.
9. Grams below 10 show one decimal (F9).

## 8. Security and data preservation

In place:

- Lock, back up, migrate and verify in one transaction (section 4).
- No code path deletes `diary.db`, a backup or the key.
- Secure-storage reset and migration are off (section 4).
- Android backup is off.
- A failed opening logs the error type only.
- One dependency was declared: `crypto`, which was already installed indirectly.

Still to do:

- iOS backup behaviour is decided in M6 and tested on an iPhone when one is available.
- Any future "delete everything" (M6) must also remove backups and temporary copies.

## 9. Test plan

"CI" means it can run in the existing GitHub Actions jobs without a device.

**Current mobile tests: 467**, passing on the development PC (24 December 2026). The changes are not yet committed, so GitHub CI has not validated this version.

| File | Tests | Scope |
|---|---|---|
| [diary_migration_test.dart](../mobile/test/diary_migration_test.dart) | 195 | Upgrade from version 0, backups and sidecars, write lock and concurrent writers, contracts, restricted interface, refusals and rollback, an interrupted transaction |
| [verification_test.dart](../mobile/test/verification_test.dart) | 39 | Row comparison, fingerprint input, ordering keys, large values, cursor failures |
| [open_diary_test.dart](../mobile/test/open_diary_test.dart) | 38 | Key handling, storage options, installation detection, retry screen |
| [widget_test.dart](../mobile/test/widget_test.dart) | 4 | Totals and unknown values, encryption, adding and deleting entries |
| [schema_v2_test.dart](../mobile/test/schema_v2_test.dart) | 32 | Version 2 upgrade, preserved legacy values, refusals |
| [entry_test.dart](../mobile/test/entry_test.dart) | 34 | New-entry metadata, unreadable and deleted rows |
| [edit_test.dart](../mobile/test/edit_test.dart) | 27 | Editing, rescaling, refused and failed edits |
| [undated_test.dart](../mobile/test/undated_test.dart) | 57 | Malformed dates and their list |
| [day_refresh_test.dart](../mobile/test/day_refresh_test.dart) | 9 | Midnight and return to the app |
| [safeguards_test.dart](../mobile/test/safeguards_test.dart) | 32 | Input parsing, supported and older nutrients, server values, limits, overflow, portion display, delete confirmation and failure |

They use the real SQLite library and temporary databases. Secure storage is a stand-in, and a few checks of the restricted interface use a stand-in database.

| Area | Test | CI | Status |
|---|---|---|---|
| Fresh database | Version and table | yes | Done for version 1 |
| Upgrade | Build version 0 with the frozen old SQL, including unicode names and a bad JSON row; migrate; compare every value | yes | Done |
| Upgrade | Empty version 0; running twice; newer version refused unchanged | yes | Newer version and repeat opening done |
| Version 2 | From versions 0 and 1 and a new install: same schema; legacy values and types unchanged; new columns at their defaults; a missing column or index refused | yes | Done |
| Failure | A failing step leaves the old version readable; retry succeeds | yes | Done |
| Interruption | Unfinished transaction recovered from its journal | yes | Done by copying files |
| Interruption | Kill a child process mid-transaction; reopen and migrate | yes | **Not done** |
| Backup | Made before change, encrypted, opens with key; failure prevents migration | yes | Done, including WAL; no read-only filesystem test |
| Data preservation | Daily totals identical before and after migration | yes | Stored values compared; screen totals checked on seeded rows, not before and after an upgrade |
| Key handling | Storage options set; read error, missing key with file, first run | yes | Done |
| Real Keystore and Keychain | Persistence, fault behaviour | no (M10) | Not done |
| Entries | Create, each edit in section 6, restore original, soft delete, undo | yes | Create and value edits done; the rest planned |
| Calculation | Scaling, totals, unknown against zero, rounding, correction then re-portion | yes | Scaling, totals, unknown, limits and overflow done; per-100 g correction planned |
| Servings | Serving times quantity; import of serving weights; invalid weights rejected | yes | Planned |
| Dates | Midnight, month and year ends, leap day, time-zone change, resume | yes | Midnight, resume and date validity done; no device time-zone test |
| Corrupt and duplicate | Bad row does not break the day; double tap saves once | yes | Bad rows and dates done; double tap planned |
| Server | Migration `0002` with existing rows; re-import idempotent; retiring one dataset leaves the other; detail endpoint | yes | Planned |
| Widgets | Add, edit, delete and undo, history, failure messages, accessibility labels | yes | Add, edit, delete and save failures done; the rest planned |

CI does not build an APK (that is M7). Backend tests still write to the development database. An isolated backend test database must exist before M3 introduces any backend integration test or development write.

## 10. Ordered implementation tasks

Each task is one reviewable change and needs authorisation. Unfinished work has moved to the milestones shown.

| # | Task | Status |
|---|---|---|
| 1 | **Key safety:** storage options, injectable key storage, missing-diary protection, open-diary tests | Implemented |
| 2 | **Migration framework:** versioning, verified backup, contracts, integrity checks, failure tests; no schema change | Implemented |
| 3 | **Schema version 2:** the additive migration; `Diary` reads and writes new fields; bad-row handling | Implemented; new-entry fields limited to section 4 |
| 4 | **Test database for the backend** | Deferred to M3, before its backend tests or writes |
| 5 | **Server provenance:** migration `0002`, release argument, servings import, per-dataset retirement | Deferred to M3 |
| 6 | **API and client:** dataset, release, food detail; keep identity through to the saved entry | Deferred to M3 |
| 7 | **Edit, delete with undo, restore original** | Editing done; soft delete deferred to M5; undo and restore to M6 |
| 8 | **Meals, history and date handling** | Date refresh and malformed dates done; meals and past days deferred to M4 |
| 9 | **Serving selection and source labels in search** | Deferred to M3 |
| 10 | **Custom foods, favourites and recents**, including logging them offline, with their own migration step | Deferred to M3 |

Tasks 1 to 3 landed in that order. In M3, task 5 precedes 6 and 9.

## 11. Acceptance criteria

These were written for the original, wider M1; those about deferred features now apply to their milestones. Met so far, in automated tests only: no tested error deletes or replaces the key or database, and a version 0 diary keeps every entry and value on upgrading to version 1. Process kill is untested; the rest are not met.

- A version 0 diary upgrades with every entry, value and daily total preserved.
- A failure or kill at any migration step leaves a readable diary that upgrades on retry.
- No tested error deletes or replaces the key or database.
- Every new entry from search records source, ID, dataset and release.
- Re-importing changed food data alters no existing entry.
- A user can add, edit, re-date, delete and restore entries on any past day, and totals match hand-calculated fixtures.
- Unknown values are never shown as zero.
- All tests marked "yes" pass in CI.

These show correct behaviour on the test platform. Device behaviour is confirmed in M10, with the criteria in [ARCHITECTURE.md](ARCHITECTURE.md#m10-honor-400-testing-then-beta-preparation).

## 12. Risks, deferred work and decisions

### Risks

| Risk | Response |
|---|---|
| Key lost to a platform fault | Reset and migration are off; export and sync later |
| Real Keystore behaviour differs from the stand-in, and is only tested at M10 | Keep storage code minimal; list it in M10 |
| Corruption that passes `integrity_check`, such as wrong values | Value comparison during migration |
| Backups and temporary copies use storage, and backups are retained indefinitely | A failed copy stops the migration; measure storage at M10; revisit retention at M6 |
| Legacy entries have no provenance | Label them honestly |
| M1 is large | Ten separately approved tasks; unfinished ones deferred |

### Deferred, not solved

| Item | When it matters |
|---|---|
| Framework support for exact expected values instead of free conditions; version 2's conditions are exact and need a test that pins them | Before a step that computes values |
| Validation of links in copied tables, and of identifier types; version 2 copies no table | Before a step relies on them |
| A sync identifier for entries | M5 |
| Cleanup of temporary backups; each failed attempt can leave one, the size of the diary | Before real users (M10) |
| Writers other than the app's one connection outside a migration | Before anything besides the app's one connection writes, such as sync (M5) |
| Secure storage and filesystem on real Android and iOS | M10; iOS needs an iPhone |
| Killed-process and power-loss testing | Process kill can run on a PC; power loss needs a device |
| Sidecars beside the diary itself, and those created by checking WAL backups | Before WAL is ever enabled |

### Decisions

| # | Question | Recommendation |
|---|---|---|
| 1 | Do task 1 first, on its own? | Done |
| 2 | Are favourites and custom foods required for M1? The roadmap lists them; the reliability objective does not need them | Decided: deferred to M3 |
| 3 | How long to keep migration backups | Decided: indefinitely for now; revisit at M6 |
| 4 | When to purge deleted entries | Keep until sync design is settled (M5); purge on "delete everything" |
| 5 | Keep only the first version of an edited entry, or full history? | First version only |
| 6 | Meal list | Breakfast, lunch, dinner, snack; ask a dietitian whether more are needed |
