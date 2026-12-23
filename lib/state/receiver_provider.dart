import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:window_manager/legacy.dart';
import '../models/cast_device.dart';
import '../models/receiver_state.dart';
import '../models/stream_stats.dart';
import '../services/cast_protocol_server.dart';
import '../services/direct_cast_server.dart';
import '../services/mdns_service.dart';
import '../services/network_service.dart';
import '../services/rtsp_miracast_server.dart';
import '../services/ssdp_service.dart';
import '../services/stream_receiver_service.dart';
import '../services/native_cast_bridge.dart';
import 'settings_provider.dart';

class ProtocolLogEntry {
  final DateTime timestamp;
  final String title;
  final Map<String, dynamic> data;

  const ProtocolLogEntry({
    required this.timestamp,
    required this.title,
    required this.data,
  });
}

class ReceiverProvider with ChangeNotifier {
  final SettingsProvider settings;
  ReceiverState _state = ReceiverState(stats: StreamStats.empty());

  late final StreamReceiverService _streamService;
  late final MdnsService _mdnsService;
  late final SsdpService _ssdpService;
  late final NativeCastBridge _nativeBridge;
  CastProtocolServer? _castServer;
  RtspMiracastServer? _rtspServer;
  DirectCastServer? _directCastServer;
  bool _isDirectSessionActive = false;

  String _localIp = '127.0.0.1';
  String _deviceId = 'matcast_01';
  final List<ProtocolLogEntry> _protocolLogs = [];

  ReceiverState get state => _state;
  StreamReceiverService get streamService => _streamService;
  String get localIp => _localIp;
  String get deviceId => _deviceId;
  List<ProtocolLogEntry> get protocolLogs => List.unmodifiable(_protocolLogs);

  ReceiverProvider({required this.settings}) {
    _streamService = StreamReceiverService(
      onStatsUpdated: _onStatsUpdated,
      onPlaybackStateChanged: _onPlaybackStateChanged,
    );
    _mdnsService = MdnsService();
    _ssdpService = SsdpService();
    _nativeBridge = NativeCastBridge(
      onStreamStateChanged: _onNativeStreamStateChanged,
      onProtocolLog: addProtocolLog,
      onStatsUpdate: _onNativeStatsUpdate,
    );
    _initNetwork();
  }

  Future<void> _initNetwork() async {
    _localIp = await NetworkService.getPrimaryLocalIp();
    _deviceId = NetworkService.generateDeviceId(settings.receiverName);
    notifyListeners();

    if (settings.autoStart) {
      await startReceiver();
    }
  }

  void _onStatsUpdated(StreamStats stats) {
    _state = _state.copyWith(stats: stats);
    notifyListeners();
  }

  void _onPlaybackStateChanged(bool isPlaying) {
    if (_isDirectSessionActive) {
      if (isPlaying && _state.status != ReceiverStatus.streaming) {
        _state = _state.copyWith(status: ReceiverStatus.streaming);
        notifyListeners();
      }
      return;
    }
    if (isPlaying) {
      _state = _state.copyWith(status: ReceiverStatus.streaming);
      if (settings.autoFullScreenOnConnect) {
        setFullScreen(true);
      }
    } else if (_state.status == ReceiverStatus.streaming) {
      _state = _state.copyWith(status: ReceiverStatus.ready);
    }
    notifyListeners();
  }

