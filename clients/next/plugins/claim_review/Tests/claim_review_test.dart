import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:omi/local_next/claim_review.dart';
import 'package:omi/local_next/live_preview.dart';

class _Preview extends NextLivePreview {
  _Preview()
    : super('synthetic', (owner, source, codec, {silence}) => throw StateError('No audio or connection expected'));

  List<NextPreviewLine> _rows = const [];
  int _version = 0;

  @override
  List<NextPreviewLine> get lines => _rows;
  @override
  int get contentVersion => _version;

  void update(List<NextPreviewLine> rows) {
    _rows = rows;
    _version++;
    notifyListeners();
  }
}

NextPreviewLine _line(int n, String text, {bool draft = false, String stream = 'sample'}) => NextPreviewLine(
  id: '$stream-$n',
  previewId: stream,
  text: text,
  start: n.toDouble(),
  end: n + .5,
  audioStart: n.toDouble(),
  audioEnd: n + .5,
  isDraft: draft,
  speaker: 'omitted',
  translations: const {'ru': 'Пример'},
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('org.omilocal.next/claim-review');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  test('only post-consent finalized originals cross the channel and corrections replace them', () async {
    final preview = _Preview();
    final review = NextClaimReview();
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return true;
    });
    addTearDown(() {
      review.close();
      preview.dispose();
      messenger.setMockMethodCallHandler(channel, null);
    });
    expect(await review.settings(preview, 'ru'), isTrue);
    final binding = calls.single.arguments['binding'];
    expect(calls.single.arguments['language'], 'ru');
    Future<void> subscribe(String feed) async {
      final message = channel.codec.encodeMethodCall(MethodCall('subscription', {'binding': binding, 'feed': feed}));
      await messenger.handlePlatformMessage(channel.name, message, null);
    }

    final before = _line(1, 'Before opt-in');
    preview.update([before]);
    expect(calls, hasLength(1));
    await subscribe('synthetic-feed');
    preview.update([before, _line(2, 'Draft', draft: true)]);
    expect(calls, hasLength(1));
    final current = _line(2, 'The hall seats 40 people.');
    preview.update([before, current]);
    expect(calls.last.method, 'snapshot');
    final row = calls.last.arguments['lines'].single as Map;
    expect(row, {'key': 1, 'text': current.text, 'ms': 2000, 'final': true});
    preview.update([before, current, _line(3, 'Another draft', draft: true)]);
    expect(calls, hasLength(2));
    preview.update([before, _line(2, 'The hall seats 60 people.')]);
    expect(calls.last.arguments['revision'], 2);
    expect(calls.last.arguments['lines'].single['key'], row['key']);
    preview.update([before]);
    expect(calls.last.arguments['lines'], isEmpty);
    preview.update([before, current, _line(1, 'Another stream', stream: 'new')]);
    expect(calls.last.arguments['lines'].single['text'], 'Another stream');
    preview.update([before, current]);
    expect(calls.last.arguments['lines'], isEmpty);
    await subscribe('');
    final count = calls.length;
    preview.update([_line(4, 'After opt-out')]);
    expect(calls, hasLength(count));
    review.close();
    expect(calls.last.method, 'close');
  });
}
