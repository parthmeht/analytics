// auto_detect.dart — opt-in "did you just work out?" SUGGESTION detector.
//
// Opt-in workout suggestion detector (ported from AutoWorkoutDetector.swift).
// DELIBERATELY conservative (low sensitivity):
//   1. Sustained cardio / sports: ≥12-min elevation of
//      HR ≥ max(RHR+[elevatedMarginBPM], RHR+[hrrFloorFraction]·HRR) — RHR+59 at
//      RHR 60 / HRmax 190 — brief (≤90 s) dips tolerated, near windows merged,
//      observed rests of up to 15 min bridged when their mean HR stays above
//      resting (see [restBridgeMaxS]), optional motion confirmation, thermal-
//      shower and marginal-stress guards on the low-motion onset bypass, and
//      low-cadence chore rejection when hardware step counts are present.
//   2. Pulsatile set/rest clusters (strength training, weightlifting, CrossFit,
//      HIIT): ≥4 motion-confirmed effort surges linked by ≤5-min active-recovery
//      rests (HR ≥ RHR+0.18·HRR) spanning ≥20 min, with multi-block transitions
//      up to 19 min bridged when recovery HR stays ≥ RHR+0.15·HRR.
//   3. Cadence-confirmed purposeful walks: ≥20 min of sustained ambulatory gait
//      (mean ≥95 spm, ≥75% of minutes ≥85 spm; Tudor-Locke et al. 2018) with
//      mild HR elevation (≥ RHR + max(15, 0.20·HRR)) on straps carrying an
//      on-chip pedometer (never imputed when absent).
//
// This NEVER writes a row — it only ever SUGGESTS.
//
// HYBRID SEAM: every surviving bout is run through a [SportClassifier]; the
// default returns "detected" (no sport typing), while callers such as edge's
// derivation engine pass [physiologicalSportClassifier].
//
// Pure / headless: no I/O, no clock, dart:math only. All ts/start/end are unix
// SECONDS. NOT medical advice.

import 'dart:math' as math;

import '../types.dart';
import '../util.dart' show lowerBoundInt;
import 'sport.dart';

/// A candidate workout window the user can accept (Save) or reject (dismiss).
/// All fields derived purely from the HR samples inside the window.
class DetectedWorkout {
  final int startSec;
  final int endSec;
  final int avgBpm;
  final int peakBpm;

  /// Whole minutes, floor of (endSec - startSec) / 60.
  final int durationMin;

  /// Sport label from the [SportClassifier] ("detected" by default).
  final String sport;

  const DetectedWorkout({
    required this.startSec,
    required this.endSec,
    required this.avgBpm,
    required this.peakBpm,
    required this.durationMin,
    this.sport = defaultSportLabel,
  });

  Map<String, dynamic> toJson() => {
        'start_sec': startSec,
        'end_sec': endSec,
        'avg_bpm': avgBpm,
        'peak_bpm': peakBpm,
        'duration_min': durationMin,
        'sport': sport,
      };
}

/// A [startSec, endSec] span of an already-saved workout, used to exclude windows
/// that overlap a session the user has already logged.
class SavedWorkoutSpan {
  final int startSec;
  final int endSec;
  const SavedWorkoutSpan(this.startSec, this.endSec);
}

/// One motion-intensity reading aligned to the HR timeline (optional confirmation
/// signal). [intensity] is L2 gravity-delta/s vs the previous record.
class MotionPoint {
  final int ts;
  final double intensity;
  const MotionPoint(this.ts, this.intensity);
}

/// Credited hardware pedometer steps over one UTC epoch minute
/// `[minuteIndex * 60, (minuteIndex + 1) * 60)`. Only supplied by straps that
/// carry an on-chip step counter (e.g. WHOOP 5.0 / MG); null otherwise.
class MinuteStepPoint {
  final int minuteIndex;
  final int steps;
  const MinuteStepPoint(this.minuteIndex, this.steps);
}

/// Calibrated wrist skin-temperature reading in degrees Celsius at [ts] (unix
/// seconds). Only supplied on straps with calibrated °C output (e.g. WHOOP 5.0
/// / MG centi-°C); never fabricated from raw ADC counts.
class SkinTempPoint {
  final int ts;
  final double tempC;
  const SkinTempPoint(this.ts, this.tempC);
}

/// Opt-in suggestion detector.
class AutoWorkoutDetector {
  // ── Constants ─────────────────────────────────────────────────────────────

  /// Minimum elevated-gate margin (bpm above resting). A safety floor for the
  /// %HRR gate below when HRmax is low/unknown — the real threshold is [hrrFloor].
  static const int elevatedMarginBPM = 40;

  /// PRIMARY gate: a bout must sit at ≥ this fraction of heart-rate RESERVE
  /// (HRmax − RHR), not just a few bpm above rest.
  static const double hrrFloorFraction = 0.45;

  /// Low-motion windows that rely on the HR-onset bypass (stationary cycling)
  /// must sustain at least this fraction of %HRR, rejecting marginal seated
  /// stress / standing tachycardia hovering just above [hrrFloorFraction].
  static const double lowMotionOnsetMinHrrFraction = 0.50;

  /// A suggested WORKOUT is time-bounded unless measured motion confirms it.
  static const int maxWorkoutMin = 120;

  /// A candidate must hold the gate for a contiguous span ≥ this (12 min).
  static const double minSustainedMin = 12.0;

  /// A dip below the gate no longer than this does NOT break the span.
  static const int maxDipS = 90;

