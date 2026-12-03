import QtQuick 2.9
import MuseScore 3.0

// WebSocket action server for MuseScore 4.5+.
//
// Each connected client may send one line of JSON per request:
//   {"action": "<name>", "params": {...}}
// and receives one JSON reply:
//   {"status": "success", "result": <action return value>, "pluginVersion": "..."}
//   {"status": "error",   "message": "<error text>",       "pluginVersion": "..."}
//
// Editing actions open one native undo transaction and roll it back on
// failure; navigation only repositions the selection model. The action
// catalogue, parameters and response shapes are documented in
// docs/ACTIONS.md; e.g. examples live in docs/AGENT-COOKBOOK.md.

MuseScore {
    id: root
    menuPath: "Plugins.MuseScore API Server"
    requiresScore: false
    description: "Exposes MuseScore API via WebSocket"
    version: "1.3.0"

    // Handshake value: the Python server compares it with its own version
    // in the ping reply and flags a mismatch (fix: musescore-mcp
    // install-plugin, then restart MuseScore and relaunch the plugin).
    property string pluginVersion: "1.3.0"
    property int summarySuppression: 0

    // If set at install time, the runCode action can execute arbitrary
    // JavaScript in-process (musescore-mcp install-plugin --allow-eval).
    // The published default is false.
    property bool allowEval: false

    // Voice that subsequent note writes land in (0-3). Surviving navigation
    // state: also mirrored into selectionState.voice on every response.
    property int currentVoice: 0
    property var codeState: ({})       // persistent state bag for runCode
    property string swapCodePrefix: "" // first voice-exchange code that worked
    property string copyPastePrefix: "" // first copy/paste code prefix that worked
    // Native transaction bookkeeping (see beginCommand/endCommand).
    property int commandDepth: 0
    property bool commandFailed: false
    property var commandScore: null
    property var commandSelection: null
    property int commandVoice: 0
    property bool selectionPending: false
    property int sequenceDepth: 0
    property bool evaluatingCode: false

    // Mirror of MuseScore's current selection, as this server models it:
    // tick range [startTick, endTick) over staves [startStaff, endStaff),
    // the active voice, and the elements found inside that window.
    property var selectionState: ({
        startStaff: 0,
        endStaff: 1,
        startTick: 0,
        endTick: 0,
        voice: 0,
        elements: []
    });

    // Own native transactions here: the native undo lock is a boolean, so
    // calling native startCmd/endCmd recursively would commit an outer edit.
    function beginCommand() {
        if (!curScore) throw new Error("No score open");
        if (root.commandDepth === 0) {
            root.commandScore = curScore;
            root.commandFailed = false;
            root.commandSelection = JSON.parse(JSON.stringify(selectionState));
            root.commandVoice = root.currentVoice;
            root.selectionPending = false;
            root.commandScore.startCmd();
        }
        root.commandDepth++;
    }

    function endCommand(rollback) {
        if (root.commandDepth === 0) return;
        if (rollback) root.commandFailed = true;
        root.commandDepth--;
        if (root.commandDepth === 0) {
            var failed = root.commandFailed;
            try {
                root.commandScore.endCmd(failed);
            } finally {
                if (failed) {
                    selectionState = root.commandSelection;
                    root.currentVoice = root.commandVoice;
                }
                root.commandScore = null;
                root.commandSelection = null;
            }
            // Selection.selectRange inside an active native command can
            // create only a planned range with null segments. Apply logical
            // cursor updates after commit/rollback, when it can resolve them.
            if (root.selectionPending) {
                root.selectionPending = false;
                try {
                    selectRangeChecked(selectionState.startTick, selectionState.endTick,
                        selectionState.startStaff, selectionState.endStaff);
                } catch (selectionError) {
                    logEvent("Selection could not be restored after edit");
                }
            }
        }
    }

    function withCommand(fn) {
        var depth = root.commandDepth;
        beginCommand();
        try {
            var result = fn();
            if (root.commandFailed) throw new Error("An inner action failed; the run was rolled back");
            endCommand(false);
            return result;
        } catch (e) {
            while (root.commandDepth > depth) endCommand(true);
            throw e;
        }
    }

    function logEvent(message) {
        // MuseScore discards console.log for some menu-launched plugins.
        try { api.log.info("[MuseScore MCP] " + message); }
        catch (e) { console.log("[MuseScore MCP] " + message); }
    }

    function requireScore() {
        if (!curScore) throw new Error("No score open");
    }

    function integer(value, name, min, max) {
        if (typeof value !== "number" || !isFinite(value) || Math.floor(value) !== value
                || value < min || value > max)
            throw new Error(name + " must be an integer between " + min + " and " + max);
        return value;
    }

    function tickValue(value) {
        return typeof value === "number" ? value : value.ticks;
    }

    function measureTable() {
        requireScore();
        var out = [];
        for (var m = curScore.firstMeasure; m; m = m.nextMeasure) {
            var start = tickValue(m.tick);
            var length = tickValue(m.ticks);
            out.push({measure: out.length + 1, startTick: start, endTick: start + length,
                durationTicks: length, timeSignature: m.timesigNominal});
        }
        return out;
    }

    function scoreEndTick() {
        var m = curScore.lastMeasure;
        return m ? tickValue(m.tick) + tickValue(m.ticks) : 0;
    }

    function readCursor(staff, voice) {
        var c = curScore.newCursor();
        c.inputStateMode = Cursor.INPUT_STATE_INDEPENDENT;
        c.staffIdx = staff;
        c.voice = voice;
        c.rewind(0);
        return c;
    }

    function validateRange(start, end, staff, endStaff) {
        integer(start, "startTick", 0, Math.max(0, scoreEndTick() - 1));
        integer(end, "endTick", start + 1, scoreEndTick());
        integer(staff, "startStaff", 0, curScore.nstaves - 1);
        integer(endStaff, "endStaff (exclusive)", staff + 1, curScore.nstaves);
    }

    function selectRangeChecked(start, end, staff, endStaff) {
        validateRange(start, end, staff, endStaff);
        // At exactly scoreEnd, MuseScore can resolve the last ChordRest
        // instead of the null end sentinel. One tick past it reliably means
        // "through the score end" without adding a measure.
        var nativeEnd = end === scoreEndTick() ? end + 1 : end;
        if (!curScore.selection.selectRange(start, nativeEnd, staff, endStaff))
            throw new Error("MuseScore rejected the selection range");
    }

    function prepareCommandSelection(start, end, staff, endStaff) {
        validateRange(start, end, staff, endStaff);
        if (!root.commandDepth) {
            selectRangeChecked(start, end, staff, endStaff);
            return;
        }
        var sel = curScore.selection;
        var nativeEnd = sel.endSegment ? sel.endSegment.tick : scoreEndTick();
        if (!sel.startSegment || sel.startSegment.tick !== start || nativeEnd !== end
                || sel.startStaff !== staff || sel.endStaff !== endStaff)
            throw new Error("Prepare this command's selection before run_qml; native selection cannot be materialized inside an edit transaction");
    }

    function setSelection(start, end, staff, endStaff, voice) {
        validateRange(start, end, staff, endStaff);
        root.currentVoice = integer(voice, "voice", 0, 3);
        if (root.commandDepth) root.selectionPending = true;
        else selectRangeChecked(start, end, staff, endStaff);
        selectionState = {startTick: start, endTick: end, startStaff: staff,
            endStaff: endStaff, voice: voice, totalDuration: end - start, elements: []};
        var c = readCursor(staff, voice);
        while (c.segment && c.tick < end) {
            if (c.tick >= start && c.element) selectionState.elements.push(processElement(c.element));
            if (!c.next()) break;
        }
    }

    function positionResult(params, message) {
        var summary = null;
        if (!root.summarySuppression && !(params && (params.verbose === false || params.verbose === "false"))) {
            try { summary = getScoreSummary(); }
            catch (e) { summary = {error: "Score summary failed: " + e.toString()}; }
        }
        return {success: true, message: message || "Selection updated",
            currentSelection: selectionResponse(params && (params.verbose === false || params.verbose === "false")), currentScore: summary};
    }

    // Compact receipts retain position without repeating every selected element.
    function selectionResponse(compact) {
        if (!compact && !root.summarySuppression) return selectionState;
        return {startTick: selectionState.startTick, endTick: selectionState.endTick,
            startStaff: selectionState.startStaff, endStaff: selectionState.endStaff,
            voice: selectionState.voice, elementCount: (selectionState.elements || []).length};
    }

    function actionFailed(result) {
        if (!result || typeof result !== "object") return false;
        if (result.error !== undefined || result.status === "error" || result.success === false) return true;
        if (Array.isArray(result.results)) {
            for (var i = 0; i < result.results.length; i++)
                if (actionFailed(result.results[i])) return true;
        }
        return false;
    }

    // Entry point for one client request: parse the JSON, dispatch it and
    // reply with the result envelope. Payload contents are never logged -
    // only the reply carries them back to the calling agent.
    function processMessage(message, clientId) {
        var result;
        try {
            result = processCommand(JSON.parse(message));
            ensureVoiceInSelectionState();
            api.websocketserver.send(clientId, JSON.stringify({status: actionFailed(result) ? "error" : "success",
                result: result, pluginVersion: root.pluginVersion}));
        } catch (e) {
            logEvent("Command failed");
            api.websocketserver.send(clientId, JSON.stringify({status: "error",
                message: e.toString(), pluginVersion: root.pluginVersion}));
        }
    }

    // Run several actions in order and collect their results. The actions
    // are dispatched through the same router as single requests; on the
    // first error the remaining entries are skipped. Earlier committed actions
    // remain applied: this is NOT a transaction across the entire sequence.
    function processSequence(params) {
        if (!curScore) return {error: "No score open"};
        var sequence = params ? params.sequence : null;
        if (!Array.isArray(sequence)) return {error: "sequence must be an array"};
        if (params.includeScore !== undefined && typeof params.includeScore !== "boolean")
            return {error: "includeScore must be a boolean"};
        var validCommands = ["getScore", "getScoreRange", "getScoreSnapshot", "getScoreMetadata", "getHarmonies", "setHarmony",
            "addNote", "addRest", "addTuplet", "appendMeasure", "deleteSelection", "getCursorInfo",
            "goToMeasure", "nextElement", "prevElement", "nextStaff", "prevStaff",
            "selectCurrentMeasure", "selectCustomRange", "syncStateToSelection", "processSequence",
            "insertMeasure", "goToFinalMeasure", "goToBeginningOfScore", "setTimeSignature", "setTempo",
            "getVoices", "verifyVocalCopies", "swapVoices", "setVoiceVisibility", "getMixerInfo", "setChannelProperties",
            "setVoicePlayback", "setStaffMute", "setInstrumentSound", "addInstrument", "undo", "ping",
            "insertStaff", "moveStaves", "setStaffVisible", "copyRange",
            "getLyrics", "setLyric", "transformLyrics", "getLayoutBreaks", "setLayoutBreak",
            "getInstrumentChanges", "setInstrumentChange", "clearVoice", "extractVoice", "copyLyrics", "copyKeySignatures"];
        if (root.sequenceDepth >= 32) return {error: "Nested sequence depth exceeds 32"};
        root.sequenceDepth++;
        root.summarySuppression = (root.summarySuppression || 0) + 1;
        var outcome = {success: true, message: "Sequence processed", results: [],
            completedCount: 0, skippedCount: 0, sequenceRolledBack: false};
        var i = 0;
        try {
            for (i = 0; i < sequence.length; i++) {
                var entry = sequence[i];
                if (!entry || validCommands.indexOf(entry.action) < 0)
                    throw new Error("Invalid command: " + (entry ? entry.action : "null"));
                var result = processCommand(entry);
                outcome.results.push(result);
                if (actionFailed(result)) {
                    outcome.success = false;
                    outcome.error = result.error || result.message || "Action failed";
                    outcome.failedIndex = i;
                    outcome.failedAction = entry.action;
                    outcome.skippedCount = sequence.length - i - 1;
                    break;
                }
                outcome.completedCount++;
            }
        } catch (e) {
            outcome.success = false;
            outcome.error = e.toString();
            outcome.results.push({error: outcome.error});
            outcome.failedIndex = i;
            outcome.failedAction = sequence[i] ? sequence[i].action : null;
            outcome.skippedCount = sequence.length - i - 1;
        } finally {
            // Cleanup must also happen when optional read-back fails after edits.
            try {
                ensureVoiceInSelectionState();
                outcome.currentSelection = selectionResponse();
                if (params.includeScore === true) outcome.currentScore = getScoreSummary();
            } catch (readbackError) {
                outcome.success = false;
                outcome.readbackError = readbackError.toString();
                if (!outcome.error) outcome.error = "Read-back failed after sequence execution; inspect before retrying";
            }
            root.summarySuppression--;
            root.sequenceDepth--;
        }
        if (!outcome.success) outcome.message = "Sequence failed; earlier completed actions remain applied. Inspect before retrying.";
        return outcome;
    }
    
    // Single-request router. All actions validate and run through the same
    // path, whether they arrive on their own or as a sequence entry, a
    // nested sequence, or a runCode ctx.processCommand call.
    function processCommand(command) {
        if (!command || typeof command.action !== "string") throw new Error("action must be a string");
        var request = {action: command.action, params: command.params || {}};
        // rollback-unsafe operations must never run below an eval that the
        // outer run is supposed to roll back in one step
        if (root.evaluatingCode && ["undo", "runCode", "setChannelProperties",
                "setVoicePlayback", "setStaffMute"].indexOf(request.action) >= 0)
            throw new Error(request.action + " cannot run inside run_qml: it is not rollback-safe");
        var handler = actionHandlers()[request.action];
        if (!handler) throw new Error("Unknown command: " + request.action);
        return handler(request.params);
    }

    // One entry per action in the public catalogue (docs/ACTIONS.md). The
    // functions live on this item, so plugin behavior stays in one place.
    function actionHandlers() {
        return {
            ping: function() { return "pong"; },
            undo: function() { return undo(); },

            getScore: getScore,
            getScoreRange: getScoreRange,
            getScoreMetadata: getScoreMetadata,
            getScoreSnapshot: getScoreSnapshot,
            getHarmonies: getHarmonies,
            setHarmony: setHarmony,
            getVoices: getVoices,
            verifyVocalCopies: verifyVocalCopies,
            swapVoices: swapVoices,
            setVoiceVisibility: setVoiceVisibility,
            runCode: runCode,
            syncStateToSelection: function() { return syncStateToSelection(); },
            processSequence: processSequence,

            addNote: addNote,
            addRest: addRest,
            addTuplet: addTuplet,
            appendMeasure: appendMeasure,
            deleteSelection: deleteSelection,
            insertMeasure: insertMeasure,

            getCursorInfo: getCursorInfo,
            goToMeasure: goToMeasure,
            goToFinalMeasure: goToFinalMeasure,
            goToBeginningOfScore: goToBeginningOfScore,
            nextElement: nextElement,
            prevElement: prevElement,
            nextStaff: nextStaff,
            prevStaff: prevStaff,
            selectCurrentMeasure: selectCurrentMeasure,
            selectCustomRange: selectCustomRange,

            addInstrument: addInstrument,
            insertStaff: insertStaff,
            moveStaves: moveStaves,
            setStaffVisible: setStaffVisible,
            copyRange: copyRange,
            extractVoice: extractVoice,
            copyLyrics: copyLyrics,
            copyKeySignatures: copyKeySignatures,
            getLyrics: getLyrics,
            setLyric: setLyric,
            transformLyrics: transformLyrics,
            getLayoutBreaks: getLayoutBreaks,
            setLayoutBreak: setLayoutBreak,
            getInstrumentChanges: getInstrumentChanges,
            setInstrumentChange: setInstrumentChange,
            clearVoice: clearVoice,
            setStaffMute: setStaffMute,
            setInstrumentSound: setInstrumentSound,
            getMixerInfo: getMixerInfo,
            setChannelProperties: setChannelProperties,
            setVoicePlayback: setVoicePlayback,

            setTimeSignature: setTimeSignature,
            setTempo: setTempo
        };
    }

    // True on MuseScore builds that register notation actions under
    // action:// URIs (verified on 4.7.5; plain codes were used through 4.6).
    function isMuseScore47OrLater() {
        try {
            return (mscoreMajorVersion > 4)
                || (mscoreMajorVersion === 4 && mscoreMinorVersion >= 7);
        } catch (e) {
            return false;
        }
    }

    function undoActionCode() {
        return isMuseScore47OrLater() ? "action://notation/undo" : "undo";
    }

    // Ask MuseScore to undo one committed edit step (code chosen per
    // version), then rebuild the selection mirror from what survived.
    function undo() {
        if (!curScore) return {error: "No score open"};
        if (root.commandDepth) return {error: "undo cannot run inside an active edit transaction"};
        try {
            cmd(undoActionCode());
            syncStateToSelection();
            return positionResult({}, "Undo dispatched");
        } catch (e) { return {error: e.toString()}; }
    }
    
    // Build an independent cursor parked at an exact, existing segment.
    // Recognized params:
    //   startStaff / voice  - track to open (defaults: selection staff,
    //                          active voice)
    //   startTick / measure - target tick, or the first tick of a 1-based
    //                          measure
    //   rewindMode          - 0: score start, 1: selection start segment,
    //                          2: selection end (rewindMode overrides tick
    //                          and measure)
    //   duration            - {numerator, denominator} input duration
    // Targeting is exact: a tick without its own segment is an error, it
    // never snaps forward into the next element.
    function createCursor(params) {
        requireScore();
        var options = params || {};
        var stave = options.startStaff !== undefined ? options.startStaff : selectionState.startStaff;
        var lane = options.voice !== undefined ? options.voice : root.currentVoice;
        integer(stave, "startStaff", 0, curScore.nstaves - 1);
        integer(lane, "voice", 0, 3);
        var tick = options.startTick !== undefined ? options.startTick : selectionState.startTick;
        if (options.measure !== undefined) {
            var table = measureTable();
            integer(options.measure, "measure (1-based)", 1, table.length);
            tick = table[options.measure - 1].startTick;
        }
        if (options.rewindMode === 0) tick = 0;
        else if (options.rewindMode === 1 && curScore.selection.startSegment)
            tick = curScore.selection.startSegment.tick;
        else if (options.rewindMode === 2)
            tick = curScore.selection.endSegment ? curScore.selection.endSegment.tick : scoreEndTick();
        integer(tick, "startTick", 0, Math.max(0, scoreEndTick() - 1));
        var cursor = curScore.newCursor();
        cursor.inputStateMode = Cursor.INPUT_STATE_INDEPENDENT;
        cursor.staffIdx = stave;
        cursor.voice = lane;
        if (typeof cursor.rewindToFraction === "function") {
            // rewindToTick would skip a fully empty voice; the fraction
            // rewind does not.
            cursor.rewindToFraction(fraction(tick, 1920));
        } else {
            cursor.voice = 0;
            cursor.rewindToTick(tick);
            cursor.voice = lane;
        }
        if (!cursor.segment || cursor.tick !== tick)
            throw new Error("No exact score segment at tick " + tick);
        if (options.duration) cursor.setDuration(options.duration.numerator, options.duration.denominator);
        root.currentVoice = lane;
        ensureVoiceInSelectionState();
        return cursor;
    }

    // Restart the selection model at the first measure, staff 0, voice 0.
    function initCursorState() {
        if (!curScore) return;
        root.currentVoice = 0;
        var table = measureTable();
        if (!table.length) return;
        setSelection(table[0].startTick, table[0].endTick, 0, 1, 0);
        return "Cursor initialized at score start";
    }


    // Point the selection mirror at a caller-given tick/staff window on
    // one staff, optionally switching the active voice for coming writes.
    function selectCustomRange(params) {
        try {
            requireScore();
            var options = params || {};
            setSelection(options.startTick, options.endTick, options.startStaff, options.endStaff,
                options.voice !== undefined ? options.voice : root.currentVoice);
            return positionResult(options);
        } catch (e) { return {error: e.toString()}; }
    }

    // Select the whole measure that contains the selection's start tick,
    // on the selection's staff. Measure boundaries come from the score's
    // own measure table - never from summing concurrent voices.
    function selectCurrentMeasure() {
        try {
            requireScore();
            syncStateToSelection();
            var table = measureTable();
            var idx = measureIndexForTick(table.map(function(m) { return m.startTick; }), selectionState.startTick);
            if (idx < 0) throw new Error("No current measure");
            var target = table[idx];
            setSelection(target.startTick, target.endTick, selectionState.startStaff,
                selectionState.startStaff + 1, root.currentVoice);
            return positionResult({}, "Selected measure " + (idx + 1));
        } catch (e) { return {error: e.toString()}; }
    }

    // Insert one measure before the selection's measure, then select the
    // fresh measure. The native insert acts on the current selection, so
    // the planned range is prepared before the transaction opens.
    function insertMeasure(params) {
        if (!curScore) return {error: "No score open"};
        try {
            syncStateToSelection();
            var tick = selectionState.startTick;
            var stave = selectionState.startStaff;
            var lane = root.currentVoice;
            prepareCommandSelection(tick, selectionState.endTick, stave, selectionState.endStaff);
            withCommand(function() {
                var measuresBefore = curScore.nmeasures;
                cmd("insert-measure");
                if (curScore.nmeasures !== measuresBefore + 1)
                    throw new Error("MuseScore did not insert a measure");
                var table = measureTable();
                var idx = measureIndexForTick(table.map(function(m) { return m.startTick; }), tick);
                setSelection(table[idx].startTick, table[idx].endTick, stave, stave + 1, lane);
            });
            return positionResult(params || {}, "Measure inserted");
        } catch (e) { return {error: e.toString()}; }
    }

    // Serialize one engraving element to its JSON shape. Pitches come out
    // as MIDI numbers plus names, durations as baseDuration/dotted/
    // durationTicks, tuplets/notes where applicable. Key layout per type
    // is part of the published protocol (docs/ACTIONS.md).
    function measuredTicks(element) {
        return (element.actualDuration && element.actualDuration.ticks !== undefined)
            ? element.actualDuration.ticks : 0;
    }

    function processElement(element) {
        if (!curScore) return {error: "No score open"};
        if (!element) return {name: "null", durationTicks: 0};
        if (element.type === Element.HARMONY)
            return {name: "Harmony", text: element.text, harmonyType: element.harmonyType,
                staffIdx: element.staffIdx, voice: element.track % 4, durationTicks: 0};
        var name = element.name;
        if (name !== "Note" && name !== "Rest" && name !== "Chord")
            return {name: name || "unknown",
                type: element.type !== undefined ? element.type : null,
                durationTicks: measuredTicks(element)};
        var out = {voice: element.voice !== undefined ? element.voice : null,
            staffIdx: element.staffIdx !== undefined ? element.staffIdx : null,
            name: name};
        out.subtype = element.subtype;
        out.subtypeName = element.subtypeName;
        out.tempo = element.tempo;
        out.timesig = element.timesig;
        out.baseDuration = null;
        if (element.durationType && element.durationType.type !== undefined)
            out.baseDuration = getDurationName(element.durationType.type);
        out.dotted = (element.durationType && element.durationType.dots !== undefined)
            ? element.durationType.dots : 0;
        out.durationTicks = measuredTicks(element);
        out.harmonyType = element.harmonyType;
        if (name === "Note") {
            out.accidental = element.accidental;
            out.accidentalType = element.accidentalType;
            out.tieBack = element.tieBack;
            out.tieForward = element.tieForward;
            out.noteType = element.noteType;
            out.pitchMidi = element.pitch;
            out.pitchName = getNoteName(element.pitch);
        }
        if (name === "Chord") {
            out.noteType = element.noteType;
            out.notes = [];
            if (element.notes)
                out.notes = Object.keys(element.notes).map(function(k) {
                    return {pitchMidi: element.notes[k].pitch,
                        pitchName: getNoteName(element.notes[k].pitch)};
                });
        }
        out.tuplet = element.tuplet ? {
            durationNumerator: element.tuplet.duration.numerator,
            durationDenominator: element.tuplet.duration.denominator} : null;
        out.voice = element.voice !== undefined ? element.voice
            : (typeof element.track === "number" ? element.track % 4 : null);
        out.staffIdx = element.staffIdx !== undefined ? element.staffIdx : null;
        return out;
    }


    // Recompute the selection mirror from MuseScore's own selection. A
    // range selection is re-read element by element in the active voice;
    // a one-element selection collapses to that element (a selected Note
    // counts as its whole chord). Inside an open edit transaction the
    // native range is still a plan, so only the voice mirror is updated.
    function syncStateToSelection() {
        if (!curScore) return {error: "No score open"};
        if (root.commandDepth) {
            ensureVoiceInSelectionState();
            return {success: true, currentSelection: selectionResponse()};
        }
        try {
            var sel = curScore.selection;
            var start = sel.startSegment;
            if (start) {
                var end = sel.endSegment ? sel.endSegment.tick : scoreEndTick();
                var collected = [];
                var walker = readCursor(sel.startStaff, root.currentVoice);
                while (walker.segment && walker.tick < end) {
                    if (walker.tick >= start.tick && walker.element)
                        collected.push(processElement(walker.element));
                    if (!walker.next()) break;
                }
                selectionState = {startStaff: sel.startStaff, endStaff: sel.endStaff,
                    startTick: start.tick, endTick: end, elements: collected,
                    voice: root.currentVoice, totalDuration: end - start.tick};
            } else if (sel.elements && sel.elements.length) {
                var chosen = sel.elements[0];
                if (chosen.name === "Note" && chosen.parent) chosen = chosen.parent;
                var tick = chosen.fraction ? tickValue(chosen.fraction) : selectionState.startTick;
                var described = processElement(chosen);
                root.currentVoice = chosen.voice !== undefined ? chosen.voice : chosen.track % 4;
                selectionState = {startStaff: chosen.staffIdx, endStaff: chosen.staffIdx + 1,
                    startTick: tick,
                    endTick: Math.min(scoreEndTick(), tick + Math.max(1, described.durationTicks)),
                    elements: [described], voice: root.currentVoice,
                    totalDuration: described.durationTicks};
            }
            ensureVoiceInSelectionState();
            return {success: true, currentSelection: selectionResponse()};
        } catch (e) { return {error: e.toString()}; }
    }

    
    // Where is the cursor: the selection mirror plus a score summary (the
    // summary is omitted when the caller passes verbose false).
    function getCursorInfo(params) {
        if (!curScore) return {error: "No score open"};
        var synced = syncStateToSelection();
        if (actionFailed(synced)) return synced;
        return positionResult(params || {});
    }

    // Ensure selectionState carries the current voice in every response
    function ensureVoiceInSelectionState() {
        if (selectionState) selectionState.voice = root.currentVoice;
    }

    // Measure start ticks (0-based index)
    function measureBoundaries() {
        return measureTable().map(function(m) { return m.startTick; });
    }

    // End tick of a measure: next measure's start, or for the last measure
    // the extent found by walking its elements
    function measureEndTick(boundaries, mIdx) {
        var table = measureTable();
        integer(mIdx, "measure index", 0, table.length - 1);
        return table[mIdx].endTick;
    }

    function measureIndexForTick(boundaries, tick) {
        var idx = -1;
        for (var i = 0; i < boundaries.length; i++) {
            if (boundaries[i] <= tick) idx = i;
            else break;
        }
        return idx;
    }

    // Harmony annotations are independent of the notes in a cursor's track.
    function harmonyData(element, tick, measure, index) {
        return {
            name: "Harmony", text: element.text,
            harmonyType: element.harmonyType,
            staffIdx: element.staffIdx, voice: element.track % 4,
            startTick: tick, measure: measure, index: index
        };
    }

    function validateHarmonyInteger(value, label, min, max) {
        if (typeof value !== "number" || !isFinite(value) || Math.floor(value) !== value
                || value < min || value > max)
            throw new Error(label + " must be an integer between " + min + " and " + max);
    }

    // Walk segments once, including annotations on positions with no note in staff 0.
    function harmonyEntries() {
        var boundaries = measureBoundaries();
        var entries = [];
        for (var seg = curScore.firstSegment(); seg; seg = seg.next) {
            var indices = {};
            var annotations = seg.annotations;
            for (var i = 0; annotations && i < annotations.length; i++) {
                var ann = annotations[i];
                if (ann.type !== Element.HARMONY) continue;
                var key = String(ann.track);
                var index = indices[key] || 0;
                indices[key] = index + 1;
                entries.push({element: ann, data: harmonyData(ann, seg.tick,
                    measureIndexForTick(boundaries, seg.tick) + 1, index)});
            }
        }
        return entries;
    }

    function getHarmonies(params) {
        if (!curScore) throw new Error("No score open");
        params = params || {};
        if (params.staff !== undefined)
            validateHarmonyInteger(params.staff, "staff", 0, curScore.nstaves - 1);
        if (params.startTick !== undefined)
            validateHarmonyInteger(params.startTick, "startTick", 0, 2147483647);
        if (params.endTick !== undefined)
            validateHarmonyInteger(params.endTick, "endTick", 0, 2147483647);
        if (params.startTick !== undefined && params.endTick !== undefined && params.endTick < params.startTick)
            throw new Error("endTick must be >= startTick");
        return {success: true, harmonies: harmonyEntries().map(function(entry) { return entry.data; })
            .filter(function(h) {
                return (params.staff === undefined || h.staffIdx === params.staff)
                    && (params.startTick === undefined || h.startTick >= params.startTick)
                    && (params.endTick === undefined || h.startTick < params.endTick);
            })};
    }

    // Upsert one symbol at an exact existing chord/rest position. Never snap forward.
    function setHarmony(params) {
        if (!curScore) throw new Error("No score open");
        params = params || {};
        validateHarmonyInteger(params.staff, "staff", 0, curScore.nstaves - 1);
        validateHarmonyInteger(params.startTick, "startTick", 0, 2147483647);
        var voice = params.voice === undefined ? 0 : params.voice;
        validateHarmonyInteger(voice, "voice", 0, 3);
        if (typeof params.text !== "string" || !params.text.trim())
            throw new Error("text must be a non-empty chord symbol string");
        if (params.harmonyType !== undefined)
            validateHarmonyInteger(params.harmonyType, "harmonyType", 0, 2);
        if (params.index !== undefined)
            validateHarmonyInteger(params.index, "index", 0, 2147483647);
        var matches = harmonyEntries().filter(function(entry) {
            var h = entry.data;
            return h.staffIdx === params.staff && h.voice === voice && h.startTick === params.startTick;
        });
        if (matches.length > 1 && params.index === undefined)
            throw new Error("Multiple harmonies at this position; specify index from getHarmonies");
        var index = params.index === undefined ? 0 : params.index;
        if (index >= matches.length && (matches.length || index !== 0))
            throw new Error("Harmony index does not exist");
        var existing = matches.length ? matches[index].element : null;
        var cursor = curScore.newCursor();
        cursor.inputStateMode = Cursor.INPUT_STATE_INDEPENDENT;
        cursor.staffIdx = params.staff;
        cursor.voice = voice;
        cursor.rewind(0);
        while (cursor.segment && cursor.tick < params.startTick) {
            if (!cursor.next()) break;
        }
        if (!existing && (!cursor.segment || cursor.tick !== params.startTick || !cursor.element))
            throw new Error("No chord/rest at exact staff, voice and startTick");
        beginCommand();
        var result;
        try {
            var harmony = existing;
            if (!harmony) {
                harmony = newElement(Element.HARMONY);
                cursor.add(harmony);
            }
            if (params.harmonyType !== undefined) harmony.harmonyType = params.harmonyType;
            // Set text after attaching: MuseScore's harmony parser needs a parent segment.
            harmony.text = params.text;
            result = harmonyData(harmony, params.startTick,
                measureIndexForTick(measureBoundaries(), params.startTick) + 1, index);
        } catch (e) {
            endCommand(true);
            throw e;
        }
        endCommand();
        return {success: true, created: !existing, harmony: result};
    }

    // Voice census per staff: which voices carry content and where
    function getVoices(params) {
        if (!curScore) return {error: "No score open"};
        try {
            params = params || {};
            var startStaff = params.startStaff !== undefined ? params.startStaff : 0;
            var endStaff = params.endStaff !== undefined ? params.endStaff : curScore.nstaves - 1;
            if (params.staff !== undefined) {
                integer(params.staff, "staff", 0, curScore.nstaves - 1);
                if ((params.startStaff !== undefined && params.startStaff !== params.staff)
                        || (params.endStaff !== undefined && params.endStaff !== params.staff))
                    throw new Error("staff conflicts with startStaff/endStaff");
                startStaff = endStaff = params.staff;
            }
            integer(startStaff, "startStaff", 0, curScore.nstaves - 1);
            integer(endStaff, "endStaff (inclusive)", startStaff, curScore.nstaves - 1);
            var table = measureTable();
            var boundaries = table.map(function(m) { return m.startTick; });
            var start = params.startTick !== undefined ? integer(params.startTick, "startTick", 0, 2147483647) : 0;
            var end = params.endTick !== undefined ? integer(params.endTick, "endTick", start, 2147483647) : scoreEndTick();
            if (params.measure !== undefined) {
                if (params.startTick !== undefined || params.endTick !== undefined)
                    throw new Error("Use measure OR startTick/endTick");
                integer(params.measure, "measure (1-based)", 1, table.length);
                start = table[params.measure - 1].startTick;
                end = table[params.measure - 1].endTick;
            }
            if (params.perMeasure !== undefined && typeof params.perMeasure !== "boolean")
                throw new Error("perMeasure must be a boolean");
            var staves = [];
            for (var staff = startStaff; staff <= endStaff; staff++) {
                var voices = [];
                for (var voice = 0; voice < 4; voice++) {
                    var perMeasure = [];
                    var counts = {};
                    if (params.perMeasure) {
                        for (var mi = 0; mi < table.length; mi++) {
                            if (table[mi].startTick < end && table[mi].endTick > start) {
                                var entry = {measure: mi + 1, hasContent: false, elementCount: 0,
                                    pitchedEventCount: 0, noteCount: 0, restCount: 0,
                                    maxChordNotes: 0, divisiEventCount: 0, lyricCount: 0};
                                perMeasure.push(entry);
                                counts[mi] = entry;
                            }
                        }
                    }
                    var c = readCursor(staff, voice);
                    var count = 0, first = null, last = null;
                    var pitched = 0, noteCount = 0, rests = 0, maxNotes = 0, divisi = 0, lyrics = 0;
                    var divisiMeasures = [];
                    while (c.segment && c.tick < end) {
                        var e = c.element;
                        if (c.tick >= start && e && (e.name === "Note" || e.name === "Chord" || e.name === "Rest")) {
                            count++;
                            var idx = measureIndexForTick(boundaries, c.tick);
                            if (first === null) first = idx + 1;
                            last = idx + 1;
                            var n = e.name === "Rest" ? 0 : (e.name === "Note" ? 1 : e.notes.length);
                            var lyricCount = e.lyrics ? e.lyrics.length : 0;
                            if (n > 0) pitched++;
                            if (e.name === "Rest") rests++;
                            noteCount += n;
                            maxNotes = Math.max(maxNotes, n);
                            lyrics += lyricCount;
                            if (n > 1) {
                                divisi++;
                                if (!divisiMeasures.length || divisiMeasures[divisiMeasures.length - 1] !== idx + 1)
                                    divisiMeasures.push(idx + 1);
                            }
                            if (counts[idx]) {
                                var m = counts[idx];
                                m.hasContent = true;
                                m.elementCount++;
                                if (n > 0) m.pitchedEventCount++;
                                if (e.name === "Rest") m.restCount++;
                                m.noteCount += n;
                                m.maxChordNotes = Math.max(m.maxChordNotes, n);
                                if (n > 1) m.divisiEventCount++;
                                m.lyricCount += lyricCount;
                            }
                        }
                        if (!c.next()) break;
                    }
                    var v = {voice: voice, hasContent: count > 0, elementCount: count,
                        firstMeasure: first, lastMeasure: last,
                        pitchedEventCount: pitched, noteCount: noteCount, restCount: rests,
                        maxChordNotes: maxNotes, divisiEventCount: divisi,
                        divisiMeasures: divisiMeasures, lyricCount: lyrics};
                    if (params.perMeasure) v.measures = perMeasure;
                    voices.push(v);
                }
                staves.push({staff: staff, voices: voices});
            }
            return {success: true, staves: staves, currentVoice: root.currentVoice};
        } catch (e) { return {error: e.toString()}; }
    }

    // Read-only, exact-onset note inventory. No native wrappers escape this scan.
    function vocalCopyInventory(staff, voice, start, end) {
        var c = readCursor(staff, voice), events = [], elements = 0, scans = 0;
        while (c.segment && c.tick < end) {
            if (++scans > 100000) throw new Error("Voice scan exceeds 100000 segments");
            var e = c.element;
            if (c.tick >= start && e && (e.name === "Chord" || e.name === "Note" || e.name === "Rest")) {
                elements++;
                var notes = e.name === "Rest" ? [] : (e.name === "Note" ? [e] : e.notes);
                var plain = [];
                for (var ni = 0; ni < notes.length; ni++) {
                    var n = notes[ni];
                    plain.push({tick: c.tick, durationTicks: e.actualDuration ? e.actualDuration.ticks : 0,
                        pitch: n.pitch, tpc: n.tpc, tieBack: !!n.tieBack, tieForward: !!n.tieForward});
                }
                if (plain.length) events.push({tick: c.tick, notes: plain});
            }
            if (!c.next()) break;
        }
        return {events: events, elementCount: elements};
    }

    // Compare each original voice with the UNION of its monophonic copies.
    // Duplicated unisons are allowed; missing tones and extra/wrong notes fail.
    // Lyrics may legitimately have been shared/anglified and are checked separately.
    function verifyVocalCopies(params) {
        try {
            requireScore();
            params = params || {};
            var mappings = params.mappings;
            if (!Array.isArray(mappings) || mappings.length < 1 || mappings.length > 64)
                throw new Error("mappings must contain 1-64 source voice mappings");
            var start = params.startTick === undefined ? 0 : integer(params.startTick, "startTick", 0, scoreEndTick());
            var end = params.endTick === undefined ? scoreEndTick() : integer(params.endTick, "endTick", 0, scoreEndTick());
            if (end <= start) throw new Error("endTick must be greater than startTick");
            var maxIssues = params.maxIssues === undefined ? 20 : integer(params.maxIssues, "maxIssues", 1, 100);
            var sources = {}, lanes = {}, destinations = {};
            // Validate every mapping before reading any potentially large inventory.
            for (var mi = 0; mi < mappings.length; mi++) {
                var map = mappings[mi];
                if (!map || typeof map !== "object") throw new Error("Invalid mapping");
                integer(map.srcStaff, "srcStaff", 0, curScore.nstaves - 1);
                integer(map.srcVoice, "srcVoice", 0, 3);
                var lane = map.srcStaff + ":" + map.srcVoice;
                if (lanes[lane]) throw new Error("Duplicate source voice mapping");
                lanes[lane] = true;
                sources[map.srcStaff] = true;
                if (!Array.isArray(map.dstStaves) || map.dstStaves.length < 1 || map.dstStaves.length > 64)
                    throw new Error("dstStaves must contain 1-64 destination staff indices");
                for (var di = 0; di < map.dstStaves.length; di++) {
                    var dst = integer(map.dstStaves[di], "dstStaff", 0, curScore.nstaves - 1);
                    if (destinations[dst]) throw new Error("Destination staves must be unique across mappings");
                    destinations[dst] = true;
                }
            }
            for (var dstKey in destinations)
                if (sources[dstKey]) throw new Error("Source and destination staves must differ");
            var issues = [], issueCount = 0, summaries = [], missingTotal = 0, unexpectedTotal = 0;
            function issue(data) {
                issueCount++;
                if (issues.length < maxIssues) issues.push(data);
            }
            function noteKey(n) {
                return JSON.stringify([n.tick, n.durationTicks, n.pitch, n.tpc, n.tieBack, n.tieForward]);
            }
            for (var index = 0; index < mappings.length; index++) {
                var mapping = mappings[index];
                var source = vocalCopyInventory(mapping.srcStaff, mapping.srcVoice, start, end);
                var expected = {}, found = {}, sourceNotes = [], targetNoteCount = 0;
                var nonMonophonic = 0, secondaryElements = 0, missing = 0, unexpected = 0;
                for (var si = 0; si < source.events.length; si++) {
                    var se = source.events[si];
                    for (var sn = 0; sn < se.notes.length; sn++) {
                        expected[noteKey(se.notes[sn])] = true;
                        sourceNotes.push(se.notes[sn]);
                    }
                }
                if (sourceNotes.length === 0)
                    issue({mapping: index, kind: "emptySourceVoice", srcStaff: mapping.srcStaff,
                        srcVoice: mapping.srcVoice});
                for (var ti = 0; ti < mapping.dstStaves.length; ti++) {
                    var staff = mapping.dstStaves[ti];
                    var actual = vocalCopyInventory(staff, 0, start, end);
                    for (var ai = 0; ai < actual.events.length; ai++) {
                        var ae = actual.events[ai];
                        if (ae.notes.length > 1) {
                            nonMonophonic++;
                            issue({mapping: index, kind: "nonMonophonicTarget", staff: staff, tick: ae.tick,
                                noteCount: ae.notes.length});
                        }
                        for (var an = 0; an < ae.notes.length; an++) {
                            var note = ae.notes[an], key = noteKey(note);
                            targetNoteCount++;
                            found[key] = true;
                            if (!expected[key]) {
                                unexpected++;
                                issue({mapping: index, kind: "unexpectedOrChangedNote", staff: staff, note: note});
                            }
                        }
                    }
                    for (var voice = 1; voice < 4; voice++) {
                        var extra = vocalCopyInventory(staff, voice, start, end).elementCount;
                        secondaryElements += extra;
                        if (extra) issue({mapping: index, kind: "nonEmptySecondaryVoice", staff: staff,
                            voice: voice, elementCount: extra});
                    }
                }
                for (var ns = 0; ns < sourceNotes.length; ns++) {
                    if (!found[noteKey(sourceNotes[ns])]) {
                        missing++;
                        issue({mapping: index, kind: "missingSourceNote", note: sourceNotes[ns]});
                    }
                }
                missingTotal += missing;
                unexpectedTotal += unexpected;
                summaries.push({srcStaff: mapping.srcStaff, srcVoice: mapping.srcVoice,
                    dstStaves: mapping.dstStaves, sourcePitchedEvents: source.events.length,
                    sourceNoteCount: sourceNotes.length, targetNoteCount: targetNoteCount,
                    missingNoteCount: missing, unexpectedNoteCount: unexpected,
                    nonMonophonicEventCount: nonMonophonic, secondaryElementCount: secondaryElements,
                    passed: sourceNotes.length > 0 && missing === 0 && unexpected === 0 && nonMonophonic === 0 && secondaryElements === 0});
            }
            var result = {success: issueCount === 0, startTick: start, endTick: end,
                mappings: summaries, missingNoteCount: missingTotal, unexpectedNoteCount: unexpectedTotal,
                issueCount: issueCount, issues: issues, issuesTruncated: issueCount > issues.length};
            if (!result.success) result.error = "Vocal copies do not preserve the mapped source voices; inspect issues before continuing";
            return result;
        } catch (e) { return {error: e.toString()}; }
    }

    // Pitched content snapshot in a voice within a tick range (swap/copy
    // verification). With chordNote (0-based) only that note of each chord
    // is kept in the snapshot - used to verify chord-splitting copies.
    function voiceRangeSnapshot(staff, voice, startTick, endTick, chordNote) {
        var cursor = readCursor(staff, voice);
        var events = [];
        var covered = startTick;
        while (cursor.segment && cursor.tick < endTick) {
            var el = cursor.element;
            if (el && (el.name === "Note" || el.name === "Chord")) {
                var duration = el.actualDuration ? el.actualDuration.ticks : 0;
                var start = Math.max(startTick, cursor.tick);
                var end = Math.min(endTick, cursor.tick + duration);
                if (end > start) {
                    if (start > covered) events.push({name: "Rest", startTick: covered, durationTicks: start - covered});
                    var notes = el.name === "Note" ? [el] : el.notes;
                    if (chordNote !== undefined && chordNote !== null)
                        notes = notes.length > chordNote ? [notes[chordNote]] : [];
                    var pitches = [];
                    for (var ni = 0; notes && ni < notes.length; ni++)
                        pitches.push({pitch: notes[ni].pitch, tpc: notes[ni].tpc,
                            tieBack: !!notes[ni].tieBack, tieForward: !!notes[ni].tieForward});
                    pitches.sort(function(a,b) { return a.pitch - b.pitch; });
                    if (pitches.length === 0) {
                        // chordNote beyond this chord's size: the target hears
                        // silence here (merged with adjacent rests below)
                        events.push({name: "Rest", startTick: start, durationTicks: end - start});
                    } else {
                        // lyrics ride on chordNote 0 only (the top split staff)
                        var lyrics = [];
                        if (chordNote === undefined || chordNote === null || chordNote === 0)
                            for (var li = 0; el.lyrics && li < el.lyrics.length; li++)
                                lyrics.push({text: el.lyrics[li].text, verse: el.lyrics[li].verse,
                                    syllabic: el.lyrics[li].syllabic,
                                    lyricTicks: el.lyrics[li].lyricTicks ? el.lyrics[li].lyricTicks.ticks : undefined});
                        events.push({name: "Chord", startTick: start, durationTicks: end - start,
                            notes: pitches, lyrics: lyrics});
                    }
                    covered = end;
                }
            }
            if (!cursor.next()) break;
        }
        // Normalize explicit and implicit silence, including empty secondary voices.
        if (covered < endTick) events.push({name: "Rest", startTick: covered, durationTicks: endTick - covered});
        if (events.length === 0 && endTick > startTick)
            events.push({name: "Rest", startTick: startTick, durationTicks: endTick - startTick});
        // Merge adjacent rests so filtered-out chords do not fragment silence.
        var merged = [];
        for (var mi = 0; mi < events.length; mi++) {
            var ev = events[mi];
            var last = merged[merged.length - 1];
            if (ev.name === "Rest" && last && last.name === "Rest"
                    && last.startTick + last.durationTicks === ev.startTick) {
                last.durationTicks += ev.durationTicks;
            } else {
                merged.push(ev);
            }
        }
        return merged;
    }

    // Swap (exchange) the content of two voices in a range using MuseScore's
    // own voice-exchange command via cmd(). Try-list of command codes across
    // MuseScore versions; the first working prefix is cached in swapCodePrefix.
    function swapVoices(params) {
        if (!curScore) return {error: "No score open"};
        try {
            params = params || {};
            var v1 = integer(params.voice1, "voice1", 0, 3);
            var v2 = integer(params.voice2, "voice2", 0, 3);
            if (v1 === v2) throw new Error("voice1 and voice2 must be different");
            syncStateToSelection();
            var table = measureTable();
            var boundaries = table.map(function(m) { return m.startTick; });
            var staff = params.startStaff !== undefined ? params.startStaff : selectionState.startStaff;
            var endStaff = params.endStaff !== undefined ? params.endStaff : Math.max(staff + 1, selectionState.endStaff);
            integer(staff, "startStaff", 0, curScore.nstaves - 1);
            integer(endStaff, "endStaff (exclusive)", staff + 1, curScore.nstaves);
            var start, end;
            if (params.measure !== undefined) {
                if (params.startTick !== undefined || params.endTick !== undefined)
                    throw new Error("Use measure OR startTick/endTick");
                integer(params.measure, "measure (1-based)", 1, table.length);
                start = table[params.measure - 1].startTick;
                end = table[params.measure - 1].endTick;
            } else if (params.startTick !== undefined || params.endTick !== undefined) {
                start = integer(params.startTick, "startTick", 0, scoreEndTick() - 1);
                end = integer(params.endTick, "endTick", start + 1, scoreEndTick());
            } else {
                start = selectionState.startTick;
                end = selectionState.endTick;
                if (!end || end <= start) {
                    var idx = measureIndexForTick(boundaries, start);
                    start = table[idx].startTick;
                    end = table[idx].endTick;
                }
            }
            // Native cmdExchangeVoice exchanges entire measures, even for partial
            // selections. Refuse to change notes outside the caller's stated range.
            if (boundaries.indexOf(start) < 0 || (end !== scoreEndTick() && boundaries.indexOf(end) < 0))
                throw new Error("Voice exchange requires whole-measure boundaries; use measure or select complete measures");
            var before = [], expected = [];
            for (var st = staff; st < endStaff; st++) {
                var a = voiceRangeSnapshot(st, v1, start, end);
                var b = voiceRangeSnapshot(st, v2, start, end);
                before.push([a,b]);
                expected.push([b,a]);
            }
            if (JSON.stringify(before) === JSON.stringify(expected))
                return {success: true, unchanged: true, message: "Voices have identical content in the range",
                    voice1: v1, voice2: v2, startStaff: staff, endStaff: endStaff, startTick: start, endTick: end,
                    currentSelection: selectionResponse(), currentScore: root.summarySuppression ? null : getScoreSummary()};
            var tail = (Math.min(v1,v2) + 1) + "" + (Math.max(v1,v2) + 1);
            var prefixes = root.swapCodePrefix ? [root.swapCodePrefix] : [];
            ["voice-x", "command://notation/swap-voice-x", "swap-voice-x"].forEach(function(prefix) {
                if (prefixes.indexOf(prefix) < 0) prefixes.push(prefix);
            });
            // An outer run can roll back as a whole, but has no native savepoints.
            // Try one code there; retry candidates only in independent transactions.
            if (root.commandDepth) prefixes = prefixes.slice(0, 1);
            var working = null;
            for (var ci = 0; ci < prefixes.length; ci++) {
                var prefix = prefixes[ci];
                try {
                    prepareCommandSelection(start, end, staff, endStaff);
                    withCommand(function() {
                        cmd(prefix + tail);
                        var after = [];
                        for (var ss = staff; ss < endStaff; ss++)
                            after.push([voiceRangeSnapshot(ss,v1,start,end), voiceRangeSnapshot(ss,v2,start,end)]);
                        if (JSON.stringify(after) !== JSON.stringify(expected))
                            throw new Error("Voice exchange could not be verified");
                        setSelection(start, end, staff, endStaff, root.currentVoice);
                    });
                    working = prefix;
                    break;
                } catch (candidateError) {
                    logEvent("Voice exchange candidate rejected: " + prefix + tail);
                    if (root.commandDepth) throw candidateError;
                }
            }
            if (working === null) throw new Error("Voice exchange failed; all attempts rolled back");
            root.swapCodePrefix = working;
            logEvent("Voice exchange verified: " + working + tail);
            return {success: true, swappedVia: working + tail, voice1: v1, voice2: v2,
                startStaff: staff, endStaff: endStaff, startTick: start, endTick: end,
                currentSelection: selectionResponse(), currentScore: root.summarySuppression ? null : getScoreSummary()};
        } catch (e) { return {error: e.toString()}; }
    }

    // Context facade handed to agent code executed by runCode
    function makeRunContext(consoleLines) {
        return {
            score: curScore,
            newCursor: function() { return curScore.newCursor(); },
            processCommand: function(command) {
                var result = processCommand(command);
                if (actionFailed(result)) throw new Error(result.error || result.message || "Action failed");
                if (command.action === "processSequence" && result.results) {
                    for (var i = 0; i < result.results.length; i++)
                        if (actionFailed(result.results[i])) throw new Error(result.results[i].error || "Sequence action failed");
                }
                return result;
            },
            processElement: function(element) { return processElement(element); },
            getScoreSummary: function() { return getScoreSummary(); },
            getVoices: function(p) {
                var r = getVoices(p || {});
                if (actionFailed(r)) throw new Error(r.error);
                return r;
            },
            log: function() {
                var parts = [];
                for (var i = 0; i < arguments.length; i++) parts.push(String(arguments[i]));
                consoleLines.push(parts.join(" "));
            }
        };
    }

    // Execute agent-provided JavaScript in the plugin (opt-in via allowEval).
    // Contract: code is a function body run as fn(ctx, params, state); the
    // return value must be JSON-serializable; the run is wrapped in one
    // startCmd/endCmd (single undo step, rollback on error; a committed run
    // is reverted with the undo command). state persists across runs.
    function runCode(params) {
        if (!curScore) return {error: "No score open"};
        if (!root.allowEval) return {error: "runCode is disabled: install with `musescore-mcp install-plugin --allow-eval` and fully restart MuseScore"};
        if (root.evaluatingCode || root.commandDepth) return {error: "Nested runCode is not supported"};
        if (!params || typeof params.code !== "string" || !params.code.trim()) return {error: "code must be a non-empty string"};
        if (params.code.length > 100000) return {error: "code exceeds the 100 kB character limit"};
        logEvent("runCode start: codeLength=" + params.code.length
            + ", paramKeys=" + (params.params ? Object.keys(params.params).length : 0));
        var consoleLines = [];
        root.evaluatingCode = true;
        try {
            var serialized = withCommand(function() {
                var fn = eval("(function(ctx, params, state) {\n" + params.code + "\n})");
                var value = fn(makeRunContext(consoleLines), params.params || {}, root.codeState);
                // Clone before commit: cyclic values, getters or toJSON exceptions
                // must roll the edit back; never serialize live wrappers afterwards.
                return JSON.stringify({status: "success", result: value === undefined ? null : value,
                    consoleLog: consoleLines});
            });
            logEvent("runCode success");
            return JSON.parse(serialized);
        } catch (e) {
            logEvent("runCode failed; rolled back");
            return {status: "error", error: e.toString(), consoleLog: consoleLines};
        } finally {
            root.evaluatingCode = false;
        }
    }

    // Per-staff, per-voice visibility
    function setVoiceVisibility(params) {
        if (!curScore) return {error: "No score open"};
        try {
            params = params || {};
            integer(params.staff, "staff", 0, curScore.nstaves - 1);
            integer(params.voice, "voice", 0, 3);
            if (typeof params.visible !== "boolean") throw new Error("visible must be a boolean");
            withCommand(function() {
                if (!curScore.setVoiceVisible(curScore.staves[params.staff], params.voice, params.visible))
                    throw new Error("MuseScore rejected voice visibility: this API only supports linked part scores and cannot disable the last enabled voice; main scores are unsupported");
            });
            return {success: true, staff: params.staff, voice: params.voice, visible: params.visible};
        } catch (e) { return {error: e.toString()}; }
    }

    // Select one whole measure (1-based) on the current staff; an explicit
    // voice parameter also becomes the active voice for later writes.
    function goToMeasure(params) {
        try {
            requireScore();
            var options = params || {};
            var table = measureTable();
            integer(options.measure, "measure (1-based)", 1, table.length);
            var lane = options.voice !== undefined ? options.voice : root.currentVoice;
            integer(lane, "voice", 0, 3);
            var target = table[options.measure - 1];
            setSelection(target.startTick, target.endTick,
                selectionState.startStaff, selectionState.startStaff + 1, lane);
            return positionResult(options, "Selected measure " + options.measure);
        } catch (e) { return {error: e.toString()}; }
    }

    // Shared helper for nextStaff/prevStaff: one staff over, same ticks,
    // same voice, bounded by the score.
    function stepStaff(params, direction, boundaryMessage) {
        try {
            requireScore();
            syncStateToSelection();
            var target = selectionState.startStaff + direction;
            if (target < 0 || target >= curScore.nstaves)
                return {success: false, message: boundaryMessage,
                    currentSelection: selectionResponse()};
            var start = selectionState.startTick;
            var end = Math.min(scoreEndTick(), selectionState.endTick || start + 1);
            setSelection(start, end, target, target + 1, root.currentVoice);
            return positionResult(params || {});
        } catch (e) { return {error: e.toString()}; }
    }

    // Shared helper for nextElement/prevElement: walk the current voice's
    // element positions once, then land the selection the requested number
    // of complete elements away (all steps applied to the position list, so
    // concurrent voices cannot skew the step size).
    function stepElements(params, direction) {
        try {
            requireScore();
            var options = params || {};
            syncStateToSelection();
            var steps = options.numElements !== undefined
                ? integer(options.numElements, "numElements", 1, 100000) : 1;
            var walker = readCursor(selectionState.startStaff, root.currentVoice);
            var positions = [];
            while (walker.segment) {
                if (walker.element) positions.push({tick: walker.tick,
                    length: walker.element.actualDuration ? walker.element.actualDuration.ticks : 1});
                if (!walker.next()) break;
            }
            var current = -1;
            for (var i = 0; i < positions.length; i++) {
                if (positions[i].tick <= selectionState.startTick) current = i;
                else break;
            }
            var target = current + direction * steps;
            if (target < 0 || target >= positions.length)
                return {success: false,
                    message: direction > 0 ? "End of score reached" : "Beginning of score reached",
                    currentSelection: selectionResponse()};
            var reached = positions[target];
            setSelection(reached.tick,
                Math.min(scoreEndTick(), reached.tick + Math.max(1, reached.length)),
                selectionState.startStaff, selectionState.startStaff + 1, root.currentVoice);
            return positionResult(options);
        } catch (e) { return {error: e.toString()}; }
    }

    // Shared pipeline for note/rest/tuplet writes: run writer(cursor)
    // inside one transaction at the selection's staff, voice and tick,
    // then reselect what was actually written.
    function writeAtSelection(params, writer, successMessage) {
        if (!curScore) return {error: "No score open"};
        try {
            var options = params || {};
            if (!options.duration) throw new Error("duration is required");
            integer(options.duration.numerator, "duration.numerator", 1, 1024);
            integer(options.duration.denominator, "duration.denominator", 1, 1024);
            if (typeof options.advanceCursorAfterAction !== "boolean")
                throw new Error("advanceCursorAfterAction must be a boolean");
            if (options.voice !== undefined) root.currentVoice = integer(options.voice, "voice", 0, 3);
            syncStateToSelection();
            var stave = selectionState.startStaff, lane = root.currentVoice,
                tick = selectionState.startTick;
            withCommand(function() {
                var cursor = createCursor({startStaff: stave, voice: lane, startTick: tick});
                cursor.setDuration(options.duration.numerator, options.duration.denominator);
                writer(cursor);
                reselectWritten(options, stave, lane, tick);
            });
            return positionResult(options, successMessage);
        } catch (e) { return {error: e.toString()}; }
    }

    // After a write: re-open a cursor at the write tick, verify that an
    // element exists there, optionally hop to its successor, and select
    // the element with its true length.
    function reselectWritten(options, stave, lane, tick) {
        var cursor = createCursor({startStaff: stave, voice: lane, startTick: tick});
        if (!cursor.element)
            throw new Error("MuseScore did not create an element at the requested position");
        if (options.advanceCursorAfterAction && !cursor.next())
            cursor = createCursor({startStaff: stave, voice: lane, startTick: tick});
        var span = cursor.element && cursor.element.actualDuration
            ? cursor.element.actualDuration.ticks : 1;
        setSelection(cursor.tick, Math.min(scoreEndTick(), cursor.tick + Math.max(1, span)),
            stave, stave + 1, lane);
    }
    // Keep ticks and voice, move the window one staff down (bounded).
    function prevStaff(params) {
        return stepStaff(params, -1, "Already at first staff");
    }

    // Keep ticks and voice, move the window one staff up (bounded).
    function nextStaff(params) {
        return stepStaff(params, 1, "Already at last staff");
    }

    // Advance the selection over complete elements in the current voice.
    function nextElement(params) {
        return stepElements(params, 1);
    }


    // Retreat the selection over complete elements in the current voice.
    function prevElement(params) {
        return stepElements(params, -1);
    }

    // Write one note (MIDI pitch 0-127) at the cursor. At a position that
    // already holds a chord, the pitch joins the chord instead of replacing.
    function addNote(params) {
        return writeAtSelection(params, function(cursor) {
            integer(params.pitch, "pitch (MIDI)", 0, 127);
            cursor.addNote(params.pitch,
                !!cursor.element && cursor.element.name === "Chord");
        }, "Note added");
    }


    // Write one rest at the cursor with the caller's duration.
    function addRest(params) {
        return writeAtSelection(params, function(cursor) {
            cursor.addRest();
        }, "Rest added");
    }
    
    // Write a tuplet (base duration/ratio) at the cursor. An existing
    // replacement must remain within one measure, and the result must
    // actually carry a tuplet, or the write rolls back.
    function addTuplet(params) {
        if (!curScore) return {error: "No score open"};
        try {
            var options = params || {};
            if (!options.duration) throw new Error("duration is required");
            integer(options.duration.numerator, "duration.numerator", 1, 1024);
            integer(options.duration.denominator, "duration.denominator", 1, 1024);
            if (typeof options.advanceCursorAfterAction !== "boolean")
                throw new Error("advanceCursorAfterAction must be a boolean");
            if (options.voice !== undefined) root.currentVoice = integer(options.voice, "voice", 0, 3);
            syncStateToSelection();
            var stave = selectionState.startStaff, lane = root.currentVoice, tick = selectionState.startTick;
            withCommand(function() {
                var cursor = createCursor({startStaff: stave, voice: lane, startTick: tick});
                cursor.setDuration(options.duration.numerator, options.duration.denominator);
                if (!options.ratio) throw new Error("ratio is required");
                integer(options.ratio.numerator, "ratio.numerator", 1, 128);
                integer(options.ratio.denominator, "ratio.denominator", 1, 128);
                var span = 1920 * options.duration.numerator / options.duration.denominator;
                var table = measureTable();
                var idx = measureIndexForTick(table.map(function(m) { return m.startTick; }), tick);
                if (tick + span > table[idx].endTick)
                    throw new Error("Tuplet cannot cross a measure boundary");
                cursor.addTuplet(fraction(options.ratio.numerator, options.ratio.denominator),
                    fraction(options.duration.numerator, options.duration.denominator));
                var check = createCursor({startStaff: stave, voice: lane, startTick: tick});
                if (!check.element || !check.element.tuplet)
                    throw new Error("MuseScore rejected the tuplet");
                reselectWritten(options, stave, lane, tick);
            });
            return positionResult(options, "Tuplet added");
        } catch (e) { return {error: e.toString()}; }
    }
    
    // Reset to the very beginning: first measure, staff 0, voice 0.
    function goToBeginningOfScore(params) {
        var message = initCursorState();
        return {success: true, message: message,
            currentSelection: selectionResponse(), currentScore: root.summarySuppression ? null : getScoreSummary()};
    }

    // Select the last measure of the score (also re-voicing via goToMeasure).
    function goToFinalMeasure(params) {
        try {
            requireScore();
            var table = measureTable();
            if (!table.length) throw new Error("No measures");
            var options = {measure: table.length, voice: root.currentVoice};
            if (params && params.verbose !== undefined) options.verbose = params.verbose;
            return goToMeasure(options);
        } catch (e) { return {error: e.toString()}; }
    }

    // Append blank measures at the score end; the measure count must
    // actually grow by the requested number, or the action fails.
    function appendMeasure(params) {
        if (!curScore) return {error: "No score open"};
        try {
            var options = params || {};
            var count = options.count !== undefined ? integer(options.count, "count", 1, 1000) : 1;
            withCommand(function() {
                var measuresBefore = curScore.nmeasures;
                for (var i = 0; i < count; i++) cmd("append-measure");
                if (curScore.nmeasures !== measuresBefore + count)
                    throw new Error("MuseScore did not append the requested measures");
            });
            return positionResult(options, count + " measure(s) appended");
        } catch (e) { return {error: e.toString()}; }
    }
    
    // Delete the selected region (optionally routed to a measure first).
    // The score is compared before and after, so a silent native no-op is
    // reported as such rather than as a successful delete.
    function deleteSelection(params) {
        if (!curScore) return {error: "No score open"};
        try {
            var options = params || {};
            syncStateToSelection();
            if (options.measure !== undefined) {
                var moved = goToMeasure({measure: options.measure, voice: root.currentVoice});
                if (actionFailed(moved)) throw new Error(moved.error);
            }
            prepareCommandSelection(selectionState.startTick, selectionState.endTick,
                selectionState.startStaff, selectionState.endStaff);
            var before = JSON.stringify(getScoreSummary());
            var changed = false;
            withCommand(function() {
                cmd(isMuseScore47OrLater() ? "action://notation/delete" : "delete");
                changed = JSON.stringify(getScoreSummary()) !== before;
            });
            syncStateToSelection();
            var result = positionResult(options,
                changed ? "Selection deleted" : "Delete command made no observable score change");
            result.deleted = changed;
            return result;
        } catch (e) { return {error: e.toString()}; }
    }

    // Append a new part with the given instrumentId, in one transaction.
    function addInstrument(params) {
        if (!curScore) return {error: "No score open"};
        if (!params || !params.instrumentId) return {error: "Instrument ID must be specified"};
        beginCommand();
        try {
            curScore.appendPart(params.instrumentId);
            endCommand();
            return {success: true, message: "Instrument " + params.instrumentId + " added"};
        } catch (e) {
            endCommand(true);
            return {error: e.toString()};
        }
    }
    
    // Mute or unmute one whole staff by flipping its four playback-voice
    // flags. Visibility is never touched, and the change is not undo-aware
    // (MuseScore keeps mixer changes off the edit stack), so the previous
    // flags are returned for explicit restore.
    function setStaffMute(params) {
        if (root.commandDepth) return {error: "setStaffMute cannot run inside an edit transaction: playback changes are not undoable"};
        if (!curScore) return {error: "No score open"};
        try {
            var options = params || {};
            integer(options.staff, "staff", 0, curScore.nstaves - 1);
            if (typeof options.mute !== "boolean") throw new Error("mute must be a boolean");
            var staff = curScore.staves[options.staff];
            var wanted = !options.mute;
            var flags = ["playbackVoice1", "playbackVoice2", "playbackVoice3", "playbackVoice4"];
            var previous = flags.map(function(flag) { return staff[flag]; });
            try {
                for (var i = 0; i < flags.length; i++) {
                    staff[flags[i]] = wanted;
                    if (staff[flags[i]] !== wanted)
                        throw new Error("MuseScore rejected the playback flag");
                }
            } catch (e) {
                for (var j = 0; j < flags.length; j++) staff[flags[j]] = previous[j];
                throw e;
            }
            return {success: true, staff: options.staff, mute: options.mute,
                previousPlayback: previous, undoable: false,
                message: "All four staff playback voices " + (options.mute ? "disabled" : "enabled")};
        } catch (e) { return {error: e.toString()}; }
    }
    
    // Replace the instrument of the part that owns a staff. Replacing with
    // the same instrumentId recreates mixer names from the local template
    // (fixes localized track names inherited from other users' scores);
    // a different instrument also changes transposition, clef and playback
    // setup.
    function setInstrumentSound(params) {
        if (!curScore) return {error: "No score open"};
        if (params.staff === undefined) return {error: "No staff specified"};
        if (!params.instrumentId) return {error: "No instrument ID specified"};
        // A part owns the staff range startTrack/VOICES .. endTrack/VOICES-1;
        // one part can own several staves.
        var target = null;
        var parts = curScore.parts;
        for (var i = 0; i < parts.length && !target; i++) {
            var firstStaff = parts[i].startTrack / 4;
            var lastStaff = parts[i].endTrack / 4 - 1;
            if (params.staff >= firstStaff && params.staff <= lastStaff) target = parts[i];
        }
        if (!target) return {error: "No part owns staff " + params.staff};
        var before = {partName: target.partName, instrumentId: target.instrumentId};
        beginCommand();
        try {
            curScore.replaceInstrument(target, params.instrumentId);
            endCommand();
            return {success: true, staff: params.staff, before: before,
                after: {partName: target.partName, instrumentId: target.instrumentId},
                note: "Track name re-created from the local instrument template. Save and close/reopen the score to see the new name in the Mixer (verified: the Mixer refreshes only on score reload, not live)"};
        } catch (e) {
            endCommand(true);
            return {error: e.toString()};
        }
    }
    
    // Mixer / channel properties
    //
    // Writability verified empirically on MuseScore 4.7.5:
    // Channel.volume, pan, chorus, reverb, midiProgram and midiBank are
    // writable and persist in the score - but they are NOT undoable:
    // MuseScore does not register mixer channel changes in the edit
    // history, so restore by writing the original value back.
    // Channel.name and Channel.mute are read-only in the plugin API, and
    // mixer "solo" is not exposed at all - none of these can be set here.

    // Read the full mixer state: parts, instruments, channels and the
    // per-staff playback voice flags.
    function getMixerInfo(params) {
        if (!curScore) return { error: "No score open" };

        var parts = [];
        for (var i = 0; i < curScore.parts.length; i++) {
            var p = curScore.parts[i];
            var startStaff = p.startTrack / 4;
            var endStaff = p.endTrack / 4 - 1;

            var instruments = [];
            for (var n = 0; n < p.instruments.length; n++) {
                var instr = p.instruments[n];
                var channels = [];
                for (var c = 0; c < instr.channels.length; c++) {
                    var ch = instr.channels[c];
                    channels.push({
                        index: c,
                        name: ch.name,
                        midiProgram: ch.midiProgram,
                        midiBank: ch.midiBank,
                        volume: ch.volume,
                        pan: ch.pan,
                        chorus: ch.chorus,
                        reverb: ch.reverb,
                        mute: ch.mute
                    });
                }
                instruments.push({
                    index: n,
                    instrumentId: instr.instrumentId,
                    channels: channels
                });
            }

            var staves = [];
            for (var s = startStaff; s <= endStaff && s < curScore.staves.length; s++) {
                var st = curScore.staves[s];
                staves.push({
                    staff: s,
                    playbackVoice1: st.playbackVoice1,
                    playbackVoice2: st.playbackVoice2,
                    playbackVoice3: st.playbackVoice3,
                    playbackVoice4: st.playbackVoice4
                });
            }

            parts.push({
                part: i,
                partName: p.partName,
                longName: p.longName,
                shortName: p.shortName,
                instrumentId: p.instrumentId,
                startStaff: startStaff,
                endStaff: endStaff,
                instruments: instruments,
                staves: staves
            });
        }
        return { success: true, parts: parts };
    }

    // Set channel (mixer) properties. Only the fields present in params are
    // written; everything else keeps its current value.
    function setChannelProperties(params) {
        if (root.commandDepth) return {error: "setChannelProperties cannot run inside an edit transaction: playback changes are not undoable"};
        if (!curScore) return { error: "No score open" };
        if (params.staff === undefined) return { error: "No staff specified" };

        // Map staff index -> Part, same as setInstrumentSound: a part owns
        // the staff range startTrack/4 .. endTrack/4-1, so a part with
        // several staves (e.g. organ manuals + pedal) is reachable from any
        // of its staves.
        var parts = curScore.parts;
        var target = null;
        for (var i = 0; i < parts.length; i++) {
            var p = parts[i];
            var startStaff = p.startTrack / 4;
            var endStaff = p.endTrack / 4 - 1;
            if (params.staff >= startStaff && params.staff <= endStaff) {
                target = p;
                break;
            }
        }
        if (!target) return { error: "No part owns staff " + params.staff };

        var channel = params.channel !== undefined ? params.channel : 0;

        // Valid ranges. chorus/reverb use MuseScore's 0-100 scale,
        // volume/pan/midiProgram/midiBank the 0-127 MIDI scale.
        var limits = {
            volume: [0, 127],
            pan: [0, 127],
            chorus: [0, 100],
            reverb: [0, 100],
            midiProgram: [0, 127],
            midiBank: [0, 127]
        };
        var toSet = {};
        var count = 0;
        for (var field in limits) {
            if (params[field] !== undefined) {
                var v = params[field];
                if (typeof v !== "number" || !isFinite(v) || Math.floor(v) !== v || v < limits[field][0] || v > limits[field][1]) {
                    return { error: field + " must be an integer between " + limits[field][0] + " and " + limits[field][1] };
                }
                toSet[field] = v;
                count++;
            }
        }
        if (count === 0) {
            return { error: "No writable property given (volume, pan, chorus, reverb, midiProgram, midiBank)" };
        }

        beginCommand();
        try {
            var chans = target.instruments[0].channels;
            if (channel < 0 || channel >= chans.length) {
                endCommand(true);
                return { error: "Channel index out of range: " + channel + " (0-" + (chans.length - 1) + ")" };
            }
            var ch = chans[channel];
            for (var f in toSet) {
                ch[f] = toSet[f];
            }
            endCommand();
            return {
                success: true,
                staff: params.staff,
                channel: channel,
                channelName: ch.name,
                partName: target.partName,
                set: toSet,
                properties: {
                    volume: ch.volume,
                    pan: ch.pan,
                    chorus: ch.chorus,
                    reverb: ch.reverb,
                    midiProgram: ch.midiProgram,
                    midiBank: ch.midiBank
                }
            };
        } catch (e) {
            endCommand(true); // Rollback on error
            return { error: e.toString() };
        }
    }

    // Enable or disable playback for one voice (1-4) of a staff. These are
    // the per-voice playback flags on the Staff (the Mixer voice strips).
    function setVoicePlayback(params) {
        if (root.commandDepth) return {error: "setVoicePlayback cannot run inside an edit transaction: playback changes are not undoable"};
        if (!curScore) return { error: "No score open" };
        if (params.staff === undefined) return { error: "No staff specified" };
        if (params.voice === undefined || params.voice < 1 || params.voice > 4) {
            return { error: "voice must be an integer 1-4" };
        }
        if (params.play === undefined) return { error: "play must be true or false" };

        var staff;
        if (curScore.staves && curScore.staves.length > params.staff) {
            staff = curScore.staves[params.staff];
        } else if (typeof curScore.staff === "function") {
            staff = curScore.staff(params.staff);
        }
        if (!staff) return { error: "Staff not found: " + params.staff };

        beginCommand();
        try {
            if (params.voice === 1) staff.playbackVoice1 = params.play;
            else if (params.voice === 2) staff.playbackVoice2 = params.play;
            else if (params.voice === 3) staff.playbackVoice3 = params.play;
            else staff.playbackVoice4 = params.play;
            endCommand();
            var readback;
            if (params.voice === 1) readback = staff.playbackVoice1;
            else if (params.voice === 2) readback = staff.playbackVoice2;
            else if (params.voice === 3) readback = staff.playbackVoice3;
            else readback = staff.playbackVoice4;
            return {
                success: true,
                staff: params.staff,
                voice: params.voice,
                play: readback,
                message: "Voice " + params.voice + " on staff " + params.staff + (readback ? " plays" : " muted")
            };
        } catch (e) {
            endCommand(true); // Rollback on error
            return { error: e.toString() };
        }
    }

    
    // Set the time signature at the current measure by adding a TimeSig
    // element at the selection's tick, then reselecting that measure.
    function setTimeSignature(params) {
        if (!curScore) return {error: "No score open"};
        try {
            var options = params || {};
            integer(options.numerator, "numerator", 1, 128);
            integer(options.denominator, "denominator", 1, 128);
            if ((options.denominator & (options.denominator - 1)) !== 0)
                throw new Error("denominator must be a power of two");
            syncStateToSelection();
            var tick = selectionState.startTick, stave = selectionState.startStaff;
            withCommand(function() {
                var cursor = createCursor();
                var timesig = newElement(Element.TIMESIG);
                timesig.timesig = fraction(options.numerator, options.denominator);
                cursor.add(timesig);
                var table = measureTable();
                var idx = measureIndexForTick(table.map(function(m) { return m.startTick; }), tick);
                setSelection(table[idx].startTick, table[idx].endTick, stave, stave + 1, root.currentVoice);
            });
            return positionResult(options, "Time signature set");
        } catch (e) { return {error: e.toString()}; }
    }
    
    function setTempo(params) {
        if (!curScore) return {error: "No score open"};
        try {
            params = params || {};
            if (typeof params.bpm !== "number" || !isFinite(params.bpm) || params.bpm <= 0 || params.bpm > 1000)
                throw new Error("bpm must be a number greater than zero and at most 1000");
            syncStateToSelection();
            withCommand(function() {
                var cursor = createCursor();
                var tempo = null;
                var annotations = cursor.segment.annotations;
                for (var i = 0; annotations && i < annotations.length; i++) {
                    if (annotations[i].type === Element.TEMPO_TEXT && annotations[i].staffIdx === cursor.staffIdx) {
                        tempo = annotations[i];
                        break;
                    }
                }
                if (!tempo) {
                    tempo = newElement(Element.TEMPO_TEXT);
                    cursor.add(tempo);
                }
                tempo.text = "<sym>metNoteQuarterUp</sym> = " + params.bpm;
                tempo.tempoFollowText = false;
                tempo.tempo = params.bpm / 60;
                if (Math.abs(tempo.tempo - params.bpm / 60) > .0001)
                    throw new Error("MuseScore rejected the tempo");
            });
            return positionResult(params, "Tempo set to " + params.bpm + " quarter notes per minute");
        } catch (e) { return {error: e.toString()}; }
    }

    function getNoteName(pitch) {
        return ["C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B"][pitch % 12];
    }

    function getDurationName(durationType) {
        return ["LONG", "BREVE", "WHOLE", "HALF", "QUARTER", "EIGHTH", "16TH", "32ND",
            "64TH", "128TH", "256TH", "512TH", "1024TH", "ZERO", "MEASURE", "INVALID"][durationType];
    }

    // Full analysis object: metadata plus every element of every staff and
    // voice bucketed per measure, plus harmony annotations per measure.
    // Empty voices never shift a measure's boundaries; the summary reads
    // the same regardless of the active voice.
    // Score Snapshot 0.1: exact rational read model, separate from legacy summaries.
    // Native wrappers never escape; no undo command or writeScore is involved.
    function snapshotRational(n, d) {
        integer(n, "fraction numerator", -9007199254740991, 9007199254740991);
        integer(d, "fraction denominator", 1, 9007199254740991);
        var a = Math.abs(n), b = d;
        while (b) { var rest = a % b; a = b; b = rest; }
        return {numerator: n / (a || 1), denominator: d / (a || 1)};
    }

    function snapshotFraction(f) {
        if (!f || f.numerator === undefined || f.denominator === undefined)
            throw new Error("Exact fraction API required; integer tick fallback is not allowed");
        return snapshotRational(f.numerator * 4, f.denominator);
    }

    function snapshotCompare(a, b) {
        var left = a.numerator * b.denominator, right = b.numerator * a.denominator;
        integer(left, "fraction product", -9007199254740991, 9007199254740991);
        integer(right, "fraction product", -9007199254740991, 9007199254740991);
        return left - right;
    }

    function getScoreSnapshot(params) {
        try {
            requireScore();
            var out = {format: "score-snapshot", version: "0.1", snapshot_id: "pending",
                source: {application: "musescore-mcp", exporter_version: root.pluginVersion || "development",
                    document_id: null, revision: ""},
                pitch_basis: "sounding", coverage: {
                    structure: "partial", voices: "complete", timing: "complete", pitches: "complete", spelling: "complete",
                    ties: "complete", lyrics: "complete", lyric_spans: "complete", tuplets: "complete",
                    meter: "partial", keys: "unsupported", clefs: "unsupported", transposition: "unknown",
                    grace_notes: "unsupported", cross_staff: "unsupported", percussion: "unsupported",
                    microtones: "unsupported", spanners: "unsupported", layout: "unsupported", playback: "unsupported"},
                warnings: ["Read model only; no live revision guard or edit support.",
                    "Pitch spelling uses concert tpc1 and sounding MIDI, independent of display mode.",
                    "Instrument transposition, keys, clefs, spanners, layout and playback are not transferred.",
                    "Printed measure labels are not transferred; local time signatures are not represented.",
                    "Grace notes, cross-staff notes, percussion and nonzero tuning are rejected."],
                parts: [], staves: [], measures: [], events: [], contexts: []};
            if (curScore.nstaves > 1024) throw new Error("Snapshot exceeds 1024 staves");
            for (var pi = 0; pi < curScore.parts.length; pi++) {
                var part = curScore.parts[pi];
                if (part.hasDrumStaff) throw new Error("Percussion is not supported by Score Snapshot 0.1");
                out.parts.push({id: "part-" + pi, name: part.partName || "", instrument: part.instrumentId || null});
                for (var staff = part.startTrack / 4; staff < part.endTrack / 4; staff++)
                    out.staves.push({id: "staff-" + staff, part_id: "part-" + pi, source_index: staff});
            }
            var frames = [], scans = 0;
            for (var m = curScore.firstMeasure; m; m = m.nextMeasure) {
                if (++scans > 100000) throw new Error("Snapshot measure limit exceeded");
                frames.push({onset: snapshotFraction(m.tick), duration: snapshotFraction(m.ticks),
                    label: null,
                    meter: m.timesigNominal ? m.timesigNominal.numerator + "/" + m.timesigNominal.denominator : null});
            }
            for (var si = 0; si < out.staves.length; si++) {
                if (frames.length * out.staves.length > 100000)
                    throw new Error("Snapshot exceeds 100000 staff measures");
                var s = out.staves[si];
                for (var fi = 0; fi < frames.length; fi++) {
                    var frame = frames[fi];
                    out.measures.push({id: s.id + "-measure-" + fi, staff_id: s.id,
                        ordinal: fi + 1, label: frame.label, onset: frame.onset,
                        duration: frame.duration, meter: frame.meter});
                }
                for (var voice = 0; voice < 4; voice++) {
                    var c = readCursor(s.source_index, voice), mi = 0;
                    while (c.segment) {
                        if (++scans > 100000) throw new Error("Snapshot traversal exceeds 100000 segments");
                        var e = c.element;
                        if (e && (e.name === "Chord" || e.name === "Note" || e.name === "Rest")) {
                            var onset = snapshotFraction(c.fraction);
                            if (!c.staff || typeof c.staff.pitchOffset !== "function"
                                    || typeof c.staff.isDrumStaff !== "function")
                                throw new Error("Exact staff pitch/percussion API is required");
                            if (c.staff.pitchOffset(c.fraction))
                                throw new Error("Active ottavas are not supported");
                            if (c.staff.isDrumStaff(c.fraction))
                                throw new Error("Percussion is not supported");
                            while (mi + 1 < frames.length && snapshotCompare(onset, frames[mi + 1].onset) >= 0) mi++;
                            if (!frames.length) throw new Error("Event without measure");
                            if (e.staffMove) throw new Error("Cross-staff notation is not supported");
                            if (e.noteType || (e.graceNotes && e.graceNotes.length))
                                throw new Error("Grace notes are not supported");
                            var eid = "event-" + out.events.length;
                            var item = {id: eid, staff_id: s.id, measure_id: s.id + "-measure-" + mi,
                                voice: String(voice), onset: onset, duration: snapshotFraction(e.actualDuration),
                                notated_duration: snapshotFraction(e.duration), tuplets: [], tones: [], lyrics: []};
                            var t = e.tuplet, depth = 0;
                            while (t) {
                                if (++depth > 16) throw new Error("Tuplet nesting exceeds 16");
                                item.tuplets.push({actual: t.actualNotes, normal: t.normalNotes});
                                t = t.tuplet;
                            }
                            var notes = e.name === "Rest" ? [] : e.name === "Note" ? [e] : e.notes;
                            for (var ni = 0; ni < notes.length; ni++) {
                                var n = notes[ni];
                                if (n.tuning) throw new Error("Nonzero note tuning is not supported");
                                var accidentalType = integer(n.accidentalType, "accidental type", 0, 255);
                                if (accidentalType > Accidental.SHARP_SHARP)
                                    throw new Error("Microtonal/nonstandard accidentals are not supported");
                                var tpc = integer(n.tpc1, "concert tpc1", -8, 40);
                                var spelling = (tpc + 8) % 7;
                                var alter = Math.floor((tpc + 8) / 7) - 3;
                                var step = ["F", "C", "G", "D", "A", "E", "B"][spelling];
                                var natural = [5, 0, 7, 2, 9, 4, 11][spelling];
                                var octave = (n.pitch - natural - alter) / 12 - 1;
                                integer(octave, "spelled octave", -2, 10);
                                item.tones.push({id: eid + "-tone-" + ni, step: step, alter: alter, octave: octave,
                                    tie_back: !!n.tieBack, tie_forward: !!n.tieForward});
                            }
                            for (var li = 0; e.lyrics && li < e.lyrics.length; li++) {
                                var lyric = e.lyrics[li];
                                if (typeof lyric.plainText !== "string")
                                    throw new Error("Plain lyric text is unavailable");
                                var syllabic = ["single", "begin", "end", "middle"][lyric.syllabic];
                                if (!syllabic) throw new Error("Unknown lyric syllabic value");
                                item.lyrics.push({verse: lyric.verse + 1, text: lyric.plainText,
                                    syllabic: syllabic, span: snapshotFraction(lyric.lyricTicks)});
                            }
                            out.events.push(item);
                            if (out.events.length > 10000) throw new Error("Snapshot exceeds 10000 events");
                        }
                        if (!c.next()) break;
                    }
                }
            }
            // UTF-8 is at most four bytes per JS character: stay below the 16 MiB wire limit.
            if (JSON.stringify(out).length > 2 * 1024 * 1024)
                throw new Error("Snapshot exceeds the initial transfer size limit");
            return {success: true, snapshot: out};
        } catch (e) { return {error: e.toString()}; }
    }

    function getScoreSummary(scope) {
        requireScore();
        var meta = getScoreMetadata({});
        if (actionFailed(meta)) throw new Error(meta.error);
        var score = meta.metadata;
        var firstStaff = 0, lastStaff = curScore.nstaves, firstMeasure = 0;
        var rangeStart = 0, rangeEnd = scoreEndTick();
        if (scope) {
            firstStaff = integer(scope.staff, "staff", 0, curScore.nstaves - 1);
            lastStaff = firstStaff + 1;
            var startMeasure = integer(scope.startMeasure, "startMeasure (1-based)", 1, score.measures.length);
            var endMeasure = scope.endMeasure === undefined ? startMeasure :
                integer(scope.endMeasure, "endMeasure (inclusive)", startMeasure, score.measures.length);
            if (endMeasure - startMeasure >= 16) throw new Error("Read at most 16 measures per range");
            firstMeasure = startMeasure - 1;
            score.measures = score.measures.slice(firstMeasure, endMeasure);
            score.staves = score.staves.slice(firstStaff, lastStaff);
            rangeStart = score.measures[0].startTick;
            rangeEnd = score.measures[score.measures.length - 1].endTick;
            score.scope = {staff: firstStaff, startMeasure: startMeasure, endMeasure: endMeasure,
                startTick: rangeStart, endTick: rangeEnd};
        }
        var boundaries = score.measures.map(function(m) { return m.startTick; });
        for (var mi = 0; mi < score.measures.length; mi++) {
            score.measures[mi].numElements = 0;
            score.measures[mi].harmonies = [];
            score.measures[mi].elements = {};
            for (var bucket = firstStaff; bucket < lastStaff; bucket++)
                score.measures[mi].elements["staff" + bucket] = [];
        }
        for (var stave = firstStaff; stave < lastStaff; stave++) {
            for (var lane = 0; lane < 4; lane++) {
                var walker = readCursor(stave, lane);
                while (walker.segment && walker.tick < rangeEnd) {
                    if (walker.element && walker.tick >= rangeStart) {
                        var idx = measureIndexForTick(boundaries, walker.tick);
                        if (idx < 0 || idx >= score.measures.length)
                            throw new Error("Element outside measure boundaries");
                        var described = processElement(walker.element);
                        described.voice = lane;
                        described.staffIdx = stave;
                        described.startTick = walker.tick;
                        score.measures[idx].elements["staff" + stave].push(described);
                        score.measures[idx].numElements++;
                    }
                    if (!walker.next()) break;
                }
            }
        }
        var harmonies = getHarmonies(scope ? {staff: firstStaff, startTick: rangeStart, endTick: rangeEnd} : {}).harmonies;
        for (var hi = 0; hi < harmonies.length; hi++) {
            var target = harmonies[hi].measure - 1 - firstMeasure;
            if (target >= 0 && target < score.measures.length)
                score.measures[target].harmonies.push(harmonies[hi]);
        }
        return score;
    }

    // Whole score in one reply; the "analysis" key is the established
    // protocol name for the summary object.
    function getScore(params) {
        if (!curScore) return {error: "No score open"};
        try {
            return {success: true, analysis: getScoreSummary()};
        } catch (e) { return {error: e.toString()}; }
    }

    function getScoreRange(params) {
        try {
            return {success: true, analysis: getScoreSummary(params || {})};
        } catch (e) { return {error: e.toString()}; }
    }

    // Get just metadata without iterating all elements (fast)
    function getScoreMetadata(params) {
        if (!curScore) return {error: "No score open"};
        try {
            var meta = {title: curScore.metaTag("workTitle") || curScore.metaTag("title") || "",
                composer: curScore.metaTag("composer") || "", lyricist: curScore.metaTag("lyricist") || "",
                copyright: curScore.metaTag("copyright") || "", numMeasures: curScore.nmeasures,
                numStaves: curScore.nstaves, staves: [], measures: []};
            for (var staff = 0; staff < curScore.nstaves; staff++) {
                var st = curScore.staves[staff];
                var info = {index: staff, name: "staff" + staff, shortName: st.shortName || "",
                    visible: st.visible !== undefined ? st.visible : !st.staffInvisible};
                if (st.part) {
                    info.partName = st.part.partName || "";
                    info.instrument = st.part.instrumentName || st.part.longName || st.part.instrumentId || "";
                }
                meta.staves.push(info);
            }
            var table = measureTable();
            // Signatures are segment elements, not ChordRest annotations. Scan
            // first-staff key changes once; nominal time comes from each measure.
            var changes = [];
            for (var seg = curScore.firstSegment(); seg; seg = seg.next) {
                var keyElement = seg.elementAt(0);
                if (keyElement && keyElement.type === Element.KEYSIG)
                    changes.push({tick: seg.tick, key: keyElement.actualKey});
            }
            var key = curScore.keysig !== undefined ? curScore.keysig : 0;
            var ki = 0;
            for (var i = 0; i < table.length; i++) {
                var measure = table[i];
                while (ki < changes.length && changes[ki].tick <= measure.startTick) key = changes[ki++].key;
                var ts = measure.timeSignature;
                meta.measures.push({measure: i + 1, startTick: measure.startTick,
                    endTick: measure.endTick, durationTicks: measure.durationTicks,
                    timeSignature: ts ? {numerator: ts.numerator, denominator: ts.denominator} : null,
                    keySignature: key});
            }
            return {success: true, metadata: meta};
        } catch (e) { return {error: e.toString()}; }
    }


    // --- Staves: insert at position, move, visibility ---

    // The part owning a staff, via its track range (a part can own several
    // staves; tracks are staff * 4 + voice).
    function partAtStaff(staffIdx) {
        var parts = curScore.parts;
        for (var i = 0; i < parts.length; i++) {
            var first = Math.floor(parts[i].startTrack / 4);
            var last = Math.floor(parts[i].endTrack / 4) - 1;
            if (staffIdx >= first && staffIdx <= last) return parts[i];
        }
        return null;
    }

    function staffOrder() {
        var out = [];
        for (var i = 0; i < curScore.parts.length; i++)
            out.push({part: i, partName: curScore.parts[i].partName,
                instrumentId: curScore.parts[i].instrumentId,
                startTrack: curScore.parts[i].startTrack});
        return out;
    }

    // Insert one staff with the given instrumentId at a 0-based position
    // (default: end of score). appendPart always appends, so for an inner
    // position the new staff is moved into place with the native
    // moveStaves; the resulting order is verified before the transaction
    // commits, and any failure rolls the whole insert back.
    function insertStaff(params) {
        if (!curScore) return {error: "No score open"};
        try {
            params = params || {};
            if (!params.instrumentId) throw new Error("instrumentId is required");
            var position = params.position !== undefined
                ? integer(params.position, "position", 0, curScore.nstaves) : curScore.nstaves;
            withCommand(function() {
                var before = curScore.nstaves;
                if (position === before) {
                    curScore.appendPart(params.instrumentId);
                } else {
                    if (typeof curScore.moveStaves !== "function")
                        throw new Error("moveStaves is not available in this MuseScore build; cannot insert at position " + position);
                    curScore.appendPart(params.instrumentId);
                    curScore.moveStaves([curScore.staves[curScore.nstaves - 1]],
                        curScore.staves[position], 0);
                }
                if (curScore.nstaves !== before + 1)
                    throw new Error("MuseScore did not add a staff");
                var p = partAtStaff(position);
                if (!p || p.instrumentId !== params.instrumentId)
                    throw new Error("Staff at position " + position
                        + " does not carry instrument " + params.instrumentId);
            });
            return {success: true, staff: position, instrumentId: params.instrumentId,
                nstaves: curScore.nstaves, order: staffOrder()};
        } catch (e) { return {error: e.toString()}; }
    }

    // Move one or more staves next to a destination staff (insertMode 0 =
    // before, 1 = after; default 0). Verified: staff count unchanged and
    // every staff's part track range still starts at that staff.
    function moveStaves(params) {
        if (!curScore) return {error: "No score open"};
        try {
            params = params || {};
            if (typeof curScore.moveStaves !== "function")
                throw new Error("moveStaves is not available in this MuseScore build");
            var fromRaw = params.from !== undefined ? params.from : null;
            if (fromRaw === null) throw new Error("from must be a staff index or a non-empty array");
            var from = (Array.isArray(fromRaw) ? fromRaw : [fromRaw]).map(function(f) {
                return integer(f, "from", 0, curScore.nstaves - 1);
            });
            if (!from.length) throw new Error("from must not be empty");
            var toStaff = integer(params.toStaff, "toStaff", 0, curScore.nstaves - 1);
            var mode = params.insertMode !== undefined ? integer(params.insertMode, "insertMode", 0, 1) : 0;
            if (mode === 0 && from.indexOf(toStaff) >= 0)
                throw new Error("destination staff is among the moved staves");
            var before = staffOrder();
            var stavesBefore = curScore.nstaves;
            withCommand(function() {
                var src = from.map(function(f) { return curScore.staves[f]; });
                curScore.moveStaves(src, curScore.staves[toStaff], mode);
                if (curScore.nstaves !== stavesBefore)
                    throw new Error("Staff count changed unexpectedly");
                for (var s = 0; s < curScore.staves.length; s++) {
                    var p = curScore.staves[s].part;
                    if (!p || Math.floor(p.startTrack / 4) > s
                            || Math.floor(p.endTrack / 4) - 1 < s)
                        throw new Error("Part/staff tracks are inconsistent after the move");
                }
            });
            return {success: true, from: from, toStaff: toStaff, insertMode: mode,
                before: before, after: staffOrder()};
        } catch (e) { return {error: e.toString()}; }
    }

    // Show or hide a whole staff in the score (notation visibility, not
    // playback). Undo-aware like other engraving edits.
    function setStaffVisible(params) {
        if (!curScore) return {error: "No score open"};
        try {
            params = params || {};
            var staff = integer(params.staff, "staff", 0, curScore.nstaves - 1);
            if (typeof params.visible !== "boolean") throw new Error("visible must be a boolean");
            withCommand(function() {
                var st = curScore.staves[staff];
                st.visible = params.visible;
                if (st.visible !== params.visible)
                    throw new Error("MuseScore rejected the staff visibility change");
            });
            return {success: true, staff: staff, visible: params.visible,
                staves: staffOrder()};
        } catch (e) { return {error: e.toString()}; }
    }

    // --- Range copy: native copy/paste between staves ---

    // Copy the tick range [startTick, endTick) of one staff onto another
    // staff. Without `voice`, MuseScore's own copy/paste is used, so notes,
    // rests, lyrics and in-range annotations all come along; paste replaces
    // the same tick range on the destination staff, and the result is
    // verified by comparing per-voice snapshots of source and destination.
    // That path re-selects between copy and paste, so it is top level only
    // (native range updates are deferred inside an open edit transaction,
    // e.g. inside run_qml). With `voice` (0-3), only that voice is copied,
    // element-wise (notes/rests/lyrics), which also works nested; the
    // copied voice is verified against the source snapshot.
    // The source defaults to the current selection; dstStaff is required
    // and must differ from the source.
    function copyRange(params) {
        if (!curScore) return {error: "No score open"};
        try {
            params = params || {};
            var voice = params.voice !== undefined ? integer(params.voice, "voice", 0, 3) : null;
            if (voice === null && root.commandDepth)
                throw new Error("copyRange without voice re-selects between copy and paste; run it at top level, not inside run_qml");
            syncStateToSelection();
            var staff = params.srcStaff !== undefined
                ? integer(params.srcStaff, "srcStaff", 0, curScore.nstaves - 1)
                : selectionState.startStaff;
            var dstStaff = integer(params.dstStaff, "dstStaff", 0, curScore.nstaves - 1);
            if (dstStaff === staff) throw new Error("dstStaff must differ from the source staff");
            var start, end;
            if (params.startTick !== undefined || params.endTick !== undefined) {
                start = integer(params.startTick, "startTick", 0, scoreEndTick() - 1);
                end = integer(params.endTick, "endTick", start + 1, scoreEndTick());
            } else {
                start = selectionState.startTick;
                end = selectionState.endTick > start ? selectionState.endTick : scoreEndTick();
            }
            var chordNote = params.chordNote !== undefined && params.chordNote !== null
                ? integer(params.chordNote, "chordNote", 0, 127) : null;
            if (chordNote !== null && voice === null)
                throw new Error("chordNote requires voice (single-voice copy mode)");
            if (voice !== null) {
                var expectedVoice = voiceRangeSnapshot(staff, voice, start, end, chordNote);
                withCommand(function() {
                    var rc = readCursor(staff, voice);
                    while (rc.segment && rc.tick < end) {
                        if (rc.tick >= start) {
                            var el = rc.element;
                            if (el && (el.name === "Chord" || el.name === "Rest")) {
                                var ticks = el.duration ? el.duration.ticks
                                    : (el.actualDuration ? el.actualDuration.ticks : 0);
                                var wc = createCursor({startStaff: dstStaff, voice: voice, startTick: rc.tick});
                                wc.setDuration(ticks, 1920);
                                if (el.name === "Rest") {
                                    wc.addRest();
                                } else {
                                    // chordNote splits chords: copy only the
                                    // picked note, so one target staff per
                                    // chord note (one singer per staff).
                                    var picks = chordNote === null ? el.notes
                                        : (el.notes.length > chordNote ? [el.notes[chordNote]] : []);
                                    if (picks.length === 0) wc.addRest();
                                    for (var n = 0; n < picks.length; n++) {
                                        // Native addNote advances to the next segment.
                                        // Rewind for every chord note and attached lyric.
                                        wc = createCursor({startStaff: dstStaff, voice: voice, startTick: rc.tick});
                                        wc.setDuration(ticks, 1920);
                                        wc.addNote(picks[n].pitch, n > 0);
                                        wc = createCursor({startStaff: dstStaff, voice: voice, startTick: rc.tick});
                                        // MIDI pitch alone loses enharmonic spelling.
                                        var added = wc.element.notes;
                                        for (var an = 0; an < added.length; an++)
                                            if (added[an].pitch === picks[n].pitch)
                                                added[an].tpc = picks[n].tpc;
                                    }
                                    if (el.lyrics && (chordNote === null || chordNote === 0)) {
                                        for (var li = 0; li < el.lyrics.length; li++) {
                                            var l = newElement(Element.LYRICS);
                                            l.text = el.lyrics[li].text;
                                            l.verse = el.lyrics[li].verse;
                                            if (el.lyrics[li].syllabic !== undefined)
                                                l.syllabic = el.lyrics[li].syllabic;
                                            if (el.lyrics[li].lyricTicks)
                                                l.lyricTicks = el.lyrics[li].lyricTicks;
                                            wc.add(l);
                                        }
                                    }
                                }
                            }
                        }
                        if (!rc.next()) break;
                    }
                    var afterVoice = voiceRangeSnapshot(dstStaff, voice, start, end);
                    if (JSON.stringify(afterVoice) !== JSON.stringify(expectedVoice)) {
                        var mismatch = 0;
                        while (mismatch < Math.min(afterVoice.length, expectedVoice.length)
                                && JSON.stringify(afterVoice[mismatch]) === JSON.stringify(expectedVoice[mismatch]))
                            mismatch++;
                        throw new Error("Voice copy could not be verified against the source at event "
                            + mismatch + "; expected " + JSON.stringify(expectedVoice[mismatch])
                            + "; actual " + JSON.stringify(afterVoice[mismatch])
                            + ". Edit rolled back. For tied notes use whole-staff native copy; single-voice copy does not recreate ties.");
                    }
                });
                return {success: true, srcStaff: staff, dstStaff: dstStaff, voice: voice,
                    chordNote: chordNote, startTick: start, endTick: end, mode: "voice"};
            }
            var expected = [];
            for (var v = 0; v < 4; v++) expected.push(voiceRangeSnapshot(staff, v, start, end));
            prepareCommandSelection(start, end, staff, staff + 1);
            var prefixes = root.copyPastePrefix ? [root.copyPastePrefix] : [];
            ["action://notation/", ""].forEach(function(p) {
                if (prefixes.indexOf(p) < 0) prefixes.push(p);
            });
            var copied = false;
            for (var ci = 0; ci < prefixes.length && !copied; ci++) {
                try {
                    if (cmd(prefixes[ci] + "copy") === false) continue;
                    copied = true;
                } catch (e) { /* try the next candidate code */ }
            }
            if (!copied) throw new Error("copy command failed on this MuseScore build");
            selectRangeChecked(start, end, dstStaff, dstStaff + 1);
            var working = null;
            for (var pi = 0; pi < prefixes.length; pi++) {
                try {
                    withCommand(function() {
                        cmd(prefixes[pi] + "paste");
                        var after = [];
                        for (var v2 = 0; v2 < 4; v2++)
                            after.push(voiceRangeSnapshot(dstStaff, v2, start, end));
                        if (JSON.stringify(after) !== JSON.stringify(expected))
                            throw new Error("Pasted content does not match the source range");
                    });
                    working = prefixes[pi];
                    break;
                } catch (candidateError) {
                    logEvent("Paste candidate rejected: " + prefixes[pi] + "paste");
                }
            }
            if (working === null) throw new Error("paste failed; all candidates rolled back");
            root.copyPastePrefix = working;
            return {success: true, srcStaff: staff, dstStaff: dstStaff,
                startTick: start, endTick: end, mode: "paste", pastedVia: working + "paste"};
        } catch (e) { return {error: e.toString()}; }
    }

    // Remove all rests in one voice of a staff within a tick range (default
    // whole score) - the "cleanup" step after normalizing a copy staff into
    // voice 0 with swapVoices. Refuses to touch pitched content. The removal
    // is verified by walking the voice again afterwards.
    function clearVoice(params) {
        if (!curScore) return {error: "No score open"};
        try {
            params = params || {};
            var staff = integer(params.staff, "staff", 0, curScore.nstaves - 1);
            var voice = integer(params.voice, "voice", 0, 3);
            var start = params.startTick !== undefined ? integer(params.startTick, "startTick", 0, 2147483647) : 0;
            var end = params.endTick !== undefined ? integer(params.endTick, "endTick", start, 2147483647)
                : scoreEndTick();
            var rests = [], others = 0;
            var rc = readCursor(staff, voice);
            while (rc.segment && rc.tick < end) {
                if (rc.tick >= start && rc.element) {
                    if (rc.element.name === "Rest") rests.push({tick: rc.tick, el: rc.element});
                    else if (rc.element.name === "Chord" || rc.element.name === "Note") others++;
                }
                if (!rc.next()) break;
            }
            if (others > 0)
                throw new Error("Voice " + (voice + 1) + " on staff " + staff + " has " + others
                    + " pitched element(s) in range; clearVoice only removes rests");
            var removed = 0;
            if (rests.length) {
                withCommand(function() {
                    curScore.selection.clear();
                    for (var i = 0; i < rests.length; i++)
                        if (!curScore.selection.select(rests[i].el, true))
                            throw new Error("Could not select the rest at tick " + rests[i].tick);
                    cmd(isMuseScore47OrLater() ? "action://notation/delete" : "delete");
                    var check = readCursor(staff, voice);
                    while (check.segment && check.tick < end) {
                        if (check.tick >= start && check.element && check.element.name === "Rest")
                            throw new Error("A rest survived the delete at tick " + check.tick);
                        if (!check.next()) break;
                    }
                    removed = rests.length;
                });
            }
            return {success: true, staff: staff, voice: voice, removedRests: removed};
        } catch (e) { return {error: e.toString()}; }
    }

    // Filter a native whole-staff copy after the wanted voice has been
    // exchanged into voice 0. Retain native note/tie/tuplet objects.
    function extractVoice(params) {
        if (!curScore) return {error: "No score open"};
        try {
            params = params || {};
            var staff = integer(params.staff, "staff", 0, curScore.nstaves - 1);
            var pick = params.chordNote === undefined ? 0 : integer(params.chordNote, "chordNote", 0, 127);
            var start = params.startTick === undefined ? 0 : integer(params.startTick, "startTick", 0, scoreEndTick() - 1);
            var end = params.endTick === undefined ? scoreEndTick() : integer(params.endTick, "endTick", start + 1, scoreEndTick());
            var expected = voiceRangeSnapshot(staff, 0, start, end);
            for (var i = 0; i < expected.length; i++) {
                var ev = expected[i];
                if (ev.name === "Chord") {
                    if (ev.notes.length > 1 && pick >= ev.notes.length)
                        throw new Error("chordNote exceeds chord size at tick " + ev.startTick);
                    ev.notes = [ev.notes.length === 1 ? ev.notes[0] : ev.notes[pick]];
                }
            }
            var removedNotes = 0, removedElements = 0;
            withCommand(function() {
                for (var voice = 0; voice < 4; voice++) {
                    var c = readCursor(staff, voice), positions = [];
                    for (var walk = 0; c.segment && c.tick < end && walk < 100000; walk++) {
                        if (c.tick >= start && c.element && (c.element.name === "Chord" || c.element.name === "Rest"))
                            positions.push(c.tick);
                        if (!c.next()) break;
                    }
                    for (var p = positions.length - 1; p >= 0; p--) {
                        var at = createCursor({startStaff: staff, voice: voice, startTick: positions[p]});
                        var el = at.element;
                        if (voice > 0) {
                            removeElement(el);
                            removedElements++;
                        } else if (el.name === "Chord" && el.notes.length > 1) {
                            var keep = el.notes[pick].pitch;
                            for (var n = el.notes.length - 1; n >= 0; n--) {
                                // Re-read after each deletion; never reuse a removed wrapper.
                                at = createCursor({startStaff: staff, voice: 0, startTick: positions[p]});
                                if (at.element.notes[n].pitch !== keep) {
                                    removeElement(at.element.notes[n]);
                                    removedNotes++;
                                }
                            }
                        }
                    }
                }
                if (JSON.stringify(voiceRangeSnapshot(staff, 0, start, end)) !== JSON.stringify(expected))
                    throw new Error("Extracted voice differs from the expected pitches, ties, rhythm or lyrics");
                for (var v = 1; v < 4; v++) {
                    var other = voiceRangeSnapshot(staff, v, start, end);
                    for (var j = 0; j < other.length; j++)
                        if (other[j].name !== "Rest") throw new Error("Another voice still has notes");
                }
            });
            return {success: true, staff: staff, voice: 0, chordNote: pick,
                unison: true, removedNotes: removedNotes, removedElements: removedElements};
        } catch (e) { return {error: e.toString()}; }
    }

    // Copy ordinary key signatures, independently of notes and transposition.
    // Generated system headers are layout artifacts, not key-change events.
    function copyKeySignatures(params) {
        if (!curScore) return {error: "No score open"};
        try {
            params = params || {};
            var src = integer(params.srcStaff, "srcStaff", 0, curScore.nstaves - 1);
            var dst = integer(params.dstStaff, "dstStaff", 0, curScore.nstaves - 1);
            if (src === dst) throw new Error("Source and destination must differ");
            var events = [], removals = [], before = [];
            for (var v = 0; v < 4; v++) before.push(voiceRangeSnapshot(dst, v, 0, scoreEndTick()));
            var initial = readCursor(src, 0).keySignature;
            integer(initial, "source initial key", -7, 7);
            for (var seg = curScore.firstSegment(), walk = 0; seg && walk < 100000; seg = seg.next, walk++) {
                var source = seg.elementAt(src * 4), target = seg.elementAt(dst * 4);
                if (source && source.type === Element.KEYSIG && !source.generated) {
                    integer(source.actualKey, "source key", -7, 7);
                    events.push({tick: seg.tick, key: source.actualKey});
                }
                if (target && target.type === Element.KEYSIG && (!target.generated || seg.tick === 0))
                    removals.push(seg.tick);
            }
            if (!events.length || events[0].tick !== 0) events.unshift({tick: 0, key: initial});
            var measures = measureTable();
            // Validate exact target positions before deleting anything.
            for (var i = 0; i < events.length; i++)
                createCursor({startStaff: dst, voice: 0, startTick: events[i].tick});
            withCommand(function() {
                for (var r = 0; r < removals.length; r++) {
                    for (var s = curScore.firstSegment(), scan = 0; s && scan < 100000; s = s.next, scan++) {
                        if (s.tick > removals[r]) break;
                        if (s.tick !== removals[r]) continue;
                        var old = s.elementAt(dst * 4);
                        if (old && old.type === Element.KEYSIG) { removeElement(old); break; }
                    }
                }
                for (var j = 0; j < events.length; j++) {
                    var key = newElement(Element.KEYSIG);
                    key.actualKey = events[j].key;
                    createCursor({startStaff: dst, voice: 0, startTick: events[j].tick}).add(key);
                }
                var checks = measures.map(function(m) { return m.startTick; });
                for (var e = 0; e < events.length; e++) checks.push(events[e].tick);
                for (var k = 0; k < checks.length; k++) {
                    var from = createCursor({startStaff: src, voice: 0, startTick: checks[k]});
                    var to = createCursor({startStaff: dst, voice: 0, startTick: checks[k]});
                    if (from.keySignature !== to.keySignature)
                        throw new Error("Key signature mismatch at tick " + checks[k]);
                }
                for (var voice = 0; voice < 4; voice++)
                    if (JSON.stringify(before[voice]) !== JSON.stringify(voiceRangeSnapshot(dst, voice, 0, scoreEndTick())))
                        throw new Error("Key copy changed notes, spelling, rhythm, ties or lyrics");
            });
            return {success: true, srcStaff: src, dstStaff: dst, keySignatures: events};
        } catch (e) { return {error: e.toString()}; }
    }

    // Copy shared syllables at exact chord positions, preserving explicit
    // destination verses. Report every missing target instead of snapping.
    function copyLyrics(params) {
        if (!curScore) return {error: "No score open"};
        try {
            params = params || {};
            var src = integer(params.srcStaff, "srcStaff", 0, curScore.nstaves - 1);
            var dst = integer(params.dstStaff, "dstStaff", 0, curScore.nstaves - 1);
            var sv = params.srcVoice === undefined ? 0 : integer(params.srcVoice, "srcVoice", 0, 3);
            var dv = params.dstVoice === undefined ? 0 : integer(params.dstVoice, "dstVoice", 0, 3);
            if (src === dst && sv === dv) throw new Error("Source and destination must differ");
            var source = readCursor(src, sv), syllables = [];
            for (var walk = 0; source.segment && walk < 100000; walk++) {
                var e = source.element;
                for (var li = 0; e && e.lyrics && li < e.lyrics.length; li++) {
                    var lyric = e.lyrics[li];
                    syllables.push({tick: source.tick, text: lyric.text, verse: lyric.verse,
                        syllabic: lyric.syllabic,
                        length: lyric.lyricTicks ? lyric.lyricTicks.ticks : 0});
                }
                if (!source.next()) break;
            }
            var protectedSpans = [], scan = readCursor(dst, dv);
            for (var steps = 0; scan.segment && steps < 100000; steps++) {
                var chord = scan.element;
                for (var ix = 0; chord && chord.lyrics && ix < chord.lyrics.length; ix++) {
                    var own = chord.lyrics[ix];
                    if (own.lyricTicks && own.lyricTicks.ticks > 0)
                        protectedSpans.push({start: scan.tick, end: scan.tick + own.lyricTicks.ticks, verse: own.verse});
                }
                if (!scan.next()) break;
            }
            var copied = 0, existing = 0, unmatched = [], protectedLyrics = [];
            withCommand(function() {
                for (var i = 0; i < syllables.length; i++) {
                    var s = syllables[i];
                    var c = createCursor({startStaff: dst, voice: dv, startTick: s.tick});
                    if (!c.segment || c.tick !== s.tick || !c.element || c.element.name !== "Chord") {
                        unmatched.push({tick: s.tick, text: s.text, reason: "No chord at exact tick"});
                        continue;
                    }
                    var found = false;
                    for (var j = 0; c.element.lyrics && j < c.element.lyrics.length; j++)
                        if (c.element.lyrics[j].verse === s.verse) found = true;
                    if (found) { existing++; continue; }
                    var protectedBy = null;
                    for (var span = 0; span < protectedSpans.length; span++) {
                        var ps = protectedSpans[span];
                        if (ps.verse === s.verse && s.tick > ps.start && s.tick <= ps.end) protectedBy = ps.start;
                    }
                    if (protectedBy !== null) {
                        protectedLyrics.push({tick: s.tick, text: s.text, melismaStart: protectedBy});
                        continue;
                    }
                    var added = newElement(Element.LYRICS);
                    added.text = s.text;
                    added.verse = s.verse;
                    if (s.syllabic !== undefined) added.syllabic = s.syllabic;
                    added.lyricTicks = fraction(s.length, 1920);
                    c.add(added);
                    var verified = false;
                    for (var k = 0; c.element.lyrics && k < c.element.lyrics.length; k++) {
                        var check = c.element.lyrics[k];
                        if (check.verse === s.verse && check.text === s.text
                                && (s.syllabic === undefined || check.syllabic === s.syllabic)
                                && (!check.lyricTicks || check.lyricTicks.ticks === s.length)) verified = true;
                    }
                    if (!verified) throw new Error("Could not verify copied lyric at tick " + s.tick);
                    copied++;
                }
            });
            return {success: true, copied: copied, existing: existing, unmatched: unmatched, protectedLyrics: protectedLyrics};
        } catch (e) { return {error: e.toString()}; }
    }

    // --- Lyrics: read, set, transform ---

    // All lyric syllables in a staff/tick range, with position and verse.
    function lyricEntries(params) {
        params = params || {};
        var startStaff = params.staff !== undefined ? params.staff
            : (params.startStaff !== undefined ? params.startStaff : 0);
        var endStaff = params.staff !== undefined ? params.staff
            : (params.endStaff !== undefined ? params.endStaff : curScore.nstaves - 1);
        integer(startStaff, "startStaff", 0, curScore.nstaves - 1);
        integer(endStaff, "endStaff (inclusive)", startStaff, curScore.nstaves - 1);
        var start = params.startTick !== undefined ? integer(params.startTick, "startTick", 0, 2147483647) : 0;
        var end = params.endTick !== undefined ? integer(params.endTick, "endTick", start, 2147483647)
            : scoreEndTick() + 1;
        var boundaries = measureBoundaries();
        var out = [];
        for (var staff = startStaff; staff <= endStaff; staff++) {
            for (var voice = 0; voice < 4; voice++) {
                var c = readCursor(staff, voice);
                while (c.segment && c.tick < end) {
                    var el = c.element;
                    if (c.tick >= start && el && el.lyrics) {
                        for (var li = 0; li < el.lyrics.length; li++)
                            out.push({staff: staff, voice: voice, tick: c.tick,
                                measure: measureIndexForTick(boundaries, c.tick) + 1,
                                index: li, text: el.lyrics[li].text,
                                verse: el.lyrics[li].verse});
                    }
                    if (!c.next()) break;
                }
            }
        }
        return out;
    }

    function getLyrics(params) {
        if (!curScore) return {error: "No score open"};
        try { return {success: true, lyrics: lyricEntries(params)}; }
        catch (e) { return {error: e.toString()}; }
    }

    // Overwrite one existing lyric syllable at an exact chord/rest position.
    // Creating brand-new lyrics is supported through copyLyrics or copyRange (native
    // paste), so this action refuses positions without an existing syllable.
    function setLyric(params) {
        if (!curScore) return {error: "No score open"};
        try {
            params = params || {};
            var staff = integer(params.staff, "staff", 0, curScore.nstaves - 1);
            var tick = integer(params.tick, "tick", 0, Math.max(0, scoreEndTick() - 1));
            var voice = params.voice !== undefined ? integer(params.voice, "voice", 0, 3) : 0;
            var index = params.index !== undefined ? integer(params.index, "index", 0, 2147483647) : 0;
            if (typeof params.text !== "string") throw new Error("text must be a string");
            withCommand(function() {
                var cursor = createCursor({startStaff: staff, voice: voice, startTick: tick});
                var el = cursor.element;
                if (!el || !el.lyrics || !el.lyrics[index])
                    throw new Error("No lyric at staff " + staff + ", tick " + tick
                        + ", voice " + voice + ", index " + index);
                el.lyrics[index].text = params.text;
            });
            return {success: true, staff: staff, tick: tick, voice: voice, index: index,
                text: params.text};
        } catch (e) { return {error: e.toString()}; }
    }

    // Apply ordered [from, to] replacement rules to lyric syllables in a
    // range - the declarative form of a pronunciation remapping (e.g.
    // Swedish to Cantai-friendly English). With wholeSyllable: true a rule
    // fires only when the entire syllable equals `from` (case-insensitive;
    // the original first letter's case is kept on the replacement).
    // Otherwise rules are plain case-sensitive substring replacements
    // applied in order. One undo step for the whole run.
    function transformLyrics(params) {
        if (!curScore) return {error: "No score open"};
        try {
            params = params || {};
            if (!Array.isArray(params.rules)) throw new Error("rules must be an array of [from, to] pairs");
            var rules = params.rules.map(function(r, i) {
                if (!Array.isArray(r) || r.length !== 2
                        || typeof r[0] !== "string" || typeof r[1] !== "string")
                    throw new Error("rules[" + i + "] must be [string, string]");
                return [r[0], r[1]];
            });
            var whole = params.wholeSyllable !== undefined ? params.wholeSyllable : false;
            if (typeof whole !== "boolean") throw new Error("wholeSyllable must be a boolean");
            var targets = lyricEntries({staff: params.staff, startStaff: params.startStaff,
                endStaff: params.endStaff, startTick: params.startTick, endTick: params.endTick});
            var changed = 0, samples = [];
            withCommand(function() {
                for (var i = 0; i < targets.length; i++) {
                    var t = targets[i];
                    var cursor = createCursor({startStaff: t.staff, voice: t.voice, startTick: t.tick});
                    var el = cursor.element;
                    if (!el || !el.lyrics || !el.lyrics[t.index]) continue;
                    var ly = el.lyrics[t.index];
                    var orig = ly.text, cur = orig;
                    for (var r = 0; r < rules.length; r++) {
                        if (whole) {
                            if (cur.toLowerCase() === rules[r][0].toLowerCase()) {
                                var rep = rules[r][1];
                                if (orig.length && orig.charAt(0) === orig.charAt(0).toUpperCase()
                                        && orig.charAt(0) !== orig.charAt(0).toLowerCase())
                                    rep = rep.charAt(0).toUpperCase() + rep.slice(1);
                                cur = rep;
                            }
                        } else {
                            cur = cur.split(rules[r][0]).join(rules[r][1]);
                        }
                    }
                    if (cur !== orig) {
                        ly.text = cur;
                        changed++;
                        if (samples.length < 20)
                            samples.push({staff: t.staff, tick: t.tick, from: orig, to: cur});
                    }
                }
            });
            return {success: true, changed: changed, ruleCount: rules.length, samples: samples};
        } catch (e) { return {error: e.toString()}; }
    }

    // --- Instrument changes ("Byt instrument" elements) ---
    //
    // Terminology: a "system" in the instrument sense runs unbroken through
    // the score and is changed with InstrumentChange elements - NOT with
    // layout breaks. Layout breaks (see below) only control ackolad
    // (system-line) breaking and belong to the layout sense of "system".

    // Find an existing Instrument object by template id, reusing a part's
    // instrument so the change element carries a real Instrument.
    function instrumentObjectFor(instrumentId) {
        var parts = curScore.parts;
        for (var i = 0; i < parts.length; i++) {
            var instruments = parts[i].instruments;
            for (var j = 0; j < instruments.length; j++)
                if (instruments[j].instrumentId === instrumentId)
                    return instruments[j];
        }
        return null;
    }

    function instrumentChangeEntries(params) {
        params = params || {};
        var startStaff = params.staff !== undefined ? params.staff
            : (params.startStaff !== undefined ? params.startStaff : 0);
        var endStaff = params.staff !== undefined ? params.staff
            : (params.endStaff !== undefined ? params.endStaff : curScore.nstaves - 1);
        integer(startStaff, "startStaff", 0, curScore.nstaves - 1);
        integer(endStaff, "endStaff (inclusive)", startStaff, curScore.nstaves - 1);
        var start = params.startTick !== undefined ? integer(params.startTick, "startTick", 0, 2147483647) : 0;
        var end = params.endTick !== undefined ? integer(params.endTick, "endTick", start, 2147483647)
            : scoreEndTick() + 1;
        var boundaries = measureBoundaries();
        var out = [];
        for (var seg = curScore.firstSegment(); seg; seg = seg.next) {
            if (seg.tick < start) continue;
            if (seg.tick >= end) break;
            var annotations = seg.annotations;
            for (var i = 0; annotations && i < annotations.length; i++) {
                var ann = annotations[i];
                if (ann.type !== Element.INSTRUMENT_CHANGE) continue;
                var staff = Math.floor((ann.track !== undefined ? ann.track : 0) / 4);
                if (staff < startStaff || staff > endStaff) continue;
                out.push({staff: staff, tick: seg.tick,
                    measure: measureIndexForTick(boundaries, seg.tick) + 1,
                    instrumentId: ann.instrument && ann.instrument.instrumentId !== undefined
                        ? ann.instrument.instrumentId : null,
                    text: ann.text !== undefined ? ann.text : null});
            }
        }
        return out;
    }

    function getInstrumentChanges(params) {
        if (!curScore) return {error: "No score open"};
        try { return {success: true, instrumentChanges: instrumentChangeEntries(params)}; }
        catch (e) { return {error: e.toString()}; }
    }

    // Place, replace or remove (instrumentId "") an instrument-change
    // element at an exact staff/tick position. This is the "system" in the
    // instrument sense: the staff keeps its layout but switches instrument
    // from that point on. One undo step, verified by reading back.
    function setInstrumentChange(params) {
        if (!curScore) return {error: "No score open"};
        try {
            params = params || {};
            var staff = integer(params.staff, "staff", 0, curScore.nstaves - 1);
            var tick = integer(params.tick, "tick", 0, Math.max(0, scoreEndTick() - 1));
            if (typeof params.instrumentId !== "string") throw new Error("instrumentId must be a string (\"\" removes)");
            withCommand(function() {
                var cursor = createCursor({startStaff: staff, voice: 0, startTick: tick});
                var seg = cursor.segment;
                if (!seg) throw new Error("No segment at tick " + tick);
                var existing = [];
                var annotations = seg.annotations;
                for (var i = 0; annotations && i < annotations.length; i++)
                    if (annotations[i].type === Element.INSTRUMENT_CHANGE
                            && Math.floor((annotations[i].track || 0) / 4) === staff)
                        existing.push(annotations[i]);
                for (var r = 0; r < existing.length; r++) {
                    if (typeof seg.remove !== "function")
                        throw new Error("Segment.remove is not available in this MuseScore build");
                    seg.remove(existing[r]);
                }
                if (params.instrumentId !== "") {
                    var inst = instrumentObjectFor(params.instrumentId);
                    if (!inst) throw new Error("No part in the score uses instrumentId " + params.instrumentId);
                    var ic = newElement(Element.INSTRUMENT_CHANGE);
                    if (typeof ic.setInstrument === "function") ic.setInstrument(inst);
                    else ic.instrument = inst;
                    cursor.add(ic);
                }
                var after = instrumentChangeEntries({staff: staff, startTick: tick, endTick: tick + 1});
                var wanted = params.instrumentId !== "";
                if ((after.length > 0) !== wanted)
                    throw new Error("Instrument change could not be verified at staff " + staff + ", tick " + tick);
                if (wanted && after[0].instrumentId !== params.instrumentId)
                    throw new Error("Instrument change carries " + after[0].instrumentId
                        + ", not " + params.instrumentId);
            });
            return {success: true, staff: staff, tick: tick, instrumentId: params.instrumentId,
                instrumentChanges: instrumentChangeEntries({staff: staff})};
        } catch (e) { return {error: e.toString()}; }
    }

    // --- Layout breaks (ackoladbrytning / system-line breaks) ---
    //
    // Terminology: these actions control where a new ackolad (layout
    // system, a line of staves) begins - the layout sense of "system".
    // They say nothing about instrument systems; use setInstrumentChange
    // for those.

    function layoutBreakTypeValue(type) {
        var name = String(type).toUpperCase().replace(/-/g, "_");
        if (name === "NONE") name = "NOBREAK";
        if (name === "SYSTEM") name = "LINE";
        if (typeof LayoutBreakType !== "undefined" && LayoutBreakType[name] !== undefined)
            return LayoutBreakType[name];
        var fallback = {PAGE: 0, LINE: 1, SECTION: 2, NOBREAK: 3};
        if (fallback[name] === undefined)
            throw new Error("type must be one of page, line (system), section, none");
        return fallback[name];
    }

    function measureAt(index) {
        var m = curScore.firstMeasure;
        for (var i = 0; m && i < index; i++) m = m.nextMeasure;
        if (!m) throw new Error("No measure at index " + index);
        return m;
    }

    function getLayoutBreaks(params) {
        if (!curScore) return {error: "No score open"};
        try {
            var table = measureTable();
            var out = [];
            for (var i = 0; i < table.length; i++) {
                var m = measureAt(i);
                if (m.layoutBreak)
                    out.push({measure: i + 1, startTick: table[i].startTick,
                        type: m.layoutBreak.layoutBreakType});
            }
            return {success: true, layoutBreaks: out};
        } catch (e) { return {error: e.toString()}; }
    }

    // Set (or clear, type "none") the layout break on a 1-based measure.
    // "line"/"system" starts a new system there, "page" a new page,
    // "section" a new section. One undo step; verified by reading the
    // measure's layout break back.
    function setLayoutBreak(params) {
        if (!curScore) return {error: "No score open"};
        try {
            params = params || {};
            var table = measureTable();
            var index = integer(params.measure, "measure (1-based)", 1, table.length) - 1;
            var value = layoutBreakTypeValue(params.type);
            var noneValue = layoutBreakTypeValue("none");
            withCommand(function() {
                var m = measureAt(index);
                if (typeof m.add !== "function" || typeof m.remove !== "function")
                    throw new Error("Measure add/remove is not available in this MuseScore build");
                if (m.layoutBreak) m.remove(m.layoutBreak);
                if (value !== noneValue) {
                    var lb = newElement(Element.LAYOUT_BREAK);
                    lb.layoutBreakType = value;
                    m.add(lb);
                }
                var present = !!m.layoutBreak;
                if (present !== (value !== noneValue))
                    throw new Error("Layout break could not be verified on measure " + (index + 1));
            });
            return {success: true, measure: index + 1, type: params.type,
                layoutBreaks: getLayoutBreaks({}).layoutBreaks};
        } catch (e) { return {error: e.toString()}; }
    }

    // Plugin launch: open the WebSocket server once on the fixed port and
    // seed the selection mirror if a score is already open. Every connecting
    // client gets its own message handler; each request is answered
    // asynchronously with the processMessage envelope.
    onRun: {
        logEvent("Starting API Server on port 8765 (MuseScore binds all interfaces)");
        api.websocketserver.listen(8765, function(clientId) {
            api.websocketserver.onMessage(clientId, function(message) {
                processMessage(message, clientId);
            });
        });
        if (curScore) initCursorState();
    }
}
