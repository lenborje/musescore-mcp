# Agent cookbook: score editing and Cantai vocal copies

For Cantai preparation, start with the [Cantai recipe](#recipe-generateupdate-cantai-vocal-staves-with-optional-anglification).
It uses ordinary editing tools and does not require `run_qml`.
Hosts without MCP resource support can call `read_documentation(topic="cantai")`;
follow `next_offset` until null before editing. The CLI alternative is
`musescore-mcp docs cookbook`.

Prefer named tools: `get_voices`, `get_lyrics`, `insert_staff`, `copy_range`,
`copy_key_signatures`, `swap_voices`, `extract_voice`, `clear_voice`,
`copy_lyrics`, `transform_lyrics`, `set_staff_visible`, `set_staff_mute`,
and `get_mixer_info`. Their parameters use snake_case. The JSON examples below
use camelCase **plugin actions**, each passed inside a `processSequence` list;
these action names are not separate MCP tool names. Retrieve precise action
schemas with `get_action_schema(action="copyRange")`.

Sequences stop on error and return `completedCount`, zero-based `failedIndex`,
`failedAction`, `skippedCount`, and the attempted actions' `results`.
Earlier completed actions remain applied; do not blindly retry the entire list.
Responses omit full score summaries unless `includeScore: true` is requested.
Re-read metadata after every staff insertion; never reuse earlier staff indices.

The following reference describes `run_qml`, the optional JavaScript tool with
live access to the open score. Read its contract before using it.

## Contract

- You supply a **function body**. It is executed as:

  ```js
  function (ctx, params, state) { /* your code */ }
  ```

- `ctx` — plugin API facade (see below).
- `params` — whatever the tool call's `params` object contains.
- `state` — an object that **persists across run_qml calls**. Mutate it
  (`state.lastMeasure = 5`), do not reassign it (`state = {}` loses it).
- Your **return value must be JSON-serializable** (plain objects, arrays,
  strings, numbers, booleans, null). Score elements are NOT serializable —
  extract plain data with `ctx.processElement()` before returning.
- Undo-aware engraving edits in the whole run form **one undo step**.
  Exceptions and invalid JSON return values roll those edits back before
  returning `{status: "error", error, consoleLog}`. Nested plugin actions
  share the outer transaction; reads never open/close native commands.
  A committed run is reverted through `processSequence` with `undo`.
- This is not a sandbox. Native writes that bypass MuseScore's undo stack
  (for example mixer settings and `Score.setMetaTag`) cannot be undone by
  this transaction. Do not use them in a run that relies on rollback.
  The ctx dispatcher rejects known non-undoable playback actions, undo,
  and recursive eval before they execute. Do not call native startCmd,
  endCmd, undo or plugin transaction helpers yourself.
- `state` is an ordinary persistent JS object, not score data. Its changes
  survive a failed run; store plain data, not live score wrappers.
- Navigation inside a run updates the plugin's logical cursor; its visible
  range is applied after commit. Selection-based native commands (swap,
  insert/delete) need their actual range prepared by an earlier MCP call
  before `run_qml`. They reject a mismatching native range instead of
  editing a different selection. Direct cursor writes do not need this.
- Errors are your friend: throw early (`throw new Error("no staff 2")`) to
  get a clean rollback instead of returning half-done work.

## ctx reference

| Member | What it is |
|---|---|
| `ctx.score` | The current `Score` object (MuseScore plugin API). |
| `ctx.newCursor()` | Fresh `Cursor` on the current score. |
| `ctx.processCommand({action, params})` | Runs a rollback-safe plugin action in the outer transaction. Converts returned action errors (including nested sequence errors) to exceptions. Undo, recursive eval and non-undoable mixer/playback actions are rejected. Voice exchange attempts one command candidate; failure rolls the whole run back. |
| `ctx.processElement(element)` | Convert a score element to a plain JSON-able description (name, pitch, duration, voice, staffIdx, ...). |
| `ctx.getScoreSummary()` | Full score summary (all staves, all voices, per measure). |
| `ctx.getVoices(params)` | Voice census with staff/range, tick/measure and perMeasure options; errors throw. See ACTIONS.md. |
| `ctx.log(msg)` | Append to `consoleLog` in the response. |

Within the function body you also have access to the plugin's own globals:
`curScore`, `newElement(type)`, `writeScore(score, path, ext)`,
`readScore(path)`, `cmd(actionCode)`, `Qt.quit()`.

## Core patterns

**Cursor read walk** (deterministic, per staff/voice):

```js
var cursor = ctx.newCursor();
cursor.inputStateMode = Cursor.INPUT_STATE_INDEPENDENT;
cursor.staffIdx = 0;         // 0-based
cursor.voice = 0;            // 0-3 ("MuseScore voice 1-4" minus 1)
cursor.rewind(0);            // start of score
for (var i = 0; cursor.segment && i < 100000; i++) {
    var el = cursor.element;
    // el.name is "Chord", "Note", "Rest", "Clef", ... 
    // chords: el.notes[0].pitch (MIDI number)
    if (!cursor.next()) break;
}
```

**Write a note in a specific voice at a position:**

```js
var cursor = ctx.newCursor();
cursor.inputStateMode = Cursor.INPUT_STATE_INDEPENDENT;
cursor.staffIdx = 0;
cursor.voice = 1;
cursor.rewindToFraction(fraction(0, 1920)); // exact segment, including an empty voice
if (!cursor.segment) throw new Error("no target segment");
cursor.setDuration(1, 4);      // quarter
cursor.addNote(64);           // E4; addNote(pitch, true) extends the chord
```

**Measure iteration:** `cursor.nextMeasure()` advances one measure;
`cursor.tick` gives 480 ticks per quarter.

## Known pitfalls (read this — crashes are real)

- **No infinite loops.** Your code runs on MuseScore's GUI thread; a loop
  that never terminates freezes MuseScore unrecoverably. Always bound walks
  (`for (var i = 0; i < 10000 && cursor.next(); i++)`).
- **Do not create ties or barlines with `newElement()`** — creating them via
  the element API without proper anchors is known to crash the layout code
  and can take MuseScore down. Chords, rests, notes, tuplets, text are safe.
- **Never hold element references across `ctx` calls and write to stale
  ones** after structural changes (delete/insert measure, undo). Re-read.
- `curScore` can be null if no score is open — check first and throw.
- **`cursor.addNote(pitch)` at a position that already holds a note REPLACES
  it** (runtime-verified: adding pitch 72 over a C4 replaced it - element
  counts stay flat, only the pitch changed). Use `addNote(pitch, true)` to
  add to the existing chord, or advance the cursor to free space first.
  When verifying your writes, check pitches, not element counts.
- Wrap mutations in the implicit command: you are already inside
  startCmd/endCmd; do NOT call them yourself from run_qml code.
- Score elements in return values serialize as garbage — always map to plain
  data first (see the warning in the Contract section).

## Example 1: extract all lyrics

```js
// Returns [{measure, tick, voice, text, notePitch}]
var cursor = ctx.newCursor();
cursor.inputStateMode = Cursor.INPUT_STATE_INDEPENDENT;
var out = [];
for (var staff = 0; staff < curScore.nstaves; staff++) {
    for (var voice = 0; voice < 4; voice++) {
        cursor.staffIdx = staff;
        cursor.voice = voice;
        cursor.rewind(0);
        for (var i = 0; i < 100000; i++) {
            var el = cursor.element;
            if (el && el.name === "Chord" && el.lyrics && el.lyrics.length > 0) {
                for (var li = 0; li < el.lyrics.length; li++) {
                    out.push({
                        staff: staff,
                        voice: voice,
                        tick: cursor.tick,
                        text: el.lyrics[li].plainText,
                        notePitch: el.notes[0].pitch
                    });
                }
            }
            if (!cursor.next()) break;
        }
    }
}
ctx.log("found " + out.length + " lyrics");
return out;
```

Lyrics hang on chords/rests (`el.lyrics`), not on individual notes.
`plainText` is read-only. Write through the inherited `text` property,
which contains formatted text: `lyric.text = lyric.text.normalize("NFC")`.
This preserves markup while composing decomposed Unicode characters such
as `a` + combining ring into `å` (runtime-verified on MuseScore 4.7.6).
Use `text` rather than `plainText` as the source when preserving formatting.

## Example 2: normalize lyrics without changing formatting

```js
var changed = 0;
for (var staff = 0; staff < ctx.score.nstaves; staff++) {
    for (var voice = 0; voice < 4; voice++) {
        var cursor = ctx.newCursor();
        cursor.inputStateMode = Cursor.INPUT_STATE_INDEPENDENT;
        cursor.staffIdx = staff;
        cursor.voice = voice;
        cursor.rewind(0);
        for (var i = 0; cursor.segment && i < 100000; i++) {
            var el = cursor.element;
            for (var li = 0; el && el.lyrics && li < el.lyrics.length; li++) {
                var lyric = el.lyrics[li];
                var normalized = lyric.text.normalize("NFC");
                if (normalized !== lyric.text) {
                    lyric.text = normalized;
                    changed++;
                }
            }
            if (!cursor.next()) break;
        }
    }
}
return { changed: changed };
```

Metadata is readable via `ctx.score.metaTag("workTitle")` (there is no
`metaTags` object). The native `setMetaTag` method bypasses the undo stack;
it is not covered by the rollback contract and is deliberately not used
as a transactional text-edit example.

## Example 3: piano reduction (simplified merge pattern)

Sketch of a reduction: for each measure, take the first chord of each of two
staves and write a merged chord in the (existing) third staff. Adapt the
selection logic to taste; this demonstrates the read-then-write pattern
that a real reduction needs.

```js
var summary = ctx.getScoreSummary();
if (ctx.score.nstaves < 3) throw new Error("needs two sources and a third target staff");
var result = [];
for (var m = 0; m < summary.measures.length; m++) {
    var measure = summary.measures[m];
    var pitches = [];
    for (var staff = 0; staff < 2; staff++) {
        var read = ctx.newCursor();
        read.inputStateMode = Cursor.INPUT_STATE_INDEPENDENT;
        read.staffIdx = staff;
        read.voice = 0;
        read.rewind(0);
        for (var j = 0; read.segment && read.tick < measure.endTick && j < 100000; j++) {
            var el = read.element;
            if (read.tick >= measure.startTick && el && el.name === "Chord") {
                for (var n = 0; n < el.notes.length; n++) {
                    if (pitches.indexOf(el.notes[n].pitch) < 0) pitches.push(el.notes[n].pitch);
                }
                break;
            }
            if (!read.next()) break;
        }
    }
    if (pitches.length === 0) continue;
    var write = ctx.newCursor();
    write.inputStateMode = Cursor.INPUT_STATE_INDEPENDENT;
    write.staffIdx = 2;
    write.voice = 0;
    write.rewindToFraction(fraction(measure.startTick, 1920));
    if (!write.segment || write.tick !== measure.startTick) throw new Error("no exact target position");
    write.setDuration(measure.durationTicks, 1920); // pickup and time changes included
    write.addNote(pitches[0]);
    for (var p = 1; p < pitches.length; p++) write.addNote(pitches[p], true);
    result.push({ measure: m + 1, pitches: pitches });
}
ctx.log("reduced " + result.length + " measures");
return result;
```

The staff must exist before you write to it (create staves via the
`addInstrument` action if needed). Note the bounded loops everywhere.

## Recipe: generate/update Cantai vocal staves (with optional anglification)

This workflow uses ordinary `processSequence` actions; `run_qml` is not
required. Use native whole-staff copy and then filter the copy with
`extractVoice`. This preserves MuseScore's anchored ties, tuplets and
lyric properties rather than trying to reconstruct them from MIDI pitches.

Prefer the named MCP tools (`insert_staff`, `copy_range`, `swap_voices`,
`extract_voice`, etc.) with snake_case parameters. JSON snippets here are
camelCase **plugin actions** for `processSequence`, not independent MCP tools.
Use `get_action_schema` when constructing a batch. Batches stop on errors but
retain earlier completed edits: inspect `results`, `completedCount` and
`failedIndex` before attempting recovery. Do not retry a whole failed batch.
For focused verification use `get_score_range` (one staff, up to 16 measures).

### 1. Inspect and plan before inserting

Read `getScoreMetadata`, `getMixerInfo`, `getVoices {perMeasure: true}`,
`getScore` and `getLyrics`. Classify sung staves from names and instrument
channels, including combined `Women` / `S A` and `Men` / `T B` staves.
Ask which staves are sung if the evidence is ambiguous. Do not duplicate
an organ or piano accompaniment as a vocal part.

Plan one target for each actual singer, including chord divisi. In
`Advent` (Otto Olsson, 68 measures, scoreEnd 195840), the two choir staves
each contain voices 0 and 1 and all four voices have two-note divisi.
The targets, top to bottom, are S1, S2, A1, A2, T1, T2, B1, B2. Use
`soprano`, `alto`, `tenor`, `bass` instrument templates (two each), not
the combined `women` and `men` templates with multiple playback channels.
`notes` are ordered low to high: choose `chordNote: 1` for the upper
singer, `0` for the lower. Check this order against the actual pitches.

`hasContent` counts rests too. An absent secondary voice does not by
itself mean unison singing: check the notation and musical intent.
`extractVoice` handles a single note in its selected voice as unison:
both divisi targets retain it. It does not infer a different source voice
when the selected voice is empty. Resolve such passages explicitly.

For an update, identify existing copies first; do not blindly insert
another set. Replacing a source range must include all desired measures.

### 2. Insert, copy, normalize and extract each target

Insert targets in planned order at positions `0, 1, 2, ...`. Repeated
insertion at position 0 reverses the order. After **each** insertion,
re-read metadata and update source indices; insertion shifts originals.

For each newly inserted destination `d` and its source `s`:

```json
{"action":"insertStaff","params":{"instrumentId":"soprano","position":0}}
{"action":"getScoreMetadata","params":{}}
{"action":"copyRange","params":{"srcStaff":1,"dstStaff":0,"startTick":0,"endTick":195840}}
{"action":"copyKeySignatures","params":{"srcStaff":1,"dstStaff":0}}
```

The example indices are only for the first target in `Advent`. Use the
current indices for later targets. **Omit `voice` from `copyRange`** to
use native copy/paste; this copies all source voices and preserves ties.
Run this action at top level, outside `run_qml`.

Copy the key signatures explicitly with `copyKeySignatures` after native
copy/paste. Instrument templates can start in C major, and native range
copy does not reliably transfer the source's key-signature timeline.
Matching MIDI pitches alone misses this engraving error: F-sharps then
appear as individual accidentals instead of belonging to the key.
`copyKeySignatures` copies ordinary key changes, preserves pitches and
spelling, and verifies the effective key at measure starts and change
ticks. Generated system headers are layout artifacts and must not be
mistaken for explicit key-change events. Verify each target's effective
keys, including subsequent changes, rather than only the score-level
metadata (which reports staff 0).

If the wanted source voice is not 0, normalize the copied staff:

```json
{"action":"swapVoices","params":{"voice1":0,"voice2":1,"startStaff":0,"endStaff":1,"startTick":0,"endTick":195840}}
```

Then retain only the selected note of voice 0 and remove pitched content
from the other voices on the copy:

```json
{"action":"extractVoice","params":{"staff":0,"chordNote":1}}
{"action":"clearVoice","params":{"staff":0,"voice":1}}
{"action":"clearVoice","params":{"staff":0,"voice":2}}
{"action":"clearVoice","params":{"staff":0,"voice":3}}
{"action":"getVoices","params":{"staff":0}}
```

The cleanup is required: native deletion of secondary-voice chords can
leave replacement rests after `extractVoice` commits. Its musical snapshot
normalizes rests and implicit silence, so that check alone does not prove
an empty secondary voice. `clearVoice` safely refuses any remaining pitched
content. Verify that voices 1-3 all have `elementCount: 0` / `hasContent:
false` before proceeding. Keep voice 0's ordinary musical rests.

`extractVoice` retains a single note even with `chordNote: 1`, so both
divisi singers sing unison passages. It preserves lyrics on both targets
and verifies pitches, spelling, durations, ties and lyrics. It never
creates ties with `newElement`. Only call it on the designated copies:
it deliberately removes notes in other voices from that staff. An invalid chord
index in a multi-note chord is an error and rolls back the action.

### 3. Supply shared lyrics and verify independent passages

Combined choir scores often print common lyrics only once. In `Advent`,
soprano has 146 lyric entries and the other voices have only 7 each,
covering the imitative passage in measures 31-36. After extraction, copy
shared lyrics from the original soprano voice into each target:

```json
{"action":"copyLyrics","params":{"srcStaff":8,"srcVoice":0,"dstStaff":2,"dstVoice":0}}
```

Those example indices assume all eight copies have already been inserted.
If processing targets as they are inserted, re-resolve the source index.
Existing destination verses and their melisma spans are protected.
`copyLyrics` copies only onto chords at the exact source tick; it returns
`unmatched` syllables for missing chord positions and `protectedLyrics`
for syllables skipped inside an existing melisma. Inspect these reports
alongside `getLyrics` and the notes. Neither a missing chord nor a
protected melisma is automatically an error: rests and imitative entries
may intentionally differ. Never shift syllables to the next note blindly.
For more complex underlay, resolve the mapping before declaring success.

Optional anglification is language-dependent. Ask whether to anglify and
which language to use unless already established. Apply `transformLyrics`
only to the copies, then verify with `getLyrics`. Ordered substring rules
can also transform text introduced by earlier rules, so test the actual
output; do not treat a sample rule list as validated pronunciation.
Preserve the original lyrics.

### 4. Hide and set playback flags

After verifying each copy:

```json
{"action":"setStaffVisible","params":{"staff":0,"visible":false}}
{"action":"setStaffMute","params":{"staff":0,"mute":false}}
```

Hiding can auto-mute a staff, so unmute **after** hiding. Once all copies
are verified, mute the original choir staves with `setStaffMute`, leaving
the accompaniment enabled. Read `getMixerInfo` and metadata back to
verify visibility and playback flags. Playback flags are not undoable:
retain their original values for explicit restoration.

**Staff playback flags are not the Mixer Mute button.** `setStaffMute`
changes `playbackVoice1-4`, not the audio track's `soloMuteState.mute`.
On the 2026-12-02 Advent run, both original choir staves had all playback
flags disabled, but Women and Men were still not muted in the Mixer; the
user corrected and saved their Mixer Mute states. Explicitly mute the
original choir tracks in the Mixer before the final save, leaving copies
and accompaniment unmuted. Verify the saved `audiosettings.json` track
states by actual part ID. `getMixerInfo` channel mute values do not prove
the audio track's Mixer Mute state.

### 5. Name copy parts offline, numbering only duplicates

Count the selected copy parts by voice class in their planned top-to-bottom
order. A single copy is `Sopran`, `Alt`, `Tenor` or `Bas`; two or more are
`Sopran 1`, `Sopran 2`, etc. Apply the same rule to every section and to
abbreviations (`S. 1`, `S. 2`, `A. 1`, etc.). Number by intended musical
order, not the order in which IDs were passed on the command line.

MuseScore 4.7's Part/Instrument name properties are read-only in the live
plugin API. Save the score and close it before doing this offline step,
which needs no `run_qml`:

Use MuseScore's normal **Save As** for this save. Do not call
`writeScore(..., "mscz")` inside `run_qml`: on the 2026-12-02 native run it
created an empty file, showed a save error and MuseScore crashed when the
error dialog was dismissed. No musical edits had been made at that point;
session recovery restored the score. A verified filesystem copy of the
existing original was used as backup, and the prepared result was saved
successfully through the normal GUI.

```sh
musescore-mcp set-mixer-sound SCORE.mscz --list
musescore-mcp name-choir-parts SCORE.mscz --parts COPY_ID_1 COPY_ID_2 --dry-run
musescore-mcp name-choir-parts SCORE.mscz --parts COPY_ID_1 COPY_ID_2
```

Use the actual IDs of **only the copies**; originals and accompaniment are
excluded even when they share an instrument class. This command supports
standard soprano/alto/tenor/bass templates. It changes part/track names,
long instrument names and abbreviations together, preserving all other
XML and archive entries, including sound assignments. It creates a separate
`.names-TIMESTAMP.bak` backup. Reopen and verify names in both score and
mixer. `Advent` was verified with `Sopran 1–2`, `Alt 1–2`, `Tenor 1–2`,
`Bas 1–2`; a full score comparison found no musical differences.

Avoid automating the transient Layout-panel naming popup with app-wide
keyboard shortcuts: focus can move into the score and interpret the text
as notation commands. In this session those attempts were undone and
musical contents verified before using the offline route. Hiding staves
also auto-muted mixer tracks; those mixer changes survived undo and were
restored separately. Verify both staff playback flags and saved mixer
solo/mute state after recovering from any such UI mistake.

### 6. Assign Cantai sounds offline

Cantai-Ottetto sound presets are not exposed by the live plugin API.
Save the prepared score, fully quit MuseScore, then run:

```sh
musescore-mcp set-mixer-sound SCORE.mscz --list
musescore-mcp set-mixer-sound SCORE.mscz --set COPY_PART_ID=sopranos
```

Assign altos/tenors/basses to the matching copy parts. Use the actual part
IDs from `--list`; repeated instrument templates create distinct parts.
Do not change the organ. The CLI writes a `.bak` backup. Reopen and
confirm the sound audibly; the historical soprano UID remains unverified.
This offline CLI stage also requires no `run_qml`.

### Verification and operational limits

- Native 1.1.0 workflow passed on Advent (2026-12-02): eight hidden
  copies, native copy/key-signature actions, voice normalization/extraction,
  secondary-voice cleanup and shared lyrics. Original notes and text were
  unchanged. Whole-syllable Swedish pronunciation remapping changed only
  copy lyric text; pitches, spelling, durations, ties, verse numbers and
  melisma lengths were checked. Offline naming and Cantai assignment
  preserved notation and unrelated audio settings. The user confirmed the
  result looked and sounded good, then manually muted Women/Men in the
  Mixer and saved. This remaining manual step is required above; automatic
  Mixer Mute control is not implemented.
- Cantai's installed instrument registry confirmed Ottetto choir UIDs
  Sopranos 50352, Altos 50353, Tenors 50354 and Basses 50355. This verifies
  the previously unverified soprano UID for that installation.

- Native action dispatch passed on `Advent` (2026-11-27): all eight
  hidden targets were created using only ordinary MCP actions, without
  `run_qml`. Native copy, voice exchange, extraction, shared lyrics,
  hiding and playback flags all passed their read-back checks. The source
  notes and lyrics were unchanged; originals were muted and organ playback
  remained enabled. The eight targets had 161/161/149/149/155/155/154/154
  pitched events and 146/146/141/141/141/141/141/141 lyric entries.
  Unmatched syllables were confined to the independently notated imitative
  passage (measures 31-36); own lyrics and melismas were preserved.
  Cantai sound assignment and audible playback are a separate offline
  stage, not established by these notation/playback-flag checks.
- The running MCP server still had its older top-level action schema;
  the new actions were sent through the documented nested `processSequence`
  action, whose entries are dispatched by the updated plugin. Refreshing
  the server connection makes them discoverable as top-level entries too.
- A subsequent native inspection found replacement rests in voice 1 of
  every target (163/163/175/175/168/168/169/169 rests). Ordinary `clearVoice`
  removed them all. A full before/after score comparison confirmed that
  only these secondary-voice rests changed, with lyrics unchanged and
  voices 1-3 empty on all eight targets. Cleanup is therefore an explicit
  required step above, not implied by `extractVoice`'s musical verification.
- The eight `Advent` copies initially retained C major from their
  instrument templates while the originals used one sharp. A live
  `copyKeySignatures` prototype corrected all eight in one undoable run;
  all 168 key-signature symbols (including generated system headers)
  then matched, and score comparison found only the effective key changed.
  Notes, spelling, rhythms, ties and lyrics were preserved. The ordinary
  action is implemented and tested through MCP with eval disabled;
  native dispatch of that newly installed action still requires a plugin
  reload. The recipe now requires it explicitly after native copy.
- The plugin regression models advancing `Cursor.addNote` and the native
  `Lyrics.lyricTicks` property. Earlier tests incorrectly kept the cursor
  at the inserted note and used a nonexistent `Lyrics.ticks` property.
- Do not enumerate native QObject wrappers with `Object.keys`: a read-only
  probe doing this on Score/Cursor terminated MuseScore in this session.
  Read specific documented properties instead.
- Re-read the score after failures. Each editing action is a separate
  undo step; a sequence does not roll back earlier successful actions.
- Fully restart MuseScore after changing installed QML. Refresh the MCP
  server connection after adding action schemas so clients discover them.
- Keep one score per plugin session; save, quit and reopen before changing
  the target score.

## Verification status

Offline regressions execute the actual plugin functions with a native API
model and also exercise a real MCP stdio session through the production
bridge. They cover nested edits, serialization errors, rollback, undo,
multiple staves/voices, exact positions and measure boundaries. This is
not native layout/playback verification. Use `dev/mcp-live-test.py` on
`dev/test-multistaff.musicxml` for the full route to a running MuseScore.
The historical `dev/run-qml-test.py` uses direct WebSocket and only its
single-staff fixture; it does not prove MCP schema or bridge behavior.

Native integration passed on MuseScore **4.7.6** on 2026-11-04 through the
real MCP bridge: all three examples, nested rollback, serialization errors,
a single undo for nested edits, pickup/time changes, and tied voices across
measure boundaries. The piano example's actual target pitches and durations
were checked and the source staves remained unchanged before undo.