  /// A GAP IN THE DATA longer than this breaks the span.
  static const int maxGapS = 90;

  /// Two windows whose gap is strictly < this are merged (5 min).
  static const int mergeGapS = 5 * 60;

  /// A REST between two steady cardio bouts up to this long (inclusive) is
  /// bridged into ONE workout when [_restBridgeHolds] passes (15 min).
  static const int restBridgeMaxS = 15 * 60;

  /// Maximum active-recovery transition bridged between two motion-confirmed
  /// pulsatile set/rest blocks (e.g. changing racks/stations in a gym, 19 min).
  static const int clusterBridgeMaxS = 19 * 60;

  /// During a bridged rest the mean HR must stay at or above
  /// RHR + this fraction of heart-rate reserve (Imai et al. 1994).
  static const double restBridgeHrrFraction = 0.15;

  /// When a motion series is supplied, the window's mean per-second motion
  /// intensity (L2 gravity-vector change/s, in g) must be ≥ this to qualify.
  static const double motionConfirmMean = 0.15;

  /// Lookback immediately before a span's start for the HR-onset bypass.
  static const int onsetLookbackS = 180;

  /// The onset check's "post" window: the first stretch of the span itself.
  static const int onsetWindowS = 180;

  /// Phase-II HR kinetic onset rise threshold (Whipp & Wasserman 1972).
  static const double onsetRiseBpm = 25.0;

  // ── Pulsatile set/rest cluster constants (ESTIMATE) ──────────────────────
  static const int minSurgeDurationS = 30;
  static const int maxSurgeDipS = 20;
  static const int maxInterSetRestS = 5 * 60;
  static const int minClusterSurges = 4;
  static const int minClusterDurationS = 20 * 60;
  static const double surgeHrrFraction = 0.45;
  static const int surgeMinMarginBpm = 25;
  static const double interSetRestHrrFraction = 0.18;
  static const double surgeMotionMinG = 0.18;

  // ── Cadence-confirmed brisk walk constants (Tudor-Locke et al. 2018) ─────
  static const int minWalkDurationMin = 20;
  static const int walkActiveMinuteSpm = 85;
  static const double walkMeanMinSpm = 95.0;
  static const int maxWalkPauseMin = 2;
  static const double walkMinHrrFraction = 0.20;
  static const int walkMinMarginBpm = 15;
  static const double walkMotionMinG = 0.12;

  /// Per-second motion intensity = L2 magnitude of the gravity change per
  /// elapsed second vs the previous record (`0` on the first sample or across
  /// any record hole > [maxGapS] so an off-wrist/sync gap never manufactures a
  /// single-sample orientation spike).
  static List<MotionPoint> motionPoints(
      List<int> gravTs, List<double> gx, List<double> gy, List<double> gz) {
    final n = gravTs.length;
    if (n == 0) return const [];
    final idx = List<int>.generate(n, (i) => i)
      ..sort((a, b) => gravTs[a].compareTo(gravTs[b]));
    final out = <MotionPoint>[];
    double? px, py, pz;
    int? prevTs;
    for (var k = 0; k < n; k++) {
      final i = idx[k];
      final t = gravTs[i];
      final double intensity;
      if (k == 0 || px == null || prevTs == null) {
        intensity = 0.0;
      } else {
        final dt = t - prevTs;
        if (dt <= 0 || dt > maxGapS) {
          intensity = 0.0;
        } else {
          final dx = gx[i] - px;
          final dy = gy[i] - py!;
          final dz = gz[i] - pz!;
          intensity = math.sqrt(dx * dx + dy * dy + dz * dz) / dt;
        }
      }
      out.add(MotionPoint(t, intensity));
      px = gx[i];
      py = gy[i];
      pz = gz[i];
      prevTs = t;
    }
    return out;
  }

