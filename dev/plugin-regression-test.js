// Regression tests for real plugin functions with a model of the native
// cursor and boolean undo lock. Native layout/command integration needs MuseScore.
const assert = require('node:assert/strict');
const {loadPlugin, plain} = require('./plugin-test-support');
const Element = {CHORD: 1, REST: 2, TIMESIG: 3, KEYSIG: 4, TEMPO_TEXT: 5, HARMONY: 99,
    LAYOUT_BREAK: 6, LYRICS: 7, INSTRUMENT_CHANGE: 8};
const clone = value => JSON.parse(JSON.stringify(value));

function fixture(options = {}) {
    const nativeFraction = ticks => Object.defineProperties({ticks}, {
        numerator:{value:ticks},denominator:{value:1920}});
    let state = {
        measures: [480, 1920, 1440, 1920], // pickup, 4/4, 3/4, 4/4
        tracks: {
            0: [{tick:0,pitches:[60],duration:480,lyrics:[{text:'a\u030a',verse:0}]}, {tick:480,pitches:[60],duration:1920},
                {tick:2400,pitches:[62],duration:1440}, {tick:3840,pitches:[67],duration:1920}],
            1: [{tick:0,pitches:[60],duration:480}, {tick:480,pitches:[64,67],duration:960},
                {tick:1440,pitches:[],duration:960}, {tick:2400,pitches:[65],duration:1440}],
            4: [{tick:0,pitches:[48],duration:480}, {tick:480,pitches:[48],duration:1920},
                {tick:2400,pitches:[50],duration:1440}, {tick:3840,pitches:[55],duration:1920}],
            5: [{tick:0,pitches:[48],duration:480}, {tick:480,pitches:[52],duration:1920},
                {tick:2400,pitches:[53],duration:1440}],
        },
        keys: {0: {0: -1, 2400: 2}},
        annotations: {},
        breaks: {}, // measure start tick -> LayoutBreak element
    };
    if (options.lyricsEverywhere) state.tracks[0].forEach((e,i)=>e.lyrics=[{text:"word"+i,verse:0}]);
    if (options.targetMelisma) state.tracks[4][0].lyrics=[{text:"own",verse:0,lyricTicks:{ticks:2400}}];
    if (options.enharmonic) state.tracks[0][0].tpcs=[5];
    if (options.tied) state.tracks[0][0].tieForward = true;
    if (options.lyric) state.tracks[0][0].lyrics[0] = clone(options.lyric);
    if (options.lateDivisi) state.tracks[0].at(-1).pitches=[60,64,67];
    let saved, savedScore, active = false, locked = false, nativeStarts = 0, nativeEnds = 0;
    const history = [];
    const commandCalls = [];
    let clipboard = null;
    function measures() {
        let tick = 0;
        const table = state.measures.map((length, index) => {
            const m = {tick:nativeFraction(tick), ticks:nativeFraction(length), no:index+1,noOffset:0,
                timesigNominal:{numerator:index===2 ? 3 : 4, denominator:4}};
            tick += length;
            return m;
        });
        table.forEach((m, i) => {
            m.nextMeasure = table[i + 1] || null;
            const mt = m.tick.ticks;
            Object.defineProperty(m, 'layoutBreak', {get: () => state.breaks[mt] || null});
            m.add = el => { state.breaks[mt] = el; };
            m.remove = el => { if (state.breaks[mt] === el) delete state.breaks[mt]; };
        });
        return table;
    }
    const end = () => state.measures.reduce((a,b) => a+b,0);
    function wrap(event, track) {
        if (!event) return null;
        const notes = event.pitches.map((pitch,index) => ({pitch,
            get tpc1() {return event.concertTpcs ? event.concertTpcs[index]
                : [14,21,16,23,18,13,20,15,22,17,24,19][pitch % 12];},
            get tuning() {return event.tuning || 0;},
            get accidentalType() {return event.accidentalType || 0;},
            get tpc() {return event.tpcs ? event.tpcs[index] : pitch % 12;},
            set tpc(value) {event.tpcs ||= event.pitches.map(p=>p % 12);event.tpcs[index]=value;},
            tieForward:event.tieForward, tieBack:event.tieBack, _event:event, _noteIndex:index}));
        return {name:notes.length ? 'Chord':'Rest', type:notes.length ? Element.CHORD:Element.REST,
            voice:track % 4, staffIdx:Math.floor(track/4), track, notes, _event:event,
            fraction:event.onsetFraction || nativeFraction(event.tick),
            actualDuration:event.actualFraction || nativeFraction(event.duration),
            duration:nativeFraction(event.notatedTicks ?? event.duration),
            noteType:event.noteType || 0, staffMove:event.staffMove || 0, graceNotes:event.graceNotes || [],
            durationType:{type:2,dots:0}, tuplet:event.tuplet || null,
            lyrics:(event.lyrics || []).map(lyric=>({
                get text() {return lyric.text;}, set text(value) {lyric.text=value;},
                get plainText() {return lyric.plainText ?? lyric.text;},verse:lyric.verse,
                syllabic:lyric.syllabic ?? 0,
                lyricTicks:lyric.lyricTicks ? nativeFraction(lyric.lyricTicks.ticks) : nativeFraction(0)})), visible:true};
    }
    function segment(tick) {
        return {tick, annotations:state.annotations[tick] || [],
            elementAt(track) {return wrap((state.tracks[track] || []).find(e=>e.tick===tick),track);},
            remove(el) {const a=state.annotations[tick] || []; const i=a.indexOf(el); if (i>=0) a.splice(i,1);}};
    }
    let range = {start:0,end:480,staff:0,endStaff:1};
    let selectedElements = [];
    const selection = {
        get startSegment() {return range && !range.planned ? {tick:range.start}:null;},
        get endSegment() {return range && range.end < end() ? {tick:range.end}:null;},
        get startStaff() {return range ? range.staff:0;},
        get endStaff() {return range ? range.endStaff:1;},
        elements: [],
        select(el, add) {
            if (!el || el.track === undefined || !el.fraction) return false;
            if (!add) selectedElements = [];
            selectedElements.push({track: el.track, tick: el.fraction.ticks});
            return true;
        },
        deselect() {selectedElements = []; return true;},
        clear() {selectedElements = []; range = null;},
        selectRange(start,finish,staff,endStaff) {
            if (finish > end()) finish=end(); // native null end sentinel
            else if (finish === end()) {
                // Native tick2leftSegment(scoreEnd) resolves the final event.
                finish=Math.max(...Object.values(state.tracks).flat().map(e=>e.tick));
            }
            if (start<0 || finish<=start || finish>end() || staff<0 || endStaff<=staff || endStaff>score.nstaves) return false;
            range={start,end:finish,staff,endStaff,planned:active && finish < end()}; return true;
        },
    };
    const part = {partName:'Piano', instrumentId:'grand-piano', longName:'Piano',
        startTrack:0,endTrack:8,instruments:[{instrumentId:'grand-piano', channels:[
            {name:'normal', volume:100,pan:64,chorus:0,reverb:0,midiProgram:0,midiBank:0}]}]};
    const score = {
        get nmeasures() {return state.measures.length;}, nstaves:2, keysig:-1,
        get firstMeasure() {return measures()[0];},
        get lastMeasure() {return measures().at(-1);},
        parts:[part], staves:[0,1].map(()=>({part,visible:true,playbackVoice1:true,
            playbackVoice2:true,playbackVoice3:true,playbackVoice4:true})), selection,
        metaTag(key) {return {workTitle:'Regression score',composer:'Test Composer',
            lyricist:'Test Lyricist',copyright:'Test Copyright'}[key] || '';},
        startCmd() {
            nativeStarts++;
            if (!locked) {
                saved=clone(state);
                savedScore={parts:clone(this.parts),staves:clone(this.staves),nstaves:this.nstaves};
                active=true;
            }
            locked=true;
        },
        endCmd(rollback) {
            nativeEnds++;locked=false;
            if (active) {
                if (rollback) {
                    state=clone(saved);
                    restoreScore(clone(savedScore));
                } else {
                    history.push({state:clone(saved),score:clone(savedScore)});
                }
                active=false;
            }
        },
        setVoiceVisible() {return false;},
        replaceInstrument(target, instrumentId) {target.instrumentId=instrumentId;},
        appendPart(instrumentId) {
            this.parts.push({partName:instrumentId,instrumentId,startTrack:this.nstaves*4,
                endTrack:(this.nstaves+1)*4,instruments:[]});
            this.staves.push({part:this.parts.at(-1),visible:true});
            this.nstaves++;
        },
        moveStaves(srcStaves, destStaff, mode) {
            const srcIdx=srcStaves.map(s=>this.staves.indexOf(s));
            const moving=srcIdx.map(i=>this.staves[i]);
            const remaining=this.staves.filter((_,i)=>!srcIdx.includes(i));
            let at=remaining.indexOf(destStaff)+(mode===1?1:0);
            remaining.splice(at,0,...moving);
            // track contents follow their staff
            const oldOrder=this.staves.slice();
            const remap={};
            remaining.forEach((st,ni)=>{remap[oldOrder.indexOf(st)]=ni;});
            const newTracks={};
            for (const tk of Object.keys(state.tracks)) {
                const t=Number(tk);
                newTracks[remap[Math.floor(t/4)]*4+(t%4)]=state.tracks[t];
            }
            state.tracks=newTracks;
            state.keys=Object.fromEntries(Object.entries(state.keys).map(([staff,keys])=>[remap[Number(staff)],keys]));
            this.staves=remaining;
            this.nstaves=remaining.length;
            for (const p of this.parts) {
                const idxs=remaining.map((st,i)=>st.part===p?i:-1).filter(i=>i>=0);
                if (idxs.length) {p.startTrack=idxs[0]*4;p.endTrack=(idxs[idxs.length-1]+1)*4;}
            }
        },
        firstSegment() {
            const ticks=[...new Set([...measures().map(m=>m.tick.ticks),
                ...Object.values(state.tracks).flat().map(e=>e.tick),
                ...Object.values(state.keys).flatMap(keys=>Object.keys(keys).map(Number))])].sort((a,b)=>a-b);
            const segs=[];
            for (const tick of ticks) {
                if (Object.values(state.keys).some(keys=>keys[tick]!==undefined)) segs.push({tick,annotations:[],
                    elementAt(track) {
                        const staff=track/4;
                        return track%4===0 && state.keys[staff]?.[tick]!==undefined
                            ? {type:Element.KEYSIG,actualKey:state.keys[staff][tick],generated:false,_keyStaff:staff,_keyTick:tick}:null;
                    }});
                segs.push(segment(tick));
            }
            segs.forEach((seg,i)=>seg.next=segs[i+1] || null);
            return segs[0];
        },
        newCursor() {
            let position=null, duration=480;
            const c={staffIdx:0,voice:0,
                get staff() {return {pitchOffset(){return options.ottava ? 12 : 0;},
                    isDrumStaff(){return !!options.percussion;}};},
                get track() {return this.staffIdx*4+this.voice;},
                get keySignature() {
                    const keys=state.keys[this.staffIdx] || {};
                    const ticks=Object.keys(keys).map(Number).filter(t=>t<=this.tick).sort((a,b)=>a-b);
                    return ticks.length ? keys[ticks.at(-1)] : score.keysig;
                },
                get tick() {return position===null ? 0:position;},
                get fraction() {return this.element?.fraction || nativeFraction(position || 0);},
                get segment() {return position===null ? null:segment(position);},
                get element() {return position===null ? null:wrap((state.tracks[this.track] || []).find(e=>e.tick===position),this.track);},
                rewind() {position=(state.tracks[this.track] || [])[0]?.tick ?? null;},
                rewindToTick(tick) {position=(state.tracks[this.track] || []).find(e=>e.tick>=tick)?.tick ?? null;},
                rewindToFraction(f) {
                    const tick=f.ticks;
                    const exists=measures().some(m=>m.tick.ticks===tick)
                        || Object.values(state.tracks).some(es=>es.some(e=>e.tick===tick));
                    position=exists ? tick:null;
                },
                next() {position=(state.tracks[this.track] || []).find(e=>e.tick>position)?.tick ?? null;return position!==null;},
                setDuration(n,d) {duration=1920*n/d;},
                addNote(pitch,add) {
                    if (position===null) return;
                    let es=state.tracks[this.track] ||= [];
                    let e=es.find(e=>e.tick===position);
                    if (add && e?.pitches.length) e.pitches.push(pitch);
                    else {
                        es=es.filter(e=>e.tick!==position);
                        es.push({tick:position,pitches:[pitch],duration});
                        state.tracks[this.track]=es.sort((a,b)=>a.tick-b.tick);
                    }
                    // Native Cursor.addNote advances by the inserted duration.
                    position += duration;
                },
                addRest() {
                    const es=(state.tracks[this.track] || []).filter(e=>e.tick!==position);
                    es.push({tick:position,pitches:[],duration});
                    state.tracks[this.track]=es.sort((a,b)=>a.tick-b.tick);
                },
                addTuplet(ratio,span) {
                    this.addRest();
                    const e=state.tracks[this.track].find(e=>e.tick===position);
                    e.duration=span.ticks/ratio.numerator;e.tuplet={duration:span};
                },
                add(element) {
                    if (element.type === Element.KEYSIG) {
                        (state.keys[this.staffIdx] ||= {})[position]=element.actualKey;
                        return;
                    }
                    if (element.type === Element.LYRICS) {
                        const es=state.tracks[this.track] ||= [];
                        let e=es.find(x=>x.tick===position);
                        if (!e) {e={tick:position,pitches:[],duration};es.push(e);es.sort((a,b)=>a.tick-b.tick);}
                        (e.lyrics ||= []).push({text:element.text,verse:element.verse || 0,
                            syllabic:element.syllabic,lyricTicks:element.lyricTicks});
                        return;
                    }
                    element.track=this.track;element.staffIdx=this.staffIdx;
                    (state.annotations[position] ||= []).push(element);
                },
            };
            return c;
        },
    };
    function restoreScore(s) {
        score.parts = s.parts;
        score.staves = s.staves.map(st => st.part
            ? {...st, part: score.parts.find(p => p.partName === st.part.partName) || st.part}
            : st);
        score.nstaves = s.nstaves;
    }
    let brokenCandidate = false;
    function cmd(code) {
        commandCalls.push(code);
        if (code.includes('undo')) {
            if (locked) return;
            if (history.length) { const h=history.pop(); state=h.state; restoreScore(h.score); }
        } else if (code==='append-measure') state.measures.push(1920);
        else if (code==='copy' || code==='action://notation/copy') {
            clipboard = {start: range.start, end: range.end, staff: range.staff, endStaff: range.endStaff,
                tracks: clone(Object.fromEntries(Object.entries(state.tracks)
                    .filter(([t]) => { const s = Math.floor(Number(t) / 4); return s >= range.staff && s < range.endStaff; })
                    .map(([t, es]) => [t, es.filter(e => e.tick >= range.start && e.tick < range.end)]))) };
            return true;
        } else if (code==='paste' || code==='action://notation/paste') {
            if (!clipboard) throw new Error('empty clipboard');
            if (range.endStaff - range.staff !== clipboard.endStaff - clipboard.staff)
                throw new Error('staff count mismatch');
            for (let k = 0; k < clipboard.endStaff - clipboard.staff; k++) {
                const dst = range.staff + k, src = clipboard.staff + k;
                for (let v = 0; v < 4; v++) {
                    const dt = dst * 4 + v, st = src * 4 + v;
                    const inside = e => e.tick >= range.start && e.tick < range.end;
                    const kept = (state.tracks[dt] || []).filter(e => !inside(e));
                    const add = (clipboard.tracks[st] || []).map(e => clone(e));
                    state.tracks[dt] = [...kept, ...add].sort((a, b) => a.tick - b.tick);
                }
            }
            return true;
        }
        else if (code==='insert-measure') state.measures.push(1920);
        else if (code==='delete' || code==='action://notation/delete') {
            for (const sel of selectedElements) {
                const es=state.tracks[sel.track] || [];
                state.tracks[sel.track]=es.filter(e=>e.tick!==sel.tick);
            }
            selectedElements=[];
        }
        else if (/voice-x\d\d$/.test(code)) {
            if (range.planned) return; // native tickStart is -1 until commit
            const [a,b]=code.slice(-2).split('').map(n=>Number(n)-1);
            if (!code.startsWith('voice-x')) return;
            for (let staff=range.staff;staff<range.endStaff;staff++) {
                const ta=staff*4+a,tb=staff*4+b;
                const ea=clone(state.tracks[ta] || []),eb=clone(state.tracks[tb] || []);
                const inside=e=>e.tick>=range.start && e.tick<range.end;
                state.tracks[ta]=[...ea.filter(e=>!inside(e)),...eb.filter(inside)].sort((x,y)=>x.tick-y.tick);
                state.tracks[tb]=[...eb.filter(e=>!inside(e)),...ea.filter(inside)].sort((x,y)=>x.tick-y.tick);
                if (brokenCandidate) state.tracks[ta].find(inside).pitches[0]=99;
            }
        }
    }
    function removeElement(element) {
        if (options.failRemove) throw new Error('simulated native removal failure');
        if (element._keyStaff !== undefined) {
            delete state.keys[element._keyStaff][element._keyTick];
            return;
        }
        const event=element._event;
        if (element._noteIndex !== undefined) {
            event.pitches.splice(element._noteIndex,1);
            if (event.tpcs) event.tpcs.splice(element._noteIndex,1);
        }
        else for (const track of Object.keys(state.tracks))
            state.tracks[track]=state.tracks[track].filter(e=>e!==event);
    }
    const context=loadPlugin({curScore:score,Element,cmd,removeElement,mscoreMajorVersion:4,mscoreMinorVersion:7,
        newElement:type=>({type, name: type===Element.TEMPO_TEXT ? 'TempoText'
            : type===Element.LAYOUT_BREAK ? 'LayoutBreak'
            : type===Element.LYRICS ? 'Lyrics'
            : type===Element.INSTRUMENT_CHANGE ? 'InstrumentChange' : 'TimeSig'})});
    return {c:context,score,history,commandCalls,state:()=>clone(state),
        stats:()=>({starts:nativeStarts,ends:nativeEnds,locked}),breakSwap:()=>brokenCandidate=true};
}

