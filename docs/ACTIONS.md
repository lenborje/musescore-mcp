# Action reference

Reference for the plugin actions, as called through the `processSequence`
MCP tool (or one at a time over the WebSocket protocol).

Protocol: every command is `{"action": "<name>", "params": {...}}`. Responses
carry `status: "success"` or `status: "error"`, `pluginVersion`, and a `result`
receipt (or `message` for an uncaught dispatcher exception). Returned action
errors and `success: false` also set the outer error status. MCP tool failures
set `isError: true` and preserve the JSON receipt in text and structured content.

## Batch execution and discovery (1.1)

`processSequence(sequence=[...], includeScore=false)` validates all action
parameters, including nested sequences, before sending the request. Use
`get_action_schema(action="...")` for the precise input schema of one action;
the batch tool deliberately publishes a compact schema. Nesting is limited to 32.

At execution, stop at the first returned or thrown error. `results` retains
attempted actions; `completedCount` counts successful top-level actions;
`failedIndex` is zero-based; `failedAction` names the failed action;
`skippedCount` counts remaining top-level entries. Nested receipts report their
own progress. `sequenceRolledBack: false` means earlier completed edits remain
applied. An individual edit's rollback does not roll back the whole batch.
On failure inspect before retrying; non-undoable playback changes need explicit
restoration. If optional final read-back fails, `readbackError` is reported while
preserving completed action receipts. Validation failures before dispatch report
`dispatched: false` and `completedCount: 0`.

Batch receipts omit `currentScore` by default, and nested navigation receipts
omit selected-element arrays and full summaries. Set `includeScore: true` for
one full final score, or explicitly use `get_score`. `get_cursor_info` also
defaults to compact output; use `verbose=true` for a full score summary.
Explicit `getScore` actions still return their requested full data.

Ordinary Cantai editing has named MCP tools with snake_case parameters;
plugin actions below retain their camelCase wire names. Use
`read_documentation(topic="cantai")` for the workflow, or `topic="actions"`
for this reference. Follow `next_offset` to read subsequent pages.

Conventions:

- `staff` indexes are 0-based; `voice` indexes are 0-3 (MuseScore GUI calls
  them voices 1-4). Exception: `setVoicePlayback` retains its existing
  1-4 voice parameter to match the playbackVoice1-4 API.
- `duration`/`ratio` objects are `{numerator: int, denominator: int}`.
- Ticks: 480 per quarter note.
- Actions that move the cursor report `currentSelection`, including `voice`.
  Within batches, selection receipts are compact and `currentScore` is null;
  standalone WebSocket navigation retains its historical verbose default.

## Score

| Action | Params | Notes |
|---|---|---|
| `getScore` | – | Full analysis via `getScoreSummary`. |
| `getScoreRange` | `staff` (0-based), `startMeasure` (1-based), optional `endMeasure` (inclusive) | One staff and at most 16 measures. Default end = start. Absolute tick, measure and staff/voice indices are preserved. `scope` describes the slice; `numMeasures`/`numStaves` remain whole-score totals. Named MCP tool: `get_score_range(staff, start_measure, end_measure)`. |
| `getScoreMetadata` | – | Pure read: native meta tags and logical measure boundaries. Each measure includes `startTick`, `endTick`, `durationTicks`, nominal time signature and the key in force on staff 0. A pickup retains its shorter actual duration. |
| `syncStateToSelection` | – | Rebuild state from MuseScore's current selection. |
| `getCursorInfo` | `verbose` ("false" to skip score summary) | Current position incl. `voice`. |
| `undo` | – | One undo step. MuseScore 4.7.x registers undo as `action://notation/undo`; the plugin handles this internally. |
| `ping` | – | Returns "pong". Every response envelope carries `pluginVersion`; the server's ping tool adds `serverVersion` and `versionsMatch` - a mismatch means the installed plugin is out of sync with the server (fix: `musescore-mcp install-plugin`, then restart MuseScore). |
| `goToBeginningOfScore` | – | Reset cursor state to score start. |

## Navigation