  void _onNativeStreamStateChanged({
    required bool isStreaming,
    int? textureId,
    String? deviceName,
    String? clientIp,
    int? width,
    int? height,
    int? fps,
    String? codec,
    String? protocolType,
  }) {
    if (isStreaming && textureId != null) {
      if (_isDirectSessionActive) {
        _isDirectSessionActive = false;
        _directCastServer?.disconnectActiveClient(notify: false);
        _streamService.stop();
      }

      // Dynamic resolution / orientation change on an already active stream
      // (e.g. iPhone AirPlay rotating between 994x2160 and 3840x1766):
      // update aspect ratio and HUD without resetting timer, stats, or window focus.
      if (_state.status == ReceiverStatus.streaming && _state.textureId == textureId) {
        if (width != null && width > 0 && height != null && height > 0) {
          _activeStreamWidth = width;
          _activeStreamHeight = height;
        }
        _state = _state.copyWith(
          stats: _state.stats.copyWith(
            resolution: '${_activeStreamWidth}x$_activeStreamHeight',
            codec: codec ?? _state.stats.codec,
          ),
        );
        notifyListeners();
        return;
      }

      try {
        windowManager.show();
        windowManager.restore();
        windowManager.focus();
      } catch (_) {}

      CastProtocol detectedProtocol = CastProtocol.googleCast;
      if (protocolType != null && protocolType.toLowerCase().contains('airplay')) {
        detectedProtocol = CastProtocol.airplay;
      } else if (protocolType != null && protocolType.toLowerCase().contains('dlna')) {
        detectedProtocol = CastProtocol.dlna;
      }

      final defaultLabel = (detectedProtocol == CastProtocol.airplay) ? 'Apple Device' : 'Android Device';
      final effectiveIp = (clientIp != null && clientIp.isNotEmpty) ? clientIp : _localIp;
      final isIpAddress = InternetAddress.tryParse(effectiveIp) != null;
      final alias = settings.getDeviceAlias(effectiveIp);
      String displayName = alias ?? deviceName ?? defaultLabel;
      if (alias == null) {
        if (!isIpAddress && effectiveIp.isNotEmpty && effectiveIp != _localIp) {
          // AirPlay passes the actual device name (e.g. "Kuro's iPhone") instead of an IP.
          displayName = effectiveIp;
        } else if (displayName.isEmpty ||
            displayName == effectiveIp ||
            displayName.contains('(googlecast)') ||
            displayName.contains('(airplay)')) {
          displayName = '$defaultLabel ($effectiveIp)';
        }
      }

      final activeDev = CastDevice(
        id: 'dev_${effectiveIp.replaceAll('.', '_')}',
        name: displayName,
        ipAddress: effectiveIp,
        port: (detectedProtocol == CastProtocol.airplay) ? 7000 : settings.castPort,
        protocol: detectedProtocol,
        connectedAt: DateTime.now(),
      );
      final updatedHistory = List<CastDevice>.from(_state.history);
      updatedHistory.removeWhere((d) => d.id == activeDev.id || d.ipAddress == activeDev.ipAddress);
      updatedHistory.insert(0, activeDev);

      _fpsFrameCount = 0;
      _bitrateBytesAccum = 0;
      _lastFpsSampleTime = DateTime.now();
      _measuredFps = settings.targetFps.toDouble();
      _measuredBitrateMbps = 0.0;
      _activeStreamWidth = (width != null && width > 0) ? width : settings.targetWidth;
      _activeStreamHeight = (height != null && height > 0) ? height : settings.targetHeight;
      _startFpsWatchdog();

      _state = _state.copyWith(
        status: ReceiverStatus.streaming,
        textureId: textureId,
        activeDevice: activeDev,
        history: updatedHistory,
        stats: _state.stats.copyWith(
          resolution: '${_activeStreamWidth}x$_activeStreamHeight',
          fps: settings.targetFps.toDouble(),
          bitrateMbps: 0.0,
          codec: codec ?? 'H.264',
        ),
      );
      if (settings.autoFullScreenOnConnect) {
        setFullScreen(true);
      }

      if (effectiveIp.isNotEmpty && effectiveIp != _localIp) {
        NativeCastBridge.setActiveStreamingIp(effectiveIp);
        _mdnsService.setStreamingState(isStreaming: true, activeIp: effectiveIp);
      }

      // Asynchronous reverse DNS lookup to discover phone model / hostname if no alias set
      if (alias == null && isIpAddress && effectiveIp != _localIp) {
        InternetAddress(effectiveIp).reverse().timeout(const Duration(milliseconds: 1500)).then((rev) {
          if (rev.host.isNotEmpty && rev.host != effectiveIp) {
            final clean = rev.host.replaceAll(RegExp(r'\.(lan|local|home|broadband)$', caseSensitive: false), '');
            if (clean.isNotEmpty && settings.getDeviceAlias(effectiveIp) == null) {
              if (_state.activeDevice?.ipAddress == effectiveIp) {
                _state = _state.copyWith(
                  activeDevice: _state.activeDevice!.copyWith(name: clean),
                );
                notifyListeners();
              }
            }
          }
        }).catchError((_) {});
      }
    } else {
      if (_isDirectSessionActive) return;
      _stopFpsWatchdog();
      _fpsFrameCount = 0;
      _bitrateBytesAccum = 0;
      _measuredFps = 0.0;
      _measuredBitrateMbps = 0.0;
      NativeCastBridge.clearActiveStreamingIp();
      _mdnsService.setStreamingState(isStreaming: false);
      _state = _state.copyWith(
        status: ReceiverStatus.ready,
        clearActiveDevice: true,
      );
    }
    notifyListeners();
  }

