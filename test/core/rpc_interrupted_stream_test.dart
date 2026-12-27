// Copyright 2026 LiveKit, Inc.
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

@TestOn('vm')
@Timeout(Duration(seconds: 30))
library;

import 'dart:async';
import 'dart:convert';

import 'package:fixnum/fixnum.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:logging/logging.dart';

import 'package:livekit_client/livekit_client.dart';
import 'package:livekit_client/src/proto/livekit_models.pb.dart' as lk_models;
import '../mock/e2e_container.dart';
import '../mock/peerconnection_mock.dart';

const _agent = 'agent-1';

/// XP-6719: the SDK reads v2 RPC payloads inside its own stream handlers, whose
/// futures nothing awaits. A read that fails there must neither reach the host
/// application's zone nor leave the caller waiting.
void main() {
  lk_models.DataPacket packet() =>
      lk_models.DataPacket(kind: lk_models.DataPacket_Kind.RELIABLE, participantIdentity: _agent);

  void openStream(E2EContainer c, String id, String topic, Map<String, String> attributes, {int? totalLength}) =>
      c.deliverInboundDataPacket(
        packet()
          ..streamHeader = lk_models.DataStream_Header(
            streamId: id,
            topic: topic,
            mimeType: 'text/plain',
            timestamp: Int64(DateTime.timestamp().millisecondsSinceEpoch),
            totalLength: totalLength == null ? null : Int64(totalLength),
            attributes: attributes.entries,
            textHeader: lk_models.DataStream_TextHeader(),
          ),
      );

  void sendChunk(E2EContainer c, String id, int index, String text) => c.deliverInboundDataPacket(
    packet()
      ..streamChunk = lk_models.DataStream_Chunk(streamId: id, chunkIndex: Int64(index), content: utf8.encode(text)),
  );

  void endStream(E2EContainer c, String id) =>
      c.deliverInboundDataPacket(packet()..streamTrailer = lk_models.DataStream_Trailer(streamId: id));

  /// Gives something that must not happen time to happen.
  Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 200));

  /// Waits for [condition], for less time than any RPC timeout in these tests.
  Future<void> waitUntil(bool Function() condition) async {
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) fail('condition not met within 5 seconds');
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  /// Collects the warnings whose message starts with [prefix].
  List<String> warningsStartingWith(String prefix) {
    final messages = <String>[];
    final subscription = Logger.root.onRecord
        .where((r) => r.level == Level.WARNING && r.message.startsWith(prefix))
        .listen((r) => messages.add(r.message));
    addTearDown(subscription.cancel);
    return messages;
  }

  /// The ways a stream stops before its payload is complete.
  final interruptions = <String, Future<void> Function(E2EContainer c, String id)>{
    'the room cleans up': (c, id) => c.room.dataStreams.reset(),
    'the stream ends short of its declared length': (c, id) async => endStream(c, id),
    'a chunk goes missing': (c, id) async => sendChunk(c, id, 2, 'c'),
    'the sender leaves': (c, id) => c.simulateRemoteParticipantDisconnect(_agent),
  };

  /// Runs [body] against a connected room and returns the errors nothing caught.
  Future<List<Object>> uncaughtDuring(Future<void> Function(E2EContainer c) body) async {
    final uncaught = <Object>[];
    final done = Completer<void>();
    unawaited(
      runZonedGuarded(() async {
        E2EContainer? container;
        try {
          resetMockDataChannels();
          container = E2EContainer();
          await container.connectRoom(captureOutbound: true);
          await container.simulateRemoteParticipantJoin(_agent);
          await body(container);
          await settle();
          await container.dispose();
          done.complete();
        } catch (error, stackTrace) {
          await container?.dispose();
          done.completeError(error, stackTrace);
        }
      }, (error, _) => uncaught.add(error)),
    );
    await done.future;
    return uncaught;
  }

  Map<String, String> requestAttributes(String requestId) => {
    kRpcAttrRequestId: requestId,
    kRpcAttrMethod: 'echo',
    kRpcAttrResponseTimeoutMs: '10000',
    kRpcAttrVersion: kRpcRequestVersionV2,
  };

  group('inbound request interrupted because', () {
    for (final MapEntry(key: cause, value: interrupt) in interruptions.entries) {
      test('$cause: the failure is logged, not thrown, and the handler never runs', () async {
        final warnings = warningsStartingWith('RPC request request-1 (echo) dropped');
        var handled = 0;

        final uncaught = await uncaughtDuring((c) async {
          c.room.registerRpcMethod('echo', (data) async {
            handled++;
            return data.payload;
          });
          openStream(c, 's1', kRpcRequestTopic, requestAttributes('request-1'), totalLength: 10);
          sendChunk(c, 's1', 0, 'half');
          await settle();
          expect(warnings, isEmpty);

          await interrupt(c, 's1');

          // Awaited before the room is disposed, which cuts off whatever is still open.
          await waitUntil(() => warnings.isNotEmpty);
        });

        expect(uncaught, isEmpty);
        expect(handled, 0);
        expect(warnings, hasLength(1));
      });
    }
  });

  test('a request after an interrupted one is still served', () async {
    final payloads = <String>[];

    final uncaught = await uncaughtDuring((c) async {
      c.room.registerRpcMethod('echo', (data) async {
        payloads.add(data.payload);
        return data.payload;
      });
      openStream(c, 's1', kRpcRequestTopic, requestAttributes('request-1'));
      await settle();
      await c.room.dataStreams.reset();

      openStream(c, 's2', kRpcRequestTopic, requestAttributes('request-2'));
      sendChunk(c, 's2', 0, 'whole');
      endStream(c, 's2');
      await waitUntil(() => payloads.isNotEmpty);
    });

    expect(uncaught, isEmpty);
    expect(payloads, ['whole']);
  });

  /// The ways the room goes away while a handler is still working on its answer.
  final transportLosses = <String, Future<void> Function(E2EContainer c)>{
    'the transport is torn down': (c) => c.engine.cleanUp(),
    'the engine is closed': (c) async => c.engine.markClosed(),
  };

  for (final MapEntry(key: cause, value: lose) in transportLosses.entries) {
    test('a reply that cannot be sent because $cause does not throw', () async {
      final handlerEntered = Completer<void>();
      final answer = Completer<String>();

      final uncaught = await uncaughtDuring((c) async {
        c.room.registerRpcMethod('echo', (_) {
          handlerEntered.complete();
          return answer.future;
        });
        openStream(c, 's1', kRpcRequestTopic, requestAttributes('request-1'));
        sendChunk(c, 's1', 0, 'whole');
        endStream(c, 's1');
        await handlerEntered.future;

        await lose(c);
        answer.complete('late');
        await settle();
      });

      expect(uncaught, isEmpty);
    });
  }

  group('response interrupted because', () {
    for (final MapEntry(key: cause, value: interrupt) in interruptions.entries) {
      test('$cause: the caller fails at once instead of waiting for its timeout', () async {
        Object? callerError;
        final warnings = warningsStartingWith('RPC response for request');

        final uncaught = await uncaughtDuring((c) async {
          // The container loops the request back to this room, so a handler that
          // never answers keeps it pending for the response fed in below.
          c.room.registerRpcMethod('ask', (_) => Completer<String>().future);
          unawaited(
            c.room.localParticipant!
                .performRpc(PerformRpcParams(destinationIdentity: _agent, method: 'ask', payload: 'p'))
                .then<void>((_) {}, onError: (Object error) => callerError = error),
          );
          bool isRequest(lk_models.DataPacket p) => p.hasStreamHeader() && p.streamHeader.topic == kRpcRequestTopic;
          await waitUntil(() => c.capturedDataPackets.any(isRequest));
          final requestId = c.capturedDataPackets.firstWhere(isRequest).streamHeader.attributes[kRpcAttrRequestId]!;
          openStream(c, 's2', kRpcResponseTopic, {kRpcAttrRequestId: requestId}, totalLength: 10);
          sendChunk(c, 's2', 0, 'half');
          await settle();
          expect(callerError, isNull);

          await interrupt(c, 's2');

          // Awaited before the room is disposed, which cuts off whatever is still open. The
          // warning shows the read itself failed, whichever error reached the caller first.
          await waitUntil(() => callerError != null && warnings.isNotEmpty);
          final expectedCode = cause == 'the sender leaves' ? RpcError.recipientDisconnected : RpcError.responseTimeout;
          expect(callerError, isA<RpcError>().having((e) => e.code, 'code', expectedCode));
          expect(c.room.pendingRpcCount, 0);
        });

        expect(uncaught, isEmpty);
        expect(warnings, hasLength(1));
      });
    }
  });
}
