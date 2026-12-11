// Copyright 2024 LiveKit, Inc.
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

@Timeout(Duration(seconds: 10))
library;

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_webrtc/flutter_webrtc.dart';

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/core/engine.dart';
import 'package:livekit_client/src/core/signal_client.dart';
import 'package:livekit_client/src/internal/events.dart';
import 'package:livekit_client/src/proto/livekit_rtc.pb.dart' as lk_rtc;
import 'package:livekit_client/src/types/internal.dart';

import '../mock/peerconnection_mock.dart';
import '../mock/websocket_mock.dart';

class _ConfigurablePeerConnection extends MockPeerConnection {
  int setConfigurationCalls = 0;
  Object? setConfigurationError;
  bool throwSynchronously = false;
  Completer<RTCSignalingState?>? signalingStateGate;
  RTCSignalingState? overrideSignalingState;

  @override
  Future<RTCSignalingState?> getSignalingState() async {
    if (signalingStateGate != null) {
      return signalingStateGate!.future;
    }
    return overrideSignalingState ?? signalingState;
  }

  @override
  Future<void> setConfiguration(Map<String, dynamic> configuration) {
    setConfigurationCalls++;
    if (setConfigurationError != null) {
      if (throwSynchronously) {
        throw setConfigurationError!;
      }
      return Future<void>.error(setConfigurationError!);
    }
    return Future<void>.value();
  }
}

Future<
  ({Engine engine, MockWebSocketConnector connector, _ConfigurablePeerConnection pub, _ConfigurablePeerConnection sub})
>
_connectedEngine() async {
  final pub = _ConfigurablePeerConnection();
  final sub = _ConfigurablePeerConnection();
  var created = 0;

  final connector = MockWebSocketConnector();
  final client = SignalClient(connector.connect);
  addTearDown(client.dispose);

  final engine = Engine(
    signalClient: client,
    connectOptions: const ConnectOptions(),
    roomOptions: const RoomOptions(),
    peerConnectionCreate: (configuration, [constraints = const {}]) async => created++ == 0 ? pub : sub,
  );
  addTearDown(engine.dispose);

  await client.connect(
    'wss://example.test',
    'test-token',
    connectOptions: const ConnectOptions(),
    roomOptions: const RoomOptions(),
  );
  final joined = engine.events.waitFor<EngineJoinResponseEvent>(duration: const Duration(seconds: 2));
  connector.onData(lk_rtc.SignalResponse(join: lk_rtc.JoinResponse(subscriberPrimary: true)).writeToBuffer());
  await joined;

  return (engine: engine, connector: connector, pub: pub, sub: sub);
}

void _sendReconnectResponse(MockWebSocketConnector connector) {
  connector.onData(lk_rtc.SignalResponse(reconnect: lk_rtc.ReconnectResponse()).writeToBuffer());
}

Future<void> _drainEventQueue() async {
  for (var i = 0; i < 6; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  group('reconnect setConfiguration guard', () {
    test('applies configuration to open peer connections and emits SignalReconnectedEvent', () async {
      final harness = await _connectedEngine();

      final reconnected = harness.engine.events.waitFor<SignalReconnectedEvent>(duration: const Duration(seconds: 2));
      _sendReconnectResponse(harness.connector);
      await reconnected;

      expect(harness.pub.setConfigurationCalls, 1);
      expect(harness.sub.setConfigurationCalls, 1);
      expect(harness.engine.fullReconnectOnNext, isFalse);
    });

    test('skips setConfiguration and forces full reconnect when a peer connection is closed', () async {
      final uncaught = <Object>[];
      await runZonedGuarded(
        () async {
          final harness = await _connectedEngine();
          var reconnected = false;
          harness.engine.events.on<SignalReconnectedEvent>((_) => reconnected = true);

          // Simulate browser closing the peer connection (e.g. backgrounded tab)
          // while the Dart Transport wrapper is still live.
          harness.pub.overrideSignalingState = RTCSignalingState.RTCSignalingStateClosed;

          _sendReconnectResponse(harness.connector);
          await _drainEventQueue();

          expect(harness.pub.setConfigurationCalls, 0);
          expect(reconnected, isFalse);
          expect(harness.engine.fullReconnectOnNext, isTrue);
        },
        (error, _) {
          uncaught.add(error);
        },
      );

      expect(uncaught, isEmpty);
    });

    test('contains synchronous InvalidStateError from setConfiguration and forces full reconnect', () async {
      final uncaught = <Object>[];
      await runZonedGuarded(
        () async {
          final harness = await _connectedEngine();
          var reconnected = false;
          harness.engine.events.on<SignalReconnectedEvent>((_) => reconnected = true);

          // Models dart_webrtc's synchronous _jsPc.setConfiguration(...) throw
          // when the peer connection closes after getSignalingState().
          harness.sub
            ..setConfigurationError = "InvalidStateError: Failed to execute 'setConfiguration' on 'RTCPeerConnection': The RTCPeerConnection's signalingState is 'closed'."
            ..throwSynchronously = true;

          _sendReconnectResponse(harness.connector);
          await _drainEventQueue();

          expect(harness.pub.setConfigurationCalls, 1);
          expect(harness.sub.setConfigurationCalls, 1);
          expect(reconnected, isFalse);
          expect(harness.engine.fullReconnectOnNext, isTrue);
        },
        (error, _) {
          uncaught.add(error);
        },
      );

      expect(uncaught, isEmpty);
    });

    test('aborts silently when engine disposes while ReconnectResponse awaits signaling state', () async {
      final uncaught = <Object>[];
      await runZonedGuarded(
        () async {
          final harness = await _connectedEngine();
          var reconnected = false;
          harness.engine.events.on<SignalReconnectedEvent>((_) => reconnected = true);

          final gate = Completer<RTCSignalingState?>();
          harness.pub.signalingStateGate = gate;

          _sendReconnectResponse(harness.connector);
          await _drainEventQueue();

          final disposeFuture = harness.engine.dispose();
          gate.complete(RTCSignalingState.RTCSignalingStateStable);
          await disposeFuture;
          await _drainEventQueue();

          expect(harness.pub.setConfigurationCalls, 0);
          expect(harness.sub.setConfigurationCalls, 0);
          expect(reconnected, isFalse);
        },
        (error, _) {
          uncaught.add(error);
        },
      );

      expect(uncaught, isEmpty);
    });

    test('resumeConnection fails fast with MediaConnectException when a peer connection is closed', () async {
      final harness = await _connectedEngine();
      var emittedResuming = false;
      harness.engine.events.on<EngineResumingEvent>((_) => emittedResuming = true);

      harness.sub.overrideSignalingState = RTCSignalingState.RTCSignalingStateClosed;

      await expectLater(
        harness.engine.resumeConnection(ClientDisconnectReason.signal),
        throwsA(isA<MediaConnectException>()),
      );
      expect(emittedResuming, isFalse);
    });
  });
}
