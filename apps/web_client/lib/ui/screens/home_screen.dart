import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../controllers/file_transfer_controller.dart';
import '../../core/constants/app_config.dart';
import '../../core/theme/yon_theme.dart';
import '../../models/file_transfer_state.dart';
import '../../models/peer_device.dart';
import '../../models/picked_file.dart';
import '../../services/app_log_service.dart';
import '../../services/file_stream_helper.dart';
import '../../services/local_signaling_host.dart';
import '../../services/lan_discovery.dart';
import '../../services/device_name_service.dart';
import '../../services/file_picker_options.dart';
import '../../services/signaling_service.dart';
import '../../services/webrtc_service.dart';
import '../widgets/home_header.dart';
import '../widgets/log_viewer_dialog.dart';
import '../widgets/pin_room_card.dart';
import '../widgets/peer_os_badge.dart';
import '../widgets/transfer_sheet.dart';
import '../widgets/transfer_history_card.dart';
import '../widgets/transfer_status_panel.dart';
import 'connection_screen.dart';
import 'qr_scanner_screen.dart';
import 'radar_screen.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({
    super.key,
    required this.themeMode,
    required this.onToggleTheme,
  });

  final ThemeMode themeMode;
  final VoidCallback onToggleTheme;

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  late final SignalingService _signaling;
  late final WebRtcService _webrtc;
  late final FileTransferController _fileTransfers;
  final LocalSignalingHost _localHost = LocalSignalingHost();
  final LanDiscoveryService _lanDiscovery = LanDiscoveryService();
  late final String _onlineSignalingUrl;

  final List<StreamSubscription<dynamic>> _subs = [];

  SignalingStatus _status = SignalingStatus.disconnected;
  String? _peerId;

  final Map<String, PeerDevice> _lanPeers = {};
  final Map<String, PeerDevice> _pinPeers = {};
  final Map<String, PeerDevice> _mdnsPeers = {};
  final Map<String, Future<void>> _pinConnectionAttempts = {};

  String _myName = 'ອຸປະກອນຂອງຂ້ອຍ';
  PeerDeviceType _myDeviceType = PeerDeviceType.desktop;
  bool _deviceTypeResolved = false;
  bool _localHostRunning = false;
  bool _usingLocalSignaling = false;
  List<String> _localHostAddresses = const [];

  String _ownPin = _randomPin();
  String? _joinedPin;
  String? _connectingPin;
  PeerDevice? _connectingPeer;
  String _connectingStatusMessage = 'ກຳລັງກວດສອບລະຫັດ PIN...';
  Timer? _connectingTimeoutTimer;

  final Set<String> _connectedPeerIds = {};
  final Map<String, String> _connectionRoutes = {};
  final Set<String> _knownCompletedTransfers = {};
  String? _activePeerId;
  String? _pairedPeerId;
  bool _transferSheetOpen = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _onlineSignalingUrl = AppConfig.signalingUrl;
    _signaling = SignalingService()..joinPin(_ownPin);
    _webrtc = WebRtcService(_signaling);
    _fileTransfers = FileTransferController(
      webrtc: _webrtc,
      peerName: _peerName,
      onIncomingText: _showIncomingText,
    )..addListener(_onTransferStateChanged);
    _loadPrefs();
    _bindStreams();
    _signaling.connect();
    unawaited(
      _lanDiscovery.start(
        onPeerFound: (peer) {
          if (!mounted || peer.id == _peerId) return;
          setState(() => _mdnsPeers[peer.id] = peer);
        },
        onPeerLost: (peerId) {
          if (!mounted) return;
          setState(() => _mdnsPeers.remove(peerId));
        },
      ),
    );
  }

  Future<void> _loadPrefs() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString('device_name')?.trim();
    final deviceName = await DeviceNameService.getDefaultName();
    const oldFallbackName = 'ອຸປະກອນຂອງຂ້ອຍ';
    final name = saved != null && saved.isNotEmpty && saved != oldFallbackName
        ? saved
        : deviceName;
    if (!mounted) return;
    setState(() => _myName = name);
    // Cache the saved name even if the WebSocket has not registered yet.
    _signaling.register(_myName, _myDeviceType, _myOperatingSystem);
    if (_peerId case final id?) unawaited(_publishLocalPresence(id));
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_deviceTypeResolved) return;
    _deviceTypeResolved = true;
    _myDeviceType = _detectDeviceType();
    _signaling.register(_myName, _myDeviceType, _myOperatingSystem);
  }

  PeerDeviceType _detectDeviceType() {
    final size = MediaQuery.sizeOf(context);
    switch (defaultTargetPlatform) {
      case TargetPlatform.android:
      case TargetPlatform.iOS:
        return size.shortestSide < 600
            ? PeerDeviceType.mobile
            : PeerDeviceType.tablet;
      case TargetPlatform.macOS:
      case TargetPlatform.windows:
      case TargetPlatform.linux:
        return PeerDeviceType.desktop;
      case TargetPlatform.fuchsia:
        if (size.width < 600) return PeerDeviceType.mobile;
        if (size.width < 1100) return PeerDeviceType.tablet;
        return PeerDeviceType.desktop;
    }
  }

  PeerOperatingSystem get _myOperatingSystem =>
      PeerDevice.fromTargetPlatform(defaultTargetPlatform);

  void _bindStreams() {
    _subs.add(
      _signaling.statusStream.listen((status) {
        if (!mounted) return;
        setState(() {
          _status = status;
          if (status == SignalingStatus.disconnected) {
            _peerId = null;
            _lanPeers.clear();
            _pinPeers.clear();
            unawaited(_lanDiscovery.unpublish());
          }
        });
      }),
    );

    _subs.add(
      _signaling.registeredStream.listen((id) {
        if (!mounted) return;
        setState(() => _peerId = id);
        unawaited(_publishLocalPresence(id));
      }),
    );

    _subs.add(
      _signaling.errorStream.listen((code) {
        if (!mounted) return;
        if (code == 'pin_rate_limited') {
          _cancelPinConnection(showMessage: false);
          _snack('ລອງເຂົ້າຫ້ອງຫຼາຍເກີນໄປ ກະລຸນາລໍຖ້າ 1 ນາທີ');
        } else if (code == 'invalid_pin') {
          _cancelPinConnection(showMessage: false);
          _snack('ລະຫັດ PIN ບໍ່ຖືກຕ້ອງ');
        }
      }),
    );

    _subs.add(
      _signaling.peersStream.listen((event) {
        if (!mounted) return;
        final currentPin = _joinedPin ?? _ownPin;
        setState(() {
          if (event.scope == PeerScope.lan) {
            _lanPeers
              ..clear()
              ..addEntries(
                event.peers
                    .where((p) => p.id != _peerId)
                    .map((p) => MapEntry(p.id, p)),
              );
          } else {
            // Ignore delayed updates from a PIN room the user has already left.
            if (event.pin != currentPin) return;
            _pinPeers
              ..clear()
              ..addEntries(
                event.peers
                    .where((p) => p.id != _peerId)
                    .map((p) => MapEntry(p.id, p)),
              );
          }
        });
        final pinRoomPeers = event.peers
            .where((peer) => peer.id != _peerId)
            .toList(growable: false);
        if (event.scope == PeerScope.pin &&
            event.pin == currentPin &&
            pinRoomPeers.isNotEmpty) {
          final target = pinRoomPeers.first;
          // ປ້ອງກັນ WebRTC Glare / Collision:
          // ສະເພາະອຸປະກອນທີ່ກຳລັງປ້ອນ PIN ເພື່ອເຊື່ອມຕໍ່ (_connectingPin != null)
          // ເທົ່ານັ້ນທີ່ຈະເປັນ Initiator ສ້າງ WebRTC Offer.
          // ອຸປະກອນເຈົ້າຂອງຫ້ອງ (_connectingPin == null) ຈະລໍຖ້າຮັບ Offer ໂດຍບໍ່ຍິງຊ້ອນ.
          if (_connectingPin != null) {
            if (_connectingPeer == null) {
              setState(() {
                _connectingPeer = target;
                _connectingStatusMessage =
                    'ພົບ ${target.name} ແລ້ວ! ກຳລັງສ້າງການເຊື່ອມຕໍ່ P2P...';
              });
            }
            unawaited(_connectToPinPeer(target));
          } else if (_pairedPeerId != null && !_hasActiveConnection) {
            final pairedTarget =
                pinRoomPeers.where((p) => p.id == _pairedPeerId).firstOrNull ??
                (pinRoomPeers.length == 1 ? pinRoomPeers.first : null);
            if (pairedTarget != null) {
              if (_webrtc.isOpen(pairedTarget.id)) {
                _setActiveConnectedPeer(pairedTarget.id);
              } else {
                unawaited(_connectToPinPeer(pairedTarget));
              }
            }
          }
        }
      }),
    );

    _subs.add(
      _webrtc.channelStates.listen((event) {
        if (!mounted) return;
        setState(() {
          if (event.isOpen) {
            _connectedPeerIds.add(event.peerId);
            _activePeerId ??= event.peerId;
            _pairedPeerId ??= event.peerId;
            if (_connectingPin != null) {
              _connectingPin = null;
              _connectingPeer = null;
              _connectingTimeoutTimer?.cancel();
              _connectingTimeoutTimer = null;
            }
          } else {
            _connectedPeerIds.remove(event.peerId);
            _connectionRoutes.remove(event.peerId);
            if (_activePeerId == event.peerId) _activePeerId = null;
            _fileTransfers.onPeerDisconnected(event.peerId);
          }
        });
      }),
    );

    _subs.add(
      _webrtc.routeStates.listen((event) {
        if (!mounted) return;
        setState(() => _connectionRoutes[event.peerId] = event.route);
      }),
    );

    _subs.add(
      _webrtc.disconnects.listen((peerId) {
        if (_pairedPeerId == peerId) _pairedPeerId = null;
        _fileTransfers.onPeerDisconnected(peerId);
        _changePin(showMessage: false);
      }),
    );
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _onAppResumed();
    }
  }

  void _onAppResumed() {
    if (!mounted) return;
    if (!_signaling.isConnected && _status != SignalingStatus.connecting) {
      unawaited(_signaling.connect());
    }
    _tryRestorePairedConnection();
  }

  void _tryRestorePairedConnection() {
    final pairedId = _pairedPeerId;
    if (!mounted ||
        pairedId == null ||
        _hasActiveConnection ||
        _connectingPin != null) {
      return;
    }
    if (_webrtc.isOpen(pairedId)) {
      _setActiveConnectedPeer(pairedId);
      return;
    }
    if (_signaling.isConnected && _pinPeers.isNotEmpty) {
      final target =
          _pinPeers[pairedId] ??
          (_pinPeers.length == 1 ? _pinPeers.values.first : null);
      if (target != null) {
        unawaited(_connectToPinPeer(target));
      }
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _connectingTimeoutTimer?.cancel();
    _connectingTimeoutTimer = null;
    for (final sub in _subs) {
      sub.cancel();
    }
    _fileTransfers.dispose();
    unawaited(_lanDiscovery.dispose());
    _webrtc.dispose();
    _signaling.dispose();
    _localHost.stop();
    super.dispose();
  }

  void _onTransferStateChanged() {
    final completedIds = _fileTransfers.transfers
        .where((transfer) => transfer.status == TransferStatus.completed)
        .map((transfer) => transfer.id)
        .toSet();
    final completedNewTransfer = completedIds.any(
      (id) => !_knownCompletedTransfers.contains(id),
    );
    if (completedNewTransfer) {
      HapticFeedback.lightImpact();
    }
    _knownCompletedTransfers.addAll(completedIds);
    final hasActiveTransfers = _fileTransfers.transfers.any(
      (transfer) => transfer.isActive,
    );

    if (mounted &&
        _transferSheetOpen &&
        completedNewTransfer &&
        !hasActiveTransfers) {
      _transferSheetOpen = false;
      Navigator.of(context).pop();
    }
    if (mounted) setState(() {});
  }

  /* ------------------------------- Peers ------------------------------- */

  List<PeerDevice> get _peers {
    final merged = <String, PeerDevice>{};
    for (final p in _lanPeers.values) {
      merged[p.id] = p;
    }
    for (final p in _pinPeers.values) {
      merged[p.id] = p;
    }
    for (final p in _mdnsPeers.values) {
      merged[p.id] = p;
    }
    return PeerDevice.disambiguateNames(merged.values);
  }

  Future<void> _publishLocalPresence(String peerId) => _lanDiscovery.publish(
    peerId: peerId,
    name: _myName,
    deviceType: _myDeviceType,
    operatingSystem: _myOperatingSystem,
  );

  String _peerName(String peerId) {
    for (final p in _peers) {
      if (p.id == peerId) return p.name;
    }
    return 'YonFile';
  }

  static String _randomPin() {
    final random = math.Random.secure();
    return List.generate(6, (_) => random.nextInt(10)).join();
  }

  PeerDevice get _selfDevice => PeerDevice(
    id: _peerId ?? 'self',
    name: _myName,
    deviceType: _myDeviceType,
    operatingSystem: _myOperatingSystem,
    scope: PeerScope.lan,
  );

  PeerDevice? get _activePeer {
    final id = _activePeerId;
    if (id == null) return null;
    for (final peer in _peers) {
      if (peer.id == id) return peer;
    }
    // Keep the connection screen available if signaling removes the peer from
    // its current room while the already-open data channel is still alive.
    if (!_connectedPeerIds.contains(id)) return null;
    return PeerDevice(
      id: id,
      name: 'YonFile',
      deviceType: PeerDeviceType.desktop,
      operatingSystem: PeerOperatingSystem.unknown,
      scope: PeerScope.lan,
    );
  }

  bool get _hasActiveConnection {
    final peer = _activePeer;
    return peer != null && _connectedPeerIds.contains(peer.id);
  }

  /* --------------------------- File sending ---------------------------- */

  bool _hasPinAccess(PeerDevice peer) =>
      peer.scope == PeerScope.pin ||
      _pinPeers.containsKey(peer.id) ||
      // An open data channel means this peer has already completed the PIN
      // handshake, even when its current discovery metadata is LAN-scoped.
      _webrtc.isOpen(peer.id);

  Future<void> _pickAndSend(PeerDevice peer) async {
    final pinWasAlreadyJoined = _hasPinAccess(peer);
    if (!await _ensurePinAccess(peer)) return;
    if (!pinWasAlreadyJoined) {
      await _connectToPinPeer(peer);
      if (!_webrtc.isOpen(peer.id)) return;
    }
    try {
      final files = await FilePicker.pickFiles(
        webOptions: lazyFilePickerOptions,
      );
      if (files.isEmpty) return;
      final picked = <PickedFile>[];
      var totalBytes = 0;
      for (final f in files) {
        final size = f.lengthSync() ?? await f.length();
        if (size == null || size < 0) {
          _snack('ອ່ານຂະໜາດໄຟລ໌ ${f.name} ບໍ່ໄດ້');
          return;
        }
        if (totalBytes + size > AppConfig.maxFileSizeBytes) {
          _snack('ຂະໜາດລວມຂອງໄຟລ໌ເກີນຂີດຈຳກັດ ${AppConfig.maxFileSizeLabel}');
          return;
        }
        if (size > AppConfig.maxFileSizeBytes) {
          _snack('ຂະໜາດລວມຂອງໄຟລ໌ເກີນຂີດຈຳກັດ ${AppConfig.maxFileSizeLabel}');
          return;
        }
        totalBytes += size;
        picked.add(
          PickedFile(
            name: f.name,
            size: size,
            readStream: FileStreamHelper.streamFile(f, size),
            mimeType: _guessMime(f.name),
          ),
        );
      }
      await _sendFiles(peer, picked);
    } catch (error) {
      _snack('ເລືອກໄຟລ໌ບໍ່ສຳເລັດ: $error');
    }
  }

  Future<void> _sendDroppedFiles(
    List<PickedFile> files,
    PeerDevice? target,
  ) async {
    if (files.isEmpty) return;
    if (_peers.isEmpty) {
      _snack('ຍັງບໍ່ມີອຸປະກອນໃນເຄືອຂ່າຍ');
      return;
    }
    var peer = target;
    if (peer == null) {
      if (_peers.length == 1) {
        peer = _peers.first;
      } else {
        peer = await _choosePeerDialog();
        if (peer == null) return;
      }
    }
    await _sendFiles(peer, files);
  }

  Future<void> _sendFiles(PeerDevice peer, List<PickedFile> files) async {
    if (files.fold<int>(0, (sum, file) => sum + file.size) >
        AppConfig.maxFileSizeBytes) {
      _snack('ຂະໜາດລວມຂອງໄຟລ໌ເກີນຂີດຈຳກັດ ${AppConfig.maxFileSizeLabel}');
      return;
    }
    if (!await _ensurePinAccess(peer)) return;
    try {
      if (!_webrtc.isOpen(peer.id)) {
        await _webrtc.connect(peer.id);
        await _webrtc.waitUntilOpen(peer.id);
      }
      if (mounted) {
        setState(() {
          _activePeerId = peer.id;
          _pairedPeerId = peer.id;
        });
      }
    } catch (error) {
      await _webrtc.closeSession(peer.id);
      _snack(_connectionFailureMessage(peer.name));
      debugPrint('connect error: $error');
      return;
    }
    await _fileTransfers.sendFiles(peer, files);
  }

  Future<bool> _ensurePinAccess(PeerDevice peer) async {
    if (_hasPinAccess(peer)) return true;

    var enteredPin = '';
    final pin = await showDialog<String>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) => AlertDialog(
          title: Text('ປ້ອນລະຫັດຜ່ານ (PIN) ຂອງ ${peer.name}'),
          content: TextField(
            autofocus: true,
            keyboardType: TextInputType.number,
            maxLength: 6,
            inputFormatters: [FilteringTextInputFormatter.digitsOnly],
            decoration: const InputDecoration(
              hintText: 'ລະຫັດ PIN 6 ຕົວເລກ',
              counterText: '',
            ),
            onChanged: (value) =>
                setDialogState(() => enteredPin = value.trim()),
            onSubmitted: (value) {
              final trimmed = value.trim();
              if (trimmed.length == 6) {
                Navigator.pop(dialogContext, trimmed);
              }
            },
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('ຍົກເລີກ'),
            ),
            ElevatedButton(
              onPressed: enteredPin.length == 6
                  ? () => Navigator.pop(dialogContext, enteredPin)
                  : null,
              child: const Text('ຕົກລົງ'),
            ),
          ],
        ),
      ),
    );
    if (!mounted || pin == null) return false;
    if (!RegExp(r'^\d{6}$').hasMatch(pin)) {
      _snack('PIN ຕ້ອງມີ 6 ໂຕເລກ');
      return false;
    }

    if (!_signaling.isConnected) {
      _snack('ຍັງບໍ່ເຊື່ອມຕໍ່ server ຈຶ່ງກວດ PIN ບໍ່ໄດ້');
      return false;
    }

    _joinPin(pin, targetPeer: peer);
    final deadline = DateTime.now().add(const Duration(seconds: 14));
    while (mounted && DateTime.now().isBefore(deadline)) {
      if (_webrtc.isOpen(peer.id)) {
        _setActiveConnectedPeer(peer.id);
        _snack('ເຊື່ອມຕໍ່ ${peer.name} ສຳເລັດແລ້ວ');
        return true;
      }
      if (_connectingPin == null) {
        // ຜູ້ໃຊ້ກົດຍົກເລີກການເຊື່ອມຕໍ່
        return false;
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    if (mounted && _webrtc.isOpen(peer.id)) {
      _setActiveConnectedPeer(peer.id);
      _snack('ເຊື່ອມຕໍ່ ${peer.name} ສຳເລັດແລ້ວ');
      return true;
    }
    if (mounted && _connectingPin != null) {
      _cancelPinConnection(showMessage: false);
      _snack('PIN ບໍ່ຖືກຕ້ອງ ຫຼື ${peer.name} ບໍ່ໄດ້ເຂົ້າຫ້ອງ PIN ນີ້');
    }
    return false;
  }

  /* ------------------------------- Actions ----------------------------- */

  void _joinPin(String pin, {PeerDevice? targetPeer}) {
    _connectingTimeoutTimer?.cancel();
    AppLogService.instance.info(
      'ເລີ່ມຕົ້ນເຊື່ອມຕໍ່ຜ່ານລະຫັດ PIN: ${_formatPin(pin)}${targetPeer != null ? " ຫາ ${targetPeer.name}" : ""}',
      tag: 'PIN',
    );
    setState(() {
      _connectingPin = pin;
      _connectingPeer = targetPeer;
      _connectingStatusMessage = targetPeer != null
          ? 'ກຳລັງກວດສອບ PIN ແລະ ເຊື່ອມຕໍ່ຫາ ${targetPeer.name}...'
          : 'ກຳລັງກວດສອບລະຫັດ PIN: ${_formatPin(pin)}...';
      _joinedPin = pin;
      _pinPeers.clear();
    });

    _signaling.joinPin(pin);

    if (targetPeer != null) {
      unawaited(_connectToPinPeer(targetPeer));
    }

    // Timeout 15 ວິນາທີ ຖ້າບໍ່ພົບອຸປະກອນ ຫຼື ເຊື່ອມຕໍ່ບໍ່ໄດ້
    _connectingTimeoutTimer = Timer(const Duration(seconds: 15), () {
      if (!mounted || _connectingPin == null) return;
      final targetName = _connectingPeer?.name;
      AppLogService.instance.warn(
        'ໝົດເວລາການເຊື່ອມຕໍ່ PIN: ${_formatPin(pin)}',
        tag: 'PIN',
      );
      _cancelPinConnection(showMessage: false);
      _snack(
        targetName != null
            ? 'ໝົດເວລາ: ບໍ່ສາມາດເຊື່ອມຕໍ່ກັບ $targetName ໄດ້'
            : 'ໝົດເວລາ: ບໍ່ພົບອຸປະກອນໃນລະຫັດ PIN ນີ້ ຫຼື ລະຫັດບໍ່ຖືກຕ້ອງ',
      );
    });
  }

  void _cancelPinConnection({bool showMessage = true}) {
    _connectingTimeoutTimer?.cancel();
    _connectingTimeoutTimer = null;
    final previousPin = _ownPin;
    _signaling.joinPin(previousPin);
    setState(() {
      _connectingPin = null;
      _connectingPeer = null;
      _joinedPin = null;
      _pinPeers.clear();
    });
    if (showMessage) {
      _snack('ຍົກເລີກການເຊື່ອມຕໍ່ແລ້ວ');
    }
  }

  static String _formatPin(String pin) {
    if (pin.length == 6) {
      return '${pin.substring(0, 3)} - ${pin.substring(3)}';
    }
    return pin;
  }

  Future<void> _connectToPinPeer(PeerDevice peer) async {
    final ongoing = _pinConnectionAttempts[peer.id];
    if (ongoing != null) {
      await ongoing;
      return;
    }

    final attempt = _openPinPeer(peer);
    _pinConnectionAttempts[peer.id] = attempt;
    try {
      await attempt;
    } finally {
      if (identical(_pinConnectionAttempts[peer.id], attempt)) {
        _pinConnectionAttempts.remove(peer.id);
      }
    }
  }

  Future<void> _openPinPeer(PeerDevice peer) async {
    try {
      if (!_webrtc.isOpen(peer.id)) {
        if (mounted && _connectingPin != null) {
          setState(() {
            _connectingPeer = peer;
            _connectingStatusMessage =
                'ພົບ ${peer.name} ແລ້ວ! ກຳລັງສ້າງການເຊື່ອມຕໍ່ P2P...';
          });
        }
        await _webrtc.connect(peer.id);
        await _webrtc.waitUntilOpen(peer.id);
      }
      if (!mounted || !_webrtc.isOpen(peer.id)) return;
      AppLogService.instance.success(
        'ເຊື່ອມຕໍ່ຫາ ${peer.name} (${peer.id}) ສຳເລັດແລ້ວ',
        tag: 'PIN',
      );
      _setActiveConnectedPeer(peer.id);
    } catch (error) {
      debugPrint('PIN peer connection failed (${peer.id}): $error');
      AppLogService.instance.error(
        'ເຊື່ອມຕໍ່ກັບ ${peer.name} ບໍ່ສຳເລັດ: $error',
        tag: 'PIN',
      );
      if (mounted) {
        if (_connectingPin != null) {
          _cancelPinConnection(showMessage: false);
        }
        _snack(_connectionFailureMessage(peer.name));
      }
    }
  }

  String _connectionFailureMessage(String peerName) =>
      'ເຊື່ອມຕໍ່ $peerName ບໍ່ສຳເລັດ. ກວດອິນເຕີເນັດຂອງທັງສອງເຄື່ອງ; '
      'ຖ້າຢູ່ຄົນລະເຄືອຂ່າຍ ໃຫ້ກວດວ່າ server ມີ TURN relay ແລະເປີດ firewall ຄົບ.';

  void _setActiveConnectedPeer(String peerId) {
    if (!mounted) return;
    setState(() {
      _connectedPeerIds.add(peerId);
      _activePeerId = peerId;
      _pairedPeerId = peerId;
      _connectingPin = null;
      _connectingPeer = null;
      _connectingTimeoutTimer?.cancel();
      _connectingTimeoutTimer = null;
    });
  }

  void _leavePin() {
    _cancelPinConnection(showMessage: false);
    _changePin(showMessage: false);
  }

  void _changePin({bool showMessage = true}) {
    _cancelPinConnection(showMessage: false);
    _signaling.leavePin();
    final nextPin = _randomPin();
    _signaling.joinPin(nextPin);
    setState(() {
      _joinedPin = null;
      _pairedPeerId = null;
      _pinPeers.clear();
      _ownPin = nextPin;
    });
    if (showMessage) _snack('ປ່ຽນ PIN ໃໝ່ແລ້ວ');
  }

  Future<void> _editName() async {
    final controller = TextEditingController(text: _myName);
    final result = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('ຕັ້ງຊື່ອຸປະກອນ'),
        content: TextField(
          controller: controller,
          autofocus: true,
          decoration: const InputDecoration(hintText: 'ເຊັ່ນ: iPhone ຂອງຂ້ອຍ'),
          onSubmitted: (value) => Navigator.pop(context, value),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('ຍົກເລີກ'),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(context, controller.text),
            child: const Text('ບັນທຶກ'),
          ),
        ],
      ),
    );
    if (result == null) return;
    final name = result.trim();
    if (name.isEmpty) return;
    setState(() => _myName = name);
    _signaling.updateName(name);
    if (_peerId case final id?) unawaited(_publishLocalPresence(id));
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('device_name', name);
  }

  Future<void> _sendTextMessage(PeerDevice peer) async {
    if (!await _ensurePinAccess(peer)) return;
    try {
      if (!_webrtc.isOpen(peer.id)) {
        await _webrtc.connect(peer.id);
        await _webrtc.waitUntilOpen(peer.id);
      }
    } catch (_) {
      _snack('ເຊື່ອມຕໍ່ກັບ ${peer.name} ບໍ່ສຳເລັດ');
      return;
    }
    if (!mounted) return;
    final controller = TextEditingController();
    final text = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('ສົ່ງຂໍ້ຄວາມຫາ ${peer.name}'),
        content: TextField(
          controller: controller,
          autofocus: true,
          maxLines: 4,
          decoration: InputDecoration(
            hintText: 'ພິມຂໍ້ຄວາມ ຫຼື ລິ້ງ...',
            suffixIcon: IconButton(
              icon: const Icon(Icons.paste_rounded, size: 20),
              tooltip: 'ວາງຈາກ Clipboard',
              onPressed: () async {
                final data = await Clipboard.getData(Clipboard.kTextPlain);
                if (data?.text != null && data!.text!.isNotEmpty) {
                  controller.text = data.text!;
                }
              },
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('ຍົກເລີກ'),
          ),
          ElevatedButton.icon(
            icon: const Icon(Icons.send_rounded, size: 16),
            onPressed: () => Navigator.pop(context, controller.text),
            label: const Text('ສົ່ງ'),
          ),
        ],
      ),
    );
    if (text == null || text.trim().isEmpty) return;
    await _webrtc.sendText(
      peer.id,
      jsonEncode({'type': 'text', 'text': text.trim()}),
    );
    _snack('ສົ່ງແລ້ວ');
  }

  Future<void> _openScanner() async {
    final pin = await Navigator.of(
      context,
    ).push<String>(MaterialPageRoute(builder: (_) => const QrScannerScreen()));
    if (pin != null && pin.length == 6) _joinPin(pin);
  }

  void _openTransferSheet() {
    if (!mounted) return;
    _knownCompletedTransfers.addAll(
      _fileTransfers.transfers
          .where((transfer) => transfer.status == TransferStatus.completed)
          .map((transfer) => transfer.id),
    );
    _transferSheetOpen = true;
    TransferSheet.show(
      context,
      transfers: _fileTransfers.transfers,
      revision: _fileTransfers.revision,
      onCancel: _fileTransfers.cancelTransfer,
      onClearCompleted: () {
        _fileTransfers.clearCompleted();
        Navigator.pop(context);
      },
    ).whenComplete(() => _transferSheetOpen = false);
  }

  Future<void> _disconnectActivePeer() async {
    final peerId = _activePeerId;
    if (peerId == null) return;
    _pairedPeerId = null;
    _fileTransfers.onPeerDisconnected(peerId);
    await _webrtc.disconnectPeer(peerId);
    if (!mounted) return;
    _changePin(showMessage: false);
  }

  /* ------------------------------- Helpers ----------------------------- */

  Future<PeerDevice?> _choosePeerDialog() async {
    if (!mounted) return null;
    return showDialog<PeerDevice>(
      context: context,
      builder: (context) => SimpleDialog(
        title: const Text('ເລືອກອຸປະກອນປາຍທາງ'),
        children: _peers
            .map(
              (peer) => SimpleDialogOption(
                onPressed: () => Navigator.pop(context, peer),
                child: Row(
                  children: [
                    Icon(peer.icon, color: YonTheme.yonOrange),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            peer.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                          const SizedBox(height: 3),
                          Row(
                            children: [
                              Text(
                                peer.typeLabel,
                                style: const TextStyle(
                                  fontSize: 11,
                                  color: Colors.grey,
                                ),
                              ),
                              const SizedBox(width: 8),
                              PeerOsBadge(peer: peer, compact: true),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            )
            .toList(),
      ),
    );
  }

  void _showIncomingText(String peerId, String text) {
    if (!mounted) return;
    HapticFeedback.lightImpact();
    showDialog<void>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('ຂໍ້ຄວາມຈາກ ${_peerName(peerId)}'),
        content: SelectableText(text),
        actions: [
          TextButton.icon(
            icon: const Icon(Icons.copy_rounded, size: 18),
            label: const Text('ກັອບປີ້'),
            onPressed: () {
              Clipboard.setData(ClipboardData(text: text));
              Navigator.pop(context);
              _snack('ກັອບປີ້ຂໍ້ຄວາມແລ້ວ');
            },
          ),
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('ປິດ'),
          ),
        ],
      ),
    );
  }

  void _snack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  String _guessMime(String name) {
    final ext = name.split('.').last.toLowerCase();
    switch (ext) {
      case 'png':
        return 'image/png';
      case 'jpg':
      case 'jpeg':
        return 'image/jpeg';
      case 'pdf':
        return 'application/pdf';
      case 'mp4':
        return 'video/mp4';
      case 'zip':
        return 'application/zip';
      default:
        return 'application/octet-stream';
    }
  }

  Future<void> _showOfflineOptions() async {
    final signalingLabel = switch (_status) {
      SignalingStatus.connected => 'Signaling: ເຊື່ອມຕໍ່ແລ້ວ',
      SignalingStatus.connecting => 'Signaling: ກຳລັງເຊື່ອມຕໍ່',
      SignalingStatus.disconnected => 'Signaling: ຂາດການເຊື່ອມຕໍ່',
    };
    final signalingColor = switch (_status) {
      SignalingStatus.connected => YonTheme.emeraldGreen,
      SignalingStatus.connecting => YonTheme.amberGold,
      SignalingStatus.disconnected => YonTheme.roseRed,
    };
    final action = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('ໃຊ້ງານ offline ໃນ LAN'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.surface,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(
                  color: kIsWeb
                      ? YonTheme.amberGold.withValues(alpha: 0.45)
                      : YonTheme.emeraldGreen.withValues(alpha: 0.4),
                ),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    kIsWeb ? Icons.language_rounded : Icons.devices_rounded,
                    color: kIsWeb ? YonTheme.amberGold : YonTheme.emeraldGreen,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          kIsWeb ? 'Web App' : 'YonFile App',
                          style: const TextStyle(fontWeight: FontWeight.w700),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          kIsWeb
                              ? 'Browser ບໍ່ສາມາດເປີດ LAN host ໄດ້'
                              : _localHostRunning
                              ? 'Host ກຳລັງເປີດ: ${_localHostAddresses.map((ip) => '$ip:3001').join(', ')}'
                              : _usingLocalSignaling
                              ? 'ກຳລັງໃຊ້ Offline LAN host'
                              : 'ກຳລັງໃຊ້ Online signaling',
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                        const SizedBox(height: 3),
                        Text(
                          signalingLabel,
                          style: Theme.of(context).textTheme.bodySmall
                              ?.copyWith(color: signalingColor),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
            Text(
              kIsWeb
                  ? 'ໃຫ້ເປີດ YonFile App ໃນ Android, macOS ຫຼື Windows ເພື່ອເປັນ host; Web ສາມາດເຂົ້າຫາ host ໃນ LAN ໄດ້ຕາມສິດຂອງ browser.'
                  : 'ອຸປະກອນທີ່ເຂົ້າຫາ host ຕ້ອງຢູ່ໃນ Wi-Fi/LAN ດຽວກັນ.',
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('ປິດ'),
          ),
          if (_usingLocalSignaling)
            TextButton(
              onPressed: () => Navigator.pop(dialogContext, 'online'),
              child: const Text('ກັບໄປໂໝດອອນລາຍ'),
            ),
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, 'join'),
            child: const Text('ເຂົ້າດ້ວຍ IP'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, 'host'),
            child: Text(
              _localHostRunning
                  ? 'ສະແດງ IP'
                  : kIsWeb
                  ? 'ກວດສອບການເປີດ host'
                  : 'ເປີດ host ໃນເຄື່ອງນີ້',
            ),
          ),
        ],
      ),
    );
    if (!mounted || action == null) return;
    if (action == 'host') {
      await _startLocalHost();
    } else if (action == 'join') {
      await _joinLocalHost();
    } else if (action == 'online') {
      await _returnOnline();
    }
  }

  Future<void> _startLocalHost() async {
    if (kIsWeb) {
      await showDialog<void>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Web ເປີດ host ບໍ່ໄດ້'),
          content: const Text(
            'ຕອນນີ້ທ່ານໃຊ້ YonFile ຜ່ານ browser. Browser ບໍ່ສາມາດເປີດ WebSocket server ໃນເຄື່ອງໄດ້. ໃຫ້ໃຊ້ YonFile App ເປັນ host ແລ້ວເຂົ້າຫາຜ່ານ IP.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('ເຂົ້າໃຈແລ້ວ'),
            ),
          ],
        ),
      );
      return;
    }
    try {
      final addresses = await _localHost.start();
      if (!mounted) return;
      if (addresses.isEmpty) {
        _snack('ບໍ່ພົບ IP ຂອງ LAN. ກວດສອບ Wi-Fi ແລ້ວລອງອີກຄັ້ງ');
        await _localHost.stop();
        return;
      }
      await _signaling.useEndpoint('ws://127.0.0.1:3001/ws');
      if (!mounted) return;
      setState(() {
        _localHostRunning = true;
        _usingLocalSignaling = true;
        _localHostAddresses = addresses;
      });
      _snack(
        '${_status == SignalingStatus.connected ? 'Offline host ພ້ອມແລ້ວ' : 'Offline host ກຳລັງເຊື່ອມ signaling'}: '
        '${addresses.map((address) => '$address:3001').join(', ')}',
      );
    } catch (error) {
      _snack('ເປີດ offline host ບໍ່ສຳເລັດ: $error');
    }
  }

  Future<void> _joinLocalHost() async {
    if (kIsWeb && Uri.base.scheme == 'https') {
      _snack(
        'Browser ເທິງ HTTPS ບໍ່ສາມາດເຂົ້າ offline host ws:// ໄດ້. ໃຫ້ໃຊ້ YonFile App ຫຼື web ຜ່ານ HTTP ໃນ LAN',
      );
      return;
    }
    final controller = TextEditingController();
    final address = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('ເຂົ້າຫາ offline host'),
        content: TextField(
          controller: controller,
          autofocus: true,
          keyboardType: TextInputType.url,
          decoration: const InputDecoration(
            labelText: 'IP ຂອງເຄື່ອງ host',
            hintText: 'ຕົວຢ່າງ 192.168.1.20',
          ),
          onSubmitted: (value) => Navigator.pop(dialogContext, value.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('ຍົກເລີກ'),
          ),
          FilledButton(
            onPressed: () =>
                Navigator.pop(dialogContext, controller.text.trim()),
            child: const Text('ເຊື່ອມຕໍ່'),
          ),
        ],
      ),
    );
    controller.dispose();
    if (!mounted || address == null || address.isEmpty) return;
    final host = address
        .replaceFirst(RegExp(r'^ws://'), '')
        .replaceFirst(RegExp(r'/ws$'), '')
        .replaceFirst(RegExp(r':\d+$'), '');
    try {
      await _signaling.useEndpoint('ws://$host:3001/ws');
      if (!mounted) return;
      setState(() => _usingLocalSignaling = true);
      _snack('ກຳລັງເຊື່ອມຫາ offline host $host');
    } catch (error) {
      _snack('ເຊື່ອມຫາ offline host ບໍ່ສຳເລັດ: $error');
    }
  }

  Future<void> _returnOnline() async {
    await _localHost.stop();
    await _signaling.useEndpoint(_onlineSignalingUrl);
    if (!mounted) return;
    setState(() {
      _localHostRunning = false;
      _usingLocalSignaling = false;
      _localHostAddresses = const [];
    });
  }

  /* -------------------------------- Build ------------------------------ */

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, constraints) {
            final isWide = constraints.maxWidth >= 600;
            return isWide ? _buildDesktop(constraints) : _buildMobile();
          },
        ),
      ),
    );
  }

  Widget _buildTopBar() => HomeHeader(
    signalingConnected: _status == SignalingStatus.connected,
    usingLocalSignaling: _usingLocalSignaling,
    activeTransferCount: _fileTransfers.transfers
        .where((transfer) => transfer.isActive)
        .length,
    themeMode: widget.themeMode,
    onOfflineSettings: _showOfflineOptions,
    onTransferHistory: _openTransferSheet,
    onOpenLogs: _openLogViewer,
    onToggleTheme: widget.onToggleTheme,
  );

  void _openLogViewer() {
    LogViewerDialog.show(context);
  }

  Widget _buildMobile() {
    return Column(
      children: [
        _buildTopBar(),
        _buildDeviceNameRow(),
        Expanded(child: _buildMainStage()),
        if (!_hasActiveConnection)
          Padding(
            padding: const EdgeInsets.all(14),
            child: Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: _showPinSheet,
                    icon: const Icon(Icons.link_rounded),
                    label: const Text('PIN'),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: _openTransferSheet,
                    icon: const Icon(Icons.folder_rounded),
                    label: const Text('ປະຫວັດ'),
                  ),
                ),
              ],
            ),
          ),
      ],
    );
  }

  Widget _buildDesktop(BoxConstraints constraints) {
    final isConnected = _hasActiveConnection;
    return Column(
      children: [
        _buildTopBar(),
        _buildDeviceNameRow(),
        Expanded(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(child: _buildMainStage()),
              SizedBox(
                width: 360,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(6, 6, 16, 16),
                  child: ListView(
                    children: [
                      if (isConnected) ...[
                        TransferHistoryCard(
                          transfers: _fileTransfers.transfers,
                          onOpenLogs: _openLogViewer,
                        ),
                      ] else ...[
                        PinRoomCard(
                          ownPin: _ownPin,
                          joinedPin: _joinedPin,
                          isConnecting: _connectingPin != null,
                          onJoinPin: _joinPin,
                          onLeavePin: _leavePin,
                          onChangePin: _changePin,
                          onScan: _openScanner,
                        ),
                        const SizedBox(height: 16),
                        _buildTransferPanel(),
                      ],
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildMainStage() {
    if (_connectingPin != null) {
      return _buildConnectingStage();
    }
    final peer = _activePeer;
    if (peer != null && _connectedPeerIds.contains(peer.id)) {
      return _buildConnectionStage(peer);
    }
    return RadarScreen(
      self: _selfDevice,
      peers: _peers,
      sameNetworkPeerIds: {
        ..._mdnsPeers.keys,
        if (_usingLocalSignaling) ..._lanPeers.keys,
      },
      externalIpPeerIds: _lanPeers.keys.toSet(),
      pinPeerIds: _pinPeers.keys.toSet(),
      connectedPeerIds: _connectedPeerIds,
      signalingConnected: _status == SignalingStatus.connected,
      onTapPeer: _pickAndSend,
      onLongPressPeer: _sendTextMessage,
      onDroppedFiles: _sendDroppedFiles,
      onDropRejected: _snack,
    );
  }

  Widget _buildConnectingStage() {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final pinFormatted =
        _connectingPin != null ? _formatPin(_connectingPin!) : '';
    final targetName = _connectingPeer?.name;

    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: Container(
          constraints: const BoxConstraints(maxWidth: 460),
          padding: const EdgeInsets.symmetric(horizontal: 28, vertical: 36),
          decoration: BoxDecoration(
            color: isDark
                ? YonTheme.slateDarkCard.withValues(alpha: 0.88)
                : Colors.white,
            borderRadius: BorderRadius.circular(28),
            border: Border.all(
              color: YonTheme.yonOrange.withValues(alpha: 0.35),
            ),
            boxShadow: [
              BoxShadow(
                color: YonTheme.yonOrange.withValues(
                  alpha: isDark ? 0.08 : 0.06,
                ),
                blurRadius: 28,
                spreadRadius: 4,
              ),
            ],
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 88,
                height: 88,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: YonTheme.primaryGradient,
                  boxShadow: [
                    BoxShadow(
                      color: YonTheme.yonOrange.withValues(alpha: 0.35),
                      blurRadius: 22,
                      spreadRadius: 2,
                    ),
                  ],
                ),
                child: const Stack(
                  alignment: Alignment.center,
                  children: [
                    SizedBox(
                      width: 52,
                      height: 52,
                      child: CircularProgressIndicator(
                        strokeWidth: 3,
                        valueColor:
                            AlwaysStoppedAnimation<Color>(Colors.white70),
                      ),
                    ),
                    Icon(
                      Icons.sync_rounded,
                      size: 32,
                      color: Colors.white,
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 24),
              Text(
                'ກຳລັງເຊື່ອມຕໍ່...',
                style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                      fontWeight: FontWeight.w800,
                    ),
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 12),
              if (_connectingPin != null) ...[
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: YonTheme.yonOrange.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(
                      color: YonTheme.yonOrange.withValues(alpha: 0.3),
                    ),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Icon(
                        Icons.pin_rounded,
                        size: 18,
                        color: YonTheme.yonOrange,
                      ),
                      const SizedBox(width: 8),
                      Text(
                        'ລະຫັດ PIN: $pinFormatted',
                        style: const TextStyle(
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                          color: YonTheme.yonOrange,
                          letterSpacing: 1.5,
                          fontFeatures: [FontFeature.tabularFigures()],
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 16),
              ],
              Text(
                _connectingStatusMessage,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 14,
                  color: isDark ? Colors.white70 : Colors.black87,
                  fontWeight: FontWeight.w500,
                ),
              ),
              const SizedBox(height: 24),
              const SizedBox(
                width: 220,
                child: LinearProgressIndicator(
                  minHeight: 4,
                  color: YonTheme.yonOrange,
                ),
              ),
              const SizedBox(height: 20),
              Text(
                targetName != null
                    ? 'ກຳລັງຈັບຄູ່ກັບ $targetName ຜ່ານລະຫັດ PIN...'
                    : 'ກະລຸນາເປີດແອັບ YonFile ຢູ່ອຸປະກອນປາຍທາງ ແລະ ໃຫ້ແນ່ໃຈວ່າໃສ່ລະຫັດ PIN ດຽວກັນ',
                textAlign: TextAlign.center,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: isDark ? Colors.white54 : Colors.black54,
                    ),
              ),
              const SizedBox(height: 28),
              OutlinedButton.icon(
                onPressed: _cancelPinConnection,
                icon: const Icon(Icons.close_rounded, size: 18),
                label: const Text('ຍົກເລີກການເຊື່ອມຕໍ່'),
                style: OutlinedButton.styleFrom(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 24,
                    vertical: 12,
                  ),
                  side: BorderSide(
                    color: isDark ? Colors.white24 : Colors.black26,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildConnectionStage(PeerDevice peer) {
    final transfers = _fileTransfers.transfersForPeer(peer.id, peer.name);
    return ConnectionScreen(
      self: _selfDevice,
      peer: peer,
      pendingOffers: _fileTransfers.pendingIncomingOffers.values
          .where((offer) => offer.peerId == peer.id)
          .toList(),
      pendingBatches: _fileTransfers.pendingIncomingBatches.values
          .where((batch) => batch.peerId == peer.id)
          .toList(),
      transfers: transfers,
      hasActiveTransfer: _fileTransfers.hasActiveTransferForPeer(peer.id),
      connectionRoute: _connectionRoutes[peer.id] ?? 'unknown',
      onSendFile: () => _pickAndSend(peer),
      onDropFiles: (files) => _sendFiles(peer, files),
      onDropRejected: _snack,
      onDisconnect: _disconnectActivePeer,
      onOpenLogs: _openLogViewer,
      onSendText: () => _sendTextMessage(peer),
      onAccept: _fileTransfers.acceptIncomingOffer,
      onReject: _fileTransfers.rejectIncomingOffer,
      onAcceptBatch: _fileTransfers.acceptIncomingBatch,
      onRejectBatch: _fileTransfers.rejectIncomingBatch,
      onCancelTransfer: _fileTransfers.cancelTransfer,
      showHistory: MediaQuery.sizeOf(context).width < 600,
    );
  }

  Widget _buildDeviceNameRow() =>
      DeviceNameHeader(name: _myName, icon: _selfDevice.icon, onTap: _editName);

  Widget _buildTransferPanel() => TransferStatusPanel(
    transfers: _fileTransfers.transfers,
    onCancel: _fileTransfers.cancelTransfer,
  );

  void _showPinSheet() {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (sheetContext) => StatefulBuilder(
        builder: (context, setSheetState) => Container(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
          decoration: BoxDecoration(
            color: Theme.of(context).brightness == Brightness.dark
                ? YonTheme.slateDarkBg
                : YonTheme.lightBg,
            borderRadius: const BorderRadius.vertical(top: Radius.circular(26)),
          ),
          child: SafeArea(
            top: false,
            child: PinRoomCard(
              ownPin: _ownPin,
              joinedPin: _joinedPin,
              isConnecting: _connectingPin != null,
              onJoinPin: (pin) {
                _joinPin(pin);
                Navigator.pop(sheetContext);
              },
              onLeavePin: () {
                _leavePin();
                setSheetState(() {});
              },
              onChangePin: () {
                _changePin();
                setSheetState(() {});
              },
              onScan: () {
                Navigator.pop(sheetContext);
                _openScanner();
              },
            ),
          ),
        ),
      ),
    );
  }
}