  /// Detect candidate workout windows across sustained cardio, pulsatile
  /// set/rest clusters (when [motion] is supplied), and cadence-confirmed brisk
  /// walks (when [stepMinutes] is supplied).
  static List<DetectedWorkout> detect({
    required List<int> hrTs,
    required List<int> hrBpm,
    int? restingBpm,
    int? maxBpm,
    List<MotionPoint>? motion,
    List<MinuteStepPoint>? stepMinutes,
    List<SkinTempPoint>? skinTempC,
    List<SavedWorkoutSpan> savedSpans = const [],
    SportClassifier classify = defaultSportClassifier,
  }) {
    final n = hrTs.length;
    if (n == 0 || maxBpm == null || restingBpm == null) return const [];
    final order = List<int>.generate(n, (i) => i)
      ..sort((a, b) => hrTs[a].compareTo(hrTs[b]));
    final ts = [for (final i in order) hrTs[i]];
    final bpm = [for (final i in order) hrBpm[i]];

    final rhr = restingBpm;
    final hrrFloor = (rhr + hrrFloorFraction * (maxBpm - rhr)).round();
    final floor = math.max(rhr + elevatedMarginBPM, hrrFloor);
    final bridgeFloor = math.min(
        floor, (rhr + restBridgeHrrFraction * (maxBpm - rhr)).round());

    final motionSeries = (motion == null || motion.isEmpty)
        ? null
        : ([...motion]..sort((a, b) => a.ts.compareTo(b.ts)));

    Map<int, int>? stepByMin;
    if (stepMinutes != null && stepMinutes.isNotEmpty) {
      stepByMin = <int, int>{
        for (final p in stepMinutes)
          if (p.steps >= 0) p.minuteIndex: p.steps,
      };
      if (stepByMin.isEmpty) stepByMin = null;
    }

    final tempSeries = (skinTempC == null || skinTempC.isEmpty)
        ? null
        : ([
            for (final p in skinTempC)
              if (p.tempC.isFinite) p
          ]..sort((a, b) => a.ts.compareTo(b.ts)));

    // Precompute motion-confirmed effort surges whenever 1 Hz motion exists;
    // reused both by Modality 2 (pulsatile set/rest clusters) and to count
    // surges inside Modality 1 windows for sport classification and chore
    // disambiguation.
    final surges = motionSeries == null
        ? const <_Surge>[]
        : _detectEffortSurges(ts, bpm, motionSeries, rhr, maxBpm);

    final candidates = <_Candidate>[
      ..._detectSustainedCardio(
        ts: ts,
        bpm: bpm,
        rhr: rhr,
        maxBpm: maxBpm,
        floor: floor,
        bridgeFloor: bridgeFloor,
        motionSeries: motionSeries,
        stepByMin: stepByMin,
        tempSeries: tempSeries,
        surges: surges,
        savedSpans: savedSpans,
      ),
      if (motionSeries != null && surges.length >= minClusterSurges)
        ..._detectPulsatileClusters(
          ts: ts,
          bpm: bpm,
          rhr: rhr,
          maxBpm: maxBpm,
          bridgeFloor: bridgeFloor,
          motionSeries: motionSeries,
          surges: surges,
          stepByMin: stepByMin,
          savedSpans: savedSpans,
        ),
      if (stepByMin != null)
        ..._detectBriskWalks(
          ts: ts,
          bpm: bpm,
          rhr: rhr,
          maxBpm: maxBpm,
          motionSeries: motionSeries,
          stepByMin: stepByMin,
          savedSpans: savedSpans,
        ),
    ];

    if (candidates.isEmpty) return const [];

    // When a Modality 1 sustained-cardio bout overlaps a wider Modality 2
    // pulsatile cluster, prefer the tighter Modality 1 boundaries (so low-HR
    // warm-up/cooldown tails and post-workout walking/shower motion from
    // Modality 2 do not bloat crisp cardio bouts) while preserving surgeCount.
    final sustained = [
      for (final c in candidates)
        if (c.modality == _Modality.sustained) c,
    ];
    final kept = <_Candidate>[...sustained];
    for (final c in candidates) {
      if (c.modality == _Modality.sustained) continue;
      if (c.modality == _Modality.pulsatile) {
        var matched = false;
        for (var j = 0; j < kept.length; j++) {
          final s = kept[j];
          if (s.modality != _Modality.sustained) continue;
          if (_overlaps(s.start, s.end, c.start, c.end)) {
            matched = true;
            if (c.surgeCount > s.surgeCount) {
              kept[j] = _Candidate(
                start: s.start,
                end: s.end,
                rests: s.rests,
                surgeCount: c.surgeCount,
                modality: s.modality,
              );
            }
          }
        }
        if (matched) continue;
      }
      kept.add(c);
    }

    // Coalesce remaining overlapping detections across modalities so a single
    // workout qualifying under more than one physiological signature (e.g. a
    // fast run) emits exactly one suggestion.
    kept.sort((a, b) {
      final c = a.start.compareTo(b.start);
      return c != 0 ? c : a.end.compareTo(b.end);
    });
    final coalesced = <_Candidate>[kept.first];
    for (var i = 1; i < kept.length; i++) {
      final prev = coalesced.last;
      final cur = kept[i];
      if (cur.start <= prev.end) {
        final newEnd = math.max(prev.end, cur.end);
        final keepRests = (prev.start <= cur.start && prev.end >= cur.end)
            ? prev.rests
            : const <List<int>>[];
        coalesced[coalesced.length - 1] = _Candidate(
          start: prev.start,
          end: newEnd,
          rests: keepRests,
          surgeCount: math.max(
            math.max(prev.surgeCount, cur.surgeCount),
            _countSurgesInWindow(surges, prev.start, newEnd),
          ),
          modality: prev.modality == _Modality.sustained ||
                  cur.modality == _Modality.sustained
              ? _Modality.sustained
              : prev.modality,
        );
      } else {
        coalesced.add(cur);
      }
    }

    final results = <DetectedWorkout>[];
    for (final cand in coalesced) {
      final start = cand.start, end = cand.end;
      if (savedSpans.any((s) => _overlaps(start, end, s.startSec, s.endSec))) {
        continue;
      }

      var hrSum = 0;
      var hrCnt = 0;
      var peak = 0;
      for (var k = lowerBoundInt(ts, start); k < n && ts[k] <= end; k++) {
        hrSum += bpm[k];
        hrCnt++;
        if (bpm[k] > peak) peak = bpm[k];
      }
      if (hrCnt == 0) continue;
      final avg = (hrSum / hrCnt).round();
      final durMin = (end - start) ~/ 60;

      final meanMotion = _effortMeanMotion(motionSeries, cand);
      final stepStats = _stepStatsInWindow(stepByMin, start, end);
      final duty = _motionDutyCycle30s(motionSeries, start, end);
      final hrStd = _hrEpochStd30s(ts, bpm, start, end);

      final bout = WorkoutBout(
        startSec: start,
        endSec: end,
        avgBpm: avg.toDouble(),
        peakBpm: peak.toDouble(),
        durationS: (end - start).toDouble(),
        restingBpm: rhr,
        maxBpm: maxBpm,
        surgeCount: cand.surgeCount,
      );
      final feats = (meanMotion == null && stepStats == null)
          ? null
          : MotionFeatures(
              meanIntensity: meanMotion ?? double.nan,
              meanCadenceSpm: stepStats?.meanSpm,
              cadenceActiveFraction: stepStats?.activeFraction,
              motionDutyCycle: duty,
              hrStdBpm: hrStd,
            );
      final sport = classify(bout, feats);

      results.add(DetectedWorkout(
        startSec: start,
        endSec: end,
        avgBpm: avg,
        peakBpm: peak,
        durationMin: durMin,
        sport: sport,
      ));
    }
    return results;
  }

