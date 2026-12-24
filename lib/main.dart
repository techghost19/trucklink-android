import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

const String kDefaultWsUrl = 'ws://10.36.218.197:8765';
const String kDefaultRoomCode = 'TRK101';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const TruckLinkApp());
}

class TruckLinkApp extends StatelessWidget {
  const TruckLinkApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'TruckLink Console',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        brightness: Brightness.dark,
        scaffoldBackgroundColor: const Color(0xFF0A0D12),
        colorScheme: const ColorScheme.dark(
          primary: Color(0xFFF59E0B),
          secondary: Color(0xFF38BDF8),
          surface: Color(0xFF121720),
        ),
        useMaterial3: true,
      ),
      home: const ConsoleHomePage(),
    );
  }
}

class ConsoleHomePage extends StatefulWidget {
  const ConsoleHomePage({super.key});

  @override
  State<ConsoleHomePage> createState() => _ConsoleHomePageState();
}

class _ConsoleHomePageState extends State<ConsoleHomePage> {
  static const Color _bg = Color(0xFF0A0D12);
  static const Color _card = Color(0xFF121720);
  static const Color _border = Color(0xFF222B3A);
  static const Color _amber = Color(0xFFF59E0B);

  final TextEditingController _urlController =
      TextEditingController(text: kDefaultWsUrl);
  final TextEditingController _roomController =
      TextEditingController(text: kDefaultRoomCode);

  WebSocketChannel? _channel;
  StreamSubscription? _sub;
  bool _connected = false;
  bool _connecting = false;
  String _statusText = 'Disconnected';

  int _activeTab = 0; // 0: Drive, 1: Buttons, 2: Gauges, 3: Setup
  bool _muted = false;
  bool _gyroEnabled = false;

  // Controls state
  double _steeringDeg = 0; // -450 to +450 (900 deg total)
  double _clutch = 0; // 0..1
  double _brake = 0; // 0..1
  double _gas = 0; // 0..1

  bool _leftSignal = false;
  bool _rightSignal = false;
  bool _hazard = false;
  bool _acc = true;
  bool _engine = false;
  bool _parkBrake = true;
  bool _cruise = false;
  bool _lights = false;
  bool _highBeam = false;
  bool _wipers = false;
  bool _exhaustBrake = false;

  // Shifter state
  String _shiftMode = 'H-Gate'; // H-Gate | Seq | 12S
  String _gear = 'N'; // R1, 1, 2, 3, 4, 5, 6, N
  bool _rangeHigh = false; // LO 1-6 vs HI 7-12
  bool _splitHigh = false; // L vs H

  // Telemetry state (updated from receiver if sent)
  double _speedKmh = 0;
  int _rpm = 0;
  int _airPsi = 112;
  int _fuelPct = 78;

  final List<String> _logs = [];
  DateTime _lastAxisSend = DateTime.fromMillisecondsSinceEpoch(0);

  @override
  void initState() {
    super.initState();
    _loadPrefsAndConnect();
  }

  Future<void> _loadPrefsAndConnect() async {
    final prefs = await SharedPreferences.getInstance();
    final savedUrl = prefs.getString('ws_url') ?? kDefaultWsUrl;
    final savedRoom = prefs.getString('room_code') ?? kDefaultRoomCode;
    if (!mounted) return;
    setState(() {
      _urlController.text = savedUrl.trim().isEmpty ? kDefaultWsUrl : savedUrl.trim();
      _roomController.text =
          savedRoom.trim().isEmpty ? kDefaultRoomCode : savedRoom.trim();
    });
    _log('Loaded config: ${_urlController.text} [${_roomController.text}]');
  }