| Action | Params | Notes |
|---|---|---|
| `goToMeasure` | `measure` (1-based), `voice` (optional, 0-3) | Positions and selects the measure; sets current voice. |
| `goToFinalMeasure` | – | |
| `nextElement` / `prevElement` | `numElements` (optional), `verbose` | Moves in the current voice. Score boundaries return `success: false`; navigation never appends measures. |
| `nextStaff` / `prevStaff` | `verbose` | |
| `selectCurrentMeasure` | – | |
| `selectCustomRange` | `startTick`, `endTick`, `startStaff`, `endStaff`, optional `voice` | Tick and staff ends are exclusive; rejected ranges return an error. |

## Voices

| Action | Params | Notes |
|---|---|---|
| `getVoices` | Optional `staff` OR `startStaff`/`endStaff` (inclusive); `startTick`/`endTick` OR `measure` (1-based); `perMeasure` (bool) | Full-range census per staff/voice: `hasContent`, `elementCount`, `firstMeasure`, `lastMeasure`, `pitchedEventCount`, individual `noteCount`, `restCount`, `maxChordNotes`, `divisiEventCount`, `divisiMeasures` (1-based), and `lyricCount`. A chord is one pitched event with multiple notes. Empty/rest-only voices have `maxChordNotes: 0`. Counts cover every event in the requested range, not a sample. Tick interval is start-inclusive/end-exclusive. `staff` selects one staff; conflicting ranges are rejected. `perMeasure: true` adds `voices[].measures` with measure number, `hasContent`, `elementCount` and the pitch/note/rest/divisi/lyric statistics (except the redundant measure list), including empty measures in the range. Voice visibility is not exposed as a readable flag and is omitted. |
| `swapVoices` | `voice1`, `voice2` (required, 0-3, different); range optional: `measure` (1-based) OR `startTick`+`endTick`; `startStaff` (opt), `endStaff` (opt, exclusive) | Exchanges the content of the two voices (MuseScore's Tools > Voices > Exchange). Default range = the current selection. The range must start/end on whole-measure boundaries: MuseScore exchanges whole measures even for a partial selection, so partial ranges are rejected. Failed command candidates roll back before retrying; verification compares all requested staves and voices. The working code is cached and reported as `swappedVia`. Identical content returns `unchanged: true` without an edit. Inside run_qml only one candidate is attempted, because native transactions have no savepoints. |
| `setVoiceVisibility` | `staff`, `voice` (0-3), `visible` (bool) | Native linked-part voice filtering only. Main scores are unsupported; MuseScore may also reject hiding the last enabled voice. A native `false` is returned as an error and rolled back, never reported as success. This does not hide individual notes as a substitute. |

Voice notes:

- Adding notes/rests/tuplets in a specific voice: pass `voice` (0-3) on
  `addNote`, `addRest`, `addTuplet`, and `goToMeasure`. Without it, the
  current voice (from the last voice-setting action, initially 0) is used.
- `getScore`/`getScoreSummary` walk **all four voices** of every staff;
  every element carries `voice` and `staffIdx`.

## Vocal copy coverage verification

Named tool: `verify_vocal_copies(mappings, start_tick?, end_tick?, max_issues=20)`.
Wire action: `verifyVocalCopies` with `mappings: [{srcStaff, srcVoice, dstStaves}]`,
optional `startTick`/`endTick` and `maxIssues` (1–100). The named tool mapping
keys are `src_staff`, `src_voice`, `dst_staves`. Limits: 1–64 mappings and
1–64 destinations per mapping. Source voice pairs and destination staves must
be unique; source staves cannot be destinations. All indices are current,
0-based values resolved after insertions/reordering.

This read-only check compares note onsets in the start-inclusive/end-exclusive
range (default entire score). Every note of a declared source voice must appear
in the union of its copy staves' voice 0, with exact tick, duration, pitch, tonal
pitch class and tie-back/tie-forward flags. Duplicated unisons are allowed.
Targets must be monophonic, with voices 1–3 entirely empty, including rests.
No native edit transaction is opened and selection/playback remain unchanged.
A voice scan is bounded to 100000 segments.

The result has `success`, `startTick`, `endTick`, per-mapping summaries,
`missingNoteCount`, `unexpectedNoteCount`, total `issueCount`, bounded `issues`
and `issuesTruncated`. Each summary includes source/target note counts,
`nonMonophonicEventCount`, `secondaryElementCount` and `passed`. Missing notes
are `missingSourceNote`; altered/extra notes are `unexpectedOrChangedNote`.
Polyphonic copies and nonempty secondary voices are also issues. Failed
verification sets MCP `isError: true` while preserving the report.
An empty declared source voice produces `emptySourceVoice`, not a vacuous pass.

This is scoped coverage, not an immutable baseline: only explicitly mapped
source voices are checked, and they must still contain the original music.
It does not check lyrics (which can intentionally be shared/anglified), keys,
original-before/after equivalence, or sound/Mixer settings. Use the complete
`getVoices` census to include every pitched source voice and inspect every
`divisiMeasures` entry. Do not drop a chord tone merely to reduce target count.

## Chord symbols (Harmony)

`getScore` includes `harmonies: []` in each measure, separate from the
existing note/rest `elements` and `numElements`. Each symbol has `name:
"Harmony"`, `text` (MuseScore's editable text), `harmonyType` (0 standard,
1 Roman numeral, 2 Nashville), `staffIdx`, `voice`, absolute `startTick`,
1-based `measure`, and `index` (0-based among Harmony annotations on the
same segment and track). Segment annotations are scanned once, so symbols
are included even where staff 0 has no note, without duplication per voice.

| Action | Params | Notes |
|---|---|---|
| `getHarmonies` | `staff`, `startTick`, `endTick` (all optional) | Returns `{success, harmonies}`; tick interval is start-inclusive, end-exclusive. Reads inscribed symbols, without inferring chords from notes. |
| `setHarmony` | `staff`, `startTick`, `text` (required); `voice` (default 0), `harmonyType`, `index` (optional) | Updates an existing symbol at the exact staff/voice/tick, or creates one if absent. New symbols require an existing chord/rest at that exact position; never silently snaps to a later note. Multiple symbols at the same position require `index` from the reader. Omitting `harmonyType` preserves the existing type; new symbols default to standard. Returns `{success, created, harmony}`. One undo step; exceptions roll back. |

Example through `processSequence`:

```json
{"sequence": [
  {"action": "getHarmonies", "params": {"staff": 0}},
  {"action": "setHarmony", "params": {"staff": 0, "startTick": 480, "text": "C7/E"}}
]}
```

The symbol text is interpreted by MuseScore's own Harmony parser and chord
style. It may normalize the representation. This action does not change
notes, and does not support deleting symbols or fretboard-diagram children.

## Notes & measures

| Action | Params | Notes |
|---|---|---|
| `addNote` | `pitch` (MIDI), `duration`, `advanceCursorAfterAction` (bool), `voice` (opt) | |
| `addRest` | `duration`, `advanceCursorAfterAction` (bool), `voice` (opt) | |
| `addTuplet` | `ratio`, `duration`, `advanceCursorAfterAction` (bool), `voice` (opt) | |
| `insertMeasure` | – | At current position. |
| `appendMeasure` | `count` | |
| `deleteSelection` | Optional `measure` (1-based; otherwise current selection) | Prepares a resolved native range and verifies the complete score summary before/after, including replacements by rests. Reports `deleted: true/false`; a dispatched no-op is not claimed as a deletion. |
| `setTimeSignature` | `numerator`, `denominator` | |
| `setTempo` | `bpm` (>0, at most 1000) | Creates/updates TempoText at the current position/staff; BPM is quarter notes per minute, independent of the displayed time signature. |

## Staves & instruments

| Action | Params | Notes |
|---|---|---|
| `addInstrument` | `instrumentId` | Appends a part (staff at the end). |
| `insertStaff` | `instrumentId`, optional `position` (0-based, default end) | Appends the part, then moves the new staff to `position` via native `moveStaves` (on builds where `insertPart` ignores the index). Verifies the part at `position` carries the instrument; one undo step. |
| `moveStaves` | `from` (int or int[]), `toStaff`, optional `insertMode` (0 = before, 1 = after; default 0) | Native `moveStaves`. Verifies staff count and part/track consistency; returns `before`/`after` order. |
| `setStaffVisible` | `staff`, `visible` (bool) | Notation visibility of a whole staff (not playback). Read-back verified; undo-aware. |
| `clearVoice` | `staff`, `voice` (0-3), optional `startTick`/`endTick` (default whole score) | Deletes all rests in that voice/range (the cleanup after normalizing a staff into voice 0 with `swapVoices`). Refuses to delete pitched content. Verified by re-walking the voice; one undo step. |
| `copyRange` | `dstStaff` (required), optional `srcStaff`, `startTick`, `endTick` (default: current selection), optional `voice` (0-3), optional `chordNote` (0-based, requires `voice`) | Without `voice`: native copy/paste of one staff's tick range onto `dstStaff`, replacing the same range there - copies notes, rests, lyrics and in-range annotations; verified by per-voice snapshots; top level only (re-selects between copy and paste). With `voice`: element-wise copy of that single voice only (notes/rests/lyrics) - the voice index is preserved (source voice 2 lands in voice 2 of the target), normalization into voice 0 therefore requires `swapVoices`; also works inside `run_qml`. Single-voice copying does not recreate ties/tuplets and may fail verification on such material; use native whole-staff copy to preserve them. Formatted lyric text, verse, syllabic and melisma ticks are preserved. With `chordNote`: only that note of each chord is copied (chords split one note per target staff; lyrics ride on `chordNote` 0; positions beyond a chord's size become rests). Verified against a chord-filtered source snapshot. |
| `extractVoice` | `staff`, optional `chordNote` (default 0), `startTick`/`endTick` | Filters an existing native staff copy: keep voice 0 and one note per chord, remove voices 1-3. Normalize the intended voice with `swapVoices` first. A single note is retained for every divisi target (unison). Retains native tie/tuplet anchors and all voice-0 lyrics; verifies the resulting pitches, spelling, ties, rhythm and lyrics. Pitched content in other voices on this staff is deliberately removed. Native deletion can leave replacement rests: follow with `clearVoice` on voices 1-3 and verify zero element counts with `getVoices`. One undo step. |
| `copyKeySignatures` | `srcStaff`, `dstStaff` | Copies the whole timeline of ordinary key signatures (-7 to +7) to one staff without transposing or respelling notes. Replaces destination explicit keys and the initial generated default. Generated system headers are regenerated by layout. Verifies effective keys at measure starts and source key-change ticks, plus unchanged pitches, spelling, rhythm, ties and lyrics in all destination voices. One undo step. Use after native `copyRange` for a new Cantai staff. |
| `copyLyrics` | `srcStaff`, `dstStaff`, optional `srcVoice`/`dstVoice` (default 0) | Copies formatted lyrics, verses, syllabic and `lyricTicks` onto exact destination chord ticks. Preserves existing destination verses and melisma spans (including the final melisma note). Reports `copied`, `existing`, `unmatched` (missing chord positions), `protectedLyrics` (protected melismas). Does not infer rhythmic text alignment. One undo step. |
| `setStaffMute` | `staff`, `mute` (bool) | Sets all four staff playback flags to `!mute`; does not change notation visibility or the audio track Mixer Mute state (`soloMuteState.mute`). Returns `previousPlayback` (voice 1-4) for explicit restoration and `undoable: false`. Unmute enables all four voices. Rejected inside run_qml. For Cantai also mute original choir tracks in the Mixer and verify saved track states. |
| `setInstrumentSound` | `staff`, `instrumentId` | Real implementation: replaces the part's instrument with a fresh copy from the local instrument templates (`Score.replaceInstrument`). **Side effect that fixes localized mixer names**: the mixer track name (`trackName` in the file format) is re-created from the template, so tracks inherited from another user's language are renamed to the local equivalent. Pass the SAME instrumentId to only refresh the names (notes and sound kept); a different id changes transposition/clef/playback too. Verified on 4.7.5 with a downloaded Russian-language score: the new name appears in the Mixer only after the score is closed and reopened (saving first) - not live, and not on Mixer reopen. |
| `getMixerInfo` | – | Reads the full mixer state: per part - `partName`, `longName`, `instrumentId`, staff range, all instruments with their channels (`name`, `midiProgram`, `midiBank`, `volume`, `pan`, `chorus`, `reverb`, `mute`) and the per-staff `playbackVoice1-4` flags. |
| `setChannelProperties` | `staff`, optional `channel` (default 0), optional `volume`, `pan`, `chorus`, `reverb`, `midiProgram`, `midiBank` | Sets the given channel (mixer strip) properties on the part that owns the staff. Only provided fields are written. Ranges: `volume`/`pan`/`midiProgram`/`midiBank` 0-127 (MIDI scale), `chorus`/`reverb` 0-100. Writability verified empirically on 4.7.5: these six properties persist in the score. **NOT undoable**: MuseScore does not register mixer channel changes in the edit history (verified: `undo` leaves the new value in place), so restore by writing the original value back explicitly. `Channel.name` and `Channel.mute` are read-only in the plugin API and mixer `solo` is not exposed at all - none of these can be set. The Mixer UI may not refresh live (same reload quirk as the track names); the values persist on save. |
| `setVoicePlayback` | `staff`, `voice` (1-4), `play` (bool) | Enables or disables playback for one voice of a staff (the `Staff.playbackVoice1-4` flags - the Mixer's per-voice strips). Writability verified on 4.7.5; the value persists in the score. As with the channel properties, treat the change as not undoable and restore by writing the original value back. The Mixer UI's live refresh has not been verified. |

## Lyrics

Lyrics hang on chords/rests (`element.lyrics`), one entry per verse line.

| Action | Params | Notes |
|---|---|---|
| `getLyrics` | optional `staff` OR `startStaff`/`endStaff` (inclusive), optional `startTick`/`endTick` | Returns `lyrics: [{staff, voice, tick, measure, index, text, verse}]`. |
| `setLyric` | `staff`, `tick`, `text` (required), optional `voice` (default 0), `index` (default 0) | Overwrites an existing syllable at an exact position. Create new syllables via `copyLyrics` or `copyRange`; this action refuses positions without an existing lyric. |
| `transformLyrics` | `rules` (required, ordered `[[from, to], ...]`), optional `wholeSyllable` (bool, default false), optional staff/tick range | Applies the rules to every syllable in range - the declarative form of a pronunciation remapping (e.g. Swedish to Cantai-friendly English). Substring mode is case-sensitive and applied in rule order; `wholeSyllable: true` fires a rule only when the entire syllable equals `from` (case-insensitive, original first-letter case kept). One undo step; returns `changed` and up to 20 `samples`. |

## "System": two meanings, two action groups

MuseScore's terminology is ambiguous here; this catalogue keeps them apart:

1. **Instrument system** - an instrument running unbroken through the score, possibly switching staves via "Byt instrument" (InstrumentChange) elements. Layout has nothing to do with it.
2. **Layout system (ackolad)** - one line of staves in the page layout, controlled by layout breaks.

| Action | Params | Notes |
|---|---|---|
| `getInstrumentChanges` | optional staff/tick range | Lists InstrumentChange elements: `[{staff, tick, measure, instrumentId, text}]`. |
| `setInstrumentChange` | `staff`, `tick`, `instrumentId` (empty string removes) | Places/replaces/removes the instrument change at an exact position (instrument sense of "system"). The instrument object is reused from a part already using that `instrumentId`. Verified by read-back; one undo step. |
| `getLayoutBreaks` | - | Lists layout breaks: `[{measure, startTick, type}]` (`type` 0=page, 1=line/system, 2=section, 3=none). |
| `setLayoutBreak` | `measure` (1-based), `type` (`page`/`line`/`system`/`section`/`none`) | Sets/replaces/clears the layout break on a measure (ackolad sense of "system" - where a new system line starts). Verified by read-back; one undo step. |

## Sequencing

`processSequence` takes `sequence`: an array of `{action, params}`.
Every action in the tables above is available through the MCP schema and
plugin whitelist. Nested `processSequence` is supported (maximum depth 32).
`runCode` is deliberately excluded: use the top-level `run_qml` tool.
The schema and whitelist are compared in the automated MCP regression.

Selection-based native commands require a resolved selection before their
edit transaction. When using them through `run_qml`, prepare that range
with an earlier `processSequence` call. Native MuseScore defers range
updates made during an edit; the plugin rejects a mismatching native
range and uses logical cursor state for nested cursor writes.

Returns the state after the last action plus a full score summary.
The additive `results` array contains each action's return value in sequence
order, including filtered `getHarmonies` results.

Undo semantics: each undo-aware editing action is its own undo step.
Navigation/reads create no steps. Mixer/playback properties are not
undoable and must be restored by writing their original values. A sequence
that fails halfway leaves earlier editing actions committed. Historically,
actions returning an error object do not stop the sequence; thrown errors
stop it. Inspect `results` as well as the outer transport envelope.
An atomic batch (one undo step for the whole sequence) is a known
follow-up.

## Direct tool (not in processSequence)

- `run_qml {code, params}` — executes JavaScript in the plugin. Opt-in:
  set `property allowEval: true` in `musescore-mcp-plugin.qml` and fully restart
  MuseScore, then launch the plugin (or install with `musescore-mcp install-plugin --allow-eval`).
  See `docs/AGENT-COOKBOOK.md`.

For a custom MuseScore plugin folder, add `--plugin-dir "PATH"` to
`install-plugin` and `doctor`, or set `MUSESCORE_MCP_PLUGIN_DIR`.
Use the same folder and `--allow-eval` choice when reinstalling/upgrading;
reinstallation without `--allow-eval` disables `run_qml`. See
`docs/INSTALL-PROMPT.md` for macOS, Linux and Windows instructions.

The docs are also exposed as MCP resources by the server
(`docs://actions`, `docs://agent-cookbook`, `docs://install-prompt`) and
printable without a repo checkout via `musescore-mcp docs <name>`.

Note: there is deliberately no native score-file export action. Plugin-side file
writes have not provided a reliable export path on the tested MuseScore
4.7.x releases, and the server is a pure bridge — all
score data travels as JSON over the WebSocket. The read-only JSON snapshot
artifact below is written by Python after the data has crossed that bridge.

## Score Snapshot 0.1 read integration

`export_score_snapshot(path="/explicit/new-snapshot.json")` reads the open
score and writes a new local JSON artifact for music21-mcp 0.2.0. It never
calls `writeScore`, changes selection or starts an undo command. The target
directory must exist; existing files and symlinks are refused.

Pass the returned `path` directly to music21-mcp's `document_open_snapshot`.
The receipt contains `snapshot_id`, `source` (including content checksum and
exporter version), `pitch_basis`, `coverage`, `warnings` and event/tone counts.
The LLM should not rewrite or copy the event payload. The wire action
`getScoreSnapshot {}` returns the unsealed payload for advanced clients;
the named tool validates it, assigns snapshot identity and computes the digest.

Times are rational quarter-note units, read from native fractions. Every
chord tone retains concert spelling (`tpc1`), octave and ties. Lyrics retain
plain text, 1-based verse, syllabic type and rational melisma extent. Nested
tuplet ratios and actual/notated duration are separate. The schema and its
Python validators ship in `musescore_mcp/score-snapshot.schema.json` and
`score_snapshot.py`. Do not reuse the lossy legacy score summary as a snapshot.

This first version uses sounding pitches and explicit 0-based voice strings.
Printed measure labels, keys, clefs, instrument transposition, spanners,
layout and playback are not transferred; global meter coverage is partial.
Grace notes, cross-staff notation, active ottavas, percussion, nonstandard
accidentals and nonzero tuning are rejected. Limits: 10000 events, 100000
scanned measures/segments and 2 Mi JavaScript characters before transport.
No integer-tick fallback or truncation is used.

Snapshot IDs are local to the artifact. The checksum detects content changes
in that artifact; it does not identify a live MuseScore document or detect
subsequent manual edits. No edit-plan application or automatic synchronization
is implemented. Native validation remains outstanding; offline fixture tests
do not prove all real MuseScore property behavior.

## Naming selected Cantai copies offline

`musescore-mcp name-choir-parts SCORE.mscz --parts ID... [--dry-run]`
names only the selected standard SATB parts. It numbers a class only when
more than one selected copy exists: `Sopran` or `Sopran 1`, `Sopran 2`,
with the same rule for Alt/Tenor/Bas and their abbreviations. Part/track
names and score labels are updated together in musical part order; source
parts and all musical/audio data are preserved. Save and close the score
first. A separate timestamped backup is written before the atomic update.
This is a CLI operation because the live Part/Instrument names are
read-only in the plugin API.

## Mixer track names (known MuseScore limitation)

The name the Mixer shows per track (`trackName`, stored per instrument in
the file format) is created from the instrument template when the
instrument is added - localized to the *creating* user's language. A
score downloaded from another user can therefore show mixer tracks in
that user's language, and neither MuseScore's GUI nor the plugin API
can set this name directly (`Part.partName`, `Instrument.trackName` and
`Channel.name` are all read-only in the plugin API).

The one working path is `setInstrumentSound`: replacing the instrument
re-creates it from the *running* user's local templates, which resets
the track name to the local language. Empirically verified on 4.7.5
with a downloaded Russian-language score (five parts): all track names
were renamed to the local language with instrument ids, notes and
playback kept; the Mixer shows the new names only after the score is
saved, closed and reopened. Truly custom (non-template) track names
require editing the `<trackName>` element in the `.mscx` inside the
`.mscz` file offline - not possible through the live bridge.

## Mixer channel properties (editable via the bridge)

What the Mixer strip per channel shows beyond the track name - volume,
pan, reverb, chorus and the GM program/bank - maps to properties on
`Channel` that ARE writable in the plugin API (empirically verified on
4.7.5, including persistence across calls):

| Channel property | Writable | Range | Via |
|---|---|---|---|
| `volume` | yes | 0-127 | `setChannelProperties` |
| `pan` | yes | 0-127 | `setChannelProperties` |
| `chorus` | yes | 0-100 | `setChannelProperties` |
| `reverb` | yes | 0-100 | `setChannelProperties` |
| `midiProgram` | yes | 0-127 | `setChannelProperties` |
| `midiBank` | yes | 0-127 | `setChannelProperties` |
| `name` | no (read-only) | - | not settable |
| `mute` | no (read-only) | - | not settable |
| mixer `solo` | not exposed by the API | - | not settable |

Per-staff voice playback flags (`Staff.playbackVoice1-4`, the Mixer
voice strips) are writable via `setVoicePlayback`. The full current
state is readable with `getMixerInfo`.

Sound *presets* chosen in the Mixer GUI (e.g. an MS Basic voice sound
per mixer voice strip) live in the playback engine configuration and
are not exposed by the plugin API at all - neither readable nor
settable through the bridge. Verified end to end with the Cantai
"Ottetto" MuseSampler choir packages on 4.7.5: after manual Mixer
picks (e.g. "Ottetto: Choir Sopranos"), every readable channel
property is unchanged; the pick lives in the channel's `soundId`,
which the plugin API does not expose. MuseSampler packages are
selected by `soundId` only (no GM program/bank fallback), so
`setChannelProperties`' `midiProgram`/`midiBank` cannot select them.
The instrument-template route cannot produce them either: templates
default to the MS Basic "Voice ..." sounds, `replaceInstrument` with
an unknown id silently no-ops, and there is no template id for the
per-section Ottetto choirs. Same-id `replaceInstrument` preserves the
channel state (the manual pick survives); a different id rebuilds the
channel from the template - useful for resetting to defaults, not for
custom presets. As with `trackName`, assigning MuseSampler presets
through the live bridge is impossible; an offline `.mscz` edit is the
implemented automation path: mixer sound
assignments are NOT stored in the `.mscx` channels but in
`audiosettings.json` inside the `.mscz`, keyed by `partId` +
`instrumentId`, as a `resourceMeta` block (`museName`, `musePack`,
`museUID`, ...). `musescore-mcp set-mixer-sound` edits that file offline
(`--list`, `--choir-ottetto`, `--set PART=sound`, `--dry-run`;
backup `.bak` written next to the score) - run it with MuseScore
closed. Verified on 4.7.5 with the Cantai Ottetto choirs: Altos
50353, Tenors 50354, Basses 50355 read straight from a saved score;
Sopranos UID 50352 was also confirmed against the installed instrument
registry. Confirm availability and audible playback on the target installation;
`--sopranos-uid` can override it if the installed package differs. Caveat:
whether the Mixer UI redraws these
values live has not been verified (the track-name path needs a
save/reopen); the values persist in the score either way.

## Transport and operational limits

The Python client connects to `ws://localhost:8765`, but MuseScore's
`api.websocketserver.listen` binds **all network interfaces**, without
authentication, TLS or an Origin check. The QML wrapper cannot choose a
loopback address. Connecting to localhost does not change that bind.
Use an existing host/network firewall to restrict access where needed.
The Python bridge and plugin do not log eval payloads; MuseScore's own
native WebSocket debug logging is outside this plugin's control.

The bridge serializes whole send/receive exchanges because the plugin
protocol has no request IDs. Responses are limited to **16 MiB**, with a
**30 second** send/response timeout. `MUSESCORE_MCP_HOST`,
`MUSESCORE_MCP_PORT` and `MUSESCORE_MCP_TIMEOUT` configure the Python
client (not the plugin listener). After timeout, cancellation or socket
failure the connection is discarded; the next new call can reconnect.
A failed exchange returns `outcomeUnknown: true`: the edit may already
have happened. There is **no automatic replay** of the action.

Use one score per plugin session. MuseScore 4.7.x can retain a plugin's
score context when a window closes or another score opens. Save your
work, fully quit MuseScore, open the intended score, then launch the
plugin when changing the target. Restarting only the plugin menu action
does not reliably reload changed QML.

## Verification scope

Native verification covers copying, extraction, lyrics, visibility and playback
flags. This is coverage evidence, not a plan for a new score: determine each
target and its musical content from the current document. Cantai sounds and
audible pronunciation require separate checks after offline assignment.

The staff/lyrics/layout-break/instrument-change actions added after 1.0.1
(`insertStaff`, `moveStaves`, `setStaffVisible`, `copyRange`, `getLyrics`,
`setLyric`, `transformLyrics`, `getLayoutBreaks`, `setLayoutBreak`,
`getInstrumentChanges`, `setInstrumentChange`) are covered by the offline
plugin regression (`dev/plugin-regression-test.js`) and the real-bridge MCP
model tests (`tests/test_mcp.py`); native live verification on 4.7.x is
pending in `dev/mcp-live-test.py`. `moveStaves`, staff visibility and
range copy/paste were exercised live on 4.7.6 during development.

Version 1.0.1 has offline plugin-function, transport and real MCP stdio
regressions. Native live checks passed on MuseScore **4.7.6** on
2026-11-04, including the full multistaff suite and positive linked-part
visibility/undo. The MCP model tests run the production Python bridge and the actual
QML JavaScript functions against a model of native score APIs; native API behavior on another MuseScore build requires the guarded suite in
`dev/mcp-live-test.py`; `dev/mcp-part-live-test.py --write` covers actual
linked-part voice filtering and its undo. Historical WebSocket-only live tests are useful
plugin integration evidence, but do not prove the full MCP route.

## GitHub Actions security review (2026-11-12)

Reviewed 2026-11-12 against the **wfx-loot** campaign (Aikido advisory:
compromised GitHub accounts pushing a CI secret stealer to tens of
thousands of repositories, 2026-11-10 onward). Indicators of compromise:
branches `wfx-docs`, `chore/[a-z0-9]{8}`, `ci-check-[0-9]{4}`; PR title
"docs: dependency audit notes"; commits `ci: refresh build cache`,
`ci: restore`, `chore: add ci helper`, `ci: cleanup`,
`chore: add dependency audit workflow`; exfiltration to
`194.150.166[.]244:8080/exfil` and `18.143.168[.]96:8080/exfil`.

This repository (the only one of the owner's repositories with workflows)
was scanned against all indicators - branches, commit messages, reflogs,
workflow files, `.ci-*.sh` scripts, `postinstall` hooks, exfiltration
strings, plus zero workflow runs during the campaign window and no probe
PRs. **No compromise found.**

Current posture is strong:

- No repository secrets or variables at all; PyPI publishing uses
  OIDC trusted publishing (`pypa/gh-action-pypi-publish`), so there is
  nothing for a workflow secret stealer to exfiltrate.
- The repo default for `GITHUB_TOKEN` is read-only.
- `id-token: write` is granted only in the `publish` job, which is gated
  to `v*` tags via `if: startsWith(github.ref, 'refs/tags/')`.

Known improvements (identified 2026-11-12, deliberately **not
implemented** as of that date):

1. `ci.yml` has no explicit `permissions:` block; it inherits the
   repo-default read-only setting. An explicit `permissions:
   contents: read` would make CI independent of future settings
   changes.
2. Actions are pinned to major-version tags (`actions/checkout@v7`,
   `actions/setup-python@v7`, `actions/upload-artifact@v7`,
   `actions/download-artifact@v8`), not commit SHAs, and the repo
   does not require SHA pinning (`sha_pinning_required: false`).
   SHA pinning would protect against tag-repointing attacks
   (cf. the tj-actions/changed-files incident).
3. The `pypi` environment referenced by `publish.yml` does not exist
   in the repository yet and no Publish runs have been made. Register
   the trusted publisher on pypi.org (this repository, workflow
   `publish.yml`, environment `pypi`) before the first `v*` tag, or
   the publish job will fail.