  // ── Modality 1: Sustained Cardio ──────────────────────────────────────────

  static List<_Candidate> _detectSustainedCardio({
    required List<int> ts,
    required List<int> bpm,
    required int rhr,
    required int maxBpm,
    required int floor,
    required int bridgeFloor,
    required List<MotionPoint>? motionSeries,
    required Map<int, int>? stepByMin,
    required List<SkinTempPoint>? tempSeries,
    required List<_Surge> surges,
    required List<SavedWorkoutSpan> savedSpans,
  }) {
    final n = ts.length;
    final spans = <List<int>>[];
    int? spanStart;
    var spanEnd = 0;
    int? dipStart;

    void closeSpan() {
      if (spanStart != null &&
          (spanEnd - spanStart!).toDouble() >= minSustainedMin * 60.0) {
        spans.add([spanStart!, spanEnd]);
      }
      spanStart = null;
      dipStart = null;
    }

    for (var k = 0; k < n; k++) {
      if (k > 0 && spanStart != null && ts[k] - ts[k - 1] > maxGapS) closeSpan();
      if (bpm[k] >= floor) {
        spanStart ??= ts[k];
        spanEnd = ts[k];
        dipStart = null;
      } else if (spanStart != null) {
        dipStart ??= ts[k];
        if (ts[k] - dipStart! > maxDipS) closeSpan();
      }
    }
    closeSpan();
    if (spans.isEmpty) return const [];

    final joined = <List<int>>[];
    var curStart = spans[0][0], curEnd = spans[0][1];
    for (var k = 1; k < spans.length; k++) {
      final next = spans[k];
      if (next[0] - curEnd < mergeGapS) {
        curEnd = math.max(curEnd, next[1]);
      } else {
        joined.add([curStart, curEnd]);
        curStart = next[0];
        curEnd = next[1];
      }
    }
    joined.add([curStart, curEnd]);

    final merged = <_Window>[];
    var cur = _Window(joined[0][0], joined[0][1]);
    for (var k = 1; k < joined.length; k++) {
      final next = joined[k];
      final gap = next[0] - cur.end;
      if (gap <= restBridgeMaxS &&
          next[1] - cur.start <= maxWorkoutMin * 60 &&
          !savedSpans.any(
              (s) => _overlaps(cur.start, next[1], s.startSec, s.endSec)) &&
          _restBridgeHolds(ts, bpm, cur.end, next[0], bridgeFloor)) {
        cur.rests.add([cur.end, next[0]]);
        cur.end = math.max(cur.end, next[1]);
      } else {
        merged.add(cur);
        cur = _Window(next[0], next[1]);
      }
    }
    merged.add(cur);

    final lowMotionHrrFloor =
        rhr + (lowMotionOnsetMinHrrFraction * (maxBpm - rhr)).round();
    final choreCeilingBpm = rhr + (0.52 * (maxBpm - rhr)).round();
    final chorePeakBar = rhr + (0.78 * (maxBpm - rhr)).round();

    final out = <_Candidate>[];
    for (final span in merged) {
      final start = span.start, end = span.end;
      final overCap = (end - start) > maxWorkoutMin * 60;
      if (savedSpans.any((s) => _overlaps(start, end, s.startSec, s.endSec))) {
        continue;
      }

      var effortSum = 0, effortCnt = 0, effortPeak = 0;
      for (var k = lowerBoundInt(ts, start); k < n && ts[k] <= end; k++) {
        if (!span.inRest(ts[k])) {
          effortSum += bpm[k];
          effortCnt++;
          if (bpm[k] > effortPeak) effortPeak = bpm[k];
        }
      }
      if (effortCnt == 0) continue;
      final winMean = effortSum / effortCnt;
      if (winMean < floor) continue;

      final stepStats = _stepStatsInWindow(stepByMin, start, end);
      final surgeCnt = _countSurgesInWindow(surges, start, end);

      double? meanMotion;
      var motionCnt = 0;
      if (motionSeries != null) {
        var sum = 0.0;
        var cnt = 0;
        for (final p in motionSeries) {
          if (p.ts < start) continue;
          if (p.ts > end) break;
          if (!span.inRest(p.ts)) {
            sum += p.intensity;
            cnt++;
          }
        }
        meanMotion = cnt == 0 ? null : sum / cnt;
        motionCnt = cnt;
        if (meanMotion != null && meanMotion < motionConfirmMean) {
          final preMean =
              _meanBpmInRange(ts, bpm, start - onsetLookbackS, start);
          final earlyMean = _meanBpmInRange(
              ts, bpm, start, math.min(end + 1, start + onsetWindowS));
          if (preMean == null ||
              earlyMean == null ||
              (earlyMean - preMean) < onsetRiseBpm) {
            continue;
          }
          // Reject marginal stationary stress / posture tachycardia sitting
          // just above 0.45 HRR when wrist motion failed confirmation.
          if (winMean < lowMotionHrrFloor) continue;
          // Reject hot showers: rapid calibrated skin-temp jump to >= 35 °C
          // with low wrist motion and near-zero step rate.
          if ((stepStats == null || stepStats.meanSpm < 15.0) &&
              _isThermalShower(tempSeries, start, end)) {
            continue;
          }
        }
      }

      final motionKeeps = meanMotion != null &&
          meanMotion.isFinite &&
          meanMotion >= motionConfirmMean &&
          motionCnt * 2 >= effortCnt;
      if (overCap && !motionKeeps) continue;

      // Reject low-cadence indoor household chores: marginal HR (< 0.52 HRR)
      // with non-stationary shuffling (15..69 spm) unless there is both a
      // structured set/rest surge cluster and vigorous anaerobic peak (>= 0.78 HRR).
      if (stepStats != null &&
          stepStats.meanSpm >= 15.0 &&
          stepStats.meanSpm < 70.0 &&
          winMean < choreCeilingBpm &&
          (surgeCnt < minClusterSurges || effortPeak < chorePeakBar)) {
        continue;
      }

      out.add(_Candidate(
        start: start,
        end: end,
        rests: span.rests,
        surgeCount: surgeCnt,
        modality: _Modality.sustained,
      ));
    }
    return out;
  }

