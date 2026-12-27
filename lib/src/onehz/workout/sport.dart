// sport.dart — the HYBRID sport-classifier seam.
//
// The workout detector labels every bout "detected" without sport typing.
// OpenStrap additionally has a motion-based HAR typer (Mannini 2013 +
// db10 wavelets), but that is currently TS-only and needs high-rate (~100 Hz)
// accel features that the 1 Hz bundle does not carry. This seam leaves a clean,
// typed drop-in point for the classifier the moment high-rate features are
// available.
//
// Contract: every detected bout is run through a [SportClassifier]; the default
// ([defaultSportClassifier]) returns "detected" (no sport typing). Supply
// your own to type the bout (e.g. "run" / "cycle" / "strength").

/// The default sport label emitted for every detected bout (no sport typing).
const String defaultSportLabel = 'detected';

/// A detected workout bout, the unit a classifier types. HR-derived fields are
/// always available; motion features may be null on a 1 Hz-only bundle.
class WorkoutBout {
  final int startSec;
  final int endSec;
  final double avgBpm;
  final double peakBpm;
  final double durationS;
  final int? restingBpm;
  final int? maxBpm;
  final int surgeCount;
  const WorkoutBout({
    required this.startSec,
    required this.endSec,
    required this.avgBpm,
    required this.peakBpm,
    required this.durationS,
    this.restingBpm,
    this.maxBpm,
    this.surgeCount = 0,
  });

  /// Mean heart-rate reserve fraction (Karvonen et al. 1957), or null when
  /// anchors are absent or degenerate.
  double? get meanHrr {
    final r = restingBpm, m = maxBpm;
    if (r == null || m == null || m <= r || !avgBpm.isFinite) return null;
    return (avgBpm - r) / (m - r);
  }

  /// Peak heart-rate reserve fraction, or null when anchors are absent.
  double? get peakHrr {
    final r = restingBpm, m = maxBpm;
    if (r == null || m == null || m <= r || !peakBpm.isFinite) return null;
    return (peakBpm - r) / (m - r);
  }
}

/// Lightweight motion-feature struct a sport classifier reads.
///
/// On the 1 Hz substrate only an AMPLITUDE index is recoverable from accel
/// alone (Nyquist 0.5 Hz < 1.4–2.5 Hz gait), so [meanIntensity] (mean L2
/// gravity-delta/s over the bout) is the base 1 Hz feature. Straps carrying an
/// on-chip hardware step counter (WHOOP 5.0 / MG) populate [meanCadenceSpm] and
/// [cadenceActiveFraction] from credited minute counter deltas (never imputed on
/// hardware without a counter). [cadenceHz] / [enmo] remain reserved for
/// high-rate (~100 Hz) foreground feeds — left null otherwise rather than
/// fabricated.
class MotionFeatures {
  /// Mean per-second L2 gravity-delta over the bout (1 Hz amplitude index).
  final double meanIntensity;

  /// Dominant gait cadence (Hz), only from a high-rate feed; else null.
  final double? cadenceHz;

  /// Euclidean-norm-minus-one mean over the bout, only from high-rate; else null.
  final double? enmo;

  /// Mean credited step cadence (steps/min) over observed minutes of the bout,
  /// only when the strap carries a hardware step counter; else null.
  final double? meanCadenceSpm;

  /// Fraction (0..1) of observed counter minutes in the bout at walking/running
  /// cadence (>= 80 spm); null without a hardware step counter.
  final double? cadenceActiveFraction;

  /// Fraction (0..1) of 30 s epochs in the bout whose mean wrist intensity is
  /// >= 0.18 g/s (active limb work vs inter-set recovery).
  final double? motionDutyCycle;

  /// Standard deviation (bpm) of 30 s epoch mean heart rates across the bout,
  /// capturing bimodal interval / set-rest oscillation.
  final double? hrStdBpm;

  const MotionFeatures({
    required this.meanIntensity,
    this.cadenceHz,
    this.enmo,
    this.meanCadenceSpm,
    this.cadenceActiveFraction,
    this.motionDutyCycle,
    this.hrStdBpm,
  });
}

/// Types a bout to a sport label. [feats] is null on a 1 Hz-only bundle.
typedef SportClassifier = String Function(
    WorkoutBout bout, MotionFeatures? feats);

/// Default seam: every bout is "detected", no sport typing.
String defaultSportClassifier(WorkoutBout bout, MotionFeatures? feats) =>
    defaultSportLabel;