  int _lastRenderUnits = 0;
  int _lastDecodeUnits = 0;
  DateTime _lastStatsNotify = DateTime.now();

  int _fpsFrameCount = 0;
  int _bitrateBytesAccum = 0;
  DateTime _lastFpsSampleTime = DateTime.now();
  double _measuredFps = 0.0;
  double _measuredBitrateMbps = 0.0;
  int _activeStreamWidth = 1920;
  int _activeStreamHeight = 1080;
  Timer? _fpsWatchdogTimer;

  void _startFpsWatchdog() {
    _fpsWatchdogTimer?.cancel();
    _fpsWatchdogTimer = Timer.periodic(const Duration(milliseconds: 600), (_) {
      if (_state.status != ReceiverStatus.streaming) {
        _stopFpsWatchdog();
        return;
      }
      final now = DateTime.now();
      final stallMs = now.difference(_lastFpsSampleTime).inMilliseconds;
      if (stallMs > 1200) {
        _measuredFps = 0.0;
        _measuredBitrateMbps = 0.0;
        if (_state.stats.fps != 0.0 || _state.stats.bitrateMbps != 0.0) {
          _state = _state.copyWith(
            stats: _state.stats.copyWith(fps: 0.0, bitrateMbps: 0.0),
          );
          notifyListeners();
        }
      }
    });
  }

  void _stopFpsWatchdog() {
    _fpsWatchdogTimer?.cancel();
    _fpsWatchdogTimer = null;
  }

  void _onNativeStatsUpdate({
    double? bitrateKbps,
    int? decodeTimeUs,
    int? renderTimeUs,
  }) {
    if (_isDirectSessionActive) return;
    final now = DateTime.now();

    // cast_plugin.dll sends per-frame encoded packet size in bytes under key "bitrate".
    if (bitrateKbps != null && bitrateKbps > 0) {
      _bitrateBytesAccum += bitrateKbps.round();
    }

    // Count rendered video frames
    if (renderTimeUs != null) {
      _fpsFrameCount++;
      if (renderTimeUs > 0) {
        _lastRenderUnits = renderTimeUs;
      }
    }

    final elapsedMs = now.difference(_lastFpsSampleTime).inMilliseconds;
    if (elapsedMs >= 1000) {
      _measuredFps = (_fpsFrameCount * 1000.0) / elapsedMs;
      // bytes * 8 bits / (elapsedMs / 1000 s) / 1e6 = (bytes * 8) / (elapsedMs * 1000)
      _measuredBitrateMbps = (_bitrateBytesAccum * 8.0) / (elapsedMs * 1000.0);
      _fpsFrameCount = 0;
      _bitrateBytesAccum = 0;
      _lastFpsSampleTime = now;
    }

    if (decodeTimeUs != null && decodeTimeUs > 0) {
      _lastDecodeUnits = decodeTimeUs;
    }

    // render is in 100ns units: 10,000 units = 1ms. E.g. 233,300 -> 23.3ms.
    int baseLatency = (_lastRenderUnits / 10000.0).round();
    if (baseLatency <= 0 && _lastDecodeUnits > 0) {
      baseLatency = (_lastDecodeUnits / 10000.0).round();
    }
    if (baseLatency <= 0 || baseLatency > 400) {
      baseLatency = 24;
    }
    int latency = baseLatency + 10;

    final maxFps = settings.targetFps.toDouble();
    double displayFps = _measuredFps;
    if (displayFps <= 0.0 && _fpsFrameCount > 0 && elapsedMs > 0) {
      displayFps = (_fpsFrameCount * 1000.0) / elapsedMs;
    }
    displayFps = displayFps.clamp(0.0, maxFps);

    double displayBitrate = _measuredBitrateMbps;
    if (displayBitrate <= 0.0 && _bitrateBytesAccum > 0 && elapsedMs > 0) {
      displayBitrate = (_bitrateBytesAccum * 8.0) / (elapsedMs * 1000.0);
    }

    _state = _state.copyWith(
      stats: _state.stats.copyWith(
        latencyMs: latency,
        fps: double.parse(displayFps.toStringAsFixed(0)),
        bitrateMbps: double.parse(displayBitrate.toStringAsFixed(1)),
        resolution: '${_activeStreamWidth}x$_activeStreamHeight',
      ),
    );

    // Throttle stats updates to avoid rebuild thrashing
    if (now.difference(_lastStatsNotify).inMilliseconds > 400) {
      _lastStatsNotify = now;
      notifyListeners();
    }
  }

