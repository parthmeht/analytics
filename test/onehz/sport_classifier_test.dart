import 'package:openstrap_analytics/src/onehz/workout/sport.dart';
import 'package:test/test.dart';

WorkoutBout _bout({
  double avgBpm = 140,
  double peakBpm = 165,
  double durationS = 2400,
  int? restingBpm = 55,
  int? maxBpm = 190,
  int surgeCount = 0,
}) =>
    WorkoutBout(
      startSec: 1000,
      endSec: 1000 + durationS.round(),
      avgBpm: avgBpm,
      peakBpm: peakBpm,
      durationS: durationS,
      restingBpm: restingBpm,
      maxBpm: maxBpm,
      surgeCount: surgeCount,
    );

void main() {
  group('WorkoutBout %HRR helpers', () {
    test('computes meanHrr and peakHrr when restingBpm < maxBpm', () {
      final b = _bout(avgBpm: 122.5, peakBpm: 190, restingBpm: 55, maxBpm: 190);
      expect(b.meanHrr, closeTo(0.50, 1e-6));
      expect(b.peakHrr, closeTo(1.00, 1e-6));
    });

    test('returns null when anchors are missing or inverted', () {
      expect(_bout(restingBpm: null).meanHrr, isNull);
      expect(_bout(maxBpm: null).peakHrr, isNull);
      expect(_bout(restingBpm: 100, maxBpm: 100).meanHrr, isNull);
    });
  });

  group('physiologicalSportClassifier', () {
    test('classifies sustained high step cadence (>=135 spm) + aerobic HR as running', () {
      final label = physiologicalSportClassifier(
        _bout(avgBpm: 158, peakBpm: 176),
        const MotionFeatures(
          meanIntensity: 0.44,
          meanCadenceSpm: 162,
          cadenceActiveFraction: 0.90,
          motionDutyCycle: 0.92,
          hrStdBpm: 5.5,
        ),
      );
      expect(label, 'running');
    });

    test('classifies steady walking cadence (85..134 spm) as walking', () {
      final label = physiologicalSportClassifier(
        _bout(avgBpm: 102, peakBpm: 115),
        const MotionFeatures(
          meanIntensity: 0.21,
          meanCadenceSpm: 108,
          cadenceActiveFraction: 0.85,
          motionDutyCycle: 0.80,
          hrStdBpm: 4.0,
        ),
      );
      expect(label, 'walking');
    });

    test('classifies low wrist motion + near-zero step rate + sustained aerobic HR as cycling', () {
      final label = physiologicalSportClassifier(
        _bout(avgBpm: 142, peakBpm: 160, surgeCount: 1),
        const MotionFeatures(
          meanIntensity: 0.06,
          meanCadenceSpm: 4,
          cadenceActiveFraction: 0.0,
          motionDutyCycle: 0.05,
          hrStdBpm: 6.0,
        ),
      );
      expect(label, 'cycling');
    });

    test('classifies high-peak pulsatile intervals as hiit', () {
      final label = physiologicalSportClassifier(
        _bout(avgBpm: 140, peakBpm: 176, surgeCount: 6),
        const MotionFeatures(
          meanIntensity: 0.30,
          meanCadenceSpm: 45,
          cadenceActiveFraction: 0.20,
          motionDutyCycle: 0.52,
          hrStdBpm: 16.5,
        ),
      );
      expect(label, 'hiit');
    });

    test('classifies moderate-mean pulsatile set/rest clusters with low step cadence as weight_training', () {
      final label = physiologicalSportClassifier(
        _bout(avgBpm: 112, peakBpm: 142, surgeCount: 8),
        const MotionFeatures(
          meanIntensity: 0.22,
          meanCadenceSpm: 22,
          cadenceActiveFraction: 0.05,
          motionDutyCycle: 0.35,
          hrStdBpm: 11.0,
        ),
      );
      expect(label, 'weight_training');
    });

    test('falls back to general_workout for non-pulsatile high-motion bouts without step counter', () {
      final label = physiologicalSportClassifier(
        _bout(avgBpm: 145, peakBpm: 168, surgeCount: 1),
        const MotionFeatures(
          meanIntensity: 0.34,
          meanCadenceSpm: null,
          motionDutyCycle: 0.85,
          hrStdBpm: 7.0,
        ),
      );
      expect(label, 'general_workout');
    });

    test('abstains to detected when HR-only (null features and no surge cluster) or NaN intensity', () {
      expect(physiologicalSportClassifier(_bout(surgeCount: 0), null), 'detected');
      expect(
        physiologicalSportClassifier(
          _bout(surgeCount: 0),
          const MotionFeatures(meanIntensity: double.nan),
        ),
        'detected',
      );
    });

    test('abstains to detected (not cycling) when motion is NaN even with near-zero cadence and aerobic HR', () {
      final label = physiologicalSportClassifier(
        _bout(avgBpm: 142, peakBpm: 160, surgeCount: 0),
        const MotionFeatures(
          meanIntensity: double.nan,
          meanCadenceSpm: 4,
          cadenceActiveFraction: 0.0,
        ),
      );
      expect(label, 'detected');
    });

    test('still classifies running from sustained step cadence when motion is NaN', () {
      final label = physiologicalSportClassifier(
        _bout(avgBpm: 158, peakBpm: 176),
        const MotionFeatures(
          meanIntensity: double.nan,
          meanCadenceSpm: 162,
          cadenceActiveFraction: 0.90,
        ),
      );
      expect(label, 'running');
    });

    test('classifies indoor cycling with brief standing climbs and handlebar vibration ticks as cycling', () {
      // Dec 26 real WHOOP replay: avg 145.9, peak 177, rhr 54, max 186 (mHrr 0.696, pHrr 0.932).
      final label = physiologicalSportClassifier(
        _bout(
          avgBpm: 145.9,
          peakBpm: 177,
          durationS: 3000,
          restingBpm: 54,
          maxBpm: 186,
          surgeCount: 5,
        ),
        const MotionFeatures(
          meanIntensity: 0.147,
          meanCadenceSpm: 33.2,
          cadenceActiveFraction: 0.10,
          motionDutyCycle: 0.277,
          hrStdBpm: 16.2,
        ),
      );
      expect(label, 'cycling');
    });

    test('does not misclassify active-cadence or sub-aerobic bouts as handlebar cycling', () {
      // Active step fraction >= 0.25 -> not cycling.
      expect(
        physiologicalSportClassifier(
          _bout(avgBpm: 145.9, peakBpm: 177, restingBpm: 54, maxBpm: 186, surgeCount: 5),
          const MotionFeatures(
            meanIntensity: 0.15,
            meanCadenceSpm: 35,
            cadenceActiveFraction: 0.30,
            motionDutyCycle: 0.30,
            hrStdBpm: 16.0,
          ),
        ),
        isNot('cycling'),
      );
      // mHrr < 0.50 -> not handlebar cycling (meanIntensity >= 0.14).
      expect(
        physiologicalSportClassifier(
          _bout(avgBpm: 118, peakBpm: 150, restingBpm: 54, maxBpm: 186, surgeCount: 4),
          const MotionFeatures(
            meanIntensity: 0.16,
            meanCadenceSpm: 20,
            cadenceActiveFraction: 0.05,
            motionDutyCycle: 0.30,
            hrStdBpm: 12.0,
          ),
        ),
        isNot('cycling'),
      );
    });

    test('classifies high-HR-oscillation high-duty non-gait intervals as hiit even with <4 surges', () {
      // Dec 23 real WHOOP replay: avg 135.0, peak 172, rhr 55, max 186 (mHrr 0.611, pHrr 0.893).
      final label = physiologicalSportClassifier(
        _bout(
          avgBpm: 135.0,
          peakBpm: 172,
          durationS: 2400,
          restingBpm: 55,
          maxBpm: 186,
          surgeCount: 2,
        ),
        const MotionFeatures(
          meanIntensity: 0.374,
          meanCadenceSpm: 48.6,
          cadenceActiveFraction: 0.0,
          motionDutyCycle: 0.951,
          hrStdBpm: 16.4,
        ),
      );
      expect(label, 'hiit');
    });

    test('keeps steady-HR or higher-cadence high-duty bouts as general_workout', () {
      // Low hrStd (8.0) with <4 surges -> general_workout.
      expect(
        physiologicalSportClassifier(
          _bout(
            avgBpm: 135.0,
            peakBpm: 172,
            restingBpm: 55,
            maxBpm: 186,
            surgeCount: 1,
          ),
          const MotionFeatures(
            meanIntensity: 0.374,
            meanCadenceSpm: 48.6,
            cadenceActiveFraction: 0.0,
            motionDutyCycle: 0.951,
            hrStdBpm: 8.0,
          ),
        ),
        'general_workout',
      );
      // High hrStd (16.4) but cad >= 80 spm with duty > 0.80 and <4 surges -> general_workout.
      expect(
        physiologicalSportClassifier(
          _bout(
            avgBpm: 135.0,
            peakBpm: 172,
            restingBpm: 55,
            maxBpm: 186,
            surgeCount: 2,
          ),
          const MotionFeatures(
            meanIntensity: 0.374,
            meanCadenceSpm: 82.0,
            cadenceActiveFraction: 0.40,
            motionDutyCycle: 0.951,
            hrStdBpm: 16.4,
          ),
        ),
        'general_workout',
      );
    });
  });
}