/// Coarse 5-bucket physiological sport classifier (`ESTIMATE` tier) mapping
/// multi-modal 1 Hz summaries to OpenStrap catalogue `typeKey`s:
///   * `'running'` / `'walking'` — ambulatory gait cadence bands (Tudor-Locke
///     et al. 2018, Br J Sports Med 52:776-788: ~100 spm moderate walking,
///     >= 135 spm walk-to-run transition) when hardware step cadence is measured.
///   * `'cycling'` — sustained aerobic %HRR (Karvonen 1957) with stationary
///     handlebar wrist posture (< 0.14 g/s, or low 30 s duty cycle < 0.45 with
///     mean < 0.20 g/s and non-ambulatory step ticks) and low step rate.
///   * `'hiit'` / `'weight_training'` — pulsatile work/rest surge clusters
///     separated by peak/mean %HRR intensity and HR oscillation (`ESTIMATE`
///     engineering cut-points).
///   * `'general_workout'` / `'detected'` — honest fallbacks when features are
///     ambiguous or absent (never guesses gait without a step counter).
String physiologicalSportClassifier(WorkoutBout bout, MotionFeatures? feats) {
  final hasMotion = feats != null && feats.meanIntensity.isFinite;
  final cad = (feats?.meanCadenceSpm != null && feats!.meanCadenceSpm!.isFinite)
      ? feats.meanCadenceSpm
      : null;
  final cadActive = (feats?.cadenceActiveFraction != null &&
          feats!.cadenceActiveFraction!.isFinite)
      ? feats.cadenceActiveFraction!
      : 0.0;
  final duty =
      (feats?.motionDutyCycle != null && feats!.motionDutyCycle!.isFinite)
          ? feats.motionDutyCycle
          : null;
  final hrStd = (feats?.hrStdBpm != null && feats!.hrStdBpm!.isFinite)
      ? feats.hrStdBpm!
      : 0.0;
  final mHrr = bout.meanHrr;
  final pHrr = bout.peakHrr;

  // 1. Running: continuous high gait cadence (>= 135 spm) + aerobic effort.
  if (cad != null &&
      cad >= 135.0 &&
      cadActive >= 0.60 &&
      (mHrr == null || mHrr >= 0.45)) {
    return 'running';
  }

  // 2. Walking: sustained ambulatory cadence (85..134 spm).
  if (cad != null && cad >= 85.0 && cad < 135.0 && cadActive >= 0.60) {
    return 'walking';
  }

  // 3. Cycling: sustained aerobic HR + steady wrist on handlebars + low steps.
  // Allow indoor cycling with brief standing climbs / bottle grabs (mean < 0.20,
  // duty < 0.45) and handlebar vibration ticks (cad < 45, cadActive < 0.25)
  // even when climb intervals register effort surges.
  final isSteadyCycling = hasMotion &&
      feats.meanIntensity < 0.14 &&
      (cad == null || cad < 25.0) &&
      (mHrr ?? 0.0) >= 0.45 &&
      bout.surgeCount < 4;
  final isHandlebarCycling = hasMotion &&
      duty != null &&
      duty < 0.45 &&
      feats.meanIntensity < 0.20 &&
      (cad == null || (cad < 45.0 && cadActive < 0.25)) &&
      (mHrr ?? 0.0) >= 0.50;
  if (isSteadyCycling || isHandlebarCycling) {
    return 'cycling';
  }

  // 4. HIIT: pulsatile / high-oscillation intervals reaching high peak %HRR.
  // High 30 s HR oscillation (hrStd >= 15 bpm) at non-gait cadence (< 80 spm)
  // also captures intense interval sessions whose recovery stays above
  // 0.45 HRR (merging sets into < 4 surges) even at high wrist duty cycle.
  final isPulsatile = bout.surgeCount >= 4 ||
      (hrStd >= 12.0 && (duty ?? 1.0) <= 0.80) ||
      (hrStd >= 15.0 && (cad == null || cad < 80.0));
  if (isPulsatile &&
      (pHrr ?? 0.0) >= 0.72 &&
      (mHrr ?? 0.0) >= 0.48 &&
      (cad == null || cad < 120.0)) {
    return 'hiit';
  }

  // 5. Weight training: repeated set/rest surges with low continuous gait and
  // moderate average HR across inter-set recovery periods.
  if (bout.surgeCount >= 4 &&
      (cad == null || cad < 70.0) &&
      (mHrr == null || mHrr < 0.58)) {
    return 'weight_training';
  }

  // 6. Honest fallback: confirmed high-motion aerobic session whose exact sport
  // cannot be isolated from 1 Hz wrist amplitude alone (e.g. court sport, or a
  // strap with no hardware pedometer).
  if (hasMotion && feats.meanIntensity >= 0.15 && (mHrr ?? 0.0) >= 0.45) {
    return 'general_workout';
  }

  return defaultSportLabel;
}

