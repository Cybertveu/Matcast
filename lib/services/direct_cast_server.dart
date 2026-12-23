import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';

class DirectCastSessionInfo {
  final String deviceName;
  final String clientIp;
  final int width;
  final int height;
  final int fps;
  final String codec;
  final bool hasAudio;
  final String streamUrl;

  const DirectCastSessionInfo({
    required this.deviceName,
    required this.clientIp,
    required this.width,
    required this.height,
    required this.fps,
    required this.codec,
    required this.hasAudio,
    required this.streamUrl,
  });
}

/// Receives low-latency MPEG-TS streams over TCP (port 2510) from the Android
/// Matcast sender app and bridges them to local HTTP for media_kit (libmpv).
/// Also answers UDP discovery probes on port 2511 without touching mDNS 5353.
class DirectCastServer {
  static const int streamPort = 2510;
  static const int discoveryPort = 2511;
  static const String discoveryMagic = 'MATCAST_DISCOVER';

  String receiverName;
  int preferredWidth;
  int preferredHeight;
  int preferredFps;

  ServerSocket? _tcpServer;
  RawDatagramSocket? _udpDiscovery;
  ServerSocket? _httpBridgeServer;

  Socket? _activeClient;
  Socket? _activeBridgeConsumer;
  StreamSubscription<Uint8List>? _clientSub;
  final List<Uint8List> _pendingPreBuffer = [];
  int _pendingPreBufferBytes = 0;
  static const int _maxPreBufferBytes = 2 * 1024 * 1024;

  Timer? _bitrateTimer;
  int _bytesInWindow = 0;
  DateTime _lastBitrateTick = DateTime.now();

  final void Function(DirectCastSessionInfo session) onSessionStarted;
  final void Function(String clientIp) onSessionEnded;
  final void Function(double bitrateMbps) onBitrateUpdated;
  final void Function(String title, Map<String, dynamic> data) onProtocolEvent;

  DirectCastServer({
    required this.receiverName,
    this.preferredWidth = 1920,
    this.preferredHeight = 1080,
    this.preferredFps = 60,
    required this.onSessionStarted,
    required this.onSessionEnded,
    required this.onBitrateUpdated,
    required this.onProtocolEvent,
  });

  bool get isRunning => _tcpServer != null;
  bool get hasActiveSession => _activeClient != null;

  void updateConfig({
    String? receiverName,
    int? preferredWidth,
    int? preferredHeight,
    int? preferredFps,
  }) {
    if (receiverName != null && receiverName.trim().isNotEmpty) {
      this.receiverName = receiverName.trim();
    }
    if (preferredWidth != null && preferredWidth > 0) {
      this.preferredWidth = preferredWidth;
    }
    if (preferredHeight != null && preferredHeight > 0) {
      this.preferredHeight = preferredHeight;
    }
    if (preferredFps != null && preferredFps > 0) {
      this.preferredFps = preferredFps;
    }
  }

