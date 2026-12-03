# Agent cookbook: score editing and Cantai vocal copies

For score work, discover capabilities through the installed MCP tools and
`read_documentation`; do not consult a development checkout, handoff, historical
run report or saved score XML for a task-specific answer. Read musical content
from the current score through MCP. File access is reserved for the documented
offline CLI stages below. Source inspection belongs to an explicitly requested
MCP development/debugging task, not ordinary score editing.

For Cantai preparation, start with the [Cantai recipe](#recipe-generateupdate-cantai-vocal-staves-with-optional-anglification).
It uses ordinary editing tools and does not require `run_qml`.
Hosts without MCP resource support can call `read_documentation(topic="cantai")`;
follow `next_offset` until null before editing. The CLI alternative is
`musescore-mcp docs cookbook`.
`read_documentation` accepts `limit` from 1 to 200 lines. If an oversized
request is rejected, retry with `limit=200` and follow `next_offset`; do not
switch to reading development files as a workaround.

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

This is a general workflow. Derive the number of sources and targets, voice
assignments, chord-tone choices, measure ranges and lyric sources from the
**currently open score**. No title, fixed staff layout or expected event count
is assumed. Use ordinary tools; `run_qml` is not required for this workflow.

### 1. Discover the score and create a musical plan

1. Check `ping_musescore` and version compatibility. Read `get_score_metadata`
   and `get_mixer_info`; identify instruments, existing copies and accompaniment.
   Names are clues, not sufficient evidence that a staff is sung.
2. Read `get_voices()` across the **entire requested source
   range**, not a sample of opening measures. With no tick limits it scans the
   whole score. Inspect `maxChordNotes`, `divisiEventCount` and `divisiMeasures`
   for every voice, then read the reported passages with `get_score_range`.
   Start without `per_measure` for a compact census; it still scans the whole
   range. Enable per-measure statistics only for focused follow-up passages.
   Even one chordal event matters. `pitchedEventCount` and `noteCount` differ
   when events contain multiple tones; `hasContent` also includes rests.
   `lyricCount` highlights uneven text coverage but does not establish underlay.
   Read `get_lyrics` for the
   relevant source staves and voices. Use `get_score` only if a full snapshot is
   needed. Keep a before-state for later comparison and playback restoration.
3. Distinguish notated voices from chord divisi. A monophonic line may need one
   target; a chordal line may need several. Inspect every reported divisi
   measure and change of texture; representative sampling is not sufficient.
   **Preserve every source tone unless the user explicitly requests a reduction.**
   Never select just one chord tone to force a smaller target count. A proposed
   reduction must explain the discarded content and obtain the user's choice.
   An empty voice may mean a rest or a shared/unison
   line; do not infer musical intent from absence alone. Ask the user when the
   required singer assignment is ambiguous.
4. Record each target's source staff, source voice, chord-tone/range assignment,
   instrument template, lyric source and intended order. Use appropriate
   single-staff templates such as `soprano`, `alto`, `tenor` or `bass`; do not
   substitute a combined multi-channel template for an individual target.
5. Detect existing prepared copies before inserting anything. For an update,
   decide which existing targets/ranges to replace. Do not add a duplicate set.

Read the actual measure boundaries, including pickups and meter changes. Get
the final exclusive tick from the last metadata measure; never substitute a
constant tick count or calculate duration from nominal meter alone. Staff and
ordinary voice indices are 0-based; voices are 0–3. Measure numbers are 1-based.

### 2. Create and normalize each planned copy

Use the named MCP tools with snake_case parameters. For advanced batches,
`processSequence` uses camelCase actions; obtain exact schemas through
`get_action_schema` rather than guessing names or parameters.

For each target, in planned top-to-bottom order:

1. Call `insert_staff` at its planned position. Immediately call
   `get_score_metadata` again and resolve the current source/destination indices.
   Insertion shifts existing indices. Repeated insertion at the same position
   reverses order. Never reuse indices captured before an insertion or move.
2. Call `copy_range` with the resolved source, destination and desired tick
   range. **Omit `voice`** for native all-voice copy/paste, which preserves ties,
   tuplets and anchored lyric properties. Do this outside `run_qml`.
3. Call `copy_key_signatures` from the same source to the target. Native range
   copy does not reliably transfer the effective key timeline, and a new
   instrument may start in a different key. Verify effective keys at starts and
   changes, not just MIDI pitches or global metadata's staff-0 key field.
4. If the desired source voice is not voice 0, normalize it on the **copy**
   with `swap_voices`. Exchanges require whole-measure boundaries. Use the
   plan's passage ranges when a target changes source voice.
5. Call `extract_voice` on the copy, with the plan's `chord_note` and range.
   Note indices are low to high; verify that order from actual pitches.
   A one-note chord survives either lower/upper divisi choice, allowing unison
   passages. An absent source voice does not fall back to another voice.
   If chord size/order or singer assignment changes, resolve the passages
   explicitly instead of applying one assumed split to the entire score.
6. Call `clear_voice` for the copy's secondary voices 1–3. Native extraction
   can leave replacement rests; a musical-silence comparison does not prove
   those voices are empty. This tool refuses remaining pitched content.
   Verify all secondary voices have `elementCount: 0` and `hasContent: false`.
   Preserve voice 0's ordinary musical rests.

`extract_voice` removes other pitched voices on its target staff and verifies
pitches, spelling, durations, ties and retained lyrics. Apply it only to
designated copies. An invalid note index in a multi-note chord is an error.
Never reconstruct native ties with `newElement` or rebuild the whole line from
MIDI pitches as a shortcut.

### 3. Complete text underlay and optionally adapt pronunciation

Determine whether lyrics are written separately in each source voice or shared
between voices. Choose a lyric source from the current score; neither the
highest staff nor the staff with the most text is automatically correct.

Use `copy_lyrics` only for a musically justified source/destination pairing.
Existing destination verses and melisma spans are protected. The tool copies
onto exact matching chord ticks and reports `unmatched` and `protectedLyrics`.
Inspect those reports with the notes and `get_lyrics`. Independently timed
entries, rests and melismas may explain differences; do not blindly shift a
syllable onto the next note or treat all unmatched ticks as errors.

For anglification, establish the original language and whether the user wants
pronunciation adaptation rather than translation. Infer an unambiguous language
from the actual text, or ask if uncertain. Build and preview mappings from the
syllables present in this score; no previous score's vocabulary is a default.
Use `transform_lyrics` on **copies only**, preferably with `whole_syllable=true`
for exact syllable mappings. Rules are ordered: ensure replacement text cannot
accidentally match a later rule. Preserve punctuation, syllable placement,
verses, melisma lengths and original text. Read back the result. Phonetic
spelling is an approximation; audible Cantai playback is the final check.

### 4. Verify music and set visibility and playback

Call `verify_vocal_copies` before hiding/finalizing targets. Supply a mapping
for **every pitched source voice** from the full-range census, with its current
`src_staff`, `src_voice` and `dst_staves`. Each copy must be monophonic in
voice 0 with secondary voices empty. Omit tick limits for a whole-score check.
For planned source/range changes, verify each complete declared passage.

This compares the union of each source voice's copies against its original
notes: onsets, durations, MIDI pitches, tonal spelling and tie directions.
Duplicated unisons are allowed. Missing/changed/extra tones, polyphonic targets
and nonempty secondary voices fail with a bounded issue list and exact counts.
A successful extract of one chosen chord tone does **not** prove that the
remaining tones are represented in other copies. If verification fails, inspect
and repair the missing assignment; do not silently accept the result.

The verifier covers only declared sources and note onsets in its tick range.
The originals must remain intact. It does not replace checking the source
before-state, lyrics, effective keys or audio. A success with an incomplete
mapping is not verification of the full task.

Compare every target with its planned source events: exact tick positions,
pitches and spelling, durations, ties, lyrics and effective keys. Compare the
original sources and accompaniment with the before-state. Keep independently
notated lyric passages intact. Counts alone do not establish equivalence.

After verification, call `set_staff_visible(visible=false)` on each copy,
then `set_staff_mute(mute=false)`: hiding may auto-mute a staff. Disable the
original choir's playback with `set_staff_mute(mute=true)`, leaving accompaniment
enabled. Retain the previous playback flags; playback changes are not undoable.

**This is not the Mixer Mute button.** `set_staff_mute` changes the staff's
`playbackVoice1-4`, not the audio track's `soloMuteState.mute`. Explicitly mute
the original choir tracks in the Mixer before the final save; leave copies and
accompaniment unmuted. If GUI control is unavailable, ask the user to do this.
Verify saved track mute/solo states by actual part ID. Channel mute values from
`get_mixer_info` do not prove audio-track Mixer Mute state.

### 5. Save and name only the prepared parts

Save a working copy with MuseScore's normal **Save As**, preserving the original
file. **Do not call `writeScore(..., "mscz")` inside `run_qml`**: this path has
failed with an empty file and an application crash. If the normal save cannot
be automated through an approved interface, ask the user to save. A filesystem
copy of an existing saved original can provide an additional backup; it does
not capture unsaved work.

If the user declines computer/GUI control, ask them to perform the save and
Mixer Mute steps. Do not retry using another GUI automation mechanism.

Close the score before the offline naming stage. Part/instrument names may be
read-only in the live API. List the saved parts, resolve the actual IDs of only
the prepared copies, and dry-run the naming command:

```sh
musescore-mcp set-mixer-sound SCORE.mscz --list
musescore-mcp name-choir-parts SCORE.mscz --parts COPY_IDS --dry-run
musescore-mcp name-choir-parts SCORE.mscz --parts COPY_IDS
```

`SCORE.mscz` and `COPY_IDS` are placeholders, not literal arguments. Replace
`COPY_IDS` with the selected IDs separated by spaces. The CLI must be available
on the agent's PATH; do not search a source checkout for a replacement script.
If absent, report the installation gap.

Number names within each voice class only when there are duplicates, ordered
musically from top to bottom. A single soprano copy is `Sopran`; multiple copies
are `Sopran 1`, `Sopran 2`, etc. Apply the same rule to the other voice classes
and abbreviations. Never rename originals or accompaniment. The CLI supports
standard SATB templates, preserves unrelated XML/archive entries and creates a
timestamped `.names-...bak` backup. Check names in score and Mixer after reopen.
Avoid typing names into transient popups using app-wide shortcuts: misplaced
focus can turn the text into notation commands.

### 6. Assign sounds offline and perform final checks

Cantai presets are not selectable through the live plugin API. Save and fully
quit MuseScore before the sound-assignment stage; do not edit an archive still
open in the application. Resolve the saved part IDs again, then use:

```sh
musescore-mcp set-mixer-sound SCORE.mscz --list
musescore-mcp set-mixer-sound SCORE.mscz --set COPY_PART_ID=sopranos --dry-run
musescore-mcp set-mixer-sound SCORE.mscz --set COPY_PART_ID=sopranos
```

Replace the placeholders with actual file/part IDs. Repeat `--set` for all
prepared parts, choosing `sopranos`, `altos`, `tenors` or `basses` according to
the plan. Repeated templates have distinct part IDs. Leave original and
accompaniment sound assignments unchanged. The command creates a `.bak` backup.

Reopen the working copy and check names, Cantai sounds, hidden-copy playback,
original-track Mixer Mute, accompaniment and audible pronunciation. Verify that
offline changes preserved notation, lyrics and unrelated mixer settings. Report
which checks passed and which still require the user; do not call the whole
workflow complete while naming, sound assignment or required saving is pending.

### Recovery and operational limits

- Batches stop at the first failed action. `completedCount`, zero-based
  `failedIndex`, `failedAction`, `skippedCount` and nested receipts describe
  progress. Earlier completed edits remain applied. Inspect before retrying;
  do not replay an entire failed batch and create duplicate targets.
- After a timeout, `outcomeUnknown` means an edit may have executed. Re-read
  the score before deciding whether to repeat it.
- Do not enumerate native QObject wrappers with `Object.keys`. Read specific
  documented properties and return plain JSON data.
- Use one score per plugin session. Fully restart MuseScore after replacing
  QML or changing the target score; reconnect the MCP host after server updates.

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