  Future<void> updateReceiverName(String newName) async {
    final cleanName = newName.trim();
    if (cleanName.isEmpty) return;

    settings.setReceiverName(cleanName);
    _deviceId = NetworkService.generateDeviceId(cleanName);

    // Update native C++ engine broadcast name
    await NativeCastBridge.setNativeEngineName(
      cleanName,
      width: settings.targetWidth,
      height: settings.targetHeight,
      fps: settings.targetFps,
    );

    // Update Dart mDNS broadcast name (non-Windows only; on Windows, cast_plugin.dll's
    // embedded mDNSResponder handles _googlecast._tcp natively like PigeonCast)
    if (!Platform.isWindows) {
      await _mdnsService.stopBroadcast();
      await _mdnsService.startBroadcast(
        friendlyName: cleanName,
        deviceId: _deviceId,
        castPort: settings.castPort,
        rtspPort: settings.miracastPort,
      );
    }

    // Update SSDP
    await _ssdpService.stop();
    await _ssdpService.start(
      friendlyName: cleanName,
      deviceId: _deviceId,
    );

    _directCastServer?.updateConfig(receiverName: cleanName);

    addProtocolLog('Receiver Name Updated', {'name': cleanName});
    notifyListeners();
  }

  Future<void> updateStreamQuality({int? width, int? height, int? fps}) async {
    if (width != null && height != null) {
      settings.setResolution(width, height);
    }
    if (fps != null) {
      settings.setFps(fps);
    }

    _state = _state.copyWith(
      stats: _state.stats.copyWith(
        resolution: '${settings.targetWidth}x${settings.targetHeight}',
        fps: settings.targetFps.toDouble(),
      ),
    );

    await NativeCastBridge.setNativeEngineName(
      settings.receiverName,
      width: settings.targetWidth,
      height: settings.targetHeight,
      fps: settings.targetFps,
    );

    _directCastServer?.updateConfig(
      preferredWidth: settings.targetWidth,
      preferredHeight: settings.targetHeight,
      preferredFps: settings.targetFps,
    );

    addProtocolLog('Quality Settings Updated', {
      'resolution': '${settings.targetWidth}x${settings.targetHeight}',
      'fps': settings.targetFps,
    });
    notifyListeners();
  }

