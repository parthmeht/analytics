// AutoWorkoutDetector — synthetic known-answer tests.
//
// RHR 55 / HRmax 190 throughout, so the gate is
// max(55 + 40, round(55 + 0.45·135)) = 116 bpm.
import 'package:test/test.dart';
import 'package:openstrap_analytics/src/onehz/workout/auto_detect.dart';
import 'package:openstrap_analytics/src/onehz/workout/sport.dart';

const _rhr = 55;
const _max = 190;

class _Hr {
  final ts = <int>[];
  final bpm = <int>[];

  /// Constant [v] for seconds [from, to).
  void flat(int from, int to, int v) {
    for (var t = from; t < to; t++) {
      ts.add(t);
      bpm.add(v);
    }
  }

  /// Linear ramp [a] → [b] over seconds [from, to).
  void ramp(int from, int to, int a, int b) {
    final n = to - from;
    for (var t = from; t < to; t++) {
      ts.add(t);
      bpm.add((a + (b - a) * (t - from) / n).round());
    }
  }
}

List<MotionPoint> _motion(int from, int to, double v,
        {int? holeFrom, int? holeTo}) =>
    [
      for (var t = from; t < to; t++)
        if (holeFrom == null || t < holeFrom || t >= holeTo!)
          MotionPoint(t, v),
    ];

List<DetectedWorkout> _detect(_Hr hr,
        {List<MotionPoint>? motion, SportClassifier? classify}) =>
    AutoWorkoutDetector.detect(
      hrTs: hr.ts,
      hrBpm: hr.bpm,
      restingBpm: _rhr,
      maxBpm: _max,
      motion: motion,
      classify: classify ?? defaultSportClassifier,
    );

/// 3 h day: rest, a gradual 20-min warm-up 70→150, 30 min at 150, rest.
/// The warm-up is slow enough that the onset bypass cannot fire.
_Hr _gradualBout() => _Hr()
  ..flat(0, 3600, 70)
  ..ramp(3600, 4800, 70, 150)
  ..flat(4800, 6600, 150)
  ..flat(6600, 10800, 70);

/// 3 h day: rest, a sharp step to 150 for 30 min, rest.
_Hr _sharpBout() => _Hr()
  ..flat(0, 3600, 70)
  ..flat(3600, 5400, 150)
  ..flat(5400, 10800, 70);

