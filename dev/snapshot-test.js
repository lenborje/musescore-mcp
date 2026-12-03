// Execute production snapshot export against the native API model.
const assert = require('node:assert/strict');
const {fixture} = require('./plugin-regression-test');
const {plain} = require('./plugin-test-support');

function snapshotFixture() {
    const f = fixture({lateDivisi:true, tied:true});
    const first = f.c.createCursor({startStaff:0,voice:0,startTick:0}).element._event;
    first.lyrics = [{text:'Hel',verse:0,syllabic:1,lyricTicks:{ticks:2400}}];
    const second = f.c.createCursor({startStaff:0,voice:0,startTick:480}).element._event;
    second.tieBack = true;
    return f;
}

if (require.main === module) {
    const f = snapshotFixture();
    const before = f.state(), stats = f.stats(), selection = plain(f.c.selectionState);
    let result = f.c.getScoreSnapshot({});
    assert.equal(result.success,true,result.error);
    let snapshot = plain(result.snapshot);
    assert.equal(snapshot.events.length,15);
    assert.equal(snapshot.events[0].tones[0].step,'C');
    assert.equal(snapshot.events[0].tones[0].octave,4);
    assert.equal(snapshot.events[0].tones[0].tie_forward,true);
    assert.equal(snapshot.events[1].tones[0].tie_back,true);
    assert.deepEqual(snapshot.events[0].lyrics,[{verse:1,text:'Hel',syllabic:'begin',span:{numerator:5,denominator:1}}]);
    assert.equal(snapshot.events[3].tones.length,3);
    assert.equal(snapshot.pitch_basis,'sounding');
    assert.equal(snapshot.coverage.transposition,'unknown');
    assert.deepEqual(f.state(),before);
    assert.deepEqual(f.stats(),stats);
    assert.deepEqual(plain(f.c.selectionState),selection);

    // Exact 1/7 duration and 1/7 onset, including a nested tuplet ratio.
    const e = f.c.createCursor({startStaff:0,voice:0,startTick:480}).element._event;
    e.onsetFraction = {numerator:1,denominator:28};
    e.actualFraction = {numerator:1,denominator:28};
    e.notatedTicks = 120;
    e.tuplet = {actualNotes:7,normalNotes:4,tuplet:null};
    result = f.c.getScoreSnapshot({});
    assert.equal(result.success,true,result.error);
    assert.deepEqual(plain(result.snapshot.events[1].onset),{numerator:1,denominator:7});
    assert.deepEqual(plain(result.snapshot.events[1].duration),{numerator:1,denominator:7});
    assert.deepEqual(plain(result.snapshot.events[1].tuplets),[{actual:7,normal:4}]);

    // B#3 is MIDI 60: spelled octave must not be derived by MIDI division alone.
    const n = f.c.createCursor({startStaff:0,voice:0,startTick:0}).element._event;
    n.concertTpcs = [26];
    result = f.c.getScoreSnapshot({});
    assert.deepEqual(plain(result.snapshot.events[0].tones[0]),{
        id:'event-0-tone-0',step:'B',alter:1,octave:3,tie_back:false,tie_forward:true});
    for (const [field,value,pattern] of [
        ['staffMove',1,/Cross-staff/], ['graceNotes',[{}],/Grace/], ['tuning',25,/tuning/],
        ['accidentalType',11,/Microtonal/]
    ]) {
        n[field] = value;
        assert.match(f.c.getScoreSnapshot({}).error,pattern);
        delete n[field];
    }
    assert.match(fixture({ottava:true}).c.getScoreSnapshot({}).error,/ottavas/);
    assert.match(fixture({percussion:true}).c.getScoreSnapshot({}).error,/Percussion/);
    const cursor = f.score.newCursor;
    f.score.newCursor = function() {
        const c = cursor.call(this);
        Object.defineProperty(c,'fraction',{get(){return {ticks:0};}});
        return c;
    };
    assert.match(f.c.getScoreSnapshot({}).error,/Exact fraction API/);
    console.log('PASS snapshot preservation, exact fractions, spelling, side effects and unsupported features');
}

module.exports = {snapshotFixture};