  Future<void> startReceiver() async {
    if (_state.status == ReceiverStatus.ready || _state.status == ReceiverStatus.streaming) {
      return;
    }

    _state = _state.copyWith(status: ReceiverStatus.starting);
    notifyListeners();

    try {
      _localIp = await NetworkService.getPrimaryLocalIp();
      _deviceId = NetworkService.generateDeviceId(settings.receiverName);

      // Sync native engine name with user settings
      await NativeCastBridge.setNativeEngineName(
        settings.receiverName,
        width: settings.targetWidth,
        height: settings.targetHeight,
        fps: settings.targetFps,
      );

      // 1. Google Cast V2 engine is handled natively by googlecast_receiver.dll on port 8009.
      // On Windows, the native DirectX engine binds port 8009 with IAT connection rejection protection.
      // Avoid running Dart's fallback server on the same port to eliminate socket race conditions.
      if (settings.enableGoogleCast && !Platform.isWindows) {
        _castServer = CastProtocolServer(
          port: settings.castPort,
          onDeviceConnected: _onDeviceConnected,
          onDeviceDisconnected: _onDeviceDisconnected,
          onProtocolEvent: _onProtocolEvent,
          onStreamAvailable: _onStreamAvailable,
        );
        await _castServer!.start();
      }

      // 2. Start RTSP Miracast Server
      if (settings.enableMiracast) {
        _rtspServer = RtspMiracastServer(
          port: settings.miracastPort,
          rtpPort: settings.rtpPort,
          onDeviceConnected: _onDeviceConnected,
          onDeviceDisconnected: _onDeviceDisconnected,
          onProtocolEvent: _onProtocolEvent,
          onStreamAvailable: _onStreamAvailable,
        );
        await _rtspServer!.start();
      }

      // 3. Start mDNS Service Broadcast (non-Windows only; on Windows, cast_plugin.dll
      // registers _googlecast._tcp via its built-in mDNSResponder on the real receiver port.
      // Running a second Dart responder on UDP 5353 with port 8009 and cache-flush packets
      // conflicts with native discovery and causes unstable Cast visibility on phones.)
      if (settings.enableGoogleCast && !Platform.isWindows) {
        await _mdnsService.startBroadcast(
          friendlyName: settings.receiverName,
          deviceId: _deviceId,
          castPort: settings.castPort,
          rtspPort: settings.miracastPort,
        );
      }

      // 4. Start SSDP / UPnP Discovery Service
      await _ssdpService.start(
        friendlyName: settings.receiverName,
        deviceId: _deviceId,
      );

      // 5. Start Matcast Direct Low-Latency TCP + UDP Discovery Server
      _directCastServer ??= DirectCastServer(
        receiverName: settings.receiverName,
        preferredWidth: settings.targetWidth,
        preferredHeight: settings.targetHeight,
        preferredFps: settings.targetFps,
        onSessionStarted: _onDirectSessionStarted,
        onSessionEnded: _onDirectSessionEnded,
        onBitrateUpdated: (mbps) {
          if (_isDirectSessionActive) {
            _streamService.updateExternalBitrate(mbps);
          }
        },
        onProtocolEvent: _onProtocolEvent,
      );
      _directCastServer!.updateConfig(
        receiverName: settings.receiverName,
        preferredWidth: settings.targetWidth,
        preferredHeight: settings.targetHeight,
        preferredFps: settings.targetFps,
      );
      await _directCastServer!.start();

      _state = _state.copyWith(status: ReceiverStatus.ready);
      _addLog('Receiver Ready', {
        'ip': _localIp,
        'cast_port': settings.castPort,
        'miracast_port': settings.miracastPort,
        'name': settings.receiverName,
        'mdns': 'Active',
      });
      notifyListeners();
    } catch (e) {
      _state = _state.copyWith(
        status: ReceiverStatus.error,
        errorMessage: e.toString(),
      );
      notifyListeners();
    }
  }

  Future<void> stopReceiver() async {
    _isDirectSessionActive = false;
    await _directCastServer?.stop();
    await _mdnsService.stopBroadcast();
    await _ssdpService.stop();
    await _castServer?.stop();
    await _rtspServer?.stop();
    await _streamService.stop();

    _directCastServer = null;
    _castServer = null;
    _rtspServer = null;

    _state = _state.copyWith(
      status: ReceiverStatus.stopped,
      clearActiveDevice: true,
      clearTextureId: true,
    );
    notifyListeners();
  }

  void _onDirectSessionStarted(DirectCastSessionInfo session) {
    _isDirectSessionActive = true;
    _stopFpsWatchdog();
    try {
      windowManager.show();
      windowManager.restore();
      windowManager.focus();
    } catch (_) {}

    final alias = settings.getDeviceAlias(session.clientIp);
    final friendlyName =
        (alias != null && alias.isNotEmpty) ? alias : session.deviceName;
    final activeDev = CastDevice(
      id: 'direct_${session.clientIp.replaceAll('.', '_')}',
      name: friendlyName,
      ipAddress: session.clientIp,
      port: DirectCastServer.streamPort,
      protocol: CastProtocol.matcastDirect,
      connectedAt: DateTime.now(),
    );

    final updatedHistory = List<CastDevice>.from(_state.history);
    updatedHistory.removeWhere(
      (d) => d.id == activeDev.id || d.ipAddress == activeDev.ipAddress,
    );
    updatedHistory.insert(0, activeDev);

    _state = _state.copyWith(
      status: ReceiverStatus.streaming,
      clearTextureId: true,
      activeDevice: activeDev,
      history: updatedHistory,
      stats: StreamStats(
        resolution: '${session.width}x${session.height}',
        fps: session.fps.toDouble(),
        codec: session.codec,
        latencyMs: 30,
        timestamp: DateTime.now(),
      ),
    );
    notifyListeners();

    if (settings.autoFullScreenOnConnect) {
      setFullScreen(true);
    }

    _streamService.openDirectTsStream(
      session.streamUrl,
      initialWidth: session.width,
      initialHeight: session.height,
      initialFps: session.fps.toDouble(),
      codec: session.codec,
      hasAudio: session.hasAudio,
    );
  }