  // ── Modality 2: Pulsatile Set/Rest Clusters (Strength / CrossFit / HIIT) ──

  static List<_Surge> _detectEffortSurges(
    List<int> ts,
    List<int> bpm,
    List<MotionPoint> motionSeries,
    int rhr,
    int maxBpm,
  ) {
    final surgeFloor =
        math.max(rhr + surgeMinMarginBpm, (rhr + surgeHrrFraction * (maxBpm - rhr)).round());
    final highHrFloor = (rhr + 0.60 * (maxBpm - rhr)).round();

    final raw = <List<int>>[];
    int? sStart;
    var sEnd = 0;
    var sPeak = 0;
    int? dipStart;

    void closeSurge() {
      if (sStart != null && (sEnd - sStart! + 1) >= minSurgeDurationS) {
        raw.add([sStart!, sEnd, sPeak]);
      }
      sStart = null;
      sPeak = 0;
      dipStart = null;
    }

    for (var k = 0; k < ts.length; k++) {
      if (k > 0 && sStart != null && ts[k] - ts[k - 1] > maxGapS) closeSurge();
      if (bpm[k] >= surgeFloor) {
        sStart ??= ts[k];
        sEnd = ts[k];
        if (bpm[k] > sPeak) sPeak = bpm[k];
        dipStart = null;
      } else if (sStart != null) {
        dipStart ??= ts[k];
        if (ts[k] - dipStart! > maxSurgeDipS) closeSurge();
      }
    }
    closeSurge();
    if (raw.isEmpty) return const [];

    final out = <_Surge>[];
    for (final r in raw) {
      final start = r[0], end = r[1], peak = r[2];
      var mSum = 0.0;
      var mCnt = 0;
      for (final p in motionSeries) {
        if (p.ts < start) continue;
        if (p.ts > end) break;
        if (!p.intensity.isFinite) {
          mCnt = 0;
          break;
        }
        mSum += p.intensity;
        mCnt++;
      }
      if (mCnt < 10) continue;
      final meanM = mSum / mCnt;
      if (meanM >= surgeMotionMinG || (peak >= highHrFloor && meanM >= 0.14)) {
        out.add(_Surge(start, end, peak));
      }
    }
    return out;
  }