  Future<bool> start() async {
    if (_tcpServer != null) return true;
    try {
      _tcpServer = await ServerSocket.bind(
        InternetAddress.anyIPv4,
        streamPort,
        shared: true,
      );
      _tcpServer!.listen(
        _handleTcpClient,
        onError: (e) => debugPrint('[DirectCast] TCP server error: $e'),
      );

      _httpBridgeServer = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
        shared: true,
      );
      _httpBridgeServer!.listen(
        _handleLocalBridgeRequest,
        onError: (e) => debugPrint('[DirectCast] Bridge server error: $e'),
      );

      await _startDiscoveryResponder();

      onProtocolEvent('Matcast Direct Ready', {
        'stream_port': streamPort,
        'discovery_port': discoveryPort,
      });
      return true;
    } catch (e) {
      debugPrint('[DirectCast] Start error: $e');
      await stop();
      return false;
    }
  }

  Future<void> _startDiscoveryResponder() async {
    try {
      _udpDiscovery = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        discoveryPort,
        reuseAddress: true,
      );
      _udpDiscovery!.broadcastEnabled = true;
      _udpDiscovery!.listen((event) {
        if (event != RawSocketEvent.read) return;
        final dg = _udpDiscovery?.receive();
        if (dg == null) return;
        final msg = utf8.decode(dg.data, allowMalformed: true).trim();
        if (msg.startsWith(discoveryMagic)) {
          final reply = jsonEncode({
            'type': 'MATCAST_RECEIVER',
            'name': receiverName,
            'port': streamPort,
            'version': 1,
            'width': preferredWidth,
            'height': preferredHeight,
            'fps': preferredFps,
          });
          try {
            _udpDiscovery?.send(utf8.encode(reply), dg.address, dg.port);
          } catch (_) {}
        }
      });
    } catch (e) {
      debugPrint('[DirectCast] Discovery UDP bind error: $e');
    }
  }

  void _handleLocalBridgeRequest(Socket consumer) {
    try {
      consumer.setOption(SocketOption.tcpNoDelay, true);
    } catch (_) {}

    final prev = _activeBridgeConsumer;
    _activeBridgeConsumer = null;
    if (prev != null) {
      try {
        prev.destroy();
      } catch (_) {}
    }

    final headerBuf = <int>[];
    bool responded = false;
    consumer.listen(
      (chunk) {
        if (responded) return;
        headerBuf.addAll(chunk);
        final text = latin1.decode(headerBuf, allowInvalid: true);
        if (text.contains('\r\n\r\n') || headerBuf.length > 4096) {
          responded = true;
          try {
            consumer.add(utf8.encode(
              'HTTP/1.1 200 OK\r\n'
              'Content-Type: video/mp2t\r\n'
              'Cache-Control: no-cache, no-store\r\n'
              'Connection: close\r\n'
              '\r\n',
            ));
            for (final buffered in _pendingPreBuffer) {
              consumer.add(buffered);
            }
            _pendingPreBuffer.clear();
            _pendingPreBufferBytes = 0;
            _activeBridgeConsumer = consumer;
          } catch (_) {
            try {
              consumer.destroy();
            } catch (_) {}
          }
        }
      },
      onError: (_) {
        if (identical(_activeBridgeConsumer, consumer)) {
          _activeBridgeConsumer = null;
        }
      },
      onDone: () {
        if (identical(_activeBridgeConsumer, consumer)) {
          _activeBridgeConsumer = null;
        }
      },
    );
  }

  void _handleTcpClient(Socket client) {
    final clientIp = client.remoteAddress.address;
    debugPrint('[DirectCast] Incoming connection from $clientIp');

    try {
      client.setOption(SocketOption.tcpNoDelay, true);
    } catch (_) {}

    if (_activeClient != null) {
      disconnectActiveClient(notify: false);
    }

    _activeClient = client;
    _pendingPreBuffer.clear();
    _pendingPreBufferBytes = 0;
    _bytesInWindow = 0;
    _lastBitrateTick = DateTime.now();

    final handshakeBuf = <int>[];
    bool handshakeDone = false;

    _bitrateTimer?.cancel();
    _bitrateTimer = Timer.periodic(const Duration(milliseconds: 1000), (_) {
      final now = DateTime.now();
      final elapsedMs = now.difference(_lastBitrateTick).inMilliseconds;
      if (elapsedMs > 0) {
        final mbps = (_bytesInWindow * 8.0) / (elapsedMs * 1000.0);
        _bytesInWindow = 0;
        _lastBitrateTick = now;
        onBitrateUpdated(mbps);
      }
    });

    _clientSub = client.listen(
      (Uint8List data) {
        if (!handshakeDone) {
          final nlIdx = data.indexOf(0x0A);
          if (nlIdx == -1) {
            handshakeBuf.addAll(data);
            if (handshakeBuf.length > 8192) {
              disconnectActiveClient();
            }
            return;
          }
          handshakeBuf.addAll(data.sublist(0, nlIdx));
          handshakeDone = true;

          final line = utf8.decode(handshakeBuf, allowMalformed: true).trim();
          handshakeBuf.clear();

          String deviceName = 'Android ($clientIp)';
          int width = 1920;
          int height = 1080;
          int fps = 60;
          String codec = 'H.264';
          bool hasAudio = false;

          try {
            final map = jsonDecode(line) as Map<String, dynamic>;
            if (map['device'] is String && (map['device'] as String).trim().isNotEmpty) {
              deviceName = (map['device'] as String).trim();
            }
            if (map['width'] is num) width = (map['width'] as num).toInt();
            if (map['height'] is num) height = (map['height'] as num).toInt();
            if (map['fps'] is num) fps = (map['fps'] as num).toInt();
            if (map['codec'] is String) {
              final raw = (map['codec'] as String).toLowerCase();
              codec = (raw.contains('hevc') || raw.contains('265')) ? 'H.265' : 'H.264';
            }
            if (map['audio'] is bool) hasAudio = map['audio'] as bool;
          } catch (e) {
            debugPrint('[DirectCast] Invalid handshake JSON: $e');
          }

          final bridgePort = _httpBridgeServer?.port ?? 0;
          final streamUrl =
              'http://127.0.0.1:$bridgePort/live.ts?t=${DateTime.now().millisecondsSinceEpoch}';

          if (nlIdx + 1 < data.length) {
            _forwardTsPayload(Uint8List.sublistView(data, nlIdx + 1));
          }

          onProtocolEvent('Matcast Direct Connected', {
            'device': deviceName,
            'ip': clientIp,
            'resolution': '${width}x$height',
            'fps': fps,
            'codec': codec,
            'audio': hasAudio,
          });

          onSessionStarted(DirectCastSessionInfo(
            deviceName: deviceName,
            clientIp: clientIp,
            width: width,
            height: height,
            fps: fps,
            codec: codec,
            hasAudio: hasAudio,
            streamUrl: streamUrl,
          ));
        } else {
          _forwardTsPayload(data);
        }
      },
      onError: (e) {
        debugPrint('[DirectCast] Client socket error: $e');
        if (identical(_activeClient, client)) {
          disconnectActiveClient();
        }
      },
      onDone: () {
        debugPrint('[DirectCast] Client disconnected: $clientIp');
        if (identical(_activeClient, client)) {
          disconnectActiveClient();
        }
      },
      cancelOnError: true,
    );
  }

  void _forwardTsPayload(Uint8List payload) {
    if (payload.isEmpty) return;
    _bytesInWindow += payload.length;

    final consumer = _activeBridgeConsumer;
    if (consumer != null) {
      try {
        consumer.add(payload);
      } catch (_) {
        _activeBridgeConsumer = null;
      }
    } else {
      if (_pendingPreBufferBytes + payload.length <= _maxPreBufferBytes) {
        _pendingPreBuffer.add(Uint8List.fromList(payload));
        _pendingPreBufferBytes += payload.length;
      } else {
        _pendingPreBuffer.clear();
        _pendingPreBufferBytes = 0;
      }
    }
  }

  void disconnectActiveClient({bool notify = true}) {
    final client = _activeClient;
    final ip = client?.remoteAddress.address ?? '';
    _activeClient = null;

    _bitrateTimer?.cancel();
    _bitrateTimer = null;
    _clientSub?.cancel();
    _clientSub = null;

    if (client != null) {
      try {
        client.destroy();
      } catch (_) {}
    }

    final consumer = _activeBridgeConsumer;
    _activeBridgeConsumer = null;
    if (consumer != null) {
      try {
        consumer.destroy();
      } catch (_) {}
    }

    _pendingPreBuffer.clear();
    _pendingPreBufferBytes = 0;
    _bytesInWindow = 0;

    if (notify && ip.isNotEmpty) {
      onSessionEnded(ip);
    }
  }

  Future<void> stop() async {
    disconnectActiveClient(notify: false);
    try {
      await _tcpServer?.close();
    } catch (_) {}
    _tcpServer = null;

    try {
      await _httpBridgeServer?.close();
    } catch (_) {}
    _httpBridgeServer = null;

    try {
      _udpDiscovery?.close();
    } catch (_) {}
    _udpDiscovery = null;
  }
}
