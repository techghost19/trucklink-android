import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

void main() {
  runApp(const TruckLinkApp());
}

class TruckLinkApp extends StatelessWidget {
  const TruckLinkApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'TruckLink Controller',
      theme: ThemeData.dark(useMaterial3: true),
      home: const ControllerHome(),
    );
  }
}

class ControllerHome extends StatefulWidget {
  const ControllerHome({super.key});

  @override
  State<ControllerHome> createState() => _ControllerHomeState();
}

class _ControllerHomeState extends State<ControllerHome> {
  final TextEditingController _urlController = TextEditingController(
    text: 'wss://ais-dev-sfezz3jwzwcuq23axa4wmq-154550872033.asia-southeast1.run.app/ws',
  );
  final TextEditingController _roomController = TextEditingController(
    text: 'TRK101',
  );

  WebSocketChannel? _channel;
  bool _connected = false;
  String _status = 'Disconnected';

  double _steering = 0.0;
  double _throttle = 0.0;
  double _brake = 0.0;
  bool _engineRunning = false;
  bool _parkingBrake = true;
  bool _hazards = false;

  Map<String, dynamic> _controlsPayload() {
    return {
      'steering': _steering,
      'throttle': _throttle,
      'brake': _brake,
      'clutch': 0.0,
      'engineRunning': _engineRunning,
      'parkingBrake': _parkingBrake,
      'hazards': _hazards,
    };
  }

  void _connect() {
    final url = _urlController.text.trim();
    final room = _roomController.text.trim();
    if (url.isEmpty || room.isEmpty) return;

    _disconnect();
    try {
      final channel = WebSocketChannel.connect(Uri.parse(url));
      channel.sink.add(jsonEncode({
        'type': 'join',
        'roomCode': room,
        'role': 'controller',
      }));
      setState(() {
        _channel = channel;
        _connected = true;
        _status = 'Connected to $room';
      });
      _sendControls();
    } catch (e) {
      setState(() {
        _connected = false;
        _status = 'Error: $e';
      });
    }
  }

  void _disconnect() {
    _channel?.sink.close();
    _channel = null;
    if (mounted) {
      setState(() {
        _connected = false;
        _status = 'Disconnected';
      });
    }
  }

  void _sendControls() {
    if (!_connected || _channel == null) return;
    final room = _roomController.text.trim();
    _channel!.sink.add(jsonEncode({
      'type': 'controls:update',
      'roomCode': room,
      'payload': {'controls': _controlsPayload()},
    }));
  }

  void _sendAction(String action) {
    if (!_connected || _channel == null) return;
    final room = _roomController.text.trim();
    _channel!.sink.add(jsonEncode({
      'type': 'event:action',
      'roomCode': room,
      'payload': {'action': action},
    }));
  }

  @override
  void dispose() {
    _disconnect();
    _urlController.dispose();
    _roomController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('TruckLink ETS2 Controller')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          TextField(
            controller: _urlController,
            decoration: const InputDecoration(labelText: 'WebSocket URL'),
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: TextField(
                  controller: _roomController,
                  decoration: const InputDecoration(labelText: 'Room Code'),
                ),
              ),
              const SizedBox(width: 12),
              FilledButton(
                onPressed: _connected ? _disconnect : _connect,
                child: Text(_connected ? 'Disconnect' : 'Connect'),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text('Status: $_status'),
          const Divider(height: 28),
          Text('Steering: ${_steering.toStringAsFixed(2)}'),
          Slider(
            min: -1.0,
            max: 1.0,
            value: _steering,
            onChanged: (v) {
              setState(() => _steering = v);
              _sendControls();
            },
          ),
          Text('Throttle: ${_throttle.toStringAsFixed(2)}'),
          Slider(
            min: 0.0,
            max: 1.0,
            value: _throttle,
            onChanged: (v) {
              setState(() => _throttle = v);
              _sendControls();
            },
          ),
          Text('Brake: ${_brake.toStringAsFixed(2)}'),
          Slider(
            min: 0.0,
            max: 1.0,
            value: _brake,
            onChanged: (v) {
              setState(() => _brake = v);
              _sendControls();
            },
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              FilterChip(
                label: const Text('Engine'),
                selected: _engineRunning,
                onSelected: (v) {
                  setState(() => _engineRunning = v);
                  _sendControls();
                },
              ),
              FilterChip(
                label: const Text('Parking Brake'),
                selected: _parkingBrake,
                onSelected: (v) {
                  setState(() => _parkingBrake = v);
                  _sendControls();
                },
              ),
              FilterChip(
                label: const Text('Hazards'),
                selected: _hazards,
                onSelected: (v) {
                  setState(() => _hazards = v);
                  _sendControls();
                },
              ),
              ActionChip(
                label: const Text('Shift Up'),
                onPressed: () => _sendAction('shiftUp'),
              ),
              ActionChip(
                label: const Text('Shift Down'),
                onPressed: () => _sendAction('shiftDown'),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