  static List<_Candidate> _detectPulsatileClusters({
    required List<int> ts,
    required List<int> bpm,
    required int rhr,
    required int maxBpm,
    required int bridgeFloor,
    required List<MotionPoint> motionSeries,
    required List<_Surge> surges,
    required Map<int, int>? stepByMin,
    required List<SavedWorkoutSpan> savedSpans,
  }) {
    if (surges.length < minClusterSurges) return const [];
    final interSetFloor =
        (rhr + interSetRestHrrFraction * (maxBpm - rhr)).round();

    // Group adjacent surges across inter-set rests <= 5 min where HR remains in
    // active recovery.
    final blocks = <_ClusterBlock>[];
    var cur = _ClusterBlock(surges.first.start, surges.first.end, 1, surges.first.peakBpm);
    for (var i = 1; i < surges.length; i++) {
      final nxt = surges[i];
      final gap = nxt.start - cur.end;
      final canLink = gap <= maxInterSetRestS &&
          (nxt.end - cur.start) <= maxWorkoutMin * 60 &&
          !savedSpans.any(
              (s) => _overlaps(cur.start, nxt.end, s.startSec, s.endSec)) &&
          (gap <= 15 || _restBridgeHolds(ts, bpm, cur.end, nxt.start, interSetFloor));
      if (canLink) {
        cur.end = math.max(cur.end, nxt.end);
        cur.surges += 1;
        if (nxt.peakBpm > cur.peakBpm) cur.peakBpm = nxt.peakBpm;
      } else {
        blocks.add(cur);
        cur = _ClusterBlock(nxt.start, nxt.end, 1, nxt.peakBpm);
      }
    }
    blocks.add(cur);

    // Keep blocks with at least 2 surges before inter-block station bridging so
    // an isolated single spike cannot drag a workout boundary 19 min earlier.
    final multiBlocks = [for (final b in blocks) if (b.surges >= 2) b];
    if (multiBlocks.isEmpty) return const [];

    final bridged = <_ClusterBlock>[multiBlocks.first];
    for (var i = 1; i < multiBlocks.length; i++) {
      final prev = bridged.last;
      final nxt = multiBlocks[i];
      final gap = nxt.start - prev.end;
      if (gap <= clusterBridgeMaxS &&
          (nxt.end - prev.start) <= maxWorkoutMin * 60 &&
          !savedSpans.any(
              (s) => _overlaps(prev.start, nxt.end, s.startSec, s.endSec)) &&
          _restBridgeHolds(ts, bpm, prev.end, nxt.start, bridgeFloor)) {
        prev.end = math.max(prev.end, nxt.end);
        prev.surges += nxt.surges;
        if (nxt.peakBpm > prev.peakBpm) prev.peakBpm = nxt.peakBpm;
      } else {
        bridged.add(nxt);
      }
    }

    final highPeakBar = (rhr + 0.68 * (maxBpm - rhr)).round();
    final choreCeilingBpm = rhr + (0.52 * (maxBpm - rhr)).round();
    final chorePeakBar = rhr + (0.78 * (maxBpm - rhr)).round();
    final hrr = maxBpm - rhr;
    final out = <_Candidate>[];
    for (final b in bridged) {
      if (b.surges < minClusterSurges) continue;
      if ((b.end - b.start + 1) < minClusterDurationS) continue;
      if (savedSpans.any((s) => _overlaps(b.start, b.end, s.startSec, s.endSec))) {
        continue;
      }
      var hrSum = 0;
      var hrCnt = 0;
      var clusterPeak = b.peakBpm;
      for (var k = lowerBoundInt(ts, b.start); k < ts.length && ts[k] <= b.end; k++) {
        hrSum += bpm[k];
        hrCnt++;
        if (bpm[k] > clusterPeak) clusterPeak = bpm[k];
      }
      if (hrCnt == 0) continue;
      final clusterMeanBpm = hrSum / hrCnt;
      final clusterMeanHrr = hrr > 0 ? (clusterMeanBpm - rhr) / hrr : 0.0;
      final clusterPeakHrr = hrr > 0 ? (clusterPeak - rhr) / hrr : 0.0;

      final stepStats = _stepStatsInWindow(stepByMin, b.start, b.end);
      // Exclude continuous moderate walking/errands unless interval peaks hit
      // high anaerobic HR (HIIT / CrossFit running intervals).
      if (stepStats != null &&
          stepStats.meanSpm >= 75.0 &&
          clusterPeak < highPeakBar) {
        continue;
      }
      // Exclude low-cadence indoor household chores (shuffling 15..74 spm) at
      // sub-aerobic average and non-vigorous peak HR.
      if (stepStats != null &&
          stepStats.meanSpm >= 15.0 &&
          stepStats.meanSpm < 75.0 &&
          clusterMeanBpm < choreCeilingBpm &&
          clusterPeak < chorePeakBar) {
        continue;
      }
      // Even without step counts, reject continuous wrist motion (>50% active
      // 30 s epochs) whose average and peak HR remain below workout thresholds,
      // while preserving rest-punctuated lifting (low duty cycle).
      final duty = _motionDutyCycle30s(motionSeries, b.start, b.end);
      if (duty != null &&
          duty > 0.50 &&
          clusterMeanHrr < hrrFloorFraction &&
          clusterPeakHrr < 0.75) {
        continue;
      }
      out.add(_Candidate(
        start: b.start,
        end: b.end,
        rests: const [],
        surgeCount: b.surges,
        modality: _Modality.pulsatile,
      ));
    }
    return out;
  }

  // ── Modality 3: Cadence-Confirmed Brisk Walks ─────────────────────────────

