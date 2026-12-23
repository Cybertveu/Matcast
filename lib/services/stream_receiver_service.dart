import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import '../models/stream_stats.dart';

class StreamReceiverService {
  late final Player player;
  late final VideoController controller;
  bool _isInitialized = false;
  bool _observingFps = false;

  bool get isInitialized => _isInitialized;

  StreamStats _currentStats = StreamStats.empty();
  Timer? _monitorTimer;

  final Function(StreamStats) onStatsUpdated;
  final Function(bool isPlaying) onPlaybackStateChanged;

  StreamReceiverService({
    required this.onStatsUpdated,
    required this.onPlaybackStateChanged,
  }) {
    MediaKit.ensureInitialized();
    player = Player(
      configuration: const PlayerConfiguration(
        bufferSize: 16 * 1024 * 1024, // 16MB low latency
        logLevel: MPVLogLevel.warn,
      ),
    );
    controller = VideoController(
      player,
      configuration: const VideoControllerConfiguration(
        enableHardwareAcceleration: true,
      ),
    );

    _initListeners();
  }

  void _initListeners() {
    player.stream.playing.listen((isPlaying) {
      onPlaybackStateChanged(isPlaying);
    });

    player.stream.videoParams.listen((params) {
      final width = params.w ?? 0;
      final height = params.h ?? 0;
      if (width > 0 && height > 0) {
        _currentStats = _currentStats.copyWith(
          resolution: '${width}x$height',
          timestamp: DateTime.now(),
        );
        onStatsUpdated(_currentStats);
      }
    });

    // Monitor real playback state
    _monitorTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (player.state.playing) {
        final w = player.state.width ?? 0;
        final h = player.state.height ?? 0;
        if (w > 0 && h > 0) {
          _currentStats = _currentStats.copyWith(
            resolution: '${w}x$h',
            timestamp: DateTime.now(),
          );
          onStatsUpdated(_currentStats);
        }
      }
    });

    _isInitialized = true;
  }

  Future<void> openStream(String url) async {
    try {
      debugPrint('[StreamReceiver] Opening stream: $url');
      await player.open(
        Media(
          url,
          httpHeaders: {
            'User-Agent': 'Matcast-Receiver/1.0',
          },
        ),
      );
      await player.play();
    } catch (e) {
      debugPrint('[StreamReceiver] Error opening stream: $e');
    }
  }

  Future<void> _setMpvProperty(NativePlayer native, String key, String value) async {
    try {
      await native.setProperty(key, value);
    } catch (e) {
      debugPrint('[StreamReceiver] mpv setProperty($key=$value) ignored: $e');
    }
  }

  Future<void> openDirectTsStream(
    String url, {
    required int initialWidth,
    required int initialHeight,
    required double initialFps,
    required String codec,
    required bool hasAudio,
  }) async {
    try {
      debugPrint('[StreamReceiver] Opening direct TS stream: $url');
      _currentStats = StreamStats(
        resolution: '${initialWidth}x$initialHeight',
        fps: initialFps,
        codec: codec,
        latencyMs: 30,
        timestamp: DateTime.now(),
      );
      onStatsUpdated(_currentStats);

      final platform = player.platform;
      if (platform is NativePlayer) {
        await _setMpvProperty(platform, 'cache', 'no');
        await _setMpvProperty(platform, 'demuxer-lavf-format', 'mpegts');
        await _setMpvProperty(platform, 'demuxer-lavf-probesize', '65536');
        await _setMpvProperty(platform, 'demuxer-lavf-analyzeduration', '0.15');
        await _setMpvProperty(platform, 'demuxer-readahead-secs', '0');
        await _setMpvProperty(platform, 'video-latency-hacks', 'yes');
        await _setMpvProperty(platform, 'untimed', 'yes');
        await _setMpvProperty(platform, 'audio-buffer', '0.05');
        await _setMpvProperty(platform, 'hwdec', 'auto-safe');
        await _setMpvProperty(platform, 'vd-lavc-threads', '4');

        if (!_observingFps) {
          _observingFps = true;
          try {
            await platform.observeProperty('estimated-vf-fps', (val) async {
              final parsed = double.tryParse(val.trim());
              if (parsed != null && parsed > 0) {
                final rounded = double.parse(parsed.toStringAsFixed(0));
                if (_currentStats.fps != rounded) {
                  _currentStats = _currentStats.copyWith(
                    fps: rounded,
                    timestamp: DateTime.now(),
                  );
                  onStatsUpdated(_currentStats);
                }
              }
            });
          } catch (e) {
            _observingFps = false;
            debugPrint('[StreamReceiver] observeProperty(estimated-vf-fps) ignored: $e');
          }
        }
      }

      await player.open(Media(url), play: true);
    } catch (e) {
      debugPrint('[StreamReceiver] Error opening direct TS stream: $e');
    }
  }

  void updateExternalBitrate(double mbps) {
    final rounded = double.parse(mbps.toStringAsFixed(1));
    _currentStats = _currentStats.copyWith(
      bitrateMbps: rounded,
      timestamp: DateTime.now(),
    );
    onStatsUpdated(_currentStats);
  }

  Future<void> stop() async {
    if (_observingFps) {
      _observingFps = false;
      final platform = player.platform;
      if (platform is NativePlayer) {
        try {
          await platform.unobserveProperty('estimated-vf-fps');
        } catch (_) {}
      }
    }
    try {
      await player.stop();
    } catch (_) {}
    _currentStats = StreamStats.empty();
    onStatsUpdated(_currentStats);
  }

  Future<void> setVolume(double volume) async {
    await player.setVolume(volume * 100);
  }

  Future<void> setMuted(bool muted) async {
    if (muted) {
      await player.setVolume(0);
    } else {
      await player.setVolume(100);
    }
  }

  void dispose() {
    _monitorTimer?.cancel();
    if (_observingFps) {
      _observingFps = false;
      final platform = player.platform;
      if (platform is NativePlayer) {
        platform.unobserveProperty('estimated-vf-fps').catchError((_) {});
      }
    }
    player.dispose();
  }
}