  Future<void> _savePrefs() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('ws_url', _urlController.text.trim());
    await prefs.setString('room_code', _roomController.text.trim());
  }

  void _log(String msg) {
    final now = TimeOfDay.now();
    final stamp =
        '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}:${now.second.toString().padLeft(2, '0')}';
    setState(() {
      _logs.insert(0, '[$stamp] $msg');
      if (_logs.length > 120) {
        _logs.removeRange(120, _logs.length);
      }
    });
  }

  Future<void> _connect() async {
    await _disconnect(silent: true);
    await _savePrefs();

    final rawUrl = _urlController.text.trim();
    final room = _roomController.text.trim().isEmpty
        ? kDefaultRoomCode
        : _roomController.text.trim();

    final uri = Uri.tryParse(rawUrl);
    if (uri == null || (uri.scheme != 'ws' && uri.scheme != 'wss')) {
      setState(() => _statusText = 'Invalid URL (use ws://)');
      _log('ERROR: Invalid WebSocket URL "$rawUrl"');
      return;
    }

    setState(() {
      _connecting = true;
      _statusText = 'Connecting...';
    });
    _log('Connecting to $rawUrl (room $room)...');

    try {
      final channel = WebSocketChannel.connect(uri);
      _channel = channel;

      _sub = channel.stream.listen(
        (event) {
          if (!_connected && mounted) {
            setState(() {
              _connected = true;
              _connecting = false;
              _statusText = 'Connected';
            });
            _log('Handshake OK');
          }
          _handleIncoming(event);
        },
        onError: (err) {
          if (!mounted) return;
          _log('Socket error: $err');
          _disconnect(silent: true, status: 'Error: $err');
        },
        onDone: () {
          if (!mounted) return;
          _log('Socket closed');
          _disconnect(silent: true, status: 'Disconnected');
        },
        cancelOnError: false,
      );

      // Send join packet right away; relay.py groups by roomCode.
      channel.sink.add(jsonEncode({
        'type': 'join',
        'roomCode': room,
        'role': 'controller',
      }));

      // Optimistically mark connected once join is queued (stream error flips it if refused).
      await Future.delayed(const Duration(milliseconds: 250));
      if (mounted && _channel == channel && !_connected) {
        setState(() {
          _connected = true;
          _connecting = false;
          _statusText = 'Connected';
        });
        _log('Joined room $room');
      }
    } catch (e) {
      _log('Connect failed: $e');
      _disconnect(silent: true, status: 'Failed');
    }
  }

  Future<void> _disconnect({bool silent = false, String? status}) async {
    await _sub?.cancel();
    _sub = null;
    try {
      await _channel?.sink.close();
    } catch (_) {}
    _channel = null;
    if (!mounted) return;
    setState(() {
      _connected = false;
      _connecting = false;
      _statusText = status ?? 'Disconnected';
    });
    if (!silent) {
      _log('Disconnected');
    }
  }

  void _handleIncoming(dynamic event) {
    try {
      final data = jsonDecode(event.toString());
      if (data is Map<String, dynamic>) {
        setState(() {
          if (data['speed'] is num) _speedKmh = (data['speed'] as num).toDouble();
          if (data['rpm'] is num) _rpm = (data['rpm'] as num).toInt();
          if (data['air'] is num) _airPsi = (data['air'] as num).toInt();
          if (data['fuel'] is num) _fuelPct = (data['fuel'] as num).toInt();
        });
      }
    } catch (_) {}
  }

  void _sendControl({bool throttleAxes = false}) {
    final channel = _channel;
    if (channel == null || !_connected) return;
    if (throttleAxes) {
      final now = DateTime.now();
      if (now.difference(_lastAxisSend).inMilliseconds < 25) return;
      _lastAxisSend = now;
    }

    final payload = {
      'type': 'control',
      'roomCode': _roomController.text.trim(),
      'steering': (_steeringDeg / 450.0).clamp(-1.0, 1.0),
      'steeringDeg': _steeringDeg,
      'clutch': _clutch,
      'brake': _brake,
      'gas': _gas,
      'gear': _gear,
      'shiftMode': _shiftMode,
      'rangeHigh': _rangeHigh,
      'splitHigh': _splitHigh,
      'leftSignal': _leftSignal,
      'rightSignal': _rightSignal,
      'hazard': _hazard,
      'acc': _acc,
      'engine': _engine,
      'parkBrake': _parkBrake,
      'cruise': _cruise,
      'lights': _lights,
      'highBeam': _highBeam,
      'wipers': _wipers,
      'exhaustBrake': _exhaustBrake,
    };

    try {
      channel.sink.add(jsonEncode(payload));
    } catch (e) {
      _log('Send error: $e');
    }
  }

  void _sendAction(String action) {
    _log('Action: $action');
    final channel = _channel;
    if (channel == null || !_connected) return;
    try {
      channel.sink.add(jsonEncode({
        'type': 'action',
        'roomCode': _roomController.text.trim(),
        'action': action,
      }));
    } catch (_) {}
  }

  @override
  void dispose() {
    _sub?.cancel();
    _channel?.sink.close();
    _urlController.dispose();
    _roomController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isLandscape =
        MediaQuery.of(context).orientation == Orientation.landscape;

    return Scaffold(
      backgroundColor: _bg,
      appBar: AppBar(
        backgroundColor: _card,
        surfaceTintColor: Colors.transparent,
        leading: IconButton(
          icon: const Icon(Icons.home_outlined),
          onPressed: () => setState(() => _activeTab = 0),
        ),
        title: const Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              'TruckLink Console',
              style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600),
            ),
            SizedBox(width: 4),
            Icon(Icons.keyboard_arrow_down, size: 18),
          ],
        ),
        centerTitle: true,
        actions: [
          IconButton(
            icon: const Icon(Icons.settings_outlined),
            onPressed: () => setState(() => _activeTab = 3),
          ),
        ],
      ),
      body: Column(
        children: [
          _buildSubBar(),
          if (!isLandscape && _activeTab == 0)
            Container(
              width: double.infinity,
              margin: const EdgeInsets.fromLTRB(12, 8, 12, 0),
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              decoration: BoxDecoration(
                color: const Color(0xFF231B0E),
                border: Border.all(color: const Color(0xFF6B4A14)),
                borderRadius: BorderRadius.circular(10),
              ),
              child: const Row(
                children: [
                  Icon(Icons.screen_rotation, color: _amber, size: 18),
                  SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      'Rotate phone to landscape for side-by-side wheel and H-shifter layout',
                      style: TextStyle(fontSize: 12, color: Color(0xFFFCD34D)),
                    ),
                  ),
                ],
              ),
            ),
          Expanded(
            child: switch (_activeTab) {
              0 => _buildDriveTab(isLandscape),
              1 => _buildButtonsTab(),
              2 => _buildGaugesTab(),
              _ => _buildSetupTab(),
            },
          ),
        ],
      ),
    );
  }

  Widget _buildSubBar() {
    const tabs = ['Drive', 'Buttons', 'Gauges', 'Setup'];
    final room = _roomController.text.trim().isEmpty
        ? kDefaultRoomCode
        : _roomController.text.trim();

    return Container(
      color: _card,
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      child: Row(
        children: [
          InkWell(
            onTap: () => setState(() => _activeTab = 3),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
              decoration: BoxDecoration(
                color: _bg,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: _border),
              ),
              child: Row(
                children: [
                  Icon(
                    Icons.circle,
                    size: 9,
                    color: _connected ? const Color(0xFF22C55E) : Colors.redAccent,
                  ),
                  const SizedBox(width: 5),
                  Text(
                    room,
                    style: const TextStyle(
                      color: _amber,
                      fontWeight: FontWeight.w700,
                      fontSize: 12,
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(width: 6),
          Expanded(
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: List.generate(tabs.length, (i) {
                  final active = _activeTab == i;
                  return Padding(
                    padding: const EdgeInsets.only(right: 4),
                    child: ChoiceChip(
                      label: Text(tabs[i], style: const TextStyle(fontSize: 12)),
                      selected: active,
                      selectedColor: _amber,
                      backgroundColor: _bg,
                      labelStyle: TextStyle(
                        color: active ? Colors.black : Colors.white70,
                        fontWeight: FontWeight.w600,
                      ),
                      onSelected: (_) => setState(() => _activeTab = i),
                    ),
                  );
                }),
              ),
            ),
          ),
          IconButton(
            visualDensity: VisualDensity.compact,
            icon: Icon(
              _gyroEnabled ? Icons.explore : Icons.explore_outlined,
              size: 18,
              color: _gyroEnabled ? _amber : Colors.white60,
            ),
            onPressed: () {
              setState(() => _gyroEnabled = !_gyroEnabled);
              _log('Gyro tilt: ${_gyroEnabled ? "ON" : "OFF"}');
            },
          ),
          IconButton(
            visualDensity: VisualDensity.compact,
            icon: Icon(
              _muted ? Icons.volume_off : Icons.volume_up,
              size: 18,
              color: _muted ? Colors.redAccent : Colors.white60,
            ),
            onPressed: () => setState(() => _muted = !_muted),
          ),
        ],
      ),
    );
  }

  Widget _buildDriveTab(bool isLandscape) {
    final wheelPanel = _panel(
      child: Column(
        children: [
          Row(
            children: [
              Expanded(
                child: _signalBtn(
                  label: '← L',
                  active: _leftSignal,
                  onTap: () {
                    setState(() {
                      _leftSignal = !_leftSignal;
                      if (_leftSignal) _hazard = false;
                    });
                    _sendControl();
                  },
                ),
              ),
              const SizedBox(width: 8),
              _signalBtn(
                label: '▲',
                active: _hazard,
                onTap: () {
                  setState(() {
                    _hazard = !_hazard;
                    if (_hazard) {
                      _leftSignal = false;
                      _rightSignal = false;
                    }
                  });
                  _sendControl();
                },
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _signalBtn(
                  label: 'R →',
                  active: _rightSignal,
                  onTap: () {
                    setState(() {
                      _rightSignal = !_rightSignal;
                      if (_rightSignal) _hazard = false;
                    });
                    _sendControl();
                  },
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          _SteeringWheel(
            angleDeg: _steeringDeg,
            onChanged: (deg) {
              setState(() => _steeringDeg = deg);
              _sendControl(throttleAxes: true);
            },
            onHorn: () => _sendAction('horn'),
          ),
          const SizedBox(height: 6),
          Text(
            '${_steeringDeg.round()}° · 900°',
            style: const TextStyle(color: Colors.white54, fontSize: 12),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: _actionBtn('Flash', () => _sendAction('flash')),
              ),
              const SizedBox(width: 8),
              _actionBtn('0°', () {
                setState(() => _steeringDeg = 0);
                _sendControl();
              }),
              const SizedBox(width: 8),
              Expanded(
                child: _actionBtn('Air Horn', () => _sendAction('air_horn')),
              ),
            ],
          ),
        ],
      ),
    );

    final telemetryAndSwitches = _panel(
      child: Column(
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              _metric('Speed', '${_speedKmh.toStringAsFixed(0)}', 'km/h'),
              _metric('Gear', _gear, '', color: const Color(0xFF22C55E)),
              _metric('RPM', '$_rpm', ''),
            ],
          ),
          const SizedBox(height: 6),
          Align(
            alignment: Alignment.centerRight,
            child: Text(
              'Air $_airPsi · Fuel $_fuelPct%',
              style: const TextStyle(color: Colors.white54, fontSize: 12),
            ),
          ),
          const SizedBox(height: 10),
          GridView.count(
            crossAxisCount: 4,
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            mainAxisSpacing: 8,
            crossAxisSpacing: 8,
            childAspectRatio: 1.35,
            children: [
              _toggleTile('ACC', _acc, const Color(0xFF0284C7), () {
                setState(() => _acc = !_acc);
                _sendControl();
              }),
              _toggleTile('ENG', _engine, const Color(0xFF22C55E), () {
                setState(() => _engine = !_engine);
                _sendControl();
              }),
              _toggleTile('PARK', _parkBrake, const Color(0xFFDC2626), () {
                setState(() => _parkBrake = !_parkBrake);
                _sendControl();
              }),
              _toggleTile('CC', _cruise, _amber, () {
                setState(() => _cruise = !_cruise);
                _sendControl();
              }),
              _toggleTile('LGT', _lights, _amber, () {
                setState(() => _lights = !_lights);
                _sendControl();
              }),
              _toggleTile('HIGH', _highBeam, const Color(0xFF38BDF8), () {
                setState(() => _highBeam = !_highBeam);
                _sendControl();
              }),
              _toggleTile('WIP', _wipers, const Color(0xFF38BDF8), () {
                setState(() => _wipers = !_wipers);
                _sendControl();
              }),
              _toggleTile('E-BRK', _exhaustBrake, const Color(0xFFEA580C), () {
                setState(() => _exhaustBrake = !_exhaustBrake);
                _sendControl();
              }),
            ],
          ),
        ],
      ),
    );

    final pedalsPanel = _panel(
      child: Row(
        children: [
          Expanded(
            child: _PedalSlider(
              label: 'CLU',
              value: _clutch,
              color: const Color(0xFF38BDF8),
              onChanged: (v) {
                setState(() => _clutch = v);
                _sendControl(throttleAxes: true);
              },
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: _PedalSlider(
              label: 'BRK',
              value: _brake,
              color: const Color(0xFFEF4444),
              onChanged: (v) {
                setState(() => _brake = v);
                _sendControl(throttleAxes: true);
              },
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: _PedalSlider(
              label: 'GAS',
              value: _gas,
              color: const Color(0xFF22C55E),
              onChanged: (v) {
                setState(() => _gas = v);
                _sendControl(throttleAxes: true);
              },
            ),
          ),
        ],
      ),
    );

    final shifterPanel = _panel(
      child: Column(
        children: [
          Row(
            children: [
              Text(
                'Shifter $_gear',
                style: const TextStyle(
                  color: _amber,
                  fontWeight: FontWeight.w700,
                  fontSize: 15,
                ),
              ),
              const Spacer(),
              for (final mode in ['H-Gate', 'Seq', '12S'])
                Padding(
                  padding: const EdgeInsets.only(left: 4),
                  child: ChoiceChip(
                    label: Text(mode, style: const TextStyle(fontSize: 11)),
                    selected: _shiftMode == mode,
                    selectedColor: _amber,
                    labelStyle: TextStyle(
                      color: _shiftMode == mode ? Colors.black : Colors.white70,
                      fontWeight: FontWeight.w600,
                    ),
                    onSelected: (_) {
                      setState(() => _shiftMode = mode);
                      _sendControl();
                    },
                  ),
                ),
            ],
          ),
          const SizedBox(height: 12),
          GridView.count(
            crossAxisCount: 3,
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            mainAxisSpacing: 8,
            crossAxisSpacing: 8,
            childAspectRatio: 2.1,
            children: [
              for (final g in ['R1', '1', '3', '5', '2', '4', '6', 'N'])
                _gearBtn(g),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: _actionBtn(
                  'Range: ${_rangeHigh ? "HI 7-12" : "LO 1-6"}',
                  () {
                    setState(() => _rangeHigh = !_rangeHigh);
                    _sendControl();
                  },
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: _actionBtn(
                  'Split: ${_splitHigh ? "H" : "L"}',
                  () {
                    setState(() => _splitHigh = !_splitHigh);
                    _sendControl();
                  },
                ),
              ),
            ],
          ),
        ],
      ),
    );

    if (isLandscape) {
      return Padding(
        padding: const EdgeInsets.all(12),
        child: Row(
          children: [
            Expanded(child: SingleChildScrollView(child: wheelPanel)),
            const SizedBox(width: 12),
            Expanded(
              child: ListView(
                children: [
                  pedalsPanel,
                  const SizedBox(height: 12),
                  shifterPanel,
                ],
              ),
            ),
          ],
        ),
      );
    }

    return ListView(
      padding: const EdgeInsets.all(12),
      children: [
        wheelPanel,
        const SizedBox(height: 12),
        telemetryAndSwitches,
        const SizedBox(height: 12),
        pedalsPanel,
        const SizedBox(height: 12),
        shifterPanel,
      ],
    );
  }

  Widget _buildButtonsTab() {
    final actions = [
      'engine_start',
      'attach_trailer',
      'camera_1',
      'camera_2',
      'map_view',
      'pause_menu',
      'retarder_up',
      'retarder_down',
      'diff_lock',
      'lift_axle',
      'window_left',
      'window_right',
    ];
    return GridView.builder(
      padding: const EdgeInsets.all(12),
      gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: 2,
        mainAxisSpacing: 10,
        crossAxisSpacing: 10,
        childAspectRatio: 2.5,
      ),
      itemCount: actions.length,
      itemBuilder: (_, i) => _actionBtn(
        actions[i].replaceAll('_', ' ').toUpperCase(),
        () => _sendAction(actions[i]),
      ),
    );
  }

  Widget _buildGaugesTab() {
    return ListView(
      padding: const EdgeInsets.all(12),
      children: [
        _panel(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('Live Truck Telemetry',
                  style: TextStyle(fontWeight: FontWeight.w700, fontSize: 16)),
              const SizedBox(height: 12),
              Text('Speed: ${_speedKmh.toStringAsFixed(1)} km/h'),
              Text('RPM: $_rpm'),
              Text('Air Pressure: $_airPsi PSI'),
              Text('Fuel: $_fuelPct%'),
              Text('Steering: ${_steeringDeg.toStringAsFixed(0)}°'),
              Text('Pedals: CLU ${(_clutch * 100).round()}% · '
                  'BRK ${(_brake * 100).round()}% · '
                  'GAS ${(_gas * 100).round()}%'),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildSetupTab() {
    return ListView(
      padding: const EdgeInsets.all(12),
      children: [
        _panel(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Local Relay Connection (Saved Permanently)',
                style: TextStyle(fontWeight: FontWeight.w700, fontSize: 15),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _urlController,
                decoration: const InputDecoration(
                  labelText: 'WebSocket URL',
                  hintText: 'ws://10.36.218.197:8765',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _roomController,
                decoration: const InputDecoration(
                  labelText: 'Room Code',
                  hintText: 'TRK101',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: FilledButton(
                      onPressed: _connecting ? null : _connect,
                      child: Text(_connecting ? 'Connecting...' : 'Connect'),
                    ),
                  ),
                  const SizedBox(width: 8),
                  OutlinedButton(
                    onPressed: _disconnect,
                    child: const Text('Disconnect'),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Text('Status: $_statusText'),
            ],
          ),
        ),
        const SizedBox(height: 12),
        _panel(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Text(
                    'Console Logs',
                    style: TextStyle(fontWeight: FontWeight.w700, fontSize: 15),
                  ),
                  const Spacer(),
                  TextButton(
                    onPressed: () => setState(() => _logs.clear()),
                    child: const Text('Clear'),
                  ),
                ],
              ),
              Container(
                height: 220,
                width: double.infinity,
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  color: _bg,
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(color: _border),
                ),
                child: ListView.builder(
                  itemCount: _logs.length,
                  itemBuilder: (_, i) => Text(
                    _logs[i],
                    style: const TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 11,
                      color: Colors.white70,
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _panel({required Widget child}) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: _card,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: _border),
      ),
      child: child,
    );
  }

  Widget _metric(String label, String value, String unit, {Color? color}) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label, style: const TextStyle(color: Colors.white54, fontSize: 11)),
        Row(
          crossAxisAlignment: CrossAxisAlignment.baseline,
          textBaseline: TextBaseline.alphabetic,
          children: [
            Text(
              value,
              style: TextStyle(
                fontSize: 22,
                fontWeight: FontWeight.w800,
                color: color ?? Colors.white,
              ),
            ),
            if (unit.isNotEmpty) ...[
              const SizedBox(width: 4),
              Text(unit, style: const TextStyle(fontSize: 11, color: Colors.white54)),
            ],
          ],
        ),
      ],
    );
  }

  Widget _signalBtn({
    required String label,
    required bool active,
    required VoidCallback onTap,
  }) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(10),
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 10),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: active ? _amber.withValues(alpha: 0.22) : _bg,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: active ? _amber : _border),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontWeight: FontWeight.w700,
            color: active ? _amber : Colors.white,
          ),
        ),
      ),
    );
  }

  Widget _toggleTile(
    String label,
    bool active,
    Color activeColor,
    VoidCallback onTap,
  ) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(10),
      child: Container(
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: active ? activeColor.withValues(alpha: 0.22) : _bg,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: active ? activeColor : _border),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w700,
            color: active ? activeColor : Colors.white70,
          ),
        ),
      ),
    );
  }

  Widget _gearBtn(String g) {
    final active = _gear == g;
    return InkWell(
      onTap: () {
        setState(() => _gear = g);
        _sendControl();
      },
      borderRadius: BorderRadius.circular(10),
      child: Container(
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: active ? _amber : _bg,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: active ? _amber : _border),
        ),
        child: Text(
          g,
          style: TextStyle(
            fontWeight: FontWeight.w800,
            color: active ? Colors.black : Colors.white,
          ),
        ),
      ),
    );
  }

  Widget _actionBtn(String label, VoidCallback onTap) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(10),
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 10),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: _bg,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: _border),
        ),
        child: Text(
          label,
          style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
        ),
      ),
    );
  }
}

