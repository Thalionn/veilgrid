import 'package:flutter_test/flutter_test.dart';
import 'package:grid_frontend/services/invite_link.dart';

void main() {
  const address = 'VLD0:record:key';
  const relay = 'eyJ1IjoiaHR0cHM6Ly9leGFtcGxlIiwiZiI6ImYifQ';

  test('relay code round-trips through the fragment', () {
    final link = buildInviteLink(address,
        twoWay: true, token: 'tok', relayCode: relay);
    expect(link.contains('r='), isTrue);
    // The fragment is not part of the request line.
    expect(link.split('#').first.contains(relay), isFalse);
    final parsed = parseInvite(link);
    expect(parsed, isNotNull);
    expect(parsed!.code, address);
    expect(parsed.twoWay, isTrue);
    expect(parsed.token, 'tok');
    expect(parsed.relay, relay);
  });

  test('veilgrid link with query relay parses', () {
    final parsed = parseInvite(
        'veilgrid://link?code=$address&two=1&t=tok&r=${Uri.encodeComponent(relay)}');
    expect(parsed?.code, address);
    expect(parsed?.twoWay, isTrue);
    expect(parsed?.token, 'tok');
    expect(parsed?.relay, relay);
  });

  test('plain address has no relay', () {
    final parsed = parseInvite(address);
    expect(parsed?.code, address);
    expect(parsed?.relay, isNull);
  });

  test('no relay leaves the link unchanged', () {
    final link = buildInviteLink(address, twoWay: true, token: 'tok');
    expect(link.contains('#'), isFalse);
    final parsed = parseInvite(link);
    expect(parsed?.relay, isNull);
  });
}