  static List<_Candidate> _detectBriskWalks({
    required List<int> ts,
    required List<int> bpm,
    required int rhr,
    required int maxBpm,
    required List<MotionPoint>? motionSeries,
    required Map<int, int> stepByMin,
    required List<SavedWorkoutSpan> savedSpans,
  }) {
    final mins = stepByMin.keys.toList()..sort();
    if (mins.length < minWalkDurationMin) return const [];

    final walkHrFloor = rhr +
        math.max(walkMinMarginBpm, (walkMinHrrFraction * (maxBpm - rhr)).round());

    final runs = <(int, int)>[]; // (startMin, endMin) inclusive
    int? runStart;
    int? lastActiveMin;

    void closeRun() {
      if (runStart != null &&
          lastActiveMin != null &&
          (lastActiveMin! - runStart! + 1) >= minWalkDurationMin) {
        runs.add((runStart!, lastActiveMin!));
      }
      runStart = null;
      lastActiveMin = null;
    }

    for (final m in mins) {
      final s = stepByMin[m]!;
      if (s >= walkActiveMinuteSpm) {
        if (runStart == null) {
          runStart = m;
          lastActiveMin = m;
        } else if (m - lastActiveMin! <= maxWalkPauseMin + 1) {
          lastActiveMin = m;
        } else {
          closeRun();
          runStart = m;
          lastActiveMin = m;
        }
      } else if (runStart != null && m - lastActiveMin! > maxWalkPauseMin) {
        closeRun();
      }
    }
    closeRun();
    if (runs.isEmpty) return const [];

    final out = <_Candidate>[];
    for (final (m0, m1) in runs) {
      final spanMins = m1 - m0 + 1;
      if (spanMins > maxWorkoutMin) continue;
      var obs = 0;
      var active = 0;
      var stepSum = 0;
      for (var m = m0; m <= m1; m++) {
        final v = stepByMin[m];
        if (v == null) continue;
        obs++;
        stepSum += v;
        if (v >= walkActiveMinuteSpm) active++;
      }
      if (obs < minWalkDurationMin) continue; // >= 20 observed step minutes
      if (obs * 4 < spanMins * 3) continue; // >= 75% minute coverage
      if (active * 4 < obs * 3) continue; // >= 75% active gait minutes
      if (stepSum / obs < walkMeanMinSpm) continue;

      final winLo = m0 * 60;
      final winHi = (m1 + 1) * 60 - 1;
      final iLo = lowerBoundInt(ts, winLo);
      if (iLo >= ts.length || ts[iLo] > winHi) continue;
      var iHi = iLo;
      var hrSum = 0;
      var hrCnt = 0;
      for (var k = iLo; k < ts.length && ts[k] <= winHi; k++) {
        iHi = k;
        hrSum += bpm[k];
        hrCnt++;
      }
      if (hrCnt < spanMins * 10) continue;
      if (hrSum / hrCnt < walkHrFloor) continue;

      final start = ts[iLo];
      final end = ts[iHi];
      if ((end - start) < (minWalkDurationMin - 1) * 60) continue;
      if (savedSpans.any((s) => _overlaps(start, end, s.startSec, s.endSec))) {
        continue;
      }

      if (motionSeries != null) {
        var mSum = 0.0;
        var mCnt = 0;
        for (final p in motionSeries) {
          if (p.ts < start) continue;
          if (p.ts > end) break;
          if (p.intensity.isFinite) {
            mSum += p.intensity;
            mCnt++;
          }
        }
        if (mCnt >= 60 && (mSum / mCnt) < walkMotionMinG) continue;
      }

      out.add(_Candidate(
        start: start,
        end: end,
        rests: const [],
        surgeCount: 0,
        modality: _Modality.walk,
      ));
    }
    return out;
  }

  // ── Feature & Guard Helpers ───────────────────────────────────────────────

  static int _countSurgesInWindow(List<_Surge> surges, int start, int end) {
    var cnt = 0;
    for (final s in surges) {
      if (s.end >= start && s.start <= end) cnt++;
    }
    return cnt;
  }

  static double? _effortMeanMotion(
      List<MotionPoint>? motionSeries, _Candidate cand) {
    if (motionSeries == null) return null;
    var sum = 0.0;
    var cnt = 0;
    for (final p in motionSeries) {
      if (p.ts < cand.start) continue;
      if (p.ts > cand.end) break;
      if (!cand.inRest(p.ts)) {
        sum += p.intensity;
        cnt++;
      }
    }
    return cnt == 0 ? null : sum / cnt;
  }

  static _StepStats? _stepStatsInWindow(
      Map<int, int>? stepByMin, int startSec, int endSec) {
    if (stepByMin == null || stepByMin.isEmpty || endSec < startSec) return null;
    final m0 = startSec ~/ 60;
    final m1 = endSec ~/ 60;
    final total = m1 - m0 + 1;
    var obs = 0;
    var active = 0;
    var sum = 0;
    for (var m = m0; m <= m1; m++) {
      final v = stepByMin[m];
      if (v == null) continue;
      obs++;
      sum += v;
      if (v >= 80) active++;
    }
    if (obs == 0 || obs * 2 < total) return null;
    return _StepStats(sum / obs, active / obs);
  }

  static bool _isThermalShower(
      List<SkinTempPoint>? tempSeries, int startSec, int endSec) {
    if (tempSeries == null || tempSeries.length < 4) return false;
    final pre = <double>[];
    var peak = double.negativeInfinity;
    var inCnt = 0;
    final preLo = startSec - 300;
    final preHi = startSec + 30;
    final inHi = math.min(endSec, startSec + 900);
    for (final p in tempSeries) {
      if (p.ts < preLo) continue;
      if (p.ts > inHi) break;
      if (p.ts <= preHi) {
        pre.add(p.tempC);
      } else {
        inCnt++;
        if (p.tempC > peak) peak = p.tempC;
      }
    }
    if (pre.length < 2 || inCnt < 2 || !peak.isFinite) return false;
    pre.sort();
    final mid = pre.length ~/ 2;
    final preMedian =
        pre.length.isOdd ? pre[mid] : (pre[mid - 1] + pre[mid]) / 2.0;
    return peak >= 35.0 && (peak - preMedian) >= 1.2;
  }

  static double? _motionDutyCycle30s(
      List<MotionPoint>? motionSeries, int startSec, int endSec) {
    if (motionSeries == null || endSec <= startSec) return null;
    final buckets = <int, List<double>>{};
    for (final p in motionSeries) {
      if (p.ts < startSec) continue;
      if (p.ts > endSec) break;
      if (!p.intensity.isFinite) continue;
      (buckets[(p.ts - startSec) ~/ 30] ??= <double>[]).add(p.intensity);
    }
    if (buckets.length < 4) return null;
    var active = 0;
    for (final vals in buckets.values) {
      final mean = vals.reduce((a, b) => a + b) / vals.length;
      if (mean >= surgeMotionMinG) active++;
    }
    return active / buckets.length;
  }