let checks=0;
function check(name,fn) {fn();checks++;console.log('PASS',name);}
if (require.main === module) {
check('summary reads every staff/voice with empty current voice and preserves selection/undo',()=>{
    const f=fixture(),c=f.c;c.root.currentVoice=3;
    const selected=plain(c.selectionState),before=f.state();
    const score=c.getScoreSummary();
    assert.deepEqual(plain(score.measures.map(m=>m.startTick)),[0,480,2400,3840]);
    assert.equal(score.measures[1].numElements,5);
    assert.equal(score.measures[2].elements.staff1[0].notes[0].pitchMidi,50);
    assert.deepEqual(plain(c.selectionState),selected);assert.deepEqual(f.state(),before);
    assert.deepEqual(f.stats(),{starts:0,ends:0,locked:false});
});
check('metadata reads native tags and nominal time/key changes, including pickup',()=>{
    const {c}=fixture();const meta=c.getScoreMetadata({}).metadata;
    assert.equal(meta.title,'Regression score');assert.equal(meta.composer,'Test Composer');
    assert.equal(meta.lyricist,'Test Lyricist');assert.equal(meta.copyright,'Test Copyright');
    assert.equal(meta.measures[0].durationTicks,480);
    assert.deepEqual(plain(meta.measures.map(m=>m.timeSignature.numerator)),[4,4,3,4]);
    assert.deepEqual(plain(meta.measures.map(m=>m.keySignature)),[-1,-1,2,2]);
});
check('voice census staff alias, half-open interval, empty range and per-measure counts',()=>{
    const {c}=fixture();
    let r=c.getVoices({staff:1,startTick:480,endTick:2400,perMeasure:true});
    assert.equal(r.staves.length,1);assert.equal(r.staves[0].staff,1);
    assert.equal(r.staves[0].voices[0].elementCount,1);
    assert.deepEqual(plain(r.staves[0].voices[0].measures),[{measure:2,hasContent:true,elementCount:1,
        pitchedEventCount:1,noteCount:1,restCount:0,maxChordNotes:1,divisiEventCount:0,lyricCount:0}]);
    assert.equal(c.getVoices({startTick:100000,endTick:100001}).staves[0].voices[0].hasContent,false);
    assert.equal(c.getVoices({measure:3,staff:0}).staves[0].voices[1].firstMeasure,3);
    assert.match(c.getVoices({staff:1,startStaff:0}).error,/conflicts/);
});
check('census discovers rare late divisi, counts individual notes and distinguishes rests and lyrics',()=>{
    const f=fixture({lateDivisi:true}), before=f.state(), stats=f.stats();
    const all=f.c.getVoices({staff:0,perMeasure:true}).staves[0].voices;
    assert.equal(all[0].maxChordNotes,3);
    assert.deepEqual(plain(all[0].divisiMeasures),[4]);
    assert.equal(all[0].divisiEventCount,1);
    assert.equal(all[0].pitchedEventCount,4);
    assert.equal(all[0].noteCount,6);
    assert.equal(all[0].lyricCount,1);
    assert.equal(all[0].measures[3].maxChordNotes,3);
    assert.equal(all[1].pitchedEventCount,3);
    assert.equal(all[1].restCount,1);
    assert.equal(all[1].noteCount,4);
    assert.deepEqual(plain(all[1].divisiMeasures),[2]);
    assert.equal(all[2].maxChordNotes,0);
    assert.equal(f.c.getVoices({staff:0,endTick:3840}).staves[0].voices[0].maxChordNotes,1);
    assert.deepEqual(f.state(),before);
    assert.deepEqual(f.stats(),stats);
});

function prepareVerificationCopies(f, picks) {
    const targets=[];
    for (const pick of picks) {
        const staff=f.score.nstaves;
        for (const r of [f.c.insertStaff({instrumentId:'soprano'}),
            f.c.copyRange({srcStaff:0,dstStaff:staff,startTick:0,endTick:5760}),
            f.c.extractVoice({staff,chordNote:pick})]) assert.equal(r.success,true,r.error);
        for(let voice=1;voice<4;voice++)assert.equal(f.c.clearVoice({staff,voice}).success,true);
        targets.push(staff);
    }
    return targets;
}
check('copy verification catches discarded late chord tones and bounds issues without changing score',()=>{
    const f=fixture({lateDivisi:true,tied:true,enharmonic:true});
    const targets=prepareVerificationCopies(f,[0]);
    const before=f.state(), stats=f.stats(), selection=plain(f.c.selectionState);
    const args={mappings:[{srcStaff:0,srcVoice:0,dstStaves:targets}],maxIssues:1};
    const result=f.c.verifyVocalCopies(args);
    assert.equal(result.success,false);
    assert.equal(result.missingNoteCount,2);
    assert.equal(result.unexpectedNoteCount,0);
    assert.equal(result.issueCount,2);
    assert.equal(result.issues.length,1);
    assert.equal(result.issuesTruncated,true);
    assert.equal(result.issues[0].kind,'missingSourceNote');
    assert.equal(result.issues[0].note.tick,3840);
    assert.equal(f.c.verifyVocalCopies({...args,endTick:3840}).success,true);
    assert.deepEqual(f.state(),before);
    assert.deepEqual(f.stats(),stats);
    assert.deepEqual(plain(f.c.selectionState),selection);
});
check('complete split coverage accepts duplicated unisons and independently transformed copy lyrics',()=>{
    const f=fixture({lateDivisi:true,tied:true,enharmonic:true});
    const targets=prepareVerificationCopies(f,[0,1,2]);
    f.c.transformLyrics({staff:targets[0],rules:[['a','b']]});
    const r=f.c.verifyVocalCopies({mappings:[{srcStaff:0,srcVoice:0,dstStaves:targets}]});
    assert.equal(r.success,true,r.error);
    assert.equal(r.mappings[0].sourceNoteCount,6);
    assert.equal(r.mappings[0].targetNoteCount,12); // three duplicated unisons plus split chord
    assert.equal(r.missingNoteCount,0);
    assert.equal(r.unexpectedNoteCount,0);
});
check('verification detects spelling, duration and tie changes, not merely matching MIDI pitches',()=>{
    for (const field of ['tpc','duration','tieForward','tieBack']) {
        const f=fixture({lateDivisi:true});
        const targets=prepareVerificationCopies(f,[0,1,2]);
        const cursor=f.c.createCursor({startStaff:targets[0],voice:0,startTick:3840});
        if(field==='tpc')cursor.element.notes[0].tpc=99;
        else if(field==='duration')cursor.element._event.duration++;
        else cursor.element._event[field]=true;
        const r=f.c.verifyVocalCopies({mappings:[{srcStaff:0,srcVoice:0,dstStaves:targets}]});
        assert.equal(r.success,false,field);
        assert.equal(r.missingNoteCount,1,field);
        assert.equal(r.unexpectedNoteCount,1,field);
    }
});
check('verification rejects polyphonic targets and dirty secondary voices even with complete pitch coverage',()=>{
    const f=fixture({lateDivisi:true}), staff=f.score.nstaves;
    f.c.insertStaff({instrumentId:'soprano'});
    assert.equal(f.c.copyRange({srcStaff:0,dstStaff:staff,startTick:0,endTick:5760}).success,true);
    const r=f.c.verifyVocalCopies({mappings:[{srcStaff:0,srcVoice:0,dstStaves:[staff]}]});
    assert.equal(r.success,false);
    assert.equal(r.missingNoteCount,0);
    assert.equal(r.mappings[0].nonMonophonicEventCount,1);
    assert(r.mappings[0].secondaryElementCount>0);
    assert(r.issues.some(i=>i.kind==='nonEmptySecondaryVoice'));
});
check('verification refuses self-mappings, reused copies and invalid ranges',()=>{
    const {c}=fixture();
    assert.match(c.verifyVocalCopies({mappings:[{srcStaff:0,srcVoice:0,dstStaves:[0]}]}).error,/must differ/);
    assert.match(c.verifyVocalCopies({mappings:[{srcStaff:0,srcVoice:0,dstStaves:[1,1]}]}).error,/unique/);
    assert.match(c.verifyVocalCopies({mappings:[{srcStaff:0,srcVoice:0,dstStaves:[1]}],startTick:480,endTick:0}).error,/endTick/);
    assert.match(c.verifyVocalCopies({mappings:[]}).error,/1-64/);
    c.insertStaff({instrumentId:'soprano'});
    const empty=c.verifyVocalCopies({mappings:[{srcStaff:0,srcVoice:3,dstStaves:[2]}]});
    assert.equal(empty.success,false);
    assert.equal(empty.issues[0].kind,'emptySourceVoice');
});

check('goToMeasure explicit voice is retained by later writes without a voice parameter',()=>{
    const f=fixture(),c=f.c;
    assert.equal(c.goToMeasure({measure:2,voice:1}).success,true);
    assert.equal(c.root.currentVoice,1);
    assert.equal(c.addNote({pitch:72,duration:{numerator:1,denominator:4},advanceCursorAfterAction:false}).success,true);
    assert(f.state().tracks[1].find(e=>e.tick===480).pitches.includes(72));
    assert(!f.state().tracks[0].find(e=>e.tick===480).pitches.includes(72));
});
check('tuplets and rests use explicit voice on second staff and a valid exclusive staff end',()=>{
    const f=fixture(),c=f.c;
    c.selectCustomRange({startTick:480,endTick:2400,startStaff:1,endStaff:2});
    c.selectionState.voice=0;
    assert.equal(c.addTuplet({voice:2,duration:{numerator:1,denominator:4},ratio:{numerator:3,denominator:2},advanceCursorAfterAction:false}).success,true);
    assert(f.state().tracks[6][0].tuplet);assert.equal(c.selectionState.endStaff,2);
    assert.equal(c.addRest({voice:3,duration:{numerator:1,denominator:4},advanceCursorAfterAction:false}).success,true);
    assert.equal(f.state().tracks[7][0].pitches.length,0);
});
check('selectCurrentMeasure does not sum concurrent voices',()=>{
    const {c}=fixture();c.goToMeasure({measure:2});
    assert.equal(c.selectCurrentMeasure().success,true);
    assert.equal(c.selectionState.startTick,480);assert.equal(c.selectionState.endTick,2400);
});
check('navigation boundaries do not leave undo locked or append unrequested measures',()=>{
    const f=fixture(),c=f.c;
    assert.equal(c.prevStaff({}).success,false);
    c.selectCustomRange({startTick:0,endTick:480,startStaff:1,endStaff:2});
    assert.equal(c.nextStaff({}).success,false);
    assert.equal(c.goToFinalMeasure({}).success,true);
    assert.equal(c.nextElement({}).success,false);
    assert.equal(f.score.nmeasures,4);assert.deepEqual(f.stats(),{starts:0,ends:0,locked:false});
});
check('undo is accepted through the same sequence path used by MCP',()=>{
    const f=fixture(),c=f.c;
    assert.equal(c.processSequence({sequence:[{action:'appendMeasure',params:{count:1}},{action:'undo',params:{}}]}).success,true);
    assert.equal(f.score.nmeasures,4);assert.equal(f.stats().locked,false);
});
check('runCode nested actions/read summaries commit once and undo together',()=>{
    const f=fixture(),c=f.c;c.root.allowEval=true;
    const result=c.runCode({code:'ctx.processCommand({action:"appendMeasure",params:{count:1}});ctx.getScoreSummary();ctx.processCommand({action:"appendMeasure",params:{count:1}});return ctx.score.nmeasures;'});
    assert.equal(result.status,'success');assert.equal(result.result,6);
    assert.deepEqual(f.stats(),{starts:1,ends:1,locked:false});assert.equal(f.history.length,1);
    c.undo();assert.equal(f.score.nmeasures,4);
});
check('runCode restores nested mutations and invalid JSON results',()=>{
    for (const code of ['throw new Error("deliberate");','var o={};o.o=o;return o;']) {
        const f=fixture(),c=f.c;c.root.allowEval=true;const before=f.state();
        const r=c.runCode({code:'ctx.processCommand({action:"appendMeasure",params:{count:1}});'+code});
        assert.equal(r.status,'error');assert.deepEqual(f.state(),before);
        assert.deepEqual(f.stats(),{starts:1,ends:1,locked:false});
    }
});
check('nested cursor navigation uses logical state while native range updates are deferred',()=>{
    const f=fixture(),c=f.c;c.root.allowEval=true;const before=f.state();
    const r=c.runCode({code:'ctx.processCommand({action:"goToMeasure",params:{measure:3,voice:1}});ctx.processCommand({action:"addNote",params:{pitch:72,duration:{numerator:1,denominator:4},advanceCursorAfterAction:false}});return true;'});
    assert.equal(r.status,'success',r.error);
    assert(f.state().tracks[1].find(e=>e.tick===2400).pitches.includes(72));
    c.undo();assert.deepEqual(f.state(),before);
});
check('selection-based nested commands require the prepared native range and roll back on mismatch',()=>{
    const f=fixture(),c=f.c;c.root.allowEval=true;const before=f.state();
    const rejected=c.runCode({code:'ctx.processCommand({action:"goToMeasure",params:{measure:2}});ctx.processCommand({action:"swapVoices",params:{voice1:0,voice2:1,measure:2}});'});
    assert.equal(rejected.status,'error');assert.deepEqual(f.state(),before);
    c.selectCustomRange({startTick:480,endTick:3840,startStaff:0,endStaff:2});
    const accepted=c.runCode({code:'ctx.processCommand({action:"swapVoices",params:{voice1:0,voice2:1}});return true;'});
    assert.equal(accepted.status,'success',accepted.error);
    c.undo();assert.deepEqual(f.state(),before);
});
check('eval gate and rollback-unsafe operations are enforced before playback changes',()=>{
    const f=fixture(),c=f.c;
    assert.match(c.runCode({code:'return 1;'}).error,/disabled/);
    c.root.allowEval=true;
    for (const action of ['undo','setStaffMute','setChannelProperties','setVoicePlayback','runCode']) {
        const r=c.runCode({code:'ctx.processCommand({action:'+JSON.stringify(action)+',params:{staff:0,mute:true,volume:1,voice:1,play:false}});'});
        assert.equal(r.status,'error');assert.equal(f.score.staves[0].playbackVoice1,true);
    }
});
check('swap checks later notes, rhythms and both staves within selected measure range',()=>{
    const f=fixture(),c=f.c;const before=f.state();
    c.selectCustomRange({startTick:480,endTick:3840,startStaff:0,endStaff:2});
    const r=c.swapVoices({voice1:0,voice2:1});
    assert.equal(r.success,true,r.error);assert.equal(r.startTick,480);assert.equal(r.endTick,3840);
    assert.deepEqual(f.state().tracks[0].find(e=>e.tick===480).pitches,[64,67]);
    assert.deepEqual(f.state().tracks[4].find(e=>e.tick===2400).pitches,[53]);
    c.undo();assert.deepEqual(f.state(),before);
});
check('swap ignores identical prefixes outside range and rolls back every bad candidate',()=>{
    const f=fixture(),c=f.c;const before=f.state();
    f.breakSwap();const r=c.swapVoices({voice1:0,voice2:1,measure:2,startStaff:0,endStaff:2});
    assert(r.error);assert.deepEqual(f.state(),before);
    assert.equal(f.stats().starts,3);assert.equal(f.stats().ends,3);assert.equal(f.history.length,0);
});
check('partial-measure swap is refused before any edit',()=>{
    const f=fixture(),c=f.c;const before=f.state();
    assert.match(c.swapVoices({voice1:0,voice2:1,startTick:480,endTick:1440}).error,/whole-measure/);
    assert.deepEqual(f.state(),before);assert.equal(f.stats().starts,0);
});
check('native rejected voice visibility is an error, not false success',()=>{
    const f=fixture(),c=f.c;
    const r=c.setVoiceVisibility({staff:0,voice:1,visible:false});
    assert.match(r.error,/linked part/);assert.equal(f.history.length,0);assert.equal(f.stats().locked,false);
});
check('staff mute modifies playback only, and tempo sets quarters per second',()=>{
    const f=fixture(),c=f.c;
    assert.equal(c.setStaffMute({staff:1,mute:true}).success,true);
    assert.equal(f.score.staves[1].playbackVoice1,false);assert.equal(f.score.staves[1].visible,true);
    assert.equal(c.setStaffMute({staff:1,mute:false}).success,true);
    assert.equal(c.setTempo({bpm:90}).success,true);
    assert.equal(f.state().annotations[0][0].tempo,1.5);
});
check('all complete cookbook examples execute, and reduction stays within measure bounds',()=>{
    const fs=require('node:fs'),path=require('node:path');
    const doc=fs.readFileSync(path.join(__dirname,'../docs/AGENT-COOKBOOK.md'),'utf8');
    const codes=[...doc.matchAll(/## Example [123]:[\s\S]*?```js\n([\s\S]*?)```/g)].map(m=>m[1]);
    assert.equal(codes.length,3);
    for (let i=0;i<codes.length;i++) {
        const f=fixture(),c=f.c;c.root.allowEval=true;
        f.score.nstaves=3;f.score.staves.push({...f.score.staves[0]});
        if (i===2) {
            // Only rests in measure 2; an unbounded search would borrow the
            // first chord in measure 3. The model intentionally has a gap.
            const c0=c.curScore.newCursor();c0.staffIdx=0;c0.voice=0;c0.rewindToFraction(c.fraction(480,1920));c0.setDuration(1,1);c0.addRest();
            const c1=c.curScore.newCursor();c1.staffIdx=1;c1.voice=0;c1.rewindToFraction(c.fraction(480,1920));c1.setDuration(1,1);c1.addRest();
        }
        const before=f.state();const r=c.runCode({code:codes[i]});
        assert.equal(r.status,'success',r.error);
        if (i===0) assert.equal(r.result[0].text,'a\u030a');
        if (i===1) assert.equal(f.state().tracks[0][0].lyrics[0].text,'å');
        if (i===2) {
            assert(!r.result.some(row=>row.measure===2));
            assert.equal(f.state().tracks[8][0].duration,480); // pickup, not a whole note
        }
        c.undo();assert.deepEqual(f.state(),before);
    }
});
check('plugin logs omit incoming code, parameters and eval exception payloads',()=>{
    const {c}=fixture();c.root.allowEval=true;
    const logs=[],replies=[];
    c.api.log.info=line=>logs.push(line);
    c.api.websocketserver={send(_id,reply){replies.push(JSON.parse(reply));}};
    const secret='PRIVATE_EVAL_CODE_AND_PARAMS';
    c.processMessage(JSON.stringify({action:'runCode',params:{
        code:'throw new Error("'+secret+'");',params:{secret}}}),1);
    assert(!logs.join('\n').includes(secret));
    assert(replies[0].result.error.includes(secret)); // error is returned to its caller
});
check('insertStaff at an inner position lands there, content follows, one undo step',()=>{
    const f=fixture(),c=f.c;const before=f.state();
    const r=c.insertStaff({instrumentId:'flute',position:0});
    assert.equal(r.success,true,r.error);
    assert.equal(f.score.nstaves,3);
    assert.equal(f.score.staves[0].part.instrumentId,'flute');
    assert.equal(f.score.staves[0].part.startTrack,0);
    assert.equal(f.score.staves[1].part.partName,'Piano');
    assert(f.state().tracks[4].some(e=>e.tick===0&&e.pitches[0]===60)); // old staff 0 content now on staff 1
    c.undo();
    assert.equal(f.score.nstaves,2);
    assert.deepEqual(f.state(),before);
    assert.equal(f.score.staves[0].part.partName,'Piano');
});
check('moveStaves reorders staves and keeps part/track consistency',()=>{
    const f=fixture(),c=f.c;
    const r=c.moveStaves({from:[1],toStaff:0,insertMode:0});
    assert.equal(r.success,true,r.error);
    assert.equal(f.score.staves[0].part.startTrack,0);
    assert(f.state().tracks[0].some(e=>e.tick===0&&e.pitches[0]===48)); // old staff 1 content moved to track 0
    assert(f.state().tracks[4].some(e=>e.tick===0&&e.pitches[0]===60));
    assert.match(c.moveStaves({from:[0],toStaff:0,insertMode:0}).error,/among the moved/);
});
check('setStaffVisible toggles notation visibility and rolls back',()=>{
    const f=fixture(),c=f.c;
    const r=c.setStaffVisible({staff:1,visible:false});
    assert.equal(r.success,true,r.error);
    assert.equal(f.score.staves[1].visible,false);
    c.undo();
    assert.equal(f.score.staves[1].visible,true);
});
check('copyRange pastes a staff range with lyrics and verifies against the source',()=>{
    const f=fixture(),c=f.c;
    c.selectCustomRange({startTick:0,endTick:5760,startStaff:0,endStaff:1});
    const r=c.copyRange({dstStaff:1});
    assert.equal(r.success,true,r.error);
    assert(f.state().tracks[4].some(e=>e.tick===0&&e.lyrics&&e.lyrics[0].text==='å'));
    assert(f.state().tracks[4].some(e=>e.tick===3840&&e.pitches[0]===67));
    assert(f.state().tracks[0].some(e=>e.tick===0&&e.pitches[0]===60)); // source untouched
    c.undo();
    assert(!f.state().tracks[4].some(e=>e.tick===3840&&e.pitches[0]===67));
});
check('copyRange with voice copies only that voice, lyrics included, and is undoable',()=>{
    const f=fixture(),c=f.c;
    c.insertStaff({instrumentId:'flute'}); // new empty staff 2
    const r=c.copyRange({srcStaff:0,dstStaff:2,voice:0,startTick:0,endTick:5760});
    assert.equal(r.success,true,r.error);
    assert.equal(r.mode,'voice');
    assert.deepEqual(f.state().tracks[8].map(e=>e.tick),[0,480,2400,3840]); // track 0 content
    assert.equal(f.state().tracks[8][0].lyrics[0].text,'å'); // lyric came along
    assert(!f.state().tracks[9] || !f.state().tracks[9].length); // voice 1 of dst untouched
    c.undo();
    assert(!f.state().tracks[8] || !f.state().tracks[8].length);
});
check('single-voice copy retains enharmonic spelling after the native cursor advances',()=>{
    const f=fixture({enharmonic:true}),c=f.c;
    c.insertStaff({instrumentId:'flute'});
    const r=c.copyRange({srcStaff:0,dstStaff:2,voice:0,startTick:0,endTick:5760});
    assert.equal(r.success,true,r.error);
    assert.equal(f.state().tracks[8][0].tpcs[0],5);
    assert.equal(f.state().tracks[8][0].pitches[0],60);
});
check('single-voice copy reports the first lost tie and rolls the destination back',()=>{
    const f=fixture({tied:true}),c=f.c;
    c.insertStaff({instrumentId:'flute'});
    const before=f.state();
    const r=c.copyRange({srcStaff:0,dstStaff:2,voice:0,startTick:0,endTick:5760});
    assert.match(r.error,/at event 0; expected/);
    assert.match(r.error,/tieForward/);
    assert.match(r.error,/Edit rolled back/);
    assert.deepEqual(f.state(),before);
});
check('single-voice copy preserves formatted lyrics, verse, syllabic and melisma length',()=>{
    const f=fixture({lyric:{text:'<b>Gloria</b>',plainText:'Gloria',verse:2,syllabic:1,lyricTicks:{ticks:480}}}),c=f.c;
    c.insertStaff({instrumentId:'flute'});
    const r=c.copyRange({srcStaff:0,dstStaff:2,voice:0,startTick:0,endTick:5760});
    assert.equal(r.success,true,r.error);
    assert.deepEqual(f.state().tracks[8][0].lyrics[0],{
        text:'<b>Gloria</b>',verse:2,syllabic:1,lyricTicks:{ticks:480}});
});
check('copyRange chordNote splits chords one note per target staff, lyrics on the first',()=>{
    const f=fixture(),c=f.c;
    c.insertStaff({instrumentId:'flute'}); // staff 2
    c.insertStaff({instrumentId:'flute'}); // staff 3
    // track 1 (staff 0, voice 1) has a chord [64,67] at tick 480
    const r0=c.copyRange({srcStaff:0,dstStaff:2,voice:1,chordNote:0,startTick:0,endTick:5760});
    const r1=c.copyRange({srcStaff:0,dstStaff:3,voice:1,chordNote:1,startTick:0,endTick:5760});
    assert.equal(r0.success,true,r0.error);
    assert.equal(r1.success,true,r1.error);
    assert.deepEqual(f.state().tracks[9].find(e=>e.tick===480).pitches,[64]);  // staff2 voice1 = track 9
    assert.deepEqual(f.state().tracks[13].find(e=>e.tick===480).pitches,[67]); // staff3 voice1 = track 13
    // single-note voice with lyric: chordNote 0 keeps the lyric, chordNote 1 hears silence
    const l0=c.copyRange({srcStaff:0,dstStaff:2,voice:0,chordNote:0,startTick:0,endTick:5760});
    const l1=c.copyRange({srcStaff:0,dstStaff:3,voice:0,chordNote:1,startTick:0,endTick:5760});
    assert.equal(l0.success,true,l0.error);
    assert.equal(l1.success,true,l1.error);
    assert.equal(f.state().tracks[8][0].lyrics[0].text,'å'); // staff2 voice0 = track 8
    assert(!f.state().tracks[12] || !f.state().tracks[12].some(e=>e.tick===0&&e.pitches.length));
    assert.match(c.copyRange({srcStaff:0,dstStaff:2,chordNote:1}).error,/requires voice/);
});
check('extractVoice preserves native ties, removes other voices and duplicates unison notes',()=>{
    const f=fixture({tied:true}),c=f.c;
    c.selectCustomRange({startTick:0,endTick:5760,startStaff:0,endStaff:1});
    assert.equal(c.swapVoices({voice1:0,voice2:1,startStaff:0,endStaff:1,startTick:0,endTick:5760}).success,true);
    const before=f.state();
    const r=c.extractVoice({staff:0,chordNote:1});
    assert.equal(r.success,true,r.error);
    assert.deepEqual(f.state().tracks[0].find(e=>e.tick===480).pitches,[67]);
    assert.deepEqual(f.state().tracks[0].find(e=>e.tick===0).pitches,[60]);
    assert.equal(f.state().tracks[1].length,0);
    c.undo();assert.deepEqual(f.state(),before);
    const tied=fixture({tied:true});
    assert.equal(tied.c.extractVoice({staff:0}).success,true);
    assert.equal(tied.state().tracks[0][0].tieForward,true);
});
check('extractVoice rejects invalid chord picks and rolls back native removal failures',()=>{
    const f=fixture(),before=f.state();
    assert.match(f.c.extractVoice({staff:99}).error,/staff/);
    const broken=fixture({failRemove:true}),original=broken.state();
    assert.match(broken.c.extractVoice({staff:0}).error,/simulated native/);
    assert.deepEqual(broken.state(),original);
    assert.deepEqual(f.state(),before);
});
check('copyKeySignatures copies a changing key timeline without touching notes and supports undo',()=>{
    const f=fixture(),before=f.state();
    const r=f.c.copyKeySignatures({srcStaff:0,dstStaff:1});
    assert.equal(r.success,true,r.error);
    assert.deepEqual(plain(r.keySignatures),[{tick:0,key:-1},{tick:2400,key:2}]);
    assert.deepEqual(f.state().keys[1],before.keys[0]);
    assert.deepEqual(f.state().tracks,before.tracks);
    assert.deepEqual(f.state().keys[0],before.keys[0]);
    f.c.undo();assert.deepEqual(f.state(),before);
    assert.match(f.c.copyKeySignatures({srcStaff:0,dstStaff:0}).error,/must differ/);
    assert.match(f.c.copyKeySignatures({srcStaff:999,dstStaff:0}).error,/srcStaff/);
});
check('copyKeySignatures rolls back when native removal fails',()=>{
    const f=fixture({failRemove:true}),before=f.state();
    assert.match(f.c.copyKeySignatures({srcStaff:1,dstStaff:0}).error,/simulated native/);
    assert.deepEqual(f.state(),before);
});
check('copyLyrics does not insert syllables inside an explicit destination melisma',()=>{
    const f=fixture({lyricsEverywhere:true,targetMelisma:true});
    const r=f.c.copyLyrics({srcStaff:0,dstStaff:1});
    assert.equal(r.success,true,r.error);
    assert.equal(r.existing,1);
    assert.equal(r.copied,1);
    assert.deepEqual(plain(r.protectedLyrics.map(l=>l.tick)),[480,2400]);
    assert.equal(f.state().tracks[4][1].lyrics,undefined);
});
check('copyLyrics reports unmatched rhythms, preserves explicit text and supports undo',()=>{
    const f=fixture({lyricsEverywhere:true}),c=f.c,before=f.state();
    const r=c.copyLyrics({srcStaff:0,dstStaff:1,dstVoice:1});
    assert.equal(r.success,true,r.error);
    assert.equal(r.copied,3);
    assert.equal(r.unmatched.length,1);
    assert.equal(r.unmatched[0].tick,3840);
    assert.equal(c.setLyric({staff:1,voice:1,tick:0,text:'own word'}).success,true);
    const again=c.copyLyrics({srcStaff:0,dstStaff:1,dstVoice:1});
    assert.equal(again.existing,3);
    assert.equal(f.state().tracks[5][0].lyrics[0].text,'own word');
    c.undo();c.undo();c.undo();assert.deepEqual(f.state(),before);
    assert.match(c.copyLyrics({srcStaff:0,dstStaff:0}).error,/must differ/);
});
check('clearVoice removes only rests, refuses pitched content; swapVoices normalizes a copy into voice 0',()=>{
    const f=fixture(),c=f.c;
    c.selectCustomRange({startTick:3840,endTick:5760,startStaff:1,endStaff:2});
    c.addRest({voice:1,duration:{numerator:1,denominator:2},advanceCursorAfterAction:false});
    assert(f.state().tracks[5].some(e=>e.tick===3840&&!e.pitches.length));
    const r=c.clearVoice({staff:1,voice:1,startTick:3840,endTick:5760});
    assert.equal(r.success,true,r.error);
    assert.equal(r.removedRests,1);
    assert(!f.state().tracks[5].some(e=>e.tick===3840));
    assert.match(c.clearVoice({staff:1,voice:1}).error,/pitched/);
    // normalize: swap voice 1 content into voice 0 on staff 1
    const s=c.swapVoices({voice1:0,voice2:1,startStaff:1,endStaff:2,startTick:0,endTick:5760});
    assert.equal(s.success,true,s.error);
    assert(f.state().tracks[4].some(e=>e.tick===480&&e.pitches.includes(52))); // voice 1 content now in voice 0
    assert(f.state().tracks[5].some(e=>e.tick===0&&e.pitches.includes(48)));  // old voice 0 content now in voice 1
    // clearVoice refuses to delete that pitched leftover (safety); rests-only voices clear fine
    assert.match(c.clearVoice({staff:1,voice:1}).error,/pitched/);
});
check('copyRange refuses same source and destination and top-level-only inside eval',()=>{
    const f=fixture(),c=f.c;c.root.allowEval=true;
    assert.match(c.copyRange({dstStaff:0,srcStaff:0}).error,/differ/);
    const nested=c.runCode({code:'ctx.processCommand({action:"copyRange",params:{dstStaff:1,srcStaff:0}});return 1;'});
    assert.equal(nested.status,'error');
    assert.match(nested.error,/top level/);
});
check('lyrics are readable, settable and transformable by declarative rules',()=>{
    const f=fixture(),c=f.c;
    const g=c.getLyrics({staff:0});
    assert.equal(g.success,true);
    assert.equal(g.lyrics.length,1);
    assert.equal(g.lyrics[0].text,'å');
    assert.equal(g.lyrics[0].measure,1);
    assert.equal(c.setLyric({staff:0,tick:0,text:'Hello'}).success,true);
    assert.equal(f.state().tracks[0][0].lyrics[0].text,'Hello');
    const t=c.transformLyrics({staff:0,rules:[['hello','bye']],wholeSyllable:true});
    assert.equal(t.success,true,t.error);
    assert.equal(t.changed,1);
    assert.equal(f.state().tracks[0][0].lyrics[0].text,'Bye'); // first-letter case kept
    const t2=c.transformLyrics({staff:0,rules:[['B','b']]}); // substring mode is case-sensitive
    assert.equal(f.state().tracks[0][0].lyrics[0].text,'bye');
    assert.match(c.setLyric({staff:0,tick:480,text:'x'}).error,/No lyric/);
    assert.match(c.transformLyrics({rules:'nope'}).error,/array/);
});
check('layout breaks are set, listed, replaced and cleared, one undo step each',()=>{
    const f=fixture(),c=f.c;
    const r=c.setLayoutBreak({measure:2,type:'page'});
    assert.equal(r.success,true,r.error);
    assert.equal(f.state().breaks[480].layoutBreakType,0); // PAGE
    assert.deepEqual(plain(c.getLayoutBreaks({}).layoutBreaks).map(b=>b.measure),[2]);
    assert.equal(c.setLayoutBreak({measure:2,type:'section'}).success,true);
    assert.equal(f.state().breaks[480].layoutBreakType,2); // replaced, not duplicated
    assert.equal(c.getLayoutBreaks({}).layoutBreaks.length,1);
    c.setLayoutBreak({measure:3,type:'line'});
    assert.equal(c.getLayoutBreaks({}).layoutBreaks.length,2);
    c.setLayoutBreak({measure:2,type:'none'});
    assert.deepEqual(plain(c.getLayoutBreaks({}).layoutBreaks).map(b=>b.measure),[3]);
    c.undo();
    assert.equal(c.getLayoutBreaks({}).layoutBreaks.length,2); // only the clear was undone
    assert.match(c.setLayoutBreak({measure:2,type:'bogus'}).error,/type must be/);
});
check('instrument changes (the instrument sense of "system") are listed, placed, replaced, removed',()=>{
    const f=fixture(),c=f.c;
    assert.deepEqual(plain(c.getInstrumentChanges({}).instrumentChanges),[]);
    const r=c.setInstrumentChange({staff:0,tick:2400,instrumentId:'grand-piano'});
    assert.equal(r.success,true,r.error);
    const g=c.getInstrumentChanges({});
    assert.equal(g.instrumentChanges.length,1);
    assert.equal(g.instrumentChanges[0].tick,2400);
    assert.equal(g.instrumentChanges[0].measure,3);
    assert.equal(g.instrumentChanges[0].instrumentId,'grand-piano');
    assert.match(c.setInstrumentChange({staff:0,tick:0,instrumentId:'no-such-instrument'}).error,/No part/);
    assert.equal(c.setInstrumentChange({staff:0,tick:2400,instrumentId:''}).success,true); // remove
    assert.equal(c.getInstrumentChanges({}).instrumentChanges.length,0);
    c.setInstrumentChange({staff:1,tick:480,instrumentId:'grand-piano'});
    assert.deepEqual(plain(c.getInstrumentChanges({staff:1}).instrumentChanges).map(e=>e.tick),[480]);
    assert.deepEqual(plain(c.getInstrumentChanges({staff:0}).instrumentChanges),[]);
});
check('sequences stop on returned errors, preserve earlier edits and report progress', () => {
    const f=fixture(), c=f.c;
    const before=c.getScoreMetadata({}).metadata.numMeasures;
    const r=c.processSequence({sequence:[
        {action:'appendMeasure',params:{count:1}},
        {action:'goToMeasure',params:{measure:999}},
        {action:'appendMeasure',params:{count:3}}]});
    assert.equal(r.success,false);
    assert.equal(r.completedCount,1);
    assert.equal(r.failedIndex,1);
    assert.equal(r.skippedCount,1);
    assert.equal(r.sequenceRolledBack,false);
    assert.equal(r.results.length,2);
    assert.equal(c.getScoreMetadata({}).metadata.numMeasures,before+1);
    c.undo();
    assert.equal(c.getScoreMetadata({}).metadata.numMeasures,before);
});
check('thrown and nested action failures retain receipts and skip dependent actions', () => {
    const {c}=fixture();
    const thrown=c.processSequence({sequence:[{action:'ping',params:{}},
        {action:'getHarmonies',params:{staff:-1}},{action:'appendMeasure',params:{count:1}}]});
    assert.equal(thrown.success,false);
    assert.deepEqual(plain(thrown.results.slice(0,1)),['pong']);
    assert(thrown.results[1].error);
    assert.equal(thrown.failedIndex,1);
    const nested=c.processSequence({sequence:[{action:'processSequence',params:{sequence:[
        {action:'goToMeasure',params:{measure:999}}, {action:'appendMeasure',params:{count:1}}]}},
        {action:'appendMeasure',params:{count:1}}]});
    assert.equal(nested.success,false);
    assert.equal(nested.results[0].failedIndex,0);
    assert.equal(nested.skippedCount,1);
    assert.equal(c.getScoreMetadata({}).metadata.numMeasures,4);
});
check('compact batches never construct score summaries, even in navigation results', () => {
    const {c}=fixture();
    const summary=c.getScoreSummary;
    c.getScoreSummary=()=>{throw new Error('unexpected full summary');};
    const r=c.processSequence({sequence:[{action:'goToMeasure',params:{measure:2}},
        {action:'goToBeginningOfScore',params:{}},{action:'ping',params:{}}]});
    assert.equal(r.success,true);
    assert(!('currentScore' in r));
    assert(!('elements' in r.currentSelection));
    assert(!JSON.stringify(r).includes('unexpected full summary'));
    c.getScoreSummary=summary;
    const full=c.processSequence({sequence:[{action:'ping',params:{}}],includeScore:true});
    assert.deepEqual(plain(full.currentScore),plain(summary()));
    assert.equal(c.root.summarySuppression,0);
    assert.equal(c.root.sequenceDepth,0);
});
check('failed final read-back reports completed edits and releases sequence state', () => {
    const {c}=fixture();
    c.getScoreSummary=()=>{throw new Error('read-back failed');};
    const r=c.processSequence({sequence:[{action:'appendMeasure',params:{count:1}}],includeScore:true});
    assert.equal(r.success,false);
    assert.equal(r.completedCount,1);
    assert(r.readbackError);
    assert.equal(c.getScoreMetadata({}).metadata.numMeasures,5);
    assert.equal(c.root.sequenceDepth,0);
    assert.equal(c.root.summarySuppression,0);
    assert.equal(c.processSequence({sequence:[{action:'ping',params:{}}]}).success,true);
});
check('navigation boundary failures stop sequences and set the wire error status', () => {
    const {c}=fixture();
    const r=c.processSequence({sequence:[{action:'prevElement',params:{}},
        {action:'appendMeasure',params:{count:1}}]});
    assert.equal(r.success,false);
    assert.equal(r.failedIndex,0);
    assert.equal(c.getScoreMetadata({}).metadata.numMeasures,4);
    let reply;
    c.api.websocketserver={send(_id,text){reply=JSON.parse(text);}};
    c.processMessage(JSON.stringify({action:'goToMeasure',params:{measure:999}}),1);
    assert.equal(reply.status,'error');
});
console.log(`${checks}/${checks} plugin regression checks passed`);
}

module.exports = {fixture};
