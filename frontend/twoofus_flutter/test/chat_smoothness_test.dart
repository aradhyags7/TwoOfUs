import 'dart:convert';
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:twoofus_flutter/screens/chat_screen.dart';
import 'package:twoofus_flutter/models/media.dart';
import 'package:twoofus_flutter/services/api_service.dart';
import 'package:twoofus_flutter/services/call_service.dart';
import 'package:twoofus_flutter/services/e2ee_service.dart';
import 'package:twoofus_flutter/theme/app_theme.dart';
import 'package:twoofus_flutter/theme/theme_controller.dart';
import 'package:twoofus_flutter/widgets/chat_media_bubble.dart';

Map<String, dynamic> message(int id, String body) => {
  'id': id,
  'sender_id': 2,
  'receiver_id': 1,
  'content': body,
  'created_at': DateTime.utc(2026, 12, 9, 10, id).toIso8601String(),
};

void main() {
  testWidgets('Local deletion survives reopening and failed shared deletion keeps the message', (tester) async {
    SharedPreferences.setMockInitialValues({'user_id': 1});
    FlutterSecureStorage.setMockInitialValues({});
    E2EEService.resetCachesForTesting();
    final deletes = <String>[];
    Future<void> openChat() async {
      await tester.pumpWidget(MaterialApp(
        theme: ThemeController.buildThemeData(AppTheme.defaultTheme),
        home: const ChatScreen(partnerId: 2, partnerName: 'Bob'),
      ));
      await tester.pumpAndSettle();
    }

    await http.runWithClient(() async {
      await openChat();
      await tester.longPress(find.text('Local only'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Delete for me'));
      await tester.pumpAndSettle();
      expect(deletes, isEmpty);
      await tester.pumpWidget(const SizedBox());
      await openChat();
      expect(find.text('Local only'), findsNothing);
      await tester.longPress(find.text('Keep on failure'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Delete for everyone'));
      await tester.pumpAndSettle();
      expect(deletes, ['/messages/2']);
      expect(find.text('Keep on failure'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      CallService.stopIncomingCallWatcher();
      E2EEService.resetCachesForTesting();
      await tester.pump();
    }, () => MockClient((request) async {
      if (request.method == 'DELETE') {
        deletes.add(request.url.path);
        return http.Response('', 503);
      }
      final data = switch (request.url.path) {
        '/messages/1/2' => [message(1, 'Local only'), message(2, 'Keep on failure')],
        '/call/history/2' => [],
        '/pair-status/1' => {'connected': true},
        _ => <String, dynamic>{},
      };
      return http.Response(jsonEncode(data), 200);
    }));
  });

  testWidgets(
    'A chat photo keeps its preview size while loading and on error',
    (tester) async {
      final response = Completer<http.Response>();
      final paths = <String>[];
      final media = MediaItem(
        id: 42,
        senderId: 2,
        receiverId: 1,
        originalFilename: 'photo.jpg',
        storedFilename: 'photo.jpg',
        mediaType: 'image',
        mimeType: 'image/jpeg',
        fileSize: 4000,
        storagePath: 'media/images/photo.jpg',
      );
      await http.runWithClient(
        () async {
          await tester.pumpWidget(
            MaterialApp(
              theme: ThemeController.buildThemeData(AppTheme.defaultTheme),
              home: Scaffold(
                body: Center(
                  child: ChatMediaBubble(
                    media: media,
                    token: 'widget-test-token',
                    isMe: false,
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          final preview = find.byType(AuthenticatedImage);
          final loadingSize = tester.getSize(preview);
          expect(loadingSize.width / loadingSize.height, closeTo(4 / 3, 0.01));
          expect(paths, [Uri.parse(ApiService.getMediaFileUrl(media.id)).path]);
          response.complete(http.Response('', 404));
          await tester.pumpAndSettle();
          expect(find.text("Couldn't load"), findsOneWidget);
          expect(tester.getSize(preview), loadingSize);
        },
        () => MockClient((request) {
          paths.add(request.url.path);
          return response.future;
        }),
      );
    },
  );

  testWidgets(
    'Chat opens at the latest, holds history in place and jumps to exact matches',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      SharedPreferences.setMockInitialValues({
        'user_id': 1,
        'username': 'Alice',
      });
      FlutterSecureStorage.setMockInitialValues({});
      E2EEService.resetCachesForTesting();

      final rows = [
        for (var id = 1; id <= 52; id++)
          message(id, switch (id) {
            2 => 'A keepsake from the beginning',
            30 => 'A more recent keepsake',
            52 => 'Last initial message',
            _ => List.filled(id.isEven ? 18 : 4, 'Body of $id').join(' '),
          }),
      ];
      var isTyping = false;
      await http.runWithClient(
        () async {
          await tester.pumpWidget(
            MaterialApp(
              theme: ThemeController.buildThemeData(AppTheme.defaultTheme),
              home: const ChatScreen(partnerId: 2, partnerName: 'Bob'),
            ),
          );
          await tester.pumpAndSettle();
          final history = find.byKey(const ValueKey('chat-history'));
          expect(
            find.text('Last initial message').hitTestable(),
            findsOneWidget,
          );
          expect(find.text('Latest'), findsNothing);

          await tester.drag(history, const Offset(0, 535));
          await tester.pumpAndSettle();
          expect(find.text('Latest'), findsOneWidget);
          final scrollable = find.descendant(
            of: history,
            matching: find.byType(Scrollable),
          );
          final position = tester.state<ScrollableState>(scrollable).position;
          final historyOffset = position.pixels;
          expect(historyOffset, greaterThan(0));

          rows.add(message(53, 'New while reading'));
          isTyping = true;
          await tester.pump(const Duration(seconds: 3));
          await tester.pumpAndSettle();
          expect(position.pixels, closeTo(historyOffset, 1));
          expect(find.text('1 new message'), findsOneWidget);

          await tester.tap(find.text('1 new message'));
          await tester.pumpAndSettle();
          expect(find.text('New while reading').hitTestable(), findsOneWidget);
          expect(find.text('1 new message'), findsNothing);

          await tester.tap(find.byTooltip('Search Messages'));
          await tester.pumpAndSettle();
          final search = find.byWidgetPredicate(
            (widget) =>
                widget is TextField &&
                widget.decoration?.hintText == 'Search messages...',
          );
          await tester.enterText(search, 'keepsake');
          await tester.pumpAndSettle();
          expect(find.text('1/2'), findsOneWidget);
          expect(
            find
                .text('A keepsake from the beginning', findRichText: true)
                .hitTestable(),
            findsOneWidget,
          );

          await tester.tap(find.byTooltip('Next match'));
          await tester.pumpAndSettle();
          expect(find.text('2/2'), findsOneWidget);
          expect(
            find
                .text('A more recent keepsake', findRichText: true)
                .hitTestable(),
            findsOneWidget,
          );

          await tester.pumpWidget(const SizedBox());
          CallService.stopIncomingCallWatcher();
          E2EEService.resetCachesForTesting();
          await tester.pump();
        },
        () => MockClient((request) async {
          final Object? data = switch (request.url.path) {
            '/messages/1/2' => rows,
            '/call/history/2' => [],
            '/call/active/1' => null,
            '/user/2/status' => {'is_online': true, 'is_typing': isTyping},
            '/pair-status/1' => {'connected': true},
            _ => <String, dynamic>{},
          };
          return http.Response(jsonEncode(data), 200);
        }),
      );
    },
  );
}
