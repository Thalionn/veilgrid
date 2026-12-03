/// A shared invite: the inviter's stable address, plus optional two-way data.
class Invite {
  const Invite({
    required this.code,
    this.twoWay = false,
    this.token,
    this.relay,
  });
  final String code;
  final bool twoWay;
  final String? token;

  /// Relay invite code (URL, family id, family key, invite token). When
  /// present the invitee joins the family relay while linking.
  final String? relay;
}

const String inviteBaseUrl = 'https://thalionn.github.io/veilgrid/link/';

/// Builds the share link. The relay code goes in the URL fragment so it is
/// never sent to the link page's host in the request line.
String buildInviteLink(
  String address, {
  bool twoWay = false,
  String? token,
  String? relayCode,
}) {
  final base = Uri.parse(inviteBaseUrl).replace(queryParameters: {
    'code': address,
    if (twoWay) 'two': '1',
    if (twoWay && token != null && token.isNotEmpty) 't': token,
  });
  if (relayCode == null || relayCode.isEmpty) return base.toString();
  return base
      .replace(fragment: 'r=${Uri.encodeQueryComponent(relayCode)}')
      .toString();
}

/// Accepts a raw record key, a veilgrid:// link, or the shared https link.
Invite? parseInvite(String raw) {
  final value = raw.trim();
  if (value.isEmpty) return null;
  final uri = Uri.tryParse(value);
  if (uri != null &&
      (uri.scheme == 'veilgrid' ||
          uri.scheme == 'http' ||
          uri.scheme == 'https')) {
    final params = <String, String>{...uri.queryParameters};
    // A relay code can arrive in the fragment (preferred) or the query.
    if (uri.fragment.isNotEmpty) {
      params.addAll(Uri.splitQueryString(uri.fragment));
    }
    final code = params['code'];
    if (code != null && code.isNotEmpty) {
      return Invite(
        code: code,
        twoWay: params['two'] == '1',
        token: params['t'],
        relay: params['r'],
      );
    }
    return null;
  }
  return Invite(code: value);
}
