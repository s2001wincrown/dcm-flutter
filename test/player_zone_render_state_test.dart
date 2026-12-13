import 'dart:async';
import 'dart:io';

import 'package:dcm/backend/constants.dart';
import 'package:dcm/backend/models/zone_data.dart';
import 'package:dcm/backend/services/player_zone_impl.dart';
import 'package:dcm/backend/utils/log_utils.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';

void main() {
  test('video zones remain retryable until a video controller is ready',
      () async {
    final logDirectory =
        await Directory.systemTemp.createTemp('dcm_player_zone_render_');
    initFileLogger(logDirectory.path);

    try {
      for (final contentType in [cVIDEOTYPE, cSTREAMINGTYPE]) {
        final zone = PlayerZoneImpl()
          ..setZoneData(ZoneData()..nZoneType = contentType);

        final widget = zone.renderZone();

        expect(widget, isA<Container>());
        expect(zone.isPlaying(), isFalse);
        expect(zone.isRendering(), isFalse);
      }
    } finally {
      try {
        await logDirectory.delete(recursive: true);
      } catch (_) {}
    }
  });

  test('stop does not seek after player release during pause', () async {
    final platform = _FakePlatformPlayer();
    final player = Player(platformPlayer: platform);
    final content = PreloadedContent(
      type: cVIDEOTYPE,
      filePath: 'test.mp4',
      player: player,
    );

    final stopFuture = content.stop();
    expect(platform.pauseCalled, isTrue);

    await content.release();
    platform.pauseCompleter.complete();
    await stopFuture;

    expect(platform.seekCount, 0);
    expect(PlayerZoneImpl.isPlayerUsable(player), isFalse);
  });
}

class _FakePlatformPlayer extends PlatformPlayer {
  _FakePlatformPlayer() : super(configuration: const PlayerConfiguration());

  final pauseCompleter = Completer<void>();
  bool pauseCalled = false;
  bool disposed = false;
  int seekCount = 0;

  @override
  Future<void> pause() {
    pauseCalled = true;
    return pauseCompleter.future;
  }

  @override
  Future<void> seek(Duration duration, {bool synchronized = true}) async {
    seekCount++;
    if (disposed) throw AssertionError('[Player] has been disposed');
  }

  @override
  Future<void> dispose() async {
    disposed = true;
    await super.dispose();
  }
}