  static double? _hrEpochStd30s(
      List<int> ts, List<int> bpm, int startSec, int endSec) {
    if (endSec <= startSec) return null;
    final buckets = <int, List<int>>{};
    for (var k = lowerBoundInt(ts, startSec);
        k < ts.length && ts[k] <= endSec;
        k++) {
      (buckets[(ts[k] - startSec) ~/ 30] ??= <int>[]).add(bpm[k]);
    }
    if (buckets.length < 4) return null;
    final means = <double>[
      for (final vals in buckets.values)
        vals.reduce((a, b) => a + b) / vals.length,
    ];
    final mu = means.reduce((a, b) => a + b) / means.length;
    var sq = 0.0;
    for (final m in means) {
      sq += (m - mu) * (m - mu);
    }
    return math.sqrt(sq / means.length);
  }

  /// Whether the pause between two bouts — from [gapStart] (last sample of
  /// the earlier span) to [gapEnd] (first sample of the later one) — may be
  /// bridged as a rest inside one workout.
  static bool _restBridgeHolds(
      List<int> ts, List<int> bpm, int gapStart, int gapEnd, int bridgeFloor) {
    var k = lowerBoundInt(ts, gapStart);
    var prev = gapStart;
    var sum = 0, cnt = 0;
    for (; k < ts.length && ts[k] <= gapEnd; k++) {
      if (ts[k] - prev > maxGapS) return false;
      prev = ts[k];
      if (ts[k] > gapStart && ts[k] < gapEnd) {
        sum += bpm[k];
        cnt++;
      }
    }
    if (gapEnd - prev > maxGapS) return false;
    return cnt > 0 && sum / cnt >= bridgeFloor;
  }

  /// Closed-interval overlap (touching endpoints count).
  static bool _overlaps(int aStart, int aEnd, int bStart, int bEnd) =>
      aStart <= bEnd && bStart <= aEnd;

  /// Mean bpm for samples with `lo <= ts < hi`. Null when nothing falls in
  /// range (can't evaluate — caller must abstain, not substitute a default).
  static double? _meanBpmInRange(
      List<int> ts, List<int> bpm, int lo, int hi) {
    var sum = 0, cnt = 0;
    for (var k = lowerBoundInt(ts, lo); k < ts.length && ts[k] < hi; k++) {
      sum += bpm[k];
      cnt++;
    }
    return cnt == 0 ? null : sum / cnt;
  }
}

/// Wrap a list of [DetectedWorkout] in the honesty envelope. An empty list is a
/// valid, honest "no suggested workouts" answer; a null value means the gate
/// could not be placed because [maxBpm] was absent (`need_input:hr_max`).
Metric<List<DetectedWorkout>> autoDetectWorkouts({
  required List<int> hrTs,
  required List<int> hrBpm,
  int? restingBpm,
  int? maxBpm,
  List<MotionPoint>? motion,
  List<MinuteStepPoint>? stepMinutes,
  List<SkinTempPoint>? skinTempC,
  List<SavedWorkoutSpan> savedSpans = const [],
  SportClassifier classify = defaultSportClassifier,
}) {
  if (maxBpm == null) {
    return const Metric<List<DetectedWorkout>>.absent(
      tier: Tier.estimate,
      inputs_used: [],
      note: 'need_input:hr_max',
    );
  }
  if (restingBpm == null) {
    return const Metric<List<DetectedWorkout>>.absent(
      tier: Tier.estimate,
      inputs_used: [],
      note: 'need_input:resting_hr',
    );
  }
  final list = AutoWorkoutDetector.detect(
    hrTs: hrTs,
    hrBpm: hrBpm,
    restingBpm: restingBpm,
    maxBpm: maxBpm,
    motion: motion,
    stepMinutes: stepMinutes,
    skinTempC: skinTempC,
    savedSpans: savedSpans,
    classify: classify,
  );
  final inputs = <String>[
    'hr_1hz',
    'resting_hr',
    'motion_1hz',
    if (stepMinutes != null && stepMinutes.isNotEmpty) 'steps_1min',
    if (skinTempC != null && skinTempC.isNotEmpty) 'skin_temp_1hz',
  ];
  return Metric<List<DetectedWorkout>>(
    value: list,
    confidence: list.isEmpty ? 0.0 : 0.6,
    tier: Tier.estimate,
    inputs_used: inputs,
    note: 'opt-in workout suggestion (HR ≥ max(RHR+'
        '${AutoWorkoutDetector.elevatedMarginBPM}, RHR+'
        '${AutoWorkoutDetector.hrrFloorFraction}·HRR) sustained ≥12 min, '
        'pulsatile set/rest cluster ≥20 min, or brisk walk ≥20 min); '
        'wrist-HR ESTIMATE, not medical advice',
  );
}

class _Window {
  final int start;
  int end;
  final List<List<int>> rests = [];
  _Window(this.start, this.end);

  bool inRest(int t) => rests.any((r) => t > r[0] && t < r[1]);
}

enum _Modality { sustained, pulsatile, walk }

class _Candidate {
  final int start;
  final int end;
  final List<List<int>> rests;
  final int surgeCount;
  final _Modality modality;
  const _Candidate({
    required this.start,
    required this.end,
    required this.rests,
    required this.surgeCount,
    required this.modality,
  });

  bool inRest(int t) => rests.any((r) => t > r[0] && t < r[1]);
}

class _Surge {
  final int start;
  final int end;
  final int peakBpm;
  const _Surge(this.start, this.end, this.peakBpm);
}

class _ClusterBlock {
  final int start;
  int end;
  int surges;
  int peakBpm;
  _ClusterBlock(this.start, this.end, this.surges, this.peakBpm);
}

class _StepStats {
  final double meanSpm;
  final double activeFraction;
  const _StepStats(this.meanSpm, this.activeFraction);
}
