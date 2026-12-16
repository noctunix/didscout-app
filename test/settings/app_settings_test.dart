import 'package:didscout_app/settings/app_settings.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('AppSettings.defaultValues', () {
    const defaults = AppSettings.defaultValues();

    test('matches the documented defaults', () {
      expect(defaults.readTimeoutMs, 6000);
      expect(defaults.reconnectBackoffMinS, 2);
      expect(defaults.reconnectBackoffMaxS, 60);
      expect(defaults.neverGiveUpReconnecting, isTrue);
      expect(defaults.reconnectAttempts, 20);
      expect(defaults.stopAfterNoVehicleDataMinutes, 30);
      expect(defaults.maxReadsPerSecond, 8);
      expect(defaults.surveyIntervalMinutes, 3);
      expect(defaults.chargeReminderIntervalMinutes, 5);
      expect(defaults.autoStartOnPower, isFalse);
      expect(defaults.recordOnlyWhilePoweredOn, isFalse);
      expect(defaults.scoutWhileRecording, isTrue);
      expect(defaults.scoutWhileDriving, isTrue);
      expect(defaults.recordingMode, RecordingMode.scoutOnly);
      expect(defaults.keepSamplingFoundDids, isTrue);
      expect(defaults.speedPollIntervalS, 20);
      expect(defaults.discoveryBatchSize, 16);
      expect(defaults.adapterResponseTimeoutMs, isNull);
      expect(defaults.groupBmsReads, isFalse);
    });

    test('derived values convert to the units ObdLimitsMessage expects', () {
      expect(defaults.maxReconnectAttemptsPerGap, 100000);
      expect(defaults.reconnectBackoffMinMs, 2000);
      expect(defaults.reconnectBackoffMaxMs, 60000);
      expect(defaults.idleVehicleStopAfterMs, 1800000);
      expect(defaults.surveyIntervalMs, 180000);
      expect(defaults.chargeReminderInterval, const Duration(minutes: 5));
      expect(defaults.speedPollIntervalMs, 20000);
      expect(
        defaults.speedFreshnessWindow,
        const Duration(milliseconds: 50000),
      );
      expect(defaults.adapterResponseTimeoutCommand, isNull);
    });

    test('maxReconnectAttemptsPerGap falls back to reconnectAttempts once '
        'never-give-up is off', () {
      final settings = defaults.copyWith(
        neverGiveUpReconnecting: false,
        reconnectAttempts: 7,
      );
      expect(settings.maxReconnectAttemptsPerGap, 7);
    });
  });

  test('copyWith only changes the given fields', () {
    const defaults = AppSettings.defaultValues();
    final changed = defaults.copyWith(
      readTimeoutMs: 3000,
      autoStartOnPower: true,
    );

    expect(changed.readTimeoutMs, 3000);
    expect(changed.autoStartOnPower, isTrue);
    expect(changed.reconnectBackoffMinS, defaults.reconnectBackoffMinS);
    expect(changed.surveyIntervalMinutes, defaults.surveyIntervalMinutes);
  });

  test('toJson/fromJson round trip preserves every field', () {
    const settings = AppSettings(
      readTimeoutMs: 8500,
      reconnectBackoffMinS: 4,
      reconnectBackoffMaxS: 90,
      neverGiveUpReconnecting: false,
      reconnectAttempts: 42,
      stopAfterNoVehicleDataMinutes: 15,
      maxReadsPerSecond: 8,
      surveyIntervalMinutes: 7,
      chargeReminderIntervalMinutes: 10,
      autoStartOnPower: true,
      recordOnlyWhilePoweredOn: true,
      scoutWhileRecording: false,
      scoutWhileDriving: false,
      recordingMode: RecordingMode.scoutAndRecordKnown,
      keepSamplingFoundDids: false,
      speedPollIntervalS: 20,
      discoveryBatchSize: 40,
      adapterResponseTimeoutMs: 150,
      groupBmsReads: true,
    );

    final roundTripped = AppSettings.fromJson(settings.toJson());

    expect(roundTripped, settings);
  });

  test(
    'toJson/fromJson round trip preserves a null adapterResponseTimeoutMs',
    () {
      const settings = AppSettings.defaultValues();

      final roundTripped = AppSettings.fromJson(settings.toJson());

      expect(roundTripped.adapterResponseTimeoutMs, isNull);
    },
  );

  test('fromJson falls back to defaults for missing keys', () {
    final settings = AppSettings.fromJson(const {'readTimeoutMs': 7777});

    expect(settings.readTimeoutMs, 7777);
    expect(
      settings.reconnectBackoffMinS,
      const AppSettings.defaultValues().reconnectBackoffMinS,
    );
    expect(settings.autoStartOnPower, isFalse);
    expect(settings.scoutWhileRecording, isTrue);
    expect(settings.scoutWhileDriving, isTrue);
    expect(settings.recordingMode, RecordingMode.scoutOnly);
    expect(settings.keepSamplingFoundDids, isTrue);
    expect(settings.groupBmsReads, isFalse);
  });

  test('fromJson raises a persisted read timeout below the minimum', () {
    final settings = AppSettings.fromJson(const {'readTimeoutMs': 2000});

    expect(settings.readTimeoutMs, minReadTimeoutMs);
  });

  test(
    'fromJson falls back to defaults for an unknown recordingMode value',
    () {
      final settings = AppSettings.fromJson(const {
        'recordingMode': 'somethingFuture',
      });

      expect(settings.recordingMode, RecordingMode.scoutOnly);
    },
  );

  test('fromJson falls back to defaults for missing scout-speed keys', () {
    final settings = AppSettings.fromJson(const {'readTimeoutMs': 3333});
    const defaults = AppSettings.defaultValues();

    expect(settings.speedPollIntervalS, defaults.speedPollIntervalS);
    expect(settings.discoveryBatchSize, defaults.discoveryBatchSize);
    expect(settings.adapterResponseTimeoutMs, isNull);
  });

  group('copyWith adapterResponseTimeoutMs', () {
    test('omitting it keeps the current value', () {
      const settings = AppSettings.defaultValues();
      final withTimeout = settings.copyWith(adapterResponseTimeoutMs: 100);

      final unrelatedChange = withTimeout.copyWith(readTimeoutMs: 5000);

      expect(unrelatedChange.adapterResponseTimeoutMs, 100);
    });

    test('passing null clears it back to the adapter default', () {
      const settings = AppSettings.defaultValues();
      final withTimeout = settings.copyWith(adapterResponseTimeoutMs: 100);

      final cleared = withTimeout.copyWith(adapterResponseTimeoutMs: null);

      expect(cleared.adapterResponseTimeoutMs, isNull);
    });
  });

  group('adapterResponseTimeoutCommand', () {
    const settings = AppSettings.defaultValues();

    test('null when unset', () {
      expect(settings.adapterResponseTimeoutCommand, isNull);
    });

    test('formats as ATST plus two hex digits in 4 ms units', () {
      expect(
        settings
            .copyWith(adapterResponseTimeoutMs: 100)
            .adapterResponseTimeoutCommand,
        'ATST19',
      );
      expect(
        settings
            .copyWith(adapterResponseTimeoutMs: 200)
            .adapterResponseTimeoutCommand,
        'ATST32',
      );
      expect(
        settings
            .copyWith(adapterResponseTimeoutMs: 50)
            .adapterResponseTimeoutCommand,
        'ATST0D',
      );
      expect(
        settings
            .copyWith(adapterResponseTimeoutMs: 150)
            .adapterResponseTimeoutCommand,
        'ATST26',
      );
    });
  });

  group('speedFreshnessWindow', () {
    test('scales to 2.5x the configured poll interval', () {
      const settings = AppSettings.defaultValues();
      expect(
        settings.copyWith(speedPollIntervalS: 2).speedFreshnessWindow,
        const Duration(milliseconds: 5000),
      );
      expect(
        settings.copyWith(speedPollIntervalS: 60).speedFreshnessWindow,
        const Duration(milliseconds: 150000),
      );
    });
  });

  test('unlimitedMaxReadsPerSecond is accepted as an ordinary value', () {
    const settings = AppSettings.defaultValues();
    final unlimited = settings.copyWith(
      maxReadsPerSecond: unlimitedMaxReadsPerSecond,
    );

    expect(unlimited.maxReadsPerSecond, 1000);
  });
}