void main() {
  group('motion series with no sample inside the window', () {
    test('is judged on HR alone, like a null motion series', () {
      final hr = _gradualBout();
      final hrOnly = _detect(hr);
      expect(hrOnly, hasLength(1));

      // Motion present for the rest of the day, absent across the bout.
      final motion = _motion(0, 10800, 0.3, holeFrom: 3600, holeTo: 6600);
      final withHole = _detect(hr, motion: motion);
      expect(withHole, hasLength(1));
      expect(withHole.single.startSec, hrOnly.single.startSec);
      expect(withHole.single.endSec, hrOnly.single.endSec);
    });

    test('hands the classifier no motion features', () {
      final seen = <MotionFeatures?>[];
      final out = _detect(
        _sharpBout(),
        motion: _motion(0, 10800, 0.3, holeFrom: 3000, holeTo: 6000),
        classify: (bout, feats) {
          seen.add(feats);
          return 'x';
        },
      );
      expect(out, hasLength(1));
      expect(seen, [isNull]);
    });

    test('a measured still wrist still fails the gate without an onset', () {
      final out = _detect(_gradualBout(), motion: _motion(0, 10800, 0.01));
      expect(out, isEmpty);
    });

    test('measured motion above the gate confirms and reaches the classifier',
        () {
      final seen = <MotionFeatures?>[];
      final out = _detect(
        _gradualBout(),
        motion: _motion(0, 10800, 0.3),
        classify: (bout, feats) {
          seen.add(feats);
          return 'x';
        },
      );
      expect(out, hasLength(1));
      expect(seen.single!.meanIntensity, closeTo(0.3, 1e-9));
    });
  });

  group('onset bypass', () {
    test('a sharp HR onset survives a low-motion window', () {
      final seen = <MotionFeatures?>[];
      final out = _detect(
        _sharpBout(),
        motion: _motion(0, 10800, 0.01),
        classify: (bout, feats) {
          seen.add(feats);
          return 'x';
        },
      );
      expect(out, hasLength(1));
      expect(out.single.avgBpm, 150);
      expect(seen.single!.meanIntensity, closeTo(0.01, 1e-9));
    });

    test('abstains when there is no pre-window to measure the onset against',
        () {
      // Recording starts mid-elevation: nothing before the span.
      final hr = _Hr()
        ..flat(0, 1800, 150)
        ..flat(1800, 5400, 70);
      expect(_detect(hr), hasLength(1));
      expect(_detect(hr, motion: _motion(0, 5400, 0.01)), isEmpty);
    });
  });

  group('maxGapS', () {
    test('a hole in the record longer than maxGapS splits the span', () {
      // Two 15-min efforts with 40 min of no samples between them.
      final hr = _Hr()
        ..flat(0, 1800, 70)
        ..flat(1800, 2700, 150)
        ..flat(5100, 6000, 150)
        ..flat(6000, 9000, 70);
      final out = _detect(hr);
      expect(out, hasLength(2));
      expect(out[0].endSec, 2699);
      expect(out[1].startSec, 5100);
    });

    test('a hole no longer than maxGapS is bridged', () {
      final hr = _Hr()
        ..flat(0, 1800, 70)
        ..flat(1800, 2700, 150)
        ..flat(2760, 3600, 150)
        ..flat(3600, 6000, 70);
      final out = _detect(hr);
      expect(out, hasLength(1));
      expect(out.single.startSec, 1800);
      expect(out.single.endSec, 3599);
    });
  });

  group('merge', () {
    test('spans less than mergeGapS apart merge into one bout', () {
      // 3 min of present, resting HR between two 15-min efforts.
      final hr = _Hr()
        ..flat(0, 1800, 70)
        ..flat(1800, 2700, 150)
        ..flat(2700, 2880, 70)
        ..flat(2880, 3780, 150)
        ..flat(3780, 7000, 70);
      final out = _detect(hr);
      expect(out, hasLength(1));
      expect(out.single.startSec, 1800);
      expect(out.single.endSec, 3779);
    });

    test('spans at least mergeGapS apart stay separate', () {
      final hr = _Hr()
        ..flat(0, 1800, 70)
        ..flat(1800, 2700, 150)
        ..flat(2700, 3300, 70)
        ..flat(3300, 4200, 150)
        ..flat(4200, 7000, 70);
      expect(_detect(hr), hasLength(2));
    });
  });

  group('resting HR', () {
    test('absent resting HR abstains instead of assuming 60', () {
      final hr = _sharpBout();
      expect(
        AutoWorkoutDetector.detect(
            hrTs: hr.ts, hrBpm: hr.bpm, restingBpm: null, maxBpm: _max),
        isEmpty,
      );
      final m = autoDetectWorkouts(
          hrTs: hr.ts, hrBpm: hr.bpm, restingBpm: null, maxBpm: _max);
      expect(m.value, isNull);
      expect(m.note, 'need_input:resting_hr');
    });
  });

  group('HRmax', () {
    test('absent ceiling abstains instead of assuming 190', () {
      final hr = _sharpBout();
      expect(_detect(hr), hasLength(1));
      expect(
        AutoWorkoutDetector.detect(
            hrTs: hr.ts, hrBpm: hr.bpm, restingBpm: _rhr, maxBpm: null),
        isEmpty,
      );
      final m = autoDetectWorkouts(
          hrTs: hr.ts, hrBpm: hr.bpm, restingBpm: _rhr, maxBpm: null);
      expect(m.value, isNull);
      expect(m.note, 'need_input:hr_max');
    });

    test("the gate follows the caller's ceiling", () {
      // RHR 62, HRmax 165: gate = max(102, round(62 + 0.45·103)) = 108, so a
      // 25-min bout at 115 is a suggestion. A 190 ceiling would put the gate
      // at 120 and drop it.
      final hr = _Hr()
        ..flat(0, 3600, 70)
        ..flat(3600, 5100, 115)
        ..flat(5100, 9000, 70);
      final out = AutoWorkoutDetector.detect(
          hrTs: hr.ts, hrBpm: hr.bpm, restingBpm: 62, maxBpm: 165);
      expect(out, hasLength(1));
      expect(
        AutoWorkoutDetector.detect(
            hrTs: hr.ts, hrBpm: hr.bpm, restingBpm: 62, maxBpm: 190),
        isEmpty,
      );
    });
  });

  group('maxWorkoutMin', () {
    // 5 h day: rest, a sharp step to 150 for [minutes], rest.
    _Hr bout(int minutes) => _Hr()
      ..flat(0, 3600, 70)
      ..flat(3600, 3600 + minutes * 60, 150)
      ..flat(3600 + minutes * 60, 18000, 70);

    test('a window over the cap is dropped in HR-only mode', () {
      expect(_detect(bout(150)), isEmpty);
      // The cap itself, not the length of the day: 110 min is a suggestion.
      expect(_detect(bout(110)), hasLength(1));
    });

    test('measured motion above the gate keeps a window over the cap', () {
      final out = _detect(bout(150), motion: _motion(0, 18000, 0.3));
      expect(out, hasLength(1));
      expect(out.single.startSec, 3600);
      expect(out.single.durationMin, 149);
    });

    test('a still wrist does not lift the cap, even with a sharp onset', () {
      // The step from 70 to 150 passes the onset bypass, which lets a
      // low-motion window through the motion gate. It does not lift the cap.
      expect(_detect(bout(150), motion: _motion(0, 18000, 0.01)), isEmpty);
      expect(_detect(bout(110), motion: _motion(0, 18000, 0.01)), hasLength(1));
    });

    test('a window with no motion samples inside keeps the cap', () {
      final motion =
          _motion(0, 18000, 0.3, holeFrom: 3600, holeTo: 3600 + 150 * 60);
      expect(_detect(bout(150), motion: motion), isEmpty);
    });

    test('motion that is not a number does not lift the cap', () {
      for (final bad in [double.nan, double.infinity]) {
        final motion = _motion(0, 18000, 0.3)..[7200] = MotionPoint(7200, bad);
        expect(_detect(bout(150), motion: motion), isEmpty, reason: '$bad');
        // Under the cap nothing changes: the window is still suggested.
        expect(_detect(bout(110), motion: motion), hasLength(1),
            reason: '$bad');
      }
    });

    test('motion samples for under half the effort do not lift the cap', () {
      // High motion for the first 70 of 150 min, then no samples at all.
      final sparse = _motion(0, 18000, 0.3,
          holeFrom: 3600 + 70 * 60, holeTo: 3600 + 150 * 60);
      expect(_detect(bout(150), motion: sparse), isEmpty);
      // 80 of 150 min is over half.
      final enough = _motion(0, 18000, 0.3,
          holeFrom: 3600 + 80 * 60, holeTo: 3600 + 150 * 60);
      expect(_detect(bout(150), motion: enough), hasLength(1));
    });
  });

  group('motionPoints gap safety', () {
    test('resets post-gap intensity to 0 across a hole > maxGapS and divides by dt inside maxGapS', () {
      final pts = AutoWorkoutDetector.motionPoints(
        [100, 101, 111, 300],
        [1.0, 0.0, 1.0, 0.0],
        [0.0, 1.0, 0.0, 1.0],
        [0.0, 0.0, 0.0, 0.0],
      );
      expect(pts, hasLength(4));
      expect(pts[0].intensity, 0.0);
      expect(pts[1].intensity, closeTo(1.41421356, 1e-5)); // dt = 1
      expect(pts[2].intensity, closeTo(1.41421356 / 10.0, 1e-5)); // dt = 10 <= 90
      expect(pts[3].intensity, 0.0); // dt = 189 > maxGapS (90)
    });
  });

  group('false-positive guards (showers, marginal stress, chores)', () {
    test('rejects hot shower (sharp HR onset + low motion + 0 steps + rapid skinTempC jump >= 35 C)', () {
      final hr = _Hr()
        ..flat(0, 1800, 72)
        ..flat(1800, 2880, 132) // 18 min in hot shower
        ..flat(2880, 4800, 74);
      final motion = _motion(0, 4800, 0.05);
      final steps = [
        for (var m = 0; m < 80; m++) MinuteStepPoint(m, 0),
      ];
      final temp = <SkinTempPoint>[
        for (var t = 1500; t < 1800; t += 10) SkinTempPoint(t, 33.1),
        for (var t = 1800; t < 2880; t += 10)
          SkinTempPoint(t, t < 2040 ? 33.1 + 3.3 * (t - 1800) / 240.0 : 36.4),
      ];
      final out = AutoWorkoutDetector.detect(
        hrTs: hr.ts,
        hrBpm: hr.bpm,
        restingBpm: _rhr,
        maxBpm: _max,
        motion: motion,
        stepMinutes: steps,
        skinTempC: temp,
        classify: physiologicalSportClassifier,
      );
      expect(out, isEmpty);
    });

    test('preserves genuine indoor cycling (sharp HR onset + low motion + low steps + steady skinTempC)', () {
      final hr = _Hr()
        ..flat(0, 1800, 72)
        ..flat(1800, 3600, 142) // 30 min indoor bike (~0.64 HRR)
        ..flat(3600, 5400, 74);
      final motion = _motion(0, 5400, 0.05);
      final steps = [
        for (var m = 0; m < 90; m++) MinuteStepPoint(m, 4),
      ];
      final temp = <SkinTempPoint>[
        for (var t = 1500; t < 3600; t += 10) SkinTempPoint(t, 32.9),
      ];
      final out = AutoWorkoutDetector.detect(
        hrTs: hr.ts,
        hrBpm: hr.bpm,
        restingBpm: _rhr,
        maxBpm: _max,
        motion: motion,
        stepMinutes: steps,
        skinTempC: temp,
        classify: physiologicalSportClassifier,
      );
      expect(out, hasLength(1));
      expect(out.single.sport, 'cycling');
    });

    test('rejects marginal stationary stress onset (< 0.50 HRR) while keeping vigorous onset (>= 0.50 HRR)', () {
      // RHR 55, HRmax 190 -> 0.45 HRR = 116 bpm, 0.50 HRR = 123 bpm.
      final marginalStress = _Hr()
        ..flat(0, 1800, 72)
        ..flat(1800, 3000, 117) // clears 116 floor & +45 onset, but < 0.50 HRR (123)
        ..flat(3000, 4800, 72);
      expect(
        _detect(marginalStress, motion: _motion(0, 4800, 0.02)),
        isEmpty,
      );
      expect(
        _detect(_sharpBout(), motion: _motion(0, 10800, 0.02)),
        hasLength(1),
      );
    });

    test('rejects low-cadence household chores (marginal HR + arm motion + shuffling 35 spm)', () {
      final chores = _Hr()
        ..flat(0, 1800, 74)
        ..flat(1800, 2760, 118) // 16 min at 0.467 HRR
        ..flat(2760, 4500, 74);
      final motion = _motion(0, 4500, 0.20);
      final steps = [
        for (var m = 0; m < 75; m++)
          MinuteStepPoint(m, (m >= 30 && m < 46) ? 35 : 2),
      ];
      final out = AutoWorkoutDetector.detect(
        hrTs: chores.ts,
        hrBpm: chores.bpm,
        restingBpm: _rhr,
        maxBpm: _max,
        motion: motion,
        stepMinutes: steps,
        classify: physiologicalSportClassifier,
      );
      expect(out, isEmpty);
    });
  });

  group('multi-modal workouts (pulsatile strength, brisk walk, coalescing)', () {
    test('detects and bridges a two-block pulsatile weight-training session into 1 bout', () {
      final hr = _Hr()..flat(0, 1200, 68);
      final motion = <MotionPoint>[
        for (var t = 0; t < 1200; t++) MotionPoint(t, 0.02),
      ];
      var t = 1200;
      // Block 1: 6 sets of 60 s @ 132 bpm / 0.30 g/s + 180 s rest @ 92 bpm / 0.04 g/s (24 min)
      for (var setIdx = 0; setIdx < 6; setIdx++) {
        hr.flat(t, t + 60, 132);
        for (var s = t; s < t + 60; s++) {
          motion.add(MotionPoint(s, 0.30));
        }
        t += 60;
        if (setIdx < 5) {
          hr.flat(t, t + 180, 92);
          for (var s = t; s < t + 180; s++) {
            motion.add(MotionPoint(s, 0.04));
          }
          t += 180;
        }
      }
      // 12-min equipment / station transition where HR stays in active recovery (88 bpm >= 55 + 0.15*135 = 75)
      hr.flat(t, t + 720, 88);
      for (var s = t; s < t + 720; s++) {
        motion.add(MotionPoint(s, 0.05));
      }
      t += 720;
      // Block 2: 4 sets of 60 s @ 134 bpm / 0.28 g/s + 180 s rest @ 90 bpm / 0.04 g/s
      for (var setIdx = 0; setIdx < 4; setIdx++) {
        hr.flat(t, t + 60, 134);
        for (var s = t; s < t + 60; s++) {
          motion.add(MotionPoint(s, 0.28));
        }
        t += 60;
        if (setIdx < 3) {
          hr.flat(t, t + 180, 90);
          for (var s = t; s < t + 180; s++) {
            motion.add(MotionPoint(s, 0.04));
          }
          t += 180;
        }
      }
      final expectedEnd = t - 1;
      hr.flat(t, t + 1200, 68);
      for (var s = t; s < t + 1200; s++) {
        motion.add(MotionPoint(s, 0.02));
      }
      final steps = [
        for (var m = 0; m <= (t + 1200) ~/ 60; m++) MinuteStepPoint(m, 14),
      ];

      final out = AutoWorkoutDetector.detect(
        hrTs: hr.ts,
        hrBpm: hr.bpm,
        restingBpm: _rhr,
        maxBpm: _max,
        motion: motion,
        stepMinutes: steps,
        classify: physiologicalSportClassifier,
      );
      expect(out, hasLength(1));
      expect(out.single.startSec, 1200);
      expect(out.single.endSec, expectedEnd);
      expect(out.single.sport, 'weight_training');
    });

    test('detects sustained brisk walk (>=20 min, >=95 spm) below cardio HR floor and types as walking', () {
      // Walk from minute 20 to minute 48 (28 min) at 104 bpm (< 116 cardio gate), 108 spm with a 1-min crosswalk stop at minute 32.
      final hr = _Hr()
        ..flat(0, 1200, 66)
        ..flat(1200, 2880, 104)
        ..flat(2880, 4200, 66);
      final motion = [
        for (var t = 0; t < 4200; t++)
          MotionPoint(t, (t >= 1200 && t < 2880) ? 0.22 : 0.02),
      ];
      final steps = <MinuteStepPoint>[
        for (var m = 0; m < 70; m++)
          MinuteStepPoint(
            m,
            (m >= 20 && m < 48) ? (m == 32 ? 15 : 108) : 0,
          ),
      ];
      final out = AutoWorkoutDetector.detect(
        hrTs: hr.ts,
        hrBpm: hr.bpm,
        restingBpm: _rhr,
        maxBpm: _max,
        motion: motion,
        stepMinutes: steps,
        classify: physiologicalSportClassifier,
      );
      expect(out, hasLength(1));
      expect(out.single.sport, 'walking');
      expect(out.single.durationMin, inInclusiveRange(27, 28));
    });

    test('coalesces overlapping modalities on a vigorous run into a single running bout', () {
      final hr = _Hr()
        ..flat(0, 1200, 66)
        ..flat(1200, 3000, 160) // 30 min run (qualifies under sustained cardio AND cadence)
        ..flat(3000, 4200, 68);
      final motion = [
        for (var t = 0; t < 4200; t++)
          MotionPoint(t, (t >= 1200 && t < 3000) ? 0.45 : 0.02),
      ];
      final steps = <MinuteStepPoint>[
        for (var m = 0; m < 70; m++)
          MinuteStepPoint(m, (m >= 20 && m < 50) ? 165 : 0),
      ];
      final out = AutoWorkoutDetector.detect(
        hrTs: hr.ts,
        hrBpm: hr.bpm,
        restingBpm: _rhr,
        maxBpm: _max,
        motion: motion,
        stepMinutes: steps,
        classify: physiologicalSportClassifier,
      );
      expect(out, hasLength(1));
      expect(out.single.sport, 'running');
    });

    test('low-step elevated-HR bout without motion series does not classify as cycling', () {
      final hr = _Hr()
        ..flat(0, 1800, 72)
        ..flat(1800, 3600, 142) // 30 min elevated HR (~0.64 HRR)
        ..flat(3600, 5400, 74);
      final steps = [
        for (var m = 0; m < 90; m++) MinuteStepPoint(m, 4),
      ];
      final out = AutoWorkoutDetector.detect(
        hrTs: hr.ts,
        hrBpm: hr.bpm,
        restingBpm: _rhr,
        maxBpm: _max,
        motion: null,
        stepMinutes: steps,
        classify: physiologicalSportClassifier,
      );
      expect(out, hasLength(1));
      expect(out.single.sport, 'detected');
    });

    test('rejects 20-minute walk span when 5 step minutes are missing (obs == 15 < 20)', () {
      // Minutes 20..39 span 20 minutes, with 5 missing minutes (15 observed).
      // Missing minutes at 22, 26, 30, 34, 38 are isolated single-minute gaps so
      // active minutes still link into a single 20-minute run (spanMins == 20).
      final missing = {22, 26, 30, 34, 38};
      final hr = _Hr()
        ..flat(0, 1200, 66)
        ..flat(1200, 2400, 104) // 104 >= walkHrFloor (82), < cardio floor (116)
        ..flat(2400, 3600, 66);
      final steps = <MinuteStepPoint>[
        for (var m = 0; m < 60; m++)
          if (!missing.contains(m))
            MinuteStepPoint(m, (m >= 20 && m <= 39) ? 108 : 0),
      ];
      final out = AutoWorkoutDetector.detect(
        hrTs: hr.ts,
        hrBpm: hr.bpm,
        restingBpm: _rhr,
        maxBpm: _max,
        stepMinutes: steps,
        classify: physiologicalSportClassifier,
      );
      expect(out, isEmpty);
    });

    test('rejects low-intensity household chores/errands emitted by pulsatile clusters (Dec 22 analogue)', () {
      // rhr=54, max=186 (HRR=132):
      // - 0.35 HRR = 100 bpm (old surge floor fired on chores)
      // - 0.45 HRR = 113 bpm
      // - 0.52 HRR = 123 bpm (chore ceiling)
      // - 0.78 HRR = 157 bpm (chore peak bar)
      // Two 2-surge blocks (each burst 60 s @ 136..146 bpm / 0.28 g/s, 3 min
      // inter-burst tidying @ 106 bpm / 0.20 g/s) bridged by 14 min of light
      // chores (106 bpm, duty > 0.50, cad = 42 spm): ~32 min, mHrr ≈ 0.44, pHrr ≈ 0.70.
      final hr = _Hr()..flat(0, 900, 72);
      final motion = <MotionPoint>[
        for (var t = 0; t < 900; t++) MotionPoint(t, 0.02),
      ];
      var t = 900;
      void burst(int peakBpm) {
        hr.flat(t, t + 60, peakBpm);
        for (var s = t; s < t + 60; s++) {
          motion.add(MotionPoint(s, 0.28));
        }
        t += 60;
      }
      void tidy(int durS, int bpm) {
        for (var s = 0; s < durS; s++) {
          hr.ts.add(t + s);
          hr.bpm.add(bpm);
          motion.add(MotionPoint(t + s, (s % 120) < 75 ? 0.22 : 0.12));
        }
        t += durS;
      }
      // Block 1 (2 surges separated by 3 min)
      burst(146);
      tidy(180, 98);
      burst(134);
      // 14-min inter-block tidying (< 100 old surgeFloor, well above 74 bridge floor)
      tidy(840, 96);
      // Block 2 (2 surges separated by 3 min)
      burst(134);
      tidy(180, 98);
      burst(136);
      final endChores = t;
      hr.flat(t, t + 900, 72);
      for (var s = t; s < t + 900; s++) {
        motion.add(MotionPoint(s, 0.02));
      }
      final steps = [
        for (var m = 0; m < (t + 900) ~/ 60; m++)
          MinuteStepPoint(m, (m >= 15 && m < endChores ~/ 60) ? 42 : 2),
      ];

      // With step counts (42 spm chores) -> rejected.
      expect(
        AutoWorkoutDetector.detect(
          hrTs: hr.ts,
          hrBpm: hr.bpm,
          restingBpm: 54,
          maxBpm: 186,
          motion: motion,
          stepMinutes: steps,
          classify: physiologicalSportClassifier,
        ),
        isEmpty,
      );
      // Even without step counts (continuous duty > 0.50, mHrr < 0.45, pHrr < 0.75) -> rejected.
      expect(
        AutoWorkoutDetector.detect(
          hrTs: hr.ts,
          hrBpm: hr.bpm,
          restingBpm: 54,
          maxBpm: 186,
          motion: motion,
          classify: physiologicalSportClassifier,
        ),
        isEmpty,
      );
    });

    test('rejects low-cadence sustained chores even with >=4 sub-vigorous surges', () {
      // rhr=54, max=186 (HRR=132): floor=113, choreCeiling=123 (0.52 HRR), chorePeak=157 (0.78 HRR).
      // Sustained window with 4 distinct surges peaking at 142 bpm (0.667 HRR < 0.78)
      // separated by 30 s dips to 95 bpm (breaks surge > 20 s, keeps sustained span <= 90 s).
      // Mean HR ≈ 117 (0.477 HRR < 0.52), cad = 45 spm.
      final hr = _Hr()..flat(0, 1200, 72);
      final motion = <MotionPoint>[
        for (var t = 0; t < 1200; t++) MotionPoint(t, 0.02),
      ];
      var t = 1200;
      for (var i = 0; i < 4; i++) {
        hr.flat(t, t + 60, 142); // clear surge (0.67 HRR)
        for (var s = t; s < t + 60; s++) {
          motion.add(MotionPoint(s, 0.25));
        }
        t += 60;
        if (i < 3) {
          hr.flat(t, t + 30, 95); // 30 s dip splits surges without closing Modality 1 span
          hr.flat(t + 30, t + 330, 114); // stays above cardio floor 113
          for (var s = t; s < t + 330; s++) {
            motion.add(MotionPoint(s, 0.18));
          }
          t += 330;
        }
      }
      final endChores = t;
      hr.flat(t, t + 1200, 72);
      for (var s = t; s < t + 1200; s++) {
        motion.add(MotionPoint(s, 0.02));
      }
      final steps = [
        for (var m = 0; m < (t + 1200) ~/ 60; m++)
          MinuteStepPoint(m, (m >= 20 && m < endChores ~/ 60) ? 45 : 2),
      ];

      expect(
        AutoWorkoutDetector.detect(
          hrTs: hr.ts,
          hrBpm: hr.bpm,
          restingBpm: 54,
          maxBpm: 186,
          motion: motion,
          stepMinutes: steps,
          classify: physiologicalSportClassifier,
        ),
        isEmpty,
      );
    });

    test('prefers tighter Modality 1 boundaries over a wider Modality 2 tail (Dec 26 cycling analogue)', () {
      // rhr=54, max=186 (HRR=132): floor=113, restBridge=74.
      // 9-min warm-up with 2 surges (0.30 g/s, 122 bpm) -> 50-min core indoor
      // cycling (avg ~146, peak 177, steady 0.06 g/s with brief standing climbs
      // separated by 30 s dips so Modality 2 bridges warm-up + bike + cooldown)
      // -> 26-min post-workout walk/shower with 2 surges (122 bpm, 0.45 g/s).
      final hr = _Hr()..flat(0, 900, 70);
      final motion = <MotionPoint>[
        for (var t = 0; t < 900; t++) MotionPoint(t, 0.02),
      ];
      // Warm-up: 2 surges separated by 3 min at 90 bpm
      hr
        ..flat(900, 960, 122)
        ..flat(960, 1140, 90)
        ..flat(1140, 1200, 122)
        ..flat(1200, 1440, 92);
      for (var t = 900; t < 1440; t++) {
        motion.add(MotionPoint(t, (t < 960 || (t >= 1140 && t < 1200)) ? 0.30 : 0.05));
      }
      // Core bike: 1440..4440 (50 min)
      final bikeStart = 1440;
      for (var i = 0; i < 5; i++) {
        final seg = bikeStart + i * 600;
        // 470s seated (142 bpm, 0.06 g/s) + 30s ease-off (95 bpm, 0.06 g/s)
        // + 100s standing climb (170/177 bpm, 0.30 g/s) so meanMotion ≈ 0.10, duty < 0.45.
        hr.flat(seg, seg + 470, 142);
        hr.flat(seg + 470, seg + 500, 95);
        hr.flat(seg + 500, seg + 600, i == 4 ? 177 : 170);
        for (var t = seg; t < seg + 600; t++) {
          motion.add(MotionPoint(t, t < seg + 500 ? 0.06 : 0.30));
        }
      }
      final bikeEnd = 4439;
      // Post-workout cooldown/walk: 26 min (4440..6000) with 2 surges within bridge range
      hr
        ..flat(4440, 4680, 92)
        ..flat(4680, 4740, 122)
        ..flat(4740, 4920, 95)
        ..flat(4920, 4980, 122)
        ..flat(4980, 6000, 88)
        ..flat(6000, 6900, 70);
      for (var t = 4440; t < 6900; t++) {
        motion.add(MotionPoint(
            t,
            t < 6000
                ? ((t >= 4680 && t < 4740) || (t >= 4920 && t < 4980) ? 0.50 : 0.35)
                : 0.02));
      }
      final steps = [
        for (var m = 0; m < 6900 ~/ 60; m++)
          MinuteStepPoint(m, (m >= 24 && m < 74) ? 33 : 20),
      ];

      final out = AutoWorkoutDetector.detect(
        hrTs: hr.ts,
        hrBpm: hr.bpm,
        restingBpm: 54,
        maxBpm: 186,
        motion: motion,
        stepMinutes: steps,
        classify: physiologicalSportClassifier,
      );
      expect(out, hasLength(1));
      // Tight Modality 1 bounds (not bloated back to 900 or out to 4979).
      expect(out.single.startSec, bikeStart);
      expect(out.single.endSec, bikeEnd);
      expect(out.single.sport, 'cycling');
    });

    test('preserves overlapping Modality 2 surgeCount on tight Modality 1 bounds (Dec 23 HIIT analogue)', () {
      // rhr=55, max=186 (HRR=131): floor=114, restBridge=75.
      // 40-min sustained high-motion bout (avg ~135, peak 172, duty > 0.80)
      // preceded/followed by cooldown surges. Core window has <4 surges (continuous
      // high HR merges into 1 surge), while overlapping pulsatile cluster has >=4.
      final hr = _Hr()..flat(0, 900, 72);
      final motion = <MotionPoint>[
        for (var t = 0; t < 900; t++) MotionPoint(t, 0.02),
      ];
      // Warm-up: 2 surges before sustained bout
      hr
        ..flat(900, 960, 122)
        ..flat(960, 1140, 88)
        ..flat(1140, 1200, 122)
        ..flat(1200, 1380, 90);
      for (var t = 900; t < 1380; t++) {
        motion.add(MotionPoint(t, (t < 960 || (t >= 1140 && t < 1200)) ? 0.35 : 0.08));
      }
      // Core HIIT: 1380..3780 (40 min), continuous high HR (>= 120, avg 135, peak 172) & duty = 1.0
      final coreStart = 1380;
      for (var i = 0; i < 4; i++) {
        final seg = coreStart + i * 600;
        hr.flat(seg, seg + 300, i == 3 ? 172 : 150);
        hr.flat(seg + 300, seg + 600, 120);
        for (var t = seg; t < seg + 600; t++) {
          motion.add(MotionPoint(t, 0.38));
        }
      }
      final coreEnd = 3779;
      // Cooldown: 2 surges after sustained bout (within 19 min bridge)
      hr
        ..flat(3780, 4080, 94)
        ..flat(4080, 4140, 122)
        ..flat(4140, 4320, 94)
        ..flat(4320, 4380, 122)
        ..flat(4380, 5400, 72);
      for (var t = 3780; t < 5400; t++) {
        motion.add(MotionPoint(
            t,
            ((t >= 4080 && t < 4140) || (t >= 4320 && t < 4380)) ? 0.35 : 0.05));
      }
      final steps = [
        for (var m = 0; m < 5400 ~/ 60; m++) MinuteStepPoint(m, 48),
      ];

      final seen = <WorkoutBout>[];
      final out = AutoWorkoutDetector.detect(
        hrTs: hr.ts,
        hrBpm: hr.bpm,
        restingBpm: 55,
        maxBpm: 186,
        motion: motion,
        stepMinutes: steps,
        classify: (b, f) {
          seen.add(b);
          return physiologicalSportClassifier(b, f);
        },
      );
      expect(out, hasLength(1));
      expect(out.single.startSec, coreStart);
      expect(out.single.endSec, coreEnd);
      expect(seen.single.surgeCount, greaterThanOrEqualTo(4));
      expect(out.single.sport, 'hiit');
    });
  });
}