class _SteeringWheel extends StatefulWidget {
  final double angleDeg;
  final ValueChanged<double> onChanged;
  final VoidCallback onHorn;

  const _SteeringWheel({
    required this.angleDeg,
    required this.onChanged,
    required this.onHorn,
  });

  @override
  State<_SteeringWheel> createState() => _SteeringWheelState();
}

class _SteeringWheelState extends State<_SteeringWheel> {
  double? _lastPointerAngle;

  double _pointerAngle(Offset local, Size size) {
    final c = Offset(size.width / 2, size.height / 2);
    return math.atan2(local.dy - c.dy, local.dx - c.dx);
  }

  @override
  Widget build(BuildContext context) {
    const size = 210.0;
    return GestureDetector(
      onPanStart: (d) =>
          _lastPointerAngle = _pointerAngle(d.localPosition, const Size(size, size)),
      onPanUpdate: (d) {
        final next = _pointerAngle(d.localPosition, const Size(size, size));
        if (_lastPointerAngle != null) {
          var delta = (next - _lastPointerAngle!) * 180 / math.pi;
          if (delta > 180) delta -= 360;
          if (delta < -180) delta += 360;
          widget.onChanged((widget.angleDeg + delta).clamp(-450, 450));
        }
        _lastPointerAngle = next;
      },
      onPanEnd: (_) => _lastPointerAngle = null,
      child: SizedBox(
        width: size,
        height: size,
        child: Transform.rotate(
          angle: widget.angleDeg * math.pi / 180,
          child: Stack(
            alignment: Alignment.center,
            children: [
              Container(
                width: size,
                height: size,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(color: const Color(0xFF334155), width: 18),
                ),
              ),
              Positioned(
                top: 4,
                child: Container(
                  width: 14,
                  height: 26,
                  decoration: BoxDecoration(
                    color: const Color(0xFFF59E0B),
                    borderRadius: BorderRadius.circular(4),
                  ),
                ),
              ),
              GestureDetector(
                onTap: widget.onHorn,
                child: Container(
                  width: 76,
                  height: 76,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: const Color(0xFF1E293B),
                    shape: BoxShape.circle,
                    border: Border.all(color: const Color(0xFFF59E0B), width: 2),
                  ),
                  child: const Text(
                    'HORN',
                    style: TextStyle(
                      fontWeight: FontWeight.w800,
                      fontSize: 12,
                      color: Color(0xFFF59E0B),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _PedalSlider extends StatelessWidget {
  final String label;
  final double value;
  final Color color;
  final ValueChanged<double> onChanged;

  const _PedalSlider({
    required this.label,
    required this.value,
    required this.color,
    required this.onChanged,
  });

  @override
  Widget build(BuildContext context) {
    final pct = (value * 100).round();
    return Column(
      children: [
        SizedBox(
          height: 130,
          child: RotatedBox(
            quarterTurns: -1,
            child: Slider(
              value: value,
              activeColor: color,
              onChanged: onChanged,
            ),
          ),
        ),
        Text('$pct%', style: const TextStyle(fontWeight: FontWeight.w700)),
        Text(label, style: const TextStyle(color: Colors.white54, fontSize: 12)),
      ],
    );
  }
}