  void _onDirectSessionEnded(String clientIp) {
    if (!_isDirectSessionActive) return;
    _isDirectSessionActive = false;
    _streamService.stop();
    _state = _state.copyWith(
      status: ReceiverStatus.ready,
      clearActiveDevice: true,
      clearTextureId: true,
    );
    _addLog('Matcast Direct Disconnected', {'ip': clientIp});
    notifyListeners();
  }

  void _onDeviceConnected(CastDevice device) {
    final alias = settings.getDeviceAlias(device.ipAddress);
    final friendlyName = alias ?? device.name;
    final namedDevice = device.copyWith(name: friendlyName);

    final updatedHistory = List<CastDevice>.from(_state.history);
    updatedHistory.removeWhere((d) => d.id == namedDevice.id || d.ipAddress == namedDevice.ipAddress);
    updatedHistory.insert(0, namedDevice);

    _state = _state.copyWith(
      activeDevice: namedDevice,
      history: updatedHistory,
    );
    _addLog('Device Connected', {
      'name': namedDevice.name,
      'ip': namedDevice.ipAddress,
      'protocol': namedDevice.protocol.label,
    });
    notifyListeners();
  }

  void renameDevice(String ipAddress, String newAlias) {
    settings.setDeviceAlias(ipAddress, newAlias);
    final alias = settings.getDeviceAlias(ipAddress);
    final newName = (alias != null && alias.isNotEmpty) ? alias : 'Android Device ($ipAddress)';

    CastDevice? updatedActive = _state.activeDevice;
    if (updatedActive != null && updatedActive.ipAddress == ipAddress) {
      updatedActive = updatedActive.copyWith(name: newName);
    }

    final updatedHistory = _state.history.map((d) {
      if (d.ipAddress == ipAddress) {
        return d.copyWith(name: newName);
      }
      return d;
    }).toList();

    _state = _state.copyWith(
      activeDevice: updatedActive,
      history: updatedHistory,
    );
    notifyListeners();
  }

  void _onDeviceDisconnected(CastDevice device) {
    if (_state.activeDevice?.id == device.id) {
      _streamService.stop();
      _state = _state.copyWith(
        clearActiveDevice: true,
        status: ReceiverStatus.ready,
      );
    }
    _addLog('Device Disconnected', {
      'name': device.name,
      'ip': device.ipAddress,
    });
    notifyListeners();
  }

  void _onProtocolEvent(String title, Map<String, dynamic> data) {
    addProtocolLog(title, data);
  }

  void _addLog(String title, Map<String, dynamic> data) => addProtocolLog(title, data);

  void addProtocolLog(String title, Map<String, dynamic> data) {
    _protocolLogs.insert(
      0,
      ProtocolLogEntry(
        timestamp: DateTime.now(),
        title: title,
        data: data,
      ),
    );
    if (_protocolLogs.length > 200) {
      _protocolLogs.removeLast();
    }
    notifyListeners();
  }

  void clearProtocolLogs() {
    _protocolLogs.clear();
    notifyListeners();
  }

  void _onStreamAvailable(String streamUrl) {
    _addLog('Stream Feed Ingested', {'url': streamUrl});
    _streamService.openStream(streamUrl);
  }

  Future<void> disconnectActiveDevice() async {
    if (_isDirectSessionActive) {
      _isDirectSessionActive = false;
      _directCastServer?.disconnectActiveClient(notify: false);
      await _streamService.stop();
      _state = _state.copyWith(
        clearActiveDevice: true,
        clearTextureId: true,
        status: ReceiverStatus.ready,
      );
      _addLog('Matcast Direct Disconnected', {'reason': 'user'});
      notifyListeners();
      return;
    }
    if (_state.activeDevice != null) {
      await _streamService.stop();
      NativeCastBridge.clearActiveStreamingIp();
      _mdnsService.setStreamingState(isStreaming: false);
      await NativeCastBridge.restartEngine(
        settings.receiverName,
        width: settings.targetWidth,
        height: settings.targetHeight,
        fps: settings.targetFps,
      );
      _state = _state.copyWith(
        clearActiveDevice: true,
        status: ReceiverStatus.ready,
      );
      notifyListeners();
    }
  }

  Future<void> toggleMute() async {
    final newMute = !_state.isMuted;
    _state = _state.copyWith(isMuted: newMute);
    await _streamService.setMuted(newMute);
    notifyListeners();
  }

  Future<void> setVolume(double val) async {
    _state = _state.copyWith(volume: val, isMuted: val == 0);
    await _streamService.setVolume(val);
    notifyListeners();
  }

  void rotateScreen() {
    final nextAngle = (_state.rotationAngle + 90) % 360;
    _state = _state.copyWith(rotationAngle: nextAngle);
    notifyListeners();
  }

  void toggleHud() {
    _state = _state.copyWith(showHud: !_state.showHud);
    notifyListeners();
  }

  Future<void> toggleGoogleCast(bool enabled) async {
    settings.setEnableGoogleCast(enabled);
    if (Platform.isWindows) {
      if (enabled) {
        await NativeCastBridge.setNativeEngineName(
          settings.receiverName,
          width: settings.targetWidth,
          height: settings.targetHeight,
          fps: settings.targetFps,
        );
        addProtocolLog('Google Cast Enabled', {'status': 'Native mDNS broadcasting active'});
      } else {
        addProtocolLog('Google Cast Disabled', {'status': 'Managed by native receiver engine'});
      }
      notifyListeners();
      return;
    }
    if (!enabled) {
      await _mdnsService.stopBroadcast(sendGoodbye: true);
      addProtocolLog('Google Cast Disabled', {'status': 'mDNS stopped & Goodbye announced'});
    } else {
      _localIp = await NetworkService.getPrimaryLocalIp();
      _deviceId = NetworkService.generateDeviceId(settings.receiverName);
      await _mdnsService.startBroadcast(
        friendlyName: settings.receiverName,
        deviceId: _deviceId,
        castPort: settings.castPort,
        rtspPort: settings.miracastPort,
      );
      addProtocolLog('Google Cast Enabled', {'status': 'mDNS broadcasting active'});
    }
    notifyListeners();
  }

  Future<void> toggleMiracast(bool enabled) async {
    settings.setEnableMiracast(enabled);
    if (!enabled) {
      await _rtspServer?.stop();
      _rtspServer = null;
      addProtocolLog('Miracast Disabled', {'status': 'RTSP server stopped'});
    } else {
      if (_rtspServer == null) {
        _rtspServer = RtspMiracastServer(
          port: settings.miracastPort,
          rtpPort: settings.rtpPort,
          onDeviceConnected: _onDeviceConnected,
          onDeviceDisconnected: _onDeviceDisconnected,
          onProtocolEvent: _onProtocolEvent,
          onStreamAvailable: _onStreamAvailable,
        );
        await _rtspServer!.start();
        addProtocolLog('Miracast Enabled', {'port': settings.miracastPort});
      }
    }
    notifyListeners();
  }

  Future<void> toggleAirplay(bool enabled) async {
    settings.setEnableAirplay(enabled);
    addProtocolLog('AirPlay ${enabled ? "Enabled" : "Disabled"}', {'port': 7000});
    notifyListeners();
  }

  Future<void> setFullScreen(bool fullscreen) async {
    _state = _state.copyWith(isFullScreen: fullscreen);
    try {
      await windowManager.setFullScreen(fullscreen);
    } catch (_) {}
    notifyListeners();
  }

  Future<void> toggleFullScreen() async {
    await setFullScreen(!_state.isFullScreen);
  }

  @override
  void dispose() {
    _stopFpsWatchdog();
    _isDirectSessionActive = false;
    _directCastServer?.stop();
    _nativeBridge.dispose();
    _streamService.dispose();
    _mdnsService.stopBroadcast();
    _castServer?.stop();
    _rtspServer?.stop();
    super.dispose();
  }
}
